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
  - tool list and large-file instructions (outline/grep/read ranges or page, document read/edit/extract/archive, copy attachments, no shell).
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

## Agents & permissions

- `lib/server/agents.dart` defines primary profiles: `build` (no extra rules), `plan` (read-only plan), `explain`
  (explanation-first, read-only). `GET /api/agent` exposes all three; session selection is stored in `SessionRecord.agent`.
- Permission rules are ordered last-match-wins whole-value wildcards (`*`, `?`) over actions mapped from tools
  (`read`, `edit`, `execute`, `webfetch`) and resources (path/query arg or `*`). Default is allow; `plan`/`explain`
  append deny rules for `edit` and `execute`. Enforcement happens server-side in `_executeToolCall` and by hiding
  denied tool schemas in `_toolDefinitionsFor`; `ask` is not implemented (treated as not denied).
- Agent prompt is appended inside `_systemPrompt`; `steps` caps the tool loop (default 12).

## Deferred tool loading

- Always sent: `core` group (read, write, edit, mkdir, list, find, grep, outline, move, delete, copy) + `tool_load`.
- Deferred groups: `documents` (`extract`, `archive`), `web` (`webfetch`), `notebook` (create/read/edit/run/interrupt/
  restart/install). The system prompt lists group descriptions and tool names from `tools.toolCatalog()`; model calls
  `tool_load({groups:[...]})`, server adds them to `SessionRecord.toolGroups`, saves, returns available tools for the
  agent, and next step includes their schemas. Loaded groups persist per session; `tools.definitions()` still returns
  all registered tools for tests/UI.

## Notebook tools

- `notebook_create(path, cells?)`, `notebook_read(path, cellId?)` (compact cell/output previews with `sourceVersion` and
  `tags`), `notebook_edit(path, operations, expectedRevision?)` (set_source/set_type/set_tags/insert/delete/move/
  clear_outputs; per-op `expectedVersion` gives cell conflict errors with current server source/version, revision
  conflict error),
  `notebook_run(path, cellId?, mode cell|upTo|from|all, timeoutSeconds 1..120)`, `notebook_interrupt`/`notebook_restart`,
  `notebook_install(path, packages, timeoutSeconds)` (micropip; `pyodide.loadPackage("micropip")` runs at kernel boot and is retried before install). Results are clipped to 24k chars; Python runs in Pyodide. Installable: pure-Python wheels from PyPI and Pyodide-built packages (numpy/pandas/matplotlib/sympy/rdflib…); no native/source builds.

### Rich outputs (Pyodide helper)

- `PyodideKernelEngine.kt` injects a Python helper (`PY_HELPER`) at boot: sets `MPLBACKEND=Agg`, overrides
  `builtins.display` and patches `IPython.core.display_functions.display`/`IPython.display.display` (before every
  cell `_oc_patch()` is called), emits `rich` events via `globalThis._ocEmitOutput(json)` with
  `{output_type, data, metadata}`. `_oc_mime_bundle` honors `_repr_mimebundle_`, `_repr_html_`, `_repr_svg_`,
  `_repr_png_`, `_repr_jpeg_`, `_repr_markdown_`, `_repr_latex_`, IPython display objects with `.data`
  (`SVG`→image/svg+xml, `HTML`, `Markdown`, `Image`, …), and matplotlib `Figure` via `savefig(PNG, bbox_inches=tight)`.
- Last expression result: primitives → `result`; PyProxy → `_oc_finish(proxy, True)` (execute_result rich output); then
  open matplotlib figures are flushed as display_data images and closed. `NotebookManager` handles `rich` events by
  appending nbformat `display_data`/`execute_result` outputs with `data`/`metadata` (and `execution_count`).
- `notebookOutputText` falls back to Markdown/HTML/SVG text or `[image/...]` markers so model summaries remain compact.

## Tools (`lib/server/tools/`, `WorkspaceTools` facade in `tools.dart`)

All paths resolved through `ScopedFileSystem` (`lib/server/file_scope.dart`) against workspace (primary) + tmp uploads;
relative paths resolve in workspace; absolute paths must be inside allowed roots. Hidden segments (starting `.` or
`.trash`) are skipped in `list/find/grep` and blocked as destinations. Tool results are strings with `isError`; errors
returned to model, never thrown to run loop. Tool definitions live in `FileToolsGroup` (`tools/fs_tools.dart`) and
`ArchiveTools` (`tools/archive_tools.dart`); `WorkspaceTools` preserves the previous public API + UI helpers.

| Tool | Args | Behavior |
| --- | --- | --- |
| `read` | `path`, `offset`/`startLine`/`start`, `limit` or `endLine`/`end`, `page?` | text ≤25 MB line-numbered; documents extracted to virtual text with metadata header, `=== page/slide/sheet N ===` markers, page tags, max 60 000 chars, default 300 lines/max 2000; `page` selects one section; binary returns `Binary file` + hint; dir → use list |
| `write` | `path`, `content` | create/overwrite text file, parents auto-created; invalidates document cache for path |
| `edit` | `path`, `oldString`, `newString`, `replaceAll?` | exact text replace for text files; **in-place document edit** for PDF (single-line matches, `PdfEditor.replaceText` incremental save), DOCX/PPTX/XLSX/ODT/ODS/ODP (matches within one paragraph/cell/linked-string XML part, preserved formatting/container); missing/ambiguous (unless replaceAll) errors; binary/unsupported formats return clear error |
| `mkdir` | `path` | create folder (workspace) |
| `list` | `path="."` | visible entries (non-hidden, ≤500) with trailing `/` for dirs; output clipped 24k chars |
| `find` | `query`, `path`, `limit` | visible files whose relative path contains query; output clipped 24k |
| `grep` | `query`, `path`, `limit`, `before`, `after` (0–5) | case-insensitive substring across visible files (workspace or absolute tmp path); text files >1 MB skipped, docs extracted (up to 25 MB); matches `rel:line[ [page N]]: text`, context `-`, `--` separators; caps 80 matches / 24k chars |
| `outline` | `path` | text/Markdown headings or first 40 lines; documents: metadata + outline (PDF bookmarks or page starts, DOCX/ODT headings, PPTX slide titles, XLSX/ODS sheet names, EPUB headings) with virtual line/page refs; output clipped 24k |
| `extract` | `from`, `to` | extract document/text text to a new workspace plain-text file with page/section markers; returns only summary (path, lines/chars), not content |
| `archive` | `action: list\|create\|extract`, `path`/`from`/`to`, `format?` | safe archives: list ZIP/TAR/GZIP; ZIP central directory is preflighted so symlink metadata is rejected before payload decoding; extract to a new workspace folder (rejects `..`, absolute paths, symlinks/hardlinks, duplicates, hidden entries skipped, ≤2000 entries, 25 MB/entry, 64 MB total, 50 MB input, no overwrite, rollback on failure); create ZIP or TAR.GZ from workspace file/folder (hidden files skipped) |
| `move` | `from`, `to` | move/rename inside workspace; refuses existing destination/root/`.trash`; creates parent; clears doc cache |
| `delete` | `path` | soft-delete → workspace `.trash/<epochMs>_<basename>` (recoverable), refuses root/hidden paths; clears doc cache |
| `copy` | `from`, `to` | copies any file inside workspace/tmp (e.g. chat attachment `savedPath` or session upload path) to workspace; binary-safe; refuses existing destination or hidden dest |
| `webfetch` | `url` | HTTP(S) GET timeout 20 s, returns HTTP status + body truncated 24k chars; outbound network allowed |

### Document extraction / editing (`lib/server/documents/`)

- Supported read/search/outline: plain text (UTF-8/UTF-16 BOM/heuristic, Windows-1251 fallback), PDF (text layer),
  DOCX/XLSX/PPTX, ODT/ODS/ODP, EPUB. Legacy `.doc/.xls/.ppt` (OLE binary) and password-protected OOXML return a clear
  unsupported notice; scanned PDFs get an empty-text warning (no OCR). XLSX uses cached values only; formulas are never
  evaluated. DOCX/PPTX/ODT extraction streams XML; tables become ` | ` rows.
- Format detection is by magic bytes (`%PDF-`, ZIP central directory with known entries, OLE header), not extension.
- Extraction runs in a spawned isolate with a 30 s timeout (kill on timeout); caps: 2M chars, 1000 pages/slides/sheets,
  8 MB XML chars/part, 4096 zip entries, 25 MB/entry, 64 MB total, 32 MiB per decoded PDF stream (Flate/LZW/RunLength);
  DTD/ENTITY declarations rejected; XML/zip handled by verified pure-Dart packages (see below). Extracted JSON cached at `tmp/doc_cache/<path-hash>.json` with
  path/size/mtime/version envelope validation; cache cleared at init and on session delete, invalidated on write/edit,
  cleared on move/delete. Session upload paths are read directly (no copy needed).
- Editing uses `pdf_document` `PdfEditor.replaceText` (incremental save; count 0 if font cannot encode replacement) and
  `package:xml` DOM text-node replacement across runs within a paragraph/cell/shared string, then `package:archive`
  repacks the container (all other entries copied byte-for-byte). PDF matches do not cross lines; OOXML/ODF matches do
  not cross paragraphs/cells; ODF `text:s`/tabs/line-break are not text-node editable.
- Dependencies (checked: verified pub.dev publishers, matching GitHub repos, pure Dart, no native SDK):
  `archive` 4.7.1 (publisher `taosengine.com`, `brendan-duncan/archive`), `xml` 7.1.0 (publisher `lukas-renggli.ch`,
  `renggli/dart-xml`), `pdf_document`/`pdf_graphics`/`pdf_cos` 16.5.2 (publisher `benmilanko.com`,
  `ben-milanko/dart-pdf`, Apache-2.0, text extraction/editing; no pdfium/Syncfusion/LibreOffice).
  `pdf_cos` is locally patched in `third_party/pdf_cos` via `dependency_overrides` to cap decoded PDF streams at
  32 MiB (see `third_party/pdf_cos/PATCHES.md`).
- `FileStore` (`file_store.dart`) has `modified()` used by cache invalidation. `WorkspaceTools` creates the shared
  `ScopedFileSystem`, `DocumentService`, tool map and keeps UI helpers (`workspaceFiles/Topics/Tree`, `readWorkspaceText`,
  `writeWorkspaceText`, `createWorkspaceTopic/Note`, `moveWorkspacePath`, `softDelete`). Future SAF hook unchanged.
- `copy` extraction + attachments lifecycle: see `files-attachments.md`.
