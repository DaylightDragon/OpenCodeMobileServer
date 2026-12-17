class DocLine {
  const DocLine(this.text, {this.page});
  final String text;
  final int? page;

  Map<String, dynamic> toJson() => {'t': text, if (page != null) 'p': page};

  factory DocLine.fromJson(Map<String, dynamic> json) =>
      DocLine((json['t'] ?? '').toString(), page: (json['p'] as num?)?.toInt());
}

class DocOutlineEntry {
  const DocOutlineEntry(this.title, {this.line, this.page, this.depth = 0});

  final String title;
  final int? line;
  final int? page;
  final int depth;

  Map<String, dynamic> toJson() => {
    'title': title,
    if (line != null) 'line': line,
    if (page != null) 'page': page,
    if (depth != 0) 'depth': depth,
  };

  factory DocOutlineEntry.fromJson(Map<String, dynamic> json) =>
      DocOutlineEntry(
        (json['title'] ?? '').toString(),
        line: (json['line'] as num?)?.toInt(),
        page: (json['page'] as num?)?.toInt(),
        depth: (json['depth'] as num?)?.toInt() ?? 0,
      );
}

/// Uniform extracted-text view over plain text and binary documents.
/// Lines keep one-based section/page numbers where the format has them.
class ExtractedDocument {
  const ExtractedDocument({
    required this.format,
    this.lines = const [],
    this.outline = const [],
    this.metadata = const {},
    this.warnings = const [],
    this.sectionKind = '',
    this.sectionNames = const [],
    this.truncated = false,
  });

  final String format;
  final List<DocLine> lines;
  final List<DocOutlineEntry> outline;
  final Map<String, String> metadata;
  final List<String> warnings;
  final String sectionKind; // page, slide, sheet, section, chapter
  final List<String> sectionNames;
  final bool truncated;

  String get text => lines.map((line) => line.text).join('\n');

  int? get sectionCount {
    var max = 0;
    for (final line in lines) {
      final p = line.page;
      if (p != null && p > max) max = p;
    }
    for (final entry in outline) {
      final p = entry.page;
      if (p != null && p > max) max = p;
    }
    return max == 0 ? null : max;
  }

  int? firstLineForPage(int page) {
    for (var i = 0; i < lines.length; i++) {
      if (lines[i].page == page) return i + 1;
    }
    return null;
  }

  String sectionMarker(int page) {
    final label = sectionKind.isEmpty ? 'page' : sectionKind;
    final names = page >= 1 && page <= sectionNames.length
        ? sectionNames[page - 1]
        : null;
    final suffix = names == null || names.isEmpty ? '' : ': $names';
    return '=== $label $page$suffix ===';
  }

  String renderPlainText() {
    final out = StringBuffer();
    int? previousPage;
    for (final line in lines) {
      if (line.page != null && line.page != previousPage) {
        if (out.isNotEmpty) out.writeln();
        out.writeln(sectionMarker(line.page!));
        previousPage = line.page;
      }
      out.writeln(line.text);
    }
    return out.toString().trimRight();
  }

  Map<String, dynamic> toJson() => {
    'format': format,
    'lines': [for (final line in lines) line.toJson()],
    'outline': [for (final entry in outline) entry.toJson()],
    'metadata': metadata,
    'warnings': warnings,
    if (sectionKind.isNotEmpty) 'sectionKind': sectionKind,
    if (sectionNames.isNotEmpty) 'sectionNames': sectionNames,
    if (truncated) 'truncated': true,
  };

  factory ExtractedDocument.fromJson(Map<String, dynamic> json) =>
      ExtractedDocument(
        format: (json['format'] ?? 'text').toString(),
        lines: [
          for (final item in (json['lines'] as List? ?? const []))
            DocLine.fromJson(Map<String, dynamic>.from(item as Map)),
        ],
        outline: [
          for (final item in (json['outline'] as List? ?? const []))
            DocOutlineEntry.fromJson(Map<String, dynamic>.from(item as Map)),
        ],
        metadata: {
          for (final entry in (json['metadata'] as Map? ?? const {}).entries)
            entry.key.toString(): entry.value.toString(),
        },
        warnings: [
          for (final item in (json['warnings'] as List? ?? const []))
            item.toString(),
        ],
        sectionKind: (json['sectionKind'] ?? '').toString(),
        sectionNames: [
          for (final item in (json['sectionNames'] as List? ?? const []))
            item.toString(),
        ],
        truncated: json['truncated'] == true,
      );
}
