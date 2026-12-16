/// Mobile port of `opencode_limits_meter/api.py`.
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

const String limitsMeterUserAgent = 'opencode-mobile-server/1.0 (limits-meter)';
const int _maxApiResponseBytes = 4 * 1024 * 1024;

class ApiError implements Exception {
  ApiError(this.message, {this.status, this.retryAfter});
  final String message;
  final int? status;
  final double? retryAfter;
  @override
  String toString() => message;
}

String _cleanErrorText(Object? text) {
  final runes = text
      .toString()
      .runes
      .where((r) => r >= 0x20 && r != 0x7f)
      .take(200);
  return String.fromCharCodes(runes);
}

class Meter {
  Meter({required this.status, required this.percent, this.resetsAt});
  final String status;
  final double percent;
  final DateTime? resetsAt;
}

class GoUsage {
  GoUsage({
    required this.rolling,
    required this.weekly,
    required this.monthly,
    required this.fetchedAt,
  });
  final Meter rolling;
  final Meter weekly;
  final Meter monthly;
  final DateTime fetchedAt;
}

DateTime? _parseIso(Object? value) {
  if (value is! String || value.isEmpty) return null;
  return DateTime.tryParse(value)?.toUtc();
}

Meter _parseMeter(Object? raw, String name) {
  if (raw is! Map) throw ApiError('В ответе API нет метра «$name»');
  var percent = double.tryParse(raw['percent']?.toString() ?? '') ?? 0;
  if (!percent.isFinite) percent = 0;
  percent = percent.clamp(0.0, 100.0).toDouble();
  var status = raw['status']?.toString() ?? 'ok';
  if (status.isEmpty) status = 'ok';
  return Meter(
    status: _cleanErrorText(status)
        .substring(0, _cleanErrorText(status).length.clamp(0, 32)),
    percent: percent,
    resetsAt: _parseIso(raw['resetsAt']),
  );
}

Future<Map<String, dynamic>> _requestJson(
  http.Client client,
  Uri uri, {
  String? apiKey,
  Duration timeout = const Duration(seconds: 15),
}) async {
  final headers = <String, String>{
    'User-Agent': limitsMeterUserAgent,
    'Accept': 'application/json',
  };
  if (apiKey != null && apiKey.isNotEmpty) {
    headers['Authorization'] = 'Bearer $apiKey';
  }
  http.Response response;
  try {
    response = await client.get(uri, headers: headers).timeout(timeout);
  } on TimeoutException {
    throw ApiError('Таймаут запроса к opencode.ai');
  } catch (error) {
    throw ApiError('Нет соединения с opencode.ai: $error');
  }
  if (response.statusCode < 200 || response.statusCode >= 300) {
    final code = response.statusCode;
    var message = '';
    try {
      final parsed = jsonDecode(response.body);
      final err = parsed is Map ? parsed['error'] : null;
      if (err is Map) {
        message = (err['message'] ?? err['type'] ?? '').toString();
      } else if (err is String) {
        message = err;
      }
    } catch (_) {
      message = response.body.trim();
    }
    message = _cleanErrorText(message);
    String text;
    if (code == 401) {
      text = 'API-ключ недействителен или отсутствует (HTTP 401)';
    } else if (code == 403) {
      text =
          'Ключ не подходит для Go или нет активной подписки (HTTP 403)'
          '${message.isNotEmpty ? ': $message' : ''}';
    } else if (code == 429) {
      text = 'Слишком много запросов (HTTP 429)';
    } else if (code == 503) {
      text = 'Сервис временно недоступен (HTTP 503)';
    } else {
      text = 'HTTP $code${message.isNotEmpty ? ': $message' : ''}';
    }
    double? retryAfter;
    final ra = response.headers['retry-after'];
    if (ra != null) retryAfter = double.tryParse(ra);
    throw ApiError(text, status: code, retryAfter: retryAfter);
  }
  if (response.bodyBytes.length > _maxApiResponseBytes) {
    throw ApiError('Слишком большой ответ API');
  }
  try {
    final parsed = jsonDecode(response.body);
    if (parsed is! Map) throw ApiError('Некорректный ответ API');
    return parsed.map((key, value) => MapEntry(key.toString(), value));
  } catch (error) {
    if (error is ApiError) rethrow;
    throw ApiError('Некорректный ответ API (не JSON)');
  }
}

/// GET /inference/go/v1/usage — rolling (5h), weekly and monthly meters.
Future<GoUsage> fetchUsage({
  required String apiKey,
  String baseUrl = 'https://opencode.ai',
  http.Client? client,
  Duration timeout = const Duration(seconds: 15),
}) async {
  if (apiKey.trim().isEmpty) throw ApiError('API-ключ не задан');
  final ownClient = client == null;
  final httpClient = client ?? http.Client();
  try {
    final base = baseUrl.replaceFirst(RegExp(r'/+$'), '');
    final data = await _requestJson(
      httpClient,
      Uri.parse('$base/inference/go/v1/usage'),
      apiKey: apiKey.trim(),
      timeout: timeout,
    );
    final usage = data['usage'];
    if (usage is! Map) throw ApiError('В ответе API нет поля usage');
    return GoUsage(
      rolling: _parseMeter(usage['rolling'], 'rolling'),
      weekly: _parseMeter(usage['weekly'], 'weekly'),
      monthly: _parseMeter(usage['monthly'], 'monthly'),
      fetchedAt: DateTime.now().toUtc(),
    );
  } finally {
    if (ownClient) httpClient.close();
  }
}

/// GET /inference/go/v1/models — public Go catalog with pricing and monthly limits.
Future<List<Map<String, dynamic>>> fetchModels({
  String baseUrl = 'https://opencode.ai',
  http.Client? client,
  Duration timeout = const Duration(seconds: 15),
}) async {
  final ownClient = client == null;
  final httpClient = client ?? http.Client();
  try {
    final base = baseUrl.replaceFirst(RegExp(r'/+$'), '');
    final data = await _requestJson(
      httpClient,
      Uri.parse('$base/inference/go/v1/models'),
      timeout: timeout,
    );
    final models = data['data'];
    if (models is! List) {
      throw ApiError('В ответе каталога моделей нет поля data');
    }
    return models
        .whereType<Map>()
        .map((m) => m.map((key, value) => MapEntry(key.toString(), value)))
        .where((m) => m['id'] is String)
        .toList();
  } finally {
    if (ownClient) httpClient.close();
  }
}
