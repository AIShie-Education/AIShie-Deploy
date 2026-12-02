# shellcheck shell=bash
# Stand-ins for the programs aishie-update, aishie, aishie-storage and
# aishie-front-proxy call, for the tests: docker (and docker compose, and
# rclone's container), curl (and an S3 service, and Cloudflare), dig and
# resolvectl, flock, sleep and logger. Each records its command line in
# $CALLS, and keeps what it plays in $FAKE.

# make_fakes DIR: the stand-ins, in DIR, to put first on PATH.
make_fakes() {
  mkdir -p "$1" "$1/.gnu"

  # macOS compatibility shims so Ubuntu-targeted tests also run cleanly locally.
  # Placed in .gnu and exported on PATH so outer test harnesses get them too,
  # without exposing fake docker/curl before the script under test asks for them.
  if ! /usr/bin/sed --version >/dev/null 2>&1; then
    cat > "$1/.gnu/sed" <<'EOF'
#!/usr/bin/env bash
args=()
fixed=0
while [ $# -gt 0 ]; do
  if [ "$1" = "-i" ] && [ "$fixed" = 0 ]; then
    args+=("-i" "")
    fixed=1
    shift
    continue
  fi
  args+=("$1")
  shift
done
exec /usr/bin/sed "${args[@]}"
EOF
  fi
  for pair in "stat:/opt/homebrew/opt/coreutils/libexec/gnubin/stat:gstat" \
    "head:/opt/homebrew/opt/coreutils/libexec/gnubin/head:ghead" \
    "wc:/opt/homebrew/opt/coreutils/libexec/gnubin/wc:gwc" \
    "chmod:/opt/homebrew/opt/coreutils/libexec/gnubin/chmod:gchmod" \
    "base64:/opt/homebrew/opt/coreutils/libexec/gnubin/base64:gbase64" \
    "sha256sum:/opt/homebrew/opt/coreutils/libexec/gnubin/sha256sum:gsha256sum" \
    "tr:/opt/homebrew/opt/coreutils/libexec/gnubin/tr:gtr" \
    "find:/opt/homebrew/opt/findutils/libexec/gnubin/find:gfind"; do
    tool=${pair%%:*} rest=${pair#*:}
    brew_bin=${rest%%:*} alt=${rest#*:}
    if [ -x "$brew_bin" ]; then
      printf '#!/bin/sh\nexec %s "$@"\n' "$brew_bin" > "$1/.gnu/$tool"
    elif command -v "$alt" >/dev/null 2>&1; then
      printf '#!/bin/sh\nexec %s "$@"\n' "$(command -v "$alt")" > "$1/.gnu/$tool"
    fi
  done

  cat > "$1/docker" <<'EOF'
#!/usr/bin/env bash
set -u
reg=$FAKE/registry
prefix=
for v in TENANT_REF; do [ -z "${!v:-}" ] || prefix+="$v=${!v} "; done
echo "${prefix}docker $*" >> "$CALLS"
mkdir -p "$FAKE/running" "$FAKE/oneoff"
touch "$FAKE/local" "$reg/tags"

hex_of() {
  case $1 in
    *@sha256:*) [ -d "$reg/img/${1##*@sha256:}" ] && echo "${1##*@sha256:}" ;;
    *) awk -v r="$1" '$1 == r { h = $2 } END { if (h == "") exit 1; print h }' "$reg/tags" ;;
  esac
}
local_hex() { awk -v r="$1" '$1 == r { h = $2 } END { if (h == "") exit 1; print h }' "$FAKE/local"; }
repo_of() { r=${1%%@*}; case ${r##*/} in *:*) r=${r%:*} ;; esac; echo "$r"; }
service_image() {
  v=${1^^}_REF
  if [ -n "${!v:-}" ]; then echo "${!v}"; else sed -n "s/^$v=//p" "$AISHIE_STATE/images.env" 2>/dev/null | tail -n 1; fi
}

compose() {
  while [ $# -gt 0 ]; do
    case $1 in --project-directory | -f) shift 2 ;; *) break ;; esac
  done
  case "$*" in
    "version --short") cat "$FAKE/compose-version" 2>/dev/null || echo "${COMPOSE_VERSION:-2.27.0}" ;;
    "pull -q "*) exit "${COMPOSE_PULL_FAIL:-0}" ;;
    "up -d --no-recreate --wait"*) exit "${POSTGRES_FAIL:-0}" ;;
    "up -d --no-deps "*) s=${*: -1}; service_image "$s" > "$FAKE/running/$s"; rm -f "$FAKE/stopped-$s" ;;
    "stop "*)
      s=${*: -1}
      touch "$FAKE/stopped-$s"
      if [ -x "$FAKE/on-stop" ]; then "$FAKE/on-stop"; fi ;;
    "rm -s -f "*) rm -f "$FAKE/running/${*: -1}" ;;
    "run -d --no-deps "*)
      shift 3
      if [ "${1:-}" = "--entrypoint" ]; then shift 2; fi
      svc=$1
      shift
      id=oneoff-$svc-$(date +%s%N)
      mkdir -p "$FAKE/oneoff/$id"
      code=0
      img=$(service_image "$svc")
      case "$*" in
        "runtime check") code=${CHECK_FAIL:-0} ;;
      esac
      echo "$code" > "$FAKE/oneoff/$id/code"
      echo "$svc $* with $img: exit $code" > "$FAKE/oneoff/$id/out"
      echo "$id" ;;
    "exec -T "*)
      shift 2
      if [ "${1:-}" = "-u" ]; then shift 2; fi
      svc=$1
      shift
      if [ "$svc" = caddy ] && [ "${1:-} ${2:-}" = "caddy reload" ]; then
        if [ -n "${CADDY_RELOAD_FAIL:-}" ]; then
          echo "Error: loading new config: loading http app module: provision http: server srv0: setting up route handlers: as the test asks" >&2
          exit 1
        fi
        exit 0
      fi
      if [ "$svc" = tenant ]; then
        case "$*" in
          "pg_dump -U postgres -Fc "*)
            echo "PGDMP a dump of ${*: -1}"
            exit "${BACKUP_FAIL:-0}" ;;
          "s6-svc "*)
            exit 0 ;;
          "curl -fsS --noproxy '*' http://127.0.0.1:9090/status" | "curl -fsS --noproxy * http://127.0.0.1:9090/status")
            echo '{"worker":"w","agents":[]}'
            exit 0 ;;
          "/usr/local/bin/aishie-ctl "*)
            shift
            sub=$1
            shift
            if [ "$sub ${1:-} ${2:-}" = "core service issue" ]; then
              if [ -n "${ISSUE_FAIL:-}" ]; then
                echo "aishie-core: service issue: no site service \"$3\": agent_runtime or document_text" >&2
                exit 1
              fi
              prefix=$(tr -dc 'a-z2-7' < /dev/urandom | head -c 12)
              tok=${SERVICE_TOKEN:-aissvc_${prefix}_$(head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '=\n')}
              revoked=0
              if [[ " $* " == *" --replace "* ]] && [ -f "$FAKE/issued" ]; then revoked=$(wc -l < "$FAKE/issued"); fi
              echo "$tok" >> "$FAKE/issued"
              echo "credential 0192f3c1-0000-7000-8000-00000000000$revoked ($prefix) for the site service $3, $revoked other(s) revoked, shown once:" >&2
              echo "$tok"
              exit 0
            fi
            if [ "$sub ${1:-}" = "core help" ]; then
              if [ -n "${HELP_FAIL:-}" ]; then
                echo "Error response from daemon: No such image: $(service_image tenant)" >&2
                exit 1
              fi
              echo "aishie-core — AIshie Core, $(service_image tenant)"
              echo "  S3_REGION         default us-east-1; the region requests are signed for"
              [ -n "${OLD_CORE_HELP:-}" ] || echo "  S3_BUCKET_LOOKUP  auto (default), path or dns; how a request names the bucket"
              exit 0
            fi
            if [ "$sub ${1:-}" = "core bootstrap" ]; then
              cat > "$FAKE/stdin"
            fi
            echo "$sub $* with $(service_image tenant)"
            if [ "$sub ${1:-}" = "core bootstrap" ] && [ -n "${BOOTSTRAP_TOKEN:-}" ]; then
              printf 'root actor   0192f3c1-0000-7000-8000-000000000001\nsystem actor 0192f3c1-0000-7000-8000-000000000002\n\nAPI token for root, shown once:\n' >&2
              echo "$BOOTSTRAP_TOKEN"
            fi
            exit "${RUN_FAIL:-0}" ;;
        esac
      fi ;;
    "logs"*) echo "a log line" ;;
    "ps -q "*) [ -e "$FAKE/running/${*: -1}" ] && echo "container-of-${*: -1}" ;;
    "ps"*) ls "$FAKE/running" ;;
  esac
  exit 0
}

case $1 in
  compose) shift; compose "$@" ;;
  pull)
    ref=${*: -1}
    case $ref in
      rclone/rclone:*@sha256:*)
        if [ -n "${RCLONE_PULL_FAIL:-}" ]; then echo "Error response from daemon: toomanyrequests: rate limit" >&2; exit 1; fi
        echo "$ref"
        exit 0 ;;
    esac
    if [ "${PULL_FAIL:-0}" != 0 ]; then echo "Error response from daemon: denied: denied" >&2; exit 1; fi
    h=$(hex_of "$ref") || { echo "Error response from daemon: manifest unknown" >&2; exit 1; }
    printf '%s %s\n%s@sha256:%s %s\n' "$ref" "$h" "$(repo_of "$ref")" "$h" "$h" >> "$FAKE/local"
    echo "$ref" ;;
  image)
    case $2 in
      inspect)
        ref=${*: -1} fmt=$4
        h=$(local_hex "$ref") || { echo "Error: No such image: $ref" >&2; exit 1; }
        case $fmt in
          *RepoDigests*) echo "$(repo_of "$ref")@sha256:$h" ;;
          *Labels*)
            name=$(printf '%s\n' "$fmt" | sed 's/.*"\(.*\)".*/\1/')
            v=$(sed -n "s|^$name=||p" "$reg/img/$h/labels")
            echo "${v:-<no value>}" ;;
        esac ;;
      prune) : ;;
    esac ;;
  version) echo 29.0.0 ;;
  volume) [ "$2" = inspect ] && [ -e "$FAKE/volumes/$3" ] || exit 1 ;;
  run)
    case "$*" in *" rclone/rclone:"*) exec "$(dirname "$0")/rclone-fake" "$@" ;; esac
    case "$*" in *" caddy validate "*) exit "${CADDY_FAIL:-0}" ;; esac
    case "$*" in
      *" /usr/local/bin/aishie-ctl "*" core migrate version")
        # Extract image reference right before "core migrate version"
        args=("$@")
        img=""
        for ((i = 0; i < ${#args[@]} - 3; i++)); do
          if [ "${args[i+1]} ${args[i+2]} ${args[i+3]}" = "core migrate version" ]; then
            img=${args[i]}
            break
          fi
        done
        h=$(local_hex "$img") || exit 125
        knows=$(cat "$reg/img/$h/migrations" 2>/dev/null || true)
        at=$(cat "$FAKE/schema" 2>/dev/null || echo 0)
        code=${VERSION_FAIL:-0}
        if [ -n "$knows" ]; then
          ahead=''
          [ "$at" -le "$knows" ] || ahead=" AHEAD — migrated by a newer release, or by a migration since taken out; left as it is"
          [ ! -e "$FAKE/dirty" ] || ahead=" DIRTY — fix the database by hand, then \`migrate force N\`, N being the last migration fully applied (0 if none)"
          echo "schema version $at (embedded latest $knows)$ahead"
        fi
        exit "$code" ;;
      *)
        ref=${*: -2:1}
        h=$(local_hex "$ref") || exit 125
        cat "$reg/img/$h/version" ;;
    esac ;;
  wait) cat "$FAKE/oneoff/$2/code" ;;
  logs) cat "$FAKE/oneoff/$2/out" ;;
  ps)
    if [ -d "$FAKE/legacy" ]; then
      case " $* " in
        *" -a "*) ls -1 "$FAKE/legacy" 2>/dev/null || true ;;
        *)
          for _f in "$FAKE/legacy"/*; do
            [ -e "$_f" ] && [ "$(cat "$_f")" = running ] && basename "$_f"
          done ;;
      esac
    fi ;;
  stop)
    name=${*: -1}
    if [ -e "$FAKE/legacy/$name" ]; then echo stopped > "$FAKE/legacy/$name"; fi ;;
  exec)
    shift
    if [ "${1:-}" = "-u" ]; then shift 2; fi
    cname=$1; shift
    case "$cname:$*" in
      aishie-postgres-1:"pg_dump -U postgres -Fc "*)
        echo "PGDMP legacy dump of ${*: -1}"
        exit "${LEGACY_BACKUP_FAIL:-0}" ;;
    esac ;;
  rm) rm -rf "$FAKE/oneoff/${*: -1}" "$FAKE/legacy/${*: -1}" ;;
esac
exit 0
EOF
  cat > "$1/curl" <<'EOF'
#!/usr/bin/env bash
set -u
echo "curl $*" >> "$CALLS"
if [[ " $* " == *" --aws-sigv4 "* ]]; then
  cat > "$FAKE/s3-keys"
  args=("$@")
  method=GET out=/dev/null fmt='' body=''
  for ((i = 0; i < ${#args[@]}; i++)); do
    case ${args[i]} in
      -X) method=${args[i + 1]} ;;
      -I) method=HEAD ;;
      -o) out=${args[i + 1]} ;;
      -w) fmt=${args[i + 1]} ;;
      --data-binary) body=${args[i + 1]#@} ;;
    esac
  done
  url=${args[${#args[@]} - 1]}
  echo "$method $url" >> "$FAKE/s3-requests"
  if [ -n "${S3_DOWN:-}" ]; then
    [[ $fmt != *http_code* ]] || printf 000
    echo "curl: (6) Could not resolve host: ${url#https://}" >&2
    exit 6
  fi
  error() {
    printf '<?xml version="1.0" encoding="UTF-8"?>\n<Error><Code>%s</Code><Message>%s</Message>%s<AWSAccessKeyId>%s</AWSAccessKeyId></Error>\n' \
      "$1" "$2" "${3:-}" "$(sed -n 's/^user = "\([^:]*\):.*/\1/p' "$FAKE/s3-keys")"
  }
  : > "$out"
  case "$method $url" in
    "GET "*"?cors=")
      code=${S3_CORS_GET:-}
      if [ -z "$code" ] && [ -f "$FAKE/s3-cors" ]; then
        code=200
        cat "$FAKE/s3-cors" > "$out"
      elif [ -z "$code" ]; then
        code=404
        error NoSuchCORSConfiguration "The CORS configuration does not exist" > "$out"
      elif [ "$code" = other ]; then
        code=200
        echo '<CORSConfiguration><CORSRule><AllowedOrigin>https://elsewhere.example</AllowedOrigin><AllowedMethod>GET</AllowedMethod></CORSRule></CORSConfiguration>' > "$out"
      else
        error AccessDenied "Access Denied" > "$out"
      fi ;;
    "PUT "*"?cors=")
      code=${S3_CORS_PUT:-200}
      if [ "$code" = 200 ]; then cp "$body" "$FAKE/s3-cors"; else error AccessDenied "Access Denied" > "$out"; fi ;;
    "GET "*"?list-type=2&max-keys=1&prefix=courses%2F")
      code=${S3_LIST:-200}
      case $code in
        200) echo '<ListBucketResult><KeyCount>0</KeyCount></ListBucketResult>' > "$out" ;;
        301) error PermanentRedirect "The bucket you are attempting to access must be addressed using the specified endpoint." > "$out" ;;
        400) error AuthorizationHeaderMalformed "The authorization header is malformed; the region '\''us-east-1'\'' is wrong; expecting '\''eu-west-1'\''" '<Region>eu-west-1</Region>' > "$out" ;;
        403) error SignatureDoesNotMatch "The request signature we calculated does not match the signature you provided. Check your key and signing method." > "$out" ;;
        404) error NoSuchBucket "The specified bucket does not exist" > "$out" ;;
      esac ;;
    "HEAD "*) code=${S3_HEAD:-404} ;;
    *) code=400 ;;
  esac
  [[ $fmt != *http_code* ]] || printf '%s' "$code"
  exit 0
fi
url=${*: -1}
args=("$@")
arg() { local i; for ((i = 0; i < ${#args[@]} - 1; i++)); do [ "${args[i]}" != "$1" ] || { echo "${args[i + 1]}"; return; }; done; echo /dev/null; }
case $url in
  https://www.cloudflare.com/*)
    if [ -n "${CF_DOWN:-}" ]; then echo "curl: (6) Could not resolve host: www.cloudflare.com" >&2; exit 6; fi
    if [ -n "${CF_STATUS:-}" ]; then echo "curl: (22) The requested URL returned error: $CF_STATUS" >&2; exit 22; fi
    f=$FAKE/cloudflare/${url##*/}
    [ -f "$f" ] || { echo "curl: (22) The requested URL returned error: 404" >&2; exit 22; }
    cat "$f" > "$(arg -o)"
    exit 0 ;;
  "https://cloudflare-dns.com/dns-query?"*)
    if [ -n "${DOH_DOWN:-}" ]; then echo "curl: (28) Failed to connect to cloudflare-dns.com port 443 after 15002 ms: Timeout was reached" >&2; exit 28; fi
    name=${url#*\?name=}
    name=${name%%&*}
    answers='' status=3
    while read -r a; do
      answers+="${answers:+,}{\"name\":\"$name\",\"type\":1,\"TTL\":300,\"data\":\"$a\"}"
      status=0
    done < <("$(dirname "$0")/fake-lookup" public "$name")
    printf '{"Status":%s,"TC":false,"RD":true,"RA":true,"AD":false,"CD":false,"Question":[{"name":"%s","type":1}]%s}\n' \
      "$status" "$name" "${answers:+,\"Answer\":[$answers]}"
    exit 0 ;;
  http://*/.well-known/acme-challenge/*)
    host=${url#http://}
    host=${host%%/*}
    to=$(arg --resolve)
    case $to in
      "$host:80:"*) addr=${to#"$host:80:"} ;;
      *) addr=$("$(dirname "$0")/fake-lookup" own "$host" | head -n 1) ;;
    esac
    [ -n "$addr" ] || { echo "curl: (6) Could not resolve host: $host" >&2; exit 6; }
    case $addr in
      104.21.* | 172.67.*) ;;
      *)
        printf 'HTTP/1.1 308 Permanent Redirect\r\nLocation: https://%s%s\r\nServer: Caddy\r\n\r\n' "$host" "${url#http://"$host"}" > "$(arg -D)"
        exit 0 ;;
    esac
    case ${CF_EDGE:-308} in
      down) echo "curl: (7) Failed to connect to $host port 80 after 3 ms: Couldn'\''t connect to server" >&2; exit 7 ;;
      no-ray) printf 'HTTP/1.1 200 OK\r\nServer: nginx\r\n\r\n' > "$(arg -D)" ;;
      308) printf 'HTTP/1.1 308 Permanent Redirect\r\nLocation: https://%s%s\r\nServer: cloudflare\r\nCF-RAY: 8c0ffee0a1b2c3d4-SIN\r\n\r\n' "$host" "${url#http://"$host"}" > "$(arg -D)" ;;
      *) printf 'HTTP/1.1 %s Something\r\nServer: cloudflare\r\ncf-ray: 8c0ffee0a1b2c3d4-HKG\r\n\r\n' "$CF_EDGE" > "$(arg -D)" ;;
    esac
    exit 0 ;;
esac

img=$(cat "$FAKE/running/tenant" 2>/dev/null) || exit 7
h=${img##*@sha256:}
dir=$FAKE/registry/img/$h
[ ! -e "$dir/unhealthy" ] || exit 22
label() { sed -n "s|^$1=||p" "$dir/labels"; }
ver=$(label org.opencontainers.image.version)
rev=$(label org.opencontainers.image.revision)
commit=${rev:0:7}

case $url in
  *:8080/healthz)
    [ ! -e "$dir/core_unhealthy" ] || exit 22
    printf '{"status":"ok","version":"%s","commit":"%s","schema_version":4}\n' "$ver" "$commit" ;;
  *:8080/runtime/api/v1/info)
    [ ! -e "$dir/runtime_unhealthy" ] || exit 22
    printf '{"api":"aishie-runtime","api_version":"1","version":"%s","commit":"%s"}\n' "$ver" "$commit" ;;
  *:8080/version.json)
    [ ! -e "$dir/web_unhealthy" ] || exit 22
    printf '{"version":"%s","commit":"%s"}\n' "$ver" "$commit" ;;
  *) exit 7 ;;
esac
EOF
  cat > "$1/flock" <<'EOF'
#!/bin/sh
echo "flock $*" >> "$CALLS"
exit "${FLOCK_FAIL:-0}"
EOF
  cat > "$1/fake-lookup" <<'EOF'
#!/usr/bin/env bash
set -u
if [ "$1" = own ]; then
  a=$(awk -v n="$2" '$1 !~ /^#/ { for (i = 2; i <= NF; i++) if ($i == n) print $1 }' "$FAKE/hosts" 2>/dev/null)
  if [ -n "$a" ]; then echo "$a"; exit 0; fi
fi
cat "$FAKE/dns/$2" 2>/dev/null || true
EOF
  cat > "$1/dig" <<'EOF'
#!/usr/bin/env bash
set -u
echo "dig $*" >> "$CALLS"
if [ -n "${NO_DIG:-}" ]; then echo "dig: not found" >&2; exit 127; fi
server='' name=''
for a in "$@"; do
  case $a in
    @*) server=${a#@} ;;
    +* | A) ;;
    *) name=$a ;;
  esac
done
if [ -z "$server" ]; then exec "$(dirname "$0")/fake-lookup" own "$name"; fi
if [[ " ${DNS_BLOCKED:-} " == *" $server "* ]]; then
  printf ';; communications error to %s#53: timed out\n;; communications error to %s#53: timed out\n;; no servers could be reached\n' "$server" "$server"
  exit 9
fi
exec "$(dirname "$0")/fake-lookup" public "$name"
EOF
  cat > "$1/resolvectl" <<'EOF'
#!/usr/bin/env bash
set -u
echo "resolvectl $*" >> "$CALLS"
name=${*: -1}
if [ -n "${NO_RESOLVED:-}" ]; then
  echo "$name: resolve call failed: Unit dbus-org.freedesktop.resolve1.service not found." >&2
  exit 1
fi
how=own
[[ " $* " != *" --synthesize=no "* ]] || how=public
addrs=$("$(dirname "$0")/fake-lookup" "$how" "$name")
if [ -z "$addrs" ]; then echo "$name: resolve call failed: '$name' not found" >&2; exit 1; fi
lead="$name:"
while read -r a; do
  printf '%s %-30s -- link: eth0\n' "$lead" "$a"
  lead=$(printf '%*s' "$((${#name} + 1))" '')
done <<< "$addrs"
EOF
  cat > "$1/rclone-fake" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
declare -A mount ro
while [ $# -gt 0 ]; do
  case $1 in
    -v)
      IFS=: read -r h c m <<< "$2"
      mount[$c]=$h
      ro[$c]=${m:-}
      shift 2 ;;
    -e) shift 2 ;;
    rclone/rclone:*) shift; break ;;
    *) shift ;;
  esac
done
echo "rclone $*" >> "$CALLS"
if [ -n "${RCLONE_FAIL:-}" ]; then echo "ERROR : failing, as the test asks" >&2; exit 1; fi
[ -f "${mount[/work]}/rclone.conf" ] || { echo "no rclone.conf in /work" >&2; exit 1; }
cp "${mount[/work]}/rclone.conf" "$FAKE/rclone.conf"
here() {
  case $1 in
    dst:*) p=${1#dst:}; p=${p#*/}; [ "$p" = "${1#dst:}" ] && p=''; echo "$FAKE/bucket${p:+/$p}" ;;
    /work*) echo "${mount[/work]}${1#/work}" ;;
    /data/blobs*) [ -n "${mount[/data/blobs]:-}" ] || { echo "/data/blobs is not mounted" >&2; exit 1; }; echo "${mount[/data/blobs]}${1#/data/blobs}" ;;
    *) echo "a path rclone would not find: $1" >&2; exit 1 ;;
  esac
}
cmd=$1
shift
from='' type='' size_only='' format=p pos=()
while [ $# -gt 0 ]; do
  case $1 in
    --files-from) from=$(here "$2"); shift 2 ;;
    --header-upload) type=${2#Content-Type: }; shift 2 ;;
    --format) format=$2; shift 2 ;;
    --transfers | --checkers | --stats | --stats-log-level) shift 2 ;;
    --size-only) size_only=1; shift ;;
    -*) shift ;;
    *) pos+=("$1"); shift ;;
  esac
done
case $cmd in
  lsf)
    d=$(here "${pos[0]}")
    [ -d "$d" ] || { echo "directory not found" >&2; exit 3; }
    f=$(sed 's/p/%P;/g; s/s/%s;/g; s/;$//' <<< "$format")
    (cd "$d" && find . -type f -printf "$f\n" | sort) ;;
  copy)
    src=$(here "${pos[0]}") dst=$(here "${pos[1]}")
    [ "${pos[1]}" != /data/blobs ] || [ -z "${ro[/data/blobs]:-}" ] || { echo "/data/blobs is read-only" >&2; exit 1; }
    if [ -n "${RCLONE_ATTACH:-}" ] && [ -f "$FAKE/bucket/$RCLONE_ATTACH" ]; then
      for d in bucket bucket-types; do
        mkdir -p "$(dirname "$FAKE/$d/attached/$RCLONE_ATTACH")"
        mv "$FAKE/$d/$RCLONE_ATTACH" "$FAKE/$d/attached/$RCLONE_ATTACH"
      done
    fi
    while read -r k; do
      [ -f "$src/$k" ] || continue
      mkdir -p "$(dirname "$dst/$k")"
      cp "$src/$k" "$dst/$k"
      if [[ ${pos[1]} == dst:* ]]; then
        mkdir -p "$(dirname "$FAKE/bucket-types/$k")"
        printf '%s\n' "${type:-application/octet-stream}" > "$FAKE/bucket-types/$k"
      fi
      if [ "$k" = "${RCLONE_CORRUPT:-}" ]; then printf X | dd of="$dst/$k" bs=1 count=1 conv=notrunc status=none; fi
    done < "$from" ;;
  lsjson)
    echo "["
    sep=''
    while read -r k; do
      [ -f "$FAKE/bucket/$k" ] || continue
      t=$(cat "$FAKE/bucket-types/$k" 2>/dev/null || echo application/octet-stream)
      printf '%s{"Path":"%s","Name":"%s","Size":%s,"MimeType":"%s","ModTime":"","IsDir":false}' \
        "$sep" "$k" "${k##*/}" "$(stat -c %s "$FAKE/bucket/$k")" "$(printf '%s' "$t" | sed 's/[\\"]/\\&/g')"
      sep=$',\n'
    done < "$from"
    printf '\n]\n' ;;
  check)
    src=$(here "${pos[0]}") dst=$(here "${pos[1]}")
    n=0
    while read -r k; do
      if [ ! -f "$src/$k" ]; then continue
      elif [ ! -f "$dst/$k" ]; then n=$((n + 1)); echo "ERROR : $k: file not in the destination" >&2
      elif [ -n "$size_only" ]; then [ "$(stat -c %s "$src/$k")" = "$(stat -c %s "$dst/$k")" ] || n=$((n + 1))
      elif ! cmp -s "$src/$k" "$dst/$k"; then n=$((n + 1)); echo "ERROR : $k: md5 differ" >&2
      fi
    done < "$from"
    echo "NOTICE: $n differences found" >&2
    [ "$n" = 0 ] ;;
  *) echo "rclone $cmd: not played here" >&2; exit 1 ;;
esac
EOF
  printf '#!/bin/sh\nexit 0\n' > "$1/sleep"
  cat > "$1/logger" <<'EOF'
#!/bin/sh
echo "logger $*" >> "$FAKE/journal"
EOF
  chmod +x "$1"/*
  for f in "$1/.gnu"/*; do
    [ -e "$f" ] && chmod +x "$f"
  done
  case ":${PATH}:" in
    *":$1/.gnu:"*) ;;
    *) export PATH="$1/.gnu:$PATH" ;;
  esac
}

# image SERVICE HEX VERSION COMMIT [SOURCE]: a tenant image in the registry.
image() {
  local dir=$FAKE/registry/img/$2 src
  mkdir -p "$dir"
  case $1 in
    tenant)
      src=https://github.com/AIShie-Education/AIShie-Deploy
      printf '{"core":{"version":"%s","commit":"%s"},"runtime":{"version":"%s","commit":"%s"},"web":{"version":"%s","commit":"%s"}}\n' \
        "$3" "$4" "$3" "$4" "$3" "$4" > "$dir/version"
      ;;
    *)
      src=https://github.com/AIShie-Education/AIShie-Deploy
      : > "$dir/version"
      ;;
  esac
  printf 'org.opencontainers.image.source=%s\norg.opencontainers.image.revision=%s\norg.opencontainers.image.version=%s\n' \
    "${5:-$src}" "$4$(printf '0%.0s' $(seq 33))" "$3" > "$dir/labels"
}
tag() { mkdir -p "$FAKE/registry"; echo "$1 $2" >> "$FAKE/registry/tags"; }
unhealthy() { touch "$FAKE/registry/img/$1/unhealthy"; }
migrations() { echo "$2" > "$FAKE/registry/img/$1/migrations"; }
healthy_again() { rm -f "$FAKE/registry/img/$1/unhealthy"; }
logger_lines() { if [ -f "$FAKE/journal" ]; then wc -l < "$FAKE/journal" | tr -d ' '; else echo 0; fi; }
