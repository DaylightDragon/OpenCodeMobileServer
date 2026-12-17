import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:xml/xml_events.dart';

import 'document_text.dart';
import 'text_sink.dart';
import 'zip_support.dart';

String? _eventAttr(XmlStartElementEvent event, String localName) {
  for (final attribute in event.attributes) {
    if (attribute.localName == localName && attribute.name != localName) {
      return attribute.value;
    }
  }
  for (final attribute in event.attributes) {
    if (attribute.localName == localName) return attribute.value;
  }
  return null;
}

String _detectOdfKind(Archive archive, ExtractionLimits limits) {
  final mimeEntry = findZipEntry(archive, 'mimetype');
  if (mimeEntry != null) {
    try {
      final mime = utf8
          .decode(
            readZipEntryChecked(mimeEntry, limits: limits),
            allowMalformed: true,
          )
          .trim();
      if (mime.endsWith('opendocument.text')) return 'odt';
      if (mime.endsWith('opendocument.spreadsheet')) return 'ods';
      if (mime.endsWith('opendocument.presentation')) return 'odp';
    } catch (_) {}
  }
  final contentEntry = findZipEntry(archive, 'content.xml');
  if (contentEntry == null) {
    throw DocumentExtractionException(
      'Not an OpenDocument file (missing content.xml).',
    );
  }
  final xml = readZipTextChecked(archive, 'content.xml', limits: limits);
  var inBody = false;
  for (final event in parseEvents(xml)) {
    if (event is XmlStartElementEvent) {
      if (event.localName == 'body') {
        inBody = true;
      } else if (inBody) {
        if (event.localName == 'text') return 'odt';
        if (event.localName == 'spreadsheet') return 'ods';
        if (event.localName == 'presentation') return 'odp';
      }
    }
  }
  throw DocumentExtractionException('Unsupported OpenDocument type.');
}

void _readOdfMeta(Archive archive, TextSink sink, ExtractionLimits limits) {
  final entry = findZipEntry(archive, 'meta.xml');
  if (entry == null) return;
  try {
    final xml = readZipTextChecked(archive, 'meta.xml', limits: limits);
    String? captureKey;
    final buffer = StringBuffer();
    for (final event in parseEvents(xml)) {
      if (event is XmlStartElementEvent) {
        final local = event.localName;
        if (local == 'title' || local == 'creator' || local == 'subject') {
          captureKey = local == 'creator' ? 'author' : local;
          buffer.clear();
        }
      } else if (event is XmlTextEvent || event is XmlCDATAEvent) {
        if (captureKey != null) {
          buffer.write(
            event is XmlTextEvent
                ? event.value
                : (event as XmlCDATAEvent).value,
          );
        }
      } else if (event is XmlEndElementEvent) {
        if (captureKey != null &&
            event.localName ==
                (captureKey == 'author' ? 'creator' : captureKey)) {
          final value = buffer.toString().trim();
          if (value.isNotEmpty) {
            sink.metadata.putIfAbsent(captureKey, () => value);
          }
          captureKey = null;
          buffer.clear();
        }
      }
    }
  } catch (_) {}
}

class _OdfParagraph {
  final StringBuffer text = StringBuffer();
  int headingLevel = 0;
}

ExtractedDocument extractOdf(
  Uint8List bytes, {
  ExtractionLimits limits = defaultExtractionLimits,
}) {
  final archive = decodeZipChecked(bytes, limits: limits);
  if (findZipEntry(archive, 'content.xml') == null) {
    throw DocumentExtractionException(
      'Not an OpenDocument file (missing content.xml).',
    );
  }
  final kind = _detectOdfKind(archive, limits);
  final sink = TextSink(limits, format: kind);
  _readOdfMeta(archive, sink, limits);
  final xml = readZipTextChecked(archive, 'content.xml', limits: limits);

  final paragraphs = <_OdfParagraph>[];
  final cellParts = <String>[];
  final rowCells = <String>[];
  var tableDepth = 0;
  var cellDepth = 0;
  var paragraphDepth = 0;
  var currentPage = 0;
  var cellRepeat = 1;
  var rowRepeat = 1;
  final sectionNames = <String>[];
  final isOdt = kind == 'odt';
  final isOds = kind == 'ods';
  final isOdp = kind == 'odp';
  var pageStartedLine = 1;
  var pageHadText = false;

  void flushParagraph(_OdfParagraph paragraph) {
    final text = paragraph.text.toString();
    final chunks = text.split('\n');
    for (final chunk in chunks) {
      final clean = chunk.trimRight();
      if (clean.trim().isEmpty) continue;
      if (isOds && cellDepth > 0) {
        cellParts.add(clean.trim());
      } else if (!isOds && tableDepth > 0 && cellDepth > 0) {
        cellParts.add(clean.trim());
      } else {
        final page = isOdp || isOds ? currentPage : null;
        if (sink.addLine(clean, page: page)) {
          if (isOdp) {
            if (!pageHadText) {
              sectionNames[currentPage - 1] = clean.trim();
              sink.addOutline(
                clean.trim(),
                line: sink.nextLineNumber - 1,
                page: currentPage,
              );
            }
            pageHadText = true;
          } else if (isOdt && paragraph.headingLevel > 0) {
            sink.addOutline(
              clean.trim(),
              line: sink.nextLineNumber - 1,
              depth: paragraph.headingLevel - 1,
            );
          }
        }
      }
      if (sink.truncated) break;
    }
  }

  for (final event in parseEvents(xml)) {
    if (sink.truncated) break;
    if (event is XmlStartElementEvent) {
      final local = event.localName;
      if (isOdp && local == 'page' && !event.isSelfClosing) {
        currentPage++;
        if (currentPage > limits.maxPages) {
          sink.truncated = true;
          break;
        }
        sectionNames.add('');
        pageStartedLine = sink.nextLineNumber;
        pageHadText = false;
      } else if (isOds && local == 'table') {
        currentPage++;
        if (currentPage > limits.maxPages) {
          sink.truncated = true;
          break;
        }
        sectionNames.add(_eventAttr(event, 'name') ?? 'Sheet $currentPage');
        pageStartedLine = sink.nextLineNumber;
      } else if (isOds && local == 'table-row' && !event.isSelfClosing) {
        rowCells.clear();
        rowRepeat =
            int.tryParse(_eventAttr(event, 'number-rows-repeated') ?? '') ?? 1;
        if (rowRepeat < 1) rowRepeat = 1;
      } else if (isOds &&
          (local == 'table-cell' || local == 'covered-table-cell') &&
          !event.isSelfClosing) {
        cellDepth++;
        cellParts.clear();
        cellRepeat =
            int.tryParse(_eventAttr(event, 'number-columns-repeated') ?? '') ??
            1;
        if (cellRepeat < 1) cellRepeat = 1;
      } else if (!isOds && local == 'table' && !event.isSelfClosing) {
        tableDepth++;
      } else if (!isOds && local == 'table-cell' && !event.isSelfClosing) {
        tableDepth = tableDepth > 0 ? tableDepth : 1;
        cellDepth++;
        cellParts.clear();
      } else if (!isOds && local == 'table-row' && !event.isSelfClosing) {
        rowCells.clear();
      } else if ((local == 'p' || local == 'h') && !event.isSelfClosing) {
        paragraphDepth++;
        final paragraph = _OdfParagraph();
        if (local == 'h') {
          paragraph.headingLevel =
              int.tryParse(_eventAttr(event, 'outline-level') ?? '') ?? 1;
        }
        paragraphs.add(paragraph);
      } else if (local == 's' && paragraphs.isNotEmpty) {
        final count = int.tryParse(_eventAttr(event, 'c') ?? '') ?? 1;
        paragraphs.last.text.write(' ' * count.clamp(1, 20));
      } else if (local == 'tab' && paragraphs.isNotEmpty) {
        paragraphs.last.text.write('\t');
      } else if (local == 'line-break' && paragraphs.isNotEmpty) {
        paragraphs.last.text.write('\n');
      }
    } else if (event is XmlTextEvent || event is XmlCDATAEvent) {
      if (paragraphDepth > 0 && paragraphs.isNotEmpty) {
        paragraphs.last.text.write(
          event is XmlTextEvent ? event.value : (event as XmlCDATAEvent).value,
        );
      }
    } else if (event is XmlEndElementEvent) {
      final local = event.localName;
      if (local == 'p' || local == 'h') {
        if (paragraphs.isNotEmpty) {
          final paragraph = paragraphs.removeLast();
          if (paragraphDepth > 0) paragraphDepth--;
          flushParagraph(paragraph);
        }
      } else if (isOds &&
          (local == 'table-cell' || local == 'covered-table-cell')) {
        if (cellDepth > 0) {
          cellDepth--;
          final text = cellParts.join(' ').trim();
          if (text.isNotEmpty) {
            final repeat = cellRepeat > 50 ? 50 : cellRepeat;
            for (var i = 0; i < repeat; i++) {
              rowCells.add(text);
            }
          }
          cellParts.clear();
        }
      } else if (isOds && local == 'table-row') {
        if (rowCells.isNotEmpty) {
          final row = rowCells.join(' | ');
          final repeat = rowRepeat > 50 ? 50 : rowRepeat;
          for (var i = 0; i < repeat; i++) {
            if (!sink.addLine(row, page: currentPage)) break;
          }
          rowCells.clear();
        }
      } else if (isOds && local == 'table') {
        if (sink.lines.length < pageStartedLine) {
          sink.addPlaceholder(currentPage, '[sheet has no cached values]');
        }
        sink.addOutline(
          sectionNames.length >= currentPage
              ? sectionNames[currentPage - 1]
              : 'Sheet $currentPage',
          line: sink.lines.length >= pageStartedLine ? pageStartedLine : null,
          page: currentPage,
        );
      } else if (!isOds && local == 'table-cell') {
        if (cellDepth > 0) {
          cellDepth--;
          final text = cellParts.join(' ').trim();
          if (text.isNotEmpty) rowCells.add(text);
          cellParts.clear();
        }
      } else if (!isOds && local == 'table-row') {
        if (rowCells.isNotEmpty) {
          sink.addLine(rowCells.join(' | '));
          rowCells.clear();
        }
      } else if (!isOds && local == 'table' && tableDepth > 0) {
        tableDepth--;
      } else if (isOdp && local == 'page') {
        if (sink.lines.length < pageStartedLine) {
          sink.addPlaceholder(currentPage, '[slide has no extractable text]');
        }
      }
    }
  }
  if (sink.lines.isEmpty) {
    sink.warnings.add('No extractable text found in ${kind.toUpperCase()}.');
  }
  return sink.build(
    sectionKind: isOdp ? 'slide' : (isOds ? 'sheet' : ''),
    sectionNames: sectionNames,
  );
}
