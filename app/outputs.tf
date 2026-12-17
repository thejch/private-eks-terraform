output "image" {
  description = "The image the hello pods run."
  value       = local.infra.app_image
}

output "port_forward_command" {
  description = "Reach the ClusterIP Service from your machine (with the SSM tunnel open)."
  value       = "kubectl -n ${kubernetes_service_v1.hello.metadata[0].namespace} port-forward svc/${kubernetes_service_v1.hello.metadata[0].name} 8080:80"
}
