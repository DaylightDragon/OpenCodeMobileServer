import 'package:flutter/widgets.dart';

/// Tiny two-language (ru/en) string table. Russian is the source language;
/// English translations are keyed by the Russian template with `{name}`
/// placeholders. Unknown keys fall back to the Russian text.
class L10n {
  static String _language = 'en';

  static String get languageCode => _language;
  static bool get isRussian => _language == 'ru';

  /// Update from the system locale; only English and Russian are supported,
  /// everything else falls back to English.
  static void setLocale(Locale locale) {
    _language = locale.languageCode == 'ru' ? 'ru' : 'en';
  }

  static String t(String ru, [Map<String, String>? args]) {
    var value = isRussian ? ru : (_en[ru] ?? ru);
    if (args != null) {
      for (final entry in args.entries) {
        value = value.replaceAll('{${entry.key}}', entry.value);
      }
    }
    return value;
  }

  static const Map<String, String> _en = {
    // main.dart
    'Готово. Сервер доступен на {url}': 'Ready. Server available at {url}',
    'Ошибка: {error}': 'Error: {error}',
    'Настройки модели сохранены': 'Model settings saved',
    'Введите ключ OpenCode API (oc_sk_…)':
        'Enter the OpenCode API key (oc_sk_…)',
    'Ключ OpenCode сохранён: OpenCode Go · {model}':
        'OpenCode key saved: OpenCode Go · {model}',
    'Скопировано: {what}': 'Copied: {what}',
    'Пароль': 'Password',
    'Текст': 'Text',
    'Журнал': 'Log',
    'Код': 'Code',
    'Ссылка': 'Link',
    'Не удалось открыть OpenCode — скопируйте ссылку и вставьте её в поле адреса':
        'Could not open OpenCode — copy the link and paste it into the address field',
    'Приложение OpenCode не найдено — скопируйте ссылку и вставьте её в поле адреса':
        'OpenCode app not found — copy the link and paste it into the address field',
    'Сервер': 'Server',
    'Подключение': 'Connection',
    'Лимиты Go': 'Go limits',
    'Разделы': 'Sections',
    '○ остановлен': '○ stopped',
    '● :{port}': '● :{port}',
    'работает · localhost:{port}': 'running · localhost:{port}',
    'остановлен': 'stopped',
    'запуск…': 'starting…',
    'РАЗДЕЛЫ': 'SECTIONS',
    'Файлы': 'Files',
    'нет данных': 'no data',
    'все устройства': 'all devices',
    'это устройство': 'this device',
    '{source} · бюджет {budget}%': '{source} · budget {budget}%',
    'Не удалось запустить сервер': 'Failed to start the server',
    'Сервер работает': 'Server is running',
    'Сервер остановлен': 'Server is stopped',
    'порт {port}': 'port {port}',
    'Остановить сервер': 'Stop server',
    'Запустить сервер': 'Start server',
    'АДРЕСА': 'ADDRESSES',
    'ПАРОЛЬ ЛОКАЛЬНОГО СЕРВЕРА': 'LOCAL SERVER PASSWORD',
    'Логин opencode. Это вход для официального клиента, а не ключ OpenCode API.':
        'Login opencode. This is the sign-in for the official client, not an OpenCode API key.',
    'Показать пароль': 'Show password',
    'Копировать пароль': 'Copy password',
    'Сервер слушает Wi‑Fi и localhost; пока он запущен, Android держит процесс в фоне через уведомление.':
        'The server listens on Wi‑Fi and localhost; while running, Android keeps it alive in the background with a notification.',
    'Запустите сервер, чтобы подключить официальное приложение OpenCode на этом телефоне.':
        'Start the server to connect the official OpenCode app on this phone.',
    'Копировать': 'Copy',
    'ПОДКЛЮЧЕНИЕ': 'CONNECTION',
    'Сначала запустите сервер в разделе «Сервер».':
        'Start the server in the Server section first.',
    'БЫСТРОЕ ПОДКЛЮЧЕНИЕ': 'QUICK CONNECT',
    'Одноразовый код на 5 минут. Отсканируйте QR в приложении OpenCode (Android/iOS) или откройте ссылку на этом же телефоне.':
        'One-time code valid for 5 minutes. Scan the QR in the OpenCode app (Android/iOS) or open the link on this phone.',
    'Создать код подключения': 'Create connection code',
    'Новый код': 'New code',
    'Код действует до истечения таймера': 'Code is valid until the timer expires',
    'Нет Wi‑Fi/LAN адреса — используйте ручной ввод':
        'No Wi‑Fi/LAN address — use manual entry',
    'Копировать ссылку': 'Copy link',
    'Открыть в приложении OpenCode': 'Open in OpenCode app',
    'На том же телефоне QR сканировать нечем: нажмите «Открыть в приложении OpenCode» (нужен Wi‑Fi) или вставьте ссылку в поле адреса сервера.':
        'There is no way to scan the QR on the same phone: tap “Open in OpenCode app” (Wi‑Fi required) or paste the link into the server address field.',
    'Не найден Wi‑Fi/LAN адрес телефона. Официальное приложение не принимает pairing-ссылку только с 127.0.0.1 — используйте ручной ввод ниже.':
        'No phone Wi‑Fi/LAN address found. The official app rejects a pairing link with only 127.0.0.1 — use manual entry below.',
    'ВРУЧНУЮ В ОФИЦИАЛЬНОМ ПРИЛОЖЕНИИ':
        'MANUAL ENTRY IN THE OFFICIAL APP',
    '«Ввести сервер вручную» → адрес, логин и пароль:':
        '“Enter server manually” → address, login and password:',
    'Адрес': 'Address',
    'Логин': 'Login',
    'Копировать {label}': 'Copy {label}',
    'Вставьте ключ OpenCode (oc_sk_…). Всё остальное настроится само: OpenCode Go, модель DeepSeek V4.1 Flash 1214 (deepseek-v4.1-flash), режим по умолчанию.':
        'Paste the OpenCode key (oc_sk_…). Everything else is set up automatically: OpenCode Go, model DeepSeek V4.1 Flash 1214 (deepseek-v4.1-flash), default reasoning mode.',
    'Сохранить ключ OpenCode': 'Save OpenCode key',
    'Дополнительно: другая модель или Base URL':
        'Advanced: another model or Base URL',
    'Модель': 'Model',
    'Модель понимает картинки (vision)':
        'Model understands images (vision)',
    'Сохранить вручную': 'Save manually',
    'ТЕКУЩАЯ КОНФИГУРАЦИЯ': 'CURRENT CONFIGURATION',
    'Ключ хранится только в приватной папке приложения и не показывается в API/логах. Для OpenCode Go используется заголовок x-opencode-session.':
        "The key is stored only in the app's private folder and is never shown in the API or logs. OpenCode Go uses the x-opencode-session header.",
    'ЖУРНАЛ СЕРВЕРА': 'SERVER LOG',
    'Копировать журнал': 'Copy log',
    'Пока пусто': 'Empty so far',
    'Журнал хранится только в памяти и очищается при перезапуске. Ключи и тексты сообщений в него не пишутся.':
        'The log is kept in memory only and cleared on restart. Keys and message text are never written to it.',
    // notes_screen.dart
    'Новая папка': 'New folder',
    'Новая папка в {parent}': 'New folder in {parent}',
    'Название': 'Name',
    'Учёба': 'Study',
    'Отмена': 'Cancel',
    'Создать': 'Create',
    'Некорректное имя папки': 'Invalid folder name',
    'Не удалось создать: {error}': 'Could not create: {error}',
    'Новый файл': 'New file',
    'Папка': 'Folder',
    'Учёба/Математика или пусто': 'Study/Math or leave empty',
    'Имя файла': 'File name',
    'файл.md': 'file.md',
    'Укажите имя файла': 'Enter a file name',
    'Некорректный путь': 'Invalid path',
    'Файл уже существует': 'File already exists',
    'Переименовать / переместить': 'Rename / move',
    'Новый путь': 'New path',
    'Переместить': 'Move',
    'Перемещено: {path}': 'Moved: {path}',
    'Убрать папку в корзину?': 'Move folder to trash?',
    'Убрать файл в корзину?': 'Move file to trash?',
    '{path}\n\nФайл переместится в скрытую папку .trash внутри рабочей папки.':
        '{path}\n\nThe file will be moved to the hidden .trash folder inside the workspace.',
    'Убрать': 'Move to trash',
    'Перемещено в .trash': 'Moved to .trash',
    'Обновить': 'Refresh',
    'Поиск по файлам и папкам…': 'Search files and folders…',
    'Файлов пока нет': 'No files yet',
    'Ничего не найдено': 'Nothing found',
    'Файл в папке': 'New file in folder',
    'Убрать в корзину': 'Move to trash',
    'Убрать в корзину?': 'Move to trash?',
    'Не удалось открыть файл: {error}': 'Could not open file: {error}',
    'Сохранено': 'Saved',
    'Ошибка сохранения: {error}': 'Save error: {error}',
    'Предпросмотр': 'Preview',
    'Редактировать': 'Edit',
    'Сохранить': 'Save',
    'Текст скопирован': 'Text copied',
    'Копировать текст': 'Copy text',
    'Бинарный файл': 'Binary file',
    'Текст файла (Markdown поддерживается)…':
        'File text (Markdown supported)…',
    // limits_page.dart
    'Сохранено. Синхронизация выключена: имя устройства не указано.':
        'Saved. Sync is off: no device name set.',
    'Сохранено. Устройство: {name}': 'Saved. Device: {name}',
    'СЕГОДНЯ · ДНЕВНОЙ БЮДЖЕТ {budget}%':
        'TODAY · DAILY BUDGET {budget}%',
    'бюджет превышен на {value}%': 'over budget by {value}%',
    'осталось {value}% до бюджета': '{value}% left to budget',
    'Загрузка…': 'Loading…',
    'Все устройства (синхронизация включена)':
        'All devices (sync enabled)',
    'Это устройство{extra}': 'This device{extra}',
    'Локальный расход недоступен: {reason}':
        'Local usage unavailable: {reason}',
    'каталог моделей не загружен': 'model catalog not loaded',
    'ОКНА ЛИМИТОВ': 'LIMIT WINDOWS',
    'Укажите API-ключ OpenCode в разделе «OpenCode API» — тогда здесь появятся 5-часовое, недельное и месячное окна.':
        'Enter the OpenCode API key in the “OpenCode API” section to see the 5-hour, weekly and monthly windows here.',
    'Метры API ещё не загружены.': 'API meters are not loaded yet.',
    'ОКНА ЛИМИТОВ · OPENCODE GO': 'LIMIT WINDOWS · OPENCODE GO',
    'сброс {time}': 'resets {time}',
    'ИСТОРИЯ ПО ДНЯМ · % МЕСЯЧНОГО ЛИМИТА':
        'DAILY HISTORY · % OF MONTHLY LIMIT',
    'Пока нет данных.': 'No data yet.',
    'СИНХРОНИЗАЦИЯ УСТРОЙСТВ': 'DEVICE SYNC',
    'Выключена. Данные никуда не отправляются, пока вы не укажете имя устройства ниже.':
        'Off. Nothing is sent until you enter a device name below.',
    'Имя устройства «{name}» указано, но не заданы URL синка и токен — отправка не выполняется.':
        'Device name “{name}” is set, but sync URL and token are missing — nothing is sent.',
    'Устройство «{name}»{extra}': 'Device “{name}”{extra}',
    ' · ошибка: {error}': ' · error: {error}',
    'Последний обмен: {time}': 'Last exchange: {time}',
    '{name}{suffix}': '{name}{suffix}',
    ' (это устройство)': ' (this device)',
    'НАСТРОЙКИ ЛИМИТОВ': 'LIMIT SETTINGS',
    'API-ключ берётся из раздела «OpenCode API». Ключ, токен синка и пароль сервера шифруются Android Keystore в приватном хранилище приложения.':
        'The API key is taken from the “OpenCode API” section. The key, sync token and server password are encrypted with Android Keystore in the app’s private storage.',
    'Имя устройства': 'Device name',
    'например, Pixel — пусто = не отправлять':
        'e.g. Pixel — empty = do not send',
    'Пока поле пустое, синхронизация выключена. С указания имени начинается первая отправка (если заданы URL и токен синка).':
        'While the field is empty, sync is off. Entering a name starts the first upload (if sync URL and token are set).',
    'URL синхронизации': 'Sync URL',
    'Токен синхронизации': 'Sync token',
    'Тариф Go': 'Go plan',
    'Начало дня (час)': 'Day start (hour)',
    'Дневной бюджет, %': 'Daily budget, %',
    'Сохранить настройки лимитов': 'Save limit settings',
    // notebook_screen.dart
    'Ошибка обновления: {error}': 'Refresh error: {error}',
    'Не удалось сохранить: {error}': 'Could not save: {error}',
    'запуск Python…': 'starting Python…',
    'ошибка Python': 'Python error',
    'ядро остановлено': 'kernel stopped',
    'Python {version}': 'Python {version}',
    '{path} · {state}': '{path} · {state}',
    ' · {count} пак.': ' · {count} pkgs',
    '{percent}% из {share}%': '{percent}% of {share}%',
    'Выполнить все ячейки': 'Run all cells',
    'Остановить и перезапустить ядро': 'Stop and restart kernel',
    'Выполнить ячейку': 'Run cell',
    'Действия с ячейкой': 'Cell actions',
    'Выполнить': 'Run',
    'Выполнить всё до неё': 'Run all above',
    'Выполнить начиная с неё': 'Run from here',
    'Очистить выводы': 'Clear outputs',
    'Просмотр': 'Preview',
    'Вставить код ниже': 'Insert code below',
    'Вставить текст ниже': 'Insert text below',
    'Переместить выше': 'Move up',
    'Переместить ниже': 'Move down',
    'Удалить': 'Delete',
    'Python-код…': 'Python code…',
    'Текст ячейки…': 'Cell text…',
    '(нет вывода)': '(no output)',
    // incoming files ("Open with" / share)
    'Открыть в рабочей папке': 'Open in workspace',
    '{name} · {size} · {mime}': '{name} · {size} · {mime}',
    'В папку': 'Into folder',
    'Заменить файл': 'Replace file',
    'Папка (пусто = корень)': 'Folder (empty = root)',
    'например, Учёба/Математика': 'e.g. Study/Math',
    'Заменить файл {path}?': 'Replace file {path}?',
    'Заменить': 'Replace',
    'Выберите файл': 'Choose a file',
    'Выбрать файл для замены': 'Choose file to replace',
    'Выбранный файл': 'Selected file',
    'Файл не выбран': 'No file selected',
    'Входящий файл больше 50 МБ': 'Incoming file is larger than 50 MB',
    'Не удалось открыть файл из другого приложения':
        'Could not open the file from the other app',
    'Файл сохранён: {path}': 'File saved: {path}',
    // notebook conflicts and tags
    'Конфликт изменений ячейки': 'Cell edit conflict',
    'Ячейка была удалена на сервере, пока вы её редактировали. Выберите, что оставить.':
        'This cell was deleted on the server while you were editing it. Choose what to keep.',
    'Эту же ячейку изменили в другом месте (например, модель). Выберите, какую версию оставить.':
        'This cell was changed elsewhere (for example, by the model). Choose which version to keep.',
    'Ваша версия': 'Your version',
    'Версия на сервере': 'Server version',
    'Ячейка удалена': 'Cell deleted',
    'Принять удаление': 'Accept deletion',
    'Оставить серверную': 'Keep server version',
    'Восстановить мою': 'Restore mine',
    'Оставить мою': 'Keep mine',
    '(пусто)': '(empty)',
    'Скрытая ячейка': 'Hidden cell',
    'Код скрыт — показать': 'Code hidden — show',
    'Вывод скрыт — показать': 'Output hidden — show',
    'Свернуть ячейку': 'Collapse cell',
    'Скрыть код': 'Hide code',
    'Скрыть вывод': 'Hide output',
  };
}
