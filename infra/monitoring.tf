# -----------------------------------------------------------------------------
# Alarmes operacionais
#
# Os alarmes de AUTOSCALING (surto) ficam no módulo ecs_service. Aqui ficam os
# alarmes para pessoas: erro, instabilidade, latência e saturação do banco.
# Os limiares são PREMISSAS (P5 em variables.tf): ajuste após medir a linha de base.
# -----------------------------------------------------------------------------

resource "aws_sns_topic" "alarms" {
  name = "${local.name_prefix}-alarmes"
}

resource "aws_sns_topic_subscription" "alarm_email" {
  count = var.alarm_email != null ? 1 : 0

  topic_arn = aws_sns_topic.alarms.arn
  protocol  = "email"
  endpoint  = var.alarm_email
}

locals {
  monitored_targets = {
    "frontend-candidate" = { target_group = module.frontend_candidate.target_group_arn_suffix, load_balancer = aws_lb.public.arn_suffix }
    "frontend-admin"     = { target_group = module.frontend_admin.target_group_arn_suffix, load_balancer = aws_lb.public.arn_suffix }
    "bff"                = { target_group = module.bff.target_group_arn_suffix, load_balancer = aws_lb.internal.arn_suffix }
    "backend-candidate"  = { target_group = module.backend_candidate.target_group_arn_suffix, load_balancer = aws_lb.internal.arn_suffix }
    "backend-admin"      = { target_group = module.backend_admin.target_group_arn_suffix, load_balancer = aws_lb.internal.arn_suffix }
  }

  monitored_databases = {
    "backend-candidate" = { cluster = module.backend_candidate_db.cluster_id, max_acu = module.backend_candidate_db.max_acu }
    "backend-admin"     = { cluster = module.backend_admin_db.cluster_id, max_acu = module.backend_admin_db.max_acu }
  }
}

resource "aws_cloudwatch_metric_alarm" "target_5xx" {
  for_each = local.monitored_targets

  alarm_name          = "${local.name_prefix}-${each.key}-5xx"
  alarm_description   = "${each.key}: >= ${var.alarm_5xx_per_minute} respostas 5xx/min em 3 de 5 minutos."
  namespace           = "AWS/ApplicationELB"
  metric_name         = "HTTPCode_Target_5XX_Count"
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = 5
  datapoints_to_alarm = 3
  threshold           = var.alarm_5xx_per_minute
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"

  dimensions = {
    TargetGroup  = each.value.target_group
    LoadBalancer = each.value.load_balancer
  }

  alarm_actions = [aws_sns_topic.alarms.arn]
  ok_actions    = [aws_sns_topic.alarms.arn]
}

resource "aws_cloudwatch_metric_alarm" "target_unhealthy" {
  for_each = local.monitored_targets

  alarm_name          = "${local.name_prefix}-${each.key}-unhealthy"
  alarm_description   = "${each.key}: ha tarefa(s) reprovada(s) no health check por 5 minutos seguidos."
  namespace           = "AWS/ApplicationELB"
  metric_name         = "UnHealthyHostCount"
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 5
  datapoints_to_alarm = 5
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"

  dimensions = {
    TargetGroup  = each.value.target_group
    LoadBalancer = each.value.load_balancer
  }

  alarm_actions = [aws_sns_topic.alarms.arn]
  ok_actions    = [aws_sns_topic.alarms.arn]
}

resource "aws_cloudwatch_metric_alarm" "target_latency" {
  for_each = local.monitored_targets

  alarm_name          = "${local.name_prefix}-${each.key}-latencia-p95"
  alarm_description   = "${each.key}: p95 do tempo de resposta > ${var.alarm_p95_latency_seconds}s por 5 minutos."
  namespace           = "AWS/ApplicationELB"
  metric_name         = "TargetResponseTime"
  extended_statistic  = "p95"
  period              = 60
  evaluation_periods  = 5
  datapoints_to_alarm = 5
  threshold           = var.alarm_p95_latency_seconds
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  dimensions = {
    TargetGroup  = each.value.target_group
    LoadBalancer = each.value.load_balancer
  }

  alarm_actions = [aws_sns_topic.alarms.arn]
  ok_actions    = [aws_sns_topic.alarms.arn]
}

# Banco perto do teto de ACU por 15 minutos = é hora de subir max_acu (ou investigar consulta lenta).
resource "aws_cloudwatch_metric_alarm" "db_capacity_ceiling" {
  for_each = local.monitored_databases

  alarm_name          = "${local.name_prefix}-${each.key}-db-perto-do-teto"
  alarm_description   = "Aurora ${each.key} acima de 90% do teto de ACU por 15 minutos."
  namespace           = "AWS/RDS"
  metric_name         = "ServerlessDatabaseCapacity"
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 3
  datapoints_to_alarm = 3
  threshold           = each.value.max_acu * 0.9
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"

  dimensions = {
    DBClusterIdentifier = each.value.cluster
  }

  alarm_actions = [aws_sns_topic.alarms.arn]
  ok_actions    = [aws_sns_topic.alarms.arn]
}
