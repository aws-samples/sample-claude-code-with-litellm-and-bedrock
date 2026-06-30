# ── Cluster + log group ─────────────────────────────────────────────────────
resource "aws_ecs_cluster" "this" {
  name = "${var.name_prefix}-cluster"

  setting {
    name  = "containerInsights"
    value = "enabled"
  }

  tags = {
    Name = "${var.name_prefix}/cluster"
  }
}

resource "aws_cloudwatch_log_group" "litellm" {
  # checkov:skip=CKV_AWS_158:DEMO — Log group uses default CloudWatch encryption to keep the demo simple (no KMS key policy for the logs service). For production, set kms_key_id to a CMK whose policy allows the logs service.
  name              = "/${var.name_prefix}/litellm"
  retention_in_days = 365

  tags = {
    Component = "observability"
  }
}

# ── Task role (Bedrock access) ──────────────────────────────────────────────
resource "aws_iam_role" "task" {
  name_prefix = "litellm-task-"
  description = "LiteLLM Fargate task role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = {
    Component = "iam"
  }
}

resource "aws_iam_role_policy" "task_bedrock" {
  name = "bedrock-invoke"
  role = aws_iam_role.task.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "BedrockInvoke"
        Effect = "Allow"
        Action = [
          "bedrock:InvokeModel",
          "bedrock:InvokeModelWithResponseStream",
          "bedrock:Converse",
          "bedrock:ConverseStream",
        ]
        # Scoped to only the Anthropic models in docker/config.yaml. These use
        # the "global.*" cross-region inference (CRIS) profiles, so each model
        # needs permission on both the inference-profile ARN and the underlying
        # foundation-model ARNs. Keep this list in sync with config.yaml.
        Resource = concat(
          [for id in local.bedrock_model_ids : "arn:aws:bedrock:*::foundation-model/${id}"],
          [for id in local.bedrock_model_ids : "arn:aws:bedrock:*:${data.aws_caller_identity.current.account_id}:inference-profile/global.${id}"],
        )
      },
      {
        # ListFoundationModels / ListInferenceProfiles do not support
        # resource-level permissions, so these read-only calls require "*".
        Sid    = "BedrockReadMetadata"
        Effect = "Allow"
        Action = [
          "bedrock:ListFoundationModels",
          "bedrock:GetFoundationModel",
          "bedrock:ListInferenceProfiles",
          "bedrock:GetInferenceProfile",
        ]
        Resource = "*"
      },
    ]
  })
}

# ── Execution role (image pull, logs, secret injection) ─────────────────────
resource "aws_iam_role" "execution" {
  name_prefix = "litellm-exec-"
  description = "LiteLLM Fargate task execution role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = {
    Component = "iam"
  }
}

resource "aws_iam_role_policy_attachment" "execution_managed" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

resource "aws_iam_role_policy" "execution_secrets" {
  name = "read-secrets"
  role = aws_iam_role.execution.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = ["secretsmanager:GetSecretValue"]
        Resource = [
          aws_secretsmanager_secret.master_key.arn,
          aws_secretsmanager_secret.salt_key.arn,
          aws_secretsmanager_secret.ui_credentials.arn,
          aws_secretsmanager_secret.db.arn,
        ]
      },
      {
        # Required to decrypt the CMK-encrypted secrets above at injection time.
        Effect   = "Allow"
        Action   = ["kms:Decrypt"]
        Resource = [aws_kms_key.this.arn]
      },
    ]
  })
}

# ── Task definition ─────────────────────────────────────────────────────────
resource "aws_ecs_task_definition" "litellm" {
  family                   = "${var.name_prefix}-litellm"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 1024
  memory                   = 2048
  task_role_arn            = aws_iam_role.task.arn
  execution_role_arn       = aws_iam_role.execution.arn

  runtime_platform {
    cpu_architecture        = "X86_64"
    operating_system_family = "LINUX"
  }

  container_definitions = jsonencode([{
    name      = "litellm"
    image     = local.image_uri
    essential = true

    portMappings = [{
      containerPort = 4000
      protocol      = "tcp"
    }]

    environment = [
      { name = "AWS_REGION", value = var.region },
      { name = "AWS_DEFAULT_REGION", value = var.region },
      { name = "PORT", value = "4000" },
      { name = "LITELLM_CONFIG_PATH", value = "/app/config.yaml" },
      { name = "STORE_MODEL_IN_DB", value = "True" },
      { name = "PROXY_BASE_URL", value = local.litellm_url },
    ]

    secrets = [
      { name = "DB_HOST", valueFrom = "${aws_secretsmanager_secret.db.arn}:host::" },
      { name = "DB_PORT", valueFrom = "${aws_secretsmanager_secret.db.arn}:port::" },
      { name = "DB_NAME", valueFrom = "${aws_secretsmanager_secret.db.arn}:dbname::" },
      { name = "DB_USER", valueFrom = "${aws_secretsmanager_secret.db.arn}:username::" },
      { name = "DB_PASSWORD", valueFrom = "${aws_secretsmanager_secret.db.arn}:password::" },
      { name = "LITELLM_MASTER_KEY", valueFrom = aws_secretsmanager_secret.master_key.arn },
      { name = "LITELLM_SALT_KEY", valueFrom = aws_secretsmanager_secret.salt_key.arn },
      { name = "UI_USERNAME", valueFrom = "${aws_secretsmanager_secret.ui_credentials.arn}:username::" },
      { name = "UI_PASSWORD", valueFrom = "${aws_secretsmanager_secret.ui_credentials.arn}:password::" },
    ]

    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.litellm.name
        "awslogs-region"        = var.region
        "awslogs-stream-prefix" = "litellm"
      }
    }

    healthCheck = {
      # The LiteLLM image ships no curl/wget, so probe with Python.
      command     = ["CMD-SHELL", "python3 -c \"import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:4000/health/liveliness', timeout=4).status==200 else 1)\" || exit 1"]
      interval    = 30
      timeout     = 10
      retries     = 5
      startPeriod = 180
    }
  }])

  tags = {
    Name      = "${var.name_prefix}/taskdef"
    Component = "llm-proxy"
  }

  # Wait for every injected secret *value* (not just the secret container) to
  # exist. The DB secret version embeds the RDS host/port, so it isn't written
  # until RDS finishes creating (~10 min). Without these dependencies ECS would
  # try to place tasks first and fail with "can't find AWSCURRENT", tripping the
  # deployment circuit breaker.
  depends_on = [
    null_resource.docker_build_push,
    aws_secretsmanager_secret_version.db,
    aws_secretsmanager_secret_version.master_key,
    aws_secretsmanager_secret_version.salt_key,
    aws_secretsmanager_secret_version.ui_credentials,
  ]
}

# ── Service security group ──────────────────────────────────────────────────
resource "aws_security_group" "task" {
  name_prefix = "${var.name_prefix}-task-"
  description = "LiteLLM Fargate tasks"
  vpc_id      = aws_vpc.this.id

  # checkov:skip=CKV_AWS_382:Tasks need all-outbound egress to reach Bedrock/Secrets/SSM (via VPC endpoints), RDS, and pull the image over NAT. Ingress is restricted to the ALB SG.
  egress {
    description = "All outbound"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name      = "${var.name_prefix}/task-sg"
    Component = "llm-proxy"
  }
}

# Tasks → ALB on 4000 (target port).
resource "aws_security_group_rule" "task_from_alb" {
  type                     = "ingress"
  from_port                = 4000
  to_port                  = 4000
  protocol                 = "tcp"
  security_group_id        = aws_security_group.task.id
  source_security_group_id = aws_security_group.alb.id
  description              = "ALB to LiteLLM tasks"
}

# Tasks → RDS.
resource "aws_security_group_rule" "db_from_task" {
  type                     = "ingress"
  from_port                = 5432
  to_port                  = 5432
  protocol                 = "tcp"
  security_group_id        = aws_security_group.db.id
  source_security_group_id = aws_security_group.task.id
  description              = "LiteLLM tasks to RDS"
}

# Tasks → interface VPC endpoints.
resource "aws_security_group_rule" "endpoints_from_task" {
  type                     = "ingress"
  from_port                = 443
  to_port                  = 443
  protocol                 = "tcp"
  security_group_id        = aws_security_group.endpoints.id
  source_security_group_id = aws_security_group.task.id
  description              = "LiteLLM tasks to VPC endpoints"
}

# ── Service ─────────────────────────────────────────────────────────────────
resource "aws_ecs_service" "litellm" {
  name            = "${var.name_prefix}-proxy"
  cluster         = aws_ecs_cluster.this.id
  task_definition = aws_ecs_task_definition.litellm.arn
  desired_count   = var.desired_count
  launch_type     = "FARGATE"

  # Rolling deploy with no capacity drop (matches min/maxHealthyPercent).
  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  health_check_grace_period_seconds = 300

  network_configuration {
    subnets          = aws_subnet.private[*].id
    security_groups  = [aws_security_group.task.id]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.this.arn
    container_name   = "litellm"
    container_port   = 4000
  }

  # Auto scaling manages desired_count after the first deploy.
  lifecycle {
    ignore_changes = [desired_count]
  }

  depends_on = [aws_lb_listener.http]

  tags = {
    Name      = "${var.name_prefix}/service"
    Component = "llm-proxy"
  }
}
