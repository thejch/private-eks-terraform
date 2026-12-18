# Basic observability, all in CloudWatch:
# - EKS control-plane logs (eks.tf, enabled_log_types) in /aws/eks/<cluster>/cluster
# - Container Insights metrics and container logs from the amazon-cloudwatch-observability add-on
# - two alarms on the things that would take the hello service down

# The add-on writes to these four log groups. Creating them here sets a retention period
# (the add-on would create them with none) and lets destroy remove them.
# https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/Container-Insights-setup-logs-FluentBit.html
resource "aws_cloudwatch_log_group" "container_insights" {
  for_each = toset(["application", "dataplane", "host", "performance"])

  name              = "/aws/containerinsights/${var.name}/${each.key}"
  retention_in_days = 7
}

# EKS Pod Identity role for the add-on's cloudwatch-agent service account (the agent and
# Fluent Bit both run as it).
data "aws_iam_policy_document" "pod_identity_assume" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "cloudwatch_agent" {
  name_prefix        = "${var.name}-cloudwatch-agent-"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_assume.json
}

resource "aws_iam_role_policy_attachment" "cloudwatch_agent" {
  role       = aws_iam_role.cloudwatch_agent.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/CloudWatchAgentServerPolicy"
}

# Alarm notifications: an SNS topic, with an email subscription when alarm_email is set.
# AWS emails a confirmation link after apply; nothing is delivered until it's clicked.
# In a real setup the topic would feed the on-call tool instead.
#
# Not encrypted: CloudWatch alarms can't publish to a topic encrypted with the AWS managed SNS
# key, and a customer managed key isn't worth it for alarm text.
# https://docs.aws.amazon.com/sns/latest/dg/sns-key-management.html#compatibility-with-aws-services
resource "aws_sns_topic" "alarms" {
  name = "${var.name}-alarms"
}

resource "aws_sns_topic_subscription" "alarm_email" {
  count = var.alarm_email == null ? 0 : 1

  topic_arn = aws_sns_topic.alarms.arn
  protocol  = "email"
  endpoint  = var.alarm_email
}

# Fewer nodes than asked for: a node failed or was replaced and its pods are being rescheduled.
# Missing data counts as breaching, since it means the agent (or the cluster) stopped reporting.
# https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/Container-Insights-metrics-EKS.html
resource "aws_cloudwatch_metric_alarm" "node_count" {
  alarm_name        = "${var.name}-node-count-low"
  alarm_description = "Fewer than ${var.node_count} worker nodes in ${var.name} for 10 minutes."

  namespace   = "ContainerInsights"
  metric_name = "cluster_node_count"
  dimensions  = { ClusterName = module.eks.cluster_name }
  statistic   = "Minimum"
  period      = 300

  comparison_operator = "LessThanThreshold"
  threshold           = var.node_count
  evaluation_periods  = 2
  treat_missing_data  = "breaching"

  alarm_actions = [aws_sns_topic.alarms.arn]
  ok_actions    = [aws_sns_topic.alarms.arn]
}

# A hello container restarted: crashes, OOM kills or failed liveness probes.
# pod_number_of_container_restarts is a running total per pod, so alarm on its increase.
# PodName is the workload's name (the Deployment, "hello"), not the generated pod name, so both
# replicas report into one series. Maximum, not Sum: Sum adds up every sample in the period, so
# once a pod had restarted, a period with one sample more than the last would look like a new
# restart. The trade-off: a restart in the pod with the lower count is missed until it overtakes.
resource "aws_cloudwatch_metric_alarm" "hello_restarts" {
  alarm_name        = "${var.name}-hello-container-restarts"
  alarm_description = "A container in the hello Deployment restarted in the last 5 minutes."

  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  evaluation_periods  = 1
  # No data means no hello pods are reporting; the node alarm and the rollout cover that.
  treat_missing_data = "notBreaching"

  alarm_actions = [aws_sns_topic.alarms.arn]
  ok_actions    = [aws_sns_topic.alarms.arn]

  metric_query {
    id          = "restarts"
    expression  = "DIFF(total)"
    label       = "Container restarts in the period"
    return_data = true
  }

  metric_query {
    id = "total"
    metric {
      namespace   = "ContainerInsights"
      metric_name = "pod_number_of_container_restarts"
      dimensions = {
        ClusterName = module.eks.cluster_name
        Namespace   = "hello"
        PodName     = "hello"
      }
      stat   = "Maximum"
      period = 300
    }
  }
}
