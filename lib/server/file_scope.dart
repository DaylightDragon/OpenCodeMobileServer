import 'file_store.dart';
import 'util.dart';

class ScopedTarget {
  ScopedTarget(this.store, this.path);
  final FileStore store;
  final String path;
}

/// Shared path-sandbox boundary for every tool. Paths are resolved against
/// the app-private workspace and the temporary uploads store only.
class ScopedFileSystem {
  ScopedFileSystem({required this.workspaceStore, required this.tmpStore});

  final FileStore workspaceStore;
  final FileStore tmpStore;

  List<FileStore> get stores => [workspaceStore, tmpStore];
  List<String> get roots => stores.map((s) => s.root).toList();

  ScopedTarget locate(String rawPath, {bool primaryOnly = false}) {
    final trimmed = rawPath.trim();
    final primary = workspaceStore;
    final candidate = trimmed.startsWith('/')
        ? normalizeFsPath(trimmed)
        : normalizeFsPath('${primary.root}/$trimmed');
    if (primaryOnly) {
      if (!primary.contains(candidate)) {
        throw ArgumentError('Path is outside the allowed workspace: $rawPath');
      }
      return ScopedTarget(primary, candidate);
    }
    for (final store in stores) {
      if (store.contains(candidate)) return ScopedTarget(store, candidate);
    }
    throw ArgumentError('Path is outside the allowed workspace: $rawPath');
  }

  String rel(ScopedTarget target) => target.store.relative(target.path);

  String displayRel(String path) {
    for (final store in stores) {
      if (store.contains(path)) return store.relative(path);
    }
    return path;
  }

  bool hiddenRelative(String relative) {
    return relative
        .split('/')
        .any(
          (part) =>
              part == '.trash' || (part.startsWith('.') && part.isNotEmpty),
        );
  }
}
