import 'dart:convert';
import 'dart:typed_data';

import 'package:xml/xml.dart';
import 'package:xml/xml_events.dart';

import 'document_text.dart';
import 'ooxml_extractor.dart' show resolveDocumentPath;
import 'text_sink.dart';
import 'zip_support.dart';

ExtractedDocument extractEpub(
  Uint8List bytes, {
  ExtractionLimits limits = defaultExtractionLimits,
}) {
  final archive = decodeZipChecked(bytes, limits: limits);
  final containerEntry = findZipEntry(archive, 'META-INF/container.xml');
  if (containerEntry == null) {
    throw DocumentExtractionException(
      'Not an EPUB file (missing META-INF/container.xml).',
    );
  }
  final containerXml = readZipTextChecked(
    archive,
    'META-INF/container.xml',
    limits: limits,
  );
  final containerDoc = XmlDocument.parse(containerXml);
  String? opfPath;
  for (final element in containerDoc.descendantElements) {
    if (element.name.local != 'rootfile') continue;
    for (final attribute in element.attributes) {
      if (attribute.name.local == 'full-path') {
        opfPath = resolveDocumentPath('', attribute.value);
        break;
      }
    }
    if (opfPath != null) break;
  }
  if (opfPath == null || findZipEntry(archive, opfPath) == null) {
    throw DocumentExtractionException('EPUB has no package document (OPF).');
  }
  final opfDir = opfPath.contains('/')
      ? opfPath.substring(0, opfPath.lastIndexOf('/'))
      : '';
  final opfXml = readZipTextChecked(archive, opfPath, limits: limits);
  final opfDoc = XmlDocument.parse(opfXml);
  final manifest = <String, String>{};
  final spine = <String>[];
  for (final element in opfDoc.descendantElements) {
    final local = element.name.local;
    if (local == 'item') {
      String? id;
      String? href;
      for (final attribute in element.attributes) {
        if (attribute.name.local == 'id') id = attribute.value;
        if (attribute.name.local == 'href') href = attribute.value;
      }
      if (id != null && href != null) {
        manifest[id] = resolveDocumentPath(opfDir, href);
      }
    } else if (local == 'itemref') {
      for (final attribute in element.attributes) {
        if (attribute.name.local == 'idref') {
          spine.add(attribute.value);
          break;
        }
      }
    }
  }
  final sink = TextSink(limits, format: 'epub');
  for (final element in opfDoc.descendantElements) {
    if (element.name.local != 'title') continue;
    final value = element.innerText.trim();
    if (value.isNotEmpty) sink.metadata['title'] = value;
    break;
  }
  for (final element in opfDoc.descendantElements) {
    if (element.name.local != 'creator') continue;
    final value = element.innerText.trim();
    if (value.isNotEmpty) sink.metadata['author'] = value;
    break;
  }

  final chapters = <String>[];
  for (final idref in spine) {
    final path = manifest[idref];
    if (path != null && findZipEntry(archive, path) != null) chapters.add(path);
  }
  if (chapters.isEmpty) {
    for (final entry in archive) {
      if (RegExp(
        r'\.(x?html?|htm)$',
        caseSensitive: false,
      ).hasMatch(entry.name)) {
        chapters.add(entry.name);
      }
    }
    chapters.sort();
  }
  if (chapters.isEmpty) {
    throw DocumentExtractionException(
      'EPUB has no readable content documents.',
    );
  }
  final sectionNames = <String>[];
  var chapterNumber = 0;
  for (final chapterPath in chapters) {
    chapterNumber++;
    if (chapterNumber > limits.maxPages) {
      sink.truncated = true;
      break;
    }
    sectionNames.add('');
    final chapterStart = sink.nextLineNumber;
    final raw = readZipTextChecked(archive, chapterPath, limits: limits);
    final text = _htmlOrXhtmlToText(raw);
    var first = true;
    for (final line in text.lines) {
      if (sink.truncated) break;
      if (sink.addLine(line, page: chapterNumber)) {
        if (first) {
          sectionNames[chapterNumber - 1] = line.trim();
          first = false;
        }
      }
    }
    if (!sink.truncated) {
      for (final heading in text.headings) {
        final globalLine = chapterStart + heading.line - 1;
        if (globalLine < 1 || globalLine > sink.lines.length) continue;
        sink.addOutline(
          heading.title,
          line: globalLine,
          page: chapterNumber,
          depth: heading.level - 1,
        );
      }
    }
    if (sink.lines.length < chapterStart) {
      sink.addPlaceholder(chapterNumber, '[chapter has no extractable text]');
    }
  }
  if (sink.lines.isEmpty) {
    sink.warnings.add('No extractable text found in EPUB.');
  }
  return sink.build(sectionKind: 'chapter', sectionNames: sectionNames);
}

class _HtmlText {
  final List<String> lines = [];
  final List<({int level, String title, int line})> headings = [];
}

_HtmlText _htmlOrXhtmlToText(String raw) {
  final result = _HtmlText();
  final blockTags = {
    'p',
    'div',
    'section',
    'article',
    'li',
    'tr',
    'blockquote',
    'pre',
    'h1',
    'h2',
    'h3',
    'h4',
    'h5',
    'h6',
    'title',
    'dt',
    'dd',
  };
  final skipTags = {'script', 'style', 'head', 'svg', 'nav'};
  final buffer = StringBuffer();
  final stack = <String>[];
  var skipDepth = 0;
  String? pendingHeading;
  final headingBuffer = StringBuffer();

  void flushLine() {
    final line = buffer.toString().replaceAll(RegExp(r'[ \t]+'), ' ').trim();
    buffer.clear();
    if (line.isNotEmpty) result.lines.add(line);
  }

  try {
    for (final event in parseEvents(raw)) {
      if (event is XmlStartElementEvent) {
        final local = event.localName.toLowerCase();
        if (skipTags.contains(local) && !event.isSelfClosing) {
          skipDepth++;
          stack.add(local);
          continue;
        }
        if (!event.isSelfClosing) stack.add(local);
        if (skipDepth > 0) continue;
        if (local == 'br') {
          buffer.write(' ');
        } else if (RegExp(r'^h[1-6]$').hasMatch(local)) {
          flushLine();
          pendingHeading = local;
          headingBuffer.clear();
        } else if (local == 'td' || local == 'th') {
          buffer.write(' ');
        } else if (blockTags.contains(local)) {
          flushLine();
        }
      } else if (event is XmlTextEvent || event is XmlCDATAEvent) {
        if (skipDepth > 0) continue;
        final value = event is XmlTextEvent
            ? event.value
            : (event as XmlCDATAEvent).value;
        buffer.write(value);
        if (pendingHeading != null) headingBuffer.write(value);
      } else if (event is XmlEndElementEvent) {
        final local = event.localName.toLowerCase();
        if (stack.isNotEmpty) stack.removeLast();
        if (skipTags.contains(local) && skipDepth > 0) {
          skipDepth--;
          continue;
        }
        if (skipDepth > 0) continue;
        if (pendingHeading != null && local == pendingHeading) {
          final title = headingBuffer
              .toString()
              .replaceAll(RegExp(r'\s+'), ' ')
              .trim();
          if (title.isNotEmpty) {
            final level = int.tryParse(pendingHeading.substring(1)) ?? 1;
            result.lines.add(title);
            result.headings.add((
              level: level,
              title: title,
              line: result.lines.length,
            ));
          }
          headingBuffer.clear();
          buffer.clear();
          pendingHeading = null;
        } else if (local == 'td' || local == 'th') {
          buffer.write(' | ');
        } else if (blockTags.contains(local)) {
          flushLine();
        }
      }
    }
  } catch (_) {
    result.lines.clear();
    result.headings.clear();
    final stripped = raw
        .replaceAll(
          RegExp(r'<script[\s\S]*?</script>', caseSensitive: false),
          ' ',
        )
        .replaceAll(
          RegExp(r'<style[\s\S]*?</style>', caseSensitive: false),
          ' ',
        )
        .replaceAll(RegExp(r'<[^>]+>'), ' ');
    for (final line in const LineSplitter().convert(stripped)) {
      final clean = line.replaceAll(RegExp(r'[ \t]+'), ' ').trim();
      if (clean.isNotEmpty) result.lines.add(clean);
    }
    return result;
  }
  flushLine();
  return result;
}
