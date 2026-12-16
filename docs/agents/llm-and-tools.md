# LLM client, model catalog, system prompt, tools

## OpenAI-compatible client (`lib/server/llm.dart`)

- Endpoint: `baseUrl` + `/chat/completions` (unless baseUrl already ends with `/chat/completions`). Trailing slashes stripped.
- Request body: `model`, `messages`, `stream:true`, optional `tools` + `tool_choice:"auto"`, optional
  `reasoning_effort` (when session variant selected and != `default`).
- Headers: `content-type: application/json`, `accept: text/event-stream, application/json`,
  `user-agent: opencode-mobile-server/1.0`, `authorization: Bearer <apiKey>` if non-empty.
- When host ends with `opencode.ai` and `sessionId` passed, adds `x-opencode-session: <session.id>`.
  **OpenCode Go requires this header**; without it `/inference/go/openai/v1/chat/completions` returns
  `400 {"type":"error","error":{"type":"MissingSessionID",...}}`. Header is stable per chat (prompt caching/routing).
- SSE parsing: lines `data:`; ignores comments/empty; `[DONE]` ends; accumulates `delta.content`, `reasoning_content`/
  `reasoning`, `delta.tool_calls` (index/id/name/arguments), `usage` (`prompt_tokens`/`completion_tokens`/details),
  `finish_reason`. Non-`text/event-stream` responses fall back to plain JSON completion parsing.
- Errors: non-2xx parsed (OpenAI envelope `{error:{message,type}}`) → `LlmException(type,message,statusCode)`; network
  exception → `LlmException('provider.unreachable', ...)`; no retry inside client (prevents duplicate billing).
- Emitted events: `LlmTextDelta`, `LlmReasoningDelta`, `LlmToolCall`, `LlmFinish(finishReason, LlmUsage)`.
- No automatic retries anywhere; callers receive errors as run failures.

## OpenCode API / Go configuration

The UI's primary flow is **“OpenCode API”**: paste `oc_sk_...` key → `_saveOpenCodeKey()` sets:

- `baseUrl = https://opencode.ai/inference/go/openai/v1`
- `providerId = opencode-go`, `providerName = OpenCode Go`
- `model = deepseek-v4.1-flash` (unless config already points to opencode.ai and has a non-empty model)
- existing plan/reasoning default: no `reasoning_effort` unless user picks Low/High/Max variant in client.

Other valid preset: non-Go OpenCode Console `https://opencode.ai/inference/openai/v1` (manual/advanced). Models
served via Anthropic Messages (`/inference/go/anthropic/v1`), OpenAI Responses (`/responses`), Google
generate-content are **not supported** by this client and filtered from `/api/model`. Free `-free` models may be
restricted to official clients (403) per OpenCode docs. API keys need Models › Request permission (Go/Go Plus covers
workspace keys; service accounts not covered by Go Teams).

## Provider model catalog (`_catalogModels` in open_code_server.dart)

- Public endpoint derived from base URL: `/inference/go/openai/v1` → `https://opencode.ai/inference/go/v1/models`;
  `/inference/openai/v1` → `https://opencode.ai/inference/v1/models`.
- `parseOpenCodeCatalogModels(json, providerId, vision)` (top-level public function, tested):
  - keeps only models whose `api` object contains `chat-completions`;
  - maps `id`, `name`, `family`, `capabilities.input` (`text` always; `image` if model modalities include `image*`
    AND `config.vision` is true), `limit.context/output`, `time.released` from `release_date` (UTC date),
    `variants` from `capabilities.reasoning.effort` (`low`/`high`/`max`, excluding `default`), `status:"active"`,
    `enabled:true`, `type:"chat"`, `providerID`, `canonical`.
  - configured model inserted at front if not present in upstream list.
- Cache: in-memory `_catalogCache` keyed by `baseUrl|providerId|vision`, TTL **10 minutes**, in-flight future dedupe,
  failed fetch also cached until TTL (no retry storms). Invalidated on `updateLlm`. Fallback = single synthesized
  `_modelInfoFor(config)`.
- Official client's model picker labels each model's current reasoning variant (“По умолчанию” = default/no
  `reasoning_effort`); tapping the label opens `Low/High/Max` menu when variants exist. Selecting a model/variant
  calls `/api/session/{id}/model`; `_execute` uses that id + variant and the prompt grounds model identity.

## LLM message building (`_llmMessages`)

- System message = `_systemPrompt(workspaceInstructions, config)`:
  - neutral general assistant prompt (not notes-only), explains workspace sandbox/optional file area;
  - optional file organization guidance (only when user asks to create/save/move files): inspect existing folders
    first; for study use `Учёба/<предмет>/<тема>/`; unclear/mixed → `Разное/`; keep tree light; don't reorganize
    existing files;
  - states actual configured model identity: “The underlying API model configured for this conversation is
    `<model>` (provider: `<providerName>`). If the user asks which model you are, answer with this model ID and
    that you run through their OpenCode-compatible server. Do not invent a different model name or vendor.”
    (Models like DeepSeek can otherwise hallucinate being Claude; do not remove this grounding.)
  - tool list and large-file instructions (outline/grep/read ranges, copy attachments, no shell).
  - if workspace root has `AGENTS.md` (file, non-directory, trimmed non-empty, capped 20k chars + truncation marker),
    appended as additional workspace instructions (cannot override sandbox/file limits); `_loadWorkspaceInstructions`.
    AGENTS.md is NOT auto-created; baseline behavior lives in code.
- User message (`_userContentForLlm`):
  - `files` entries with `data`:
    - image mime → if `vision` true, added as OpenAI content part `{type:image_url,image_url:{url:data:<mime>;base64,<data>}}`;
      if vision false → text notice; if `savedPath` present adds note with path + copy hint.
    - other inline files → text/JSON/xml/js/yaml/sh-like mime decoded base64 (UTF-8 strict, null check, 40k char cap
      + truncation notice) as `[Attached file "name" (mime) content]`; undecodable/binary → `[Inline attachment ... binary ...]`
      plus savedPath note if present.
  - `metadata.attachments` path refs → appended `Attached files are stored on the server:\n- name (mime): path\n...`
    with instruction to use read offset/limit, grep context, outline instead of loading whole files.
  - if images present → message content is a list `[textPart, image_url...]`; else a plain string.
  - empty text with no files → user message skipped.
- Assistant history: content text parts joined; tool parts emitted as OpenAI assistant `tool_calls`
  (`id/type/function{name,arguments}` where input is re-encoded to JSON unless string) followed by `{role:"tool",
  tool_call_id, content:<output texts or error message or "(no output)">}`. Reasoning parts are not re-sent.
- System prompt intentionally has no shell/full-FS capabilities; model is told never to claim shell execution.

## Tools (`WorkspaceTools`, `lib/server/tools.dart`)

All paths resolved against workspace (primary) + tmp uploads; `--relative` paths resolve in workspace; absolute paths
must be inside allowed roots. Hidden segments (starting `.` or `.trash`) are skipped in `list/find/grep` and blocked as
destinations for `copy/edit?` (edit/write inside `.trash` not blocked by write, only hidden traversal rules per methods).
Tool results are strings with `isError`; errors returned to model, never thrown to run loop.

| Tool | Args | Behavior |
| --- | --- | --- |
| `read` | `path`, `offset`/`startLine`/`start`, `limit` or `endLine`/`end` | text file ≤4 MB, line-numbered, max 60 000 chars, default 300 lines/max 2000; binary/too large errors; dir → use list |
| `write` | `path`, `content` | create/overwrite workspace file, parents auto-created |
| `edit` | `path`, `oldString`, `newString`, `replaceAll?` | exact text replace; missing/ambiguous (unless replaceAll) errors |
| `mkdir` | `path` | create folder (workspace) |
| `list` | `path="."` | visible entries (non-hidden, ≤500) with trailing `/` for dirs |
| `find` | `query`, `path`, `limit` | visible files whose relative path contains query |
| `grep` | `query`, `path`, `limit`, `before`, `after` (0–5) | case-insensitive substring across visible files (workspace or absolute tmp path); max 1 MB/file; output `rel:line: text` matches, context lines use `-` marker, `--` separators; caps matches |
| `outline` | `path` | Markdown headings with line numbers, or first 40 non-empty lines if no headings; total lines/bytes |
| `move` | `from`, `to` | move/rename inside workspace; refuses existing destination/root/`.trash`; creates parent |
| `delete` | `path` | soft-delete → workspace `.trash/<epochMs>_<basename>` (recoverable), refuses root/hidden paths |
| `copy` | `from`, `to` | copies any file inside workspace/tmp (e.g. chat attachment `savedPath` or session upload path) to a workspace destination; binary-safe; refuses existing destination or hidden dest; used to “extract” attachments into notes/files |
| `webfetch` | `url` | HTTP(S) GET timeout 20 s, returns HTTP status + body truncated 24k chars; outbound network allowed |

- `delete` in the app's file UI (`softDeleteWorkspacePath`) uses the same `.trash` logic.
- `FileStore` (`file_store.dart`): abstraction (`exists/isDirectory/size/readBytes/readText/writeText/writeBytes/mkdir/
  move/remove/list/walkFiles/contains/relative/resolveRelative`) + `LocalFileStore`. `WorkspaceTools` uses
  `workspaceStore` (app-private workspace) + private tmp store; `FileStore` injection point exists for future SAF,
  but per product decision no full FS/SAF is enabled.
- `WorkspaceTools` also exposes UI helpers: `workspaceFiles`, `workspaceTopics`, `workspaceTree`, `readWorkspaceText`,
  `writeWorkspaceText`, `createWorkspaceTopic`, `createWorkspaceNote`, `createWorkspaceFolder`, `moveWorkspacePath`,
  `softDelete`.
- `copy` extraction + attachments lifecycle: see `files-attachments.md`.
