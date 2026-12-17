# AGENTS.md — project instructions

Before making changes in this repository, read the agent handbook index:

**`docs/agents/README.md`**

Then read the focused docs relevant to your task:

- `docs/agents/architecture.md` — module map, data directory, persistence, run model
- `docs/agents/api-opencode.md` — OpenCode V2 compatible HTTP/SSE API and behavior
- `docs/agents/llm-and-tools.md` — provider client, OpenCode Go catalog, prompt, tools
- `docs/agents/files-attachments.md` — workspace, tools, per-chat uploads/cleanup, extracting attachments
- `docs/agents/limits-meter.md` — OpenCodeLimitsMeter port, sync protocol, sidebar limits page
- `docs/agents/security-secrets.md` — AndroidKeyStore encryption, secrets, network exposure, safe testing
- `docs/agents/ui.md` — Flutter UI structure, palette, icon assets, emulator notes
- `docs/agents/testing-and-ops.md` — commands, tests, build, live sync smoke cleanup, git workflow
- `docs/agents/roadmap-and-gotchas.md` — limitations, backlog, past debugging pitfalls

Key rules (details in the docs):

1. Keep tools sandboxed to the app workspace + tmp; no shell/PTY/full-FS/SAF. Do not re-enable them.
2. Never log, print, commit, or send API keys/sync tokens. Secrets at rest must stay AndroidKeyStore-encrypted
   (`enc:v1:`); never store them plaintext in `settings.json` on Android.
3. Limits sync is opt-in: nothing is sent before the user explicitly saves a non-empty device name.
   After any live sync test, delete the temporary test device record and verify it is gone.
4. Prompt path attachments are per-chat (`tmp/sessions/<sessionId>/uploads`); deleting a session removes its folder.
   Keep prompt idempotency and single-run guard intact.
5. Keep `lib/limits_meter/` structured like upstream `OpenCodeLimitsMeter` and update `UPSTREAM.md` when porting updates.
6. Run `flutter analyze` and `flutter test` before committing; update `docs/agents/` and `README.md` with behavior changes.
   User-facing README is English (`README.md`); keep the Russian version in `README.ru.md` with a link
   between them. UI strings live in `lib/l10n.dart` (English + Russian, follows the system locale).
7. Do not touch the `Max1` emulator/AVD unless the user explicitly asks. Avoid opening emulator/native windows when asked
   to work headlessly.
8. Python notebook code runs only in the Pyodide/WebView sandbox (`PyodideKernelEngine`): keep the WebView
   without JavaScript interfaces, file/content URL access and navigation; do not add a native CPython/shell runtime.
   Agents `plan`/`explain` are read-only via server-side permission checks, not just prompt text.
