# Agent handbook: OpenCode Mobile Server

This folder is the durable, detailed documentation for anyone (human or AI agent) working on this project.
Read this index first, then the focused documents below. If you change behavior, update these docs in the same commit.

## Project at a glance

- **What it is:** a Flutter/Android app that runs a compact, OpenCode V2-compatible HTTP/SSE server
  (`shelf`) on the phone, so the **official OpenCode mobile app** (Android/iOS) can pair with it and chat
  through it like with a desktop `opencode serve`.
- **LLM backend:** OpenAI Chat Completions-compatible API. The primary, simplified path is **OpenCode Go**
  in OpenCode Console (`https://opencode.ai/inference/go/openai/v1`, model `deepseek-v4.1-flash` by default).
  Manual Base URL/model/provider is still available under an “Дополнительно” section.
- **Files:** app-private workspace (`.../files/opencode_mobile/workspace`) shown in the app's file tree
  with Markdown preview/editing and a Jupyter `.ipynb` notebook editor (Pyodide kernel). No access to
  the rest of the phone filesystem, no shell.
- **Agents:** selectable `build`, `plan` (read-only plan) and `explain` (explanation-first, read-only)
  profiles with server-side permission checks and deferred tool groups loaded via `tool_load`.
- **UI languages:** English and Russian (follows system locale; `lib/l10n.dart`). Main README is
  English (`README.md`), Russian copy is `README.ru.md`.
- **Limits:** OpenCode Go usage meter ported from `OpenCodeLimitsMeter` (`lib/limits_meter/`), shown in the
  sidebar and a dedicated page. Sync is strictly opt-in and starts only after the user enters a device name.
- **Secrets:** API key, sync token and local server Basic-auth token are encrypted at rest with
  AndroidKeyStore (`enc:v1:...` in `settings.json`). See `security-secrets.md`.
- **Upstream path on the dev machine:** `/run/media/ivan/Data/Projects/Tools/UniversalOpenCodeServer`.
  The desktop meter upstream is `/run/media/ivan/Data/Projects/Tools/OpenCodeLimitsMeter`.

## Documents

| File | Contents |
| --- | --- |
| [architecture.md](architecture.md) | Repository layout, modules, startup lifecycle, persistence layout, data formats |
| [api-opencode.md](api-opencode.md) | Server HTTP/SSE API implemented for the official client, auth/pairing, wire shapes, session semantics |
| [llm-and-tools.md](llm-and-tools.md) | LLM client, OpenCode Go catalog, model identity prompt, tool loop, system prompt, AGENTS.md |
| [files-attachments.md](files-attachments.md) | Workspace, file tools, per-session uploads, attachment adoption, copy/delete/fork cleanup, limits |
| [limits-meter.md](limits-meter.md) | Limits Meter mobile port, upstream mapping/update process, sync protocol, device-name opt-in, caching |
| [security-secrets.md](security-secrets.md) | Keystore encryption, settings schema/migration, network exposure, key handling rules |
| [ui.md](ui.md) | Flutter UI structure, sidebar sections, files screen, limits page, palette, launcher icon, emulator notes |
| [testing-and-ops.md](testing-and-ops.md) | Commands, tests, live sync smoke tool and mandatory cleanup, build/APK/signing, git workflow |
| [roadmap-and-gotchas.md](roadmap-and-gotchas.md) | Known limitations, intentionally excluded features, backlog, debugging gotchas/history |

## Hard invariants (do not break without an explicit product decision)

1. **Sandbox only:** tools read/write only inside the app workspace and the server `tmp` directory.
   No shell/PTY, no full-filesystem permission (`MANAGE_EXTERNAL_STORAGE`), no SAF outside the app.
2. **No secrets in logs, HTTP API, sync payload, or git.** Never print/paste API keys or sync tokens;
   never add them to docs/tests/fixtures. `settings.json` must store only `enc:v1:...` secrets on device.
3. **Sync is opt-in by device name.** `limits.deviceName` defaults to `""`; no sync POST may happen until
   the user explicitly saved a non-empty device name (plus URL/token/deviceId). First send only after that.
4. **Sync transport:** HTTPS only (HTTP only for localhost), redirects disabled, 4 s timeout, at least
   600 s between rounds, only `device/name/day_start_hour/days` in payload. On any live test against a real
   sync server, delete the temporary test device record and verify it is gone afterwards.
5. **Prompt uploads idempotency:** `POST /api/session/{id}/prompt` is idempotent by message ID; preserve
   this and the per-session single-run guard (see `api-opencode.md` and cost notes there).
6. **Session attachments isolation:** new prompt attachments are moved/materialized into
   `tmp/sessions/<sessionId>/uploads/`; deleting a session removes that directory; staged files in
   `tmp/uploads` older than 24 h are cleaned at init. Do not put chat uploads into the notes workspace
   unless the user/model explicitly extracts them with the `copy` tool.
7. **Version/update rules:** keep `lib/limits_meter/` files aligned with upstream names and update
   `lib/limits_meter/UPSTREAM.md` when porting; update these docs and commit (git is active here).
