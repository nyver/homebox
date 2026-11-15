import 'dart:typed_data';

/// Removes identifying metadata from a photo without re-encoding its pixels.
///
/// Smartphone photos carry EXIF (capture date, GPS position, camera make,
/// model and serial number, owner name), XMP and IPTC blocks, comments, and
/// sometimes vendor trailers or embedded preview images that repeat the same
/// fields. This rewrites the container losslessly, dropping all of that and
/// keeping only what a viewer needs to show the image as it was taken:
///
/// * JPEG: drops APP1 (EXIF, XMP), APP3–APP13 (IPTC/Photoshop and vendor
///   blocks), APP15, comments, non-ICC APP2 blocks (MPF, FlashPix) and
///   everything after the end-of-image marker (MPF secondary images,
///   vendor trailers). Keeps JFIF, ICC colour profiles and Adobe colour
///   transform blocks.
/// * PNG: drops `eXIf`, `tEXt`, `zTXt`, `iTXt`, `tIME` and `dSIG` chunks and
///   any bytes after `IEND`.
/// * WebP: drops the `EXIF` and `XMP ` chunks and any bytes after the RIFF
///   payload.
///
/// For JPEG and PNG the EXIF orientation flag is written back as a minimal
/// EXIF block holding nothing else, so a portrait photo is not shown sideways.
///
/// Returns null when [bytes] is not one of these formats or contains nothing
/// to remove, so the caller can upload the original unchanged. Throws a
/// [FormatException] when the image is recognised but malformed, so it is
/// never uploaded with its metadata by mistake.
Uint8List? stripPhotoMetadata(Uint8List bytes) {
  final stripped = switch (detectPhotoFormat(bytes)) {
    PhotoFormat.jpeg => _stripJpeg(bytes),
    PhotoFormat.png => _stripPng(bytes),
    PhotoFormat.webp => _stripWebp(bytes),
    null => null,
  };
  // An already-clean photo (e.g. one stripped before) rebuilds to itself.
  if (stripped == null || _sameBytes(stripped, bytes)) return null;
  return stripped;
}

/// Image containers [stripPhotoMetadata] can clean.
enum PhotoFormat { jpeg, png, webp }

/// How many leading bytes [detectPhotoFormat] needs.
const int photoFormatSniffLength = 12;

/// Identifies a supported image by its signature, not its file name.
PhotoFormat? detectPhotoFormat(List<int> header) {
  if (header.length >= 3 &&
      header[0] == 0xFF &&
      header[1] == 0xD8 &&
      header[2] == 0xFF) {
    return PhotoFormat.jpeg;
  }
  if (_startsWith(header, _pngSignature)) return PhotoFormat.png;
  if (header.length >= 12 &&
      _asciiAt(header, 0, 'RIFF') &&
      _asciiAt(header, 8, 'WEBP')) {
    return PhotoFormat.webp;
  }
  return null;
}

// ---------------------------------------------------------------------------
// JPEG

const int _markerSoi = 0xD8;
const int _markerEoi = 0xD9;
const int _markerSos = 0xDA;
const int _markerApp0 = 0xE0;
const int _markerApp1 = 0xE1;
const int _markerApp2 = 0xE2;
const int _markerApp14 = 0xEE;
const int _markerApp15 = 0xEF;
const int _markerCom = 0xFE;

Uint8List _stripJpeg(Uint8List bytes) {
  final orientation = _jpegOrientation(bytes);
  final out = BytesBuilder(copy: false)..add(const [0xFF, _markerSoi]);
  var orientationWritten = orientation == null;
  var pos = 2;
  while (pos < bytes.length) {
    if (bytes[pos] != 0xFF) {
      throw const FormatException('Malformed JPEG: expected a marker.');
    }
    // Any number of 0xFF fill bytes may precede a marker.
    while (pos < bytes.length && bytes[pos] == 0xFF) {
      pos++;
    }
    if (pos >= bytes.length) {
      throw const FormatException('Malformed JPEG: truncated marker.');
    }
    final marker = bytes[pos++];
    if (marker == _markerEoi) {
      out.add(const [0xFF, _markerEoi]);
      // Anything after EOI (MPF previews, vendor trailers) is not part of
      // this image and is where phones keep extra copies of the metadata.
      break;
    }
    if (_isStandaloneMarker(marker)) {
      out.add([0xFF, marker]);
      continue;
    }
    if (marker == _markerSoi || pos + 2 > bytes.length) {
      throw const FormatException('Malformed JPEG: unexpected marker.');
    }
    final length = (bytes[pos] << 8) | bytes[pos + 1];
    final end = pos + length;
    if (length < 2 || end > bytes.length) {
      throw const FormatException('Malformed JPEG: bad segment length.');
    }
    if (!orientationWritten && marker != _markerApp0) {
      out.add(_jpegOrientationSegment(orientation!));
      orientationWritten = true;
    }
    final payload = Uint8List.sublistView(bytes, pos + 2, end);
    if (_keepJpegSegment(marker, payload)) {
      out
        ..add([0xFF, marker])
        ..add(Uint8List.sublistView(bytes, pos, end));
    }
    pos = end;
    if (marker == _markerSos) {
      // Entropy-coded data runs until the next marker that is neither a
      // stuffed 0xFF00 nor a restart marker.
      final dataStart = pos;
      while (pos < bytes.length) {
        if (bytes[pos] == 0xFF && pos + 1 < bytes.length) {
          final next = bytes[pos + 1];
          if (next != 0x00 && next != 0xFF && !_isRestartMarker(next)) break;
        }
        pos++;
      }
      // A truncated file without EOI keeps whatever scan data it has.
      out.add(Uint8List.sublistView(bytes, dataStart, pos));
    }
  }
  return out.takeBytes();
}

bool _keepJpegSegment(int marker, Uint8List payload) {
  if (marker == _markerCom) return false;
  if (marker < _markerApp0 || marker > _markerApp15) return true;
  return switch (marker) {
    _markerApp0 =>
      _asciiAt(payload, 0, 'JFIF\x00') || _asciiAt(payload, 0, 'JFXX\x00'),
    _markerApp2 => _asciiAt(payload, 0, 'ICC_PROFILE\x00'),
    _markerApp14 => _asciiAt(payload, 0, 'Adobe'),
    _ => false,
  };
}

bool _isRestartMarker(int marker) => marker >= 0xD0 && marker <= 0xD7;

bool _isStandaloneMarker(int marker) =>
    marker == 0x01 || _isRestartMarker(marker);

/// The non-default orientation from the first EXIF block before the image
/// data, or null.
int? _jpegOrientation(Uint8List bytes) {
  var pos = 2;
  while (pos + 4 <= bytes.length && bytes[pos] == 0xFF) {
    final marker = bytes[pos + 1];
    if (marker == _markerSos || marker == _markerEoi) return null;
    if (marker == 0xFF || _isStandaloneMarker(marker)) {
      pos += marker == 0xFF ? 1 : 2;
      continue;
    }
    final length = (bytes[pos + 2] << 8) | bytes[pos + 3];
    final end = pos + 2 + length;
    if (length < 2 || end > bytes.length) return null;
    if (marker == _markerApp1) {
      final payload = Uint8List.sublistView(bytes, pos + 4, end);
      if (_asciiAt(payload, 0, 'Exif\x00\x00')) {
        return _tiffOrientation(Uint8List.sublistView(payload, 6));
      }
    }
    pos = end;
  }
  return null;
}

Uint8List _jpegOrientationSegment(int orientation) {
  final exif = [..._exifHeader, ..._tiffWithOrientation(orientation)];
  final length = exif.length + 2;
  return Uint8List.fromList([
    0xFF,
    _markerApp1,
    length >> 8,
    length & 0xFF,
    ...exif,
  ]);
}

const List<int> _exifHeader = [0x45, 0x78, 0x69, 0x66, 0x00, 0x00];

// ---------------------------------------------------------------------------
// PNG

const List<int> _pngSignature = [
  0x89,
  0x50,
  0x4E,
  0x47,
  0x0D,
  0x0A,
  0x1A,
  0x0A,
];

const Set<String> _pngMetadataChunks = {
  'eXIf',
  'tEXt',
  'zTXt',
  'iTXt',
  'tIME',
  'dSIG',
};

Uint8List _stripPng(Uint8List bytes) {
  final out = BytesBuilder(copy: false)..add(_pngSignature);
  var sawEnd = false;
  int? orientation;
  var orientationWritten = false;
  var pos = _pngSignature.length;
  while (pos < bytes.length) {
    if (pos + 12 > bytes.length) {
      throw const FormatException('Malformed PNG: truncated chunk.');
    }
    final length = _readUint32BE(bytes, pos);
    final type = String.fromCharCodes(bytes, pos + 4, pos + 8);
    final end = pos + 12 + length;
    if (end > bytes.length) {
      throw const FormatException('Malformed PNG: bad chunk length.');
    }
    if (type == 'eXIf') {
      orientation ??= _tiffOrientation(
        Uint8List.sublistView(bytes, pos + 8, pos + 8 + length),
      );
    }
    if ((type == 'IDAT' || type == 'IEND') &&
        !orientationWritten &&
        orientation != null) {
      out.add(_pngChunk('eXIf', _tiffWithOrientation(orientation)));
      orientationWritten = true;
    }
    if (!_pngMetadataChunks.contains(type)) {
      out.add(Uint8List.sublistView(bytes, pos, end));
    }
    pos = end;
    if (type == 'IEND') {
      sawEnd = true;
      break;
    }
  }
  if (!sawEnd) {
    throw const FormatException('Malformed PNG: missing IEND.');
  }
  return out.takeBytes(); // bytes after IEND are dropped
}

Uint8List _pngChunk(String type, List<int> data) {
  final typeAndData = Uint8List.fromList([...type.codeUnits, ...data]);
  final chunk = BytesBuilder(copy: false)
    ..add(_uint32BE(data.length))
    ..add(typeAndData)
    ..add(_uint32BE(_crc32(typeAndData)));
  return chunk.takeBytes();
}

// ---------------------------------------------------------------------------
// WebP

const int _webpExifFlag = 0x08;
const int _webpXmpFlag = 0x04;

Uint8List _stripWebp(Uint8List bytes) {
  final riffEnd = 8 + _readUint32LE(bytes, 4);
  if (riffEnd > bytes.length || riffEnd < 12) {
    throw const FormatException('Malformed WebP: bad RIFF size.');
  }
  final body = BytesBuilder(copy: false)..add(const [0x57, 0x45, 0x42, 0x50]);
  var pos = 12;
  while (pos < riffEnd) {
    if (pos + 8 > riffEnd) {
      throw const FormatException('Malformed WebP: truncated chunk.');
    }
    final type = String.fromCharCodes(bytes, pos, pos + 4);
    final size = _readUint32LE(bytes, pos + 4);
    final dataEnd = pos + 8 + size;
    final end = dataEnd + (size & 1); // chunks are padded to an even size
    if (dataEnd > riffEnd) {
      throw const FormatException('Malformed WebP: bad chunk size.');
    }
    final chunkEnd = end > riffEnd ? riffEnd : end;
    if (type == 'EXIF' || type == 'XMP ') {
      // Dropped.
    } else if (type == 'VP8X' && size >= 1) {
      final chunk = Uint8List.fromList(bytes.sublist(pos, chunkEnd));
      chunk[8] &= ~(_webpExifFlag | _webpXmpFlag);
      body.add(chunk);
    } else {
      body.add(Uint8List.sublistView(bytes, pos, chunkEnd));
    }
    pos = end;
  }
  final payload = body.takeBytes();
  return (BytesBuilder(copy: false)
        ..add(const [0x52, 0x49, 0x46, 0x46])
        ..add(_uint32LE(payload.length))
        ..add(payload))
      .takeBytes();
}

// ---------------------------------------------------------------------------
// TIFF / EXIF orientation

const int _tiffOrientationTag = 0x0112;
const int _tiffTypeShort = 3;

/// Reads tag 0x0112 from IFD0 of a TIFF structure (the body of an EXIF
/// block). Returns it only when it is a valid non-default value (2–8).
int? _tiffOrientation(Uint8List tiff) {
  if (tiff.length < 8) return null;
  final bool littleEndian;
  if (tiff[0] == 0x49 && tiff[1] == 0x49) {
    littleEndian = true;
  } else if (tiff[0] == 0x4D && tiff[1] == 0x4D) {
    littleEndian = false;
  } else {
    return null;
  }
  final data = ByteData.sublistView(tiff);
  final endian = littleEndian ? Endian.little : Endian.big;
  if (data.getUint16(2, endian) != 42) return null;
  final ifd = data.getUint32(4, endian);
  if (ifd + 2 > tiff.length) return null;
  final count = data.getUint16(ifd, endian);
  for (var i = 0; i < count; i++) {
    final entry = ifd + 2 + i * 12;
    if (entry + 12 > tiff.length) return null;
    if (data.getUint16(entry, endian) != _tiffOrientationTag) continue;
    if (data.getUint16(entry + 2, endian) != _tiffTypeShort ||
        data.getUint32(entry + 4, endian) != 1) {
      return null;
    }
    final value = data.getUint16(entry + 8, endian);
    return value >= 2 && value <= 8 ? value : null;
  }
  return null;
}

/// A big-endian TIFF structure whose IFD0 holds only the orientation tag.
List<int> _tiffWithOrientation(int orientation) => [
  0x4D, 0x4D, 0x00, 0x2A, // "MM", 42
  0x00, 0x00, 0x00, 0x08, // IFD0 offset
  0x00, 0x01, // one entry
  0x01, 0x12, 0x00, 0x03, // tag 0x0112, SHORT
  0x00, 0x00, 0x00, 0x01, // count 1
  0x00, orientation, 0x00, 0x00, // value, padded
  0x00, 0x00, 0x00, 0x00, // no next IFD
];

// ---------------------------------------------------------------------------
// Helpers

bool _sameBytes(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _startsWith(List<int> bytes, List<int> prefix) {
  if (bytes.length < prefix.length) return false;
  for (var i = 0; i < prefix.length; i++) {
    if (bytes[i] != prefix[i]) return false;
  }
  return true;
}

bool _asciiAt(List<int> bytes, int offset, String text) {
  if (offset + text.length > bytes.length) return false;
  for (var i = 0; i < text.length; i++) {
    if (bytes[offset + i] != text.codeUnitAt(i)) return false;
  }
  return true;
}

int _readUint32BE(Uint8List bytes, int offset) =>
    ByteData.sublistView(bytes).getUint32(offset, Endian.big);

int _readUint32LE(Uint8List bytes, int offset) =>
    ByteData.sublistView(bytes).getUint32(offset, Endian.little);

Uint8List _uint32BE(int value) =>
    Uint8List(4)..buffer.asByteData().setUint32(0, value, Endian.big);

Uint8List _uint32LE(int value) =>
    Uint8List(4)..buffer.asByteData().setUint32(0, value, Endian.little);

final List<int> _crcTable = List<int>.generate(256, (n) {
  var c = n;
  for (var k = 0; k < 8; k++) {
    c = (c & 1) != 0 ? 0xEDB88320 ^ (c >>> 1) : c >>> 1;
  }
  return c;
}, growable: false);

int _crc32(List<int> bytes) {
  var crc = 0xFFFFFFFF;
  for (final byte in bytes) {
    crc = _crcTable[(crc ^ byte) & 0xFF] ^ (crc >>> 8);
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}
