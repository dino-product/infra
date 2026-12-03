#!/bin/bash
# envs/<env>/app.yaml · release.yaml과 Parameter Store에서 compose가 읽을 파일을 만든다 (k3s의 Helm 값 + External Secrets 역할)
#   .env            : compose 보간용 (이미지 · 도메인 · 원본 확인 헤더 · 프로필)
#   .env.app        : 앱 컨테이너 환경 변수
#   .env.alloy      : Grafana Cloud 전송 정보
#   swagger-htpasswd: Swagger 기본 인증
# 사용법: bash runtimes/compose/bin/render-env.sh dev   (노드 역할 또는 AWS 자격 필요. 값은 출력하지 않는다)
# 네 파일을 다 만든 뒤에 바꿔 넣는다 → 중간에 실패하면 이전 파일이 그대로 남는다
set -euo pipefail
umask 077

ENV=${1:?"dev 또는 prod를 인자로 주세요"}
REGION=ap-northeast-2
COMPOSE_DIR=$(cd "$(dirname "$0")/.." && pwd)
ROOT=$(cd "$COMPOSE_DIR/../.." && pwd)
APP="$ROOT/envs/$ENV/app.yaml"
RELEASE="$ROOT/envs/$ENV/release.yaml"
[[ -f $APP && -f $RELEASE ]] || { echo "envs/$ENV/app.yaml · release.yaml이 필요합니다" >&2; exit 1; }

fail() { echo "render-env: $*" >&2; exit 1; }
app() { yq -r "$1" "$APP"; }

[[ $(app '.env') == "$ENV" ]] || fail "$APP 의 env가 $ENV 가 아닙니다"
API_HOST=$(app '.host // ""')
[[ -n $API_HOST ]] || fail "$APP 에 host가 없습니다"
IMAGE_TAG=$(yq -r '.image.tag // ""' "$RELEASE")
[[ $IMAGE_TAG =~ ^[A-Za-z0-9_.-]+$ ]] || fail "$RELEASE 의 image.tag가 비었거나 태그 형식이 아닙니다"

TMP=$(mktemp -d "$COMPOSE_DIR/.render.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

# 이름을 하나씩 지정해 읽는다 (경로 전체 조회는 하지 않는다: 이 env에 있어도 앱에 안 넣는 값이 있다)
app '(.secretKeys // []) + (.tfParamKeys // []) + (.envSecretKeys // []) | .[]' > "$TMP/app-keys"
GRAFANA_KEYS=(GRAFANA_CLOUD_TOKEN GRAFANA_CLOUD_PROM_URL GRAFANA_CLOUD_PROM_USER GRAFANA_CLOUD_LOKI_URL GRAFANA_CLOUD_LOKI_USER)
{ cat "$TMP/app-keys"; printf '%s\n' ORIGIN_VERIFY SWAGGER_HTPASSWD "${GRAFANA_KEYS[@]}"; } | awk 'NF && !seen[$0]++' > "$TMP/keys"

names=()
fetch() { # GetParameters는 한 번에 10개까지
  aws ssm get-parameters --region "$REGION" --with-decryption --names "${names[@]}" --output json > "$TMP/batch.json"
  jq -c '.Parameters[]' "$TMP/batch.json" >> "$TMP/params.jsonl"
  names=()
}
: > "$TMP/params.jsonl"
while IFS= read -r key; do
  names+=("/orbit/$ENV/$key")
  if ((${#names[@]} == 10)); then fetch; fi
done < "$TMP/keys"
if ((${#names[@]} > 0)); then fetch; fi

# {이름: 값}. 하나라도 없으면 실패한다 (ExternalSecret과 같다)
jq -s --arg prefix "/orbit/$ENV/" 'map({key: (.Name | ltrimstr($prefix)), value: .Value}) | from_entries' "$TMP/params.jsonl" > "$TMP/params.json"
missing=$(jq -r --rawfile keys "$TMP/keys" '. as $p | $keys | split("\n") | map(select(length > 0 and ($p[.] == null))) | join(" ")' "$TMP/params.json")
[[ -z $missing ]] || fail "Parameter Store /orbit/$ENV/ 에 없는 이름: $missing"
# 값이 백슬래시로 끝나면 dotenv 작은따옴표로 적을 수 없다 (닫는 따옴표가 이스케이프된다)
broken=$(jq -r 'to_entries | map(select(.value | endswith("\\")) | .key) | join(" ")' "$TMP/params.json")
[[ -z $broken ]] || fail "값이 백슬래시로 끝나 .env에 적을 수 없습니다: $broken"

# dotenv 한 줄: 작은따옴표 값은 compose가 보간하지 않고, 여러 줄(.p8 키)도 그대로 읽는다
# shellcheck disable=SC2016  # jq 프로그램이라 $는 셸이 풀면 안 된다
DOTENV='def line($k; $v): $k + "=\u0027" + ($v | gsub("\u0027"; "\\\u0027")) + "\u0027";'
plain() { jq -rn --arg k "$1" --arg v "$2" "$DOTENV line(\$k; \$v)"; }
from_params() { # 파일의 이름 목록 순서대로
  jq -r --rawfile keys "$1" "$DOTENV . as \$p | \$keys | split(\"\\n\")[] | select(length > 0) | line(.; \$p[.])" "$TMP/params.json"
}

# .env.app: 비밀 값 먼저, 아래 비밀 아닌 값이 같은 이름이면 이긴다 (k8s에서 env가 envFrom을 이기는 것과 같다)
{
  from_params "$TMP/app-keys"
  plain SPRING_PROFILES_ACTIVE "$(app '.springProfile')"
  plain REDIS_HOST redis
  plain REDIS_PORT 6379
  plain JAVA_OPTS "$(app '.javaOpts')"
  if [[ $(app '.redisCache.enabled // false') == true ]]; then
    plain BOARD_CACHE_ENABLED true
    plain BOARD_CACHE_REDIS_HOST redis-cache
    plain BOARD_CACHE_REDIS_PORT 6379
  fi
  yq -o=json '.extraEnv // {}' "$APP" | jq -r "$DOTENV to_entries[] | line(.key; .value | tostring)"
} > "$TMP/.env.app"

printf '%s\n' "${GRAFANA_KEYS[@]}" > "$TMP/grafana-keys"
from_params "$TMP/grafana-keys" > "$TMP/.env.alloy"

# 비어 있으면 Traefik이 Swagger 라우터를 버려 인증 없는 라우터로 넘어간다 → 형식까지 확인한다
jq -r '.SWAGGER_HTPASSWD' "$TMP/params.json" > "$TMP/swagger-htpasswd"
grep -q '^[^:]\{1,\}:.\{1,\}' "$TMP/swagger-htpasswd" || fail "SWAGGER_HTPASSWD가 htpasswd 형식(사용자:해시)이 아닙니다"

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
sha() { sha256sum "$1" 2>/dev/null || shasum -a 256 "$1"; }
PROFILES=""
if [[ $(app '.redisCache.enabled // false') == true ]]; then PROFILES=cache; fi
{
  plain ORBIT_ENV "$ENV"
  plain IMAGE_REPO "${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com/orbit/server"
  plain IMAGE_TAG "$IMAGE_TAG"
  plain API_HOST "$API_HOST"
  plain ORIGIN_VERIFY "$(jq -r '.ORIGIN_VERIFY' "$TMP/params.json")"
  plain COMPOSE_PROFILES "$PROFILES"
  plain REDIS_CACHE_MAXMEMORY "$(app '.redisCache.maxmemory // "32mb"')"
  plain SWAGGER_HTPASSWD_SHA "$(sha "$TMP/swagger-htpasswd" | cut -c1-16)"
  plain ALLOY_CONFIG_SHA "$(sha "$COMPOSE_DIR/alloy/config.alloy" | cut -c1-16)"
} > "$TMP/.env"

for f in .env.app .env.alloy swagger-htpasswd .env; do mv -f "$TMP/$f" "$COMPOSE_DIR/$f"; done
echo "render-env: $ENV 완료 (이미지 태그 ${IMAGE_TAG:0:7}, 앱 비밀 값 $(awk 'NF' "$TMP/app-keys" | wc -l | tr -d ' ')개)"
