# ------------------------------------------------------------------ identidade ---

variable "name" {
  description = "Nome do serviço (ex.: backend-candidate). Também é o nome do contêiner."
  type        = string
}

variable "short_code" {
  description = "Prefixo curto (<= 5 caracteres) do target group (limite de 32 caracteres do nome)."
  type        = string
}

variable "name_prefix" {
  description = "Prefixo projeto-ambiente."
  type        = string
}

variable "cluster_name" {
  type = string
}

variable "cluster_arn" {
  type = string
}

# --------------------------------------------------------------------- rede ---

variable "vpc_id" {
  type = string
}

variable "subnet_ids" {
  description = "Sub-redes da camada de aplicação."
  type        = list(string)
}

variable "alb_security_group_id" {
  description = "SG do ALB que balanceia este serviço (única origem permitida na porta do contêiner)."
  type        = string
}

# --------------------------------------------------------- balanceador (ALB) ---

variable "listener_arn" {
  description = "Listener (HTTPS, ou HTTP se não houver certificado) onde a regra deste serviço é criada."
  type        = string
}

variable "listener_priority" {
  description = "Prioridade única da regra no listener."
  type        = number
}

variable "host_header" {
  description = "Host que direciona para este serviço (roteamento por host)."
  type        = string
}

variable "alb_arn_suffix" {
  description = "arn_suffix do ALB (métricas e rótulo do autoscaling)."
  type        = string
}

variable "container_port" {
  type = number
}

variable "health_check_path" {
  type = string
}

variable "health_check_matcher" {
  description = "Códigos HTTP considerados saudáveis."
  type        = string
  default     = "200"
}

variable "health_check_grace_seconds" {
  description = "Período em que o ECS ignora health checks reprovados após iniciar a tarefa (cobre a subida da JVM)."
  type        = number
}

variable "slow_start_seconds" {
  description = "Rampa do ALB para tarefas novas (0 desliga; máx. 900)."
  type        = number
}

variable "deregistration_delay_seconds" {
  description = "Tempo de drenagem de conexões ao retirar uma tarefa."
  type        = number
}

# ----------------------------------------------------------------- contêiner ---

variable "image" {
  description = "URI completa da imagem (repositório:tag)."
  type        = string
}

variable "cpu" {
  description = "Unidades de CPU Fargate (256, 512, 1024, 2048, 4096...)."
  type        = number
}

variable "memory" {
  description = "Memória em MiB (deve formar combinação válida com a CPU no Fargate)."
  type        = number
}

variable "cpu_architecture" {
  type    = string
  default = "X86_64"

  validation {
    condition     = contains(["X86_64", "ARM64"], var.cpu_architecture)
    error_message = "Use X86_64 ou ARM64."
  }
}

variable "environment" {
  description = "Variáveis de ambiente NÃO secretas."
  type        = map(string)
  default     = {}
}

variable "secrets" {
  description = "Variáveis de ambiente secretas: nome => ARN do segredo (ou ARN:chave-json::)."
  type        = map(string)
  default     = {}
}

variable "kms_key_arn" {
  description = "CMK que cifra segredos e logs (o papel de execução precisa de kms:Decrypt)."
  type        = string
}

variable "log_retention_days" {
  type = number
}

variable "attach_task_policy" {
  description = "true quando task_policy_json deve ser anexada ao papel da tarefa (booleano separado porque o JSON pode ser desconhecido no plano)."
  type        = bool
  default     = false
}

variable "task_policy_json" {
  description = "Política IAM do papel da tarefa (permissões da aplicação em runtime)."
  type        = string
  default     = null
}

# -------------------------------------------------------------- capacidade ---

variable "base_min_capacity" {
  description = "Piso FORA das janelas (também é a capacidade-base garantida em FARGATE on-demand)."
  type        = number
}

variable "min_capacity" {
  description = "Piso EFETIVO agora (= window_min_capacity se houver janela ativa, senão base_min_capacity)."
  type        = number
}

variable "window_min_capacity" {
  description = "Piso durante as janelas de inscrição (pré-aquecimento)."
  type        = number
}

variable "max_capacity" {
  description = "Teto do autoscaling (controla o custo máximo e protege dependências como o banco)."
  type        = number

  validation {
    condition     = var.max_capacity >= 1
    error_message = "max_capacity deve ser >= 1."
  }
}

variable "windows" {
  description = "Janelas de pré-aquecimento: nome => {up_at (expressão at() em UTC, ou null se já passou), down_at}."
  type = map(object({
    up_at   = optional(string)
    down_at = string
  }))
  default = {}
}

variable "cpu_target" {
  description = "Meta de CPU média (%) do target tracking."
  type        = number
}

variable "requests_per_target" {
  description = "Meta de requisições por tarefa POR MINUTO (ALBRequestCountPerTarget)."
  type        = number
}

variable "surge_cpu_threshold" {
  description = "CPU (%) que dispara o surto (+50%)."
  type        = number
}

variable "scale_out_cooldown" {
  description = "Segundos entre aumentos de capacidade (curto: reagir rápido)."
  type        = number
}

variable "scale_in_cooldown" {
  description = "Segundos entre reduções de capacidade (longo: não devolver capacidade em vales curtos)."
  type        = number
}

variable "spot_weight" {
  description = "Percentual (0-100) do excedente sobre a capacidade-base que roda em FARGATE_SPOT. 0 = nunca usa Spot."
  type        = number

  validation {
    condition     = var.spot_weight >= 0 && var.spot_weight <= 100
    error_message = "spot_weight deve estar entre 0 e 100."
  }
}
