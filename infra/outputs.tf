output "region" {
  description = "AWS region."
  value       = var.region
}

output "vpc_id" {
  description = "VPC ID, for the no-internet-gateway check in the README."
  value       = module.vpc.vpc_id
}

output "cluster_name" {
  description = "EKS cluster name."
  value       = module.eks.cluster_name
}

output "cluster_arn" {
  description = "EKS cluster ARN (also the cluster's name in the kubeconfig)."
  value       = module.eks.cluster_arn
}

output "cluster_endpoint_host" {
  description = "Private API endpoint hostname: the tunnel target and the TLS server name."
  value       = trimprefix(module.eks.cluster_endpoint, "https://")
}

output "cluster_certificate_authority_data" {
  description = "Base64 cluster CA certificate, for the app/ root's Kubernetes provider."
  value       = module.eks.cluster_certificate_authority_data
}

output "bastion_instance_id" {
  description = "SSM bastion instance ID, the target of the port-forward session."
  value       = aws_instance.bastion.id
}

output "ecr_registry" {
  description = "Private ECR registry hostname."
  value       = local.ecr_registry
}

output "app_image" {
  description = "The hello image as pulled through the cache rule."
  value       = "${local.ecr_registry}/${aws_ecr_pull_through_cache_rule.ecr_public.ecr_repository_prefix}/${var.app_upstream_image}"
}

output "alarm_topic_arn" {
  description = "SNS topic the CloudWatch alarms notify."
  value       = aws_sns_topic.alarms.arn
}
