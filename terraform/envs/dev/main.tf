# dev 노드에서 앱을 띄우는 방식. 값은 terraform.tfvars. 바꾸면 노드가 교체되고 runtime-k3s.tf의 리소스가 켜지거나 꺼진다
#   절차: runtimes/compose/README.md (compose로) · runtimes/k3s/README.md (k3s로)
variable "runtime" {
  type    = string
  default = "k3s"
}

module "node" {
  source     = "../../modules/node"
  env        = "dev"
  runtime    = var.runtime
  private_ip = "10.10.0.10"
  subnet_id  = local.shared.public_subnet_id
  vpc_id     = local.shared.vpc_id
}

output "instance_id" {
  value = module.node.instance_id
}

# 탄력적 IP는 env의 것: 노드를 교체해도 IP가 그대로라 origin 레코드 · Supabase 허용 목록을 안 건드린다
resource "aws_eip" "node" {
  domain = "vpc"
  tags   = { Name = "orbit-dev" }
}

resource "aws_eip_association" "node" {
  allocation_id = aws_eip.node.id
  instance_id   = module.node.instance_id
  # 처음 apply 때 이 IP는 이미 같은 인스턴스에 붙어 있다 (예전에는 aws_eip.instance로 붙였다)
  allow_reassociation = true
}

moved {
  from = module.node.aws_eip.node
  to   = aws_eip.node
}

output "public_ip" {
  value = aws_eip.node.public_ip
}

# 노드 역할로 Parameter Store /orbit/dev/* 만 읽는다 (k3s는 ESO, compose는 render-env.sh · sync.sh). (SecureString은 기본 키 aws/ssm이라 KMS 권한 불필요)
resource "aws_iam_role_policy" "params_read" {
  name = "params-read"
  role = module.node.role_name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["ssm:GetParameter", "ssm:GetParameters", "ssm:GetParametersByPath"]
        Resource = "arn:aws:ssm:ap-northeast-2:714047901967:parameter/orbit/dev/*"
      },
    ]
  })
}
