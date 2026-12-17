import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;

import 'agents.dart';
import 'events.dart';
import 'file_store.dart';
import 'llm.dart';
import 'notebook_kernel.dart';
import 'notebooks.dart';
import 'settings.dart';
import 'store.dart';
import 'tools.dart';
import 'tools/notebook_tools.dart';
import 'util.dart';

class PairingCode {
  PairingCode(this.code, this.expiresAt);
  final String code;
  final int expiresAt;
  int get expiresIn => ((expiresAt - nowMs()) / 1000).ceil().clamp(0, 300);
}

class _RunControl {
  bool cancelled = false;
  http.Client? client;

  void cancel() {
    cancelled = true;
    try {
      client?.close();
    } catch (_) {}
    client = null;
  }
}

class _RunInterrupted implements Exception {}

class _StepFailed implements Exception {
  _StepFailed(this.message);
  final String message;
}

/// Extracts OpenAI Chat Completions models from an OpenCode inference model list.
/// Claude (Anthropic Messages), GPT/Grok (Responses), Gemini (generate-content), embeddings,
/// decisions, etc. are filtered out because this client only speaks Chat Completions.
List<Map<String, dynamic>> parseOpenCodeCatalogModels(
  Map<String, dynamic> json, {
  required String providerId,
  required bool vision,
}) {
  final data = json['data'];
  if (data is! List) return [];
  final result = <Map<String, dynamic>>[];
  for (final raw in data) {
    final m = asMap(raw);
    final api = asMap(m['api']);
    if (!api.containsKey('chat-completions')) continue;
    final id = asString(m['id']);
    if (id == null || id.isEmpty) continue;
    final inputs = <String>['text'];
    final modalities = asMap(m['modalities']);
    final rawInputs = modalities['input'];
    if (vision && rawInputs is List) {
      for (final value in rawInputs) {
        if (value is String && value.toLowerCase().startsWith('image')) {
          inputs.add('image');
          break;
        }
      }
    }
    final variants = <Map<String, dynamic>>[];
    final capabilities = asMap(m['capabilities']);
    final reasoning = asMap(capabilities['reasoning']);
    final efforts = reasoning['effort'];
    if (efforts is List) {
      for (final value in efforts) {
        if (value is String && value.isNotEmpty && value != 'default') {
          variants.add({'id': value});
        }
      }
    }
    final limit = asMap(m['limit']);
    final context = (limit['context'] as num?)?.toInt();
    final output = (limit['output'] as num?)?.toInt();
    var released = 1735689600;
    final date = asString(m['release_date']);
    if (date != null) {
      final parsed = DateTime.tryParse(
        date.contains('T') ? date : '${date}T00:00:00Z',
      );
      if (parsed != null) {
        released = parsed.toUtc().millisecondsSinceEpoch ~/ 1000;
      }
    }
    result.add({
      'id': id,
      'modelID': id,
      'providerID': providerId,
      'canonical': providerId,
      'name': asString(m['name']) ?? id,
      'type': 'chat',
      'family': asString(m['family']) ?? id,
      'capabilities': {
        'input': inputs,
        'output': ['text'],
      },
      'variants': variants,
      'time': {'released': released},
      'cost': [],
      'status': 'active',
      'enabled': true,
      'limit': {
        'context': context != null && context > 0 ? context : 128000,
        'output': output != null && output > 0 ? output : 8192,
      },
    });
  }
  return result;
}

/// A compact OpenCode V2-compatible HTTP server for Android.
///
/// The official OpenCode mobile app pairs through /auth/connect/{code}, uses Basic auth
/// (opencode:token), reads REST snapshots and streams /api/event (SSE). This class implements
/// the subset those flows need, backed by an OpenAI-compatible chat completions provider.
class OpenCodeServer {
  OpenCodeServer({
    required this.dataDir,
    String? workspaceDir,
    String? tmpDir,
    LlmConfig? llm,
    this.onLog,
    this._httpClient,
    this.kernelFactory,
  }) : workspaceDir = workspaceDir ?? '$dataDir/workspace',
       tmpDir = tmpDir ?? '$dataDir/tmp' {
    settings = ServerSettings(dataDir, llm: llm);
    store = SessionStore(dataDir);
    bus = EventBus();
    llmClient = OpenAiCompatibleClient();
  }

  final String dataDir;
  final String workspaceDir;
  final String tmpDir;
  final void Function(String line)? onLog;
  final http.Client? _httpClient;
  final NotebookKernelFactory? kernelFactory;

  late final ServerSettings settings;
  late final SessionStore store;
  late final EventBus bus;
  late final OpenAiCompatibleClient llmClient;
  late WorkspaceTools tools;
  late NotebookManager notebooks;

  HttpServer? _http;
  int port = 0;
  bool _started = false;

  final Map<String, PairingCode> _pairingCodes = {};
  List<Map<String, dynamic>>? _catalogCache;
  DateTime? _catalogFetchedAt;
  String? _catalogKey;
  Future<List<Map<String, dynamic>>>? _catalogFetch;
  static const Duration _catalogTtl = Duration(minutes: 10);
  final Set<String> _activeSessions = {};
  final Map<String, _RunControl> _controls = {};

  static const int pairingTtlSeconds = 300;
  static const String projectId = 'prj_mobile';

  bool get isRunning => _started;
  String get token => settings.token;
  LlmConfig get llm => settings.llm;
  List<SessionRecord> get sessions => store.sessions.values.toList();

  Future<void> init() async {
    await Directory(workspaceDir).create(recursive: true);
    await Directory(tmpDir).create(recursive: true);
    await settings.loadOrCreate();
    await store.load();
    tools = WorkspaceTools(
      workspaceDir: workspaceDir,
      tmpDir: tmpDir,
      httpClient: _httpClient,
    );
    notebooks = NotebookManager(
      tools: tools,
      bus: bus,
      dataDir: dataDir,
      kernelFactory: kernelFactory,
      onLog: _log,
    );
    tools.registerTools(notebookTools(notebooks));
    await tools.cleanupDocumentCache();
    await _cleanupStaleStagingUploads();
    await _cleanupOrphanSessionUploads();
  }

  Future<int> start({
    int preferredPort = 4096,
    InternetAddress? address,
  }) async {
    if (_started) return port;
    final bindAddress = address ?? InternetAddress.anyIPv4;
    Object? lastError;
    final candidates = preferredPort == 0
        ? [0]
        : List<int>.generate(12, (i) => preferredPort + i);
    for (final candidate in candidates) {
      try {
        final server = await shelf_io.serve(_handle, bindAddress, candidate);
        _http = server;
        port = server.port;
        _started = true;
        _log('listening on http://${bindAddress.address}:$port');
        return port;
      } catch (error) {
        lastError = error;
        if (preferredPort == 0) break;
      }
    }
    throw StateError('Не удалось запустить сервер: $lastError');
  }

  Future<void> stop() async {
    if (!_started) return;
    _started = false;
    for (final control in _controls.values.toList()) {
      control.cancel();
    }
    _controls.clear();
    try {
      await _http?.close(force: true);
    } catch (_) {}
    _http = null;
  }

  Future<void> dispose() async {
    await stop();
    await notebooks.dispose();
    await bus.dispose();
  }

  Future<void> updateLlm(LlmConfig config) async {
    await settings.updateLlm(config);
    _invalidateCatalog();
    bus.emit('provider.updated', {});
    bus.emit('model.updated', {});
    _log(
      'LLM config updated: provider=${config.providerId} model=${config.model}',
    );
  }

  void _invalidateCatalog() {
    _catalogCache = null;
    _catalogFetchedAt = null;
    _catalogKey = null;
    _catalogFetch = null;
  }

  void _log(String line) {
    final entry =
        '[${DateTime.now().toIso8601String().substring(11, 19)}] $line';
    onLog?.call(entry);
  }

  // ---------------------------------------------------------------------------
  // Networking helpers

  List<String> _networkUrls() {
    final urls = <String>[];
    try {
      for (final iface in _cachedInterfaces) {
        for (final addr in iface.addresses) {
          if (addr.type == InternetAddressType.IPv4 && !addr.isLoopback) {
            urls.add('http://${addr.address}:$port');
          }
        }
      }
    } catch (_) {}
    urls.add('http://127.0.0.1:$port');
    return urls.toSet().toList();
  }

  List<NetworkInterface> _cachedInterfaces = const [];

  Future<void> refreshNetworkInterfaces() async {
    try {
      _cachedInterfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
    } catch (_) {
      _cachedInterfaces = const [];
    }
  }

  /// Non-loopback addresses suitable for pairing links / QR codes on this network.
  List<String> get lanOrigins {
    final result = <String>[];
    for (final iface in _cachedInterfaces) {
      for (final addr in iface.addresses) {
        if (addr.type != InternetAddressType.IPv4) continue;
        final ip = addr.address;
        if (ip.startsWith('169.254.') || ip == '0.0.0.0') continue;
        result.add('http://$ip:$port');
      }
    }
    result.sort((a, b) {
      int rank(String url) {
        final host = Uri.parse(url).host;
        if (host.startsWith('192.168.')) return 0;
        if (host.startsWith('10.')) return 1;
        if (host.startsWith('172.')) return 2;
        return 3;
      }

      return rank(a).compareTo(rank(b));
    });
    return result.toSet().toList();
  }

  String get loopbackUrl => 'http://127.0.0.1:$port';

  PairingCode createPairingCode() {
    final now = nowMs();
    _pairingCodes.removeWhere((_, value) => value.expiresAt <= now);
    final code = newPairingCode();
    final info = PairingCode(code, now + pairingTtlSeconds * 1000);
    _pairingCodes[code] = info;
    return info;
  }

  String pairingDeepLink(PairingCode pairing, {List<String>? origins}) {
    final urls = origins ?? lanOrigins;
    final buf = StringBuffer(
      'opencode://pair?code=${Uri.encodeComponent(pairing.code)}',
    );
    for (final url in urls) {
      buf.write('&url=${Uri.encodeComponent(url)}');
    }
    buf.write('&name=${Uri.encodeComponent(settings.serverName)}');
    return buf.toString();
  }

  FileStore get workspaceStore => tools.workspaceStore;

  Future<List<String>> workspaceFiles() => tools.workspaceFiles();

  Future<List<String>> workspaceTopics() => tools.workspaceTopics();

  Future<List<Map<String, dynamic>>> workspaceTree() => tools.workspaceTree();

  Future<void> createWorkspaceNote(String relativePath, String content) =>
      tools.createWorkspaceNote(relativePath, content);

  Future<void> createWorkspaceFolder(String relativePath) async {
    final result = await tools.execute('mkdir', {'path': relativePath});
    if (result.isError) throw StateError(result.output);
  }

  Future<void> moveWorkspacePath(String from, String to) =>
      tools.moveWorkspacePath(from, to);

  Future<String> readWorkspaceText(String relativePath) =>
      tools.readWorkspaceText(relativePath);

  Future<void> writeWorkspaceText(String relativePath, String content) =>
      tools.writeWorkspaceText(relativePath, content);

  Future<void> writeWorkspaceBytes(String relativePath, List<int> bytes) async {
    await tools.writeWorkspaceBytes(relativePath, bytes);
    bus.emit('workspace.updated', {'path': relativePath});
  }

  Future<void> createWorkspaceTopic(String name) =>
      tools.createWorkspaceTopic(name);

  Future<ToolResult> softDeleteWorkspacePath(String relativePath) =>
      tools.softDelete(relativePath);

  // Notebook UI/runtime bridge (same methods the model tools use).
  Future<Map<String, dynamic>> notebookSnapshot(String relativePath) =>
      notebooks.snapshot(relativePath);

  Future<Map<String, dynamic>> notebookCreate(
    String relativePath, {
    List<Map<String, dynamic>>? cells,
  }) => notebooks.create(relativePath, cells: cells);

  Future<Map<String, dynamic>> notebookMutate(
    String relativePath,
    List<Map<String, dynamic>> operations, {
    int? expectedRevision,
  }) => notebooks.mutate(
    relativePath,
    operations,
    expectedRevision: expectedRevision,
  );

  Future<Map<String, dynamic>> notebookRun(
    String relativePath, {
    String? cellId,
    String? mode,
    Duration? timeout,
  }) => notebooks.run(
    relativePath,
    cellId: cellId,
    mode: mode,
    timeout: timeout,
  );

  Future<Map<String, dynamic>> notebookInstall(
    String relativePath,
    List<String> packages, {
    Duration timeout = const Duration(seconds: 120),
  }) => notebooks.install(relativePath, packages, timeout: timeout);

  Future<void> notebookInterrupt(String relativePath) =>
      notebooks.interrupt(relativePath);

  Future<void> notebookRestart(String relativePath) =>
      notebooks.restart(relativePath);

  // ---------------------------------------------------------------------------
  // HTTP entry

  static const _corsHeaders = {
    'access-control-allow-origin': '*',
    'access-control-allow-methods': 'GET, POST, PUT, PATCH, DELETE, OPTIONS',
    'access-control-allow-headers': 'authorization, content-type, accept, x-opencode-op, x-opencode-req, x-opencode-attempt, x-opencode-capabilities',
  };

  Map<String, String> _headers([Map<String, String>? extra]) => {
    ..._corsHeaders,
    ...?extra,
  };

  Response _json(Object? body, {int status = 200}) => Response(
    status,
    body: jsonEncode(withoutNulls(body)),
    headers: _headers({'content-type': 'application/json; charset=utf-8'}),
  );

  Response _noContent() => Response(204, headers: _headers());

  Response _error(int status, String tag, String message) =>
      _json({'_tag': tag, 'message': message}, status: status);

  bool _authorized(Request request) {
    final header = request.headers['authorization'];
    if (header == null || header.isEmpty) return false;
    try {
      if (header.toLowerCase().startsWith('basic ')) {
        final decoded = utf8.decode(
          base64.decode(header.substring(6).trim()),
          allowMalformed: true,
        );
        final idx = decoded.indexOf(':');
        if (idx < 0) return false;
        final password = decoded.substring(idx + 1);
        return password == settings.token;
      }
      if (header.toLowerCase().startsWith('bearer ')) {
        return header.substring(7).trim() == settings.token;
      }
    } catch (_) {
      return false;
    }
    return false;
  }

  Future<Map<String, dynamic>> _jsonBody(Request request) async {
    final text = await request.readAsString();
    if (text.trim().isEmpty) return <String, dynamic>{};
    try {
      return asMap(jsonDecode(text));
    } catch (_) {
      throw HttpError(400, 'BadRequestError', 'Invalid JSON body');
    }
  }

  Future<Response> _handle(Request request) async {
    if (request.method == 'OPTIONS') {
      return Response(204, headers: _headers());
    }
    final rawPath = request.url.path;
    final path = rawPath.startsWith('/') ? rawPath : '/$rawPath';
    final method = request.method;
    try {
      if (path.startsWith('/auth/connect/')) {
        return await _handleConnect(
          request,
          path.substring('/auth/connect/'.length),
        );
      }
      if (!_authorized(request)) {
        return _error(401, 'UnauthorizedError', 'Unauthorized');
      }
      if (path == '/api/event' && method == 'GET') {
        return _handleEvents(request);
      }
      final response = await _route(request, method, path);
      if (response.statusCode >= 400) {
        _log('$method $path -> ${response.statusCode}');
      }
      return response;
    } on HttpError catch (error) {
      return _error(error.status, error.tag, error.message);
    } catch (error, stack) {
      _log(
        'ERROR $method $path: $error\n${stack.toString().split('\n').take(4).join('\n')}',
      );
      return _error(500, 'UnknownError', error.toString());
    }
  }

  Future<Response> _route(Request request, String method, String path) async {
    // Server
    if (path == '/api/info' && method == 'GET') return _handleInfo();
    if (path == '/api/pair' && method == 'POST') {
      final pairing = createPairingCode();
      return _json({'code': pairing.code, 'expires_in': pairingTtlSeconds});
    }

    // Static catalogs and location
    if (path == '/api/project' && method == 'GET') {
      return _json([
        {
          'id': projectId,
          'canonical': workspaceDir,
          'directory': workspaceDir,
          'name': 'Mobile Workspace',
        },
      ]);
    }
    if (path == '/api/location' && method == 'GET') {
      return _json({
        'directory': workspaceDir,
        'project': {
          'id': projectId,
          'directory': workspaceDir,
          'canonical': workspaceDir,
        },
      });
    }
    if (path == '/api/agent' && method == 'GET') {
      return _json({
        'location': {'directory': workspaceDir},
        'data': [for (final agent in defaultAgents) agent.infoJson()],
      });
    }
    if (path == '/api/model' && method == 'GET') {
      final models = await _catalogModels(settings.llm);
      return _json({
        'location': {'directory': workspaceDir},
        'data': models,
      });
    }
    if (path == '/api/model/default' && method == 'GET') {
      final config = settings.llm;
      final models = await _catalogModels(config);
      final modelId = _modelId(config);
      Map<String, dynamic> def = _modelInfoFor(config);
      for (final m in models) {
        if (m['id'] == modelId) {
          def = m;
          break;
        }
      }
      return _json({'data': def});
    }
    if (path == '/api/provider' && method == 'GET') {
      final config = settings.llm;
      return _json({
        'location': {'directory': workspaceDir},
        'data': [
          {
            'id': _providerId(config),
            'canonical': _providerId(config),
            'name': config.providerName.isEmpty
                ? 'OpenAI compatible'
                : config.providerName,
            'activation': 'enabled',
            'package': 'openai-compatible',
          },
        ],
      });
    }
    if (path == '/api/command' && method == 'GET') {
      return _json({
        'location': {'directory': workspaceDir},
        'data': [],
      });
    }
    if (path == '/api/skill' && method == 'GET') {
      return _json({
        'location': {'directory': workspaceDir},
        'data': [],
      });
    }
    if (path == '/api/mcp' && method == 'GET') {
      return _json({
        'location': {'directory': workspaceDir},
        'data': [],
      });
    }
    if (path == '/api/integration' && method == 'GET') {
      return _json({
        'location': {'directory': workspaceDir},
        'data': [],
      });
    }
    if (path == '/api/config' && method == 'GET') {
      return _json([]);
    }
    if (path == '/api/permission/request' && method == 'GET') {
      return _json({'data': []});
    }
    if (path == '/api/form' && method == 'GET') {
      return _json({'data': []});
    }
    if (path == '/api/experimental/job' && method == 'GET') {
      return _json({'data': []});
    }
    if (path == '/api/rpc/opencode.goal/get' && method == 'POST') {
      return _json({'output': null});
    }

    // Filesystem
    if (path == '/api/fs/list' && method == 'GET') {
      return _handleFsList(request);
    }
    if (path == '/api/fs/find' && method == 'GET') {
      return _handleFsFind(request);
    }
    if (path.startsWith('/api/fs/read/') && method == 'GET') {
      return _handleFsRead(path.substring('/api/fs/read/'.length));
    }
    if (path == '/api/experimental/fs/write' && method == 'POST') {
      return _handleFsWrite(request);
    }
    if (path.startsWith('/api/experimental/media/') && method == 'GET') {
      return _error(404, 'NotFoundError', 'Media blob not found');
    }
    if (path == '/api/experimental/push' && method == 'GET') {
      return _error(
        404,
        'NotFoundError',
        'Push notifications are not supported',
      );
    }

    // Sessions collection
    if (path == '/api/session/active' && method == 'GET') {
      return _json({
        'data': {
          for (final id in _activeSessions) id: {'type': 'running'},
        },
      });
    }
    if (path == '/api/session' && method == 'GET') {
      return _handleSessionList(request);
    }
    if (path == '/api/session' && method == 'POST') {
      return _handleSessionCreate(request);
    }

    // Experimental session routes
    final expMatch = RegExp(
      r'^/api/experimental/session/([^/]+)/(wait|export)$',
    ).firstMatch(path);
    if (expMatch != null) {
      final sid = expMatch.group(1)!;
      final action = expMatch.group(2)!;
      if (action == 'wait' && method == 'POST') return _handleWait(sid);
      if (action == 'export' && method == 'GET') return _handleExport(sid);
    }

    // Session item and sub-routes
    if (path.startsWith('/api/session/')) {
      final rest = path.substring('/api/session/'.length);
      final slash = rest.indexOf('/');
      final sessionID = slash < 0 ? rest : rest.substring(0, slash);
      final tail = slash < 0 ? '' : rest.substring(slash + 1);
      if (sessionID.isNotEmpty) {
        return _routeSession(request, method, sessionID, tail);
      }
    }

    return _error(404, 'NotFoundError', 'Not found: $method $path');
  }

  // ---------------------------------------------------------------------------
  // Info & auth

  Response _handleInfo() {
    return _json({
      'version': '2.1.0-mobile',
      'pid': pid,
      'urls': _networkUrls(),
      'paths': {'tmp': tmpDir},
      'capabilities': {'persistentPty': false},
    });
  }

  Future<Response> _handleConnect(Request request, String rawCode) async {
    if (request.method != 'GET') {
      return _error(404, 'NotFoundError', 'Not found');
    }
    final code = Uri.decodeComponent(rawCode);
    final pairing = _pairingCodes.remove(code);
    if (pairing == null || pairing.expiresAt <= nowMs()) {
      return _error(
        401,
        'UnauthorizedError',
        'Pairing code is invalid or expired',
      );
    }
    _log('pairing code redeemed');
    return _json({
      'token': settings.token,
      'device': {'name': settings.serverName},
    });
  }

  String _providerId(LlmConfig config) {
    final id = config.providerId.trim();
    return id.isEmpty ? 'openai' : id;
  }

  String _modelId(LlmConfig config) {
    final id = config.model.trim();
    return id.isEmpty ? 'mobile-model' : id;
  }

  Map<String, dynamic> _modelRef([LlmConfig? config]) {
    final c = config ?? settings.llm;
    return {'id': _modelId(c), 'providerID': _providerId(c)};
  }

  Map<String, dynamic> _modelInfoFor(LlmConfig config) {
    final modelId = _modelId(config);
    final providerId = _providerId(config);
    return {
      'id': modelId,
      'modelID': modelId,
      'providerID': providerId,
      'canonical': providerId,
      'name': modelId,
      'type': 'chat',
      'family': modelId,
      'capabilities': {
        'input': ['text', if (config.vision) 'image'],
        'output': ['text'],
      },
      'variants': [],
      'time': {'released': 1735689600},
      'cost': [],
      'status': 'active',
      'enabled': true,
      'limit': {
        'context': config.contextLimit > 0 ? config.contextLimit : 128000,
        'output': config.maxOutput > 0 ? config.maxOutput : 8192,
      },
    };
  }

  Uri? _openCodeCatalogUri(LlmConfig config) {
    final uri = Uri.tryParse(config.baseUrl.trim());
    if (uri == null || !uri.host.toLowerCase().endsWith('opencode.ai')) {
      return null;
    }
    final prefix = uri.path.replaceFirst(RegExp(r'/openai/v1/?$'), '');
    return uri.replace(path: '$prefix/v1/models', query: null, fragment: null);
  }

  /// Cached provider catalog. Calls the public models endpoint at most once per 10 minutes
  /// (including failed attempts, so a broken network does not cause request storms).
  Future<List<Map<String, dynamic>>> _catalogModels(LlmConfig config) async {
    final uri = _openCodeCatalogUri(config);
    if (uri == null) return [_modelInfoFor(config)];
    final providerId = _providerId(config);
    final key = '${config.baseUrl}|$providerId|${config.vision}';
    final now = DateTime.now();
    if (_catalogKey == key &&
        _catalogCache != null &&
        _catalogFetchedAt != null &&
        now.difference(_catalogFetchedAt!) < _catalogTtl) {
      return _catalogCache!;
    }
    final inFlight = _catalogFetch;
    if (inFlight != null && _catalogKey == key) return inFlight;
    final future = _fetchCatalog(uri, config, providerId, key);
    _catalogKey = key;
    _catalogFetch = future;
    try {
      return await future;
    } finally {
      if (identical(_catalogFetch, future)) _catalogFetch = null;
    }
  }

  Future<List<Map<String, dynamic>>> _fetchCatalog(
    Uri uri,
    LlmConfig config,
    String providerId,
    String key,
  ) async {
    List<Map<String, dynamic>> models;
    try {
      final response = await http
          .get(
            uri,
            headers: {
              'accept': 'application/json',
              'user-agent': 'opencode-mobile-server/1.0',
            },
          )
          .timeout(const Duration(seconds: 8));
      if (response.statusCode == 200) {
        final decoded = jsonDecode(response.body);
        final parsed = parseOpenCodeCatalogModels(
          asMap(decoded),
          providerId: providerId,
          vision: config.vision,
        );
        if (parsed.isEmpty) {
          models = [_modelInfoFor(config)];
        } else {
          models = parsed;
          final modelId = _modelId(config);
          if (!models.any((m) => m['id'] == modelId)) {
            models.insert(0, _modelInfoFor(config));
          }
        }
      } else {
        models = [_modelInfoFor(config)];
      }
    } catch (_) {
      models = [_modelInfoFor(config)];
    }
    if (_catalogKey == key) {
      _catalogCache = models;
      _catalogFetchedAt = DateTime.now();
    }
    _log(
      'model catalog: ${models.length} chat model(s) from ${uri.host}${uri.path}',
    );
    return models;
  }

  // ---------------------------------------------------------------------------
  // Filesystem

  String? _allowedDirectory(String? raw, {String? fallback}) {
    if (raw == null || raw.trim().isEmpty) return fallback ?? workspaceDir;
    final candidate = raw.trim().startsWith('/')
        ? normalizeFsPath(raw.trim())
        : normalizeFsPath('${fallback ?? workspaceDir}/$raw');
    if (!isInsideRoot(candidate, [workspaceDir, tmpDir])) return null;
    return candidate;
  }

  Future<Response> _handleFsList(Request request) async {
    final query = request.url.queryParameters;
    final requested = query['path'];
    String? location;
    String? directory;
    if (requested != null && requested.trim().isNotEmpty) {
      final resolved = _allowedDirectory(
        requested,
        fallback: query['location[directory]'] ?? workspaceDir,
      );
      if (resolved == null) {
        return _error(
          403,
          'ForbiddenError',
          'Path is outside the allowed workspace',
        );
      }
      directory = resolved;
      location = resolved;
    } else {
      directory =
          _allowedDirectory(query['location[directory]']) ?? workspaceDir;
      location = workspaceDir;
    }
    final dir = Directory(directory);
    if (!await dir.exists()) {
      return _error(
        500,
        'FileNotFoundError',
        'Directory not found: $directory',
      );
    }
    final entries = await dir.list(followLinks: false).toList();
    entries.sort(
      (a, b) => a.path.toLowerCase().compareTo(b.path.toLowerCase()),
    );
    final data = <Map<String, dynamic>>[];
    for (final entity in entries.take(1000)) {
      final name = entity.path.substring(entity.path.lastIndexOf('/') + 1);
      data.add({
        'path': name,
        'type': entity is Directory ? 'directory' : 'file',
      });
    }
    return _json({
      'location': {'directory': location},
      'data': data,
    });
  }

  Future<Response> _handleFsFind(Request request) async {
    final query = request.url.queryParameters;
    final baseDir =
        _allowedDirectory(query['location[directory]']) ?? workspaceDir;
    var search = (query['query'] ?? '').toLowerCase();
    if (search.startsWith('file://')) search = search.substring(7);
    final limit = int.tryParse(query['limit'] ?? '') ?? 50;
    final type = query['type'];
    final results = <Map<String, dynamic>>[];
    final base = Directory(baseDir);
    if (await base.exists()) {
      await for (final entity in base.list(
        recursive: true,
        followLinks: false,
      )) {
        if (type == 'file' && entity is! File) continue;
        if (type == 'directory' && entity is! Directory) continue;
        final rel = normalizeFsPath(entity.path)
            .substring(normalizeFsPath(baseDir).length)
            .replaceFirst(RegExp(r'^/'), '');
        if (search.isEmpty || rel.toLowerCase().contains(search)) {
          results.add({
            'path': rel,
            'type': entity is Directory ? 'directory' : 'file',
          });
          if (results.length >= limit.clamp(1, 500)) break;
        }
      }
    }
    return _json({
      'location': {'directory': baseDir},
      'data': results,
    });
  }

  Future<Response> _handleFsRead(String rawPath) async {
    String decoded;
    try {
      decoded = Uri.decodeComponent(rawPath);
    } catch (_) {
      decoded = rawPath;
    }
    final candidate = decoded.startsWith('/')
        ? normalizeFsPath(decoded)
        : normalizeFsPath('$workspaceDir/$decoded');
    if (!isInsideRoot(candidate, [workspaceDir, tmpDir])) {
      return _error(
        403,
        'ForbiddenError',
        'Path is outside the allowed workspace',
      );
    }
    final file = File(candidate);
    if (!await file.exists()) {
      return _error(404, 'FileNotFoundError', 'File not found');
    }
    final bytes = await file.readAsBytes();
    return Response.ok(
      bytes,
      headers: _headers({'content-type': 'application/octet-stream'}),
    );
  }

  Future<Response> _handleFsWrite(Request request) async {
    final query = request.url.queryParameters;
    final rawPath = query['path'];
    if (rawPath == null || rawPath.trim().isEmpty) {
      return _error(400, 'BadRequestError', 'path query parameter is required');
    }
    final candidate = rawPath.trim().startsWith('/')
        ? normalizeFsPath(rawPath.trim())
        : normalizeFsPath('$workspaceDir/$rawPath');
    if (!isInsideRoot(candidate, [workspaceDir, tmpDir])) {
      return _error(
        403,
        'ForbiddenError',
        'Path is outside the allowed workspace',
      );
    }
    final file = File(candidate);
    await file.parent.create(recursive: true);
    final sink = file.openWrite();
    await sink.addStream(request.read());
    await sink.close();
    return _json({
      'data': {'path': candidate},
    });
  }

  // ---------------------------------------------------------------------------
  // Sessions

  Future<Response> _handleSessionCreate(Request request) async {
    final body = await _jsonBody(request);
    final requestedId = asString(body['id']);
    if (requestedId != null && requestedId.isNotEmpty) {
      final existing = store.sessions[requestedId];
      if (existing != null) return _json({'data': existing.infoJson()});
    }
    final location = asMap(body['location']);
    var directory = workspaceDir;
    final requestedDir = asString(location['directory']);
    if (requestedDir != null && requestedDir.isNotEmpty) {
      final resolved = _allowedDirectory(requestedDir);
      if (resolved != null) directory = resolved;
    }
    final now = nowMs();
    final id = (requestedId != null && requestedId.isNotEmpty)
        ? requestedId
        : newSessionId();
    final record = SessionRecord(
      id: id,
      parentID: asString(body['parentID']),
      projectID: projectId,
      directory: directory,
      created: now,
      updated: now,
      agent: asString(body['agent']) ?? 'build',
      model: body['model'] is Map
          ? Map<String, dynamic>.from(asMap(body['model']))
          : _modelRef(),
    );
    store.sessions[id] = record;
    await store.save();
    bus.emit('session.created', {
      'sessionID': id,
      'projectID': projectId,
      'location': {'directory': directory},
      'parentID': record.parentID,
      'slug': 'mobile',
      'version': '2',
    });
    _log('session created ${id.substring(0, id.length.clamp(0, 8))}…');
    return _json({'data': record.infoJson()});
  }

  Response _handleSessionList(Request request) {
    final query = request.url.queryParameters;
    final parentParam = query['parentID'];
    final archivedParam = query['archived'];
    final search = (query['search'] ?? '').trim().toLowerCase();
    final order = query['order'] ?? 'desc';
    final limit = (int.tryParse(query['limit'] ?? '') ?? 50).clamp(1, 200);
    final cursor = int.tryParse(query['cursor'] ?? '') ?? 0;

    Iterable<SessionRecord> items = store.sessions.values;
    if (parentParam != null) {
      if (parentParam == 'null' || parentParam.isEmpty) {
        items = items.where((s) => s.parentID == null);
      } else {
        items = items.where((s) => s.parentID == parentParam);
      }
    }
    if (archivedParam == 'false') {
      items = items.where((s) => s.archivedMs == null);
    } else if (archivedParam == 'true') {
      items = items.where((s) => s.archivedMs != null);
    }
    if (search.isNotEmpty) {
      items = items.where(
        (s) => (s.title ?? '').toLowerCase().contains(search),
      );
    }
    final list = items.toList();
    list.sort(
      (a, b) => order == 'asc'
          ? a.updated.compareTo(b.updated)
          : b.updated.compareTo(a.updated),
    );
    final safeCursor = cursor.clamp(0, list.length);
    final page = list.skip(safeCursor).take(limit).toList();
    final next = safeCursor + page.length < list.length
        ? '${safeCursor + page.length}'
        : null;
    return _json({
      'data': page.map((s) => s.infoJson()).toList(),
      'cursor': {'next': next},
    });
  }

  Future<Response> _routeSession(
    Request request,
    String method,
    String sessionID,
    String tail,
  ) async {
    final session = store.sessions[sessionID];
    if (tail.isEmpty) {
      if (session == null) {
        return _error(404, 'SessionNotFoundError', 'Session not found');
      }
      if (method == 'GET') return _json({'data': session.infoJson()});
      if (method == 'PATCH') return _handleSessionPatch(session, request);
      if (method == 'DELETE') return _handleSessionDelete(session);
      return _error(405, 'MethodNotAllowedError', 'Method not allowed');
    }
    if (session == null) {
      return _error(404, 'SessionNotFoundError', 'Session not found');
    }
    final parts = tail.split('/');
    final head = parts.first;

    if (head == 'message' && method == 'GET') {
      if (parts.length == 1) return _handleMessageList(session, request);
      if (parts.length == 2) return _handleMessageGet(session, parts[1]);
    }
    if (head == 'inbox') {
      if (parts.length == 1 && method == 'GET') {
        return _handleInboxList(session);
      }
      if (parts.length == 2 && method == 'PATCH') {
        return _handleInboxPatch(session, parts[1], request);
      }
      if (parts.length == 2 && method == 'DELETE') {
        return _handleInboxDelete(session, parts[1]);
      }
    }
    if (head == 'prompt' && parts.length == 1 && method == 'POST') {
      return _handlePrompt(session, request);
    }
    if (head == 'command' && parts.length == 1 && method == 'POST') {
      return _handleCommand(session, request);
    }
    if (head == 'interrupt' && parts.length == 1 && method == 'POST') {
      return _handleInterrupt(session);
    }
    if (head == 'view' && parts.length == 1 && method == 'POST') {
      final body = await _jsonBody(request);
      final idle = (body['idle'] as num?)?.toInt() ?? nowMs();
      session.viewedMs = session.viewedMs == null
          ? idle
          : (idle > session.viewedMs! ? idle : session.viewedMs);
      await store.save();
      bus.emit('session.viewed', {'sessionID': session.id, 'idle': idle});
      return _noContent();
    }
    if (head == 'agent' && parts.length == 1 && method == 'POST') {
      final body = await _jsonBody(request);
      final agent = asString(body['agent']) ?? 'build';
      session.agent = agent;
      session.updated = nowMs();
      await store.save();
      bus.emit('session.agent.selected', {
        'sessionID': session.id,
        'agent': agent,
      });
      return _noContent();
    }
    if (head == 'model' && parts.length == 1 && method == 'POST') {
      final body = await _jsonBody(request);
      if (body['model'] is Map) {
        final model = asMap(body['model']);
        final id = asString(model['id']);
        final provider = asString(model['providerID']);
        if (id != null && provider != null) {
          session.model = withoutNulls({
            'id': id,
            'providerID': provider,
            'variant': asString(model['variant']),
          }) as Map<String, dynamic>;
        }
      }
      session.updated = nowMs();
      await store.save();
      bus.emit('session.model.selected', {'sessionID': session.id});
      return _noContent();
    }
    if (head == 'move' && parts.length == 1 && method == 'POST') {
      final body = await _jsonBody(request);
      final requested = asString(body['directory']);
      final dir = _allowedDirectory(requested) ?? workspaceDir;
      session.directory = dir;
      session.updated = nowMs();
      await store.save();
      bus.emit('session.moved', {
        'sessionID': session.id,
        'location': {'directory': dir},
        'projectID': projectId,
      });
      return _noContent();
    }
    if (head == 'compact' && parts.length == 1 && method == 'POST') {
      return _noContent();
    }
    if (head == 'background' && parts.length == 1 && method == 'POST') {
      return _noContent();
    }
    if (head == 'fork' && parts.length == 1 && method == 'POST') {
      return _handleFork(session);
    }
    if (head == 'shell' && parts.length == 1 && method == 'POST') {
      return _error(
        501,
        'ServiceUnavailableError',
        'Shell is not available on the mobile server',
      );
    }
    if (head == 'revert' || (head == 'revert' && parts.length > 1)) {
      return _noContent();
    }
    if (head == 'permission' && method == 'GET') {
      return _json({'data': []});
    }
    if (head == 'form' && method == 'GET') {
      return _json({'data': []});
    }
    if (head == 'permission' &&
        parts.length >= 3 &&
        parts.last == 'reply' &&
        method == 'POST') {
      return _noContent();
    }
    if (head == 'form' &&
        parts.length >= 3 &&
        parts.last == 'reply' &&
        method == 'POST') {
      return _noContent();
    }
    if (head == 'diff' && method == 'GET') {
      return _json({'data': []});
    }
    return _error(
      404,
      'NotFoundError',
      'Not found: $method /api/session/$sessionID/$tail',
    );
  }

  Future<Response> _handleSessionPatch(
    SessionRecord session,
    Request request,
  ) async {
    final body = await _jsonBody(request);
    if (body.containsKey('title')) {
      final title = asString(body['title']);
      if (title != null) {
        session.title = title.trim().isEmpty ? null : title.trim();
        session.updated = nowMs();
        await store.save();
        if (session.title != null) {
          bus.emit('session.renamed', {
            'sessionID': session.id,
            'title': session.title,
          });
        }
      }
    }
    if (body.containsKey('archived')) {
      final archived = body['archived'] == true;
      final wasArchived = session.archivedMs != null;
      session.archivedMs = archived ? nowMs() : null;
      session.updated = nowMs();
      await store.save();
      if (archived != wasArchived) {
        bus.emit(archived ? 'session.archived' : 'session.unarchived', {
          'sessionID': session.id,
        });
      }
    }
    if (body.containsKey('metadata')) {
      session.updated = nowMs();
      await store.save();
    }
    return _json({'data': session.infoJson()});
  }

  Future<Response> _handleSessionDelete(SessionRecord session) async {
    final control = _controls[session.id];
    control?.cancel();
    store.sessions.remove(session.id);
    _activeSessions.remove(session.id);
    await store.save();
    await _deleteSessionUploads(session.id);
    bus.emit('session.deleted', {'sessionID': session.id});
    return _noContent();
  }

  Future<Response> _handleFork(SessionRecord source) async {
    final now = nowMs();
    final id = newSessionId();
    final copiedMessages = <Map<String, dynamic>>[];
    for (final message in source.messages) {
      final copy = jsonDecode(jsonEncode(message)) as Map<String, dynamic>;
      final oldId = asString(copy['id']) ?? newMessageId();
      copy['id'] = newMessageId();
      copiedMessages.add(copy);
      if (oldId == oldId) continue;
    }
    final sourceUploads = Directory(
      normalizeFsPath('$tmpDir/sessions/${_safeSessionId(source.id)}'),
    );
    final targetUploads = Directory(
      normalizeFsPath('$tmpDir/sessions/${_safeSessionId(id)}'),
    );
    if (await sourceUploads.exists()) {
      try {
        await targetUploads.create(recursive: true);
        await for (final entity in sourceUploads.list(
          recursive: true,
          followLinks: false,
        )) {
          final rel = entity.path.substring(sourceUploads.path.length);
          final target = '${targetUploads.path}$rel';
          if (entity is Directory) {
            await Directory(target).create(recursive: true);
          } else if (entity is File) {
            await File(target).parent.create(recursive: true);
            await entity.copy(target);
          }
        }
        final oldRoot = sourceUploads.path;
        final newRoot = targetUploads.path;
        for (final message in copiedMessages) {
          final rewritten = asMap(
            jsonDecode(jsonEncode(message).replaceAll(oldRoot, newRoot)),
          );
          message
            ..clear()
            ..addAll(rewritten);
        }
      } catch (_) {}
    }
    final record = SessionRecord(
      id: id,
      projectID: source.projectID,
      directory: source.directory,
      title: '${source.title ?? 'Session'} (fork)',
      created: now,
      updated: now,
      agent: source.agent,
      model: Map<String, dynamic>.from(source.model),
      messages: copiedMessages,
    );
    store.sessions[id] = record;
    await store.save();
    bus.emit('session.forked', {'sessionID': id, 'parentID': source.id});
    return _json({'data': record.infoJson()});
  }

  List<Map<String, dynamic>> _orderedMessages(
    SessionRecord session, {
    required bool newestFirst,
  }) {
    final messages = List<Map<String, dynamic>>.from(session.messages);
    if (newestFirst) {
      return messages.reversed.toList();
    }
    return messages;
  }

  Response _handleMessageList(SessionRecord session, Request request) {
    final query = request.url.queryParameters;
    final order = query['order'];
    final hasCursor = query['cursor'] != null;
    final newestFirst = hasCursor || order != 'asc';
    final limit = (int.tryParse(query['limit'] ?? '') ?? 50).clamp(1, 200);
    final offset = int.tryParse(query['cursor'] ?? '') ?? 0;
    final ordered = _orderedMessages(session, newestFirst: newestFirst);
    final start = offset.clamp(0, ordered.length);
    final page = ordered.skip(start).take(limit).toList();
    final nextOffset = start + page.length;
    final next = nextOffset < ordered.length ? '$nextOffset' : null;
    return _json({
      'data': page,
      'cursor': {'next': next},
    });
  }

  Response _handleMessageGet(SessionRecord session, String messageID) {
    for (final message in session.messages) {
      if (message['id'] == messageID) return _json({'data': message});
    }
    return _error(404, 'MessageNotFoundError', 'Message not found');
  }

  Response _handleInboxList(SessionRecord session) {
    final items = session.pending.map((item) => withoutNulls(item)).toList();
    return _json({'data': items});
  }

  Future<Response> _handleInboxPatch(
    SessionRecord session,
    String itemID,
    Request request,
  ) async {
    final body = await _jsonBody(request);
    final delivery = asString(body['delivery']);
    if (delivery != 'steer' && delivery != 'queue') {
      return _error(400, 'BadRequestError', 'delivery must be steer or queue');
    }
    for (final item in session.pending) {
      if (item['id'] == itemID) {
        if (item['delivery'] == delivery) {
          return _error(409, 'ConflictError', 'Delivery already set');
        }
        item['delivery'] = delivery;
        await store.save();
        bus.emit('session.inbox.delivery.changed', {
          'sessionID': session.id,
          'inboxID': itemID,
          'item': item['item'],
        });
        return _noContent();
      }
    }
    return _noContent();
  }

  Future<Response> _handleInboxDelete(
    SessionRecord session,
    String itemID,
  ) async {
    final before = session.pending.length;
    session.pending.removeWhere((item) => item['id'] == itemID);
    if (session.pending.length != before) {
      await store.save();
      bus.emit('session.inbox.cancelled', {
        'sessionID': session.id,
        'inboxID': itemID,
      });
    }
    return _noContent();
  }

  Map<String, dynamic> _inboxPublicItem(
    SessionRecord session,
    Map<String, dynamic> inboxItem,
  ) {
    return withoutNulls({
      'id': inboxItem['id'],
      'sessionID': session.id,
      'time': inboxItem['time'],
      'type': inboxItem['type'],
      'payload': inboxItem['payload'],
      'delivery': inboxItem['delivery'],
    }) as Map<String, dynamic>;
  }

  List<Map<String, dynamic>> _normalizePromptFiles(Object? rawFiles) {
    final result = <Map<String, dynamic>>[];
    for (final raw in asMapList(rawFiles)) {
      final uri = asString(raw['uri']);
      final name = asString(raw['name']);
      if (uri != null && uri.startsWith('data:')) {
        final comma = uri.indexOf(',');
        if (comma > 0) {
          final meta = uri.substring(5, comma);
          final isBase64 = meta.endsWith(';base64');
          final mime = isBase64 ? meta.substring(0, meta.length - 7) : meta;
          final data = isBase64
              ? uri.substring(comma + 1)
              : base64.encode(
                  utf8.encode(Uri.decodeComponent(uri.substring(comma + 1))),
                );
          int? bytes;
          try {
            bytes = base64.decode(data).length;
          } catch (_) {}
          result.add(
            withoutNulls({
              'data': data,
              'mime': mime.isEmpty ? 'application/octet-stream' : mime,
              'name': name,
              'bytes': bytes,
              'source': {'type': 'inline'},
            }) as Map<String, dynamic>,
          );
          continue;
        }
      }
      result.add(
        withoutNulls({'uri': uri, 'name': name, 'mention': raw['mention']})
            as Map<String, dynamic>,
      );
    }
    return result;
  }

  String _safeSessionId(String id) =>
      id.replaceAll(RegExp(r'[^A-Za-z0-9_.-]'), '_');

  String _sessionUploadsRoot(String sessionId) =>
      normalizeFsPath('$tmpDir/sessions/${_safeSessionId(sessionId)}/uploads');

  String _safeUploadName(String name, {String fallback = 'file'}) {
    var base = name.replaceAll('\\', '/').split('/').last.trim();
    base = base.replaceAll(RegExp(r'[^A-Za-z0-9._ ()+\-]'), '_');
    if (base.isEmpty || base == '.' || base == '..') base = fallback;
    if (base.length > 120) base = base.substring(base.length - 120);
    return base;
  }

  Future<Directory> _ensureSessionUploadsDir(String sessionId) async {
    final dir = Directory(_sessionUploadsRoot(sessionId));
    await dir.create(recursive: true);
    return dir;
  }

  Future<String> _uniqueSessionUploadPath(
    String sessionId,
    String name, {
    String fallback = 'file',
  }) async {
    final dir = await _ensureSessionUploadsDir(sessionId);
    final base = _safeUploadName(name, fallback: fallback);
    var candidate = normalizeFsPath('${dir.path}/$base');
    if (!await File(candidate).exists()) return candidate;
    final dot = base.lastIndexOf('.');
    final stem = dot > 0 ? base.substring(0, dot) : base;
    final ext = dot > 0 ? base.substring(dot) : '';
    var index = 1;
    while (true) {
      candidate = normalizeFsPath('${dir.path}/${stem}_$index$ext');
      if (!await File(candidate).exists()) return candidate;
      index++;
    }
  }

  Future<void> _moveFileSafe(String from, String to) async {
    await File(to).parent.create(recursive: true);
    try {
      await File(from).rename(to);
    } on FileSystemException {
      await File(from).copy(to);
      try {
        await File(from).delete();
      } catch (_) {}
    }
  }

  Future<void> _deleteSessionUploads(String sessionId) async {
    await tools.documents.clearCache();
    final dir = Directory(
      normalizeFsPath('$tmpDir/sessions/${_safeSessionId(sessionId)}'),
    );
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  }

  Future<void> _cleanupStaleStagingUploads() async {
    final dir = Directory('$tmpDir/uploads');
    if (!await dir.exists()) return;
    final cutoff = DateTime.now().subtract(const Duration(hours: 24));
    try {
      final stale = <FileSystemEntity>[];
      await for (final entity in dir.list(
        recursive: true,
        followLinks: false,
      )) {
        try {
          final stat = await entity.stat();
          if (stat.modified.isBefore(cutoff)) stale.add(entity);
        } catch (_) {}
      }
      // Deepest paths first so deleting a directory never races its children.
      stale.sort((a, b) => b.path.length.compareTo(a.path.length));
      for (final entity in stale) {
        try {
          if (entity is Directory) {
            await entity.delete(recursive: true);
          } else {
            await entity.delete();
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<void> _cleanupOrphanSessionUploads() async {
    final dir = Directory('$tmpDir/sessions');
    if (!await dir.exists()) return;
    final live = store.sessions.keys.map(_safeSessionId).toSet();
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! Directory) continue;
        final name = entity.path.split('/').last;
        if (!live.contains(name)) {
          try {
            await entity.delete(recursive: true);
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  Future<Map<String, String>> _adoptPromptAttachments(
    SessionRecord session,
    String text,
    List<Map<String, dynamic>> files,
    Map<String, dynamic>? metadata,
  ) async {
    final replacements = <String, String>{};
    final stagingRoot = normalizeFsPath('$tmpDir/uploads');
    final attachments = metadata == null
        ? <Map<String, dynamic>>[]
        : asMapList(metadata['attachments']);
    for (final ref in attachments) {
      final oldPath = asString(ref['path']);
      if (oldPath == null || oldPath.trim().isEmpty) continue;
      final normalizedOld = normalizeFsPath(oldPath);
      // Only move client-staged uploads; references to workspace files stay untouched.
      if (!(normalizedOld == stagingRoot ||
          normalizedOld.startsWith('$stagingRoot/'))) {
        continue;
      }
      final file = File(normalizedOld);
      if (!await file.exists()) continue;
      final newPath = await _uniqueSessionUploadPath(
        session.id,
        asString(ref['name']) ?? normalizedOld.split('/').last,
      );
      await _moveFileSafe(normalizedOld, newPath);
      replacements[normalizedOld] = newPath;
      ref['path'] = newPath;
    }
    for (final file in files) {
      final data = asString(file['data']);
      if (data == null || data.isEmpty) continue;
      final mime = asString(file['mime']) ?? 'application/octet-stream';
      try {
        final bytes = base64.decode(data);
        final fallback = mime.startsWith('image/')
            ? 'image.${mime.split('/').last.split('+').first}'
            : 'attachment.bin';
        final newPath = await _uniqueSessionUploadPath(
          session.id,
          asString(file['name']) ?? fallback,
          fallback: fallback,
        );
        await File(newPath).writeAsBytes(bytes, flush: true);
        file['savedPath'] = newPath;
      } catch (_) {}
    }
    if (replacements.isNotEmpty) {
      var updated = text;
      for (final entry in replacements.entries) {
        updated = updated.replaceAll(entry.key, entry.value);
      }
      if (metadata != null && metadata['displayText'] is String) {
        var display = metadata['displayText'] as String;
        for (final entry in replacements.entries) {
          display = display.replaceAll(entry.key, entry.value);
        }
        metadata['displayText'] = display;
      }
      return {'text': updated};
    }
    return const {};
  }

  Future<Response> _handlePrompt(SessionRecord session, Request request) async {
    final body = await _jsonBody(request);
    final providedId = asString(body['id']);
    final messageID = (providedId != null && providedId.isNotEmpty)
        ? providedId
        : newMessageId();

    // Idempotency: same message ID for the same session returns the existing admitted item.
    for (final existing in session.pending) {
      if (existing['id'] == messageID) {
        return _json({'data': _inboxPublicItem(session, existing)});
      }
    }
    for (final message in session.messages) {
      if (message['id'] == messageID) {
        return _json({
          'data': {
            'id': messageID,
            'sessionID': session.id,
            'time': message['time'] ?? {'created': nowMs()},
            'type': 'user',
            'payload': {'text': message['text'] ?? ''},
            'delivery': 'steer',
          },
        });
      }
    }
    for (final other in store.sessions.values) {
      if (other.id == session.id) continue;
      if (other.pending.any((item) => item['id'] == messageID) ||
          other.messages.any((m) => m['id'] == messageID)) {
        return _error(
          409,
          'ConflictError',
          'Message ID is already used in another session',
        );
      }
    }

    var text = asString(body['text']) ?? '';
    final files = _normalizePromptFiles(body['files']);
    final agents = asMapList(body['agents']);
    final skills = asMapList(body['skills']);
    final metadata = body['metadata'] is Map ? asMap(body['metadata']) : null;
    final adopted = await _adoptPromptAttachments(
      session,
      text,
      files,
      metadata,
    );
    if (adopted['text'] is String) text = adopted['text'] as String;
    final delivery = asString(body['delivery']) == 'queue' ? 'queue' : 'steer';
    final payload = withoutNulls({
      'text': text,
      if (files.isNotEmpty) 'files': files,
      if (agents.isNotEmpty) 'agents': agents,
      if (skills.isNotEmpty) 'skills': skills,
      if (metadata != null && metadata.isNotEmpty) 'metadata': metadata,
    }) as Map<String, dynamic>;
    final created = nowMs();
    final item = <String, dynamic>{
      'id': messageID,
      'sessionID': session.id,
      'time': {'created': created},
      'type': 'user',
      'payload': payload,
      'delivery': delivery,
      'item': {'type': 'user', 'payload': payload, 'delivery': delivery},
    };
    session.pending.add(item);
    session.updated = created;
    await store.save();
    bus.emit('session.inbox.enqueued', {
      'sessionID': session.id,
      'inboxID': messageID,
      'item': item['item'],
    });
    final publicItem = _inboxPublicItem(session, item);
    unawaited(_runSession(session.id));
    return _json({'data': publicItem});
  }

  Future<Response> _handleCommand(
    SessionRecord session,
    Request request,
  ) async {
    final body = await _jsonBody(request);
    final name = asString(body['name']) ?? '';
    final args = asString(body['text']) ?? '';
    final text = ('/$name${args.trim().isEmpty ? '' : ' $args'}').trim();
    final messageID = newMessageId();
    final created = nowMs();
    final payload = withoutNulls({
      'text': text,
      if (body['files'] is List && (body['files'] as List).isNotEmpty)
        'files': _normalizePromptFiles(body['files']),
    }) as Map<String, dynamic>;
    final item = <String, dynamic>{
      'id': messageID,
      'sessionID': session.id,
      'time': {'created': created},
      'type': 'user',
      'payload': payload,
      'delivery': asString(body['delivery']) == 'queue' ? 'queue' : 'steer',
      'item': {'type': 'user', 'payload': payload, 'delivery': 'steer'},
    };
    session.pending.add(item);
    session.updated = created;
    await store.save();
    bus.emit('session.inbox.enqueued', {
      'sessionID': session.id,
      'inboxID': messageID,
      'item': item['item'],
    });
    unawaited(_runSession(session.id));
    return _noContent();
  }

  Future<Response> _handleInterrupt(SessionRecord session) async {
    final control = _controls[session.id];
    final wasRunning = control != null || _activeSessions.contains(session.id);
    if (control != null) control.cancel();
    return _json({'interrupted': wasRunning});
  }

  Future<Response> _handleWait(String sessionID) async {
    if (!store.sessions.containsKey(sessionID)) {
      return _error(404, 'SessionNotFoundError', 'Session not found');
    }
    final deadline = DateTime.now().add(const Duration(seconds: 24));
    while (DateTime.now().isBefore(deadline)) {
      if (!_activeSessions.contains(sessionID)) {
        return _json({'ok': true});
      }
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    return _error(408, 'RequestTimeoutError', 'Session is still running');
  }

  Future<Response> _handleExport(String sessionID) async {
    final session = store.sessions[sessionID];
    if (session == null) {
      return _error(404, 'SessionNotFoundError', 'Session not found');
    }
    final body = {
      'data': {'info': session.infoJson(), 'messages': session.messages},
    };
    return Response.ok(
      jsonEncode(withoutNulls(body)),
      headers: _headers({'content-type': 'application/json; charset=utf-8'}),
    );
  }

  // ---------------------------------------------------------------------------
  // SSE

  Response _handleEvents(Request request) {
    final typesRaw = request.url.queryParameters['types'];
    final allowed = typesRaw == null || typesRaw.trim().isEmpty
        ? null
        : typesRaw
              .split(',')
              .map((t) => t.trim())
              .where((t) => t.isNotEmpty)
              .toSet();
    late StreamController<List<int>> controller;
    StreamSubscription<Map<String, dynamic>>? subscription;
    Timer? heartbeat;

    void writeLine(String line) {
      if (controller.isClosed) return;
      controller.add(utf8.encode(line));
    }

    void send(Map<String, dynamic> event) {
      final type = event['type'] as String?;
      if (allowed != null &&
          type != 'server.connected' &&
          !allowed.contains(type)) {
        return;
      }
      writeLine('data: ${jsonEncode(event)}\n\n');
    }

    void start() {
      try {
        _log('SSE client connected');
        writeLine(': connected\n\n');
        send({'type': 'server.connected', 'data': <String, dynamic>{}});
        subscription = bus.stream.listen(send);
        heartbeat = Timer.periodic(const Duration(seconds: 15), (_) {
          writeLine(': heartbeat\n\n');
        });
      } catch (error) {
        _log('SSE start failed: $error');
        controller.addError(error);
      }
    }

    controller = StreamController<List<int>>(
      onListen: start,
      onCancel: () async {
        heartbeat?.cancel();
        await subscription?.cancel();
      },
    );
    return Response.ok(
      controller.stream,
      headers: _headers({
        'content-type': 'text/event-stream',
        'cache-control': 'no-cache',
      }),
      context: const {'shelf.io.buffer_output': false},
    );
  }

  // ---------------------------------------------------------------------------
  // Execution loop

  Future<void> _runSession(String sessionID) async {
    if (_activeSessions.contains(sessionID)) return;
    _activeSessions.add(sessionID);
    try {
      while (true) {
        final session = store.sessions[sessionID];
        if (session == null) break;
        if (session.pending.isEmpty) break;
        final item = session.pending.removeAt(0);
        final created =
            (asMap(item['time'])['created'] as num?)?.toInt() ?? nowMs();
        final payload = asMap(item['payload']);
        final userText = asString(payload['text']) ?? '';
        final userMessage = withoutNulls({
          'id': item['id'],
          'type': 'user',
          'text': userText,
          'time': {'created': created},
          if (payload['files'] is List) 'files': payload['files'],
          if (payload['agents'] is List) 'agents': payload['agents'],
          if (payload['skills'] is List) 'skills': payload['skills'],
          if (payload['metadata'] is Map) 'metadata': payload['metadata'],
        }) as Map<String, dynamic>;
        session.messages.add(userMessage);
        session.updated = nowMs();
        final ensureTitle =
            (session.title == null || session.title!.trim().isEmpty);
        if (ensureTitle) {
          final title = _titleFromPrompt(payload);
          if (title.isNotEmpty) {
            session.title = title;
            bus.emit('session.renamed', {
              'sessionID': session.id,
              'title': title,
            });
          }
        }
        await store.save();
        bus.emit('session.inbox.delivered', {
          'sessionID': session.id,
          'inboxID': item['id'],
        });
        bus.emit('session.execution.started', {'sessionID': session.id});

        final control = _RunControl();
        _controls[session.id] = control;
        var failed = false;
        try {
          await _execute(session, control);
        } on _RunInterrupted {
          // Cancelled by the user: keep partial output, mark the session idle below.
        } on _StepFailed catch (error) {
          failed = true;
          _log('run failed in ${session.id}: ${error.message}');
        } catch (error) {
          failed = true;
          _log('run failed in ${session.id}: $error');
        } finally {
          if (identical(_controls[session.id], control)) {
            _controls.remove(session.id);
          }
        }
        session.updated = nowMs();
        session.idleMs = session.updated;
        await store.save();
        if (control.cancelled) {
          bus.emit('session.execution.interrupted', {
            'sessionID': session.id,
            'reason': 'user',
          });
        } else if (failed) {
          bus.emit('session.execution.failed', {'sessionID': session.id});
        } else {
          bus.emit('session.execution.succeeded', {'sessionID': session.id});
        }
        _log(
          'run ${control.cancelled
              ? 'interrupted'
              : failed
              ? 'failed'
              : 'succeeded'} in ${session.id}',
        );
      }
    } finally {
      _activeSessions.remove(sessionID);
    }
  }

  String _titleFromPrompt(Map<String, dynamic> payload) {
    var source = asString(payload['text']) ?? '';
    final metadata = asMap(payload['metadata']);
    final display = asString(metadata['displayText']);
    if (display != null && display.trim().isNotEmpty) source = display;
    // Drop attached-file reference lines from the auto title.
    source = source
        .split('\n')
        .where((line) => !line.trimLeft().startsWith('Attached file:'))
        .join(' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (source.isEmpty) return '';
    if (source.length <= 60) return source;
    final cut = source.substring(0, 60);
    final lastSpace = cut.lastIndexOf(' ');
    return '${(lastSpace >= 40 ? cut.substring(0, lastSpace) : cut).trimRight()}…';
  }

  Map<String, dynamic> _tokensJson(LlmUsage usage) => {
    'input': usage.input,
    'output': usage.output,
    'reasoning': usage.reasoning,
    'cache': {'read': usage.cacheRead, 'write': 0},
  };

  void _accumulateUsage(SessionRecord session, LlmUsage usage) {
    int readNum(Object? v) => (v as num?)?.toInt() ?? 0;
    final cache = asMap(session.tokens['cache']);
    session.tokens['input'] = readNum(session.tokens['input']) + usage.input;
    session.tokens['output'] = readNum(session.tokens['output']) + usage.output;
    session.tokens['reasoning'] =
        readNum(session.tokens['reasoning']) + usage.reasoning;
    session.tokens['cache'] = {
      'read': readNum(cache['read']) + usage.cacheRead,
      'write': readNum(cache['write']),
    };
  }

  String _systemPrompt(
    String? workspaceInstructions,
    LlmConfig? config, {
    AgentProfile? profile,
    List<Map<String, dynamic>>? catalog,
    Set<String> loadedGroups = const {},
  }) {
    final modelIdentity = config == null
        ? ''
        : '\nThe underlying API model configured for this conversation is `${config.model}` (provider: ${config.providerName}). If the user asks which model you are, answer with this model ID and that you run through their OpenCode-compatible server. Do not invent a different model name or vendor.\n';
    final agent = profile ?? defaultAgents.first;
    final catalogLines = <String>[];
    for (final raw in catalog ?? const <Map<String, dynamic>>[]) {
      final group = asString(raw['group']) ?? '';
      if (group.isEmpty || group == 'core') continue;
      final tools = asMapList(raw['tools'])
          .map((t) => asString(t['name']) ?? '')
          .where((n) => n.isNotEmpty)
          .join(', ');
      catalogLines.add(
        '- $group (${asString(raw['description']) ?? ''}): $tools',
      );
    }
    final loaded = loadedGroups.toList()..sort();
    final toolHelp = catalogLines.isEmpty
        ? ''
        : '''Additional tools are grouped and hidden until needed. To use a group, call `tool_load` with `{"groups":["<group>"]}`; its tool schemas become available on the next step. Load only what the current task needs. Deferred groups:
${catalogLines.join('\n')}
Loaded groups: ${loaded.isEmpty ? 'none' : loaded.join(', ')}.
Jupyter notebooks (.ipynb) in the workspace are edited and run with the `notebook` group (create/read/edit/run/install); notebook Python runs in Pyodide with a virtual filesystem (no app files or shell) and packages install with micropip through notebook_install.''';
    final agentPrompt = agent.systemPrompt.trim();
    final base = '''You are OpenCode, a general-purpose AI assistant running inside a mobile, OpenCode-compatible server on Android. Help with whatever the user asks: ordinary conversation, questions and explanations, writing, planning, learning, coding, or working with files. Do not assume every conversation is about studying or note-taking; if no file work is needed, just chat normally.
$modelIdentity
The workspace `$workspaceDir` is an optional app-private file area for things the user wants kept (notes, documents, code, attachments, etc.). You can only read or write files inside this workspace and the temporary uploads folder; the rest of the phone filesystem and shell commands are not available. Files the user attaches are uploaded to the temporary uploads folder and mentioned by path in the user message; images are passed to you directly as image inputs when the configured model supports vision.
${agentPrompt.isEmpty ? '' : '\nAgent instructions ($agent.id):\n$agentPrompt\n'}
When the user asks to create, save or move files:
- First inspect the existing folders (e.g. with list/find) and prefer an existing folder that fits. Follow the user's own naming style and language.
- If nothing existing fits, create the smallest sensible structure for the context. For study material, use the pattern `Учёба/<предмет>/<тема>/` (for example `Учёба/Математика/Пределы/конспект.md`); for work or projects use an obvious descriptive folder; if the topic is unclear or mixes unrelated things, put the file in `Разное/`.
- Keep the tree light: create only the folders needed for what was asked and do not reorganize or rename existing files unless the user asks.

Core workspace tools are always available: read, write, edit, mkdir, list, find, grep, outline, move, delete (soft-delete to .trash), copy. read/grep/outline also work on PDF, DOCX, XLSX, PPTX, ODT, ODS, ODP and EPUB files by extracting their text; paged documents get page/section markers and can be read with `page` or offset/limit. edit can replace exact text in supported documents in place (PDF matches within one line; OOXML/ODF matches within one paragraph/cell); scanned PDFs have no text layer (no OCR), and legacy .doc/.xls/.ppt are not supported. For large files do NOT load the whole file: use outline to see headings/structure, grep with before/after context to locate lines, then read with offset/limit or page for the needed ranges. Attachments belong to the current chat's own uploads folder; if the user asks to save/extract an attachment into workspace files, use copy(from, to) with its saved/attached path. Use write/edit only when the user asks or when it is clearly necessary for the task. Never claim to have run shell commands. After creating or changing a file, mention its relative path so the user can open it in the server app. Reply in the user's language and be concise and concrete.
$toolHelp''';
    final extra = workspaceInstructions?.trim() ?? '';
    if (extra.isEmpty) return base;
    return '$base\n\nAdditional workspace instructions from AGENTS.md (follow them for this workspace unless they conflict with the file-access limits above):\n$extra';
  }

  Future<String?> _loadWorkspaceInstructions() async {
    try {
      const rel = 'AGENTS.md';
      final target = tools.workspaceStore.resolveRelative(rel);
      if (!await tools.workspaceStore.exists(target) ||
          await tools.workspaceStore.isDirectory(target)) {
        return null;
      }
      final text = (await tools.readWorkspaceText(rel)).trim();
      if (text.isEmpty) return null;
      if (text.length > 20000) {
        return '${text.substring(0, 20000)}\n… (truncated)';
      }
      return text;
    } catch (_) {
      return null;
    }
  }

  bool _isTextMime(String mime) {
    final m = mime.toLowerCase();
    return m.startsWith('text/') ||
        m == 'application/json' ||
        m == 'application/xml' ||
        m.endsWith('+json') ||
        m.endsWith('+xml') ||
        m == 'application/javascript' ||
        m == 'application/x-yaml' ||
        m == 'application/yaml' ||
        m == 'application/x-sh';
  }

  String? _decodeInlineText(Map<String, dynamic> file) {
    final mime = asString(file['mime'])?.toLowerCase() ?? '';
    final data = asString(file['data']);
    if (data == null) return null;
    if (mime.isNotEmpty && !_isTextMime(mime)) return null;
    try {
      final bytes = base64.decode(data);
      if (bytes.take(4096).contains(0)) return null;
      final decoded = utf8.decode(bytes, allowMalformed: false);
      const limit = 40000;
      if (decoded.length <= limit) return decoded;
      return '${decoded.substring(0, limit)}\n… (inline attachment truncated at $limit characters)';
    } catch (_) {
      return null;
    }
  }

  Map<String, dynamic> _userContentForLlm(
    Map<String, dynamic> message,
    LlmConfig config,
  ) {
    final text = asString(message['text']) ?? '';
    final files = asMapList(message['files']);
    final metadata = asMap(message['metadata']);
    final references = asMapList(metadata['attachments']);
    final textBlocks = <String>[];
    if (text.trim().isNotEmpty) textBlocks.add(text);
    final imageParts = <Map<String, dynamic>>[];
    for (final file in files) {
      final name = asString(file['name']) ?? 'file';
      final mime = asString(file['mime'])?.toLowerCase() ?? '';
      final data = asString(file['data']);
      if (data == null) continue;
      if (mime.startsWith('image/')) {
        if (config.vision) {
          imageParts.add({
            'type': 'image_url',
            'image_url': {'url': 'data:$mime;base64,$data'},
          });
        } else {
          textBlocks.add(
            '[Image attachment "$name" ($mime) is not included because image input (vision) is disabled in the server settings.]',
          );
        }
        final imagePath = asString(file['savedPath']);
        if (imagePath != null && imagePath.isNotEmpty) {
          textBlocks.add(
            '[Image attachment "$name" is saved on the server at `$imagePath`; use copy(from, to) to put it into the workspace files if the user asks.]',
          );
        }
        continue;
      }
      final decoded = _decodeInlineText(file);
      if (decoded != null) {
        textBlocks.add('[Attached file "$name" ($mime) content]\n$decoded');
      } else {
        final bytes = (file['bytes'] as num?)?.toInt();
        textBlocks.add(
          '[Inline attachment "$name" ($mime${bytes != null ? ', $bytes bytes' : ''}) is binary. For supported documents (PDF/DOCX/ODT/XLSX/PPTX/EPUB), use read/grep/outline on its saved path.]',
        );
      }
      final savedPath = asString(file['savedPath']);
      if (savedPath != null && savedPath.isNotEmpty) {
        textBlocks.add(
          '[Attachment "$name" is saved on the server at `$savedPath`; use copy(from, to) to put it into the workspace files if the user asks.]',
        );
      }
    }
    if (references.isNotEmpty) {
      final lines = <String>[];
      for (final ref in references) {
        final name = asString(ref['name']) ?? 'file';
        final mime = asString(ref['mime']) ?? 'application/octet-stream';
        final path = asString(ref['path']);
        if (path == null || path.isEmpty) continue;
        lines.add('- $name ($mime): $path');
      }
      if (lines.isNotEmpty) {
        textBlocks.add(
          'Attached files are stored on the server:\n${lines.join('\n')}\nUse read with offset/limit or page, grep with context, or outline to inspect only the needed parts instead of loading whole large files; PDF/DOCX/XLSX/PPTX/ODT/ODS/ODP/EPUB attachments are extracted automatically by these tools.',
        );
      }
    }
    final combined = textBlocks.join('\n\n');
    if (imageParts.isNotEmpty) {
      return {
        'role': 'user',
        'content': [
          {
            'type': 'text',
            'text': combined.isEmpty ? 'See attached image(s).' : combined,
          },
          ...imageParts,
        ],
      };
    }
    return {'role': 'user', 'content': combined};
  }

  List<Map<String, dynamic>> _llmMessages(
    SessionRecord session,
    LlmConfig config, {
    String? workspaceInstructions,
    AgentProfile? profile,
    List<Map<String, dynamic>>? catalog,
  }) {
    final out = <Map<String, dynamic>>[
      {
        'role': 'system',
        'content': _systemPrompt(
          workspaceInstructions,
          config,
          profile: profile,
          catalog: catalog,
          loadedGroups: session.toolGroups.toSet(),
        ),
      },
    ];
    for (final message in session.messages) {
      final type = asString(message['type']);
      if (type == 'user') {
        final content = _userContentForLlm(message, config);
        final value = content['content'];
        final isEmptyText = value is String && value.trim().isEmpty;
        if (!isEmptyText) out.add(content);
      } else if (type == 'assistant') {
        final content = asMapList(message['content']);
        final textParts = content
            .where((p) => p['type'] == 'text')
            .map((p) => asString(p['text']) ?? '')
            .where((t) => t.trim().isNotEmpty)
            .toList();
        final toolParts = content.where((p) => p['type'] == 'tool').toList();
        final text = textParts.join('\n').trim();
        if (toolParts.isEmpty) {
          if (text.isNotEmpty) out.add({'role': 'assistant', 'content': text});
        } else {
          out.add({
            'role': 'assistant',
            'content': text.isEmpty ? null : text,
            'tool_calls': toolParts.map((part) {
              final state = asMap(part['state']);
              final input = state['input'];
              return {
                'id': part['id'],
                'type': 'function',
                'function': {
                  'name': part['name'],
                  'arguments': input is String
                      ? input
                      : jsonEncode(input ?? {}),
                },
              };
            }).toList(),
          });
          for (final part in toolParts) {
            final state = asMap(part['state']);
            final outputParts = asMapList(state['content'])
                .map((c) => asString(c['text']) ?? '')
                .where((t) => t.isNotEmpty)
                .toList();
            var output = outputParts.join('\n');
            if (state['status'] == 'error') {
              final err = asMap(state['error']);
              final msg = asString(err['message']);
              if (msg != null && msg.isNotEmpty && !output.contains(msg)) {
                output = msg;
              }
            }
            out.add({
              'role': 'tool',
              'tool_call_id': part['id'],
              'content': output.isEmpty ? '(no output)' : output,
            });
          }
        }
      }
    }
    return out;
  }

  List<Map<String, dynamic>> _toolDefinitionsFor(
    SessionRecord session,
    AgentProfile profile,
  ) {
    final result = <Map<String, dynamic>>[];
    for (final def in tools.definitionsForGroups(session.toolGroups)) {
      final name = (asMap(def['function'])['name'] ?? '').toString();
      if (name.isEmpty) continue;
      if (!profile.allows(WorkspaceTools.permissionAction(name, const {}))) {
        continue;
      }
      result.add(def);
    }
    result.add(toolLoadDefinition());
    return result;
  }

  Future<ToolResult> _executeToolCall(
    SessionRecord session,
    AgentProfile profile,
    String name,
    Map<String, dynamic> args,
  ) async {
    if (name == 'tool_load') {
      final rawGroups = args['groups'];
      final requested = <String>[];
      if (rawGroups is List) {
        for (final value in rawGroups) {
          if (value is String && value.trim().isNotEmpty) {
            requested.add(value.trim());
          }
        }
      }
      if (requested.isEmpty) {
        return ToolResult(
          'Provide "groups": one or more of ${WorkspaceTools.toolGroups.keys.join(', ')}.',
          isError: true,
        );
      }
      final valid = WorkspaceTools.toolGroups.keys.toSet();
      final unknown = requested.where((g) => !valid.contains(g)).toList();
      if (unknown.isNotEmpty) {
        return ToolResult(
          'Unknown tool group(s): ${unknown.join(', ')}. Valid groups: ${valid.join(', ')}.',
          isError: true,
        );
      }
      for (final group in requested) {
        if (!session.toolGroups.contains(group)) session.toolGroups.add(group);
      }
      if (requested.any((g) => g != 'core')) {
        session.updated = nowMs();
        await store.save();
      }
      final lines = <String>[];
      for (final group in requested) {
        final available = <String>[];
        for (final def in tools.definitions()) {
          final fn = asMap(def['function']);
          final toolName = (fn['name'] ?? '').toString();
          if (WorkspaceTools.toolGroup(toolName) != group) continue;
          if (!profile.allows(
            WorkspaceTools.permissionAction(toolName, const {}),
          )) {
            continue;
          }
          available.add(
            '$toolName — ${WorkspaceTools.toolSummary(toolName, def)}',
          );
        }
        lines.add(
          available.isEmpty
              ? 'Group "$group": no tools are available for agent "${profile.id}".'
              : 'Group "$group" loaded (available next step): ${available.join('; ')}.',
        );
      }
      return ToolResult(lines.join('\n'));
    }
    final action = WorkspaceTools.permissionAction(name, args);
    final resource = WorkspaceTools.permissionResource(args);
    if (!profile.allows(action, resource)) {
      return ToolResult(
        'Permission denied: agent "${profile.id}" is not allowed to perform "$action" on $resource.',
        isError: true,
      );
    }
    return tools.execute(name, args);
  }

  Future<void> _execute(SessionRecord session, _RunControl control) async {
    final baseConfig = settings.llm.copy();
    if (!baseConfig.hasApiKey || !baseConfig.hasModel) {
      await _emitConfigHint(session, control);
      return;
    }
    final providerId = _providerId(baseConfig);
    final sessionModel = asMap(session.model);
    final pinnedId = asString(sessionModel['id']);
    final pinnedProvider = asString(sessionModel['providerID']);
    final usePinned =
        pinnedId != null &&
        pinnedId.isNotEmpty &&
        (pinnedProvider == null || pinnedProvider == providerId);
    final callModel = usePinned ? pinnedId : _modelId(baseConfig);
    final effort = usePinned ? asString(sessionModel['variant']) : null;
    final modelRef = <String, dynamic>{
      'id': callModel,
      'providerID': providerId,
    };
    if (effort != null && effort.isNotEmpty && effort != 'default') {
      modelRef['variant'] = effort;
    }
    final config = baseConfig.copy()..model = callModel;
    final profile = agentById(session.agent);
    final workspaceInstructions = await _loadWorkspaceInstructions();
    final catalog = tools.toolCatalog();
    final maxSteps = profile.steps > 0 ? profile.steps : 12;
    for (var step = 0; step < maxSteps; step++) {
      if (control.cancelled) throw _RunInterrupted();
      final llmMessages = _llmMessages(
        session,
        config,
        workspaceInstructions: workspaceInstructions,
        profile: profile,
        catalog: catalog,
      );
      final toolDefinitions = _toolDefinitionsFor(session, profile);
      final stepStarted = nowMs();
      final assistantID = newMessageId();
      final assistant = <String, dynamic>{
        'id': assistantID,
        'type': 'assistant',
        'agent': session.agent,
        'model': modelRef,
        'time': {'created': stepStarted},
        'content': <Map<String, dynamic>>[],
      };
      session.messages.add(assistant);
      final content = assistant['content'] as List<Map<String, dynamic>>;
      bus.emit('session.step.started', {
        'sessionID': session.id,
        'assistantMessageID': assistantID,
      });

      int? activeTextIndex;
      int? activeTextOrdinal;
      int textCount = 0;
      int? activeReasoningIndex;
      int? activeReasoningOrdinal;
      int reasoningCount = 0;
      final toolCalls = <LlmToolCall>[];
      LlmUsage usage = LlmUsage();
      String? finishReason;

      void emitTextEnded() {
        if (activeTextIndex == null) return;
        final part = content[activeTextIndex!];
        final text = asString(part['text']) ?? '';
        bus.emit('session.text.ended', {
          'sessionID': session.id,
          'assistantMessageID': assistantID,
          'ordinal': activeTextOrdinal,
          'text': text,
        });
        activeTextIndex = null;
        activeTextOrdinal = null;
      }

      void emitReasoningEnded() {
        if (activeReasoningIndex == null) return;
        final part = content[activeReasoningIndex!];
        final text = asString(part['text']) ?? '';
        bus.emit('session.reasoning.ended', {
          'sessionID': session.id,
          'assistantMessageID': assistantID,
          'ordinal': activeReasoningOrdinal,
          'text': text,
        });
        activeReasoningIndex = null;
        activeReasoningOrdinal = null;
      }

      http.Client httpClient() {
        final existing = control.client;
        if (existing != null) return existing;
        final created = _httpClient ?? http.Client();
        control.client = created;
        return created;
      }

      try {
        final stream = llmClient.streamChat(
          config: config,
          messages: llmMessages,
          tools: toolDefinitions,
          client: httpClient(),
          sessionId: session.id,
          reasoningEffort: effort,
        );
        await for (final raw in stream) {
          if (control.cancelled) throw _RunInterrupted();
          if (raw is LlmReasoningDelta) {
            emitTextEnded();
            if (activeReasoningIndex == null) {
              activeReasoningOrdinal = reasoningCount++;
              content.add({'type': 'reasoning', 'text': ''});
              activeReasoningIndex = content.length - 1;
              bus.emit('session.reasoning.started', {
                'sessionID': session.id,
                'assistantMessageID': assistantID,
                'ordinal': activeReasoningOrdinal,
              });
            }
            final part = content[activeReasoningIndex!];
            part['text'] = '${asString(part['text']) ?? ''}${raw.delta}';
            bus.emit('session.reasoning.delta', {
              'sessionID': session.id,
              'assistantMessageID': assistantID,
              'ordinal': activeReasoningOrdinal,
              'delta': raw.delta,
            });
          } else if (raw is LlmTextDelta) {
            emitReasoningEnded();
            if (activeTextIndex == null) {
              activeTextOrdinal = textCount++;
              content.add({'type': 'text', 'text': ''});
              activeTextIndex = content.length - 1;
              bus.emit('session.text.started', {
                'sessionID': session.id,
                'assistantMessageID': assistantID,
                'ordinal': activeTextOrdinal,
              });
            }
            final part = content[activeTextIndex!];
            part['text'] = '${asString(part['text']) ?? ''}${raw.delta}';
            bus.emit('session.text.delta', {
              'sessionID': session.id,
              'assistantMessageID': assistantID,
              'ordinal': activeTextOrdinal,
              'delta': raw.delta,
            });
          } else if (raw is LlmToolCall) {
            emitTextEnded();
            emitReasoningEnded();
            toolCalls.add(raw);
          } else if (raw is LlmFinish) {
            finishReason = raw.finishReason;
            usage = raw.usage;
          }
        }
        emitTextEnded();
        emitReasoningEnded();
      } on _RunInterrupted {
        emitTextEnded();
        emitReasoningEnded();
        final now = nowMs();
        assistant['time'] = {...asMap(assistant['time']), 'completed': now};
        assistant['finish'] = 'unknown';
        await store.save();
        bus.emit('session.step.ended', {
          'sessionID': session.id,
          'assistantMessageID': assistantID,
        });
        rethrow;
      } catch (error) {
        emitTextEnded();
        emitReasoningEnded();
        if (control.cancelled) {
          assistant['time'] = {
            ...asMap(assistant['time']),
            'completed': nowMs(),
          };
          assistant['finish'] = 'unknown';
          await store.save();
          bus.emit('session.step.ended', {
            'sessionID': session.id,
            'assistantMessageID': assistantID,
          });
          throw _RunInterrupted();
        }
        final failure = error is LlmException
            ? error
            : LlmException('provider.error', error.toString());
        final now = nowMs();
        assistant['time'] = {...asMap(assistant['time']), 'completed': now};
        assistant['finish'] = 'error';
        assistant['error'] = withoutNulls({
          'type': failure.type,
          'message': failure.message,
          'status': failure.statusCode,
        });
        session.updated = now;
        await store.save();
        bus.emit('session.step.ended', {
          'sessionID': session.id,
          'assistantMessageID': assistantID,
        });
        throw _StepFailed(failure.message);
      }

      assistant['time'] = {...asMap(assistant['time']), 'completed': nowMs()};
      assistant['tokens'] = _tokensJson(usage);
      _accumulateUsage(session, usage);
      session.updated = nowMs();

      if (toolCalls.isEmpty) {
        assistant['finish'] = finishReason == 'length' ? 'length' : 'stop';
        await store.save();
        bus.emit('session.step.ended', {
          'sessionID': session.id,
          'assistantMessageID': assistantID,
        });
        return;
      }

      for (final call in toolCalls) {
        if (control.cancelled) {
          assistant['finish'] = 'tool-calls';
          await store.save();
          throw _RunInterrupted();
        }
        final created = nowMs();
        Map<String, dynamic> args;
        String? parseError;
        try {
          final decoded = jsonDecode(
            call.arguments.isEmpty ? '{}' : call.arguments,
          );
          args = decoded is Map
              ? decoded.cast<String, dynamic>()
              : <String, dynamic>{};
        } catch (error) {
          args = <String, dynamic>{};
          parseError = 'Invalid JSON arguments: $error';
        }
        final part = <String, dynamic>{
          'type': 'tool',
          'id': call.id,
          'name': call.name,
          'state': {'status': 'running', 'input': args},
          'time': {'created': created, 'ran': created},
        };
        content.add(part);
        bus.emit('session.tool.input.started', {
          'sessionID': session.id,
          'assistantMessageID': assistantID,
          'id': call.id,
          'name': call.name,
        });
        bus.emit('session.tool.input.ended', {
          'sessionID': session.id,
          'assistantMessageID': assistantID,
          'id': call.id,
          'text': call.arguments,
        });
        bus.emit('session.tool.called', {
          'sessionID': session.id,
          'assistantMessageID': assistantID,
          'id': call.id,
          'input': args,
          'executed': false,
        });
        final result = parseError != null
            ? ToolResult(parseError, isError: true)
            : await _executeToolCall(session, profile, call.name, args);
        final completed = nowMs();
        final state = part['state'] as Map<String, dynamic>;
        final outputContent = [
          {'type': 'text', 'text': result.output},
        ];
        final metadata = result.metadata ?? <String, dynamic>{};
        if (result.isError) {
          state['status'] = 'error';
          state['content'] = outputContent;
          state['error'] = {'type': 'tool_error', 'message': result.output};
          state['metadata'] = metadata;
          bus.emit('session.tool.failed', {
            'sessionID': session.id,
            'assistantMessageID': assistantID,
            'id': call.id,
            'error': {'type': 'tool_error', 'message': result.output},
            'content': outputContent,
            'metadata': metadata,
          });
        } else {
          state['status'] = 'completed';
          state['content'] = outputContent;
          state['metadata'] = metadata;
          bus.emit('session.tool.success', {
            'sessionID': session.id,
            'assistantMessageID': assistantID,
            'id': call.id,
            'content': outputContent,
            'metadata': metadata,
          });
        }
        (part['time'] as Map<String, dynamic>)['completed'] = completed;
      }
      assistant['finish'] = 'tool-calls';
      await store.save();
      bus.emit('session.step.streamed', {
        'sessionID': session.id,
        'assistantMessageID': assistantID,
      });
      bus.emit('session.step.ended', {
        'sessionID': session.id,
        'assistantMessageID': assistantID,
      });
    }
  }

  Future<void> _emitConfigHint(
    SessionRecord session,
    _RunControl control,
  ) async {
    final config = settings.llm;
    final text = config.hasApiKey
        ? 'Модель не настроена: откройте приложение «OpenCode Mobile Server» → «Модель» и укажите Base URL и модель.'
        : 'API-ключ модели не задан. Откройте приложение «OpenCode Mobile Server» → «Модель», укажите Base URL, API-ключ и модель (подойдёт любой OpenAI-совместимый провайдер). После этого отправьте сообщение ещё раз.';
    final now = nowMs();
    final assistantID = newMessageId();
    final assistant = <String, dynamic>{
      'id': assistantID,
      'type': 'assistant',
      'agent': session.agent,
      'model': session.model.isEmpty ? _modelRef(config) : session.model,
      'time': {'created': now},
      'content': <Map<String, dynamic>>[],
      'tokens': _tokensJson(LlmUsage()),
    };
    session.messages.add(assistant);
    final content = assistant['content'] as List<Map<String, dynamic>>;
    bus.emit('session.step.started', {
      'sessionID': session.id,
      'assistantMessageID': assistantID,
    });
    content.add({'type': 'text', 'text': ''});
    bus.emit('session.text.started', {
      'sessionID': session.id,
      'assistantMessageID': assistantID,
      'ordinal': 0,
    });
    for (var i = 0; i < text.length; i += 24) {
      if (control.cancelled) throw _RunInterrupted();
      final chunk = text.substring(
        i,
        i + 24 > text.length ? text.length : i + 24,
      );
      content.first['text'] = '${content.first['text']}$chunk';
      bus.emit('session.text.delta', {
        'sessionID': session.id,
        'assistantMessageID': assistantID,
        'ordinal': 0,
        'delta': chunk,
      });
      await Future<void>.delayed(const Duration(milliseconds: 8));
    }
    bus.emit('session.text.ended', {
      'sessionID': session.id,
      'assistantMessageID': assistantID,
      'ordinal': 0,
      'text': text,
    });
    assistant['finish'] = 'stop';
    assistant['time'] = {...asMap(assistant['time']), 'completed': nowMs()};
    await store.save();
    bus.emit('session.step.ended', {
      'sessionID': session.id,
      'assistantMessageID': assistantID,
    });
  }
}
