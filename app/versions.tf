terraform {
  required_version = ">= 1.9"

  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 3.6"
    }
  }
}

# Cluster details come from the infra/ root's state (local backend, same checkout).
data "terraform_remote_state" "infra" {
  backend = "local"
  config = {
    path = "${path.module}/../infra/terraform.tfstate"
  }
}

locals {
  infra = data.terraform_remote_state.infra.outputs
}

# The API endpoint is private, so Terraform talks to it through the SSM tunnel on
# 127.0.0.1:8443 (README step 3). tls_server_name makes TLS check the certificate against the
# cluster's real hostname, so verification still happens. The tunnel must be open for plan,
# apply and destroy in this root.
# https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs#argument-reference
provider "kubernetes" {
  host                   = var.api_server_url
  tls_server_name        = local.infra.cluster_endpoint_host
  cluster_ca_certificate = base64decode(local.infra.cluster_certificate_authority_data)

  # A short-lived token from the operator's own AWS credentials, fetched on each run.
  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--cluster-name", local.infra.cluster_name, "--region", local.infra.region]
  }
}
