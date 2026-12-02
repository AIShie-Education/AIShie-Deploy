#!/bin/sh
# Stage isolated runtime environment files (/run/aishie/{postgres,core,runtime}.env),
# prepare container data/secret directories, and render /etc/nginx/nginx.conf from
# nginx.conf.template via envsubst (unless --env-only is given).
set -eu
umask 077

if [ "${1:-}" != "--contenv-loaded" ] && [ -d /var/run/s6/container_environment ] && [ -x /command/with-contenv ]; then
  exec /command/with-contenv "$0" --contenv-loaded "$@"
fi
if [ "${1:-}" = "--contenv-loaded" ]; then
  shift
fi

env_only=0
if [ "${1:-}" = "--env-only" ]; then
  env_only=1
fi

APP_UID=65532
INTERNAL_ENV=/var/lib/postgresql/.aishie-internal.env
RUN_DIR=/run/aishie

# Capture raw FRAME_ANCESTORS multiline status before s6-envdir may truncate newlines.
fa_cenv=/var/run/s6/container_environment/FRAME_ANCESTORS
if [ "$env_only" = 0 ] && [ -f "$fa_cenv" ]; then
  fa_lines=$(awk 'END { print NR + 0 }' "$fa_cenv")
  if [ "$fa_lines" -gt 1 ]; then
    echo "init-env: FRAME_ANCESTORS must be a single line" >&2
    exit 1
  fi
fi

install -d -m 700 "$RUN_DIR"
install -d -m 2775 -o postgres -g postgres /run/postgresql
install -d -m 755 /var/lib/postgresql
install -d -m 755 /data
if [ ! -d /data/blobs ]; then
  install -d -m 750 -o "$APP_UID" -g "$APP_UID" /data/blobs
fi
if [ ! -d /config ] && [ -w / ]; then
  install -d -m 750 -o root -g "$APP_UID" /config
fi
if [ ! -d /secrets ] && [ -w / ]; then
  install -d -m 750 -o root -g "$APP_UID" /secrets
fi
for sub in kek core; do
  if [ ! -d "/secrets/$sub" ] && [ -w /secrets ]; then
    install -d -m 750 -o root -g "$APP_UID" "/secrets/$sub"
  fi
done

tmp=$(mktemp -d)
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

: > "$tmp/postgres.env"
: > "$tmp/core.env"
: > "$tmp/runtime.env"
: > "$tmp/internal.env"

kv_get() {
  [ -f "$1" ] || return 0
  KV_KEY="$2" awk '
    BEGIN { k = ENVIRON["KV_KEY"]; prefix = k "="; len = length(prefix); val = "" }
    substr($0, 1, len) == prefix { val = substr($0, len + 1) }
    END { printf "%s", val }
  ' "$1"
}

kv_set() {
  KV_KEY="$2" KV_VAL="$3" awk '
    BEGIN { k = ENVIRON["KV_KEY"]; v = ENVIRON["KV_VAL"]; prefix = k "="; len = length(prefix); seen = 0 }
    substr($0, 1, len) == prefix {
      if (!seen) { print k "=" v; seen = 1 }
      next
    }
    { print }
    END { if (!seen) print k "=" v }
  ' "$1" > "$1.new"
  mv "$1.new" "$1"
}

kv_del() {
  [ -f "$1" ] || return 0
  KV_KEY="$2" awk '
    BEGIN { k = ENVIRON["KV_KEY"]; prefix = k "="; len = length(prefix) }
    substr($0, 1, len) == prefix { next }
    { print }
  ' "$1" > "$1.new"
  mv "$1.new" "$1"
}

load_dotenv() {
  [ -r "$1" ] || return 0
  awk '
    {
      sub(/\r$/, "")
      if ($0 ~ /^[ \t]*$/ || $0 ~ /^[ \t]*#/) next
      sub(/^[ \t]*export[ \t]+/, "")
      eq = index($0, "=")
      if (eq == 0) next
      k = substr($0, 1, eq - 1)
      gsub(/^[ \t]+|[ \t]+$/, "", k)
      if (k !~ /^[A-Za-z_][A-Za-z0-9_]*$/) next
      v = substr($0, eq + 1)
      n = length(v)
      if (n >= 2) {
        c1 = substr(v, 1, 1); c2 = substr(v, n, 1)
        if ((c1 == "\047" && c2 == "\047") || (c1 == "\"" && c2 == "\"")) {
          v = substr(v, 2, n - 2)
        }
      }
      order[++cnt] = k
      vals[k] = v
    }
    END {
      for (i = cnt; i >= 1; i--) {
        k = order[i]
        if (!(k in seen)) { seen[k] = 1; keep[i] = 1 }
      }
      for (i = 1; i <= cnt; i++) {
        if (keep[i]) { k = order[i]; print k "=" vals[k] }
      }
    }
  ' "$1" > "$tmp/load.part"
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    kv_set "$2" "${line%%=*}" "${line#*=}"
  done < "$tmp/load.part"
  rm -f "$tmp/load.part"
}

etc_dir=""
if [ -f /run/aishie-etc/postgres.env ] || [ -f /run/aishie-etc/core.env ] || [ -f /run/aishie-etc/runtime.env ]; then
  etc_dir=/run/aishie-etc
elif [ -f /etc/aishie/postgres.env ] || [ -f /etc/aishie/core.env ] || [ -f /etc/aishie/runtime.env ]; then
  etc_dir=/etc/aishie
fi

if [ -n "$etc_dir" ]; then
  load_dotenv "$etc_dir/postgres.env" "$tmp/postgres.env"
  load_dotenv "$etc_dir/core.env" "$tmp/core.env"
  load_dotenv "$etc_dir/runtime.env" "$tmp/runtime.env"
fi

if [ -r "$INTERNAL_ENV" ]; then
  load_dotenv "$INTERNAL_ENV" "$tmp/internal.env"
fi

# Helper: extract password from DATABASE_URL (postgres://user:pass@...) if needed.
db_pw_from_url() {
  printf '%s' "$1" | sed -n 's|^[a-z0-9+]*://[^:]*:\([^@]*\)@.*|\1|p'
}

# Resolve PostgreSQL, Core DB, Runtime DB passwords, SIGNING_KEY, SECRETS_KEY:
# priority: container env -> mounted env file -> internal persisted file -> generate.
resolve_secret() {
  _var=$1 _src=$2 _gen=$3
  _cval=$(printenv "$_var" 2>/dev/null || true)
  if [ -n "$_cval" ]; then
    printf '%s' "$_cval"
    return 0
  fi
  _fval=$(kv_get "$_src" "$_var")
  if [ -n "$_fval" ]; then
    printf '%s' "$_fval"
    return 0
  fi
  _ival=$(kv_get "$tmp/internal.env" "$_var")
  if [ -n "$_ival" ]; then
    printf '%s' "$_ival"
    return 0
  fi
  case $_gen in
    hex24) openssl rand -hex 24 ;;
    hex32) openssl rand -hex 32 ;;
    b64_32) openssl rand -base64 32 ;;
  esac
}

pg_pw=$(resolve_secret POSTGRES_PASSWORD "$tmp/postgres.env" hex24)
core_db_pw=$(printenv AISHIE_CORE_DB_PASSWORD 2>/dev/null || true)
[ -n "$core_db_pw" ] || core_db_pw=$(kv_get "$tmp/postgres.env" AISHIE_CORE_DB_PASSWORD)
if [ -z "$core_db_pw" ]; then
  _cu=$(printenv CORE_DATABASE_URL 2>/dev/null || true)
  [ -n "$_cu" ] || _cu=$(kv_get "$tmp/core.env" DATABASE_URL)
  core_db_pw=$(db_pw_from_url "$_cu")
fi
[ -n "$core_db_pw" ] || core_db_pw=$(kv_get "$tmp/internal.env" AISHIE_CORE_DB_PASSWORD)
[ -n "$core_db_pw" ] || core_db_pw=$(openssl rand -hex 24)

runtime_db_pw=$(printenv AISHIE_RUNTIME_DB_PASSWORD 2>/dev/null || true)
[ -n "$runtime_db_pw" ] || runtime_db_pw=$(kv_get "$tmp/postgres.env" AISHIE_RUNTIME_DB_PASSWORD)
if [ -z "$runtime_db_pw" ]; then
  _ru=$(printenv RUNTIME_DATABASE_URL 2>/dev/null || true)
  [ -n "$_ru" ] || _ru=$(kv_get "$tmp/runtime.env" DATABASE_URL)
  runtime_db_pw=$(db_pw_from_url "$_ru")
fi
[ -n "$runtime_db_pw" ] || runtime_db_pw=$(kv_get "$tmp/internal.env" AISHIE_RUNTIME_DB_PASSWORD)
[ -n "$runtime_db_pw" ] || runtime_db_pw=$(openssl rand -hex 24)

signing_key=$(resolve_secret SIGNING_KEY "$tmp/core.env" hex32)
secrets_key=$(resolve_secret SECRETS_KEY "$tmp/core.env" b64_32)

# Persist generated fallback secrets on /var/lib/postgresql (outside $PGDATA)
# so standalone containers without mounted host env files survive restarts cleanly.
need_persist=0
if [ -z "$etc_dir" ] || [ ! -f "$etc_dir/postgres.env" ]; then
  kv_set "$tmp/internal.env" POSTGRES_PASSWORD "$pg_pw"
  kv_set "$tmp/internal.env" AISHIE_CORE_DB_PASSWORD "$core_db_pw"
  kv_set "$tmp/internal.env" AISHIE_RUNTIME_DB_PASSWORD "$runtime_db_pw"
  need_persist=1
fi
if [ -z "$etc_dir" ] || [ ! -f "$etc_dir/core.env" ]; then
  kv_set "$tmp/internal.env" SIGNING_KEY "$signing_key"
  kv_set "$tmp/internal.env" SECRETS_KEY "$secrets_key"
  need_persist=1
fi
if [ "$need_persist" = 1 ]; then
  chmod 600 "$tmp/internal.env"
  chown root:root "$tmp/internal.env"
  mv "$tmp/internal.env" "$INTERNAL_ENV"
fi

# Ensure Runtime KMS KEK exists when /secrets/kek is empty and writable.
if [ -d /secrets/kek ] && [ -w /secrets/kek ]; then
  has_kek=0
  for k in /secrets/kek/*; do
    if [ -e "$k" ]; then
      has_kek=1
      break
    fi
  done
  if [ "$has_kek" = 0 ]; then
    openssl rand -base64 32 > /secrets/kek/.v1.new
    chmod 640 /secrets/kek/.v1.new
    chown "root:$APP_UID" /secrets/kek/.v1.new
    mv /secrets/kek/.v1.new /secrets/kek/v1
  fi
fi

# Postgres isolated env
pg_user=$(printenv POSTGRES_USER 2>/dev/null || true)
[ -n "$pg_user" ] || pg_user=$(kv_get "$tmp/postgres.env" POSTGRES_USER)
[ -n "$pg_user" ] || pg_user=postgres
pg_data=${PGDATA:-/var/lib/postgresql/18/docker}
{
  printf 'POSTGRES_USER=%s\n' "$pg_user"
  printf 'PGDATA=%s\n' "$pg_data"
  printf 'POSTGRES_PASSWORD=%s\n' "$pg_pw"
  printf 'AISHIE_CORE_DB_PASSWORD=%s\n' "$core_db_pw"
  printf 'AISHIE_RUNTIME_DB_PASSWORD=%s\n' "$runtime_db_pw"
} > "$tmp/postgres.final"

# Rewrite legacy container hostname @postgres:5432/ -> @127.0.0.1:5432/.
rewrite_db_url() {
  printf '%s' "$1" | sed 's|@postgres:5432/|@127.0.0.1:5432/|; s|@postgres/|@127.0.0.1:5432/|'
}

# Derive effective PUBLIC_URL
public_url=$(printenv PUBLIC_URL 2>/dev/null || true)
if [ -z "$public_url" ]; then
  c_host=$(printenv HOST 2>/dev/null || true)
  if [ -n "$c_host" ]; then
    public_url="https://${c_host}"
  else
    public_url=$(kv_get "$tmp/core.env" PUBLIC_URL)
  fi
fi
[ -n "$public_url" ] || public_url="http://127.0.0.1"
public_url=${public_url%/}

# Apply container env overrides for Core
for k in RUNTIME_AUDIENCES RUNTIME_URL SIGNING_KEY SECRETS_KEY SECRETS_KEY_PREVIOUS \
  ASSERTION_KEY ASSERTION_TTL BLOB_STORE BLOB_FS_ROOT S3_ENDPOINT S3_BUCKET S3_REGION \
  S3_BUCKET_LOOKUP S3_ACCESS_KEY S3_SECRET_KEY S3_USE_SSL OIDC_ISSUER OIDC_CLIENT_ID \
  OIDC_CLIENT_SECRET OIDC_DISPLAY_NAME OIDC_PROVIDER_NAME OIDC_SUBJECT_CLAIM OIDC_SCOPES \
  SSO_ALLOW_PRIVATE_ISSUERS TRUSTED_ORIGINS COOKIE_SAMESITE INSECURE_COOKIES SESSION_TTL PROPOSAL_TTL \
  RATE_LIMIT_PER_MINUTE RATE_LIMIT_BURST SIGN_IN_ATTEMPTS_PER_MINUTE JOBS JOBS_INTERVAL \
  TRANSCRIBE TRANSCRIBE_ALLOW_PRIVATE_ENDPOINTS SHUTDOWN_GRACE MAX_UPLOAD_BYTES \
  MAX_UPLOAD_MB RETENTION_DAYS RENDERER_BIN RENDERER_ENTRY MEMORY AGENT_SELF_SERVICE \
  AGENT_MAX_PER_OWNER JOIN_LINK_REGISTRATION SCHOOL_TIME_ZONE RENDITION_MAX_BYTES \
  ATTACHMENT_MAX_PER_MESSAGE DOCUMENT_MAX_FILES_PER_VERSION DOCUMENT_MAX_VERSION_BYTES \
  EXPORT_MAX_MESSAGES EXPORT_MAX_BYTES EXPORT_TTL BOOTSTRAP_NAME BOOTSTRAP_EMAIL \
  LOG_LEVEL LOG_FORMAT; do
  if _v=$(printenv "$k" 2>/dev/null) && [ -n "$_v" ]; then
    kv_set "$tmp/core.env" "$k" "$_v"
  fi
done
kv_set "$tmp/core.env" SIGNING_KEY "$signing_key"
kv_set "$tmp/core.env" SECRETS_KEY "$secrets_key"

core_db_url=$(printenv CORE_DATABASE_URL 2>/dev/null || true)
[ -n "$core_db_url" ] || core_db_url=$(kv_get "$tmp/core.env" DATABASE_URL)
if [ -n "$core_db_url" ]; then
  core_db_url=$(rewrite_db_url "$core_db_url")
else
  core_db_url="postgres://aishie_core:${core_db_pw}@127.0.0.1:5432/aishie_core?sslmode=disable"
fi

kv_set "$tmp/core.env" DATABASE_URL "$core_db_url"
kv_set "$tmp/core.env" HTTP_ADDR "127.0.0.1:8080"
kv_set "$tmp/core.env" PUBLIC_URL "$public_url"
kv_set "$tmp/core.env" TRUSTED_PROXIES "127.0.0.1/32"

rt_audiences=$(kv_get "$tmp/core.env" RUNTIME_AUDIENCES)
[ -n "$rt_audiences" ] || kv_set "$tmp/core.env" RUNTIME_AUDIENCES "${public_url}/runtime"

c_rt_url=$(printenv RUNTIME_URL 2>/dev/null || true)
if [ -n "$c_rt_url" ]; then
  kv_set "$tmp/core.env" RUNTIME_URL "$c_rt_url"
else
  kv_set "$tmp/core.env" RUNTIME_URL "http://127.0.0.1:9091/runtime"
fi

[ -n "$(kv_get "$tmp/core.env" TRANSCRIBE)" ] || kv_set "$tmp/core.env" TRANSCRIBE "true"
[ -n "$(kv_get "$tmp/core.env" BLOB_STORE)" ] || kv_set "$tmp/core.env" BLOB_STORE "fs"
[ -n "$(kv_get "$tmp/core.env" BLOB_FS_ROOT)" ] || kv_set "$tmp/core.env" BLOB_FS_ROOT "/data/blobs"

# Ensure Runtime-only / Postgres-only keys never appear in Core env
for k in POSTGRES_USER POSTGRES_PASSWORD AISHIE_CORE_DB_PASSWORD AISHIE_RUNTIME_DB_PASSWORD \
  KMS_KEY_ID CORE_SERVICE_CREDENTIAL CORE_BASE_URL CORE_BASE_URL_ALLOWLIST API_ADDR \
  API_AUDIENCE API_TRUSTED_PROXIES RUNNER_BIN RUNNER_ENTRY RUNNER_PORT WORKER_ID PRICES; do
  kv_del "$tmp/core.env" "$k"
done

# Apply container env overrides for Runtime
for k in CONFIG SECRETS_DIR KMS_KEY_ID CORE_BASE_URL CORE_BASE_URL_ALLOWLIST API_AUDIENCE \
  CORE_ASSERTION_KEY CORE_SERVICE_CREDENTIAL RUNNER_BIN RUNNER_ENTRY RUNNER_PORT WORKER_ID \
  PRICES EGRESS_PROXY ADMIN_ACTOR_IDS LOG_REDACT_EXTRA SHUTDOWN_GRACE LOG_LEVEL LOG_FORMAT; do
  if _v=$(printenv "$k" 2>/dev/null) && [ -n "$_v" ]; then
    kv_set "$tmp/runtime.env" "$k" "$_v"
  fi
done
# Forward any AISHIE_SECRET_* container env vars to Runtime
env | awk -F= '/^AISHIE_SECRET_[A-Za-z0-9_]*=/ { print }' > "$tmp/rt_secrets.env"
while IFS= read -r line || [ -n "$line" ]; do
  [ -n "$line" ] || continue
  kv_set "$tmp/runtime.env" "${line%%=*}" "${line#*=}"
done < "$tmp/rt_secrets.env"

rt_db_url=$(printenv RUNTIME_DATABASE_URL 2>/dev/null || true)
[ -n "$rt_db_url" ] || rt_db_url=$(kv_get "$tmp/runtime.env" DATABASE_URL)
if [ -n "$rt_db_url" ]; then
  rt_db_url=$(rewrite_db_url "$rt_db_url")
else
  rt_db_url="postgres://aishie_runtime:${runtime_db_pw}@127.0.0.1:5432/aishie_runtime?sslmode=disable"
fi

kv_set "$tmp/runtime.env" DATABASE_URL "$rt_db_url"
kv_set "$tmp/runtime.env" HTTP_ADDR "127.0.0.1:9090"
kv_set "$tmp/runtime.env" API_ADDR "127.0.0.1:9091"
kv_set "$tmp/runtime.env" API_TRUSTED_PROXIES "127.0.0.1/32"
[ -n "$(kv_get "$tmp/runtime.env" CONFIG)" ] || kv_set "$tmp/runtime.env" CONFIG "/config"
[ -n "$(kv_get "$tmp/runtime.env" SECRETS_DIR)" ] || kv_set "$tmp/runtime.env" SECRETS_DIR "/secrets"
[ -n "$(kv_get "$tmp/runtime.env" KMS_KEY_ID)" ] || kv_set "$tmp/runtime.env" KMS_KEY_ID "local:/secrets/kek/v1"
[ -n "$(kv_get "$tmp/runtime.env" LOG_FORMAT)" ] || kv_set "$tmp/runtime.env" LOG_FORMAT "json"
kv_set "$tmp/runtime.env" RUNNER_BIN "/usr/local/bin/node"
[ -n "$(kv_get "$tmp/runtime.env" RUNNER_ENTRY)" ] || kv_set "$tmp/runtime.env" RUNNER_ENTRY "/opt/aishie/runner/dist/index.js"

rt_core_url=$(kv_get "$tmp/runtime.env" CORE_BASE_URL)
[ -n "$rt_core_url" ] || rt_core_url=$public_url
rt_core_url=${rt_core_url%/}
kv_set "$tmp/runtime.env" CORE_BASE_URL "$rt_core_url"

rt_allowlist=$(kv_get "$tmp/runtime.env" CORE_BASE_URL_ALLOWLIST)
[ -n "$rt_allowlist" ] || kv_set "$tmp/runtime.env" CORE_BASE_URL_ALLOWLIST "$rt_core_url"

rt_aud=$(kv_get "$tmp/runtime.env" API_AUDIENCE)
[ -n "$rt_aud" ] || kv_set "$tmp/runtime.env" API_AUDIENCE "${public_url}/runtime"

# Ensure Core-only / Postgres-only keys never appear in Runtime env
for k in POSTGRES_USER POSTGRES_PASSWORD AISHIE_CORE_DB_PASSWORD AISHIE_RUNTIME_DB_PASSWORD \
  SIGNING_KEY SECRETS_KEY SECRETS_KEY_PREVIOUS ASSERTION_KEY ASSERTION_TTL S3_ACCESS_KEY \
  S3_SECRET_KEY OIDC_CLIENT_SECRET RUNTIME_URL RUNTIME_AUDIENCES BLOB_STORE BLOB_FS_ROOT \
  TRUSTED_PROXIES INSECURE_COOKIES; do
  kv_del "$tmp/runtime.env" "$k"
done

for name in postgres.final core.env runtime.env; do
  chmod 600 "$tmp/$name"
  chown root:root "$tmp/$name"
done
mv "$tmp/postgres.final" "$RUN_DIR/postgres.env"
mv "$tmp/core.env" "$RUN_DIR/core.env"
mv "$tmp/runtime.env" "$RUN_DIR/runtime.env"

if [ "$env_only" = 1 ]; then
  exit 0
fi

# Render /etc/nginx/nginx.conf from template using FRAME_ANCESTORS.
frame_ancestors=${FRAME_ANCESTORS:-}
[ -n "$frame_ancestors" ] || frame_ancestors="'self'"
case $frame_ancestors in
  \"*\")
    _inner=${frame_ancestors#\"}
    frame_ancestors=${_inner%\"}
    [ -n "$frame_ancestors" ] || frame_ancestors="'self'"
    ;;
esac

if [ "$(printf '%s' "$frame_ancestors" | tr -d '\r' | awk 'END { print NR + 0 }')" -gt 1 ]; then
  echo "init-env: FRAME_ANCESTORS must be a single line" >&2
  exit 1
fi
case $frame_ancestors in
  *\"* | *\;* | *\{* | *\}* | *"$(printf '\r')"*)
    echo "init-env: FRAME_ANCESTORS contains invalid characters: ${frame_ancestors}" >&2
    exit 1
    ;;
esac

# shellcheck disable=SC2016 # envsubst expects the literal variable name
FRAME_ANCESTORS="$frame_ancestors" envsubst '${FRAME_ANCESTORS}' \
  < /etc/nginx/nginx.conf.template > /etc/nginx/nginx.conf.new
chmod 644 /etc/nginx/nginx.conf.new
chown root:root /etc/nginx/nginx.conf.new
mv /etc/nginx/nginx.conf.new /etc/nginx/nginx.conf
nginx -t -q 2>/dev/null || nginx -t
