# ── Security group for interface VPC endpoints ──────────────────────────────
resource "aws_security_group" "endpoints" {
  name_prefix = "${var.name_prefix}-endpoints-"
  description = "Allow HTTPS from private subnets to interface endpoints"
  vpc_id      = aws_vpc.this.id

  tags = {
    Name      = "${var.name_prefix}/endpoint-sg"
    Component = "network"
  }
}

# Ingress on 443 is granted explicitly from the task SG (and bastion SG in
# internal mode) — see ecs.tf / bastion.tf.

# ── Interface endpoints (PrivateLink) ───────────────────────────────────────
locals {
  interface_endpoints = {
    bedrock_runtime = "bedrock-runtime"
    bedrock         = "bedrock"
    secretsmanager  = "secretsmanager"
    logs            = "logs"
    ecr_api         = "ecr.api"
    ecr_dkr         = "ecr.dkr"
  }
}

resource "aws_vpc_endpoint" "interface" {
  for_each = local.interface_endpoints

  vpc_id              = aws_vpc.this.id
  service_name        = "com.amazonaws.${data.aws_region.current.region}.${each.value}"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = aws_subnet.private[*].id
  security_group_ids  = [aws_security_group.endpoints.id]
  private_dns_enabled = true

  tags = {
    Name      = "${var.name_prefix}/endpoint/${each.key}"
    Component = "network"
  }
}

# ── S3 gateway endpoint (free, needed for ECR layer pulls) ──────────────────
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.this.id
  service_name      = "com.amazonaws.${data.aws_region.current.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.private.id]

  tags = {
    Name      = "${var.name_prefix}/endpoint/s3"
    Component = "network"
  }
}
