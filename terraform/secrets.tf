# ── LiteLLM master key ──────────────────────────────────────────────────────
resource "random_password" "master_key" {
  count   = var.litellm_master_key == null ? 1 : 0
  length  = 48
  special = false
}

resource "aws_secretsmanager_secret" "master_key" {
  # checkov:skip=CKV2_AWS_57:DEMO — No automatic rotation in the demo. For production, schedule rotation for the master key (and DB/UI secrets).
  name_prefix = "${var.name_prefix}/litellm-master-key-"
  description = var.litellm_master_key == null ? "LiteLLM proxy master key (auto-generated)" : "LiteLLM proxy master key (user-supplied)"
  kms_key_id  = aws_kms_key.this.arn

  tags = {
    Name      = "${var.name_prefix}/master-key"
    Component = "secret"
  }
}

resource "aws_secretsmanager_secret_version" "master_key" {
  secret_id     = aws_secretsmanager_secret.master_key.id
  secret_string = var.litellm_master_key != null ? var.litellm_master_key : random_password.master_key[0].result
}

# ── Salt key — encrypts model API keys in the DB. DO NOT rotate. ────────────
resource "random_password" "salt_key" {
  length  = 48
  special = false
}

resource "aws_secretsmanager_secret" "salt_key" {
  # checkov:skip=CKV2_AWS_57:The salt key encrypts model API keys stored in the DB and MUST NOT be rotated after first deploy, or existing stored keys become undecryptable.
  name_prefix = "${var.name_prefix}/litellm-salt-key-"
  description = "LiteLLM salt key — do not rotate after first deploy"
  kms_key_id  = aws_kms_key.this.arn

  tags = {
    Name      = "${var.name_prefix}/salt-key"
    Component = "secret"
  }
}

resource "aws_secretsmanager_secret_version" "salt_key" {
  secret_id     = aws_secretsmanager_secret.salt_key.id
  secret_string = random_password.salt_key.result
}

# ── Admin UI credentials (username + generated password) ────────────────────
resource "random_password" "ui_password" {
  length  = 24
  special = false
}

resource "aws_secretsmanager_secret" "ui_credentials" {
  # checkov:skip=CKV2_AWS_57:DEMO — No automatic rotation in the demo. For production, schedule rotation for the UI credentials.
  name_prefix = "${var.name_prefix}/litellm-ui-credentials-"
  description = "LiteLLM admin UI username and password"
  kms_key_id  = aws_kms_key.this.arn

  tags = {
    Name      = "${var.name_prefix}/ui-credentials"
    Component = "secret"
  }
}

resource "aws_secretsmanager_secret_version" "ui_credentials" {
  secret_id = aws_secretsmanager_secret.ui_credentials.id
  secret_string = jsonencode({
    username = "admin"
    password = random_password.ui_password.result
  })
}

# ── RDS credentials secret ──────────────────────────────────────────────────
# Mirrors the JSON shape that the CDK generated-secret produced, so the ECS
# entrypoint can read host/port/dbname/username/password the same way.
resource "random_password" "db" {
  length  = 32
  special = false
}

resource "aws_secretsmanager_secret" "db" {
  # checkov:skip=CKV2_AWS_57:DEMO — No automatic rotation in the demo. For production, schedule rotation for the DB credentials (and update the secret consumers).
  name_prefix = "${var.name_prefix}/rds-litellm-"
  description = "RDS PostgreSQL credentials for LiteLLM"
  kms_key_id  = aws_kms_key.this.arn

  tags = {
    Name      = "${var.name_prefix}/db-credentials"
    Component = "secret"
  }
}

resource "aws_secretsmanager_secret_version" "db" {
  secret_id = aws_secretsmanager_secret.db.id
  secret_string = jsonencode({
    username = "litellm"
    password = random_password.db.result
    host     = aws_db_instance.this.address
    port     = tostring(aws_db_instance.this.port)
    dbname   = "litellm"
  })
}
