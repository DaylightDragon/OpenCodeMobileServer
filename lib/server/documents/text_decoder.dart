import 'dart:convert';

class DecodedText {
  const DecodedText({
    required this.text,
    required this.encoding,
    this.hasBom = false,
  });

  final String text;
  final String encoding;
  final bool hasBom;
}

class BinaryContentException implements Exception {
  BinaryContentException(this.message);
  final String message;
  @override
  String toString() => message;
}

// Windows-1251 upper half (0x80..0xFF). 0x98 is undefined in the codepage.
const _cp1251High =
    '\u0402\u0403\u201a\u0453\u201e\u2026\u2020\u2021\u20ac\u2030\u0409\u2039'
    '\u040a\u040c\u040b\u040f\u0452\u2018\u2019\u201c\u201d\u2022\u2013\u2014'
    '\ufffd\u2122\u0459\u203a\u045a\u045c\u045b\u045f\u00a0\u040e\u045e\u0408'
    '\u00a4\u0490\u00a6\u00a7\u0401\u00a9\u0404\u00ab\u00ac\u00ad\u00ae\u0407'
    '\u00b0\u00b1\u0406\u0456\u0491\u00b5\u00b6\u00b7\u0451\u2116\u0454\u00bb'
    '\u0458\u0405\u0455\u0457\u0410\u0411\u0412\u0413\u0414\u0415\u0416\u0417'
    '\u0418\u0419\u041a\u041b\u041c\u041d\u041e\u041f\u0420\u0421\u0422\u0423'
    '\u0424\u0425\u0426\u0427\u0428\u0429\u042a\u042b\u042c\u042d\u042e\u042f'
    '\u0430\u0431\u0432\u0433\u0434\u0435\u0436\u0437\u0438\u0439\u043a\u043b'
    '\u043c\u043d\u043e\u043f\u0440\u0441\u0442\u0443\u0444\u0445\u0446\u0447'
    '\u0448\u0449\u044a\u044b\u044c\u044d\u044e\u044f';

String decodeCp1251(List<int> bytes) {
  final out = StringBuffer();
  for (final byte in bytes) {
    if (byte < 0x80) {
      out.writeCharCode(byte);
    } else {
      out.write(_cp1251High[byte - 0x80]);
    }
  }
  return out.toString();
}

bool startsWithBytes(List<int> bytes, List<int> prefix) {
  if (bytes.length < prefix.length) return false;
  for (var i = 0; i < prefix.length; i++) {
    if (bytes[i] != prefix[i]) return false;
  }
  return true;
}

bool _looksUtf16(List<int> bytes) {
  if (bytes.length < 4 || bytes.length.isOdd) return false;
  final sample = bytes.length > 512 ? 512 : bytes.length;
  var zeroOdd = 0;
  var zeroEven = 0;
  for (var i = 0; i < sample; i++) {
    if (bytes[i] == 0) {
      if (i.isOdd) {
        zeroOdd++;
      } else {
        zeroEven++;
      }
    }
  }
  final pairs = sample ~/ 2;
  return zeroOdd > pairs * 0.35 || zeroEven > pairs * 0.35;
}

bool looksBinary(List<int> bytes) {
  if (startsWithBytes(bytes, const [0xFF, 0xFE]) ||
      startsWithBytes(bytes, const [0xFE, 0xFF]) ||
      startsWithBytes(bytes, const [0xEF, 0xBB, 0xBF])) {
    return false;
  }
  if (_looksUtf16(bytes)) return false;
  final sample = bytes.length > 4096 ? 4096 : bytes.length;
  for (var i = 0; i < sample; i++) {
    if (bytes[i] == 0) return true;
  }
  return false;
}

DecodedText decodeTextBytes(List<int> bytes) {
  if (startsWithBytes(bytes, const [0xEF, 0xBB, 0xBF])) {
    return DecodedText(
      text: utf8.decode(bytes.sublist(3), allowMalformed: true),
      encoding: 'utf-8',
      hasBom: true,
    );
  }
  if (startsWithBytes(bytes, const [0xFF, 0xFE])) {
    return DecodedText(
      text: _decodeUtf16(bytes.sublist(2), littleEndian: true),
      encoding: 'utf-16le',
      hasBom: true,
    );
  }
  if (startsWithBytes(bytes, const [0xFE, 0xFF])) {
    return DecodedText(
      text: _decodeUtf16(bytes.sublist(2), littleEndian: false),
      encoding: 'utf-16be',
      hasBom: true,
    );
  }
  if (_looksUtf16(bytes)) {
    final littleEndian = bytes.length >= 2 && bytes[0] != 0 && bytes[1] == 0;
    return DecodedText(
      text: _decodeUtf16(bytes, littleEndian: littleEndian),
      encoding: littleEndian ? 'utf-16le' : 'utf-16be',
    );
  }
  try {
    return DecodedText(
      text: utf8.decode(bytes, allowMalformed: false),
      encoding: 'utf-8',
    );
  } on FormatException {
    return DecodedText(text: decodeCp1251(bytes), encoding: 'windows-1251');
  }
}

String _decodeUtf16(List<int> bytes, {required bool littleEndian}) {
  final units = <int>[];
  for (var i = 0; i + 1 < bytes.length; i += 2) {
    final unit = littleEndian
        ? bytes[i] | (bytes[i + 1] << 8)
        : (bytes[i] << 8) | bytes[i + 1];
    units.add(unit);
  }
  return String.fromCharCodes(units);
}
