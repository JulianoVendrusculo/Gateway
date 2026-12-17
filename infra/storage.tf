# -----------------------------------------------------------------------------
# Armazenamento de arquivos (S3) e imagens (ECR)
#
# S3: implementa o provider AWS previsto na ADR-006 (S3 + SSE-KMS + URLs
# pré-assinadas). ATENÇÃO: a ADR-006 está "Proposto / Target Architecture"; os
# perfis `aws` (backend-candidate) e `AWS` (backend-admin) ainda precisam existir
# no código. A infraestrutura fica pronta antes.
#
# Retenção (ADR-003 / RN-12 / M8-10): versionamento ligado e versões antigas
# preservadas por >= 5 anos; NADA expira o objeto atual. Não há política que
# proíba DeleteObject porque a documentação não diz se as aplicações apagam
# arquivos (DÚVIDA); o versionamento garante recuperação.
# -----------------------------------------------------------------------------

resource "aws_s3_bucket" "documents" {
  for_each = local.buckets

  bucket        = each.value
  force_destroy = false

  tags = { Name = each.value, Service = each.key }
}

resource "aws_s3_bucket_ownership_controls" "documents" {
  for_each = local.buckets

  bucket = aws_s3_bucket.documents[each.key].id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "documents" {
  for_each = local.buckets

  bucket                  = aws_s3_bucket.documents[each.key].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "documents" {
  for_each = local.buckets

  bucket = aws_s3_bucket.documents[each.key].id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "documents" {
  for_each = local.buckets

  bucket = aws_s3_bucket.documents[each.key].id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.platform.arn
    }
    bucket_key_enabled = true # reduz chamadas ao KMS (custo e latência nos picos de upload)
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "documents" {
  for_each = local.buckets

  bucket = aws_s3_bucket.documents[each.key].id

  rule {
    id     = "retencao-5-anos-e-custo"
    status = "Enabled"
    filter {}

    # Objetos atuais: nunca expiram; vão para Standard-IA quando esfriam.
    transition {
      days          = var.s3_transition_to_ia_days
      storage_class = "STANDARD_IA"
    }

    # Versões antigas: preservadas por >= 5 anos (padrão 1825 dias) antes de expirar.
    noncurrent_version_expiration {
      noncurrent_days = var.s3_noncurrent_retention_days
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  depends_on = [aws_s3_bucket_versioning.documents]
}

# TLS obrigatório no acesso ao bucket.
data "aws_iam_policy_document" "documents_tls" {
  for_each = local.buckets

  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.documents[each.key].arn, "${aws_s3_bucket.documents[each.key].arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "documents" {
  for_each = local.buckets

  bucket = aws_s3_bucket.documents[each.key].id
  policy = data.aws_iam_policy_document.documents_tls[each.key].json

  depends_on = [aws_s3_bucket_public_access_block.documents]
}

# O navegador lê/baixa documentos por URL pré-assinada (ADR-002/006) e o painel
# faz pré-visualização (PdfPreviewModal/ImagePreviewModal) => CORS só de leitura,
# só para as origens da plataforma. DÚVIDA: se o download passar sempre pelo
# proxy do BFF/backend (como no profile premise), este CORS é desnecessário.
resource "aws_s3_bucket_cors_configuration" "documents" {
  for_each = local.buckets

  bucket = aws_s3_bucket.documents[each.key].id

  cors_rule {
    allowed_methods = ["GET", "HEAD"]
    allowed_origins = local.s3_cors_origins
    allowed_headers = ["*"]
    expose_headers  = ["Content-Length", "Content-Type", "ETag"]
    max_age_seconds = 3600
  }
}

# ------------------------------------------------------------------------ ECR ---

resource "aws_ecr_repository" "service" {
  for_each = local.ecr_repositories

  name                 = "${var.project}/${each.key}"
  image_tag_mutability = "IMMUTABLE" # rastreabilidade: a tag em produção sempre aponta para a mesma imagem
  force_delete         = false

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "KMS"
    kms_key         = aws_kms_key.platform.arn
  }
}

resource "aws_ecr_lifecycle_policy" "service" {
  for_each = local.ecr_repositories

  repository = aws_ecr_repository.service[each.key].name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Mantem as 30 imagens mais recentes (permite rollback)"
      selection = {
        tagStatus   = "any"
        countType   = "imageCountMoreThan"
        countNumber = 30
      }
      action = { type = "expire" }
    }]
  })
}
