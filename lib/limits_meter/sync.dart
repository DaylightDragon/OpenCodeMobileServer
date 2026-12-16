/// Mobile port of `opencode_limits_meter/sync.py`.
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

const int syncKeepDays = 10;
const int minSyncIntervalSec = 600;
const Duration syncTimeout = Duration(seconds: 4);
const int _maxSyncResponseBytes = 512 * 1024;
const int _maxSyncDevices = 32;
final RegExp deviceIdRe = RegExp(r'^[A-Za-z0-9._-]{1,64}$');

class SyncError implements Exception {
  SyncError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Validates the sync URL. HTTPS is mandatory; plain HTTP only for localhost.
void validateSyncUrl(String url) {
  if (url.trim().isEmpty) throw SyncError('URL синка не задан');
  final uri = Uri.tryParse(url.trim());
  final host = uri?.host;
  if (uri == null || host == null || host.isEmpty) {
    throw SyncError('некорректный URL синка');
  }
  if (uri.scheme != 'http' && uri.scheme != 'https') {
    throw SyncError('URL синка должен начинаться с https://');
  }
  if (uri.scheme == 'http' &&
      host != 'localhost' &&
      host != '127.0.0.1' &&
      host != '::1') {
    throw SyncError(
      'URL синка должен использовать https:// (http допустим только для localhost)',
    );
  }
  if (uri.userInfo.isNotEmpty) {
    throw SyncError('URL синка не должен содержать логин/пароль');
  }
}

Map<String, Map<String, dynamic>> _parseSyncResponse(List<int> bytes) {
  if (bytes.length > _maxSyncResponseBytes) {
    throw SyncError('слишком большой ответ сервера синка');
  }
  Object? parsed;
  try {
    parsed = jsonDecode(utf8.decode(bytes, allowMalformed: true));
  } catch (_) {
    throw SyncError('некорректный ответ сервера синка');
  }
  final devices = parsed is Map ? parsed['devices'] : null;
  if (devices is! Map) {
    throw SyncError('в ответе сервера синка нет devices');
  }
  if (devices.length > _maxSyncDevices) {
    throw SyncError('слишком много устройств в ответе сервера синка');
  }
  final result = <String, Map<String, dynamic>>{};
  for (final entry in devices.entries) {
    final id = entry.key.toString();
    if (!deviceIdRe.hasMatch(id)) continue;
    final value = entry.value;
    if (value is Map) {
      result[id] = value.map((k, v) => MapEntry(k.toString(), v));
    }
  }
  return result;
}

Future<Map<String, Map<String, dynamic>>> _syncRequest({
  required String url,
  required String token,
  required http.Client client,
  String method = 'POST',
  Map<String, dynamic>? payload,
  Map<String, String>? query,
  Duration timeout = syncTimeout,
}) async {
  if (url.trim().isEmpty || token.trim().isEmpty) {
    throw SyncError('URL или токен синка не заданы');
  }
  validateSyncUrl(url);
  var uri = Uri.parse(url.trim());
  if (query != null && query.isNotEmpty) {
    uri = uri.replace(queryParameters: {...uri.queryParameters, ...query});
  }
  final request = http.Request(method, uri)
    ..followRedirects = false
    ..headers['User-Agent'] = 'opencode-mobile-server/1.0 (limits-meter)'
    ..headers['Accept'] = 'application/json'
    ..headers['Authorization'] = 'Bearer ${token.trim()}';
  if (method == 'POST') {
    request.headers['Content-Type'] = 'application/json; charset=utf-8';
    request.bodyBytes = utf8.encode(
      jsonEncode(payload ?? const <String, dynamic>{}),
    );
  }
  http.StreamedResponse response;
  try {
    response = await client.send(request).timeout(timeout);
  } on TimeoutException {
    throw SyncError('сервер синка недоступен — раунд пропущен');
  } catch (_) {
    throw SyncError('сервер синка недоступен — раунд пропущен');
  }
  final bytes = await response.stream.toBytes().timeout(timeout);
  final code = response.statusCode;
  if (code >= 300 && code < 400) {
    throw SyncError('сервер синка вернул редирект (HTTP $code)');
  }
  if (code < 200 || code >= 300) {
    String message;
    if (code == 400) {
      message = 'сервер синка отклонил запрос (HTTP 400)';
    } else if (code == 401) {
      message = 'неверный токен синка (HTTP 401)';
    } else if (code == 404) {
      message = 'URL синка не найден (HTTP 404)';
    } else if (code == 405) {
      message = 'сервер синка не поддерживает операцию (HTTP 405) — обновите деплой server/';
    } else if (code == 429) {
      message = 'сервер синка перегружен (HTTP 429)';
    } else if (code == 503) {
      message = 'хранилище синка недоступно (HTTP 503)';
    } else {
      message = 'сервер синка ответил HTTP $code';
    }
    throw SyncError(message);
  }
  return _parseSyncResponse(bytes);
}

/// POST this device's days; returns the full devices map from the server.
/// Closes an internally created client after completion.
Future<Map<String, Map<String, dynamic>>> syncPushRequest({
  required String url,
  required String token,
  required Map<String, dynamic> payload,
  http.Client? client,
  Duration timeout = syncTimeout,
}) async {
  final own = client == null;
  final httpClient = client ?? http.Client();
  try {
    return await _syncRequest(
      url: url,
      token: token,
      client: httpClient,
      method: 'POST',
      payload: payload,
      timeout: timeout,
    );
  } finally {
    if (own) httpClient.close();
  }
}

Future<Map<String, Map<String, dynamic>>> syncList({
  required String url,
  required String token,
  http.Client? client,
  Duration timeout = syncTimeout,
}) async {
  final own = client == null;
  final httpClient = client ?? http.Client();
  try {
    return await _syncRequest(
      url: url,
      token: token,
      client: httpClient,
      method: 'GET',
      timeout: timeout,
    );
  } finally {
    if (own) httpClient.close();
  }
}

Future<Map<String, Map<String, dynamic>>> syncDelete({
  required String url,
  required String token,
  String? deviceId,
  bool clearAll = false,
  http.Client? client,
  Duration timeout = syncTimeout,
}) async {
  Map<String, String> query;
  if (clearAll) {
    query = {'all': '1'};
  } else if (deviceId != null && deviceIdRe.hasMatch(deviceId)) {
    query = {'device': deviceId};
  } else {
    throw SyncError('укажите корректный id устройства или clearAll=true');
  }
  final own = client == null;
  final httpClient = client ?? http.Client();
  try {
    return await _syncRequest(
      url: url,
      token: token,
      client: httpClient,
      method: 'DELETE',
      query: query,
      timeout: timeout,
    );
  } finally {
    if (own) httpClient.close();
  }
}
