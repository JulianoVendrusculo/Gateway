terraform {
  # >= 1.11: recursos efêmeros e atributos write-only (senhas dos bancos não vão para o state).
  required_version = ">= 1.11.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.7"
    }
  }

  # ESTADO REMOTO (obrigatório fora de testes): o state contém os segredos
  # compartilhados gerados por random_password (JWT, segredo interno, chaves do
  # BFF). Use backend S3 com SSE-KMS, versionamento e bloqueio (use_lockfile).
  # Crie o bucket/chave fora deste projeto e descomente:
  #
  # backend "s3" {
  #   bucket       = "<bucket-de-estado>"
  #   key          = "plataforma-concursos/prod/terraform.tfstate"
  #   region       = "sa-east-1"
  #   encrypt      = true
  #   kms_key_id   = "<arn-da-cmk-de-estado>"
  #   use_lockfile = true
  # }
}
