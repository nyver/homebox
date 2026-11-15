import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:homebox_client/core/media/photo_metadata.dart';
import 'package:homebox_client/features/files/upload_source.dart';

void main() {
  late Directory work;
  late Directory temporaryRoot;
  var enabled = true;
  late PhotoMetadataUploadSourcePreparer preparer;

  setUp(() async {
    work = await Directory.systemTemp.createTemp('homebox_upload_source_');
    temporaryRoot = await Directory('${work.path}/tmp').create();
    enabled = true;
    preparer = PhotoMetadataUploadSourcePreparer(
      enabled: () => enabled,
      temporaryRoot: temporaryRoot,
    );
  });
  tearDown(() => work.delete(recursive: true));

  Future<File> copyFixture(String fixture, String as) =>
      File('test/fixtures/$fixture').copy('${work.path}/$as');

  test('a photo is replaced by a cleaned copy until it is released', () async {
    final source = await copyFixture('photo_with_metadata.jpg', 'IMG_1.jpg');
    final original = await source.readAsBytes();

    final prepared = await preparer.prepare(source);

    expect(prepared.isCopy, isTrue);
    expect(prepared.file.path, isNot(source.path));
    expect(prepared.file.path, endsWith('IMG_1.jpg'));
    expect(await prepared.file.readAsBytes(), stripPhotoMetadata(original));
    // The user's own file is never modified.
    expect(await source.readAsBytes(), original);

    await prepared.release();
    expect(temporaryRoot.listSync(), isEmpty);
  });

  test('is recognised by content even under another name', () async {
    final source = await copyFixture('photo_with_metadata.png', 'scan.bin');
    final prepared = await preparer.prepare(source);
    addTearDown(prepared.release);
    expect(prepared.isCopy, isTrue);
  });

  test('turned off, photos are uploaded as they are', () async {
    enabled = false;
    final source = await copyFixture('photo_with_metadata.jpg', 'IMG_1.jpg');
    final prepared = await preparer.prepare(source);
    expect(prepared.isCopy, isFalse);
    expect(prepared.file.path, source.path);
    expect(temporaryRoot.listSync(), isEmpty);
  });

  test('other files and already clean photos are not copied', () async {
    final text = await File('${work.path}/notes.txt').writeAsString('hello');
    final clean = File('${work.path}/clean.jpg');
    await clean.writeAsBytes(
      stripPhotoMetadata(
        await File('test/fixtures/photo_with_metadata.jpg').readAsBytes(),
      )!,
    );

    for (final source in [text, clean]) {
      final prepared = await preparer.prepare(source);
      expect(prepared.isCopy, isFalse, reason: source.path);
      expect(prepared.file.path, source.path);
    }
    expect(temporaryRoot.listSync(), isEmpty);
  });

  test(
    'a damaged photo fails with advice instead of leaking metadata',
    () async {
      final source = File('${work.path}/broken.jpg');
      await source.writeAsBytes(
        Uint8List.fromList([
          0xFF, 0xD8, 0xFF, 0xE1, 0x7F, 0xFF, //
          ...'Exif\x00\x00SECRET'.codeUnits,
        ]),
      );

      await expectLater(
        preparer.prepare(source),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            allOf(contains('broken.jpg'), contains('Remove photo metadata')),
          ),
        ),
      );
      expect(temporaryRoot.listSync(), isEmpty);
    },
  );

  test('a photo too large to clean in memory is refused with advice', () async {
    final source = await copyFixture('photo_with_metadata.jpg', 'huge.jpg');
    final small = PhotoMetadataUploadSourcePreparer(
      enabled: () => true,
      temporaryRoot: temporaryRoot,
      maxPhotoSize: 1024,
    );
    await expectLater(
      small.prepare(source),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          allOf(contains('huge.jpg'), contains('Remove photo metadata')),
        ),
      ),
    );
    expect(temporaryRoot.listSync(), isEmpty);
  });

  test('a missing file is left for the upload to report', () async {
    final missing = File('${work.path}/gone.jpg');
    final prepared = await preparer.prepare(missing);
    expect(prepared.isCopy, isFalse);
    expect(prepared.file.path, missing.path);
  });
}
