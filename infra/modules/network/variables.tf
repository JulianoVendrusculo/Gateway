variable "name_prefix" {
  description = "Prefixo de nomes (projeto-ambiente)."
  type        = string
}

variable "vpc_cidr" {
  description = "CIDR da VPC (/16 recomendado: o módulo deriva as sub-redes dele)."
  type        = string
}

variable "az_count" {
  description = "Número de zonas de disponibilidade (mínimo 2 para alta disponibilidade)."
  type        = number

  validation {
    condition     = var.az_count >= 2 && var.az_count <= 6
    error_message = "Use entre 2 e 6 zonas."
  }
}

variable "single_nat_gateway" {
  description = "true = um único NAT (mais barato, mas ponto único de falha de saída). false = um NAT por zona."
  type        = bool
}

variable "enable_flow_logs" {
  description = "Registra no CloudWatch o tráfego REJEITADO da VPC."
  type        = bool
}

variable "flow_log_retention_days" {
  description = "Retenção dos flow logs."
  type        = number
}

variable "kms_key_arn" {
  description = "CMK usada para cifrar o log group dos flow logs (a política da chave deve permitir o CloudWatch Logs)."
  type        = string
}
