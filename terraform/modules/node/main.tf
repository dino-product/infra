variable "env" { type = string }
variable "private_ip" { type = string }
variable "subnet_id" { type = string }
variable "vpc_id" { type = string }
# 노드에서 앱을 띄우는 방식. 값을 바꾸면 인스턴스를 새로 만든다 (아래 terraform_data.runtime)
variable "runtime" {
  type = string
  validation {
    condition     = contains(["k3s", "compose"], var.runtime)
    error_message = "runtime은 k3s 또는 compose"
  }
}
# 비워 두면 runtime별 기본값 (locals.defaults)
variable "instance_type" {
  type    = string
  default = null
}
variable "volume_gb" {
  type    = number
  default = null
}

locals {
  # k3s server · etcd(약 1.3GB)와 Argo CD(약 0.5GB)가 없는 compose는 2GiB면 된다
  defaults = {
    k3s     = { instance_type = "t4g.medium", volume_gb = 40 }
    compose = { instance_type = "t4g.small", volume_gb = 20 }
  }
  instance_type = coalesce(var.instance_type, local.defaults[var.runtime].instance_type)
  volume_gb     = coalesce(var.volume_gb, local.defaults[var.runtime].volume_gb)
  user_data = {
    k3s     = file("${path.module}/user_data.sh")
    compose = templatefile("${path.module}/user_data_compose.sh", { env = var.env })
  }[var.runtime]
}

data "aws_ssm_parameter" "ubuntu" {
  name = "/aws/service/canonical/ubuntu/server/24.04/stable/current/arm64/hvm/ebs-gp3/ami-id"
}

resource "aws_security_group" "node" {
  name = "orbit-${var.env}-node"
  # runtime과 무관하지만 바꾸지 않는다: description을 고치면 보안 그룹이 교체된다
  description = "orbit ${var.env} k3s node"
  vpc_id      = var.vpc_id
  tags        = { Name = "orbit-${var.env}-node" }
}

resource "aws_vpc_security_group_egress_rule" "all" {
  security_group_id = aws_security_group.node.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

data "aws_iam_policy_document" "ec2_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "node" {
  name               = "orbit-${var.env}-node"
  assume_role_policy = data.aws_iam_policy_document.ec2_trust.json
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "node" {
  name = "orbit-${var.env}-node"
  role = aws_iam_role.node.name
}

# runtime 값이 바뀌면 인스턴스를 교체한다. user_data는 첫 부팅에만 실행되고 아래에서 변경을 무시하기 때문
# (교체할 때는 새 설정의 user_data · AMI가 쓰인다. 이 리소스를 처음 만드는 apply는 교체를 일으키지 않는다)
resource "terraform_data" "runtime" {
  input = var.runtime
}

resource "aws_instance" "node" {
  ami                    = data.aws_ssm_parameter.ubuntu.value
  instance_type          = local.instance_type
  subnet_id              = var.subnet_id
  private_ip             = var.private_ip
  vpc_security_group_ids = [aws_security_group.node.id]
  iam_instance_profile   = aws_iam_instance_profile.node.name
  user_data              = local.user_data

  credit_specification { cpu_credits = "unlimited" }
  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 2 # pod · 컨테이너에서도 노드 역할 (사진 S3)
  }
  root_block_device {
    volume_type = "gp3"
    volume_size = local.volume_gb
    encrypted   = true
  }
  lifecycle {
    ignore_changes       = [ami, user_data]
    replace_triggered_by = [terraform_data.runtime]
  }
  tags = { Name = "orbit-${var.env}", Env = var.env, Role = var.runtime }
}

output "instance_id" { value = aws_instance.node.id }
output "sg_id" { value = aws_security_group.node.id }
output "role_name" { value = aws_iam_role.node.name }
