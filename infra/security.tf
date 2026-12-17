# -----------------------------------------------------------------------------
# Criptografia e segredos
#
# - Uma CMK (KMS) com rotação anual cifra: bancos, S3, ECR, logs, backups e
#   segredos. Atende "criptografia em repouso" (ADR-003, RNF-04).
# - Segredos COMPARTILHADOS entre serviços são gerados aqui (random_password) e
#   ficam no state => backend remoto cifrado é obrigatório (veja versions.tf).
# - Segredos que NÃO podem ser regenerados por acidente, ou que vêm de terceiros,
#   são criados VAZIOS e preenchidos por uma pessoa (veja a saída
#   secrets_to_fill_manually). A tarefa que depende deles não sobe enquanto não
#   forem preenchidos — falha segura, de propósito.
# -----------------------------------------------------------------------------

data "aws_iam_policy_document" "kms" {
  statement {
    sid       = "AccountAdministration"
    actions   = ["kms:*"]
    resources = ["*"]
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
  }

  statement {
    sid = "CloudWatchLogsEncryption"
    actions = [
      "kms:Encrypt*",
      "kms:Decrypt*",
      "kms:ReEncrypt*",
      "kms:GenerateDataKey*",
      "kms:Describe*",
    ]
    resources = ["*"]
    principals {
      type        = "Service"
      identifiers = ["logs.${var.aws_region}.amazonaws.com"]
    }
    condition {
      test     = "ArnLike"
      variable = "kms:EncryptionContext:aws:logs:arn"
      values   = ["arn:aws:logs:${var.aws_region}:${data.aws_caller_identity.current.account_id}:*"]
    }
  }
}

resource "aws_kms_key" "platform" {
  description             = "CMK da plataforma ${local.name_prefix} (bancos, S3, ECR, logs, backups, segredos)"
  enable_key_rotation     = true
  deletion_window_in_days = 30
  policy                  = data.aws_iam_policy_document.kms.json
}

resource "aws_kms_alias" "platform" {
  name          = "alias/${local.name_prefix}"
  target_key_id = aws_kms_key.platform.key_id
}

# ---------------------------------------------------- segredos GERADOS aqui ---

locals {
  generated_secrets = {
    "jwt-secret"                 = "Segredo do JWT da equipe (JWT_SECRET no backend-admin e frontend-admin; JWT_SECRET_KEY no backend-candidate). Mesmo valor nos tres (docs/07 par.3)."
    "internal-api-secret"        = "Segredo interno M2M (INTERNAL_API_SECRET nos backends e BFF; BFF_PAYMENT_API_KEY no backend-admin)."
    "storage-link-secret"        = "Assinatura de links de download (STORAGE_LINK_SECRET, backend-candidate)."
    "bff-key-frontend-candidate" = "Chave do frontend-candidate no BFF (API_KEY)."
    "bff-key-backend-admin"      = "Chave do backend-admin no BFF (BFF_API_KEY)."
    "bff-key-backend-candidate"  = "Chave do backend-candidate no BFF (BFF_API_KEY)."
  }
}

resource "random_password" "generated" {
  for_each = local.generated_secrets

  length  = 48 # >= 32 exigido pelo JwtSecretPolicy (TD-15); só alfanumérico p/ não quebrar .env/URL
  special = false
}

resource "aws_secretsmanager_secret" "generated" {
  for_each = local.generated_secrets

  name                    = "${local.secret_prefix}/${each.key}"
  description             = each.value
  kms_key_id              = aws_kms_key.platform.arn
  recovery_window_in_days = var.secret_recovery_window_days
}

resource "aws_secretsmanager_secret_version" "generated" {
  for_each = local.generated_secrets

  secret_id     = aws_secretsmanager_secret.generated[each.key].id
  secret_string = random_password.generated[each.key].result
}

# VALID_API_KEYS do BFF: lista "chave:cliente" separada por vírgulas, uma chave por cliente
# (docs/07-ambientes §3). As mesmas chaves são injetadas em cada cliente.
resource "aws_secretsmanager_secret" "bff_valid_api_keys" {
  name                    = "${local.secret_prefix}/bff-valid-api-keys"
  description             = "VALID_API_KEYS do BFF (chave:cliente,...). Derivado dos segredos bff-key-*."
  kms_key_id              = aws_kms_key.platform.arn
  recovery_window_in_days = var.secret_recovery_window_days
}

resource "aws_secretsmanager_secret_version" "bff_valid_api_keys" {
  secret_id = aws_secretsmanager_secret.bff_valid_api_keys.id
  secret_string = join(",", [
    "${random_password.generated["bff-key-frontend-candidate"].result}:frontend-candidate",
    "${random_password.generated["bff-key-backend-admin"].result}:backend-admin",
    "${random_password.generated["bff-key-backend-candidate"].result}:backend-candidate",
  ])
}

# AES_KEY do frontend-admin (32 caracteres, docs/07 §4.5). TD-15 prevê eliminar a
# criptografia client-side com chave fixa; mantido apenas enquanto o código a exigir.
resource "random_password" "frontend_admin_aes_key" {
  length  = 32
  special = false
}

resource "aws_secretsmanager_secret" "frontend_admin_aes_key" {
  name                    = "${local.secret_prefix}/frontend-admin-aes-key"
  description             = "AES_KEY do frontend-admin (32 caracteres). Remover quando TD-15 eliminar a cifra client-side."
  kms_key_id              = aws_kms_key.platform.arn
  recovery_window_in_days = var.secret_recovery_window_days
}

resource "aws_secretsmanager_secret_version" "frontend_admin_aes_key" {
  secret_id     = aws_secretsmanager_secret.frontend_admin_aes_key.id
  secret_string = random_password.frontend_admin_aes_key.result
}

# Token de 1ª instalação (só em banco VAZIO; >= 32 caracteres). Depois do primeiro
# acesso, desligue enable_iam_setup_token e reaplique (docs/07 §5).
resource "random_password" "iam_setup_token" {
  count = var.enable_iam_setup_token ? 1 : 0

  length  = 48
  special = false
}

resource "aws_secretsmanager_secret" "iam_setup_token" {
  count = var.enable_iam_setup_token ? 1 : 0

  name                    = "${local.secret_prefix}/iam-setup-token"
  description             = "IAM_SETUP_TOKEN: 1a instalacao do Admin Master (/configuracao-inicial)."
  kms_key_id              = aws_kms_key.platform.arn
  recovery_window_in_days = var.secret_recovery_window_days
}

resource "aws_secretsmanager_secret_version" "iam_setup_token" {
  count = var.enable_iam_setup_token ? 1 : 0

  secret_id     = aws_secretsmanager_secret.iam_setup_token[0].id
  secret_string = random_password.iam_setup_token[0].result
}

# ----------------------------------------- segredos PREENCHIDOS por pessoas ---

locals {
  manual_secrets = merge(
    {
      "db-encryption-key-candidate" = "DB_ENCRYPTION_KEY do backend-candidate (AES-256 de CPF/nome/e-mail). NUNCA TROQUE depois de haver dados: trocar a chave torna os dados ilegiveis (docs/07 par.4.3). Faca copia em cofre offline."
      "db-encryption-key-admin"     = "DB_ENCRYPTION_KEY do backend-admin (cifra de users.cpf). Hoje a chave esta hardcoded no codigo (TD-05); ate fechar o TD-05 esta variavel e ignorada. NUNCA TROQUE depois de haver dados."
      "smtp-password"               = "SMTP_PASSWORD do BFF."
    },
    var.enable_google_drive ? {
      "google-drive-sa-credentials" = "GOOGLE_DRIVE_SA_CREDENTIALS_BASE64: JSON da conta de servico do Google, em base64 (ADR-011). Rotacao anual."
    } : {}
  )
}

# Sem aws_secretsmanager_secret_version de propósito: o valor é gravado fora do
# Terraform (console/CLI) e nunca passa pelo state.
resource "aws_secretsmanager_secret" "manual" {
  for_each = local.manual_secrets

  name                    = "${local.secret_prefix}/${each.key}"
  description             = each.value
  kms_key_id              = aws_kms_key.platform.arn
  recovery_window_in_days = var.secret_recovery_window_days
}
