# Architecture

## Repository layout

```
lib/
  main.dart                 Flutter app shell: sidebar sections (Сервер, Подключение, OpenCode API, Лимиты Go, Файлы, Журнал)
  palette.dart              Graphite/steel palette (flat surfaces, radius 4–5)
  l10n.dart                 English/Russian string table (system locale, `{placeholder}` templates)
  notes_screen.dart         Full-screen file tree + Markdown viewer/editor (named NotesScreen for historical reasons)
  notebook_screen.dart      Jupyter .ipynb editor: cells, outputs, run/stop, SSE state sync
  notebook_outputs.dart     Rich output widgets (PNG/JPEG/SVG, Markdown, HTML tables, text)
  markdown_view.dart        Lightweight Markdown renderer (headings, lists, checkboxes, code, tables, quotes)
  limits_controller.dart    Bridge: collects token records from sessions, owns LimitsTracker + 5-min timer
  limits_page.dart          “Лимиты Go” UI: today %, windows, history, sync devices, settings
  limits_meter/             Pure-Dart port of OpenCodeLimitsMeter (see limits-meter.md)
    config.dart, daytime.dart, api.dart, pricing.dart, sync.dart, tracker.dart, UPSTREAM.md
  server/
    open_code_server.dart   HTTP routes, auth/pairing, SSE, session/inbox/run loop, prompt attachment adoption, uploads cleanup
    agents.dart             build/plan/explain profiles, permission rules, tool_load schema
    notebook.dart           nbformat 4 model (cells, outputs, metadata, packages)
    notebook_kernel.dart    NotebookKernel interface (Pyodide on Android, fake in tests)
    notebooks.dart          NotebookManager: .ipynb persistence, runtime state, run modes, env manifests
    pyodide_kernel.dart     MethodChannel client for the hidden WebView Pyodide kernel
    llm.dart                OpenAI Chat Completions streaming client (SSE + JSON fallback, tools, reasoning_effort, headers)
    tools.dart              WorkspaceTools facade: tool registry + UI workspace helpers
    file_scope.dart         ScopedFileSystem: shared workspace/tmp path resolution, hidden checks
    file_store.dart         FileStore abstraction + LocalFileStore (only implementation; future SAF/all-files hook, modified())
    tools/
      tool.dart             ToolResult, ToolContext, limits, Tool interface
      fs_tools.dart         read/write/edit/mkdir/list/find/grep/outline/move/delete/copy/webfetch/extract
      archive_tools.dart    archive action list/create/extract (ZIP/TAR/GZIP limits and path/symlink guards)
      notebook_tools.dart   notebook_create/read/edit/run/interrupt/restart/install (deferred group)
    documents/
      document_text.dart    DocLine/DocOutlineEntry/ExtractedDocument (JSON for cache/isolate)
      text_decoder.dart     UTF-8/UTF-16/Windows-1251 decoding, binary sniff
      document_service.dart isolate extraction/edit, tmp/doc_cache, DocumentService load/editIfDocument
      extractors.dart       magic sniff + dispatch + binary/OLE notices
      ooxml_extractor.dart  DOCX/XLSX/PPTX streaming extraction
      odf_extractor.dart    ODT/ODS/ODP extraction
      pdf_extractor.dart    PDF text-layer extraction (pdf_document/pdf_graphics)
      epub_extractor.dart   EPUB spine/XHTML extraction
      document_editor.dart  in-place PDF editor + XML text-node replacement + ZIP repack
      zip_support.dart      ZIP central-directory preflight + checked decode/read/rebuild, XML size/DTD guards, ExtractionLimits
      text_sink.dart        capped lines/outline/warnings builder
third_party/
  pdf_cos/                local patched pdf_cos 16.5.2 via dependency_overrides (32 MiB decoded-stream cap; PATCHES.md)
    store.dart              SessionRecord + JSON persistence (sessions.json)
    settings.dart           LlmConfig, LimitsConfig storage, ServerSettings with encrypted secrets
    secret_cipher.dart      SecretCipher: AndroidKeystoreCipher (MethodChannel) / PlainSecretCipher for non-Android tests
    events.dart             Broadcast EventBus for SSE
    util.dart               IDs, time, JSON helpers, path normalization/inside-root checks, atomic writes
android/app/src/main/
  AndroidManifest.xml       permissions, label “OpenCode Server”, adaptive icon, allowBackup=false, usesCleartextTraffic=true
  kotlin/.../MainActivity.kt         method channels: keepalive, secure encrypt/decrypt, pyodide kernel
  kotlin/.../PyodideKernelEngine.kt  hidden sandboxed WebView running Pyodide (0.27.8 CDN), Python rich-output helper, polls events
  kotlin/.../ServerKeepAliveService.kt  foreground service (dataSync/specialUse) with notification
  kotlin/.../SecretVault.kt         AES-256-GCM AndroidKeyStore encryption for settings secrets
  res/mipmap-*/ic_launcher*.png, mipmap-anydpi-v26/*.xml, drawable/ic_launcher_foreground.xml,
  drawable/ic_launcher_monochrome.xml  launcher icon concept B (brackets + port)
assets/icon_concepts/       SVG/PNG drafts of concepts A/B and preview.png (C was removed)
scripts/start_pixel_emulator.sh   workaround for HiDPI AVD window size (sets window.scale=0.29 before launch)
test/
  server_contract_test.dart       HTTP contract + tools + attachments + catalog parser
  document_tools_test.dart        document read/search/edit, encodings, archive safety, output budget
  agents_notebook_test.dart       agent prompts/permissions, tool_load, notebook model/tools/fake kernel
  limits_meter_test.dart          pricing/day/sync/secure settings/tracker sync opt-in
tool/limits_sync_smoke.dart       manual live sync smoke (reads desktop meter config; always deletes test device)
docs/agents/               this documentation
README.md                  user-facing overview (Russian); this folder is the detailed agent reference
```

## Runtime composition

1. `main()` runs `OpenCodeMobileApp` → `ServerHomePage` state (`_ServerHomePageState`).
2. `_bootstrap()`:
   - gets app support dir (`getApplicationSupportDirectory()`), `dataDir = <support>/opencode_mobile`;
   - constructs `OpenCodeServer(dataDir: dataDir, onLog: _appendLog)` and awaits `server.init()`;
   - refreshes network interfaces, calls `server.start(preferredPort: 4096)` (tries 4096..4107);
   - starts foreground service via `MethodChannel('opencode_mobile_server/keepalive')` (`start`, port);
   - populates model settings text controllers;
   - creates `LimitsController(server, dataDir)` and `unawaited(limits.init())` (first refresh + 5-min timer);
   - refreshes workspace topics/files.
3. UI listens to server/limits via `setState` and `ListenableBuilder`; lifecycle `resumed` refreshes workspace files.
4. `dispose()` disposes limits timer, stops server/foreground service and `bus`.
5. `OpenCodeServer` is a single instance per app process; it owns `ServerSettings`, `SessionStore`, `EventBus`,
   `OpenAiCompatibleClient`, `WorkspaceTools` (with shared `DocumentService` + `tmp/doc_cache` cleanup), HTTP server,
   active-run maps, model catalog cache, pairing codes.

## Data directory layout (Android)

`getApplicationSupportDirectory()/opencode_mobile/` (Android path:
`/data/user/0/dev.opencode.mobile.opencode_mobile_server/files/opencode_mobile/`):

```
settings.json         server token, serverName, llm config, limits config/device state (secrets encrypted enc:v1:)
sessions.json         {version:1, sessions:[...]} — all chats, messages, pending inbox
limits_models_cache.json  cached public Go model catalog for limits pricing (fetched_at_ms + models), no secrets
workspace/            user-visible files (notes/docs/code); hidden .trash/ is soft-deleted files
tmp/
  uploads/            client upload staging (24h cleanup at init)
  sessions/<sessionId>/uploads/   per-chat attachments (cleaned when session deleted; orphan dirs cleaned at init)
  doc_cache/          extracted document JSON cache (cleared at init and on session delete; validated by path/size/mtime)
  notebook_envs/      <envId>.json per-notebook environment manifests (backend, python, packages, notebook)
```

`settings.json` logical shape (actual saved values of secrets are `enc:v1:<...>`):

```json
{
  "token": "<protected local server basic-auth password>",
  "serverName": "OpenCode Mobile",
  "llm": {
    "baseUrl": "https://opencode.ai/inference/go/openai/v1",
    "apiKey": "<protected oc_sk_...>",
    "model": "deepseek-v4.1-flash",
    "providerId": "opencode-go",
    "providerName": "OpenCode Go",
    "contextLimit": 128000,
    "maxOutput": 8192,
    "vision": true
  },
  "limits": {
    "deviceId": "", "deviceName": "", "syncUrl": "",
    "syncToken": "<protected shared SYNC_TOKEN>",
    "plan": "go", "dailyBudgetPercent": 3.3333333333333335,
    "dayStartHour": 5, "historyDays": 14, "syncIntervalSec": 600,
    "apiBase": "https://opencode.ai", "refreshIntervalSec": 300
  }
}
```

Note: `LimitsConfig.toJson()` omits `syncToken`; `ServerSettings.save()` adds it encrypted.

## Session/run model (summary)

- `SessionRecord` (`store.dart`): `id, parentID, projectID, title, directory, agent, model{id,providerID,variant?},
  cost, tokens{input,output,reasoning,cache{read,write}}, created, updated, idleMs, viewedMs, archivedMs,
  messages[], pending[]`.
- `infoJson()` emits OpenCode `Session.Info` shape; messages are stored in OpenCode V2 message shape
  (`user`/`assistant` with `content` parts `text`/`reasoning`/`tool`). See `api-opencode.md`.
- Running is in-memory: `_activeSessions`, `_controls[sessionId]` (`_RunControl{cancelled, client}`), `_runs`.
- Session has `agent` (build/plan/explain) and persisted `toolGroups` (deferred groups enabled by `tool_load`).
- Notebook runtime state (running cell, streaming outputs, kernel namespace) is in-memory in `NotebookManager`;
  persisted `.ipynb` outputs survive restart but kernel state does not (single active Pyodide kernel, switching notebooks disposes it).
- Prompt admission adds an inbox item, emits `session.inbox.enqueued`, kicks `_runSession` (fire-and-forget).
- `_runSession` loop: pop pending → append user message + title if unnamed → emit delivered/started →
  `_execute` (LLM/tool loop, up to 12 steps) → persist → emit succeeded/failed/interrupted.

## Persistence guarantees & trade-offs

- JSON files written atomically via `atomicWriteString` (temp + rename). No database.
- Sessions/messages/pending/toolGroups and notebook documents survive restarts. Active runs are **not resumed**
  after process restart; a saved pending item stays pending and will be drained on the next prompt for that session.
  Notebook kernels and `nextExecutionCount` are not resumed.
- API key/token decryption failures are swallowed at load (empty value) rather than crashing.
- Logs are in-memory only (`_logs`, max 120 lines in UI, no secret values); session titles etc. logged only partially.

## Updating docs

Whenever you add an endpoint, field, file, setting, background timer, cleanup rule, permission, or
user-visible flow, update the relevant file in `docs/agents/` in the same commit. Start at `README.md` in this folder.
