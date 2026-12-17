# -----------------------------------------------------------------------------
# frontend-admin (painel administrativo, Next.js App Router, :8011)
#   Uso interno da equipe (Admin Master, coordenadores, bancas). Sem banco.
#   Route Handlers /api/* chamam backend-admin e backend-candidate com o JWT do
#   cookie HttpOnly; o proxy.ts valida a assinatura HS256 com JWT_SECRET (mesmo
#   valor dos backends — docs/07 §3).
#
# DÚVIDAS / PONTOS A CONFIRMAR NESTE SERVIÇO:
#  D1. AES_KEY: criptografia client-side com chave fixa que o TD-15 manda eliminar.
#      Injetada apenas enquanto o código a exigir.
#  D2. O cookie de sessão usa `secure` conforme NODE_ENV (TD-21): NODE_ENV=production
#      e acesso por HTTPS são necessários. Não use o ALB sem certificado em produção.
#  D3. NEXT_PUBLIC_CANDIDATE_PORTAL_URL é variável de BUILD (ver nota D1 do
#      frontend-candidate).
#  D4. Painel restrito à equipe: considere limitar `public_ingress_cidrs` (ou
#      colocar o painel atrás de VPN/IdP) — a documentação não define exposição.
# -----------------------------------------------------------------------------

module "frontend_admin" {
  source = "./modules/ecs_service"

  name        = "frontend-admin"
  short_code  = "fea"
  name_prefix = local.name_prefix

  cluster_name = aws_ecs_cluster.main.name
  cluster_arn  = aws_ecs_cluster.main.arn
  vpc_id       = module.network.vpc_id
  subnet_ids   = module.network.private_subnet_ids

  alb_security_group_id = aws_security_group.alb_public.id
  listener_arn          = local.public_listener_arn
  listener_priority     = 20
  host_header           = var.admin_panel_hostname
  alb_arn_suffix        = aws_lb.public.arn_suffix

  container_port               = local.ports["frontend-admin"]
  health_check_path            = local.health_paths["frontend-admin"]
  health_check_matcher         = local.health_matchers["frontend-admin"]
  health_check_grace_seconds   = var.frontend_admin.health_check_grace_seconds
  slow_start_seconds           = var.frontend_admin.slow_start_seconds
  deregistration_delay_seconds = var.frontend_admin.deregistration_delay_seconds

  image            = "${aws_ecr_repository.service["frontend-admin"].repository_url}:${var.image_tags["frontend-admin"]}"
  cpu              = var.frontend_admin.cpu
  memory           = var.frontend_admin.memory
  cpu_architecture = var.cpu_architecture

  environment = {
    NODE_ENV = "production"
    PORT     = tostring(local.ports["frontend-admin"])
    HOSTNAME = "0.0.0.0"

    ADMIN_API_URL         = local.internal_urls["backend-admin"]
    REGISTRATIONS_API_URL = local.internal_urls["backend-candidate"]
    API_URL               = local.internal_urls["backend-admin"]

    NEXT_PUBLIC_CANDIDATE_PORTAL_URL = local.candidate_portal_url
  }

  secrets = {
    JWT_SECRET = aws_secretsmanager_secret.generated["jwt-secret"].arn
    AES_KEY    = aws_secretsmanager_secret.frontend_admin_aes_key.arn
  }

  kms_key_arn        = aws_kms_key.platform.arn
  log_retention_days = var.log_retention_days

  base_min_capacity   = var.frontend_admin.min_capacity
  min_capacity        = local.window_active_now ? var.frontend_admin.window_min_capacity : var.frontend_admin.min_capacity
  window_min_capacity = var.frontend_admin.window_min_capacity
  max_capacity        = var.frontend_admin.max_capacity
  windows             = local.scheduled_windows
  cpu_target          = var.frontend_admin.cpu_target
  requests_per_target = var.frontend_admin.requests_per_target
  surge_cpu_threshold = var.frontend_admin.surge_cpu_threshold
  scale_out_cooldown  = var.frontend_admin.scale_out_cooldown
  scale_in_cooldown   = var.frontend_admin.scale_in_cooldown
  spot_weight         = var.frontend_admin.spot_weight

  depends_on = [
    aws_ecs_cluster_capacity_providers.main,
    aws_secretsmanager_secret_version.generated,
    aws_secretsmanager_secret_version.frontend_admin_aes_key,
  ]
}
