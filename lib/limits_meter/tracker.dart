/// Mobile adaptation of `opencode_limits_meter/tracker.py`.
///
/// Upstream reads the desktop OpenCode SQLite database (`opencode.db`). On Android our
/// own server records every assistant step in `sessions.json`, so the controller passes
/// those token records in instead. API usage meters, pricing -> monthly % conversion,
/// day boundaries, and the sync protocol mirror the upstream implementation.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'api.dart';
import 'config.dart';
import 'daytime.dart';
import 'pricing.dart';
import 'sync.dart';

const int limitsModelsTtlSec = 24 * 3600;
const int _minApiIntervalSec = 60;
const int _maxSyncDevices = 32;

class LimitsUsageRecord {
  LimitsUsageRecord({
    required this.time,
    required this.modelId,
    required this.tokens,
  });

  final DateTime time;
  final String modelId;
  final Map<String, dynamic> tokens;
}

class MeterInfo {
  MeterInfo({
    required this.key,
    required this.label,
    required this.percent,
    required this.status,
    required this.shareOfMonth,
    this.resetsAt,
  });
  final String key;
  final String label;
  final double percent;
  final String status;
  final double shareOfMonth;
  final DateTime? resetsAt;
}

class HistoryDay {
  HistoryDay(this.day, this.percent);
  final String day;
  final double percent;
}

class SyncDeviceInfo {
  SyncDeviceInfo({
    required this.deviceId,
    required this.name,
    required this.todayPercent,
    this.updated,
    this.isSelf = false,
  });
  final String deviceId;
  final String name;
  final double todayPercent;
  final DateTime? updated;
  final bool isSelf;
}

class LimitsSnapshot {
  LimitsSnapshot({
    required this.now,
    required this.hasApiKey,
    required this.meters,
    this.apiError,
    this.apiUpdated,
    this.todayPercent,
    this.ownTodayPercent,
    required this.dailyBudgetPercent,
    this.budgetFraction,
    this.history = const [],
    this.historyDays = 14,
    this.dayStartHour = 5,
    this.localAvailable = false,
    this.modelsError,
    this.syncEnabled = false,
    this.syncError,
    this.syncUpdated,
    this.syncDevices = const [],
    this.todaySource = 'none',
  });

  final DateTime now;
  final bool hasApiKey;
  final List<MeterInfo> meters;
  final String? apiError;
  final DateTime? apiUpdated;
  final double? todayPercent;
  final double? ownTodayPercent;
  final double dailyBudgetPercent;
  final double? budgetFraction;
  final List<HistoryDay> history;
  final int historyDays;
  final int dayStartHour;
  final bool localAvailable;
  final String? modelsError;
  final bool syncEnabled;
  final String? syncError;
  final DateTime? syncUpdated;
  final List<SyncDeviceInfo> syncDevices;
  final String todaySource;
}

class _SyncView {
  _SyncView(this.history, this.todayPercent, this.devices);
  final List<HistoryDay> history;
  final double todayPercent;
  final List<SyncDeviceInfo> devices;
}

class LimitsTracker {
  LimitsTracker({required this.dataDir, this.onLog});
  final String dataDir;
  final void Function(String line)? onLog;

  List<Map<String, dynamic>>? _modelsMemory;
  DateTime? _modelsFetchedAt;
  DateTime? _lastApiAttempt;
  int _apiBlockUntilMs = 0;
  String _apiBlockReason = '';
  List<MeterInfo> _lastMeters = [];
  DateTime? _lastApiUpdated;
  String _lastApiError = '';
  DateTime? _lastSyncAttempt;
  String? _syncIdentity;
  Map<String, Map<String, dynamic>>? _syncPayloads;
  DateTime? _syncUpdated;
  String? _syncLastError;

  File get _modelsCacheFile => File('$dataDir/limits_models_cache.json');

  void resetSyncSchedule() {
    _lastSyncAttempt = null;
    _syncPayloads = null;
    _syncLastError = null;
    _syncIdentity = null;
  }

  Future<Map<String, Map<String, dynamic>>> _loadModels(
    LimitsConfig config, {
    bool force = false,
  }) async {
    // Separate cache file for the public Go catalog (24h TTL), mirroring upstream.
    final now = DateTime.now();
    if (!force &&
        _modelsMemory != null &&
        _modelsFetchedAt != null &&
        now.difference(_modelsFetchedAt!).inSeconds < limitsModelsTtlSec) {
      return _asModelMap(_modelsMemory!);
    }
    var cached = <Map<String, dynamic>>[];
    var fetchedAtMs = 0;
    try {
      if (await _modelsCacheFile.exists()) {
        final raw = jsonDecode(await _modelsCacheFile.readAsString());
        if (raw is Map) {
          final list = raw['models'];
          if (list is List) {
            cached = list
                .whereType<Map>()
                .map((m) => m.map((k, v) => MapEntry(k.toString(), v)))
                .where((m) => m['id'] is String)
                .toList();
          }
          fetchedAtMs = (raw['fetched_at_ms'] as num?)?.toInt() ?? 0;
        }
      }
    } catch (_) {}
    final stale =
        fetchedAtMs == 0 ||
        now.millisecondsSinceEpoch - fetchedAtMs > limitsModelsTtlSec * 1000;
    if (force || cached.isEmpty || stale) {
      try {
        final fresh = await fetchModels(baseUrl: config.apiBase);
        if (fresh.isNotEmpty) {
          cached = fresh;
          _modelsMemory = fresh;
          _modelsFetchedAt = now;
          try {
            await _modelsCacheFile.parent.create(recursive: true);
            await _modelsCacheFile.writeAsString(
              jsonEncode({
                'fetched_at_ms': now.millisecondsSinceEpoch,
                'models': fresh,
              }),
            );
          } catch (_) {}
        }
      } on ApiError catch (error) {
        onLog?.call('limits: каталог моделей недоступен: ${error.message}');
        if (cached.isEmpty) {
          _lastModelsError = 'каталог моделей недоступен: ${error.message}';
        }
      }
    }
    if (cached.isNotEmpty) {
      _modelsMemory = cached;
      _modelsFetchedAt = DateTime.fromMillisecondsSinceEpoch(
        fetchedAtMs > 0 ? fetchedAtMs : now.millisecondsSinceEpoch,
      );
    }
    return _asModelMap(cached);
  }

  String? _lastModelsError;

  Map<String, Map<String, dynamic>> _asModelMap(
    List<Map<String, dynamic>> models,
  ) {
    final map = <String, Map<String, dynamic>>{};
    for (final m in models) {
      final id = m['id'];
      if (id is String && id.isNotEmpty) map[id] = m;
    }
    return map;
  }

  Future<LimitsSnapshot> refresh({
    required LimitsConfig config,
    required String apiKey,
    required List<LimitsUsageRecord> records,
    bool forceApi = false,
    bool forceModels = false,
  }) async {
    try {
      return await _refresh(
        config: config,
        apiKey: apiKey,
        records: records,
        forceApi: forceApi,
        forceModels: forceModels,
      );
    } catch (error) {
      return LimitsSnapshot(
        now: DateTime.now(),
        hasApiKey: apiKey.trim().isNotEmpty,
        meters: _lastMeters,
        apiError: _lastApiError.isEmpty ? null : _lastApiError,
        apiUpdated: _lastApiUpdated,
        dailyBudgetPercent: config.dailyBudgetPercent,
        historyDays: config.historyDays,
        dayStartHour: config.dayStartHour,
      );
    }
  }

  Future<LimitsSnapshot> _refresh({
    required LimitsConfig config,
    required String apiKey,
    required List<LimitsUsageRecord> records,
    required bool forceApi,
    required bool forceModels,
  }) async {
    final now = DateTime.now();
    final dayHour = config.dayStartHour;
    final today = shiftedDate(now, dayHour);
    final todayKey = dayKey(today);
    final hasKey = apiKey.trim().isNotEmpty;

    _lastModelsError = null;
    final modelMap = await _loadModels(config, force: forceModels);

    // API usage meters (at most one request per 60s unless manually refreshed; respects Retry-After).
    String? apiError;
    var nowMs = now.millisecondsSinceEpoch;
    if (hasKey) {
      if (!forceApi && nowMs < _apiBlockUntilMs) {
        apiError = '$_apiBlockReason; следующий запрос позже';
      } else if (!forceApi &&
          _lastApiAttempt != null &&
          now.difference(_lastApiAttempt!).inSeconds < _minApiIntervalSec) {
        apiError = _lastApiError.isEmpty ? null : _lastApiError;
      } else {
        _lastApiAttempt = now;
        try {
          final usage = await fetchUsage(
            apiKey: apiKey,
            baseUrl: config.apiBase,
          );
          _apiBlockUntilMs = 0;
          _apiBlockReason = '';
          _lastApiError = '';
          _lastApiUpdated = usage.fetchedAt;
          _lastMeters = [
            MeterInfo(
              key: 'rolling',
              label: '5 часов',
              percent: usage.rolling.percent,
              status: usage.rolling.status,
              resetsAt: usage.rolling.resetsAt,
              shareOfMonth: 0.2,
            ),
            MeterInfo(
              key: 'weekly',
              label: 'Неделя',
              percent: usage.weekly.percent,
              status: usage.weekly.status,
              resetsAt: usage.weekly.resetsAt,
              shareOfMonth: 0.5,
            ),
            MeterInfo(
              key: 'monthly',
              label: 'Месяц',
              percent: usage.monthly.percent,
              status: usage.monthly.status,
              resetsAt: usage.monthly.resetsAt,
              shareOfMonth: 1.0,
            ),
          ];
        } on ApiError catch (error) {
          _lastApiError = error.message;
          apiError = error.message;
          if (error.retryAfter != null) {
            final wait = error.retryAfter!.clamp(15.0, 3600.0);
            nowMs = DateTime.now().millisecondsSinceEpoch;
            _apiBlockUntilMs = nowMs + (wait * 1000).round();
            _apiBlockReason = 'пауза после HTTP 429';
          }
        }
      }
    } else {
      _lastApiError = '';
      _lastMeters = [];
      _lastApiUpdated = null;
    }
    final meters = hasKey ? _lastMeters : <MeterInfo>[];

    // Local usage -> % of the model's Go monthly allowance (same pricing rules as upstream).
    final localAvailable = modelMap.isNotEmpty;
    final daysCount = math.max(config.historyDays, syncKeepDays);
    final sinceDay = today.subtract(Duration(days: daysCount - 1));
    final sinceKey = dayKey(sinceDay);
    final ownMap = <String, double>{};
    if (localAvailable) {
      for (final record in records) {
        final model = modelMap[record.modelId];
        if (model == null) continue;
        final ts = record.time.millisecondsSinceEpoch / 1000.0;
        final cost = computeUsage(model, record.tokens, ts, plan: config.plan);
        if (cost.percent <= 0) continue;
        final day = dayKey(shiftedDate(record.time.toLocal(), dayHour));
        if (day.compareTo(sinceKey) < 0 || day.compareTo(todayKey) > 0) {
          continue;
        }
        ownMap[day] = math.min(100.0, (ownMap[day] ?? 0.0) + cost.percent);
      }
    }
    final fullDays = List.generate(
      daysCount,
      (i) => dayKey(sinceDay.add(Duration(days: i))),
    );
    final ownToday = ownMap[todayKey] ?? 0.0;

    // Sync: strictly opt-in. Nothing is sent unless the user entered a device name,
    // and sync URL + token + stable device ID are present.
    final deviceName = config.deviceName.trim();
    final syncConfigured =
        deviceName.isNotEmpty &&
        config.syncUrl.trim().isNotEmpty &&
        config.syncToken.trim().isNotEmpty &&
        config.deviceId.isNotEmpty;
    double? todayPercent;
    String source = 'local';
    var history = fullDays
        .sublist(daysCount - config.historyDays)
        .map((d) => HistoryDay(d, ownMap[d] ?? 0.0))
        .toList();
    List<SyncDeviceInfo> devices = [];
    String? syncError;

    if (localAvailable) {
      todayPercent = ownToday;
    } else {
      todayPercent = null;
      source = 'none';
      history = [];
    }

    if (syncConfigured && localAvailable) {
      final identity =
          '${config.syncUrl.trim()}|${config.deviceId}|$deviceName';
      if (_syncIdentity != identity) {
        _syncIdentity = identity;
        _lastSyncAttempt = null;
      }
      final interval = math.max(config.syncIntervalSec, minSyncIntervalSec);
      final due =
          _lastSyncAttempt == null ||
          DateTime.now().difference(_lastSyncAttempt!).inSeconds >= interval;
      if (due) {
        _lastSyncAttempt = DateTime.now();
        final days = <String, double>{
          for (final day in fullDays.sublist(daysCount - syncKeepDays))
            day: double.parse((ownMap[day] ?? 0.0).toStringAsFixed(6)),
        };
        try {
          final payloads = await syncPushRequest(
            url: config.syncUrl,
            token: config.syncToken,
            payload: {
              'device': config.deviceId,
              'name': deviceName,
              'day_start_hour': dayHour,
              'days': days,
            },
          );
          _syncPayloads = payloads;
          _syncUpdated = DateTime.now();
          _syncLastError = null;
        } on SyncError catch (error) {
          _syncLastError = error.message;
        }
      }
      syncError = _syncLastError;
      if (_syncPayloads != null) {
        final view = _buildSyncView(
          payloads: _syncPayloads!,
          ownId: config.deviceId,
          ownName: deviceName,
          ownMap: ownMap,
          fullDays: fullDays,
          todayKey: todayKey,
          historyDays: config.historyDays,
        );
        history = view.history;
        todayPercent = view.todayPercent;
        devices = view.devices;
        source = 'sync';
        syncError = _syncLastError;
      }
    } else if (deviceName.isNotEmpty &&
        config.syncUrl.trim().isNotEmpty &&
        config.syncToken.trim().isNotEmpty &&
        config.deviceId.isEmpty) {
      syncError = 'не создан id устройства — сохраните настройки ещё раз';
    }

    final budget = config.dailyBudgetPercent;
    final fraction = todayPercent != null && budget > 0
        ? todayPercent / budget
        : null;

    return LimitsSnapshot(
      now: now,
      hasApiKey: hasKey,
      meters: meters,
      apiError: apiError,
      apiUpdated: _lastApiUpdated,
      todayPercent: todayPercent,
      ownTodayPercent: localAvailable ? ownToday : null,
      dailyBudgetPercent: budget,
      budgetFraction: fraction,
      history: history,
      historyDays: config.historyDays,
      dayStartHour: dayHour,
      localAvailable: localAvailable,
      modelsError: localAvailable ? null : _lastModelsError,
      syncEnabled: syncConfigured,
      syncError: syncError,
      syncUpdated: _syncUpdated,
      syncDevices: devices,
      todaySource: source,
    );
  }

  _SyncView _buildSyncView({
    required Map<String, Map<String, dynamic>> payloads,
    required String ownId,
    required String ownName,
    required Map<String, double> ownMap,
    required List<String> fullDays,
    required String todayKey,
    required int historyDays,
  }) {
    final others = <(String, Map<String, dynamic>, Map<String, double>)>[];
    var count = 0;
    for (final entry in payloads.entries) {
      if (count >= _maxSyncDevices) break;
      if (entry.key == ownId) continue;
      final payload = entry.value;
      final days = _parseDeviceDays(payload);
      others.add((entry.key, payload, days));
      count++;
    }
    final combinedHistory = <HistoryDay>[];
    final start = math.max(0, fullDays.length - historyDays);
    for (final day in fullDays.sublist(start)) {
      var total = math.max(0.0, math.min(100.0, ownMap[day] ?? 0.0));
      for (final other in others) {
        total += other.$3[day] ?? 0.0;
      }
      combinedHistory.add(HistoryDay(day, math.min(100.0, total)));
    }
    final ownPayload = payloads[ownId];
    final devices = <SyncDeviceInfo>[
      SyncDeviceInfo(
        deviceId: ownId,
        name: _cleanText(ownPayload?['name'] ?? ownName, ownId),
        todayPercent: math.max(0.0, math.min(100.0, ownMap[todayKey] ?? 0.0)),
        updated: _syncUpdated,
        isSelf: true,
      ),
    ];
    for (final other in others) {
      final payload = other.$2;
      devices.add(
        SyncDeviceInfo(
          deviceId: other.$1,
          name: _cleanText(payload['name'], other.$1),
          todayPercent: other.$3[todayKey] ?? 0.0,
          updated: _safeTimestampMs(payload['updated']),
          isSelf: false,
        ),
      );
    }
    devices.sort((a, b) {
      if (a.isSelf != b.isSelf) return a.isSelf ? -1 : 1;
      final byName = a.name.toLowerCase().compareTo(b.name.toLowerCase());
      return byName != 0 ? byName : a.deviceId.compareTo(b.deviceId);
    });
    var totalToday = 0.0;
    for (final d in devices) {
      totalToday += d.todayPercent;
    }
    return _SyncView(
      combinedHistory,
      math.min(100.0, math.max(0.0, totalToday)),
      devices,
    );
  }

  Map<String, double> _parseDeviceDays(Map<String, dynamic> payload) {
    final result = <String, double>{};
    final raw = payload['days'];
    if (raw is! Map) return result;
    for (final entry in raw.entries) {
      if (result.length >= 64) break;
      final key = entry.key.toString();
      if (key.length != 10 || key[4] != '-' || key[7] != '-') continue;
      final value = entry.value;
      final number = value is num
          ? value.toDouble()
          : double.tryParse(value.toString());
      result[key] = math.min(100.0, math.max(0.0, number ?? 0.0));
    }
    return result;
  }

  String _cleanText(Object? value, String fallback) {
    var text = (value ?? '').toString().replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.length > 80) text = text.substring(0, 80);
    return text.isEmpty ? fallback : text;
  }

  DateTime? _safeTimestampMs(Object? raw) {
    final number = raw is num
        ? raw.toDouble()
        : double.tryParse(raw.toString());
    if (number == null || number <= 946684800000 || number >= 4102444800000) {
      return null;
    }
    return DateTime.fromMillisecondsSinceEpoch(number.round());
  }
}
