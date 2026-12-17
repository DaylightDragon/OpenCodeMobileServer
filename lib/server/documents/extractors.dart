import 'dart:convert';
import 'dart:typed_data';

import 'document_text.dart';
import 'epub_extractor.dart';
import 'odf_extractor.dart';
import 'ooxml_extractor.dart';
import 'pdf_extractor.dart';
import 'text_decoder.dart';
import 'zip_support.dart';

const _pdfMagic = [0x25, 0x50, 0x44, 0x46, 0x2D]; // %PDF-
const _zipMagic = [0x50, 0x4B]; // PK
const _oleMagic = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1];

bool looksLikeBinaryContainer(List<int> bytes) =>
    startsWithBytes(bytes, _pdfMagic) ||
    startsWithBytes(bytes, _zipMagic) ||
    startsWithBytes(bytes, _oleMagic);

ExtractedDocument _binaryDocument(
  int byteCount,
  String? hint, {
  String format = 'binary',
}) {
  return ExtractedDocument(
    format: format,
    metadata: {'bytes': '$byteCount'},
    warnings: hint == null ? const [] : [hint],
  );
}

ExtractedDocument extractDocumentSync(
  String fileName,
  Uint8List bytes, {
  ExtractionLimits limits = defaultExtractionLimits,
}) {
  if (startsWithBytes(bytes, _pdfMagic)) {
    return extractPdf(bytes, limits: limits);
  }
  if (startsWithBytes(bytes, _oleMagic)) {
    return _binaryDocument(
      bytes.length,
      'Legacy OLE binary Office file (.doc/.xls/.ppt or password-protected OOXML) is not supported; convert it to DOCX/XLSX/PPTX/ODT or PDF.',
    );
  }
  if (startsWithBytes(bytes, _zipMagic)) {
    final archive = decodeZipChecked(bytes, limits: limits);
    if (findZipEntry(archive, 'word/document.xml') != null) {
      return extractDocx(bytes, limits: limits);
    }
    if (findZipEntry(archive, 'xl/workbook.xml') != null) {
      return extractXlsx(bytes, limits: limits);
    }
    if (findZipEntry(archive, 'ppt/presentation.xml') != null) {
      return extractPptx(bytes, limits: limits);
    }
    if (findZipEntry(archive, 'META-INF/container.xml') != null) {
      return extractEpub(bytes, limits: limits);
    }
    if (findZipEntry(archive, 'content.xml') != null) {
      return extractOdf(bytes, limits: limits);
    }
    return _binaryDocument(
      bytes.length,
      'ZIP archive; use archive action=list or archive action=extract.',
    );
  }
  if (looksBinary(bytes)) {
    return _binaryDocument(bytes.length, null);
  }
  final decoded = decodeTextBytes(bytes);
  final lines = const LineSplitter()
      .convert(decoded.text)
      .map((line) => DocLine(line))
      .toList();
  return ExtractedDocument(
    format: 'text',
    lines: lines,
    metadata: {'encoding': decoded.encoding, 'bytes': '${bytes.length}'},
  );
}
