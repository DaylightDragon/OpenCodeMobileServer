# Security, secrets and privacy

## Secret inventory and storage

| Secret | Where in memory | At rest |
| --- | --- | --- |
| OpenCode API key `oc_sk_…` (`llm.apiKey`) | `ServerSettings.llm.apiKey`, sent as `Authorization: Bearer` to configured Base URL (OpenCode) | `settings.json` → `llm.apiKey` as `enc:v1:<base64(iv|ciphertext|tag)>` |
| Sync token `SYNC_TOKEN` (`limits.syncToken`) | `ServerSettings.limits.syncToken`, sent only as Bearer to sync URL | `settings.json` → `limits.syncToken` encrypted `enc:v1:…` |
| Local server Basic-auth token/password (login `opencode`) | `ServerSettings.token`, given to official client via pairing or manual entry | `settings.json` → `token` encrypted `enc:v1:…` |
| Device ID (`limits.deviceId`) | not secret, sync identifier | plain in `limits.deviceId` |
| Pairing code | in-memory `_pairingCodes` only, single-use, 5 min | never written |
| Limits model cache | public data | `limits_models_cache.json` |
| Session messages/tokens/files | `sessions.json`, workspace, tmp | plain (app-private) — may contain chat text/attachments, not provider keys |

### Encryption implementation

- Android: `SecretVault.kt` uses AndroidKeyStore alias `opencode_mobile_server_master_v1`, AES-256-GCM,
  randomized IV 12 bytes, tag 128 bits, output Base64(iv|ciphertext) wrapped by Dart `AndroidKeystoreCipher` with prefix
  `enc:v1:`. Key generated once, non-exportable, hardware-backed where available.
- Dart channel: `MethodChannel('opencode_mobile_server/secure')` methods `encrypt {plain}` / `decrypt {data}`;
  errors return only exception class name (never plaintext/ciphertext). `MainActivity.configureFlutterEngine` registers it.
- `SecretCipher` abstraction (`lib/server/secret_cipher.dart`): `AndroidKeystoreCipher` on Android, `PlainSecretCipher`
  only for non-Android hosts/unit tests; `_ReverseCipher` test-only fake in `limits_meter_test.dart`.
- `ServerSettings.loadOrCreate()` detects legacy plaintext values (not starting `enc:v1:`), decrypts protected fields,
  and rewrites `settings.json` encrypted. Missing/short token regenerates a 40-char random token (old client pairing breaks).
  Decryption failure returns `''` instead of crashing (user re-enters key; token regenerates if <16 chars).
- `ServerSettings.save()` protects all three secrets every save. On Android encryption happens via Keystore; on host
  tests plaintext (never use host dev with a real production secret unless you delete data).

### Verified facts (emulator test)

- After migration, `files/opencode_mobile/settings.json` contained no `test-key` and no old token plaintext; `token` and
  `llm.apiKey` had `enc:v1:` prefix; old local token still authenticated `/api/info` after restart (decryption works).
- API key/sync token are never logged: `_log` calls log only listening URL, session IDs (partial), model/provider names,
  generic errors, pairing redeemed marker (no code). `run failed` logs provider error message (could theoretically include
  echoed data from provider, not our key). Logs live in memory only (`_logs` list, not persisted).
- No server endpoint returns settings; `/api/info` exposes version/pid/urls/tmp path only. Pairing response gives only
  local token + device name, never upstream API key. Sync payload contains only device/name/day_start_hour/days.

## Notebook Python sandbox

- Python executes as Pyodide (CPython/WASM) inside a hidden WebView created by `PyodideKernelEngine` (`MainActivity`
  channel `opencode_mobile_server/pyodide`). The WebView has no `addJavascriptInterface`, `allowFileAccess=false`,
  `allowContentAccess=false`, file URL cross-access disabled, navigation blocked (`shouldOverrideUrlLoading` returns true),
  and no Flutter asset/file URL bridge. Python's `open()`/`os` only see Pyodide MEMFS (virtual, in-memory); app-private
  files like `settings.json`, workspace attachments and sessions are not reachable from notebook code.
- Events are pulled by polling `drainEvents()` from Kotlin and forwarded over the method channel; page JS has no native
  bridge methods. The Pyodide loader/script and pip wheels come from the internet (CDN/PyPI) over HTTPS; notebook code
  can also make network requests from the WebView. Treat notebook code as untrusted-network-capable, not as offline.
- Rich notebook outputs are rendered in Flutter, not executed as HTML/JS: SVG via `flutter_svg` (vector_graphics, no
  script execution), HTML tables parsed into a native Flutter `Table`, other HTML stripped to text, Markdown via the
  existing renderer. PNG/JPEG base64 is decoded into memory images.
- Native CPython in the app process is intentionally not used: same UID would expose app files; do not add it without
  an OS-level isolation design. Kernel timeout/restart destroys the WebView.

## Android hardening in manifest

- `android:allowBackup="false"`, `android:fullBackupContent="false"`, `android:dataExtractionRules="@xml/data_extraction_rules"`
  excluding root/file/database/sharedpref/external from cloud-backup and device-transfer.
- No `MANAGE_EXTERNAL_STORAGE`/storage permissions; files are app-private sandbox only (workspace/tmp).
- `android:usesCleartextTraffic="true"` intentionally, because custom provider `http://` on LAN/localhost must work.
  Consequence: user-chosen `http://` Base URL sends the API key in cleartext; document/tell user to use HTTPS for real keys
  (only local Ollama/LM Studio could be http). Server itself is plain HTTP Basic auth on port 4096, bound to all interfaces.
- Release build is not debuggable (`debuggable` absent); debug build allows `adb run-as` reading settings/ciphertext
  (ciphertext still encrypted, but debug is for dev only). Release is currently signed with the debug keystore from the
  Flutter template (`signingConfig = signingConfigs.getByName("debug")` in `android/app/build.gradle.kts`) — suitable for
  personal sideload, **not** a production signing key; do not distribute as secure production app without a proper keystore.
- No `FLAG_SECURE`; screenshots of the app are possible (API key field is obscured; eye toggle reveals on request). Token
  reveal in status/manual pairing page is user-triggered. Consider FLAG_SECURE or per-field protection if hardening further.

## Network exposure

- Server binds `InternetAddress.anyIPv4:4096` (or next free port 4096..4107) so LAN pairing works. Anyone on the same
  network can reach `/api/*` but needs the local token (Basic `opencode:<token>`), 40 random chars. `/auth/connect/<code>`
  is unauthenticated by design, single-use, 5 min; brute-force impractical (24-char base64url, single use) but no rate limit.
- Tokens/traffic are plain HTTP: on untrusted Wi-Fi the local token/chat content can be sniffed; for same-phone use manual
  `127.0.0.1:4096` is safer (traffic still loops device). No TLS termination implemented.
- Pairing deep link `opencode://pair?code=...&url=http://<lan-ip>:4096&name=...` works only with non-loopback URL because
  official client rejects loopback-only links; manual entry allows `http://127.0.0.1:4096`.
- Server token stored in official client; changing token via settings resets client pairing (manual re-enter/pair again).
- Sync: HTTPS mandatory except localhost, redirects disabled (`followRedirects=false`, HTTP Request) so Bearer sync token
  cannot leak via 30x. Timeout 4s, response size cap 512KB, max 20? devices cap 32 parsed. No proxy handling.
- Upstream API key sent only to configured Base URL; model catalog/limits API requests go to `apiBase`/baseUrl; webfetch tool
  can access arbitrary http(s) URLs as model requests (no secrets attached).
- Sync server token is a shared secret: whoever has it can read all devices' names/daily percentages and overwrite/delete
  device records. Keep it private; rotate by setting new SYNC_TOKEN in Vercel and updating devices.

## Safe operating checklist for real device + real key

1. Install **release** APK (not debug); keep phone lock; do not enable USB debugging unnecessarily.
2. Use `https://opencode.ai/inference/go/openai/v1` (Go) — never `http://` with real key.
3. Prefer pairing/manual `127.0.0.1:4096` on same phone; on shared Wi-Fi understand local token exposure; stop server when
   not needed (`Сервер` → Остановить) to remove foreground service/port.
4. Never paste keys into docs/tests/chat/logs; in this project tests use fake keys only (`test-key`, `oc_sk_secret_key_123`).
5. For live sync tests use `tool/limits_sync_smoke.dart` and confirm test device deletion in output (`cleanup verified`).
6. Key loss/rotation: updating API key in UI re-encrypts; revoke old key in Console; sync token rotation requires updating
   Vercel env + each device's Limits settings.

## Dependency and parser hardening

### Audit results (2026-12-17)

- `pubspec.lock`: 71 hosted packages, all from pub.dev; `sha256` matched pub.dev for every package; no
  discontinued packages. OSV querybatch and pub.dev advisory API reported no active advisories for the locked
  versions. Historical advisories (`archive` < 3.3.8 path traversal/filename spoofing, `http` < 0.13.3 header
  injection) do not affect locked `archive` 4.7.1 / `http` 1.7.0.
- Licenses: 57 BSD-3-Clause, 8 MIT, 6 Apache-2.0; no GPL/AGPL/copyleft. New document packages have no build
  hooks; `archive`/`xml`/`pdf_*` have no network or process calls.
- Document dependencies: `archive` 4.7.1 (MIT), `xml` 7.1.0 (MIT; 7.2.0 requires Dart >= 3.14 while app is on
  3.13.4), `pdf_document`/`pdf_graphics` 16.5.2 (Apache-2.0), `pdf_cos` 16.5.2 (Apache-2.0, local path override).
- `pdf_cos` is overridden to `third_party/pdf_cos`, so pub no longer verifies its archive SHA-256 in
  `pubspec.lock`; re-run the audit and `PATCHES.md` review when updating `pdf_document`/`pdf_graphics`.
- Kotlin Android Gradle plugin is 2.4.21 (>= 2.4.20 fixes CVE-2026-53914 unsafe build-cache deserialization);
  AGP 9.1.0 had no OSV advisory at audit time; Gradle wrapper distribution SHA-256 is pinned in
  `android/gradle/wrapper/gradle-wrapper.properties`.

### Parser guards

- `decodeZipChecked` preflights the ZIP central directory with `ZipDirectory.headers(files: false)` and rejects
  symlink metadata and oversized declared entries before `ZipDecoder` reads payloads (avoids eager symlink
  decompression in `archive` 4.7.1, including on the main isolate).
- `pdf_cos` is locally patched in `third_party/pdf_cos` (Apache-2.0, see `PATCHES.md`): Flate/zlib, LZW and
  RunLength outputs are capped at 32 MiB per stream.
- Residual risk: document extraction still runs a pure-Dart parser over untrusted files inside a 30 s isolate;
  other filter/parser bugs could cause DoS (OOM/CPU), and attachment files from the client should be treated as
  untrusted input. Run `flutter analyze`/`flutter test` and an advisor scan when bumping dependencies.

## Known security gaps / ideas

- API key/sync token encryption relies on Keystore; if keystore key is invalidated (factory reset clears app data; some
  backup/restore cases) encrypted settings cannot be decrypted → key appears empty, token regenerated.
- No certificate pinning (not needed for opencode.ai), no proxy hardening, no rate limit on HTTP server/pairing codes.
- Permission confirmations for risky tool calls (write/delete/copy/webfetch) are not implemented yet; model runs tools
  automatically within workspace/tmp. `delete` is soft-delete to `.trash`; `copy`/`write` can create/overwrite workspace
  files only; `webfetch` can reach network. Add policy/permission layer if threat model requires user approval.
- No app-level lock screen or encrypted chat storage; sessions/messages are plaintext in app-private `sessions.json`.
