# tokenflow

tokenflow is a small, self-hosted Elixir service (one per Linux host) that reads the token counts written to disk by local coding agents (**Claude Code**, **Codex**, **AGY**, and **Pi**), stores them in [TempoDB](https://hex.pm/packages/tempo_db), and exposes live rates and historical usage over a JSON HTTP API.

It reads **only** token counts, model names, harness names, timestamps, and call IDs (stored as one-way hashes for deduplication). Conversation prompts and replies are never stored, logged, or served, and harness folders are mounted read-only.

## Features

- **Live rates and usage per harness and model** via `GET /v1/now` and `GET /v1/usage?range=...`
- **Four separate token counts**: `input`, `cache_write`, `cache_read`, and `output`
- **30 days of 10-second detail** and **1 year of hourly rollups** (auto-imports the last year on first start)
- **Crash-safe, deduplicated ingestion** across forked sessions, restarts, and downtime
- **Hardened container**: runs as your UID with a read-only root filesystem, dropped capabilities, and read-only mounts of session folders only

## Quick start with Docker Compose

Requirements: Linux (`amd64` or `arm64`), Docker with Compose, `openssl`, and `curl`.

### 1. Prepare directories, token, and `.env`

Run these commands as the user who runs your coding harnesses:

```bash
mkdir -p data secrets
chmod 700 data secrets
[ -s secrets/token ] || (umask 077; openssl rand -hex 32 > secrets/token)
[ -e .env ] || printf 'TOKEN_FLOW_UID=%s\nTOKEN_FLOW_GID=%s\n' "$(id -u)" "$(id -g)" > .env
```

### 2. Create `compose.yml`

Save the following as `compose.yml` (or use the [`compose.yml`](compose.yml) included in this repository, which also adds `build: .` as a local fallback):

```yaml
services:
  token_flow:
    # Tracks main; pin a release version with e.g. :0.1.0
    image: ghcr.io/c2bw/tokenflow:main
    restart: unless-stopped
    # Run as your UID/GID so the container can read your harness session folders.
    user: "${TOKEN_FLOW_UID:?Set TOKEN_FLOW_UID in .env}:${TOKEN_FLOW_GID:?Set TOKEN_FLOW_GID in .env}"
    ports:
      - "${TOKEN_FLOW_ADDRESS:-127.0.0.1}:4100:4100"
    environment:
      TOKEN_FLOW_TOKEN_FILE: /run/secrets/token
      TOKEN_FLOW_INTERVAL: ${TOKEN_FLOW_INTERVAL:-5}
    secrets:
      - token
    volumes:
      - type: bind
        source: ./data
        target: /data
        bind:
          create_host_path: false
      # Mount only the session folders (read-only), never their parent directories.
      # Remove any entry below for a harness you do not have installed.
      - type: bind
        source: ${TOKEN_FLOW_CLAUDE_HOST_DIR:-${HOME}/.claude/projects}
        target: /harness/claude
        read_only: true
        bind:
          create_host_path: false
      - type: bind
        source: ${TOKEN_FLOW_CODEX_HOST_DIR:-${HOME}/.codex/sessions}
        target: /harness/codex
        read_only: true
        bind:
          create_host_path: false
      - type: bind
        source: ${TOKEN_FLOW_AGY_HOST_DIR:-${HOME}/.gemini/antigravity-cli/conversations}
        target: /harness/agy
        read_only: true
        bind:
          create_host_path: false
      - type: bind
        source: ${TOKEN_FLOW_PI_HOST_DIR:-${HOME}/.pi/agent/sessions}
        target: /harness/pi
        read_only: true
        bind:
          create_host_path: false
    read_only: true
    tmpfs:
      - /tmp:noexec,nosuid,size=64m
    security_opt:
      - no-new-privileges:true
    cap_drop:
      - ALL

secrets:
  token:
    file: ./secrets/token
```

> [!NOTE]
> Docker Compose will not start if a bind-mount source path does not exist. Remove the volume entry for any harness that is not installed, or point it to a custom location via `TOKEN_FLOW_CLAUDE_HOST_DIR`, `TOKEN_FLOW_CODEX_HOST_DIR`, `TOKEN_FLOW_AGY_HOST_DIR`, or `TOKEN_FLOW_PI_HOST_DIR` in `.env`.

### 3. Start and verify

```bash
docker compose up -d
```

Check health and query live rates:

```bash
curl http://127.0.0.1:4100/health
printf 'Authorization: Bearer %s' "$(cat secrets/token)" |
  curl -H @- http://127.0.0.1:4100/v1/now
```

### Updating

```bash
docker compose pull && docker compose up -d
```

If you build locally from a git checkout:

```bash
docker compose up -d --build
```

## Reaching tokenflow from another host

By default, port `4100` is bound to `127.0.0.1` only.

> [!WARNING]
> tokenflow serves plain HTTP. Without HTTPS, your bearer token and usage data travel unencrypted. Prefer keeping it on `127.0.0.1` behind a TLS-terminating reverse proxy.

Example with [Caddy](https://caddyserver.com) on the same host:

```caddyfile
tokens.example.com {
    reverse_proxy 127.0.0.1:4100
}
```

If you expose it directly on a trusted private network (for example a WireGuard or Tailscale interface), set `TOKEN_FLOW_ADDRESS` in `.env` and run `docker compose up -d`:

```dotenv
TOKEN_FLOW_ADDRESS=192.168.1.10
```

Keep in mind that Docker's published ports bypass host firewalls such as `ufw`.

## What is counted

Each finished model call records four separate counts:

| Count | Meaning |
|---|---|
| `input` | Input tokens neither read from nor written to a cache |
| `cache_write` | Input tokens written to a cache |
| `cache_read` | Input tokens read from a cache |
| `output` | Output tokens, including reasoning |

New input is `input + cache_write` (reported as `input` in `/v1/now` rates). Cache reads are kept separate.

- Harness folders are polled every 5 seconds (`TOKEN_FLOW_INTERVAL`); harnesses record counts when a call finishes. A session that was idle for more than two days can take up to a minute to show up.
- **AGY lag:** AGY writes to SQLite in WAL mode and tokenflow opens it read-only without touching WAL files, so AGY counts typically appear ~30 seconds after a pause (or later during long unbroken runs). Calls are still stored at their actual finish time, so the history is right, but the live rates of `/v1/now` show them when they arrive.
- **Retention:** First start imports the last year from disk, as far as the harnesses still have it, while the API stays responsive (`importing: true` until done). 10-second detail is kept for 30 days and hourly totals for 1 year. This happens once: calls that turn up later, as after adding a harness, count only if they are at most 30 days old. Data from a version that imported 30 days can be [imported again](docs/operations.md#importing-again).

## Configuration

### Application environment variables

Empty values count as unset. tokenflow refuses to start if a setting is invalid.

| Variable | Default | Meaning |
|---|---|---|
| `TOKEN_FLOW_TOKEN` | — | Bearer token (at least 32 characters); mutually exclusive with `TOKEN_FLOW_TOKEN_FILE` |
| `TOKEN_FLOW_TOKEN_FILE` | — | Path to file containing the bearer token |
| `TOKEN_FLOW_DATA_DIR` | `./data` | Data directory (`db/` and `journal.json`) |
| `TOKEN_FLOW_BIND` | `127.0.0.1` | IPv4 or IPv6 bind address (`0.0.0.0` inside the container) |
| `TOKEN_FLOW_PORT` | `4100` | Listen port (`1`–`65535`) |
| `TOKEN_FLOW_INTERVAL` | `5` | Seconds between two looks at the harness folders (`1`–`30`) |
| `TOKEN_FLOW_CLAUDE_DIR` | `~/.claude/projects` | Claude Code projects folder |
| `TOKEN_FLOW_CODEX_DIR` | `~/.codex/sessions` | Codex sessions folder |
| `TOKEN_FLOW_AGY_DIR` | `~/.gemini/antigravity-cli/conversations` | AGY conversations folder |
| `TOKEN_FLOW_PI_DIR` | `~/.pi/agent/sessions` | Pi sessions folder |

### Docker Compose `.env` variables

| Variable | Default | Meaning |
|---|---|---|
| `TOKEN_FLOW_UID` | *(required)* | Host user ID for reading harness folders and owning `./data` |
| `TOKEN_FLOW_GID` | *(required)* | Host group ID |
| `TOKEN_FLOW_ADDRESS` | `127.0.0.1` | Host IP to publish port `4100` on |
| `TOKEN_FLOW_INTERVAL` | `5` | Seconds between two looks at the harness folders (`1`–`30`) |
| `TOKEN_FLOW_CLAUDE_HOST_DIR` | `${HOME}/.claude/projects` | Host path mounted to `/harness/claude` |
| `TOKEN_FLOW_CODEX_HOST_DIR` | `${HOME}/.codex/sessions` | Host path mounted to `/harness/codex` |
| `TOKEN_FLOW_AGY_HOST_DIR` | `${HOME}/.gemini/antigravity-cli/conversations` | Host path mounted to `/harness/agy` |
| `TOKEN_FLOW_PI_HOST_DIR` | `${HOME}/.pi/agent/sessions` | Host path mounted to `/harness/pi` |

## API overview

All replies are JSON. Every `/v1` route requires `Authorization: Bearer <token>`.

- `GET /health` — `{"status":"ok"}`, or `503` when new counts cannot be stored; no auth required
- `GET /v1/now` — current per-harness token rates (last 30 seconds), reader/store health, and `importing` flag
- `GET /v1/usage?range=<range>` — totals per harness and per model, and time-series bars, for `5m`, `30m`, `1h`, `6h`, `24h`, `7d`, `30d`, or `1y`
- `POST /v1/backup` — makes a backup in `data/backups` while the service runs (see [Operations](docs/operations.md#backup-and-restore))

See [docs/api.md](docs/api.md) for full schemas, examples, status codes, and error responses.

## Running from source

Requirements: Elixir 1.18+, `flock` (`util-linux`), and Linux (`x86_64` or `arm64`). Native dependencies are downloaded precompiled.

```bash
mix deps.get
mkdir -p secrets
[ -s secrets/token ] || (umask 077; openssl rand -hex 32 > secrets/token)
TOKEN_FLOW_TOKEN_FILE=secrets/token mix run --no-halt
```

Run the test suite:

```bash
mix test
```

## Documentation

- [HTTP API Reference](docs/api.md) — endpoints, response schemas, ranges, statuses, and errors
- [Operations Guide](docs/operations.md) — token rotation, backups, startup errors, clock jumps, and releasing
- [Architecture](docs/architecture.md) — privacy model, harness readers, and crash-safe storage

## License

[MIT](LICENSE)
