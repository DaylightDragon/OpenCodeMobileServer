import 'document_text.dart';
import 'zip_support.dart';

class TextSink {
  TextSink(this.limits, {this.format = 'text'});

  final ExtractionLimits limits;
  final String format;
  final List<DocLine> lines = [];
  final List<DocOutlineEntry> outline = [];
  final Map<String, String> metadata = {};
  final List<String> warnings = [];
  int chars = 0;
  bool truncated = false;

  bool addLine(String raw, {int? page, bool trim = true}) {
    if (truncated) return false;
    final line = trim ? raw.trimRight() : raw;
    if (line.trim().isEmpty) return false;
    if (chars + line.length + 1 > limits.maxChars) {
      truncated = true;
      return false;
    }
    lines.add(DocLine(line, page: page));
    chars += line.length + 1;
    return true;
  }

  int get nextLineNumber => lines.length + 1;

  void addPlaceholder(int page, String text) {
    if (truncated) return;
    if (chars + text.length + 1 > limits.maxChars) {
      truncated = true;
      return;
    }
    lines.add(DocLine(text, page: page));
    chars += text.length + 1;
  }

  void addOutline(String title, {int? line, int? page, int depth = 0}) {
    final clean = title.trim();
    if (clean.isEmpty || outline.length >= 200) return;
    outline.add(DocOutlineEntry(clean, line: line, page: page, depth: depth));
  }

  ExtractedDocument build({
    String sectionKind = '',
    List<String> sectionNames = const [],
    List<String> extraWarnings = const [],
  }) {
    final allWarnings = <String>[
      for (final warning in [...warnings, ...extraWarnings])
        if (warning.isNotEmpty)
          warning.length > 240 ? '${warning.substring(0, 240)}…' : warning,
    ];
    if (allWarnings.length > 20) {
      allWarnings.removeRange(20, allWarnings.length);
    }
    if (truncated) {
      allWarnings.add(
        'Document was truncated after ${limits.maxChars} characters.',
      );
    }
    return ExtractedDocument(
      format: format,
      lines: List.unmodifiable(lines),
      outline: List.unmodifiable(outline),
      metadata: Map.unmodifiable(metadata),
      warnings: List.unmodifiable(allWarnings),
      sectionKind: sectionKind,
      sectionNames: List.unmodifiable(sectionNames),
      truncated: truncated,
    );
  }
}
