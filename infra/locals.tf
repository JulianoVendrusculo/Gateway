data "aws_caller_identity" "current" {}

locals {
  name_prefix   = "${var.project}-${var.environment}"
  secret_prefix = "${var.project}/${var.environment}"

  # Portas de produção canônicas (AGENTS.md §1.1 — TD-22). Não alterar sem mudar as aplicações.
  ports = {
    "frontend-candidate" = 8010
    "frontend-admin"     = 8011
    "bff"                = 8080
    "backend-candidate"  = 8081
    "backend-admin"      = 8082
  }

  # Health checks. Backends Spring: /actuator/health; BFF: /api/v1/health (pública,
  # sem X-API-Key). DÚVIDA: os frontends Next.js não têm rota de saúde documentada;
  # usa-se "/" aceitando 2xx/3xx (o painel redireciona para o login). Recomenda-se
  # criar /api/health nos dois frontends.
  health_paths = {
    "frontend-candidate" = "/"
    "frontend-admin"     = "/"
    "bff"                = "/api/v1/health"
    "backend-candidate"  = "/actuator/health"
    "backend-admin"      = "/actuator/health"
  }

  health_matchers = {
    "frontend-candidate" = "200-399"
    "frontend-admin"     = "200-399"
    "bff"                = "200"
    "backend-candidate"  = "200"
    "backend-admin"      = "200"
  }

  # ----------------------------------------------------------- URLs e hosts ---

  public_https   = var.public_certificate_arn != null
  internal_https = var.internal_certificate_arn != null

  internal_scheme = local.internal_https ? "https" : "http"
  internal_hosts = {
    "bff"               = "bff.${var.internal_domain}"
    "backend-admin"     = "backend-admin.${var.internal_domain}"
    "backend-candidate" = "backend-candidate.${var.internal_domain}"
  }
  internal_urls = { for k, h in local.internal_hosts : k => "${local.internal_scheme}://${h}" }

  public_hosts = {
    "frontend-candidate" = var.candidate_portal_hostname
    "frontend-admin"     = var.admin_panel_hostname
  }
  public_scheme        = local.public_https ? "https" : "http"
  candidate_portal_url = "${local.public_scheme}://${var.candidate_portal_hostname}"
  admin_panel_url      = "${local.public_scheme}://${var.admin_panel_hostname}"

  # ------------------------------------------------------ janelas de inscrição ---
  #
  # plantimestamp() é fixo entre o plan e o apply da mesma execução.
  #  - windows_live  : janelas cujo fim (+ liberação) ainda não passou
  #  - up_at         : agendamento de pré-aquecimento (null se o momento já passou)
  #  - down_at       : agendamento de liberação do piso
  #  - window_active_now : estamos entre o início do pré-aquecimento e a liberação
  #                        => o piso EFETIVO já é o de janela.
  now = plantimestamp()

  # timeadd() e formatdate() PRESERVAM o deslocamento da data informada (ex.:
  # "08:00:00-03:00" continua em horário local). Como as ações agendadas rodam em
  # UTC, cada data é deslocada pelos minutos do próprio offset antes de formatar:
  #   "...-03:00" => +180 min   |   "...+05:30" => -330 min   |   "...Z" => 0
  # (Comparações com timecmp() usam o instante real e dispensam esse ajuste.)
  utc_shift_minutes = {
    for w in var.registration_windows : w.name => {
      for k, ts in { start = w.start, end = w.end } : k => (
        can(regex("[Zz]$", ts)) ? 0 : (
          (regex("([+-])([0-9]{2}):([0-9]{2})$", ts)[0] == "-" ? 1 : -1) *
          (tonumber(regex("([+-])([0-9]{2}):([0-9]{2})$", ts)[1]) * 60 + tonumber(regex("([+-])([0-9]{2}):([0-9]{2})$", ts)[2]))
        )
      )
    }
  }

  windows_all = [for w in var.registration_windows : {
    name    = w.name
    up_ts   = timeadd(w.start, "-${var.prewarm_minutes}m")
    down_ts = timeadd(w.end, "${var.release_delay_minutes}m")
    # Relógio UTC (hh:mm) correspondente a cada instante, para o agendamento at().
    up_utc   = timeadd(timeadd(w.start, "-${var.prewarm_minutes}m"), "${local.utc_shift_minutes[w.name].start}m")
    down_utc = timeadd(timeadd(w.end, "${var.release_delay_minutes}m"), "${local.utc_shift_minutes[w.name].end}m")
  }]

  windows_live = [for w in local.windows_all : w if timecmp(w.down_ts, local.now) > 0]

  window_active_now = anytrue([for w in local.windows_live : timecmp(w.up_ts, local.now) <= 0])

  scheduled_windows = {
    for w in local.windows_live : w.name => {
      up_at   = timecmp(w.up_ts, local.now) > 0 ? "at(${formatdate("YYYY-MM-DD'T'hh:mm:ss", w.up_utc)})" : null
      down_at = "at(${formatdate("YYYY-MM-DD'T'hh:mm:ss", w.down_utc)})"
    }
  }

  # --------------------------------------------------- buckets / repositórios ---

  # Um bucket por serviço dono de arquivos (ADR-001 / ADR-002 / ADR-006).
  buckets = {
    "backend-admin"     = "${local.name_prefix}-${data.aws_caller_identity.current.account_id}-admin-docs"
    "backend-candidate" = "${local.name_prefix}-${data.aws_caller_identity.current.account_id}-candidate-docs"
  }

  # Origens que o navegador usa para ler/enviar via URL pré-assinada do S3.
  s3_cors_origins = [local.candidate_portal_url, local.admin_panel_url]

  # IMPORTANTE: os nomes de imagem/runtime legados (exam-management, fundaseg-user-be,
  # fundaseg-bff, concurso-platform, fundaseg-fe) permanecem nos ambientes atuais
  # (docs/00-baseline §0). Esta é a "mudança de infraestrutura própria" prevista
  # lá; os recursos AWS novos usam os nomes vigentes dos repositórios.
  ecr_repositories = toset(keys(local.ports))
}
