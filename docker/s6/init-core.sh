#!/bin/sh
# Run Core database migrations and seed data once PostgreSQL is ready.
set -eu

echo "init-core: running core migrate up"
/usr/local/bin/aishie-ctl core migrate up
echo "init-core: running core seed"
/usr/local/bin/aishie-ctl core seed
