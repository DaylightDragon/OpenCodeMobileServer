import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import 'markdown_view.dart';
import 'palette.dart';
import 'server/notebook.dart';
import 'server/util.dart';

const _accent = Palette.accent;
const _border = Palette.border;
const _codeBg = Palette.codeBg;
const _codeText = Palette.codeText;
const _danger = Palette.danger;
const _ink = Palette.ink;
const _muted = Palette.muted;
const _warnInk = Palette.warnInk;

/// Renders one notebook output: text, errors, Markdown, HTML tables,
/// SVG/PNG/JPEG rich output. Unknown HTML falls back to plain text.
Widget buildNotebookOutput(BuildContext context, Map<String, dynamic> output) {
  final outputType = asString(output['output_type']) ?? 'stream';
  if (outputType == 'display_data' || outputType == 'execute_result') {
    final rich = _buildRichOutput(output);
    if (rich != null) return rich;
  }
  final kind = notebookOutputKind(output);
  final text = notebookOutputText(output).trimRight();
  if (text.isEmpty) return const SizedBox.shrink();
  final color = switch (kind) {
    'error' => _danger,
    'stderr' => _warnInk,
    'result' => _ink,
    _ => _codeText,
  };
  return _box(
    color: kind == 'error' ? const Color(0xFF1E1414) : _codeBg,
    border: kind == 'error'
        ? _danger
        : kind == 'result'
        ? _accent
        : _border,
    child: SelectableText(
      text,
      style: TextStyle(
        fontFamily: 'monospace',
        fontSize: 12,
        height: 1.35,
        color: color,
      ),
    ),
  );
}

Widget _box({required Color color, required Color border, required Widget child}) {
  return Container(
    width: double.infinity,
    margin: const EdgeInsets.fromLTRB(8, 0, 8, 6),
    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
    decoration: BoxDecoration(
      color: color,
      borderRadius: BorderRadius.circular(3),
      border: Border(left: BorderSide(width: 2, color: border)),
    ),
    child: child,
  );
}

String _valueText(Object? value) {
  if (value is String) return value;
  if (value is List) return value.join();
  return '';
}

Widget? _buildRichOutput(Map<String, dynamic> output) {
  final data = asMap(output['data']);
  final png = _decodeBase64(_valueText(data['image/png']));
  if (png != null && png.isNotEmpty) {
    return _box(
      color: _codeBg,
      border: _accent,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 420),
        child: Image.memory(
          Uint8List.fromList(png),
          fit: BoxFit.contain,
          gaplessPlayback: true,
          errorBuilder: (context, error, stackTrace) => SelectableText(
            '[image/png]',
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 12,
              color: _muted,
            ),
          ),
        ),
      ),
    );
  }
  final jpeg = _decodeBase64(_valueText(data['image/jpeg']));
  if (jpeg != null && jpeg.isNotEmpty) {
    return _box(
      color: _codeBg,
      border: _accent,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 420),
        child: Image.memory(
          Uint8List.fromList(jpeg),
          fit: BoxFit.contain,
          gaplessPlayback: true,
          errorBuilder: (context, error, stackTrace) => SelectableText(
            '[image/jpeg]',
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 12,
              color: _muted,
            ),
          ),
        ),
      ),
    );
  }
  final svg = _valueText(data['image/svg+xml']).trim();
  if (svg.isNotEmpty) {
    final widget = _svgWidget(svg);
    if (widget != null) {
      return _box(
        color: Colors.white,
        border: _accent,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 460, minHeight: 24),
          child: widget,
        ),
      );
    }
  }
  final markdown = _valueText(data['text/markdown']).trim();
  if (markdown.isNotEmpty) {
    return _box(
      color: _codeBg,
      border: _accent,
      child: MarkdownView(markdown),
    );
  }
  final html = _valueText(data['text/html']).trim();
  if (html.isNotEmpty) {
    final svgInHtml = _extractSvg(html);
    if (svgInHtml != null) {
      final widget = _svgWidget(svgInHtml);
      if (widget != null) {
        return _box(
          color: Colors.white,
          border: _accent,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 460, minHeight: 24),
            child: widget,
          ),
        );
      }
    }
    final tables = _parseHtmlTables(html);
    if (tables.isNotEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final table in tables)
            _box(
              color: _codeBg,
              border: _accent,
              child: _HtmlTableView(table: table),
            ),
        ],
      );
    }
    final plain = _stripHtml(html).trim();
    if (plain.isNotEmpty) {
      return _box(
        color: _codeBg,
        border: _accent,
        child: SelectableText(
          plain,
          style: const TextStyle(
            fontFamily: 'monospace',
            fontSize: 12,
            height: 1.35,
            color: _codeText,
          ),
        ),
      );
    }
  }
  final json = data['application/json'];
  if (json != null) {
    final text = _valueText(json);
    if (text.isNotEmpty) {
      return _box(
        color: _codeBg,
        border: _accent,
        child: SelectableText(
          text,
          style: const TextStyle(
            fontFamily: 'monospace',
            fontSize: 12,
            color: _codeText,
          ),
        ),
      );
    }
  }
  final latex = _valueText(data['text/latex']).trim();
  if (latex.isNotEmpty) {
    return _box(
      color: _codeBg,
      border: _accent,
      child: SelectableText(
        latex,
        style: const TextStyle(
          fontFamily: 'monospace',
          fontSize: 12,
          color: _codeText,
        ),
      ),
    );
  }
  return null;
}

Widget? _svgWidget(String svg) {
  if (!svg.contains('<svg')) return null;
  return SvgPicture.string(
    svg,
    fit: BoxFit.contain,
    errorBuilder: (context, error, stackTrace) => Padding(
      padding: const EdgeInsets.all(6),
      child: Text(
        '[image/svg+xml]',
        style: const TextStyle(
          fontFamily: 'monospace',
          fontSize: 12,
          color: _muted,
        ),
      ),
    ),
  );
}

List<int>? _decodeBase64(String value) {
  if (value.isEmpty) return null;
  try {
    return base64Decode(value.replaceAll(RegExp(r'\s+'), ''));
  } catch (_) {
    return null;
  }
}

String? _extractSvg(String html) {
  final match = RegExp(
    r'<svg[\s\S]*?</svg>',
    caseSensitive: false,
  ).firstMatch(html);
  return match?.group(0);
}

class _HtmlTable {
  _HtmlTable(this.headers, this.rows);
  final List<String> headers;
  final List<List<String>> rows;
}

List<_HtmlTable> _parseHtmlTables(String html) {
  final tables = <_HtmlTable>[];
  final tableRegex = RegExp(
    r'<table[^>]*>([\s\S]*?)</table>',
    caseSensitive: false,
  );
  final rowRegex = RegExp(
    r'<tr[^>]*>([\s\S]*?)</tr>',
    caseSensitive: false,
  );
  final cellRegex = RegExp(
    r'<t([hd])[^>]*>([\s\S]*?)</t[hd]>',
    caseSensitive: false,
  );
  for (final tableMatch in tableRegex.allMatches(html)) {
    final body = tableMatch.group(1) ?? '';
    final parsedRows = <List<String>>[];
    final headerFlags = <bool>[];
    for (final rowMatch in rowRegex.allMatches(body)) {
      final rowHtml = rowMatch.group(1) ?? '';
      final cells = <String>[];
      var anyHeader = false;
      for (final cellMatch in cellRegex.allMatches(rowHtml)) {
        final tag = (cellMatch.group(1) ?? '').toLowerCase();
        if (tag == 'h') anyHeader = true;
        cells.add(_stripHtml(cellMatch.group(2) ?? '').trim());
      }
      if (cells.isEmpty) continue;
      parsedRows.add(cells);
      headerFlags.add(anyHeader);
    }
    if (parsedRows.isEmpty) continue;
    List<String> headers = const [];
    var rows = parsedRows;
    if (headerFlags.isNotEmpty && headerFlags.first) {
      headers = parsedRows.first;
      rows = parsedRows.skip(1).toList();
    }
    if (headers.isEmpty && rows.isNotEmpty) {
      final width = rows.fold<int>(
        0,
        (maxWidth, row) => row.length > maxWidth ? row.length : maxWidth,
      );
      headers = List.generate(width, (i) => '${i + 1}');
    }
    tables.add(_HtmlTable(headers, rows));
  }
  return tables;
}

class _HtmlTableView extends StatelessWidget {
  const _HtmlTableView({required this.table});

  final _HtmlTable table;

  @override
  Widget build(BuildContext context) {
    final columnCount = [
      table.headers.length,
      ...table.rows.map((r) => r.length),
    ].fold<int>(0, (max, len) => len > max ? len : max);
    if (columnCount == 0) return const SizedBox.shrink();
    String cell(List<String> row, int index) =>
        index < row.length ? row[index] : '';
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Table(
        defaultColumnWidth: const IntrinsicColumnWidth(),
        border: TableBorder.all(color: _border, width: 0.5),
        children: [
          if (table.headers.isNotEmpty)
            TableRow(
              decoration: const BoxDecoration(color: Palette.field),
              children: [
                for (var i = 0; i < columnCount; i++)
                  _cellWidget(cell(table.headers, i), header: true),
              ],
            ),
          for (final row in table.rows)
            TableRow(
              children: [
                for (var i = 0; i < columnCount; i++)
                  _cellWidget(cell(row, i), header: false),
              ],
            ),
        ],
      ),
    );
  }

  Widget _cellWidget(String text, {required bool header}) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 12,
          height: 1.3,
          color: header ? _ink : _codeText,
          fontWeight: header ? FontWeight.w600 : FontWeight.w400,
        ),
      ),
    );
  }
}

String _stripHtml(String html) {
  var text = html
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
      .replaceAll(
        RegExp(r'</(p|div|li|tr|h[1-6])>', caseSensitive: false),
        '\n',
      )
      .replaceAll(RegExp(r'<[^>]+>'), '');
  text = _decodeHtmlEntities(text);
  return text
      .split('\n')
      .map((line) => line.replaceAll(RegExp(r'[ \t]+'), ' ').trim())
      .where((line) => line.isNotEmpty)
      .join('\n');
}

String _decodeHtmlEntities(String text) {
  var out = text
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&apos;', "'")
      .replaceAll('&amp;', '&');
  out = out.replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'), (match) {
    final code = int.tryParse(match.group(1) ?? '', radix: 16);
    if (code == null) return match.group(0) ?? '';
    try {
      return String.fromCharCode(code);
    } catch (_) {
      return match.group(0) ?? '';
    }
  });
  out = out.replaceAllMapped(RegExp(r'&#(\d+);'), (match) {
    final code = int.tryParse(match.group(1) ?? '');
    if (code == null) return match.group(0) ?? '';
    try {
      return String.fromCharCode(code);
    } catch (_) {
      return match.group(0) ?? '';
    }
  });
  return out;
}
