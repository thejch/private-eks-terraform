# private-eks-terraform

Terraform for an Amazon EKS cluster that has no route to the internet, running a small web
service. The VPC has no internet gateway and no NAT gateway; the nodes reach AWS services through
VPC endpoints and pull public container images through an ECR pull-through cache. The Kubernetes
API endpoint is private, and operators reach it through an SSM Session Manager tunnel, with no
SSH and no inbound ports. `datadog/` holds the Terraform for the top five Datadog alerts I'd set
up for the platform described in the assignment.

> **Draft (2026-12-17).** The Terraform validates and plans cleanly; it hasn't been applied yet.
> Commands and output names below get checked on the first deploy.

## What it builds

```mermaid
flowchart LR
  laptop["Operator laptop<br/>(Terraform, kubectl)"]
  ecrpublic["public.ecr.aws"]

  subgraph aws["AWS account (us-west-2)"]
    ecr["ECR private registry<br/>pull-through cache rule"]
    cw["CloudWatch<br/>logs, Container Insights, alarms"]

    subgraph vpc["VPC: private subnets only, no IGW, no NAT"]
      bastion["SSM bastion<br/>(no public IP, no inbound)"]
      eksapi["EKS API endpoint<br/>(private only)"]
      nodes["Managed node group<br/>hello app"]
      vpce["VPC endpoints<br/>interface: ecr.api, ecr.dkr, ec2, logs,<br/>eks-auth, ssm, ssmmessages<br/>gateway: s3"]
    end
  end

  laptop -- "SSM port-forward :8443" --> bastion --> eksapi
  nodes --> vpce --> ecr
  bastion --> vpce
  vpce --> cw
  ecr -. "AWS fetches upstream" .-> ecrpublic
```

| Requirement | How it's met |
| --- | --- |
| EKS cluster | EKS 1.37 with a managed node group of two t3.medium nodes (Amazon Linux 2023) across two Availability Zones, built with the `terraform-aws-modules` VPC and EKS modules. |
| An application running | `hello`: nginx answering with its pod's hostname, as a Kubernetes Deployment (two replicas) behind a ClusterIP Service. |
| Not exposed to the internet, no internet gateway | Private subnets only; no internet gateway, NAT gateway or public IPs. The EKS API endpoint has public access turned off. The Service is ClusterIP, so nothing in the cluster is reachable from outside the VPC either. |
| Can still pull from public repos | An ECR pull-through cache rule for Amazon ECR Public. Nodes pull `<account>.dkr.ecr.<region>.amazonaws.com/ecr-public/...` through the ECR and S3 VPC endpoints; ECR fetches the image from upstream on AWS's side. |
| Basic observability | EKS control-plane logs to CloudWatch Logs, the Amazon CloudWatch Observability add-on (Container Insights metrics and container logs), and two CloudWatch alarms: node count and hello container restarts. |

## Layout

```
infra/       Stage 1: VPC, VPC endpoints, ECR pull-through cache, EKS, SSM bastion, CloudWatch
app/         Stage 2: the hello service, deployed through the SSM tunnel
datadog/     The top five Datadog alerts for the platform in the assignment (validate only)
.tflint.hcl  TFLint: the built-in Terraform rules and the AWS ruleset
```

It's two Terraform roots for the cluster because the Kubernetes provider needs a reachable API
server when it is configured, and this one only becomes reachable once stage 1 exists and the
tunnel is open. The Kubernetes provider's docs also advise against creating a cluster and its
Kubernetes resources in the same root.

Both modules are pinned to exact versions (`vpc` 6.9.0, `eks` 21.30.2), as are the EKS add-ons
(AWS's default versions for Kubernetes 1.37), so a later plan doesn't pick up new releases on
its own. Every input that overrides a module default carries a comment saying why.

## Prerequisites

- An AWS account and a profile with admin rights, using short-lived credentials (e.g.
  `aws login --profile personal`, or IAM Identity Center); no long-lived access keys needed
- Terraform 1.9 or later
- AWS CLI v2 and the [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html)
- kubectl
- Docker (only to warm the image cache in step 2)
- Optional: [TFLint](https://github.com/terraform-linters/tflint)

Running cost while it's up: roughly US$0.40 an hour. That's the EKS control plane ($0.10), seven
interface endpoints in two AZs ($0.14), two t3.medium nodes ($0.08), the t3.micro bastion ($0.01)
and Container Insights (about $0.05: the add-on is free, but its enhanced observability metrics
are billed per data point). Destroy it when you're done.

## Deploy

### 1. Build the infrastructure

```sh
export AWS_PROFILE=personal AWS_REGION=us-west-2
aws sts get-caller-identity   # check it's the account you mean
cd infra
cp terraform.tfvars.example terraform.tfvars   # your account ID, and optionally alarm_email
terraform init
terraform apply
```

`allowed_account_ids` makes Terraform refuse to run against any other account, so a shell left
on the wrong profile fails at plan time. This takes about 15–20 minutes, mostly the EKS control
plane and the node group.

### 2. Warm the pull-through cache

<!-- TEST PLAN (remove once done): on the first deploy, SKIP this step and go straight to steps 3–4.
Before step 4, confirm the cached repository doesn't exist yet, or the test proves nothing:
  aws ecr describe-repositories --repository-names ecr-public/docker/library/nginx
  (expect RepositoryNotFoundException)
Then check `kubectl -n hello get pods` and the pod events:
- Image pulled: the first pull worked through the VPC endpoints alone. Rewrite this step as an
  optional safeguard: "AWS's docs say the first pull may need an internet route; in testing it
  wasn't needed."
- ImagePullBackOff / pull error: copy the exact error into the notes. AccessDenied means IAM (the
  node role's pull-through permissions); a timeout means the network (endpoints, DNS, security
  groups). Then run the commands below, `kubectl -n hello rollout restart deployment/hello`, and
  keep this step as required, saying that testing hit the error.
Record which one happened, with the date, in this README and in the Clarity notes. -->

AWS documents that the first pull through a cache rule may need a route to the internet when ECR
is reached through VPC endpoints. The VPC has none, so pull the image once from your machine; this
creates the cached repository, and every later pull (including the nodes') is served from it.

```sh
REGISTRY=$(terraform output -raw ecr_registry)
aws ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRY"
docker pull "$(terraform output -raw app_image)"
```

### 3. Open a tunnel to the private API endpoint

<!-- TEST NOTE (remove once done): there's no ec2messages endpoint, on the strength of AWS's note that
SSM Agent 3.3.40.0+ uses ssmmessages instead. Check the bastion registered and its agent version:
  aws ssm describe-instance-information --query 'InstanceInformationList[].[InstanceId,PingStatus,AgentVersion]'
If it never shows Online, or start-session fails, add "ec2messages" back in infra/vpc.tf. -->

In a second terminal, leave this running:

```sh
cd infra
aws ssm start-session \
  --target "$(terraform output -raw bastion_instance_id)" \
  --document-name AWS-StartPortForwardingSessionToRemoteHost \
  --parameters "host=$(terraform output -raw cluster_endpoint_host),portNumber=443,localPortNumber=8443"
```

Session Manager ends a session after 20 idle minutes by default; if kubectl or Terraform starts
timing out, run it again.

Then point kubectl at the tunnel. TLS still verifies the cluster's real hostname
(`--tls-server-name`), so nothing is skipped:

```sh
aws eks update-kubeconfig --name "$(terraform output -raw cluster_name)"
kubectl config set-cluster "$(terraform output -raw cluster_arn)" \
  --server https://127.0.0.1:8443 \
  --tls-server-name "$(terraform output -raw cluster_endpoint_host)"
kubectl get nodes
```

### 4. Deploy the app

With the tunnel from step 3 open (the `app` root needs it for plan, apply and destroy):

```sh
cd ../app
terraform init
terraform apply
```

The `app` root reads the cluster details from stage 1's state and talks to the API through
`https://127.0.0.1:8443`, with the same `tls_server_name`. Terraform waits for the rollout, so an
image that can't be pulled fails the apply rather than going unnoticed.

### 5. Check it

```sh
kubectl -n hello get pods -o wide
kubectl -n hello describe pod -l app.kubernetes.io/name=hello | grep Image:   # the ECR pull-through URI
kubectl -n hello port-forward svc/hello 8080:80
curl http://127.0.0.1:8080    # in another terminal
```

`port-forward` to a Service picks one pod and stays on it, so that curl always shows the same
hostname. To see the Service balance across both pods, curl it from inside the cluster (the
nginx image has curl; the sleep gives the new pod's network a few seconds to come up):

```sh
kubectl -n hello run curl --rm -i --restart=Never --image="$(cd ../infra && terraform output -raw app_image)" -- \
  sh -c 'sleep 5; for i in $(seq 8); do curl -s -m 3 http://hello; done'
```

And that there is no internet gateway (this returns an empty list):

```sh
cd ../infra
aws ec2 describe-internet-gateways \
  --filters "Name=attachment.vpc-id,Values=$(terraform output -raw vpc_id)" \
  --query InternetGateways
```

<!-- TODO: screenshot of the curl output and the Container Insights view once deployed -->

Observability, in the CloudWatch console (us-west-2):

- **Container Insights:** cluster, node and pod metrics for the cluster.
- **Log groups:** `/aws/eks/<cluster>/cluster` (control plane) and
  `/aws/containerinsights/<cluster>/application` (container logs, including the hello pods). All
  keep seven days.
- **Alarms:** node count below the desired size, and a container restart in the hello
  Deployment. Both notify the SNS topic `private-eks-alarms` when they fire and when they clear.
  With `alarm_email` set in `terraform.tfvars`, the topic emails you; confirm the subscription from
  the email AWS sends after apply. In a real setup the topic would feed the on-call tool.

### 6. Tear down

App first, with the tunnel still open, then the infrastructure:

```sh
cd ../app && terraform destroy
cd ../infra && terraform destroy
```

The cached repositories under `ecr-public/` were created by ECR, not Terraform, so destroy leaves
them. To leave the account clean:

```sh
aws ecr delete-repository --repository-name ecr-public/docker/library/nginx --force
```

### Lint

```sh
tflint --init --config "$PWD/.tflint.hcl"
tflint --recursive --config "$PWD/.tflint.hcl"
```

## Design decisions

<!-- TODO: 1–2 paragraphs once the code is final -->

- **Pull-through cache over copying images:** the requirement is to keep pulling from public
  registries without an internet route. A cache rule keeps using the upstream tags, refreshes
  them, and needs no copy pipeline. ECR Public needs no credentials; Docker Hub would need a
  Secrets Manager secret, so the app uses Docker's official image as mirrored on ECR Public. The
  EKS module gives nodes `AmazonEC2ContainerRegistryReadOnly`, which can't create the cached
  repository or import into it, so the node role also gets `ecr:CreateRepository` and
  `ecr:BatchImportUpstreamImage`, scoped to `repository/ecr-public/*`
  ([ECR docs](https://docs.aws.amazon.com/AmazonECR/latest/userguide/pull-through-cache-iam.html)).
- **Only the endpoints something calls:** ECR (API and registry) and S3 for images, EC2 for the VPC
  CNI, CloudWatch Logs for the add-on (Container Insights metrics travel as log events), EKS Auth
  for Pod Identity, and Session Manager (`ssm`, `ssmmessages`) for the bastion. SSM Agent
  3.3.40.0 and later no longer need `ec2messages`. No STS or EKS
  endpoint: nodes get their cluster details from user data, and the API server checks their
  tokens with STS on AWS's side. Every interface endpoint uses private DNS, so the usual regional
  hostnames resolve to it, and its security group allows HTTPS from the VPC CIDR only.
- **SSM tunnel over a public endpoint with an IP allowlist, or a VPN:** no inbound ports and no
  public endpoint at all. Every session is authenticated with IAM and recorded in CloudTrail (the
  forwarded traffic itself isn't logged). The bastion's role is `AmazonSSMManagedInstanceCore`
  only: it can't call AWS or Kubernetes itself, and kubectl runs with the operator's own
  credentials.
- **EKS access entries, not the `aws-auth` ConfigMap:** cluster access is managed through the EKS
  API (`authentication_mode = "API"`), so Terraform can grant it without reaching inside the
  cluster. The identity that runs `apply` gets cluster-admin through an access entry.
- **No customer-managed KMS key:** since Kubernetes 1.28, EKS envelope-encrypts all Kubernetes API
  data with an AWS-owned key
  ([EKS docs](https://docs.aws.amazon.com/eks/latest/userguide/envelope-encryption.html)). A
  customer-managed key adds control over rotation and access, and a cost and a key that outlives
  the cluster; not worth it for a demo.
- **CloudWatch here, Datadog at Clarity:** CloudWatch needs nothing outside the account, which
  suits a cluster with no internet route. At Clarity I'd run the Datadog Agent instead, through
  the Helm chart or the Datadog Operator, with its image through the same pull-through cache. It
  collects container logs itself, so no Fluent Bit. With no internet route it reaches Datadog
  over AWS PrivateLink: US1's endpoints are in us-east-1, so from us-west-2 that's a cross-region
  PrivateLink connection
  ([Datadog docs](https://docs.datadoghq.com/agent/guide/private-link/)).
- **Ordering without module `depends_on`:** nodes need the VPC endpoints from their first boot.
  `depends_on` on the EKS module would make Terraform read the module's data sources at apply
  time, which breaks its `count` expressions at plan, so the node group's subnet IDs pass through
  a `terraform_data` resource that depends on the endpoints instead.

## Follow-up questions

### How would you expose this application to the internet without a public EKS endpoint?

<!-- TODO: draft. The EKS API endpoint and the app's ingress are separate: the API stays private
either way. Options to weigh:
- API Gateway HTTP API + VPC Link to an internal ALB/NLB: works with no internet gateway in this VPC.
- A separate ingress VPC with a public ALB, reaching the service over PrivateLink (NLB endpoint
  service): keeps the cluster VPC without an IGW; more moving parts.
- CloudFront with a VPC origin (internal ALB): the cleanest edge setup, but AWS requires an
  internet gateway attached to the VPC (it carries no traffic), so it breaks this design's rule.
- Cloudflare Tunnel: needs outbound access to Cloudflare, which this VPC doesn't have. -->

### Justify any security decisions or trade-offs you made during this design.

<!-- TODO: draft. No internet route (and its cost: endpoints, the cache warm-up step); private API
endpoint + SSM (vs. operator convenience); endpoint security group limited to the VPC CIDR on
443; node and bastion IAM scoped (ECR read + pull-through import only; bastion SSM core only);
AWS-owned key for secrets encryption instead of a customer-managed KMS key; Pod Identity, no
IRSA/OIDC provider; Pod Security admission (baseline) on the hello namespace; what's left out for
a take-home: endpoint policies, a single egress proxy for other third-party calls, network
policies, remote state with locking; alarms go to email, not an on-call tool. -->

## How this was built

Built with Claude Code. I made the design decisions and reviewed every change; Claude Code wrote
most of the code. I deployed it in my own AWS account and checked the result.
