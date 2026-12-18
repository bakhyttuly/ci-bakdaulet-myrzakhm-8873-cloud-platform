data "aws_region" "monitoring" {}

resource "aws_cloudwatch_dashboard" "main" {
  dashboard_name = "${var.resource_prefix}-overview"

  dashboard_body = jsonencode({
    widgets = [
      {
        type = "metric", x = 0, y = 0, width = 12, height = 6
        properties = {
          title  = "ALB requests and 5xx per minute"
          region = data.aws_region.monitoring.name
          stat   = "Sum"
          period = 60
          metrics = [
            ["AWS/ApplicationELB", "RequestCount", "LoadBalancer", aws_lb.main.arn_suffix],
            [".", "HTTPCode_Target_5XX_Count", ".", "."],
            [".", "HTTPCode_Target_2XX_Count", ".", "."],
          ]
        }
      },
      {
        type = "metric", x = 12, y = 0, width = 12, height = 6
        properties = {
          title  = "ALB target response time and healthy hosts"
          region = data.aws_region.monitoring.name
          period = 60
          metrics = [
            ["AWS/ApplicationELB", "TargetResponseTime", "LoadBalancer", aws_lb.main.arn_suffix, { stat = "Average" }],
            [".", "HealthyHostCount", "TargetGroup", aws_lb_target_group.app.arn_suffix, "LoadBalancer", aws_lb.main.arn_suffix, { stat = "Minimum", yAxis = "right" }],
          ]
        }
      },
      {
        type = "metric", x = 0, y = 6, width = 12, height = 6
        properties = {
          title  = "k3s nodes (pods run here): CPU %"
          region = data.aws_region.monitoring.name
          stat   = "Average"
          period = 300
          metrics = [
            ["AWS/EC2", "CPUUtilization", "InstanceId", aws_instance.k3s_server.id, { label = "k3s-server" }],
            ["AWS/EC2", "CPUUtilization", "InstanceId", aws_instance.k3s_worker[0].id, { label = "worker-1" }],
            ["AWS/EC2", "CPUUtilization", "InstanceId", aws_instance.k3s_worker[1].id, { label = "worker-2" }],
          ]
          annotations = { horizontal = [{ label = "alert 70%", value = 70 }] }
        }
      },
      {
        type = "metric", x = 12, y = 6, width = 12, height = 6
        properties = {
          title  = "Databases: CPU %"
          region = data.aws_region.monitoring.name
          stat   = "Average"
          period = 300
          metrics = [
            ["AWS/EC2", "CPUUtilization", "InstanceId", aws_instance.postgres.id, { label = "postgres" }],
            ["AWS/EC2", "CPUUtilization", "InstanceId", aws_instance.clickhouse.id, { label = "clickhouse" }],
          ]
          annotations = { horizontal = [{ label = "alert 70%", value = 70 }] }
        }
      },
    ]
  })
}