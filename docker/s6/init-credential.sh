#!/bin/sh
# Ensure /secrets/core/agent_runtime holds a valid service credential for Core.
# Issued automatically on first boot via `core service issue agent_runtime --label runtime --replace`.
set -eu
umask 077

APP_UID=65532
CRED=/secrets/core/agent_runtime

if [ -f "$CRED" ] && grep -q '[^[:space:]]' "$CRED"; then
  echo "init-credential: $CRED already present; leaving unchanged"
  exit 0
fi

dir=${CRED%/*}
if [ ! -d "$dir" ]; then
  install -d -m 750 -o root -g "$APP_UID" "$dir"
fi

tmp="$dir/.agent_runtime.new"
rm -f "$tmp"

said=$(/usr/local/bin/aishie-ctl core service issue agent_runtime --label runtime --replace 2>&1 >"$tmp" </dev/null) || {
  rm -f "$tmp"
  printf '%s\n' "$said" >&2
  echo "init-credential: failed to issue agent_runtime service credential" >&2
  exit 1
}

if [ "$(wc -l < "$tmp")" != 1 ] || ! grep -Eqx 'aissvc_[A-Za-z0-9_-]+' "$tmp"; then
  rm -f "$tmp"
  echo "init-credential: Core did not output a valid single-line aissvc_ credential" >&2
  exit 1
fi

chmod 600 "$tmp"
chown "$APP_UID:$APP_UID" "$tmp"
mv "$tmp" "$CRED"
[ -z "$said" ] || printf '%s\n' "$said" | sed 's/, shown once:$//'
echo "init-credential: issued and stored $CRED (0600, ${APP_UID}:${APP_UID})"
