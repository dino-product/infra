#!/bin/bash
# compose 런타임 노드의 첫 부팅 (cloud-init). 로그: /var/log/cloud-init-output.log
# Terraform templatefile이 env를 채운다. 도구 설치 → infra 레포 clone → runtimes/compose/bin/bootstrap.sh
set -eux
export DEBIAN_FRONTEND=noninteractive HOME=/root

# 탄력적 IP는 인스턴스가 뜬 뒤에 붙는다 → 그 순간 끊기는 다운로드가 있을 수 있어 다시 시도한다
retry() {
  for _ in 1 2 3 4 5; do
    "$@" && return 0
    sleep 20
  done
  return 1
}

# swap 2GB (메모리 2GB 노드의 완충)
fallocate -l 2G /swapfile
chmod 600 /swapfile
mkswap /swapfile
swapon /swapfile
echo '/swapfile none swap sw 0 0' >> /etc/fstab
echo 'vm.swappiness=10' > /etc/sysctl.d/99-swap.conf
sysctl --system

# 기본 도구. 첫 부팅 직후 unattended-upgrades가 apt 잠금을 잡고 있을 수 있어 최대 5분 기다린다
APT=(apt-get -o DPkg::Lock::Timeout=300)
retry "$${APT[@]}" update
retry "$${APT[@]}" install -y jq unzip git postgresql-client

# AWS CLI v2 (arm64)
retry curl -fsSL https://awscli.amazonaws.com/awscli-exe-linux-aarch64.zip -o /tmp/awscli.zip
unzip -q /tmp/awscli.zip -d /tmp
/tmp/aws/install
rm -rf /tmp/awscli.zip /tmp/aws

# public 레포라 키가 필요 없다. bootstrap은 다시 실행해도 된다
retry git clone -q https://github.com/dino-product/infra.git /opt/orbit
retry bash /opt/orbit/runtimes/compose/bin/bootstrap.sh "${env}"
