#!/usr/bin/env bash
# End-to-end verification of the single-tenant All-in-One AIshie container:
#
#   tests/e2e.sh [IMAGE]
#
# Verifies:
#   1. Cold boot, s6-overlay supervision, non-root service UIDs, loopback-only internals
#   2. PostgreSQL 18 dual-database/role isolation + /proc/<pid>/environ secret scoping
#   3. First-boot agent_runtime service credential issuance & file permissions
#   4. Nginx :80 routing, FRAME_ANCESTORS CSP, cache headers, Cookie stripping, :9090 hidden
#   5. Live admin bootstrap, OAuth well-known metadata, MCP tool streaming, and Runtime SSE chat
#   6. Graceful shutdown ordering (nginx -> core & runtime -> postgres) & warm volume restart
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
IMAGE=${1:-aishie-tenant:ci}
MOCK_MODEL="$here/mock-model.mjs"

for cmd in docker curl jq; do
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "e2e: missing required command: $cmd" >&2
    exit 1
  }
done
[ -f "$MOCK_MODEL" ] || {
  echo "e2e: missing mock model server at $MOCK_MODEL" >&2
  exit 1
}

work=$(mktemp -d)
suffix="$$"
c1="aishie-e2e-cold-$suffix"
c2="aishie-e2e-warm-$suffix"
vol_pg="aishie-e2e-pg-$suffix"
vol_data="aishie-e2e-data-$suffix"
vol_secrets="aishie-e2e-secrets-$suffix"
vol_config="aishie-e2e-config-$suffix"

cleanup() {
  docker rm -f "$c1" "$c2" >/dev/null 2>&1 || true
  docker volume rm -f "$vol_pg" "$vol_data" "$vol_secrets" "$vol_config" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

passed=0
check() {
  local label=$1
  shift
  if "$@"; then
    echo "ok: $label"
    passed=$((passed + 1))
  else
    echo "FAIL: $label" >&2
    if [ -s "$work/proc_report.json" ]; then
      jq -c '{targets: (.targets | map_values({pid, uid, keys})), listens}' "$work/proc_report.json" >&2 || true
    fi
    docker logs --tail 50 "$c1" >&2 || true
    docker logs --tail 50 "$c2" >&2 2>/dev/null || true
    echo "FAIL: $label" >&2
    exit 1
  fi
}

is() {
  if [ "$1" != "$2" ]; then
    echo "  got: «$1», expected: «$2»" >&2
    return 1
  fi
}
http_ok() {
  local code=$1 body=$2
  if [ "$code" != 200 ]; then
    echo "  HTTP $code (expected 200): $(cat "$body" 2>/dev/null || true)" >&2
    return 1
  fi
}
http_2xx() {
  local code=$1 body=$2
  if [ "$code" != 200 ] && [ "$code" != 201 ]; then
    echo "  HTTP $code (expected 200/201): $(cat "$body" 2>/dev/null || true)" >&2
    return 1
  fi
}
is_clean_stop() {
  if [ "$1" != "0 false" ] && [ "$1" != "143 false" ]; then
    echo "  got: «$1», expected: «0 false» or «143 false»" >&2
    return 1
  fi
}
has() { grep -qF -- "$1" "$2"; }
not_has() { ! grep -qF -- "$1" "$2"; }
jq_e() {
  if ! jq -e "$@" >/dev/null; then
    echo "  jq_e failed: $*" >&2
    return 1
  fi
}
jq_str() {
  if ! jq -e "$1" >/dev/null <<<"$2"; then
    echo "  jq filter failed ($1): $2" >&2
    return 1
  fi
}
not_docker_port() { ! docker port "$1" "$2" >/dev/null 2>&1; }
check_status_json() {
  if [ "$1" != 200 ]; then
    echo "  HTTP $1 (expected 200): $(cat "$2" 2>/dev/null || true)" >&2
    return 1
  fi
  if ! jq -e '.' "$2" >/dev/null; then
    echo "  invalid JSON body: $(cat "$2" 2>/dev/null || true)" >&2
    return 1
  fi
}

check_root_headers_and_body() {
  grep -qi "^Cache-Control: no-cache" "$1" &&
    grep -qiF "frame-ancestors 'self' https://lms.e2e.example" "$1" &&
    grep -qi "X-Content-Type-Options: nosniff" "$1" &&
    grep -qi "<html" "$2"
}

check_version_headers_and_json() {
  grep -qi "^Cache-Control: no-cache" "$1" &&
    jq -e ".version != null" "$2" >/dev/null
}

check_asset_headers() {
  grep -qi "^Cache-Control: .*immutable" "$1" &&
    grep -qiF "frame-ancestors 'self' https://lms.e2e.example" "$1"
}

wait_mock_model() {
  for _ in $(seq 1 20); do
    if docker exec "$1" curl -fsS --noproxy "*" http://127.0.0.1:19999/healthz >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.5
  done
  return 1
}

wait_runtime_agent() {
  local cid=$1 aid=$2
  for _ in $(seq 1 30); do
    if docker exec "$cid" curl -fsS --noproxy "*" http://127.0.0.1:9090/status \
      | jq -e --arg id "$aid" '.agents[]? | select(.agent_id == $id)' >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.5
  done
  return 1
}

wait_course_agent() {
  local course=$1 aid=$2 token=$3
  for _ in $(seq 1 30); do
    if curl -fsS -H "$host_hdr" -H "Authorization: Bearer ${token}" \
      "${base}/runtime/api/v1/courses/${course}/chat/agents" \
      | jq -e --arg id "$aid" 'any(.agents[]?; (.agent_id | ascii_downcase) == ($id | ascii_downcase))' >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.5
  done
  curl -sS -H "$host_hdr" -H "Authorization: Bearer ${token}" \
    "${base}/runtime/api/v1/courses/${course}/chat/agents" >&2 || true
  return 1
}

core_pid_of() {
  docker exec "$1" /usr/local/bin/node -e '
const fs = require("fs");
for (const e of fs.readdirSync("/proc")) {
  if (!/^\d+$/.test(e)) continue;
  try {
    const cmd = fs.readFileSync(`/proc/${e}/cmdline`, "utf8").split("\0")[0] || "";
    if (cmd.split("/").pop() === "aishie-core") { console.log(e); break; }
  } catch {}
}'
}

check_sse_events() {
  if [ "$1" != 1 ] || ! grep -q '^event: draft$' "$2" || ! grep -q '^event: message$' "$2"; then
    echo "  SSE done=$1; sse.out:" >&2
    cat "$2" >&2 || true
    if [ -s "$work/sse.err" ]; then
      echo "  sse.err:" >&2
      cat "$work/sse.err" >&2 || true
    fi
    return 1
  fi
}

check_shutdown_order() {
  if [ -z "$1" ] || [ -z "$2" ] || [ -z "$3" ] || [ -z "$4" ] ||
    [ "$1" -ge "$2" ] || [ "$1" -ge "$3" ] || [ "$2" -ge "$4" ] || [ "$3" -ge "$4" ]; then
    echo "  unexpected shutdown line numbers: nginx=${1:-missing} core=${2:-missing} runtime=${3:-missing} postgres=${4:-missing}" >&2
    return 1
  fi
}

check_warm_course() {
  [ "$1" = 200 ] && grep -qF "$2" "$3"
}

pick_port() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'
  else
    echo 18080
  fi
}

port=$(pick_port)
base="http://127.0.0.1:${port}"
host_hdr="Host: 127.0.0.1"
next_idem() {
  if [ -r /proc/sys/kernel/random/uuid ]; then
    cat /proc/sys/kernel/random/uuid
  else
    openssl rand -hex 16
  fi
}

wait_healthy() {
  local name=$1
  for _ in $(seq 1 90); do
    if docker exec "$name" /usr/local/bin/aishie-healthcheck >/dev/null 2>&1 \
      && curl -fsS -H "$host_hdr" "${base}/healthz" >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  return 1
}

core_api() {
  local method=$1 path=$2 cookie=${3:-} body=${4:-} out=$5
  local -a opts=(-sS -o "$out" -w '%{http_code}' -H "$host_hdr")
  if [ -n "$cookie" ]; then
    opts+=(-H "Cookie: ais_session=${cookie}")
  fi
  if [ "$method" != GET ] && [ "$method" != HEAD ]; then
    if [ -z "$body" ]; then
      body='{}'
    fi
    opts+=(-X "$method" -H 'Content-Type: application/json' -H "Idempotency-Key: $(next_idem)" -d "$body")
  fi
  curl "${opts[@]}" "${base}${path}"
}

parse_mcp_json() {
  local file=$1
  if grep -q '^data:' "$file"; then
    grep '^data:' "$file" | sed 's/^data:[[:space:]]*//' | jq -c -s '.[0]'
  else
    jq -c '.' "$file"
  fi
}

extract_session_cookie() {
  sed -n 's/^[Ss][Ee][Tt]-[Cc][Oo][Oo][Kk][Ii][Ee]:[[:space:]]*ais_session=\([^;[:space:]]*\).*/\1/p' "$1" | head -n 1 | tr -d '\r'
}

extract_mcp_sid() {
  sed -n 's/^[Mm][Cc][Pp]-[Ss][Ee][Ss][Ss][Ii][Oo][Nn]-[Ii][Dd]:[[:space:]]*//p' "$1" | head -n 1 | tr -d '\r'
}

echo "== Step 1: Cold boot, ports, s6 supervision, UIDs, loopback bindings"
docker volume create "$vol_pg" >/dev/null
docker volume create "$vol_data" >/dev/null
docker volume create "$vol_secrets" >/dev/null
docker volume create "$vol_config" >/dev/null

docker run -d --name "$c1" \
  -p "127.0.0.1:${port}:80" \
  --cap-add=SYS_PTRACE \
  -e PUBLIC_URL=http://127.0.0.1 \
  -e "FRAME_ANCESTORS='self' https://lms.e2e.example" \
  -e SHUTDOWN_GRACE=5s \
  -e AISHIE_SECRET_MOCK_KEY=e2e-mock-key \
  -v "$vol_pg:/var/lib/postgresql" \
  -v "$vol_data:/data" \
  -v "$vol_secrets:/secrets" \
  -v "$vol_config:/config" \
  "$IMAGE" >/dev/null

check "cold boot completes and healthcheck passes" wait_healthy "$c1"

pub_ports=$(docker port "$c1")
check "only container port 80 is published on loopback" grep -qxF "80/tcp -> 127.0.0.1:${port}" <<<"$pub_ports"
for hidden_port in 5432 8080 9090 9091; do
  check "container port ${hidden_port} is not published" not_docker_port "$c1" "$hidden_port"
done

ctl_ver=$(docker exec "$c1" /usr/local/bin/aishie-ctl version)
check "aishie-ctl version reports core, runtime, and web JSON" \
  jq_str '.core.version != "" and .runtime.version != "" and .web.version != ""' "$ctl_ver"

# Verify UIDs and loopback-only listening sockets via /proc using node (no procps/ss needed).
proc_report=$(docker exec "$c1" /usr/local/bin/node -e '
const fs = require("fs");
const targets = {};
for (const entry of fs.readdirSync("/proc")) {
  if (!/^\d+$/.test(entry)) continue;
  try {
    const rawCmd = fs.readFileSync(`/proc/${entry}/cmdline`);
    const argv = rawCmd.toString("utf8").split("\0").filter(Boolean);
    if (!argv.length) continue;
    const exe = argv[0].split("/").pop();
    if (!["postgres", "aishie-core", "aishie-agent-runtime", "nginx"].includes(exe)) continue;
    if (targets[exe]) continue;
    const status = fs.readFileSync(`/proc/${entry}/status`, "utf8");
    const uidLine = status.split("\n").find((l) => l.startsWith("Uid:"));
    const uid = uidLine ? uidLine.trim().split(/\s+/)[1] : "";
    const envObj = {};
    try {
      const envRaw = fs.readFileSync(`/proc/${entry}/environ`, "utf8");
      for (const kv of envRaw.split("\0")) {
        const idx = kv.indexOf("=");
        if (idx > 0) envObj[kv.slice(0, idx)] = kv.slice(idx + 1);
      }
    } catch {}
    targets[exe] = { pid: entry, uid, keys: Object.keys(envObj), env: envObj };
  } catch {}
}
const listens = [];
for (const proto of ["/proc/net/tcp", "/proc/net/tcp6"]) {
  if (!fs.existsSync(proto)) continue;
  const lines = fs.readFileSync(proto, "utf8").trim().split("\n").slice(1);
  for (const line of lines) {
    const cols = line.trim().split(/\s+/);
    if (cols[3] !== "0A") continue;
    const [ipHex, portHex] = cols[1].split(":");
    const p = parseInt(portHex, 16);
    const loop4 = ipHex === "0100007F";
    const loop6 = ipHex === "00000000000000000000000001000000";
    listens.push({ port: p, loopback: loop4 || loop6, proto });
  }
}
console.log(JSON.stringify({ targets, listens }));
')
printf '%s\n' "$proc_report" > "$work/proc_report.json"

check "aishie-core runs as UID 65532" is "$(jq -r '.targets["aishie-core"].uid' "$work/proc_report.json")" 65532
check "aishie-agent-runtime runs as UID 65532" is "$(jq -r '.targets["aishie-agent-runtime"].uid' "$work/proc_report.json")" 65532
check "postgres runs as non-root UID" test "$(jq -r '.targets["postgres"].uid' "$work/proc_report.json")" != 0

for internal_p in 5432 8080 9090 9091; do
  # shellcheck disable=SC2016 # $p is a jq variable inside single quotes
  check "port ${internal_p} listens only on loopback inside container" jq_e \
    --argjson p "$internal_p" '([.listens[] | select(.port == $p)] | length) > 0 and all(.listens[] | select(.port == $p); .loopback == true)' \
    "$work/proc_report.json"
done
check "port 80 listens inside container" jq_e 'any(.listens[]; .port == 80)' "$work/proc_report.json"

echo "== Step 2: Dual-DB isolation & /proc/<pid>/environ secret scoping"
check "Core process environ sets expected single-tenant vars" jq_e '
  .targets["aishie-core"].env.TRUSTED_PROXIES == "127.0.0.1/32" and
  .targets["aishie-core"].env.RUNTIME_URL == "http://127.0.0.1:9091/runtime" and
  (.targets["aishie-core"].env.DATABASE_URL | test("^postgres://aishie_core:.*@127\\.0\\.0\\.1:5432/aishie_core"))
' "$work/proc_report.json"

check "Runtime process environ sets expected single-tenant vars" jq_e '
  .targets["aishie-agent-runtime"].env.API_TRUSTED_PROXIES == "127.0.0.1/32" and
  .targets["aishie-agent-runtime"].env.KMS_KEY_ID == "local:/secrets/kek/v1" and
  (.targets["aishie-agent-runtime"].env.DATABASE_URL | test("^postgres://aishie_runtime:.*@127\\.0\\.0\\.1:5432/aishie_runtime"))
' "$work/proc_report.json"

check "Core environ excludes PostgreSQL superuser and Runtime-only secrets" jq_e '
  (.targets["aishie-core"].keys | index("POSTGRES_PASSWORD") == null) and
  (.targets["aishie-core"].keys | index("AISHIE_CORE_DB_PASSWORD") == null) and
  (.targets["aishie-core"].keys | index("AISHIE_RUNTIME_DB_PASSWORD") == null) and
  (.targets["aishie-core"].keys | index("KMS_KEY_ID") == null) and
  (.targets["aishie-core"].keys | index("CORE_SERVICE_CREDENTIAL") == null) and
  (.targets["aishie-core"].keys | index("AISHIE_SECRET_MOCK_KEY") == null)
' "$work/proc_report.json"

check "Runtime environ excludes PostgreSQL superuser and Core-only secrets" jq_e '
  (.targets["aishie-agent-runtime"].keys | index("POSTGRES_PASSWORD") == null) and
  (.targets["aishie-agent-runtime"].keys | index("AISHIE_CORE_DB_PASSWORD") == null) and
  (.targets["aishie-agent-runtime"].keys | index("AISHIE_RUNTIME_DB_PASSWORD") == null) and
  (.targets["aishie-agent-runtime"].keys | index("SIGNING_KEY") == null) and
  (.targets["aishie-agent-runtime"].keys | index("SECRETS_KEY") == null)
' "$work/proc_report.json"

check "Postgres environ excludes Core and Runtime application secrets" jq_e '
  (.targets["postgres"].keys | index("SIGNING_KEY") == null) and
  (.targets["postgres"].keys | index("SECRETS_KEY") == null) and
  (.targets["postgres"].keys | index("CORE_SERVICE_CREDENTIAL") == null) and
  (.targets["postgres"].keys | index("AISHIE_SECRET_MOCK_KEY") == null)
' "$work/proc_report.json"

db_check=$(docker exec "$c1" sh -eu -c '
  . /run/aishie/postgres.env
  test -n "$AISHIE_CORE_DB_PASSWORD"
  test -n "$AISHIE_RUNTIME_DB_PASSWORD"
  test "$AISHIE_CORE_DB_PASSWORD" != "$AISHIE_RUNTIME_DB_PASSWORD"

  PGPASSWORD="$AISHIE_CORE_DB_PASSWORD" psql -h 127.0.0.1 -U aishie_core -d aishie_core -tAc "SELECT count(*) FROM schema_migrations;" >/dev/null
  PGPASSWORD="$AISHIE_RUNTIME_DB_PASSWORD" psql -h 127.0.0.1 -U aishie_runtime -d aishie_runtime -tAc "SELECT count(*) FROM schema_migrations;" >/dev/null

  if PGPASSWORD="$AISHIE_CORE_DB_PASSWORD" psql -h 127.0.0.1 -U aishie_core -d aishie_runtime -c "SELECT 1;" >/dev/null 2>&1; then
    echo "cross-db core->runtime succeeded" >&2
    exit 1
  fi
  if PGPASSWORD="$AISHIE_RUNTIME_DB_PASSWORD" psql -h 127.0.0.1 -U aishie_runtime -d aishie_core -c "SELECT 1;" >/dev/null 2>&1; then
    echo "cross-db runtime->core succeeded" >&2
    exit 1
  fi
  echo isolated
')
check "dual-database ownership and cross-database denial work over loopback TCP" is "$db_check" isolated

echo "== Step 3: Automatic agent_runtime credential & KMS KEK permissions"
cred_meta=$(docker exec "$c1" sh -eu -c '
  stat -c "%a %u:%g" /secrets/core/agent_runtime
  grep -Eqx "aissvc_[A-Za-z0-9_-]+" /secrets/core/agent_runtime
  wc -l < /secrets/core/agent_runtime
')
check "agent_runtime credential has 0600 65532:65532 and single aissvc_ line" is "$(printf '%s' "$cred_meta" | tr '\n' ' ' | sed 's/ *$//')" "600 65532:65532 1"

kek_meta=$(docker exec "$c1" sh -eu -c '
  printf "%s %s\n" "$(stat -c "%a %u:%g" /secrets/kek/v1)" "$(base64 -d /secrets/kek/v1 | wc -c)"
')
check "kek/v1 has 0640 0:65532 and decodes to 32 bytes" is "$kek_meta" "640 0:65532 32"
cred_sha_before=$(docker exec "$c1" sha256sum /secrets/core/agent_runtime | cut -d ' ' -f 1)
check "pg_dump as postgres user succeeds over Unix socket" \
  docker exec -u postgres "$c1" sh -c 'pg_dump -U postgres -Fc aishie_core >/dev/null && pg_dump -U postgres -Fc aishie_runtime >/dev/null'

echo "== Step 4: Nginx routing, CSP frame-ancestors, cache headers, :9090 hidden"
check "Nginx config includes proxy_set_header Cookie \"\"; on /runtime/api/" \
  docker exec "$c1" grep -qF 'proxy_set_header Cookie "";' /etc/nginx/nginx.conf

curl -fsS -D "$work/root.hdr" -H "$host_hdr" "${base}/" -o "$work/root.html"
check "GET / returns index.html with no-cache and FRAME_ANCESTORS CSP" \
  check_root_headers_and_body "$work/root.hdr" "$work/root.html"

curl -fsS -D "$work/ver.hdr" -H "$host_hdr" "${base}/version.json" -o "$work/version.json"
check "GET /version.json returns no-cache JSON" \
  check_version_headers_and_json "$work/ver.hdr" "$work/version.json"

curl -fsS -D "$work/spa.hdr" -H "$host_hdr" "${base}/courses/e2e-spa-fallback" -o "$work/spa.html"
check "SPA non-asset route falls back to index.html with no-cache" cmp -s "$work/root.html" "$work/spa.html"

asset_file=$(docker exec "$c1" sh -c 'find /usr/share/nginx/html/assets -type f | head -n 1 | sed "s|^/usr/share/nginx/html/assets/||"')
[ -n "$asset_file" ] || { echo "e2e: no file in /usr/share/nginx/html/assets" >&2; exit 1; }
curl -fsS -D "$work/asset.hdr" -H "$host_hdr" "${base}/assets/${asset_file}" -o /dev/null
check "GET /assets/* sets immutable Cache-Control and CSP" check_asset_headers "$work/asset.hdr"

miss_code=$(curl -sS -o /dev/null -w '%{http_code}' -H "$host_hdr" "${base}/assets/missing-e2e-bundle.js")
check "missing /assets/* returns 404 (not SPA fallback)" is "$miss_code" 404

for wk in oauth-authorization-server oauth-protected-resource; do
  wk_code=$(curl -sS -H "$host_hdr" -o "$work/wk-${wk}.json" -w '%{http_code}' "${base}/.well-known/${wk}")
  check "GET /.well-known/${wk} returns 200 JSON from Core" check_status_json "$wk_code" "$work/wk-${wk}.json"
done

rt_info_code=$(curl -sS -H "$host_hdr" -o "$work/rt-info.json" -w '%{http_code}' "${base}/runtime/api/v1/info")
check "GET /runtime/api/v1/info returns 200 JSON from Runtime :9091" check_status_json "$rt_info_code" "$work/rt-info.json"

internal_status=$(docker exec "$c1" curl -fsS --noproxy '*' http://127.0.0.1:9090/status)
check "Runtime internal :9090/status responds on container loopback" jq_str '.worker != "" and has("agents")' "$internal_status"

curl -sS -H "$host_hdr" -o "$work/pub-status.out" "${base}/status"
check "Nginx :80 /status never exposes Runtime :9090 worker JSON" not_has '"worker"' "$work/pub-status.out"

echo "== Step 5: Live bootstrap, MCP streaming, and Runtime SSE chat with mock model"
admin_pw="E2e-Root-Password-${suffix}!"
student_pw="E2e-Student-Password-${suffix}!"

old_core_pid=$(core_pid_of "$c1")
printf '%s\n' "$admin_pw" | docker exec -i "$c1" /usr/local/bin/aishie-ctl core bootstrap \
  --name "E2E Root" --email "root@e2e.test" --password-stdin > "$work/bootstrap.out"
docker exec "$c1" s6-svc -r /run/service/core
for _ in $(seq 1 30); do
  new_core_pid=$(core_pid_of "$c1")
  if [ -n "$new_core_pid" ] && [ "$new_core_pid" != "$old_core_pid" ]; then
    break
  fi
  sleep 0.5
done
check "Core restarts healthy after bootstrap" wait_healthy "$c1"

login_code=$(curl -sS -D "$work/login.hdr" -o "$work/login.json" -w '%{http_code}' \
  -H "$host_hdr" -H 'Content-Type: application/json' \
  -d "{\"email\":\"root@e2e.test\",\"password\":\"${admin_pw}\"}" \
  "${base}/v1/auth/login")
check "root admin signs in via Nginx" http_ok "$login_code" "$work/login.json"
admin_session=$(extract_session_cookie "$work/login.hdr")
[ -n "$admin_session" ] || { echo "e2e: empty ais_session cookie" >&2; exit 1; }
root_id=$(jq -r '.actor_id' "$work/login.json")
if [ -z "$root_id" ] || [ "$root_id" = null ]; then
  echo "e2e: missing root actor_id" >&2
  exit 1
fi

code=$(core_api POST /v1/terms "$admin_session" '{"name":"2026 Fall","starts_on":"2026-09-01","ends_on":"2026-12-31"}' "$work/term.json")
check "POST /v1/terms succeeds" http_ok "$code" "$work/term.json"
term_id=$(jq -r '.result.id' "$work/term.json")

code=$(core_api POST /v1/departments "$admin_session" '{"name":"Computer Science"}' "$work/dept.json")
check "POST /v1/departments succeeds" http_ok "$code" "$work/dept.json"
dept_id=$(jq -r '.result.id' "$work/dept.json")

code=$(core_api POST /v1/courses "$admin_session" \
  "{\"dept_id\":\"${dept_id}\",\"term_id\":\"${term_id}\",\"code\":\"CS101\",\"section\":\"A\",\"title\":\"Algorithms E2E\"}" \
  "$work/course.json")
check "POST /v1/courses succeeds" http_ok "$code" "$work/course.json"
course_id=$(jq -r '.result.course_id' "$work/course.json")

code=$(core_api POST "/v1/courses/${course_id}/activate" "$admin_session" '{}' "$work/act.json")
check "POST /v1/courses/:id/activate succeeds" http_ok "$code" "$work/act.json"

code=$(core_api POST "/v1/courses/${course_id}/instructors" "$admin_session" "{\"actor_id\":\"${root_id}\"}" "$work/instructor.json")
check "POST /v1/courses/:id/instructors seats root as instructor" http_ok "$code" "$work/instructor.json"

code=$(core_api POST "/v1/courses/${course_id}/documents" "$admin_session" \
  '{"kind":"material","title":"Week 3: Quicksort","body_md":"# Quicksort\n\nQuicksort chooses a pivot before partitioning."}' \
  "$work/doc.json")
check "POST /v1/courses/:id/documents succeeds" http_ok "$code" "$work/doc.json"
doc_id=$(jq -r '.result.document_id' "$work/doc.json")

code=$(core_api POST "/v1/courses/${course_id}/documents/${doc_id}/publish" "$admin_session" '{}' "$work/pub.json")
check "POST /v1/courses/:id/documents/:doc/publish succeeds" http_ok "$code" "$work/pub.json"

code=$(core_api POST /v1/actors "$admin_session" \
  '{"kind":"human","display_name":"E2E Student","email":"student@e2e.test"}' "$work/student.json")
check "POST /v1/actors creates student" http_ok "$code" "$work/student.json"
student_id=$(jq -r '.result.actor_id' "$work/student.json")

code=$(core_api POST "/v1/actors/${student_id}/invite" "$admin_session" '{}' "$work/invite.json")
check "POST /v1/actors/:id/invite creates invite token" http_ok "$code" "$work/invite.json"
invite_tok=$(jq -r '.result.token' "$work/invite.json")

code=$(core_api POST /v1/auth/invite "" "{\"token\":\"${invite_tok}\",\"password\":\"${student_pw}\"}" "$work/accept.json")
check "POST /v1/auth/invite sets student password" http_ok "$code" "$work/accept.json"

s_login_code=$(curl -sS -D "$work/slogin.hdr" -o "$work/slogin.json" -w '%{http_code}' \
  -H "$host_hdr" -H 'Content-Type: application/json' \
  -d "{\"email\":\"student@e2e.test\",\"password\":\"${student_pw}\"}" \
  "${base}/v1/auth/login")
check "student signs in via Nginx" http_ok "$s_login_code" "$work/slogin.json"
student_session=$(extract_session_cookie "$work/slogin.hdr")
[ -n "$student_session" ] || { echo "e2e: empty student ais_session cookie" >&2; exit 1; }

code=$(core_api POST "/v1/courses/${course_id}/members" "$admin_session" \
  "{\"actor_id\":\"${student_id}\",\"preset\":\"student\"}" "$work/enroll.json")
check "student enrolled in course" http_ok "$code" "$work/enroll.json"

# MCP agent through Nginx /mcp streaming endpoint.
code=$(core_api POST /v1/me/agents "$admin_session" '{"display_name":"E2E MCP Bot","hosting":"mcp"}' "$work/mcp-agent.json")
check "MCP agent created" http_ok "$code" "$work/mcp-agent.json"
mcp_id=$(jq -r '.result.actor_id' "$work/mcp-agent.json")

code=$(core_api POST "/v1/courses/${course_id}/delegates" "$admin_session" \
  "{\"actor_id\":\"${mcp_id}\",\"preset\":\"course_tutor\"}" "$work/mcp-del.json")
check "MCP agent delegated as course_tutor" http_ok "$code" "$work/mcp-del.json"

mcp_tok=$(docker exec "$c1" /usr/local/bin/aishie-ctl core token issue --actor "$mcp_id" --label e2e-mcp --days 1)
[ -n "$mcp_tok" ] || { echo "e2e: empty MCP token" >&2; exit 1; }

mcp_init_code=$(curl -sS -D "$work/mcp-init.hdr" -o "$work/mcp-init.raw" -w '%{http_code}' \
  -H "$host_hdr" \
  -H "Authorization: Bearer ${mcp_tok}" \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"aishie-e2e","version":"1.0.0"}}}' \
  "${base}/mcp")
check "MCP initialize over Nginx /mcp returns 200" http_ok "$mcp_init_code" "$work/mcp-init.raw"
mcp_init_json=$(parse_mcp_json "$work/mcp-init.raw")
check "MCP initialize returns serverInfo and protocolVersion" \
  jq_str '.result.protocolVersion != null and .result.serverInfo != null' "$mcp_init_json"

mcp_sid=$(extract_mcp_sid "$work/mcp-init.hdr")
mcp_hdrs=(-H "$host_hdr" -H "Authorization: Bearer ${mcp_tok}" -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream')
if [ -n "$mcp_sid" ]; then
  mcp_hdrs+=(-H "Mcp-Session-Id: ${mcp_sid}")
fi

curl -fsS -o /dev/null "${mcp_hdrs[@]}" \
  -d '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
  "${base}/mcp"

curl -fsS "${mcp_hdrs[@]}" \
  -d '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}' \
  "${base}/mcp" -o "$work/mcp-tools.raw"
mcp_tools_json=$(parse_mcp_json "$work/mcp-tools.raw")
check "MCP tools/list exposes course_materials_search and document_get" \
  jq_str '[.result.tools[].name] | (index("course_materials_search") != null and index("document_get") != null)' \
  "$mcp_tools_json"

# Runtime + Node runner + mock model server inside container.
docker cp "$MOCK_MODEL" "$c1:/tmp/mock-model.mjs"
docker exec -d "$c1" /usr/local/bin/node /tmp/mock-model.mjs --port 19999
check "mock model server listens on 127.0.0.1:19999 inside container" wait_mock_model "$c1"

code=$(core_api POST /v1/me/agents "$admin_session" '{"display_name":"E2E Runtime Tutor","hosting":"runtime"}' "$work/rt-agent.json")
check "Runtime agent created" http_ok "$code" "$work/rt-agent.json"
rt_agent_id=$(jq -r '.result.actor_id' "$work/rt-agent.json")

code=$(core_api POST "/v1/courses/${course_id}/delegates" "$admin_session" \
  "{\"actor_id\":\"${rt_agent_id}\",\"preset\":\"course_tutor\"}" "$work/rt-del.json")
check "Runtime agent delegated as course_tutor" http_ok "$code" "$work/rt-del.json"

cat > "$work/tutor.yaml" <<YAML
agent:
  id: e2e-tutor
  display_name: E2E Runtime Tutor
  core:
    base_url: "http://127.0.0.1"
    transport: mcp
    agent_id: "${rt_agent_id}"
  model:
    adapter: openai_chat
    provider: openai_compatible
    model: e2e-model
    base_url: "http://127.0.0.1:19999/v1"
    key_ref: "secret://mock/key"
    params:
      max_output_tokens: 1000
  tools:
    mode: derived
    writes: false
YAML
docker cp "$work/tutor.yaml" "$c1:/tmp/tutor.yaml"
docker exec "$c1" install -g 65532 -m 640 /tmp/tutor.yaml /config/tutor.yaml

check "runtime check --live succeeds against local Core and mock model" \
  docker exec "$c1" /usr/local/bin/aishie-ctl runtime check --live

docker exec "$c1" s6-svc -h /run/service/runtime
check "Runtime reloads e2e-tutor on SIGHUP" wait_runtime_agent "$c1" e2e-tutor

code=$(core_api POST /v1/auth/assertion "$student_session" '{"audience":"http://127.0.0.1/runtime"}' "$work/assertion.json")
check "student obtains Core Ed25519 assertion for http://127.0.0.1/runtime" http_ok "$code" "$work/assertion.json"
assertion=$(jq -r '.assertion' "$work/assertion.json")
if [ -z "$assertion" ] || [ "$assertion" = null ]; then echo "e2e: missing assertion" >&2; exit 1; fi

check "Runtime issues agent token and lists e2e-tutor for course chat" \
  wait_course_agent "$course_id" "$rt_agent_id" "$assertion"

# Verify /runtime/api/* rejects cookie-only auth (Nginx strips Cookie: header).
cookie_only_code=$(curl -sS -o /dev/null -w '%{http_code}' \
  -H "$host_hdr" \
  -H "Cookie: ais_session=${student_session}" \
  -H 'Content-Type: application/json' \
  -d "{\"agent_id\":\"${rt_agent_id}\",\"body\":\"no bearer\",\"idempotency_key\":\"cookie-only\"}" \
  "${base}/runtime/api/v1/courses/${course_id}/conversations")
check "/runtime/api/* rejects browser cookie without Bearer assertion" is "$cookie_only_code" 401

# Create conversation with Bearer assertion (plus decoy Cookie that Nginx must strip).
conv_code=$(curl -sS -o "$work/conv.json" -w '%{http_code}' \
  -H "$host_hdr" \
  -H "Authorization: Bearer ${assertion}" \
  -H "Cookie: ais_session=${student_session}; evil=leak" \
  -H 'Content-Type: application/json' \
  -d "{\"agent_id\":\"${rt_agent_id}\",\"body\":\"How does quicksort choose a pivot?\",\"idempotency_key\":\"e2e-basic\"}" \
  "${base}/runtime/api/v1/courses/${course_id}/conversations")
check "POST /runtime/api/v1/courses/:id/conversations succeeds" http_2xx "$conv_code" "$work/conv.json"
conv_id=$(jq -r '.conversation.id' "$work/conv.json")
if [ -z "$conv_id" ] || [ "$conv_id" = null ]; then echo "e2e: missing conversation.id" >&2; exit 1; fi

# Consume live conversation SSE stream via Nginx /runtime/api/*.
: > "$work/sse.out"
curl -sS -N --max-time 30 \
  -H "$host_hdr" \
  -H "Authorization: Bearer ${assertion}" \
  "${base}/runtime/api/v1/courses/${course_id}/conversations/${conv_id}/stream" \
  > "$work/sse.out" 2>"$work/sse.err" &
sse_pid=$!

sse_done=0
for _ in $(seq 1 60); do
  if grep -q '^event: message$' "$work/sse.out" && grep -qF "Quicksort chooses a pivot." "$work/sse.out"; then
    sse_done=1
    break
  fi
  sleep 0.5
done
kill "$sse_pid" >/dev/null 2>&1 || true
wait "$sse_pid" >/dev/null 2>&1 || true

check "Runtime conversation SSE emits event: draft and event: message" \
  check_sse_events "$sse_done" "$work/sse.out"

msg_code=$(curl -sS -o "$work/messages.json" -w '%{http_code}' \
  -H "$host_hdr" \
  -H "Authorization: Bearer ${assertion}" \
  "${base}/runtime/api/v1/courses/${course_id}/conversations/${conv_id}/messages?limit=50")
check "GET conversation messages succeeds" http_ok "$msg_code" "$work/messages.json"
check "assistant message includes mock answer, sources_stated, sources, and token usage" jq_e '
  any(.messages[]; .role == "assistant" and (.body | contains("Quicksort chooses a pivot.")) and .sources_stated == true and (.sources | length) > 0 and .usage.input > 0 and .usage.output > 0)
' "$work/messages.json"

echo "== Step 6: Graceful shutdown sequence (docker stop -t 60) & warm restart"
docker stop -t 60 "$c1" >/dev/null
docker logs "$c1" > "$work/c1.logs" 2>&1

c1_state=$(docker inspect -f '{{.State.ExitCode}} {{.State.OOMKilled}}' "$c1")
check "cold container exited cleanly on SIGTERM (exit 0 or 143, not OOM)" is_clean_stop "$c1_state"

for sig_msg in "s6: nginx stopped" "s6: core stopped" "s6: runtime stopped" "s6: postgres stopped" \
  "shutting down" "aishie-runtime stopped" "database system is shut down"; do
  check "shutdown logs contain «${sig_msg}»" has "$sig_msg" "$work/c1.logs"
done

line_of() { grep -nF -- "$1" "$work/c1.logs" | tail -n 1 | cut -d: -f1; }
l_nginx=$(line_of "s6: nginx stopped")
l_core=$(line_of "s6: core stopped")
l_runtime=$(line_of "s6: runtime stopped")
l_pg=$(line_of "s6: postgres stopped")
check "shutdown order runs nginx -> core & runtime -> postgres" \
  check_shutdown_order "$l_nginx" "$l_core" "$l_runtime" "$l_pg"

docker run -d --name "$c2" \
  -p "127.0.0.1:${port}:80" \
  --cap-add=SYS_PTRACE \
  -e PUBLIC_URL=http://127.0.0.1 \
  -e "FRAME_ANCESTORS='self' https://lms.e2e.example" \
  -e SHUTDOWN_GRACE=5s \
  -e AISHIE_SECRET_MOCK_KEY=e2e-mock-key \
  -v "$vol_pg:/var/lib/postgresql" \
  -v "$vol_data:/data" \
  -v "$vol_secrets:/secrets" \
  -v "$vol_config:/config" \
  "$IMAGE" >/dev/null

check "warm container restarts healthy against persistent volumes" wait_healthy "$c2"

docker logs "$c2" > "$work/c2.logs" 2>&1
check "warm boot preserves existing agent_runtime credential without re-issuing" \
  has "init-credential: /secrets/core/agent_runtime already present; leaving unchanged" "$work/c2.logs"
check "PostgreSQL confirms prior clean shutdown on warm restart" \
  has "database system was shut down at" "$work/c2.logs"

cred_sha_after=$(docker exec "$c2" sha256sum /secrets/core/agent_runtime | cut -d ' ' -f 1)
check "agent_runtime credential checksum matches across container restart" is "$cred_sha_before" "$cred_sha_after"

warm_login_code=$(curl -sS -D "$work/wlogin.hdr" -o "$work/wlogin.json" -w '%{http_code}' \
  -H "$host_hdr" -H 'Content-Type: application/json' \
  -d "{\"email\":\"root@e2e.test\",\"password\":\"${admin_pw}\"}" \
  "${base}/v1/auth/login")
check "root admin signs in after container recreation without re-bootstrapping" http_ok "$warm_login_code" "$work/wlogin.json"
warm_session=$(extract_session_cookie "$work/wlogin.hdr")
code=$(core_api GET /v1/courses "$warm_session" "" "$work/warm-courses.json")
check "course persists across warm container restart" check_warm_course "$code" "$course_id" "$work/warm-courses.json"

docker stop -t 60 "$c2" >/dev/null
c2_state=$(docker inspect -f '{{.State.ExitCode}} {{.State.OOMKilled}}' "$c2")
check "warm container exited cleanly on SIGTERM" is_clean_stop "$c2_state"

echo "e2e: all ${passed} checks passed"
