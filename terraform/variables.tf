variable "region" {
  description = "AWS region to deploy into."
  type        = string
  default     = "us-west-2"
}

variable "name_prefix" {
  description = "Prefix used for resource names and Name tags."
  type        = string
  default     = "litellm-bedrock"
}

variable "internal_mode" {
  description = <<-EOT
    When true, no CloudFront distribution is created and the ALB is reachable
    only from within the VPC via an EC2 Instance Connect bastion. When false
    (default), CloudFront fronts the internal ALB through a VPC origin.
  EOT
  type        = bool
  default     = false
}

variable "waf_web_acl_arn" {
  description = <<-EOT
    Optional pre-existing WAFv2 WebACL ARN (CLOUDFRONT scope, us-east-1).
    Only used in public mode (internal_mode = false).
  EOT
  type        = string
  default     = null
}

variable "litellm_master_key" {
  description = <<-EOT
    Optional LiteLLM proxy master key. If null, a random 48-char key is
    generated and stored in Secrets Manager.
  EOT
  type        = string
  default     = null
  sensitive   = true
}

variable "litellm_image_tag" {
  description = "Upstream LiteLLM database image tag to build from."
  type        = string
  default     = "main-stable"
}

variable "vpc_cidr" {
  description = "CIDR block for the VPC."
  type        = string
  default     = "10.40.0.0/16"
}

variable "db_instance_class" {
  description = "RDS PostgreSQL instance class."
  type        = string
  default     = "db.t3.small"
}

variable "desired_count" {
  description = "Baseline number of LiteLLM Fargate tasks."
  type        = number
  default     = 2
}

variable "min_capacity" {
  description = "Minimum number of Fargate tasks (auto scaling floor)."
  type        = number
  default     = 2
}

variable "max_capacity" {
  description = "Maximum number of Fargate tasks (auto scaling ceiling)."
  type        = number
  default     = 10
}
