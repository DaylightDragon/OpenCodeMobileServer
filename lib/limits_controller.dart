import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'limits_meter/config.dart';
import 'limits_meter/tracker.dart';
import 'server/open_code_server.dart';

/// Connects the pure-Dart limits meter port to our server's stored sessions/settings.
class LimitsController extends ChangeNotifier {
  LimitsController({required this.server, required this.dataDir})
    : _tracker = LimitsTracker(dataDir: dataDir, onLog: server.onLog);

  final OpenCodeServer server;
  final String dataDir;
  final LimitsTracker _tracker;

  LimitsSnapshot? snapshot;
  bool refreshing = false;
  String? lastError;
  Timer? _timer;
  bool _disposed = false;

  Future<void> init() async {
    await refresh(forceApi: true, forceModels: true);
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(minutes: 5), (_) {
      unawaited(refresh());
    });
  }

  Future<void> refresh({
    bool forceApi = false,
    bool forceModels = false,
  }) async {
    if (_disposed || refreshing) return;
    refreshing = true;
    notifyListeners();
    try {
      final config = server.settings.limits.copy();
      final snap = await _tracker.refresh(
        config: config,
        apiKey: server.llm.apiKey.trim(),
        records: _collectRecords(),
        forceApi: forceApi,
        forceModels: forceModels,
      );
      if (_disposed) return;
      snapshot = snap;
      lastError = null;
    } catch (error) {
      if (_disposed) return;
      lastError = '$error';
    } finally {
      refreshing = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// Call after saving limits settings: immediate first sync once a device name is set.
  Future<void> applyNewSettings() async {
    _tracker.resetSyncSchedule();
    await refresh(forceApi: false);
  }

  Future<void> updateConfig(LimitsConfig config) async {
    final next = config.copy();
    next.normalize();
    if (next.deviceName.isNotEmpty && next.deviceId.isEmpty) {
      next.deviceId = _newDeviceId();
    }
    await server.settings.updateLimits(next);
    await applyNewSettings();
  }

  List<LimitsUsageRecord> _collectRecords() {
    final records = <LimitsUsageRecord>[];
    for (final session in server.sessions) {
      for (final message in session.messages) {
        if (message['type'] != 'assistant') continue;
        final tokens = message['tokens'];
        if (tokens is! Map) continue;
        final model = message['model'];
        final modelId = model is Map ? model['id']?.toString() : null;
        if (modelId == null || modelId.isEmpty) continue;
        final time = message['time'];
        final timeMap = time is Map ? time : const {};
        final rawTs = timeMap['completed'] ?? timeMap['created'];
        final tsMs = rawTs is num ? rawTs.toInt() : null;
        if (tsMs == null || tsMs <= 0) continue;
        records.add(
          LimitsUsageRecord(
            time: DateTime.fromMillisecondsSinceEpoch(tsMs),
            modelId: modelId,
            tokens: tokens.map((k, v) => MapEntry(k.toString(), v)),
          ),
        );
      }
    }
    return records;
  }

  static String _newDeviceId() {
    final random = Random.secure();
    final bytes = List<int>.generate(6, (_) => random.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    super.dispose();
  }
}
