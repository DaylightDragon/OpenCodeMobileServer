import 'dart:convert';

import '../documents/document_editor.dart';
import '../documents/document_text.dart';
import '../documents/extractors.dart';
import '../documents/text_decoder.dart';
import '../documents/zip_support.dart';
import '../file_scope.dart';
import '../util.dart';
import 'tool.dart';

/// File and document tools. Kept as a group so the registry can expose each
/// definition by name while sharing the sandbox and document service.
class FileToolsGroup {
  FileToolsGroup(this.ctx);

  final ToolContext ctx;

  late final List<FsTool> tools = [
    FsTool(ctx, 'read'),
    FsTool(ctx, 'write'),
    FsTool(ctx, 'edit'),
    FsTool(ctx, 'mkdir'),
    FsTool(ctx, 'list'),
    FsTool(ctx, 'find'),
    FsTool(ctx, 'grep'),
    FsTool(ctx, 'outline'),
    FsTool(ctx, 'move'),
    FsTool(ctx, 'delete'),
    FsTool(ctx, 'copy'),
    FsTool(ctx, 'webfetch'),
    FsTool(ctx, 'extract'),
  ];

  late final FsTool deleteTool = tools.firstWhere((t) => t.name == 'delete');

  Future<ToolResult> softDelete(String rawPath) =>
      deleteTool.softDelete(rawPath);
}

class FsTool implements Tool {
  FsTool(this.ctx, this.name);
  final ToolContext ctx;
  final String name;

  ScopedTarget _locate(String rawPath, {bool primaryOnly = false}) =>
      ctx.fs.locate(rawPath, primaryOnly: primaryOnly);

  String _rel(ScopedTarget target) => ctx.fs.rel(target);

  String _shortLabel(String value, int max) {
    final clean = value.replaceAll(RegExp(r'\s+'), ' ').trim();
    return clean.length <= max ? clean : '${clean.substring(0, max)}…';
  }

  String _clip(String text, [int max = ToolLimits.maxToolOutputChars]) =>
      text.length <= max ? text : '${text.substring(0, max)}\n… truncated';

  @override
  Map<String, dynamic> definition() {
    switch (name) {
      case 'read':
        return {
          'type': 'function',
          'function': {
            'name': 'read',
            'description': 'Read a text file or document (PDF, DOCX, XLSX, PPTX, ODT, ODS, ODP, EPUB) inside the workspace or uploads. Documents are returned as extracted text with page/section markers and line numbers. Use offset/limit, or page for paged documents; large text is truncated.',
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
                  'description':
                      'Maximum number of lines (default 300, max 2000)',
                },
                'page': {
                  'type': 'integer',
                  'description': 'For PDF/slide/sheet documents: read only this 1-based page/slide/sheet number',
                },
              },
              'required': ['path'],
            },
          },
        };
      case 'write':
        return {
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
        };
      case 'edit':
        return {
          'type': 'function',
          'function': {
            'name': 'edit',
            'description': 'Replace an exact text fragment in a text or document file (PDF, DOCX, XLSX, PPTX, ODT, ODS, ODP). Fails when oldString is missing or ambiguous. PDF matches stay within one line; document matches stay within one paragraph/cell.',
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
        };
      case 'mkdir':
        return {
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
        };
      case 'list':
        return {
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
        };
      case 'find':
        return {
          'type': 'function',
          'function': {
            'name': 'find',
            'description': 'Find files in the workspace whose path contains a query string.',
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
        };
      case 'grep':
        return {
          'type': 'function',
          'function': {
            'name': 'grep',
            'description': 'Search text files and extracted documents (PDF/DOCX/ODT/XLSX/PPTX/EPUB) for a case-insensitive substring. Returns path:line matches with page tags for documents; optional before/after context lines.',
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
        };
      case 'outline':
        return {
          'type': 'function',
          'function': {
            'name': 'outline',
            'description': 'Show the structure of a text or document file (headings, PDF bookmarks/page starts, slides, sheets) with virtual line numbers so you can pick ranges to read.',
            'parameters': {
              'type': 'object',
              'properties': {
                'path': {'type': 'string'},
              },
              'required': ['path'],
            },
          },
        };
      case 'move':
        return {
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
        };
      case 'delete':
        return {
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
        };
      case 'copy':
        return {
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
        };
      case 'webfetch':
        return {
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
        };
      case 'extract':
        return {
          'type': 'function',
          'function': {
            'name': 'extract',
            'description': 'Extract text from a text/document file (PDF/DOCX/XLSX/PPTX/ODT/ODS/ODP/EPUB) into a plain text file in the workspace, with page/section markers. Does not dump the text into the chat.',
            'parameters': {
              'type': 'object',
              'properties': {
                'from': {
                  'type': 'string',
                  'description': 'Source path (workspace-relative or absolute inside workspace/tmp)',
                },
                'to': {
                  'type': 'string',
                  'description': 'Destination .txt path inside the workspace (must not exist)',
                },
              },
              'required': ['from', 'to'],
            },
          },
        };
    }
    throw StateError('Unknown tool definition: $name');
  }

  @override
  Future<ToolResult> execute(Map<String, dynamic> args) async {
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
        case 'extract':
          return await _extract(args);
      }
      return ToolResult('Unknown tool: $name', isError: true);
    } catch (error) {
      return ToolResult('$error', isError: true);
    }
  }

  Future<ToolResult> _read(Map<String, dynamic> args) async {
    final target = _locate(asString(args['path']) ?? '');
    final store = target.store;
    final path = target.path;
    final rel = _rel(target);
    if (!await store.exists(path)) {
      return ToolResult('File not found: $rel', isError: true);
    }
    if (await store.isDirectory(path)) {
      return ToolResult(
        '$rel is a directory; use list instead.',
        isError: true,
      );
    }
    final totalBytes = await store.size(path);
    if (totalBytes > ToolLimits.maxInputBytes) {
      return ToolResult(
        'File is too large ($totalBytes bytes).',
        isError: true,
      );
    }
    final ExtractedDocument doc;
    try {
      doc = await ctx.documents.load(target);
    } catch (error) {
      return ToolResult('$error', isError: true);
    }
    if (doc.format == 'binary') {
      final hint = doc.warnings.isEmpty ? '' : '\n${doc.warnings.join('\n')}';
      return ToolResult(
        'Binary file (${doc.metadata['bytes'] ?? totalBytes} bytes): $rel$hint',
      );
    }
    if (doc.lines.isEmpty) {
      if (doc.format == 'text') return ToolResult('');
      return ToolResult(
        'Extracted text from $rel (${doc.format.toUpperCase()}, $totalBytes bytes) is empty.'
        '${doc.warnings.isEmpty ? '' : '\n${doc.warnings.join('\n')}'}',
      );
    }

    var indices = List<int>.generate(doc.lines.length, (i) => i);
    final pageArg = (args['page'] as num?)?.toInt();
    if (pageArg != null) {
      if (doc.sectionKind.isEmpty) {
        return ToolResult(
          'This file has no page/section numbers; use offset/limit instead.',
          isError: true,
        );
      }
      indices = [
        for (var i = 0; i < doc.lines.length; i++)
          if (doc.lines[i].page == pageArg) i,
      ];
      if (indices.isEmpty) {
        return ToolResult(
          'Page/section $pageArg not found in $rel (${doc.sectionKind} range 1..${doc.sectionCount ?? 0}).',
          isError: true,
        );
      }
    }
    final startArg = args['offset'] ?? args['startLine'] ?? args['start'];
    final endArg = args['endLine'] ?? args['end'];
    final offset = ((startArg as num?)?.toInt() ?? 1).clamp(
      1,
      indices.length + 1,
    );
    int limit;
    if (args['limit'] is num) {
      limit = (args['limit'] as num).toInt().clamp(1, 2000);
    } else if (endArg is num) {
      limit = (endArg.toInt() - offset + 1).clamp(1, 2000);
    } else {
      limit = pageArg != null ? 2000 : 300;
    }
    final slice = indices.skip(offset - 1).take(limit).toList();
    final out = StringBuffer();
    if (doc.format != 'text') {
      final parts = <String>[doc.format.toUpperCase()];
      final count = doc.sectionCount;
      if (count != null && doc.sectionKind.isNotEmpty) {
        parts.add('$count ${doc.sectionKind}${count == 1 ? '' : 's'}');
      }
      parts
        ..add('${doc.lines.length} lines')
        ..add('$totalBytes bytes');
      final title = doc.metadata['title']?.trim() ?? '';
      if (title.isNotEmpty) parts.add('title: ${_shortLabel(title, 100)}');
      final author = doc.metadata['author']?.trim() ?? '';
      if (author.isNotEmpty) parts.add('author: ${_shortLabel(author, 60)}');
      out.writeln('Extracted text from $rel (${parts.join(', ')})');
      for (final warning in doc.warnings.take(3)) {
        out.writeln('Note: $warning');
      }
      if (doc.truncated) out.writeln('Note: extraction was truncated.');
    }
    var chars = out.length;
    var written = 0;
    var truncatedOutput = false;
    int? previousPage;
    for (final index in slice) {
      final line = doc.lines[index];
      if (doc.format != 'text' &&
          line.page != null &&
          line.page != previousPage) {
        final marker = doc.sectionMarker(line.page!);
        if (chars + marker.length + 1 > ToolLimits.maxReadChars) {
          out.writeln('… truncated');
          truncatedOutput = true;
          break;
        }
        out.writeln(marker);
        chars += marker.length + 1;
        previousPage = line.page;
      }
      final rendered = '${index + 1}: ${line.text}';
      if (chars + rendered.length + 1 > ToolLimits.maxReadChars) {
        out.writeln('… truncated');
        truncatedOutput = true;
        break;
      }
      out.writeln(rendered);
      chars += rendered.length + 1;
      written++;
    }
    final shownTo = offset - 1 + written;
    if (!truncatedOutput && shownTo < indices.length) {
      out.writeln('… (${indices.length - shownTo} more lines)');
    }
    return ToolResult(out.toString().trimRight());
  }

  Future<ToolResult> _write(Map<String, dynamic> args) async {
    final target = _locate(asString(args['path']) ?? '', primaryOnly: true);
    final content = asString(args['content']) ?? '';
    await target.store.writeText(target.path, content);
    await ctx.documents.invalidate(target.path);
    final bytes = utf8.encode(content).length;
    return ToolResult('Wrote $bytes bytes to ${_rel(target)}');
  }

  Future<ToolResult> _edit(Map<String, dynamic> args) async {
    final target = _locate(asString(args['path']) ?? '', primaryOnly: true);
    final rel = _rel(target);
    if (!await target.store.exists(target.path) ||
        await target.store.isDirectory(target.path)) {
      return ToolResult('File not found: $rel', isError: true);
    }
    final oldString = asString(args['oldString']) ?? '';
    final newString = asString(args['newString']) ?? '';
    if (oldString.isEmpty) {
      return ToolResult('oldString must not be empty', isError: true);
    }
    final replaceAll = args['replaceAll'] == true;
    final size = await target.store.size(target.path);
    if (size > ToolLimits.maxInputBytes) {
      return ToolResult('File is too large ($size bytes).', isError: true);
    }
    DocumentEditResult? documentResult;
    try {
      documentResult = await ctx.documents.editIfDocument(
        target,
        oldString,
        newString,
        replaceAll: replaceAll,
      );
    } on DocumentEditException catch (error) {
      return ToolResult(error.message, isError: true);
    } on DocumentExtractionException catch (error) {
      return ToolResult(error.message, isError: true);
    }
    if (documentResult != null) {
      return ToolResult(
        'Edited $rel (${documentResult.count} replacement${documentResult.count == 1 ? '' : 's'})',
      );
    }
    final sample = await target.store.readBytes(target.path);
    if (looksLikeBinaryContainer(sample) || looksBinary(sample)) {
      return ToolResult(
        'Binary file cannot be edited as text: $rel. Use extract to save its text into the workspace and edit that file instead.',
        isError: true,
      );
    }
    final original = await target.store.readText(target.path);
    final count = oldString.allMatches(original).length;
    if (count == 0) {
      return ToolResult('oldString was not found in $rel', isError: true);
    }
    if (count > 1 && !replaceAll) {
      return ToolResult(
        'oldString occurs $count times in $rel; provide more context or set replaceAll=true',
        isError: true,
      );
    }
    final updated = replaceAll
        ? original.replaceAll(oldString, newString)
        : original.replaceFirst(oldString, newString);
    await target.store.writeText(target.path, updated);
    await ctx.documents.invalidate(target.path);
    return ToolResult(
      'Edited $rel ($count replacement${count == 1 ? '' : 's'})',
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
      final entryName = base.isEmpty ? e.name : '$base/${e.name}';
      out.writeln(e.isDirectory ? '$entryName/' : entryName);
    }
    final text = out.toString().trimRight();
    return ToolResult(text.isEmpty ? '(empty directory)' : _clip(text));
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
      final rel = ctx.fs.displayRel(path);
      if (ctx.fs.hiddenRelative(rel)) continue;
      if (query.isEmpty || rel.toLowerCase().contains(query)) {
        matches.add(rel);
        if (matches.length >= limit) break;
      }
    }
    return ToolResult(
      matches.isEmpty ? 'No files found.' : _clip(matches.join('\n')),
    );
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
    final isFile = !await target.store.isDirectory(target.path);
    final limit = ((args['limit'] as num?)?.toInt() ?? 40).clamp(
      1,
      ToolLimits.maxGrepMatches,
    );
    final before = ((args['before'] as num?)?.toInt() ?? 0).clamp(0, 5);
    final after = ((args['after'] as num?)?.toInt() ?? 0).clamp(0, 5);
    final files = isFile
        ? [target.path]
        : await target.store.walkFiles(target.path);
    final matches = <String>[];
    var matchCount = 0;
    for (final path in files) {
      if (matchCount >= limit) break;
      final rel = ctx.fs.displayRel(path);
      if (ctx.fs.hiddenRelative(rel)) continue;
      try {
        final fileTarget = ScopedTarget(target.store, path);
        final size = await target.store.size(path);
        if (size > ToolLimits.maxInputBytes) continue;
        final doc = await ctx.documents.load(fileTarget);
        if (doc.format == 'binary') continue;
        if (doc.format == 'text' && size > ToolLimits.maxTextGrepBytes) {
          continue;
        }
        final lines = doc.lines;
        final out = StringBuffer();
        var lastPrinted = -1;
        var fileMatches = 0;
        for (var i = 0; i < lines.length; i++) {
          if (!lines[i].text.toLowerCase().contains(query)) continue;
          final from = (i - before).clamp(0, lines.length - 1);
          final to = (i + after).clamp(0, lines.length - 1);
          if (lastPrinted >= 0 && from > lastPrinted + 1) out.writeln('--');
          for (var j = from; j <= to; j++) {
            if (j <= lastPrinted) continue;
            final marker = j == i ? ':' : '-';
            final line = lines[j];
            final pageTag = line.page == null
                ? ''
                : ' [${doc.sectionKind.isEmpty ? 'page' : doc.sectionKind} ${line.page}]';
            out.writeln('$rel:${j + 1}$pageTag$marker ${line.text.trim()}');
            lastPrinted = j;
          }
          matchCount++;
          fileMatches++;
          if (matchCount >= limit) break;
        }
        if (fileMatches > 0) matches.add(out.toString().trimRight());
      } catch (error) {
        if (isFile) {
          return ToolResult(
            'Could not search ${_rel(target)}: $error',
            isError: true,
          );
        }
        continue;
      }
    }
    if (matches.isEmpty) {
      return ToolResult('No matches in workspace files.');
    }
    var output = matches.join('\n');
    if (output.length > ToolLimits.maxToolOutputChars) {
      output =
          '${output.substring(0, ToolLimits.maxToolOutputChars)}\n… truncated';
    }
    return ToolResult(output);
  }

  Future<ToolResult> _outline(Map<String, dynamic> args) async {
    final target = _locate(asString(args['path']) ?? '');
    final rel = _rel(target);
    if (!await target.store.exists(target.path) ||
        await target.store.isDirectory(target.path)) {
      return ToolResult('File not found: $rel', isError: true);
    }
    final totalBytes = await target.store.size(target.path);
    if (totalBytes > ToolLimits.maxInputBytes) {
      return ToolResult(
        'File is too large ($totalBytes bytes).',
        isError: true,
      );
    }
    final ExtractedDocument doc;
    try {
      doc = await ctx.documents.load(target);
    } catch (error) {
      return ToolResult('$error', isError: true);
    }
    if (doc.format == 'binary') {
      final hint = doc.warnings.isEmpty ? '' : '\n${doc.warnings.join('\n')}';
      return ToolResult(
        'Binary file (${doc.metadata['bytes'] ?? totalBytes} bytes): $rel$hint',
      );
    }
    final lines = doc.lines;
    final out = StringBuffer();
    if (doc.format == 'text') {
      out.writeln('$rel (${lines.length} lines, $totalBytes bytes)');
      final headings = <String>[];
      final headingRe = RegExp(r'^\s{0,3}(#{1,6})\s+(.*)$');
      for (var i = 0; i < lines.length; i++) {
        final m = headingRe.firstMatch(lines[i].text);
        if (m != null) {
          headings.add(
            '${i + 1}: ${m.group(1)} ${_shortLabel(m.group(2)!, 200)}',
          );
          if (headings.length >= 200) break;
        }
      }
      if (headings.isNotEmpty) {
        out.writeln('Headings:');
        out.writeln(headings.join('\n'));
        out.writeln('\nUse read with offset/limit to inspect a section.');
      } else {
        out.writeln('No Markdown headings. First non-empty lines:');
        var shown = 0;
        for (var i = 0; i < lines.length && shown < 40; i++) {
          if (lines[i].text.trim().isEmpty) continue;
          out.writeln('${i + 1}: ${_shortLabel(lines[i].text, 200)}');
          shown++;
        }
        if (lines.length > 40) out.writeln('… (${lines.length} lines total)');
      }
      return ToolResult(_clip(out.toString().trimRight()));
    }

    final parts = <String>[doc.format.toUpperCase()];
    final count = doc.sectionCount;
    if (count != null && doc.sectionKind.isNotEmpty) {
      parts.add('$count ${doc.sectionKind}${count == 1 ? '' : 's'}');
    }
    parts
      ..add('${lines.length} lines')
      ..add('$totalBytes bytes');
    final title = doc.metadata['title']?.trim() ?? '';
    if (title.isNotEmpty) parts.add('title: ${_shortLabel(title, 100)}');
    out.writeln('$rel (${parts.join(', ')})');
    for (final warning in doc.warnings.take(3)) {
      out.writeln('Note: $warning');
    }
    if (doc.outline.isNotEmpty) {
      out.writeln('Outline:');
      for (final entry in doc.outline) {
        final indent = '  ' * entry.depth.clamp(0, 3);
        final linePart = entry.line == null ? '' : '${entry.line}: ';
        final pagePart = entry.page == null
            ? ''
            : ' [${doc.sectionKind.isEmpty ? 'page' : doc.sectionKind} ${entry.page}]';
        out.writeln('$linePart$indent${entry.title}$pagePart');
      }
      out.writeln(
        '\nUse read with ${doc.sectionKind.isEmpty ? 'offset/limit' : 'page or offset/limit'} to inspect a section.',
      );
    } else {
      out.writeln('No headings/bookmarks. First non-empty lines:');
      var shown = 0;
      for (var i = 0; i < lines.length && shown < 40; i++) {
        if (lines[i].text.trim().isEmpty) continue;
        out.writeln('${i + 1}: ${lines[i].text.trim()}');
        shown++;
      }
      if (lines.length > 40) out.writeln('… (${lines.length} lines total)');
    }
    return ToolResult(_clip(out.toString().trimRight()));
  }

  Future<ToolResult> _move(Map<String, dynamic> args) async {
    final from = _locate(asString(args['from']) ?? '', primaryOnly: true);
    final to = _locate(asString(args['to']) ?? '', primaryOnly: true);
    if (ctx.fs.hiddenRelative(_rel(from)) || ctx.fs.hiddenRelative(_rel(to))) {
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
    if (from.path == ctx.fs.workspaceStore.resolveRelative('')) {
      return ToolResult('Cannot move the workspace root', isError: true);
    }
    await from.store.move(from.path, to.path);
    await ctx.documents.clearCache();
    return ToolResult('Moved ${_rel(from)} to ${_rel(to)}');
  }

  Future<ToolResult> _delete(Map<String, dynamic> args) async {
    final rel = asString(args['path']) ?? '';
    final result = await softDelete(rel);
    return result.isError ? result : ToolResult(result.output);
  }

  Future<ToolResult> softDelete(String rawPath) async {
    try {
      final target = _locate(rawPath, primaryOnly: true);
      if (target.path == ctx.fs.workspaceStore.resolveRelative('')) {
        return ToolResult('Cannot delete the workspace root', isError: true);
      }
      final rel = _rel(target);
      if (ctx.fs.hiddenRelative(rel)) {
        return ToolResult(
          'Path is already inside a hidden folder',
          isError: true,
        );
      }
      if (!await ctx.fs.workspaceStore.exists(target.path)) {
        return ToolResult('Not found: $rel', isError: true);
      }
      final name = rel.split('/').last;
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final trashRel = '.trash/${stamp}_$name';
      final trashPath = ctx.fs.workspaceStore.resolveRelative(trashRel);
      if (await ctx.fs.workspaceStore.exists(trashPath)) {
        return ToolResult('Trash path already exists', isError: true);
      }
      await ctx.fs.workspaceStore.move(target.path, trashPath);
      await ctx.documents.clearCache();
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
    if (ctx.fs.hiddenRelative(_rel(dest))) {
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
    await ctx.documents.invalidate(dest.path);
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
    final response = await ctx.http
        .get(uri, headers: {'user-agent': 'opencode-mobile/1.0'})
        .timeout(const Duration(seconds: 20));
    final text = response.body;
    final clipped = text.length > ToolLimits.maxToolOutputChars
        ? '${text.substring(0, ToolLimits.maxToolOutputChars)}\n… truncated'
        : text;
    return ToolResult('HTTP ${response.statusCode}\n\n$clipped');
  }

  Future<ToolResult> _extract(Map<String, dynamic> args) async {
    final sourceRaw = asString(args['from']) ?? '';
    final destRaw = asString(args['to']) ?? '';
    final trimmed = sourceRaw.trim();
    final source = trimmed.startsWith('/')
        ? _locate(trimmed, primaryOnly: false)
        : _locate(trimmed, primaryOnly: true);
    final dest = _locate(destRaw, primaryOnly: true);
    if (ctx.fs.hiddenRelative(_rel(dest))) {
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
    final size = await source.store.size(source.path);
    if (size > ToolLimits.maxInputBytes) {
      return ToolResult('File is too large ($size bytes).', isError: true);
    }
    final ExtractedDocument doc;
    try {
      doc = await ctx.documents.load(source);
    } catch (error) {
      return ToolResult('$error', isError: true);
    }
    if (doc.format == 'binary') {
      final hint = doc.warnings.isEmpty ? '' : ' ${doc.warnings.join(' ')}';
      return ToolResult(
        'Cannot extract text from binary file: ${_rel(source)}.$hint',
        isError: true,
      );
    }
    final text = doc.renderPlainText();
    await dest.store.writeText(dest.path, text.isEmpty ? '' : '$text\n');
    await ctx.documents.invalidate(dest.path);
    return ToolResult(
      'Extracted text from ${_rel(source)} to ${_rel(dest)} (${doc.lines.length} lines, ${text.length} chars)',
    );
  }
}
