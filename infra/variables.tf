# =============================================================================
# VARIÁVEIS — Plataforma de Concursos FUNDASEG (AWS / ECS Fargate / Aurora)
# =============================================================================
#
# ORIGEM DAS DECISÕES (documentação em docs/):
#   - 5 microsserviços ativos e portas fixas ........ AGENTS.md §1.1, 00-architecture-baseline §1-2
#   - 2 bancos PostgreSQL separados (admin/candidate)  ADR-001
#   - Migração premise -> AWS; S3 + KMS ............. ADR-006, ADR-011 ("A produção está em
#                                                      `premise` e vai migrar para a AWS")
#   - LGPD: AES-256 em repouso, TLS, retenção 5 anos, backups 30 d + 5 anos ... ADR-003,
#                                                      Checklist (RNF-04, RN-12, INF-06/07)
#   - Computação que mantém CPU entre requisições (envio ao Drive é em segundo
#     plano; sem Lambda/App Runner) .................. ADR-011
#   - Resiliência sob picos nas 24h antes da prova .. PRD-001 §5; picos de inscrição: ADR-001
#
# -----------------------------------------------------------------------------
# PREMISSAS DE DIMENSIONAMENTO (a documentação NÃO informa volumes nem tempos)
# -----------------------------------------------------------------------------
# P1. Referências de ordem de grandeza encontradas na documentação:
#       10.000 candidatos por prova (RFC-019), metas de desempenho com 50 mil
#       inscrições (SPEC-006, SPEC-011) e 500 mil inscrições / 200 concursos
#       (SPEC-007). Nenhuma delas descreve tráfego simultâneo.
# P2. Carga de projeto (um concurso grande no último dia de inscrição):
#       100 mil inscrições no período, 40% nas últimas 24 h, 20% disso na hora
#       de pico => ~8 mil inscrições/h (~2,2/s). Cada jornada completa
#       (login, formulário, upload de documentos, pagamento, acompanhamento)
#       ~ 60 requisições HTTP; somando candidatos que só navegam/consultam,
#       PICO DE PROJETO ~ 300 req/s no portal do candidato.
# P3. Vazão por tarefa (conservadora; validar com teste de carga):
#       frontend-candidate 40 req/s (0,5 vCPU)   bff 50 req/s (0,5 vCPU)
#       backend-candidate  30 req/s (1 vCPU)     backend-admin 30 req/s (1 vCPU)
#       frontend-admin     10 req/s
#     A meta do target tracking (requests_per_target) é essa vazão x 60 s.
# P4. Distribuição do pico: backend-candidate recebe ~todo o tráfego de API
#       (direto do frontend e via BFF); o BFF ~40%; o backend-admin é chamado
#       a cada inscrição (ExamClient/PublicationValidator, ADR-001), ~10-30 req/s.
# P5. Tempos de resposta NÃO informados. Adotado p95 <= 3 s como limiar de alarme
#       e requisições com anexo de até 5 MB (TD-01) dentro do timeout do ALB.
# P6. Disponibilidade: sem SLA explícito. Adotado 2 zonas, piso >= 2 tarefas no
#       caminho do candidato e Aurora com 1 leitor em outra zona.
# P7. O banco usa HikariCP; tamanho do pool NÃO documentado (assumido ~10 por
#       tarefa). Pior caso do backend-candidate: 30 tarefas x 10 = 300 conexões,
#       atendidas a partir de ~4 ACU (max_connections ~ ACU x 2 GiB / 9,5 MB).
# P8. Calendário de inscrições: M3-04 foi reescrito para transição MANUAL de
#       status, então não há agendador na plataforma. As janelas de pico são
#       informadas em `registration_windows` (a partir das datas do edital).
# P9. Fora das janelas o sistema roda no piso. Valores são pontos de partida,
#       não garantias: ajuste após o primeiro teste de carga e a 1ª janela real.
# =============================================================================

# ------------------------------------------------------------------- geral ---

variable "aws_region" {
  description = "Região AWS. sa-east-1 (São Paulo) mantém os dados pessoais no Brasil (LGPD)."
  type        = string
  default     = "sa-east-1"
}

variable "project" {
  description = "Nome curto do projeto (compõe nomes de recursos; minúsculas e hífen)."
  type        = string
  default     = "concursos"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,14}$", var.project))
    error_message = "Use 2-15 caracteres: minúsculas, números e hífen, começando por letra."
  }
}

variable "environment" {
  description = "Ambiente (prod, hml...)."
  type        = string
  default     = "prod"

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{1,7}$", var.environment))
    error_message = "Use 2-8 caracteres alfanuméricos minúsculos."
  }
}

variable "extra_tags" {
  description = "Tags adicionais aplicadas a todos os recursos."
  type        = map(string)
  default     = {}
}

variable "deletion_protection" {
  description = "Proteção contra exclusão em bancos e ALBs. Mantenha true em produção (RN-12: sem exclusão definitiva)."
  type        = bool
  default     = true
}

variable "secret_recovery_window_days" {
  description = "Dias de recuperação de segredos excluídos (7-30; 0 = exclusão imediata, só para ambientes descartáveis)."
  type        = number
  default     = 30
}

variable "log_retention_days" {
  description = "Retenção dos logs de aplicação/VPC/banco no CloudWatch. PREMISSA: 365 dias. A trilha de auditoria legal (5 anos) está nas tabelas audit_logs/history do banco, não nestes logs."
  type        = number
  default     = 365
}

# -------------------------------------------------------------------- rede ---

variable "vpc_cidr" {
  description = "CIDR da VPC (/16)."
  type        = string
  default     = "10.0.0.0/16"
}

variable "az_count" {
  description = "Zonas de disponibilidade usadas (>= 2)."
  type        = number
  default     = 2
}

variable "single_nat_gateway" {
  description = "true = 1 NAT (economia, ponto único de falha de saída para BB/SMTP). false = 1 NAT por zona (recomendado em produção)."
  type        = bool
  default     = false
}

variable "enable_flow_logs" {
  description = "Registra tráfego rejeitado da VPC no CloudWatch."
  type        = bool
  default     = true
}

# ------------------------------------------------------- DNS / certificados ---

variable "candidate_portal_hostname" {
  description = "Host público do portal do candidato (frontend-candidate). Ex.: concursos.exemplo.org.br"
  type        = string
}

variable "admin_panel_hostname" {
  description = "Host público do painel administrativo (frontend-admin). Ex.: admin.concursos.exemplo.org.br"
  type        = string
}

variable "public_certificate_arn" {
  description = "ARN do certificado ACM (mesma região) que cobre os dois hosts públicos. null = listener HTTP sem TLS (NÃO use em produção: há dados pessoais e senhas em trânsito)."
  type        = string
  default     = null
}

variable "public_zone_id" {
  description = "ID da zona Route 53 pública onde criar os registros dos dois hosts. null = crie os CNAMEs manualmente (veja a saída public_alb_dns_name)."
  type        = string
  default     = null
}

variable "public_ingress_cidrs" {
  description = "Origens permitidas no ALB público. Padrão: internet (portal do candidato é público)."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "internal_domain" {
  description = "Domínio da zona DNS PRIVADA usada entre serviços (bff.<domínio>, backend-admin.<domínio>, backend-candidate.<domínio>)."
  type        = string
  default     = "plataforma.internal"
}

variable "internal_certificate_arn" {
  description = "Certificado ACM para o ALB interno (precisa cobrir *.<internal_domain>; ACM só emite para domínio público, então use um subdomínio de um domínio seu). null = HTTP dentro da VPC. DÚVIDA: a documentação exige TLS para dados pessoais; confirmar se tráfego interno em HTTP é aceitável."
  type        = string
  default     = null
}

# ------------------------------------------------------------------ imagens ---

variable "image_tags" {
  description = "Tag da imagem de cada serviço no ECR (repositórios criados neste projeto). Tags são imutáveis: use versão/commit, não 'latest'."
  type        = map(string)

  validation {
    condition = alltrue([
      for s in ["frontend-candidate", "frontend-admin", "bff", "backend-candidate", "backend-admin"] :
      contains(keys(var.image_tags), s)
    ])
    error_message = "image_tags deve conter: frontend-candidate, frontend-admin, bff, backend-candidate, backend-admin."
  }
}

variable "cpu_architecture" {
  description = "Arquitetura das imagens. DÚVIDA: a documentação não diz se as imagens são multi-arch; ARM64 (Graviton) custa ~20% menos no Fargate."
  type        = string
  default     = "X86_64"
}

# ------------------------------------------- janelas de inscrição (pré-aquecimento) ---

variable "registration_windows" {
  description = <<-EOT
    Janelas de pico (abertura e, principalmente, encerramento das inscrições). Fora delas
    cada serviço roda no piso `min_capacity`; dentro delas (e `prewarm_minutes` antes) sobe para
    `window_min_capacity`. Datas em RFC 3339, ex.: "2027-03-01T08:00:00-03:00".
    Janelas não podem se sobrepor (considerando pré-aquecimento e liberação) e devem estar em
    ordem cronológica. Janelas já encerradas são ignoradas automaticamente.
    DÚVIDA: não existe integração com o cronograma do edital; este calendário é manual.
  EOT
  type = list(object({
    name  = string
    start = string
    end   = string
  }))
  default = []

  validation {
    condition = alltrue([
      for w in var.registration_windows :
      can(regex("^[a-z0-9][a-z0-9-]{0,40}$", w.name)) && can(timecmp(w.start, w.end)) && timecmp(w.start, w.end) < 0
    ])
    error_message = "Cada janela precisa de name (minúsculas/números/hífen), start e end em RFC 3339, com start < end."
  }

  validation {
    condition     = length(distinct([for w in var.registration_windows : w.name])) == length(var.registration_windows)
    error_message = "Os nomes das janelas devem ser únicos."
  }

  validation {
    condition = length(var.registration_windows) < 2 ? true : alltrue([
      for i in range(length(var.registration_windows) - 1) :
      timecmp(
        timeadd(var.registration_windows[i].end, "${var.release_delay_minutes}m"),
        timeadd(var.registration_windows[i + 1].start, "-${var.prewarm_minutes}m")
      ) < 0
    ])
    error_message = "Janelas sobrepostas ou fora de ordem (considere prewarm_minutes e release_delay_minutes)."
  }
}

variable "prewarm_minutes" {
  description = "Minutos ANTES do início da janela em que a capacidade sobe. PREMISSA: 45 min > tempo de reação do autoscaling (~5-6 min p/ Spring) + folga para falhas de provisionamento."
  type        = number
  default     = 45
}

variable "release_delay_minutes" {
  description = "Minutos DEPOIS do fim da janela até liberar o piso elevado (cobre confirmações de pagamento e picos de última hora). O scale-in efetivo é gradual."
  type        = number
  default     = 60
}

# --------------------------------------------------- perfil de cada serviço ---
# Cada variável é um objeto; informe só o que quiser mudar. Todos os números são
# PREMISSAS (P2-P4) e estão isolados aqui para ajuste.
#
#  min_capacity        : piso fora das janelas
#  window_min_capacity : piso durante janelas (pré-aquecimento)
#  max_capacity        : teto do autoscaling (custo máximo e proteção do banco)
#  cpu_target          : % de CPU média alvo
#  requests_per_target : requisições/min por tarefa alvo (vazão P3 x 60)
#  surge_cpu_threshold : % de CPU (1 min) que soma +50% de tarefas de uma vez
#  scale_out_cooldown / scale_in_cooldown : segundos entre ajustes (sobe rápido, desce devagar)
#  spot_weight         : % do EXCEDENTE sobre o piso que roda em Fargate Spot (0 = nunca)

variable "frontend_candidate" {
  description = "Portal do candidato (Next.js, porta 8010). Edge público: recebe o pico de acessos. Sem estado: pode usar Spot no excedente se aceitar interrupções."
  type = object({
    cpu                          = optional(number, 512)
    memory                       = optional(number, 1024)
    min_capacity                 = optional(number, 2)  # 2 zonas
    window_min_capacity          = optional(number, 8)  # 300 req/s / 40 req/s por tarefa ~ 7,5
    max_capacity                 = optional(number, 24) # ~3x o pico de projeto
    cpu_target                   = optional(number, 60)
    requests_per_target          = optional(number, 2400) # 40 req/s x 60
    surge_cpu_threshold          = optional(number, 85)
    scale_out_cooldown           = optional(number, 60)
    scale_in_cooldown            = optional(number, 900)
    spot_weight                  = optional(number, 0)
    health_check_grace_seconds   = optional(number, 60)
    slow_start_seconds           = optional(number, 30)
    deregistration_delay_seconds = optional(number, 60)
  })
  default = {}

  validation {
    condition     = var.frontend_candidate.min_capacity >= 1 && var.frontend_candidate.min_capacity <= var.frontend_candidate.window_min_capacity && var.frontend_candidate.window_min_capacity <= var.frontend_candidate.max_capacity
    error_message = "Exigido: 1 <= min_capacity <= window_min_capacity <= max_capacity."
  }
}

variable "frontend_admin" {
  description = "Painel administrativo (Next.js, porta 8011). Uso interno da equipe: carga baixa e constante."
  type = object({
    cpu                          = optional(number, 512)
    memory                       = optional(number, 1024)
    min_capacity                 = optional(number, 1) # PREMISSA: equipe interna tolera 1 tarefa fora das janelas
    window_min_capacity          = optional(number, 2)
    max_capacity                 = optional(number, 4)
    cpu_target                   = optional(number, 60)
    requests_per_target          = optional(number, 600) # 10 req/s x 60
    surge_cpu_threshold          = optional(number, 85)
    scale_out_cooldown           = optional(number, 60)
    scale_in_cooldown            = optional(number, 900)
    spot_weight                  = optional(number, 0)
    health_check_grace_seconds   = optional(number, 60)
    slow_start_seconds           = optional(number, 0)
    deregistration_delay_seconds = optional(number, 60)
  })
  default = {}

  validation {
    condition     = var.frontend_admin.min_capacity >= 1 && var.frontend_admin.min_capacity <= var.frontend_admin.window_min_capacity && var.frontend_admin.window_min_capacity <= var.frontend_admin.max_capacity
    error_message = "Exigido: 1 <= min_capacity <= window_min_capacity <= max_capacity."
  }
}

variable "bff" {
  description = "BFF/gateway de borda (FastAPI, porta 8080): proxy, mTLS com o Banco do Brasil, SMTP. ATENÇÃO TD-08: guarda transações PIX/Cartão em RAM (MemoryArrecadacaoRepository); com mais de 1 tarefa, GET /api/v1/pagamento/{id} pode cair em instância que não tem o estado. Feche TD-08 antes de confiar no scale-out, ou fixe max_capacity = min_capacity."
  type = object({
    cpu                          = optional(number, 512)
    memory                       = optional(number, 1024)
    min_capacity                 = optional(number, 2)
    window_min_capacity          = optional(number, 4)  # ~40% de 300 req/s / 50 req/s
    max_capacity                 = optional(number, 12) # ~3x
    cpu_target                   = optional(number, 60)
    requests_per_target          = optional(number, 3000) # 50 req/s x 60
    surge_cpu_threshold          = optional(number, 85)
    scale_out_cooldown           = optional(number, 60)
    scale_in_cooldown            = optional(number, 900)
    spot_weight                  = optional(number, 0) # fluxo de pagamento: não usar Spot
    health_check_grace_seconds   = optional(number, 60)
    slow_start_seconds           = optional(number, 30)
    deregistration_delay_seconds = optional(number, 120) # cobrança BB em curso (timeout BB ~20 s no gateway de referência)
  })
  default = {}

  validation {
    condition     = var.bff.min_capacity >= 1 && var.bff.min_capacity <= var.bff.window_min_capacity && var.bff.window_min_capacity <= var.bff.max_capacity
    error_message = "Exigido: 1 <= min_capacity <= window_min_capacity <= max_capacity."
  }
}

variable "backend_candidate" {
  description = "Execution Plane (Spring Boot, porta 8081): inscrições, avaliações, recursos, classificação. É o serviço que mais sofre no pico. Spring leva ~60-90 s para subir => grace e slow_start maiores."
  type = object({
    cpu                          = optional(number, 1024)
    memory                       = optional(number, 2048)
    min_capacity                 = optional(number, 2)
    window_min_capacity          = optional(number, 10)   # ~250 req/s / 30 req/s por tarefa ~ 8,3 + folga
    max_capacity                 = optional(number, 30)   # 30 x 10 conexões = 300 (P7)
    cpu_target                   = optional(number, 55)   # JVM: margem para GC e geração de PDF
    requests_per_target          = optional(number, 1800) # 30 req/s x 60
    surge_cpu_threshold          = optional(number, 85)
    scale_out_cooldown           = optional(number, 60)
    scale_in_cooldown            = optional(number, 900)
    spot_weight                  = optional(number, 0) # grava inscrições: não usar Spot
    health_check_grace_seconds   = optional(number, 180)
    slow_start_seconds           = optional(number, 60)
    deregistration_delay_seconds = optional(number, 120)
  })
  default = {}

  validation {
    condition     = var.backend_candidate.min_capacity >= 1 && var.backend_candidate.min_capacity <= var.backend_candidate.window_min_capacity && var.backend_candidate.window_min_capacity <= var.backend_candidate.max_capacity
    error_message = "Exigido: 1 <= min_capacity <= window_min_capacity <= max_capacity."
  }
}

variable "backend_admin" {
  description = "Control Plane (Spring Boot, porta 8082): editais, cargos, publicações, IAM, credenciais BB. Carga baixa, mas é consultado a cada inscrição (prazos, publicações, permissões)."
  type = object({
    cpu                          = optional(number, 1024)
    memory                       = optional(number, 2048)
    min_capacity                 = optional(number, 2) # no caminho crítico da inscrição
    window_min_capacity          = optional(number, 3)
    max_capacity                 = optional(number, 8)
    cpu_target                   = optional(number, 60)
    requests_per_target          = optional(number, 1800)
    surge_cpu_threshold          = optional(number, 85)
    scale_out_cooldown           = optional(number, 60)
    scale_in_cooldown            = optional(number, 900)
    spot_weight                  = optional(number, 0)
    health_check_grace_seconds   = optional(number, 180)
    slow_start_seconds           = optional(number, 60)
    deregistration_delay_seconds = optional(number, 60)
  })
  default = {}

  validation {
    condition     = var.backend_admin.min_capacity >= 1 && var.backend_admin.min_capacity <= var.backend_admin.window_min_capacity && var.backend_admin.window_min_capacity <= var.backend_admin.max_capacity
    error_message = "Exigido: 1 <= min_capacity <= window_min_capacity <= max_capacity."
  }
}

# ------------------------------------------------------------ bancos de dados ---

variable "database_engine_version" {
  description = "Versão do Aurora PostgreSQL. DÚVIDA: a documentação diz apenas 'PostgreSQL' (o desenvolvimento local usa PostgreSQL 16/Flyway); confirmar versão suportada pelas aplicações."
  type        = string
  default     = "16.6"
}

variable "database_backup_retention_days" {
  description = "Retenção do backup contínuo (PITR). Checklist INF-06: 30 dias."
  type        = number
  default     = 30
}

variable "candidate_database" {
  description = "Banco do backend-candidate (inscrições, notas, recursos). Capacidade em ACU (1 ACU ~ 2 GiB RAM); escala sozinho entre min_acu e max_acu. window_min_acu só é aplicado quando um `apply` roda dentro da janela (o Aurora não tem agendador de ACU): rode `terraform apply` no início do pré-aquecimento (ex.: pipeline agendado)."
  type = object({
    database_name         = optional(string, "user_db") # DÚVIDA: docs citam user_db e 'exam-management' (com hífen) em produção
    min_acu               = optional(number, 1)
    window_min_acu        = optional(number, 4)
    max_acu               = optional(number, 32)
    reader_count          = optional(number, 1)
    reader_promotion_tier = optional(number, 1) # acompanha o escritor: failover sem queda no pico
  })
  default = {}
}

variable "admin_database" {
  description = "Banco do backend-admin (editais, comitê, IAM, publicações, credenciais BB)."
  type = object({
    database_name         = optional(string, "exam_management")
    min_acu               = optional(number, 0.5)
    window_min_acu        = optional(number, 1)
    max_acu               = optional(number, 8)
    reader_count          = optional(number, 1)
    reader_promotion_tier = optional(number, 2)
  })
  default = {}
}

# ------------------------------------------------- configuração das aplicações ---

variable "iam_master_email" {
  description = "E-mail oficial da presidência = conta do Admin Master (IAM_MASTER_EMAIL, AGENTS.md §2.1). Precisa ser @fundaseg.com.br."
  type        = string

  validation {
    condition     = endswith(lower(var.iam_master_email), "@fundaseg.com.br")
    error_message = "O Admin Master exige e-mail @fundaseg.com.br."
  }
}

variable "enable_iam_setup_token" {
  description = "true gera o segredo IAM_SETUP_TOKEN (>= 32 caracteres) para a 1ª instalação em banco VAZIO (/configuracao-inicial). Depois do primeiro acesso, volte para false e reaplique."
  type        = bool
  default     = false
}

variable "bb_ambiente" {
  description = "BB_AMBIENTE do BFF. A documentação só exibe 'homologacao'; DÚVIDA: confirmar o valor de produção aceito pelo BFF."
  type        = string
  default     = "homologacao"
}

variable "smtp_server" {
  description = "Servidor SMTP do BFF (e-mails transacionais). A documentação não indica o provedor."
  type        = string
}

variable "smtp_port" {
  description = "587 (STARTTLS) ou 465 (SSL)."
  type        = number
  default     = 587
}

variable "smtp_username" {
  type = string
}

variable "smtp_sender_email" {
  type = string
}

variable "enable_google_drive" {
  description = "Liga a exportação ao Google Drive (ADR-011). Exige preencher o segredo google-drive-sa-credentials. Na AWS a ADR prevê migrar para Workload Identity Federation (sem chave) — ainda a validar."
  type        = bool
  default     = false
}

# -------------------------------------------------------------------- storage ---

variable "s3_transition_to_ia_days" {
  description = "Dias até mover documentos para S3 Standard-IA. PREMISSA: 180 (documentos de etapas encerradas raramente são lidos)."
  type        = number
  default     = 180
}

variable "s3_noncurrent_retention_days" {
  description = "Retenção de versões antigas dos arquivos. Retenção mínima de 5 anos (ADR-003 / M8-10): 1825 dias. Versões não expiram antes disso."
  type        = number
  default     = 1825
}

# --------------------------------------------------------------------- backup ---

variable "backup_long_term_retention_days" {
  description = "Retenção do backup mensal do AWS Backup (INF-07: 5 anos = 1825 dias)."
  type        = number
  default     = 1825
}

variable "backup_copy_destination_vault_arn" {
  description = "Cofre de DESTINO para cópia externa (INF-07 'externo'). null = sem cópia. DÚVIDA JURÍDICA: copiar para outra região fora do Brasil é transferência internacional de dados (LGPD art. 33); prefira outra CONTA na mesma região."
  type        = string
  default     = null
}

# ----------------------------------------------------------------- observabilidade ---

variable "enable_container_insights" {
  description = "Container Insights do ECS (métricas por serviço/tarefa; custo adicional)."
  type        = bool
  default     = true
}

variable "alarm_email" {
  description = "E-mail que recebe os alarmes (confirme a assinatura SNS). null = cria o tópico sem assinante."
  type        = string
  default     = null
}

variable "alarm_5xx_per_minute" {
  description = "Alarme se um serviço devolver >= N respostas 5xx por minuto, 3 de 5 minutos. PREMISSA."
  type        = number
  default     = 20
}

variable "alarm_p95_latency_seconds" {
  description = "Alarme se o p95 do tempo de resposta passar disso por 5 minutos (P5)."
  type        = number
  default     = 3
}
