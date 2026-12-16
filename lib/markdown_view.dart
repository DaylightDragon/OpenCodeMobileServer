import 'package:flutter/material.dart';

import 'palette.dart';

/// Lightweight Markdown renderer for notes (headings, lists, checkboxes, code, quotes, tables).
class MarkdownView extends StatelessWidget {
  const MarkdownView(this.text, {super.key, this.baseStyle});

  final String text;
  final TextStyle? baseStyle;

  static const _muted = Palette.muted;
  static const _codeBg = Palette.codeBg;
  static const _border = Palette.border;
  static const _accent = Palette.accent;

  @override
  Widget build(BuildContext context) {
    final style =
        (baseStyle ??
                const TextStyle(fontSize: 14, height: 1.45, color: Palette.ink))
            .copyWith(decoration: TextDecoration.none);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: _parseBlocks(context, style),
    );
  }

  List<Widget> _parseBlocks(BuildContext context, TextStyle base) {
    final lines = text.replaceAll('\r\n', '\n').split('\n');
    final widgets = <Widget>[];
    var i = 0;
    while (i < lines.length) {
      final line = lines[i];
      // Fenced code block
      if (line.trimLeft().startsWith('```')) {
        final buffer = StringBuffer();
        i++;
        while (i < lines.length && !lines[i].trimLeft().startsWith('```')) {
          buffer.writeln(lines[i]);
          i++;
        }
        if (i < lines.length) i++;
        widgets.add(
          Container(
            width: double.infinity,
            margin: const EdgeInsets.symmetric(vertical: 6),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: _codeBg,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: _border),
            ),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: SelectableText(
                buffer.toString().trimRight(),
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12.5,
                  height: 1.4,
                  color: Palette.codeText,
                ),
              ),
            ),
          ),
        );
        continue;
      }
      // Table
      if (_isTableHeader(lines, i)) {
        final header = _tableCells(lines[i]);
        i += 2;
        final rows = <List<String>>[];
        while (i < lines.length &&
            lines[i].contains('|') &&
            lines[i].trim().isNotEmpty) {
          rows.add(_tableCells(lines[i]));
          i++;
        }
        widgets.add(
          Container(
            margin: const EdgeInsets.symmetric(vertical: 6),
            decoration: BoxDecoration(
              border: Border.all(color: _border),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Table(
              border: TableBorder(
                horizontalInside: const BorderSide(color: _border),
                verticalInside: const BorderSide(color: _border),
                borderRadius: BorderRadius.circular(8),
              ),
              defaultVerticalAlignment: TableCellVerticalAlignment.middle,
              children: [
                TableRow(
                  decoration: const BoxDecoration(color: Palette.field),
                  children: header
                      .map(
                        (cell) => _cell(
                          cell,
                          base.copyWith(fontWeight: FontWeight.w600),
                        ),
                      )
                      .toList(),
                ),
                for (final row in rows)
                  TableRow(
                    children: List.generate(
                      header.length,
                      (idx) => _cell(idx < row.length ? row[idx] : '', base),
                    ),
                  ),
              ],
            ),
          ),
        );
        continue;
      }
      // Heading
      final heading = RegExp(r'^(#{1,6})\s+(.*)$').firstMatch(line);
      if (heading != null) {
        final level = heading.group(1)!.length;
        final sizes = [22.0, 19.0, 16.5, 15.0, 14.0, 13.5];
        widgets.add(
          Padding(
            padding: EdgeInsets.only(top: level <= 2 ? 10 : 8, bottom: 4),
            child: _inline(
              heading.group(2)!.trim(),
              base.copyWith(
                fontSize: sizes[level - 1],
                fontWeight: FontWeight.w700,
                height: 1.25,
                fontFamily: 'serif',
              ),
            ),
          ),
        );
        i++;
        continue;
      }
      // Horizontal rule
      if (RegExp(r'^\s*(-{3,}|\*{3,}|_{3,})\s*$').hasMatch(line)) {
        widgets.add(
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Divider(color: _border, height: 1),
          ),
        );
        i++;
        continue;
      }
      // Checkbox list
      final checkbox = RegExp(r'^\s*[-*+]\s+\[([ xX])\]\s+(.*)$')
          .firstMatch(line);
      if (checkbox != null) {
        final checked = checkbox.group(1)!.toLowerCase() == 'x';
        widgets.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    checked
                        ? Icons.check_box_rounded
                        : Icons.check_box_outline_blank_rounded,
                    size: 17,
                    color: checked ? _accent : _muted,
                  ),
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: _inline(
                    checkbox.group(2)!,
                    base.copyWith(
                      color: checked ? _muted : null,
                      decoration: checked ? TextDecoration.lineThrough : null,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
        i++;
        continue;
      }
      // Bullet list
      final bullet = RegExp(r'^(\s*)[-*+]\s+(.*)$').firstMatch(line);
      if (bullet != null) {
        final indent = bullet.group(1)!.length;
        widgets.add(
          Padding(
            padding: EdgeInsets.only(left: indent * 8.0 + 4, top: 2, bottom: 2),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 7),
                  child: Container(
                    width: 5,
                    height: 5,
                    decoration: const BoxDecoration(
                      color: _accent,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(child: _inline(bullet.group(2)!, base)),
              ],
            ),
          ),
        );
        i++;
        continue;
      }
      // Numbered list
      final numbered = RegExp(r'^(\s*)(\d+)[.)]\s+(.*)$').firstMatch(line);
      if (numbered != null) {
        final indent = numbered.group(1)!.length;
        widgets.add(
          Padding(
            padding: EdgeInsets.only(left: indent * 8.0 + 2, top: 2, bottom: 2),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 24,
                  child: Text(
                    '${numbered.group(2)}.',
                    style: base.copyWith(
                      color: _accent,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Expanded(child: _inline(numbered.group(3)!, base)),
              ],
            ),
          ),
        );
        i++;
        continue;
      }
      // Blockquote
      if (line.trimLeft().startsWith('>')) {
        final quote = <String>[];
        while (i < lines.length && lines[i].trimLeft().startsWith('>')) {
          quote.add(lines[i].trimLeft().replaceFirst(RegExp(r'^>\s?'), ''));
          i++;
        }
        widgets.add(
          Container(
            width: double.infinity,
            margin: const EdgeInsets.symmetric(vertical: 4),
            padding: const EdgeInsets.only(
              left: 10,
              top: 4,
              bottom: 4,
              right: 6,
            ),
            decoration: const BoxDecoration(
              border: Border(left: BorderSide(color: _accent, width: 3)),
            ),
            child: _inline(quote.join('\n'), base.copyWith(color: _muted)),
          ),
        );
        continue;
      }
      // Blank line
      if (line.trim().isEmpty) {
        i++;
        continue;
      }
      // Paragraph (collect until blank or block start)
      final para = <String>[line];
      i++;
      while (i < lines.length &&
          lines[i].trim().isNotEmpty &&
          !RegExp(r'^(#{1,6})\s+').hasMatch(lines[i]) &&
          !RegExp(r'^\s*[-*+]\s+').hasMatch(lines[i]) &&
          !RegExp(r'^\s*\d+[.)]\s+').hasMatch(lines[i]) &&
          !lines[i].trimLeft().startsWith('```') &&
          !lines[i].trimLeft().startsWith('>') &&
          !RegExp(r'^\s*(-{3,}|\*{3,}|_{3,})\s*$').hasMatch(lines[i])) {
        para.add(lines[i]);
        i++;
      }
      widgets.add(
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: _inline(para.join('\n'), base),
        ),
      );
    }
    if (widgets.isEmpty) {
      widgets.add(
        Text(
          'Пустая заметка',
          style: base.copyWith(color: _muted, fontStyle: FontStyle.italic),
        ),
      );
    }
    return widgets;
  }

  bool _isTableHeader(List<String> lines, int i) {
    if (i + 1 >= lines.length) return false;
    if (!lines[i].contains('|') || !lines[i + 1].contains('|')) return false;
    final sep = lines[i + 1].trim();
    return RegExp(r'^\|?\s*:?-{3,}:?\s*(\|\s*:?-{3,}:?\s*)+\|?$').hasMatch(sep);
  }

  List<String> _tableCells(String line) {
    var trimmed = line.trim();
    if (trimmed.startsWith('|')) trimmed = trimmed.substring(1);
    if (trimmed.endsWith('|')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed.split('|').map((s) => s.trim()).toList();
  }

  Widget _cell(String text, TextStyle style) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
    child: _inline(text, style.copyWith(fontSize: 12.5)),
  );

  Widget _inline(String text, TextStyle base) {
    final spans = <InlineSpan>[];
    final pattern = RegExp(
      r'(\*\*[^*]+\*\*|\*[^*\n]+\*|`[^`]+`|\[[^\]]+\]\([^)]+\))',
    );
    var index = 0;
    for (final match in pattern.allMatches(text)) {
      if (match.start > index) {
        spans.add(TextSpan(text: text.substring(index, match.start)));
      }
      final token = match.group(0)!;
      if (token.startsWith('**')) {
        spans.add(
          TextSpan(
            text: token.substring(2, token.length - 2),
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
        );
      } else if (token.startsWith('`')) {
        spans.add(
          TextSpan(
            text: token.substring(1, token.length - 1),
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 12.5,
              backgroundColor: _codeBg,
              color: _accent,
            ),
          ),
        );
      } else if (token.startsWith('[')) {
        final m = RegExp(r'^\[([^\]]+)\]\(([^)]+)\)$').firstMatch(token);
        spans.add(
          TextSpan(
            text: m?.group(1) ?? token,
            style: const TextStyle(
              color: _accent,
              decoration: TextDecoration.underline,
              decorationColor: _accent,
            ),
          ),
        );
      } else if (token.startsWith('*')) {
        spans.add(
          TextSpan(
            text: token.substring(1, token.length - 1),
            style: const TextStyle(fontStyle: FontStyle.italic),
          ),
        );
      }
      index = match.end;
    }
    if (index < text.length) spans.add(TextSpan(text: text.substring(index)));
    return Text.rich(TextSpan(style: base, children: spans));
  }
}
