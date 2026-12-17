import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import 'text_decoder.dart';

class DocumentExtractionException implements Exception {
  DocumentExtractionException(this.message);
  final String message;
  @override
  String toString() => message;
}

class ExtractionLimits {
  const ExtractionLimits({
    this.maxChars = 2000000,
    this.maxPages = 1000,
    this.maxArchiveEntries = 4096,
    this.maxZipEntryBytes = 25 * 1024 * 1024,
    this.maxZipTotalBytes = 64 * 1024 * 1024,
    this.maxXmlChars = 8 * 1024 * 1024,
  });

  final int maxChars;
  final int maxPages;
  final int maxArchiveEntries;
  final int maxZipEntryBytes;
  final int maxZipTotalBytes;
  final int maxXmlChars;
}

const defaultExtractionLimits = ExtractionLimits();

/// Validates the central directory before [ZipDecoder] reads entries. The
/// decoder eagerly reads symlink payloads while building the [Archive], before
/// the checks below can reject them, so a crafted symlink entry could expand
/// far beyond the entry limits. [ZipDirectory.headers] reads only metadata.
void _checkZipDirectoryBeforeDecode(
  Uint8List bytes,
  ExtractionLimits limits,
) {
  final directory = ZipDirectory();
  final stream = InputMemoryStream(bytes);
  var entries = 0;
  var total = 0;
  try {
    for (final header in directory.headers(stream, files: false, verify: true)) {
      entries++;
      if (entries > limits.maxArchiveEntries) {
        throw DocumentExtractionException(
          'ZIP container has too many entries ($entries).',
        );
      }
      final unixHost = (header.versionMadeBy >> 8) == 3;
      final entryMode = header.externalFileAttributes >> 16;
      final fileType = entryMode & 0xf000;
      if (unixHost && fileType == 0xa000) {
        throw DocumentExtractionException(
          'ZIP symlinks/hardlinks are not supported.',
        );
      }
      final size = header.uncompressedSize;
      if (size < 0 || size > limits.maxZipEntryBytes) {
        throw DocumentExtractionException(
          'ZIP entry "${_safeNameForMessage(header.filename)}" is too large ($size bytes).',
        );
      }
      total += size;
      if (total > limits.maxZipTotalBytes) {
        throw DocumentExtractionException(
          'ZIP uncompressed contents exceed ${limits.maxZipTotalBytes} bytes.',
        );
      }
    }
  } on DocumentExtractionException {
    rethrow;
  } on ArchivePasswordException {
    throw DocumentExtractionException(
      'Encrypted ZIP containers are not supported.',
    );
  } on ArchiveException catch (error) {
    throw DocumentExtractionException(
      'Damaged ZIP container: ${error.message}',
    );
  } catch (error) {
    throw DocumentExtractionException('Could not read ZIP container: $error');
  }
}

Archive decodeZipChecked(
  Uint8List bytes, {
  ExtractionLimits limits = defaultExtractionLimits,
}) {
  if (bytes.length > limits.maxZipTotalBytes) {
    throw DocumentExtractionException(
      'ZIP container is too large (${bytes.length} bytes).',
    );
  }
  _checkZipDirectoryBeforeDecode(bytes, limits);
  final Archive archive;
  try {
    archive = ZipDecoder().decodeBytes(bytes, throwOnError: true);
  } on ArchivePasswordException {
    throw DocumentExtractionException(
      'Encrypted ZIP containers are not supported.',
    );
  } on ArchiveException catch (error) {
    throw DocumentExtractionException(
      'Damaged ZIP container: ${error.message}',
    );
  } catch (error) {
    throw DocumentExtractionException('Could not read ZIP container: $error');
  }
  if (archive.length > limits.maxArchiveEntries) {
    throw DocumentExtractionException(
      'ZIP container has too many entries (${archive.length}).',
    );
  }
  var total = 0;
  for (final file in archive) {
    if (file.isSymbolicLink || file.isHardLink) {
      throw DocumentExtractionException(
        'ZIP symlinks/hardlinks are not supported.',
      );
    }
    if (file.size < 0 || file.size > limits.maxZipEntryBytes) {
      throw DocumentExtractionException(
        'ZIP entry "${_safeNameForMessage(file.name)}" is too large (${file.size} bytes).',
      );
    }
    total += file.size;
    if (total > limits.maxZipTotalBytes) {
      throw DocumentExtractionException(
        'ZIP uncompressed contents exceed ${limits.maxZipTotalBytes} bytes.',
      );
    }
  }
  return archive;
}

ArchiveFile? findZipEntry(Archive archive, String name) => archive.find(name);

Uint8List readZipEntryChecked(
  ArchiveFile file, {
  ExtractionLimits limits = defaultExtractionLimits,
}) {
  if (file.size > limits.maxZipEntryBytes) {
    throw DocumentExtractionException(
      'ZIP entry "${_safeNameForMessage(file.name)}" is too large.',
    );
  }
  final Uint8List? bytes;
  try {
    bytes = file.readBytes();
  } on ArchiveLimitException catch (error) {
    throw DocumentExtractionException(
      'ZIP entry "${_safeNameForMessage(file.name)}": ${error.message}',
    );
  } on ArchiveException catch (error) {
    throw DocumentExtractionException(
      'Damaged ZIP entry "${_safeNameForMessage(file.name)}": ${error.message}',
    );
  }
  if (bytes == null) {
    throw DocumentExtractionException(
      'Missing content in ZIP entry "${_safeNameForMessage(file.name)}".',
    );
  }
  if (bytes.length > limits.maxZipEntryBytes) {
    throw DocumentExtractionException(
      'ZIP entry "${_safeNameForMessage(file.name)}" expands too large (${bytes.length} bytes).',
    );
  }
  return bytes;
}

String readZipTextChecked(
  Archive archive,
  String name, {
  ExtractionLimits limits = defaultExtractionLimits,
}) {
  final entry = findZipEntry(archive, name);
  if (entry == null) {
    throw DocumentExtractionException(
      'Missing expected file "$name" inside the document.',
    );
  }
  final bytes = readZipEntryChecked(entry, limits: limits);
  return _decodeXmlBytes(bytes, name, maxChars: limits.maxXmlChars);
}

String _decodeXmlBytes(Uint8List bytes, String name, {required int maxChars}) {
  String text;
  try {
    if (startsWithBytes(bytes, const [0xEF, 0xBB, 0xBF])) {
      text = utf8.decode(bytes.sublist(3), allowMalformed: false);
    } else if (startsWithBytes(bytes, const [0xFF, 0xFE])) {
      text = decodeTextBytes(bytes).text;
    } else if (startsWithBytes(bytes, const [0xFE, 0xFF])) {
      text = decodeTextBytes(bytes).text;
    } else {
      text = utf8.decode(bytes, allowMalformed: false);
    }
  } on FormatException {
    text = decodeTextBytes(bytes).text;
  }
  if (text.length > maxChars) {
    throw DocumentExtractionException(
      'XML part "$name" is too large (${text.length} chars).',
    );
  }
  if (RegExp(r'<!\s*(DOCTYPE|ENTITY)', caseSensitive: false).hasMatch(text)) {
    throw DocumentExtractionException(
      'XML DTD/entity declarations are not allowed in "$name".',
    );
  }
  return text;
}

/// Rebuilds the ZIP container, substituting the approved modified XML parts
/// and copying all other entries byte-for-byte.
Uint8List rebuildZipWithReplacements(
  Uint8List source,
  Map<String, Uint8List> replacements, {
  ExtractionLimits limits = defaultExtractionLimits,
}) {
  final archive = decodeZipChecked(source, limits: limits);
  final out = Archive();
  for (final file in archive) {
    if (replacements.containsKey(file.name)) {
      final bytes = replacements[file.name]!;
      out.add(ArchiveFile.bytes(file.name, bytes));
    } else if (file.isDirectory) {
      out.add(ArchiveFile.directory(file.name));
    } else {
      final bytes = readZipEntryChecked(file, limits: limits);
      out.add(ArchiveFile.bytes(file.name, bytes));
    }
  }
  final encoded = ZipEncoder().encodeBytes(out);
  if (encoded.length > limits.maxZipTotalBytes) {
    throw DocumentExtractionException('Edited document is too large.');
  }
  return encoded;
}

String _safeNameForMessage(String name) {
  final flat = name.replaceAll(RegExp(r'[\x00-\x1f]'), '?');
  return flat.length > 120 ? '${flat.substring(0, 120)}…' : flat;
}
