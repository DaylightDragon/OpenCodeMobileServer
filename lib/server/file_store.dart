import 'dart:io';

import 'util.dart';

class FileEntry {
  FileEntry(this.name, {required this.isDirectory});
  final String name;
  final bool isDirectory;
}

/// Storage boundary for the agent workspace and the notes UI.
///
/// Today only [LocalFileStore] exists (app-private directory). A SAF / storage-access
/// backend can be added later as another implementation, without touching tools or the UI:
/// paths are absolute-looking strings rooted at [root], and callers only use this API.
abstract class FileStore {
  String get root;
  String get label;

  bool contains(String path);
  String relative(String path);
  String resolveRelative(String relativePath);

  Future<bool> exists(String path);
  Future<bool> isDirectory(String path);
  Future<int> size(String path);
  Future<DateTime?> modified(String path);
  Future<List<int>> readBytes(String path);
  Future<String> readText(String path);
  Future<void> writeText(
    String path,
    String content, {
    bool createParents = true,
  });
  Future<void> writeBytes(
    String path,
    List<int> bytes, {
    bool createParents = true,
  });
  Future<void> mkdir(String path);
  Future<void> move(String from, String to);
  Future<void> remove(String path);
  Future<List<FileEntry>> list(String directory);
  Future<List<String>> walkFiles(String directory);
}

class LocalFileStore implements FileStore {
  LocalFileStore(String root, {this.label = 'workspace'})
    : root = normalizeFsPath(root);

  @override
  final String root;
  @override
  final String label;

  @override
  bool contains(String path) {
    final norm = normalizeFsPath(path);
    return norm == root || norm.startsWith('$root/');
  }

  @override
  String relative(String path) {
    final norm = normalizeFsPath(path);
    if (norm == root) return '';
    if (norm.startsWith('$root/')) return norm.substring(root.length + 1);
    return norm;
  }

  @override
  String resolveRelative(String relativePath) {
    final trimmed = relativePath.trim();
    if (trimmed.isEmpty || trimmed == '.') return root;
    if (trimmed.startsWith('/')) return normalizeFsPath(trimmed);
    return normalizeFsPath('$root/$trimmed');
  }

  @override
  Future<bool> exists(String path) async {
    return await FileSystemEntity.type(path) != FileSystemEntityType.notFound;
  }

  @override
  Future<bool> isDirectory(String path) async {
    return await FileSystemEntity.isDirectory(path);
  }

  @override
  Future<int> size(String path) async {
    return File(path).length();
  }

  @override
  Future<DateTime?> modified(String path) async {
    try {
      return await File(path).lastModified();
    } catch (_) {
      return null;
    }
  }

  @override
  Future<List<int>> readBytes(String path) => File(path).readAsBytes();

  @override
  Future<String> readText(String path) => File(path).readAsString();

  @override
  Future<void> writeText(
    String path,
    String content, {
    bool createParents = true,
  }) async {
    final file = File(path);
    if (createParents) await file.parent.create(recursive: true);
    await file.writeAsString(content);
  }

  @override
  Future<void> writeBytes(
    String path,
    List<int> bytes, {
    bool createParents = true,
  }) async {
    final file = File(path);
    if (createParents) await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes, flush: true);
  }

  @override
  Future<void> mkdir(String path) => Directory(path).create(recursive: true);

  @override
  Future<void> move(String from, String to) async {
    await Directory(to).parent.create(recursive: true);
    final type = await FileSystemEntity.type(from);
    if (type == FileSystemEntityType.notFound) {
      throw FileSystemException('Not found', from);
    }
    if (type == FileSystemEntityType.directory) {
      await Directory(from).rename(to);
    } else {
      await File(from).rename(to);
    }
  }

  @override
  Future<void> remove(String path) async {
    final type = await FileSystemEntity.type(path);
    if (type == FileSystemEntityType.notFound) return;
    if (type == FileSystemEntityType.directory) {
      await Directory(path).delete(recursive: true);
    } else {
      await File(path).delete();
    }
  }

  @override
  Future<List<FileEntry>> list(String directory) async {
    final dir = Directory(directory);
    if (!await dir.exists()) {
      throw FileSystemException('Directory not found', directory);
    }
    final entries = await dir.list(followLinks: false).toList();
    entries.sort(
      (a, b) => a.path.toLowerCase().compareTo(b.path.toLowerCase()),
    );
    return entries
        .map(
          (entity) => FileEntry(
            entity.path.split('/').last,
            isDirectory: entity is Directory,
          ),
        )
        .toList();
  }

  @override
  Future<List<String>> walkFiles(String directory) async {
    final dir = Directory(directory);
    if (!await dir.exists()) return [];
    final files = <String>[];
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is File) files.add(normalizeFsPath(entity.path));
    }
    files.sort();
    return files;
  }
}
