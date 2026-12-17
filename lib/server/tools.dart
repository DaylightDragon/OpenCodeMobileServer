import 'package:http/http.dart' as http;

import 'documents/document_service.dart';
import 'file_scope.dart';
import 'file_store.dart';
import 'tools/archive_tools.dart';
import 'tools/fs_tools.dart';
import 'tools/tool.dart';
import 'util.dart';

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

  /// Tool groups exposed to the model. `core` is always loaded; others are
  /// enabled per session via the `tool_load` meta-tool.
  static const Map<String, String> toolGroups = {
    'core': 'Workspace files: read, write, edit, list, find, grep, outline, move, delete, copy, mkdir',
    'documents': 'Document text extraction and safe archives (extract, archive)',
    'web': 'Fetch web pages (webfetch)',
    'notebook':
        'Jupyter notebooks (.ipynb): create/read/edit cells, run Python cells in Pyodide, install packages',
  };

  static const Map<String, String> _toolGroup = {
    'read': 'core',
    'write': 'core',
    'edit': 'core',
    'mkdir': 'core',
    'list': 'core',
    'find': 'core',
    'grep': 'core',
    'outline': 'core',
    'move': 'core',
    'delete': 'core',
    'copy': 'core',
    'extract': 'documents',
    'archive': 'documents',
    'webfetch': 'web',
    'notebook_create': 'notebook',
    'notebook_read': 'notebook',
    'notebook_edit': 'notebook',
    'notebook_run': 'notebook',
    'notebook_interrupt': 'notebook',
    'notebook_restart': 'notebook',
    'notebook_install': 'notebook',
  };

  static const Map<String, String> _toolSummary = {
    'read': 'Read a workspace/upload text file or supported document',
    'write': 'Create or overwrite a workspace text file',
    'edit': 'Replace exact text in a text file or supported document',
    'mkdir': 'Create a workspace folder',
    'list': 'List visible entries in a folder',
    'find': 'Find files by path substring',
    'grep': 'Search text across visible files',
    'outline': 'Show headings/structure of a file or document',
    'move': 'Move/rename a workspace file or folder',
    'delete': 'Soft-delete a workspace path into .trash',
    'copy': 'Copy any file inside workspace/tmp',
    'extract': 'Save document text to a workspace .txt file',
    'archive': 'List, create or extract ZIP/TAR.GZ archives',
    'webfetch': 'Fetch an HTTP(S) URL',
    'notebook_create': 'Create an .ipynb notebook in the workspace',
    'notebook_read': 'Summarize cells/outputs or read one cell of a notebook',
    'notebook_edit': 'Insert/update/move/delete notebook cells',
    'notebook_run': 'Run a notebook cell, cells up to/from one, or all cells',
    'notebook_interrupt': 'Stop the running notebook kernel (restarts it)',
    'notebook_restart': 'Restart the notebook kernel',
    'notebook_install': 'Install Python packages into the notebook environment (micropip)',
  };

  static String toolGroup(String name) => _toolGroup[name] ?? 'core';

  static String toolSummary(String name, Map<String, dynamic> definition) {
    final summary = _toolSummary[name];
    if (summary != null) return summary;
    final fn = asMap(definition['function']);
    final desc = (fn['description'] as String? ?? '').trim();
    if (desc.isEmpty) return name;
    final cut = desc.split('\n').first;
    return cut.length <= 120 ? cut : '${cut.substring(0, 120)}…';
  }

  /// Permission action used by agent profiles for a tool invocation.
  static String permissionAction(String name, Map<String, dynamic> args) {
    switch (name) {
      case 'read':
      case 'list':
      case 'find':
      case 'grep':
      case 'outline':
      case 'notebook_read':
        return 'read';
      case 'webfetch':
        return 'webfetch';
      case 'notebook_run':
      case 'notebook_interrupt':
      case 'notebook_restart':
      case 'notebook_install':
        return 'execute';
      case 'archive':
        return args['action'] == 'list' ? 'read' : 'edit';
      default:
        return 'edit';
    }
  }

  static String permissionResource(Map<String, dynamic> args) {
    for (final key in const ['path', 'from', 'to', 'url', 'query']) {
      final value = args[key];
      if (value is String && value.isNotEmpty) return value;
    }
    return '*';
  }

  static String _toolName(Tool tool) =>
      ((tool.definition()['function'] as Map)['name']).toString();

  List<Map<String, dynamic>> definitions() => [
    for (final tool in _tools.values) tool.definition(),
  ];

  /// Definitions for the always-on `core` group plus the given extra groups.
  List<Map<String, dynamic>> definitionsForGroups(
    Iterable<String> extraGroups,
  ) {
    final groups = <String>{'core', ...extraGroups};
    final result = <Map<String, dynamic>>[];
    for (final entry in _tools.entries) {
      final group = toolGroup(entry.key);
      if (groups.contains(group)) result.add(entry.value.definition());
    }
    return result;
  }

  /// Compact catalog for the system prompt: group id, description, tool names.
  List<Map<String, dynamic>> toolCatalog() {
    final byGroup = <String, List<Map<String, dynamic>>>{};
    for (final entry in _tools.entries) {
      final group = toolGroup(entry.key);
      byGroup
          .putIfAbsent(group, () => [])
          .add({
            'name': entry.key,
            'summary': toolSummary(entry.key, entry.value.definition()),
          });
    }
    return [
      for (final group in toolGroups.entries)
        if (byGroup[group.key]?.isNotEmpty ?? false)
          {
            'group': group.key,
            'description': group.value,
            'tools': byGroup[group.key]!,
          },
    ];
  }

  /// Register additional tool implementations (e.g. notebooks) after init.
  void registerTools(Iterable<Tool> extra) {
    for (final tool in extra) {
      _tools[_toolName(tool)] = tool;
    }
  }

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

  /// Validate a workspace-relative path used for UI imports (no traversal,
  /// absolute paths or hidden segments) and write raw bytes.
  Future<void> writeWorkspaceBytes(String relativePath, List<int> bytes) async {
    final clean = relativePath.trim().replaceAll('\\', '/');
    if (clean.isEmpty || clean.startsWith('/')) {
      throw ArgumentError('Invalid workspace path: $relativePath');
    }
    final segments = clean.split('/');
    for (final segment in segments) {
      if (segment.isEmpty ||
          segment == '.' ||
          segment == '..' ||
          segment.startsWith('.')) {
        throw ArgumentError('Invalid workspace path: $relativePath');
      }
    }
    final target = fs.locate(clean, primaryOnly: true);
    await target.store.writeBytes(target.path, bytes);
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
