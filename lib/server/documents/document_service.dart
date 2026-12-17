import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import '../file_scope.dart';
import '../util.dart';
import 'document_editor.dart';
import 'document_text.dart';
import 'extractors.dart';
import 'text_decoder.dart';
import 'zip_support.dart';

const _extractorVersion = 1;
const _extractionTimeout = Duration(seconds: 30);
const _editTimeout = Duration(seconds: 20);

void _extractIsolateEntry(List<Object?> args) {
  final reply = args[0] as SendPort;
  final name = args[1] as String;
  final bytes = args[2] as Uint8List;
  final maxChars = args[3] as int;
  final maxPages = args[4] as int;
  try {
    final doc = extractDocumentSync(
      name,
      bytes,
      limits: ExtractionLimits(maxChars: maxChars, maxPages: maxPages),
    );
    reply.send({'ok': true, 'doc': doc.toJson()});
  } catch (error) {
    reply.send({'ok': false, 'error': error.toString()});
  }
}

void _editIsolateEntry(List<Object?> args) {
  final reply = args[0] as SendPort;
  final name = args[1] as String;
  final bytes = args[2] as Uint8List;
  final oldString = args[3] as String;
  final newString = args[4] as String;
  final replaceAll = args[5] as bool;
  try {
    final result = editDocumentSync(
      name,
      bytes,
      oldString,
      newString,
      replaceAll: replaceAll,
    );
    reply.send({
      'ok': true,
      'bytes': result.bytes,
      'count': result.count,
      'format': result.format,
    });
  } catch (error) {
    reply.send({'ok': false, 'error': error.toString()});
  }
}

class DocumentService {
  DocumentService({
    required this.tmpDir,
    required this.fs,
    this.limits = defaultExtractionLimits,
  });

  final String tmpDir;
  final ScopedFileSystem fs;
  final ExtractionLimits limits;

  String get cacheDir => '$tmpDir/doc_cache';

  Future<void> cleanupCache() async {
    try {
      final dir = Directory(cacheDir);
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    } catch (_) {}
  }

  Future<void> clearCache() => cleanupCache();

  Future<void> invalidate(String path) async {
    try {
      final file = File('$cacheDir/${_cacheKey(path)}.json');
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  String _cacheKey(String path) {
    var hash = 0xcbf29ce484222325;
    for (final byte in utf8.encode(path)) {
      hash ^= byte;
      hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
    }
    return hash.toRadixString(16).padLeft(16, '0');
  }

  Future<ExtractedDocument> load(ScopedTarget target) async {
    final size = await target.store.size(target.path);
    if (size > limits.maxZipTotalBytes) {
      throw DocumentExtractionException('File is too large ($size bytes).');
    }
    final bytes = Uint8List.fromList(await target.store.readBytes(target.path));
    final name = target.path.split('/').last;
    final isContainer =
        startsWithBytes(bytes, const [0x25, 0x50, 0x44, 0x46, 0x2D]) ||
        startsWithBytes(bytes, const [0x50, 0x4B]);
    if (!isContainer) {
      return extractDocumentSync(name, bytes, limits: limits);
    }
    final modified = await target.store.modified(target.path);
    final mtime = modified?.millisecondsSinceEpoch ?? 0;
    final cachePath = '$cacheDir/${_cacheKey(target.path)}.json';
    try {
      final cacheFile = File(cachePath);
      if (await cacheFile.exists()) {
        final envelope = jsonDecode(await cacheFile.readAsString());
        if (envelope is Map &&
            envelope['path'] == target.path &&
            envelope['size'] == size &&
            envelope['mtime'] == mtime &&
            envelope['version'] == _extractorVersion &&
            envelope['doc'] is Map) {
          return ExtractedDocument.fromJson(
            Map<String, dynamic>.from(envelope['doc'] as Map),
          );
        }
      }
    } catch (_) {
      // Ignore a corrupt cache entry and re-extract.
    }
    final doc = await _extractInIsolate(name, bytes);
    try {
      await Directory(cacheDir).create(recursive: true);
      await atomicWriteString(
        File(cachePath),
        jsonEncode({
          'path': target.path,
          'size': size,
          'mtime': mtime,
          'version': _extractorVersion,
          'doc': doc.toJson(),
        }),
      );
    } catch (_) {
      // Caching is best-effort.
    }
    return doc;
  }

  Future<ExtractedDocument> _extractInIsolate(
    String name,
    Uint8List bytes,
  ) async {
    final receive = ReceivePort();
    final errors = ReceivePort();
    Isolate? isolate;
    try {
      isolate = await Isolate.spawn(_extractIsolateEntry, [
        receive.sendPort,
        name,
        bytes,
        limits.maxChars,
        limits.maxPages,
      ], onError: errors.sendPort);
      final message = await _firstMessage(
        receive,
        errors,
      ).timeout(_extractionTimeout);
      if (message is Map && message['ok'] == true) {
        return ExtractedDocument.fromJson(
          Map<String, dynamic>.from(message['doc'] as Map),
        );
      }
      final error = message is Map ? message['error'] : message.toString();
      throw DocumentExtractionException('Could not extract $name: $error');
    } on TimeoutException {
      isolate?.kill(priority: Isolate.immediate);
      throw DocumentExtractionException(
        'Document extraction timed out after ${_extractionTimeout.inSeconds} seconds.',
      );
    } finally {
      isolate?.kill(priority: Isolate.immediate);
      receive.close();
      errors.close();
    }
  }

  Future<Object?> _firstMessage(ReceivePort receive, ReceivePort errors) {
    final completer = Completer<Object?>();
    final sub1 = receive.listen((message) {
      if (!completer.isCompleted) completer.complete(message);
    });
    final sub2 = errors.listen((message) {
      if (!completer.isCompleted) {
        completer.complete({
          'ok': false,
          'error': message is List && message.isNotEmpty
              ? message.first.toString()
              : message.toString(),
        });
      }
    });
    return completer.future.whenComplete(() {
      sub1.cancel();
      sub2.cancel();
    });
  }

  Future<DocumentEditResult?> editIfDocument(
    ScopedTarget target,
    String oldString,
    String newString, {
    required bool replaceAll,
  }) async {
    final size = await target.store.size(target.path);
    if (size > limits.maxZipTotalBytes) {
      throw DocumentEditException('File is too large ($size bytes).');
    }
    final bytes = Uint8List.fromList(await target.store.readBytes(target.path));
    if (!isEditableDocumentBytes(bytes)) return null;
    final name = target.path.split('/').last;
    final result = await _editInIsolate(
      name,
      bytes,
      oldString,
      newString,
      replaceAll: replaceAll,
    );
    await target.store.writeBytes(target.path, result.bytes);
    await invalidate(target.path);
    return result;
  }

  Future<DocumentEditResult> _editInIsolate(
    String name,
    Uint8List bytes,
    String oldString,
    String newString, {
    required bool replaceAll,
  }) async {
    final receive = ReceivePort();
    final errors = ReceivePort();
    Isolate? isolate;
    try {
      isolate = await Isolate.spawn(_editIsolateEntry, [
        receive.sendPort,
        name,
        bytes,
        oldString,
        newString,
        replaceAll,
      ], onError: errors.sendPort);
      final message = await _firstMessage(
        receive,
        errors,
      ).timeout(_editTimeout);
      if (message is Map && message['ok'] == true) {
        return DocumentEditResult(
          bytes: message['bytes'] as Uint8List,
          count: (message['count'] as num?)?.toInt() ?? 0,
          format: (message['format'] ?? '').toString(),
        );
      }
      final error = message is Map ? message['error'] : message.toString();
      throw DocumentEditException('$error');
    } on TimeoutException {
      isolate?.kill(priority: Isolate.immediate);
      throw DocumentEditException(
        'Document editing timed out after ${_editTimeout.inSeconds} seconds.',
      );
    } finally {
      isolate?.kill(priority: Isolate.immediate);
      receive.close();
      errors.close();
    }
  }
}
