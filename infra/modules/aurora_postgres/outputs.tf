output "endpoint" {
  description = "Endpoint do escritor."
  value       = aws_rds_cluster.this.endpoint
}

output "reader_endpoint" {
  description = "Endpoint de leitura (não usado pelas aplicações: a documentação não prevê separação leitura/escrita)."
  value       = aws_rds_cluster.this.reader_endpoint
}

output "port" {
  value = aws_rds_cluster.this.port
}

output "database_name" {
  value = aws_rds_cluster.this.database_name
}

output "credentials_secret_arn" {
  description = "Segredo JSON {username,password}. Referencie com ':username::' / ':password::'."
  value       = aws_secretsmanager_secret.credentials.arn
}

output "security_group_id" {
  value = aws_security_group.db.id
}

output "cluster_id" {
  value = aws_rds_cluster.this.cluster_identifier
}

output "cluster_arn" {
  value = aws_rds_cluster.this.arn
}

output "max_acu" {
  value = var.max_acu
}
