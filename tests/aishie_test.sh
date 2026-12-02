#!/usr/bin/env bash
# aishie against the stand-ins of tests/fakes.sh:
#
#   make test
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
work=$(mktemp -d)
trap '[ -n "${KEEP:-}" ] || rm -rf "$work"' EXIT
. "$here/fakes.sh"
make_fakes "$work/bin"
cat > "$work/bin/chown" <<'EOF'
#!/bin/sh
echo "chown $*" >> "$CALLS"
EOF
chmod +x "$work/bin/chown"

TENANT=ghcr.io/aishie-education/aishie-tenant@sha256:$(printf 'a%.0s' $(seq 64))
PASSWORD=pw-$(printf 'y%.0s' $(seq 16))

failed=0
fail() { echo "FAIL aishie $case: $*" >&2; failed=1; }

setup() {
  case=$1
  export FAKE=$work/$case CALLS=$work/$case/calls
  mkdir -p "$FAKE/etc" "$FAKE/state" "$FAKE/backups" "$FAKE/running" "$FAKE/registry"
  : > "$CALLS"
  echo "HOST=test.aishie.app" > "$FAKE/etc/aishie.env"
  export AISHIE_ETC=$FAKE/etc AISHIE_STATE=$FAKE/state AISHIE_APP=$root \
    AISHIE_BACKUPS=$FAKE/backups AISHIE_LOCK_FILE=$FAKE/lock
  unset BACKUP_FAIL FLOCK_FAIL ISSUE_FAIL SERVICE_TOKEN RUN_FAIL BOOTSTRAP_TOKEN
  if [ "${2:-}" = deployed ]; then
    printf 'TENANT_REF=%s\n' "$TENANT" > "$FAKE/state/images.env"
    echo "$TENANT" > "$FAKE/running/tenant"
  fi
}
aishie() { PATH="$work/bin:$PATH" "$root/bin/aishie" "$@" < "${STDIN:-/dev/null}" > "$FAKE/out" 2>&1; }
called() { grep -q -- "$1" "$CALLS"; }
said() { grep -q -- "$1" "$FAKE/out"; }

# The first administrator: the password on standard input, and nowhere else.
setup bootstrap deployed
printf '%s\n' "$PASSWORD" > "$FAKE/password"
STDIN=$FAKE/password aishie core bootstrap --name "Your Name" --email you@example.edu --password-stdin ||
  fail "exit $?: $(cat "$FAKE/out")"
grep -q "^docker compose --project-directory $root -f $root/compose.yaml exec -T tenant /usr/local/bin/aishie-ctl core bootstrap --name Your Name --email you@example.edu --password-stdin$" "$CALLS" ||
  fail "ran: $(cat "$CALLS")"
[ "$(cat "$FAKE/stdin")" = "$PASSWORD" ] || fail "the password did not reach standard input"
! grep -q "$PASSWORD" "$CALLS" "$FAKE/out" || fail "the password is on a command line or in the output"
said "core bootstrap .* with $TENANT" || fail "not with the image that runs: $(cat "$FAKE/out")"

# aishie admin: the same, asked for, and then Core restarted inside tenant.
setup admin deployed
printf 'Your Name\nyou@example.edu\n%s\n%s\n' "$PASSWORD" "$PASSWORD" > "$FAKE/answers"
STDIN=$FAKE/answers aishie admin || fail "exit $?: $(cat "$FAKE/out")"
grep -q "^docker compose --project-directory $root -f $root/compose.yaml exec -T tenant /usr/local/bin/aishie-ctl core bootstrap --name Your Name --email you@example.edu --password-stdin$" "$CALLS" ||
  fail "ran: $(cat "$CALLS")"
[ "$(cat "$FAKE/stdin")" = "$PASSWORD" ] || fail "the password did not reach bootstrap's standard input"
! grep -q "$PASSWORD" "$CALLS" "$FAKE/out" || fail "the password is on a command line or in the output"
called "exec -T tenant s6-svc -r /run/service/core" || fail "Core was not restarted: $(cat "$CALLS")"
said "Sign in at https://test.aishie.app with you@example.edu" || fail "said: $(cat "$FAKE/out")"
! said "API token" || fail "spoke of an API token: $(cat "$FAKE/out")"

# Old Core printing a bootstrap API token is hidden from output.
setup admin-old-core deployed
printf 'Your Name\nyou@example.edu\n%s\n%s\n' "$PASSWORD" "$PASSWORD" > "$FAKE/answers"
TOKEN=ais_abcdefghijkl_$(printf 'z%.0s' $(seq 40))
STDIN=$FAKE/answers BOOTSTRAP_TOKEN=$TOKEN aishie admin || fail "exit $?: $(cat "$FAKE/out")"
! said "$TOKEN" || fail "the token bootstrap printed was shown"
! said "API token" || fail "the token's heading was shown: $(cat "$FAKE/out")"
said "system actor 0192f3c1" || fail "what bootstrap said was not shown: $(cat "$FAKE/out")"
said "Sign in at https://test.aishie.app with you@example.edu" || fail "said: $(cat "$FAKE/out")"

admin_refused() {
  setup "$1" deployed
  printf '%b' "$2" > "$FAKE/answers"
  if STDIN=$FAKE/answers aishie admin; then fail "made an administrator"; fi
  said "$3" || fail "said: $(cat "$FAKE/out")"
  ! called bootstrap || fail "bootstrapped: $(cat "$CALLS")"
  ! called s6-svc || fail "restarted: $(cat "$CALLS")"
}
admin_refused admin-mismatch "Your Name\nyou@example.edu\n$PASSWORD\nsomething-else-here\n" "the two passwords differ"
admin_refused admin-short "Your Name\nyou@example.edu\nshort\nshort\n" "shorter than 10 characters"
admin_refused admin-email "Your Name\nnot-an-email\n$PASSWORD\n$PASSWORD\n" "is not an email address"
admin_refused admin-name "\nyou@example.edu\n$PASSWORD\n$PASSWORD\n" "a name is needed"
admin_refused admin-eof "Your Name\n" "no answer"

setup admin-bootstrap-fails deployed
printf 'Your Name\nyou@example.edu\n%s\n%s\n' "$PASSWORD" "$PASSWORD" > "$FAKE/answers"
if STDIN=$FAKE/answers RUN_FAIL=1 aishie admin; then fail "succeeded though bootstrap failed"; fi
said "bootstrap failed" || fail "said: $(cat "$FAKE/out")"
! called s6-svc || fail "restarted: $(cat "$CALLS")"

setup admin-undeployed
printf 'Your Name\nyou@example.edu\n%s\n%s\n' "$PASSWORD" "$PASSWORD" > "$FAKE/answers"
if STDIN=$FAKE/answers aishie admin; then fail "went ahead with no tenant"; fi
said "tenant is not deployed yet" || fail "said: $(cat "$FAKE/out")"

# The runtime's commands inside tenant.
setup runtime deployed
aishie runtime check --live || fail "exit $?: $(cat "$FAKE/out")"
called "exec -T tenant /usr/local/bin/aishie-ctl runtime check --live" || fail "ran: $(cat "$CALLS")"
aishie runtime migrate version || fail "exit $?"
called "exec -T tenant /usr/local/bin/aishie-ctl runtime migrate version" || fail "ran: $(cat "$CALLS")"

# Nothing deployed yet: said, and nothing run.
setup not-deployed
if aishie core token issue --actor x --label y; then fail "ran with no image deployed"; fi
said "tenant is not deployed yet" || fail "said: $(cat "$FAKE/out")"
[ ! -s "$CALLS" ] || fail "ran: $(cat "$CALLS")"

# The environment does not steer compose.
setup environment deployed
TENANT_REF=nginx:latest aishie core migrate version || fail "exit $?"
! grep -q "^TENANT_REF=" "$CALLS" || fail "passed TENANT_REF on: $(cat "$CALLS")"

# logs, ps and compose.
setup logs deployed
aishie logs || fail "exit $?"
called "compose.yaml logs -f --tail 100 tenant" || fail "ran: $(cat "$CALLS")"
aishie logs tenant || fail "exit $?"
called "compose.yaml logs -f --tail 100 tenant" || fail "ran: $(cat "$CALLS")"
aishie logs caddy --since 1h || fail "exit $?"
called "compose.yaml logs caddy --since 1h" || fail "ran: $(cat "$CALLS")"
aishie ps || fail "exit $?"
called "compose.yaml ps" || fail "ran: $(cat "$CALLS")"
aishie compose up -d tenant || fail "exit $?"
called "compose.yaml up -d tenant" || fail "ran: $(cat "$CALLS")"

# The runtime's /status, queried inside tenant.
setup runtime-status deployed
aishie runtime-status || fail "exit $?: $(cat "$FAKE/out")"
called "exec -T tenant curl -fsS --noproxy \* http://127.0.0.1:9090/status" ||
  fail "ran: $(cat "$CALLS")"
rm "$FAKE/running/tenant"
if aishie runtime-status; then fail "passed with no tenant running"; fi

# The runtime's credential for Core, issued inside tenant.
setup runtime-credential deployed
cred=$FAKE/etc/runtime/secrets/core/agent_runtime
aishie runtime-credential || fail "exit $?: $(cat "$FAKE/out")"
grep -q "^docker compose --project-directory $root -f $root/compose.yaml exec -T tenant /usr/local/bin/aishie-ctl core service issue agent_runtime --label runtime --replace$" "$CALLS" ||
  fail "ran: $(cat "$CALLS")"
[ "$(cat "$cred")" = "$(cat "$FAKE/issued")" ] || fail "the file is not what Core printed"
[ "$(stat -c %a "$cred")" = 600 ] || fail "the credential is $(stat -c %a "$cred")"
[ "$(stat -c %a "$(dirname "$cred")")" = 750 ] || fail "its directory is $(stat -c %a "$(dirname "$cred")")"
called "chown root:65532 $(dirname "$cred")$" || fail "its directory not given to the runtime's group: $(grep chown "$CALLS")"
called "chown 65532:65532 $cred.new$" || fail "not given to the runtime's user: $(grep chown "$CALLS")"
! ls "$cred".* >/dev/null 2>&1 || fail "left $(ls "$cred".*)"
called "flock -w 600 9" || fail "took no lock"
[ "$(grep -n 'flock -w 600 9' "$CALLS" | cut -d: -f1)" -lt "$(grep -n 'service issue' "$CALLS" | cut -d: -f1)" ] || fail "issued before it took the lock"
[ "$(grep -n 'service issue' "$CALLS" | cut -d: -f1)" -lt "$(grep -n 's6-svc -r /run/service/runtime$' "$CALLS" | cut -d: -f1)" ] ||
  fail "the runtime was not restarted after: $(cat "$CALLS")"
said "for the site service agent_runtime, 0 other(s) revoked$" || fail "Core's description not shown: $(cat "$FAKE/out")"
! said "shown once" || fail "said the credential is shown"
said "the runtime restarted, with it" || fail "said: $(cat "$FAKE/out")"
first=$(cat "$cred")
if grep -qF -- "$first" "$FAKE/out" "$CALLS"; then fail "the credential is in the output or on a command line"; fi

inode=$(stat -c %i "$cred")
aishie runtime-credential || fail "again: exit $?: $(cat "$FAKE/out")"
[ "$(cat "$cred")" = "$(tail -n 1 "$FAKE/issued")" ] || fail "again: the file is not what Core printed last"
[ "$(cat "$cred")" != "$first" ] || fail "again: the credential is the one before"
[ "$(stat -c %i "$cred")" != "$inode" ] || fail "again: written over in place, not put in place whole"
said "1 other(s) revoked$" || fail "again: said: $(cat "$FAKE/out")"
if grep -qF -- "$(cat "$cred")" "$FAKE/out" "$CALLS"; then fail "again: the credential is in the output or on a command line"; fi

for how in refused garbled; do
  : > "$CALLS"
  before=$(sha256sum < "$cred")
  if [ $how = refused ]; then
    if ISSUE_FAIL=1 aishie runtime-credential; then fail "$how: passed"; fi
    said "no site service \"agent_runtime\"" || fail "$how: Core's refusal not shown: $(cat "$FAKE/out")"
    said "Core issued no credential (above)" || fail "$how: said: $(cat "$FAKE/out")"
  else
    if SERVICE_TOKEN="api_error_not_a_credential" aishie runtime-credential; then fail "$how: passed"; fi
    said "is not a site service's credential" || fail "$how: said: $(cat "$FAKE/out")"
    ! said "api_error_not_a_credential" || fail "$how: showed what Core printed"
  fi
  [ "$(sha256sum < "$cred")" = "$before" ] || fail "$how: the file changed"
  ! ls "$cred".* >/dev/null 2>&1 || fail "$how: left $(ls "$cred".*)"
  ! called "s6-svc" || fail "$how: restarted the runtime"
done

setup runtime-credential-no-tenant
if aishie runtime-credential; then fail "passed with no tenant"; fi
said "tenant is not deployed yet" || fail "said: $(cat "$FAKE/out")"
[ ! -s "$CALLS" ] || fail "ran: $(cat "$CALLS")"

setup runtime-credential-not-running deployed
rm "$FAKE/running/tenant"
if aishie runtime-credential; then fail "passed with tenant stopped"; fi
said "tenant is not running" || fail "said: $(cat "$FAKE/out")"

setup runtime-credential-locked deployed
if FLOCK_FAIL=1 aishie runtime-credential; then fail "passed without the lock"; fi
! called "service issue" || fail "issued without the lock"
[ ! -e "$FAKE/etc/runtime/secrets/core/agent_runtime" ] || fail "wrote a credential"

# The nightly backup: both databases inside tenant, one file per day of the week.
setup backup deployed
aishie backup || fail "exit $?: $(cat "$FAKE/out")"
day=$(date +%u)
for s in core runtime; do
  called "exec -T -u postgres tenant pg_dump -U postgres -Fc aishie_$s" || fail "no dump of aishie_$s"
  [ -s "$FAKE/backups/$s-daily-$day.dump" ] || fail "no $s-daily-$day.dump: $(ls "$FAKE/backups")"
done
[ "$(stat -c %a "$FAKE/backups/core-daily-$day.dump")" = 600 ] || fail "the backup is $(stat -c %a "$FAKE/backups/core-daily-$day.dump")"
called "flock -w 3600 9" || fail "took no lock"
echo "last week" > "$FAKE/backups/core-daily-$day.dump"
if BACKUP_FAIL=1 aishie backup; then fail "passed while pg_dump failed"; fi
[ "$(cat "$FAKE/backups/core-daily-$day.dump")" = "last week" ] || fail "replaced last week's with a failed dump"
! ls "$FAKE/backups"/*.part >/dev/null 2>&1 || fail "a .part file left behind"
: > "$CALLS"
if FLOCK_FAIL=1 aishie backup; then fail "backed up without the lock"; fi
! called "pg_dump" || fail "dumped without the lock"
rm "$FAKE/running/tenant"
if aishie backup; then fail "passed with tenant down"; fi
said "tenant (PostgreSQL) is not running" || fail "said: $(cat "$FAKE/out")"

# aishie storage delegates to aishie-storage.
setup storage deployed
aishie storage help || fail "exit $?: $(cat "$FAKE/out")"
said "aishie storage migrate --to s3" || fail "said: $(cat "$FAKE/out")"
said "aishie storage \[COMMAND\]" && fail "aishie's own usage, not aishie-storage's"
aishie frobnicate || :
said "aishie storage \[COMMAND\]" || fail "aishie's usage does not name storage: $(cat "$FAKE/out")"

for args in "" "core" "frobnicate" "backup now" "runtime-status x" "runtime-credential x"; do
  setup usage deployed
  # shellcheck disable=SC2086 # the arguments, split
  if aishie $args; then fail "took «$args»"; fi
  [ ! -s "$CALLS" ] || fail "ran something for «$args»: $(cat "$CALLS")"
done

[ "$failed" = 0 ] && echo "aishie: ok"
exit "$failed"
