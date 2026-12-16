import 'dart:convert';

import 'package:http/http.dart' as http;

import 'file_store.dart';
import 'util.dart';

class ToolResult {
  ToolResult(this.output, {this.isError = false, this.metadata});
  final String output;
  final bool isError;
  final Map<String, dynamic>? metadata;
}

class _Target {
  _Target(this.store, this.path);
  final FileStore store;
  final String path;
}

/// File tools constrained to the app workspace (and the server temp dir for uploads).
/// There is intentionally no shell tool and no access outside the app-private workspace.
class WorkspaceTools {
  WorkspaceTools({
    required this.workspaceDir,
    required this.tmpDir,
    FileStore? workspaceStore,
    http.Client? httpClient,
  }) : workspaceStore =
           workspaceStore ?? LocalFileStore(workspaceDir, label: 'workspace'),
       _tmpStore = LocalFileStore(tmpDir, label: 'uploads'),
       _http = httpClient ?? http.Client();

  final String workspaceDir;
  final String tmpDir;
  final FileStore workspaceStore;
  final FileStore _tmpStore;
  final http.Client _http;

  List<FileStore> get stores => [workspaceStore, _tmpStore];
  List<String> get roots => stores.map((s) => s.root).toList();

  static const int maxReadChars = 60000;
  static const int maxToolOutputChars = 24000;
  static const int maxGrepMatches = 80;

  List<Map<String, dynamic>> definitions() => [
    {
      'type': 'function',
      'function': {
        'name': 'read',
        'description': 'Read a text file inside the workspace. Returns line-numbered content. Use offset/limit (1-based line numbers) for large files.',
        'parameters': {
          'type': 'object',
          'properties': {
            'path': {
              'type': 'string',
              'description': 'Relative path in workspace (or absolute path inside allowed folders)',
            },
            'offset': {
              'type': 'integer',
              'description': 'First line to read (1-based)',
            },
            'limit': {
              'type': 'integer',
              'description': 'Maximum number of lines (default 300, max 2000)',
            },
          },
          'required': ['path'],
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'write',
        'description': 'Create or overwrite a text file inside the workspace. Parent topic folders are created automatically.',
        'parameters': {
          'type': 'object',
          'properties': {
            'path': {'type': 'string'},
            'content': {'type': 'string'},
          },
          'required': ['path', 'content'],
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'edit',
        'description': 'Replace an exact text fragment in a file. Fails when oldString is missing or ambiguous.',
        'parameters': {
          'type': 'object',
          'properties': {
            'path': {'type': 'string'},
            'oldString': {'type': 'string'},
            'newString': {'type': 'string'},
            'replaceAll': {'type': 'boolean'},
          },
          'required': ['path', 'oldString', 'newString'],
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'mkdir',
        'description': 'Create a topic folder inside the workspace.',
        'parameters': {
          'type': 'object',
          'properties': {
            'path': {'type': 'string'},
          },
          'required': ['path'],
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'list',
        'description':
            'List files and folders in a directory of the workspace.',
        'parameters': {
          'type': 'object',
          'properties': {
            'path': {
              'type': 'string',
              'description': 'Directory relative to workspace, default "."',
            },
          },
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'find',
        'description':
            'Find files in the workspace whose path contains a query string.',
        'parameters': {
          'type': 'object',
          'properties': {
            'query': {
              'type': 'string',
              'description': 'Substring to match in the relative path',
            },
            'path': {'type': 'string'},
            'limit': {'type': 'integer'},
          },
          'required': ['query'],
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'grep',
        'description': 'Search text files in the workspace or attached uploads for a case-insensitive substring. Returns path:line: text matches; optional before/after add context lines.',
        'parameters': {
          'type': 'object',
          'properties': {
            'query': {'type': 'string'},
            'path': {
              'type': 'string',
              'description':
                  'Optional folder or absolute path of an attached file',
            },
            'limit': {'type': 'integer'},
            'before': {
              'type': 'integer',
              'description': 'Context lines before each match (0-5)',
            },
            'after': {
              'type': 'integer',
              'description': 'Context lines after each match (0-5)',
            },
          },
          'required': ['query'],
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'outline',
        'description': 'Show the structure of a text/Markdown file with line numbers (Markdown headings, or first non-empty lines if none), so you can pick line ranges to read.',
        'parameters': {
          'type': 'object',
          'properties': {
            'path': {'type': 'string'},
          },
          'required': ['path'],
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'move',
        'description': 'Move or rename a file/folder inside the workspace. Creates destination parent folders; refuses to overwrite an existing path.',
        'parameters': {
          'type': 'object',
          'properties': {
            'from': {'type': 'string'},
            'to': {'type': 'string'},
          },
          'required': ['from', 'to'],
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'delete',
        'description': 'Soft-delete a file or folder inside the workspace by moving it into the hidden .trash folder (recoverable from the server app/file system).',
        'parameters': {
          'type': 'object',
          'properties': {
            'path': {'type': 'string'},
          },
          'required': ['path'],
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'copy',
        'description': 'Copy a file from the workspace or from a chat attachment folder (tmp uploads) into the workspace, so an attached file becomes a regular saved file. Refuses to overwrite an existing destination.',
        'parameters': {
          'type': 'object',
          'properties': {
            'from': {
              'type': 'string',
              'description': 'Source path (workspace-relative or absolute inside workspace/tmp)',
            },
            'to': {
              'type': 'string',
              'description':
                  'Destination path inside workspace (relative preferred)',
            },
          },
          'required': ['from', 'to'],
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'webfetch',
        'description':
            'Fetch a public HTTP(S) URL and return its text (truncated).',
        'parameters': {
          'type': 'object',
          'properties': {
            'url': {'type': 'string'},
          },
          'required': ['url'],
        },
      },
    },
  ];

  Future<ToolResult> execute(String name, Map<String, dynamic> args) async {
    try {
      switch (name) {
        case 'read':
          return await _read(args);
        case 'write':
          return await _write(args);
        case 'edit':
          return await _edit(args);
        case 'mkdir':
          return await _mkdir(args);
        case 'list':
          return await _list(args);
        case 'find':
          return await _find(args);
        case 'grep':
          return await _grep(args);
        case 'outline':
          return await _outline(args);
        case 'move':
          return await _move(args);
        case 'delete':
          return await _delete(args);
        case 'copy':
          return await _copy(args);
        case 'webfetch':
          return await _webfetch(args);
        default:
          return ToolResult('Unknown tool: $name', isError: true);
      }
    } catch (error) {
      return ToolResult('$error', isError: true);
    }
  }

  _Target _locate(String rawPath, {bool primaryOnly = false}) {
    final trimmed = rawPath.trim();
    final primary = workspaceStore;
    final candidate = trimmed.startsWith('/')
        ? normalizeFsPath(trimmed)
        : normalizeFsPath('${primary.root}/$trimmed');
    if (primaryOnly) {
      if (!primary.contains(candidate)) {
        throw ArgumentError('Path is outside the allowed workspace: $rawPath');
      }
      return _Target(primary, candidate);
    }
    for (final store in stores) {
      if (store.contains(candidate)) return _Target(store, candidate);
    }
    throw ArgumentError('Path is outside the allowed workspace: $rawPath');
  }

  String _rel(_Target target) => target.store.relative(target.path);

  String _displayRel(String path) {
    for (final store in stores) {
      if (store.contains(path)) return store.relative(path);
    }
    return path;
  }

  bool _hiddenRelative(String relative) {
    return relative
        .split('/')
        .any(
          (part) =>
              part == '.trash' || (part.startsWith('.') && part.isNotEmpty),
        );
  }

  Future<ToolResult> _read(Map<String, dynamic> args) async {
    final target = _locate(asString(args['path']) ?? '');
    final store = target.store;
    final path = target.path;
    if (!await store.exists(path)) {
      return ToolResult('File not found: ${_rel(target)}', isError: true);
    }
    if (await store.isDirectory(path)) {
      return ToolResult(
        '${_rel(target)} is a directory; use list instead.',
        isError: true,
      );
    }
    final totalBytes = await store.size(path);
    if (totalBytes > 4 * 1024 * 1024) {
      return ToolResult(
        'File is too large ($totalBytes bytes).',
        isError: true,
      );
    }
    final bytes = await store.readBytes(path);
    if (bytes.take(4096).contains(0)) {
      return ToolResult('Binary file ($totalBytes bytes): ${_rel(target)}');
    }
    final lines = const LineSplitter().convert(
      utf8.decode(bytes, allowMalformed: true),
    );
    final startArg = args['offset'] ?? args['startLine'] ?? args['start'];
    final endArg = args['endLine'] ?? args['end'];
    final offset = ((startArg as num?)?.toInt() ?? 1).clamp(
      1,
      lines.length + 1,
    );
    int limit;
    if (args['limit'] is num) {
      limit = (args['limit'] as num).toInt().clamp(1, 2000);
    } else if (endArg is num) {
      limit = (endArg.toInt() - offset + 1).clamp(1, 2000);
    } else {
      limit = 300;
    }
    final slice = lines.skip(offset - 1).take(limit).toList();
    final out = StringBuffer();
    var chars = 0;
    for (var i = 0; i < slice.length; i++) {
      final line = '${offset + i}: ${slice[i]}';
      if (chars + line.length > maxReadChars) {
        out.writeln('… truncated');
        break;
      }
      out.writeln(line);
      chars += line.length + 1;
    }
    final total = lines.length;
    final shownTo = offset - 1 + slice.length;
    if (shownTo < total) out.writeln('… (${total - shownTo} more lines)');
    return ToolResult(out.toString().trimRight());
  }

  Future<ToolResult> _write(Map<String, dynamic> args) async {
    final target = _locate(asString(args['path']) ?? '', primaryOnly: true);
    final content = asString(args['content']) ?? '';
    await target.store.writeText(target.path, content);
    final bytes = utf8.encode(content).length;
    return ToolResult('Wrote $bytes bytes to ${_rel(target)}');
  }

  Future<ToolResult> _edit(Map<String, dynamic> args) async {
    final target = _locate(asString(args['path']) ?? '', primaryOnly: true);
    if (!await target.store.exists(target.path) ||
        await target.store.isDirectory(target.path)) {
      return ToolResult('File not found: ${_rel(target)}', isError: true);
    }
    final oldString = asString(args['oldString']) ?? '';
    final newString = asString(args['newString']) ?? '';
    if (oldString.isEmpty) {
      return ToolResult('oldString must not be empty', isError: true);
    }
    final original = await target.store.readText(target.path);
    final count = oldString.allMatches(original).length;
    if (count == 0) {
      return ToolResult(
        'oldString was not found in ${_rel(target)}',
        isError: true,
      );
    }
    final replaceAll = args['replaceAll'] == true;
    if (count > 1 && !replaceAll) {
      return ToolResult(
        'oldString occurs $count times in ${_rel(target)}; provide more context or set replaceAll=true',
        isError: true,
      );
    }
    final updated = replaceAll
        ? original.replaceAll(oldString, newString)
        : original.replaceFirst(oldString, newString);
    await target.store.writeText(target.path, updated);
    return ToolResult(
      'Edited ${_rel(target)} ($count replacement${count == 1 ? '' : 's'})',
    );
  }

  Future<ToolResult> _mkdir(Map<String, dynamic> args) async {
    final target = _locate(asString(args['path']) ?? '', primaryOnly: true);
    if (_rel(target)
        .split('/')
        .any((p) => p.isEmpty || p == '.' || p == '..')) {
      return ToolResult('Invalid folder path', isError: true);
    }
    await target.store.mkdir(target.path);
    return ToolResult('Created folder ${_rel(target)}');
  }

  Future<ToolResult> _list(Map<String, dynamic> args) async {
    final target = _locate(asString(args['path']) ?? '.');
    if (!await target.store.exists(target.path)) {
      return ToolResult('Directory not found: ${_rel(target)}', isError: true);
    }
    if (!await target.store.isDirectory(target.path)) {
      return ToolResult('${_rel(target)} is not a directory', isError: true);
    }
    final entries = await target.store.list(target.path);
    final visible = entries
        .where((e) => !(e.name.startsWith('.') && e.name.isNotEmpty))
        .take(500)
        .toList();
    final base = _rel(target);
    final out = StringBuffer();
    for (final e in visible) {
      final name = base.isEmpty ? e.name : '$base/${e.name}';
      out.writeln(e.isDirectory ? '$name/' : name);
    }
    final text = out.toString().trimRight();
    return ToolResult(text.isEmpty ? '(empty directory)' : text);
  }

  Future<ToolResult> _find(Map<String, dynamic> args) async {
    final query = (asString(args['query']) ?? '').toLowerCase();
    final target = _locate(asString(args['path']) ?? '.', primaryOnly: true);
    if (!await target.store.exists(target.path)) {
      return ToolResult('Directory not found: ${_rel(target)}', isError: true);
    }
    final limit = ((args['limit'] as num?)?.toInt() ?? 100).clamp(1, 500);
    final files = await target.store.walkFiles(target.path);
    final matches = <String>[];
    for (final path in files) {
      final rel = _displayRel(path);
      if (_hiddenRelative(rel)) continue;
      if (query.isEmpty || rel.toLowerCase().contains(query)) {
        matches.add(rel);
        if (matches.length >= limit) break;
      }
    }
    return ToolResult(matches.isEmpty ? 'No files found.' : matches.join('\n'));
  }

  Future<ToolResult> _grep(Map<String, dynamic> args) async {
    final query = (asString(args['query']) ?? '').trim().toLowerCase();
    if (query.isEmpty) {
      return ToolResult('query must not be empty', isError: true);
    }
    final rawPath = asString(args['path']) ?? '.';
    final trimmed = rawPath.trim();
    final target = trimmed.startsWith('/')
        ? _locate(trimmed, primaryOnly: false)
        : _locate(trimmed, primaryOnly: true);
    if (!await target.store.exists(target.path)) {
      return ToolResult('Directory not found: ${_rel(target)}', isError: true);
    }
    final limit = ((args['limit'] as num?)?.toInt() ?? 40).clamp(
      1,
      maxGrepMatches,
    );
    final before = ((args['before'] as num?)?.toInt() ?? 0).clamp(0, 5);
    final after = ((args['after'] as num?)?.toInt() ?? 0).clamp(0, 5);
    final files = await target.store.walkFiles(target.path);
    final matches = <String>[];
    var matchCount = 0;
    for (final path in files) {
      if (matchCount >= limit) break;
      final rel = _displayRel(path);
      if (_hiddenRelative(rel)) continue;
      try {
        if (await target.store.size(path) > 1024 * 1024) continue;
        final bytes = await target.store.readBytes(path);
        if (bytes.take(4096).contains(0)) continue;
        final text = utf8.decode(bytes, allowMalformed: true);
        final lines = const LineSplitter().convert(text);
        final out = StringBuffer();
        var lastPrinted = -1;
        var fileMatches = 0;
        for (var i = 0; i < lines.length; i++) {
          if (!lines[i].toLowerCase().contains(query)) continue;
          final from = (i - before).clamp(0, lines.length - 1);
          final to = (i + after).clamp(0, lines.length - 1);
          if (lastPrinted >= 0 && from > lastPrinted + 1) out.writeln('--');
          for (var j = from; j <= to; j++) {
            if (j <= lastPrinted) continue;
            final marker = j == i ? ':' : '-';
            out.writeln('$rel:${j + 1}$marker ${lines[j].trim()}');
            lastPrinted = j;
          }
          matchCount++;
          fileMatches++;
          if (matchCount >= limit) break;
        }
        if (fileMatches > 0) matches.add(out.toString().trimRight());
      } catch (_) {
        continue;
      }
    }
    return ToolResult(
      matches.isEmpty ? 'No matches in workspace files.' : matches.join('\n'),
    );
  }

  Future<ToolResult> _outline(Map<String, dynamic> args) async {
    final target = _locate(asString(args['path']) ?? '');
    if (!await target.store.exists(target.path) ||
        await target.store.isDirectory(target.path)) {
      return ToolResult('File not found: ${_rel(target)}', isError: true);
    }
    final totalBytes = await target.store.size(target.path);
    if (totalBytes > 4 * 1024 * 1024) {
      return ToolResult(
        'File is too large ($totalBytes bytes).',
        isError: true,
      );
    }
    final bytes = await target.store.readBytes(target.path);
    if (bytes.take(4096).contains(0)) {
      return ToolResult('Binary file ($totalBytes bytes): ${_rel(target)}');
    }
    final lines = const LineSplitter().convert(
      utf8.decode(bytes, allowMalformed: true),
    );
    final headings = <String>[];
    final headingRe = RegExp(r'^\s{0,3}(#{1,6})\s+(.*)$');
    for (var i = 0; i < lines.length; i++) {
      final m = headingRe.firstMatch(lines[i]);
      if (m != null) {
        headings.add('${i + 1}: ${m.group(1)} ${m.group(2)!.trim()}');
        if (headings.length >= 200) break;
      }
    }
    final out = StringBuffer(
      '${_rel(target)} (${lines.length} lines, $totalBytes bytes)\n',
    );
    if (headings.isNotEmpty) {
      out.writeln('Headings:');
      out.writeln(headings.join('\n'));
      out.writeln('\nUse read with offset/limit to inspect a section.');
    } else {
      out.writeln('No Markdown headings. First non-empty lines:');
      var shown = 0;
      for (var i = 0; i < lines.length && shown < 40; i++) {
        if (lines[i].trim().isEmpty) continue;
        out.writeln('${i + 1}: ${lines[i].trim()}');
        shown++;
      }
      if (lines.length > 40) out.writeln('… ($lines.length lines total)');
    }
    return ToolResult(out.toString().trimRight());
  }

  Future<ToolResult> _move(Map<String, dynamic> args) async {
    final from = _locate(asString(args['from']) ?? '', primaryOnly: true);
    final to = _locate(asString(args['to']) ?? '', primaryOnly: true);
    if (_hiddenRelative(_rel(from)) || _hiddenRelative(_rel(to))) {
      return ToolResult(
        '.trash is managed by delete; choose a normal workspace path',
        isError: true,
      );
    }
    if (await from.store.exists(from.path) == false) {
      return ToolResult('Source not found: ${_rel(from)}', isError: true);
    }
    if (await from.store.exists(to.path)) {
      return ToolResult(
        'Destination already exists: ${_rel(to)}',
        isError: true,
      );
    }
    if (from.path == workspaceStore.resolveRelative('')) {
      return ToolResult('Cannot move the workspace root', isError: true);
    }
    await from.store.move(from.path, to.path);
    return ToolResult('Moved ${_rel(from)} to ${_rel(to)}');
  }

  Future<ToolResult> _delete(Map<String, dynamic> args) async {
    final rel = asString(args['path']) ?? '';
    final result = await softDelete(rel);
    return result.isError ? result : ToolResult(result.output);
  }

  /// Moves a workspace entry into `.trash/<timestamp>_<name>` (no hard delete tool).
  Future<ToolResult> softDelete(String rawPath) async {
    try {
      final target = _locate(rawPath, primaryOnly: true);
      if (target.path == workspaceStore.resolveRelative('')) {
        return ToolResult('Cannot delete the workspace root', isError: true);
      }
      final rel = _rel(target);
      if (_hiddenRelative(rel)) {
        return ToolResult(
          'Path is already inside a hidden folder',
          isError: true,
        );
      }
      if (!await workspaceStore.exists(target.path)) {
        return ToolResult('Not found: $rel', isError: true);
      }
      final name = rel.split('/').last;
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final trashRel = '.trash/${stamp}_$name';
      final trashPath = workspaceStore.resolveRelative(trashRel);
      if (await workspaceStore.exists(trashPath)) {
        return ToolResult('Trash path already exists', isError: true);
      }
      await workspaceStore.move(target.path, trashPath);
      return ToolResult('Moved $rel to $trashRel (recoverable)');
    } catch (error) {
      return ToolResult('$error', isError: true);
    }
  }

  Future<ToolResult> _copy(Map<String, dynamic> args) async {
    final sourceRaw = asString(args['from']) ?? '';
    final destRaw = asString(args['to']) ?? '';
    final source = _locate(sourceRaw, primaryOnly: false);
    final dest = _locate(destRaw, primaryOnly: true);
    if (_hiddenRelative(_rel(dest))) {
      return ToolResult(
        'Destination cannot be inside a hidden folder',
        isError: true,
      );
    }
    if (!await source.store.exists(source.path) ||
        await source.store.isDirectory(source.path)) {
      return ToolResult(
        'Source file not found: ${_rel(source)}',
        isError: true,
      );
    }
    if (await dest.store.exists(dest.path)) {
      return ToolResult(
        'Destination already exists: ${_rel(dest)}',
        isError: true,
      );
    }
    final bytes = await source.store.readBytes(source.path);
    await dest.store.writeBytes(dest.path, bytes);
    return ToolResult(
      'Copied ${_rel(source)} to ${_rel(dest)} (${bytes.length} bytes)',
    );
  }

  Future<ToolResult> _webfetch(Map<String, dynamic> args) async {
    final raw = asString(args['url']) ?? '';
    final uri = Uri.tryParse(raw);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return ToolResult(
        'Only http:// and https:// URLs are supported.',
        isError: true,
      );
    }
    final response = await _http
        .get(uri, headers: {'user-agent': 'opencode-mobile/1.0'})
        .timeout(const Duration(seconds: 20));
    final text = response.body;
    final clipped = text.length > maxToolOutputChars
        ? '${text.substring(0, maxToolOutputChars)}\n… truncated'
        : text;
    return ToolResult('HTTP ${response.statusCode}\n\n$clipped');
  }

  // ----- UI-facing helpers for the notes workspace (same FileStore boundary) -----

  List<String> _visibleRelativeFiles(List<String> absolutePaths) {
    final result = <String>[];
    for (final path in absolutePaths) {
      final rel = _displayRel(path);
      if (_hiddenRelative(rel)) continue;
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
    final target = _locate(relativePath, primaryOnly: true);
    return target.store.readText(target.path);
  }

  Future<void> writeWorkspaceText(String relativePath, String content) async {
    final target = _locate(relativePath, primaryOnly: true);
    await target.store.writeText(target.path, content);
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
    final target = _locate(cleaned, primaryOnly: true);
    await target.store.mkdir(target.path);
  }

  Future<void> moveWorkspacePath(String from, String to) async {
    final result = await _move({'from': from, 'to': to});
    if (result.isError) throw StateError(result.output);
  }

  Future<void> createWorkspaceNote(String relativePath, String content) async {
    final target = _locate(relativePath, primaryOnly: true);
    await target.store.writeText(target.path, content);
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
