module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "21.30.2"

  name               = var.name
  kubernetes_version = var.kubernetes_version

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  # Private API endpoint only. These are the module's defaults; set here because they are the
  # requirement. Operators reach the endpoint through the SSM bastion (bastion.tf).
  endpoint_public_access  = false
  endpoint_private_access = true

  # Default false in v21. Gives the identity running `terraform apply` cluster-admin through an
  # EKS access entry, so kubectl and the app/ root work without editing anything in-cluster.
  enable_cluster_creator_admin_permissions = true

  # Default "API_AND_CONFIG_MAP". Access entries only: no aws-auth ConfigMap to manage.
  # https://docs.aws.amazon.com/eks/latest/userguide/grant-k8s-access.html
  authentication_mode = "API"

  # Default true. Nothing here uses IRSA: the CloudWatch add-on uses EKS Pod Identity, so skip
  # the OIDC provider.
  enable_irsa = false

  # Defaults: a customer-managed KMS key and secrets encryption with it. Since 1.28, EKS
  # envelope-encrypts all Kubernetes API data with an AWS-owned key, which is enough here and
  # saves a key that costs money and outlives the cluster (7-30 day deletion window).
  # https://docs.aws.amazon.com/eks/latest/userguide/envelope-encryption.html
  create_kms_key    = false
  encryption_config = null

  # Default 90 days. A week is plenty for a demo and keeps the log bill near zero.
  cloudwatch_log_group_retention_in_days = 7
  # enabled_log_types keeps its default: audit, api and authenticator.

  # The bastion forwards the operator's tunnel to the private endpoint, so the cluster security
  # group must accept HTTPS from it. The nodes are allowed by the module's own rules.
  security_group_additional_rules = {
    ingress_bastion_https = {
      description              = "Kubernetes API from the SSM bastion"
      type                     = "ingress"
      protocol                 = "tcp"
      from_port                = 443
      to_port                  = 443
      source_security_group_id = aws_security_group.bastion.id
    }
  }

  # The module's node rules allow node-to-node TCP only on 53 and 1025-65535. The VPC CNI gives
  # pods the node's security group, so a pod on one node could not reach the hello pod (port 80)
  # on the other, and the ClusterIP Service failed for every request routed across nodes. Found
  # in the first deploy. Kubernetes expects a flat pod network; NetworkPolicy is the place to
  # restrict it.
  # https://kubernetes.io/docs/concepts/services-networking/#the-kubernetes-network-model
  node_security_group_additional_rules = {
    ingress_self_all = {
      description = "Node to node, all ports and protocols (pod to pod)"
      type        = "ingress"
      protocol    = "-1"
      from_port   = 0
      to_port     = 0
      self        = true
    }
  }

  # Add-on versions are pinned (the module's default is most_recent = true, which looks up the
  # newest version on every plan and would upgrade on the next apply). Each is the version AWS
  # marks as the default for Kubernetes 1.37 (2026-12-17); bump them deliberately on upgrades:
  #   aws eks describe-addon-versions --kubernetes-version 1.37 --addon-name <name>
  addons = {
    # before_compute: install before the node group, so nodes come up with networking and
    # Pod Identity already in place.
    vpc-cni = {
      addon_version  = "v1.23.3-eksbuild.2"
      before_compute = true
    }
    eks-pod-identity-agent = {
      addon_version  = "v1.4.1-eksbuild.3"
      before_compute = true
    }
    kube-proxy = {
      addon_version = "v1.37.0-eksbuild.45"
    }
    coredns = {
      addon_version = "v1.14.7-eksbuild.42"
    }

    # Container Insights metrics (sent as EMF logs, so only the logs endpoint is needed) and
    # container logs through Fluent Bit.
    # https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/install-CloudWatch-Observability-EKS-addon.html
    amazon-cloudwatch-observability = {
      addon_version = "v8.0.1-eksbuild.1"
      pod_identity_association = [{
        role_arn        = terraform_data.cloudwatch_agent_role.output
        service_account = "cloudwatch-agent" # used by both the agent and Fluent Bit
      }]
      # Application Signals is on by default and would auto-instrument workloads; this demo
      # wants Container Insights only, and it would need the X-Ray and monitoring endpoints.
      configuration_values = jsonencode({
        applicationSignals = { enabled = false }
        manager = {
          applicationSignals = { autoMonitor = { monitorAllServices = false } }
        }
      })
      # Default true (keep the add-on's resources when the add-on is deleted). False so destroy
      # leaves nothing behind.
      preserve = false
    }
  }

  eks_managed_node_groups = {
    default = {
      # ami_type keeps its default, AL2023_x86_64_STANDARD.
      instance_types = ["t3.medium"]
      min_size       = var.node_count
      max_size       = var.node_count + 1
      desired_size   = var.node_count

      # Same subnets as the cluster, but only once the endpoints exist (see below).
      subnet_ids = terraform_data.node_subnets.output

      # Adds the pull-through cache import permissions (see ecr.tf) to the module's node role.
      iam_role_additional_policies = {
        ecr_pull_through_cache = aws_iam_policy.ecr_pull_through_cache.arn
      }
    }
  }
}

# Ordering gates. Nodes need the VPC endpoints from their first boot (to pull images and get
# IPs), and the CloudWatch add-on should find its log groups already there with a retention
# period. `depends_on` on the whole module would do it, but it makes Terraform read the module's
# data sources at apply time, and the node group's `count` depends on them, so plan fails with
# "Invalid count argument". Passing values through terraform_data adds the dependency to the
# one input that needs it.
resource "terraform_data" "node_subnets" {
  input      = module.vpc.private_subnets
  depends_on = [module.vpc_endpoints]
}

resource "terraform_data" "cloudwatch_agent_role" {
  input = aws_iam_role.cloudwatch_agent.arn
  depends_on = [
    aws_iam_role_policy_attachment.cloudwatch_agent,
    aws_cloudwatch_log_group.container_insights,
  ]
}
