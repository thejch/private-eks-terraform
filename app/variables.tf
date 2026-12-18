variable "api_server_url" {
  description = "Local end of the SSM port-forward to the private EKS API endpoint."
  type        = string
  default     = "https://127.0.0.1:8443"
}

variable "replicas" {
  description = "Number of hello pods."
  type        = number
  default     = 2
}
