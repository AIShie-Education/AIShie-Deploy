#!/bin/sh
# Initialize PostgreSQL on first boot and create isolated databases/roles
# (aishie_core owned by aishie_core; aishie_runtime owned by aishie_runtime).
set -eu
export PATH="/command:/usr/lib/postgresql/18/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"
umask 077

# shellcheck disable=SC1091
. /run/aishie/postgres.env

pgdata=${PGDATA:-/var/lib/postgresql/18/docker}
install -d -m 755 -o postgres -g postgres "$(dirname "$pgdata")"
install -d -m 700 -o postgres -g postgres "$pgdata"

write_pg_hba() {
  cat > "$pgdata/pg_hba.conf.new" <<'EOF'
# Local connections for single-tenant container: peer over Unix socket for
# backup/maintenance, scram-sha-256 over loopback TCP for Core & Runtime.
local   all             postgres                                peer
local   all             all                                     scram-sha-256
host    all             all             127.0.0.1/32            scram-sha-256
host    all             all             ::1/128                 scram-sha-256
EOF
  chmod 600 "$pgdata/pg_hba.conf.new"
  chown postgres:postgres "$pgdata/pg_hba.conf.new"
  mv "$pgdata/pg_hba.conf.new" "$pgdata/pg_hba.conf"
}

if [ -s "$pgdata/PG_VERSION" ]; then
  if [ -f "$pgdata/pg_hba.conf" ] && grep -Eq '^host[[:space:]]+all[[:space:]]+all[[:space:]]+127\.0\.0\.1/32[[:space:]]+trust' "$pgdata/pg_hba.conf"; then
    echo "init-postgres: hardening legacy pg_hba.conf for single-tenant loopback"
    write_pg_hba
  fi
  exit 0
fi

pwfile=$(mktemp)
cleanup() { rm -f "$pwfile"; }
trap cleanup EXIT
printf '%s' "$POSTGRES_PASSWORD" > "$pwfile"
chmod 600 "$pwfile"
chown postgres:postgres "$pwfile"

echo "init-postgres: initializing database cluster in $pgdata"
s6-setuidgid postgres initdb \
  --username="${POSTGRES_USER:-postgres}" \
  --pwfile="$pwfile" \
  --encoding=UTF8 \
  --locale=C.UTF-8 \
  --auth-local=peer \
  --auth-host=scram-sha-256 \
  -D "$pgdata"

rm -f "$pwfile"

{
  printf "listen_addresses = '127.0.0.1'\n"
  printf "unix_socket_directories = '/var/run/postgresql'\n"
} >> "$pgdata/postgresql.conf"

write_pg_hba
chmod 600 "$pgdata/postgresql.conf"
chown postgres:postgres "$pgdata/postgresql.conf"

echo "init-postgres: creating databases aishie_core and aishie_runtime"
s6-setuidgid postgres pg_ctl -D "$pgdata" -o "-c listen_addresses=''" -w start >/dev/null
env -i \
  PATH="$PATH" \
  PGHOST=/var/run/postgresql \
  POSTGRES_USER="${POSTGRES_USER:-postgres}" \
  AISHIE_CORE_DB_PASSWORD="$AISHIE_CORE_DB_PASSWORD" \
  AISHIE_RUNTIME_DB_PASSWORD="$AISHIE_RUNTIME_DB_PASSWORD" \
  s6-setuidgid postgres /docker-entrypoint-initdb.d/10-aishie.sh
s6-setuidgid postgres pg_ctl -D "$pgdata" -m fast -w stop >/dev/null
echo "init-postgres: cluster initialization complete"
