#!/bin/sh
# Run Agent Runtime database migrations before starting Core, Runtime, and Nginx.
set -eu

echo "init-runtime: running runtime migrate up"
/usr/local/bin/aishie-ctl runtime migrate up
