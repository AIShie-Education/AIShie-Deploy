#!/usr/bin/env bash
# Static configuration checks (no running stack required):
# 1. Render docker/nginx/nginx.conf.template via envsubst and verify routing,
#    Cookie stripping, proxy_buffering off, X-Forwarded-For passthrough, caching,
#    CSP frame-ancestors injection, and absence of runtime :9090 exposure.
# 2. Validate docker/s6-rc.d/ service dependency graph, signal configuration,
#    and script permissions.
# 3. Validate compose.yaml + stack.yaml via `docker compose config` and Caddyfile
#    via `caddy validate`/`adapt` whenever Docker/Caddy is installed (required in
#    CI; skipped gracefully on workstations without Docker).
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

failed=0
fail() { echo "FAIL config $case: $*" >&2; failed=1; }

# 1. Nginx configuration template checks
case=nginx-template
tpl=$root/docker/nginx/nginx.conf.template
[ -f "$tpl" ] || fail "missing docker/nginx/nginx.conf.template"

for fa in "'self'" "'self' https://canvas.example.edu" "'none'"; do
  out="$work/nginx.conf"
  # shellcheck disable=SC2016 # envsubst needs literal variable name
  FRAME_ANCESTORS="$fa" envsubst '${FRAME_ANCESTORS}' < "$tpl" > "$out"

  grep -qF "add_header Content-Security-Policy \"frame-ancestors ${fa}\" always;" "$out" ||
    fail "FRAME_ANCESTORS=${fa} did not render cleanly"
  [ "$(grep -cF "add_header Content-Security-Policy \"frame-ancestors ${fa}\" always;" "$out")" = 2 ] ||
    fail "Content-Security-Policy must be set on both /assets/ and / locations"
  ! grep -qF "\${FRAME_ANCESTORS}" "$out" || fail "unexpanded FRAME_ANCESTORS placeholder"
  ! grep -q '127\.0\.0\.1:9090' "$out" || fail "Nginx config references internal runtime :9090"

  # Ensure Nginx variables were NOT stripped by envsubst.
  # shellcheck disable=SC2016 # checking literal Nginx variable names
  for var in '$http_x_forwarded_for' '$http_host' '$forwarded_proto' '$scheme' '$uri'; do
    grep -qF "$var" "$out" || fail "envsubst stripped Nginx variable $var"
  done

  grep -q 'proxy_pass http://127.0.0.1:8080;' "$out" || fail "missing Core proxy_pass"
  grep -q 'proxy_pass http://127.0.0.1:9091;' "$out" || fail "missing Runtime proxy_pass"
  grep -q 'proxy_set_header Cookie "";' "$out" || fail "missing Cookie stripping on /runtime/api/"
  [ "$(grep -c 'proxy_buffering off;' "$out")" -ge 2 ] || fail "proxy_buffering off must be set for Core MCP and Runtime SSE"
  # shellcheck disable=SC2016 # checking literal Nginx variable in template output
  [ "$(grep -cF 'proxy_set_header X-Forwarded-For $http_x_forwarded_for;' "$out")" -ge 2 ] ||
    fail "missing X-Forwarded-For passthrough"
  grep -q 'immutable' "$out" || fail "/assets/ missing immutable Cache-Control"
  # shellcheck disable=SC2016 # checking literal Nginx $uri
  grep -qF 'try_files $uri =404;' "$out" || fail "/assets/ missing 404 fallback"
  # shellcheck disable=SC2016 # checking literal Nginx $uri
  grep -qF 'try_files $uri /index.html;' "$out" || fail "/ missing SPA fallback to /index.html"
done

# 2. s6-rc service graph checks
case=s6-rc
s6dir=$root/docker/s6-rc.d
for svc in postgres core runtime nginx; do
  [ -e "$s6dir/user/contents.d/$svc" ] || fail "user bundle missing $svc"
  [ "$(cat "$s6dir/$svc/type" 2>/dev/null)" = longrun ] || fail "$svc must be longrun"
  [ -x "$s6dir/$svc/run" ] || fail "$svc/run is not executable"
  [ -x "$root/docker/s6-rc.d/$svc/finish" ] || fail "$svc/finish is not executable"
done
for svc in init-env init-postgres init-core init-credential init-runtime; do
  [ "$(cat "$s6dir/$svc/type" 2>/dev/null)" = oneshot ] || fail "$svc must be oneshot"
  up_lines=$(wc -l < "$s6dir/$svc/up" | tr -d ' ')
  up_target=$(cat "$s6dir/$svc/up" 2>/dev/null || true)
  [ "$up_lines" = 1 ] || fail "$svc/up must be a single line (execlineb)"
  [ "$up_target" = "/etc/aishie/s6/${svc}.sh" ] || fail "$svc/up is '$up_target'"
  [ -x "$root/docker/s6/${svc}.sh" ] || fail "docker/s6/${svc}.sh is not executable"
done

# Verify startup/shutdown DAG edges:
# init-env -> init-postgres -> postgres -> init-core -> init-credential -> init-runtime -> {core, runtime} -> nginx
for edge in \
  "init-postgres:init-env" \
  "postgres:init-postgres" \
  "init-core:postgres" \
  "init-credential:init-core" \
  "init-runtime:init-credential" \
  "core:init-runtime" \
  "runtime:init-runtime" \
  "nginx:init-runtime" \
  "nginx:core" \
  "nginx:runtime"; do
  child=${edge%%:*} parent=${edge#*:}
  [ -e "$s6dir/$child/dependencies.d/$parent" ] || fail "s6 dependency missing: $child -> $parent"
done
[ "$(cat "$s6dir/postgres/notification-fd" 2>/dev/null)" = 3 ] || fail "postgres missing notification-fd=3"
[ "$(cat "$s6dir/postgres/down-signal" 2>/dev/null)" = SIGTERM ] || fail "postgres down-signal must be SIGTERM"
[ "$(cat "$s6dir/core/down-signal" 2>/dev/null)" = SIGTERM ] || fail "core down-signal must be SIGTERM"
[ "$(cat "$s6dir/runtime/down-signal" 2>/dev/null)" = SIGTERM ] || fail "runtime down-signal must be SIGTERM"
[ "$(cat "$s6dir/nginx/down-signal" 2>/dev/null)" = SIGQUIT ] || fail "nginx down-signal must be SIGQUIT"
grep -q '^STOPSIGNAL SIGTERM$' "$root/Dockerfile" || fail "Dockerfile must override postgres:18 STOPSIGNAL SIGINT with SIGTERM"
grep -q '^ENTRYPOINT \["/init"\]$' "$root/Dockerfile" || fail "Dockerfile must set ENTRYPOINT [\"/init\"]"
grep -q '^CMD \[\]$' "$root/Dockerfile" || fail "Dockerfile must reset postgres:18 CMD to []"
grep -q '^ARG TARGETARCH$' "$root/Dockerfile" || fail "Dockerfile must declare ARG TARGETARCH without a default value"

# 3. Docker Compose & Caddyfile validation (required in CI; skipped locally if docker absent)
if ! command -v docker >/dev/null 2>&1; then
  if [ "${CI:-}" = true ] || [ "${GITHUB_ACTIONS:-}" = true ]; then
    case=docker-missing
    fail "docker CLI is required in CI"
  else
    echo "config: docker not installed locally; skipping docker compose & caddy validate checks"
    [ "$failed" = 0 ] && echo "config: ok"
    exit "$failed"
  fi
fi

mkdir -p "$work/etc" "$work/state"
for f in aishie core runtime postgres; do cp "$root/env/$f.env.example" "$work/etc/$f.env"; done
export AISHIE_ETC=$work/etc AISHIE_STATE=$work/state
unset HOST TENANT_REF AISHIE_SUBNET AISHIE_CADDY_IP TENANT_STOP_GRACE FRAME_ANCESTORS
compose() { docker compose --project-directory "$root" -f "$root/compose.yaml" "$@"; }
hex() { printf "$1%.0s" $(seq 64); }
TENANT=ghcr.io/aishie-education/aishie-tenant@sha256:$(hex a)

for case in before-any-deploy deployed; do
  if [ "$case" = deployed ]; then
    printf 'TENANT_REF=%s\n' "$TENANT" > "$work/state/images.env"
  else
    printf '# nothing deployed yet\n' > "$work/state/images.env"
  fi
  compose config -q || { fail "docker compose config refused it"; continue; }
  model=$(compose config --format json)
  q() { jq -r "$1" <<< "$model"; }

  [ "$(q .name)" = aishie ] || fail "project $(q .name)"
  [ "$(q '.services | keys | sort | join(" ")')" = "caddy tenant" ] || fail "services: $(q '.services | keys | join(" ")')"
  [ "$(q '[.services | to_entries[] | select(.key != "caddy") | .value.ports[]? | select(.host_ip != "127.0.0.1")] | length')" = 0 ] ||
    fail "published beyond 127.0.0.1"
  [ "$(q '[.services.caddy.ports[].target] | sort | join(" ")')" = "80 443 443" ] || fail "Caddy's ports"
  [ "$(q '.services.tenant.ports[0].published')" = 8080 ] || fail "tenant health port moved"
  [ "$(q '.services.caddy.environment.HOST')" = test.aishie.app ] || fail "Caddy's HOST"
  [ "$(q '.services.tenant.environment.HOST')" = test.aishie.app ] || fail "tenant's HOST"
  [ "$(q '.services.tenant.environment.PUBLIC_URL')" = https://test.aishie.app ] || fail "tenant's PUBLIC_URL"
  [ "$(q '.services.tenant.environment.FRAME_ANCESTORS')" = "'self'" ] || fail "FRAME_ANCESTORS: $(q '.services.tenant.environment.FRAME_ANCESTORS')"
  grace=$(q '.services.tenant.stop_grace_period')
  [ "$grace" = "1m0s" ] || [ "$grace" = "60s" ] || fail "stop_grace_period: $grace"
  if [ "$case" = deployed ]; then
    [ "$(q '.services.tenant.image')" = "$TENANT" ] || fail "tenant runs $(q '.services.tenant.image')"
  else
    [ "$(q '.services.tenant.image')" = aishie.invalid/aishie-tenant:not-deployed-yet ] || fail "tenant runs $(q '.services.tenant.image')"
  fi
done

case=frame-ancestors
cp "$work/etc/aishie.env" "$work/aishie.env.orig"
for given in "\"'self' https://canvas.example.edu\"=>'self' https://canvas.example.edu" \
  "\"'none'\"=>'none'" "\"'self'\"=>'self'" "=>'self'" "\"\"=>'self'"; do
  cp "$work/aishie.env.orig" "$work/etc/aishie.env"
  printf 'FRAME_ANCESTORS=%s\n' "${given%%=>*}" >> "$work/etc/aishie.env"
  got=$(compose config --format json | jq -r '.services.tenant.environment.FRAME_ANCESTORS')
  [ "$got" = "${given#*=>}" ] || fail "FRAME_ANCESTORS=${given%%=>*} reached tenant as «$got», not «${given#*=>}»"
done
for script in aishie-update aishie aishie-storage aishie-front-proxy setup-server.sh; do
  target="$root/bin/$script"
  [ "$script" != setup-server.sh ] || target="$root/setup-server.sh"
  grep -q 'TENANT_STOP_GRACE FRAME_ANCESTORS' "$target" ||
    fail "$script does not clear TENANT_STOP_GRACE / FRAME_ANCESTORS"
done
cp "$work/aishie.env.orig" "$work/etc/aishie.env"

case=no-host
grep -v '^HOST=' "$work/etc/aishie.env" > "$work/etc/aishie.env.nohost"
mv "$work/etc/aishie.env.nohost" "$work/etc/aishie.env"
if out=$(compose config -q 2>&1); then fail "took aishie.env without HOST"; fi
grep -q "set HOST in /etc/aishie/aishie.env" <<< "$out" || fail "said: $out"

caddy=${CADDY:-$(command -v caddy || true)}
caddy_in() {
  if [ -n "$caddy" ]; then
    HOST=$2 "$caddy" "$3" --config "$1/Caddyfile" --adapter caddyfile
  else
    docker run --rm -e "HOST=$2" -v "$1:/etc/caddy:ro" "${CADDY_IMAGE:-caddy:2}" caddy "$3" --config /etc/caddy/Caddyfile --adapter caddyfile
  fi
}
routes() {
  jq -r '
    .apps.http.servers[].routes[] | select(.match[0].host == ["test.aishie.app"]) | .handle[] | .routes[] |
    (if .match[0].not then "not remote_ip" else ((.match // [{path: ["*"]}])[0].path | join(" ")) end) + " => " +
    ([.handle[] | if .handler == "subroute" then .routes[].handle[] else . end |
      if .handler == "reverse_proxy" then "reverse_proxy " + ([.upstreams[].dial] | join(","))
      elif .handler == "headers" then "headers -" + (.request.delete | join(" -"))
      elif .handler == "static_response" then "respond \(.status_code)"
      else .handler end] | join(", "))' <<< "${1:-null}" 2>&1
}
render() {
  local at=$work/$1
  shift
  rm -rf "$at"
  mkdir -p "$at/etc" "$at/state" "$at/bin"
  cp -R "$root/caddy" "$at/caddy"
  { echo HOST=test.aishie.app; printf '%s\n' "$@"; } > "$at/etc/aishie.env"
  printf '#!/bin/sh\necho "curl: (7) no network in tests/config.sh" >&2\nexit 7\n' > "$at/bin/curl"
  chmod +x "$at/bin/curl"
  PATH="$at/bin:$PATH" AISHIE_APP=$at AISHIE_ETC=$at/etc AISHIE_STATE=$at/state AISHIE_FRONT_PROXY_LIB=1 \
    sh -c '. "$0"; fp_write' "$root/bin/aishie-front-proxy" > "$at/out" 2>&1 || fail "aishie front-proxy did not write: $(cat "$at/out")"
}
want='/v1/* /mcp /mcp/* /healthz /.well-known/oauth-protected-resource /.well-known/oauth-protected-resource/* /.well-known/oauth-authorization-server /.well-known/oauth-authorization-server/* /.well-known/openid-configuration => reverse_proxy tenant:80
/runtime/api/* => headers -Cookie, reverse_proxy tenant:80
* => reverse_proxy tenant:80'

case=caddy
for host in test.aishie.app localhost; do
  out=$(caddy_in "$root/caddy" "$host" validate 2>&1) || fail "caddy validate, HOST=$host: $out"
done
render none
for f in global site; do
  cmp -s "$work/none/caddy/front-proxy/$f.caddy" "$root/caddy/front-proxy/$f.caddy" ||
    fail "caddy/front-proxy/$f.caddy mismatch"
done

case="caddy routes"
adapted=$(caddy_in "$root/caddy" test.aishie.app adapt 2>/dev/null) || adapted=
got=$(routes "$adapted")
[ "$got" = "$want" ] || fail "the routes are
$got
not
$want"
[ "$(jq '[.. | objects | select(.handler? == "reverse_proxy") | .upstreams[].dial | select(test(":9090$"))] | length' <<< "${adapted:-null}")" = 0 ] ||
  fail "something is routed to 9090"
[ "$(jq -c '[.. | objects | select(.handler? == "reverse_proxy") | .headers.request.set["X-Forwarded-For"]]' <<< "${adapted:-null}")" = \
  '[["{http.vars.client_ip}"],["{http.vars.client_ip}"],["{http.vars.client_ip}"]]' ] ||
  fail "X-Forwarded-For mismatch"
[ "$(jq -c '[.. | objects | select(.handler? == "reverse_proxy") | .flush_interval // empty]' <<< "${adapted:-null}")" = '[-1,-1]' ] ||
  fail "flush_interval mismatch for @core /runtime/api/*"

pinned=$(grep -v '^#' "$root/caddy/cloudflare-ips" | jq -R . | jq -sc .)
for only in no yes; do
  case="caddy behind cloudflare, FRONT_PROXY_ONLY=$only"
  render "cloudflare-$only" FRONT_PROXY=cloudflare "FRONT_PROXY_ONLY=$only"
  dir=$work/cloudflare-$only/caddy
  out=$(caddy_in "$dir" test.aishie.app validate 2>&1) || fail "caddy validate: $out"
  adapted=$(caddy_in "$dir" test.aishie.app adapt 2>/dev/null) || adapted=
  for s in $(jq -r '.apps.http.servers | keys[]' <<< "${adapted:-null}" 2>/dev/null); do
    [ "$(jq -c ".apps.http.servers.$s.trusted_proxies" <<< "$adapted")" = "{\"ranges\":$pinned,\"source\":\"static\"}" ] ||
      fail "server $s trusts unexpected proxies"
  done
  got=$(routes "$adapted")
  if [ "$only" = yes ]; then
    [ "$got" = "not remote_ip => respond 403
$want" ] || fail "routes mismatch for FRONT_PROXY_ONLY=yes"
  else
    [ "$got" = "$want" ] || fail "routes mismatch for FRONT_PROXY_ONLY=no"
  fi
done

[ "$failed" = 0 ] && echo "config: ok"
exit "$failed"
