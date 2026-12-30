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
max_prepared_transactions = 4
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
# (As CSV, so that a check's false is a field "f" in any column, and a NULL is told from an empty text.)
code=0
"${psql[@]}" -d chk -P format=csv -P null=NULL -P footer=off -f sql/check.sql > "$dir/check.out" 2>&1 || code=$?
count() { grep -cE "(^|,)$1(,|\$)" "$dir/check.out" || true; }
false_=$(count f) null=$(count NULL) true_=$(count t) skipped=$(grep -c '^skipped' "$dir/check.out" || true)
# (each error the script expects is announced on the line before it)
unlike=$(awk '/^an ERROR .* is expected next:$/ { if (want) bad++; want = 1; split($0, q, "\""); text = q[2]; next }
  /ERROR:/ { if (!want || !index($0, text)) bad++; want = 0 } END { print bad + want + 0 }' "$dir/check.out")
echo "check.sql: exit $code; lines with true $true_, false $false_, NULL $null; $skipped skipped; $unlike errors not as announced"
[ -z "${CHECK_KEEP:-}" ] || cp "$dir/check.out" "$CHECK_KEEP"
if [ "$code" != 0 ] || [ "$false_" != 0 ] || [ "$null" != 0 ] || [ "$skipped" != 0 ] || [ "$unlike" != 0 ] || [ "$true_" -lt 70 ] || grep -q 'PANIC\|terminated by signal' "$dir/server.log"; then
  tail -40 "$dir/check.out"; tail -20 "$dir/server.log"
  exit 1
fi
