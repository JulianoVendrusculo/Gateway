# -----------------------------------------------------------------------------
# Módulo aurora_postgres — um cluster PostgreSQL por serviço dono de dados.
#
# POR QUE AURORA SERVERLESS v2 (decisão de dimensionamento):
#   A carga do banco do backend-candidate oscila de "quase nada" fora das
#   inscrições a picos intensos nos últimos dias/horas do prazo. Serverless v2
#   ajusta a capacidade (ACU) em segundos, sem troca de instância nem janela de
#   manutenção, e cobra pelo que usa. O piso (min_acu) mantém o banco quente e
#   com memória/conexões suficientes; o teto (max_acu) limita o custo.
#
# CONFORMIDADE (ADR-003 / RNF-04 / INF-06):
#   - Cifrado em repouso com CMK (KMS) e TLS obrigatório (rds.force_ssl=1).
#   - Backup contínuo/PITR com retenção de 30 dias (INF-06 "local de 30 dias").
#     A retenção de 5 anos (INF-07) é feita pelo AWS Backup (backup.tf raiz).
#   - Sem acesso público; ingress somente por regras do SG definidas no raiz.
#   - Senha do usuário do aplicativo NUNCA entra no state: é gerada como recurso
#     efêmero e gravada por atributos write-only (Terraform >= 1.11).
#
# O usuário criado é o dono do banco: as aplicações Java rodam Flyway na subida
# (docs/07-ambientes §4.1: "O Flyway aplica as migrations na primeira subida"),
# portanto precisam de permissão de DDL.
# -----------------------------------------------------------------------------

locals {
  identifier = "${var.name_prefix}-${var.name}"
  major      = split(".", var.engine_version)[0]
  family     = "aurora-postgresql${local.major}"
}

# ---------------------------------------------------------------- rede/SG ---

resource "aws_db_subnet_group" "this" {
  name        = local.identifier
  description = "Sub-redes isoladas (sem rota de saida) do banco ${var.name}"
  subnet_ids  = var.subnet_ids
}

resource "aws_security_group" "db" {
  name        = "${local.identifier}-db"
  description = "Banco ${var.name}: ingress apenas do servico dono (regra no modulo raiz)"
  vpc_id      = var.vpc_id

  tags = { Name = "${local.identifier}-db" }
}

# ------------------------------------------------------ parâmetros / logs ---

resource "aws_rds_cluster_parameter_group" "this" {
  name        = local.identifier
  family      = local.family
  description = "TLS obrigatorio e log de consultas lentas (${var.name})"

  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }

  parameter {
    name  = "log_min_duration_statement"
    value = tostring(var.slow_query_log_ms)
  }
}

# Cria o log group antes do cluster para aplicar retenção e CMK.
resource "aws_cloudwatch_log_group" "postgresql" {
  name              = "/aws/rds/cluster/${local.identifier}/postgresql"
  retention_in_days = var.log_retention_days
  kms_key_id        = var.kms_key_arn
}

# -------------------------------------------------------------- credencial ---

ephemeral "random_password" "master" {
  length  = 40
  special = false # evita problemas de escape em URL JDBC / variáveis de ambiente
}

resource "aws_secretsmanager_secret" "credentials" {
  name                    = "${var.secret_prefix}/${var.name}/db-credentials"
  description             = "Usuario e senha do banco ${var.name}. Lidos pelas tarefas ECS (chaves username/password)."
  kms_key_id              = var.kms_key_arn
  recovery_window_in_days = var.secret_recovery_window_days
}

resource "aws_secretsmanager_secret_version" "credentials" {
  secret_id                = aws_secretsmanager_secret.credentials.id
  secret_string_wo         = jsonencode({ username = var.master_username, password = ephemeral.random_password.master.result })
  secret_string_wo_version = var.master_password_version
}

# ----------------------------------------------------------------- cluster ---

resource "aws_rds_cluster" "this" {
  cluster_identifier = local.identifier
  engine             = "aurora-postgresql"
  engine_mode        = "provisioned" # Serverless v2 usa o modo provisioned + instâncias db.serverless
  engine_version     = var.engine_version
  database_name      = var.database_name

  master_username            = var.master_username
  master_password_wo         = ephemeral.random_password.master.result
  master_password_wo_version = var.master_password_version

  db_subnet_group_name            = aws_db_subnet_group.this.name
  vpc_security_group_ids          = [aws_security_group.db.id]
  db_cluster_parameter_group_name = aws_rds_cluster_parameter_group.this.name

  storage_encrypted = true
  kms_key_id        = var.kms_key_arn

  backup_retention_period      = var.backup_retention_days
  preferred_backup_window      = var.backup_window
  preferred_maintenance_window = var.maintenance_window
  copy_tags_to_snapshot        = true

  deletion_protection       = var.deletion_protection
  skip_final_snapshot       = false
  final_snapshot_identifier = "${local.identifier}-final"

  enabled_cloudwatch_logs_exports = ["postgresql"]

  serverlessv2_scaling_configuration {
    min_capacity = var.min_acu
    max_capacity = var.max_acu
  }

  depends_on = [aws_cloudwatch_log_group.postgresql]

  lifecycle {
    precondition {
      condition     = var.min_acu <= var.max_acu
      error_message = "min_acu deve ser <= max_acu."
    }
  }
}

# Instância 0 = escritor; as demais = leitores (failover automático entre zonas).
# promotion_tier 0-1: o leitor acompanha a capacidade do escritor (failover sem
# queda de desempenho no pico). tier >= 2: escala de forma independente (mais barato).
resource "aws_rds_cluster_instance" "this" {
  count = 1 + var.reader_count

  identifier         = "${local.identifier}-${count.index + 1}"
  cluster_identifier = aws_rds_cluster.this.id
  engine             = aws_rds_cluster.this.engine
  engine_version     = aws_rds_cluster.this.engine_version
  instance_class     = "db.serverless"
  promotion_tier     = count.index == 0 ? 0 : var.reader_promotion_tier

  db_subnet_group_name  = aws_db_subnet_group.this.name
  publicly_accessible   = false
  copy_tags_to_snapshot = true

  auto_minor_version_upgrade      = true
  performance_insights_enabled    = true
  performance_insights_kms_key_id = var.kms_key_arn
}
