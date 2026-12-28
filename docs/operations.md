# Operations

## Rotating the access token

Update `secrets/token` (at least 32 characters) and recreate the container so it reloads the secret:

```bash
(umask 077; openssl rand -hex 32 > secrets/token)
docker compose up -d --force-recreate
```

## Harness folder changes

Docker bind mounts track the directory inode that existed when the container started:

- **Installing a harness later:** add its bind mount back to `compose.yml` and run `docker compose up -d`. Until then, its reader reports `not_found`.
- **Deleting, moving, or recreating a harness folder:** run `docker compose restart`. Until then, the container continues watching the old unlinked directory and the reader may report `ok` while counting nothing.

## Troubleshooting startup failures

If `docker compose ps` shows the container restarting repeatedly, inspect `docker compose logs token_flow`. `token_flow` refuses to start rather than double-count calls or silently continue with partial history.

| Log message | Meaning | Recovery |
|---|---|---|
| `:damaged_journal` | `data/journal.json` cannot be decoded or is from an incompatible version | Restore a backup of the whole `data` directory |
| `:outdated_journal` | `data/journal.json` is missing or older than `data/db` | Restore a backup of the whole `data` directory |
| `:missing_database` | `data/db` is missing or empty, but the journal records prior batches | Restore `data/db` if it was moved, otherwise restore a full backup |
| `:outdated_database` | `data/db` is older than `data/journal.json` | Restore a backup of the whole `data` directory |
| `token_flow cannot start: ...` | A configuration variable is missing or invalid (the message names the variable, never its value) | Fix the setting (see [README](../README.md#configuration)) |
| `:eacces` | The `data` folder is not writable by the container UID | Fix directory ownership or `TOKEN_FLOW_UID` / `TOKEN_FLOW_GID` |
| `:enospc` | The disk is full | Free disk space and restart |

> [!IMPORTANT]
> `data/journal.json` and `data/db` belong together. Never delete or restore only one of them.

## Backup and restore

Always stop the service before copying `data/` so `journal.json` and `db/` are captured consistently.

### Backup

```bash
docker compose stop
cp -a data "data-backup-$(date +%F)"
docker compose start
```

### Restore

```bash
docker compose stop
mv data data-broken
cp -a data-backup-2026-12-28 data
docker compose up -d
```

After a restore, calls made since the backup are re-read from the harness files on disk and counted once. This catches up at most 30 days back, limited to whatever files the harnesses still keep. Usage older than 30 days that occurred after the backup cannot be recovered.

### Resetting without a backup (last resort)

If `data/` is unrecoverable and you have no backup, stop the service, move the contents of `data/` aside, and start it again:

```bash
docker compose stop
mv data data-broken
mkdir -m 700 data
docker compose up -d
```

`token_flow` will re-import the last 30 days from the harness files on disk. **Hourly totals older than 30 days are lost.**

## System clock jumps

If the host clock was temporarily set far ahead, no call is double-counted, but some calls may be dropped:

- Every minute (and on open), TempoDB expires data older than 30 days relative to the current clock and rejects points older than that watermark even after the clock is corrected.
- **Clock ahead by less than 30 days:** new calls are counted normally once the clock is corrected, but late-arriving calls (for example after downtime) older than the shifted 30-day watermark are dropped.
- **Clock ahead by more than 30 days:** all calls may be dropped until real time reaches `(wrong clock time - 30 days)`.

After a clock correction, dropped items are logged:

- `Dropped N calls that may have been counted before` — count of individual model calls whose deduplication hashes may have expired.
- `Dropped N points that are too old for TempoDB` — count of aggregated 10-second `(harness, model)` points rejected by TempoDB (each point may combine multiple calls).
- Calls already older than 30 days relative to the current clock when read are silently dropped.

If drops continue after fixing the host clock, restart the service first (`docker compose restart`). If TempoDB has not yet deleted expired segment files on disk, restarting clears the shifted watermark immediately. Otherwise, normal ingestion resumes automatically once real time passes the watermark. Do not wipe `data/` to work around this, as doing so destroys the 1-year hourly history.

## Publishing container images

[`.github/workflows/release-container.yml`](../.github/workflows/release-container.yml) builds, verifies, and publishes multi-arch (`linux/amd64`, `linux/arm64`) images to GHCR after the full CI suite passes:

- **Push to `main` (or manual dispatch on `main`):** publishes `ghcr.io/<owner>/token_flow:sha-<commit>` and updates `ghcr.io/<owner>/token_flow:main`.
- **Push of a version tag `v<version>` (for example `v0.1.0` matching `version` in [`mix.exs`](../mix.exs)):** publishes `ghcr.io/<owner>/token_flow:sha-<commit>` and `ghcr.io/<owner>/token_flow:<version>`, and updates `ghcr.io/<owner>/token_flow:main` when it is the highest semantic version.

> [!NOTE]
> A newly published GHCR package is private by default until its visibility is set to public in the GitHub package settings.
