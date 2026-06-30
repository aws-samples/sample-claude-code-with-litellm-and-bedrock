# ── Customer-managed KMS key ────────────────────────────────────────────────
# Single CMK used to encrypt at rest: Secrets Manager secrets, the ECR
# repository, RDS storage, and RDS Performance Insights. Key rotation is
# enabled. The default key policy (account root + IAM) governs access; the
# ECS execution role is additionally granted kms:Decrypt in ecs.tf so it can
# read the injected secrets.
resource "aws_kms_key" "this" {
  description             = "CMK for ${var.name_prefix} secrets, RDS, ECR, and Performance Insights"
  deletion_window_in_days = 7
  enable_key_rotation     = true

  # Explicit key policy: give the account root full control so access is then
  # governed by IAM (the standard AWS-managed default), rather than relying on
  # the implicit policy. Service-specific grants (e.g. the ECS execution role's
  # kms:Decrypt) are attached via IAM policies in ecs.tf.
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "EnableIAMUserPermissions"
      Effect    = "Allow"
      Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
      Action    = "kms:*"
      Resource  = "*"
    }]
  })

  tags = {
    Name      = "${var.name_prefix}/cmk"
    Component = "security"
  }
}

resource "aws_kms_alias" "this" {
  name          = "alias/${var.name_prefix}-cmk"
  target_key_id = aws_kms_key.this.key_id
}
