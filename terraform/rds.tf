resource "aws_db_subnet_group" "this" {
  name_prefix = "${var.name_prefix}-"
  subnet_ids  = aws_subnet.isolated[*].id

  tags = {
    Name = "${var.name_prefix}/db-subnet-group"
  }
}

resource "aws_security_group" "db" {
  name_prefix = "${var.name_prefix}-db-"
  description = "LiteLLM RDS PostgreSQL"
  vpc_id      = aws_vpc.this.id

  tags = {
    Name      = "${var.name_prefix}/db-sg"
    Component = "database"
  }
}

# Ingress on 5432 is granted from the task SG in ecs.tf.

resource "aws_db_instance" "this" {
  # checkov:skip=CKV_AWS_157:DEMO — Single-AZ to halve database cost. For production, set multi_az = true for high availability.
  # checkov:skip=CKV_AWS_293:DEMO — Deletion protection is off so the demo tears down cleanly. For production, set deletion_protection = true.
  # checkov:skip=CKV_AWS_118:DEMO — Enhanced Monitoring is off to avoid the monitoring-role + per-second metric cost. For production, set monitoring_interval/monitoring_role_arn.
  # checkov:skip=CKV2_AWS_30:DEMO — Engine logs are already exported to CloudWatch; full query logging (log_statement=all) is left off to avoid log volume/cost. Enable via a parameter group for production.
  identifier_prefix = "${var.name_prefix}-"
  engine            = "postgres"
  engine_version    = "16.10"
  instance_class    = var.db_instance_class

  username = "litellm"
  password = random_password.db.result
  db_name  = "litellm"

  allocated_storage     = 20
  max_allocated_storage = 100
  storage_encrypted     = true
  storage_type          = "gp2"
  kms_key_id            = aws_kms_key.this.arn

  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.db.id]
  multi_az               = false
  publicly_accessible    = false

  # Apply minor engine patches automatically, and carry instance tags onto
  # any (final/manual) snapshots.
  auto_minor_version_upgrade = true
  copy_tags_to_snapshot      = true

  # Authenticate to the DB with IAM tokens in addition to the password.
  iam_database_authentication_enabled = true

  # Performance Insights, encrypted with the CMK.
  performance_insights_enabled          = true
  performance_insights_kms_key_id       = aws_kms_key.this.arn
  performance_insights_retention_period = 7

  # Ship engine logs to CloudWatch Logs.
  enabled_cloudwatch_logs_exports = ["postgresql", "upgrade"]

  backup_retention_period = 7
  deletion_protection     = false

  # Match the CDK RemovalPolicy.SNAPSHOT behaviour: take a final snapshot
  # on destroy. The snapshot is not deleted automatically.
  skip_final_snapshot       = false
  final_snapshot_identifier = "${var.name_prefix}-final-${random_id.snapshot.hex}"

  tags = {
    Name      = "${var.name_prefix}/database"
    Component = "database"
  }
}

# Stable, unique suffix for the RDS final snapshot identifier.
resource "random_id" "snapshot" {
  byte_length = 4
}
