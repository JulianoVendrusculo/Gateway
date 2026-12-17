output "vpc_id" {
  value = aws_vpc.this.id
}

output "vpc_cidr" {
  value = aws_vpc.this.cidr_block
}

output "public_subnet_ids" {
  value = aws_subnet.public[*].id
}

output "private_subnet_ids" {
  value = aws_subnet.private[*].id
}

output "database_subnet_ids" {
  value = aws_subnet.database[*].id
}

output "availability_zones" {
  value = local.azs
}

output "nat_public_ips" {
  description = "IPs fixos de saída das tarefas (útil se o Banco do Brasil ou outro parceiro exigir allowlist de IP)."
  value       = aws_eip.nat[*].public_ip
}
