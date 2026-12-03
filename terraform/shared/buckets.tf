resource "aws_s3_bucket" "etcd" {
  bucket = "orbit-etcd-714047901967"
}

resource "aws_s3_bucket_versioning" "etcd" {
  bucket = aws_s3_bucket.etcd.id
  versioning_configuration {
    status = "Enabled"
  }
}

# 스냅샷은 k3s가 개수(20개)로 지운다. compose 런타임에서는 지울 주체가 없어 수명 주기로 0이 된다
# 날짜 만료를 두면 S3가 남은 삭제 표시도 정리한다
resource "aws_s3_bucket_lifecycle_configuration" "etcd" {
  bucket = aws_s3_bucket.etcd.id
  rule {
    id     = "expire-snapshots"
    status = "Enabled"
    filter {}
    expiration {
      days = 30
    }
    noncurrent_version_expiration {
      noncurrent_days = 7
    }
  }
  depends_on = [aws_s3_bucket_versioning.etcd]
}

output "etcd_bucket" { value = aws_s3_bucket.etcd.bucket }

# 계정의 모든 버킷(앞으로 만들 버킷 포함)에 퍼블릭 접근 차단. 버킷별 설정이 빠져도 막힌다
resource "aws_s3_account_public_access_block" "main" {
  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = true
  restrict_public_buckets = true
}
