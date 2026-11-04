#!/usr/bin/env bash
# Runs the migration and behavioural tests against a throwaway Postgres cluster.
# Needs only a local Postgres install, no Docker.
set -euo pipefail
export LC_ALL=C

here="$(cd "$(dirname "$0")" && pwd)"
data="$(mktemp -d)"
port=54329
# Homebrew's postgresql@17 keg can lack the share/ and lib/ links its binaries
# expect. They locate those relative to their own Cellar path, so rebuild that
# layout in a private prefix instead of changing the system install.
keg="$(cd "$(dirname "$(readlink -f "$(command -v initdb)")")/.." && pwd)"
prefix="$(mktemp -d)"
bin_dir="$prefix/Cellar/postgresql@17/17.7/bin"
mkdir -p "$bin_dir" "$prefix/share" "$prefix/lib"
cp "$keg"/bin/{initdb,pg_ctl,postgres} "$bin_dir/"
ln -s "$keg/share/postgresql" "$prefix/share/postgresql@17"
ln -s "$keg/lib/postgresql" "$prefix/lib/postgresql@17"
pg_ctl="$bin_dir/pg_ctl"
initdb="$bin_dir/initdb"

cleanup() { "$pg_ctl" -D "$data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$data" "$prefix"; }
trap cleanup EXIT

"$initdb" --locale=C -E UTF8 -D "$data" -U postgres --auth=trust >/dev/null
"$pg_ctl" -D "$data" -o "-p $port -k $data -c listen_addresses=''" -w -l "$data/server.log" start >/dev/null || { cat "$data/server.log"; exit 1; }

run() { PGOPTIONS="--client-min-messages=warning" psql -h "$data" -p "$port" -U postgres -d postgres -v ON_ERROR_STOP=1 -q "$@"; }

run -f "$here/shim.sql"
for migration in "$here"/../migrations/*.sql; do
  run -f "$migration"
done
run -f "$here/core_test.sql" -o /dev/null

