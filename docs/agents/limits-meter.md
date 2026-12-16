# Limits Meter integration (OpenCode Go)

## Upstream and port

- Desktop upstream: `/run/media/ivan/Data/Projects/Tools/OpenCodeLimitsMeter` (Python/PySide tray meter,
  git commit `a368973` at port time). Read its `README.md` for product behavior and `server/README.md` for the sync backend.
- Mobile port is pure Dart in `lib/limits_meter/`, file names mirroring upstream. See `lib/limits_meter/UPSTREAM.md`
  for the exact mapping and update procedure. Never edit upstream from this project.
- UI/adapter: `lib/limits_controller.dart` (collects token records, 5-min timer, config save), `lib/limits_page.dart`,
  and the sidebar element in `lib/main.dart`.

| Upstream | Dart port | Key notes |
| --- | --- | --- |
| `config.py` | `config.dart` | `LimitsConfig` fields: `deviceId, deviceName, syncUrl, syncToken, plan, dailyBudgetPercent, dayStartHour, historyDays, syncIntervalSec, apiBase, refreshIntervalSec`. **Deviation:** `deviceName` default is empty, never hostname. `normalize()` clamps values. `toJson()` omits `syncToken` (persisted encrypted by `ServerSettings`). |
| `daytime.py` | `daytime.dart` | `shiftedDate(local, dayStartHour)`; day key `YYYY-MM-DD`; default hour 5 (00:00–04:59 belongs to previous day). |
| `api.py` | `api.dart` | `fetchUsage` → `GET {apiBase}/inference/go/v1/usage` Bearer key → `GoUsage{rolling, weekly, monthly, fetchedAt}` (each `Meter{status, percent 0..100, resetsAt}`). `fetchModels` → `{apiBase}/inference/go/v1/models`. Errors mapped to `ApiError(message,status,retryAfter)`; UA `opencode-mobile-server/1.0 (limits-meter)`. |
| `pricing.py` | `pricing.dart` | `computeUsage(model, tokens, ts, plan)` returns `UsageCost(usd, percent)`; input/output/cache read/write prices, reasoning billed as output, TTL cache-write picks cheapest tier, long-context `overrides`, UTC peak `multipliers` (e.g. DeepSeek ×2 weekdays 01–04 & 06–10 UTC), `monthlyLimitUsd` from `go.monthly_usage[plan]`, percent = cost/limit*100 clamped 0..100. |
| `sync.py` | `sync.dart` | `syncPushRequest`, `syncList`, `syncDelete({deviceId|clearAll})`, `validateSyncUrl`, constants `syncKeepDays=10`, `minSyncIntervalSec=600`, `syncTimeout=4s`. HTTPS only (HTTP only localhost/127.0.0.1/::1), no userinfo, redirects disabled (`request.followRedirects=false`), response ≤512 KB, ≤32 devices, device id regex `^[A-Za-z0-9._-]{1,64}$`. |
| `tracker.py` | `tracker.dart` | `LimitsTracker(dataDir)` + `LimitsUsageRecord`; API usage fetch, local pricing from our session records, day history, sync. **Deviations:** no desktop SQLite (`opencode.db`) — local usage comes from `sessions.json` assistant message token records; desktop snapshot fallback (`estimate_today_from_snapshots`) is not ported; API polling is throttled to ≥60 s automatic and controller timer 5 min. |
| `ui.py`, `localdb.py`, `autostart.py`, `server/` | not ported | UI is Flutter; local records from our own store; no autostart needed (app foreground service); sync backend protocol copied in `sync.dart` only. |

## Data flow in the app

- Reuses the OpenCode API key from `OpenCode API` / `settings.llm.apiKey` (Bearer) for `/usage`; no separate limits key.
  Saving the main key triggers limits model updated event; limits refresh uses new key on next refresh/manual.
- `LimitsController` (`ChangeNotifier`) created after server init; calls `init()` (immediate `refresh(forceApi:true,
  forceModels:true)` then `Timer.periodic(5 minutes)`), stops on `dispose()`.
- `_collectRecords()` walks `server.sessions` messages: `type=="assistant"`, `tokens` map, `model.id` string,
  timestamp `time.completed ?? time.created` (ms). Unknown model IDs are ignored.
- `LimitsTracker.refresh(config, apiKey, records, {forceApi, forceModels})`:
  1. Loads Go model catalog public JSON; cache memory + `limits_models_cache.json` TTL 24 h (force on manual/first);
     fallback stale cache; log generic error only.
  2. Usage API: if API key non-empty, skip when `forceApi=false` and last attempt <60 s or Retry-After block active;
     on 429 sets block (`retryAfter` clamp 15..3600 s); success caches `_lastMeters` (rolling 20%, weekly 50%, monthly 100%
     shares) + `_lastApiUpdated`; error keeps last meters and exposes `apiError`.
  3. Local spend: for each record whose model is in catalog, `computeUsage`; bucket by local day shifted by dayStartHour;
     cap each day at 100%; read `max(historyDays, 10)` days, last `historyDays` in snapshot; `ownToday`.
     `localAvailable=false` if catalog empty → today null, modelsError shown.
  4. Sync (only if `syncConfigured` = non-empty deviceName + syncUrl + syncToken + deviceId; and localAvailable):
     identity = `url|deviceId|name`; identity change resets last attempt; due if never attempted or elapsed ≥
     `max(syncIntervalSec,600)` s; payload `{device: deviceId, name, day_start_hour, days: {<last 10 day keys>: round(percent,6)}}`;
     `syncPushRequest` (4 s timeout, no redirect); success stores all-device payloads + `syncUpdated`, failure only sets
     `syncError` (no retry until next slot); last attempt set before call.
     `_buildSyncView`: own + other devices' `days`; combined history per day capped 100; combined today = sum device
     today% capped 100; device list self-first then name; sanitized display names; bogus timestamps dropped.
  5. Budget: `budgetFraction = todayPercent / dailyBudgetPercent`; snapshot source `local` | `sync` | `none`.
- `LimitsController.updateConfig(config)` normalizes, generates 12-hex `deviceId` via `Random.secure()` only when
  `deviceName` non-empty and `deviceId` empty, saves via `ServerSettings.updateLimits` (sync token encrypted), calls
  `tracker.resetSyncSchedule()` + refresh → **first sync fires immediately after device name is saved** (if URL/token
  present), then not more often than 10 min. Clearing device name stops sync (no POST) and local-only display.
- `syncPushRequest`/`syncList`/`syncDelete` can be exercised via `tool/limits_sync_smoke.dart` (reads sync URL/token from
  `~/.config/opencode-limits-meter/config.json`, never prints token, uses test device id `code-test-<ms>`, name
  `CodeTesting (temp <ms>)`, pushes then deletes in `finally` and verifies absence in list). Always make sure test
  records are removed from the remote sync storage after any live test.
- Sidebar element: `_limitsDrawerItem()` in `main.dart` uses `ListenableBuilder(controller)`: shows today's percent
  (1 decimal), 3px progress against daily budget (danger color if over), source label (`все устройства` for sync else
  `это устройство`), budget %. Tap opens `_Section.limits` page and triggers `controller.refresh()` (throttled 60 s API).
- `LimitsPage` sections: summary (today %, budget, progress, API updated/error), meters (5h/week/month, resets,
  progress vs share), history (last 10 days reversed, bar percent/100, danger if > daily budget), sync devices/status,
  settings form (device name, sync URL, sync token obscured, plan dropdown go/go-plus/go-teams, day start hour,
  daily budget %, save button). Saving validates non-empty sync URL via `validateSyncUrl`; API key note points to OpenCode API.
- Cache files: `limits_models_cache.json` (`fetched_at_ms`, models); no token; no sync cache file (sync payloads in memory).

## Behavior guarantees / caveats

- No outbound request with usage payload before non-empty user-saved device name; no auto hostname.
- Sync interval minimum 600 s even after manual refresh; saving settings resets schedule only (not more than once per save).
- API key/usage calls send Bearer key only to `apiBase` (default `https://opencode.ai`); sync token only to sync URL
  (no redirects).
- Local daily percent is a price estimate from current catalog, not actual billing; day boundary local hour.
- No snapshot fallback if model catalog unavailable; UI shows model catalog error/no local data.
- Battery: Timer runs every 5 min while app process alive; foreground service keeps process alive while server running.
  API call min 60 s; sync min 10 min. No background sync alarms when app killed.
- Live test history: `code-test-1797461437356` was pushed/listed/deleted and verified absent; storage remained with real
  devices (2). Any future live test must clean up the same way.
