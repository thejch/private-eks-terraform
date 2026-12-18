# The top five alerts for a low-traffic, high-value Elixir monolith on EKS with RDS PostgreSQL.
# Priority 1 (critical) pages the on-call engineer at any hour: customers can't transact now.
# Priority 2 (high) goes to the team's alerts channel: something is degraded or about to break,
# with time to act. Why each was chosen: README.md in this directory.

locals {
  scope = "env:${var.env},service:${var.service}"
  tags  = ["env:${var.env}", "service:${var.service}", "team:sre", "managed-by:terraform"]
}

# 1. Critical. Can a customer reach the platform? Probed from outside every minute, so it works
# even when there's little real traffic to measure, which is when error-rate alerts go quiet.
resource "datadog_synthetics_test" "health" {
  name      = "[P1] ${var.service} health check failing"
  type      = "api"
  subtype   = "http"
  status    = "live"
  locations = ["aws:us-west-2", "aws:us-east-1", "aws:ca-central-1"]
  tags      = local.tags

  request_definition {
    method  = "GET"
    url     = var.health_check_url
    timeout = 10
  }

  assertion {
    type     = "statusCode"
    operator = "is"
    target   = "200"
  }

  assertion {
    type     = "responseTime"
    operator = "lessThan"
    target   = "2000"
  }

  options_list {
    tick_every = 60
    # Two locations failing for two minutes: one flaky probe location doesn't page anyone.
    min_location_failed  = 2
    min_failure_duration = 120
    retry {
      count    = 1
      interval = 10000
    }
    monitor_priority = 1
    monitor_options {
      renotify_interval = 30
    }
  }

  message = <<-EOT
    {{#is_alert}}${var.service} health check is failing from at least two locations. Customers
    probably can't reach the platform. Check the load balancer, the ${var.kube_deployment} pods and
    RDS. ${var.notify_page} ${var.notify_channel}{{/is_alert}}
    {{#is_recovery}}${var.service} health check recovered. ${var.notify_channel}{{/is_recovery}}
  EOT
}

# 2. Critical. Share of requests that fail with a server error. The ratio needs enough traffic
# to mean something, hence the 10-minute window; the synthetic check covers quiet periods.
resource "datadog_monitor" "api_error_rate" {
  name     = "[P1] ${var.service} 5xx error rate above 5%"
  type     = "query alert"
  priority = "1"
  tags     = local.tags

  query = "sum(last_10m):sum:trace.${var.apm_operation}.errors{${local.scope}}.as_count() / sum:trace.${var.apm_operation}.hits{${local.scope}}.as_count() > 0.05"

  monitor_thresholds {
    critical = 0.05
    warning  = 0.01
  }

  require_full_window = false
  notify_no_data      = false
  renotify_interval   = 30

  message = <<-EOT
    {{#is_alert}}{{value}} of ${var.service} requests are failing with 5xx. Check APM for the
    failing endpoints and recent deploys. ${var.notify_page} ${var.notify_channel}{{/is_alert}}
    {{#is_warning}}${var.service} 5xx rate is {{value}}. ${var.notify_channel}{{/is_warning}}
    {{#is_recovery}}${var.service} 5xx rate is back to normal. ${var.notify_channel}{{/is_recovery}}
  EOT
}

# 3. Critical. The app's Ecto pool can't hand out a database connection, so requests are being
# dropped: the failure in the "elevated error rates" investigation. A log monitor catches it
# whatever the cause (slow queries, a held transaction, the database itself) and names it.
resource "datadog_monitor" "db_pool_exhausted" {
  name     = "[P1] ${var.service} database connection pool exhausted"
  type     = "log alert"
  priority = "1"
  tags     = local.tags

  query = "logs(${jsonencode("${replace(local.scope, ",", " ")} \"DBConnection.ConnectionError\"")}).index(\"*\").rollup(\"count\").last(\"5m\") > 5"

  monitor_thresholds {
    critical = 5
    warning  = 0 # the comparator is >, so this warns on the first error
  }

  renotify_interval = 30

  message = <<-EOT
    {{#is_alert}}{{value}} DBConnection.ConnectionError logs in 5 minutes: ${var.service} can't get
    database connections and is dropping requests. Look for slow queries (APM, RDS Performance
    Insights), long transactions and the latest deploy. ${var.notify_page} ${var.notify_channel}{{/is_alert}}
    {{#is_warning}}${var.service} logged a DBConnection.ConnectionError. ${var.notify_channel}{{/is_warning}}
  EOT
}

# 4. High. Fewer web pods available than desired for 10 minutes: a crash loop, a stuck rollout or
# pods that can't be scheduled. Customers are still served by the rest, but with less headroom.
resource "datadog_monitor" "web_replicas_unavailable" {
  name     = "[P2] ${var.kube_deployment} has unavailable replicas"
  type     = "query alert"
  priority = "2"
  tags     = local.tags

  query = "min(last_10m):sum:kubernetes_state.deployment.replicas_desired{kube_namespace:${var.kube_namespace},kube_deployment:${var.kube_deployment}} - sum:kubernetes_state.deployment.replicas_available{kube_namespace:${var.kube_namespace},kube_deployment:${var.kube_deployment}} > 0"

  monitor_thresholds {
    critical = 0
  }

  notify_no_data    = true
  no_data_timeframe = 20

  message = <<-EOT
    {{#is_alert}}${var.kube_deployment} has had {{value}} unavailable replicas for 10 minutes.
    Check `kubectl -n ${var.kube_namespace} get pods` and the pod events. ${var.notify_channel}{{/is_alert}}
    {{#is_no_data}}No kube-state-metrics data for ${var.kube_deployment}: the Agent may be down. ${var.notify_channel}{{/is_no_data}}
  EOT
}

# 5. High. RDS free storage running out. A full volume stops all writes, so warn with days to
# spare. AWS integration metrics arrive late, hence the evaluation delay.
resource "datadog_monitor" "rds_free_storage" {
  name     = "[P2] ${var.rds_instance_id} free storage low"
  type     = "query alert"
  priority = "2"
  tags     = local.tags

  query = "min(last_30m):min:aws.rds.free_storage_space{dbinstanceidentifier:${var.rds_instance_id}} < 10737418240"

  monitor_thresholds {
    critical = 10737418240 # 10 GiB
    warning  = 21474836480 # 20 GiB
  }

  evaluation_delay = 900

  message = <<-EOT
    {{#is_alert}}${var.rds_instance_id} has {{value}} bytes free. Grow the volume or enable storage
    autoscaling before it fills. ${var.notify_page} ${var.notify_channel}{{/is_alert}}
    {{#is_warning}}${var.rds_instance_id} is down to {{value}} bytes free. ${var.notify_channel}{{/is_warning}}
  EOT
}
