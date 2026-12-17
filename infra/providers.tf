provider "aws" {
  region = var.aws_region

  default_tags {
    tags = merge(
      {
        Project     = var.project
        Environment = var.environment
        ManagedBy   = "terraform"
        System      = "plataforma-de-concursos-fundaseg"
      },
      var.extra_tags,
    )
  }
}

provider "random" {}
