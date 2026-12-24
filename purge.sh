#!/bin/sh
# umami-purge: deletes Umami analytics data older than RETENTION_DAYS (PostgreSQL only).
# Usage: purge.sh        run now, then every 24 hours (on failure: 10 retries a minute apart, then hourly)
#        purge.sh once   run once and exit (for cron)
# Connection: standard libpq variables (PGHOST, PGPORT, PGUSER, PGPASSWORD, PGDATABASE).
set -eu

log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }
fail() { log "ERROR: $*" >&2; exit 1; }

if [ $# -eq 0 ]; then
  health_file=/tmp/umami-purge-ok
  rm -f "$health_file"
  trap 'exit 0' TERM INT
  failed=0
  while :; do
    "$0" once &
    if wait $!; then
      touch "$health_file"
      failed=0
      pause=86400
    else
      rm -f "$health_file"
      # The first retries come quickly: after a server restart the database may not be up yet.
      failed=$((failed + 1))
      if [ "$failed" -le 10 ]; then pause=60; else pause=3600; fi
    fi
    sleep "$pause" &
    wait $!
  done
fi
[ "$*" = once ] || fail "unknown argument: $*"

days=${RETENTION_DAYS:-}
case $days in
  '' | *[!0-9]*) fail "RETENTION_DAYS must be a whole number, got '$days'" ;;
esac
[ "$days" -ge 30 ] || fail "RETENTION_DAYS must be at least 30, got '$days'"

# Anything except empty, 0 or false counts as a dry run, so a typo never deletes data.
case ${DRY_RUN:-} in
  '' | 0 | false) dry_run= ;;
  *) dry_run=1 ;;
esac

# Visitor data, purged in this order. Everything else in an Umami database is settings.
purged="event_data session_data revenue heatmap_event session_replay_saved session_replay error_event error_issue website_event session_link session"
kept="_prisma_migrations annotation api_key app_setting board error_rate_limit link pixel report segment share team team_user two_factor_auth two_factor_backup_code two_factor_otp_used two_factor_rate_limit user website"

export PGCONNECT_TIMEOUT=10
export PGOPTIONS="-c lock_timeout=30s -c statement_timeout=10min -c row_security=off ${PGOPTIONS:-}"
cutoff=
sql() { psql -XqAt -v ON_ERROR_STOP=1 -v cutoff="$cutoff" -v known="$purged $kept" -v ignored="${IGNORE_TABLES:-}"; }

# Delete nothing unless the tables are exactly the ones this version knows. A new Umami
# version may store visitor data in a new table.
diff=$(sql <<'SQL'
WITH actual AS (SELECT relname || CASE WHEN relkind = 'p' OR relhassubclass THEN ' (partitioned)' ELSE '' END AS name
                FROM pg_class WHERE relnamespace = current_schema()::regnamespace AND relkind IN ('r', 'p')),
     known AS (SELECT unnest(string_to_array(:'known', ' ')) AS name)
SELECT string_agg(note, ', ' ORDER BY note) FROM (
  SELECT 'missing ' || name AS note FROM known WHERE name NOT IN (SELECT name FROM actual)
  UNION ALL
  SELECT 'unknown ' || name FROM actual WHERE name NOT IN (SELECT name FROM known)
    AND NOT name = ANY (string_to_array(:'ignored', ' '))
) d;
SQL
)
[ -z "$diff" ] || fail "nothing deleted, unexpected tables: $diff. See 'Umami updates' in the README."

# SQL: the row t has newer data in table $1, matched by column $2.
recent() { echo "EXISTS (SELECT 1 FROM $1 a WHERE a.website_id = t.website_id AND a.$2 = t.$2 AND a.created_at >= :'cutoff')"; }

# SQL: which rows of table $1 to delete. Parents stay while they have newer data.
condition() {
  case $1 in
    session | session_link)
      printf "t.created_at < :'cutoff'"
      for child in website_event session_data revenue heatmap_event session_replay error_event session_link; do
        printf ' AND NOT %s' "$(recent $child session_id)"
      done
      ;;
    error_issue) echo "t.created_at < :'cutoff' AND NOT $(recent error_event issue_id)" ;;
    session_replay) echo "t.created_at < :'cutoff' AND NOT $(recent session_replay visit_id)" ;; # never half a recording
    session_replay_saved) echo "NOT $(recent session_replay visit_id)" ;; # bookmark of a deleted replay
    *) echo "t.created_at < :'cutoff'" ;;
  esac
}

cutoff=$(echo "SELECT now() - make_interval(days => $days);" | sql)
log "Data older than $days days (before $cutoff):"

# Counting first also proves that every query works before anything is deleted.
for table in $purged; do
  n=$(echo "SELECT count(*) FROM $table t WHERE $(condition "$table");" | sql)
  log "  $table: $n"
done
if [ -n "$dry_run" ]; then
  log "dry run, nothing deleted"
  exit 0
fi

total=0
for table in $purged; do
  while :; do
    # Small batches keep locks short.
    n=$(echo "WITH d AS (DELETE FROM $table WHERE ctid = ANY (ARRAY(
                SELECT t.ctid FROM $table t WHERE $(condition "$table") LIMIT 5000)) RETURNING 1)
              SELECT count(*) FROM d;" | sql)
    [ "$n" -gt 0 ] || break
    total=$((total + n))
  done
done
log "deleted $total rows"
