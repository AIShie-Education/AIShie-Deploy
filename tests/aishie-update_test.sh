#!/usr/bin/env bash
# aishie-update against stand-ins for docker (and docker compose), curl,
# flock, sleep and logger:
#
#   make test
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
work=$(mktemp -d)
trap '[ -n "${KEEP:-}" ] || rm -rf "$work"' EXIT
. "$here/fakes.sh"
make_fakes "$work/bin"

REG=ghcr.io/aishie-education
TENANT=$REG/aishie-tenant
A=$(printf 'a%.0s' $(seq 64))
D=$(printf 'd%.0s' $(seq 64))
E=$(printf 'e%.0s' $(seq 64))
F=$(printf 'f%.0s' $(seq 64))
SECRET=s3cr3t-$(printf 'x%.0s' $(seq 20))

failed=0
fail() { echo "FAIL $case: $*" >&2; failed=1; }

setup() {
  case=$1
  export FAKE=$work/$case CALLS=$work/$case/calls
  mkdir -p "$FAKE/etc/runtime/agents" "$FAKE/etc/runtime/secrets" "$FAKE/state" "$FAKE/backups"
  : > "$CALLS"
  cat > "$FAKE/etc/aishie.env" <<ENV
HOST=test.aishie.app
ENVIRONMENT=edge
TENANT_IMAGE=$TENANT:edge
AISHIE_SUBNET=172.30.83.0/24
AISHIE_CADDY_IP=172.30.83.10
TENANT_STOP_GRACE=60s
ENV
  for f in core runtime postgres; do printf 'SIGNING_KEY=%s\n' "$SECRET" > "$FAKE/etc/$f.env"; done
  export AISHIE_ETC=$FAKE/etc AISHIE_STATE=$FAKE/state AISHIE_APP=$root \
    AISHIE_BACKUPS=$FAKE/backups AISHIE_LOG_FILE=$FAKE/log AISHIE_LOCK_FILE=$FAKE/lock \
    AISHIE_HEALTH_TRIES=3
  unset PULL_FAIL MIGRATE_FAIL VERSION_FAIL SEED_FAIL CHECK_FAIL BACKUP_FAIL FLOCK_FAIL POSTGRES_FAIL INVOCATION_ID
  image tenant "$A" v0.2.0 abc1234
  tag "$TENANT:edge" "$A"
}
update() { PATH="$work/bin:$PATH" "$root/bin/aishie-update" "$@" < /dev/null > "$FAKE/out" 2>&1; }
called() { grep -q -- "$1" "$CALLS"; }
count() { grep -c -- "$1" "$CALLS" || true; }
line() { grep -n -- "$1" "$CALLS" | head -n 1 | cut -d: -f1 || true; }
running() { cat "$FAKE/running/$1" 2>/dev/null || echo none; }
ref() { sed -n "s/^$1=//p" "$FAKE/state/images.env"; }
logged() { grep -c -- "$1" "$FAKE/log" 2>/dev/null || true; }
said() { grep -q -- "$1" "$FAKE/out"; }
deployed() { update || fail "the first deploy failed: $(cat "$FAKE/out")"; : > "$CALLS"; }

# A fresh server: first tenant deploy.
setup first
update || fail "exit $?: $(cat "$FAKE/out")"
[ "$(ref TENANT_REF)" = "$TENANT@sha256:$A" ] || fail "tenant: $(ref TENANT_REF)"
[ "$(running tenant)" = "$TENANT@sha256:$A" ] || fail "tenant runs $(running tenant)"
for step in "pull -q $TENANT:edge" "pull -q $TENANT@sha256:$A" \
  "run --rm --network none --entrypoint /usr/local/bin/aishie-ctl $TENANT@sha256:$A version" \
  "run -d --no-deps --entrypoint /usr/local/bin/aishie-ctl tenant runtime check" \
  "up -d --no-deps tenant" "image prune -af --filter label=org.opencontainers.image.source="; do
  called "$step" || fail "no «$step»"
done
! called "pg_dump" || fail "backed up before any database existed"
[ "$(count 'docker wait')" = "$(count ' run -d --no-deps')" ] || fail "not every one-off waited for"
[ "$(count 'docker rm -f oneoff')" = "$(count ' run -d --no-deps')" ] || fail "not every one-off removed"
called "curl -fsS --noproxy \* --max-time 5 http://127.0.0.1:8080/healthz" || fail "Core health not checked on 8080"
called "curl -fsS --noproxy \* --max-time 5 http://127.0.0.1:8080/runtime/api/v1/info" || fail "Runtime info not checked on 8080"
called "curl -fsS --noproxy \* --max-time 5 http://127.0.0.1:8080/version.json" || fail "Web version.json not checked on 8080"
[ "$(logged ': deployed')" = 1 ] || fail "log: $(cat "$FAKE/log")"
grep -q "tenant none -> sha256:$A: deployed v0.2.0" "$FAKE/log" || fail "log: $(cat "$FAKE/log")"
[ "$(logger_lines)" = 1 ] || fail "journal got $(logger_lines) lines, not 1"
[ "$(stat -c %a "$FAKE/state/images.env")" = 600 ] || fail "images.env is $(stat -c %a "$FAKE/state/images.env")"
update --status || fail "--status: exit $?"
said "running:     $TENANT@sha256:$A" || fail "--status: $(cat "$FAKE/out")"
said "channel:     $TENANT:edge" || fail "--status: $(cat "$FAKE/out")"

# Nothing new: nothing done, nothing logged.
setup no-change
deployed
before=$(cat "$FAKE/log")
update || fail "exit $?: $(cat "$FAKE/out")"
! called "up -d" || fail "started something"
! called "pg_dump" || fail "backed up with nothing to deploy"
! called "image prune" || fail "pruned with nothing deployed"
[ "$(cat "$FAKE/log")" = "$before" ] || fail "logged something"
[ "$(grep -c 'up to date' "$FAKE/out")" = 1 ] || fail "said: $(cat "$FAKE/out")"
grep -q "up to date" "$FAKE/state/tenant.checked" || fail "last check: $(cat "$FAKE/state/tenant.checked")"

# A new digest on channel: agent check, schema check, BOTH DBs backed up, then switch.
setup new-digest
deployed
image tenant "$D" v0.2.1 def4567
tag "$TENANT:edge" "$D"
update || fail "exit $?: $(cat "$FAKE/out")"
[ "$(running tenant)" = "$TENANT@sha256:$D" ] || fail "tenant runs $(running tenant)"
[ "$(ref TENANT_REF)" = "$TENANT@sha256:$D" ] || fail "images.env: $(ref TENANT_REF)"
called "pg_dump -U postgres -Fc aishie_core" || fail "did not backup aishie_core"
called "pg_dump -U postgres -Fc aishie_runtime" || fail "did not backup aishie_runtime"
[ "$(line 'runtime check')" -lt "$(line 'aishie_core')" ] || fail "backed up before runtime check"
[ "$(line 'aishie_runtime')" -lt "$(line 'up -d --no-deps tenant')" ] || fail "switched before backup finished"
! ls "$FAKE/backups"/*.part >/dev/null 2>&1 || fail "left .part behind"
grep -q "tenant sha256:$A -> sha256:$D: deployed v0.2.1" "$FAKE/log" || fail "log: $(cat "$FAKE/log")"

# Agent config check fails: old version runs untouched, new digest recorded failed.
setup check-fails
deployed
image tenant "$D" v0.2.1 def4567
tag "$TENANT:edge" "$D"
if CHECK_FAIL=1 update; then fail "went on after failed check"; fi
[ "$(running tenant)" = "$TENANT@sha256:$A" ] || fail "tenant runs $(running tenant)"
! called "pg_dump" || fail "backed up after failed check"
! called "up -d --no-deps tenant" || fail "recreated tenant"
! called "image prune" || fail "pruned after failure"
grep -qx "sha256:$D" "$FAKE/state/tenant.failed" || fail "not recorded as failed"
grep -q "does not pass \`check\`" "$FAKE/log" || fail "log: $(cat "$FAKE/log")"

# New version never reports healthy: rolls back to old, waits, records failed.
setup unhealthy
deployed
image tenant "$D" v0.2.1 def4567
unhealthy "$D"
tag "$TENANT:edge" "$D"
if update; then fail "passed while new version unhealthy"; fi
[ "$(running tenant)" = "$TENANT@sha256:$A" ] || fail "tenant runs $(running tenant)"
[ "$(ref TENANT_REF)" = "$TENANT@sha256:$A" ] || fail "images.env: $(ref TENANT_REF)"
[ "$(count 'up -d --no-deps tenant')" = 2 ] || fail "recreated $(count 'up -d --no-deps tenant') times, not 2"
called "logs --no-color --tail 30 tenant" || fail "did not show logs"
grep -qx "sha256:$D" "$FAKE/state/tenant.failed" || fail "not recorded as failed"
grep -q "rolled back: sha256:$A runs again" "$FAKE/log" || fail "log: $(cat "$FAKE/log")"
! called "image prune" || fail "pruned on rollback"

# Subsequent runs skip failed digest once; newer digest replaces it.
update || fail "exit $?: $(cat "$FAKE/out")"
update || fail "exit $?: $(cat "$FAKE/out")"
[ "$(logged 'skipped: it failed before')" = 1 ] || fail "logged skip $(logged 'skipped: it failed before') times, not once"
said "(as before: not logged again)" || fail "said: $(cat "$FAKE/out")"
image tenant "$E" v0.2.2 ef56789
tag "$TENANT:edge" "$E"
update || fail "exit $?: $(cat "$FAKE/out")"
[ "$(running tenant)" = "$TENANT@sha256:$E" ] || fail "tenant runs $(running tenant)"

# --retry clears failed digest and tries again.
setup retry
deployed
image tenant "$D" v0.2.1 def4567
unhealthy "$D"
tag "$TENANT:edge" "$D"
update || true
healthy_again "$D"
update --retry tenant || fail "exit $?: $(cat "$FAKE/out")"
[ "$(running tenant)" = "$TENANT@sha256:$D" ] || fail "tenant runs $(running tenant)"
[ ! -s "$FAKE/state/tenant.failed" ] || fail "still failed: $(cat "$FAKE/state/tenant.failed")"

# First deploy unhealthy: removes container, leaves TENANT_REF empty.
setup first-unhealthy
unhealthy "$A"
if update; then fail "passed while first deploy unhealthy"; fi
called "rm -s -f tenant" || fail "left unhealthy first tenant"
[ -z "$(ref TENANT_REF)" ] || fail "images.env: $(ref TENANT_REF)"
grep -q "nothing ran before it, and nothing runs now" "$FAKE/log" || fail "log: $(cat "$FAKE/log")"

# Migration 0027 rollback guard and downgrade refusal:
setup rollback-before-0027
migrations "$A" 25
echo 25 > "$FAKE/schema"
deployed
image tenant "$D" v0.2.1 def4567
migrations "$D" 26
unhealthy "$D"
tag "$TENANT:edge" "$D"
if update; then fail "passed while unhealthy"; fi
called "run --rm --network container:container-of-tenant .* $TENANT@sha256:$D core migrate version" ||
  fail "migrate version not asked before backup"
[ "$(line 'core migrate version')" -lt "$(line 'aishie_core')" ] || fail "migrate version not before backup"
[ "$(running tenant)" = "$TENANT@sha256:$A" ] || fail "did not roll back"

setup rollback-past-0027
migrations "$A" 26
echo 27 > "$FAKE/schema"
deployed
image tenant "$D" v0.3.0 def4567
migrations "$D" 27
unhealthy "$D"
tag "$TENANT:edge" "$D"
if update; then fail "passed while unhealthy"; fi
[ "$(running tenant)" = "$TENANT@sha256:$D" ] || fail "rolled back past 0027!"
[ ! -s "$FAKE/state/tenant.failed" ] || fail "recorded as failed"
grep -q "not rolled back: sha256:$A's migrations stop at 26, before Core's migration 0027" "$FAKE/log" ||
  fail "log: $(cat "$FAKE/log")"

setup rollback-0027-over-0027
migrations "$A" 27
echo 27 > "$FAKE/schema"
deployed
image tenant "$D" v0.3.1 def4567
migrations "$D" 27
unhealthy "$D"
tag "$TENANT:edge" "$D"
if update; then fail "passed while unhealthy"; fi
[ "$(running tenant)" = "$TENANT@sha256:$A" ] || fail "did not roll back when both know 0027"
grep -q "rolled back: sha256:$A runs again" "$FAKE/log" || fail "log: $(cat "$FAKE/log")"

setup pin-past-0027
migrations "$A" 26
tag "$TENANT:0.2.0" "$A"
image tenant "$D" v0.3.0 def4567
migrations "$D" 27
tag "$TENANT:edge" "$D"
deployed
echo 27 > "$FAKE/schema"
if update --pin tenant "$TENANT:0.2.0"; then fail "--pin deployed pre-0027 onto 27 schema"; fi
[ "$(running tenant)" = "$TENANT@sha256:$D" ] || fail "tenant changed"
[ ! -e "$FAKE/state/tenant.pin" ] || fail "wrote pin"
! called "pg_dump" || fail "backed up before refusing"
grep -q "refused: sha256:$A's migrations stop at 26, before Core's migration 0027" "$FAKE/log" || fail "log: $(cat "$FAKE/log")"
tag "$TENANT:edge" "$A"
update || fail "channel refusal failed run instead of logging once: $(cat "$FAKE/out")"
said "(as before: not logged again)" || fail "did not suppress duplicate refusal: $(cat "$FAKE/out")"
update || fail "second channel refusal failed: $(cat "$FAKE/out")"
[ "$(logged "before Core's migration 0027")" = 1 ] || fail "logged channel refusal more than once: $(cat "$FAKE/log")"
echo 26 > "$FAKE/schema"
update --pin tenant "$TENANT:0.2.0" || fail "exit $?: $(cat "$FAKE/out")"
[ "$(running tenant)" = "$TENANT@sha256:$A" ] || fail "did not pin after schema downgrade"

# --pin and --unpin
setup pin
image tenant "$D" v0.2.1 def4567
tag "$TENANT:edge" "$D"
tag "$TENANT:0.2.0" "$A"
deployed
update --pin tenant "sha256:$A" || fail "exit $?: $(cat "$FAKE/out")"
[ "$(running tenant)" = "$TENANT@sha256:$A" ] || fail "tenant runs $(running tenant)"
[ "$(cat "$FAKE/state/tenant.pin")" = "$TENANT@sha256:$A" ] || fail "pin mismatch"
: > "$CALLS"
update || fail "exit $?: $(cat "$FAKE/out")"
! called "pull -q $TENANT:edge" || fail "pulled channel while pinned"
update --unpin tenant || fail "exit $?: $(cat "$FAKE/out")"
[ "$(running tenant)" = "$TENANT@sha256:$D" ] || fail "did not follow channel after --unpin"
[ ! -e "$FAKE/state/tenant.pin" ] || fail "still pinned"
if update --pin tenant "$REG/other:1.0.0"; then fail "took wrong repo"; fi
if update --pin tenant "sha256:1234"; then fail "took partial digest"; fi

# Backup failure & retention of 10 backups per database
setup backup-fails
deployed
image tenant "$D" v0.2.1 def4567
tag "$TENANT:edge" "$D"
if BACKUP_FAIL=1 update; then fail "went on without backup"; fi
! called "up -d --no-deps tenant" || fail "switched without backup"
grep -q "backup of the database aishie_core failed" "$FAKE/log" || fail "log: $(cat "$FAKE/log")"

setup keep-ten
deployed
image tenant "$D" v0.2.1 def4567
tag "$TENANT:edge" "$D"
for n in $(seq -w 1 12); do
  touch -t "202601${n}0000" "$FAKE/backups/core-deploy-202601${n}T000000Z.dump"
  touch -t "202601${n}0000" "$FAKE/backups/runtime-deploy-202601${n}T000000Z.dump"
done
touch "$FAKE/backups/core-daily-1.dump"
update || fail "exit $?: $(cat "$FAKE/out")"
[ "$(find "$FAKE/backups" -name 'core-deploy-*.dump' | wc -l)" = 10 ] || fail "kept core backups != 10"
[ "$(find "$FAKE/backups" -name 'runtime-deploy-*.dump' | wc -l)" = 10 ] || fail "kept runtime backups != 10"
[ -e "$FAKE/backups/core-daily-1.dump" ] || fail "deleted daily backup"

# Invalid channel refs and wrong source label refused
for bad in "ghcr.io/other/aishie-tenant:edge" "$TENANT-evil:edge" "$TENANT" "nginx:latest" "$TENANT:edge;id" "$TENANT:\$(id)"; do
  setup refused
  sed -i "s|^TENANT_IMAGE=.*|TENANT_IMAGE=$bad|" "$FAKE/etc/aishie.env"
  if update; then fail "took «$bad»"; fi
  ! called "docker pull" || fail "pulled «$bad»"
  grep -q "TENANT_IMAGE refused" "$FAKE/log" || fail "log for «$bad»"
done

setup wrong-source
deployed
image tenant "$D" v0.2.1 def4567 https://github.com/someone/else
tag "$TENANT:edge" "$D"
if update; then fail "took wrong source label"; fi
! called "pg_dump" || fail "backed up"
grep -q "refused: its source is https://github.com/someone/else" "$FAKE/log" || fail "log: $(cat "$FAKE/log")"

# Pull fail logged once
setup pull-fails
deployed
image tenant "$D" v0.2.1 def4567
tag "$TENANT:edge" "$D"
if PULL_FAIL=1 update; then fail "passed on pull fail"; fi
if PULL_FAIL=1 update; then fail "passed on pull fail"; fi
[ "$(logged 'could not pull')" = 1 ] || fail "logged pull fail more than once"

# Stable channel rules & legacy staging/production names
setup stable
tag "$TENANT:stable" "$A"
for moving in edge stable; do
  sed -i 's/^ENVIRONMENT=.*/ENVIRONMENT=stable/; s|^TENANT_IMAGE=.*|TENANT_IMAGE='"$TENANT:$moving"'|' "$FAKE/etc/aishie.env"
  if update; then fail "stable took :$moving"; fi
  grep -q "stable follows releases: $TENANT:$moving is not a release" "$FAKE/log" || fail "log: $(cat "$FAKE/log")"
done
tag "$TENANT:0.2.0" "$A"
sed -i "s|^TENANT_IMAGE=.*|TENANT_IMAGE=$TENANT:0.2.0|" "$FAKE/etc/aishie.env"
update || fail "stable refused release: $(cat "$FAKE/out")"
[ "$(running tenant)" = "$TENANT@sha256:$A" ] || fail "tenant runs $(running tenant)"

setup old-staging
sed -i 's/^ENVIRONMENT=.*/ENVIRONMENT=staging/' "$FAKE/etc/aishie.env"
update || fail "exit $?: $(cat "$FAKE/out")"
[ "$(logged 'ENVIRONMENT=staging in .* is taken as edge')" = 1 ] || fail "log: $(cat "$FAKE/log")"

setup old-production
sed -i 's/^ENVIRONMENT=.*/ENVIRONMENT=production/' "$FAKE/etc/aishie.env"
if update; then fail "production took :edge"; fi
grep -q "stable follows releases: $TENANT:edge is not a release" "$FAKE/log" || fail "log: $(cat "$FAKE/log")"

# Dry run, locks, missing settings, bad args, env leakage, zero secrets in logs
setup dry-run
deployed
image tenant "$D" v0.2.1 def4567
tag "$TENANT:edge" "$D"
before=$(cat "$FAKE/log")
update --dry-run || fail "exit $?: $(cat "$FAKE/out")"
said "tenant: would deploy $TENANT@sha256:$D" || fail "said: $(cat "$FAKE/out")"
! called "up -d" || fail "started something"
[ "$(cat "$FAKE/log")" = "$before" ] || fail "dry-run logged"

setup lock-held
if FLOCK_FAIL=1 update; then fail "ran without lock"; fi
! called "docker" || fail "ran docker"

setup no-settings
rm "$FAKE/etc/aishie.env"
if update; then fail "ran without aishie.env"; fi

for args in "--retry" "--retry core" "--pin tenant" "--pin db sha256:$A" "--frobnicate" "extra"; do
  setup usage
  # shellcheck disable=SC2086 # intentional split
  if update $args; then fail "took «$args»"; fi
  [ ! -s "$CALLS" ] || fail "ran something for «$args»"
done

setup environment
TENANT_REF=$REG/aishie-tenant@sha256:$F HOST=evil.example update || fail "exit $?: $(cat "$FAKE/out")"
[ "$(running tenant)" = "$TENANT@sha256:$A" ] || fail "env leaked into update"

for f in "$work"/*/out "$work"/*/log "$work"/*/state/*; do
  [ -f "$f" ] || continue
  if grep -q "$SECRET" "$f"; then case=secrets fail "$f holds a secret"; fi
done

[ "$failed" = 0 ] && echo "aishie-update: ok"
exit "$failed"
