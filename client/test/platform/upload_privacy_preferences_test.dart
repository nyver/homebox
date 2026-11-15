import 'package:flutter_test/flutter_test.dart';
import 'package:homebox_client/core/platform/upload_privacy_preferences.dart';

final class _MemoryStorage implements UploadPrivacyStorage {
  String? value;
  bool fail = false;

  @override
  Future<String?> read() async {
    if (fail) throw StateError('storage unavailable');
    return value;
  }

  @override
  Future<void> write(String value) async {
    if (fail) throw StateError('storage unavailable');
    this.value = value;
  }
}

void main() {
  test('photo metadata is removed by default', () async {
    final prefs = UploadPrivacyPreferences(_MemoryStorage());
    addTearDown(prefs.dispose);
    expect(prefs.stripPhotoMetadata, isTrue);
    await prefs.initialize();
    expect(prefs.stripPhotoMetadata, isTrue);
  });

  test('turning it off persists and notifies', () async {
    final storage = _MemoryStorage();
    final prefs = UploadPrivacyPreferences(storage);
    addTearDown(prefs.dispose);
    var notified = 0;
    prefs.addListener(() => notified++);

    await prefs.setStripPhotoMetadata(false);
    await prefs.setStripPhotoMetadata(false);

    expect(prefs.stripPhotoMetadata, isFalse);
    expect(notified, 1);
    final reloaded = UploadPrivacyPreferences(storage);
    addTearDown(reloaded.dispose);
    await reloaded.initialize();
    expect(reloaded.stripPhotoMetadata, isFalse);
  });

  test(
    'a storage failure keeps the safe default and the session choice',
    () async {
      final storage = _MemoryStorage()..fail = true;
      final prefs = UploadPrivacyPreferences(storage);
      addTearDown(prefs.dispose);
      await prefs.initialize();
      expect(prefs.stripPhotoMetadata, isTrue);

      await prefs.setStripPhotoMetadata(false);
      expect(prefs.stripPhotoMetadata, isFalse);
    },
  );
}
