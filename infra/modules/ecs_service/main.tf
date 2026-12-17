# -----------------------------------------------------------------------------
# Módulo ecs_service — tudo o que é "por serviço" na camada de computação e de
# balanceamento: log group, papéis IAM, SG, target group + regra de listener no
# ALB, definição de tarefa Fargate e serviço ECS. O autoscaling está em
# autoscaling.tf (mesmo módulo).
# -----------------------------------------------------------------------------

data "aws_region" "current" {}

locals {
  full = "${var.name_prefix}-${var.name}"

  # Cada valor de `secrets` é "arn-do-segredo" ou "arn-do-segredo:chave-json::".
  # O ARN de um segredo tem 7 campos separados por ":" (arn:aws:secretsmanager:região:conta:secret:nome).
  exec_secret_arns = distinct([for v in values(var.secrets) : join(":", slice(split(":", v), 0, 7))])
}

# ---------------------------------------------------------------------- logs ---

resource "aws_cloudwatch_log_group" "this" {
  name              = "/ecs/${var.name_prefix}/${var.name}"
  retention_in_days = var.log_retention_days
  kms_key_id        = var.kms_key_arn
}

# ----------------------------------------------------------------------- IAM ---

data "aws_iam_policy_document" "ecs_tasks_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

# Papel de EXECUÇÃO: usado pelo agente do ECS para puxar a imagem, gravar logs e
# injetar os segredos nas variáveis de ambiente. Só lê os segredos deste serviço.
resource "aws_iam_role" "execution" {
  name               = "${local.full}-exec"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
}

resource "aws_iam_role_policy_attachment" "execution_managed" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

data "aws_iam_policy_document" "execution_secrets" {
  statement {
    sid       = "ReadOwnSecrets"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = local.exec_secret_arns
  }

  statement {
    sid       = "DecryptSecrets"
    actions   = ["kms:Decrypt"]
    resources = [var.kms_key_arn]
  }
}

resource "aws_iam_role_policy" "execution_secrets" {
  name   = "read-own-secrets"
  role   = aws_iam_role.execution.id
  policy = data.aws_iam_policy_document.execution_secrets.json
}

# Papel da TAREFA: credenciais da aplicação em runtime (ex.: S3 presigned URLs).
# Sem permissões por padrão; o módulo raiz anexa só o que o serviço precisa.
resource "aws_iam_role" "task" {
  name               = "${local.full}-task"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
}

resource "aws_iam_role_policy" "task" {
  count = var.attach_task_policy ? 1 : 0

  name   = "service-permissions"
  role   = aws_iam_role.task.id
  policy = var.task_policy_json
}

# ------------------------------------------------------------ security group ---

resource "aws_security_group" "service" {
  name        = "${local.full}-svc"
  description = "Tarefas ECS de ${var.name}"
  vpc_id      = var.vpc_id

  tags = { Name = "${local.full}-svc" }
}

# Entrada: somente do ALB que balanceia este serviço, na porta do contêiner.
resource "aws_vpc_security_group_ingress_rule" "from_alb" {
  security_group_id            = aws_security_group.service.id
  referenced_security_group_id = var.alb_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = var.container_port
  to_port                      = var.container_port
  description                  = "ALB -> ${var.name}"
}

# Saída à internet apenas nas portas necessárias:
#   443 : Banco do Brasil (mTLS), Google APIs (Drive), ECR, Secrets Manager, S3, CloudWatch
#   587 : SMTP com STARTTLS (BFF)      465 : SMTP SSL
# (Chamadas entre serviços e ao banco têm regras próprias no módulo raiz.)
resource "aws_vpc_security_group_egress_rule" "internet" {
  for_each = toset(["443", "587", "465"])

  security_group_id = aws_security_group.service.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = tonumber(each.value)
  to_port           = tonumber(each.value)
  description       = "Saida TCP ${each.value}"
}

# ------------------------------------------------- balanceamento (por serviço) ---

resource "aws_lb_target_group" "this" {
  name_prefix = "${var.short_code}-"
  vpc_id      = var.vpc_id
  port        = var.container_port
  protocol    = "HTTP"
  target_type = "ip"

  # Drenagem: instâncias que saem (scale-in/deploy) terminam as requisições em
  # curso. Importante para o fluxo de inscrição (cobrança BB -> grava inscrição).
  deregistration_delay = tostring(var.deregistration_delay_seconds)

  # Rampa: tarefa nova recebe tráfego gradualmente (JIT da JVM, pools de conexão
  # e caches frios) em vez de 1/N das requisições de uma vez.
  slow_start = var.slow_start_seconds

  health_check {
    enabled             = true
    path                = var.health_check_path
    matcher             = var.health_check_matcher
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }

  tags = { Name = "${local.full}" }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_lb_listener_rule" "this" {
  listener_arn = var.listener_arn
  priority     = var.listener_priority

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.this.arn
  }

  condition {
    host_header {
      values = [var.host_header]
    }
  }
}

# --------------------------------------------------------------------- tarefa ---

resource "aws_ecs_task_definition" "this" {
  family                   = local.full
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.cpu
  memory                   = var.memory
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = var.cpu_architecture
  }

  container_definitions = jsonencode([
    {
      name      = var.name
      image     = var.image
      essential = true

      portMappings = [{ containerPort = var.container_port, protocol = "tcp" }]

      environment = [for k in sort(keys(var.environment)) : { name = k, value = var.environment[k] }]
      secrets     = [for k in sort(keys(var.secrets)) : { name = k, valueFrom = var.secrets[k] }]

      # Máximo permitido no Fargate. Com o deregistration_delay do target group,
      # dá tempo de concluir requisições em andamento antes do SIGKILL.
      stopTimeout = 120

      linuxParameters = { initProcessEnabled = true } # reaper de processos zumbis (PID 1)

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.this.name
          "awslogs-region"        = data.aws_region.current.region
          "awslogs-stream-prefix" = "ecs"
        }
      }
    }
  ])
}

# -------------------------------------------------------------------- serviço ---

resource "aws_ecs_service" "this" {
  name            = var.name
  cluster         = var.cluster_arn
  task_definition = aws_ecs_task_definition.this.arn
  desired_count   = var.min_capacity

  # FARGATE garante a capacidade-base (mínimo fora de janela); o excedente do
  # autoscaling pode usar FARGATE_SPOT conforme spot_weight (0 = nunca usa Spot).
  capacity_provider_strategy {
    capacity_provider = "FARGATE"
    base              = var.base_min_capacity
    weight            = 100 - var.spot_weight
  }

  dynamic "capacity_provider_strategy" {
    for_each = var.spot_weight > 0 ? [1] : []
    content {
      capacity_provider = "FARGATE_SPOT"
      weight            = var.spot_weight
    }
  }

  network_configuration {
    subnets          = var.subnet_ids
    security_groups  = [aws_security_group.service.id]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.this.arn
    container_name   = var.name
    container_port   = var.container_port
  }

  health_check_grace_period_seconds = var.health_check_grace_seconds

  # Deploy sem perda de capacidade: sobe tarefas novas antes de retirar as antigas.
  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200
  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  availability_zone_rebalancing = "ENABLED"
  enable_ecs_managed_tags       = true
  propagate_tags                = "SERVICE"

  depends_on = [aws_lb_listener_rule.this]

  lifecycle {
    # A contagem passa a ser controlada pelo Application Auto Scaling.
    ignore_changes = [desired_count]
  }
}
