data "aws_availability_zones" "available" {
  state = "available"
}

data "aws_caller_identity" "current" {}

data "aws_region" "current" {}

locals {
  # Use exactly two AZs, matching the CDK stack's maxAzs: 2.
  azs = slice(data.aws_availability_zones.available.names, 0, 2)

  # Subnet layout mirrors the CDK three-tier design:
  #   public   /24 — NAT gateway
  #   private  /22 — Fargate tasks, internal ALB, bastion, VPC endpoints
  #   isolated /24 — RDS (no internet route)
  public_subnets   = [for i in range(length(local.azs)) : cidrsubnet(var.vpc_cidr, 8, i)]
  private_subnets  = [for i in range(length(local.azs)) : cidrsubnet(var.vpc_cidr, 6, i + 1)]
  isolated_subnets = [for i in range(length(local.azs)) : cidrsubnet(var.vpc_cidr, 8, i + 12)]

  # Meaningful tags applied to every resource via the provider default_tags.
  # This is the Terraform equivalent of the CDK stack-level tag block.
  common_tags = {
    Project        = "claude-code-with-litellm-and-bedrock"
    Application    = "litellm-bedrock-gateway"
    Component      = "llm-proxy"
    Purpose        = "bedrock-gateway-for-claude-code"
    ManagedBy      = "terraform"
    IaC            = "true"
    Stack          = var.name_prefix
    DeploymentMode = var.internal_mode ? "internal" : "public"
  }

  # Content-addressed image tag: any change to the docker build context
  # produces a new tag, which forces a new ECS task definition + deployment.
  image_content_hash = substr(sha1(join("", [
    filesha1("${path.module}/../docker/Dockerfile"),
    filesha1("${path.module}/../docker/config.yaml"),
    filesha1("${path.module}/../docker/entrypoint.sh"),
    var.litellm_image_tag,
  ])), 0, 12)

  image_uri = "${aws_ecr_repository.litellm.repository_url}:${local.image_content_hash}"

  # Bedrock model identifiers LiteLLM is configured to serve. MUST stay in sync
  # with docker/config.yaml — if you add or remove a model there, update this
  # list so the task role can (only) invoke it. The "global." inference-profile
  # prefix is added where the ARNs are built in ecs.tf.
  bedrock_model_ids = [
    "anthropic.claude-opus-4-8",
    "anthropic.claude-opus-4-7",
    "anthropic.claude-sonnet-4-6",
    "anthropic.claude-haiku-4-5-20251001-v1:0",
  ]
}

locals {
  # Single CloudFront domain (null in internal mode).
  cloudfront_domain = one(aws_cloudfront_distribution.this[*].domain_name)

  # Public base URL handed to LiteLLM (PROXY_BASE_URL) and used as the
  # ANTHROPIC_BASE_URL for Claude Code.
  litellm_url = var.internal_mode ? "http://${aws_lb.this.dns_name}" : "https://${local.cloudfront_domain}"
}
