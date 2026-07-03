# claude-code-with-litellm-and-bedrock

Deploy [LiteLLM](https://github.com/BerriAI/litellm) (open-source) on ECS Fargate to use Claude Code with Amazon Bedrock models, including per-user limits, team budgets, usage logs and granular cost tracking. Available to deploy with AWS CDK or Terraform, in public (CloudFront) or internal (VPC-only) modes.

You can deploy with either **AWS CDK** (TypeScript) or **Terraform**. Both options share the same Docker image and `docker/config.yaml`.

> ⚠️ **Not production ready.** This sample is for demonstration purposes only. It is provided "as is" to illustrate the architecture and get you started quickly, and it deliberately trades production hardening for simplicity and low cost. **Do not deploy it as-is for production or any internet-exposed/sensitive workload.** You are responsible for reviewing, hardening, and operating it to meet your own security, compliance, availability, and operational requirements. The [Security](#security) section lists the specific hardening steps you must implement before any production use.
>
> A more complete Guidance is available [here](https://github.com/aws-solutions-library-samples/guidance-for-multi-provider-generative-ai-gateway-on-aws.git) and described in the following [Builder Center Blog post](https://builder.aws.com/content/38FlN6HPBRK6WN6g9tRZD0DqZ3u/scale-claude-code-to-hundreds-of-developers-using-amazon-bedrock-with-self-managed-usage-limits) 

## Architecture

See [docs/architecture.md](docs/architecture.md) for detailed diagrams (rendered) and a component breakdown of both modes.

Two deployment modes are available with either IaC tool:

### Public mode (default)

![LiteLLM on Bedrock — public mode](docs/litellm-public-mode.png)

- HTTPS endpoint via CloudFront (`https://<distribution>.cloudfront.net`)
- The ALB is **internal**; CloudFront reaches it over a VPC origin (service-managed ENI)
- The ALB security group only allows ingress from the CloudFront origin-facing managed prefix list
- Optional WAFv2 WebACL (CLOUDFRONT scope) for IP allow-listing, rate limiting, etc.

> ⚠️ Public mode puts the gateway on the public internet, gated only by its LiteLLM API keys. As shipped it has **no WAF, no access logging, and no custom-domain TLS**. Treat it as a demo only and complete the [Security](#security) hardening steps before exposing the URL to anyone.

### Internal mode

![LiteLLM on Bedrock — internal mode](docs/litellm-internal-mode.png)

- No public endpoint — the ALB is only reachable from within the VPC
- Access via `aws ec2-instance-connect ssh` with local port forwarding (no SSH key, no VPN required)
- Suitable for environments where all traffic must stay private

---

## Prerequisites

| Tool            | Needed for | Notes                                                      |
| --------------- | ---------- | ---------------------------------------------------------- |
| AWS CLI         | both       | Configured (`aws configure` / SSO / env vars)              |
| Docker          | both       | Running — the LiteLLM image is built locally during deploy |
| Node.js ≥ 18    | CDK        | AWS CDK is installed via `npm install` (no global needed)  |
| Terraform ≥ 1.5 | Terraform  | Plus the AWS provider, downloaded by `terraform init`      |

Bedrock model access must be enabled in your AWS account for the models listed in `docker/config.yaml`.

---

## Option A — Deploy with CDK

All CDK code lives in [`cdk/`](cdk). Run commands from there.

```bash
cd cdk
npm install                 # install dependencies (includes the CDK CLI)
npx cdk bootstrap           # one-time per account/region

# Public mode (CloudFront + internal ALB) — the default
npx cdk deploy

# Internal mode (internal ALB + EC2 Instance Connect bastion)
npx cdk deploy -c internalMode=true
```

### CDK context options

Pass these with `-c key=value`:

| Context key        | Purpose                                                           |
| ------------------ | ----------------------------------------------------------------- |
| `internalMode`     | `true` for internal mode (no CloudFront). Default `false`.        |
| `region`           | Target AWS region. Default `us-west-2`.                           |
| `wafWebAclArn`     | WAFv2 WebACL ARN (public mode only, us-east-1, CLOUDFRONT scope). |
| `litellmMasterKey` | Specific LiteLLM master key (auto-generated if omitted).          |
| `litellmImageTag`  | LiteLLM Docker image tag. Default `main-stable`.                  |

Examples:

```bash
npx cdk deploy -c region=eu-west-1
npx cdk deploy -c wafWebAclArn=arn:aws:wafv2:us-east-1:111122223333:global/webacl/my-acl/abcd
npx cdk deploy -c internalMode=true -c region=eu-west-1
```

Environment variable equivalents also work: `WAF_WEB_ACL_ARN`, `LITELLM_MASTER_KEY`, `CDK_DEFAULT_REGION`.

### Destroy (CDK)

```bash
cd cdk
npx cdk destroy
```

---

## Option B — Deploy with Terraform

All Terraform code lives in [`terraform/`](terraform). It builds and pushes the
LiteLLM image to ECR (via a `local-exec` Docker build) and provisions the same
VPC, RDS, ECS, ALB, CloudFront/bastion stack as the CDK version.

```bash
cd terraform
terraform init

# Public mode (default)
terraform apply

# Internal mode
terraform apply -var internal_mode=true
```

### Terraform variables

| Variable             | Purpose                                                           |
| -------------------- | ----------------------------------------------------------------- |
| `region`             | Target AWS region. Default `us-west-2`.                           |
| `internal_mode`      | `true` for internal mode (no CloudFront). Default `false`.        |
| `waf_web_acl_arn`    | WAFv2 WebACL ARN (public mode only, us-east-1, CLOUDFRONT scope). |
| `litellm_master_key` | Specific LiteLLM master key (auto-generated if omitted).          |
| `litellm_image_tag`  | LiteLLM Docker image tag. Default `main-stable`.                  |

Copy `terraform.tfvars.example` to `terraform.tfvars` to set these persistently, or pass `-var key=value` on the command line.

```bash
terraform apply -var region=eu-west-1
terraform apply -var 'waf_web_acl_arn=arn:aws:wafv2:us-east-1:111122223333:global/webacl/my-acl/abcd'
terraform apply -var internal_mode=true -var region=eu-west-1
```

### Destroy (Terraform)

```bash
cd terraform
terraform destroy
```

> Terraform takes a final RDS snapshot on destroy (`skip_final_snapshot = false`). The snapshot is **not** deleted automatically — remove it from the RDS console if no longer needed.

---

## Outputs

Both tools expose the same information. The key one is the LiteLLM URL to use as `ANTHROPIC_BASE_URL`.

| Information                     | CDK output               | Terraform output            |
| ------------------------------- | ------------------------ | --------------------------- |
| LiteLLM endpoint URL            | `LiteLlmUrl`             | `litellm_url`               |
| ALB DNS name                    | `AlbDnsName`             | `alb_dns_name`              |
| CloudFront domain (public mode) | `CloudFrontDomainName`   | `cloudfront_domain_name`    |
| Master key secret ARN           | `MasterKeySecretArn`     | `master_key_secret_arn`     |
| Admin UI credentials secret ARN | `UiCredentialsSecretArn` | `ui_credentials_secret_arn` |
| Bastion instance ID (internal)  | `BastionInstanceId`      | `bastion_instance_id`       |
| Ready-to-run SSH tunnel command | `SshTunnelCommand`       | `ssh_tunnel_command`        |

Retrieve a Terraform output any time with `terraform output <name>` (run from `terraform/`).

---

## Connecting Claude Code

Claude Code needs two things: the LiteLLM endpoint (`ANTHROPIC_BASE_URL`) and an API key (`ANTHROPIC_API_KEY`). For the key, **create a scoped virtual key — don't hand Claude Code the master key.**

> ⚠️ **Use a virtual key, not the master key.** The LiteLLM master key is an admin
> credential: it can mint keys, change budgets, and read every team's spend — treat
> it like a root password.

### 1. Reach the endpoint

**Public mode** — the `LiteLlmUrl` / `litellm_url` output is the CloudFront HTTPS URL. Use it directly:

```bash
export ANTHROPIC_BASE_URL=https://<your-cloudfront-domain>.cloudfront.net
```

**Internal mode** — open the EICE tunnel first and keep this terminal open. The `SshTunnelCommand` / `ssh_tunnel_command` output has the exact command pre-filled:

```bash
aws ec2-instance-connect ssh \
  --instance-id <bastion-instance-id> \
  --connection-type eice \
  --local-forwarding 4000:<alb-dns-name>:80
```

> This opens an SSH session to the bastion through the EC2 Instance Connect Endpoint and forwards `localhost:4000` to the internal ALB on port 80. Keep the session open while you use Claude Code. (`open-tunnel` only reaches a port on the bastion itself, so `ssh --local-forwarding` is what hops on to the ALB.)

The endpoint is then the local end of the tunnel:

```bash
export ANTHROPIC_BASE_URL=http://localhost:4000
```

### 2. Create a virtual key

Use either the admin UI or the API. Both talk to the endpoint from step 1, so for internal mode the tunnel must be open.

**Option A — admin UI**

1. Open `<endpoint>/ui` and log in as `admin` (see [LiteLLM admin UI](#litellm-admin-ui) for the credentials).
2. Go to **Virtual Keys → + Create New Key**.
3. Select the models the key may use, and optionally set a team, max budget, and rate limits.
4. Create the key and copy the generated `sk-...` value — it is shown only once.

**Option B — API (`/key/generate`)**

See the [LiteLLM virtual keys docs](https://docs.litellm.ai/docs/proxy/virtual_keys) for the request format and all supported parameters (budgets, rate limits, expiry, etc.).

### 3. Point Claude Code at the virtual key

```bash
# ANTHROPIC_BASE_URL is already exported from step 1
export ANTHROPIC_API_KEY=sk-...   # the virtual key from step 2 — never the master key

claude
```

---

## LiteLLM admin UI

The LiteLLM admin UI is served at `/ui` on the same endpoint:

- Public mode: `https://<cloudfront-domain>/ui`
- Internal mode (tunnel open): `http://localhost:4000/ui`

Log in with username `admin` and the password from the UI credentials secret. The
`GetAdminUiLogin` (CDK) / `get_admin_ui_login` (Terraform) output prints the
exact command:

```bash
aws secretsmanager get-secret-value \
  --secret-id <UiCredentialsSecretArn> --region <region> \
  --query SecretString --output text
# => {"username":"admin","password":"..."}
```

> Use the **UI credentials** secret here — not the master key or a virtual key.
> Virtual keys are for Claude Code (`ANTHROPIC_API_KEY`) and the master key is for
> admin API calls like `/key/generate`; neither is accepted as a UI password.

---

## Adding or changing models

Edit [`docker/config.yaml`](docker/config.yaml) (shared by both CDK and Terraform) to include the model ID you need, then redeploy. The file is baked into the container image at build time.

For example, to include Claude Opus 4.8 with the European endpoint:

```yaml
model_list:
  - model_name: claude-opus-4-8
    litellm_params:
      model: bedrock/converse/eu.anthropic.claude-opus-4-8
```

After editing, redeploy with `npx cdk deploy` or `terraform apply`. Both compute a content hash of the `docker/` build context, so a config change produces a new image and a rolling ECS deploy.

> **Also update the IAM allow-list.** The task role is scoped to only the models in `docker/config.yaml`. When you add a model, add its identifier to `bedrockModelIds` in `cdk/lib/litellm-stack.ts` (CDK) or `bedrock_model_ids` in `terraform/locals.tf` (Terraform), or Bedrock will deny invocations of the new model.

---

## Auto scaling

The ECS service is wired up with Application Auto Scaling on three signals (identical in CDK and Terraform):

| Signal              | Target          | Scale-out cooldown | Scale-in cooldown |
| ------------------- | --------------- | ------------------ | ----------------- |
| CPU utilization     | 60%             | 60 s               | 120 s             |
| Memory utilization  | 70%             | 60 s               | 120 s             |
| Requests per target | 50 req/min/task | 60 s               | 120 s             |

Capacity stays between 2 and 10 tasks by default. To change the bounds:

- **CDK** — edit the `autoScaleTaskCount` block in `cdk/lib/litellm-stack.ts`.
- **Terraform** — set `min_capacity` / `max_capacity` (or edit `terraform/autoscaling.tf`).

You can also temporarily pin the service count from the console/CLI without redeploying (`aws ecs update-service ... --desired-count N`). The Terraform service ignores `desired_count` changes after the first apply so auto scaling stays in control.

---

## Resource tagging

Every resource is tagged for cost allocation and ownership. The CDK applies stack-level tags via `cdk.Tags.of(this)`; Terraform applies the same set via the provider `default_tags` block. Both also set a `Name` tag (and a `Component` tag for major resources).

| Tag              | Value                                                                        |
| ---------------- | ---------------------------------------------------------------------------- |
| `Project`        | `claude-code-with-litellm-and-bedrock`                                       |
| `Application`    | `litellm-bedrock-gateway`                                                    |
| `Component`      | `llm-proxy` (or per-resource, e.g. `database`, `network`, `edge`, `bastion`) |
| `Purpose`        | `bedrock-gateway-for-claude-code`                                            |
| `ManagedBy`      | `aws-cdk` or `terraform`                                                     |
| `IaC`            | `true`                                                                       |
| `Stack`          | stack / name prefix                                                          |
| `DeploymentMode` | `public` or `internal`                                                       |

---

## Cost

This stack provisions billable AWS resources, so it accrues cost for as long as it is deployed — whether or not you send any traffic. The main cost drivers are the always-on infrastructure: the **ECS Fargate** tasks (billed per vCPU-second and GB-second, and scaled out under load), the **RDS PostgreSQL** instance (billed per instance-hour plus provisioned storage), the **NAT gateway** (hourly charge plus per-GB data processing), and the **VPC interface endpoints** (billed per endpoint-hour, per Availability Zone, plus data processing). **CloudFront** (public mode), the **Application Load Balancer**, **Secrets Manager** secrets, **SSM** parameters, **CloudWatch Logs**, and the **EC2 bastion** (internal mode) add smaller amounts, most of them usage- or storage-based.

**Amazon Bedrock** model usage is separate and billed per input/output token at each model's published rate — it is not part of the infrastructure cost above and scales entirely with how much you use Claude Code.

Prices vary by region and change over time, so use the [AWS Pricing Calculator](https://calculator.aws/) and each service's pricing page for an estimate that matches your configuration. To keep costs down for a demo, you can scale Fargate to a single task, use a smaller RDS instance class, remove any VPC endpoints you don't need, and destroy the stack when you're not using it.

---

## Security

> ⚠️ **This stack is not production ready.** It applies a baseline of good practices (described below) but deliberately leaves several controls disabled or relaxed to keep the demo simple and cheap. Before any production or internet-exposed use you **must** work through the hardening checklists below — [cdk-nag suppressions](#cdk-nag-suppressions) (CDK) and [Checkov suppressions](#checkov-suppressions-terraform) (Terraform) — and apply your own security, compliance, and availability measures.

**What the stack already does** (baseline only — still review it against your own requirements):

- **Bedrock access is scoped**: the Fargate task role grants `bedrock:InvokeModel` / `Converse` (and related actions) **only** on the Anthropic models listed in `docker/config.yaml` — both their foundation-model ARNs and the matching `global.*` inference-profile ARNs. Read-only metadata calls (`ListFoundationModels`, `ListInferenceProfiles`, etc.) remain on `*` because they don't support resource-level permissions. **If you add or remove a model in `docker/config.yaml`, update the matching allow-list** (`bedrockModelIds` in `cdk/lib/litellm-stack.ts` / `bedrock_model_ids` in `terraform/locals.tf`) or invocations of the new model will be denied.
- **No public ALB**: in both modes the ALB is internal. Public mode exposes it only through CloudFront (VPC origin + origin-facing prefix list); internal mode exposes it only to the bastion.
- **RDS is isolated**: deployed in isolated subnets (no internet route), encrypted at rest, and reachable only from the Fargate task security group on port 5432.
- **Internal mode has no public endpoint**: the EC2 Instance Connect Endpoint allows SSH tunnels without a VPN or public IP, and the bastion has no SSH key pair — access is exclusively via EICE.
- **Secrets live in Secrets Manager**: the master key, salt key, and DB and UI credentials are stored in Secrets Manager and injected into the container at runtime (never baked into the image or task definition).

### cdk-nag suppressions

The CDK app runs [cdk-nag](https://github.com/cdklabs/cdk-nag) with the **AwsSolutions** rule pack on every synth. The findings below are **suppressed** in `cdk/lib/litellm-stack.ts` (`_applyDemoNagSuppressions`) because they are acceptable trade-offs for a **non-production demo** — not because they are false positives.

| Rule                 | Suppressed because (demo)                                                              |
| -------------------- | -------------------------------------------------------------------------------------- |
| `AwsSolutions-RDS3`  | Single-AZ RDS to halve database cost.                                                  |
| `AwsSolutions-RDS10` | Deletion protection disabled so the demo stack tears down cleanly.                     |
| `AwsSolutions-RDS11` | Default PostgreSQL port (5432) for simplicity; DB is in isolated, SG-locked subnets.   |
| `AwsSolutions-SMG4`  | No automatic rotation on DB / master key / UI secrets. **Salt key must never rotate.** |
| `AwsSolutions-ELB2`  | ALB access logging off; the ALB is internal-only.                                      |
| `AwsSolutions-CFR1`  | No CloudFront geo restriction; demo has no geo requirement.                            |
| `AwsSolutions-CFR2`  | No WAF attached by default; endpoint is gated by the LiteLLM API key.                  |
| `AwsSolutions-CFR3`  | CloudFront access logging off.                                                         |
| `AwsSolutions-CFR4`  | Default `*.cloudfront.net` cert ignores `minimumProtocolVersion`, allowing older TLS.  |

**Also required for production but not flagged by cdk-nag:** the upstream LiteLLM image tag (`litellmImageTag` / `litellm_image_tag`, default `main-stable`) is **mutable** — pin it to an immutable digest (`ghcr.io/berriai/litellm-database@sha256:...`) so rebuilds are reproducible and tamper-evident, and keep ECR `scan_on_push` enabled. (CDK dependencies are already pinned via `package-lock.json`.)
We also suggest running the container as a non-root user.

### Checkov suppressions (Terraform)

The Terraform stack is scanned with [Checkov](https://www.checkov.io/) (`checkov -d terraform/`, or via [`scripts/security-test.sh`](scripts/security-test.sh)). Each suppression is an inline `# checkov:skip=<ID>:<reason>` comment on the relevant resource.

Here are the suppressions you should be mindful of if you want to turn this into a production ready solution:

| Check(s)                                                 | Resource(s)                   | Skipped because (demo)                                                                                  |
| -------------------------------------------------------- | ----------------------------- | ------------------------------------------------------------------------------------------------------- |
| `CKV_AWS_157`                                            | RDS instance                  | Single-AZ to halve database cost (= `AwsSolutions-RDS3`).                                               |
| `CKV_AWS_293`                                            | RDS instance                  | Deletion protection off so the demo tears down cleanly (= `RDS10`).                                     |
| `CKV_AWS_118`                                            | RDS instance                  | Enhanced Monitoring off to avoid the monitoring-role + per-second metric cost.                          |
| `CKV2_AWS_30`                                            | RDS instance                  | Engine logs already exported to CloudWatch; full query logging left off to limit log volume/cost.       |
| `CKV2_AWS_57`                                            | 4 Secrets Manager secrets     | No automatic rotation (= `SMG4`). **The salt key must never rotate** (it encrypts stored model keys).   |
| `CKV_AWS_91`                                             | ALB                           | Access logging off; the ALB is internal-only (= `ELB2`).                                                |
| `CKV_AWS_2`, `CKV_AWS_103`, `CKV2_AWS_20`, `CKV_AWS_378` | ALB listener / target group   | Internal ALB speaks HTTP; TLS terminates at CloudFront (= `CFR4` rationale).                            |
| `CKV_AWS_382`                                            | ALB & task security groups    | All-outbound egress so the ALB/tasks reach in-VPC targets, the Bedrock/Secrets/SSM endpoints, RDS, NAT. |
| `CKV_AWS_174`, `CKV2_AWS_42`                             | CloudFront distribution       | Default `*.cloudfront.net` certificate, so TLS version can't be raised (= `CFR4`).                      |
| `CKV_AWS_374`                                            | CloudFront distribution       | No geo restriction; demo has no data-residency requirement (= `CFR1`).                                  |
| `CKV2_AWS_47`                                            | CloudFront distribution       | No WAF attached by default, so the Log4j AMR can't be configured (= `CFR2`).                            |
| `CKV_AWS_310`                                            | CloudFront distribution       | Single VPC origin (the internal ALB); no origin failover for the sample.                                |
| `CKV_AWS_51`                                             | ECR repository                | Mutable tags so redeploys can re-push the content-hash tag and the mutable upstream tag works.          |
| `CKV_AWS_158`                                            | LiteLLM + VPC flow-log groups | Default CloudWatch encryption to avoid a logs-service KMS key policy.                                   |

---

## Project structure

```
.
├── cdk/                     AWS CDK implementation (TypeScript)
│   ├── bin/app.ts           CDK app entrypoint
│   ├── lib/litellm-stack.ts CDK stack (VPC, RDS, ECS, ALB, CloudFront, bastion)
│   ├── cdk.json
│   ├── package.json
│   └── tsconfig.json
├── terraform/               Terraform implementation (equivalent stack)
│   ├── versions.tf          Providers + default_tags
│   ├── variables.tf
│   ├── locals.tf            AZs, subnet CIDRs, tags, image tag
│   ├── vpc.tf               VPC, subnets, NAT, routes, flow logs
│   ├── endpoints.tf         Interface + S3 gateway VPC endpoints
│   ├── secrets.tf           Master/salt/UI/DB secrets
│   ├── rds.tf               PostgreSQL instance
│   ├── ecr.tf               ECR repo + Docker build/push
│   ├── ecs.tf               Cluster, roles, task def, service, SGs
│   ├── alb.tf               Internal ALB, target group, listener
│   ├── autoscaling.tf       App Auto Scaling policies
│   ├── cloudfront.tf        VPC origin + distribution (public mode)
│   ├── bastion.tf           EICE + bastion (internal mode)
│   └── outputs.tf
├── docker/                  Shared by both tools
│   ├── Dockerfile           Extends ghcr.io/berriai/litellm-database
│   ├── config.yaml          LiteLLM model list (Bedrock / Converse API)
│   └── entrypoint.sh        Composes DATABASE_URL from injected secret env vars
└── docs/
    └── architecture.md      Architecture diagrams (public + internal modes)
```
