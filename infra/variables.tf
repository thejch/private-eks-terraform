variable "region" {
  description = "AWS region to deploy into."
  type        = string
  default     = "us-west-2"
}

variable "allowed_account_ids" {
  description = "The only AWS account IDs this configuration may run against."
  type        = list(string)
}

variable "name" {
  description = "Name for the VPC, the cluster and the resources around them."
  type        = string
  default     = "private-eks"
}

variable "kubernetes_version" {
  description = "EKS Kubernetes version."
  type        = string
  default     = "1.37"
}

variable "vpc_cidr" {
  description = "CIDR block for the VPC."
  type        = string
  default     = "10.0.0.0/16"
}

variable "node_count" {
  description = "Number of worker nodes. The node-count alarm fires below this."
  type        = number
  default     = 2
}

variable "app_upstream_image" {
  description = "The hello app's image on Amazon ECR Public (public.ecr.aws/<this>), pulled through the cache rule."
  type        = string
  default     = "docker/library/nginx:1.30.9"
}

variable "alarm_email" {
  description = "Email address for CloudWatch alarm notifications. Null creates the topic without a subscription."
  type        = string
  default     = null
}
