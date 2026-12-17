variable "name" {
  description = "Nome do serviço dono do banco (ex.: backend-candidate)."
  type        = string
}

variable "name_prefix" {
  description = "Prefixo projeto-ambiente."
  type        = string
}

variable "secret_prefix" {
  description = "Prefixo (caminho) dos segredos no Secrets Manager."
  type        = string
}

variable "vpc_id" {
  type = string
}

variable "subnet_ids" {
  description = "Sub-redes da camada de dados (>= 2 zonas)."
  type        = list(string)
}

variable "kms_key_arn" {
  description = "CMK para cifrar cluster, Performance Insights, logs e segredo."
  type        = string
}

variable "engine_version" {
  description = "Versão do Aurora PostgreSQL (a documentação não fixa a versão)."
  type        = string
}

variable "database_name" {
  description = "Nome do banco lógico."
  type        = string
}

variable "master_username" {
  description = "Usuário dono do banco (usado pela aplicação e pelo Flyway)."
  type        = string
  default     = "app_owner"
}

variable "master_password_version" {
  description = "Incremente para gerar e aplicar uma NOVA senha (cluster + segredo na mesma execução). As tarefas precisam ser reiniciadas depois."
  type        = number
  default     = 1
}

variable "min_acu" {
  description = "Piso de capacidade (ACU). 1 ACU ~ 2 GiB de RAM."
  type        = number
}

variable "max_acu" {
  description = "Teto de capacidade (ACU)."
  type        = number
}

variable "reader_count" {
  description = "Leitores em outras zonas para failover (0 = sem alta disponibilidade do banco)."
  type        = number
}

variable "reader_promotion_tier" {
  description = "0-1: leitor acompanha a capacidade do escritor. 2-15: escala sozinho (mais barato)."
  type        = number
}

variable "backup_retention_days" {
  description = "Retenção do backup contínuo/PITR (máx. 35). INF-06 pede 30 dias."
  type        = number
}

variable "backup_window" {
  description = "Janela de backup (UTC). Evita o job de conciliação das 02:00 America/Sao_Paulo (05:00 UTC)."
  type        = string
  default     = "06:00-07:00"
}

variable "maintenance_window" {
  description = "Janela de manutenção (UTC)."
  type        = string
  default     = "sun:07:30-sun:08:30"
}

variable "deletion_protection" {
  type = bool
}

variable "log_retention_days" {
  type = number
}

variable "slow_query_log_ms" {
  description = "Consultas mais lentas que isso são registradas (ms)."
  type        = number
  default     = 1000
}

variable "secret_recovery_window_days" {
  type = number
}
