# -----------------------------------------------------------------------------
# bff (gateway de borda, FastAPI, :8080) — ADR-004
#   Proxy dos frontends, orquestração de pagamento com o Banco do Brasil via mTLS
#   (certificados vêm do backend-admin em /payment-data e são gravados em arquivos
#   temporários), e-mail transacional por SMTP e cache de editais (3 h).
#   NÃO TEM BANCO PRÓPRIO na documentação: sem Aurora neste serviço.
#
# DÚVIDAS / PONTOS A CONFIRMAR NESTE SERVIÇO:
#  D1. TD-08: estado PIX/Cartão em memória (MemoryArrecadacaoRepository). Com
#      várias tarefas, GET /api/v1/pagamento/{id} pode cair em tarefa sem o
#      estado. Stickiness do ALB NÃO resolve (quem chama é o servidor Next.js, sem
#      cookie). Resolver o TD-08 antes de operar com max_capacity > min_capacity.
#  D2. ExamCache: cada tarefa guarda o próprio cache e o renova a cada 3 h. Ao
#      escalar, tarefas novas nascem com cache novo e as antigas podem ter até 3 h
#      de defasagem (taxas/prazos) — janela de inconsistência aceitável?
#  D3. Egress: o BFF fala com as APIs do Banco do Brasil (443, mTLS) e SMTP
#      (587/465) via NAT. Se o BB exigir allowlist de IP, use a saída
#      nat_public_ips.
#  D4. Gera arquivos .pem temporários: o sistema de arquivos da tarefa precisa ser
#      gravável (não ativar readonlyRootFilesystem).
# -----------------------------------------------------------------------------

module "bff" {
  source = "./modules/ecs_service"

  name        = "bff"
  short_code  = "bff"
  name_prefix = local.name_prefix

  cluster_name = aws_ecs_cluster.main.name
  cluster_arn  = aws_ecs_cluster.main.arn
  vpc_id       = module.network.vpc_id
  subnet_ids   = module.network.private_subnet_ids

  alb_security_group_id = aws_security_group.alb_internal.id
  listener_arn          = local.internal_listener_arn
  listener_priority     = 10
  host_header           = local.internal_hosts["bff"]
  alb_arn_suffix        = aws_lb.internal.arn_suffix

  container_port               = local.ports["bff"]
  health_check_path            = local.health_paths["bff"]
  health_check_matcher         = local.health_matchers["bff"]
  health_check_grace_seconds   = var.bff.health_check_grace_seconds
  slow_start_seconds           = var.bff.slow_start_seconds
  deregistration_delay_seconds = var.bff.deregistration_delay_seconds

  image            = "${aws_ecr_repository.service["bff"].repository_url}:${var.image_tags["bff"]}"
  cpu              = var.bff.cpu
  memory           = var.bff.memory
  cpu_architecture = var.cpu_architecture

  environment = {
    # O .env de exemplo já inclui o caminho nas duas URLs (docs/07-ambientes §4.4).
    REGISTRATION_SERVICE_URL = "${local.internal_urls["backend-candidate"]}/api/v1/registrations"
    EXAM_SERVICE_URL         = "${local.internal_urls["backend-admin"]}/api/exams"
    ALLOWED_ORIGINS          = "${local.candidate_portal_url},${local.admin_panel_url}"
    BB_AMBIENTE              = var.bb_ambiente

    SMTP_SERVER       = var.smtp_server
    SMTP_PORT         = tostring(var.smtp_port)
    SMTP_USERNAME     = var.smtp_username
    SMTP_SENDER_EMAIL = var.smtp_sender_email
  }

  secrets = {
    VALID_API_KEYS      = aws_secretsmanager_secret.bff_valid_api_keys.arn
    INTERNAL_API_SECRET = aws_secretsmanager_secret.generated["internal-api-secret"].arn
    SMTP_PASSWORD       = aws_secretsmanager_secret.manual["smtp-password"].arn
  }

  kms_key_arn        = aws_kms_key.platform.arn
  log_retention_days = var.log_retention_days
  # Sem papel de tarefa com permissões: o BFF não acessa S3 nem outros serviços AWS.

  base_min_capacity   = var.bff.min_capacity
  min_capacity        = local.window_active_now ? var.bff.window_min_capacity : var.bff.min_capacity
  window_min_capacity = var.bff.window_min_capacity
  max_capacity        = var.bff.max_capacity
  windows             = local.scheduled_windows
  cpu_target          = var.bff.cpu_target
  requests_per_target = var.bff.requests_per_target
  surge_cpu_threshold = var.bff.surge_cpu_threshold
  scale_out_cooldown  = var.bff.scale_out_cooldown
  scale_in_cooldown   = var.bff.scale_in_cooldown
  spot_weight         = var.bff.spot_weight

  depends_on = [
    aws_ecs_cluster_capacity_providers.main,
    aws_secretsmanager_secret_version.generated,
    aws_secretsmanager_secret_version.bff_valid_api_keys,
  ]
}
