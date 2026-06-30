# ── ECR repository for the LiteLLM image ────────────────────────────────────
resource "aws_ecr_repository" "litellm" {
  # checkov:skip=CKV_AWS_51:DEMO — Mutable tags so redeploys can re-push the same content-hash tag and the mutable upstream LiteLLM tag works. For production, use IMMUTABLE tags and pin the image to a digest (see README "Security").
  name                 = "${var.name_prefix}/litellm"
  image_tag_mutability = "MUTABLE"
  force_delete         = true

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "KMS"
    kms_key         = aws_kms_key.this.arn
  }

  tags = {
    Name      = "${var.name_prefix}/ecr"
    Component = "container-registry"
  }
}

# Build the LiteLLM image from the shared ../docker context and push it to ECR.
# This is the Terraform equivalent of CDK's ContainerImage.fromAsset(): the
# image is built locally (Docker must be running) and pushed under a
# content-addressed tag so any change to the build context triggers a new
# ECS task definition + rolling deploy.
resource "null_resource" "docker_build_push" {
  triggers = {
    image_uri = local.image_uri
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      aws ecr get-login-password --region ${var.region} \
        | docker login --username AWS --password-stdin ${aws_ecr_repository.litellm.repository_url}
      docker build \
        --platform linux/amd64 \
        --build-arg LITELLM_IMAGE_TAG=${var.litellm_image_tag} \
        -t ${local.image_uri} \
        ${path.module}/../docker
      docker push ${local.image_uri}
    EOT
  }
}
