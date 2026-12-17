import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:xml/xml.dart';
import 'package:xml/xml_events.dart';

import 'document_text.dart';
import 'text_sink.dart';
import 'zip_support.dart';

String? _attr(
  XmlStartElementEvent event,
  String localName, {
  String? exactName,
}) {
  for (final attribute in event.attributes) {
    if (exactName != null) {
      if (attribute.name == exactName) return attribute.value;
    } else if (attribute.localName == localName) {
      return attribute.value;
    }
  }
  return null;
}

String _eventText(XmlEvent event) => event is XmlTextEvent
    ? event.value
    : event is XmlCDATAEvent
    ? event.value
    : '';

String _xmlLocal(XmlElement element) => element.name.local;

String _xmlAttrLocal(XmlElement element, String localName) {
  for (final attribute in element.attributes) {
    if (attribute.name.local == localName) return attribute.value;
  }
  return '';
}

String resolveDocumentPath(String baseDir, String target) {
  var path = target.trim().replaceAll('\\', '/');
  if (path.startsWith('/')) path = path.substring(1);
  final parts = <String>[
    for (final part in baseDir.split('/'))
      if (part.isNotEmpty) part,
    for (final part in path.split('/'))
      if (part.isNotEmpty) part,
  ];
  final out = <String>[];
  for (final part in parts) {
    if (part == '.') continue;
    if (part == '..') {
      if (out.isEmpty) return '';
      out.removeLast();
    } else {
      out.add(part);
    }
  }
  return out.join('/');
}

Map<String, String> _parseRels(String xml) {
  final document = XmlDocument.parse(xml);
  final map = <String, String>{};
  for (final element in document.descendantElements) {
    if (_xmlLocal(element) != 'Relationship') continue;
    final id = _xmlAttrLocal(element, 'Id');
    final target = _xmlAttrLocal(element, 'Target');
    if (id.isNotEmpty && target.isNotEmpty) map[id] = target;
  }
  return map;
}

void _readCoreProperties(
  Archive archive,
  TextSink sink,
  ExtractionLimits limits,
) {
  final entry = findZipEntry(archive, 'docProps/core.xml');
  if (entry == null) return;
  try {
    final xml = readZipTextChecked(
      archive,
      'docProps/core.xml',
      limits: limits,
    );
    final document = XmlDocument.parse(xml);
    for (final element in document.descendantElements) {
      final local = _xmlLocal(element);
      final value = element.innerText.trim();
      if (value.isEmpty) continue;
      if (local == 'title' && !sink.metadata.containsKey('title')) {
        sink.metadata['title'] = value;
      } else if (local == 'creator' && !sink.metadata.containsKey('author')) {
        sink.metadata['author'] = value;
      } else if (local == 'subject' && !sink.metadata.containsKey('subject')) {
        sink.metadata['subject'] = value;
      } else if (local == 'created' && !sink.metadata.containsKey('created')) {
        sink.metadata['created'] = value;
      }
    }
  } catch (_) {
    // Metadata is optional; extraction still succeeds without it.
  }
}

ExtractedDocument extractDocx(
  Uint8List bytes, {
  ExtractionLimits limits = defaultExtractionLimits,
}) {
  final archive = decodeZipChecked(bytes, limits: limits);
  if (findZipEntry(archive, 'word/document.xml') == null) {
    throw DocumentExtractionException(
      'Not a DOCX document (missing word/document.xml).',
    );
  }
  final sink = TextSink(limits, format: 'docx');
  _readCoreProperties(archive, sink, limits);
  final headingLevels = <String, int>{};
  if (findZipEntry(archive, 'word/styles.xml') != null) {
    try {
      final xml = readZipTextChecked(
        archive,
        'word/styles.xml',
        limits: limits,
      );
      String? currentId;
      var currentLevel = 0;
      for (final event in parseEvents(xml)) {
        if (event is XmlStartElementEvent) {
          if (event.localName == 'style') {
            currentId = _attr(event, 'styleId');
            currentLevel = 0;
          } else if (currentId != null && event.localName == 'name') {
            final value = _attr(event, 'val') ?? '';
            final match = RegExp(
              r'(?:heading|заголовок)\s*(\d)',
              caseSensitive: false,
            ).firstMatch(value);
            if (match != null) {
              currentLevel = int.tryParse(match.group(1)!) ?? 1;
            }
          } else if (currentId != null && event.localName == 'outlineLvl') {
            final value = int.tryParse(_attr(event, 'val') ?? '');
            if (value != null && value >= 0 && value < 9) {
              currentLevel = value + 1;
            }
          }
        } else if (event is XmlEndElementEvent && event.localName == 'style') {
          if (currentId != null && currentLevel > 0) {
            headingLevels[currentId] = currentLevel;
          }
          currentId = null;
          currentLevel = 0;
        }
      }
    } catch (_) {
      // Style information is optional.
    }
  }

  final xml = readZipTextChecked(archive, 'word/document.xml', limits: limits);
  final paragraphStack = <_ParagraphBuilder>[];
  final cellParts = <String>[];
  final rowCells = <String>[];
  var tableDepth = 0;
  var cellDepth = 0;
  var textDepth = 0;
  var inInstrText = 0;

  void flushParagraph(_ParagraphBuilder paragraph) {
    final text = paragraph.text.toString();
    final chunks = text.split('\n');
    for (final chunk in chunks) {
      final clean = chunk.trimRight();
      if (clean.trim().isEmpty) continue;
      if (cellDepth > 0) {
        cellParts.add(clean.trim());
      } else {
        if (sink.addLine(clean)) {
          if (paragraph.headingLevel > 0) {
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
      switch (local) {
        case 'tbl':
          if (!event.isSelfClosing) tableDepth++;
        case 'tr':
          if (!event.isSelfClosing) rowCells.clear();
        case 'tc':
          if (!event.isSelfClosing) {
            cellDepth++;
            cellParts.clear();
          }
        case 'p':
          if (!event.isSelfClosing) paragraphStack.add(_ParagraphBuilder());
        case 'pStyle':
          if (paragraphStack.isNotEmpty) {
            final styleId = _attr(event, 'val') ?? '';
            final direct = RegExp(
              r'(?:heading|заголовок)\s*(\d)',
              caseSensitive: false,
            ).firstMatch(styleId);
            final level =
                headingLevels[styleId] ??
                (direct != null ? int.tryParse(direct.group(1)!) ?? 1 : 0);
            paragraphStack.last.headingLevel = level;
          }
        case 't':
          if (!event.isSelfClosing) textDepth++;
        case 'instrText':
          if (!event.isSelfClosing) inInstrText++;
        case 'tab':
          if (paragraphStack.isNotEmpty) paragraphStack.last.text.write('\t');
        case 'br':
        case 'cr':
          if (paragraphStack.isNotEmpty) paragraphStack.last.text.write('\n');
        case 'noBreakHyphen':
          if (paragraphStack.isNotEmpty) paragraphStack.last.text.write('-');
      }
    } else if (event is XmlTextEvent || event is XmlCDATAEvent) {
      if (textDepth > 0 && inInstrText == 0 && paragraphStack.isNotEmpty) {
        paragraphStack.last.text.write(_eventText(event));
      }
    } else if (event is XmlEndElementEvent) {
      final local = event.localName;
      switch (local) {
        case 't':
          if (textDepth > 0) textDepth--;
        case 'instrText':
          if (inInstrText > 0) inInstrText--;
        case 'p':
          if (paragraphStack.isNotEmpty) {
            final paragraph = paragraphStack.removeLast();
            flushParagraph(paragraph);
          }
        case 'tc':
          if (cellDepth > 0) {
            cellDepth--;
            final cellText = cellParts.join(' ').trim();
            if (cellText.isNotEmpty) rowCells.add(cellText);
            cellParts.clear();
          }
        case 'tr':
          if (tableDepth > 0 && rowCells.isNotEmpty) {
            sink.addLine(rowCells.join(' | '));
            rowCells.clear();
          }
        case 'tbl':
          if (tableDepth > 0) tableDepth--;
      }
    }
  }
  if (sink.lines.isEmpty) {
    sink.warnings.add('No extractable text found in DOCX.');
  }
  return sink.build();
}

class _ParagraphBuilder {
  final StringBuffer text = StringBuffer();
  int headingLevel = 0;
}

String? _relationshipIdAttribute(XmlElement element) {
  for (final attribute in element.attributes) {
    if (attribute.name.qualified.contains(':id')) return attribute.value;
  }
  return null;
}

List<String> _orderedPptxSlides(Archive archive, ExtractionLimits limits) {
  final presentation = findZipEntry(archive, 'ppt/presentation.xml');
  if (presentation == null) {
    throw DocumentExtractionException(
      'Not a PPTX document (missing ppt/presentation.xml).',
    );
  }
  final rels = <String, String>{};
  if (findZipEntry(archive, 'ppt/_rels/presentation.xml.rels') != null) {
    try {
      rels.addAll(
        _parseRels(
          readZipTextChecked(
            archive,
            'ppt/_rels/presentation.xml.rels',
            limits: limits,
          ),
        ),
      );
    } catch (_) {}
  }
  final targetByRel = <String, String>{};
  for (final entry in rels.entries) {
    final normalized = resolveDocumentPath('ppt', entry.value);
    if (normalized.isNotEmpty) targetByRel[entry.key] = normalized;
  }
  final ordered = <String>[];
  try {
    final xml = readZipTextChecked(
      archive,
      'ppt/presentation.xml',
      limits: limits,
    );
    final document = XmlDocument.parse(xml);
    for (final element in document.descendantElements) {
      if (_xmlLocal(element) != 'sldId') continue;
      final relId = _relationshipIdAttribute(element);
      if (relId == null) continue;
      final target = targetByRel[relId];
      if (target != null &&
          findZipEntry(archive, target) != null &&
          !ordered.contains(target)) {
        ordered.add(target);
      }
    }
  } catch (_) {
    // fall back to numeric order below
  }
  if (ordered.isEmpty) {
    final slides = <(int, String)>[];
    for (final file in archive) {
      final name = file.name;
      final match = RegExp(r'^ppt/slides/slide(\d+)\.xml$').firstMatch(name);
      if (match != null) {
        slides.add((int.parse(match.group(1)!), name));
      }
    }
    slides.sort((a, b) => a.$1.compareTo(b.$1));
    ordered.addAll(slides.map((e) => e.$2));
  }
  return ordered;
}

ExtractedDocument extractPptx(
  Uint8List bytes, {
  ExtractionLimits limits = defaultExtractionLimits,
}) {
  final archive = decodeZipChecked(bytes, limits: limits);
  final slides = _orderedPptxSlides(archive, limits);
  if (slides.isEmpty) {
    throw DocumentExtractionException('PPTX document has no slides.');
  }
  final sink = TextSink(limits, format: 'pptx');
  _readCoreProperties(archive, sink, limits);
  final sectionNames = <String>[];
  var slideNumber = 0;
  for (final slidePath in slides) {
    slideNumber++;
    if (slideNumber > limits.maxPages) {
      sink.truncated = true;
      break;
    }
    sectionNames.add('');
    final xml = readZipTextChecked(archive, slidePath, limits: limits);
    final paragraphs = <_ParagraphBuilder>[];
    var textDepth = 0;
    final slideStartLine = sink.nextLineNumber;
    var firstParagraph = true;
    for (final event in parseEvents(xml)) {
      if (sink.truncated) break;
      if (event is XmlStartElementEvent) {
        final local = event.localName;
        if (local == 'p' && !event.isSelfClosing) {
          paragraphs.add(_ParagraphBuilder());
        } else if (local == 't' && !event.isSelfClosing) {
          textDepth++;
        } else if (local == 'br' && paragraphs.isNotEmpty) {
          paragraphs.last.text.write('\n');
        } else if (local == 'tab' && paragraphs.isNotEmpty) {
          paragraphs.last.text.write('\t');
        }
      } else if (event is XmlTextEvent || event is XmlCDATAEvent) {
        if (textDepth > 0 && paragraphs.isNotEmpty) {
          paragraphs.last.text.write(_eventText(event));
        }
      } else if (event is XmlEndElementEvent) {
        final local = event.localName;
        if (local == 't' && textDepth > 0) {
          textDepth--;
        } else if (local == 'p' && paragraphs.isNotEmpty) {
          final paragraph = paragraphs.removeLast();
          for (final chunk in paragraph.text.toString().split('\n')) {
            final clean = chunk.trim();
            if (clean.isEmpty) continue;
            if (sink.addLine(clean, page: slideNumber)) {
              if (firstParagraph) {
                sink.addOutline(
                  clean,
                  line: sink.nextLineNumber - 1,
                  page: slideNumber,
                );
                sectionNames[slideNumber - 1] = clean;
              }
              firstParagraph = false;
            }
          }
        }
      }
    }
    if (sink.lines.length == slideStartLine - 1) {
      sink.addPlaceholder(slideNumber, '[slide has no extractable text]');
    }
  }
  if (sink.lines.isEmpty) {
    sink.warnings.add('No extractable text found in PPTX.');
  }
  return sink.build(sectionKind: 'slide', sectionNames: sectionNames);
}

List<_SheetRef> _orderedXlsxSheets(Archive archive, ExtractionLimits limits) {
  final workbookEntry = findZipEntry(archive, 'xl/workbook.xml');
  if (workbookEntry == null) {
    throw DocumentExtractionException(
      'Not an XLSX document (missing xl/workbook.xml).',
    );
  }
  final rels = <String, String>{};
  if (findZipEntry(archive, 'xl/_rels/workbook.xml.rels') != null) {
    try {
      rels.addAll(
        _parseRels(
          readZipTextChecked(
            archive,
            'xl/_rels/workbook.xml.rels',
            limits: limits,
          ),
        ),
      );
    } catch (_) {}
  }
  final sheets = <_SheetRef>[];
  try {
    final xml = readZipTextChecked(archive, 'xl/workbook.xml', limits: limits);
    final document = XmlDocument.parse(xml);
    for (final element in document.descendantElements) {
      if (_xmlLocal(element) != 'sheet') continue;
      final name = _xmlAttrLocal(element, 'name');
      final relId = _relationshipIdAttribute(element);
      String? path;
      if (relId != null && rels.containsKey(relId)) {
        path = resolveDocumentPath('xl', rels[relId]!);
      }
      if (path == null || findZipEntry(archive, path) == null) {
        // fallback: sheetN.xml in numeric order below
        continue;
      }
      sheets.add(_SheetRef(name.isEmpty ? 'Sheet' : name, path));
    }
  } catch (_) {}
  if (sheets.isEmpty) {
    final found = <(int, String)>[];
    for (final file in archive) {
      final match = RegExp(r'^xl/worksheets/sheet(\d+)\.xml$')
          .firstMatch(file.name);
      if (match != null) found.add((int.parse(match.group(1)!), file.name));
    }
    found.sort((a, b) => a.$1.compareTo(b.$1));
    for (final item in found) {
      sheets.add(_SheetRef('Sheet ${item.$1}', item.$2));
    }
  }
  return sheets;
}

class _SheetRef {
  _SheetRef(this.name, this.path);
  final String name;
  final String path;
}

List<String> _readSharedStrings(Archive archive, ExtractionLimits limits) {
  final entry = findZipEntry(archive, 'xl/sharedStrings.xml');
  if (entry == null) return const [];
  final xml = readZipTextChecked(
    archive,
    'xl/sharedStrings.xml',
    limits: limits,
  );
  final strings = <String>[];
  final buffer = StringBuffer();
  var inSi = false;
  var inT = false;
  var skipPhonetic = 0;
  for (final event in parseEvents(xml)) {
    if (strings.length > 200000) {
      throw DocumentExtractionException(
        'XLSX shared strings table is too large.',
      );
    }
    if (event is XmlStartElementEvent) {
      final local = event.localName;
      if (local == 'si' && !event.isSelfClosing) {
        inSi = true;
        buffer.clear();
      } else if (local == 't' && inSi && !event.isSelfClosing) {
        inT = true;
      } else if (local == 'rPh' && !event.isSelfClosing) {
        skipPhonetic++;
      }
    } else if (event is XmlTextEvent || event is XmlCDATAEvent) {
      if (inSi && inT && skipPhonetic == 0) buffer.write(_eventText(event));
    } else if (event is XmlEndElementEvent) {
      final local = event.localName;
      if (local == 't') inT = false;
      if (local == 'rPh' && skipPhonetic > 0) skipPhonetic--;
      if (local == 'si' && inSi) {
        strings.add(buffer.toString());
        inSi = false;
      }
    }
  }
  return strings;
}

ExtractedDocument extractXlsx(
  Uint8List bytes, {
  ExtractionLimits limits = defaultExtractionLimits,
}) {
  final archive = decodeZipChecked(bytes, limits: limits);
  final sheets = _orderedXlsxSheets(archive, limits);
  if (sheets.isEmpty) {
    throw DocumentExtractionException('XLSX document has no worksheets.');
  }
  final sink = TextSink(limits, format: 'xlsx');
  _readCoreProperties(archive, sink, limits);
  final shared = _readSharedStrings(archive, limits);
  final sectionNames = <String>[];
  var missingCachedFormulas = 0;
  var sheetNumber = 0;
  for (final sheet in sheets) {
    sheetNumber++;
    if (sheetNumber > limits.maxPages) {
      sink.truncated = true;
      break;
    }
    sectionNames.add(sheet.name);
    final sheetStart = sink.nextLineNumber;
    final xml = readZipTextChecked(archive, sheet.path, limits: limits);
    final rowCells = <String>[];
    String? cellRef;
    String? cellType;
    final valueBuffer = StringBuffer();
    final inlineBuffer = StringBuffer();
    var inValue = false;
    var inInlineText = false;
    var inFormula = false;
    var hasFormula = false;
    var inCell = false;
    var inlineTextDepth = 0;

    void flushCell() {
      var value = valueBuffer.toString();
      if (cellType == 's') {
        final index = int.tryParse(value.trim());
        value = index != null && index >= 0 && index < shared.length
            ? shared[index]
            : '';
      } else if (cellType == 'inlineStr' || cellType == 'str') {
        final inline = inlineBuffer.toString();
        if (inline.isNotEmpty) value = inline;
      } else if (cellType == 'b') {
        value = value.trim() == '1' ? 'TRUE' : 'FALSE';
      }
      value = value.trim();
      if (value.isNotEmpty) {
        final ref = (cellRef ?? '').trim();
        rowCells.add(ref.isEmpty ? value : '$ref: $value');
      } else if (hasFormula) {
        missingCachedFormulas++;
      }
      valueBuffer.clear();
      inlineBuffer.clear();
      cellRef = null;
      cellType = null;
      hasFormula = false;
    }

    for (final event in parseEvents(xml)) {
      if (sink.truncated) break;
      if (event is XmlStartElementEvent) {
        final local = event.localName;
        if (local == 'c' && !event.isSelfClosing) {
          inCell = true;
          cellRef = _attr(event, 'r');
          cellType = _attr(event, 't');
          valueBuffer.clear();
          inlineBuffer.clear();
          hasFormula = false;
        } else if (inCell && local == 'v' && !event.isSelfClosing) {
          inValue = true;
        } else if (inCell && local == 'is' && !event.isSelfClosing) {
          inInlineText = true;
        } else if (inCell && local == 'f' && !event.isSelfClosing) {
          inFormula = true;
          hasFormula = true;
        }
        if (inCell &&
            local == 't' &&
            (inInlineText || cellType == 'inlineStr') &&
            !event.isSelfClosing) {
          inlineTextDepth++;
        }
      } else if (event is XmlTextEvent || event is XmlCDATAEvent) {
        final text = _eventText(event);
        if (inValue) valueBuffer.write(text);
        if (inlineTextDepth > 0) inlineBuffer.write(text);
        if (inFormula) {
          // Formula text is intentionally ignored (never evaluated).
        }
      } else if (event is XmlEndElementEvent) {
        final local = event.localName;
        if (local == 'v') inValue = false;
        if (local == 't' && inlineTextDepth > 0) inlineTextDepth--;
        if (local == 'is') inInlineText = false;
        if (local == 'f') inFormula = false;
        if (local == 'c') {
          if (inCell) flushCell();
          inCell = false;
        } else if (local == 'row') {
          if (rowCells.isNotEmpty) {
            sink.addLine(rowCells.join(' | '), page: sheetNumber);
            rowCells.clear();
          }
        }
      }
    }
    if (sink.lines.length < sheetStart) {
      sink.addLine('[sheet has no cached values]', page: sheetNumber);
    }
    sink.addOutline(
      sheet.name,
      line: sink.lines.length >= sheetStart ? sheetStart : null,
      page: sheetNumber,
    );
  }
  if (missingCachedFormulas > 0) {
    sink.warnings.add(
      '$missingCachedFormulas formula cell(s) had no cached value and were skipped (formulas are never evaluated).',
    );
  }
  if (sink.lines.isEmpty) {
    sink.warnings.add('No extractable text found in XLSX.');
  }
  return sink.build(sectionKind: 'sheet', sectionNames: sectionNames);
}
