data "aws_availability_zones" "available" {
  # Skip Local Zones and Wavelength Zones, which need opting in.
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

locals {
  azs = slice(data.aws_availability_zones.available.names, 0, 2)
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.9.0"

  name = var.name
  cidr = var.vpc_cidr
  azs  = local.azs

  # Private subnets only: one /20 per AZ. With no public subnets there is nowhere to put an
  # internet gateway or a NAT gateway (enable_nat_gateway already defaults to false).
  private_subnets = [for i, _ in local.azs : cidrsubnet(var.vpc_cidr, 4, i)]

  # Default true. The module only creates the gateway when there are public subnets, but the
  # requirement is "no internet gateway", so say it outright rather than rely on that.
  create_igw = false

  # enable_dns_support and enable_dns_hostnames keep their default (true): interface endpoints
  # with private DNS need both.
  # https://docs.aws.amazon.com/vpc/latest/privatelink/privatelink-access-aws-services.html#interface-endpoint-private-dns
}

# The services the nodes and the bastion call. Anything not listed here is unreachable.
# https://docs.aws.amazon.com/eks/latest/userguide/private-clusters.html
locals {
  interface_endpoints = {
    "ecr.api"     = "ECR API: auth tokens and image manifests"
    "ecr.dkr"     = "ECR registry: docker pulls"
    "ec2"         = "VPC CNI: ENI and IP address management"
    "logs"        = "CloudWatch Logs: Fluent Bit and Container Insights (EMF)"
    "eks-auth"    = "EKS Pod Identity credentials"
    "ssm"         = "Session Manager: bastion registration"
    "ssmmessages" = "Session Manager: agent messages and the port-forward channel"
    # No ec2messages: SSM Agent 3.3.40.0 and later use ssmmessages instead "whenever available",
    # and the AL2023 bastion ships a newer agent.
    # https://docs.aws.amazon.com/systems-manager/latest/userguide/setup-create-vpc.html
  }
}

module "vpc_endpoints" {
  source  = "terraform-aws-modules/vpc/aws//modules/vpc-endpoints"
  version = "6.9.0"

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  # Default false. One security group for all interface endpoints: HTTPS from inside the VPC.
  create_security_group      = true
  security_group_name_prefix = "${var.name}-vpc-endpoints-"
  security_group_description = "HTTPS from the VPC to the interface endpoints"
  security_group_rules = {
    ingress_https = {
      description = "HTTPS from the VPC"
      cidr_blocks = [module.vpc.vpc_cidr_block]
    }
  }

  endpoints = merge(
    {
      # Gateway endpoint (no hourly charge): ECR stores image layers in S3.
      s3 = {
        service         = "s3"
        service_type    = "Gateway"
        route_table_ids = module.vpc.private_route_table_ids
        tags            = { Name = "${var.name}-s3" }
      }
    },
    {
      for service, purpose in local.interface_endpoints : service => {
        service = service
        # Unset, the module passes null and the AWS provider defaults it to false. Private DNS
        # makes the normal regional hostnames (e.g. api.ecr.us-west-2.amazonaws.com) resolve to
        # the endpoint.
        private_dns_enabled = true
        tags                = { Name = "${var.name}-${service}", Purpose = purpose }
      }
    },
  )
}
