import 'dart:convert';
import 'dart:io';
import 'dart:math';

const _alphabet =
    '0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ';

final _random = Random.secure();

String randomId([int length = 24]) {
  final out = StringBuffer();
  for (var i = 0; i < length; i++) {
    out.write(_alphabet[_random.nextInt(_alphabet.length)]);
  }
  return out.toString();
}

String newSessionId() => 'ses_${randomId(24)}';
String newMessageId() => 'msg_${randomId(24)}';
String newPairingCode() => base64Url
    .encode(List<int>.generate(18, (_) => _random.nextInt(256)))
    .replaceAll('=', '');

int nowMs() => DateTime.now().millisecondsSinceEpoch;

class HttpError implements Exception {
  HttpError(this.status, this.tag, this.message);
  final int status;
  final String tag;
  final String message;
  @override
  String toString() => 'HttpError($status $tag: $message)';
}

Map<String, dynamic> asMap(Object? value) {
  if (value is Map<String, dynamic>) return value;
  if (value is Map) return value.cast<String, dynamic>();
  return <String, dynamic>{};
}

List<Map<String, dynamic>> asMapList(Object? value) {
  if (value is List) {
    return value.map((e) => asMap(e)).toList();
  }
  return <Map<String, dynamic>>[];
}

String? asString(Object? value) => value is String ? value : null;

/// Replaces null values recursively so responses omit optional absent fields.
Object? withoutNulls(Object? value) {
  if (value is Map) {
    final out = <String, dynamic>{};
    value.forEach((key, v) {
      if (v == null) return;
      out[key.toString()] = withoutNulls(v);
    });
    return out;
  }
  if (value is List) return value.map(withoutNulls).toList();
  return value;
}

bool isInsideRoot(String candidate, List<String> roots) {
  final normalized = _normalize(candidate);
  for (final root in roots) {
    final r = _normalize(root);
    if (normalized == r ||
        normalized.startsWith('$r${Platform.pathSeparator}')) {
      return true;
    }
  }
  return false;
}

String _normalize(String path) {
  final p = Uri.file(path).normalizePath().toFilePath();
  return p.length > 1 && p.endsWith(Platform.pathSeparator)
      ? p.substring(0, p.length - 1)
      : p;
}

String normalizeFsPath(String path) {
  var p = Uri.file(path).normalizePath().toFilePath();
  if (p.length > 1 && p.endsWith('/')) p = p.substring(0, p.length - 1);
  return p;
}

Future<void> atomicWriteString(File file, String content) async {
  await file.parent.create(recursive: true);
  final tmp = File('${file.path}.tmp');
  await tmp.writeAsString(content, flush: true);
  try {
    await tmp.rename(file.path);
  } on FileSystemException {
    await file.writeAsString(content, flush: true);
    try {
      await tmp.delete();
    } catch (_) {}
  }
}
