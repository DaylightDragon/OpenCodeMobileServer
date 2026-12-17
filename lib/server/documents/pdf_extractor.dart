import 'dart:typed_data';

import 'package:pdf_document/pdf_document.dart';
import 'package:pdf_graphics/pdf_graphics.dart';

import 'document_text.dart';
import 'text_sink.dart';
import 'zip_support.dart';

ExtractedDocument extractPdf(
  Uint8List bytes, {
  ExtractionLimits limits = defaultExtractionLimits,
}) {
  final PdfDocument document;
  try {
    document = PdfDocument.open(bytes);
  } catch (error) {
    final text = error.toString();
    if (text.toLowerCase().contains('password')) {
      throw DocumentExtractionException(
        'PDF is encrypted/password-protected and cannot be read without a password.',
      );
    }
    throw DocumentExtractionException('Could not parse PDF: $text');
  }

  final sink = TextSink(limits, format: 'pdf');
  try {
    final info = document.info;
    void putMeta(String key, List<String> sourceKeys) {
      for (final source in sourceKeys) {
        final value = info[source]?.trim();
        if (value != null && value.isNotEmpty) {
          sink.metadata[key] = value;
          return;
        }
      }
    }

    putMeta('title', ['Title', 'title']);
    putMeta('author', ['Author', 'author']);
    putMeta('subject', ['Subject', 'subject']);
    putMeta('creator', ['Creator', 'creator']);
  } catch (_) {}

  final pageCount = document.pageCount;
  final pageFirstLine = <int, int>{};
  var emptyPages = 0;
  final extractedPages = pageCount > limits.maxPages
      ? limits.maxPages
      : pageCount;
  final hitPageLimit = pageCount > limits.maxPages;
  if (hitPageLimit) {
    sink.warnings.add(
      'Only the first $extractedPages of $pageCount pages were extracted.',
    );
  }

  for (var index = 0; index < extractedPages; index++) {
    if (sink.truncated) break;
    final pageNumber = index + 1;
    String pageText = '';
    try {
      pageText = PdfTextExtractor.extract(document, index).text;
    } catch (error) {
      sink.warnings.add('Page $pageNumber could not be extracted: $error');
    }
    var pageLines = 0;
    final lines = pageText.split('\n');
    for (final raw in lines) {
      if (sink.truncated) break;
      final clean = raw.trimRight().replaceAll(RegExp(r'[ \t]{2,}'), ' ');
      if (clean.trim().isEmpty) continue;
      if (!sink.addLine(clean, page: pageNumber)) break;
      pageLines++;
      pageFirstLine.putIfAbsent(pageNumber, () => sink.nextLineNumber - 1);
    }
    if (pageLines == 0) {
      emptyPages++;
      if (!sink.truncated) {
        sink.addPlaceholder(
          pageNumber,
          '[no extractable text on page $pageNumber]',
        );
        pageFirstLine.putIfAbsent(pageNumber, () => sink.nextLineNumber - 1);
      }
    }
  }

  if (hitPageLimit) sink.truncated = true;
  if (emptyPages > 0) {
    sink.warnings.add(
      '$emptyPages page(s) have no extractable text (likely scanned images; OCR is not available).',
    );
  }

  // Use PDF bookmarks when present; otherwise offer one entry per page.
  var usedBookmarks = false;
  try {
    final outline = PdfOutline.of(document);
    if (outline.items.isNotEmpty) {
      usedBookmarks = true;
      void walk(List<PdfOutlineItem> items, int depth) {
        for (final item in items) {
          if (sink.outline.length >= 200) return;
          final page = item.destination == null
              ? null
              : item.destination!.pageIndex + 1;
          final line = page == null ? null : pageFirstLine[page];
          sink.addOutline(item.title, line: line, page: page, depth: depth);
          if (item.children.isNotEmpty) walk(item.children, depth + 1);
        }
      }

      walk(outline.items, 0);
    }
  } catch (_) {
    usedBookmarks = false;
  }
  if (!usedBookmarks) {
    for (var page = 1; page <= extractedPages; page++) {
      if (sink.outline.length >= 200) break;
      final lineNumber = pageFirstLine[page];
      if (lineNumber == null) continue;
      final index = lineNumber - 1;
      if (index < 0 || index >= sink.lines.length) continue;
      sink.addOutline(sink.lines[index].text, line: lineNumber, page: page);
    }
  }

  if (sink.lines.isEmpty) {
    sink.warnings.add('No extractable text found in PDF.');
  }
  return sink.build(sectionKind: 'page');
}
