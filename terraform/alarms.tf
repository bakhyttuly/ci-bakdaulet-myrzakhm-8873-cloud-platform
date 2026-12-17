resource "aws_sns_topic" "alerts" {
  name = "${var.resource_prefix}-alerts"
  tags = { Project = var.resource_prefix }
}

locals {
  cpu_targets = merge(
    { "k3s-server" = aws_instance.k3s_server.id },
    { for i, w in aws_instance.k3s_worker : "k3s-worker-${i + 1}" => w.id },
    { "postgres" = aws_instance.postgres.id },
    { "clickhouse" = aws_instance.clickhouse.id },
  )
}

resource "aws_cloudwatch_metric_alarm" "cpu_high" {
  for_each            = local.cpu_targets
  alarm_name          = "${var.resource_prefix}-cpu-high-${each.key}"
  alarm_description   = "CPU > 70% on ${each.key}"
  namespace           = "AWS/EC2"
  metric_name         = "CPUUtilization"
  dimensions          = { InstanceId = each.value }
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 1
  threshold           = 70
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
  tags                = { Project = var.resource_prefix }
}

resource "aws_cloudwatch_metric_alarm" "alb_5xx" {
  alarm_name          = "${var.resource_prefix}-alb-5xx-high"
  alarm_description   = "More than 10 5xx responses per minute"
  namespace           = "AWS/ApplicationELB"
  metric_name         = "HTTPCode_Target_5XX_Count"
  dimensions          = { LoadBalancer = aws_lb.main.arn_suffix }
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = 1
  threshold           = 10
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
  tags                = { Project = var.resource_prefix }
}
