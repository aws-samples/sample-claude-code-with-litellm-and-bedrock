#!/usr/bin/env node
import "source-map-support/register";
import * as cdk from "aws-cdk-lib";
import { LiteLlmBedrockStack } from "../lib/litellm-stack";

import { App, Validations } from "aws-cdk-lib";
import { AwsSolutionsChecks, NIST80053R5Checks } from "cdk-nag";

const app = new cdk.App();

const account =
  app.node.tryGetContext("account") ?? process.env.CDK_DEFAULT_ACCOUNT;

const region =
  app.node.tryGetContext("region") ??
  process.env.CDK_DEFAULT_REGION ??
  "us-west-2";

// --internal / -c internalMode=true  →  internal ALB + EICE bastion, no CloudFront.
const internalMode: boolean =
  app.node.tryGetContext("internalMode") === "true" ||
  app.node.tryGetContext("internalMode") === true;

// Optional WAFv2 CLOUDFRONT-scope WebACL ARN (public mode only).
// Must be in us-east-1.
const wafWebAclArn: string | undefined =
  app.node.tryGetContext("wafWebAclArn") ??
  process.env.WAF_WEB_ACL_ARN ??
  undefined;

// Optional LiteLLM master key. Auto-generated if omitted.
const litellmMasterKey: string | undefined =
  app.node.tryGetContext("litellmMasterKey") ??
  process.env.LITELLM_MASTER_KEY ??
  undefined;

const litellmImageTag: string | undefined =
  app.node.tryGetContext("litellmImageTag") ?? undefined;

new LiteLlmBedrockStack(app, "LiteLlmBedrockStack", {
  env: { account, region },
  description: internalMode
    ? "LiteLLM on ECS Fargate behind an internal ALB, with an EICE bastion and Bedrock PrivateLink."
    : "LiteLLM on ECS Fargate behind an ALB and CloudFront, with Bedrock PrivateLink and RDS PostgreSQL.",
  internalMode,
  wafWebAclArn: internalMode ? undefined : wafWebAclArn,
  litellmMasterKey,
  litellmImageTag,
});

Validations.of(app).addPlugins(new AwsSolutionsChecks(app));
