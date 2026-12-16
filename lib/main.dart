import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import 'notes_screen.dart';
import 'palette.dart';
import 'server/open_code_server.dart';
import 'server/settings.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const OpenCodeMobileApp());
}

const _bg = Palette.bg;
const _panel = Palette.panel;
const _panelBorder = Palette.border;
const _accent = Palette.accent;
const _muted = Palette.muted;

class OpenCodeMobileApp extends StatelessWidget {
  const OpenCodeMobileApp({super.key});

  @override
  Widget build(BuildContext context) {
    final scheme = ColorScheme.fromSeed(
      seedColor: Palette.accent,
      brightness: Brightness.light,
      surface: Palette.panel,
    );
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'OpenCode Mobile Server',
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.light,
        colorScheme: scheme.copyWith(
          surface: Palette.bg,
          primary: Palette.accent,
          onPrimary: Colors.white,
          secondary: Palette.pine,
        ),
        scaffoldBackgroundColor: Palette.bg,
        cardColor: Palette.panel,
        textTheme: ThemeData.light().textTheme.apply(
          bodyColor: Palette.ink,
          displayColor: Palette.ink,
        ),
        inputDecorationTheme: InputDecorationTheme(
          isDense: true,
          filled: true,
          fillColor: Palette.field,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(9),
            borderSide: const BorderSide(color: Palette.border),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(9),
            borderSide: const BorderSide(color: Palette.border),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(9),
            borderSide: const BorderSide(color: Palette.accent),
          ),
          labelStyle: const TextStyle(color: Palette.muted),
          hintStyle: const TextStyle(color: Palette.muted),
        ),
        snackBarTheme: SnackBarThemeData(
          behavior: SnackBarBehavior.floating,
          backgroundColor: Palette.ink,
          contentTextStyle: const TextStyle(color: Palette.panel, fontSize: 13),
        ),
        dividerColor: Palette.border,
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

  OpenCodeServer? _server;
  bool _running = false;
  bool _ready = false;
  bool _busy = false;
  String? _initError;
  int _port = 0;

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
    unawaited(_bootstrap());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _ready) {
      unawaited(_refreshFiles());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _ticker?.cancel();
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
      final server = OpenCodeServer(dataDir: dataDir, onLog: _appendLog);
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
      await _refreshFiles();
      _appendLog('Готово. Сервер доступен на http://127.0.0.1:$_port');
      if (mounted) setState(() {});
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
      _showSnack('Ошибка: $error');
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
    _showSnack('Настройки модели сохранены');
    setState(() {});
  }

  Future<void> _saveOpenCodeKey() async {
    final server = _server;
    if (server == null) return;
    final key = _apiKeyCtrl.text.trim();
    if (key.isEmpty) {
      _showSnack('Введите ключ OpenCode API (oc_sk_…)');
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
    _showSnack('Ключ OpenCode сохранён: OpenCode Go · ${config.model}');
  }

  void _showSnack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _copy(String text, String what) async {
    await Clipboard.setData(ClipboardData(text: text));
    _showSnack('$what скопирован${what == 'Пароль' ? '' : 'о'}');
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
          'Не удалось открыть OpenCode — скопируйте ссылку и вставьте её в поле адреса',
        );
      }
    } catch (_) {
      if (mounted) {
        _showSnack(
          'Приложение OpenCode не найдено — скопируйте ссылку и вставьте её в поле адреса',
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: _bg,
        surfaceTintColor: Colors.transparent,
        titleSpacing: 16,
        title: const Row(
          children: [
            Icon(Icons.terminal_rounded, color: _accent, size: 24),
            SizedBox(width: 10),
            Text(
              'OpenCode Mobile Server',
              style: TextStyle(
                fontSize: 19,
                fontWeight: FontWeight.w700,
                fontFamily: 'serif',
              ),
            ),
          ],
        ),
      ),
      body: !_ready
          ? Center(
              child: _initError != null
                  ? Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.error_outline,
                            color: Palette.danger,
                            size: 42,
                          ),
                          const SizedBox(height: 12),
                          const Text(
                            'Не удалось запустить сервер',
                            style: TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 8),
                          SelectableText(
                            _initError!,
                            textAlign: TextAlign.center,
                            style: const TextStyle(color: _muted),
                          ),
                        ],
                      ),
                    )
                  : const Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        CircularProgressIndicator(),
                        SizedBox(height: 16),
                        Text(
                          'Запуск сервера…',
                          style: TextStyle(color: _muted),
                        ),
                      ],
                    ),
            )
          : RefreshIndicator(
              onRefresh: () async {
                await _server?.refreshNetworkInterfaces();
                await _refreshFiles();
                if (mounted) setState(() {});
              },
              child: ListView(
                padding: const EdgeInsets.fromLTRB(14, 6, 14, 28),
                children: [
                  _buildStatusCard(),
                  const SizedBox(height: 12),
                  _buildPairingCard(),
                  const SizedBox(height: 12),
                  _buildModelCard(),
                  const SizedBox(height: 12),
                  _buildWorkspaceCard(),
                  const SizedBox(height: 12),
                  _buildLogsCard(),
                ],
              ),
            ),
    );
  }

  Widget _card({required Widget child}) => Container(
    decoration: BoxDecoration(
      color: _panel,
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: _panelBorder),
    ),
    padding: const EdgeInsets.all(16),
    child: child,
  );

  Widget _sectionTitle(IconData icon, String title, {String? trailing}) => Row(
    children: [
      Icon(icon, color: _accent, size: 19),
      const SizedBox(width: 8),
      Expanded(
        child: Text(
          title,
          style: const TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w700,
            fontFamily: 'serif',
          ),
        ),
      ),
      if (trailing != null)
        Text(trailing, style: const TextStyle(color: _muted, fontSize: 12)),
    ],
  );

  Widget _buildStatusCard() {
    final server = _server!;
    final urls = <String>['http://127.0.0.1:$_port', ...server.lanOrigins];
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 10,
                height: 10,
                decoration: BoxDecoration(
                  color: _running ? Palette.pine : Palette.danger,
                  shape: BoxShape.circle,
                  boxShadow: _running
                      ? [
                          BoxShadow(
                            color: Palette.pine.withValues(alpha: 0.18),
                            blurRadius: 8,
                          ),
                        ]
                      : null,
                ),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  _running ? 'Сервер работает' : 'Сервер остановлен',
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (_running)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 9,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: Palette.codeBg,
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text(
                    'порт $_port',
                    style: const TextStyle(
                      color: _accent,
                      fontSize: 12,
                      fontFamily: 'monospace',
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 12),
          if (_running) ...[
            for (final url in urls)
              Padding(
                padding: const EdgeInsets.only(bottom: 5),
                child: Row(
                  children: [
                    const Icon(Icons.link_rounded, size: 15, color: _muted),
                    const SizedBox(width: 6),
                    Expanded(
                      child: SelectableText(
                        url,
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 12.5,
                        ),
                      ),
                    ),
                    InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => _copy(url, 'Адрес'),
                      child: const Padding(
                        padding: EdgeInsets.all(5),
                        child: Icon(
                          Icons.copy_rounded,
                          size: 16,
                          color: _muted,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 6),
            const Text(
              'Пароль локального сервера (не ключ OpenCode API):',
              style: TextStyle(color: _muted, fontSize: 11, height: 1.3),
            ),
            const SizedBox(height: 4),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: Palette.field,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  const Text(
                    'opencode : ',
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                      color: _muted,
                    ),
                  ),
                  Expanded(
                    child: Text(
                      _showToken ? server.token : '•' * 18,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12.5,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: () => setState(() => _showToken = !_showToken),
                    child: Padding(
                      padding: const EdgeInsets.all(5),
                      child: Icon(
                        _showToken
                            ? Icons.visibility_off_rounded
                            : Icons.visibility_rounded,
                        size: 17,
                        color: _muted,
                      ),
                    ),
                  ),
                  InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: () => _copy(server.token, 'Пароль'),
                    child: const Padding(
                      padding: EdgeInsets.all(5),
                      child: Icon(Icons.copy_rounded, size: 17, color: _muted),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            const Text(
              'Этот логин/пароль нужны официальному клиенту для входа в ваш локальный сервер. Ключ OpenCode API вводится ниже в блоке «Модель» → поле API Key.',
              style: TextStyle(color: _muted, fontSize: 11.5, height: 1.35),
            ),
          ],
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: _running
                ? OutlinedButton.icon(
                    onPressed: _busy ? null : _toggleServer,
                    icon: const Icon(Icons.stop_circle_outlined),
                    label: const Text('Остановить сервер'),
                  )
                : FilledButton.icon(
                    onPressed: _busy ? null : _toggleServer,
                    icon: const Icon(Icons.play_arrow_rounded),
                    label: const Text('Запустить сервер'),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildPairingCard() {
    final server = _server!;
    final remaining = _secondsLeft;
    final mins = remaining ~/ 60;
    final secs = (remaining % 60).toString().padLeft(2, '0');
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sectionTitle(
            Icons.qr_code_2_rounded,
            'Подключение официального приложения',
          ),
          const SizedBox(height: 8),
          const Text(
            'Создайте одноразовый код и отсканируйте QR в приложении OpenCode (Android/iOS), либо вставьте ссылку в поле подключения. Код действует 5 минут.',
            style: TextStyle(color: _muted, fontSize: 12, height: 1.35),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              FilledButton.tonalIcon(
                onPressed: (!_running || _busy) ? null : _newPairing,
                icon: const Icon(Icons.add_link_rounded, size: 18),
                label: Text(
                  _pairing == null ? 'Создать код подключения' : 'Новый код',
                ),
              ),
              const Spacer(),
              if (_pairing != null)
                Text(
                  '$mins:$secs',
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    color: _accent,
                    fontSize: 13,
                  ),
                ),
            ],
          ),
          if (_pairing != null) ...[
            const SizedBox(height: 14),
            if (_pairLink != null) ...[
              Center(
                child: Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: QrImageView(
                    data: _pairLink!,
                    version: QrVersions.auto,
                    size: 220,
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
              const SizedBox(height: 8),
              Center(
                child: Text(
                  'Сканируйте камерой в приложении OpenCode',
                  style: TextStyle(color: _muted, fontSize: 11.5),
                ),
              ),
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Palette.field,
                  borderRadius: BorderRadius.circular(10),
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
                          height: 1.35,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => _copy(_pairLink!, 'Код'),
                      child: const Padding(
                        padding: EdgeInsets.all(4),
                        child: Icon(
                          Icons.copy_rounded,
                          size: 17,
                          color: _muted,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: _openInOfficialApp,
                  icon: const Icon(Icons.open_in_new_rounded, size: 18),
                  label: const Text('Открыть в приложении OpenCode'),
                ),
              ),
              const SizedBox(height: 6),
              const Text(
                'На том же телефоне QR сканировать нечем — нажмите «Открыть в приложении OpenCode» (телефон должен быть в Wi‑Fi) или скопируйте ссылку и вставьте её в поле адреса сервера. Если Wi‑Fi нет — ручной ввод ниже.',
                style: TextStyle(color: _muted, fontSize: 11.5, height: 1.35),
              ),
            ] else ...[
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Palette.warnBg,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: Palette.warnBorder),
                ),
                child: const Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.wifi_off_rounded,
                      size: 18,
                      color: Palette.warnInk,
                    ),
                    SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Не найден Wi‑Fi/LAN адрес телефона. Официальное приложение не принимает pairing-ссылку только с 127.0.0.1 — подключитесь вручную по адресу и паролю ниже.',
                        style: TextStyle(
                          fontSize: 12,
                          color: Palette.warnInk,
                          height: 1.35,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
          const SizedBox(height: 14),
          const Divider(color: _panelBorder, height: 1),
          const SizedBox(height: 12),
          const Text(
            'Или вручную в приложении OpenCode («Ввести сервер вручную»):',
            style: TextStyle(fontSize: 12.5),
          ),
          const SizedBox(height: 8),
          _manualRow('Адрес', 'http://127.0.0.1:$_port'),
          const SizedBox(height: 6),
          _manualRow('Логин', 'opencode'),
          const SizedBox(height: 6),
          _manualRow('Пароль', server.token, obscure: !_showToken),
        ],
      ),
    );
  }

  Widget _manualRow(String label, String value, {bool obscure = false}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: Palette.field,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 54,
            child: Text(
              label,
              style: const TextStyle(color: _muted, fontSize: 11.5),
            ),
          ),
          Expanded(
            child: Text(
              obscure ? '•' * 18 : value,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => _copy(value, label),
            child: const Padding(
              padding: EdgeInsets.all(4),
              child: Icon(Icons.copy_rounded, size: 16, color: _muted),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildModelCard() {
    final server = _server!;
    final configured = server.llm;
    final hasKey = configured.apiKey.trim().isNotEmpty;
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sectionTitle(Icons.vpn_key_outlined, 'OpenCode API'),
          const SizedBox(height: 6),
          const Text(
            'Вставьте ключ OpenCode (oc_sk_…). Всё остальное настроится само: OpenCode Go, модель DeepSeek V4.1 Flash 1214 (deepseek-v4.1-flash), режим по умолчанию.',
            style: TextStyle(color: _muted, fontSize: 11.5, height: 1.35),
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
                  color: _muted,
                ),
                onPressed: () => setState(() => _showApiKey = !_showApiKey),
              ),
            ),
            autocorrect: false,
            enableSuggestions: false,
          ),
          if (hasKey) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: Palette.field,
                borderRadius: BorderRadius.circular(9),
                border: Border.all(color: Palette.border),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.check_circle_outline_rounded,
                    size: 17,
                    color: Palette.pine,
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      '${configured.providerName} · ${configured.model}',
                      style: const TextStyle(fontSize: 12),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _saveOpenCodeKey,
              icon: const Icon(Icons.key_rounded, size: 18),
              label: const Text('Сохранить ключ OpenCode'),
            ),
          ),
          const SizedBox(height: 6),
          Theme(
            data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
            child: ExpansionTile(
              tilePadding: EdgeInsets.zero,
              childrenPadding: const EdgeInsets.only(top: 8, bottom: 4),
              iconColor: _muted,
              collapsedIconColor: _muted,
              title: const Text(
                'Дополнительно: другая модель или Base URL',
                style: TextStyle(color: _muted, fontSize: 12),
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
                        decoration: const InputDecoration(
                          labelText: 'Модель',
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
                const SizedBox(height: 6),
                Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'Модель понимает картинки (vision)',
                        style: TextStyle(fontSize: 12),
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
                    label: const Text('Сохранить вручную'),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildWorkspaceCard() {
    final server = _server!;
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sectionTitle(Icons.folder_outlined, 'Рабочая папка'),
          const SizedBox(height: 6),
          const Text(
            'Необязательное файловое пространство: заметки, документы, код — всё, что попросите сохранить. Обычный чат работает и без файлов; агент читает и пишет только внутри этой папки.',
            style: TextStyle(color: _muted, fontSize: 11.5, height: 1.35),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: Text(
                  '${_topics.length} папок · ${_files.length} файлов',
                  style: const TextStyle(color: _muted, fontSize: 11.5),
                ),
              ),
              IconButton(
                tooltip: 'Обновить',
                onPressed: _refreshFiles,
                icon: const Icon(
                  Icons.refresh_rounded,
                  size: 20,
                  color: _muted,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: () async {
                await Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => NotesScreen(server: server),
                  ),
                );
                await _refreshFiles();
              },
              icon: const Icon(Icons.account_tree_outlined, size: 18),
              label: const Text('Открыть файлы'),
            ),
          ),
          const SizedBox(height: 10),
          SelectableText(
            server.workspaceDir,
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 9.5,
              color: _muted,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLogsCard() {
    return _card(
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          tilePadding: EdgeInsets.zero,
          childrenPadding: const EdgeInsets.only(top: 6),
          iconColor: _muted,
          collapsedIconColor: _muted,
          title: Row(
            children: [
              const Icon(Icons.article_outlined, color: _accent, size: 19),
              const SizedBox(width: 8),
              const Text(
                'Журнал сервера',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
              ),
              const Spacer(),
              Text(
                '${_logs.length}',
                style: const TextStyle(color: _muted, fontSize: 12),
              ),
            ],
          ),
          children: [
            Container(
              width: double.infinity,
              constraints: const BoxConstraints(maxHeight: 220),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Palette.field,
                borderRadius: BorderRadius.circular(10),
              ),
              child: _logs.isEmpty
                  ? const Text(
                      'Пусто',
                      style: TextStyle(
                        color: _muted,
                        fontFamily: 'monospace',
                        fontSize: 11,
                      ),
                    )
                  : SingleChildScrollView(
                      child: SelectableText(
                        _logs.reversed.take(40).toList().reversed.join('\n'),
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 10.5,
                          height: 1.35,
                          color: Palette.ink,
                        ),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
