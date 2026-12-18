resource "aws_instance" "postgres_replica" {
  ami                    = data.aws_ami.ubuntu.id
  instance_type          = "t3.small"
  subnet_id              = aws_subnet.db[1].id
  vpc_security_group_ids = [aws_security_group.postgres.id]
  iam_instance_profile   = "LabInstanceProfile"

  user_data = <<-EOT
    #!/bin/bash
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y postgresql-14
    systemctl stop postgresql
  EOT

  root_block_device {
    volume_size = 20
    volume_type = "gp3"
  }

  tags = {
    Name = "${var.resource_prefix}-postgres-replica"
    Role = "database-replica"
  }
}

output "postgres_replica_private_ip" {
  value = aws_instance.postgres_replica.private_ip
}