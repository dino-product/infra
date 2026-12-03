# compose 런타임

Orbit 앱을 EC2 한 대 위 docker compose로 띄우는 코드. 앱 설정과 이미지 태그는 k3s 런타임과 같은 `envs/<env>/`를 읽는다.

## 구성

| 컨테이너 | 역할 | k3s에서 같은 일을 하던 것 |
| --- | --- | --- |
| `traefik` | `:80`. Host + CloudFront 비밀 헤더가 맞을 때만 앱으로. Swagger 기본 인증, `X-Forwarded-Proto: https` | k3s Traefik + `platform/edge-dev.yaml` |
| `app` | orbit-server. readiness healthcheck(`:9090`)를 통과해야 traefik이 보낸다 | Deployment orbit-server |
| `redis` · `redis-cache` | 로그인 상태 · 실시간 / 진행 보드 캐시(`cache` 프로필) | 차트의 Redis 두 개 |
| `alloy` · `node-exporter` | 지표 · 로그를 Grafana Cloud로. 내장 cAdvisor | Alloy + exporter |
| (호스트) `orbit-sync.timer` | 1분마다 infra main을 당겨 배포하고 결과를 Slack으로 | Argo CD |
| (호스트) `bin/render-env.sh` | Parameter Store → env 파일 | External Secrets |

## 파일

```text
docker-compose.yml     프로젝트 이름 orbit
alloy/config.alloy     수집 설정. 가림 규칙은 k3s의 platform/alloy-values.yaml과 같게 유지한다
bin/bootstrap.sh       노드 준비(docker · ECR 헬퍼 · yq · 레포 clone · 타이머). user_data가 부른다
bin/render-env.sh      envs/<env> + Parameter Store → .env · .env.app · .env.alloy · swagger-htpasswd (Git에 없음, 0600)
bin/sync.sh            배포 (아래)
systemd/               orbit-sync.service · timer
test/aws               검사용 가짜 AWS CLI (CI · 로컬)
```

노드에서는 레포가 `/opt/orbit`, 상태가 `/var/lib/orbit/`(`rev` 마지막 처리 커밋, `last-good` 마지막 성공 태그), 환경 이름이 `/etc/orbit/env`에 있다.

## 배포

`develop` 머지 → server CI가 `envs/dev/release.yaml`의 태그를 커밋 → 1분 안에 `sync.sh`가 감지한다. `envs/<env>/`나 `runtimes/compose/`가 바뀌었을 때만 움직인다.

| 실패한 곳 | 결과 |
| --- | --- |
| render-env · 이미지 pull | 떠 있는 컨테이너는 그대로. 1분마다 다시 시도, Slack 알림은 커밋마다 한 번 |
| up 뒤 app이 180초 안에 healthy가 안 됨 | 마지막 성공 **이미지 태그**로 되돌린다. 그 커밋은 다시 시도하지 않는다 |

- 되돌리는 것은 이미지 태그뿐이다. compose 파일이나 앱 설정 때문에 실패했으면 되돌림도 실패한다 → 그 커밋을 revert한다
- 교체는 멈췄다 다시 띄우는 방식이라 배포 때 1~2분 끊긴다 (k3s dev와 같다)
- healthcheck가 나중에 실패해도 컨테이너를 다시 띄우지 않는다 (k8s liveness 같은 것은 없다). traefik이 트래픽만 뺀다. 프로세스가 죽으면(`ExitOnOutOfMemoryError` 포함) `restart: unless-stopped`가 다시 띄운다
- Parameter Store 값만 바꾼 것은 감지하지 못한다 → 강제 배포
- `systemd/`나 `bootstrap.sh`를 고친 것은 노드에서 `bootstrap.sh`를 다시 실행해야 반영된다

## 운영 (노드에서, SSM Session Manager)

```bash
journalctl -u orbit-sync -f                 # 배포 로그
cd /opt/orbit/runtimes/compose
sudo docker compose ps
sudo docker compose logs -f --tail 200 app  # 컨테이너 로그 (서비스당 10MB × 3)
sudo bash /opt/orbit/runtimes/compose/bin/sync.sh dev --force   # 강제 배포 (설정을 다시 읽어 올린다)
sudo systemctl stop orbit-sync.timer        # 자동 배포 잠시 멈추기 (다시: start)
```

**태그 되돌리기**: infra 레포에서 `envs/dev/release.yaml`의 태그를 이전 SHA로 커밋한다(배포 이력이 Git에 남는다). 노드에서 `.env`를 손으로 고치면 다음 배포 때 덮인다. 배포한 뒤 `docker image prune -af`로 옛 이미지를 지우므로 이전 태그는 ECR에서 다시 받는다.

## 메모리 예산 (t4g.small, 2GiB + 스왑 2GiB)

| 컨테이너 | 한도 |
| --- | --- |
| app | 768Mi (올리지 않는다) |
| redis · redis-cache | 64Mi × 2 |
| alloy | 256Mi (GOMEMLIMIT 200MiB) |
| traefik | 96Mi |
| node-exporter | 48Mi |
| **합계** | **1,296Mi ≈ 1.27GiB** (한도 합. 1.3GiB 이하로 유지) |

나머지는 OS · dockerd · containerd 몫이다. 로컬 대역 앱으로 잰 값은 alloy 약 154Mi, traefik 약 24Mi, node-exporter 약 12Mi였다. 실제 노드에서는 아직 재지 않았다.

## 관측: k3s와 다른 점

라벨은 `cluster="orbit-<env>"`, `namespace="orbit-<env>"`, `container`(compose 서비스 이름), `pod`(컨테이너 이름), 앱 지표 `job="orbit-server"`라 알림 규칙 · 대시보드를 그대로 쓴다. 아래는 compose에서 값이 나오지 않는다.

| 대상 (terraform/shared) | 상태 |
| --- | --- |
| 알림 "배포 상태 이상 (Argo CD)" | 데이터 없음 → 울리지 않는다. 배포 실패는 `sync.sh`의 Slack 알림이 대신한다 |
| 알림 "OOM 발생" 설명 문구 | 규칙은 동작한다. 문구의 `kubectl get pods`는 `docker compose ps` · `journalctl -k`로 읽는다 |
| 패널 "재시작 (24시간)" · "배포 이상 앱" | `or vector(0)` 때문에 **항상 0(초록)** 으로 보인다. 믿지 않는다 |
| 패널 "재시작 (1시간 단위)" · "Argo CD 앱" · "문제 있는 컨테이너" | 비어 있다 |
| 패널 "컨테이너 메모리 vs 한도" · "CPU vs 한도" | 사용량은 나오고 한도선(kube_pod_container_resource_limits)이 없다 |

kubelet · etcd 지표도 없다.

node-exporter는 호스트 네트워크(`:9100`)를 쓰고 Alloy가 `host.docker.internal`(host-gateway)로 긁는다. 노드 보안 그룹이 80만 받으므로 밖에서는 닿지 않는다. **보안 그룹에 포트를 더 열 때 9100이 포함되지 않게 한다.** Docker 가상 인터페이스(`veth` · `br-` · `docker0`)의 네트워크 지표는 보내지 않는다.

## k3s에서 넘어오기

선행: 이 폴더가 main에 있어야 한다(새 노드가 main을 clone한다). `/orbit/dev/SLACK_WEBHOOK_URL`이 있어야 배포 알림이 온다.

1. Grafana Cloud에서 "orbit-server 다운"에 사일런스를 건다
2. `terraform/envs/dev/terraform.tfvars`를 `runtime = "compose"`로 바꿔 main에 올리고 `terraform plan`을 확인한다. 기대: 인스턴스 · 탄력적 IP 연결 교체, Argo CD CloudFront · `argocd.dev` 레코드 · etcd 스냅샷 정책 삭제. **탄력적 IP(`aws_eip.node`)가 삭제 · 교체 대상이면 멈춘다**
3. `terraform apply`. 기존 노드와 디스크(Redis의 로그인 상태, k3s etcd)는 사라진다
4. 새 노드에서 `/var/log/cloud-init-output.log`, `journalctl -u orbit-sync -f`. 첫 배포가 healthy가 되면 Slack에 알림이 온다
5. `https://dev-api.orbi-t.com` 응답, Swagger 인증, Grafana의 지표 · 로그(`cluster="orbit-dev"`)를 확인하고 사일런스를 해제한다

되돌리기는 [k3s README](../k3s/README.md#compose에서-k3s로-되돌리기).
