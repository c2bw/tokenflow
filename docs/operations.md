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

If `docker compose ps` shows the container restarting repeatedly, inspect `docker compose logs token_flow`. tokenflow refuses to start rather than double-count calls or silently continue with partial history.

| Log message | Meaning | Recovery |
|---|---|---|
| `:damaged_journal` | `data/journal.json` cannot be decoded or is from an incompatible version | [Restore a backup](#restore) |
| `:outdated_journal` | `data/journal.json` is missing or older than `data/db` | [Restore a backup](#restore) |
| `:missing_database` | `data/db` is missing or empty, but the journal records prior batches | Restore `data/db` if it was moved, otherwise [restore a backup](#restore) |
| `:outdated_database` | `data/db` is older than `data/journal.json` | [Restore a backup](#restore) |
| `token_flow cannot start: ...` | A configuration variable is missing or invalid (the message names the variable, never its value) | Fix the setting (see [README](../README.md#configuration)) |
| `:eacces` | The `data` folder is not writable by the container UID | Fix directory ownership or `TOKEN_FLOW_UID` / `TOKEN_FLOW_GID` |
| `:enospc` | The disk is full | Free disk space and restart |

> [!IMPORTANT]
> `data/journal.json` and `data/db` belong together. Never delete or restore only one of them.

## Troubleshooting a running service

`docker compose ps` shows the container as `unhealthy` when new counts cannot be stored, for example because the disk is full. The reason is in `docker compose logs token_flow` and in `store` of [`/v1/now`](api.md#get-v1now). Docker does not restart an unhealthy container by itself, and that is not needed: counting goes on once the cause is gone.

If a reader reports `skipped_calls`, the harness has probably changed its file format. The skipped calls stay missing, so update tokenflow.

## Backup and restore

A backup can be made while the service runs. Do not copy `data/db` and `data/journal.json` of a running service by hand, as they would not belong together.

### Backup

```bash
printf 'Authorization: Bearer %s' "$(cat secrets/token)" |
  curl -fsS -X POST -H @- http://127.0.0.1:4100/v1/backup
```

The reply has the name of the backup, such as `{"backup":"2026-12-28T123456Z"}`. It is the folder `data/backups/2026-12-28T123456Z`, which is complete and never changed again. Copy it to another disk, as one on the same disk does not help when that disk fails:

```bash
cp -a data/backups/2026-12-28T123456Z /mnt/backups/
```

- tokenflow does not delete old backups. Delete those that you no longer need. Each is a full copy, about as large as `data/db`.
- While a backup is made, new counts wait, and `/v1/now` and `/v1/usage` can reply `503` if it takes longer than 5 seconds.
- A folder whose name ends in `.partial` is left from a crash during a backup and can be deleted.
- If it fails, the log has the kind of the failure, such as `Backup failed: enospc`.

### Restore

Stop the service, move the present data aside, and restore a backup in `data/backups` by its name (copy it back there first if needed):

```bash
docker compose stop
mkdir data-broken
mv data/db data/journal.json data-broken/
docker compose run --rm token_flow eval 'TokenFlow.Backup.restore!("2026-12-28T123456Z")'
docker compose up -d
```

If `db` or `journal.json` is missing already, move only the other one. The restore checks every file, refuses to replace data that is there, and leaves the backup as it is. If it was interrupted, move what it left in `data/db` aside and repeat it.

When running from source, use `mix run --no-start -e 'TokenFlow.Backup.restore!("...")'` with the same settings as for the service.

A copy of the whole `data` directory that was made while the service was stopped is a backup too, and is restored by putting it back in place of `data`.

After a restore, calls made since the backup are re-read from the harness files on disk and counted once. This catches up at most 30 days back, limited to whatever files the harnesses still keep. Usage older than 30 days that occurred after the backup cannot be recovered.

### Importing again

If `data/` is unrecoverable and you have no backup, or it is from a version that imported only 30 days, stop the service, move the contents of `data/` aside, and start it again:

```bash
docker compose stop
mv data data-broken
mkdir -m 700 data
docker compose up -d
```

tokenflow will import the last year from the harness files on disk. **Usage whose files the harnesses have deleted is lost.** Claude Code, for example, deletes sessions after 30 days by default. Keep `data-broken` until you have compared the numbers, as it can be put back.

All harness folders should be mounted and readable before this start: the import ends with the first complete round, and what cannot be read by then counts later only for the last 30 days.

## System clock jumps

If the host clock was temporarily set far ahead, no call is double-counted, but some calls may be dropped:

- Every minute (and on open), TempoDB expires data older than 30 days relative to the current clock and rejects points older than that watermark even after the clock is corrected.
- **Clock ahead by less than 30 days:** new calls are counted normally once the clock is corrected, but late-arriving calls (for example after downtime) older than the shifted 30-day watermark are dropped.
- **Clock ahead by more than 30 days:** all calls may be dropped until real time reaches `(wrong clock time - 30 days)`.

After a clock correction, dropped items are logged:

- `Dropped N calls that may have been counted before` — count of individual model calls whose deduplication hashes may have expired.
- `Dropped N points that are too old for TempoDB` — count of aggregated 10-second `(harness, model)` points rejected by TempoDB (each point may combine multiple calls).
- Calls already older than 30 days relative to the current clock when read are silently dropped, or older than a year during the first import.

If drops continue after fixing the host clock, restart the service first (`docker compose restart`). If TempoDB has not yet deleted expired segment files on disk, restarting clears the shifted watermark immediately. Otherwise, normal ingestion resumes automatically once real time passes the watermark. Do not wipe `data/` to work around this, as doing so destroys the 1-year hourly history.

## Publishing container images

[`.github/workflows/release-container.yml`](../.github/workflows/release-container.yml) builds, verifies, and publishes multi-arch (`linux/amd64`, `linux/arm64`) images to GHCR after the full CI suite passes:

- **Push to `main` (or manual dispatch on `main`):** publishes `ghcr.io/c2bw/tokenflow:sha-<commit>` and updates `ghcr.io/c2bw/tokenflow:main`.
- **Push of a version tag `v<version>` (for example `v0.1.0` matching `version` in [`mix.exs`](../mix.exs)):** publishes `ghcr.io/c2bw/tokenflow:sha-<commit>` and `ghcr.io/c2bw/tokenflow:<version>`, and updates `ghcr.io/c2bw/tokenflow:main` when it is the highest semantic version.

> [!NOTE]
> A newly published GHCR package is private by default until its visibility is set to public in the GitHub package settings.
