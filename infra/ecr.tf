data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  account_id   = data.aws_caller_identity.current.account_id
  ecr_registry = "${local.account_id}.dkr.ecr.${var.region}.amazonaws.com"
  cache_prefix = "ecr-public"
}

# Pulls of <account>.dkr.ecr.<region>.amazonaws.com/ecr-public/<repo>:<tag> are served from a
# private repository that ECR creates and fills from public.ecr.aws on AWS's side. The nodes
# only ever talk to the private registry, through the VPC endpoints.
# Amazon ECR Public needs no upstream credentials.
# https://docs.aws.amazon.com/AmazonECR/latest/userguide/pull-through-cache.html
resource "aws_ecr_pull_through_cache_rule" "ecr_public" {
  ecr_repository_prefix = local.cache_prefix
  upstream_registry_url = "public.ecr.aws"
}

# The EKS module attaches AmazonEC2ContainerRegistryReadOnly to the node role, which can pull
# but can't create the cached repository or import an image into it. The first pull of a new
# image through the cache needs both; without them it fails with AccessDenied.
# https://docs.aws.amazon.com/AmazonECR/latest/userguide/pull-through-cache-iam.html
data "aws_iam_policy_document" "ecr_pull_through_cache" {
  statement {
    sid = "PullThroughCacheImport"
    actions = [
      "ecr:CreateRepository",
      "ecr:BatchImportUpstreamImage",
    ]
    resources = [
      "arn:${data.aws_partition.current.partition}:ecr:${var.region}:${local.account_id}:repository/${local.cache_prefix}/*",
    ]
  }
}

resource "aws_iam_policy" "ecr_pull_through_cache" {
  name_prefix = "${var.name}-ecr-pull-through-cache-"
  description = "Lets EKS nodes create and fill ECR pull-through cache repositories under ${local.cache_prefix}/"
  policy      = data.aws_iam_policy_document.ecr_pull_through_cache.json
}
