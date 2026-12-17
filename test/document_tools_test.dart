import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:opencode_mobile_server/server/documents/zip_support.dart';
import 'package:opencode_mobile_server/server/tools.dart';
import 'package:pdf_cos/pdf_cos.dart' as pdf_cos;

Uint8List zipFiles(Map<String, Object> files) {
  final archive = Archive();
  for (final entry in files.entries) {
    if (entry.value is String) {
      archive.add(
        ArchiveFile.bytes(entry.key, utf8.encode(entry.value as String)),
      );
    } else if (entry.value is List<int>) {
      archive.add(ArchiveFile.bytes(entry.key, entry.value as List<int>));
    }
  }
  return ZipEncoder().encodeBytes(archive);
}

Uint8List buildPdf(List<String> pages) {
  final objects = <String>[];
  final pageCount = pages.length;
  final kids = [for (var i = 0; i < pageCount; i++) '${3 + i * 2} 0 R']
      .join(' ');
  final fontObject = 3 + pageCount * 2;
  objects.add('<< /Type /Catalog /Pages 2 0 R >>');
  objects.add('<< /Type /Pages /Kids [$kids] /Count $pageCount >>');
  for (var i = 0; i < pageCount; i++) {
    final contentObject = 4 + i * 2;
    objects.add(
      '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] '
      '/Contents $contentObject 0 R /Resources << /Font << /F1 $fontObject 0 R >> >> >>',
    );
    final content = 'BT /F1 18 Tf 72 720 Td (${pages[i]}) Tj ET';
    objects.add('<< /Length ${content.length} >>\nstream\n$content\nendstream');
  }
  objects.add('<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>');
  final buffer = StringBuffer('%PDF-1.4\n');
  final offsets = <int>[];
  for (var i = 0; i < objects.length; i++) {
    offsets.add(buffer.length);
    buffer.write('${i + 1} 0 obj\n${objects[i]}\nendobj\n');
  }
  final xrefOffset = buffer.length;
  buffer
    ..write('xref\n0 ${objects.length + 1}\n')
    ..write('0000000000 65535 f \n');
  for (final offset in offsets) {
    buffer.write('${offset.toString().padLeft(10, '0')} 00000 n \n');
  }
  buffer
    ..write('trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\n')
    ..write('startxref\n$xrefOffset\n%%EOF\n');
  return Uint8List.fromList(utf8.encode(buffer.toString()));
}

Uint8List buildFlatePdf(String text) {
  final content = utf8.encode('BT /F1 18 Tf 72 720 Td ($text) Tj ET');
  final compressed = Uint8List.fromList(ZLibCodec().encode(content));
  final out = BytesBuilder();
  void write(String value) => out.add(utf8.encode(value));

  write('%PDF-1.4\n');
  final offsets = <int>[];
  void object(int number, List<List<int>> parts) {
    offsets.add(out.length);
    write('$number 0 obj\n');
    for (final part in parts) {
      out.add(part);
    }
    write('\nendobj\n');
  }

  object(1, [utf8.encode('<< /Type /Catalog /Pages 2 0 R >>')]);
  object(2, [utf8.encode('<< /Type /Pages /Kids [3 0 R] /Count 1 >>')]);
  object(3, [
    utf8.encode(
      '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] '
      '/Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>',
    ),
  ]);
  object(4, [
    utf8.encode(
      '<< /Length ${compressed.length} /Filter /FlateDecode >>\nstream\n',
    ),
    compressed,
    utf8.encode('\nendstream'),
  ]);
  object(5, [
    utf8.encode('<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>'),
  ]);
  final xrefOffset = out.length;
  write('xref\n0 ${offsets.length + 1}\n');
  write('0000000000 65535 f \n');
  for (final offset in offsets) {
    write('${offset.toString().padLeft(10, '0')} 00000 n \n');
  }
  write(
    'trailer\n<< /Size ${offsets.length + 1} /Root 1 0 R >>\n'
    'startxref\n$xrefOffset\n%%EOF\n',
  );
  return out.toBytes();
}

/// A central directory with only a Unix symlink entry; no local entry data.
/// The preflight must reject it from metadata without touching entry payloads.
Uint8List symlinkMetadataOnlyZip() {
  final name = utf8.encode('link');
  final central = ByteData(46 + name.length);
  central.setUint32(0, 0x02014b50, Endian.little);
  central.setUint16(4, (3 << 8) | 20, Endian.little); // made by Unix
  central.setUint16(6, 20, Endian.little);
  central.setUint16(28, name.length, Endian.little);
  central.setUint32(38, 0xa1ff << 16, Endian.little); // S_IFLNK | 0777
  for (var i = 0; i < name.length; i++) {
    central.setUint8(46 + i, name[i]);
  }
  final eocd = ByteData(22);
  eocd.setUint32(0, 0x06054b50, Endian.little);
  eocd.setUint16(8, 1, Endian.little);
  eocd.setUint16(10, 1, Endian.little);
  eocd.setUint32(12, central.lengthInBytes, Endian.little);
  final bytes = BytesBuilder()
    ..add(central.buffer.asUint8List())
    ..add(eocd.buffer.asUint8List());
  return bytes.toBytes();
}

Uint8List makeDocx({String body = '', String styles = ''}) {
  final document =
      '''<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
<w:body>$body</w:body>
</w:document>''';
  final files = <String, Object>{
    '[Content_Types].xml': '<?xml version="1.0"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"/>',
    'word/document.xml': document,
    'docProps/core.xml': '<?xml version="1.0"?><cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Тестовый документ</dc:title><dc:creator>Иван</dc:creator></cp:coreProperties>',
  };
  if (styles.isNotEmpty) files['word/styles.xml'] = styles;
  return zipFiles(files);
}

Uint8List makeOdt({String body = ''}) {
  final content = '''<?xml version="1.0" encoding="UTF-8"?>
<office:document-content
 xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0"
 xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0"
 xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0"
 office:version="1.2"><office:body><office:text>$body</office:text></office:body></office:document-content>''';
  final meta = '''<?xml version="1.0" encoding="UTF-8"?>
<office:document-meta xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><office:meta><dc:title>ODT заголовок</dc:title><dc:creator>Автор</dc:creator></office:meta></office:document-meta>''';
  return zipFiles({
    'mimetype': 'application/vnd.oasis.opendocument.text',
    'content.xml': content,
    'meta.xml': meta,
  });
}

Uint8List makeOds() {
  final content = '''<?xml version="1.0" encoding="UTF-8"?>
<office:document-content
 xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0"
 xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0"
 xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0"><office:body><office:spreadsheet>
<table:table table:name="Данные"><table:table-row>
<table:table-cell><text:p>Строка1</text:p></table:table-cell>
<table:table-cell><text:p>42</text:p></table:table-cell>
</table:table-row><table:table-row>
<table:table-cell><text:p>Строка2</text:p></table:table-cell>
</table:table-row></table:table>
</office:spreadsheet></office:body></office:document-content>''';
  return zipFiles({
    'mimetype': 'application/vnd.oasis.opendocument.spreadsheet',
    'content.xml': content,
  });
}

Uint8List makePptx() {
  final presentation = '''<?xml version="1.0" encoding="UTF-8"?>
<p:presentation xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"
 xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
<p:sldIdLst><p:sldId id="256" r:id="rId2"/><p:sldId id="257" r:id="rId1"/></p:sldIdLst>
</p:presentation>''';
  final rels = '''<?xml version="1.0" encoding="UTF-8"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide" Target="slides/slide1.xml"/>
<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide" Target="slides/slide2.xml"/>
</Relationships>''';
  String slide(String title, String body) =>
      '''<?xml version="1.0" encoding="UTF-8"?>
<p:sld xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"
 xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><p:cSld><p:spTree><p:sp><p:txBody>
<a:p><a:r><a:t>$title</a:t></a:r></a:p>
<a:p><a:r><a:t>$body</a:t></a:r></a:p>
</p:txBody></p:sp></p:spTree></p:cSld></p:sld>''';
  return zipFiles({
    'ppt/presentation.xml': presentation,
    'ppt/_rels/presentation.xml.rels': rels,
    'ppt/slides/slide1.xml': slide('Первый слайд', 'Текст первого'),
    'ppt/slides/slide2.xml': slide('Второй слайд', 'Текст второго'),
  });
}

Uint8List makeXlsx() {
  final workbook = '''<?xml version="1.0" encoding="UTF-8"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
 xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
<sheets><sheet name="Лист1" sheetId="1" r:id="rId1"/></sheets></workbook>''';
  final rels = '''<?xml version="1.0" encoding="UTF-8"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" Target="sharedStrings.xml"/>
</Relationships>''';
  final shared = '''<?xml version="1.0" encoding="UTF-8"?>
<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="2" uniqueCount="2">
<si><t>Привет</t></si>
<si><r><t>Мир</t></r><rPh><t>ignored</t></rPh></si>
</sst>''';
  final sheet = '''<?xml version="1.0" encoding="UTF-8"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>
<row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c></row>
<row r="2"><c r="A2"><v>123</v></c><c r="B2"><f>1+1</f></c></row>
</sheetData></worksheet>''';
  return zipFiles({
    'xl/workbook.xml': workbook,
    'xl/_rels/workbook.xml.rels': rels,
    'xl/sharedStrings.xml': shared,
    'xl/worksheets/sheet1.xml': sheet,
  });
}

Uint8List makeEpub() {
  final container = '''<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
<rootfiles><rootfile full-path="OPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>''';
  final opf = '''<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Книга</dc:title><dc:creator>Автор</dc:creator></metadata>
<manifest><item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest>
<spine><itemref idref="ch1"/></spine></package>''';
  final chapter = '''<?xml version="1.0" encoding="UTF-8"?>
<html xmlns="http://www.w3.org/1999/xhtml"><body><h1>Глава первая</h1><p>Текст главы.</p></body></html>''';
  return zipFiles({
    'META-INF/container.xml': container,
    'OPS/content.opf': opf,
    'OPS/ch1.xhtml': chapter,
  });
}

Future<WorkspaceTools> makeTools(Directory temp) async {
  await Directory('${temp.path}/workspace').create(recursive: true);
  await Directory('${temp.path}/tmp').create(recursive: true);
  return WorkspaceTools(
    workspaceDir: '${temp.path}/workspace',
    tmpDir: '${temp.path}/tmp',
  );
}

void main() {
  test('reads and searches PDF, DOCX, ODT, ODS, PPTX, XLSX, EPUB', () async {
    final temp = await Directory.systemTemp.createTemp('ocms_docs_');
    final tools = await makeTools(temp);
    try {
      final ws = '${temp.path}/workspace';
      final pdf = buildPdf(['Hello PDF World', 'Second page text']);
      File('$ws/report.pdf').writeAsBytesSync(pdf);
      var result = await tools.execute('read', {'path': 'report.pdf'});
      expect(result.isError, isFalse);
      expect(result.output, contains('Hello PDF World'));
      expect(result.output, contains('Second page text'));
      expect(result.output, contains('page 2'));
      result = await tools.execute('read', {'path': 'report.pdf', 'page': 2});
      expect(result.output, contains('Second page text'));
      expect(result.output, isNot(contains('Hello PDF World')));
      result = await tools.execute('outline', {'path': 'report.pdf'});
      expect(result.output, contains('Hello PDF World'));
      result = await tools.execute('grep', {
        'query': 'second page',
        'path': 'report.pdf',
      });
      expect(result.output, contains('report.pdf:'));
      expect(result.output, contains('[page 2]'));

      final docx = makeDocx(
        body:
            '<w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>Введение</w:t></w:r></w:p>'
            '<w:p><w:r><w:t>Привет </w:t></w:r><w:r><w:t>мир</w:t></w:r></w:p>'
            '<w:tbl><w:tr><w:tc><w:p><w:r><w:t>Ячейка A</w:t></w:r></w:p></w:tc><w:tc><w:p><w:r><w:t>Ячейка B</w:t></w:r></w:p></w:tc></w:tr></w:tbl>'
            '<w:p><w:r><w:t>Повтор</w:t></w:r><w:r><w:t>Повтор</w:t></w:r></w:p>',
        styles: '<w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:style w:styleId="Heading1"><w:name w:val="heading 1"/></w:style></w:styles>',
      );
      File('$ws/doc.docx').writeAsBytesSync(docx);
      result = await tools.execute('read', {'path': 'doc.docx'});
      expect(result.isError, isFalse);
      expect(result.output, contains('Введение'));
      expect(result.output, contains('Привет мир'));
      expect(result.output, contains('Ячейка A | Ячейка B'));
      expect(result.output, contains('Тестовый документ'));
      result = await tools.execute('outline', {'path': 'doc.docx'});
      expect(result.output, contains('Введение'));
      result = await tools.execute('grep', {
        'query': 'ячейка',
        'path': 'doc.docx',
      });
      expect(result.output, contains('doc.docx:'));

      final odt = makeOdt(
        body:
            '<text:h text:outline-level="1">Заголовок ODT</text:h>'
            '<text:p>Первый <text:span>абзац</text:span> здесь</text:p>'
            '<table:table><table:table-row>'
            '<table:table-cell><text:p>A</text:p></table:table-cell>'
            '<table:table-cell><text:p>B</text:p></table:table-cell>'
            '</table:table-row></table:table>',
      );
      File('$ws/doc.odt').writeAsBytesSync(odt);
      result = await tools.execute('read', {'path': 'doc.odt'});
      expect(result.isError, isFalse);
      expect(result.output, contains('Заголовок ODT'));
      expect(result.output, contains('Первый абзац здесь'));
      expect(result.output, contains('A | B'));
      expect(result.output, contains('ODT заголовок'));
      result = await tools.execute('outline', {'path': 'doc.odt'});
      expect(result.output, contains('Заголовок ODT'));

      final ods = makeOds();
      File('$ws/data.ods').writeAsBytesSync(ods);
      result = await tools.execute('read', {'path': 'data.ods'});
      expect(result.isError, isFalse);
      expect(result.output, contains('sheet 1: Данные'));
      expect(result.output, contains('Строка1 | 42'));

      final pptx = makePptx();
      File('$ws/slides.pptx').writeAsBytesSync(pptx);
      result = await tools.execute('read', {'path': 'slides.pptx'});
      expect(result.isError, isFalse);
      expect(result.output, contains('slide 1'));
      expect(result.output, contains('Второй слайд'));
      final slide1 = result.output.indexOf('Второй слайд');
      final slide2 = result.output.indexOf('Первый слайд');
      expect(slide1, lessThan(slide2));
      result = await tools.execute('read', {'path': 'slides.pptx', 'page': 1});
      expect(result.output, contains('Второй слайд'));
      expect(result.output, isNot(contains('Первый слайд')));

      final xlsx = makeXlsx();
      File('$ws/book.xlsx').writeAsBytesSync(xlsx);
      result = await tools.execute('read', {'path': 'book.xlsx'});
      expect(result.isError, isFalse);
      expect(result.output, contains('sheet 1: Лист1'));
      expect(result.output, contains('A1: Привет'));
      expect(result.output, contains('B1: Мир'));
      expect(result.output, contains('A2: 123'));
      expect(result.output, contains('formula cell'));

      final epub = makeEpub();
      File('$ws/book.epub').writeAsBytesSync(epub);
      result = await tools.execute('read', {'path': 'book.epub'});
      expect(result.isError, isFalse);
      expect(result.output, contains('Глава первая'));
      expect(result.output, contains('Текст главы.'));
    } finally {
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test(
    'decodes CP1251, reports legacy/binary formats and rejects XML DTD',
    () async {
      final temp = await Directory.systemTemp.createTemp('ocms_enc_');
      final tools = await makeTools(temp);
      try {
        final ws = '${temp.path}/workspace';
        File('$ws/ru.txt').writeAsBytesSync([
          0xCF,
          0xF0,
          0xE8,
          0xE2,
          0xE5,
          0xF2,
          0x0A,
          0xEC,
          0xE8,
          0xF0,
          0x0A,
        ]);
        var result = await tools.execute('read', {'path': 'ru.txt'});
        expect(result.output, contains('Привет'));
        expect(result.output, contains('мир'));

        File('$ws/legacy.doc').writeAsBytesSync([
          0xD0,
          0xCF,
          0x11,
          0xE0,
          0xA1,
          0xB1,
          0x1A,
          0xE1,
          1,
          2,
          3,
        ]);
        result = await tools.execute('read', {'path': 'legacy.doc'});
        expect(result.isError, isFalse);
        expect(result.output, contains('Legacy OLE'));
        expect(result.output, contains('not supported'));

        final badDocx = zipFiles({
          'word/document.xml': '<?xml version="1.0"?><!DOCTYPE x [<!ENTITY a "boom">]><w:document xmlns:w="x"><w:body><w:p><w:r><w:t>&a;</w:t></w:r></w:p></w:body></w:document>',
        });
        File('$ws/bad.docx').writeAsBytesSync(badDocx);
        result = await tools.execute('read', {'path': 'bad.docx'});
        expect(result.isError, isTrue);
        expect(result.output, contains('DTD'));
      } finally {
        if (await temp.exists()) await temp.delete(recursive: true);
      }
    },
  );

  test('edits text in PDF, DOCX, ODT, XLSX, PPTX', () async {
    final temp = await Directory.systemTemp.createTemp('ocms_editdoc_');
    final tools = await makeTools(temp);
    try {
      final ws = '${temp.path}/workspace';
      File('$ws/report.pdf')
          .writeAsBytesSync(buildPdf(['Hello PDF World', 'Second page text']));
      var result = await tools.execute('edit', {
        'path': 'report.pdf',
        'oldString': 'Hello',
        'newString': 'Updated',
      });
      expect(result.isError, isFalse, reason: result.output);
      expect(result.output, contains('1 replacement'));
      result = await tools.execute('read', {'path': 'report.pdf'});
      expect(result.output, contains('Updated PDF World'));

      File('$ws/doc.docx').writeAsBytesSync(
        makeDocx(
          body:
              '<w:p><w:r><w:t>Старый </w:t></w:r><w:r><w:t>текст</w:t></w:r></w:p>'
              '<w:p><w:r><w:t>Повтор</w:t></w:r><w:r><w:t>Повтор</w:t></w:r></w:p>',
        ),
      );
      result = await tools.execute('edit', {
        'path': 'doc.docx',
        'oldString': 'Старый текст',
        'newString': 'Новый текст',
      });
      expect(result.isError, isFalse, reason: result.output);
      result = await tools.execute('read', {'path': 'doc.docx'});
      expect(result.output, contains('Новый текст'));
      expect(await tools.workspaceFiles(), contains('doc.docx'));

      result = await tools.execute('edit', {
        'path': 'doc.docx',
        'oldString': 'Повтор',
        'newString': 'X',
      });
      expect(result.isError, isTrue);
      expect(result.output, contains('occurs 2 times'));
      result = await tools.execute('edit', {
        'path': 'doc.docx',
        'oldString': 'Повтор',
        'newString': 'Готово',
        'replaceAll': true,
      });
      expect(result.isError, isFalse, reason: result.output);
      result = await tools.execute('read', {'path': 'doc.docx'});
      expect(result.output, contains('Готово'));
      expect(result.output, isNot(contains('Повтор')));

      File('$ws/doc.odt').writeAsBytesSync(
        makeOdt(
          body:
              '<text:p>Старый <text:span>абзац</text:span></text:p>'
              '<text:h text:outline-level="1">Заголовок</text:h>',
        ),
      );
      result = await tools.execute('edit', {
        'path': 'doc.odt',
        'oldString': 'Старый абзац',
        'newString': 'Новый абзац',
      });
      expect(result.isError, isFalse, reason: result.output);
      result = await tools.execute('read', {'path': 'doc.odt'});
      expect(result.output, contains('Новый абзац'));

      File('$ws/book.xlsx').writeAsBytesSync(makeXlsx());
      result = await tools.execute('edit', {
        'path': 'book.xlsx',
        'oldString': 'Привет',
        'newString': 'Пока',
      });
      expect(result.isError, isFalse, reason: result.output);
      result = await tools.execute('read', {'path': 'book.xlsx'});
      expect(result.output, contains('A1: Пока'));
      expect(result.output, isNot(contains('A1: Привет')));

      File('$ws/slides.pptx').writeAsBytesSync(makePptx());
      result = await tools.execute('edit', {
        'path': 'slides.pptx',
        'oldString': 'Первый слайд',
        'newString': 'Обновлённый слайд',
      });
      expect(result.isError, isFalse, reason: result.output);
      result = await tools.execute('read', {'path': 'slides.pptx'});
      expect(result.output, contains('Обновлённый слайд'));

      result = await tools.execute('extract', {
        'from': 'report.pdf',
        'to': 'report.txt',
      });
      expect(result.isError, isFalse, reason: result.output);
      expect(result.output, contains('Extracted text from'));
      expect(result.output, isNot(contains('Updated PDF World')));
      final extracted = await tools.readWorkspaceText('report.txt');
      expect(extracted, contains('Updated PDF World'));
      expect(extracted, contains('=== page 2 ==='));
    } finally {
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test('archive creates, lists and extracts safely with limits', () async {
    final temp = await Directory.systemTemp.createTemp('ocms_arc_');
    final tools = await makeTools(temp);
    try {
      final ws = '${temp.path}/workspace';
      await tools.execute('write', {'path': 'src/a.txt', 'content': 'alpha'});
      await tools.execute('write', {
        'path': 'src/sub/b.txt',
        'content': 'beta',
      });
      await tools.execute('write', {
        'path': 'src/.hidden',
        'content': 'secret',
      });
      var result = await tools.execute('archive', {
        'action': 'create',
        'from': 'src',
        'to': 'bundle.zip',
      });
      expect(result.isError, isFalse, reason: result.output);
      result = await tools.execute('archive', {
        'action': 'list',
        'path': 'bundle.zip',
      });
      expect(result.isError, isFalse);
      expect(result.output, contains('src/a.txt'));
      expect(result.output, contains('src/sub/b.txt'));
      expect(result.output, isNot(contains('.hidden')));
      result = await tools.execute('archive', {
        'action': 'extract',
        'path': 'bundle.zip',
        'to': 'unpacked',
      });
      expect(result.isError, isFalse, reason: result.output);
      expect(File('$ws/unpacked/src/a.txt').readAsStringSync(), 'alpha');
      expect(File('$ws/unpacked/src/sub/b.txt').readAsStringSync(), 'beta');
      expect(File('$ws/unpacked/src/.hidden').existsSync(), isFalse);

      result = await tools.execute('archive', {
        'action': 'extract',
        'path': 'bundle.zip',
        'to': 'unpacked',
      });
      expect(result.isError, isTrue);
      expect(result.output, contains('already exists'));

      // tar.gz round-trip
      result = await tools.execute('archive', {
        'action': 'create',
        'from': 'src',
        'to': 'bundle.tar.gz',
        'format': 'tar.gz',
      });
      expect(result.isError, isFalse, reason: result.output);
      result = await tools.execute('archive', {
        'action': 'extract',
        'path': 'bundle.tar.gz',
        'to': 'untar',
      });
      expect(result.isError, isFalse, reason: result.output);
      expect(File('$ws/untar/src/a.txt').readAsStringSync(), 'alpha');

      // Source from tmp attachment works too
      final tmpZip = '${temp.path}/tmp/attachment.zip';
      final attachment = Archive();
      attachment.add(ArchiveFile.bytes('inside.txt', utf8.encode('inside')));
      File(tmpZip).writeAsBytesSync(ZipEncoder().encodeBytes(attachment));
      result = await tools.execute('archive', {
        'action': 'extract',
        'path': tmpZip,
        'to': 'from_upload',
      });
      expect(result.isError, isFalse, reason: result.output);
      expect(File('$ws/from_upload/inside.txt').readAsStringSync(), 'inside');

      // Zip slip is refused and nothing is written.
      final slipArchive = Archive();
      slipArchive.add(ArchiveFile.bytes('../escape.txt', utf8.encode('bad')));
      File('$ws/slip.zip')
          .writeAsBytesSync(ZipEncoder().encodeBytes(slipArchive));
      result = await tools.execute('archive', {
        'action': 'extract',
        'path': 'slip.zip',
        'to': 'slip_out',
      });
      expect(result.isError, isTrue);
      expect(result.output, contains('unsafe path'));
      expect(Directory('$ws/slip_out').existsSync(), isFalse);
      expect(File('${temp.path}/escape.txt').existsSync(), isFalse);

      // Symlink entry is refused.
      final symlinkArchive = Archive();
      symlinkArchive.add(ArchiveFile.symlink('link', '/etc/passwd'));
      symlinkArchive.add(ArchiveFile.bytes('ok.txt', utf8.encode('ok')));
      File('$ws/link.zip')
          .writeAsBytesSync(ZipEncoder().encodeBytes(symlinkArchive));
      result = await tools.execute('archive', {
        'action': 'extract',
        'path': 'link.zip',
        'to': 'link_out',
      });
      expect(result.isError, isTrue);
      expect(result.output, contains('symlink'));
      expect(Directory('$ws/link_out').existsSync(), isFalse);

      // Hidden entries inside an archive are skipped.
      final hiddenArchive = Archive();
      hiddenArchive.add(ArchiveFile.bytes('.secret', utf8.encode('x')));
      hiddenArchive.add(ArchiveFile.bytes('visible.txt', utf8.encode('v')));
      File('$ws/hidden.zip')
          .writeAsBytesSync(ZipEncoder().encodeBytes(hiddenArchive));
      result = await tools.execute('archive', {
        'action': 'extract',
        'path': 'hidden.zip',
        'to': 'hidden_out',
      });
      expect(result.isError, isFalse, reason: result.output);
      expect(result.output, contains('skipped 1 hidden'));
      expect(File('$ws/hidden_out/visible.txt').existsSync(), isTrue);
      expect(File('$ws/hidden_out/.secret').existsSync(), isFalse);

      // Unsupported format
      File('$ws/archive.rar').writeAsBytesSync(utf8.encode('Rar!....'));
      result = await tools.execute('archive', {
        'action': 'list',
        'path': 'archive.rar',
      });
      expect(result.isError, isTrue);
      expect(result.output, contains('Unsupported archive format'));
    } finally {
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test('reads Flate-compressed PDF streams and caps expansions', () async {
    final temp = await Directory.systemTemp.createTemp('ocms_pdf_limit_');
    final tools = await makeTools(temp);
    try {
      final ws = '${temp.path}/workspace';
      File('$ws/flate.pdf').writeAsBytesSync(buildFlatePdf('Flate PDF text'));
      final result = await tools.execute('read', {'path': 'flate.pdf'});
      expect(result.isError, isFalse, reason: result.output);
      expect(result.output, contains('Flate PDF text'));
    } finally {
      if (await temp.exists()) await temp.delete(recursive: true);
    }
    // 32 MiB cap in the patched pdf_cos; 33 MiB of zeros compresses tiny.
    final compressed = Uint8List.fromList(
      ZLibCodec(level: 9).encode(Uint8List(33 * 1024 * 1024)),
    );
    expect(compressed.length, lessThan(1024 * 1024));
    expect(
      () => pdf_cos.inflateZlib(compressed),
      throwsA(isA<ArchiveLimitException>()),
    );
  });

  test('rejects ZIP symlink metadata before decoding entry payloads', () async {
    final temp = await Directory.systemTemp.createTemp('ocms_ziplink_');
    final tools = await makeTools(temp);
    try {
      final ws = '${temp.path}/workspace';
      final raw = symlinkMetadataOnlyZip();
      expect(
        () => decodeZipChecked(raw),
        throwsA(
          isA<DocumentExtractionException>().having(
            (error) => error.message,
            'message',
            contains('symlink'),
          ),
        ),
      );
      File('$ws/link-only.zip').writeAsBytesSync(raw);
      final result = await tools.execute('archive', {
        'action': 'list',
        'path': 'link-only.zip',
      });
      expect(result.isError, isTrue);
      expect(result.output, contains('symlink'));
    } finally {
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test('read output stays within the token budget for large documents', () async {
    final temp = await Directory.systemTemp.createTemp('ocms_budget_');
    final tools = await makeTools(temp);
    try {
      final ws = '${temp.path}/workspace';
      final big = List.generate(
        4000,
        (i) => 'Строка номер $i ${'x' * 40}',
      ).join('\n');
      File('$ws/big.docx').writeAsBytesSync(
        makeDocx(
          body:
              '<w:p>${'<w:r><w:t xml:space="preserve">${XmlEscape.escape(big)}</w:t></w:r>'}</w:p>',
        ),
      );
      final result = await tools.execute('read', {'path': 'big.docx'});
      expect(result.isError, isFalse, reason: result.output);
      expect(result.output.length, lessThanOrEqualTo(61050));
      expect(result.output, contains('more lines'));
      File('$ws/huge.docx').writeAsBytesSync(
        makeDocx(body: '<w:p><w:r><w:t>${'y' * 70000}</w:t></w:r></w:p>'),
      );
      final huge = await tools.execute('read', {'path': 'huge.docx'});
      expect(huge.isError, isFalse, reason: huge.output);
      expect(huge.output.length, lessThanOrEqualTo(61050));
      expect(huge.output, contains('truncated'));
    } finally {
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });
}

class XmlEscape {
  static String escape(String value) => value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');
}
