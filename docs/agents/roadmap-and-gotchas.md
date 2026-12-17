# Roadmap, known limitations, debugging gotchas

## Done / current capabilities

- Compact OpenCode V2 server compatible with official Android client: auth/pairing, REST snapshots, SSE, inbox/prompt
  idempotency, session CRUD/archive/fork/move/rename/model/agent/view/interrupt/wait/export, filesystem upload/list/read.
- OpenCode API / OpenCode Go key-only onboarding (auto base URL/provider/model default `deepseek-v4.1-flash`, Go catalog
  with all Chat Completions models, variants low/high/max via `reasoning_effort`, vision toggle, model identity prompt).
- OpenAI Chat Completions streaming provider client, tool loop (12 steps), reasoning/text deltas, usage accumulation.
- Neutral general-purpose assistant prompt, optional `AGENTS.md` workspace instructions, optional file organization
  guidance (`Учёба/<предмет>/<тема>/`, `Разное/`, inspect existing folders first).
- Workspace file tree + Markdown preview/editor, tools read/write/edit/mkdir/list/find/grep/outline/move/delete/copy/webfetch/extract/archive.
- Document tools: PDF/DOCX/XLSX/PPTX/ODT/ODS/ODP/EPUB text extraction + virtual line/page markers, outline, grep,
  CP1251/UTF-16 text decoding, in-place editing (PDF line-level; OOXML/ODF paragraph/cell XML replacement), safe
  ZIP/TAR/GZIP archiving, isolate + timeout + size/entry/path/symlink/DTD guards, ZIP metadata preflight and
  32 MiB PDF stream cap, `tmp/doc_cache`.
- Agents: build/plan/explain profiles with prompts, server-side permission checks, agent picker via `/api/agent`;
  deferred tool groups loaded with `tool_load` (core tools always present).
- Notebooks: `.ipynb` editor in Files, cell CRUD/run upTo/from/all, Jupyter tag folding (hide-input/hide-output/
  remove-cell), per-cell source versions with same-cell conflict chooser, background flush/resume reconciliation,
  streaming text outputs persisted to nbformat,
  rich outputs (matplotlib figures PNG, SVG/HTML/Markdown/Image via IPython display protocol, PNG/JPEG, Markdown
  output, HTML tables via native parser),
  Pyodide kernel in a hidden sandboxed WebView (CDN 0.27.8), micropip package install with per-notebook env manifest
  (`notebook_envs/`), fake-kernel tests; UI localized en/ru, README split EN/RU.
- Attachments: inline images vision, inline text decode, per-session upload isolation
  (`tmp/sessions/<id>/uploads`), adoption/move + path rewrite, cleanup on delete, fork copy, staging 24h cleanup, orphan
  cleanup, `copy` extraction into workspace.
- LimitsMeter port: usage meters, local pricing-based today %, history, sync opt-in after device name, sidebar meter +
  full page, 24h models cache, 60s API/600s sync throttles, 5-min controller timer.
- AndroidKeyStore encryption for all secrets + backup disabled + migration; release build; launcher icon B; graphites UI;
  git + docs/agents.

## Backlog / not implemented

- **Tool permission confirmations** using OpenCode V2 permission requests (currently `/api/permission/request|form` return
  empty and replies are 204; model executes allowed tools without approval). Agent rules support deny/allow only; `ask`
  is treated as not denied. Planned policy per tool/path.
- **Notebooks**: micropip installs pure-Python PyPI wheels and Pyodide-built packages only (no native C/Rust builds or sdists; no arbitrary PyPI native packages); LaTeX/HTML MathJax is shown as raw text, arbitrary non-table HTML is stripped to text, very large base64 images are not downsized; no workspace file bridge
  into the virtual FS (code can create files only in MEMFS); Pyodide assets are fetched from CDN at first kernel start
  (needs network, ~seconds); interrupt/restart disposes the WebView and loses Python state; one active kernel at a time;
  kernel state is not resumed after app restart; Python code can use the network (no OS filesystem/app-data access).
- **Local MCP server** for file read/write configured by app; `/api/mcp` currently empty.
- **Document generation** `.docx`/`.pptx` planned pure Dart OOXML/ZIP (no LibreOffice/desktop/MCP dependency), with in-app
  preview; not started. Reading/searching/outlining and limited in-place editing of PDF/DOCX/XLSX/PPTX/ODT/ODS/ODP/EPUB
  are implemented (see `llm-and-tools.md`). Legacy OLE `.doc/.xls/.ppt`, OCR for scanned PDFs, RTF, `.odg`/`.odf`-flat
  variants and deep PDF layout/table fidelity are not supported.
- **Anthropic Messages / OpenAI Responses / Gemini generate-content** providers not supported (only Chat Completions).
  Free `-free` OpenCode models may be 403 outside official clients.
- **Shell/PTY/full filesystem/SAF/all-files access** intentionally excluded by user constraint. FileStore abstraction is a
  future hook if policy changes. `/api/session/{id}/shell` → 501; no `/api/pty`; no terminal UI.
- **Revert/compaction** endpoints are no-op stubs; no subagents/background tasks; `compact` doesn't call LLM; `generate`
  endpoint absent; voice/push/media blobs absent (`/api/experimental/media` 404; push disabled intentionally so client
  skips registration); forms/Integrations OAuth not implemented.
- **Auto-title generation by model** not implemented (local first-message title, <=60 chars; old `README`/`todo` seeds from
  older versions may remain on devices; new workspaces empty).
- **LimitsMeter**: desktop snapshot fallback (`estimate_today_from_snapshots`) omitted; no history/sync CLI UI for delete
  (API functions exist; smoke tool uses them); local usage includes only chats through this server (not other OpenCode
  clients on the phone); API usage polling while app alive only; no cost display in $ (only %); no migration of desktop
  state/config files (mobile config has own deviceId; user must enter device name/sync URL/token/API key).
- **Security hardening ideas**: Keystore already done; optional FLAG_SECURE for sensitive screens, loopback-only server
  toggle, TLS/local token protection, encrypted sessions/workspaces, rate-limit pairing/API, proper production signing
  key, `include_usage` stream option for providers that support it (currently local usage may under-report), context
  trimming/compaction to control costs, image re-send warnings.
- **UI**: Files screen no drag-and-drop/multi-select/file search inside file; no trash restore UI; no session list in app
  (official client is the chat UI); no file viewer for binary/images (only text/Markdown); Markdown renderer partial;
  sidebar Files counts require refresh/lifecycle resume; pairing QR is hidden below top on tiny emulators but works.
- **Tests**: no Flutter widget tests; no live-provider automated test (manual verified); limits pricing tests cover core
  cases not every upstream override; Android Keystore path tested manually on emulator (unit test uses reverse cipher).

## Gotchas / debugging notes (from real issues)

- **Error “Account authentication is unavailable” on phone**: provider-side auth/route issue, not prompt. Check Base URL is
  exactly `https://opencode.ai/inference/go/openai/v1` (Go), key valid & Models Request, Go subscription covers key, model
  from Go list. Missing `x-opencode-session` gives `400 MissingSessionID`; we added header + custom UA. Temp key tested OK.
- **Only one model shown earlier**: server used to synthesize single configured model; now `/api/model` fetches Go catalog
  (cached 10 min, in-flight dedupe, fallback). All variants show “По умолчанию” because that label is the current
  reasoning level; tap label to choose Low/High/Max. Selected model/variant stored in `session.model` and applied.
- **Model claims “I am Claude”**: hallucination, not prompt/leak; prompt used to omit identity. Fixed by adding configured
  model ID/provider line and instruction not to invent vendor. Existing old chats keep old messages; new replies grounded.
- **Old README/todo with “notes workspace”**: seeded by old version; new version never creates them, does not auto-delete
  user files; remove in Files. Core behavior lives in code; optional `AGENTS.md` is read but not seeded.
- **Garbled huge emulator window**: KDE scale 2 + AVD skin 1469×3104 with `window.scale=-1`; set 0.29 in
  `emulator-user.ini` before launch; emulator resets to -1 on exit; use `scripts/start_pixel_emulator.sh`.
- **Old temp key cleanup**: `/tmp/oc_test_key`, `/tmp/emu_settings.json` etc were removed; no real keys in repo; emulator
  settings reset to mock then migrated encrypted. Always grep project for `oc_sk_` (only fake docs/test values allowed).
- **Prompt attachments path in tests**: mock provider must parse session upload path from user text (old `/tmp/uploads`
  path no longer valid after adoption move). Test does this via regex on text parts (content may be a list due images).
- **Settings constructor override bug**: `ServerSettings.loadOrCreate()` must keep constructor-provided `llm` when raw file
  has no `llm` key (fixed; tests rely on custom provider config on fresh temp dir).
- **Keystore tests**: Android method channel unavailable in host `flutter test`; `PlainSecretCipher` fallback is used,
  never assume file has `enc:v1` in host tests unless using fake `_ReverseCipher`.
- **SSE buffering**: shelf_io needs `context: {'shelf.io.buffer_output': false}` on SSE response or events never flush.
- **Shelf URL path**: `request.url.path` has no leading `/`; code normalizes before route matching. Don't revert.
- **Limits sync test**: never use real device ID/name; always delete `code-test-*` record; local desktop config holds
  token — don't print it. Script `tool/limits_sync_smoke.dart` does cleanup in finally and prints verification.
- **`syncPush` legacy**: only `syncPushRequest` exists now (async wrapper closes own client); don't call removed `syncPush`.
- **Android foreground service**: stays START_STICKY after recents swipe; battery idle low (no polling loops; SSE heartbeat
  only while clients connected; limits timer 5 min); user can Stop server in UI. Battery setting “Не ограничено” is
  appropriate while using server; exact drain not measured.
- **Release debug-signing**: `flutter build apk --release` works but uses debug keystore in template; non-debuggable, fine
  for personal testing; do not treat as production-signed.
- **Path with Cyrillic** caused analyzer LSP crash early on; now project moved to ASCII path
  `/run/media/ivan/Data/Projects/Tools/UniversalOpenCodeServer`; keep it there.
- **Max1 AVD**: user explicitly asked not to touch it; scripts exclude Max1 from scale edits.
