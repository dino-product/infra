#!/bin/bash
# infra main을 당겨 배포한다 (k3s의 Argo CD 역할). orbit-sync.timer가 1분마다 부른다
# 사용법: bash runtimes/compose/bin/sync.sh <env> [--force]
#   - envs/<env> · runtimes/compose가 마지막으로 처리한 커밋과 같으면 아무것도 하지 않는다. --force는 그래도 다시 올린다
#   - 컨테이너를 바꾸기 전(render-env · pull) 실패: 떠 있는 것은 그대로, 다음 타이머에 다시 시도 (알림은 커밋마다 한 번)
#   - 바꾼 뒤 app이 HEALTH_TIMEOUT 안에 healthy가 안 되면: 마지막 성공 이미지 태그로 되돌린다. 그 커밋은 다시 시도하지 않는다
#   - DRY_RUN=1: 원격을 fetch해 판단만 하고, 바꾸는 명령은 출력만 한다
set -euo pipefail

ENV=${1:?"dev 또는 prod를 인자로 주세요"}
FORCE=${2:-}
[[ -z $FORCE || $FORCE == --force ]] || { echo "알 수 없는 인자: $FORCE" >&2; exit 2; }
REGION=ap-northeast-2
COMPOSE_DIR=$(cd "$(dirname "$0")/.." && pwd)
ROOT=$(cd "$COMPOSE_DIR/../.." && pwd)
STATE_DIR=${STATE_DIR:-/var/lib/orbit}
HEALTH_TIMEOUT=${HEALTH_TIMEOUT:-180}
DRY_RUN=${DRY_RUN:-}

log() { echo "orbit-sync: $*"; }
run() { if [[ -n $DRY_RUN ]]; then echo "+ $*"; else "$@"; fi; }
compose() { run docker compose --project-directory "$COMPOSE_DIR" -f "$COMPOSE_DIR/docker-compose.yml" "$@"; }
record() { if [[ -n $DRY_RUN ]]; then echo "+ $1 <- $2"; else printf '%s\n' "$2" > "$STATE_DIR/$1"; fi; }
state() { cat "$STATE_DIR/$1" 2>/dev/null || true; }
env_value() { sed -n "s/^$1='\(.*\)'\$/\1/p" "$COMPOSE_DIR/.env" 2>/dev/null || true; }

notify() { # 알림 실패가 배포를 실패시키지 않는다. 웹훅 주소는 인자 · 로그에 남기지 않는다
  log "$1"
  if [[ -n $DRY_RUN ]]; then echo "+ slack: $1"; return 0; fi
  local url
  url=$(aws ssm get-parameter --region "$REGION" --with-decryption --name "/orbit/$ENV/SLACK_WEBHOOK_URL" \
    --query Parameter.Value --output text 2>/dev/null) || { log "SLACK_WEBHOOK_URL을 읽지 못해 알림을 건너뜁니다"; return 0; }
  printf 'url = "%s"\n' "$url" | curl -sS -m 10 -o /dev/null -K - -H 'Content-Type: application/json' \
    -d "$(jq -n --arg text "[orbit $ENV] $1" '{text: $text}')" || log "Slack 알림 전송 실패"
}

app_healthy() {
  if [[ -n $DRY_RUN ]]; then echo "+ app healthy 대기 (최대 ${HEALTH_TIMEOUT}s)"; return 0; fi
  local deadline=$((SECONDS + HEALTH_TIMEOUT)) id status
  while ((SECONDS < deadline)); do
    id=$(compose ps -q app 2>/dev/null || true)
    status=$([[ -n $id ]] && docker inspect -f '{{.State.Health.Status}}' "$id" 2>/dev/null || true)
    [[ $status == healthy ]] && return 0
    sleep 5
  done
  return 1
}

main() {
  run mkdir -p "$STATE_DIR"
  if [[ -z $DRY_RUN ]]; then
    exec 9> "$STATE_DIR/sync.lock"
    flock -n 9 || { log "다른 sync가 실행 중입니다"; exit 0; }
  fi

  git -C "$ROOT" fetch -q origin main
  local new last
  new=$(git -C "$ROOT" rev-parse origin/main)
  last=$(state rev)
  if [[ -z $FORCE && -n $last ]] && git -C "$ROOT" diff --quiet "$last" "$new" -- "envs/$ENV" runtimes/compose 2>/dev/null; then
    return 0 # 바뀐 것 없음: 로그도 남기지 않는다
  fi

  log "배포 시작: infra ${new:0:7} (이전 ${last:0:7}) ${FORCE}"
  run git -C "$ROOT" reset -q --hard "$new"

  # 여기까지의 실패는 떠 있는 컨테이너를 건드리지 않았다
  if ! run bash "$COMPOSE_DIR/bin/render-env.sh" "$ENV"; then abort "render-env 실패" "$new"; fi
  if ! compose pull -q; then abort "이미지 받기 실패" "$new"; fi

  local tag good
  if [[ -n $DRY_RUN ]]; then # reset · render를 안 했으니 새 커밋의 파일에서 읽는다
    tag=$(git -C "$ROOT" show "$new:envs/$ENV/release.yaml" | yq -r '.image.tag')
  else
    tag=$(env_value IMAGE_TAG)
  fi
  good=$(state last-good)

  if compose up -d --remove-orphans && app_healthy; then
    # 끈 프로필의 컨테이너는 --remove-orphans가 지우지 않는다
    if [[ -z $DRY_RUN && $(env_value COMPOSE_PROFILES) != *cache* ]]; then compose --profile cache rm -sf redis-cache; fi
    record rev "$new"
    record last-good "$tag"
    run rm -f "$STATE_DIR/notified"
    run docker image prune -af || log "옛 이미지 정리 실패"
    notify "배포 성공: 이미지 ${tag:0:7} (infra ${new:0:7})"
    return 0
  fi

  record rev "$new" # 같은 커밋을 1분마다 다시 올려 계속 끊기지 않게
  if [[ -z $good || $good == "$tag" ]]; then
    notify "배포 실패: 이미지 ${tag:0:7} (infra ${new:0:7}). 되돌릴 이전 태그가 없습니다"
    exit 1
  fi
  run sed -i "s/^IMAGE_TAG=.*/IMAGE_TAG='$good'/" "$COMPOSE_DIR/.env"
  if compose up -d --remove-orphans && app_healthy; then
    notify "배포 실패: 이미지 ${tag:0:7} (infra ${new:0:7}) → ${good:0:7}로 되돌렸습니다"
  else
    notify "배포 실패, 되돌림도 실패: 이미지 ${tag:0:7} → ${good:0:7} (infra ${new:0:7}). 노드를 확인하세요"
  fi
  exit 1
}

abort() { # $1 이유, $2 커밋
  if [[ $(state notified) != "$2" ]]; then
    notify "배포 중단: $1 (infra ${2:0:7}). 떠 있는 컨테이너는 그대로이고 1분 뒤 다시 시도합니다"
    record notified "$2"
  fi
  exit 1
}

main
