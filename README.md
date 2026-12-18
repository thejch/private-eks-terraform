# private-eks-terraform

Terraform for an Amazon EKS cluster that has no route to the internet, running a small web
service. The VPC has no internet gateway and no NAT gateway; the nodes reach AWS services through
VPC endpoints and pull public container images through an ECR pull-through cache. The Kubernetes
API endpoint is private, and operators reach it through an SSM Session Manager tunnel, with no
SSH and no inbound ports. `datadog/` holds the Terraform for the top five Datadog alerts I'd set
up for the platform described in the assignment.

> **Tested 2026-12-17:** deployed with the steps below, checked (results under step 5) and
> destroyed.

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
datadog/     The top five Datadog alerts for the platform in the assignment (tested in a trial org)
docs/        Screenshots from the test deploy
ANSWERS.md   The observability answer and the two issue investigations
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
- Docker (only for the fallback in step 2)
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

### 2. The image cache (nothing to do)

ECR's docs say the first pull through a cache rule needs a route to the internet when ECR is
reached through interface VPC endpoints. In testing it didn't: with the cached repository not yet
created, both nodes pulled `nginx:1.30.9` through the endpoints alone in about four seconds, and
ECR created the repository and fetched the image from upstream on AWS's side.

If a first pull ever fails with a timeout (an `AccessDenied` would be IAM, not the network), pull
the image once from your machine. That creates the cached repository, and the nodes' pulls are
then served from it:

```sh
REGISTRY=$(terraform output -raw ecr_registry)
aws ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRY"
docker pull "$(terraform output -raw app_image)"
kubectl -n hello rollout restart deployment/hello   # once the app is deployed
```

### 3. Open a tunnel to the private API endpoint

In a second terminal, leave this running. A new shell doesn't have step 1's exports, so set them
again:

```sh
export AWS_PROFILE=personal AWS_REGION=us-west-2
cd infra
aws ssm start-session \
  --target "$(terraform output -raw bastion_instance_id)" \
  --document-name AWS-StartPortForwardingSessionToRemoteHost \
  --parameters "host=$(terraform output -raw cluster_endpoint_host),portNumber=443,localPortNumber=8443"
```

Session Manager ends a session after 20 idle minutes by default; if kubectl or Terraform gets
"connection refused" on 127.0.0.1:8443, run it again.

If the session won't start, check the bastion has registered with Systems Manager (it shows
`Online` a minute or two after apply; in testing, with SSM Agent 3.3.5828.0 and no `ec2messages`
endpoint):

```sh
aws ssm describe-instance-information \
  --query 'InstanceInformationList[].[InstanceId,PingStatus,AgentVersion]'
```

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

Observability, in the CloudWatch console (us-west-2):

- **Container Insights** (Infrastructure Monitoring → Container Insights): cluster, node and pod
  metrics for the cluster.
- **Log groups:** `/aws/eks/<cluster>/cluster` (control plane) and
  `/aws/containerinsights/<cluster>/application` (container logs, including the hello pods). All
  keep seven days.
- **Alarms:** node count below the desired size, and a container restart in the hello
  Deployment. Both notify the SNS topic `private-eks-alarms` when they fire and when they clear.
  With `alarm_email` set in `terraform.tfvars`, the topic emails you; confirm the subscription from
  the email AWS sends after apply. In a real setup the topic would feed the on-call tool.

### Test results (2026-12-17)

The cached repository didn't exist before the app was deployed, so the pull below went through
the cache cold. Account ID masked:

```console
$ kubectl -n hello get pods -o wide
NAME                     READY   STATUS    RESTARTS   AGE   IP           NODE                                        NOMINATED NODE   READINESS GATES
hello-5ffc6d6f5d-jvmkg   1/1     Running   0          59m   10.0.3.207   ip-10-0-6-46.us-west-2.compute.internal     <none>           <none>
hello-5ffc6d6f5d-q4xmq   1/1     Running   0          59m   10.0.30.87   ip-10-0-24-129.us-west-2.compute.internal   <none>           <none>

$ kubectl -n hello describe pod -l app.kubernetes.io/name=hello | grep Image:
    Image:           <account-id>.dkr.ecr.us-west-2.amazonaws.com/ecr-public/docker/library/nginx:1.30.9
    Image:           <account-id>.dkr.ecr.us-west-2.amazonaws.com/ecr-public/docker/library/nginx:1.30.9

$ kubectl -n hello run curl --rm -i --restart=Never --image="$(cd ../infra && terraform output -raw app_image)" -- \
    sh -c 'sleep 5; for i in $(seq 8); do curl -s -m 3 http://hello; done'
Hello from hello-5ffc6d6f5d-jvmkg, a private EKS cluster with no internet gateway.
Hello from hello-5ffc6d6f5d-jvmkg, a private EKS cluster with no internet gateway.
Hello from hello-5ffc6d6f5d-q4xmq, a private EKS cluster with no internet gateway.
Hello from hello-5ffc6d6f5d-jvmkg, a private EKS cluster with no internet gateway.
Hello from hello-5ffc6d6f5d-jvmkg, a private EKS cluster with no internet gateway.
Hello from hello-5ffc6d6f5d-jvmkg, a private EKS cluster with no internet gateway.
Hello from hello-5ffc6d6f5d-jvmkg, a private EKS cluster with no internet gateway.
Hello from hello-5ffc6d6f5d-jvmkg, a private EKS cluster with no internet gateway.

$ aws ec2 describe-internet-gateways --filters "Name=attachment.vpc-id,Values=$(terraform output -raw vpc_id)" --query InternetGateways
[]
```

The page in a browser, through the SSM tunnel and `kubectl port-forward`:

![hello page at 127.0.0.1:8080](docs/hello-browser.png)

Container Insights: two ready nodes, no container restarts, and both alarms OK ("1 OK" against
Clusters and Workloads):

![Container Insights cluster view for private-eks](docs/container-insights.png)

What the test deploy found: pods on different nodes couldn't reach each other on port 80. The EKS
module's node security group allows node-to-node TCP only on 53 and 1025–65535, and with the VPC
CNI pods use the node's security group, so the Service timed out whenever it routed a request to
the pod on the other node. `kubectl port-forward` and the kubelet's health checks stay on one
node, so neither showed it. The fix is a node-to-node rule for all traffic (`infra/eks.tf`).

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

The design starts from the hardest requirement: no internet gateway, yet public images still
pull. Rather than add a way out of the VPC, everything the cluster needs from outside comes to it
through AWS: images through an ECR pull-through cache that fetches from ECR Public on AWS's side,
and every AWS API the nodes call through a VPC endpoint. The Kubernetes API endpoint is private
too (a public one would live on AWS's side and wouldn't need this VPC's internet gateway, so it
has to be turned off separately), and operators reach it through Session Manager, which needs no
inbound port. Observability uses CloudWatch because it needs nothing outside the account.

Everything else is kept small on purpose: the community VPC and EKS modules with their defaults
wherever they fit (each override says why), two nodes, one app, two alarms. The bullets below are
the choices that aren't defaults, and the deploy test above is what checked them.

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
  3.3.40.0 and later use `ssmmessages` instead of `ec2messages` when it's available, and in
  testing the bastion didn't need `ec2messages`. No STS or EKS
  endpoint: nodes get their cluster details from user data, and the API server checks their
  tokens with STS on AWS's side. Every interface endpoint uses private DNS, so the usual regional
  hostnames resolve to it, and its security group allows HTTPS from the VPC CIDR only.
- **SSM tunnel over a public endpoint with an IP allowlist, or a VPN:** no inbound ports and no
  public endpoint at all. Every session is authenticated with IAM and recorded in CloudTrail (the
  forwarded traffic itself isn't logged). The bastion's role is `AmazonSSMManagedInstanceCore`
  only: what the SSM Agent needs (which includes reading SSM parameters) and no other AWS access.
  It has no Kubernetes credentials; kubectl runs with the operator's own.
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

The EKS API endpoint and the application's front door are separate things. The API endpoint
stays private whatever happens; the question is how internet traffic reaches the hello pods.

**With no internet gateway (this design): API Gateway with a VPC Link to an internal load
balancer.** API Gateway is a managed public endpoint that lives outside the VPC; a VPC Link lets
it send requests to an internal Application Load Balancer in the private subnets, which forwards
to the pods. The VPC still has no internet gateway and nothing in it gets a public IP. In
Terraform that's the AWS Load Balancer Controller (an `Ingress` with the `internal` scheme, plus
an `elasticloadbalancing` VPC endpoint so the controller can reach the ELB API; in a private
cluster it also runs with its WAF and Shield integrations turned off, since those APIs have no
endpoints here, per the
[EKS private cluster docs](https://docs.aws.amazon.com/eks/latest/userguide/private-clusters.html)),
and an HTTP API
with a VPC Link and a route to the ALB listener. TLS ends at API Gateway with an ACM certificate
on a custom domain.

Other options, and why they're second:

- **A separate ingress VPC** with a public load balancer, reaching the service over PrivateLink
  (an endpoint service on an internal NLB). The cluster VPC stays without an internet gateway, but
  it's two VPCs and an extra load balancer to run.
- **CloudFront with a VPC origin** pointing at the internal ALB. Good edge features (caching, WAF,
  Shield), but AWS requires an internet gateway attached to the origin's VPC, even though it
  carries no traffic, so it breaks this design's rule.
- **Cloudflare Tunnel or similar:** the connector dials out to the provider, and this VPC has no
  route out.

Outside the constraints of this exercise, the usual production answer is simpler still: public
subnets holding only an internet-facing ALB, with the nodes and the API endpoint staying private.
The internet gateway then exists, but nothing behind the load balancer is reachable from outside.

### Justify any security decisions or trade-offs you made during this design.

**Decisions, and what each one costs:**

- **No route to the internet at all.** Nothing in the VPC can be reached from outside, and nothing
  inside can open a connection out except to AWS services. (DNS is the exception: the VPC
  resolver still answers public names, which a determined attacker could tunnel data through.)
  The cost is money and friction: seven
  interface endpoints are about a third of the hourly bill (more than the nodes), and every new
  AWS service the cluster needs is a new endpoint. A third-party API (a payment provider, say)
  would need an egress path designed for it.
- **Private API endpoint, reached through Session Manager.** No public Kubernetes API, no SSH and
  no inbound security group rules; sessions are authenticated with IAM and recorded in
  CloudTrail. The cost is operator convenience: kubectl and the `app/` Terraform need a tunnel
  open, and it drops after 20 idle minutes. For a team I'd look at AWS Client VPN instead.
- **IAM kept narrow, with one known gap.** The only permissions added to the node role are the
  two pull-through cache actions, scoped to the `ecr-public/` prefix. The module's defaults also
  give it the worker-node, ECR read-only and VPC CNI policies, and the CNI policy can create and
  modify network interfaces. What keeps pods from borrowing it is the instance metadata setting
  (IMDSv2 required, hop limit 1, the module's defaults): a pod on the pod network can't reach the
  metadata service, so it can't get the node's credentials. Pods on the host network still can,
  and the hello namespace's `baseline` Pod Security Standard is what stops a pod there from asking
  for the host network. The bastion gets only `AmazonSSMManagedInstanceCore`: the SSM
  Agent's permissions, which include reading SSM parameters, and no Kubernetes credentials. That
  is broader than a port forward needs; production would use a narrower custom policy, or keep
  secrets in Secrets Manager rather than in SSM parameters. The CloudWatch agent gets its role
  through EKS Pod Identity, so no OIDC provider and no long-lived keys anywhere.
- **Network rules kept tight.** The endpoint security group allows only HTTPS from the VPC CIDR.
  The cluster security group allows the bastion on 443 only. Between nodes everything is open,
  because Kubernetes expects a flat pod network (see the test results).
- **In-cluster defaults raised a little.** The hello namespace enforces the `baseline` Pod Security
  Standard; the container can't escalate privileges, uses the runtime's default seccomp profile,
  and has a memory limit.
- **AWS-owned encryption key, not a customer-managed KMS key.** Kubernetes secrets are still
  envelope-encrypted; I give up control over key rotation and key policy, and save a key that
  costs money and outlives the cluster.

**Left out because this is a take-home; I'd add them for production:**

- VPC endpoint policies, so the endpoints only reach this account's resources (today they'd allow
  any principal's requests to, say, another account's S3 bucket).
- The VPC CNI's permissions moved from the node role to the CNI's own Pod Identity role.
- Route 53 Resolver DNS Firewall, allowing only the domains the cluster needs.
- Kubernetes NetworkPolicies, so pods can't talk to each other by default.
- Remote Terraform state (S3, with locking) instead of local files.
- The `restricted` Pod Security Standard (nginx would need to run as non-root on a high port).
- Alarms routed to the on-call tool, not email.
- Image scanning and pinning by digest, since the cache refreshes tags from upstream.

## How this was built

I made the design decisions, reviewed every change, and deployed and tested it in my own AWS
account. I used Claude Code to write most of the code and the first drafts of the write-ups, and
to review both.
