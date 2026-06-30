terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.72.0"
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.6.0"
    }
    null = {
      source  = "hashicorp/null"
      version = ">= 3.2.0"
    }
  }
}

# Primary provider. default_tags propagate to every taggable resource created
# by this provider, which is the Terraform equivalent of the stack-level
# cdk.Tags.of(this) block in the CDK version.
provider "aws" {
  region = var.region

  default_tags {
    tags = local.common_tags
  }
}
