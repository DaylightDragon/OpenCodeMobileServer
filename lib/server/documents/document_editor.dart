import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:pdf_document/pdf_document.dart';
import 'package:pdf_graphics/pdf_graphics.dart';
import 'package:xml/xml.dart';

import 'text_decoder.dart';
import 'zip_support.dart';

class DocumentEditException implements Exception {
  DocumentEditException(this.message);
  final String message;
  @override
  String toString() => message;
}

class DocumentEditResult {
  DocumentEditResult({
    required this.bytes,
    required this.count,
    required this.format,
  });

  final Uint8List bytes;
  final int count;
  final String format;
}

const _pdfMagic = [0x25, 0x50, 0x44, 0x46, 0x2D];
const _zipMagic = [0x50, 0x4B];

bool isEditableDocumentBytes(Uint8List bytes) {
  if (startsWithBytes(bytes, _pdfMagic)) return true;
  if (!startsWithBytes(bytes, _zipMagic)) return false;
  try {
    final archive = decodeZipChecked(bytes);
    return _zipDocumentKind(archive) != null;
  } catch (_) {
    return false;
  }
}

String? _zipDocumentKind(Archive archive) {
  if (findZipEntry(archive, 'word/document.xml') != null) return 'docx';
  if (findZipEntry(archive, 'xl/workbook.xml') != null) return 'xlsx';
  if (findZipEntry(archive, 'ppt/presentation.xml') != null) return 'pptx';
  if (findZipEntry(archive, 'content.xml') != null) {
    final mime = archive.find('mimetype');
    if (mime != null) {
      try {
        final value = utf8
            .decode(readZipEntryChecked(mime), allowMalformed: true)
            .trim();
        if (value.endsWith('opendocument.text')) return 'odt';
        if (value.endsWith('opendocument.spreadsheet')) return 'ods';
        if (value.endsWith('opendocument.presentation')) return 'odp';
      } catch (_) {}
    }
    return 'odf';
  }
  return null;
}

DocumentEditResult editDocumentSync(
  String fileName,
  Uint8List bytes,
  String oldString,
  String newString, {
  required bool replaceAll,
  ExtractionLimits limits = defaultExtractionLimits,
}) {
  if (oldString.isEmpty) {
    throw DocumentEditException('oldString must not be empty');
  }
  if (startsWithBytes(bytes, _pdfMagic)) {
    return _editPdf(bytes, oldString, newString, replaceAll: replaceAll);
  }
  if (startsWithBytes(bytes, _zipMagic)) {
    final archive = decodeZipChecked(bytes, limits: limits);
    final kind = _zipDocumentKind(archive);
    if (kind != null) {
      return _editZipDocument(
        archive,
        bytes,
        kind,
        oldString,
        newString,
        replaceAll: replaceAll,
        limits: limits,
      );
    }
  }
  throw DocumentEditException(
    'This file format cannot be edited in place. Use extract to save its text into the workspace and edit that file instead.',
  );
}

DocumentEditResult _editPdf(
  Uint8List bytes,
  String oldString,
  String newString, {
  required bool replaceAll,
}) {
  final PdfDocument document;
  try {
    document = PdfDocument.open(bytes);
  } catch (error) {
    throw DocumentEditException('Could not parse PDF: $error');
  }
  if (oldString.contains('\n')) {
    throw DocumentEditException(
      'PDF text editing works within a single line (matches do not cross line breaks).',
    );
  }
  final pageCounts = <int, int>{};
  var total = 0;
  for (var page = 0; page < document.pageCount; page++) {
    String text;
    try {
      text = PdfTextExtractor.extract(document, page).text;
    } catch (_) {
      continue;
    }
    var count = 0;
    for (final rawLine in text.split('\n')) {
      final line = rawLine.trimRight().replaceAll(RegExp(r'[ \t]{2,}'), ' ');
      count += _countOccurrences(line, oldString);
    }
    if (count > 0) {
      pageCounts[page] = count;
      total += count;
    }
  }
  if (total == 0) {
    throw DocumentEditException('oldString was not found in the PDF text.');
  }
  if (total > 1 && !replaceAll) {
    throw DocumentEditException(
      'oldString occurs $total times in the PDF; provide more context or set replaceAll=true',
    );
  }
  try {
    final editor = PdfEditor(document);
    var changed = 0;
    var handled = false;
    for (final entry in pageCounts.entries) {
      if (!replaceAll && handled) break;
      final count = editor.replaceText(entry.key, oldString, newString);
      if (count > 0) {
        changed += count;
        handled = true;
      }
    }
    if (changed == 0) {
      throw DocumentEditException(
        'The PDF font/encoding could not encode the replacement text on the matching page; nothing was changed.',
      );
    }
    final saved = editor.save();
    return DocumentEditResult(bytes: saved, count: changed, format: 'pdf');
  } on DocumentEditException {
    rethrow;
  } catch (error) {
    throw DocumentEditException('Could not edit PDF: $error');
  }
}

int _countOccurrences(String text, String needle) {
  if (needle.isEmpty) return 0;
  var count = 0;
  var from = 0;
  while (true) {
    final index = text.indexOf(needle, from);
    if (index < 0) break;
    count++;
    from = index + needle.length;
  }
  return count;
}

class _EditableXmlPart {
  _EditableXmlPart(this.name, this.document, this.paragraphs);
  final String name;
  final XmlDocument document;
  final List<List<XmlNode>> paragraphs;
}

DocumentEditResult _editZipDocument(
  Archive archive,
  Uint8List source,
  String kind,
  String oldString,
  String newString, {
  required bool replaceAll,
  required ExtractionLimits limits,
}) {
  final partNames = <String>[];
  for (final file in archive) {
    final name = file.name;
    if (kind == 'docx') {
      if (name == 'word/document.xml' ||
          RegExp(r'^word/(header|footer)\d*\.xml$').hasMatch(name) ||
          name == 'word/footnotes.xml' ||
          name == 'word/endnotes.xml') {
        partNames.add(name);
      }
    } else if (kind == 'pptx') {
      if (RegExp(r'^ppt/slides/slide\d+\.xml$').hasMatch(name)) {
        partNames.add(name);
      }
    } else if (kind == 'xlsx') {
      if (name == 'xl/sharedStrings.xml' ||
          RegExp(r'^xl/worksheets/sheet\d+\.xml$').hasMatch(name)) {
        partNames.add(name);
      }
    } else if (kind == 'odt' ||
        kind == 'ods' ||
        kind == 'odp' ||
        kind == 'odf') {
      if (name == 'content.xml') partNames.add(name);
    }
  }
  if (partNames.isEmpty) {
    throw DocumentEditException('No editable XML parts found in the document.');
  }

  final parts = <_EditableXmlPart>[];
  var totalCount = 0;
  for (final name in partNames) {
    final xml = readZipTextChecked(archive, name, limits: limits);
    final document = XmlDocument.parse(xml);
    final paragraphs = <List<XmlNode>>[];
    for (final element in document.descendantElements) {
      if (!_isParagraphElement(kind, element, name)) continue;
      final nodes = <XmlNode>[];
      _collectEditableText(kind, element, nodes);
      if (nodes.isEmpty) continue;
      final combined = nodes.map(_nodeText).join();
      final matches = _countOccurrences(combined, oldString);
      if (matches > 0) totalCount += matches;
      paragraphs.add(nodes);
    }
    parts.add(_EditableXmlPart(name, document, paragraphs));
  }
  if (totalCount == 0) {
    throw DocumentEditException(
      'oldString was not found in the document text.',
    );
  }
  if (totalCount > 1 && !replaceAll) {
    throw DocumentEditException(
      'oldString occurs $totalCount times in the document; provide more context or set replaceAll=true',
    );
  }

  final replacements = <String, Uint8List>{};
  var changed = 0;
  for (final part in parts) {
    var partChanged = false;
    for (final nodes in part.paragraphs) {
      final count = _replaceInNodes(
        nodes,
        oldString,
        newString,
        replaceAll: replaceAll,
        remaining: replaceAll ? null : totalCount - changed,
      );
      if (count > 0) {
        changed += count;
        partChanged = true;
        if (!replaceAll) break;
      }
    }
    if (partChanged) {
      replacements[part.name] = Uint8List.fromList(
        utf8.encode(part.document.toXmlString()),
      );
    }
  }
  if (changed == 0) {
    throw DocumentEditException(
      'oldString was not found in the document text.',
    );
  }
  final updated = rebuildZipWithReplacements(
    source,
    replacements,
    limits: limits,
  );
  return DocumentEditResult(bytes: updated, count: changed, format: kind);
}

bool _isParagraphElement(String kind, XmlElement element, String partName) {
  final local = element.name.local;
  if (kind == 'docx') return local == 'p';
  if (kind == 'pptx') return local == 'p';
  if (kind == 'odt' || kind == 'ods' || kind == 'odp' || kind == 'odf') {
    return local == 'p' || local == 'h';
  }
  if (kind == 'xlsx') {
    if (partName.endsWith('sharedStrings.xml')) return local == 'si';
    return local == 'is';
  }
  return false;
}

void _collectEditableText(
  String kind,
  XmlElement paragraph,
  List<XmlNode> out,
) {
  final isOdf =
      kind == 'odt' || kind == 'ods' || kind == 'odp' || kind == 'odf';
  void walk(XmlNode node) {
    if (node is XmlElement) {
      final local = node.name.local;
      if (kind == 'xlsx' && local == 'rPh') return;
      if (!isOdf && local == 't') {
        for (final child in node.children) {
          if (child is XmlText || child is XmlCDATA) out.add(child);
        }
        return;
      }
    }
    if (node is XmlText || node is XmlCDATA) {
      if (isOdf) out.add(node);
      return;
    }
    if (node is XmlElement) {
      for (final child in node.children) {
        walk(child);
      }
    }
  }

  for (final child in paragraph.children) {
    walk(child);
  }
}

String _nodeText(XmlNode node) {
  if (node is XmlText) return node.value;
  if (node is XmlCDATA) return node.value;
  return '';
}

void _setNodeText(XmlNode node, String value) {
  if (node is XmlText) {
    node.value = value;
  } else if (node is XmlCDATA) {
    node.value = value;
  }
}

int _replaceInNodes(
  List<XmlNode> nodes,
  String find,
  String replace, {
  required bool replaceAll,
  required int? remaining,
}) {
  var count = 0;
  final maxReplacements = replaceAll
      ? 10000
      : (remaining == null || remaining < 1 ? 1 : remaining);
  while (count < maxReplacements) {
    final combined = nodes.map(_nodeText).join();
    final index = combined.indexOf(find);
    if (index < 0) break;
    _replaceRange(nodes, index, find.length, replace);
    count++;
    if (!replaceAll) break;
  }
  return count;
}

void _replaceRange(
  List<XmlNode> nodes,
  int index,
  int length,
  String replacement,
) {
  var pos = 0;
  var firstIndex = -1;
  var lastIndex = -1;
  var firstLocalStart = 0;
  var lastLocalEnd = 0;
  final matchEnd = index + length;
  for (var i = 0; i < nodes.length; i++) {
    final value = _nodeText(nodes[i]);
    final start = pos;
    final end = pos + value.length;
    if (firstIndex < 0 && index < end && matchEnd > start) {
      firstIndex = i;
      firstLocalStart = index - start;
    }
    if (matchEnd > start && matchEnd <= end) {
      lastIndex = i;
      lastLocalEnd = matchEnd - start;
      break;
    }
    pos = end;
  }
  if (firstIndex < 0 || lastIndex < 0) return;
  if (firstIndex == lastIndex) {
    final value = _nodeText(nodes[firstIndex]);
    _setNodeText(
      nodes[firstIndex],
      value.replaceRange(firstLocalStart, lastLocalEnd, replacement),
    );
    return;
  }
  final first = nodes[firstIndex];
  final last = nodes[lastIndex];
  _setNodeText(
    first,
    _nodeText(first).substring(0, firstLocalStart) + replacement,
  );
  for (var i = firstIndex + 1; i < lastIndex; i++) {
    _setNodeText(nodes[i], '');
  }
  _setNodeText(last, _nodeText(last).substring(lastLocalEnd));
}
