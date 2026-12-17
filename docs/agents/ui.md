# Flutter UI

## Shell (`lib/main.dart`)

- `OpenCodeMobileApp`: Material 3 dark theme from `palette.dart`:
  - bg `#0E1114`, panel `#14181C`, field `#1A2025`, border `#2A3138`, ink `#E7EBEF`, muted `#8A949E`,
    accent steel `#78A6C8`, pine/success `#7FA58F`, danger `#C46E6E`, codeBg `#0B0F12`, codeText `#CBD4DC`,
    warn background/border/ink `#201B12/#584A2D/#D6BC84`.
  - Flat surfaces, radius 4–5 (inputs/buttons/list tiles/drawer selected), hairlines, AppBar serif titles (system serif),
    no glow. Palette intentionally avoids first neon/teal and second warm-paper/orange designs.
- `_Section` enum: `server, pairing, model, limits, logs` (files opens a pushed `NotesScreen`).
- `Scaffold` with `_scaffoldKey`, AppBar menu button opens Drawer; AppBar right shows live status `● :port` or `○ остановлен`.
- Drawer content:
  - header: small terminal icon tile, “OpenCode Server”, status line `работает · localhost:4096`;
  - label `РАЗДЕЛЫ`, items: Сервер, Подключение, OpenCode API, **Лимиты Go** special item (`_limitsDrawerItem` with
    `ListenableBuilder(controller)` showing percent, 3 px progress vs daily budget, source label), Файлы (opens
    `NotesScreen`, trailing topic/file count), Журнал;
  - footer: current model/provider + `v2.1.0-mobile`.
  - Selected item: flat field bg + accent icon/text.
- State methods (logic) kept from earlier versions: `_bootstrap`, `_refreshFiles`, `_toggleServer`, `_newPairing`,
  `_saveModel`, `_saveOpenCodeKey`, `_copy`, `_openInOfficialApp`, keepalive channel, pairing ticker (1 s countdown while
  QR active), clipboard snackbars.
- Pages:
  - **Сервер** (`_serverPage`): status row, start/stop button, list of URLs with copy, local token row (login `opencode`,
    eye/copy), explanatory text. Server starts automatically at app bootstrap.
  - **Подключение** (`_pairingPage`): create one-time code; QR (`qr_flutter`, white square, black modules) + deep link
    text + copy + “Открыть в приложении OpenCode” (`url_launcher` external, `opencode://pair?...`); countdown; warning if
    no LAN address (manual loopback). Manual section: address `http://127.0.0.1:<port>`, login `opencode`, token (eye state
    shared `_showToken`), copy rows.
  - **OpenCode API** (`_modelPage`): single API key field (obscured/eye) + “Сохранить ключ OpenCode” → sets OpenCode Go
    defaults (`deepseek-v4.1-flash`); saved status row `provider · model`; collapsed ExpansionTile “Дополнительно: другая
    модель или Base URL” with Base URL, model, Provider ID, vision switch, manual save; below read-only current config
    rows and security note.
  - **Лимиты Go** (`lib/limits_page.dart`): see `limits-meter.md` (summary, meter bars, history, sync devices, settings).
  - **Журнал** (`_logsPage`): in-memory log list (join newline, copy button, count), code-style container; note no secrets
    logged.
  - **Файлы**: `NotesScreen` pushed via Navigator; back returns and refreshes counts.

## Files screen (`lib/notes_screen.dart`, classes still named NotesScreen/FileViewerScreen)

- `NotesScreen(server)`:
  - loads `server.workspaceTree()` (pre-order entries `{path,name,type}`), `_collapsed` set; search field filters paths and
    shows parents expanded; refresh button; new folder (`createWorkspaceFolder`), new file dialog (folder + name; adds
    `.md` if no extension; `.md` gets `# Name\n\n` template, others empty), opens new file in viewer edit mode.
  - entry rows: depth indent based on slash count, chevron/folder/article icons, folder add-note button, context popup menu
    (new file in folder, rename/move path via `moveWorkspacePath`, delete → `softDeleteWorkspacePath` to `.trash`).
  - empty state `Файлов пока нет`, search empty `Ничего не найдено`.
- `FileViewerScreen(server, initialPath, startEditing)`:
  - loads text via `readWorkspaceText`; viewing mode: Markdown files `.md/.markdown/.txt` rendered by `MarkdownView`,
    others monospace `SelectableText`; editing mode full-screen monospace `TextField` auto-saves after 900 ms debounce
    (and saves dirty text on dispose), explicit save icon, copy-all menu, rename/move, delete → pops after soft delete.
  - Header: file name serif + relative path mono; icons edit/preview, save, menu.
- `MarkdownView` (`lib/markdown_view.dart`): custom lightweight parser: fenced code blocks (horiz scrollable), pipe tables with
  header separator regex, headings h1–h6 (serif sizing), horizontal rules, checkbox lists `- [x]`, bullet lists, numbered
  lists, blockquotes, paragraphs; inline bold/italic/code/links via regex; colors from Palette. Not full CommonMark
  (no nested lists/media/nested formatting beyond basics).
- Old files/notes from earlier app versions (seeded `README.md`, `notes/todo.txt`) remain until user deletes them in this UI.

## Notebook screen (`lib/notebook_screen.dart`)

- Opened from **Файлы** for `.ipynb` files (new `.ipynb` files are created as empty nbformat 4 JSON).
- Cell cards: execution count/status, type, run button, menu (run cell/all above/from here, clear outputs, edit/preview
  Markdown, insert code/text below, move up/down, delete). Code/Markdown editing uses monospace `TextField` with 700 ms
  autosave; Markdown preview reuses `MarkdownView`. Outputs render stdout/stderr/result/error with monospace `SelectableText`.
- State sync: screen loads `server.notebookSnapshot(path)` and listens to `server.bus.stream` (`notebook.*` events matching
  `path`), reloading snapshots with 25 ms coalescing; edits flush before run/mutations; dirty cells are not overwritten by
  incoming snapshots. Model tools edit the same manager, so changes appear live.
- Cell tags: `tags` (lowercased) `hide-input`/`remove-input`/`hide-code` and metadata `jupyter.source_hidden`
  collapse source to a one-line "Код скрыт — показать" bar; `hide-output`/`remove-output` and
  `jupyter.outputs_hidden` hide outputs behind "Вывод скрыт — показать"; `remove-cell`/`hide-cell` collapse the
  whole cell to a compact row with its tags. Reveal/collapse toggles are local UI state (`_revealInput/Output/Cell`).
- Conflict handling: each `set_source` save carries `expectedVersion` from the snapshot's per-cell `sourceVersion`;
  different cells merge atomically in `NotebookManager.mutate`, same-cell stale writes throw `NotebookConflictException`.
  The screen then shows a modal ("Ваша версия" / "Версия на сервере", or deleted cell) and either keeps mine with the
  current server version or restores the server text. While the dialog is open saves/editing are blocked; dirty cells
  keep their old base version so background conflicts are re-detected on resume.
- Lifecycle: `NotebookScreen` is a `WidgetsBindingObserver`; on `paused`/`inactive`/`hidden` it flushes dirty cells
  without dialogs (conflict stays dirty), on `resumed` it reloads the snapshot and retries conflicts with the dialog.
  `PopScope` flushes and resolves conflicts before leaving the screen. Model edits happen server-side regardless of
  whether the screen is open; when the screen is closed/reopened the snapshot is authoritative.
- Rich outputs (`lib/notebook_outputs.dart`, `flutter_svg`): `image/png`/`image/jpeg` via `Image.memory`,
  `image/svg+xml` via `SvgPicture.string` on a white card (HTML `<svg>` is extracted too), `text/markdown` via
  `MarkdownView`, HTML tables parsed with a small regex/entity decoder into a Flutter `Table` (horizontal scroll,
  header row bold; pandas DataFrame output works), `application/json`/`text/latex` as monospace text, other HTML
  stripped to text. Precedence: images → SVG → Markdown → HTML table/SVG → plain text. Markdown cells still use
  `MarkdownView` (headings, lists, pipe tables, code).
- Header shows kernel state/Python version/package count, run-all and restart-kernel buttons; footer adds cells and shows
  kernel errors. File viewer no longer opens `.ipynb` as raw text.

## Localization & README

- `lib/l10n.dart`: two languages (ru source, en map) selected from the system locale; `MaterialApp` uses
  `flutter_localizations` and `supportedLocales: en, ru`. All main/Files/limits/notebook UI strings go through `L10n.t`.
- User-facing README: `README.md` (English, user-first) with a link to `README.ru.md` (Russian). Detailed developer docs
  remain in `docs/agents/`.
- Incoming file dialog (`lib/incoming_file_dialog.dart`): shown from root home page for Android Open-with/Share files;
  folder import or replacing a workspace file; localized via `L10n`.

## Launcher icon & assets

- `assets/icon_concepts/`: A `>_` + LED, B `[●]` brackets/port (chosen as main; C terminal removed). `preview.png` shows A/B.
- Android icons generated from concept B: legacy/round PNGs `mipmap-{m,h,xh,xxh,xxxh}dpi/ic_launcher(.png/_round.png)`,
  adaptive XML in `mipmap-anydpi-v26/` (`ic_launcher.xml`, `ic_launcher_round.xml`), vector foreground/monochrome in
  `drawable/ic_launcher_foreground.xml` / `ic_launcher_monochrome.xml`, background color `values/colors.xml`
  `ic_launcher_background #11161A`. Manifest has `android:icon` and `android:roundIcon`.
- App label `OpenCode Server`; launcher version name comes from pubspec (`1.0.0+1` currently).

## Emulator/dev notes

- AVD `Pixel_8_Pro_DEV` opens huge on KDE 3200×2000 scale 2 because emulator auto window scale (-1) ignores HiDPI; fix:
  before launch set `window.scale = 0.29`, `window.x=60`, `window.y=30` in
  `~/.android/avd/Pixel_8_Pro_DEV.avd/emulator-user.ini`; emulator rewrites it back to -1 on exit. Helper:
  `scripts/start_pixel_emulator.sh [AVD]` re-applies the scale for any AVD except Max1 (Max1 must not be touched).
- `android emulator start CodeTesting` user-created AVD uses same system image; emulator is `adb -s emulator-5554`.
- Host adb forward for testing the app server: `adb forward tcp:14096 tcp:4096`; then `curl -u opencode:<token>
  http://127.0.0.1:14096/api/info`. Token is in app settings (encrypted on new versions; test builds may use old known token).
- Old test mock provider was `/tmp/mock_openai_server.py` on host port 18080 accessed via `10.0.2.2:18080/v1`; not part of repo.
- Gboard on emulator sometimes shows stylus tutorial popup that steals `adb shell input text`; dismiss Cancel and retry.
- UI automation via `adb shell uiautomator dump` works with Flutter semantics (content-desc/text/bounds); screenshots via
  `adb exec-out screencap -p`.
- Do not launch emulator/Max1 or open windows while user says not to; prefer headless tests/builds. User notification before
  touching their emulator.
