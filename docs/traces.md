# Traces architecture and rollout

## Vertical slice

Agents stream their session transcripts. At the end of every turn, a harness hook (Claude Code `Stop`/`SubagentStop`/`SessionEnd`, Codex `Stop`/`SubagentStop`) or the pi extension (`agent_settled`, `session_shutdown`) starts the local uploader, `traces.ts`, in the background. The uploader reads the harness's session JSONL from its saved byte cursor and sends only the new complete lines to `POST /api/ingest`. Each request carries the client context (harness, harness version, uploader version, host, platform) and the session (ID, stream, cwd). Every line becomes one trace whose `raw` is the parsed line, unchanged. Its ID is `<harness>:<stream>:<key>`. The stream is the session ID, or `<session>/<stream>` for a secondary transcript such as a Claude Code subagent's, where the key is the harness's own entry ID (Claude `uuid`, Codex `ordinal`, pi `id`) or else `@<byte offset>`. Re-sending a slice is therefore a no-op, and the first payload wins. `event` is the entry `type` (refined by the Codex payload type or the pi message role), and the summary lists the tool names called. The `sessions` table (migration `0003`) records each session's provenance and entry count, and MCP `list_sessions` returns it.

The older single-event route, `POST /api/events`, still accepts envelopes from any Access-authenticated caller. `GET /api/events?q=<session-id-or-tool>` and stateless MCP `search_traces` return recent matching records (100 maximum). The remote MCP endpoint is `POST /mcp` **on the API Worker URL**, not the Website URL.

## Access and uploader credentials

All read paths and all MCP methods require a Cloudflare Access identity, including direct workers.dev access. The single-tenant Access application admits members of the Cloudflare account, signed in with the Cloudflare login, and, optionally, a provisioned Access service token. The API Worker advertises managed OAuth with dynamic client registration for MCP clients. Registered clients may redirect to any localhost or loopback URI, which covers local CLIs and local Executor. Hosted clients need their exact callback listed in `oauthRedirectUris` in `src/platform/cloudflare/api.ts`. Hosted Executor's `https://executor.sh/api/oauth/callback` is built in. Add others, such as a self-hosted Executor's `<origin>/oauth/callback`, as comma-separated `TRACES_OAUTH_REDIRECT_URIS` at deploy. Otherwise sign-in fails with `invalid_request: Redirect URI not allowed by application configuration`.

Hooks are noninteractive, so they don't use Access. The owner signs in to the MCP server and calls `create_uploader`. It returns a single-use claim code that expires in 10 minutes. The local uploader exchanges the code at public `POST /api/uploaders/claim` for a bearer token and stores it in `~/.traces/config.json` with mode 0600. That way the long-lived token never appears in the model's context or transcript. D1 stores only SHA-256 digests of codes and tokens. The claim is a single `UPDATE … RETURNING`, so a code can't be claimed twice.

A token authenticates `POST /api/ingest` only. It appends traces for its owner and can't read anything. `list_uploaders` shows each uploader's claim and last use, and `revoke_uploader` disables a token immediately. Uploads go to the Website origin: its service-binding forwarding carries no Access identity, so the token is the only credential there. The API Worker URL stays entirely behind Access.

Access admits members of the Cloudflare account the stack deploys to, signed in with the Cloudflare login; the account is read from that login at deploy time. `TRACES_ACCESS_SERVICE_TOKEN_ID` is needed only for other noninteractive Access clients.

## Public hostname

Production serves everything from `https://traces.just-be.dev`. The `mise run deploy` task sets `TRACES_DOMAIN`, and `src/platform/cloudflare/domain.ts` turns them into routing:

- **Website.** It has a custom domain for DNS and TLS, plus a `traces.just-be.dev/*` route. The route is required because the zone has a `*.just-be.dev/*` wildcard route, and routes take precedence over custom domains.
- **API Worker.** It gets more specific routes: `/mcp*`, `/api/events*`, and `/.well-known/*` (`accessPaths` in `domain.ts`; `domain.test.ts` checks every private route is listed). These routes outrank the Website's, and Worker-level Access covers every route the API Worker has, so these paths sign in through Access OAuth. The MCP URL is `https://traces.just-be.dev/mcp`.
- **Everything else** goes through the Website's service binding without an Access identity. That covers `/`, `/install*`, `/api/ingest`, `/api/uploaders/claim`, `/api/health`, and `/api/stats`.

Both workers.dev URLs stay enabled. Without `TRACES_DOMAIN` (as in `alchemy dev`), neither Worker gets routes or domains.

## Personal site mount

The landing page also appears at `https://just-be.dev/traces`. The personal site ([just-be-dev/just-be.dev](https://github.com/just-be-dev/just-be.dev)) runs a microfrontend router (`services/router` there) that owns `just-be.dev/*`. It forwards `/traces/*` to the prod Website Worker over a service binding, with the mount stripped. Both sites still deploy separately, and the router names the Website by its Alchemy-generated Worker name.

The router prefixes root-relative URLs in the Website's HTML, CSS, redirects, and cookies, and sets `x-forwarded-prefix: /traces`. It also injects the personal site's header at the top of `<body>`. The header is a declarative shadow root with an external same-origin script, so it fits the CSP in `public/_headers`. It uses the bold IBM Plex Mono weight that `src/ui/entry.ts` loads, and its skip link targets the landing page's `#main-content`. The landing page renders no header or nav of its own, so the mount shows exactly one; on `traces.just-be.dev` it has none.

Through the mount, the Website has no Access identity, the same as on `traces.just-be.dev`. Private routes still fail closed. The uploader only talks to an origin's root, so `/install` requests that carry `x-forwarded-prefix` get the public origin (`TRACES_DOMAIN`) as `ORIGIN` rather than `https://just-be.dev`. MCP stays at `https://traces.just-be.dev/mcp`. Client code in `src/ui/` must not build root-relative URLs at runtime, because the router only rewrites markup and stylesheets. Resolve API routes with `apiUrl` from `src/ui/api.ts`, which takes the app's base from the bundle's own URL, so the stats request goes to `/traces/api/stats` under the mount.

## Install flow

Point an agent at public `GET /install` on the Website. The page is Markdown and embeds the Website origin, the MCP URL, and a SHA-256 table of the skill files. It tells the agent to:

1. Connect and sign in to the `traces` MCP server.
2. Load the `install-traces` skill from it.

The MCP server implements the [Skills extension](https://modelcontextprotocol.io/extensions/skills/overview) (`io.modelcontextprotocol/skills`: `server/discover`, `skills/list`, `skills/get`, `resources/directory/read`). It also serves the same files as plain resources (`resources/list`/`resources/read`), because Claude Code, Codex, and pi don't support the extension yet but can read resources. The `inspect_hooks` tool returns any skill file for clients with neither. Agents download the larger files (the uploader script and pi extension) byte for byte from `/install/skills/install-traces/<path>` on the Website and verify them against the manifest, rather than re-typing them from a resource.

The skill (`src/install/skill/install-traces/`) walks the agent through these steps:

- get consent
- pick a runtime (Bun, or Node 22.18 or later)
- download and verify `~/.traces/bin/traces.ts`
- call `create_uploader` and `traces.ts login`
- merge the hook config for the harness, showing the user the diff
- start `traces.ts sync <harness>` in the background to backfill every existing session, newest first
- verify the result with `list_sessions`

The sync and the turn-end uploads share cursors and per-file locks, so they can overlap safely.

The uploader never writes to stdout in hook mode, always exits 0, and detaches its upload, so it never delays a turn. Entries over 1 MB are skipped and logged locally by offset. On a network error, 429, or 5xx it retries and leaves the cursor in place. On 401 it stops. If the server rejects a batch with 400, 413, or 422, it splits the batch and skips any single entry that is still rejected. Local logs (`~/.traces/upload.log`, `sync.log`) hold file names, offsets, counts, and statuses only.

| Agent       | Turn trigger                                                        | Backfill source                                                |
| ----------- | ------------------------------------------------------------------- | -------------------------------------------------------------- |
| Claude Code | `Stop`, `SubagentStop`, `SessionEnd` hooks (`transcript_path`)      | `~/.claude/projects/**/*.jsonl`, including subagents           |
| Codex       | `Stop`, `SubagentStop` hooks; new hooks must be trusted in `/hooks` | `~/.codex/sessions`, `~/.codex/archived_sessions`              |
| pi          | Extension: `agent_settled`, `session_shutdown`                      | `~/.pi/agent/sessions/**/*.jsonl`                              |
| omp         | None yet; backfill with `traces.ts sync omp`                        | `~/.omp/agent/sessions/**/*.jsonl`, incl. subagents            |
| Conductor   | None; import with `traces.ts sync conductor`                        | `~/Library/Application Support/com.conductor.app/conductor.db` |
| Amp         | None verified                                                       | MCP search only                                                |

omp ([oh-my-pi](https://github.com/can1357/oh-my-pi)) is a pi fork with the same entry format, so its traces are keyed and mapped like pi's under their own `omp` harness. Its subagent transcripts live in the session's artifacts directory (`<timestamp>_<uuid>/<Agent>.jsonl`) and become streams of the parent session. omp keeps a fixed-size title slot on the first line and overwrites it in place, so for omp the uploader identifies a file by the line after the slot (the session header); the slot itself is stored once, as first uploaded. There is no omp turn-end trigger yet, so new omp sessions need another `sync omp`.

[Conductor](https://conductor.build) runs Claude Code and Codex through their SDKs and keeps the conversations in its own SQLite database, not in transcript files. The Claude Code transcripts it started are usually pruned from `~/.claude` long before, so the database can be the only copy. `traces.ts sync conductor` (also part of `sync all`) opens it read-only with the runtime's SQLite (`bun:sqlite`, or `node:sqlite` on Node) and uploads it under the `conductor` harness, one stream per Conductor session, most recently active first. Each `session_messages` row becomes one trace keyed by its row ID. `raw` is the row as stored, except that an agent row's `content`, a Claude Agent SDK message in JSON, is parsed; user prompts stay text. Each session opens with a `session` entry (key `session`) holding the session row plus selected workspace and repository columns. Setup scripts, notes, and environment variables stay local. `event` is the SDK message's `type`, refined by its `subtype` (for example `system/init`), or `user` for a prompt. `occurredAt` is the row's `created_at`, where older rows' SQLite `datetime('now')` values are read as UTC. The cursor is the last uploaded rowid per session, kept in `~/.traces/state/conductor/`. A session whose rows fall below its cursor (a recreated database) starts over, and the server dedups what it already has. As with transcripts, the first payload wins, so a row Conductor later updates (a queued prompt that's sent, say) keeps its first upload. Set `CONDUCTOR_DB` to import another copy of the database. There is no turn-end trigger, so new Conductor sessions need another `sync conductor`.

## Storage and risk

D1 is the interactive session index and raw event store for this first slice. A transcript entry may be up to 1 MB of JSON. A batch may hold up to 500 entries and 8 MB, and it must declare `content-length` (the uploader sends at most 200 entries or 4 MB). `/api/events` search is by exact session ID or escaped substring of projected tool/event names. There is no full-text search over payloads (see below). Source-specific mapping currently extracts `tool_name` or `toolName`, falling back to the event name; the complete source JSON remains in `raw` for later reinterpretation. Other agent event shapes need sample fixtures before richer mapping. A stored row that no longer decodes, such as one with malformed raw JSON or a retired source, is skipped in search results and logged by event ID only. Its raw column stays in D1 for a later migration. D1 failures return `503` on HTTP routes and JSON-RPC error `-32603` from MCP. Malformed JSON bodies return `400`.

## Content search

Removed. Content search uploaded a plain-text copy of every stored trace to a [Cloudflare AI Search](https://developers.cloudflare.com/ai-search/) instance (`TraceContents`), on submit and from a per-minute backfill sweep. Once AI Search billing started (December 2026), that ingestion was estimated at about 144M tokens and $105 a month, against a handful of queries, so `GET /api/search`, MCP `search_trace_contents`, the `TraceIndex` service, the sweep, and the instance were removed. Migration `0005` drops the `events_unindexed` index; the `events.indexed_at` column (migration `0002`) is left in place, unused. If content search comes back, prefer a cheaper index (for example SQLite FTS in D1) or index only a small projection of each trace.

The removed design, for reference: AI Search held a derived, plain-text copy of each trace; D1 stayed the source of truth. `searchText` in `src/traces.ts` renders the envelope plus one `path: value` line per scalar in the raw payload, with strings unescaped, so prompts, commands and tool output read as written. The instance (`src/platform/cloudflare/search.ts`) uses built-in storage, so the Worker uploads each document through the Items binding and it is indexed immediately rather than on a sync schedule. It is keyword-only (BM25, no embeddings) with the trigram tokenizer: every whitespace-separated query term must appear, terms match substrings case-insensitively, and terms shorter than three characters may not match. Results are best match first, at most 20 events. Keyword queries bill as full-text queries.

Each document is named by a SHA-256 digest of `(owner, event ID)` and carries `owner` and `event_id` metadata. Uploads upsert by name, so re-indexing is idempotent. Search filters by `owner` in AI Search and then reads hits back from D1 through the owner's scope, so another owner's event can never be returned even if the index misbehaved. Hits whose `event_id` is missing or doesn't match a stored event are dropped. AI Search filters only the first 64 bytes of a string, which is another reason the D1 read re-checks ownership.

`POST /api/events` succeeds once D1 stores the event. It then uploads the document and sets `events.indexed_at` (migration `0002`). If the upload fails, the submission still succeeds, a warning is logged with the operation only, and the row stays unindexed. Ingested transcript entries are stored in D1 only and left to the sweep. A cron trigger runs every minute and indexes up to 100 unindexed rows, newest first, eight at a time. At most 144,000 entries a day, so a large backfill becomes searchable over hours. Each run loads at most 8 MB of raw JSON, but always at least one row, so large entries can't exhaust the isolate. Each indexed row costs one AI Search upload and one D1 write. That sweep also backfills events stored before content search existed. Overlapping or repeated sweeps are safe because uploads upsert. A row that no longer decodes stays unindexed and is logged by event ID on each sweep that reaches it. A duplicate submission is never uploaded, so the first payload wins in the index too. Content search failures return `503` (`Trace content search unavailable`) and JSON-RPC `-32603`; ingestion and `/api/events` keep working during an AI Search outage.

`@alchemy.run/cloudflare` 2.0.0-beta.85 cannot declare a built-in-storage instance, so `patches/@alchemy.run%2Fcloudflare@2.0.0-beta.85.patch` adds `type: "builtin"`; see `patches/README.md`. AI Search has no local emulation, so `mise run dev` creates a real instance for the dev stage. Under dev, `search` goes through Alchemy's remote binding, but `items.upload` fails with `The RPC receiver does not implement the method "upload"`. Traces stay unindexed, and the sweep logs a warning every minute. Content search is only exercised end to end on a deployed stage. Deleting a trace from D1 does not yet delete its document; retention work must cover both stores.

## Telemetry

Both Workers send Workers Observability logs and traces, sampling every request at prototype volume. Lower both rates together in `src/platform/cloudflare/api.ts` once traffic grows. On the API Worker, `Cloudflare.Telemetry` mirrors Effect spans into the Cloudflare trace waterfall. Each request gets an `Api.request` server span with method, path, matched route and status. Operations nest under it as `Traces.*`, `TraceStore.*`, `Ingest.*`, `UploaderStore.*`, `SessionStore.*`, `Mcp.*`, `Identity.owner` and `Install.*`. Ingest spans carry the harness and counts, never tokens, claim codes, session IDs, or entries. Spans and logs never carry search queries, session IDs, event IDs (except when a stored row fails to decode), headers or payloads. `src/api.test.ts` enforces this for spans. D1 row size, write throughput, retention/deletion, secret redaction, pagination, tenant separation, and Access OAuth client interoperability need evaluation before real traces containing sensitive prompts are accepted.

[Cloudflare Basin/Pipelines](https://developers.cloudflare.com/basin/) is GA and supports Worker/HTTP stream ingestion into Iceberg and SQL query. Ingestion-to-query can take minutes, so it is an **analytics/archive candidate**, not the interactive index. Evaluate pricing, size limits and propagation latency against production volume before adding a fan-out. No Basin resources or paid deployment have been created.

## Usage stats and the homepage

The homepage (`/`) is a public showcase: a GitHub-style activity map and LLM usage stats for the last 53 weeks. It fetches public `GET /api/stats`. The response holds aggregates only: daily counts and token totals, model, harness and tool names, and hour-of-day counts. It never includes prompts, raw payloads, session IDs or project paths. Tool names come from transcripts as written, so MCP server and tool names are public too. Days fall in the owner's time zone, `TRACES_TIMEZONE` (an IANA name, `America/New_York` in `mise run deploy`, `UTC` by default). Visitors can't change it. An unknown zone fails the Worker at startup rather than silently showing UTC days. The whole window uses today's offset, so around a daylight saving change, activity near midnight can land a day off.

Stats are served from a snapshot, one row per owner in `usage_snapshots`, so visitors never trigger aggregation. The minute cron runs the usage sweep, then recomputes the snapshot when there is none, when the owner's local day has changed, or when new usage was swept and the snapshot is at least 5 minutes old. Only the first request after deploy computes it on demand. Writes keep the newer `generated_at`, so an overlapping slower refresh can't replace fresher stats. A stored snapshot that no longer decodes is recomputed. Responses carry `cache-control: public, max-age=60, stale-while-revalidate=300` and `last-modified`. Errors are `no-store`.

Usage is projected from stored transcript entries into `usage_records` (migration `0004`) by a per-minute sweep (`recordPendingUsage` in `src/usage.ts`). The sweep walks `events` by rowid from a cursor in `usage_sweep`, at most 500 rows or 8 MB per run, so existing traces are backfilled after deploy. Each run writes its records and advances the cursor in one transaction, and the cursor never moves backwards. Records are keyed per model response, and the first write wins:

- **Claude Code:** keyed by the API message ID. The harness repeats usage on every content-block entry, and resumed sessions copy history into a new file.
- **pi and omp:** keyed by provider and response ID, or the request timestamp when there's no response ID.
- **Conductor:** Claude responses are keyed like Claude Code's, by API message ID, so a response uploaded from both counts once. Conductor's Codex messages carry no usage.
- **Codex:** keyed by stream and running total, because `token_count` events can repeat. The model comes from the latest `turn_context`, and a record without one inherits the session's latest recorded model.

`inputTokens` excludes cache reads and writes for every harness. Tool counts come from the `summary` projection of tool-call events; names are merged case-insensitively. The records are derived data: to rebuild them, delete `usage_records` and set `usage_sweep.cursor` to 0. A `VACUUM` that renumbers rowids would only cause harmless re-scans.
