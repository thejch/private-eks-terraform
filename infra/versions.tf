terraform {
  required_version = ">= 1.9"

  required_providers {
    aws = {
      source = "hashicorp/aws"
      # The EKS module v21.30.2 needs 6.59 or later.
      version = "~> 6.59"
    }
  }

  # State stays local for a take-home; see the README for what a team setup would use.
}

provider "aws" {
  region = var.region

  # Refuse to run against any other account, so a shell left on the wrong AWS_PROFILE fails
  # at plan time instead of building in the wrong place. Set in terraform.tfvars (git-ignored).
  allowed_account_ids = var.allowed_account_ids

  default_tags {
    tags = {
      Project   = var.name
      ManagedBy = "terraform"
    }
  }
}
