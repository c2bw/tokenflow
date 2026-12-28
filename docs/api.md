# HTTP API

All responses are JSON (`content-type: application/json`) with `cache-control: no-store`.

## Authentication

Every endpoint under `/v1` requires a bearer token:

```http
Authorization: Bearer <token>
```

- The scheme (`Bearer`) is matched case-insensitively.
- Tokens are compared in constant time via their SHA-256 hash and are never logged.
- Missing or invalid tokens return `401 Unauthorized` with `www-authenticate: Bearer` before any other path or method check.

`GET /health` does not require authentication.

## Endpoints

### `GET /health`

Says whether the service runs and can store new counts. It responds immediately even during a long initial import, and a failing harness reader does not affect it.

**Response (`200 OK`)**

```json
{
  "status": "ok"
}
```

**Response (`503 Service Unavailable`)** — new counts could not be stored in the last round, for example because the disk is full. `store` in `/v1/now` has the reason:

```json
{
  "status": "failing"
}
```

### `GET /v1/now`

Returns current token rates (tokens per second over the last 30 seconds) per harness, along with reader, store, and import status.

- `rates.<harness>.input` includes both plain input and cache writes (`input + cache_write`).
- `rates.<harness>.output` includes output and reasoning tokens.
- A call counts for 30 seconds from the moment it has been read (see `TOKEN_FLOW_INTERVAL`). Calls more than 5 minutes old by then, as in an import, are left out.
- Harnesses only record counts when a call finishes, so the rates jump with each call and are zero during a long one.
- AGY's counts arrive late and many at once, so its rates come after a pause and as a peak.
- After a restart, the rates begin with the calls read from then on, which can include those of the last 5 minutes at once.

**Response (`200 OK`)**

```json
{
  "at": 1766936400,
  "rates": {
    "claude": { "input": 142.5, "output": 18.2 },
    "codex": { "input": 0.0, "output": 0.0 },
    "agy": { "input": 0.0, "output": 0.0 },
    "pi": { "input": 0.0, "output": 0.0 }
  },
  "readers": {
    "claude": { "state": "ok" },
    "codex": { "state": "ok" },
    "agy": { "state": "not_found" },
    "pi": { "state": "not_found" }
  },
  "store": { "state": "ok" },
  "importing": false
}
```

| Field | Type | Description |
|---|---|---|
| `at` | integer | Current server time in Unix seconds |
| `rates` | object | Per-harness rates (`claude`, `codex`, `agy`, `pi`) with `input` and `output` in tokens/second |
| `readers` | object | Status of each harness reader (see [Status fields](#status-fields)) |
| `store` | object | Status of the storage backend (see [Status fields](#status-fields)) |
| `importing` | boolean | `true` until the first collection round after startup completes |

### `GET /v1/usage?range=<range>`

Returns aggregated token counts, also per model, and time-bucketed bars for the requested range.

#### Supported ranges

Windows are aligned to UTC. The newest bar may still be filling.

| `range` | `bar_seconds` | Bars | Resolution source |
|---|---:|---:|---|
| `5m` | `10` (10 s) | 30 | 10-second detail (kept 30 days) |
| `30m` | `60` (1 min) | 30 | 10-second detail |
| `1h` | `120` (2 min) | 30 | 10-second detail |
| `6h` | `600` (10 min) | 36 | 10-second detail |
| `24h` | `3600` (1 h) | 24 | 10-second detail / hourly rollup |
| `7d` | `21600` (6 h) | 28 | Hourly rollup (kept 365 days) |
| `30d` | `86400` (1 day) | 30 | Hourly rollup |
| `1y` | `604800` (1 week) | 52 | Hourly rollup |

**Response (`200 OK`)**

```json
{
  "range": "1h",
  "from": 1766932800,
  "to": 1766936400,
  "bar_seconds": 120,
  "totals": {
    "claude": { "input": 1200, "cache_write": 45000, "cache_read": 320000, "output": 8400 },
    "codex": { "input": 0, "cache_write": 0, "cache_read": 0, "output": 0 },
    "agy": { "input": 0, "cache_write": 0, "cache_read": 0, "output": 0 },
    "pi": { "input": 0, "cache_write": 0, "cache_read": 0, "output": 0 }
  },
  "models": {
    "claude": [
      { "model": "claude-opus-5-6", "input": 1100, "cache_write": 41000, "cache_read": 300000, "output": 8000 },
      { "model": "claude-haiku-5-5", "input": 100, "cache_write": 4000, "cache_read": 20000, "output": 400 }
    ],
    "codex": [],
    "agy": [],
    "pi": []
  },
  "bars": [
    {
      "start": 1766932800,
      "harnesses": {
        "claude": { "input": 60, "cache_write": 120, "cache_read": 7, "output": 30 },
        "codex": { "input": 0, "cache_write": 0, "cache_read": 0, "output": 0 },
        "agy": { "input": 0, "cache_write": 0, "cache_read": 0, "output": 0 },
        "pi": { "input": 0, "cache_write": 0, "cache_read": 0, "output": 0 }
      },
      "models": {
        "claude": [
          { "model": "claude-opus-5-6", "input": 60, "cache_write": 120, "cache_read": 7, "output": 30 }
        ],
        "codex": [],
        "agy": [],
        "pi": []
      }
    }
  ],
  "readers": {
    "claude": { "state": "ok" },
    "codex": { "state": "ok" },
    "agy": { "state": "not_found" },
    "pi": { "state": "not_found" }
  },
  "store": { "state": "ok" },
  "importing": false
}
```

| Field | Type | Description |
|---|---|---|
| `range` | string | Requested range name |
| `from` | integer | Start of the first bar in Unix seconds (inclusive) |
| `to` | integer | End of the last bar in Unix seconds (exclusive) |
| `bar_seconds` | integer | Width of each bar in seconds |
| `totals` | object | Sum of `input`, `cache_write`, `cache_read`, `output` per harness across `[from, to)` |
| `models` | object | Per harness, the models used in `[from, to)` with the same four counts, ordered by `input + cache_write + output`, largest first. They add up to `totals`. A call whose model is not known counts as `unknown` |
| `bars` | array | Ordered list of `{start, harnesses, models}` buckets covering `[from, to)`. `models` has the same form as the one of the whole range |
| `readers` | object | Status of each harness reader |
| `store` | object | Status of the storage backend |
| `importing` | boolean | `true` until the first collection round after startup completes |

### `POST /v1/backup`

Makes a backup in the folder `backups/` of the data directory, and replies once it is complete, however long that takes. See [Backup and restore](operations.md#backup-and-restore).

**Response (`201 Created`)**

```json
{
  "backup": "2026-12-28T123456Z"
}
```

`backup` is the name of the new folder, the time in UTC.

## Status fields

### `readers`

Each harness (`claude`, `codex`, `agy`, `pi`) reports one of:

- `{"state": "ok"}` — the folder exists and was read cleanly in the last round, with no calls skipped within the last hour.
- `{"state": "not_found"}` — the configured folder does not exist.
- `{"state": "failing", "reason": "<reason>"}` — one or more files could not be read in the last round, or calls were skipped. Common reasons include:
  - `unexpected_format` — the harness wrote data in a structure this version of tokenflow does not recognize.
  - `skipped_calls` — some calls could not be understood and are missing in the counts, while others in the same read were fine. Reported for an hour after the last one.
  - `eacces` — permission denied reading the folder or a file.
  - `crashed` — an unexpected fault in the reader process.

### `store`

- `{"state": "ok"}` — the last collection round committed cleanly.
- `{"state": "failing", "reason": "<reason>"}` — new counts could not be committed in the last round (for example, `enospc` for a full disk or `crashed` if the store did not answer or the round died). Pending counts are retained or re-read on later rounds so nothing is lost, though reported numbers may lag until storage recovers.

### `importing`

`true` until the first collection round after startup finishes. While `importing` is `true`, older calls, on the first start those of the last year, may still be loading.

## Errors

Error responses have the shape `{"error": "<code>"}`:

| HTTP status | Error code | Meaning |
|---:|---|---|
| `400` | `unknown_range` | Missing or unsupported `range` query parameter |
| `401` | `unauthorized` | Missing or invalid bearer token |
| `404` | `not_found` | Unknown route |
| `405` | `method_not_allowed` | HTTP method other than `GET`, or other than `POST` for `/v1/backup` (the `allow` header has the right one) |
| `409` | `backup_exists` | There is a backup of this second already |
| `500` | `internal` | Unexpected internal error (no request or file details are returned or logged) |
| `503` | `unavailable` | Store or collector failed, stopped, or timed out (5-second request budget, except for backups), or a backup failed |
