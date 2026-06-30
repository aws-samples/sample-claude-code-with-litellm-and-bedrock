import * as path from "path";
import { Construct } from "constructs";
import * as cdk from "aws-cdk-lib";
import {
  aws_ec2 as ec2,
  aws_ecs as ecs,
  aws_ecs_patterns as ecs_patterns,
  aws_elasticloadbalancingv2 as elbv2,
  aws_iam as iam,
  aws_logs as logs,
  aws_rds as rds,
  aws_secretsmanager as secretsmanager,
  aws_ssm as ssm,
  aws_cloudfront as cloudfront,
  aws_cloudfront_origins as origins,
  aws_ecr_assets as ecr_assets,
  custom_resources as cr,
  Duration,
  RemovalPolicy,
} from "aws-cdk-lib";

export interface LiteLlmBedrockStackProps extends cdk.StackProps {
  /**
   * When true, the ALB is internal (no public IP) and CloudFront is not
   * created. An EC2 Instance Connect bastion is added in a private subnet
   * so you can reach the LiteLLM API without a VPN.
   *
   * Default: false (public ALB + CloudFront).
   */
  readonly internalMode?: boolean;

  /**
   * Optional pre-existing WAFv2 WebACL ARN (CLOUDFRONT scope, us-east-1).
   * Only used when internalMode is false.
   */
  readonly wafWebAclArn?: string;

  /**
   * Optional LiteLLM master key value. If omitted a random one is generated
   * and stored in Secrets Manager.
   */
  readonly litellmMasterKey?: string;

  /**
   * LiteLLM container image tag. Defaults to 'main-stable'.
   */
  readonly litellmImageTag?: string;
}

/**
 * Public mode (default):
 *
 *   Internet
 *      │
 *   CloudFront ──(optional WAF, CLOUDFRONT scope)
 *      │  VPC origin (service-managed ENI) over the AWS network
 *      ▼
 *   Internal ALB (port 80, private subnets)
 *      │  SG allows ingress only from the CloudFront
 *      │  origin-facing managed prefix list
 *      ▼
 *   ECS Fargate (LiteLLM, private subnets)
 *      ├──▶ RDS PostgreSQL (isolated subnets)
 *      └──▶ Bedrock / Secrets Manager / ECR VPC endpoints
 *
 * Internal mode (--internal):
 *
 *   EC2 Instance Connect bastion (private subnet, no public IP)
 *      │  EC2 Instance Connect Endpoint → SSH tunnel → port-forward 4000
 *      ▼
 *   Internal ALB (port 80, private subnets only)
 *      ▼
 *   ECS Fargate (LiteLLM, private subnets)
 *      ├──▶ RDS PostgreSQL (isolated subnets)
 *      └──▶ Bedrock / Secrets Manager / ECR VPC endpoints
 */
export class LiteLlmBedrockStack extends cdk.Stack {
  /** HTTPS endpoint to use as ANTHROPIC_BASE_URL (public mode only). */
  public readonly litellmUrl: string;
  /** ALB DNS name. */
  public readonly albDnsName: string;

  constructor(scope: Construct, id: string, props: LiteLlmBedrockStackProps) {
    super(scope, id, props);

    const internalMode = props.internalMode ?? false;
    const imageTag = props.litellmImageTag ?? "main-stable";

    // ── Tags ─────────────────────────────────────────────────────────────
    // Stack-level tags propagate to every taggable resource in the tree via
    // CDK aspects, so this single block tags the VPC, ECS service, RDS, ALB,
    // CloudFront, secrets, IAM roles, log groups, the bastion, etc.
    const tags = cdk.Tags.of(this);
    tags.add("Project", "claude-code-with-litellm-and-bedrock");
    tags.add("Application", "litellm-bedrock-gateway");
    tags.add("Component", "llm-proxy");
    tags.add("Purpose", "bedrock-gateway-for-claude-code");
    tags.add("ManagedBy", "aws-cdk");
    tags.add("IaC", "true");
    tags.add("Stack", this.stackName);
    tags.add("DeploymentMode", internalMode ? "internal" : "public");

    // ── VPC ──────────────────────────────────────────────────────────────
    const vpc = new ec2.Vpc(this, "Vpc", {
      maxAzs: 2,
      natGateways: 1,
      ipAddresses: ec2.IpAddresses.cidr("10.40.0.0/16"),
      subnetConfiguration: [
        { name: "public", subnetType: ec2.SubnetType.PUBLIC, cidrMask: 24 },
        {
          name: "private",
          subnetType: ec2.SubnetType.PRIVATE_WITH_EGRESS,
          cidrMask: 22,
        },
        {
          name: "isolated",
          subnetType: ec2.SubnetType.PRIVATE_ISOLATED,
          cidrMask: 24,
        },
      ],
    });
    cdk.Tags.of(vpc).add("Name", `${this.stackName}/vpc`);

    new ec2.FlowLog(this, "VpcFlowLogs", {
      resourceType: ec2.FlowLogResourceType.fromVpc(vpc),
      destination: ec2.FlowLogDestination.toCloudWatchLogs(
        new logs.LogGroup(this, "VpcFlowLogGroup", {
          retention: logs.RetentionDays.ONE_MONTH,
          removalPolicy: RemovalPolicy.DESTROY,
        }),
      ),
    });

    // ── Interface VPC endpoints (PrivateLink) ────────────────────────────
    const endpointSg = new ec2.SecurityGroup(this, "EndpointSg", {
      vpc,
      description: "Allow HTTPS from private subnets to interface endpoints",
      allowAllOutbound: false,
    });

    const endpointSubnets: ec2.SubnetSelection = {
      subnetType: ec2.SubnetType.PRIVATE_WITH_EGRESS,
    };

    // All interface endpoints share the same SG and subnets and are created
    // with `open: false`. By default (`open: true`) CDK adds an ingress rule
    // to the endpoint SG allowing 443 from the whole VPC CIDR, with CidrIp set
    // to the VPC CIDR via an `Fn::GetAtt` intrinsic. That has two downsides:
    //  1. It is broader than we want — we instead grant ingress explicitly
    //     from the task and bastion SGs below (tighter than VPC-wide access).
    //  2. cdk-nag AwsSolutions-EC23 cannot statically resolve the intrinsic
    //     CidrIp and throws a rule-evaluation error on it.
    // Closing the endpoints and using explicit SG-to-SG rules avoids both.
    const addInterfaceEndpoint = (
      id: string,
      service: ec2.IInterfaceVpcEndpointService,
    ) =>
      vpc.addInterfaceEndpoint(id, {
        service,
        privateDnsEnabled: true,
        securityGroups: [endpointSg],
        subnets: endpointSubnets,
        open: false,
      });

    addInterfaceEndpoint(
      "BedrockRuntimeEndpoint",
      new ec2.InterfaceVpcEndpointAwsService("bedrock-runtime"),
    );

    addInterfaceEndpoint(
      "BedrockEndpoint",
      new ec2.InterfaceVpcEndpointAwsService("bedrock"),
    );

    addInterfaceEndpoint(
      "SecretsManagerEndpoint",
      ec2.InterfaceVpcEndpointAwsService.SECRETS_MANAGER,
    );

    addInterfaceEndpoint(
      "CloudWatchLogsEndpoint",
      ec2.InterfaceVpcEndpointAwsService.CLOUDWATCH_LOGS,
    );

    addInterfaceEndpoint(
      "EcrApiEndpoint",
      ec2.InterfaceVpcEndpointAwsService.ECR,
    );

    addInterfaceEndpoint(
      "EcrDockerEndpoint",
      ec2.InterfaceVpcEndpointAwsService.ECR_DOCKER,
    );

    // SSM Parameter Store — used to source the container's non-sensitive
    // config as ECS `secrets` (see TaskDef) so the task definition carries no
    // plaintext `environment` block (cdk-nag AwsSolutions-ECS2). The endpoint
    // keeps those parameter fetches on the AWS network rather than via NAT.
    addInterfaceEndpoint("SsmEndpoint", ec2.InterfaceVpcEndpointAwsService.SSM);

    // S3 gateway endpoint — free, needed for ECR layer pulls.
    vpc.addGatewayEndpoint("S3GatewayEndpoint", {
      service: ec2.GatewayVpcEndpointAwsService.S3,
      subnets: [endpointSubnets],
    });

    // ── RDS PostgreSQL ───────────────────────────────────────────────────
    const dbSg = new ec2.SecurityGroup(this, "DbSg", {
      vpc,
      description: "LiteLLM RDS PostgreSQL",
      allowAllOutbound: false,
    });

    const database = new rds.DatabaseInstance(this, "Database", {
      engine: rds.DatabaseInstanceEngine.postgres({
        // Pick a recent, RDS-supported PG 16 minor. The CDK enum lists older
        // minors that RDS has since stopped offering for new instances, so
        // VER_16_4 / VER_16_6 will fail with "Cannot find version".
        // 16.10 is widely available; bump as needed when newer minors land
        // in the CDK enum (currently up to VER_16_13).
        version: rds.PostgresEngineVersion.VER_16_10,
      }),
      credentials: rds.Credentials.fromGeneratedSecret("litellm", {
        secretName: `${this.stackName}/rds/litellm`,
      }),
      vpc,
      vpcSubnets: { subnetType: ec2.SubnetType.PRIVATE_ISOLATED },
      securityGroups: [dbSg],
      instanceType: ec2.InstanceType.of(
        ec2.InstanceClass.BURSTABLE3,
        ec2.InstanceSize.SMALL,
      ),

      allocatedStorage: 20,
      maxAllocatedStorage: 100,
      storageEncrypted: true,
      multiAz: false,
      backupRetention: Duration.days(7),
      deletionProtection: false,
      databaseName: "litellm",
      removalPolicy: RemovalPolicy.SNAPSHOT,
      publiclyAccessible: false,
    });
    cdk.Tags.of(database).add("Name", `${this.stackName}/database`);
    cdk.Tags.of(database).add("Component", "database");

    const dbSecret = database.secret!;

    // ── Secrets ──────────────────────────────────────────────────────────
    const masterKeySecret = props.litellmMasterKey
      ? new secretsmanager.Secret(this, "LiteLlmMasterKey", {
          description: "LiteLLM proxy master key (user-supplied)",
          secretStringValue: cdk.SecretValue.unsafePlainText(
            props.litellmMasterKey,
          ),
        })
      : new secretsmanager.Secret(this, "LiteLlmMasterKey", {
          description: "LiteLLM proxy master key (auto-generated)",
          generateSecretString: {
            excludePunctuation: true,
            includeSpace: false,
            passwordLength: 48,
          },
        });

    // Salt key — encrypts model API keys stored in the DB.
    // WARNING: do not rotate after first deploy.
    const saltKeySecret = new secretsmanager.Secret(this, "LiteLlmSaltKey", {
      description: "LiteLLM salt key — do not rotate after first deploy",
      generateSecretString: {
        excludePunctuation: true,
        includeSpace: false,
        passwordLength: 48,
      },
    });

    // Admin UI credentials — username + generated password, used to sign in
    // to the LiteLLM admin UI (UI_USERNAME / UI_PASSWORD). Stored as a single
    // JSON secret so both can be fetched in one call.
    const uiCredentialsSecret = new secretsmanager.Secret(
      this,
      "LiteLlmUiCredentials",
      {
        description: "LiteLLM admin UI username and password",
        generateSecretString: {
          secretStringTemplate: JSON.stringify({ username: "admin" }),
          generateStringKey: "password",
          excludePunctuation: true,
          includeSpace: false,
          passwordLength: 24,
        },
      },
    );

    // ── ECS cluster ──────────────────────────────────────────────────────
    const cluster = new ecs.Cluster(this, "Cluster", {
      vpc,
      containerInsightsV2: ecs.ContainerInsights.ENABLED,
    });
    cdk.Tags.of(cluster).add("Name", `${this.stackName}/cluster`);

    // ── Task role ─────────────────────────────────────────────────────────
    const taskRole = new iam.Role(this, "TaskRole", {
      assumedBy: new iam.ServicePrincipal("ecs-tasks.amazonaws.com"),
      description: "LiteLLM Fargate task role",
    });

    // Bedrock model identifiers that LiteLLM is configured to serve. These
    // MUST stay in sync with docker/config.yaml — if you add or remove a model
    // there, update this list so the task role can (only) invoke it.
    //
    // config.yaml uses the "global.*" cross-region inference (CRIS) profiles,
    // so invoking each model requires permission on BOTH the inference-profile
    // ARN and the underlying foundation-model ARNs it routes to. Global
    // profiles route worldwide, hence the "*" region on the foundation-model
    // resources.
    const bedrockModelIds = [
      "anthropic.claude-opus-4-8",
      "anthropic.claude-opus-4-7",
      "anthropic.claude-sonnet-4-6",
      "anthropic.claude-haiku-4-5-20251001-v1:0",
    ];

    const bedrockInvokeResources = [
      ...bedrockModelIds.map(
        (id) => `arn:aws:bedrock:*::foundation-model/${id}`,
      ),
      ...bedrockModelIds.map(
        (id) =>
          `arn:aws:bedrock:*:${this.account}:inference-profile/global.${id}`,
      ),
    ];

    // The same ARNs as cdk-nag renders them in its IAM5 finding ids. How the
    // account segment appears depends on whether the stack is env-bound:
    //   • concrete account (env set)      → the literal account number
    //   • unresolved token (env-agnostic) → cdk-nag flattens {Ref: AWS::AccountId}
    //                                        to the literal "<AWS::AccountId>"
    // We must acknowledge against whichever form cdk-nag actually emits, so
    // derive it from the (un)resolved account rather than hardcoding either.
    const findingAccount = cdk.Token.isUnresolved(this.account)
      ? "<AWS::AccountId>"
      : this.account;
    const bedrockInvokeFindingArns = [
      ...bedrockModelIds.map(
        (id) => `arn:aws:bedrock:*::foundation-model/${id}`,
      ),
      ...bedrockModelIds.map(
        (id) =>
          `arn:aws:bedrock:*:${findingAccount}:inference-profile/global.${id}`,
      ),
    ];

    // Scoped invoke permissions: only the Anthropic models in config.yaml.
    taskRole.addToPolicy(
      new iam.PolicyStatement({
        sid: "BedrockInvoke",
        actions: [
          "bedrock:InvokeModel",
          "bedrock:InvokeModelWithResponseStream",
          "bedrock:Converse",
          "bedrock:ConverseStream",
        ],
        resources: bedrockInvokeResources,
      }),
    );

    // Read-only metadata calls. ListFoundationModels / ListInferenceProfiles
    // do not support resource-level permissions, so they require "*".
    taskRole.addToPolicy(
      new iam.PolicyStatement({
        sid: "BedrockReadMetadata",
        actions: [
          "bedrock:ListFoundationModels",
          "bedrock:GetFoundationModel",
          "bedrock:ListInferenceProfiles",
          "bedrock:GetInferenceProfile",
        ],
        resources: ["*"],
      }),
    );

    // ── Task definition ───────────────────────────────────────────────────
    const taskDefinition = new ecs.FargateTaskDefinition(this, "TaskDef", {
      cpu: 1024,
      memoryLimitMiB: 2048,
      taskRole,
      runtimePlatform: {
        cpuArchitecture: ecs.CpuArchitecture.X86_64,
        operatingSystemFamily: ecs.OperatingSystemFamily.LINUX,
      },
    });

    // Note: ecs.Secret.fromSecretsManager() in addContainer({secrets: ...})
    // automatically grants the execution role read access on each secret,
    // so we don't need explicit grantRead calls here. (The execution role
    // is also created lazily, only after the first container is added.)

    const containerImage = ecs.ContainerImage.fromAsset(
      path.join(__dirname, "..", "..", "docker"),
      {
        buildArgs: { LITELLM_IMAGE_TAG: imageTag },
        platform: ecr_assets.Platform.LINUX_AMD64,
      },
    );

    const logGroup = new logs.LogGroup(this, "LiteLlmLogs", {
      retention: logs.RetentionDays.ONE_MONTH,
      removalPolicy: RemovalPolicy.DESTROY,
    });

    // Non-sensitive container config. cdk-nag AwsSolutions-ECS2 flags any
    // plaintext `environment` block on a container definition, so instead of
    // setting these inline we publish them to SSM Parameter Store and inject
    // them as `secrets`. ECS still surfaces them to the container as ordinary
    // environment variables — they are simply sourced from SSM at task start
    // rather than baked into the task definition. (Genuine secrets continue to
    // come from Secrets Manager below.) AWS_REGION and AWS_DEFAULT_REGION
    // share one parameter.
    const configParam = (idSuffix: string, name: string, value: string) =>
      new ssm.StringParameter(this, `Cfg${idSuffix}`, {
        parameterName: `/${this.stackName}/litellm/${name}`,
        stringValue: value,
      });

    const regionParam = configParam("Region", "AWS_REGION", this.region);
    const portParam = configParam("Port", "PORT", "4000");
    const configPathParam = configParam(
      "ConfigPath",
      "LITELLM_CONFIG_PATH",
      "/app/config.yaml",
    );
    const storeModelParam = configParam(
      "StoreModelInDb",
      "STORE_MODEL_IN_DB",
      "True",
    );

    const litellmContainer = taskDefinition.addContainer("litellm", {
      image: containerImage,
      logging: ecs.LogDrivers.awsLogs({ streamPrefix: "litellm", logGroup }),
      secrets: {
        // Non-sensitive config sourced from SSM Parameter Store (see above) so
        // the task definition has no plaintext `environment` block.
        AWS_REGION: ecs.Secret.fromSsmParameter(regionParam),
        AWS_DEFAULT_REGION: ecs.Secret.fromSsmParameter(regionParam),
        PORT: ecs.Secret.fromSsmParameter(portParam),
        LITELLM_CONFIG_PATH: ecs.Secret.fromSsmParameter(configPathParam),
        STORE_MODEL_IN_DB: ecs.Secret.fromSsmParameter(storeModelParam),
        // Genuine secrets from Secrets Manager.
        DB_HOST: ecs.Secret.fromSecretsManager(dbSecret, "host"),
        DB_PORT: ecs.Secret.fromSecretsManager(dbSecret, "port"),
        DB_NAME: ecs.Secret.fromSecretsManager(dbSecret, "dbname"),
        DB_USER: ecs.Secret.fromSecretsManager(dbSecret, "username"),
        DB_PASSWORD: ecs.Secret.fromSecretsManager(dbSecret, "password"),
        LITELLM_MASTER_KEY: ecs.Secret.fromSecretsManager(masterKeySecret),
        LITELLM_SALT_KEY: ecs.Secret.fromSecretsManager(saltKeySecret),
        UI_USERNAME: ecs.Secret.fromSecretsManager(
          uiCredentialsSecret,
          "username",
        ),
        UI_PASSWORD: ecs.Secret.fromSecretsManager(
          uiCredentialsSecret,
          "password",
        ),
      },
      portMappings: [{ containerPort: 4000, protocol: ecs.Protocol.TCP }],
      healthCheck: {
        // The LiteLLM image is a slim Python base and does NOT ship curl or
        // wget (see BerriAI/litellm#17646), so a curl-based health check
        // fails every probe and trips the ECS deployment circuit breaker.
        // Use Python (always present) to hit the liveliness endpoint.
        command: [
          "CMD-SHELL",
          "python3 -c \"import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:4000/health/liveliness', timeout=4).status==200 else 1)\" || exit 1",
        ],
        interval: Duration.seconds(30),
        timeout: Duration.seconds(10),
        retries: 5,
        // First boot runs Prisma migrations against a fresh RDS, which can
        // take a while. Give the container generous time before probing.
        startPeriod: Duration.seconds(180),
      },
    });

    // ── ALB + Fargate service ─────────────────────────────────────────────
    // NOTE: construct id is "ProxyService" (not "Service"). An ALB's scheme
    // (internet-facing vs internal) is immutable, so when we moved the ALB
    // from internet-facing to internal, CloudFormation tried to replace it
    // in place — but the new internal ALB's listener could not adopt the
    // target group while the old internet-facing ALB still held it (a target
    // group cannot belong to two load balancers). Renaming the construct
    // gives the whole unit (ALB, listener, target group, ECS service) new
    // logical IDs so CloudFormation provisions a fresh internal set and only
    // then tears the old one down. Do not rename back without the same care.
    const fargateService =
      new ecs_patterns.ApplicationLoadBalancedFargateService(
        this,
        "ProxyService",
        {
          cluster,
          taskDefinition,
          desiredCount: 2,
          // Keep all replicas running through deploys; new tasks come up
          // alongside the old ones (rolling deploy with no capacity drop).
          minHealthyPercent: 100,
          maxHealthyPercent: 200,
          // The ALB is always internal now. In public mode CloudFront reaches
          // it via a VPC origin (service-managed ENI), so there is no need for
          // an internet-facing ALB. In internal mode it is reached from the
          // bastion. Either way the load balancer has no public exposure.
          publicLoadBalancer: false,
          assignPublicIp: false,
          taskSubnets: { subnetType: ec2.SubnetType.PRIVATE_WITH_EGRESS },
          listenerPort: 80,
          protocol: elbv2.ApplicationProtocol.HTTP,
          targetProtocol: elbv2.ApplicationProtocol.HTTP,
          circuitBreaker: { rollback: true },
          // Allow plenty of time for first-boot Prisma migrations + LiteLLM
          // startup before the ALB starts failing the task on health checks.
          healthCheckGracePeriod: Duration.seconds(300),
          // Do not open the listener to 0.0.0.0/0. Ingress is granted
          // explicitly: from the CloudFront origin-facing prefix list in
          // public mode, or from the bastion SG in internal mode.
          openListener: false,
        },
      );

    fargateService.targetGroup.configureHealthCheck({
      path: "/health/liveliness",
      healthyHttpCodes: "200",
      interval: Duration.seconds(30),
      timeout: Duration.seconds(10),
      healthyThresholdCount: 2,
      unhealthyThresholdCount: 5,
    });

    // ── Auto scaling ─────────────────────────────────────────────────────
    // Scale out on either high CPU or sustained request load. Tune the
    // thresholds and cooldowns to your traffic shape — these defaults are
    // a reasonable starting point for an LLM proxy where most CPU time is
    // spent waiting on Bedrock.
    const scalableTarget = fargateService.service.autoScaleTaskCount({
      minCapacity: 2,
      maxCapacity: 10,
    });

    scalableTarget.scaleOnCpuUtilization("CpuScaling", {
      targetUtilizationPercent: 60,
      scaleInCooldown: Duration.seconds(120),
      scaleOutCooldown: Duration.seconds(60),
    });

    scalableTarget.scaleOnMemoryUtilization("MemoryScaling", {
      targetUtilizationPercent: 70,
      scaleInCooldown: Duration.seconds(120),
      scaleOutCooldown: Duration.seconds(60),
    });

    scalableTarget.scaleOnRequestCount("RequestScaling", {
      requestsPerTarget: 50,
      targetGroup: fargateService.targetGroup,
      scaleInCooldown: Duration.seconds(120),
      scaleOutCooldown: Duration.seconds(60),
    });

    const taskSg = fargateService.service.connections.securityGroups[0];

    // Tasks → RDS
    dbSg.addIngressRule(taskSg, ec2.Port.tcp(5432), "LiteLLM tasks to RDS");

    // Tasks → interface VPC endpoints
    endpointSg.addIngressRule(
      taskSg,
      ec2.Port.tcp(443),
      "LiteLLM tasks to VPC endpoints",
    );

    this.albDnsName = fargateService.loadBalancer.loadBalancerDnsName;

    // ── Mode-specific: public (CloudFront) vs internal (bastion) ─────────
    if (!internalMode) {
      this._buildPublicMode(props, fargateService);
      this.litellmUrl = `https://${(this.node.findChild("Distribution") as cloudfront.Distribution).distributionDomainName}`;
    } else {
      this._buildInternalMode(
        vpc,
        endpointSg,
        endpointSubnets,
        fargateService,
        taskSg,
      );
      this.litellmUrl = `http://${fargateService.loadBalancer.loadBalancerDnsName}`;
    }

    // Tell LiteLLM its public base URL so the UI's internal API calls and
    // any login/SSO redirects are anchored to the public origin rather than
    // the host the proxy happens to see. Combined with forwarding the viewer
    // Host header at CloudFront (ALL_VIEWER), this keeps the admin UI working
    // behind the CDN. See https://docs.litellm.ai/docs/proxy/ui
    //
    // Injected as an SSM-backed secret (not a plaintext env var) so the task
    // definition keeps no `environment` block (cdk-nag AwsSolutions-ECS2). The
    // value is only known after the CloudFront/ALB URL is resolved above, so
    // the parameter and the container secret are added here rather than at
    // addContainer time.
    const proxyBaseUrlParam = new ssm.StringParameter(this, "CfgProxyBaseUrl", {
      parameterName: `/${this.stackName}/litellm/PROXY_BASE_URL`,
      stringValue: this.litellmUrl,
    });
    litellmContainer.addSecret(
      "PROXY_BASE_URL",
      ecs.Secret.fromSsmParameter(proxyBaseUrlParam),
    );

    // ── Common outputs ────────────────────────────────────────────────────
    new cdk.CfnOutput(this, "LiteLlmUrl", {
      value: this.litellmUrl,
      description: "Set this as ANTHROPIC_BASE_URL for Claude Code",
    });

    new cdk.CfnOutput(this, "AlbDnsName", {
      value: fargateService.loadBalancer.loadBalancerDnsName,
      description: internalMode
        ? "Internal ALB DNS — reachable from within the VPC"
        : "ALB DNS (CloudFront origin — not for direct use)",
    });

    new cdk.CfnOutput(this, "MasterKeySecretArn", {
      value: masterKeySecret.secretArn,
      description: "Secrets Manager ARN for the LiteLLM master key",
    });

    new cdk.CfnOutput(this, "UiCredentialsSecretArn", {
      value: uiCredentialsSecret.secretArn,
      description: "Secrets Manager ARN for the admin UI username/password",
    });

    new cdk.CfnOutput(this, "GetAdminUiLogin", {
      // Ready-to-run command. Uses the secret ARN directly, so it works
      // regardless of region or stack-name lookups.
      value:
        `aws secretsmanager get-secret-value --secret-id ${uiCredentialsSecret.secretArn} ` +
        `--region ${this.region} --query SecretString --output text`,
      description:
        "Run this to print the admin UI username and password (JSON)",
    });

    new cdk.CfnOutput(this, "DbSecretArn", {
      value: dbSecret.secretArn,
      description: "Secrets Manager ARN for the RDS credentials",
    });

    new cdk.CfnOutput(this, "DeploymentMode", {
      value: internalMode ? "internal" : "public",
      description: "Deployment mode: public (CloudFront) or internal (bastion)",
    });

    // ── cdk-nag suppressions ──────────────────────────────────────────────
    // Accepted-for-demo findings. Each is tracked by a DEMO-S# tag in the
    // README ("cdk-nag suppressions") with the rationale and what to change
    // before production use. See that section before relying on this stack.
    this._applyDemoNagSuppressions(bedrockInvokeFindingArns);
  }

  /**
   * Suppress cdk-nag (AwsSolutions) findings that are acceptable for this
   * demonstration stack but should NOT be carried into production unchanged.
   *
   * These are deliberate demo trade-offs (cost, tear-down convenience, no
   * custom domain), not justified false-positives. Every entry is mirrored in
   * the README "cdk-nag suppressions" table by its DEMO-S# id, which also
   * records the production fix. Removing a suppression here should be paired
   * with implementing the corresponding fix.
   *
   * cdk-nag v3 removed `NagSuppressions`; acknowledgments use CDK's built-in
   * `Validations.of(scope).acknowledge({ id, reason })`, one rule per call.
   *
   * @param bedrockInvokeFindingArns the Bedrock-invoke resource ARNs as cdk-nag
   *   renders them in its IAM5 finding ids (account shown as the literal
   *   "<AWS::AccountId>", not a CDK token). Used to build the matching
   *   `AwsSolutions-IAM5[Resource::<arn>]` finding ids, since cdk-nag v3 has no
   *   prefix matching and each finding must be acknowledged individually.
   */
  private _applyDemoNagSuppressions(bedrockInvokeFindingArns: string[]): void {
    const ack = cdk.Validations.of(this);

    ack.acknowledge({
      id: "AwsSolutions-RDS3",
      reason:
        "DEMO-S1: Single-AZ RDS is intentional for this demo to halve database cost. " +
        "Not for production — enable Multi-AZ (multiAz: true) for high availability.",
    });

    ack.acknowledge({
      id: "AwsSolutions-RDS10",
      reason:
        "DEMO-S2: Deletion protection is intentionally disabled (deletionProtection: false) " +
        "so the demo stack tears down cleanly. Not for production — enable deletion protection.",
    });

    ack.acknowledge({
      id: "AwsSolutions-RDS11",
      reason:
        "DEMO-S3: The default PostgreSQL port (5432) is used for demo simplicity. The DB is in " +
        "isolated subnets and SG-locked to the task SG, so this is obscurity only. Not for " +
        "production — move to a non-default port.",
    });

    ack.acknowledge({
      id: "AwsSolutions-SMG4",
      reason:
        "DEMO-S4: Automatic secret rotation is not configured for this demo (DB credentials, " +
        "master key, UI credentials). Not for production — schedule rotation. NOTE: the LiteLLM " +
        "salt key must NOT be rotated after first deploy, as it encrypts model keys stored in the DB.",
    });

    ack.acknowledge({
      id: "AwsSolutions-ELB2",
      reason:
        "DEMO-S5: ALB access logging is disabled for the demo (the ALB is internal-only). " +
        "Not for production — enable access logs to an S3 bucket for audit/troubleshooting.",
    });

    ack.acknowledge({
      id: "AwsSolutions-CFR1",
      reason:
        "DEMO-S6: No CloudFront geo restriction is configured; the demo has no data-residency " +
        "or geo-blocking requirement. Not for production if geo restrictions are required.",
    });

    ack.acknowledge({
      id: "AwsSolutions-CFR2",
      reason:
        "DEMO-S7: No WAF WebACL is attached by default in the demo. The endpoint is gated by the " +
        "LiteLLM master key. Not for production — attach a WAFv2 WebACL (pass wafWebAclArn) for " +
        "rate limiting and managed rule groups before exposing the URL.",
    });

    ack.acknowledge({
      id: "AwsSolutions-CFR3",
      reason:
        "DEMO-S8: CloudFront access logging is disabled for the demo. Not for production — enable " +
        "access logging to an S3 bucket for audit/troubleshooting.",
    });

    ack.acknowledge({
      id: "AwsSolutions-CFR4",
      reason:
        "DEMO-S9: The default *.cloudfront.net certificate is used, which ignores " +
        "minimumProtocolVersion and permits older TLS for viewer connections. Not for production — " +
        "use a custom domain with an ACM certificate to enforce TLSv1.2_2021.",
    });

    // ── Justified IAM findings (NOT demo trade-offs) ──────────────────────
    // These wildcards are correct by design; cdk-nag just wants documented
    // evidence. Unlike the DEMO-S# items above, they should remain in place
    // for production too.
    //
    // NOTE: cdk-nag emits per-finding ids of the form `RuleId[Finding]`, and
    // the IAM findings embed ARNs/policies that contain '::' (empty account
    // segment in foundation-model ARNs, `<AWS::Partition>` and `iam::aws` in
    // the managed-policy arn). CDK's `Validations.acknowledge()` reserves
    // '::' as a prefix delimiter and rejects ids with more than one, so those
    // are registered via `_acknowledgeFinding` (see that helper).

    // IAM5 on the task role's Bedrock-invoke statement. The resources are
    // already scoped to the specific Anthropic models in docker/config.yaml;
    // the only wildcard is the region (and, for foundation models, the
    // account), because the "global.*" cross-region inference profiles route
    // requests to any region worldwide. Acknowledge each model ARN finding
    // individually (cdk-nag v3 has no IAM5 prefix matching).
    for (const arn of bedrockInvokeFindingArns) {
      this._acknowledgeFinding(
        `AwsSolutions-IAM5[Resource::${arn}]`,
        "Region (and account, for foundation-model ARNs) is wildcarded only because the " +
          "configured Anthropic models use 'global.*' cross-region inference profiles that route " +
          "worldwide. Access is still restricted to the specific named models in docker/config.yaml; " +
          "no broad bedrock:* resource access is granted.",
      );
    }

    // IAM5 Resource::* — emitted on three constructs, all justified:
    //  • TaskRole metadata statement: bedrock:ListFoundationModels /
    //    ListInferenceProfiles / GetFoundationModel / GetInferenceProfile do
    //    not support resource-level permissions, so they require "*".
    //  • TaskDef ExecutionRole (CDK-generated): ecr:GetAuthorizationToken
    //    requires "*" by AWS design; the rest is CDK's default execution-role
    //    policy for log/ECR/secret access.
    //  • CloudFrontOriginPrefixList custom resource:
    //    ec2:DescribeManagedPrefixLists does not support resource-level
    //    permissions, so the SDK-call policy is on "*".
    this._acknowledgeFinding(
      "AwsSolutions-IAM5[Resource::*]",
      "Wildcard resource is required by APIs that do not support resource-level permissions: " +
        "bedrock read-only metadata calls (ListFoundationModels, ListInferenceProfiles, etc.), " +
        "ecr:GetAuthorizationToken on the CDK-generated ECS execution role, and " +
        "ec2:DescribeManagedPrefixLists on the CloudFront prefix-list custom resource. No " +
        "write or data-plane actions are granted on '*'.",
    );

    // IAM4 — the AWS managed policy is on the CDK-synthesized provider Lambda
    // for the CloudFront prefix-list custom resource (AWS679f53fac...). Its
    // execution role uses AWSLambdaBasicExecutionRole, which is created and
    // managed by CDK and cannot be swapped for a customer-managed policy.
    this._acknowledgeFinding(
      "AwsSolutions-IAM4[Policy::arn:<AWS::Partition>:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole]",
      "AWSLambdaBasicExecutionRole is attached to the CDK-generated custom-resource provider " +
        "Lambda (used to look up the region's CloudFront origin-facing prefix list). The role is " +
        "synthesized and owned by CDK; it only grants CloudWatch Logs write access for the function.",
    );
  }

  /**
   * Acknowledge a single cdk-nag finding by its full `RuleId[Finding]` id.
   *
   * CDK's `Validations.acknowledge()` reserves `::` as the prefix delimiter
   * and throws `InvalidValidationId` for any id containing more than one `::`.
   * Several IAM finding ids legitimately contain multiple `::` (empty-account
   * foundation-model ARNs, `<AWS::Partition>`, `iam::aws:policy/...`). For
   * those we register the acknowledgement directly in the construct metadata
   * key that cdk-nag reads (`Validations.ACKNOWLEDGED_RULES_METADATA_KEY`),
   * which performs an exact match on the finding id. Simple ids still go
   * through the public `acknowledge()` API.
   */
  private _acknowledgeFinding(id: string, reason: string): void {
    const doubleColonCount = (id.match(/::/g) ?? []).length;
    if (doubleColonCount <= 1) {
      cdk.Validations.of(this).acknowledge({ id, reason });
    } else {
      this.node.addMetadata(cdk.Validations.ACKNOWLEDGED_RULES_METADATA_KEY, {
        [id]: reason,
      });
    }
  }

  // ── Public mode: CloudFront VPC origin → private ALB ───────────────────
  private _buildPublicMode(
    props: LiteLlmBedrockStackProps,
    fargateService: ecs_patterns.ApplicationLoadBalancedFargateService,
  ): void {
    // The ALB is internal (private subnets) — see `publicLoadBalancer: false`
    // on the service. CloudFront reaches it through a VPC origin: a
    // service-managed elastic network interface that CloudFront provisions
    // into the VPC. This makes CloudFront the only path to the proxy — there
    // is no public ALB DNS to hit directly, so we no longer need a
    // shared-secret header (and its unsafeUnwrap()) to fence off direct
    // access.
    const albOrigin = origins.VpcOrigin.withApplicationLoadBalancer(
      fargateService.loadBalancer,
      {
        protocolPolicy: cloudfront.OriginProtocolPolicy.HTTP_ONLY,
        httpPort: 80,
        readTimeout: Duration.seconds(60),
        keepaliveTimeout: Duration.seconds(60),
      },
    );

    // Lock the ALB security group to CloudFront. `openListener: false` on the
    // service keeps the SG from opening :80 to 0.0.0.0/0; instead we allow
    // inbound only from the CloudFront origin-facing managed prefix list.
    // (We use the prefix list rather than the service-managed
    // CloudFront-VPCOrigins-Service-SG because the latter only exists after
    // the VPC origin is created, which would create a deploy-time ordering
    // dependency.) The prefix list ID is region-specific, so resolve it at
    // deploy time via DescribeManagedPrefixLists rather than hardcoding.
    const cfPrefixList = new cr.AwsCustomResource(
      this,
      "CloudFrontOriginPrefixList",
      {
        onUpdate: {
          service: "EC2",
          action: "describeManagedPrefixLists",
          parameters: {
            Filters: [
              {
                Name: "prefix-list-name",
                Values: ["com.amazonaws.global.cloudfront.origin-facing"],
              },
            ],
          },
          physicalResourceId: cr.PhysicalResourceId.of(
            "cloudfront-origin-facing-prefix-list",
          ),
        },
        policy: cr.AwsCustomResourcePolicy.fromSdkCalls({
          resources: cr.AwsCustomResourcePolicy.ANY_RESOURCE,
        }),
        installLatestAwsSdk: false,
      },
    );

    const cfPrefixListId = cfPrefixList.getResponseField(
      "PrefixLists.0.PrefixListId",
    );

    fargateService.loadBalancer.connections.allowFrom(
      ec2.Peer.prefixList(cfPrefixListId),
      ec2.Port.tcp(80),
      "CloudFront origin-facing prefix list to internal ALB",
    );

    const distribution = new cloudfront.Distribution(this, "Distribution", {
      comment: "LiteLLM proxy — Bedrock gateway for Claude Code",
      defaultBehavior: {
        origin: albOrigin,
        viewerProtocolPolicy: cloudfront.ViewerProtocolPolicy.REDIRECT_TO_HTTPS,
        allowedMethods: cloudfront.AllowedMethods.ALLOW_ALL,
        cachePolicy: cloudfront.CachePolicy.CACHING_DISABLED,
        // Forward the viewer Host header (the CloudFront domain) to the
        // origin. LiteLLM builds self-referential redirects — notably the
        // /ui -> /ui/ trailing-slash redirect — from the Host it sees. If we
        // stripped Host (ALL_VIEWER_EXCEPT_HOST_HEADER), the origin would see
        // the internal ALB DNS and redirect the browser there, which is not
        // reachable from the public internet. Forwarding Host keeps those
        // redirects pointing back at CloudFront.
        originRequestPolicy: cloudfront.OriginRequestPolicy.ALL_VIEWER,
        responseHeadersPolicy:
          cloudfront.ResponseHeadersPolicy.SECURITY_HEADERS,
        compress: true,
      },
      priceClass: cloudfront.PriceClass.PRICE_CLASS_100,
      httpVersion: cloudfront.HttpVersion.HTTP2_AND_3,
      minimumProtocolVersion: cloudfront.SecurityPolicyProtocol.TLS_V1_2_2021,
      webAclId: props.wafWebAclArn,
    });

    new cdk.CfnOutput(this, "CloudFrontDomainName", {
      value: distribution.distributionDomainName,
    });

    new cdk.CfnOutput(this, "WafWebAclArn", {
      value: props.wafWebAclArn ?? "none",
      description: "WAFv2 WebACL ARN attached to CloudFront (if any)",
    });
  }

  // ── Internal mode: bastion + EC2 Instance Connect endpoint ────────────
  private _buildInternalMode(
    vpc: ec2.Vpc,
    endpointSg: ec2.SecurityGroup,
    endpointSubnets: ec2.SubnetSelection,
    fargateService: ecs_patterns.ApplicationLoadBalancedFargateService,
    taskSg: ec2.ISecurityGroup,
  ): void {
    // EC2 Instance Connect Endpoint — lets you open SSH tunnels to instances
    // in private subnets without a public IP or a VPN.
    const eiceSg = new ec2.SecurityGroup(this, "EiceSg", {
      vpc,
      description: "EC2 Instance Connect Endpoint",
      allowAllOutbound: true,
    });

    const eice = new ec2.CfnInstanceConnectEndpoint(
      this,
      "InstanceConnectEndpoint",
      {
        subnetId: vpc.privateSubnets[0].subnetId,
        securityGroupIds: [eiceSg.securityGroupId],
        preserveClientIp: false,
      },
    );

    // Bastion security group — accepts SSH from the EICE only.
    const bastionSg = new ec2.SecurityGroup(this, "BastionSg", {
      vpc,
      description: "LiteLLM bastion (EC2 Instance Connect)",
      allowAllOutbound: true,
    });

    bastionSg.addIngressRule(eiceSg, ec2.Port.tcp(22), "SSH from EICE");

    // Bastion role — needs SSM (for CloudWatch agent) and EC2 Instance Connect.
    const bastionRole = new iam.Role(this, "BastionRole", {
      assumedBy: new iam.ServicePrincipal("ec2.amazonaws.com"),
      managedPolicies: [
        iam.ManagedPolicy.fromAwsManagedPolicyName(
          "AmazonSSMManagedInstanceCore",
        ),
      ],
    });

    // Latest Amazon Linux 2023 AMI.
    const ami = ec2.MachineImage.latestAmazonLinux2023({
      cpuType: ec2.AmazonLinuxCpuType.X86_64,
    });

    const bastion = new ec2.Instance(this, "Bastion", {
      vpc,
      vpcSubnets: { subnetType: ec2.SubnetType.PRIVATE_WITH_EGRESS },
      instanceType: ec2.InstanceType.of(
        ec2.InstanceClass.T3,
        ec2.InstanceSize.MICRO,
      ),
      machineImage: ami,
      securityGroup: bastionSg,
      role: bastionRole,
      // No key pair — access is exclusively via EC2 Instance Connect.
      requireImdsv2: true,
      blockDevices: [
        {
          deviceName: "/dev/xvda",
          volume: ec2.BlockDeviceVolume.ebs(8, { encrypted: true }),
        },
      ],
      userDataCausesReplacement: false,
    });
    cdk.Tags.of(bastion).add("Name", `${this.stackName}/bastion`);
    cdk.Tags.of(bastion).add("Component", "bastion");

    // Allow the bastion to reach the ALB on port 80.
    fargateService.loadBalancer.connections.allowFrom(
      bastionSg,
      ec2.Port.tcp(80),
      "Bastion to internal ALB",
    );

    // Allow the bastion to reach the VPC endpoints (for AWS CLI use).
    endpointSg.addIngressRule(
      bastionSg,
      ec2.Port.tcp(443),
      "Bastion to VPC endpoints",
    );

    // The EICE also needs to reach the bastion's private IP on port 22.
    // (already covered by bastionSg ingress above, but the EICE SG needs
    // outbound to the bastion subnet — allowAllOutbound: true covers it.)

    new cdk.CfnOutput(this, "BastionInstanceId", {
      value: bastion.instanceId,
      description: "Bastion EC2 instance ID — use with EC2 Instance Connect",
    });

    new cdk.CfnOutput(this, "EiceId", {
      value: eice.attrId,
      description: "EC2 Instance Connect Endpoint ID",
    });

    new cdk.CfnOutput(this, "SshTunnelCommand", {
      value: [
        "aws ec2-instance-connect ssh",
        `--instance-id ${bastion.instanceId}`,
        "--connection-type eice",
        `--local-forwarding 4000:${fargateService.loadBalancer.loadBalancerDnsName}:80`,
      ].join(" \\\n  "),
      description:
        "Run this to forward localhost:4000 → internal ALB:80 via EICE",
    });

    // Suppress unused variable warning.
    void taskSg;
  }
}
