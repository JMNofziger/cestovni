# Spec: Backup protocol & v1.x sync roadmap

**Status:** Complete for v1; v1.x live-sync roadmap section retained as follow-up (deferred per [ADR 002 revisit gates](adr/002-backup-sync-layer.md#revisit-gates-explicit-not-aspirational)).
**Linear:** CES-31 (informed by [ADR 001](adr/001-backend-api-boundary.md) and [ADR 002](adr/002-backup-sync-layer.md))
**Aligned with:** [`data-model.md`](data-model.md) table list.

## Scope

- **v1:** structured data backup/restore for signed-in users — `vehicles`, `fill_ups`, `maintenance_rules`, `maintenance_events`, `settings` (list canonicalized in [`data-model.md`](data-model.md)). Photos stay local ([`photo-pipeline.md`](photo-pipeline.md)); no server photo storage.
- **v1.x (roadmap pointer only):** live multi-device sync merge rules. Not specified in this pass.

## Principles

- **Offline-first.** The local SQLite database is the source of truth for UX; the server is durable backup. Logging must never block on network.
- **App-owned contract.** Clients talk only to the endpoints below, consistent with [ADR 001 client contract rules](adr/001-backend-api-boundary.md#client-contract-rules).
- **Server authority for ordering.** All monotonic identifiers (`row_version`) originate on the server.
- **Idempotent mutations.** Any mutation can be retried safely.
- **Deployment parity.** The same protocol runs in managed and self-host modes (ADR 001).

## Transport

- HTTPS JSON over the app-owned API from ADR 001.
- Authentication: bearer JWT per [`identity-provider.md`](identity-provider.md). Sign-in is Google-only. The access token `sub` is `users.id`. `user_id` on every backed-up row is derived server-side from that token, never sent by the client. Google's subject is not that UUID.
- Error model: standard HTTP status + `{error: {code, message, retriable}}` envelope.

## Server schema (per backed-up row)

Every backed-up table carries these columns in addition to its domain columns:

| Column        | Type          | Notes                                                                                     |
|---------------|---------------|-------------------------------------------------------------------------------------------|
| `id`          | `UUID`        | Client-generated at creation time; stable across devices.                                 |
| `user_id`     | `UUID`        | Server-assigned from the auth token; RLS predicate column.                                |
| `row_version` | `BIGINT`      | Server-assigned from shared sequence `cestovni_row_version_seq`; set on insert + update.  |
| `updated_at`  | `TIMESTAMPTZ` | `DEFAULT now()`; human/debug readability; not used for ordering.                          |
| `deleted_at`  | `TIMESTAMPTZ` | `NULL` for live rows; set on soft-delete so restore stays consistent.                     |
| `mutation_id` | `UUID`        | Last client-provided idempotency key that touched the row; used for idempotent retries.   |

Ordering and cursor semantics rely on `row_version` exclusively. `updated_at` is for humans; clients must not use it to drive protocol decisions.

A single shared sequence across tables keeps a stable global "everything since cursor X" frame if needed later, and simplifies CI fixtures. Throughput implication is discussed in ADR 002 consequences.

## Client outbox (local only)

The outbox is a client-side table; it is never sent as-is to the server. Schema:

| Column         | Type          | Notes                                                                             |
|----------------|---------------|-----------------------------------------------------------------------------------|
| `id`           | `INTEGER PK`  | Local auto-increment.                                                             |
| `mutation_id`  | `TEXT` (UUID) | Generated once when the mutation is enqueued; reused on every retry.              |
| `table`        | `TEXT`        | Target table name.                                                                |
| `op`           | `TEXT`        | `insert` \| `update` \| `soft_delete`.                                            |
| `row_id`       | `TEXT` (UUID) | Target row `id`.                                                                  |
| `payload_json` | `TEXT`        | Full row payload for insert/update; null for soft_delete.                         |
| `enqueued_at`  | `TIMESTAMPTZ` | Local wall-clock; debug only.                                                     |
| `attempts`     | `INTEGER`     | Increments on each retry.                                                         |
| `last_error`   | `TEXT`        | Last error envelope for diagnostics.                                              |

- Drafts are **not** written to the outbox; only `complete` / `amended` / `soft_delete` transitions produce outbox rows (see Lifecycle below).
- Retries reuse the same `mutation_id`; the server dedupes and returns the original `row_version`.

## Endpoints (v1)

### `POST /mutations`

Batch upload of outbox entries.

Request:

```json
{
  "mutations": [
    {
      "mutation_id": "9b3...",
      "table": "fill_ups",
      "op": "insert",
      "row_id": "0d2...",
      "payload": { "vehicle_id": "…", "filled_at": "2026-04-17T12:30:00Z", "odometer_m": 12345000, "volume_uL": 42100000, "total_price_cents": 5912, "currency_code": "EUR", "is_full": true, "missed_before": false, "odometer_reset": false }
    }
  ]
}
```

Response:

```json
{
  "results": [
    {
      "mutation_id": "9b3...",
      "row_id": "0d2...",
      "row_version": 1048,
      "server_updated_at": "2026-04-17T12:34:56Z",
      "status": "applied"
    }
  ]
}
```

- Each `result.status` is `applied` (new write), `duplicate` (already applied — same `row_version` returned), or `rejected` (carries `error: {...}`).
- Partial batches are allowed: individual results may carry `{status: "rejected", error: {...}}`. Retriable errors keep the outbox row; non-retriable errors move it to the local dead-letter list (see "Dead-letter handling" below).
- All mutations in a request execute in a single transaction on the server to keep `row_version` contiguous per batch.
- **Batch size cap:** client sends at most **100 mutations per request**; server rejects larger batches with HTTP 413 and a clear error code. Client splits the outbox accordingly.
- **Request size cap:** body size ≤ **1 MiB**. A single mutation whose payload exceeds this is a programming error and moves to dead-letter.
- **Transaction semantics on partial rejection:** the server still applies the non-rejected mutations in the batch (and assigns them `row_version` values); rejections do not roll back the rest. This is an intentional trade-off for throughput; the client reconciles outcomes per `mutation_id`.

### `GET /changes?table=…&since=…&limit=…`

Paginated catch-up / restore stream.

Response:

```json
{
  "table": "fill_ups",
  "rows": [ { "id": "…", "row_version": 1042, "updated_at": "…", "deleted_at": null, "…": "…" } ],
  "next_since": 1049,
  "has_more": true
}
```

- Server returns rows with `row_version > since`, ordered ascending, capped at `limit`.
- **`limit` cap:** client may request up to **500 rows per page**; server clamps larger values to 500 (not an error — the clamp is silent but noted in response headers as `X-Limit-Clamped: true`).
- **Default `limit`:** 200 rows if the client omits the parameter.
- Clients persist `last_seen_row_version := next_since` **only after** the page commits to the local DB.
- Soft-deleted rows are included so clients can reconcile tombstones.

### `GET /restore/manifest`

Per-table metadata for UX progress + cold-start.

Response:

```json
{
  "tables": [
    { "table": "vehicles",           "row_count": 3,   "max_row_version": 1049 },
    { "table": "fill_ups",           "row_count": 812, "max_row_version": 1048 },
    { "table": "maintenance_rules",  "row_count": 12,  "max_row_version": 1040 },
    { "table": "maintenance_events", "row_count": 47,  "max_row_version": 1041 },
    { "table": "settings",           "row_count": 1,   "max_row_version": 1007 }
  ]
}
```

- Used to drive the restore progress bar and to decide when core tables are "caught up enough" for the UI to unblock.

## Ordering and retry semantics

- **Ordering:** `row_version ASC` is the only ordering contract. `updated_at` ties are possible and must not be used by clients.
- **Retries:** exponential backoff `1s → 2s → 4s → 8s → 16s → 30s` (capped) with ±20% jitter; no retry on `error.retriable = false`. Only failures where the server responded (5xx and unknown results) count toward the six; the sixth counted failure moves the row to dead-letter. Transport failures (no HTTP response, timeout, refresh network failure) and 429 back off and never dead-letter.
- **Cursor safety:** clients commit the new cursor only after durable write of the page's rows; a mid-page crash replays the same page, deduped by `(id, row_version)` on the client.
- **Clock skew:** irrelevant to protocol decisions; server-side `row_version` is the truth.
- **Rate limits (429 semantics):**
  - Server returns `429 Too Many Requests` with a `Retry-After` header (integer seconds) when the client exceeds rate/quota limits.
  - `Retry-After` is the minimum wait; clients MUST NOT retry before it elapses.
  - Clients treat 429 as `retriable: true` regardless of error body; the attempt counter increments, but the counter ceiling does NOT move 429s to dead-letter (429 is a server-side signal, not a client defect).
  - On repeated 429s for the same mutation (> 10 consecutive), the client pauses outbox draining for the duration hinted by the last `Retry-After` and surfaces a non-blocking status indicator ("Backup paused by server — will retry"). Android v1 pauses the flush worker and writes a debug log. That status string is not on screen yet.
- **HTTP status map:**
  - `2xx` — normal success path.
  - `400` — non-retriable; dead-letter.
  - `401` — access token missing, expired, or session no longer active. Refresh once via `POST /api/v1/auth/refresh`, then retry the sync call once. If refresh returns `refresh_invalid`, pause the outbox and send the person through Google sign-in again. A network failure on refresh stays retriable and does not clear the session. `401` from the sign-in routes is a failed sign-in, not an outbox pause. See [`identity-provider.md`](identity-provider.md).
  - `403` — non-retriable; dead-letter (indicates server-side RLS rejected; bug-class event).
  - `409` — non-retriable in v1 (we don't generate server-side conflicts under LWW-by-`row_version`); dead-letter and log.
  - `413` — non-retriable for the specific over-sized mutation; split batch client-side for the rest.
  - `429` — retriable; see above.
  - `5xx` — retriable with backoff.

## Fill-up lifecycle (applies to `fill_ups`; analogous patterns for other tables)

- `draft`: local-only row (e.g. user snapped a receipt but hasn't filled fields). **Never outboxed.** Draft cleanup runs with photo TTL ([`photo-pipeline.md`](photo-pipeline.md)).
- `complete`: transition triggered when required fields are saved. Enqueues one outbox row `op=insert`.
- `amended`: any subsequent edit. Enqueues an outbox row `op=update` with the full row payload (same `row_id`, new `mutation_id`).
- `soft_delete`: user removes the entry. Enqueues `op=soft_delete`; server sets `deleted_at`.

Multiple amendments queued before the first upload succeeds are **coalesced** client-side into a single `update` entry keyed by `row_id` before send, to reduce wasted writes.

## Dead-letter handling

Non-retriable failures (`400`, `403`, `409`, validation-class `4xx`) and exhausted-retry failures move the outbox row to a **local dead-letter list** — a view on `outbox` filtered by `attempts >= max_retries OR last_error.retriable = false`.

The Android client encodes that list in `outbox.last_error` with the prefix `dead-letter: `. A row is on the list when the prefix is present. That covers an immediate non-retriable HTTP status (`attempts` may be 1) and the sixth counted failure. `attempts >= 6` alone is not the filter. Retry clears the prefix and resets `attempts` to 0, keeping `mutation_id`. Discard hard-deletes the outbox row. An `insert` also writes client-only `backup_marks` so Settings can show the domain row as not backed up. The domain row stays.

### Contract

- Dead-letter rows **do not** block other outbox rows from uploading.
- The dead-letter row remains on the device until the user resolves it; it is **not** auto-discarded.
- The failing `mutation_id` is preserved so that if the server's state ever agrees with the client, retrying succeeds idempotently.

### UX hook

A Settings → Backup screen surfaces a non-intrusive indicator when `dead_letter_count > 0`:

- Shows the count and a human-readable summary of the most recent failing entry ("Fill-up on April 3 couldn't be backed up — server rejected it").
- Offers three actions: **Retry now** (re-queues with a fresh attempt counter), **Discard** (hard-deletes the outbox row and, if it was an `insert`, leaves the local row in a clearly-marked "not backed up" state), and **View details** (shows the error envelope for support).
- Emits `sync_backup_result` telemetry event with `outcome = non_retriable_error` and the `error_code` enum value (see [`telemetry-allowlist.md`](telemetry-allowlist.md)). CES-46 wires the SDK. CES-45 does not emit it. `restore_start` and `restore_result` are `debugPrint` stubs until that ticket.

### Server-side metrics

Dead-letter is a **signal** that something is wrong — either a client bug or a server-side policy problem. The server emits a metric on any non-retriable response so operators can alert on sustained rates.

## Restore flow (cold start / new device)

1. Call `GET /restore/manifest` to size the job.
2. For each core table (`vehicles`, `fill_ups`), loop `GET /changes?table=…&since=0&limit=…` until `has_more=false`.
3. Unblock the UI once `vehicles` + `fill_ups` cursors match the manifest's `max_row_version` (logging becomes usable).
4. Continue `maintenance_rules`, `maintenance_events`, `settings` in the background.
5. No snapshot checkpoints in v1; a partial restore resumes cleanly from the last committed cursor per table. The Android client stores that cursor in client-only `sync_cursors` (`table_name`, `last_row_version`, `updated_at`), in the same transaction as the page. There is no server copy of the table.

## v1.x roadmap (pointer only — TBD in this pass)

- **Field-level merge rules.** Proposed starting points: odometer `max`-wins, maintenance entries union by `id`, settings last-write-wins. To be specified before v1.x ships.
- **Push channels.** Options: long-poll on `/changes`, server-sent events, WebSocket. Decision deferred to when real-time UX requirements are set.
- **Conflict UX.** How to surface (if ever) a rejected amendment to the user. Deferred with the above.
- **Re-evaluation of managed sync runtime.** Gate defined in ADR 002 revisit gates.
- **Device-to-device import from a self-produced export ZIP** ([CES-70](https://linear.app/personal-interests-llc/issue/CES-70)) — specified in [`export-import.md`](export-import.md) (replace, not merge; no outbox enqueue; `row_version` stays `NULL`). Implementation is in `client/lib/import/` + Settings → **Import data**, **on `main`** ([PR #25](https://github.com/JMNofziger/cestovni/pull/25)). This is **not** live multi-device sync: merge rules, tombstones, and conflict UX remain unspecified and must not be inferred from replace-mode restore.

## References

- [ADR 001 — Backend / API boundary](adr/001-backend-api-boundary.md)
- [ADR 002 — Backup / sync layer](adr/002-backup-sync-layer.md)
- [Architecture overview](ARCHITECTURE.md)
- [Data model (tables referenced here)](data-model.md)
- [Photo pipeline (ephemeral, local-only)](photo-pipeline.md)
- [Telemetry allow-list (sync/backup events)](telemetry-allowlist.md)
