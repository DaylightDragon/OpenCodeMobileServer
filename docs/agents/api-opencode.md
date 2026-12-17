# OpenCode V2 compatible API

Base: `http://<phone>:4096` (or `http://127.0.0.1:4096`). All `/api/*` routes except `/auth/connect/{code}` require
`Authorization: Basic base64("opencode:<server token>")` (Bearer with the same token also accepted).
Responses JSON UTF-8; 204 for no-content. Errors: `{"_tag":"...","message":"..."}` with proper status.
CORS headers are added to every response (`access-control-allow-origin: *` etc.), OPTIONS → 204.

Wire contract was derived from `anomalyco/opencode-mobile` Android client (`server/` module) and
`https://opencode.ai/docs/openapi.json`. Official client ignores unknown fields.

## Auth & pairing

- `GET /api/info` → `{version:"2.1.0-mobile", pid, urls:[...], paths:{tmp:tmpDir}, capabilities:{persistentPty:false}}`.
  `urls` includes every non-loopback interface URL + `http://127.0.0.1:<port>`.
- `POST /api/pair` (auth) → `{code, expires_in:300}`. Code is 24 base64url chars, single-use, expires 5 min.
- `GET /auth/connect/{code}` (no auth) → `{token:<server token>, device:{name:"OpenCode Mobile"}}`;
  invalid/reused/expired → 401. This is the only unauthenticated route (plus OPTIONS).

## Catalog / location

- `GET /api/project` → array `[{id:"prj_mobile", canonical:workspaceDir, directory:workspaceDir, name:"Mobile Workspace"}]`.
- `GET /api/location` → `{directory:workspaceDir, project:{id,directory,canonical}}`.
- `GET /api/agent` → located `{location:{directory}, data:[AgentInfo...]}` with `build`, `plan`, `explain` primary agents;
  each has `id/name/description/mode/hidden/request/permissions` (permission rules `{action,resource,effect}`).
- `GET /api/model` → `{location, data:[ModelInfo...]}`. If configured base URL host ends with `opencode.ai`,
  returns all Chat Completions models from the public Go/Console catalog (cached 10 min, in-flight deduped; see
  `llm-and-tools.md`); otherwise returns a single synthesized model for the configured provider. Configured model
  is inserted if missing from the upstream list.
- `GET /api/model/default` → `{data: ModelInfo}` (configured model entry or synthesized).
- `GET /api/provider` → `{location, data:[{id:providerId, canonical:providerId, name:providerName, activation:"enabled",
  package:"openai-compatible"}]}`.
- `GET /api/command`, `/api/skill`, `/api/mcp`, `/api/integration` → located `{location, data:[]}`.
- `GET /api/config` → `[]`.
- `GET /api/permission/request`, `/api/form` → `{"data":[]}`.
- `GET /api/experimental/job` → `{"data":[]}`.
- `POST /api/rpc/opencode.goal/get` → `{"output":null}`.
- `GET /api/experimental/push` deliberately 404 (official client then skips push registration).
- `GET /api/experimental/media/{hash}` → 404 (media blobs not implemented; inline data URLs are used).

## Filesystem routes (official client upload/list)

- `GET /api/fs/list?path=&location[directory]=` → `{location:{directory}, data:[{path:<name>, type:"file"|"directory"}]}`.
  If no `path`, lists workspace root. Allowed roots only: workspace + tmp (403 otherwise). Missing directory → 500 tagged.
- `GET /api/fs/find?query=&location[directory]=&type=file|directory&limit=` → `{location, data:[{path:<relative>, type}]}`.
- `GET /api/fs/read/<path>` → raw bytes (`application/octet-stream`), allowed roots only.
- `POST /api/experimental/fs/write?path=<absolute>&location[directory]=` body raw octet-stream → writes file,
  returns `{data:{path:<absolute>}}`. Official client uploads to `paths.tmp/uploads/<uuid>/<name>`.
  Allowed only inside workspace/tmp; 403 otherwise. Used for client file attachments (then moved into session uploads).

## Sessions

### Create/list/get/patch/delete/fork

- `GET /api/session?parentID=&archived=&search=&order=desc|asc&limit=&cursor=` → `{data:[Session.Info...], cursor:{next}}`.
  `parentID=null` → root sessions; `parentID=<id>` → children. `archived=false/true` filters `time.archived`.
  Cursor is a numeric offset string. `limit` clamp 1..200.
- `POST /api/session` body `{id?, parentID?, location:{directory}, agent?, model?}`. Same `id` returns existing
  record unchanged (idempotent). Unknown/outside directory is clamped to workspace. New record title omitted
  (client shows placeholder); default model is current configured model; agent `build`. Emits `session.created`.
  Response `{data: Session.Info}`.
- `GET /api/session/{id}` → `{data: Session.Info}` or 404.
- `PATCH /api/session/{id}` body `{title?, archived?, metadata?}`:
  - `title` non-empty sets title + emits `session.renamed`; empty title clears title.
  - `archived:true/false` sets/unsets `archivedMs`, emits `session.archived`/`session.unarchived`.
  - `metadata` just bumps updated time/saves. Returns `{data: Session.Info}`.
- `DELETE /api/session/{id}` → cancels active run, removes record, saves, **deletes `tmp/sessions/<id>` attachments**,
  emits `session.deleted`, returns 204. This is done server-side.
- `POST /api/session/{id}/fork` → copies messages with new message IDs, copies session uploads directory (and rewrites
  paths), title `"<title or Session> (fork)"`, new root session (no parentID), emits `session.forked` with
  `{sessionID:newId, parentID:sourceId}`, returns `{data: Session.Info}`.
- `POST /api/session/{id}/move` body `{directory}` → updates/clamps directory, emits `session.moved` with location.
- `POST /api/session/{id}/view` body `{idle:ms}` → updates viewed watermark, emits `session.viewed` with idle.
- `POST /api/session/{id}/agent` body `{agent}` → sets agent, emits `session.agent.selected`; `_execute` applies the
  profile prompt/permissions/tool filtering (unknown ids fall back to `build`).
- `POST /api/session/{id}/model` body `{model:{id, providerID, variant?}}` → sets session model/ref (provider & variant),
  emits `session.model.selected`. `_execute` uses this pinned model/variant if provider matches configured provider.
- `POST /api/session/{id}/compact`, `/background` → 204 no-op.
- `POST /api/session/{id}/shell` → 501 `ServiceUnavailableError` (no shell/PTY).
- `POST /api/session/{id}/revert/stage`, `DELETE /revert` → 204 no-op (revert not implemented).
- `GET /api/session/{id}/permission`, `/form` → `{data:[]}`; reply endpoints → 204 (no permission confirmations yet).
- `GET /api/session/{id}/inbox` → `{data:[pending inbox items]}`; see below for shape.
- `PATCH /api/session/{id}/inbox/{itemID}` body `{delivery:"steer"|"queue"}` → updates pending delivery (409 if same,
  204 if not found/already delivered); emits `session.inbox.delivery.changed`.
- `DELETE /api/session/{id}/inbox/{itemID}` → removes pending (no-op if delivered), emits `session.inbox.cancelled`.
- `POST /api/experimental/session/{id}/wait` → waits until session not active (150 ms poll), returns `{ok:true}`;
  408 `RequestTimeoutError` if still active after 24 s. No LLM calls.
- `GET /api/experimental/session/{id}/export` → `{data:{info, messages}}` JSON.
- `GET /api/session/active` → `{data:{<running sessionID>: {type:"running"}}}`.

### Messages

- `GET /api/session/{id}/message?order=desc&limit=&cursor=` → `{data:[messages], cursor:{next}}`.
  `order=desc` (default) newest-first; `asc` chronological. Cursor numeric offset into that order; `next` string or null.
  Official transcript decoder reverses `data` to chronological order.
- `GET /api/session/{id}/message/{messageID}` → `{data: message}`.

Message shapes:

- User: `{id:"msg_...", type:"user", text, time:{created}, files?:[FilePayload], agents?, skills?, metadata?}`.
- Assistant step (one per provider step): `{id:"msg_...", type:"assistant", agent, model:{id,providerID,variant?},
  time:{created, completed?}, content:[{type:"text",text} | {type:"reasoning",text} |
  {type:"tool", id:<callId>, name, state:{status, input, content?:[{type:"text",text}], metadata, error?},
  time:{created, ran?, completed?}}], finish:"stop"|"length"|"tool-calls"|"error"|"unknown",
  error?:{type,message,status?}, tokens?:{input,output,reasoning,cache:{read,write}}}`.
- Inbox item (internal): `{id, sessionID, time:{created}, type:"user", payload:{text, files?, agents?, skills?, metadata?},
  delivery, item:{type:"user", payload, delivery}}`. Public response strips internal `item`.

### Prompt / command / interrupt

- `POST /api/session/{id}/prompt` body `{id?, text, files?, agents?, skills?, delivery?, metadata?}`:
  - `id` defaults to generated `msg_...`; **idempotency:** same id pending → returns existing inbox item; same id
    already in this session messages → returns synthetic admit item; same id in another session → 409. Check/admit is
    race-free (no await between checks and `pending.add`).
  - `_normalizePromptFiles` handles data: URLs (stores `data,mime,name,bytes,source:{type:"inline"}`) and other
    file refs. `_adoptPromptAttachments` then moves staged tmp files referenced by `metadata.attachments` into the
    session upload folder and materializes inline data attachments as files there; adds `savedPath` to file entries
    and rewrites paths in text/metadata (see `files-attachments.md`).
  - Creates pending inbox item, saves, emits `session.inbox.enqueued` with `{sessionID, inboxID, item}`, kicks
    `_runSession`, returns 200 `{data:<public inbox item>}`.
  - Failure inside run is emitted/persisted later; prompt admission itself does not call the LLM.
- `POST /api/session/{id}/command` body `{name, text, files?, agents?, skills?, delivery?}` → creates user message
  text `"/<name> <text>"` with server-generated message id, enqueues, runs, returns 204. Not idempotent (official
  client sends commands `.unsafe`, no automatic retry).
- `POST /api/session/{id}/interrupt` → sets active control cancelled + closes HTTP client; returns `{interrupted:bool}`.
  Current run persists partial text, emits `session.execution.interrupted` (unless reason superseded), queued pending
  items may still be processed by the loop after interruption.
- `POST /api/session/{id}/generate` → not implemented (404).

### Run execution and events

`_execute(session, control)`:
1. Uses `baseConfig = settings.llm.copy()`. If no key/model → `_emitConfigHint` streams a text hint assistant message
   and returns (counts as success).
2. Resolves pinned session model/variant (`session.model`) if provider matches; `reasoningEffort = variant`.
3. Loads optional workspace `AGENTS.md` instructions (max 20k chars) via `_loadWorkspaceInstructions()`.
4. Up to **12 steps**:
   - Builds `_llmMessages` (system prompt + history; assistant tool steps → OpenAI assistant `tool_calls` + `tool` messages).
   - Appends assistant step message; emits `session.step.started`.
   - Streams LLM response; text → `session.text.started/delta/ended`; reasoning → `session.reasoning.started/delta/ended`;
     tool calls collected for after stream.
   - For each tool call: appends tool part, emits `session.tool.input.started`, `session.tool.input.ended`,
     `session.tool.called`; executes `WorkspaceTools.execute`; updates state/content; emits `session.tool.success`
     with `content`+`metadata` or `session.tool.failed` with `error:{type:"tool_error",message}`, `content`, `metadata`.
   - No tool calls → finish stop/length, tokens accumulated into session, emits `session.step.ended`, returns.
   - Tool calls → finish `tool-calls`, emits `session.step.ended`, next step (history includes tool results).
   - LLM error → assistant message `finish:"error"`, `error:{type,message,status}`; emits step.ended; throws `_StepFailed`
     (run ends failed, emits `session.execution.failed`).
   - Interrupt/cancel → partial content persisted with finish "unknown"/"tool-calls"; `_RunInterrupted`; run ends with
     `session.execution.interrupted`.
5. Run loop (`_runSession`): before each item sets title from first prompt (<=60 chars, drops "Attached file:" lines,
   collapses whitespace, adds ellipsis), emits `session.inbox.delivered` + `session.execution.started`; after item sets
   session updated/idle, persists, emits `execution.succeeded|failed|interrupted`, then drains next pending.
6. `_runSession` uses `_activeSessions` set; follow-up pending items are processed sequentially, no parallel runs.

SSE `/api/event` (GET, auth; query `types` optional comma list filter):
- Response headers `text/event-stream`, `cache-control: no-cache`, shelf context `shelf.io.buffer_output=false` (required
  for real-time flushing; without it shelf buffers chunks and clients never see events).
- On connect sends `: connected\n\n` then `data: {"type":"server.connected","data":{}}\n\n`.
- Each event: `data: {"type": <type>, "data": {...}}\n\n`; heartbeat `: heartbeat\n\n` every 15 s only while client connected.
- Emitted event types: `server.connected`, `session.created`, `session.forked`, `session.renamed`, `session.deleted`,
  `session.archived`, `session.unarchived`, `session.moved`, `session.viewed`, `session.agent.selected`,
  `session.model.selected`, `session.inbox.enqueued`, `session.inbox.delivered`, `session.inbox.delivery.changed`,
  `session.inbox.cancelled`, `session.execution.started`, `session.execution.succeeded`, `session.execution.failed`,
  `session.execution.interrupted`, `session.step.started`, `session.step.streamed`, `session.step.ended`,
  `session.text.started/delta/ended`, `session.reasoning.started/delta/ended`,
  `session.tool.input.started/ended`, `session.tool.called/success/failed`, `provider.updated`, `model.updated`,
  `notebook.cell.started/stream/output/status/finished`, `notebook.kernel`, `notebook.updated`.
- Notebooks have no dedicated HTTP routes: the Flutter app calls `NotebookManager` via `OpenCodeServer`, the model uses
  the `notebook` tool group (after `tool_load`).
- Not implemented: `permission.asked`, push events, shell/job events, forms, retries.

### Idempotency / cost notes

- No automatic retries of LLM HTTP calls. One provider POST per step (max 12 steps per prompt).
- Prompt idempotency + active-set guard + per-session inbox draining prevent duplicate runs from official-client
  retries; queue draining after interrupt/restart may still cost when next prompt arrives (documented gotcha).
- History is unbounded (no compaction); images/inline attachments are re-sent in every later request of that chat.
- Usage is parsed from final streaming usage chunk; some providers omit it (local token counters may under-report).
- `/api/session/{id}/prompt` always returns 200 immediately after admission; provider/auth errors appear asynchronously
  as run-error messages/events (official client shows e.g. “Run failed: …” / provider message).
