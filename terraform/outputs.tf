output "vpc_id" {
  description = "ID of the project VPC"
  value       = aws_vpc.main.id
}

output "vpc_cidr" {
  description = "CIDR block of the project VPC"
  value       = aws_vpc.main.cidr_block
}

output "load_balancer_dns" {
  description = "DNS name of the Application Load Balancer"
  value       = aws_lb.main.dns_name
}

output "k3s_security_group_id" {
  description = "Security group ID for Kubernetes nodes"
  value       = aws_security_group.k3s.id
}

output "postgres_private_ip" {
  description = "Private IP of PostgreSQL"
  value       = aws_instance.postgres.private_ip
}

output "clickhouse_private_ip" {
  description = "Private IP of ClickHouse"
  value       = aws_instance.clickhouse.private_ip
}