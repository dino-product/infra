#!/bin/bash
# compose 런타임 노드 준비. 첫 부팅 때 user_data가 root로 부른다. 다시 실행해도 된다
#   (유닛 파일을 고친 뒤에는 이 스크립트를 다시 실행해야 /etc/systemd/system에 반영된다)
# 사용법: sudo bash /opt/orbit/runtimes/compose/bin/bootstrap.sh dev
# 전제: Ubuntu 24.04 arm64, AWS CLI v2 (user_data가 설치)
set -euo pipefail

ENV=${1:?"dev 또는 prod를 인자로 주세요"}
[[ $ENV == dev || $ENV == prod ]] || { echo "ENV는 dev 또는 prod" >&2; exit 1; }
[[ $EUID -eq 0 ]] || { echo "root로 실행하세요 (sudo)" >&2; exit 1; }
command -v aws >/dev/null || { echo "AWS CLI가 필요합니다" >&2; exit 1; }

REGION=ap-northeast-2
REPO_URL=https://github.com/dino-product/infra.git # public 레포라 키가 필요 없다
REPO_DIR=/opt/orbit
YQ_VERSION=v4.54.3
YQ_SHA256=89f69310b61b68d1245065a1241d1fc843f7a36cd6103ffd77ad987613bd1b67 # yq_linux_arm64

export DEBIAN_FRONTEND=noninteractive HOME=/root
APT=(apt-get -o DPkg::Lock::Timeout=300)

"${APT[@]}" update
"${APT[@]}" install -y ca-certificates curl git jq

# Docker 공식 apt 저장소 (Ubuntu noble arm64)
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=arm64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu noble stable" \
  > /etc/apt/sources.list.d/docker.list
"${APT[@]}" update
"${APT[@]}" install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin amazon-ecr-credential-helper
systemctl enable --now docker

# ECR은 노드 역할로 인증한다 (저장한 로그인 · 12시간 만료 없음)
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
REGISTRY="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com"
mkdir -p /root/.docker
[[ -s /root/.docker/config.json ]] || echo '{}' > /root/.docker/config.json
jq --arg r "$REGISTRY" '.credHelpers[$r] = "ecr-login"' /root/.docker/config.json > /root/.docker/config.json.new
mv /root/.docker/config.json.new /root/.docker/config.json

if [[ "$(yq --version 2>/dev/null)" != *"$YQ_VERSION"* ]]; then
  tmp=$(mktemp)
  curl -fsSL -o "$tmp" "https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/yq_linux_arm64"
  echo "${YQ_SHA256}  ${tmp}" | sha256sum -c - >/dev/null
  install -m 0755 "$tmp" /usr/local/bin/yq
  rm -f "$tmp"
fi

[[ -d $REPO_DIR/.git ]] || git clone -q "$REPO_URL" "$REPO_DIR"

mkdir -p /etc/orbit /var/lib/orbit
echo "ORBIT_ENV=$ENV" > /etc/orbit/env
install -m 0644 "$REPO_DIR"/runtimes/compose/systemd/orbit-sync.{service,timer} /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now orbit-sync.timer

echo "bootstrap 완료 ($ENV). 첫 배포는 30초~1분 안에 시작합니다: journalctl -u orbit-sync -f"
