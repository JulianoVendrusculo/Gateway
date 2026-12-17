# -----------------------------------------------------------------------------
# Autoscaling horizontal do serviço — estratégia em 4 camadas
#
#  1) PISO (min_capacity): capacidade mínima fora das janelas. >= 2 nos serviços
#     do caminho do candidato para sobreviver à perda de uma zona.
#
#  2) PRÉ-AQUECIMENTO AGENDADO (janelas de inscrição): `prewarm_minutes` antes da
#     abertura o piso sobe para `window_min_capacity`; `release_delay_minutes`
#     depois do encerramento ele volta ao piso base. Motivo: o autoscaling reativo
#     leva alguns minutos (ver abaixo) e o pico de abertura/encerramento é quase
#     instantâneo. As janelas vêm do calendário do edital (variável
#     `registration_windows`) — a documentação NÃO prevê agendador automático
#     (M3-04 reescrito para "manual"), então o calendário é informado por quem opera.
#
#  3) REATIVO (target tracking, sempre ativo): mantém a utilização-alvo.
#       - ALBRequestCountPerTarget : métrica que reflete a demanda real por serviço
#       - CPU média                 : protege contra requisições "pesadas"
#     Escala para FORA rápido (cooldown curto) e para DENTRO devagar (cooldown
#     longo) para não devolver capacidade em vales curtos dentro do pico.
#
#  4) SURTO (step scaling, só scale-out): alarmes de 1 minuto (CPU >= limite ou
#     requisições/alvo >= 1,5x a meta) somam +50% de uma vez. O target tracking
#     sozinho precisa de 3 amostras de 1 min ("3 de 3") antes de agir; o surto
#     encurta a reação nos picos abruptos.
#
# TEMPO DE REAÇÃO ESTIMADO (premissa; validar com teste de carga):
#   detecção (1-3 min) + provisionamento Fargate/pull da imagem (~1 min) +
#   inicialização (Spring Boot ~60-90 s; Next.js/FastAPI ~15-30 s) + 2 health
#   checks de 15 s + slow_start  =>  ~3-4 min (Next/FastAPI) a ~5-6 min (Spring).
#   Por isso o pré-aquecimento agendado é obrigatório para picos conhecidos.
#
# REDUÇÃO: target tracking exige ~15 min abaixo de 90% da meta antes de reduzir
#   e `scale_in_cooldown` (padrão 15 min) entre reduções. A drenagem do ALB
#   (deregistration_delay) e o stopTimeout terminam as requisições em curso.
# -----------------------------------------------------------------------------

locals {
  resource_id = "service/${var.cluster_name}/${aws_ecs_service.this.name}"
  # Rótulo exigido pela métrica predefinida ALBRequestCountPerTarget.
  alb_label = "${var.alb_arn_suffix}/${aws_lb_target_group.this.arn_suffix}"
}

resource "aws_appautoscaling_target" "this" {
  service_namespace  = "ecs"
  scalable_dimension = "ecs:service:DesiredCount"
  resource_id        = local.resource_id

  # `min_capacity` é o piso EFETIVO no momento do plano (janela ativa ou base).
  # As ações agendadas abaixo o alteram nos horários das janelas; um `apply`
  # feito durante a janela recalcula o mesmo valor (ver local.window_active_now
  # no módulo raiz), então não há briga entre o Terraform e o agendamento.
  min_capacity = var.min_capacity
  max_capacity = var.max_capacity
}

# ----------------------------------------------------- 2) janelas agendadas ---

resource "aws_appautoscaling_scheduled_action" "window_up" {
  for_each = { for k, w in var.windows : k => w if w.up_at != null }

  name               = "${local.full}-${each.key}-prewarm"
  service_namespace  = aws_appautoscaling_target.this.service_namespace
  resource_id        = aws_appautoscaling_target.this.resource_id
  scalable_dimension = aws_appautoscaling_target.this.scalable_dimension
  schedule           = each.value.up_at
  timezone           = "UTC"

  scalable_target_action {
    min_capacity = var.window_min_capacity
    max_capacity = max(var.max_capacity, var.window_min_capacity)
  }
}

resource "aws_appautoscaling_scheduled_action" "window_down" {
  for_each = var.windows

  name               = "${local.full}-${each.key}-release"
  service_namespace  = aws_appautoscaling_target.this.service_namespace
  resource_id        = aws_appautoscaling_target.this.resource_id
  scalable_dimension = aws_appautoscaling_target.this.scalable_dimension
  schedule           = each.value.down_at
  timezone           = "UTC"

  # Só devolve o PISO; o target tracking reduz a contagem real gradualmente.
  scalable_target_action {
    min_capacity = var.base_min_capacity
    max_capacity = var.max_capacity
  }
}

# ---------------------------------------------------- 3) target tracking ---

resource "aws_appautoscaling_policy" "requests" {
  name               = "${local.full}-requests-per-target"
  policy_type        = "TargetTrackingScaling"
  service_namespace  = aws_appautoscaling_target.this.service_namespace
  resource_id        = aws_appautoscaling_target.this.resource_id
  scalable_dimension = aws_appautoscaling_target.this.scalable_dimension

  target_tracking_scaling_policy_configuration {
    target_value       = var.requests_per_target
    scale_out_cooldown = var.scale_out_cooldown
    scale_in_cooldown  = var.scale_in_cooldown

    predefined_metric_specification {
      predefined_metric_type = "ALBRequestCountPerTarget"
      resource_label         = local.alb_label
    }
  }

  depends_on = [aws_lb_listener_rule.this]
}

resource "aws_appautoscaling_policy" "cpu" {
  name               = "${local.full}-cpu"
  policy_type        = "TargetTrackingScaling"
  service_namespace  = aws_appautoscaling_target.this.service_namespace
  resource_id        = aws_appautoscaling_target.this.resource_id
  scalable_dimension = aws_appautoscaling_target.this.scalable_dimension

  target_tracking_scaling_policy_configuration {
    target_value       = var.cpu_target
    scale_out_cooldown = var.scale_out_cooldown
    scale_in_cooldown  = var.scale_in_cooldown

    predefined_metric_specification {
      predefined_metric_type = "ECSServiceAverageCPUUtilization"
    }
  }
}

# ------------------------------------------------------- 4) surto (+50%) ---

resource "aws_appautoscaling_policy" "surge" {
  name               = "${local.full}-surge"
  policy_type        = "StepScaling"
  service_namespace  = aws_appautoscaling_target.this.service_namespace
  resource_id        = aws_appautoscaling_target.this.resource_id
  scalable_dimension = aws_appautoscaling_target.this.scalable_dimension

  step_scaling_policy_configuration {
    adjustment_type          = "PercentChangeInCapacity"
    metric_aggregation_type  = "Maximum"
    cooldown                 = 120
    min_adjustment_magnitude = 2

    step_adjustment {
      metric_interval_lower_bound = 0
      scaling_adjustment          = 50
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "surge_cpu" {
  alarm_name          = "${local.full}-surge-cpu"
  alarm_description   = "CPU >= ${var.surge_cpu_threshold}% em 1 min: soma +50% de tarefas (surto)."
  namespace           = "AWS/ECS"
  metric_name         = "CPUUtilization"
  statistic           = "Average"
  period              = 60
  evaluation_periods  = 1
  datapoints_to_alarm = 1
  threshold           = var.surge_cpu_threshold
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"

  dimensions = {
    ClusterName = var.cluster_name
    ServiceName = aws_ecs_service.this.name
  }

  alarm_actions = [aws_appautoscaling_policy.surge.arn]
}

resource "aws_cloudwatch_metric_alarm" "surge_requests" {
  alarm_name          = "${local.full}-surge-requests"
  alarm_description   = "Requisicoes por alvo >= 1,5x a meta em 1 min: soma +50% de tarefas (surto)."
  namespace           = "AWS/ApplicationELB"
  metric_name         = "RequestCountPerTarget"
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = 1
  datapoints_to_alarm = 1
  threshold           = var.requests_per_target * 1.5
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"

  dimensions = {
    TargetGroup  = aws_lb_target_group.this.arn_suffix
    LoadBalancer = var.alb_arn_suffix
  }

  alarm_actions = [aws_appautoscaling_policy.surge.arn]
}
