# -----------------------------------------------------------------------------
# backend-admin (Control Plane, Spring Boot, :8082) — ADR-001, ADR-007, ADR-010
#   Editais, cargos/cotas, etapas, comitê, publicações (trava RN-14), IAM/perfis
#   dinâmicos e credenciais bancárias mTLS (PaymentData). Dono do banco
#   exam_management.
#
# DÚVIDAS / PONTOS A CONFIRMAR NESTE SERVIÇO:
#  D1. Perfil Spring em AWS: a documentação cita `pg`, `premise`, `local`; para o
#      armazenamento usa app.storage.provider (GCP|SFTP|LOCAL e AWS planejado).
#      Não se define SPRING_PROFILES_ACTIVE aqui; fora do profile `local` o
#      JwtSecretPolicy já exige segredos fortes. Confirmar qual profile carrega
#      a configuração de produção.
#  D2. Variável da URL do backend-candidate (UserBeClassificationClient, SPEC-002)
#      NÃO está documentada; por isso não é injetada. Sem ela, revogar lista e
#      incluir o histórico de resultados no PDF podem falhar. Preencher quando
#      o nome for confirmado.
#  D3. DB_ENCRYPTION_KEY: hoje a chave do backend-admin é fixa no código (TD-05).
#      A variável é injetada para quando o TD-05 for fechado.
#  D4. O segredo bff-key-backend-admin vira BFF_API_KEY (docs/07 §4.2) e o
#      INTERNAL_API_SECRET também é entregue como BFF_PAYMENT_API_KEY (AGENTS.md §2.1).
#  D5. Os nomes de variáveis do S3 (APP_STORAGE_PROVIDER=AWS, APP_STORAGE_AWS_BUCKET)
#      são SUPOSIÇÃO (ADR-006 ainda proposta).
# -----------------------------------------------------------------------------

module "backend_admin_db" {
  source = "./modules/aurora_postgres"

  name          = "backend-admin"
  name_prefix   = local.name_prefix
  secret_prefix = local.secret_prefix

  vpc_id      = module.network.vpc_id
  subnet_ids  = module.network.database_subnet_ids
  kms_key_arn = aws_kms_key.platform.arn

  engine_version        = var.database_engine_version
  database_name         = var.admin_database.database_name
  min_acu               = local.window_active_now ? var.admin_database.window_min_acu : var.admin_database.min_acu
  max_acu               = var.admin_database.max_acu
  reader_count          = var.admin_database.reader_count
  reader_promotion_tier = var.admin_database.reader_promotion_tier

  backup_retention_days       = var.database_backup_retention_days
  deletion_protection         = var.deletion_protection
  log_retention_days          = var.log_retention_days
  secret_recovery_window_days = var.secret_recovery_window_days
}

resource "aws_vpc_security_group_ingress_rule" "backend_admin_db" {
  security_group_id            = module.backend_admin_db.security_group_id
  referenced_security_group_id = module.backend_admin.security_group_id
  ip_protocol                  = "tcp"
  from_port                    = module.backend_admin_db.port
  to_port                      = module.backend_admin_db.port
  description                  = "backend-admin -> Aurora"
}

resource "aws_vpc_security_group_egress_rule" "backend_admin_to_db" {
  security_group_id            = module.backend_admin.security_group_id
  referenced_security_group_id = module.backend_admin_db.security_group_id
  ip_protocol                  = "tcp"
  from_port                    = module.backend_admin_db.port
  to_port                      = module.backend_admin_db.port
  description                  = "backend-admin -> Aurora"
}

data "aws_iam_policy_document" "backend_admin_task" {
  statement {
    sid = "DocumentObjects"
    actions = [
      "s3:GetObject",
      "s3:GetObjectVersion",
      "s3:PutObject",
      "s3:AbortMultipartUpload",
      "s3:ListMultipartUploadParts",
    ]
    resources = ["${aws_s3_bucket.documents["backend-admin"].arn}/*"]
  }

  statement {
    sid       = "DocumentBucket"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
    resources = [aws_s3_bucket.documents["backend-admin"].arn]
  }

  statement {
    sid       = "DocumentEncryption"
    actions   = ["kms:GenerateDataKey", "kms:Decrypt", "kms:DescribeKey"]
    resources = [aws_kms_key.platform.arn]
  }
}

module "backend_admin" {
  source = "./modules/ecs_service"

  name        = "backend-admin"
  short_code  = "bea"
  name_prefix = local.name_prefix

  cluster_name = aws_ecs_cluster.main.name
  cluster_arn  = aws_ecs_cluster.main.arn
  vpc_id       = module.network.vpc_id
  subnet_ids   = module.network.private_subnet_ids

  alb_security_group_id = aws_security_group.alb_internal.id
  listener_arn          = local.internal_listener_arn
  listener_priority     = 20
  host_header           = local.internal_hosts["backend-admin"]
  alb_arn_suffix        = aws_lb.internal.arn_suffix

  container_port               = local.ports["backend-admin"]
  health_check_path            = local.health_paths["backend-admin"]
  health_check_matcher         = local.health_matchers["backend-admin"]
  health_check_grace_seconds   = var.backend_admin.health_check_grace_seconds
  slow_start_seconds           = var.backend_admin.slow_start_seconds
  deregistration_delay_seconds = var.backend_admin.deregistration_delay_seconds

  image            = "${aws_ecr_repository.service["backend-admin"].repository_url}:${var.image_tags["backend-admin"]}"
  cpu              = var.backend_admin.cpu
  memory           = var.backend_admin.memory
  cpu_architecture = var.cpu_architecture

  environment = {
    SPRING_DATASOURCE_URL = "jdbc:postgresql://${module.backend_admin_db.endpoint}:${module.backend_admin_db.port}/${module.backend_admin_db.database_name}?sslmode=require"
    JAVA_TOOL_OPTIONS     = "-XX:MaxRAMPercentage=70.0"

    IAM_MASTER_EMAIL = var.iam_master_email
    BFF_BASE_URL     = local.internal_urls["bff"] # e-mail transacional e teste de credenciais BB

    APP_STORAGE_PROVIDER   = "AWS" # ADR-006 (proposto) — ver D5
    APP_STORAGE_AWS_BUCKET = aws_s3_bucket.documents["backend-admin"].bucket
    AWS_REGION             = var.aws_region
  }

  secrets = merge(
    {
      SPRING_DATASOURCE_USERNAME = "${module.backend_admin_db.credentials_secret_arn}:username::"
      SPRING_DATASOURCE_PASSWORD = "${module.backend_admin_db.credentials_secret_arn}:password::"
      JWT_SECRET                 = aws_secretsmanager_secret.generated["jwt-secret"].arn
      INTERNAL_API_SECRET        = aws_secretsmanager_secret.generated["internal-api-secret"].arn
      BFF_PAYMENT_API_KEY        = aws_secretsmanager_secret.generated["internal-api-secret"].arn
      BFF_API_KEY                = aws_secretsmanager_secret.generated["bff-key-backend-admin"].arn
      DB_ENCRYPTION_KEY          = aws_secretsmanager_secret.manual["db-encryption-key-admin"].arn
    },
    var.enable_iam_setup_token ? {
      IAM_SETUP_TOKEN = aws_secretsmanager_secret.iam_setup_token[0].arn
    } : {}
  )

  kms_key_arn        = aws_kms_key.platform.arn
  log_retention_days = var.log_retention_days
  attach_task_policy = true
  task_policy_json   = data.aws_iam_policy_document.backend_admin_task.json

  base_min_capacity   = var.backend_admin.min_capacity
  min_capacity        = local.window_active_now ? var.backend_admin.window_min_capacity : var.backend_admin.min_capacity
  window_min_capacity = var.backend_admin.window_min_capacity
  max_capacity        = var.backend_admin.max_capacity
  windows             = local.scheduled_windows
  cpu_target          = var.backend_admin.cpu_target
  requests_per_target = var.backend_admin.requests_per_target
  surge_cpu_threshold = var.backend_admin.surge_cpu_threshold
  scale_out_cooldown  = var.backend_admin.scale_out_cooldown
  scale_in_cooldown   = var.backend_admin.scale_in_cooldown
  spot_weight         = var.backend_admin.spot_weight

  depends_on = [
    aws_ecs_cluster_capacity_providers.main,
    aws_secretsmanager_secret_version.generated,
  ]
}
