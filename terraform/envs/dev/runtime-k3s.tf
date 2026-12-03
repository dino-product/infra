# k3s 런타임일 때만 있는 과금 · 공개 리소스. runtime = "compose"면 모두 destroy되고, "k3s"로 되돌리면 다시 만들어진다
# Argo CD 비밀 값(argocd.tf: SSM · 배포 키 · 웹훅)은 비용이 없어 남겨 둔다 → 되돌릴 때 다시 등록하지 않는다
# etcd 스냅샷 버킷(shared)은 남고, 객체는 수명 주기로 사라진다
locals {
  k3s = var.runtime == "k3s" ? 1 : 0
}

moved {
  from = aws_iam_role_policy.etcd_snapshot
  to   = aws_iam_role_policy.etcd_snapshot[0]
}

moved {
  from = aws_cloudfront_distribution.argocd
  to   = aws_cloudfront_distribution.argocd[0]
}

moved {
  from = aws_route53_record.argocd
  to   = aws_route53_record.argocd[0]
}

# k3s etcd 스냅샷 → s3://orbit-etcd-<ACCOUNT_ID>/dev/ 만 읽고 쓰기
resource "aws_iam_role_policy" "etcd_snapshot" {
  count = local.k3s

  name = "etcd-snapshot"
  role = module.node.role_name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # k3s는 시작할 때 버킷이 있는지 HEAD로 확인한다(prefix 없음) → IfExists로 그 요청도 허용
        Effect    = "Allow"
        Action    = ["s3:ListBucket", "s3:GetBucketLocation"]
        Resource  = "arn:aws:s3:::${local.shared.etcd_bucket}"
        Condition = { StringLikeIfExists = { "s3:prefix" = ["dev/*", "dev"] } }
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
        Resource = "arn:aws:s3:::${local.shared.etcd_bucket}/dev/*"
      },
    ]
  })
}

# Argo CD 공개 주소 argocd.dev.orbi-t.com. edge.tf의 api 배포와 같은 보호 방식
# 원본(origin-dev) · 비밀 헤더 X-Origin-Verify는 api와 공유한다 → 노드엔 CloudFront로만 들어오고, Traefik이 Host + 헤더로 가른다
# Traefik 라우트는 runtimes/k3s/platform/edge-dev.yaml (runtimes/k3s/scripts/apply-edge.sh)
# 처음엔 Grafana(grafana.dev)용으로 만들었다가 Grafana Cloud로 옮기면서 주소만 바꿨다 → moved로 배포를 그대로 쓴다
# 인증서는 shared의 *.dev.orbi-t.com (*.orbi-t.com은 두 단계 이름을 못 덮는다)

moved {
  from = aws_cloudfront_distribution.grafana
  to   = aws_cloudfront_distribution.argocd
}

resource "aws_cloudfront_distribution" "argocd" {
  count = local.k3s

  enabled     = true
  comment     = "orbit dev argocd"
  aliases     = ["argocd.dev.orbi-t.com"]
  price_class = "PriceClass_200" # 한국 엣지 포함

  origin {
    origin_id   = "node"
    domain_name = aws_route53_record.origin.fqdn
    custom_origin_config {
      http_port              = 80
      https_port             = 443
      origin_protocol_policy = "http-only"
      origin_ssl_protocols   = ["TLSv1.2"]
      origin_read_timeout    = 30
    }
    custom_header {
      name  = "X-Origin-Verify"
      value = random_password.origin_verify.result
    }
  }

  # 캐시 없이 전부 넘긴다 (로그인 쿠키 · 동기화 POST/PUT/DELETE 포함)
  default_cache_behavior {
    target_origin_id         = "node"
    viewer_protocol_policy   = "redirect-to-https"
    allowed_methods          = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods           = ["GET", "HEAD"]
    cache_policy_id          = data.aws_cloudfront_cache_policy.disabled.id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all.id
    compress                 = true
  }

  viewer_certificate {
    acm_certificate_arn      = local.shared.cert_dev_arn_use1
    ssl_support_method       = "sni-only"
    minimum_protocol_version = "TLSv1.2_2021"
  }
  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }
}

resource "aws_route53_record" "argocd" {
  count = local.k3s

  zone_id = local.shared.zone_id
  name    = "argocd.dev.orbi-t.com"
  type    = "A"
  alias {
    name                   = aws_cloudfront_distribution.argocd[0].domain_name
    zone_id                = aws_cloudfront_distribution.argocd[0].hosted_zone_id
    evaluate_target_health = false
  }
}
