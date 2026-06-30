output "litellm_url" {
  description = "Set this as ANTHROPIC_BASE_URL for Claude Code."
  value       = local.litellm_url
}

output "alb_dns_name" {
  description = "Internal ALB DNS. CloudFront origin in public mode; tunnel target in internal mode."
  value       = aws_lb.this.dns_name
}

output "deployment_mode" {
  description = "Deployment mode: public (CloudFront) or internal (bastion)."
  value       = var.internal_mode ? "internal" : "public"
}

output "cloudfront_domain_name" {
  description = "CloudFront distribution domain (public mode only)."
  value       = local.cloudfront_domain
}

output "waf_web_acl_arn" {
  description = "WAFv2 WebACL ARN attached to CloudFront (if any)."
  value       = var.waf_web_acl_arn
}

output "master_key_secret_arn" {
  description = "Secrets Manager ARN for the LiteLLM master key."
  value       = aws_secretsmanager_secret.master_key.arn
}

output "ui_credentials_secret_arn" {
  description = "Secrets Manager ARN for the admin UI username/password."
  value       = aws_secretsmanager_secret.ui_credentials.arn
}

output "db_secret_arn" {
  description = "Secrets Manager ARN for the RDS credentials."
  value       = aws_secretsmanager_secret.db.arn
}

output "get_admin_ui_login" {
  description = "Run this to print the admin UI username and password (JSON)."
  value = format(
    "aws secretsmanager get-secret-value --secret-id %s --region %s --query SecretString --output text",
    aws_secretsmanager_secret.ui_credentials.arn,
    var.region,
  )
}

output "get_master_key" {
  description = "Run this to print the LiteLLM master key (ANTHROPIC_API_KEY)."
  value = format(
    "aws secretsmanager get-secret-value --secret-id %s --region %s --query SecretString --output text",
    aws_secretsmanager_secret.master_key.arn,
    var.region,
  )
}

output "bastion_instance_id" {
  description = "Bastion EC2 instance ID — use with EC2 Instance Connect (internal mode only)."
  value       = one(aws_instance.bastion[*].id)
}

output "eice_id" {
  description = "EC2 Instance Connect Endpoint ID (internal mode only)."
  value       = one(aws_ec2_instance_connect_endpoint.this[*].id)
}

output "ssh_tunnel_command" {
  description = "Run this to forward localhost:4000 → internal ALB:80 via EICE (internal mode only)."
  value = var.internal_mode ? format(
    "aws ec2-instance-connect ssh --instance-id %s --connection-type eice --local-forwarding 4000:%s:80",
    one(aws_instance.bastion[*].id),
    aws_lb.this.dns_name,
  ) : null
}
