import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:path_provider/path_provider.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import 'incoming_file_dialog.dart';
import 'l10n.dart';
import 'limits_controller.dart';
import 'limits_page.dart';
import 'notes_screen.dart';
import 'palette.dart';
import 'server/open_code_server.dart';
import 'server/pyodide_kernel.dart';
import 'server/settings.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const OpenCodeMobileApp());
}

enum _Section { server, pairing, model, limits, logs }

class OpenCodeMobileApp extends StatefulWidget {
  const OpenCodeMobileApp({super.key});

  @override
  State<OpenCodeMobileApp> createState() => _OpenCodeMobileAppState();
}

class _OpenCodeMobileAppState extends State<OpenCodeMobileApp>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeLocales(List<Locale>? locales) {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final platformLocale = WidgetsBinding.instance.platformDispatcher.locale;
    L10n.setLocale(platformLocale);
    final scheme = ColorScheme.fromSeed(
      seedColor: Palette.accent,
      brightness: Brightness.dark,
      surface: Palette.panel,
    );
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'OpenCode Mobile Server',
      locale: Locale(L10n.languageCode),
      supportedLocales: const [Locale('en'), Locale('ru')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorScheme: scheme.copyWith(
          surface: Palette.bg,
          primary: Palette.accent,
          onPrimary: const Color(0xFF07131B),
          secondary: Palette.pine,
          onSecondary: const Color(0xFF06120C),
          error: Palette.danger,
        ),
        scaffoldBackgroundColor: Palette.bg,
        cardColor: Palette.panel,
        dividerColor: Palette.border,
        textTheme: ThemeData.dark().textTheme.apply(
          bodyColor: Palette.ink,
          displayColor: Palette.ink,
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: Palette.bg,
          surfaceTintColor: Colors.transparent,
          elevation: 0,
          scrolledUnderElevation: 0,
          foregroundColor: Palette.ink,
        ),
        drawerTheme: const DrawerThemeData(
          backgroundColor: Palette.panel,
          surfaceTintColor: Colors.transparent,
          width: 286,
        ),
        inputDecorationTheme: InputDecorationTheme(
          isDense: true,
          filled: true,
          fillColor: Palette.field,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 12,
            vertical: 12,
          ),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(4),
            borderSide: const BorderSide(color: Palette.border),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(4),
            borderSide: const BorderSide(color: Palette.border),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(4),
            borderSide: const BorderSide(color: Palette.accent),
          ),
          labelStyle: const TextStyle(color: Palette.muted),
          hintStyle: const TextStyle(color: Palette.muted),
          floatingLabelStyle: const TextStyle(color: Palette.accent),
        ),
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
            minimumSize: const Size(0, 40),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(5),
            ),
            textStyle: const TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        outlinedButtonTheme: OutlinedButtonThemeData(
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(0, 40),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(5),
            ),
            side: const BorderSide(color: Palette.border),
            textStyle: const TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
        textButtonTheme: TextButtonThemeData(
          style: TextButton.styleFrom(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(4),
            ),
            textStyle: const TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
        iconButtonTheme: IconButtonThemeData(
          style: IconButton.styleFrom(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(4),
            ),
          ),
        ),
        snackBarTheme: const SnackBarThemeData(
          behavior: SnackBarBehavior.floating,
          backgroundColor: Palette.field,
          contentTextStyle: TextStyle(color: Palette.ink, fontSize: 13),
        ),
        listTileTheme: const ListTileThemeData(
          textColor: Palette.ink,
          iconColor: Palette.muted,
        ),
      ),
      home: const ServerHomePage(),
    );
  }
}

class ServerHomePage extends StatefulWidget {
  const ServerHomePage({super.key});

  @override
  State<ServerHomePage> createState() => _ServerHomePageState();
}

class _ServerHomePageState extends State<ServerHomePage>
    with WidgetsBindingObserver {
  static const _keepAlive = MethodChannel('opencode_mobile_server/keepalive');
  static const _incomingChannel = MethodChannel(
    'opencode_mobile_server/incoming',
  );
  final _scaffoldKey = GlobalKey<ScaffoldState>();
  _Section _section = _Section.server;
  LimitsController? _limits;

  OpenCodeServer? _server;
  bool _running = false;
  bool _ready = false;
  bool _busy = false;
  String? _initError;
  int _port = 0;

  final List<Map<String, dynamic>> _incomingQueue = [];
  bool _processingIncoming = false;
  final List<String> _logs = [];
  List<String> _files = [];
  List<String> _topics = [];

  PairingCode? _pairing;
  String? _pairLink;
  Timer? _ticker;
  int _secondsLeft = 0;

  final _baseUrlCtrl = TextEditingController();
  final _apiKeyCtrl = TextEditingController();
  final _modelCtrl = TextEditingController();
  final _providerCtrl = TextEditingController();
  bool _showApiKey = false;
  bool _showToken = false;
  bool _vision = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _incomingChannel.setMethodCallHandler((call) async {
      if (call.method == 'incoming') {
        unawaited(_drainIncoming());
      }
      return null;
    });
    unawaited(_drainIncoming());
    unawaited(_bootstrap());
  }

  Future<void> _drainIncoming() async {
    try {
      final raw = await _incomingChannel.invokeMethod<Object?>('takePending');
      if (raw == null) return;
      final decoded = raw is String ? jsonDecode(raw) : raw;
      if (decoded is! List) return;
      var added = false;
      for (final item in decoded) {
        if (item is Map) {
          _incomingQueue.add(Map<String, dynamic>.from(item));
          added = true;
        }
      }
      if (added) unawaited(_processIncoming());
    } on MissingPluginException {
      // Non-Android host/tests: no incoming intents.
    } catch (error) {
      _appendLog('incoming file error: $error');
    }
  }

  Future<void> _processIncoming() async {
    if (_processingIncoming || _incomingQueue.isEmpty) return;
    final server = _server;
    if (!_ready || server == null || !mounted) return;
    _processingIncoming = true;
    final file = _incomingQueue.first;
    final tempPath = file['path'] as String? ?? '';
    try {
      final error = file['error'] as String?;
      if (error == 'too_large') {
        _showSnack(L10n.t('Входящий файл больше 50 МБ'));
      } else if (error != null) {
        _showSnack(L10n.t('Не удалось открыть файл из другого приложения'));
      } else if (tempPath.isNotEmpty) {
        final saved = await showIncomingFileDialog(
          context,
          server: server,
          file: file,
        );
        if (saved != null && saved.isNotEmpty) {
          await _refreshFiles();
          _showSnack(L10n.t('Файл сохранён: {path}', {'path': saved}));
        }
      }
    } catch (error) {
      _showSnack(L10n.t('Ошибка: {error}', {'error': '$error'}));
    } finally {
      if (_incomingQueue.isNotEmpty) _incomingQueue.removeAt(0);
      if (tempPath.isNotEmpty) {
        try {
          await _incomingChannel.invokeMethod<void>('cleanup', {
            'paths': [tempPath],
          });
        } on MissingPluginException {
          // ignore
        } catch (_) {}
      }
      _processingIncoming = false;
      if (_incomingQueue.isNotEmpty) unawaited(_processIncoming());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _ready) {
      unawaited(_refreshFiles());
      unawaited(_drainIncoming());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _incomingChannel.setMethodCallHandler(null);
    _ticker?.cancel();
    _limits?.dispose();
    final server = _server;
    if (server != null) {
      unawaited(server.stop());
      unawaited(server.dispose());
    }
    unawaited(_stopKeepAlive());
    _baseUrlCtrl.dispose();
    _apiKeyCtrl.dispose();
    _modelCtrl.dispose();
    _providerCtrl.dispose();
    super.dispose();
  }

  void _appendLog(String line) {
    if (!mounted) return;
    setState(() {
      _logs.add(line);
      if (_logs.length > 120) _logs.removeAt(0);
    });
  }

  Future<void> _startKeepAlive(int port) async {
    try {
      await _keepAlive.invokeMethod<void>('start', {'port': port});
    } on MissingPluginException {
      // Non-Android / tests: no foreground service.
    } catch (_) {}
  }

  Future<void> _stopKeepAlive() async {
    try {
      await _keepAlive.invokeMethod<void>('stop');
    } on MissingPluginException {
      // ignore
    } catch (_) {}
  }

  Future<void> _bootstrap() async {
    try {
      final support = await getApplicationSupportDirectory();
      final dataDir = '${support.path}/opencode_mobile';
      final server = OpenCodeServer(
        dataDir: dataDir,
        onLog: _appendLog,
        kernelFactory: PyodideKernel.new,
      );
      await server.init();
      await server.refreshNetworkInterfaces();
      await server.start(preferredPort: 4096);
      await _startKeepAlive(server.port);
      final llm = server.llm;
      _baseUrlCtrl.text = llm.baseUrl;
      _apiKeyCtrl.text = llm.apiKey;
      _modelCtrl.text = llm.model;
      _providerCtrl.text = llm.providerId;
      _vision = llm.vision;
      _server = server;
      _port = server.port;
      _running = true;
      _ready = true;
      final limits = LimitsController(server: server, dataDir: dataDir);
      _limits = limits;
      unawaited(limits.init());
      await _refreshFiles();
      _appendLog(
        L10n.t('Готово. Сервер доступен на {url}', {
          'url': 'http://127.0.0.1:$_port',
        }),
      );
      if (mounted) setState(() {});
      unawaited(_processIncoming());
    } catch (error) {
      _initError = '$error';
      if (mounted) setState(() {});
    }
  }

  Future<void> _refreshFiles() async {
    final server = _server;
    if (server == null) return;
    final files = await server.workspaceFiles();
    final topics = await server.workspaceTopics();
    if (!mounted) return;
    setState(() {
      _files = files;
      _topics = topics;
    });
  }

  Future<void> _toggleServer() async {
    final server = _server;
    if (server == null || _busy) return;
    setState(() => _busy = true);
    try {
      if (_running) {
        await server.stop();
        await _stopKeepAlive();
        _running = false;
        _cancelPairing();
      } else {
        await server.refreshNetworkInterfaces();
        await server.start(preferredPort: 4096);
        await _startKeepAlive(server.port);
        _port = server.port;
        _running = true;
      }
    } catch (error) {
      _showSnack(L10n.t('Ошибка: {error}', {'error': '$error'}));
    }
    if (mounted) setState(() => _busy = false);
  }

  void _cancelPairing() {
    _ticker?.cancel();
    _pairing = null;
    _pairLink = null;
    _secondsLeft = 0;
  }

  Future<void> _newPairing() async {
    final server = _server;
    if (server == null || !_running) return;
    setState(() => _busy = true);
    await server.refreshNetworkInterfaces();
    final pairing = server.createPairingCode();
    final origins = server.lanOrigins;
    final link = origins.isEmpty
        ? null
        : server.pairingDeepLink(pairing, origins: origins);
    _ticker?.cancel();
    setState(() {
      _pairing = pairing;
      _pairLink = link;
      _secondsLeft = pairing.expiresIn;
      _busy = false;
    });
    _ticker = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) return;
      final left = _pairing?.expiresIn ?? 0;
      if (left <= 0) {
        timer.cancel();
        setState(() {
          _pairing = null;
          _pairLink = null;
          _secondsLeft = 0;
        });
      } else {
        setState(() => _secondsLeft = left);
      }
    });
  }

  Future<void> _saveModel() async {
    final server = _server;
    if (server == null) return;
    final old = server.llm;
    final providerId = _providerCtrl.text.trim().isEmpty
        ? 'opencode-go'
        : _providerCtrl.text.trim();
    final providerName = providerId == 'opencode-go'
        ? 'OpenCode Go'
        : (providerId == old.providerId
              ? old.providerName
              : 'OpenAI compatible');
    final config = LlmConfig(
      baseUrl: _baseUrlCtrl.text.trim(),
      apiKey: _apiKeyCtrl.text.trim(),
      model: _modelCtrl.text.trim(),
      providerId: providerId,
      providerName: providerName,
      contextLimit: old.contextLimit,
      maxOutput: old.maxOutput,
      vision: _vision,
    );
    await server.updateLlm(config);
    if (!mounted) return;
    _showSnack(L10n.t('Настройки модели сохранены'));
    setState(() {});
  }

  Future<void> _saveOpenCodeKey() async {
    final server = _server;
    if (server == null) return;
    final key = _apiKeyCtrl.text.trim();
    if (key.isEmpty) {
      _showSnack(L10n.t('Введите ключ OpenCode API (oc_sk_…)'));
      return;
    }
    final old = server.llm;
    final alreadyOpenCode =
        old.baseUrl.contains('opencode.ai') || old.providerId == 'opencode-go';
    final model = alreadyOpenCode && old.model.trim().isNotEmpty
        ? old.model.trim()
        : 'deepseek-v4.1-flash';
    final config = old.copy()
      ..apiKey = key
      ..baseUrl = 'https://opencode.ai/inference/go/openai/v1'
      ..model = model
      ..providerId = 'opencode-go'
      ..providerName = 'OpenCode Go';
    await server.updateLlm(config);
    if (!mounted) return;
    _baseUrlCtrl.text = config.baseUrl;
    _modelCtrl.text = config.model;
    _providerCtrl.text = config.providerId;
    _vision = config.vision;
    setState(() {});
    _showSnack(L10n.t('Ключ OpenCode сохранён: OpenCode Go · {model}', {'model': config.model}));
  }

  void _showSnack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _copy(String text, String what) async {
    await Clipboard.setData(ClipboardData(text: text));
    _showSnack(L10n.t('Скопировано: {what}', {'what': L10n.t(what)}));
  }

  Future<void> _openInOfficialApp() async {
    final link = _pairLink;
    if (link == null) return;
    try {
      final opened = await launchUrl(
        Uri.parse(link),
        mode: LaunchMode.externalApplication,
      );
      if (!opened && mounted) {
        _showSnack(
          L10n.t('Не удалось открыть OpenCode — скопируйте ссылку и вставьте её в поле адреса'),
        );
      }
    } catch (_) {
      if (mounted) {
        _showSnack(
          L10n.t('Приложение OpenCode не найдено — скопируйте ссылку и вставьте её в поле адреса'),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final title = switch (_section) {
      _Section.server => L10n.t('Сервер'),
      _Section.pairing => L10n.t('Подключение'),
      _Section.model => 'OpenCode API',
      _Section.limits => L10n.t('Лимиты Go'),
      _Section.logs => L10n.t('Журнал'),
    };
    return Scaffold(
      key: _scaffoldKey,
      appBar: AppBar(
        leading: IconButton(
          tooltip: L10n.t('Разделы'),
          icon: const Icon(Icons.menu_rounded),
          onPressed: () => _scaffoldKey.currentState?.openDrawer(),
        ),
        title: Text(
          title,
          style: const TextStyle(
            fontSize: 19,
            fontWeight: FontWeight.w700,
            fontFamily: 'serif',
            letterSpacing: 0.1,
          ),
        ),
        actions: [
          if (_ready)
            Padding(
              padding: const EdgeInsets.only(right: 16),
              child: Center(
                child: Text(
                  _running ? '● :$_port' : L10n.t('○ остановлен'),
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11.5,
                    color: _running ? Palette.pine : Palette.muted,
                  ),
                ),
              ),
            ),
        ],
      ),
      drawer: _buildDrawer(),
      body: _buildBody(),
    );
  }

  Widget _buildDrawer() {
    final server = _server;
    return Drawer(
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 18, 16, 14),
              child: Row(
                children: [
                  Container(
                    width: 32,
                    height: 32,
                    decoration: BoxDecoration(
                      border: Border.all(color: Palette.border),
                      borderRadius: BorderRadius.circular(4),
                      color: Palette.field,
                    ),
                    child: const Icon(
                      Icons.terminal_rounded,
                      size: 18,
                      color: Palette.accent,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'OpenCode Server',
                          style: TextStyle(
                            fontFamily: 'serif',
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          _ready
                              ? (_running
                                    ? L10n.t('работает · localhost:{port}', {'port': '$_port'})
                                    : L10n.t('остановлен'))
                              : L10n.t('запуск…'),
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 10.5,
                            color: _running ? Palette.pine : Palette.muted,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1, color: Palette.border),
            Padding(
              padding: EdgeInsets.fromLTRB(16, 14, 16, 6),
              child: Text(
                L10n.t('РАЗДЕЛЫ'),
                style: TextStyle(
                  fontSize: 10,
                  letterSpacing: 1.1,
                  color: Palette.muted,
                  fontFamily: 'monospace',
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            _drawerItem(_Section.server, Icons.dns_outlined, L10n.t('Сервер')),
            _drawerItem(_Section.pairing, Icons.link_rounded, L10n.t('Подключение')),
            _drawerItem(_Section.model, Icons.key_rounded, 'OpenCode API'),
            _limitsDrawerItem(),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
              child: ListTile(
                dense: true,
                visualDensity: const VisualDensity(vertical: -1),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
                leading: const Icon(
                  Icons.folder_outlined,
                  size: 19,
                  color: Palette.muted,
                ),
                title: Text(L10n.t('Файлы'), style: TextStyle(fontSize: 14)),
                trailing: Text(
                  '${_topics.length}/${_files.length}',
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 10.5,
                    color: Palette.muted,
                  ),
                ),
                onTap: () {
                  Navigator.of(context).pop();
                  unawaited(_openFiles());
                },
              ),
            ),
            _drawerItem(_Section.logs, Icons.receipt_long_outlined, L10n.t('Журнал')),
            const Spacer(),
            const Divider(height: 1, color: Palette.border),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
              child: Text(
                '${server?.llm.model ?? 'deepseek-v4.1-flash'}\n${server?.llm.providerName ?? 'OpenCode Go'} · v2.1.0-mobile',
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 10.5,
                  color: Palette.muted,
                  height: 1.55,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _drawerItem(_Section section, IconData icon, String label) {
    final selected = _section == section;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
      child: ListTile(
        dense: true,
        visualDensity: const VisualDensity(vertical: -1),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        leading: Icon(
          icon,
          size: 19,
          color: selected ? Palette.accent : Palette.muted,
        ),
        title: Text(
          label,
          style: TextStyle(
            fontSize: 14,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
        selected: selected,
        selectedTileColor: Palette.field,
        selectedColor: Palette.accent,
        onTap: () {
          Navigator.of(context).pop();
          setState(() => _section = section);
        },
      ),
    );
  }

  Widget _limitsDrawerItem() {
    final controller = _limits;
    if (controller == null) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
        child: ListTile(
          dense: true,
          visualDensity: const VisualDensity(vertical: -1),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
          leading: const Icon(
            Icons.speed_rounded,
            size: 19,
            color: Palette.muted,
          ),
          title: Text(L10n.t('Лимиты Go'), style: TextStyle(fontSize: 14)),
          subtitle: const Text(
            '…',
            style: TextStyle(fontSize: 10.5, color: Palette.muted),
          ),
        ),
      );
    }
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final snap = controller.snapshot;
        final pct = snap?.todayPercent;
        final budget = snap?.dailyBudgetPercent ?? 100.0 / 30.0;
        final fraction = snap?.budgetFraction;
        final over = pct != null && pct > budget;
        final selected = _section == _Section.limits;
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
          child: ListTile(
            dense: true,
            visualDensity: const VisualDensity(vertical: -1),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(4),
            ),
            selected: selected,
            selectedTileColor: Palette.field,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 16,
              vertical: 2,
            ),
            leading: Icon(
              Icons.speed_rounded,
              size: 19,
              color: selected ? Palette.accent : Palette.muted,
            ),
            title: Row(
              children: [
                Expanded(
                  child: Text(L10n.t('Лимиты Go'), style: TextStyle(fontSize: 14)),
                ),
                Text(
                  pct == null ? '—' : '${pct.toStringAsFixed(1)}%',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: over
                        ? Palette.danger
                        : (selected ? Palette.accent : Palette.ink),
                  ),
                ),
              ],
            ),
            subtitle: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: 5),
                LinearProgressIndicator(
                  value: fraction == null
                      ? 0
                      : fraction.clamp(0.0, 1.0).toDouble(),
                  minHeight: 3,
                  backgroundColor: Palette.border,
                  valueColor: AlwaysStoppedAnimation<Color>(
                    over ? Palette.danger : Palette.accent,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  pct == null
                      ? L10n.t('нет данных')
                      : L10n.t('{source} · бюджет {budget}%', {'source': L10n.t(snap!.todaySource == 'sync' ? 'все устройства' : 'это устройство'), 'budget': budget.toStringAsFixed(2)}),
                  style: const TextStyle(fontSize: 10.5, color: Palette.muted),
                ),
              ],
            ),
            onTap: () {
              Navigator.of(context).pop();
              setState(() => _section = _Section.limits);
              unawaited(controller.refresh());
            },
          ),
        );
      },
    );
  }

  Future<void> _openFiles() async {
    final server = _server;
    if (server == null) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => NotesScreen(server: server)),
    );
    await _refreshFiles();
  }

  Widget _buildBody() {
    if (!_ready) {
      if (_initError != null) {
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.error_outline_rounded,
                  color: Palette.danger,
                  size: 36,
                ),
                const SizedBox(height: 12),
                Text(
                  L10n.t('Не удалось запустить сервер'),
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 8),
                SelectableText(
                  _initError!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Palette.muted, fontSize: 12.5),
                ),
              ],
            ),
          ),
        );
      }
      return const Center(
        child: CircularProgressIndicator(strokeWidth: 2, color: Palette.accent),
      );
    }
    return switch (_section) {
      _Section.server => _serverPage(),
      _Section.pairing => _pairingPage(),
      _Section.model => _modelPage(),
      _Section.limits => LimitsPage(server: _server!, controller: _limits!),
      _Section.logs => _logsPage(),
    };
  }

  Widget _label(String text) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Text(
      text,
      style: const TextStyle(
        fontSize: 10.5,
        letterSpacing: 1.0,
        color: Palette.muted,
        fontFamily: 'monospace',
        fontWeight: FontWeight.w600,
      ),
    ),
  );

  Widget _hr() =>
      const Divider(height: 30, thickness: 1, color: Palette.border);

  Widget _mutedText(String text) => Text(
    text,
    style: const TextStyle(color: Palette.muted, fontSize: 12.5, height: 1.42),
  );

  Widget _serverPage() {
    final server = _server!;
    final urls = <String>['http://127.0.0.1:$_port', ...server.lanOrigins];
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 32),
      children: [
        Row(
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                color: _running ? Palette.pine : Palette.danger,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Text(
                _running ? L10n.t('Сервер работает') : L10n.t('Сервер остановлен'),
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (_running)
              Text(
                L10n.t('порт {port}', {'port': '$_port'}),
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12,
                  color: Palette.muted,
                ),
              ),
          ],
        ),
        const SizedBox(height: 14),
        SizedBox(
          width: double.infinity,
          child: _running
              ? OutlinedButton.icon(
                  onPressed: _busy ? null : _toggleServer,
                  icon: const Icon(Icons.stop_circle_outlined, size: 18),
                  label: Text(L10n.t('Остановить сервер')),
                )
              : FilledButton.icon(
                  onPressed: _busy ? null : _toggleServer,
                  icon: const Icon(Icons.play_arrow_rounded, size: 19),
                  label: Text(L10n.t('Запустить сервер')),
                ),
        ),
        _hr(),
        if (_running) ...[
          _label(L10n.t('АДРЕСА')),
          for (final url in urls) _copyRow(url, mono: true),
          const SizedBox(height: 18),
          _label(L10n.t('ПАРОЛЬ ЛОКАЛЬНОГО СЕРВЕРА')),
          _mutedText(
            L10n.t('Логин opencode. Это вход для официального клиента, а не ключ OpenCode API.'),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              const Text(
                'opencode / ',
                style: TextStyle(fontFamily: 'monospace', fontSize: 13),
              ),
              Expanded(
                child: Text(
                  _showToken ? server.token : '•' * 22,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                ),
              ),
              IconButton(
                tooltip: L10n.t('Показать пароль'),
                visualDensity: VisualDensity.compact,
                onPressed: () => setState(() => _showToken = !_showToken),
                icon: Icon(
                  _showToken
                      ? Icons.visibility_off_rounded
                      : Icons.visibility_rounded,
                  size: 18,
                  color: Palette.muted,
                ),
              ),
              IconButton(
                tooltip: L10n.t('Копировать пароль'),
                visualDensity: VisualDensity.compact,
                onPressed: () => _copy(server.token, 'Пароль'),
                icon: const Icon(
                  Icons.copy_rounded,
                  size: 17,
                  color: Palette.muted,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          _mutedText(
            L10n.t('Сервер слушает Wi‑Fi и localhost; пока он запущен, Android держит процесс в фоне через уведомление.'),
          ),
        ] else ...[
          _mutedText(
            L10n.t('Запустите сервер, чтобы подключить официальное приложение OpenCode на этом телефоне.'),
          ),
        ],
      ],
    );
  }

  Widget _copyRow(String value, {bool mono = false}) => Container(
    padding: const EdgeInsets.symmetric(vertical: 7),
    decoration: BoxDecoration(
      border: Border(
        bottom: BorderSide(color: Palette.border.withValues(alpha: 0.55)),
      ),
    ),
    child: Row(
      children: [
        Expanded(
          child: SelectableText(
            value,
            style: TextStyle(
              fontFamily: mono ? 'monospace' : null,
              fontSize: mono ? 12.5 : 13,
            ),
          ),
        ),
        IconButton(
          tooltip: L10n.t('Копировать'),
          visualDensity: VisualDensity.compact,
          onPressed: () => _copy(value, 'Текст'),
          icon: const Icon(Icons.copy_rounded, size: 16, color: Palette.muted),
        ),
      ],
    ),
  );

  Widget _pairingPage() {
    final server = _server!;
    if (!_running) {
      return ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _label(L10n.t('ПОДКЛЮЧЕНИЕ')),
          _mutedText(L10n.t('Сначала запустите сервер в разделе «Сервер».')),
        ],
      );
    }
    final remaining = _secondsLeft;
    final mins = remaining ~/ 60;
    final secs = (remaining % 60).toString().padLeft(2, '0');
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 32),
      children: [
        _label(L10n.t('БЫСТРОЕ ПОДКЛЮЧЕНИЕ')),
        _mutedText(
          L10n.t('Одноразовый код на 5 минут. Отсканируйте QR в приложении OpenCode (Android/iOS) или откройте ссылку на этом же телефоне.'),
        ),
        const SizedBox(height: 12),
        SizedBox(
          width: double.infinity,
          child: FilledButton.icon(
            onPressed: (!_running || _busy) ? null : _newPairing,
            icon: const Icon(Icons.add_link_rounded, size: 18),
            label: Text(
              _pairing == null ? L10n.t('Создать код подключения') : L10n.t('Новый код'),
            ),
          ),
        ),
        if (_pairing != null) ...[
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: _mutedText(
                  _pairLink != null
                      ? L10n.t('Код действует до истечения таймера')
                      : L10n.t('Нет Wi‑Fi/LAN адреса — используйте ручной ввод'),
                ),
              ),
              Text(
                '$mins:$secs',
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 13,
                  color: Palette.accent,
                ),
              ),
            ],
          ),
          if (_pairLink != null) ...[
            const SizedBox(height: 14),
            Center(
              child: Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: QrImageView(
                  data: _pairLink!,
                  version: QrVersions.auto,
                  size: 206,
                  backgroundColor: Colors.white,
                  eyeStyle: const QrEyeStyle(
                    eyeShape: QrEyeShape.square,
                    color: Colors.black,
                  ),
                  dataModuleStyle: const QrDataModuleStyle(
                    dataModuleShape: QrDataModuleShape.square,
                    color: Colors.black,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.fromLTRB(10, 8, 4, 8),
              decoration: BoxDecoration(
                color: Palette.field,
                borderRadius: BorderRadius.circular(4),
                border: Border.all(color: Palette.border),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: SelectableText(
                      _pairLink!,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 10.5,
                        height: 1.4,
                        color: Palette.muted,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: L10n.t('Копировать ссылку'),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _copy(_pairLink!, 'Код'),
                    icon: const Icon(
                      Icons.copy_rounded,
                      size: 16,
                      color: Palette.muted,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: _openInOfficialApp,
                icon: const Icon(Icons.open_in_new_rounded, size: 17),
                label: Text(L10n.t('Открыть в приложении OpenCode')),
              ),
            ),
            const SizedBox(height: 8),
            _mutedText(
              L10n.t('На том же телефоне QR сканировать нечем: нажмите «Открыть в приложении OpenCode» (нужен Wi‑Fi) или вставьте ссылку в поле адреса сервера.'),
            ),
          ] else ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Palette.warnBg,
                borderRadius: BorderRadius.circular(4),
                border: Border.all(color: Palette.warnBorder),
              ),
              child: Text(
                L10n.t('Не найден Wi‑Fi/LAN адрес телефона. Официальное приложение не принимает pairing-ссылку только с 127.0.0.1 — используйте ручной ввод ниже.'),
                style: TextStyle(
                  fontSize: 12,
                  color: Palette.warnInk,
                  height: 1.38,
                ),
              ),
            ),
          ],
        ],
        _hr(),
        _label(L10n.t('ВРУЧНУЮ В ОФИЦИАЛЬНОМ ПРИЛОЖЕНИИ')),
        _mutedText(L10n.t('«Ввести сервер вручную» → адрес, логин и пароль:')),
        const SizedBox(height: 6),
        _manualRow(L10n.t('Адрес'), 'http://127.0.0.1:$_port'),
        _manualRow(L10n.t('Логин'), 'opencode'),
        _manualRow(L10n.t('Пароль'), server.token, obscure: !_showToken),
      ],
    );
  }

  Widget _manualRow(String label, String value, {bool obscure = false}) =>
      Container(
        padding: const EdgeInsets.symmetric(vertical: 7),
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(color: Palette.border.withValues(alpha: 0.55)),
          ),
        ),
        child: Row(
          children: [
            SizedBox(
              width: 58,
              child: Text(
                label,
                style: const TextStyle(color: Palette.muted, fontSize: 12),
              ),
            ),
            Expanded(
              child: Text(
                obscure ? '•' * 20 : value,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            IconButton(
              tooltip: L10n.t('Копировать {label}', {'label': L10n.t(label)}),
              visualDensity: VisualDensity.compact,
              onPressed: () => _copy(value, label),
              icon: const Icon(
                Icons.copy_rounded,
                size: 16,
                color: Palette.muted,
              ),
            ),
          ],
        ),
      );

  Widget _modelPage() {
    final server = _server!;
    final configured = server.llm;
    final hasKey = configured.apiKey.trim().isNotEmpty;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 32),
      children: [
        _label('OPENCODE API'),
        _mutedText(
          L10n.t('Вставьте ключ OpenCode (oc_sk_…). Всё остальное настроится само: OpenCode Go, модель DeepSeek V4.1 Flash 1214 (deepseek-v4.1-flash), режим по умолчанию.'),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _apiKeyCtrl,
          obscureText: !_showApiKey,
          decoration: InputDecoration(
            labelText: 'API Key OpenCode',
            hintText: 'oc_sk_…',
            suffixIcon: IconButton(
              icon: Icon(
                _showApiKey
                    ? Icons.visibility_off_rounded
                    : Icons.visibility_rounded,
                size: 19,
                color: Palette.muted,
              ),
              onPressed: () => setState(() => _showApiKey = !_showApiKey),
            ),
          ),
          autocorrect: false,
          enableSuggestions: false,
        ),
        if (hasKey) ...[
          const SizedBox(height: 10),
          Row(
            children: [
              const Icon(
                Icons.check_circle_outline_rounded,
                size: 16,
                color: Palette.pine,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  '${configured.providerName} · ${configured.model}',
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontFamily: 'monospace',
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ],
        const SizedBox(height: 12),
        SizedBox(
          width: double.infinity,
          child: FilledButton.icon(
            onPressed: _saveOpenCodeKey,
            icon: const Icon(Icons.key_rounded, size: 18),
            label: Text(L10n.t('Сохранить ключ OpenCode')),
          ),
        ),
        const SizedBox(height: 6),
        Theme(
          data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
          child: ExpansionTile(
            tilePadding: EdgeInsets.zero,
            childrenPadding: const EdgeInsets.only(top: 8, bottom: 4),
            iconColor: Palette.muted,
            collapsedIconColor: Palette.muted,
            title: Text(
              L10n.t('Дополнительно: другая модель или Base URL'),
              style: TextStyle(color: Palette.muted, fontSize: 12),
            ),
            children: [
              TextField(
                controller: _baseUrlCtrl,
                decoration: const InputDecoration(
                  labelText: 'Base URL',
                  hintText: 'https://opencode.ai/inference/go/openai/v1',
                ),
                keyboardType: TextInputType.url,
                autocorrect: false,
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    flex: 5,
                    child: TextField(
                      controller: _modelCtrl,
                      decoration: InputDecoration(
                        labelText: L10n.t('Модель'),
                        hintText: 'deepseek-v4.1-flash',
                      ),
                      autocorrect: false,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 3,
                    child: TextField(
                      controller: _providerCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Provider ID',
                      ),
                      autocorrect: false,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      L10n.t('Модель понимает картинки (vision)'),
                      style: TextStyle(fontSize: 12.5),
                    ),
                  ),
                  Switch(
                    value: _vision,
                    onChanged: (value) => setState(() => _vision = value),
                  ),
                ],
              ),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: _saveModel,
                  icon: const Icon(Icons.save_outlined, size: 17),
                  label: Text(L10n.t('Сохранить вручную')),
                ),
              ),
            ],
          ),
        ),
        _hr(),
        _label(L10n.t('ТЕКУЩАЯ КОНФИГУРАЦИЯ')),
        _manualRow('Base URL', configured.baseUrl),
        _manualRow(L10n.t('Модель'), configured.model),
        _manualRow('Provider', configured.providerId),
        const SizedBox(height: 10),
        _mutedText(
          L10n.t('Ключ хранится только в приватной папке приложения и не показывается в API/логах. Для OpenCode Go используется заголовок x-opencode-session.'),
        ),
      ],
    );
  }

  Widget _logsPage() {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 24),
      children: [
        Row(
          children: [
            Expanded(child: _label(L10n.t('ЖУРНАЛ СЕРВЕРА'))),
            Text(
              '${_logs.length}',
              style: const TextStyle(
                color: Palette.muted,
                fontSize: 12,
                fontFamily: 'monospace',
              ),
            ),
            IconButton(
              tooltip: L10n.t('Копировать журнал'),
              visualDensity: VisualDensity.compact,
              onPressed: _logs.isEmpty
                  ? null
                  : () => _copy(_logs.join('\n'), 'Журнал'),
              icon: const Icon(
                Icons.copy_rounded,
                size: 16,
                color: Palette.muted,
              ),
            ),
          ],
        ),
        Container(
          height: 480,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: Palette.codeBg,
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: Palette.border),
          ),
          child: SingleChildScrollView(
            child: SelectableText(
              _logs.isEmpty ? L10n.t('Пока пусто') : _logs.join('\n'),
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 10.5,
                height: 1.5,
                color: Palette.codeText,
              ),
            ),
          ),
        ),
        const SizedBox(height: 8),
        _mutedText(
          L10n.t('Журнал хранится только в памяти и очищается при перезапуске. Ключи и тексты сообщений в него не пишутся.'),
        ),
      ],
    );
  }
}
