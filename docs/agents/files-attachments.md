# Files, workspace, attachments

## Workspace (“Файлы”)

- Root: `<dataDir>/workspace`, app-private. Visible in app “Файлы” (`NotesScreen`):
  - tree of folders/files (pre-order from `workspaceTree()`, folders first, hidden entries skipped),
  - expand/collapse persisted in state only, search filter highlights matches + parents,
  - create folder (`createWorkspaceFolder`), create file (`.md` prefilled with `# name`, others empty), rename/move
    (`moveWorkspacePath`), soft-delete (`softDeleteWorkspacePath` → `.trash/<epochMs>_<name>`), Markdown preview/edit
    with 900 ms debounce autosave + explicit save, copy text, delete in viewer.
- Fresh installs start **empty**: the old `_seedWorkspace()` that created `README.md` and `notes/todo.txt` was removed.
  Older installs may still contain those files; they are not auto-deleted (avoid losing edits) — remove via UI.
- App-private only; no external storage permission/SAF/full FS. `FileStore` exists as a clean future extension point.
- `.trash/` is hidden from tree/tools; no restore UI yet (files remain on disk until manually moved/deleted).

## Attachments — lifecycle (per-chat isolated, no garbage)

There are two attachment kinds sent by the official client:

1. **Uploaded files** (any file picker type): client `POST /api/experimental/fs/write?path=<tmp>/uploads/<uuid>/<name>`
   writes to shared staging `tmp/uploads/...`; the prompt then carries `metadata.attachments:[{name, mime, path}]`
   and text reference lines `Attached file: \`<path>\``.
2. **Inline attachments** (picked/re-encoded images, pasted text/PDF etc.): prompt `files:[{uri:"data:<mime>;base64,...",
   name}]`. `_normalizePromptFiles` turns them into stored `FilePayload`s
   `{data, mime, name, bytes, source:{type:"inline"}}`.

### On prompt admission (`POST /api/session/{id}/prompt`, `_adoptPromptAttachments`)

Runs once after idempotency checks (retries with the same message ID return early and never re-process):

- For each `metadata.attachments` path under `tmp/uploads/` that exists: move it to
  `tmp/sessions/<safeSessionId>/uploads/<sanitizedName>` (unique name gets `_1`, `_2`... on collision); rewrite:
  - `metadata.attachments[i].path` → new path;
  - every occurrence of the old path in payload `text` and `metadata.displayText`.
  References to files already in workspace or not under `tmp/uploads` are left untouched.
- For each inline file with base64 `data`: decode and write bytes into the same session uploads folder under safe
  file name (fallback `image.<ext>` for images / `attachment.bin`); set `file["savedPath"]` to the absolute path.
  Stored `data`/`mime` stay intact for official client rendering. `savedPath` is extra JSON ignored by the client.
- Session uploads path: `<tmpDir>/sessions/<safeSessionId>/uploads/`; `<safeSessionId>` replaces chars outside
  `[A-Za-z0-9_.-]` with `_` (path traversal safe). Because it is under `tmpDir`, tools `read/grep/outline/find/copy`
  can access it by absolute path, but it is **not** in the notes workspace/tree, so chats never mix attachments.
- Model sees attachment paths in prompt text/metadata list plus notes:
  `[Attachment "name" is saved on the server at \`<path>\`; use copy(from, to) to put it into the workspace files if the user asks.]`
  (also for images) so the agent can extract them on request. Binary attachments (including PDF/DOCX/ODT/XLSX/PPTX/EPUB)
  are read directly from their saved path by `read/grep/outline` (extraction, no copy needed); `extract` can save their
  text to a workspace file. Inline non-text attachments get a notice pointing to the saved path/read tools.

### Extracting / “вытащить вложения в файлы”

- User asks in chat e.g. “сохрани вложение в файлы / вытащи картинку в заметки” → model calls
  `copy(from: <savedPath or session uploads path>, to: <workspace relative path>)`; binary-safe copy via
  `FileStore.readBytes/writeBytes`; refuses existing destination; file then appears in app file tree as a normal file.
- Text files can alternatively be read + written; `copy` works for images/PDF/etc.
- There is no automatic copying into workspace; isolation is preserved unless explicitly extracted.

### Cleanup

- **Delete session** (`DELETE /api/session/{id}`; official client calls this server-side): cancels run, removes
  session record, saves, then `_deleteSessionUploads(session.id)` clears document cache and deletes the whole `tmp/sessions/<safeId>` folder,
  emits `session.deleted`. Extracted workspace copies remain.
- **Fork** (`POST .../fork`): recursively copies source session folder to new session folder and rewrites all copied
  message paths (`oldRoot` → `newRoot`).
- **Staging garbage:** `_cleanupStaleStagingUploads()` at server init deletes entries under `tmp/uploads` whose mtime
  is older than 24 h (deepest paths first). Unattached uploads older than a day are removed; recent ones survive.
- **Orphan chat dirs:** `_cleanupOrphanSessionUploads()` at init deletes `tmp/sessions/<dir>` whose sanitized name is
  not among current `store.sessions` keys (e.g. after crashes/deletions while app off).
- Archived sessions keep their uploads (only delete cleans).
- Pending inbox items that were never delivered keep inline data/path in `sessions.json`; staged files they reference
  were not yet moved (attachment adoption happens at admission before pending — actually adoption moves at admission,
  so pending items already point to session dirs).

### Attachments in LLM prompt / vision / limits

- Images: OpenAI format `image_url` content parts when `llm.vision` true; otherwise text notice. `vision` toggle is
  under “Дополнительно” in OpenCode API section, default true; `/api/model` advertises `capabilities.input` text+image
  only if vision true and model metadata supports images.
- Inline text attachments decoded (40k char cap, truncated marker) into prompt; binary gets notice + savedPath note.
- Usage/limits: assistant tokens recorded per step include input/output/reasoning/cache read/write; LimitsTracker uses
  those for daily/monthly local %. Attachments themselves are not counted separately (only tokens billed by provider).
- Official client large-file behavior: uploads go only through `/api/experimental/fs/write`; server accepts only under
  workspace/tmp; files in workspace can be attached by reference and are not copied/moved (only `tmp/uploads` staged
  paths move into session folder).

## Incoming files (Android "Open with" / share)

- `AndroidManifest.xml`: `MainActivity` intent-filters for `ACTION_VIEW` (`content://` and `file://`, mime `*/*`)
  and `ACTION_SEND`/`ACTION_SEND_MULTIPLE` (`*/*`). No storage permission is requested; content URIs are read via
  `ContentResolver.openInputStream` while the temporary grant is valid.
- `IncomingFileHandler.kt` (channel `opencode_mobile_server/incoming`): on `onCreate`/`onNewIntent` copies incoming
  URI(s) on a background executor to `cacheDir/incoming/incoming_*.bin` (50 MB cap, display name sanitized, mime from
  resolver), queues JSON `{path,name,mime,size}` (or `{error:too_large|open_failed,name}`), and notifies Dart via
  `incoming` event. Dart calls `takePending` (returns and clears queue) on init/resume/event; after handling each file
  calls `cleanup {paths}` (deletes only files directly under `cacheDir/incoming`). Files older than 24 h are removed at
  startup.
- Flutter root (`_ServerHomePageState` in main.dart) drains the queue and shows `IncomingFileDialog`
  (`lib/incoming_file_dialog.dart`, en/ru): **Into folder** (folder + filename fields, validates relative path, asks
  confirmation if destination exists) or **Replace file** (searchable picker of existing workspace files, overwrites
  bytes). Writes go through `OpenCodeServer.writeWorkspaceBytes` -> `WorkspaceTools.writeWorkspaceBytes`
  (`FileStore.writeBytes`, rejects absolute/traversal/hidden paths, invalidates document cache, emits
  `workspace.updated`; NotesScreen reloads the tree on that event). Imported files are ordinary workspace files.

## Files API summary

See `api-opencode.md` filesystem routes. Key limits: `/api/fs/list|find|read` check `isInsideRoot([workspace, tmp])`;
write rejects path outside roots with 403. `normalizeFsPath` uses `Uri.file(...).normalizePath().toFilePath()`.
