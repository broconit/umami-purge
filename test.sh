#!/bin/sh
# Usage: PGHOST=... PGUSER=... PGDATABASE=<empty database> ./test.sh <path to umami/prisma/migrations>
set -eu
cd "$(dirname "$0")"
export PGOPTIONS='--client-min-messages=warning'
q() { psql -XqAt -v ON_ERROR_STOP=1 -c "$1"; }
check() { [ "$2" = "$3" ] && echo "ok: $1" || { echo "FAILED: $1: expected '$3', got '$2'"; exit 1; }; }
counts() { q "SELECT concat_ws(' ', (SELECT count(*) FROM website_event), (SELECT count(*) FROM event_data),
  (SELECT count(*) FROM session), (SELECT count(*) FROM session_data), (SELECT count(*) FROM heatmap_event),
  (SELECT count(*) FROM session_link), (SELECT count(*) FROM website))"; }
# Runs purge.sh once, fails the test if it fails, prints the last line without the timestamp.
run() { out=$(./purge.sh once 2>&1) || { echo "FAILED: purge.sh: $out"; exit 1; }; echo "$out" | tail -n 1 | cut -d' ' -f2-; }
export RETENTION_DAYS=365
unset DRY_RUN IGNORE_TABLES

if ./purge.sh once >/dev/null 2>&1; then r=0; else r=1; fi
check "refuses a database without Umami tables" $r 1

for f in "$1"/*/migration.sql; do psql -Xq -v ON_ERROR_STOP=1 -f "$f" >/dev/null; done
q 'CREATE TABLE _prisma_migrations ()' # Prisma creates it on a real install

psql -Xq -v ON_ERROR_STOP=1 <<'SQL'
CREATE FUNCTION d(n int) RETURNS timestamptz LANGUAGE sql AS 'SELECT now() - make_interval(days => n)';
CREATE FUNCTION id(n int) RETURNS uuid LANGUAGE sql AS 'SELECT lpad(n::text, 32, ''0'')::uuid';
INSERT INTO website (website_id, name, domain, created_at) VALUES (id(1), 'test', 'example.com', d(900));
-- 10: old and inactive, 11: old but active 5 days ago, 12: new, 13: old, only a recent heatmap click
INSERT INTO session (session_id, website_id, created_at) VALUES (id(10), id(1), d(400)), (id(11), id(1), d(400)), (id(12), id(1), d(10)), (id(13), id(1), d(400));
INSERT INTO session_link (website_id, session_id, distinct_id, created_at) VALUES (id(1), id(10), 'a', d(400)), (id(1), id(11), 'b', d(400)), (id(1), id(12), 'c', d(10));
INSERT INTO website_event (event_id, website_id, session_id, visit_id, created_at, url_path) VALUES
  (id(20), id(1), id(10), id(30), d(400), '/'), (id(21), id(1), id(11), id(31), d(399), '/'), (id(22), id(1), id(11), id(32), d(5), '/'),
  (id(23), id(1), id(12), id(33), d(2), '/'), (id(24), id(1), id(12), id(34), d(364), '/boundary'), (id(25), id(1), id(10), id(35), d(366), '/boundary');
INSERT INTO event_data (event_data_id, website_id, website_event_id, data_key, data_type, created_at) VALUES (id(40), id(1), id(20), 'k', 1, d(400)), (id(41), id(1), id(23), 'k', 1, d(2));
INSERT INTO session_data (session_data_id, website_id, session_id, data_key, data_type, created_at) VALUES (id(50), id(1), id(10), 'k', 1, d(400)), (id(51), id(1), id(12), 'k', 1, d(2));
INSERT INTO heatmap_event (heatmap_event_id, website_id, session_id, visit_id, url_path, event_type, created_at) VALUES (id(60), id(1), id(10), id(30), '/', 1, d(400)), (id(61), id(1), id(13), id(36), '/', 1, d(2));
INSERT INTO session_replay_saved (saved_replay_id, name, website_id, visit_id, created_at) VALUES (id(70), 'replay is gone', id(1), id(30), d(2));
-- enough rows for several batches
INSERT INTO website_event (event_id, website_id, session_id, visit_id, created_at, url_path) SELECT gen_random_uuid(), id(1), id(10), id(30), d(500), '/bulk' FROM generate_series(1, 12000);
SQL

before=$(counts)
check "seed data" "$before" "12006 2 4 2 2 3 1"
check "dry run" "$(DRY_RUN=yes run)" "dry run, nothing deleted"
check "dry run deletes nothing" "$(counts)" "$before"

q "CREATE TABLE future_visitor_data (website_id uuid)"
if out=$(./purge.sh once 2>&1); then r=0; else r=1; fi
check "stops on an unknown table" $r 1
check "names the unknown table" "$(echo "$out" | grep -c 'unknown future_visitor_data')" 1
check "unknown table: nothing deleted" "$(counts)" "$before"
check "IGNORE_TABLES accepts it" "$(DRY_RUN=1 IGNORE_TABLES=future_visitor_data run)" "dry run, nothing deleted"
q "DROP TABLE future_visitor_data; ALTER TABLE session RENAME COLUMN created_at TO renamed"
if ./purge.sh once >/dev/null 2>&1; then r=0; else r=1; fi
q "ALTER TABLE session RENAME COLUMN renamed TO created_at"
check "stops on a renamed column" $r 1
check "renamed column: nothing deleted" "$(counts)" "$before"

# 12003 events, 1 each of event_data, session_data, heatmap_event, session_replay_saved, session_link, session
check "real run" "$(run)" "deleted 12009 rows"
check "only old data is gone, active sessions stay" "$(counts)" "3 1 3 1 1 2 1"
check "no orphaned events" "$(q 'SELECT count(*) FROM website_event e WHERE NOT EXISTS (SELECT 1 FROM session s WHERE s.session_id = e.session_id)')" 0
check "second run" "$(run)" "deleted 0 rows"

for bad in '' 0 10 abc -5 3.5; do
  if RETENTION_DAYS=$bad ./purge.sh once >/dev/null 2>&1; then r=0; else r=1; fi
  check "rejects RETENTION_DAYS='$bad'" $r 1
done

if ./purge.sh ocne >/dev/null 2>&1; then r=0; else r=1; fi
check "rejects an unknown argument" $r 1
echo "all tests passed"
