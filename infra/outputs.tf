output "public_alb_dns_name" {
  description = "DNS do ALB público. Se public_zone_id não foi informado, crie CNAME/ALIAS dos dois hosts para este valor."
  value       = aws_lb.public.dns_name
}

output "public_urls" {
  description = "URLs públicas da plataforma."
  value = {
    candidate_portal = local.candidate_portal_url
    admin_panel      = local.admin_panel_url
  }
}

output "internal_urls" {
  description = "URLs internas (DNS privado) usadas entre os serviços."
  value       = local.internal_urls
}

output "ecs_cluster_name" {
  value = aws_ecs_cluster.main.name
}

output "ecr_repository_urls" {
  description = "Repositórios de imagem. Envie as imagens (tags imutáveis) ANTES do primeiro apply completo."
  value       = { for k, r in aws_ecr_repository.service : k => r.repository_url }
}

output "s3_buckets" {
  description = "Buckets de documentos por serviço dono."
  value       = { for k, b in aws_s3_bucket.documents : k => b.bucket }
}

output "database_endpoints" {
  description = "Endpoints (escritor) dos bancos Aurora."
  value = {
    backend-candidate = module.backend_candidate_db.endpoint
    backend-admin     = module.backend_admin_db.endpoint
  }
}

output "database_credentials_secrets" {
  description = "ARNs dos segredos com usuário/senha de cada banco (a senha não está no state)."
  value = {
    backend-candidate = module.backend_candidate_db.credentials_secret_arn
    backend-admin     = module.backend_admin_db.credentials_secret_arn
  }
}

output "secrets_to_fill_manually" {
  description = "Segredos criados SEM valor. Preencha ANTES de subir as tarefas (aws secretsmanager put-secret-value). As tarefas dependentes não iniciam enquanto estiverem vazios."
  value       = { for k, s in aws_secretsmanager_secret.manual : k => s.name }
}

output "iam_setup_token_secret" {
  description = "Segredo com o IAM_SETUP_TOKEN (1ª instalação). null quando enable_iam_setup_token = false."
  value       = var.enable_iam_setup_token ? aws_secretsmanager_secret.iam_setup_token[0].name : null
}

output "nat_public_ips" {
  description = "IPs fixos de saída (para allowlist no Banco do Brasil, se exigida)."
  value       = module.network.nat_public_ips
}

output "kms_key_arn" {
  value = aws_kms_key.platform.arn
}

output "alarm_topic_arn" {
  value = aws_sns_topic.alarms.arn
}

output "scaling_summary" {
  description = "Piso/teto de cada serviço e se a plataforma está em janela de pico agora (conforme o plano)."
  value = {
    window_active_now = local.window_active_now
    scheduled_windows = local.scheduled_windows
    services = {
      frontend-candidate = { min = var.frontend_candidate.min_capacity, window_min = var.frontend_candidate.window_min_capacity, max = var.frontend_candidate.max_capacity }
      frontend-admin     = { min = var.frontend_admin.min_capacity, window_min = var.frontend_admin.window_min_capacity, max = var.frontend_admin.max_capacity }
      bff                = { min = var.bff.min_capacity, window_min = var.bff.window_min_capacity, max = var.bff.max_capacity }
      backend-candidate  = { min = var.backend_candidate.min_capacity, window_min = var.backend_candidate.window_min_capacity, max = var.backend_candidate.max_capacity }
      backend-admin      = { min = var.backend_admin.min_capacity, window_min = var.backend_admin.window_min_capacity, max = var.backend_admin.max_capacity }
    }
  }
}
