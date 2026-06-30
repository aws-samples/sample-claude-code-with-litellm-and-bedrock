# ── Public mode: CloudFront VPC origin → internal ALB ───────────────────────
# Everything here is created only when internal_mode = false.

# CloudFront origin-facing managed prefix list (region-specific ID resolved
# at plan time). Used to lock the ALB SG to CloudFront only.
data "aws_ec2_managed_prefix_list" "cloudfront" {
  count = var.internal_mode ? 0 : 1
  name  = "com.amazonaws.global.cloudfront.origin-facing"
}

resource "aws_security_group_rule" "alb_from_cloudfront" {
  count             = var.internal_mode ? 0 : 1
  type              = "ingress"
  from_port         = 80
  to_port           = 80
  protocol          = "tcp"
  security_group_id = aws_security_group.alb.id
  prefix_list_ids   = [data.aws_ec2_managed_prefix_list.cloudfront[0].id]
  description       = "CloudFront origin-facing prefix list to internal ALB"
}

# VPC origin: a service-managed ENI that CloudFront provisions into the VPC so
# it can reach the internal ALB privately.
resource "aws_cloudfront_vpc_origin" "alb" {
  count = var.internal_mode ? 0 : 1

  vpc_origin_endpoint_config {
    name                   = "${var.name_prefix}-alb-origin"
    arn                    = aws_lb.this.arn
    http_port              = 80
    https_port             = 443
    origin_protocol_policy = "http-only"

    origin_ssl_protocols {
      quantity = 1
      items    = ["TLSv1.2"]
    }
  }

  tags = {
    Name      = "${var.name_prefix}/vpc-origin"
    Component = "edge"
  }
}

# ── Access-log bucket for the CloudFront distribution ───────────────────────
resource "aws_s3_bucket" "cf_logs" {
  count         = var.internal_mode ? 0 : 1
  bucket_prefix = "${var.name_prefix}-cf-logs-"
  force_destroy = true

  # checkov:skip=CKV_AWS_18:This IS the access-log sink; enabling access logging on it would recurse.
  # checkov:skip=CKV_AWS_144:Cross-region replication is unnecessary for sample CloudFront access logs.
  # checkov:skip=CKV2_AWS_62:Event notifications are not needed for a log sink.
  # checkov:skip=CKV2_AWS_61:A lifecycle policy is optional for this sample log sink.
  # checkov:skip=CKV_AWS_145:CloudFront standard logging does not support SSE-KMS; this bucket uses SSE-S3 (AES256) via aws_s3_bucket_server_side_encryption_configuration.cf_logs.
  # checkov:skip=CKV_AWS_21:Versioning IS enabled via the dedicated aws_s3_bucket_versioning.cf_logs resource (Checkov's count-indexed graph linking misses it).
  # checkov:skip=CKV2_AWS_6:A public access block IS attached via the dedicated aws_s3_bucket_public_access_block.cf_logs resource (Checkov's count-indexed graph linking misses it).
  tags = {
    Name      = "${var.name_prefix}/cf-logs"
    Component = "edge"
  }
}

# ACLs must be enabled (BucketOwnerPreferred) so CloudFront can grant the log
# delivery group write access to this bucket.
resource "aws_s3_bucket_ownership_controls" "cf_logs" {
  count  = var.internal_mode ? 0 : 1
  bucket = aws_s3_bucket.cf_logs[0].id

  # checkov:skip=CKV2_AWS_65:ACLs must stay enabled (BucketOwnerPreferred) so CloudFront can grant the log-delivery group write access; disabling ACLs would break CloudFront standard logging.
  rule {
    object_ownership = "BucketOwnerPreferred"
  }
}

resource "aws_s3_bucket_public_access_block" "cf_logs" {
  count                   = var.internal_mode ? 0 : 1
  bucket                  = aws_s3_bucket.cf_logs[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "cf_logs" {
  count  = var.internal_mode ? 0 : 1
  bucket = aws_s3_bucket.cf_logs[0].id

  # checkov:skip=CKV_AWS_145:CloudFront standard logging does not support SSE-KMS; SSE-S3 (AES256) is used.
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_versioning" "cf_logs" {
  count  = var.internal_mode ? 0 : 1
  bucket = aws_s3_bucket.cf_logs[0].id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_cloudfront_distribution" "this" {
  count   = var.internal_mode ? 0 : 1
  enabled = true
  comment = "LiteLLM proxy — Bedrock gateway for Claude Code"

  # The default CloudFront certificate only supports the CloudFront-managed
  # minimum protocol version and cannot be raised to TLSv1.2_2021. Enforcing a
  # TLS 1.2+ viewer policy requires a custom domain + ACM certificate. Bring
  # your own domain to satisfy this in production.
  # checkov:skip=CKV_AWS_174:Default CF certificate; TLSv1.2_2021 requires a custom domain + ACM cert.
  # checkov:skip=CKV2_AWS_42:DEMO — Uses the default *.cloudfront.net certificate. For production, bring a custom domain + ACM certificate.
  # checkov:skip=CKV_AWS_310:DEMO — Single VPC origin (the internal ALB); no origin failover/origin group is configured for this sample.
  # checkov:skip=CKV_AWS_374:DEMO — No geo restriction; the demo has no data-residency/geo-blocking requirement. Configure geo_restriction for production.
  # checkov:skip=CKV2_AWS_47:DEMO — No WAF attached by default, so the Log4j AMR cannot be configured. Attach a WAFv2 WebACL (waf_web_acl_arn) with the managed rule group for production.
  # checkov:skip=CKV2_AWS_32:A managed response headers policy (SecurityHeadersPolicy) is attached via response_headers_policy_id in default_cache_behavior; Checkov does not detect the managed-policy reference.

  http_version    = "http2and3"
  price_class     = "PriceClass_100"
  web_acl_id      = var.waf_web_acl_arn
  is_ipv6_enabled = true

  # LiteLLM serves no index.html, so a request to "/" must resolve to a path the
  # origin actually serves. The admin UI lives at "/ui", so we point the default
  # root object there: CloudFront fetches "/ui" for the bare "/" request, which
  # LiteLLM serves (redirecting to /ui/), instead of 404ing on "/index.html".
  default_root_object = "ui"

  logging_config {
    bucket          = aws_s3_bucket.cf_logs[0].bucket_domain_name
    include_cookies = false
    prefix          = "cloudfront/"
  }

  origin {
    origin_id   = "alb-vpc-origin"
    domain_name = aws_lb.this.dns_name

    vpc_origin_config {
      vpc_origin_id = aws_cloudfront_vpc_origin.alb[0].id
    }
  }

  default_cache_behavior {
    target_origin_id       = "alb-vpc-origin"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods         = ["GET", "HEAD"]
    compress               = true

    # Managed policies:
    #   CachingDisabled, AllViewer, SecurityHeadersPolicy
    cache_policy_id            = "4135ea2d-6df8-44a3-9df3-4b5a84be39ad"
    origin_request_policy_id   = "216adef6-5c7f-47e4-b989-5492eafa07d3"
    response_headers_policy_id = "67f7725c-6f97-4210-82d7-5512b31e9d03"
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    # nosemgrep: aws-insecure-cloudfront-distribution-tls-version
    cloudfront_default_certificate = true
  }

  depends_on = [aws_s3_bucket_ownership_controls.cf_logs]

  tags = {
    Name      = "${var.name_prefix}/distribution"
    Component = "edge"
  }
}
