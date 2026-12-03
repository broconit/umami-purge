# umami-purge

Deletes [Umami](https://github.com/umami-software/umami) analytics data older than a retention period you choose.

Self-hosted Umami keeps everything forever, and automatic deletion is [not planned](https://github.com/umami-software/umami/issues/4840) for its core. This is a small container that runs next to the official Umami image and cleans the database once a day. It is one shell script using `psql`.

PostgreSQL only. Made for Umami 3.5. Not affiliated with the Umami project.

## Usage

Deleted data cannot be restored. Make a backup and start with `DRY_RUN`.

Add this to the `docker-compose.yml` that runs Umami:

```yaml
  umami-purge:
    image: ghcr.io/broconit/umami-purge:1.0.0
    restart: unless-stopped
    environment:
      PGHOST: db
      PGUSER: umami
      PGPASSWORD: umami
      PGDATABASE: umami
      RETENTION_DAYS: 365
      DRY_RUN: 1 # only count and log, remove this line to delete
    depends_on:
      db:
        condition: service_healthy
```

`docker compose logs umami-purge` shows how many rows each table would lose. A real run deletes by the same conditions.

To use your own cron instead, run the container with the argument `once`.

| Variable | Meaning |
|---|---|
| `RETENTION_DAYS` | Required. Data older than this many days is deleted. Minimum 30. |
| `DRY_RUN` | Any value except empty, `0` or `false` only counts and logs. |
| `IGNORE_TABLES` | Space-separated tables the check for unknown tables should accept. |
| `PGHOST`, `PGPORT`, `PGUSER`, `PGPASSWORD`, `PGDATABASE` | Standard PostgreSQL connection variables. |

## What it deletes

Events, event data, session data, revenue, heatmaps, replays and errors older than the retention period. A session stays while it has any newer data. Saved replays are deleted together with their recording. Websites, users, teams, reports and other settings stay.

- Rows without a timestamp are never deleted. Umami always writes one, imported data may not have it.
- Umami keeps running during the purge. If an old session or error issue is deleted at the very moment it becomes active again after the whole retention period, the new entry can lose its details.

## Umami updates

A new Umami version may store visitor data in a new table. If the tables are not exactly the ones this version knows, the script deletes nothing, logs the difference, and the container turns unhealthy. Update umami-purge, or put a new table that holds no visitor data in `IGNORE_TABLES`.

## Tests

`test.sh` creates the schema from Umami's own migrations in an empty PostgreSQL database and checks the result of real runs.

## License

MIT
