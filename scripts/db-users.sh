#!/bin/bash
# Supabase DB에 역할 3개를 만들고 권한을 맞춘다. 다시 실행해도 된다 (비밀번호 · 권한을 덮어쓴다)
#   orbit_<env>   : 앱 계정. public 스키마에 테이블을 만들고 소유한다 (Flyway)
#   orbit_<env>_ro: 사람용 조회만 (기본 읽기 전용 트랜잭션)
#   orbit_<env>_rw: 사람용 데이터 수정까지 (스키마 변경 · flyway 기록은 못 건드림)
# 관리자가 로컬에서: AWS_PROFILE=orbit-admin, DB 터널(localhost:15432)을 연 상태로 실행
#   aws ssm start-session --target <dev 노드 ID> --document-name Orbit-DevDbPortForward
#   SUPABASE_REF=<프로젝트 ref> bash scripts/db-users.sh dev   (Supabase postgres 암호는 실행 중에 묻는다)
# Supabase는 dev 노드 IP에서 오는 접속만 받으므로(Network Restrictions) 터널 없이는 접속이 거절된다
# 비밀번호: 앱은 Parameter Store DATABASE_PASSWORD(없으면 여기서 만든다), 사람용은 terraform/envs/<env>/db-users.tf
#   DB에는 SCRAM 해시만 보낸다 (평문 암호가 DB 로그에 남지 않게)
#   암호를 바꾸면 풀러가 이전 암호를 잠깐(10초 안팎) 기억해 바로 다음 로그인은 실패할 수 있다 → 잠시 뒤 다시 시도
# postgres 역할은 슈퍼유저가 아니다 (CREATEROLE · public 스키마 소유). 대시보드 Database Settings에서 암호를 바꿀 수 있다
set -euo pipefail

ENV=${1:?"dev 또는 prod를 인자로 주세요"}
[[ $ENV == dev || $ENV == prod ]] || { echo "ENV는 dev 또는 prod" >&2; exit 1; }
DB="orbit_${ENV}"
REGION=ap-northeast-2
PORT=${PGPORT:-15432}
SUPABASE_REF=${SUPABASE_REF:?"Supabase 프로젝트 ref를 SUPABASE_REF로 주세요"}
get() { aws ssm get-parameter --region "$REGION" --with-decryption \
  --name "/orbit/${ENV}/$1" --query Parameter.Value --output text; }

if ! APP_PW=$(get DATABASE_PASSWORD 2>/dev/null); then
  APP_PW=$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 32)
  aws ssm put-parameter --region "$REGION" --name "/orbit/${ENV}/DATABASE_PASSWORD" \
    --type SecureString --value "$APP_PW" >/dev/null
  echo "ok   DATABASE_PASSWORD (새로 만듦)"
fi
RO_PW=$(get DATABASE_RO_PASSWORD)
RW_PW=$(get DATABASE_RW_PASSWORD)
ADMIN_PW=${SUPABASE_DB_PASSWORD:-}
[[ -n $ADMIN_PW ]] || { read -rsp "Supabase postgres 암호: " ADMIN_PW; echo; }

# PostgreSQL SCRAM-SHA-256 검증자 (ALTER ROLE ... PASSWORD에 그대로 넣으면 서버가 해시로 저장한다)
scram() {
  PW="$1" python3 -I -c '
import base64, hashlib, hmac, os
pw, salt, it = os.environ["PW"].encode(), os.urandom(16), 4096
salted = hashlib.pbkdf2_hmac("sha256", pw, salt, it)
ck = hmac.new(salted, b"Client Key", "sha256").digest()
sk = hmac.new(salted, b"Server Key", "sha256").digest()
b = lambda x: base64.b64encode(x).decode()
print(f"SCRAM-SHA-256${it}:{b(salt)}${b(hashlib.sha256(ck).digest())}:{b(sk)}")'
}

# 세션 풀러는 사용자 이름 <역할>.<프로젝트 ref>로 프로젝트를 고른다
conn() { echo "host=127.0.0.1 port=${PORT} sslmode=require dbname=postgres user=$1.${SUPABASE_REF}"; }

# 1) 역할 만들기 · 비밀번호 · 스키마 권한 (postgres: CREATEROLE, public 스키마 소유자)
PGPASSWORD="$ADMIN_PW" psql "$(conn postgres)" -v ON_ERROR_STOP=1 -q <<SQL
\set app_pw '$(scram "$APP_PW")'
\set ro_pw '$(scram "$RO_PW")'
\set rw_pw '$(scram "$RW_PW")'
SELECT format('CREATE ROLE %I LOGIN CONNECTION LIMIT %s', r, n)
  FROM (VALUES ('${DB}', 20), ('${DB}_ro', 5), ('${DB}_rw', 5)) AS v(r, n)
 WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) \gexec
ALTER ROLE ${DB} PASSWORD :'app_pw';
ALTER ROLE ${DB}_ro PASSWORD :'ro_pw';
ALTER ROLE ${DB}_rw PASSWORD :'rw_pw';
ALTER ROLE ${DB}_ro SET default_transaction_read_only = on;
GRANT CONNECT ON DATABASE postgres TO ${DB}, ${DB}_ro, ${DB}_rw;
GRANT USAGE, CREATE ON SCHEMA public TO ${DB};
GRANT USAGE ON SCHEMA public TO ${DB}_ro, ${DB}_rw;
SQL

# 2) 테이블 권한 (앱 계정: 테이블 소유자). 앞으로 Flyway가 만드는 테이블에도 같은 권한이 붙는다
#    Supabase 기본 역할(anon · authenticated)에는 권한을 주지 않는다. Data API도 꺼 두었다
PGPASSWORD="$APP_PW" psql "$(conn "$DB")" -v ON_ERROR_STOP=1 -q <<SQL
GRANT SELECT ON ALL TABLES IN SCHEMA public TO ${DB}_ro;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO ${DB}_rw;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO ${DB}_rw;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO ${DB}_ro;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO ${DB}_rw;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO ${DB}_rw;
SELECT 'REVOKE INSERT, UPDATE, DELETE ON flyway_schema_history FROM ${DB}_rw'
 WHERE to_regclass('public.flyway_schema_history') IS NOT NULL \gexec
SQL

echo "완료: ${DB} (앱) · ${DB}_ro (조회) · ${DB}_rw (데이터 수정). 비밀번호 /orbit/${ENV}/DATABASE_PASSWORD · DATABASE_RO_PASSWORD · DATABASE_RW_PASSWORD"
