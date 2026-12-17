# -----------------------------------------------------------------------------
# backend-candidate (Execution Plane, Spring Boot, :8081) — ADR-001
#   Candidatos, inscrições, avaliações documentais, recursos, Títulos PSS, notas e
#   classificação. É o serviço que sustenta o pico das janelas de inscrição.
#
# DÚVIDAS / PONTOS A CONFIRMAR NESTE SERVIÇO:
#  D1. PaymentSyncScheduler (@Scheduled 02:00) roda em TODA tarefa. Com N tarefas,
#      a conciliação diária consulta o BB N vezes e grava em duplicidade; a
#      documentação não menciona trava distribuída (ex.: ShedLock). Fechar antes
#      de operar com várias tarefas no horário do job (dentro das janelas há N>=10).
#  D2. Perfil `aws` (IFileStorage com S3) está só proposto na ADR-006. Os nomes das
#      variáveis STORAGE_AWS_BUCKET / AWS_REGION abaixo são SUPOSIÇÃO.
#  D3. Nomes padrão do Spring para o banco (SPRING_DATASOURCE_*): os .env.example
#      dos serviços não estão na documentação. Ajuste se usarem DB_* próprios.
#  D4. Exportação ao Drive (executor de 2 threads por tarefa, RFC-017): com mais
#      tarefas a vazão de exportação aumenta, mas a cota da Drive API é global.
# -----------------------------------------------------------------------------

module "backend_candidate_db" {
  source = "./modules/aurora_postgres"

  name          = "backend-candidate"
  name_prefix   = local.name_prefix
  secret_prefix = local.secret_prefix

  vpc_id      = module.network.vpc_id
  subnet_ids  = module.network.database_subnet_ids
  kms_key_arn = aws_kms_key.platform.arn

  engine_version        = var.database_engine_version
  database_name         = var.candidate_database.database_name
  min_acu               = local.window_active_now ? var.candidate_database.window_min_acu : var.candidate_database.min_acu
  max_acu               = var.candidate_database.max_acu
  reader_count          = var.candidate_database.reader_count
  reader_promotion_tier = var.candidate_database.reader_promotion_tier

  backup_retention_days       = var.database_backup_retention_days
  deletion_protection         = var.deletion_protection
  log_retention_days          = var.log_retention_days
  secret_recovery_window_days = var.secret_recovery_window_days
}

# Isolamento (ADR-001): só o backend-candidate fala com o banco dele.
resource "aws_vpc_security_group_ingress_rule" "backend_candidate_db" {
  security_group_id            = module.backend_candidate_db.security_group_id
  referenced_security_group_id = module.backend_candidate.security_group_id
  ip_protocol                  = "tcp"
  from_port                    = module.backend_candidate_db.port
  to_port                      = module.backend_candidate_db.port
  description                  = "backend-candidate -> Aurora"
}

resource "aws_vpc_security_group_egress_rule" "backend_candidate_to_db" {
  security_group_id            = module.backend_candidate.security_group_id
  referenced_security_group_id = module.backend_candidate_db.security_group_id
  ip_protocol                  = "tcp"
  from_port                    = module.backend_candidate_db.port
  to_port                      = module.backend_candidate_db.port
  description                  = "backend-candidate -> Aurora"
}

data "aws_iam_policy_document" "backend_candidate_task" {
  statement {
    sid = "DocumentObjects"
    actions = [
      "s3:GetObject",
      "s3:GetObjectVersion",
      "s3:PutObject",
      "s3:AbortMultipartUpload",
      "s3:ListMultipartUploadParts",
    ]
    resources = ["${aws_s3_bucket.documents["backend-candidate"].arn}/*"]
  }

  statement {
    sid       = "DocumentBucket"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
    resources = [aws_s3_bucket.documents["backend-candidate"].arn]
  }

  statement {
    sid       = "DocumentEncryption"
    actions   = ["kms:GenerateDataKey", "kms:Decrypt", "kms:DescribeKey"]
    resources = [aws_kms_key.platform.arn]
  }
}

module "backend_candidate" {
  source = "./modules/ecs_service"

  name        = "backend-candidate"
  short_code  = "bec"
  name_prefix = local.name_prefix

  cluster_name = aws_ecs_cluster.main.name
  cluster_arn  = aws_ecs_cluster.main.arn
  vpc_id       = module.network.vpc_id
  subnet_ids   = module.network.private_subnet_ids

  alb_security_group_id = aws_security_group.alb_internal.id
  listener_arn          = local.internal_listener_arn
  listener_priority     = 30
  host_header           = local.internal_hosts["backend-candidate"]
  alb_arn_suffix        = aws_lb.internal.arn_suffix

  container_port               = local.ports["backend-candidate"]
  health_check_path            = local.health_paths["backend-candidate"]
  health_check_matcher         = local.health_matchers["backend-candidate"]
  health_check_grace_seconds   = var.backend_candidate.health_check_grace_seconds
  slow_start_seconds           = var.backend_candidate.slow_start_seconds
  deregistration_delay_seconds = var.backend_candidate.deregistration_delay_seconds

  image            = "${aws_ecr_repository.service["backend-candidate"].repository_url}:${var.image_tags["backend-candidate"]}"
  cpu              = var.backend_candidate.cpu
  memory           = var.backend_candidate.memory
  cpu_architecture = var.cpu_architecture

  environment = {
    SPRING_PROFILES_ACTIVE = "aws" # ADR-006 (proposto) — ver D2
    SPRING_DATASOURCE_URL  = "jdbc:postgresql://${module.backend_candidate_db.endpoint}:${module.backend_candidate_db.port}/${module.backend_candidate_db.database_name}?sslmode=require"
    JAVA_TOOL_OPTIONS      = "-XX:MaxRAMPercentage=70.0"

    APP_API_EXAM_PLATFORM = local.internal_urls["backend-admin"] # ExamClient / PublicationValidator (ADR-001)
    BFF_BASE_URL          = local.internal_urls["bff"]           # e-mail e pagamentos (BffEmailClient/BffPaymentClient)

    STORAGE_EXPIRATION_SECONDS = "1800"
    STORAGE_AWS_BUCKET         = aws_s3_bucket.documents["backend-candidate"].bucket # ver D2
    AWS_REGION                 = var.aws_region

    GOOGLE_DRIVE_ENABLED = tostring(var.enable_google_drive)
  }

  secrets = merge(
    {
      SPRING_DATASOURCE_USERNAME = "${module.backend_candidate_db.credentials_secret_arn}:username::"
      SPRING_DATASOURCE_PASSWORD = "${module.backend_candidate_db.credentials_secret_arn}:password::"
      JWT_SECRET_KEY             = aws_secretsmanager_secret.generated["jwt-secret"].arn
      INTERNAL_API_SECRET        = aws_secretsmanager_secret.generated["internal-api-secret"].arn
      BFF_API_KEY                = aws_secretsmanager_secret.generated["bff-key-backend-candidate"].arn
      STORAGE_LINK_SECRET        = aws_secretsmanager_secret.generated["storage-link-secret"].arn
      DB_ENCRYPTION_KEY          = aws_secretsmanager_secret.manual["db-encryption-key-candidate"].arn
    },
    var.enable_google_drive ? {
      GOOGLE_DRIVE_SA_CREDENTIALS_BASE64 = aws_secretsmanager_secret.manual["google-drive-sa-credentials"].arn
    } : {}
  )

  kms_key_arn        = aws_kms_key.platform.arn
  log_retention_days = var.log_retention_days
  attach_task_policy = true
  task_policy_json   = data.aws_iam_policy_document.backend_candidate_task.json

  base_min_capacity   = var.backend_candidate.min_capacity
  min_capacity        = local.window_active_now ? var.backend_candidate.window_min_capacity : var.backend_candidate.min_capacity
  window_min_capacity = var.backend_candidate.window_min_capacity
  max_capacity        = var.backend_candidate.max_capacity
  windows             = local.scheduled_windows
  cpu_target          = var.backend_candidate.cpu_target
  requests_per_target = var.backend_candidate.requests_per_target
  surge_cpu_threshold = var.backend_candidate.surge_cpu_threshold
  scale_out_cooldown  = var.backend_candidate.scale_out_cooldown
  scale_in_cooldown   = var.backend_candidate.scale_in_cooldown
  spot_weight         = var.backend_candidate.spot_weight

  depends_on = [
    aws_ecs_cluster_capacity_providers.main,
    aws_secretsmanager_secret_version.generated,
  ]
}
