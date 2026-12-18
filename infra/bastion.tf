# A small instance with no inbound ports, used only as the far end of an SSM Session Manager
# port-forward to the private EKS API endpoint. Sessions are authenticated with IAM and recorded
# in CloudTrail; the forwarded traffic itself isn't logged.
# https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-sessions-start.html

# Latest AL2023 standard AMI, which ships the SSM Agent (the minimal AMI doesn't).
data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

resource "aws_security_group" "bastion" {
  name_prefix = "${var.name}-bastion-"
  description = "SSM bastion: no inbound; HTTPS out to the VPC endpoints and the EKS API"
  vpc_id      = module.vpc.vpc_id

  tags = { Name = "${var.name}-bastion" }

  lifecycle {
    create_before_destroy = true
  }
}

# No ingress rules at all. The SSM Agent dials out to the ssm and ssmmessages endpoints.
resource "aws_vpc_security_group_egress_rule" "bastion_https" {
  security_group_id = aws_security_group.bastion.id
  description       = "HTTPS to the VPC endpoints and the EKS API endpoint"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = module.vpc.vpc_cidr_block
}

data "aws_iam_policy_document" "ec2_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "bastion" {
  name_prefix        = "${var.name}-bastion-"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume.json
}

# Only what the SSM Agent needs. That policy includes ssm:GetParameter(s) on all parameters, but
# nothing else in AWS and no Kubernetes access: kubectl runs on the operator's machine with the
# operator's credentials.
resource "aws_iam_role_policy_attachment" "bastion_ssm" {
  role       = aws_iam_role.bastion.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "bastion" {
  name_prefix = "${var.name}-bastion-"
  role        = aws_iam_role.bastion.name
}

resource "aws_instance" "bastion" {
  ami                    = data.aws_ssm_parameter.al2023.value
  instance_type          = "t3.micro"
  subnet_id              = module.vpc.private_subnets[0]
  vpc_security_group_ids = [aws_security_group.bastion.id]
  iam_instance_profile   = aws_iam_instance_profile.bastion.name

  metadata_options {
    http_tokens = "required" # IMDSv2 only
  }

  root_block_device {
    encrypted = true
  }

  tags = { Name = "${var.name}-bastion" }

  # A new AMI release would otherwise replace the bastion on the next apply.
  lifecycle {
    ignore_changes = [ami]
  }

  # The SSM Agent registers on boot through these endpoints.
  depends_on = [module.vpc_endpoints]
}
