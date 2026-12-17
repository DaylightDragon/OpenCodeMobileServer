import 'dart:typed_data';

import 'package:archive/archive.dart';

import '../documents/text_decoder.dart';
import '../documents/zip_support.dart';
import '../file_scope.dart';
import '../util.dart';
import 'tool.dart';

class ArchiveToolException implements Exception {
  ArchiveToolException(this.message);
  final String message;
  @override
  String toString() => message;
}

const _maxArchiveInput = 50 * 1024 * 1024;
const _maxEntryBytes = 25 * 1024 * 1024;
const _maxTotalBytes = 64 * 1024 * 1024;
const _maxEntries = 2000;
const _maxListChars = 12000;
const _maxListEntries = 500;

final _archiveZipLimits = ExtractionLimits(
  maxArchiveEntries: _maxEntries,
  maxZipEntryBytes: _maxEntryBytes,
  maxZipTotalBytes: _maxTotalBytes,
  maxXmlChars: 1,
);

class ArchiveTools implements Tool {
  ArchiveTools(this.ctx);
  final ToolContext ctx;

  ScopedTarget _locate(String rawPath, {bool primaryOnly = false}) =>
      ctx.fs.locate(rawPath, primaryOnly: primaryOnly);

  String _rel(ScopedTarget target) => ctx.fs.rel(target);

  ScopedTarget _locateSource(String rawPath) {
    final trimmed = rawPath.trim();
    return trimmed.startsWith('/')
        ? _locate(trimmed, primaryOnly: false)
        : _locate(trimmed, primaryOnly: true);
  }

  @override
  Map<String, dynamic> definition() => {
    'type': 'function',
    'function': {
      'name': 'archive',
      'description': 'Work with archives safely inside the workspace. action=list shows entries; action=extract extracts a ZIP/TAR/GZIP archive into a new workspace folder; action=create packs a workspace file/folder into a ZIP or TAR.GZ. Extraction refuses path traversal, symlinks, overwrites and excessive size/entry counts.',
      'parameters': {
        'type': 'object',
        'properties': {
          'action': {
            'type': 'string',
            'enum': ['list', 'extract', 'create'],
            'description': 'Operation to perform',
          },
          'path': {
            'type': 'string',
            'description': 'Archive path for list/extract (workspace-relative or absolute inside workspace/tmp)',
          },
          'from': {
            'type': 'string',
            'description': 'Workspace file or folder to pack for action=create',
          },
          'to': {
            'type': 'string',
            'description': 'Destination archive path for create, or new folder path for extract',
          },
          'format': {
            'type': 'string',
            'enum': ['zip', 'tar.gz'],
            'description': 'Archive format for create (default zip)',
          },
        },
        'required': ['action'],
      },
    },
  };

  @override
  Future<ToolResult> execute(Map<String, dynamic> args) async {
    try {
      final action = (asString(args['action']) ?? '').trim().toLowerCase();
      switch (action) {
        case 'list':
          return await _list(args);
        case 'extract':
          return await _extract(args);
        case 'create':
          return await _create(args);
        default:
          return ToolResult(
            'Unknown archive action "$action" (use list, extract or create).',
            isError: true,
          );
      }
    } catch (error) {
      return ToolResult('$error', isError: true);
    }
  }

  Future<ToolResult> _list(Map<String, dynamic> args) async {
    final source = _locateSource(asString(args['path']) ?? '');
    if (!await source.store.exists(source.path) ||
        await source.store.isDirectory(source.path)) {
      return ToolResult('Archive not found: ${_rel(source)}', isError: true);
    }
    final size = await source.store.size(source.path);
    if (size > _maxArchiveInput) {
      return ToolResult('Archive is too large ($size bytes).', isError: true);
    }
    final bytes = Uint8List.fromList(await source.store.readBytes(source.path));
    final decoded = _decodeArchive(bytes, source.path);
    final entries = decoded.archive.files;
    if (entries.length > _maxEntries) {
      return ToolResult(
        'Archive has too many entries (${entries.length} > $_maxEntries).',
        isError: true,
      );
    }
    final out = StringBuffer();
    var shown = 0;
    var omitted = 0;
    for (final entry in entries) {
      if (shown >= _maxListEntries || out.length >= _maxListChars) {
        omitted++;
        continue;
      }
      final name = entry.name.replaceAll(RegExp(r'[\x00-\x1f]'), '?');
      final kind = entry.isDirectory || name.endsWith('/') ? '/' : '';
      final line = '$name$kind (${entry.size} bytes)\n';
      if (out.length + line.length > _maxListChars) {
        omitted++;
        continue;
      }
      out.write(line);
      shown++;
    }
    if (omitted > 0) out.writeln('… ($omitted more entries)');
    final text = out.toString().trimRight();
    return ToolResult(
      '${_rel(source)} (${decoded.format}, ${entries.length} entries)\n${text.isEmpty ? '(empty archive)' : text}',
    );
  }

  Future<ToolResult> _extract(Map<String, dynamic> args) async {
    final source = _locateSource(asString(args['path']) ?? '');
    final rawTo = asString(args['to']) ?? '';
    if (rawTo.trim().isEmpty) {
      return ToolResult(
        '"to" destination folder is required for extract.',
        isError: true,
      );
    }
    final dest = _locate(rawTo, primaryOnly: true);
    if (ctx.fs.hiddenRelative(_rel(dest))) {
      return ToolResult(
        'Destination cannot be inside a hidden folder',
        isError: true,
      );
    }
    if (!await source.store.exists(source.path) ||
        await source.store.isDirectory(source.path)) {
      return ToolResult('Archive not found: ${_rel(source)}', isError: true);
    }
    if (await dest.store.exists(dest.path)) {
      return ToolResult(
        'Destination already exists: ${_rel(dest)} (choose a new folder)',
        isError: true,
      );
    }
    final size = await source.store.size(source.path);
    if (size > _maxArchiveInput) {
      return ToolResult('Archive is too large ($size bytes).', isError: true);
    }
    final bytes = Uint8List.fromList(await source.store.readBytes(source.path));

    final decoded = _decodeArchive(bytes, source.path);
    final archive = decoded.archive;
    if (archive.files.length > _maxEntries) {
      return ToolResult(
        'Archive has too many entries (${archive.files.length} > $_maxEntries).',
        isError: true,
      );
    }

    // Validate the whole archive before creating the destination.
    final planned = <({String name, bool dir})>[];
    final seen = <String>{};
    var skippedHidden = 0;
    var declaredTotal = 0;
    for (final entry in archive.files) {
      if (entry.isSymbolicLink || entry.isHardLink) {
        return ToolResult(
          'Archive contains a symlink/hardlink (${entry.name}); refusing to extract.',
          isError: true,
        );
      }
      final isDir = entry.isDirectory || entry.name.endsWith('/');
      final normalized = _safeEntryName(entry.name, isDirectory: isDir);
      if (normalized == null) {
        return ToolResult(
          'Archive contains an unsafe path: ${_displayName(entry.name)}',
          isError: true,
        );
      }
      if (normalized.isEmpty) continue;
      if (normalized
          .split('/')
          .any((part) => part.startsWith('.') && part.isNotEmpty)) {
        skippedHidden++;
        continue;
      }
      if (isDir) {
        if (!seen.add('d:$normalized')) continue;
        planned.add((name: normalized, dir: true));
        continue;
      }
      declaredTotal += entry.size;
      if (entry.size < 0 || entry.size > _maxEntryBytes) {
        return ToolResult(
          'Archive entry "${_displayName(entry.name)}" is too large (${entry.size} bytes).',
          isError: true,
        );
      }
      if (declaredTotal > _maxTotalBytes) {
        return ToolResult(
          'Archive uncompressed contents exceed $_maxTotalBytes bytes.',
          isError: true,
        );
      }
      if (!seen.add('f:$normalized')) {
        return ToolResult(
          'Archive contains duplicate entry: ${_displayName(entry.name)}',
          isError: true,
        );
      }
      planned.add((name: normalized, dir: false));
    }

    await dest.store.mkdir(dest.path);
    var filesWritten = 0;
    var bytesWritten = 0;
    try {
      final entryByName = <String, ArchiveFile>{};
      for (final entry in archive.files) {
        final isDir = entry.isDirectory || entry.name.endsWith('/');
        final normalized = _safeEntryName(entry.name, isDirectory: isDir);
        if (normalized == null || normalized.isEmpty) continue;
        if (normalized
            .split('/')
            .any((part) => part.startsWith('.') && part.isNotEmpty)) {
          continue;
        }
        entryByName[normalized] = entry;
      }
      for (final item in planned) {
        final targetPath = dest.store.resolveRelative(
          '${_rel(dest)}/${item.name}'.trim(),
        );
        if (item.dir) {
          await dest.store.mkdir(targetPath);
          continue;
        }
        final entry = entryByName[item.name];
        if (entry == null) continue;
        final Uint8List data;
        try {
          data = readZipEntryChecked(entry, limits: _archiveZipLimits);
        } on DocumentExtractionException catch (error) {
          throw ArchiveToolException(error.message);
        } on ArchiveLimitException catch (error) {
          throw ArchiveToolException(error.message);
        } on ArchiveException catch (error) {
          throw ArchiveToolException(
            'Damaged archive entry "${item.name}": ${error.message}',
          );
        }
        if (data.length > _maxEntryBytes) {
          throw ArchiveToolException(
            'Archive entry "${item.name}" expands too large (${data.length} bytes).',
          );
        }
        bytesWritten += data.length;
        if (bytesWritten > _maxTotalBytes) {
          throw ArchiveToolException(
            'Archive would extract more than $_maxTotalBytes bytes.',
          );
        }
        await dest.store.writeBytes(targetPath, data);
        filesWritten++;
      }
    } catch (error) {
      try {
        await dest.store.remove(dest.path);
      } catch (_) {}
      return ToolResult(
        error is ArchiveToolException ? error.message : '$error',
        isError: true,
      );
    }
    final skipped = skippedHidden > 0
        ? ', skipped $skippedHidden hidden entries'
        : '';
    return ToolResult(
      'Extracted $filesWritten file(s) ($bytesWritten bytes) from ${_rel(source)} to ${_rel(dest)}$skipped',
    );
  }

  Future<ToolResult> _create(Map<String, dynamic> args) async {
    final rawFrom = asString(args['from']) ?? '';
    final rawTo = asString(args['to']) ?? '';
    if (rawFrom.trim().isEmpty || rawTo.trim().isEmpty) {
      return ToolResult(
        '"from" and "to" are required for create.',
        isError: true,
      );
    }
    final source = _locate(rawFrom, primaryOnly: true);
    final dest = _locate(rawTo, primaryOnly: true);
    if (ctx.fs.hiddenRelative(_rel(source)) ||
        ctx.fs.hiddenRelative(_rel(dest))) {
      return ToolResult(
        'Source and destination cannot be inside a hidden folder',
        isError: true,
      );
    }
    if (!await source.store.exists(source.path)) {
      return ToolResult('Source not found: ${_rel(source)}', isError: true);
    }
    if (await dest.store.exists(dest.path)) {
      return ToolResult(
        'Destination already exists: ${_rel(dest)}',
        isError: true,
      );
    }
    if (source.path == ctx.fs.workspaceStore.resolveRelative('')) {
      return ToolResult(
        'Cannot archive the workspace root; choose a file or folder.',
        isError: true,
      );
    }
    var format = (asString(args['format']) ?? '').trim().toLowerCase();
    if (format.isEmpty) {
      final lower = _rel(dest).toLowerCase();
      format = lower.endsWith('.tar.gz') || lower.endsWith('.tgz')
          ? 'tar.gz'
          : 'zip';
    }
    if (format != 'zip' && format != 'tar.gz') {
      return ToolResult(
        'Unsupported archive format "$format" (use zip or tar.gz).',
        isError: true,
      );
    }

    final sourceIsDir = await source.store.isDirectory(source.path);
    final entries = <({String name, String path})>[];
    if (sourceIsDir) {
      final files = await source.store.walkFiles(source.path);
      final rootName = _rel(source).split('/').last;
      for (final path in files) {
        final relToSource = path.startsWith('${source.path}/')
            ? path.substring(source.path.length + 1)
            : path.split('/').last;
        final relDisplay = ctx.fs.displayRel(path);
        if (ctx.fs.hiddenRelative(relDisplay) ||
            relToSource.split('/').any((part) => part.startsWith('.'))) {
          continue;
        }
        entries.add((name: '$rootName/$relToSource', path: path));
        if (entries.length > _maxEntries) break;
      }
      if (entries.isEmpty) {
        return ToolResult(
          'Source folder has no visible files to archive.',
          isError: true,
        );
      }
    } else {
      entries.add((name: _rel(source).split('/').last, path: source.path));
    }
    if (entries.length > _maxEntries) {
      return ToolResult(
        'Too many files to archive (limit $_maxEntries).',
        isError: true,
      );
    }
    final archive = Archive();
    var sourceBytes = 0;
    for (final entry in entries) {
      final size = await source.store.size(entry.path);
      if (size > _maxEntryBytes) {
        return ToolResult(
          'File "${entry.name}" is too large to archive ($size bytes).',
          isError: true,
        );
      }
      sourceBytes += size;
      if (sourceBytes > _maxTotalBytes) {
        return ToolResult(
          'Files to archive exceed $_maxTotalBytes bytes.',
          isError: true,
        );
      }
      final bytes = await source.store.readBytes(entry.path);
      archive.add(ArchiveFile.bytes(entry.name, Uint8List.fromList(bytes)));
    }
    final Uint8List encoded;
    try {
      if (format == 'zip') {
        encoded = ZipEncoder().encodeBytes(archive);
      } else {
        final tar = TarEncoder().encodeBytes(archive);
        encoded = GZipEncoder().encodeBytes(tar);
      }
    } catch (error) {
      return ToolResult('Could not create archive: $error', isError: true);
    }
    await dest.store.writeBytes(dest.path, encoded);
    await ctx.documents.invalidate(dest.path);
    return ToolResult(
      'Created ${_rel(dest)} ($format, ${entries.length} file(s), $sourceBytes source bytes, ${encoded.length} archive bytes)',
    );
  }

  _DecodedArchive _decodeArchive(Uint8List bytes, String path) {
    if (startsWithBytes(bytes, const [0x50, 0x4B])) {
      try {
        return _DecodedArchive(
          decodeZipChecked(bytes, limits: _archiveZipLimits),
          'zip',
        );
      } on DocumentExtractionException catch (error) {
        throw ArchiveToolException(error.message);
      }
    }
    if (startsWithBytes(bytes, const [0x1F, 0x8B])) {
      Uint8List inflated;
      try {
        inflated = GZipDecoder().decodeBytes(
          bytes,
          throwOnError: true,
          maxOutputSize: _maxTotalBytes,
        );
      } on ArchiveLimitException catch (error) {
        throw ArchiveToolException(error.message);
      } on ArchiveException catch (error) {
        throw ArchiveToolException('Damaged gzip archive: ${error.message}');
      }
      final lower = path.toLowerCase();
      final isTar =
          looksLikeTar(inflated) ||
          lower.endsWith('.tar.gz') ||
          lower.endsWith('.tgz');
      if (isTar) {
        return _DecodedArchive(_decodeTar(inflated), 'tar.gz');
      }
      final baseName = path.split('/').last;
      final name = baseName.toLowerCase().endsWith('.gz')
          ? baseName.substring(0, baseName.length - 3)
          : '$baseName.out';
      final archive = Archive();
      if (inflated.length > _maxEntryBytes) {
        throw ArchiveToolException(
          'Compressed file expands too large (${inflated.length} bytes).',
        );
      }
      archive.add(ArchiveFile.bytes(name.isEmpty ? 'file' : name, inflated));
      return _DecodedArchive(archive, 'gzip');
    }
    if (looksLikeTar(bytes) || path.toLowerCase().endsWith('.tar')) {
      return _DecodedArchive(_decodeTar(bytes), 'tar');
    }
    throw ArchiveToolException(
      'Unsupported archive format (supported: ZIP, TAR, GZIP/TAR.GZ; RAR/7z are not supported).',
    );
  }

  Archive _decodeTar(Uint8List bytes) {
    if (bytes.length > _maxTotalBytes) {
      throw ArchiveToolException('Tar contents exceed $_maxTotalBytes bytes.');
    }
    try {
      final archive = TarDecoder().decodeBytes(bytes, throwOnError: true);
      if (archive.files.length > _maxEntries) {
        throw ArchiveToolException(
          'Archive has too many entries (${archive.files.length} > $_maxEntries).',
        );
      }
      return archive;
    } on ArchiveToolException {
      rethrow;
    } on ArchiveException catch (error) {
      throw ArchiveToolException('Damaged tar archive: ${error.message}');
    }
  }
}

class _DecodedArchive {
  _DecodedArchive(this.archive, this.format);
  final Archive archive;
  final String format;
}

bool looksLikeTar(Uint8List bytes) {
  if (bytes.length < 263) return false;
  const magic = [0x75, 0x73, 0x74, 0x61, 0x72]; // ustar
  for (var i = 0; i < magic.length; i++) {
    if (bytes[257 + i] != magic[i]) return false;
  }
  return true;
}

String? _safeEntryName(String rawName, {required bool isDirectory}) {
  var name = rawName.replaceAll('\\', '/');
  if (name.contains('\x00')) return null;
  if (name.startsWith('/') || RegExp(r'^[A-Za-z]:').hasMatch(name)) {
    return null;
  }
  if (isDirectory) {
    while (name.endsWith('/')) {
      name = name.substring(0, name.length - 1);
    }
  }
  final parts = <String>[];
  for (final part in name.split('/')) {
    if (part.isEmpty || part == '.') continue;
    if (part == '..') return null;
    parts.add(part);
  }
  return parts.join('/');
}

String _displayName(String name) {
  final clean = name.replaceAll(RegExp(r'[\x00-\x1f]'), '?');
  return clean.length > 120 ? '${clean.substring(0, 120)}…' : clean;
}
