# Architecture

tokenflow is a self-contained OTP application composed of three supervised components under `TokenFlow.Supervisor` (`:rest_for_one`):

1. **`TokenFlow.Store`** — owns the TempoDB database (`data/db`) and write-ahead journal (`data/journal.json`).
2. **`TokenFlow.Collector`** — polls each harness reader every 5 seconds (`TOKEN_FLOW_INTERVAL`) in an isolated task and commits batches to the store.
3. **`Bandit` + `TokenFlow.Router`** — serves the JSON HTTP API. Its only request that writes anything is `POST /v1/backup`.

## Privacy and security model

Harness files contain full prompts, code, and responses. tokenflow is built to ensure conversation content never leaves the reader boundary:

- **Minimal extraction:** readers only emit `%TokenFlow.Call{}` structs containing harness name, model name, finish timestamp, the four token counts, and an optional call ID.
- **One-way ID hashing:** call IDs are never logged or returned by the API. The store hashes `(harness, id)` into a 63-bit integer to deduplicate calls across files; only per-file read positions retain the latest ID of a file.
- **Safe logs and crash reports:** `TokenFlow.CrashReport` strips function arguments and state from crash reports, Bandit protocol error logging is disabled (preventing malformed `Authorization` headers from reaching logs), and `ERL_CRASH_DUMP_BYTES=0` disables BEAM crash dumps in the container.
- **Read-only access:** the container runs as your host UID with a read-only root filesystem, `cap_drop: [ALL]`, `no-new-privileges:true`, and read-only bind mounts limited to the session directories (never parent directories containing credentials). Readers never write to harness folders.

## Readers

Each harness implements the [`TokenFlow.Reader`](../lib/token_flow/reader.ex) behaviour (`files/1` and `read/2`), returning finished calls and a JSON-safe position map.

### Claude (`TokenFlow.Readers.Claude`)

- **Default directory:** `~/.claude/projects` (recursively scans `**/*.jsonl`, including `subagents/`).
- **Source:** lines with `type: "assistant"` and `message.usage` (`input_tokens`, `cache_creation_input_tokens`, `cache_read_input_tokens`, `output_tokens`), `message.model`, `message.id`, and `timestamp`.
- **Details:**
  - Adjacent lines repeating the same `message.id` are collapsed to one call.
  - Forked sessions repeat earlier messages in a new file with the same `message.id`; cross-file deduplication in the store prevents double-counting.
  - Synthetic entries (`model: "<synthetic>"`) are ignored.
  - If a read sees assistant lines (excluding `<synthetic>`) and none contain valid usage fields, the reader reports `{:failing, :unexpected_format}` and does not advance its position. If only some of them are unusable, those are skipped and reported as `{:failing, :skipped_calls}` for an hour.

### Codex (`TokenFlow.Readers.Codex`)

- **Default directory:** `~/.codex/sessions` (recursively scans `**/*.jsonl`).
- **Source:**
  - **Current format:** `token_usage_record` lines with `payload.response_id`, `payload.model` (falling back to the latest `turn_context` model), and `payload.usage`. Because `input_tokens` includes `cached_input_tokens`, cached tokens are subtracted so nothing is double-counted.
  - **Legacy format:** for files without any `token_usage_record`, deltas between consecutive `event_msg` (`payload.type: "token_count"`) `info.total_token_usage` snapshots are used. Once a file contains a `token_usage_record`, `token_count` lines are ignored to avoid mixing sources.
- **Details:**
  - Calls from `token_usage_record` use `response_id` as their call ID; legacy `token_count` calls have no ID and are tracked by file position.
  - Format drift on expected record/token_count lines reports `{:failing, :unexpected_format}`, or `{:failing, :skipped_calls}` for an hour if only some lines are unusable.

### AGY (`TokenFlow.Readers.Agy`)

- **Default directory:** `~/.gemini/antigravity-cli/conversations` (scans `*.db` SQLite databases).
- **Source:** decodes protobuf rows in `gen_metadata` (token counts, model, response ID) and matches finish timestamps from `steps` by response ID.
- **Read-only WAL handling:**
  - Databases are opened with `mode=ro&immutable=1` so SQLite never creates `-wal` or `-shm` side files and works inside read-only mounts.
  - Because `immutable=1` does not read uncommitted WAL frames, AGY counts appear once AGY checkpoints them into the main `.db` file (typically ~30 seconds after a pause, or later during long uninterrupted runs).
  - If a file's mtime, size, or inode changes during a read (or was modified within the last 2 seconds), the read is discarded and retried on the next round without reporting an error.
- **Integrity checks:** rows without a model name are stored as `unknown`. Untimed rows wait for a subsequent timed row (or take the file's mtime after 10 minutes) and are fingerprinted in the position so rewinds never double-count them. If protobuf fields stop matching expected invariants, the reader reports `{:failing, :unexpected_format}`.

### Pi (`TokenFlow.Readers.Pi`)

- **Default directory:** `~/.pi/agent/sessions` (recursively scans `**/*.jsonl`, including the sessions of subagents).
- **Source:** entries with `usage` (`input`, `cacheWrite`, `cacheRead`, `output`): replies (`type: "message"`, role `assistant`), `compaction` and `branch_summary` summaries, and `usage` entries such as cache warming.
- **Details:**
  - The call ID is the entry's `id` with its `timestamp`, as the short `id` is unique only within a session. Forks copy both, so cross-file deduplication prevents double-counting.
  - Summaries do not name a model and are counted for the one in use.
  - Usage inside tool results is not counted, because subagents have session files of their own. A subagent that runs without one is therefore missing.
  - Entries without any tokens (errors, aborted replies) are no calls. Format drift is reported as for Claude.

### Adding a reader

To add support for another harness:

1. Implement `TokenFlow.Reader` in `lib/token_flow/readers/<harness>.ex`. If it reads all `*.jsonl` files of its folder, define `jsonl?/0` to get the quick rounds.
2. Add the harness directory setting in `TokenFlow.Config` and register it in `TokenFlow.Application`, `TokenFlow.Store` (`@harnesses`), `Dockerfile`, and `compose.yml`.

## Collection and storage

### Polling and positions

- `TokenFlow.Collector` runs one round every 5 seconds (`TOKEN_FLOW_INTERVAL`) in a separate process so status queries remain responsive during large imports.
- For harnesses with `*.jsonl` files, most rounds only check files used within the last two days and look for new ones in the project folders and recently used folders (`TokenFlow.Listing`). All files are gone through once a minute and while something fails, so an older session that is continued shows up within a minute. Files unchanged for 31 days are not read, except in the first import.
- Incomplete trailing lines in JSONL files are left for the next round.
- File positions are keyed by `<harness>/<relative-path>` (or `<harness>//<base64>` for non-UTF-8 paths), so moving the mount point or switching between source and Docker preserves progress.
- Stale positions for deleted files are pruned on startup and once per day once their newest counted call is older than 32 days (provided the harness root still exists and is non-empty).

### Crash-safe commits and TempoDB layout

- Calls are grouped by `(harness, model, 10-second UTC window)` and stored at the call's finish window, so gaps after downtime fill in accurately.
- Each commit first writes a synced `data/journal.json` containing the batch number, pending points, call ID hashes, and updated file positions, then writes the batch to TempoDB (`data/db`). On startup or after an uncertain write outcome, the latest batch number in TempoDB determines whether pending journal batches need to be replayed.
- A backup (`TokenFlow.Backup`) is made inside the store, after settling what is pending. No commit can come between the copies of TempoDB and the journal, so the two belong together.
- TempoDB measurements:
  - `usage` — 10-second points tagged with `harness` and `model`, retained for **30 days**, with an hourly rollup retained for **365 days**.
  - `seen` — 63-bit call ID hashes, retained for **32 days** (longer than the 30-day ingestion window), and for 367 days during the first import.
  - `commits` — monotonically ordered batch numbers for crash recovery.
- First startup automatically imports the last year of history from disk. Until the first round that hands over everything, TempoDB runs with a retention of 365 days, and `history` in the journal says so, so that a stop in between does not end the import. Then the store lets TempoDB write the hourly totals and opens it again with the usual 30 days. From then on TempoDB refuses older calls, so this happens only once.
