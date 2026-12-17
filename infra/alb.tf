# -----------------------------------------------------------------------------
# Balanceamento de carga
#
#   ALB PÚBLICO  (internet)  -> frontend-candidate (8010) e frontend-admin (8011),
#                               roteados por HOST.
#   ALB INTERNO  (só na VPC) -> bff (8080), backend-candidate (8081) e
#                               backend-admin (8082), roteados por HOST, com DNS
#                               privado (bff.<domínio>, ...).
#
# Por que os backends/BFF NÃO ficam públicos: os frontends Next.js chamam os
# backends/BFF do lado do servidor (rewrites e route handlers; o `X-API-Key` é
# injetado server-side — docs/00-baseline §1 e audit DIV-23). Rotas /internal/**
# "nunca devem ser expostas no BFF público" (AGENTS.md §2.1). Se algum cliente
# externo (ex.: ingestão em lote do Remark/Akiyama, ADR-009) precisar chamar os
# backends, isso exige decisão de exposição que a documentação ainda não tomou.
#
# Cada serviço tem seu próprio target group, health check e regra de listener
# (módulo ecs_service), o que isola o balanceamento e as métricas por serviço.
# -----------------------------------------------------------------------------

locals {
  # Todos os cinco serviços chamam outros serviços pelo ALB interno.
  service_sg_ids = {
    "frontend-candidate" = module.frontend_candidate.security_group_id
    "frontend-admin"     = module.frontend_admin.security_group_id
    "bff"                = module.bff.security_group_id
    "backend-candidate"  = module.backend_candidate.security_group_id
    "backend-admin"      = module.backend_admin.security_group_id
  }

  public_services   = ["frontend-candidate", "frontend-admin"]
  internal_services = ["bff", "backend-candidate", "backend-admin"]

  internal_port = local.internal_https ? 443 : 80

  public_ingress = {
    for pair in setproduct(var.public_ingress_cidrs, [80, 443]) :
    "${pair[0]}:${pair[1]}" => { cidr = pair[0], port = pair[1] }
  }
}

# ------------------------------------------------------------------ ALB público ---

resource "aws_security_group" "alb_public" {
  name        = "${local.name_prefix}-alb-public"
  description = "ALB publico: 80/443 da internet; saida apenas para os frontends"
  vpc_id      = module.network.vpc_id

  tags = { Name = "${local.name_prefix}-alb-public" }
}

resource "aws_vpc_security_group_ingress_rule" "alb_public" {
  for_each = local.public_ingress

  security_group_id = aws_security_group.alb_public.id
  cidr_ipv4         = each.value.cidr
  ip_protocol       = "tcp"
  from_port         = each.value.port
  to_port           = each.value.port
  description       = "Entrada ${each.value.port}"
}

resource "aws_vpc_security_group_egress_rule" "alb_public_to_service" {
  for_each = toset(local.public_services)

  security_group_id            = aws_security_group.alb_public.id
  referenced_security_group_id = local.service_sg_ids[each.key]
  ip_protocol                  = "tcp"
  from_port                    = local.ports[each.key]
  to_port                      = local.ports[each.key]
  description                  = "ALB publico -> ${each.key}"
}

resource "aws_lb" "public" {
  name               = "${local.name_prefix}-public"
  load_balancer_type = "application"
  internal           = false
  subnets            = module.network.public_subnet_ids
  security_groups    = [aws_security_group.alb_public.id]

  drop_invalid_header_fields = true
  enable_deletion_protection = var.deletion_protection
  idle_timeout               = 60
}

resource "aws_lb_listener" "public_http" {
  load_balancer_arn = aws_lb.public.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type = local.public_https ? "redirect" : "fixed-response"

    dynamic "redirect" {
      for_each = local.public_https ? [1] : []
      content {
        port        = "443"
        protocol    = "HTTPS"
        status_code = "HTTP_301"
      }
    }

    dynamic "fixed_response" {
      for_each = local.public_https ? [] : [1]
      content {
        content_type = "text/plain"
        message_body = "Not found"
        status_code  = "404"
      }
    }
  }
}

resource "aws_lb_listener" "public_https" {
  count = local.public_https ? 1 : 0

  load_balancer_arn = aws_lb.public.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = var.public_certificate_arn

  default_action {
    type = "fixed-response"
    fixed_response {
      content_type = "text/plain"
      message_body = "Not found"
      status_code  = "404"
    }
  }
}

locals {
  public_listener_arn = local.public_https ? aws_lb_listener.public_https[0].arn : aws_lb_listener.public_http.arn
}

# ----------------------------------------------------------------- ALB interno ---

resource "aws_security_group" "alb_internal" {
  name        = "${local.name_prefix}-alb-internal"
  description = "ALB interno: aceita apenas os servicos da plataforma"
  vpc_id      = module.network.vpc_id

  tags = { Name = "${local.name_prefix}-alb-internal" }
}

# Entrada: cada serviço (cliente) -> ALB interno; saída dos serviços -> ALB interno.
resource "aws_vpc_security_group_ingress_rule" "alb_internal_from_service" {
  for_each = local.service_sg_ids

  security_group_id            = aws_security_group.alb_internal.id
  referenced_security_group_id = each.value
  ip_protocol                  = "tcp"
  from_port                    = local.internal_port
  to_port                      = local.internal_port
  description                  = "${each.key} -> ALB interno"
}

resource "aws_vpc_security_group_egress_rule" "service_to_alb_internal" {
  for_each = local.service_sg_ids

  security_group_id            = each.value
  referenced_security_group_id = aws_security_group.alb_internal.id
  ip_protocol                  = "tcp"
  from_port                    = local.internal_port
  to_port                      = local.internal_port
  description                  = "${each.key} -> ALB interno"
}

resource "aws_vpc_security_group_egress_rule" "alb_internal_to_service" {
  for_each = toset(local.internal_services)

  security_group_id            = aws_security_group.alb_internal.id
  referenced_security_group_id = local.service_sg_ids[each.key]
  ip_protocol                  = "tcp"
  from_port                    = local.ports[each.key]
  to_port                      = local.ports[each.key]
  description                  = "ALB interno -> ${each.key}"
}

resource "aws_lb" "internal" {
  name               = "${local.name_prefix}-internal"
  load_balancer_type = "application"
  internal           = true
  subnets            = module.network.private_subnet_ids
  security_groups    = [aws_security_group.alb_internal.id]

  drop_invalid_header_fields = true
  enable_deletion_protection = var.deletion_protection
  idle_timeout               = 120 # BFF -> Banco do Brasil (mTLS) e geração de PDF podem demorar mais que o padrão
}

resource "aws_lb_listener" "internal_http" {
  count = local.internal_https ? 0 : 1

  load_balancer_arn = aws_lb.internal.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type = "fixed-response"
    fixed_response {
      content_type = "text/plain"
      message_body = "Not found"
      status_code  = "404"
    }
  }
}

resource "aws_lb_listener" "internal_https" {
  count = local.internal_https ? 1 : 0

  load_balancer_arn = aws_lb.internal.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = var.internal_certificate_arn

  default_action {
    type = "fixed-response"
    fixed_response {
      content_type = "text/plain"
      message_body = "Not found"
      status_code  = "404"
    }
  }
}

locals {
  internal_listener_arn = local.internal_https ? aws_lb_listener.internal_https[0].arn : aws_lb_listener.internal_http[0].arn
}

# ------------------------------------------------------------------------ DNS ---

resource "aws_route53_zone" "internal" {
  name    = var.internal_domain
  comment = "DNS privado entre servicos da plataforma"

  vpc {
    vpc_id = module.network.vpc_id
  }
}

resource "aws_route53_record" "internal" {
  for_each = local.internal_hosts

  zone_id = aws_route53_zone.internal.zone_id
  name    = each.value
  type    = "A"

  alias {
    name                   = aws_lb.internal.dns_name
    zone_id                = aws_lb.internal.zone_id
    evaluate_target_health = true
  }
}

resource "aws_route53_record" "public" {
  for_each = var.public_zone_id != null ? local.public_hosts : {}

  zone_id = var.public_zone_id
  name    = each.value
  type    = "A"

  alias {
    name                   = aws_lb.public.dns_name
    zone_id                = aws_lb.public.zone_id
    evaluate_target_health = true
  }
}
