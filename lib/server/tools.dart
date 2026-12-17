import 'package:http/http.dart' as http;

import 'documents/document_service.dart';
import 'file_scope.dart';
import 'file_store.dart';
import 'tools/archive_tools.dart';
import 'tools/fs_tools.dart';
import 'tools/tool.dart';

export 'tools/tool.dart' show ToolResult;

/// File/document tool facade constrained to the app workspace (and the server
/// temp dir for uploads). There is intentionally no shell tool and no access
/// outside the app-private workspace.
class WorkspaceTools {
  WorkspaceTools({
    required this.workspaceDir,
    required this.tmpDir,
    FileStore? workspaceStore,
    http.Client? httpClient,
  }) : workspaceStore =
           workspaceStore ?? LocalFileStore(workspaceDir, label: 'workspace'),
       _http = httpClient ?? http.Client() {
    _tmpStore = LocalFileStore(tmpDir, label: 'uploads');
    fs = ScopedFileSystem(
      workspaceStore: this.workspaceStore,
      tmpStore: _tmpStore,
    );
    documents = DocumentService(tmpDir: tmpDir, fs: fs);
    final context = ToolContext(
      fs: fs,
      tmpDir: tmpDir,
      documents: documents,
      http: _http,
    );
    _fileGroup = FileToolsGroup(context);
    final tools = <Tool>[..._fileGroup.tools, ArchiveTools(context)];
    _tools = {for (final tool in tools) _toolName(tool): tool};
  }

  final String workspaceDir;
  final String tmpDir;
  final FileStore workspaceStore;
  late final FileStore _tmpStore;
  final http.Client _http;
  late final ScopedFileSystem fs;
  late final DocumentService documents;
  late final FileToolsGroup _fileGroup;
  late final Map<String, Tool> _tools;

  List<FileStore> get stores => fs.stores;
  List<String> get roots => fs.roots;

  static const int maxReadChars = ToolLimits.maxReadChars;
  static const int maxToolOutputChars = ToolLimits.maxToolOutputChars;
  static const int maxGrepMatches = ToolLimits.maxGrepMatches;

  static String _toolName(Tool tool) =>
      ((tool.definition()['function'] as Map)['name']).toString();

  List<Map<String, dynamic>> definitions() => [
    for (final tool in _tools.values) tool.definition(),
  ];

  Future<ToolResult> execute(String name, Map<String, dynamic> args) async {
    final tool = _tools[name];
    if (tool == null) return ToolResult('Unknown tool: $name', isError: true);
    try {
      return await tool.execute(args);
    } catch (error) {
      return ToolResult('$error', isError: true);
    }
  }

  Future<ToolResult> softDelete(String rawPath) =>
      _fileGroup.softDelete(rawPath);

  Future<void> cleanupDocumentCache() => documents.cleanupCache();

  // ----- UI-facing helpers for the notes workspace (same FileStore boundary) -----

  List<String> _visibleRelativeFiles(List<String> absolutePaths) {
    final result = <String>[];
    for (final path in absolutePaths) {
      final rel = fs.displayRel(path);
      if (fs.hiddenRelative(rel)) continue;
      result.add(rel);
    }
    result.sort();
    return result;
  }

  Future<List<String>> workspaceFiles() async {
    final root = workspaceStore.resolveRelative('');
    if (!await workspaceStore.exists(root)) return [];
    return _visibleRelativeFiles(await workspaceStore.walkFiles(root));
  }

  Future<List<String>> workspaceTopics() async {
    final root = workspaceStore.resolveRelative('');
    if (!await workspaceStore.exists(root)) return [];
    final entries = await workspaceStore.list(root);
    final topics = entries
        .where((e) => e.isDirectory && !e.name.startsWith('.'))
        .map((e) => e.name)
        .toList();
    topics.sort();
    return topics;
  }

  Future<String> readWorkspaceText(String relativePath) async {
    final target = fs.locate(relativePath, primaryOnly: true);
    return target.store.readText(target.path);
  }

  Future<void> writeWorkspaceText(String relativePath, String content) async {
    final target = fs.locate(relativePath, primaryOnly: true);
    await target.store.writeText(target.path, content);
    await documents.invalidate(target.path);
  }

  Future<void> createWorkspaceTopic(String name) async {
    final cleaned = name.trim();
    if (cleaned.isEmpty ||
        cleaned.contains('/') ||
        cleaned.contains('\\') ||
        cleaned.contains('..') ||
        cleaned.startsWith('.')) {
      throw ArgumentError('Invalid topic name');
    }
    final target = fs.locate(cleaned, primaryOnly: true);
    await target.store.mkdir(target.path);
  }

  Future<void> moveWorkspacePath(String from, String to) async {
    final result = await execute('move', {'from': from, 'to': to});
    if (result.isError) throw StateError(result.output);
  }

  Future<void> createWorkspaceNote(String relativePath, String content) async {
    final target = fs.locate(relativePath, primaryOnly: true);
    await target.store.writeText(target.path, content);
    await documents.invalidate(target.path);
  }

  /// Recursive visible tree: entries {path, name, type: directory|file}.
  Future<List<Map<String, dynamic>>> workspaceTree() async {
    final root = workspaceStore.resolveRelative('');
    if (!await workspaceStore.exists(root)) return [];
    final result = <Map<String, dynamic>>[];

    Future<void> walk(String absDir, String relDir) async {
      final entries = await workspaceStore.list(absDir);
      entries.sort((a, b) {
        if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
      for (final entry in entries) {
        if (entry.name.startsWith('.')) continue;
        final rel = relDir.isEmpty ? entry.name : '$relDir/${entry.name}';
        result.add({
          'path': rel,
          'name': entry.name,
          'type': entry.isDirectory ? 'directory' : 'file',
        });
        if (entry.isDirectory && result.length < 3000) {
          await walk(workspaceStore.resolveRelative(rel), rel);
        }
      }
    }

    await walk(root, '');
    return result;
  }
}
