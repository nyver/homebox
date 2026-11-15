import 'dart:io';
import 'dart:isolate';

import '../../core/localization/user_text.dart';
import '../../core/media/photo_metadata.dart';
import '../../core/util/local_path.dart';
import 'file_transfer.dart';

/// The bytes an upload actually encrypts: either the user's file itself or a
/// cleaned temporary copy of it. Call [release] once the upload is over.
final class PreparedUploadSource {
  PreparedUploadSource._(this.file, this._temporaryDirectory);

  /// The original file, uploaded as it is.
  PreparedUploadSource.original(File file) : this._(file, null);

  final File file;
  final Directory? _temporaryDirectory;

  /// True when [file] is a cleaned copy rather than the selected file.
  bool get isCopy => _temporaryDirectory != null;

  /// Deletes the temporary copy, if any. Never throws.
  Future<void> release() async {
    try {
      await _temporaryDirectory?.delete(recursive: true);
    } catch (_) {
      // Left in the OS temp directory, which the system clears.
    }
  }
}

/// Turns a user-selected local file into what is uploaded for it.
abstract interface class UploadSourcePreparer {
  Future<PreparedUploadSource> prepare(File source);
}

/// Uploads every file exactly as it is.
final class PassthroughUploadSourcePreparer implements UploadSourcePreparer {
  const PassthroughUploadSourcePreparer();

  @override
  Future<PreparedUploadSource> prepare(File source) async =>
      PreparedUploadSource.original(source);
}

/// Removes location, capture time and camera details from photos before they
/// are encrypted (see [stripPhotoMetadata]) while `enabled` returns true.
/// Other files, and photos with nothing to remove, are uploaded unchanged.
///
/// A photo is cleaned in memory, which needs about twice its size; one
/// larger than `maxPhotoSize` is refused rather than uploaded with its
/// metadata, and the error says how to upload it anyway.
final class PhotoMetadataUploadSourcePreparer implements UploadSourcePreparer {
  PhotoMetadataUploadSourcePreparer({
    required this._enabled,
    this._temporaryRoot,
    this._maxPhotoSize = defaultMaxPhotoSize,
  });

  /// Far above any phone camera's output, yet bounded on a phone's memory.
  static const int defaultMaxPhotoSize = 128 * 1024 * 1024;

  final bool Function() _enabled;
  final Directory? _temporaryRoot;
  final int _maxPhotoSize;

  @override
  Future<PreparedUploadSource> prepare(File source) async {
    if (!_enabled()) return PreparedUploadSource.original(source);
    // Sniffing first keeps videos and documents from being read whole.
    if (!await _looksLikeSupportedPhoto(source)) {
      return PreparedUploadSource.original(source);
    }
    final size = await source.length();
    // Oversized files fail later with the usual size-limit message.
    if (size > homeBoxMaxPlaintextFileSize) {
      return PreparedUploadSource.original(source);
    }
    final name = basenameOfLocalPath(source.path);
    if (size > _maxPhotoSize) {
      final limit = _maxPhotoSize ~/ (1024 * 1024);
      throw FormatException(
        UserText.of(
          en:
              '"$name" is too large for HomeBox to remove its location, date '
              'and camera details (the limit is $limit MiB). To upload it '
              'unchanged, turn off "Remove photo metadata" in Settings.',
          ru:
              '«$name» слишком велик, чтобы HomeBox удалил из него место, дату '
              'и сведения о камере (предел — $limit МиБ). Чтобы загрузить его '
              'без изменений, выключите «Удалять метаданные фото» в настройках.',
        ),
      );
    }
    final directory = await (_temporaryRoot ?? Directory.systemTemp).createTemp(
      'homebox-upload-',
    );
    try {
      final sourcePath = source.path;
      final targetPath = '${directory.path}${Platform.pathSeparator}$name';
      // Parsing a multi-megabyte photo on the UI isolate would stutter.
      final cleaned = await Isolate.run(() {
        final stripped = stripPhotoMetadata(File(sourcePath).readAsBytesSync());
        if (stripped == null) return false;
        File(targetPath).writeAsBytesSync(stripped, flush: true);
        return true;
      });
      if (!cleaned) {
        await _deleteQuietly(directory);
        return PreparedUploadSource.original(source);
      }
      return PreparedUploadSource._(File(targetPath), directory);
    } on FormatException {
      await _deleteQuietly(directory);
      throw FormatException(
        UserText.of(
          en:
              'HomeBox could not remove the location, date and camera details '
              'from "$name" because the image '
              'is damaged. To upload it unchanged, turn off "Remove photo '
              'metadata" in Settings.',
          ru:
              'HomeBox не удалось удалить место, дату и сведения о камере из '
              '«$name»: изображение повреждено. '
              'Чтобы загрузить его без изменений, выключите «Удалять '
              'метаданные фото» в настройках.',
        ),
      );
    } catch (_) {
      await _deleteQuietly(directory);
      rethrow;
    }
  }

  static Future<bool> _looksLikeSupportedPhoto(File file) async {
    final RandomAccessFile handle;
    try {
      handle = await file.open();
    } on FileSystemException {
      return false; // The upload itself reports the unreadable file.
    }
    try {
      final header = await handle.read(photoFormatSniffLength);
      return detectPhotoFormat(header) != null;
    } finally {
      await handle.close();
    }
  }

  static Future<void> _deleteQuietly(Directory directory) async {
    try {
      await directory.delete(recursive: true);
    } catch (_) {}
  }
}
