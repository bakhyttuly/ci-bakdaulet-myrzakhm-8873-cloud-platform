resource "aws_ecr_repository" "app" {
  name                 = "${var.resource_prefix}-app"
  image_tag_mutability = "IMMUTABLE"
  force_delete         = true

  image_scanning_configuration {
    scan_on_push = true
  }

  tags = {
    Project = var.resource_prefix
  }
}

output "ecr_repository_url" {
  value = aws_ecr_repository.app.repository_url
}
