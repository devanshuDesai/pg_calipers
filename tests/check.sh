#!/bin/bash
# Runs sql/check.sql on a cluster of its own, made in DIR and removed at the end.
#   tests/check.sh BIN DIR      BIN: the directory of the server's programs. As root, the server runs as the user vecbench.
set -euo pipefail
bin=$1 dir=$2 as=() port=${CHECK_PORT:-28992}
cd "$(dirname "$0")/.."
[ "$(id -u)" != 0 ] || as=(runuser -u vecbench --)
[ ! -e "$dir" ] || { echo "$dir exists" >&2; exit 1; }
mkdir -m 700 "$dir"
[ "$(id -u)" != 0 ] || chown vecbench "$dir"
trap '"${as[@]}" "$bin/pg_ctl" -D "$dir" -m immediate -w stop > /dev/null 2>&1 || true; rm -rf -- "$dir"' EXIT
"${as[@]}" "$bin/initdb" -D "$dir" -U bench --no-sync > /dev/null
cat >> "$dir/postgresql.conf" <<CONF
listen_addresses = 'localhost'
port = $port
unix_socket_directories = '$dir'
shared_preload_libraries = 'pg_calipers'
shared_buffers = 1GB
wal_level = minimal
max_wal_senders = 0
fsync = off
synchronous_commit = off
full_page_writes = off
jit = off
max_wal_size = 2GB
maintenance_work_mem = 2GB
max_parallel_maintenance_workers = 3
log_line_prefix = '%m [%p] '
CONF
export PG_CALIPERS_FAULTS=1
"${as[@]}" "$bin/pg_ctl" -D "$dir" -l "$dir/server.log" -w -t 120 start > /dev/null
psql=("$bin/psql" -X -h localhost -p "$port" -U bench -v ON_ERROR_STOP=1 -q)
"${psql[@]}" -d postgres -c "CREATE DATABASE chk"
"${psql[@]}" -d chk -c "CREATE EXTENSION vector"
# (each check prints t or f; the script stops at an error it does not expect)
code=0
"${psql[@]}" -d chk -f sql/check.sql > "$dir/check.out" 2>&1 || code=$?
false_=$(grep -c '^ f$' "$dir/check.out" || true)
echo "check.sql: exit $code, $false_ false, $(grep -c '^ t$' "$dir/check.out" || true) true"
if [ "$code" != 0 ] || [ "$false_" != 0 ] || grep -q 'PANIC\|terminated by signal' "$dir/server.log"; then
  tail -40 "$dir/check.out"; tail -20 "$dir/server.log"
  exit 1
fi
