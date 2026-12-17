# -----------------------------------------------------------------------------
# frontend-candidate (portal do candidato, Next.js App Router, :8010)
#   Único serviço exposto à internet em volume (via ALB público). Sem banco.
#   O servidor Next.js injeta o X-API-Key e encaminha /api/* para o BFF e para o
#   backend-candidate (rewrites server-side). O candidato consulta o ViaCEP direto
#   do navegador (INT-07), portanto não há egress a configurar para isso.
#
# DÚVIDAS / PONTOS A CONFIRMAR NESTE SERVIÇO:
#  D1. NEXT_PUBLIC_* são embutidas no bundle em tempo de BUILD. Passá-las aqui só
#      vale se o código as lê em runtime (SSR). Garanta os mesmos valores no build
#      da imagem.
#  D2. Sem rota de saúde dedicada documentada: usa-se "/". Recomenda-se /api/health.
#  D3. Arquivos estáticos (/_next/static) são servidos pelas próprias tarefas. Um
#      CDN reduziria muito a carga no pico, mas não consta na documentação e, por
#      isso, não foi provisionado (ver resumo).
#  D4. HOSTNAME=0.0.0.0: sem isso o Next.js standalone escuta só na interface
#      derivada do hostname do contêiner e o health check falha no Fargate.
# -----------------------------------------------------------------------------

module "frontend_candidate" {
  source = "./modules/ecs_service"

  name        = "frontend-candidate"
  short_code  = "fec"
  name_prefix = local.name_prefix

  cluster_name = aws_ecs_cluster.main.name
  cluster_arn  = aws_ecs_cluster.main.arn
  vpc_id       = module.network.vpc_id
  subnet_ids   = module.network.private_subnet_ids

  alb_security_group_id = aws_security_group.alb_public.id
  listener_arn          = local.public_listener_arn
  listener_priority     = 10
  host_header           = var.candidate_portal_hostname
  alb_arn_suffix        = aws_lb.public.arn_suffix

  container_port               = local.ports["frontend-candidate"]
  health_check_path            = local.health_paths["frontend-candidate"]
  health_check_matcher         = local.health_matchers["frontend-candidate"]
  health_check_grace_seconds   = var.frontend_candidate.health_check_grace_seconds
  slow_start_seconds           = var.frontend_candidate.slow_start_seconds
  deregistration_delay_seconds = var.frontend_candidate.deregistration_delay_seconds

  image            = "${aws_ecr_repository.service["frontend-candidate"].repository_url}:${var.image_tags["frontend-candidate"]}"
  cpu              = var.frontend_candidate.cpu
  memory           = var.frontend_candidate.memory
  cpu_architecture = var.cpu_architecture

  environment = {
    NODE_ENV = "production"
    PORT     = tostring(local.ports["frontend-candidate"])
    HOSTNAME = "0.0.0.0"

    API_URL = local.internal_urls["backend-candidate"]
    BFF_URL = local.internal_urls["bff"]

    NEXT_PUBLIC_VIACEP_URL    = "https://viacep.com.br"
    NEXT_PUBLIC_MAX_FILE_SIZE = "5" # MB; padronizado em 5 MB (TD-01)
  }

  secrets = {
    API_KEY = aws_secretsmanager_secret.generated["bff-key-frontend-candidate"].arn
  }

  kms_key_arn        = aws_kms_key.platform.arn
  log_retention_days = var.log_retention_days

  base_min_capacity   = var.frontend_candidate.min_capacity
  min_capacity        = local.window_active_now ? var.frontend_candidate.window_min_capacity : var.frontend_candidate.min_capacity
  window_min_capacity = var.frontend_candidate.window_min_capacity
  max_capacity        = var.frontend_candidate.max_capacity
  windows             = local.scheduled_windows
  cpu_target          = var.frontend_candidate.cpu_target
  requests_per_target = var.frontend_candidate.requests_per_target
  surge_cpu_threshold = var.frontend_candidate.surge_cpu_threshold
  scale_out_cooldown  = var.frontend_candidate.scale_out_cooldown
  scale_in_cooldown   = var.frontend_candidate.scale_in_cooldown
  spot_weight         = var.frontend_candidate.spot_weight

  depends_on = [
    aws_ecs_cluster_capacity_providers.main,
    aws_secretsmanager_secret_version.generated,
  ]
}
