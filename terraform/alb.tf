# ── ALB security group ──────────────────────────────────────────────────────
# Always internal. Ingress is granted explicitly: from the CloudFront
# origin-facing prefix list in public mode (cloudfront.tf), or from the
# bastion SG in internal mode (bastion.tf). No 0.0.0.0/0 rule.
resource "aws_security_group" "alb" {
  name_prefix = "${var.name_prefix}-alb-"
  description = "LiteLLM internal ALB"
  vpc_id      = aws_vpc.this.id

  # checkov:skip=CKV_AWS_382:All-outbound egress so the ALB can reach its in-VPC targets and health-check them; the ALB is internal and ingress is tightly scoped.
  egress {
    description = "All outbound"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name      = "${var.name_prefix}/alb-sg"
    Component = "network"
  }
}

# ── Internal ALB ────────────────────────────────────────────────────────────
resource "aws_lb" "this" {
  # checkov:skip=CKV_AWS_91:DEMO — ALB access logging is off (internal-only ALB). For production, enable access logs to an S3 bucket.
  # checkov:skip=CKV2_AWS_20:Internal ALB; HTTP→HTTPS redirect is unnecessary — TLS terminates at CloudFront (public mode) or never leaves the VPC (internal mode).
  name_prefix        = "litllm"
  internal           = true
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb.id]
  subnets            = aws_subnet.private[*].id

  enable_deletion_protection = true

  # Drop malformed HTTP headers at the edge of the ALB.
  drop_invalid_header_fields = true

  tags = {
    Name      = "${var.name_prefix}/alb"
    Component = "network"
  }
}

resource "aws_lb_target_group" "this" {
  # checkov:skip=CKV_AWS_378:Internal ALB→ECS traffic is HTTP within private subnets; TLS terminates at CloudFront. Bring a custom domain + ACM cert for end-to-end TLS.
  name_prefix = "litllm"
  port        = 4000
  protocol    = "HTTP"
  vpc_id      = aws_vpc.this.id
  target_type = "ip"

  health_check {
    path                = "/health/liveliness"
    protocol            = "HTTP"
    matcher             = "200"
    interval            = 30
    timeout             = 10
    healthy_threshold   = 2
    unhealthy_threshold = 5
  }

  tags = {
    Name      = "${var.name_prefix}/target-group"
    Component = "network"
  }

  lifecycle {
    create_before_destroy = true
  }
}

# The ALB is internal and listens on HTTP/80 by design: TLS is terminated at
# CloudFront (public mode) or the connection never leaves the VPC (internal
# mode, reached over an SSH tunnel). An HTTPS listener would require an ACM
# certificate for a custom domain — the ELB's AWS-assigned DNS name cannot
# hold a publicly trusted certificate. To enable end-to-end TLS, bring your
# own domain + ACM cert and add an HTTPS listener with a TLS 1.2+ policy.
resource "aws_lb_listener" "http" {
  # checkov:skip=CKV_AWS_2:Internal ALB; TLS terminates at CloudFront. See note above.
  # checkov:skip=CKV_AWS_103:HTTPS/TLS 1.2 listener requires a custom domain + ACM cert (not available in this sample).
  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP" # nosemgrep: insecure-load-balancer-tls-version

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.this.arn
  }

  tags = {
    Component = "network"
  }
}
