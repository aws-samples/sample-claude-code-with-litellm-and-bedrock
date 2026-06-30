# ── Internal mode: EC2 Instance Connect bastion ─────────────────────────────
# Everything here is created only when internal_mode = true.

data "aws_ami" "al2023" {
  count       = var.internal_mode ? 1 : 0
  most_recent = true
  owners      = ["amazon"]

  filter {
    name   = "name"
    values = ["al2023-ami-*-x86_64"]
  }

  filter {
    name   = "state"
    values = ["available"]
  }
}

# EC2 Instance Connect Endpoint security group.
resource "aws_security_group" "eice" {
  count       = var.internal_mode ? 1 : 0
  name_prefix = "${var.name_prefix}-eice-"
  description = "EC2 Instance Connect Endpoint"
  vpc_id      = aws_vpc.this.id

  egress {
    description = "All outbound"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name      = "${var.name_prefix}/eice-sg"
    Component = "bastion"
  }
}

resource "aws_ec2_instance_connect_endpoint" "this" {
  count              = var.internal_mode ? 1 : 0
  subnet_id          = aws_subnet.private[0].id
  security_group_ids = [aws_security_group.eice[0].id]
  preserve_client_ip = false

  tags = {
    Name      = "${var.name_prefix}/eice"
    Component = "bastion"
  }
}

# Bastion security group — SSH only from the EICE.
resource "aws_security_group" "bastion" {
  count       = var.internal_mode ? 1 : 0
  name_prefix = "${var.name_prefix}-bastion-"
  description = "LiteLLM bastion (EC2 Instance Connect)"
  vpc_id      = aws_vpc.this.id

  egress {
    description = "All outbound"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name      = "${var.name_prefix}/bastion-sg"
    Component = "bastion"
  }
}

resource "aws_security_group_rule" "bastion_ssh_from_eice" {
  count                    = var.internal_mode ? 1 : 0
  type                     = "ingress"
  from_port                = 22
  to_port                  = 22
  protocol                 = "tcp"
  security_group_id        = aws_security_group.bastion[0].id
  source_security_group_id = aws_security_group.eice[0].id
  description              = "SSH from EICE"
}

# Bastion → internal ALB on port 80.
resource "aws_security_group_rule" "alb_from_bastion" {
  count                    = var.internal_mode ? 1 : 0
  type                     = "ingress"
  from_port                = 80
  to_port                  = 80
  protocol                 = "tcp"
  security_group_id        = aws_security_group.alb.id
  source_security_group_id = aws_security_group.bastion[0].id
  description              = "Bastion to internal ALB"
}

# Bastion → VPC endpoints (for AWS CLI use).
resource "aws_security_group_rule" "endpoints_from_bastion" {
  count                    = var.internal_mode ? 1 : 0
  type                     = "ingress"
  from_port                = 443
  to_port                  = 443
  protocol                 = "tcp"
  security_group_id        = aws_security_group.endpoints.id
  source_security_group_id = aws_security_group.bastion[0].id
  description              = "Bastion to VPC endpoints"
}

# Bastion role — SSM core for management.
resource "aws_iam_role" "bastion" {
  count       = var.internal_mode ? 1 : 0
  name_prefix = "litellm-bastion-"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = {
    Component = "bastion"
  }
}

resource "aws_iam_role_policy_attachment" "bastion_ssm" {
  count      = var.internal_mode ? 1 : 0
  role       = aws_iam_role.bastion[0].name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "bastion" {
  count       = var.internal_mode ? 1 : 0
  name_prefix = "litellm-bastion-"
  role        = aws_iam_role.bastion[0].name
}

resource "aws_instance" "bastion" {
  count                  = var.internal_mode ? 1 : 0
  ami                    = data.aws_ami.al2023[0].id
  instance_type          = "t3.micro"
  subnet_id              = aws_subnet.private[0].id
  vpc_security_group_ids = [aws_security_group.bastion[0].id]
  iam_instance_profile   = aws_iam_instance_profile.bastion[0].name

  # No key pair — access is exclusively via EC2 Instance Connect.
  metadata_options {
    http_tokens   = "required"
    http_endpoint = "enabled"
  }

  root_block_device {
    volume_size = 8
    encrypted   = true
  }

  tags = {
    Name      = "${var.name_prefix}/bastion"
    Component = "bastion"
  }
}
