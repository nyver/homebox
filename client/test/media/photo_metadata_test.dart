import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:archive/archive.dart' show getCrc32;
import 'package:flutter_test/flutter_test.dart';
import 'package:homebox_client/core/media/photo_metadata.dart';

// The fixtures were made with Pillow: a 16x8 image (red left half) with
// EXIF orientation 6 (rotate 90° clockwise), GPS position, capture time,
// make, model and artist, XMP, and a comment; every identifying value
// contains "SECRET". The JPEG also carries an ICC profile and a trailing
// preview JPEG with its own EXIF, like the MPF images phones append.
Uint8List _fixture(String name) =>
    File('test/fixtures/$name').readAsBytesSync();

bool _contains(List<int> haystack, String needle) {
  final pattern = needle.codeUnits;
  outer:
  for (var i = 0; i + pattern.length <= haystack.length; i++) {
    for (var j = 0; j < pattern.length; j++) {
      if (haystack[i + j] != pattern[j]) continue outer;
    }
    return true;
  }
  return false;
}

int _count(List<int> haystack, String needle) {
  var count = 0;
  final pattern = needle.codeUnits;
  outer:
  for (var i = 0; i + pattern.length <= haystack.length; i++) {
    for (var j = 0; j < pattern.length; j++) {
      if (haystack[i + j] != pattern[j]) continue outer;
    }
    count++;
  }
  return count;
}

Future<(int, int)> _decodedSize(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  final frame = await codec.getNextFrame();
  final size = (frame.image.width, frame.image.height);
  frame.image.dispose();
  codec.dispose();
  return size;
}

/// The (type, data) chunks of a PNG, checking each CRC on the way.
List<(String, Uint8List)> _pngChunks(Uint8List png) {
  final data = ByteData.sublistView(png);
  final chunks = <(String, Uint8List)>[];
  var pos = 8;
  while (pos < png.length) {
    final length = data.getUint32(pos);
    final type = String.fromCharCodes(png, pos + 4, pos + 8);
    final body = Uint8List.sublistView(png, pos + 8, pos + 8 + length);
    final crc = data.getUint32(pos + 8 + length);
    expect(
      crc,
      getCrc32(Uint8List.sublistView(png, pos + 4, pos + 8 + length)),
      reason: 'CRC of $type',
    );
    chunks.add((type, body));
    pos += 12 + length;
  }
  return chunks;
}

/// A structurally valid JPEG skeleton; [extra] goes right after APP0.
Uint8List _syntheticJpeg({List<int> extra = const [], List<int>? trailer}) =>
    Uint8List.fromList([
      0xFF, 0xD8, // SOI
      0xFF, 0xE0, 0x00, 0x10, ...'JFIF'.codeUnits, 0, 1, 1, 0, 0, 1, 0, 1,
      0, 0, // APP0 JFIF
      ...extra,
      0xFF, 0xDB, 0x00, 0x04, 0x00, 0x01, // DQT (content irrelevant here)
      0xFF, 0xDA, 0x00, 0x04, 0x01, 0x02, // SOS header
      0x12, 0xFF, 0x00, 0x34, 0xFF, 0xD3, 0x56, // scan: stuffing + RST3
      0xFF, 0xD9, // EOI
      ...?trailer,
    ]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('detectPhotoFormat', () {
    test('recognises photos by signature, not by name', () {
      expect(
        detectPhotoFormat(_fixture('photo_with_metadata.jpg')),
        PhotoFormat.jpeg,
      );
      expect(
        detectPhotoFormat(_fixture('photo_with_metadata.png')),
        PhotoFormat.png,
      );
      expect(
        detectPhotoFormat(_fixture('photo_with_metadata.webp')),
        PhotoFormat.webp,
      );
      expect(detectPhotoFormat('%PDF-1.7 hello'.codeUnits), isNull);
      expect(detectPhotoFormat(const [0xFF, 0xD8]), isNull);
    });

    test('other files are left alone', () {
      expect(stripPhotoMetadata(Uint8List.fromList('hello'.codeUnits)), isNull);
      expect(stripPhotoMetadata(Uint8List(0)), isNull);
    });
  });

  group('JPEG', () {
    test('drops EXIF, GPS, XMP, comments and trailing previews but keeps the '
        'image, its colour profile and its orientation', () async {
      final original = _fixture('photo_with_metadata.jpg');
      expect(_contains(original, 'SECRET'), isTrue);

      final stripped = stripPhotoMetadata(original)!;

      expect(_contains(stripped, 'SECRET'), isFalse);
      expect(_contains(stripped, 'adobe:ns:meta'), isFalse);
      expect(_contains(stripped, 'ICC_PROFILE'), isTrue);
      // Only the minimal orientation block is left: one EXIF header, and
      // it is the 34-byte segment written by the stripper.
      expect(_count(stripped, 'Exif\x00\x00'), 1);
      final exifAt = stripped.indexOf(0xE1) - 1;
      expect(stripped[exifAt], 0xFF);
      expect((stripped[exifAt + 2] << 8) | stripped[exifAt + 3], 34);
      // The second, appended JPEG is gone: the file ends at its own EOI.
      expect(stripped.sublist(stripped.length - 2), [0xFF, 0xD9]);
      expect(stripped.length, lessThan(original.length));

      // Still a valid JPEG, still shown upright (16x8 rotated to 8x16).
      expect(await _decodedSize(original), (8, 16));
      expect(await _decodedSize(stripped), (8, 16));
    });

    test('is idempotent', () {
      final once = stripPhotoMetadata(_fixture('photo_with_metadata.jpg'))!;
      expect(stripPhotoMetadata(once), isNull);
    });

    test('a JPEG without metadata is uploaded unchanged', () {
      expect(stripPhotoMetadata(_syntheticJpeg()), isNull);
    });

    test('copies scan data byte for byte across stuffing and restarts', () {
      final withComment = _syntheticJpeg(
        extra: [0xFF, 0xFE, 0x00, 0x08, ...'SECRET'.codeUnits],
        trailer: 'SECRET trailer'.codeUnits,
      );
      expect(stripPhotoMetadata(withComment), _syntheticJpeg());
    });

    test('drops metadata segments that appear between progressive scans', () {
      final jpeg = Uint8List.fromList([
        ..._syntheticJpeg().sublist(0, _syntheticJpeg().length - 2),
        0xFF, 0xED, 0x00, 0x08, ...'SECRET'.codeUnits, // APP13 (IPTC)
        0xFF, 0xDA, 0x00, 0x04, 0x01, 0x02, 0x77, // second scan
        0xFF, 0xD9,
      ]);
      final stripped = stripPhotoMetadata(jpeg)!;
      expect(_contains(stripped, 'SECRET'), isFalse);
      expect(stripped.sublist(stripped.length - 9), [
        0xFF, 0xDA, 0x00, 0x04, 0x01, 0x02, 0x77, 0xFF, 0xD9, //
      ]);
    });

    test('a damaged JPEG is refused rather than uploaded with metadata', () {
      final damaged = Uint8List.fromList([
        0xFF, 0xD8, //
        0xFF, 0xE1, 0x7F, 0xFF, ...'Exif\x00\x00SECRET'.codeUnits,
      ]);
      expect(() => stripPhotoMetadata(damaged), throwsFormatException);
    });
  });

  group('PNG', () {
    test('drops text, XMP and EXIF chunks and keeps the orientation', () async {
      final original = _fixture('photo_with_metadata.png');
      final originalTypes = [for (final (t, _) in _pngChunks(original)) t];
      expect(originalTypes, containsAll(['tEXt', 'iTXt', 'zTXt', 'eXIf']));

      final stripped = stripPhotoMetadata(original)!;

      expect(_contains(stripped, 'SECRET'), isFalse);
      final chunks = _pngChunks(stripped);
      final types = [for (final (t, _) in chunks) t];
      expect(types, isNot(contains('tEXt')));
      expect(types, isNot(contains('iTXt')));
      expect(types, isNot(contains('zTXt')));
      expect(types.first, 'IHDR');
      expect(types.last, 'IEND');
      // The rebuilt eXIf holds only orientation 6 and precedes the pixels.
      final exif = chunks.singleWhere((c) => c.$1 == 'eXIf').$2;
      expect(exif.length, 26);
      expect(exif[19], 6);
      expect(types.indexOf('eXIf'), lessThan(types.indexOf('IDAT')));
      final (width, height) = await _decodedSize(stripped);
      expect(width * height, 16 * 8);
      expect(stripPhotoMetadata(stripped), isNull);
    });

    test('a truncated PNG is refused', () {
      final original = _fixture('photo_with_metadata.png');
      expect(
        () => stripPhotoMetadata(
          Uint8List.sublistView(original, 0, original.length - 20),
        ),
        throwsFormatException,
      );
    });
  });

  group('WebP', () {
    test('drops the EXIF and XMP chunks and their header flags', () async {
      final original = _fixture('photo_with_metadata.webp');
      expect(_contains(original, 'SECRET'), isTrue);

      final stripped = stripPhotoMetadata(original)!;

      expect(_contains(stripped, 'SECRET'), isFalse);
      expect(_contains(stripped, 'EXIF'), isFalse);
      expect(_contains(stripped, 'XMP '), isFalse);
      final data = ByteData.sublistView(stripped);
      expect(data.getUint32(4, Endian.little), stripped.length - 8);
      expect(String.fromCharCodes(stripped, 12, 16), 'VP8X');
      expect(stripped[20] & 0x0C, 0);
      expect(await _decodedSize(stripped), (16, 8));
      expect(stripPhotoMetadata(stripped), isNull);
    });
  });
}
