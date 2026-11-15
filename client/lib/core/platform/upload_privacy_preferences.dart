import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

abstract interface class UploadPrivacyStorage {
  Future<String?> read();

  Future<void> write(String value);
}

final class PlatformUploadPrivacyStorage implements UploadPrivacyStorage {
  const PlatformUploadPrivacyStorage([
    this._storage = const FlutterSecureStorage(),
  ]);

  static const _key = 'homebox.upload.strip_photo_metadata.v1';
  final FlutterSecureStorage _storage;

  @override
  Future<String?> read() => _storage.read(key: _key);

  @override
  Future<void> write(String value) => _storage.write(key: _key, value: value);
}

/// This device's privacy choices for uploaded files.
///
/// [stripPhotoMetadata] is on by default: a photo's location, capture time
/// and camera details are removed before it is encrypted, so neither family
/// members it is shared with nor anyone it is later passed on to can read
/// them. Until [initialize] has loaded a saved choice the safe default
/// applies, so an early upload is never sent with its metadata by mistake.
final class UploadPrivacyPreferences extends ChangeNotifier {
  UploadPrivacyPreferences([UploadPrivacyStorage? storage])
    : _storage = storage ?? const PlatformUploadPrivacyStorage();

  final UploadPrivacyStorage _storage;
  bool _stripPhotoMetadata = true;

  bool get stripPhotoMetadata => _stripPhotoMetadata;

  Future<void> initialize() async {
    final String? stored;
    try {
      stored = await _storage.read();
    } catch (_) {
      return; // A preference must never prevent app startup.
    }
    final strip = stored != 'false';
    if (strip == _stripPhotoMetadata) return;
    _stripPhotoMetadata = strip;
    notifyListeners();
  }

  Future<void> setStripPhotoMetadata(bool strip) async {
    if (strip == _stripPhotoMetadata) return;
    _stripPhotoMetadata = strip;
    notifyListeners();
    try {
      await _storage.write('$strip');
    } catch (_) {
      // The choice still applies for this app session.
    }
  }
}
