# OpenCode Mobile Server for Android

**Русская версия:** [README.ru.md](README.ru.md)

Turn your Android phone into a local OpenCode server. The official OpenCode app (Android/iOS) pairs
with it over Wi‑Fi or loopback and chats with your model of choice through an OpenAI-compatible API.
Everything stays on the phone: chats, files, limits tracking and optional Jupyter notebooks.

## What you get

- **Chat from the official OpenCode app** — pair by QR/deep link or enter the address and password
  manually. Your model API key (OpenCode Go, OpenRouter, DeepSeek, Groq, local Ollama, etc.) is stored
  encrypted on the device with Android Keystore.
- **Open with / share into workspace** — pick “Open with → OpenCode Server” for a file in any Android
  app (or share it to this app) and choose a workspace folder/filename or replace an existing workspace
  file. Incoming files are copied into private storage (up to 50 MB); no storage permissions are needed.
- **Workspace files** — browse, create, rename, preview and edit notes and documents in the app.
  The assistant can read and edit text, Markdown, PDF, DOCX/XLSX/PPTX, ODT/ODS/ODP and EPUB files,
  work with archives and fetch web pages. Files stay inside the app's private workspace.
- **Three assistants (agents)** — switch in the client or server API:
  - **build** — normal assistant that can read, edit and create files;
  - **plan** — explores files and returns a step-by-step plan without changing anything;
  - **explain** — explains how things work by default; it won't start editing unless you ask for a
    change in build mode.
- **Jupyter notebooks (.ipynb)** — open a notebook from **Files** to edit and run cells on the phone:
  - add, edit, move and delete code or Markdown cells, run one cell, all cells above/below or the
    whole notebook; cells with Jupyter tags `hide-input`, `hide-output`, `remove-cell`, `hide-cell`,
    etc. are collapsed to a compact row until tapped, keeping long lecture notebooks readable;
  - Python runs locally in **Pyodide** (CPython in WebAssembly) with a virtual filesystem that is
    isolated from app files and the phone storage; no Termux or root needed;
  - install Python packages from inside a conversation (`notebook_install`) — micropip works with
    pure-Python wheels from PyPI and packages built for Pyodide (numpy, pandas, matplotlib, sympy,
    rdflib, …); packages needing native C/Rust builds not available for Pyodide cannot be installed.
    Each notebook remembers its environment and restores packages on the next kernel start;
  - rich outputs: matplotlib figures (PNG), IPython SVG/HTML/Markdown/Image objects, PNG/JPEG images,
    Markdown cells/outputs and HTML tables (e.g. pandas DataFrames); stdout/stderr, results and
    tracebacks are saved back into the `.ipynb`, so the notebook also opens in Jupyter, Colab or
    VS Code on a computer (old outputs produced before this update need the cell to be re-run);
  - First start of the Python kernel downloads Pyodide from the internet (CDN); it needs a network
    connection. There is no OS-level access to app files from notebook code, but user code can use
    the network.
  - User and assistant edits merge per cell. If both changed the same cell, the app pauses saving
    and shows both versions (yours / server) to choose from, including a cell deleted by the model.
    Edits are flushed when the app goes to background and reconciled with fresh server state on
    resume; model edits are saved server-side even while the notebook screen is closed.
- **Tools on demand** — the model only receives the core file tools plus a small `tool_load` tool;
  document/archive, web and notebook tools are loaded only when a conversation needs them, which
  keeps prompts shorter and cheaper.
- **Token usage and Go limits** — optional local meter for OpenCode Go daily/weekly/monthly windows
  and history; device sync is off until you enter a device name.
- **English and Russian UI** — follows the system language (other languages fall back to English).

## Getting started

1. Install the APK from `build/app/outputs/flutter-apk/app-release.apk` (build with
   `flutter build apk --release`, or `./build_apk.sh` for split APKs).
2. Open the app. The local server starts automatically on port 4096 (next free port in 4096–4107).
3. Tap **Create connection code** and scan the QR with the official OpenCode app, tap **Open in
   OpenCode app**, or enter the address/login (`opencode`) and password manually.
4. In the **OpenCode API** section paste your API key (for OpenCode Go an `oc_sk_…` key is enough;
   other OpenAI-compatible providers can be configured under **Advanced**).
5. Chat in the official app. To work with notebooks, open **Files** in this app and tap an `.ipynb`
   file, or ask the assistant in chat to create one (activate the notebook tools with `tool_load`
   automatically when needed).

## Good to know

- **Privacy and limits:** the server listens on the local network over HTTP (no TLS) and is protected
  by a generated password. Shell/terminal access, arbitrary filesystem access and background push
  are intentionally not implemented. Notebook Python code runs in a sandboxed WebView without access
  to app files; it can use the network while a notebook runs.
- **Security caveats:** the release APK in this repository is signed with the debug key for personal
  sideloading; API/sync/server secrets are AES-256-GCM encrypted in `settings.json`. Tool permission
  prompts (`ask`) are not implemented yet — `plan` and `explain` simply deny edits.
- **Known gaps:** LaTeX HTML/MathJax outputs are shown as raw text, arbitrary non-table HTML is
  reduced to text, and only one notebook kernel runs at a time; Python kernel state is not restored
  after the app process restarts (saved outputs remain in the file). See
  [`docs/agents/roadmap-and-gotchas.md`](docs/agents/roadmap-and-gotchas.md).

## Development

```sh
flutter pub get
flutter analyze
flutter test
flutter build apk --release
```

Architecture, API contract, tools, notebooks, security and testing notes for contributors and AI
agents live in [`docs/agents/README.md`](docs/agents/README.md).
