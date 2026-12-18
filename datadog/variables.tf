variable "datadog_api_url" {
  description = "Datadog API URL for the organization's site (US1 here)."
  type        = string
  default     = "https://api.datadoghq.com/"
}

variable "env" {
  description = "Datadog env tag."
  type        = string
  default     = "production"
}

variable "service" {
  description = "Datadog service tag of the Elixir monolith."
  type        = string
  default     = "platform"
}

variable "apm_operation" {
  description = "Root span name of the monolith's HTTP requests. OpenTelemetry through the Datadog Agent reports http.server.request; with the spandex_phoenix tracer it would be phoenix.request."
  type        = string
  default     = "http.server.request"
}

variable "health_check_url" {
  description = "Public health check that goes through the load balancer and the app to the database."
  type        = string
  default     = "https://api.example.com/health"
}

variable "kube_namespace" {
  description = "Namespace of the monolith's Deployment."
  type        = string
  default     = "platform"
}

variable "kube_deployment" {
  description = "Name of the monolith's Deployment."
  type        = string
  default     = "platform-web"
}

variable "rds_instance_id" {
  description = "RDS DB instance identifier of the primary PostgreSQL database."
  type        = string
  default     = "platform-production"
}

variable "notify_page" {
  description = "Datadog handle that pages the on-call engineer."
  type        = string
  default     = "@pagerduty-platform-oncall"
}

variable "notify_channel" {
  description = "Datadog handle for the team's alerts channel."
  type        = string
  default     = "@slack-platform-alerts"
}
