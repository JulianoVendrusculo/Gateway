# -----------------------------------------------------------------------------
# Backup e retenção (Checklist INF-06 / INF-07, RN-12, M8-10)
#
#   INF-06 "local de 30 dias" : backup contínuo/PITR do Aurora (30 dias) — ver
#                               modules/aurora_postgres e S3 versionado.
#   INF-07 "externo criptografado de 5 anos": cópia mensal no AWS Backup, cifrada
#                               com a CMK, retida por 1825 dias (5 anos) e, se
#                               informado, copiada para um cofre de OUTRA conta.
#
# DÚVIDA: "externo" não é detalhado. Sem backup_copy_destination_vault_arn a cópia
# fica na mesma conta/região (protege contra erro humano e corrupção, não contra
# perda da conta ou da região). Cópia fora do Brasil = transferência internacional
# de dados (LGPD art. 33) — decisão jurídica pendente.
#
# O checklist marca "M8-10: Repositório Read-Only" e RN-12 "bloqueio estrito de
# exclusão". Para imutabilidade real, habilite AWS Backup Vault Lock (compliance)
# após decidir o período; não é feito aqui porque é IRREVERSÍVEL.
# -----------------------------------------------------------------------------

resource "aws_backup_vault" "main" {
  name        = "${local.name_prefix}-vault"
  kms_key_arn = aws_kms_key.platform.arn
}

data "aws_iam_policy_document" "backup_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["backup.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "backup" {
  name               = "${local.name_prefix}-backup"
  assume_role_policy = data.aws_iam_policy_document.backup_assume.json
}

resource "aws_iam_role_policy_attachment" "backup" {
  for_each = toset([
    "arn:aws:iam::aws:policy/service-role/AWSBackupServiceRolePolicyForBackup",
    "arn:aws:iam::aws:policy/service-role/AWSBackupServiceRolePolicyForRestores",
    "arn:aws:iam::aws:policy/service-role/AWSBackupServiceRolePolicyForS3Backup",
    "arn:aws:iam::aws:policy/service-role/AWSBackupServiceRolePolicyForS3Restore",
  ])

  role       = aws_iam_role.backup.name
  policy_arn = each.value
}

data "aws_iam_policy_document" "backup_kms" {
  statement {
    actions = [
      "kms:Decrypt",
      "kms:Encrypt",
      "kms:GenerateDataKey*",
      "kms:ReEncrypt*",
      "kms:DescribeKey",
      "kms:CreateGrant",
    ]
    resources = [aws_kms_key.platform.arn]
  }
}

resource "aws_iam_role_policy" "backup_kms" {
  name   = "use-platform-cmk"
  role   = aws_iam_role.backup.id
  policy = data.aws_iam_policy_document.backup_kms.json
}

resource "aws_backup_plan" "long_term" {
  name = "${local.name_prefix}-retencao-5-anos"

  rule {
    rule_name         = "mensal-5-anos"
    target_vault_name = aws_backup_vault.main.name
    # Dia 1 às 07:00 UTC (04:00 America/Sao_Paulo): fora do job de conciliação das 02:00 e dos picos.
    schedule          = "cron(0 7 1 * ? *)"
    start_window      = 120
    completion_window = 720

    lifecycle {
      delete_after = var.backup_long_term_retention_days
    }

    dynamic "copy_action" {
      for_each = var.backup_copy_destination_vault_arn != null ? [1] : []
      content {
        destination_vault_arn = var.backup_copy_destination_vault_arn
        lifecycle {
          delete_after = var.backup_long_term_retention_days
        }
      }
    }
  }
}

resource "aws_backup_selection" "long_term" {
  name         = "bancos-e-documentos"
  plan_id      = aws_backup_plan.long_term.id
  iam_role_arn = aws_iam_role.backup.arn

  resources = concat(
    [
      module.backend_candidate_db.cluster_arn,
      module.backend_admin_db.cluster_arn,
    ],
    [for b in aws_s3_bucket.documents : b.arn],
  )

  depends_on = [aws_iam_role_policy_attachment.backup]
}
