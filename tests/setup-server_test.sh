#!/usr/bin/env bash
# setup-server.sh against stand-ins:
#
#   make test
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
work=$(mktemp -d)
trap '[ -n "${KEEP:-}" ] || rm -rf "$work"' EXIT
. "$here/fakes.sh"
make_fakes "$work/bin"

cat > "$work/bin/apt-get" <<'EOF'
#!/bin/sh
echo "apt-get $*" >> "$CALLS"
case "$*" in
  *" install "*docker-compose-v2*) echo "${APT_COMPOSE%%+*}" > "$FAKE/compose-version" ;;
  *" install "*docker-compose-plugin*) echo 2.39.4 > "$FAKE/compose-version" ;;
esac
EOF
cat > "$work/bin/apt-cache" <<'EOF'
#!/bin/sh
echo "apt-cache $*" >> "$CALLS"
printf '%s:\n  Installed: (none)\n  Candidate: %s\n  Version table:\n' "${2:-}" "${APT_COMPOSE:-(none)}"
EOF
cat > "$work/bin/dpkg-query" <<'EOF'
#!/bin/sh
if [ -n "${DOCKER_CE:-}" ]; then printf 'install ok installed'; else exit 1; fi
EOF
printf '#!/bin/sh\nexit 0\n' > "$work/bin/cloud-init"
cat > "$work/bin/systemctl" <<'EOF'
#!/bin/sh
echo "systemctl $*" >> "$CALLS"
EOF
cat > "$work/bin/ufw" <<'EOF'
#!/bin/sh
echo "ufw $*" >> "$CALLS"
if [ "$1" = status ]; then
  if [ -n "${UFW_ACTIVE:-}" ]; then echo "Status: active"; else echo "Status: inactive"; fi
fi
EOF
cat > "$work/bin/id" <<'EOF'
#!/bin/sh
if [ "${1:-}" = -u ]; then echo "${NOT_ROOT:-0}"; else exec /usr/bin/id "$@"; fi
EOF
cat > "$work/bin/chown" <<'EOF'
#!/bin/sh
echo "chown $*" >> "$CALLS"
EOF
chmod +x "$work/bin"/*

REG=ghcr.io/aishie-education
AK=AKIAFAKEACCESSKEY0001
# shellcheck disable=SC2016 # literal $ inside S3 secret key
SK='fake/Secret+Key$0123456789abcdefghijklmno'
R2=0123456789abcdef0123456789abcdef
A=$(printf 'a%.0s' $(seq 64))
D=$(printf 'd%.0s' $(seq 64))

failed=0
fail() { echo "FAIL setup-server $case: $*" >&2; failed=1; }

setup() {
  case=$1
  export FAKE=$work/$case CALLS=$work/$case/calls
  mkdir -p "$FAKE"
  : > "$CALLS"
  export AISHIE_ETC=$FAKE/etc AISHIE_STATE=$FAKE/state AISHIE_APP=$FAKE/opt AISHIE_DATA=$FAKE/srv \
    AISHIE_BACKUPS=$FAKE/backups AISHIE_BIN=$FAKE/usr-local-bin AISHIE_UNITS=$FAKE/units \
    AISHIE_LOCK_FILE=$FAKE/lock AISHIE_LOG_FILE=$FAKE/log AISHIE_HEALTH_TRIES=3
  unset PULL_FAIL CADDY_FAIL FLOCK_FAIL COMPOSE_PULL_FAIL ISSUE_FAIL SERVICE_TOKEN APT_COMPOSE DOCKER_CE UFW_ACTIVE NOT_ROOT COMPOSE_VERSION INVOCATION_ID \
    S3_LIST S3_HEAD S3_CORS_GET S3_CORS_PUT S3_DOWN AISHIE_STORAGE AISHIE_S3_BUCKET AISHIE_S3_REGION AISHIE_S3_ENDPOINT \
    AISHIE_S3_PATH_STYLE AISHIE_R2_ACCOUNT_ID AISHIE_R2_JURISDICTION AISHIE_S3_ACCESS_KEY AISHIE_S3_SECRET_KEY ANSWERS
  image tenant "$A" v0.2.0 abc1234
  tag "$REG/aishie-tenant:edge" "$A"
}
lib() { PATH="$work/bin:$PATH" AISHIE_SETUP_LIB=1 sh -c '. "$0"; "$@"' "$root/setup-server.sh" "$@"; }
setup_server() {
  PATH="$work/bin:$PATH" AISHIE_SETUP_LIB=1 ASKED=${ANSWERS:+1} sh -c '
    . "$0"
    own() { echo "chown $*" >> "$CALLS"; }
    systemd() { true; }
    if [ -n "$ASKED" ]; then st_interactive() { true; }; fi
    main "$@"' "$root/setup-server.sh" "$@" < "${ANSWERS:-/dev/null}" > "$FAKE/out" 2>&1
}
called() { grep -q -- "$1" "$CALLS"; }
said() { grep -q -- "$1" "$FAKE/out"; }
setting() { sed -n "s/^$2=//p" "$AISHIE_ETC/$1" | tail -n 1; }
mode() { stat -c %a "$1"; }
sums() { (cd "$AISHIE_ETC" && find . -type f -exec sha256sum {} + | sort); }
is_secrets_key() { [[ $1 =~ ^[A-Za-z0-9+/]{43}=$ ]] && [ "$(printf '%s' "$1" | base64 -d | wc -c)" = 32 ]; }

case=args
for good in "test.aishie.app edge" "localhost stable" "aishie.localhost edge" "a-b.example.edu edge" \
  "test.aishie.app staging" "localhost production"; do
  # shellcheck disable=SC2086 # split args
  lib check_args $good || fail "refused «$good»"
done
for bad in "'' edge" "a\ b edge" "-x edge" "../etc edge" "a..b edge" ".a edge" "a;id edge" \
  "test.aishie.app" "test.aishie.app dev" "test.aishie.app Edge" "test.aishie.app Staging" "test.aishie.app prod"; do
  if eval "lib check_args $bad" 2>/dev/null; then fail "took «$bad»"; fi
done
for pair in "edge edge" "stable stable" "staging edge" "production stable"; do
  [ "$(lib environment_of "${pair% *}")" = "${pair#* }" ] || fail "env map failed"
done

case=versions
for v in 2.24.0 2.24.6+ds1-0ubuntu1~24.04.1 v2.27.0 2.39.4 5.1.1 3.0; do
  lib version_at_least "$v" 2.24 || fail "$v refused"
done
for v in 2.23.3 2.20.2+ds1-0ubuntu1~22.04.1 1.29.2 v2.9.0 ''; do
  if lib version_at_least "$v" 2.24; then fail "«$v» accepted"; fi
done

case=docker-source
setup docker-source
[ "$(APT_COMPOSE=2.24.6+ds1-0ubuntu1~24.04.1 lib docker_source)" = "ubuntu 2.24.6+ds1-0ubuntu1~24.04.1" ] || fail "noble's compose"
[ "$(APT_COMPOSE=2.20.2+ds1-0ubuntu1~22.04.1 lib docker_source)" = docker ] || fail "jammy's compose"
[ "$(DOCKER_CE=1 APT_COMPOSE=2.24.6 lib docker_source)" = docker ] || fail "docker-ce present"

setup docker-there
lib install_docker > "$FAKE/out" 2>&1 || fail "exit $?: $(cat "$FAKE/out")"
! called "apt-get" || fail "installed unnecessarily"

setup docker-old
COMPOSE_VERSION=2.20.2 APT_COMPOSE=2.24.6+ds1-0ubuntu1~24.04.1 lib install_docker > "$FAKE/out" 2>&1 || fail "exit $?: $(cat "$FAKE/out")"
called "install -y -q docker.io docker-compose-v2" || fail "ran: $(cat "$CALLS")"

# Fresh server, edge: writes settings/secrets matching examples, pulls & deploys tenant.
setup fresh
setup_server test.aishie.app edge || fail "exit $?: $(cat "$FAKE/out")"
[ "$(setting aishie.env HOST)" = test.aishie.app ] || fail "HOST=$(setting aishie.env HOST)"
[ "$(setting aishie.env ENVIRONMENT)" = edge ] || fail "ENVIRONMENT=$(setting aishie.env ENVIRONMENT)"
[ "$(setting aishie.env TENANT_IMAGE)" = "$REG/aishie-tenant:edge" ] || fail "TENANT_IMAGE=$(setting aishie.env TENANT_IMAGE)"
[ "$(setting aishie.env TENANT_STOP_GRACE)" = 60s ] || fail "TENANT_STOP_GRACE=$(setting aishie.env TENANT_STOP_GRACE)"
[ -z "$(setting aishie.env FRAME_ANCESTORS)" ] || fail "FRAME_ANCESTORS should be unset"
while IFS='=' read -r n v; do
  [ "$(setting aishie.env "$n")" = "$v" ] || fail "$n=$(setting aishie.env "$n"), example has $v"
done < <(grep -E '^[A-Z_]+=' "$root/env/aishie.env.example")

for f in aishie core runtime postgres; do
  [ "$(mode "$AISHIE_ETC/$f.env")" = 600 ] || fail "$f.env mode"
done
core_pw=$(setting postgres.env AISHIE_CORE_DB_PASSWORD)
runtime_pw=$(setting postgres.env AISHIE_RUNTIME_DB_PASSWORD)
[[ $core_pw =~ ^[0-9a-f]{48}$ ]] || fail "core_pw shape"
[[ $runtime_pw =~ ^[0-9a-f]{48}$ ]] || fail "runtime_pw shape"
[ "$core_pw" != "$runtime_pw" ] || fail "same db password"
[ "$(setting core.env DATABASE_URL)" = "postgres://aishie_core:$core_pw@127.0.0.1:5432/aishie_core?sslmode=disable" ] ||
  fail "core DATABASE_URL: $(setting core.env DATABASE_URL)"
[ "$(setting runtime.env DATABASE_URL)" = "postgres://aishie_runtime:$runtime_pw@127.0.0.1:5432/aishie_runtime?sslmode=disable" ] ||
  fail "runtime DATABASE_URL: $(setting runtime.env DATABASE_URL)"
secrets_key=$(setting core.env SECRETS_KEY)
is_secrets_key "$secrets_key" || fail "SECRETS_KEY invalid"
[ "$(setting core.env BLOB_STORE)" = fs ] || fail "BLOB_STORE=$(setting core.env BLOB_STORE)"
[ "$(setting runtime.env KMS_KEY_ID)" = local:/secrets/kek/v1 ] || fail "KMS_KEY_ID"

kek=$AISHIE_ETC/runtime/secrets/kek/v1
[ "$(base64 -d < "$kek" | wc -c)" = 32 ] || fail "kek/v1 size"
[ "$(mode "$kek")" = 640 ] || fail "kek/v1 mode"
called "chown root:65532 ${kek%/*}/.v1.new" || fail "kek/v1 group"
for d in "$AISHIE_ETC" "$AISHIE_ETC/runtime" "$AISHIE_STATE" "$AISHIE_BACKUPS"; do
  [ "$(mode "$d")" = 700 ] || fail "$d mode"
done
for d in agents secrets secrets/kek secrets/core; do
  [ "$(mode "$AISHIE_ETC/runtime/$d")" = 750 ] || fail "runtime/$d mode"
  called "chown root:65532 $AISHIE_ETC/runtime/$d$" || fail "runtime/$d group"
done
called "chown 65532:65532 $AISHIE_DATA/core$" || fail "data dir owner"

for f in compose.yaml stack.yaml README.md caddy/Caddyfile caddy/cloudflare-ips env/core.env.example docs/troubleshooting.md; do
  cmp -s "$root/$f" "$AISHIE_APP/$f" || fail "$f not installed"
done
for f in aishie-update aishie aishie-storage aishie-front-proxy; do
  if ! cmp -s "$root/bin/$f" "$AISHIE_BIN/$f" || [ ! -x "$AISHIE_BIN/$f" ]; then fail "$f not installed"; fi
done
called "systemctl enable --now aishie-update.timer aishie-backup.timer aishie-front-proxy.timer" || fail "timers"
called "docker run --rm --network none -e HOST=test.aishie.app .* caddy:2 caddy validate" || fail "no caddy validate"
said "can pull $REG/aishie-tenant:edge" || fail "pull check: $(cat "$FAKE/out")"
grep -q "^TENANT_REF=$REG/aishie-tenant@sha256:$A$" "$AISHIE_STATE/images.env" || fail "tenant not deployed"

cred=$AISHIE_ETC/runtime/secrets/core/agent_runtime
called "exec -T tenant /usr/local/bin/aishie-ctl core service issue agent_runtime --label runtime --replace" ||
  fail "credential not issued: $(cat "$CALLS")"
[ -s "$cred" ] || fail "missing credential"
[ "$(mode "$cred")" = 600 ] || fail "cred mode"
called "s6-svc -r /run/service/runtime" || fail "runtime not restarted"
for secret in "$core_pw" "$runtime_pw" "$(setting postgres.env POSTGRES_PASSWORD)" "$(setting core.env SIGNING_KEY)" "$secrets_key" "$(cat "$kek")" "$(cat "$cred")"; do
  if grep -qF -- "$secret" "$FAKE/out" "$CALLS" "$FAKE/log"; then fail "leaked secret"; fi
done

# Re-run: preserves settings, secrets, and credential
case=again
before=$(sums)
: > "$CALLS"
setup_server test.aishie.app edge || fail "exit $?: $(cat "$FAKE/out")"
[ "$(sums)" = "$before" ] || fail "changed $AISHIE_ETC on re-run"
said "core/agent_runtime is there already: left as it is" || fail "said: $(cat "$FAKE/out")"
! called "service issue" || fail "re-issued credential"

# SECRETS_KEY migration on older core.env
setup secrets-key-added
setup_server test.aishie.app edge || fail "exit $?: $(cat "$FAKE/out")"
core_env=$AISHIE_ETC/core.env
grep -v '^SECRETS_KEY=' "$core_env" > "$FAKE/core.env.old"
for last_newline in yes no; do
  if [ "$last_newline" = yes ]; then cat "$FAKE/core.env.old" > "$core_env"; else printf '%s' "$(cat "$FAKE/core.env.old")" > "$core_env"; fi
  file=$(stat -c '%i %u:%g %a' "$core_env")
  : > "$CALLS"
  setup_server test.aishie.app edge || fail "exit $?: $(cat "$FAKE/out")"
  said "added SECRETS_KEY to $core_env" || fail "said: $(cat "$FAKE/out")"
  is_secrets_key "$(tail -n 1 "$core_env" | sed 's/^SECRETS_KEY=//')" || fail "bad SECRETS_KEY"
  cmp -s <(head -n -1 "$core_env") "$FAKE/core.env.old" || fail "corrupted core.env"
  [ "$(stat -c '%i %u:%g %a' "$core_env")" = "$file" ] || fail "replaced file instead of appending"
  called "up -d --no-deps --force-recreate tenant" || fail "tenant not recreated"
done

# UFW, caddy pull fail, tenant pull fail, issue fail
setup ufw
UFW_ACTIVE=1 setup_server test.aishie.app edge || fail "exit $?: $(cat "$FAKE/out")"
for rule in 80/tcp 443/tcp 443/udp; do called "ufw allow $rule" || fail "ufw: no $rule"; done

setup caddy-pull-fail
COMPOSE_PULL_FAIL=1 setup_server test.aishie.app edge || fail "exit $?: $(cat "$FAKE/out")"
grep -q "^TENANT_REF=" "$AISHIE_STATE/images.env" || fail "stopped before update"

setup no-pull
if PULL_FAIL=1 setup_server test.aishie.app edge; then fail "passed without pull"; fi
said "cannot pull $REG/aishie-tenant:edge" || fail "said: $(cat "$FAKE/out")"
said "As root: docker logout ghcr.io" || fail "pull help missing"

setup issue-refused
ISSUE_FAIL=1 setup_server test.aishie.app edge || fail "failed on pre-0025 Core: $(cat "$FAKE/out")"
said "warning: the runtime was not given its credential for Core" || fail "said: $(cat "$FAKE/out")"
[ ! -e "$AISHIE_ETC/runtime/secrets/core/agent_runtime" ] || fail "left credential behind"

# Stable channel rules
setup stable
setup_server aishie.example.edu stable || fail "exit $?: $(cat "$FAKE/out")"
[ "$(setting aishie.env ENVIRONMENT)" = stable ] || fail "ENVIRONMENT"
grep -qx 'TENANT_IMAGE=' "$AISHIE_ETC/aishie.env" || fail "TENANT_IMAGE should be empty on new stable"
! called "docker pull" || fail "pulled with empty TENANT_IMAGE"
said "Set the release stable runs, TENANT_IMAGE" || fail "missing next step"

setup partial
mkdir -p "$AISHIE_ETC"
echo "DATABASE_URL=kept" > "$AISHIE_ETC/core.env"
if setup_server test.aishie.app edge; then fail "passed with partial env files"; fi
said "postgres.env, core.env and runtime.env are there, but not all" || fail "said: $(cat "$FAKE/out")"

setup volume-without-env
mkdir -p "$FAKE/volumes"
touch "$FAKE/volumes/aishie_postgres"
if setup_server test.aishie.app edge; then fail "passed with orphan volume"; fi
said "volume aishie_postgres is there, but" || fail "said: $(cat "$FAKE/out")"

setup old-staging
setup_server test.aishie.app edge || fail "exit $?: $(cat "$FAKE/out")"
sed -i 's/^ENVIRONMENT=edge$/ENVIRONMENT=staging/' "$AISHIE_ETC/aishie.env"
image tenant "$D" v0.2.1 def4567
tag "$REG/aishie-tenant:edge" "$D"
setup_server test.aishie.app staging || fail "old-staging re-run: exit $?: $(cat "$FAKE/out")"
said "notice: staging is called edge now" || fail "no notice of staging arg"
grep -q "^TENANT_REF=$REG/aishie-tenant@sha256:$D$" "$AISHIE_STATE/images.env" ||
  fail "the new :edge not deployed: $(cat "$AISHIE_STATE/images.env")"

setup key-rotated
kek_dir=$AISHIE_ETC/runtime/secrets/kek
setup_server test.aishie.app edge || fail "exit $?: $(cat "$FAKE/out")"
mv "$kek_dir/v1" "$kek_dir/v2"
setup_server test.aishie.app edge || fail "key-rotated: exit $?: $(cat "$FAKE/out")"
[ ! -e "$kek_dir/v1" ] || fail "made v1 beside v2"

# Front-proxy & S3 storage integration
setup front-proxy
setup_server test.aishie.app edge || fail "exit $?: $(cat "$FAKE/out")"
echo FRONT_PROXY=cloudflare >> "$AISHIE_ETC/aishie.env"
setup_server test.aishie.app edge || fail "exit $?: $(cat "$FAKE/out")"
said "Proxy test.aishie.app by Cloudflare" || fail "said: $(cat "$FAKE/out")"

setup caddy-refuses
if CADDY_FAIL=1 setup_server test.aishie.app edge; then fail "passed with invalid Caddyfile"; fi

setup aws
AISHIE_S3_ACCESS_KEY=$AK AISHIE_S3_SECRET_KEY=$SK setup_server --storage aws --s3-region ap-east-1 --s3-bucket aishie-files test.aishie.app edge ||
  fail "exit $?: $(cat "$FAKE/out")"
[ "$(setting core.env BLOB_STORE)" = s3 ] || fail "BLOB_STORE"
[ "$(setting core.env S3_SECRET_KEY)" = "'$SK'" ] || fail "S3_SECRET_KEY quoting"
grep -q "^TENANT_REF=" "$AISHIE_STATE/images.env" || fail "tenant not deployed"

setup r2
AISHIE_STORAGE=r2 AISHIE_R2_ACCOUNT_ID=$R2 AISHIE_S3_ACCESS_KEY=$AK AISHIE_S3_SECRET_KEY=$SK setup_server test.aishie.app edge --s3-bucket=files ||
  fail "r2: exit $?: $(cat "$FAKE/out")"
[ "$(setting core.env S3_ENDPOINT) $(setting core.env S3_REGION) $(setting core.env S3_BUCKET)" = "$R2.r2.cloudflarestorage.com auto files" ] ||
  fail "R2 settings mismatch"

setup s3-dns-stable
AISHIE_S3_ACCESS_KEY=$AK AISHIE_S3_SECRET_KEY=$SK setup_server --storage s3 --s3-endpoint s3.example.edu --s3-bucket files --s3-path-style no aishie.example.edu stable ||
  fail "exit $?: $(cat "$FAKE/out")"
said "docker run --rm --entrypoint /usr/local/bin/aishie-core IMAGE help | grep S3_BUCKET_LOOKUP" ||
  fail "missing entrypoint S3 check hint: $(cat "$FAKE/out")"

setup not-root
if NOT_ROOT=1000 setup_server test.aishie.app edge; then fail "ran as non-root"; fi

# Legacy 0.3.x five-container upgrade: adds TENANT_IMAGE, backs up DBs, retires legacy containers.
setup legacy-upgrade
mkdir -p "$AISHIE_ETC/runtime/secrets/core" "$AISHIE_ETC/runtime/secrets/kek" "$AISHIE_ETC/runtime/agents" "$AISHIE_STATE" "$FAKE/legacy"
cat > "$AISHIE_ETC/aishie.env" <<EOF
HOST=test.aishie.app
ENVIRONMENT=edge
CORE_IMAGE=$REG/aishie-core:edge
RUNTIME_IMAGE=$REG/aishie-agent-runtime:edge
WEB_IMAGE=$REG/aishie-frontend:edge
AISHIE_SUBNET=172.30.83.0/24
AISHIE_CADDY_IP=172.30.83.10
RUNTIME_STOP_GRACE=30s
EOF
echo "DATABASE_URL=postgres://aishie_core:pw@postgres:5432/aishie_core?sslmode=disable" > "$AISHIE_ETC/core.env"
echo "SIGNING_KEY=keep-signing" >> "$AISHIE_ETC/core.env"
echo "SECRETS_KEY=$(openssl rand -base64 32)" >> "$AISHIE_ETC/core.env"
echo "POSTGRES_PASSWORD=pg" > "$AISHIE_ETC/postgres.env"
echo "DATABASE_URL=postgres://aishie_runtime:pw@postgres:5432/aishie_runtime?sslmode=disable" > "$AISHIE_ETC/runtime.env"
printf 'aissvc_keep\n' > "$AISHIE_ETC/runtime/secrets/core/agent_runtime"
openssl rand -base64 32 > "$AISHIE_ETC/runtime/secrets/kek/v1"
chmod 600 "$AISHIE_ETC"/*.env "$AISHIE_ETC/runtime/secrets/core/agent_runtime"
chmod 640 "$AISHIE_ETC/runtime/secrets/kek/v1"
touch "$AISHIE_STATE/core.last" "$AISHIE_STATE/runtime.checked" "$AISHIE_STATE/web.failed"
for lc in aishie-web-1 aishie-core-1 aishie-runtime-1 aishie-postgres-1; do
  echo running > "$FAKE/legacy/$lc"
done
echo running > "$FAKE/legacy/aishie-caddy-1"
setup_server test.aishie.app edge || fail "legacy-upgrade: exit $?: $(cat "$FAKE/out")"
[ "$(setting aishie.env CORE_IMAGE)" = "$REG/aishie-core:edge" ] || fail "legacy CORE_IMAGE altered"
[ "$(setting aishie.env TENANT_IMAGE)" = "$REG/aishie-tenant:edge" ] || fail "TENANT_IMAGE=$(setting aishie.env TENANT_IMAGE)"
[ "$(setting aishie.env TENANT_STOP_GRACE)" = 60s ] || fail "TENANT_STOP_GRACE"
for lc in aishie-web-1 aishie-core-1 aishie-runtime-1 aishie-postgres-1; do
  [ ! -e "$FAKE/legacy/$lc" ] || fail "$lc was not removed"
  said "retired legacy container $lc" || fail "missing retire message for $lc"
done
[ -e "$FAKE/legacy/aishie-caddy-1" ] || fail "caddy container should not be retired"
ls "$AISHIE_BACKUPS"/core-pre-single-tenant-*.dump >/dev/null 2>&1 || fail "missing core pre-migration dump"
ls "$AISHIE_BACKUPS"/runtime-pre-single-tenant-*.dump >/dev/null 2>&1 || fail "missing runtime pre-migration dump"
grep -q "^TENANT_REF=$REG/aishie-tenant@sha256:$A$" "$AISHIE_STATE/images.env" || fail "tenant not deployed after legacy upgrade"
[ ! -e "$AISHIE_STATE/core.last" ] && [ ! -e "$AISHIE_STATE/runtime.checked" ] && [ ! -e "$AISHIE_STATE/web.failed" ] || fail "legacy state files remained"

[ "$failed" = 0 ] && echo "setup-server.sh: ok"
exit "$failed"
