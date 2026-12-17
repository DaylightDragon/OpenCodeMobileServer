import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import 'notebook_kernel.dart';

/// Pyodide-backed kernel running in a hidden, sandboxed WebView managed by the
/// Android host (`opencode_mobile_server/pyodide` method channel).
///
/// Python code only sees Pyodide's virtual filesystem; the WebView has no
/// JavaScript bridge back into the app and no file/content URL access.
/// Network access remains available for micropip and (by design) user code.
class PyodideKernel implements NotebookKernel {
  static const MethodChannel _channel = MethodChannel(
    'opencode_mobile_server/pyodide',
  );
  static bool _handlerInstalled = false;
  static void Function(Map<String, dynamic> event)? _activeHandler;

  static void _ensureHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'event') {
        final raw = call.arguments;
        final encoded = raw is Map ? raw['json'] as String? : null;
        if (encoded == null) return null;
        try {
          final decoded = jsonDecode(encoded);
          if (decoded is Map) {
            _activeHandler?.call(decoded.cast<String, dynamic>());
          }
        } catch (_) {}
      }
      return null;
    });
  }

  void Function(Map<String, dynamic>)? _eventCallback;
  Completer<void>? _ready;
  late final void Function(Map<String, dynamic>) _route;

  PyodideKernel() {
    _route = (event) {
      final type = event['type'];
      if (type == 'ready') {
        if (_ready != null && !_ready!.isCompleted) _ready!.complete();
      } else if (type == 'fatal') {
        if (_ready != null && !_ready!.isCompleted) {
          _ready!.completeError(
            StateError('${event['error'] ?? 'Pyodide failed to start'}'),
          );
        }
      }
      _eventCallback?.call(event);
    };
  }

  @override
  Future<void> start({
    required void Function(Map<String, dynamic> event) onEvent,
  }) async {
    _ensureHandler();
    _eventCallback = onEvent;
    _activeHandler = _route;
    _ready = Completer<void>();
    final readyFuture = _ready!.future.timeout(
      const Duration(seconds: 90),
      onTimeout: () => throw TimeoutException('Pyodide startup timed out'),
    );
    try {
      await _channel.invokeMethod<void>('start');
    } catch (error) {
      _activeHandler = null;
      throw StateError('Не удалось запустить Python-ядро: $error');
    }
    try {
      // First boot downloads Pyodide assets, which may take a while.
      await readyFuture;
    } on TimeoutException {
      _activeHandler = null;
      try {
        await _channel.invokeMethod<void>('reset');
      } catch (_) {}
      throw StateError(
        'Pyodide не запустился за 90 с (нужна сеть для загрузки Pyodide при первом запуске)',
      );
    } catch (error) {
      _activeHandler = null;
      try {
        await _channel.invokeMethod<void>('reset');
      } catch (_) {}
      throw StateError('$error');
    }
  }

  @override
  Future<void> execute(String id, String code) async {
    await _channel.invokeMethod<void>('execute', {'id': id, 'code': code});
  }

  @override
  Future<void> install(String id, List<String> packages) async {
    await _channel.invokeMethod<void>('install', {
      'id': id,
      'packages': packages,
    });
  }

  @override
  Future<void> reset() async {
    _ready = null;
    _eventCallback = null;
    if (identical(_activeHandler, _route)) _activeHandler = null;
    try {
      await _channel.invokeMethod<void>('reset');
    } on MissingPluginException {
      // Host-only tests never instantiate this kernel.
    }
  }

  @override
  Future<void> dispose() => reset();
}
