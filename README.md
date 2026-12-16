# OpenCode Mobile Server (Flutter / Android)

Мобильное приложение-сервер, которое реализует совместимое с официальным клиентом OpenCode (V2)
HTTP API прямо на телефоне. Официальное приложение OpenCode (Android/iOS) подключается к нему как
к обычному компьютеру с `opencode serve`: по pairing-ссылке или вручную по адресу и паролю.

> Статус: прототип. Контракт сверен с открытым исходным кодом официального Android-клиента
> (`anomalyco/opencode-mobile`, модуль `:server`) и OpenAPI V2 (`https://opencode.ai/docs/openapi.json`).
> Headless-тест в `test/server_contract_test.dart` прогоняет pairing, каталоги, SSE, создание
> сессии, prompt, tool-calls и финальный ответ через реальный HTTP и mock OpenAI-провайдера.
> Запуск на эмуляторе/устройстве и живая проверка с APK официального клиента пока не выполнялись.

## Что умеет

- **Сервер OpenCode V2 на Dart (`shelf`)** внутри Flutter-приложения, порт 4096 (если занят — 4097…4107),
  слушает все интерфейсы (`0.0.0.0`), чтобы pairing работал по Wi‑Fi/LAN.
- **Авторизация**: Basic (`opencode:<token>`) или Bearer `<token>`; токен генерируется один раз и
  хранится в песочнице приложения.
- **Pairing**: `POST /api/pair`, одноразовый код на 5 минут, `GET /auth/connect/{code}` без авторизации.
  В UI — QR, deep link `opencode://pair?...` с кнопкой «Открыть в приложении OpenCode» и копированием,
  плюс ручной ввод (адрес `http://127.0.0.1:4096`, логин `opencode`, пароль-токен).
  Важно: официальный клиент отклоняет pairing-ссылки только с loopback, поэтому в QR/deep link
  подставляются LAN-адреса телефона; ручной ввод loopback работает.
- **REST-контракт официального клиента** (то, что он реально читает):
  `/api/info`, `/api/pair`, `/auth/connect/{code}`, `/api/project`, `/api/location`, `/api/agent`,
  `/api/model`, `/api/model/default`, `/api/provider`, `/api/command`, `/api/skill`, `/api/mcp`,
  `/api/integration`, `/api/config`, `/api/fs/list`, `/api/fs/find`, `/api/fs/read/*`,
  `/api/experimental/fs/write` (загрузка файлов), `/api/session` (список/создание),
  `/api/session/active`, `/api/session/{id}` (GET/PATCH/DELETE), `/message`, `/message/{id}`,
  `/prompt`, `/command`, `/interrupt`, `/view`, `/agent`, `/model`, `/move`, `/fork`, `/compact`,
  `/background`, `/inbox`, `/inbox/{id}`, `/permission/*`, `/form/*`, `/wait`, `/export`,
  `/api/permission/request`, `/api/form`, `/api/experimental/job`, `/api/rpc/opencode.goal/get`.
  `/api/experimental/push` намеренно отвечает 404 — клиент не пытается регистрировать push.
- **SSE `/api/event`**: `server.connected`, heartbeat каждые 15 с, события
  `session.created/renamed/deleted/moved/viewed/archived/unarchived`,
  `session.inbox.enqueued/delivered/delivery.changed/cancelled`,
  `session.execution.started/succeeded/failed/interrupted`,
  `session.step.started/streamed/ended`, `session.text.started/delta/ended`,
  `session.reasoning.started/delta/ended`,
  `session.tool.input.started/ended/called/success/failed`,
  `session.agent.selected/model.selected`, `session.forked`, `provider.updated`, `model.updated`.
- **LLM**: любой OpenAI-совместимый `POST /chat/completions` со стримингом, `tools` и tool-calls
  (OpenAI, OpenRouter, DeepSeek, Groq, Ollama/LM Studio и т.п.). Base URL, API-ключ, модель и
  Provider ID задаются в UI и сохраняются в `settings.json` в песочнице приложения.
  Без ключа сервер всё равно отвечает на запросы, а в чат приходит подсказка, что настроить.
- **Вложения и vision**: вложения-картинки из официального клиента (`data:` URL) сохраняются в
  сообщении и передаются модели частями `image_url`, если в настройках модели включён
  переключатель «Модель понимает картинки (vision)» (по умолчанию включён; capability `image`
  виден в `/api/model`). Текстовые inline-вложения декодируются в текст запроса, бинарные —
  помечаются как недоступные для текста. Файлы, загруженные клиентом в tmp (`Attached file:
  \`/path\``), доступны модели по пути через `read`/`grep`/`outline`.
- **Инструменты агента** (ограничены рабочей папкой и tmp-папкой загрузок):
  `read` (offset/limit, startLine/endLine), `write`, `edit`, `mkdir`, `list`, `find`,
  `grep` (контекст `before`/`after`, поиск по вложенным файлам в tmp), `outline` (заголовки
  Markdown / первые строки для выбора диапазона), `move`, `delete` (мягкое удаление в `.trash`),
  `webfetch`. Shell/PTY и доступ к остальной файловой системе намеренно отключены —
  системный промпт и проверка путей не выпускают инструменты за пределы рабочей папки.
- **Заметки по темам**: `…/opencode_mobile/workspace` во внутреннем хранилище приложения (не в
  общей памяти) — сборник заметок по домашним заданиям и темам. В UI «Заметки по темам» файлы
  сгруппированы по папкам-темам; можно создать тему, новую заметку (Markdown), открыть и
  отредактировать её, убрать в `.trash` (мягкое удаление). При первом запуске создаются
  `README.md` и `notes/todo.txt`. Агент и официальный клиент видят эту папку как проект
  «Mobile Workspace» (`/api/project`). В будущем бэкенд хранилища (`FileStore` в
  `lib/server/file_store.dart`) можно заменить на SAF-реализацию, не переписывая инструменты и UI.
- **Фоновый режим**: Android foreground service (`dataSync`/`specialUse`) с уведомлением, чтобы
  процесс не убивался, пока пользователь переключился в официальный клиент.
- **Автосохранение**: сессии, сообщения, очередь inbox, токен и настройки пишутся в JSON в
  `getApplicationSupportDirectory()/opencode_mobile/` (атомарная запись). Сессии переживают
  перезапуск приложения; незавершённые запуски после рестарта не возобновляются.

## Чего пока нет / ограничения

- **Доступ к произвольной папке проекта на телефоне.** Android не даёт приложению читать чужие
  каталоги без SAF или `MANAGE_EXTERNAL_STORAGE`. Сейчас всё живёт в песочнице приложения
  (`workspace` + `tmp`), и инструменты жёстко ограничены этими корнями. Реальный проект можно
  завести, только положив его файлы в рабочую папку (через UI/чат) — либо в будущем добавить
  SAF-дерево, `MANAGE_EXTERNAL_STORAGE` (с побочными эффектами и проверками Play) или запуск
  настоящего `opencode` в Termux/proot.
- **Нет shell/PTY/доступа к полной ФС/MCP/OAuth-интеграций/голоса/субагентов/compaction/revert/automation/
  push-уведомлений/плагинов.** По решению для заметок доступ ограничен своей директорией приложения;
  в будущем создание `.docx`/`.pptx` планируется делать на чистом Dart (OOXML/ZIP) без десктопных
  программ и LibreOffice. Соответствующие маршруты отсутствуют или возвращают ошибку/204.
  Официальный клиент в основных сценариях (подключение, список сессий, чат, инструменты,
  переименование/архивация/удаление, вложения-файлы через upload) должен работать.
- **Заголовок сессии** не генерируется моделью: берётся из первого сообщения (до 60 символов).
- **Без TLS**: сервер работает по HTTP в локальной сети и защищён паролем; трафик в Wi‑Fi не
  шифруется. API-ключ и токен лежат в приватном хранилище приложения в открытом виде.
- **Фоновая служба**: на Android 15+ `specialUse` требует декларации для Play; сборка рассчитана
  на sideload/личное использование. Ограничения расхода батареи на некоторых прошивках всё равно
  могут останавливать сервер.
- **Порт/адрес**: порт фиксирован 4096..4107; адрес LAN определяется через `NetworkInterface.list`.
  Если Wi‑Fi нет, pairing-ссылка не показывается, остаётся ручной ввод `127.0.0.1`.

## Запуск и сборка

```sh
cd opencode_mobile_server
flutter pub get
flutter test test/server_contract_test.dart   # headless, без эмулятора и окон
flutter build apk --debug                     # APK: build/app/outputs/flutter-apk/app-debug.apk
```

На устройстве: открыть приложение → сервер стартует автоматически → «Создать код подключения» →
«Открыть в приложении OpenCode» (или скопировать ссылку / ввести адрес и пароль вручную).
Затем в официальном приложении отправить сообщение. Если ключ модели не задан, агент ответит
подсказкой; после заполнения полей «Модель» и сохранения — повторить отправку.

## Структура

- `lib/server/open_code_server.dart` — HTTP-маршруты, auth/pairing, SSE, сессии, очередь inbox,
  исполнение prompt, стриминг событий и tool-loop.
- `lib/server/llm.dart` — небольшой потоковый клиент OpenAI-compatible `/chat/completions`
  (SSE + JSON fallback, reasoning, tool_calls, usage).
- `lib/server/tools.dart` — `read/write/edit/list/find/webfetch` с проверкой путей.
- `lib/server/store.dart` — модель сессии/сообщений и JSON-персистентность.
- `lib/server/settings.dart` — токен и настройки LLM.
- `lib/server/events.dart`, `lib/server/util.dart` — шина событий и утилиты.
- `lib/main.dart` — Flutter UI с боковым меню разделов (Сервер, Подключение, OpenCode API, Файлы, Журнал).
- `android/.../ServerKeepAliveService.kt`, `MainActivity.kt` — foreground service и MethodChannel.
- `test/server_contract_test.dart` — сквозной контрактный тест с mock-провайдером.

## Идеи следующих шагов

1. Проверить на реальном телефоне с APK официального клиента (pairing по LAN, ручной ввод,
   первый чат, tool-call, остановка генерации, вложения).
2. Доступ к выбранной папке через SAF (`file_picker`/`documents_tree`) с проксированием в
   `read/list/find/write`, либо режим «рабочая папка = общая папка» через `MANAGE_EXTERNAL_STORAGE`.
3. Vision-вложения: передавать `image_url` в OpenAI-сообщениях.
4. Автозаголовок через отдельный дешёвый запрос / первая строка ответа.
5. Поддержка `session/shell` через встроенный PTY-эмулятор или Termux intent (сейчас нет).
6. Уведомления о завершении через foreground notification / локальный канал.

## OpenCode Go / OpenCode API

Для моделей OpenCode Go (подписка Go в OpenCode Console) в блоке «Модель» укажите:

- Base URL: `https://opencode.ai/inference/go/openai/v1`
- API Key: ключ `oc_sk_…` из Console (права Models › Request; покрывается подпиской Go)
- Модель: ID с Chat Completions из `https://opencode.ai/inference/go/v1/models`, например `deepseek-v4.1-flash`
- Provider ID: `opencode-go`

Для обычного Console (не Go) Base URL — `https://opencode.ai/inference/openai/v1`, список — `https://opencode.ai/inference/v1/models`.
Наш клиент шлёт `x-opencode-session` (стабильный ID сессии) и `User-Agent: opencode-mobile-server/1.0`; без session-заголовка Go отвечает `400 MissingSessionID`.
Поддерживается только OpenAI Chat Completions; модели Claude (Anthropic Messages), GPT/Grok (Responses) и Gemini (generate-content) требуют отдельных адаптеров.
Бесплатные `-free` модели вне официальных клиентов OpenCode могут быть недоступны (403).

## Лимиты OpenCode Go (порт OpenCodeLimitsMeter)

Модуль `lib/limits_meter/` — мобильный порт логики `OpenCodeLimitsMeter` (upstream commit `a368973`):
`api.dart` (usage + models), `pricing.dart` (цены/пиковые множители/overrides/лимиты),
`daytime.dart` (граница дня), `sync.dart` (Vercel/Upstash sync-протокол), `tracker.dart`
(сводный расчёт). Соответствие файлов и порядок переноса обновлений — в `lib/limits_meter/UPSTREAM.md`.
Локальный расход считается из наших `sessions.json` (токены assistant-шагов), а не из `opencode.db`.

В приложении:
- в сайдбаре появился элемент **«Лимиты Go»** с процентом за сегодня и прогрессом дневного бюджета;
- раздел «Лимиты Go»: сегодня/дневной бюджет, окна 5ч/неделя/месяц из `/inference/go/v1/usage`,
  история по дням, устройства синка, настройки;
- синхронизация **строго opt-in**: `deviceName` по умолчанию пустой, пока пользователь не введёт имя
  устройства, никакие данные не отправляются; после указания имени (при заданных URL и токене синка)
  первая отправка происходит сразу, далее не чаще раза в 10 минут (sync-запросы без редиректов,
  только https кроме localhost, таймаут 4 с, payload только `device/name/day_start_hour/days`);
- каталог моделей для прайсинга кэшируется отдельно на 24 часа; API usage опрашивается при
  открытии/обновлении и в фоне не чаще раза в 5 минут, с паузой при HTTP 429;
- ключи и токены (`llm.apiKey`, `limits.syncToken`, локальный `token`) в `settings.json`
  шифруются AES-256-GCM ключом AndroidKeyStore (`enc:v1:…`), старые plaintext-поля мигрируют при
  загрузке; в логах/API секретов нет.
- `tool/limits_sync_smoke.dart` — ручной live-smoke синка (создаёт временное устройство и всегда
  удаляет его в finally, печатает только статусы/количества, без токенов).

Проверка live-синка с текущим sync-сервером: push/list/delete прошли, тестовая запись
`code-test-…` удалена и подтверждено её отсутствие в списке.


## Документация для агентов

Подробное описание архитектуры, API, инструментов, вложений, лимитов, безопасности, UI, тестов и известных граблей — в [`docs/agents/README.md`](docs/agents/README.md) (и корневой `AGENTS.md`).
