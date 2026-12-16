# OpenCode Limits Meter — mobile port

Upstream: `/run/media/ivan/Data/Projects/Tools/OpenCodeLimitsMeter` (git commit `a368973`).
The desktop app is Python/GTK; Android cannot run it, so the relevant logic is ported to
pure Dart in this folder, keeping upstream file names and function names.

| Upstream (`src/opencode_limits_meter/`) | Port (`lib/limits_meter/`) | Notes |
| --- | --- | --- |
| `config.py` | `config.dart` | Device name defaults to **empty** (sync stays off until the user enters one). |
| `daytime.py` | `daytime.dart` | Day boundary (default 05:00 local) unchanged. |
| `api.py` | `api.dart` | `/inference/go/v1/usage` and `/inference/go/v1/models`; same errors/Retry-After. |
| `pricing.py` | `pricing.dart` | Pricing, peak multipliers, long-context overrides, per-model monthly limits. |
| `sync.py` | `sync.dart` | Same Vercel/Upstash protocol: https-only (http localhost), no redirects, 4 s timeout, 10-day keep, ≥600 s between rounds. |
| `tracker.py` | `tracker.dart` | Local usage comes from our own `sessions.json` token records instead of desktop `opencode.db`; desktop snapshot fallback is not ported (our server always has local records). Sync is skipped unless the user explicitly set a device name. |
| `ui.py` | `lib/limits_page.dart`, `lib/limits_controller.dart` | Mobile UI in the app sidebar and “Лимиты Go” page. |

Secrets: the OpenCode API key and sync token are encrypted with AndroidKeyStore
(`lib/server/secret_cipher.dart`, `android/.../SecretVault.kt`) before being written to
`settings.json`; the sync token never goes into `limits` cache files or logs.

## Updating from upstream

1. `git -C /run/media/ivan/Data/Projects/Tools/OpenCodeLimitsMeter log --oneline -5`
2. Diff the files listed above (`git -C ... diff <old>..<new> -- src/opencode_limits_meter/...`).
3. Port logic changes into the matching Dart files (function names/sections mirror upstream).
   Check `test/limits_meter_test.dart` (ported pricing/sync cases) and run `flutter test`.
4. Do not copy `ui.py`, `localdb.py`, `autostart.py` or the Python `server/` — UI is native
   Flutter, local usage comes from our server records, and the sync server protocol is unchanged.
