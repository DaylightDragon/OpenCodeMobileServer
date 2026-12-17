# Testing, builds, git and operations

## Commands

From project root `/run/media/ivan/Data/Projects/Tools/UniversalOpenCodeServer`:

```bash
flutter analyze                                  # must be "No issues found!"
flutter test                                     # 21 tests currently (all must pass)
flutter build apk --debug                        # incremental ~8-15 s (first build downloads NDK/SDK, ~13 min)
flutter build apk --release                      # ~15-35 s incrementally; output ~54 MB
```

Outputs: `build/app/outputs/flutter-apk/app-debug.apk`, `app-release.apk`. Release is signed with debug keystore (see
security doc) and not debuggable. Release APK is what to install on a real phone for real API keys.

Project path for tools: always use the real path (ASCII, avoids analyzer LSP crash from Cyrillic paths).
If analyzer ever hangs/crashes on path encoding, copy project to `/tmp` or run `flutter test` (compiler) directly.
Git is active (`main` branch, user `DaylightDragon`); commit often with clear messages; do not commit build outputs or secrets
(`.gitignore` excludes build/.dart_tool/.idea/iml). Never commit a real API key or sync token; grep `oc_sk_` should only find
docs/test fake strings.

## Automated tests

- `test/server_contract_test.dart`
  - `OpenCode V2 contract end-to-end with a mock OpenAI provider`: auth (401/200), pairing, project/location/model/agent/
    fs list/find, SSE subscription, session create idempotency, prompt→tool `read`→final text, provider request shape
    (tools, bearer, messages), transcript REST + persistence + token usage, active empty, `/wait`, inbox empty, prompt
    idempotent retry (no extra provider call), rename/archive/unarchive/model/agent, upload/read/403 escape,
    fork/delete, 404 push, cleanup. Creates its own `README.md`/`notes/todo.txt` fixture after init.
  - `notes workspace tools stay inside the app directory`: all tools, `.trash` soft delete, traversal refusal, topics,
    outline/grep context/ranged read.
  - `attachments: images reach the model, files are read in slices, vision toggle works`: mock provider parses attached
    session path from prompt, verifies `image_url`, text attachment moved into `tmp/sessions/ses_att1/uploads/notes.txt`
    (original staging deleted), inline image saved as file (`savedPath`), `copy` extracts image into workspace bytes-equal,
    delete session removes session upload dir while extracted copy stays, vision toggle off hides `image` capability and
    sends text notice.
  - `OpenCode catalog exposes only Chat Completions models with variants`: parser filters Claude/Grok/Gemini, maps image
    capability according to vision flag, variants low/high/max, limits, UTC release date.
- `test/agents_notebook_test.dart`
  - agents: `/api/agent` build/plan/explain, explain prompt read-only tools, plan write denial, build `tool_load` enables
    notebook tools in the next step;
  - notebooks: create/edit/revision conflict, run cell/upTo/from/all, outputs persisted to .ipynb, read cell, micropip
    package manifest/env file, invalid package/path rejection, error output, timeout restart, kernel switch/dispose,
    interrupt, unavailable-kernel error;
  - workspace bytes import (`writeWorkspaceBytes`): writes binary, emits `workspace.updated`, rejects traversal/hidden paths;
  - cell versions/same-cell conflict (including deleted cell), concurrent different-cell merges, tags persistence and
    `notebook_read` summary tags/version.
- Android intent handling (`IncomingFileHandler`) is compiled by `flutter build apk --debug`; manual device check:
  open/share a file with OpenCode Server, import into folder and replace an existing file.
- `test/document_tools_test.dart`
  - document read/search/edit, encodings/DTD rejection, safe archives, output token budget;
  - Flate-compressed PDF extraction + 32 MiB PDF stream-cap rejection; ZIP symlink-metadata preflight rejection.
- `test/limits_meter_test.dart`
  - pricing (deepseek/kimi, reasoning billed at output, peak multiplier, plan limits, long-context overrides are ported
    in upstream tests but only core cases here; add if touching pricing),
  - day boundary 05:00,
  - sync URL validation (http non-localhost rejected, https/localhost accepted; redirects disabled in code),
  - settings encryption at rest + legacy plaintext migration (fake `_ReverseCipher`; asserts raw JSON has no secrets),
  - tracker with local `HttpServer`: no sync before device name, API usage meters, local pricing 0.6%, first sync after
    name with payload and combined today including “Desktop” device 1.25%, second refresh within 10 min no extra POST,
    clearing name stops sync and returns own 0.6%.

Run single test: `flutter test test/server_contract_test.dart` or `flutter test --plain-name "<name>"`.

## Live smoke for sync (`tool/limits_sync_smoke.dart`)

```bash
dart --packages=.dart_tool/package_config.json tool/limits_sync_smoke.dart
```

- Reads desktop meter config `~/.config/opencode-limits-meter/config.json` (sync_url, sync_token, refuses real device id).
- Pushes temporary device `code-test-<millis>` / `CodeTesting (temp <millis>)` with today 0.01, verifies present via list,
  always deletes in `finally`, verifies absent in delete response and list. Prints only statuses/counts (never token).
- **After any live sync test ensure the test device is gone from remote storage.** Last executed run: devices went 2→3→2;
  `cleanup verified: test device code-test-1797461437356 removed`.
- If live cleanup ever fails/script is interrupted: manually call sync DELETE with token:
  `curl -X DELETE -H "Authorization: Bearer $SYNC_TOKEN" "<sync_url>?device=<test-id>"` (token from local desktop
  config; do not echo it), or use `syncDelete` from Dart. Verify with `syncList`.
- The script may fail if Vercel/Upstash unreachable; network timeout is 4 s per request, 15 s API for usage/model.

## Real device / emulator verification flows

1. Build/install debug: `adb -s emulator-5554 install -r build/app/outputs/flutter-apk/app-debug.apk`; launch via
   `adb shell am start -n dev.opencode.mobile.opencode_mobile_server/.MainActivity`.
2. Check settings encryption: `adb shell run-as <pkg> cat files/opencode_mobile/settings.json` (secrets must be `enc:v1:`).
3. Host forward and client check: `adb forward tcp:14096 tcp:4096`, then Basic auth `opencode:<token>` `/api/info`.
4. Official OpenCode client APK: official GitHub release `anomalyco/opencode-mobile` (tested `android/v0.9.8`,
   `/tmp/opencode-client/opencode-android.apk`), package `ai.opencode.mobilecode`. Pair using deep link
   `opencode://pair?code=<code>&url=http%3A%2F%2F<lan-ip>%3A4096&name=OpenCode%20Mobile` via `am start -a VIEW -d ...`,
   tap Pair; or manual entry `http://127.0.0.1:4096` + login `opencode` + password token. Verified E2E with mock provider:
   official app listed project «Mobile Workspace», sent prompt, called tools, displayed response; real OpenCode Go with
   temp key verified via app server on emulator (`deepseek-v4.1-flash`, reply «Привет», tokens input 1502/output 4).
5. Real provider check rules: only model requested by user (`deepseek-v4.1-flash`), default/low reasoning; avoid extra
   test calls; never print key; remove temp key files/config from emulator afterwards (reset to mock/empty settings).
6. Sync live check: see smoke tool; ensure deletion.

## Build prerequisites and environment

- Flutter 3.47.5 stable, Dart 3.13.4 (system Flutter SDK `/run/media/ivan/Data/Software/Fedora/FlutterSdk`).
- Android SDK `/run/media/ivan/Data/Software/Fedora/AndroidSDK` (compileSdk/targetSdk from Flutter, minSdk template, Java 25
  via Android Studio JBR works; Gradle 9.3.1 wrapper; NDK 28.2 installed during first build, CMake 3.22.1, platform 35
  installed automatically by Flutter NDK/template; platforms 36/37 present).
- Dependencies: `shelf`, `http`, `path_provider`, `qr_flutter`, `url_launcher`, `archive`, `xml`, `pdf_document`,
  `pdf_graphics`, `flutter_localizations` (SDK), `flutter_svg` ^2.6.0 (MIT; `xml` overridden to already-used 7.1.0 because vector_graphics_compiler caps it at <=7.0.1; verified by build/test) (+ transitive; `shared_preferences`, `crypto`, `path` were removed as unused). `pdf_cos` is overridden
  to the local `third_party/pdf_cos` patch (32 MiB stream cap). Dev: `flutter_test`, `flutter_lints`, `cupertino_icons`.
  Kotlin Android plugin is 2.4.21 (fixes CVE-2026-53914); Gradle wrapper has a pinned `distributionSha256Sum`.
- Build jank: first build downloaded NDK 28.2 (~2.2 GB), took ~13 min and got interrupted once during move; subsequent
  builds fast. If build backgrounded, wait for completion notification; don't poll aggressively.
- Emulator window/adb notes in `ui.md`. Never touch AVD `Max1` unless the user explicitly says so; user has
  `Pixel_8_Pro_DEV` and `CodeTesting`; in this session Pixel_8_Pro_DEV window scale issue was fixed via
  `scripts/start_pixel_emulator.sh`. Real device labels can differ.

## Git history (selected)

- `f6b9d82` functional baseline (OpenCode Go support, neutral prompt, catalog, files UI)
- `dec4eb0` neutral prompt/AGENTS.md/model catalog cache/sidebar redesign
- `0ba55ec` launcher icon concept B (+ `bfb0bb6` concepts, `0920745` model identity grounding)
- `dee6182` LimitsMeter port, sidebar limits, opt-in sync, Keystore secrets
- `a2f6968` smoke tool tidy
- later: attachment per-chat isolation & docs (see `git log --oneline`)

Before committing: `flutter analyze`, `flutter test`; check `git status` for accidental temp/key files; write concise commit
messages; update docs/agents and README when behavior changes.

## Runtime ops / data reset

- App data: `adb shell pm clear dev.opencode.mobile.opencode_mobile_server` wipes settings/sessions/workspace; reinstalling
  with `-r` keeps data. Changing server token breaks official client pairing; re-pair/manual entry after.
- Stop server in UI stops listening socket and foreground service; app auto-starts server on process launch via `_bootstrap`.
  Swiping app from recents may leave foreground service (START_STICKY) running; stop via UI to be safe.
- Logs are in-memory only; force-stop clears them. No crash logging/crash reporter.
- Sync storage: Vercel deploy `daylight-opencode-limits-sync` + Upstash Redis; token in desktop config and Vercel env
  `SYNC_TOKEN`; data key `oc-limits:devices`; delete test device via API as above; never wipe `all=1` in normal tests
  (would remove real Fedora/other device records).
