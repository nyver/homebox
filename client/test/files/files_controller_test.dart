import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:homebox_client/core/e2ee/device_identity.dart';
import 'package:homebox_client/core/media/photo_metadata.dart';
import 'package:homebox_client/core/e2ee/vault_key_store.dart';
import 'package:homebox_client/core/e2ee/opaque_id.dart';
import 'package:homebox_client/core/storage/local_database.dart';
import 'package:homebox_client/core/transport/pinned_server_store.dart';
import 'package:homebox_client/features/files/files_controller.dart';
import 'package:homebox_client/features/files/upload_source.dart';
import 'package:homebox_client/features/server/server_connection_controller.dart';
import 'package:homebox_client/features/server/session_store.dart';
import 'package:homebox_client/features/sync/sync_engine.dart';

import '../support/memory_device_private_key_storage.dart';
import '../support/memory_pinned_server_storage.dart';
import '../support/memory_session_storage.dart';
import '../support/memory_vault_key_storage.dart';
import '../transport/fixture_server.dart';

/// A minimal, stateful fake HomeBox server covering exactly the login/node/
/// upload/download surface FilesController drives, so this test proves the
/// controller's own orchestration (encrypt -> create node -> upload chunks
/// -> complete -> list -> download -> decrypt -> verify) without needing
/// the real Go binary. Authorization is not enforced (single fake account),
/// matching what the real server's own httpapi integration test already
/// covers separately.
final class _FakeServer {
  static const String userId = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';

  final Map<String, Map<String, dynamic>> _nodes = {};
  final Map<String, List<Uint8List>> _uploadChunks = {};
  final Map<String, Map<String, dynamic>> _uploadSessions = {};
  final Map<String, List<Map<String, dynamic>>> _fileVersions =
      {}; // by nodeId, newest first
  final Map<String, Uint8List> _blobs = {}; // by immutable fileVersionId
  String? _registeredDeviceId;
  String? failUploadAt;
  int nodeCreateCount = 0;
  int uploadCreateCount = 0;
  String? returnPendingVersionForNode;

  bool _failUpload(HttpRequest request, String point) {
    if (failUploadAt != point) return false;
    failUploadAt = null;
    _writeJson(request, 503, {
      'error': {
        'code': 'UNAVAILABLE',
        'message': 'Simulated interrupted upload',
        'requestId': 'req',
      },
    });
    return true;
  }

  Future<HttpServer> start() => startFixtureServer(_handle);

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    final method = request.method;
    if (method == 'POST' && path == '/api/v1/auth/login') {
      final body = jsonDecode(
        await utf8.decoder.bind(request).join(),
      ) as Map<String, dynamic>;
      final deviceId = (body['device'] as Map<String, dynamic>)['id'] as String;
      _registeredDeviceId = deviceId;
      _writeJson(request, 200, {
        'user': {'id': userId, 'username': 'admin', 'role': 'ADMIN'},
        'device': {'id': deviceId, 'platform': 'WINDOWS'},
        'accessToken': 'access-token',
        'accessTokenExpiresAt': _accessTokenExpiresAt(),
        'refreshToken': 'refresh-token',
        'refreshTokenExpiresAt': '2026-02-01T00:00:00Z',
      });
    } else if (method == 'POST' && path == '/api/v1/auth/refresh') {
      // FilesController.ensureFreshSession() (via ServerConnectionController)
      // calls this whenever the access token looks expired or about to be;
      // a real value here (rather than nothing at all) keeps that check
      // from tearing down the session mid-test. Echoes the device actually
      // registered at login (like the real server would), not a hardcoded
      // placeholder, so anything keying off session.device.id after a
      // refresh — e.g. DeviceProvisioningController's self-exclusion check
      // — still sees the right device.
      _writeJson(request, 200, {
        'user': {'id': userId, 'username': 'admin', 'role': 'ADMIN'},
        'device': {'id': _registeredDeviceId, 'platform': 'WINDOWS'},
        'accessToken': 'access-token',
        'accessTokenExpiresAt': _accessTokenExpiresAt(),
        'refreshToken': 'refresh-token',
        'refreshTokenExpiresAt': '2026-02-01T00:00:00Z',
      });
    } else if (method == 'POST' && path == '/api/v1/nodes') {
      nodeCreateCount++;
      final body = jsonDecode(
        await utf8.decoder.bind(request).join(),
      ) as Map<String, dynamic>;
      final id = body['id'] as String;
      final node = {
        'id': id,
        'parentId': body['parentId'],
        'nodeType': body['nodeType'],
        'metadataCiphertext': body['metadataCiphertext'],
        'metadataKeyVersion': body['metadataKeyVersion'],
        'currentVersionId': null,
        'revision': 1,
        'createdAt': '2026-01-01T00:00:00Z',
        'updatedAt': '2026-01-01T00:00:00Z',
        'deletedAt': null,
      };
      _nodes[id] = node;
      if (_failUpload(request, 'after-node-create')) return;
      _writeJson(request, 201, node);
    } else if (method == 'GET' && path == '/api/v1/nodes/children') {
      final parentId = request.uri.queryParameters['parentId'];
      final children = _nodes.values
          .where((n) => n['parentId'] == parentId && n['deletedAt'] == null)
          .toList();
      _writeJson(request, 200, children);
    } else if (method == 'GET' && path == '/api/v1/sync/changes') {
      _writeJson(request, 200, {
        'changes': <dynamic>[],
        'nextAfter': 0,
        'hasMore': false,
      });
    } else if (method == 'PATCH' && path.startsWith('/api/v1/nodes/')) {
      final id = path.substring('/api/v1/nodes/'.length);
      final node = _nodes[id];
      final body = jsonDecode(
        await utf8.decoder.bind(request).join(),
      ) as Map<String, dynamic>;
      if (node == null) {
        _writeJson(request, 404, {
          'error': {
            'code': 'NOT_FOUND',
            'message': 'not found',
            'requestId': 'req',
          },
        });
        return;
      }
      if (node['revision'] != body['expectedRevision']) {
        _writeJson(request, 409, {
          'error': {
            'code': 'REVISION_CONFLICT',
            'message': 'stale revision',
            'requestId': 'req',
          },
        });
        return;
      }
      if (body['metadataCiphertext'] != null) {
        node['metadataCiphertext'] = body['metadataCiphertext'];
        node['metadataKeyVersion'] = body['metadataKeyVersion'];
      }
      if (body['moveParent'] == true) {
        node['parentId'] = body['parentId'];
      }
      node['revision'] = (node['revision'] as int) + 1;
      // Matches the real server: every node mutation bumps updated_at.
      node['updatedAt'] = DateTime.now().toUtc().toIso8601String();
      _writeJson(request, 200, node);
    } else if (method == 'DELETE' && path.startsWith('/api/v1/nodes/')) {
      final id = path.substring('/api/v1/nodes/'.length);
      final node = _nodes[id];
      final body = jsonDecode(
        await utf8.decoder.bind(request).join(),
      ) as Map<String, dynamic>;
      if (node == null) {
        _writeJson(request, 404, {
          'error': {
            'code': 'NOT_FOUND',
            'message': 'not found',
            'requestId': 'req',
          },
        });
        return;
      }
      if (node['revision'] != body['expectedRevision']) {
        _writeJson(request, 409, {
          'error': {
            'code': 'REVISION_CONFLICT',
            'message': 'stale revision',
            'requestId': 'req',
          },
        });
        return;
      }
      node['deletedAt'] = '2026-01-01T00:00:00Z';
      node['revision'] = (node['revision'] as int) + 1;
      request.response.statusCode = 204;
      await request.response.close();
    } else if (method == 'GET' && path.startsWith('/api/v1/nodes/')) {
      final id = path.substring('/api/v1/nodes/'.length);
      final node = _nodes[id];
      if (returnPendingVersionForNode == id &&
          node?['currentVersionId'] != null) {
        returnPendingVersionForNode = null;
        // Model a GET racing with an earlier completion: the next attempt
        // starts against the old revision, then loses the completion race.
        _writeJson(request, 200, {
          ...node!,
          'currentVersionId': null,
          'revision': 1,
        });
        return;
      }
      if (node?['currentVersionId'] != null &&
          _failUpload(request, 'after-complete-get')) {
        return;
      }
      if (node == null) {
        _writeJson(request, 404, {
          'error': {
            'code': 'NOT_FOUND',
            'message': 'not found',
            'requestId': 'req',
          },
        });
      } else {
        _writeJson(request, 200, node);
      }
    } else if (method == 'POST' && path.endsWith('/restore')) {
      final id = request.uri.pathSegments[request.uri.pathSegments.length - 2];
      final node = _nodes[id]!;
      node['deletedAt'] = null;
      node['revision'] = (node['revision'] as int) + 1;
      _writeJson(request, 200, node);
    } else if (method == 'POST' && path == '/api/v1/uploads') {
      uploadCreateCount++;
      if (_failUpload(request, 'upload-create')) return;
      final body = jsonDecode(
        await utf8.decoder.bind(request).join(),
      ) as Map<String, dynamic>;
      final uploadId = generateUuidV4();
      _uploadSessions[uploadId] = body;
      _uploadChunks[uploadId] = List.filled(
        body['chunkCount'] as int,
        Uint8List(0),
      );
      _writeJson(request, 201, {
        'id': uploadId,
        'chunkCount': body['chunkCount'],
        'receivedChunks': <int>[],
      });
    } else if (method == 'PUT' && path.contains('/chunks/')) {
      if (_failUpload(request, 'chunk')) return;
      final segments = request.uri.pathSegments;
      final uploadId = segments[segments.length - 3];
      final chunkNo = int.parse(segments.last);
      _uploadChunks[uploadId]![chunkNo] = await _collectBytes(request);
      request.response.statusCode = 204;
      await request.response.close();
    } else if (method == 'POST' && path.endsWith('/complete')) {
      if (_failUpload(request, 'before-complete')) return;
      final uploadId =
          request.uri.pathSegments[request.uri.pathSegments.length - 2];
      final body = jsonDecode(
        await utf8.decoder.bind(request).join(),
      ) as Map<String, dynamic>;
      final session = _uploadSessions[uploadId]!;
      final nodeId = session['targetNodeId'] as String;
      final node = _nodes[nodeId]!;
      if (node['revision'] != session['expectedRevision'] ||
          body['expectedRevision'] != session['expectedRevision']) {
        _writeJson(request, 409, {
          'error': {
            'code': 'REVISION_CONFLICT',
            'message': 'stale revision',
            'requestId': 'req',
          },
        });
        return;
      }
      final fileVersionId = session['fileVersionId'] as String;
      final blobBuilder = BytesBuilder(copy: false);
      for (final chunk in _uploadChunks[uploadId]!) {
        blobBuilder.add(chunk);
      }
      _blobs[fileVersionId] = blobBuilder.takeBytes();
      final newRevision = (node['revision'] as int) + 1;
      _fileVersions.putIfAbsent(nodeId, () => []).insert(0, {
        'id': fileVersionId,
        'blobId': session['blobId'],
        'e2eeHeader': session['e2eeHeader'],
        'wrappedFileKey': session['wrappedFileKey'],
        'keyScopeId': body['keyScopeId'] ?? 'scope',
        'keyVersion': body['keyVersion'] ?? 1,
        'revision': newRevision,
        'chunkCount': session['chunkCount'],
        'createdAt': DateTime.now().toUtc().toIso8601String(),
        'ciphertextSize': _blobs[fileVersionId]!.length,
      });
      node['currentVersionId'] = fileVersionId;
      node['metadataCiphertext'] = session['metadataCiphertext'];
      node['metadataKeyVersion'] = session['metadataKeyVersion'];
      node['revision'] = newRevision;
      node['updatedAt'] = DateTime.now().toUtc().toIso8601String();
      if (_failUpload(request, 'late-complete')) {
        returnPendingVersionForNode = nodeId;
        return;
      }
      if (_failUpload(request, 'after-complete')) return;
      _writeJson(request, 200, {
        'blobId': session['blobId'],
        'fileVersionId': fileVersionId,
        'revision': newRevision,
      });
    } else if (method == 'GET' && path.endsWith('/versions')) {
      final nodeId =
          request.uri.pathSegments[request.uri.pathSegments.length - 2];
      _writeJson(request, 200, _fileVersions[nodeId] ?? <dynamic>[]);
    } else if (method == 'GET' && path.endsWith('/content')) {
      final nodeId =
          request.uri.pathSegments[request.uri.pathSegments.length - 2];
      final versionId =
          request.uri.queryParameters['versionId'] ??
          _nodes[nodeId]?['currentVersionId'] as String?;
      final blob = _blobs[versionId];
      if (blob == null) {
        request.response.statusCode = 404;
        await request.response.close();
      } else {
        request.response
          ..statusCode = 200
          ..headers.contentType = ContentType.binary
          ..add(blob);
        await request.response.close();
      }
    } else {
      request.response.statusCode = 404;
      await request.response.close();
    }
  }

  /// A real near-future value (rather than a fixed past timestamp) so
  /// ServerConnectionController.ensureFreshSession() never sees this
  /// fixture's session as already expired.
  String _accessTokenExpiresAt() =>
      DateTime.now().toUtc().add(const Duration(minutes: 15)).toIso8601String();

  void _writeJson(HttpRequest request, int status, Object body) {
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    request.response.close();
  }
}

Future<Uint8List> _collectBytes(HttpRequest request) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in request) {
    builder.add(chunk);
  }
  return builder.takeBytes();
}

/// Waits for a background [SyncEngine.runOnce] (started by e.g.
/// [FilesController.createFolder] via `unawaited`) to actually finish its
/// real HTTP round trips. `pumpEventQueue` only flushes microtasks/timers a
/// fixed number of times, which is not reliably enough for several
/// sequential real localhost socket round trips (push, then its follow-up
/// GET, then the sync pull); polling wall-clock time via `Future.delayed`
/// lets the event loop actually service that I/O.
Future<void> _awaitBackgroundSync(SyncEngine engine) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (engine.status == SyncStatus.syncing) {
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('SyncEngine did not settle within the test timeout.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<ServerConnectionController> _connectedAndSignedIn(
  HttpServer httpServer,
) async {
  final controller = ServerConnectionController(
    deviceIdentityStore: DeviceIdentityStore(MemoryDevicePrivateKeyStorage()),
    serverStore: PinnedServerStore(MemoryPinnedServerStorage()),
    sessionStore: SessionStore(MemorySessionStorage()),
  );
  await controller.discover('127.0.0.1:${httpServer.port}');
  await controller.confirmTrust();
  await controller.login('admin', 'correct horse battery staple');
  if (controller.status != ServerConnectionStatus.authenticated) {
    throw StateError(
      'test setup failed to authenticate: ${controller.errorMessage}',
    );
  }
  return controller;
}

void main() {
  for (final failure in [
    'after-node-create',
    'upload-create',
    'chunk',
    'before-complete',
    'after-complete',
    'after-complete-get',
    'late-complete',
    'changed-destination',
    'deleted-destination',
  ]) {
    test(
      'retry after $failure reuses the original file without duplicates',
      () async {
        final fakeServer = _FakeServer();
        final httpServer = await fakeServer.start();
        addTearDown(() => httpServer.close(force: true));
        final connection = await _connectedAndSignedIn(httpServer);
        addTearDown(connection.dispose);
        final vault = VaultKeyStore(MemoryVaultKeyStorage());
        (await vault.createVault(userId: _FakeServer.userId)).destroy();
        final engine = SyncEngine(
          serverConnection: connection,
          localDatabase: LocalDatabase.openInMemory(),
        );
        addTearDown(engine.dispose);
        final files = FilesController(
          serverConnection: connection,
          vaultKeyStore: vault,
          syncEngine: engine,
        );
        addTearDown(files.dispose);
        final dir = await Directory.systemTemp.createTemp('homebox_retry_');
        addTearDown(() => dir.delete(recursive: true));
        final source = File('${dir.path}/source.txt');
        await source.writeAsString('original content');
        final good = File('${dir.path}/good.txt');
        await good.writeAsString('already uploaded');

        fakeServer.failUploadAt = failure.endsWith('-destination')
            ? 'chunk'
            : failure;
        final result = await files.uploadFiles(
          [source.path, good.path],
          fileNames: {source.path: 'renamed.txt'},
        );
        expect(result.succeeded, 1);
        expect(result.failed, 1);
        final originalIds = fakeServer._nodes.keys.toSet();
        var record = files.transfers.first;
        expect(record.canRetry, isTrue);

        if (failure.endsWith('-destination')) {
          final node = fakeServer._nodes.values.singleWhere(
            (node) => node['currentVersionId'] == null,
          );
          node['revision'] = (node['revision'] as int) + 1;
          if (failure == 'deleted-destination') {
            node['deletedAt'] = DateTime.now().toUtc().toIso8601String();
          }
          final snapshot = Map<String, dynamic>.of(node);
          final uploadCount = fakeServer.uploadCreateCount;
          await files.retryTransfer(record);
          expect(files.transfers.first.state, TransferState.failed);
          expect(fakeServer._nodes.keys.toSet(), originalIds);
          expect(
            node,
            snapshot,
            reason: 'retry must preserve concurrent changes',
          );
          expect(fakeServer.uploadCreateCount, uploadCount);
          return;
        }

        if (failure == 'chunk' || failure == 'late-complete') {
          // A retry can itself fail. Its next retry must retain the same node.
          if (failure == 'chunk') fakeServer.failUploadAt = 'chunk';
          await files.retryTransfer(record);
          expect(files.transfers.first.state, TransferState.failed);
          expect(fakeServer._nodes.keys.toSet(), originalIds);
          record = files.transfers.first;
        }

        // Repeated clicks must schedule only one retry, and a partial batch
        // must not send its successful files again.
        await Future.wait([
          files.retryTransfer(record),
          files.retryTransfer(record),
        ]);
        expect(
          files.transfers.first.state,
          TransferState.succeeded,
          reason: files.errorMessage,
        );
        expect(fakeServer._nodes.keys.toSet(), originalIds);
        expect(fakeServer.nodeCreateCount, 2);
        expect(files.entries.map((entry) => entry.name).toList()..sort(), [
          'good.txt',
          'renamed.txt',
        ]);
        final uploaded = files.entries.firstWhere(
          (entry) => entry.name == 'renamed.txt',
        );
        expect(fakeServer._fileVersions[uploaded.node.id], hasLength(1));
        if (failure == 'after-complete' || failure == 'after-complete-get') {
          expect(
            fakeServer.uploadCreateCount,
            2,
            reason: 'a confirmed committed version must not be uploaded again',
          );
        }
        final destination = '${dir.path}/downloaded.txt';
        expect(
          await files.downloadFile(uploaded, destination),
          isTrue,
          reason: files.errorMessage,
        );
        expect(await File(destination).readAsString(), 'original content');
      },
    );
  }

  test('createFolder fails clearly before a server connection, sign-in, and vault exist', () async {
    final serverConnection = ServerConnectionController(
      deviceIdentityStore: DeviceIdentityStore(MemoryDevicePrivateKeyStorage()),
      serverStore: PinnedServerStore(MemoryPinnedServerStorage()),
      sessionStore: SessionStore(MemorySessionStorage()),
    );
    addTearDown(serverConnection.dispose);
    final syncEngine = SyncEngine(
      serverConnection: serverConnection,
      localDatabase: LocalDatabase.openInMemory(),
    );
    addTearDown(syncEngine.dispose);
    final controller = FilesController(
      serverConnection: serverConnection,
      vaultKeyStore: VaultKeyStore(MemoryVaultKeyStorage()),
      syncEngine: syncEngine,
    );
    addTearDown(controller.dispose);

    expect(await controller.createFolder('Docs'), isFalse);
    expect(controller.errorMessage, contains('Connect'));
  });

  test('create folder, upload a file into it, list, download, and verify the plaintext round-trips exactly', () async {
    final fakeServer = _FakeServer();
    final httpServer = await fakeServer.start();
    addTearDown(() => httpServer.close(force: true));

    final serverConnection = await _connectedAndSignedIn(httpServer);
    addTearDown(serverConnection.dispose);

    final vaultKeyStore = VaultKeyStore(MemoryVaultKeyStorage());
    final recoverySecret = await vaultKeyStore.createVault(
      userId: _FakeServer.userId,
    );
    recoverySecret.destroy();

    final syncEngine = SyncEngine(
      serverConnection: serverConnection,
      localDatabase: LocalDatabase.openInMemory(),
    );
    addTearDown(syncEngine.dispose);
    final controller = FilesController(
      serverConnection: serverConnection,
      vaultKeyStore: vaultKeyStore,
      syncEngine: syncEngine,
    );
    addTearDown(controller.dispose);

    expect(await controller.createFolder('Documents'), isTrue);
    expect(controller.status, FilesStatus.ready);
    expect(controller.entries, hasLength(1));
    expect(controller.entries.single.name, 'Documents');
    expect(controller.entries.single.isDirectory, isTrue);

    controller.openFolder(controller.entries.single);
    await pumpEventQueue();
    expect(controller.breadcrumbNames, ['Documents']);
    expect(controller.entries, isEmpty);

    final tempDir = await Directory.systemTemp.createTemp(
      'homebox_files_test_',
    );
    addTearDown(() => tempDir.delete(recursive: true));
    final sourceFile = File('${tempDir.path}/photo.jpg');
    final originalBytes = Uint8List.fromList(
      List<int>.generate(10 * 1024 + 7, (i) => i % 256),
    );
    await sourceFile.writeAsBytes(originalBytes);

    expect(
      await controller.uploadFile(sourceFile.path),
      isTrue,
      reason: controller.errorMessage,
    );
    expect(controller.entries, hasLength(1));
    final uploaded = controller.entries.single;
    expect(uploaded.name, 'photo.jpg');
    expect(uploaded.isDirectory, isFalse);
    expect(uploaded.metadata.mimeType, 'image/jpeg');
    expect(uploaded.metadata.plaintextSha256, isNotNull);
    expect(uploaded.metadata.plaintextSize, originalBytes.length);

    final destinationPath = '${tempDir.path}/downloaded.jpg';
    expect(
      await controller.downloadFile(uploaded, destinationPath),
      isTrue,
      reason: controller.errorMessage,
    );
    final downloadedBytes = await File(destinationPath).readAsBytes();
    expect(downloadedBytes, originalBytes);
  });

  test(
    'entriesAsOf advances when the folder is (re)loaded, not on a pure re-sort',
    () async {
      final fakeServer = _FakeServer();
      final httpServer = await fakeServer.start();
      addTearDown(() => httpServer.close(force: true));

      final serverConnection = await _connectedAndSignedIn(httpServer);
      addTearDown(serverConnection.dispose);

      final vaultKeyStore = VaultKeyStore(MemoryVaultKeyStorage());
      final recoverySecret = await vaultKeyStore.createVault(
        userId: _FakeServer.userId,
      );
      recoverySecret.destroy();

      final syncEngine = SyncEngine(
        serverConnection: serverConnection,
        localDatabase: LocalDatabase.openInMemory(),
      );
      addTearDown(syncEngine.dispose);
      final controller = FilesController(
        serverConnection: serverConnection,
        vaultKeyStore: vaultKeyStore,
        syncEngine: syncEngine,
      );
      addTearDown(controller.dispose);

      expect(await controller.createFolder('Documents'), isTrue);
      final afterFirstLoad = controller.entriesAsOf;

      // A pure re-sort reorders the same entries without reloading them, so
      // the "as of" instant used for "Updated x ago" labels must not move -
      // otherwise those labels would silently tick forward on every unrelated
      // rebuild instead of staying fixed until new data actually arrives.
      controller.setSort(FileListSort.updatedAt);
      expect(controller.entriesAsOf, afterFirstLoad);

      // A new folder appearing is a real reload, so the reference instant
      // must move forward to reflect it.
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(await controller.createFolder('Photos'), isTrue);
      expect(controller.entriesAsOf.isAfter(afterFirstLoad), isTrue);
    },
  );

  test('busy transfers report their direction so the Files page can label upload vs. download progress', () async {
    final fakeServer = _FakeServer();
    final httpServer = await fakeServer.start();
    addTearDown(() => httpServer.close(force: true));
    final serverConnection = await _connectedAndSignedIn(httpServer);
    addTearDown(serverConnection.dispose);
    final vaultKeyStore = VaultKeyStore(MemoryVaultKeyStorage());
    final recoverySecret = await vaultKeyStore.createVault(
      userId: _FakeServer.userId,
    );
    recoverySecret.destroy();
    final syncEngine = SyncEngine(
      serverConnection: serverConnection,
      localDatabase: LocalDatabase.openInMemory(),
    );
    addTearDown(syncEngine.dispose);
    final controller = FilesController(
      serverConnection: serverConnection,
      vaultKeyStore: vaultKeyStore,
      syncEngine: syncEngine,
    );
    addTearDown(controller.dispose);

    final tempDir = await Directory.systemTemp.createTemp(
      'homebox_files_test_',
    );
    addTearDown(() => tempDir.delete(recursive: true));
    final sourceFile = File('${tempDir.path}/photo.jpg');
    await sourceFile.writeAsBytes(
      Uint8List.fromList(List<int>.generate(10 * 1024 + 7, (i) => i % 256)),
    );

    final observedDirections = <FileTransferDirection?>[];
    controller.addListener(() {
      if (controller.busy) observedDirections.add(controller.transferDirection);
    });

    expect(
      await controller.uploadFile(sourceFile.path),
      isTrue,
      reason: controller.errorMessage,
    );
    expect(observedDirections, isNotEmpty);
    expect(observedDirections, everyElement(FileTransferDirection.upload));
    expect(controller.transferDirection, isNull, reason: 'reset once idle');

    observedDirections.clear();
    final destinationPath = '${tempDir.path}/downloaded.jpg';
    expect(
      await controller.downloadFile(controller.entries.single, destinationPath),
      isTrue,
      reason: controller.errorMessage,
    );
    expect(observedDirections, isNotEmpty);
    expect(observedDirections, everyElement(FileTransferDirection.download));
    expect(controller.transferDirection, isNull, reason: 'reset once idle');
  });

  test('downloadFile and replaceFileContent wait for an in-flight transfer instead of failing', () async {
    final fakeServer = _FakeServer();
    final httpServer = await fakeServer.start();
    addTearDown(() => httpServer.close(force: true));
    final serverConnection = await _connectedAndSignedIn(httpServer);
    addTearDown(serverConnection.dispose);
    final vaultKeyStore = VaultKeyStore(MemoryVaultKeyStorage());
    final recoverySecret = await vaultKeyStore.createVault(
      userId: _FakeServer.userId,
    );
    recoverySecret.destroy();
    final syncEngine = SyncEngine(
      serverConnection: serverConnection,
      localDatabase: LocalDatabase.openInMemory(),
    );
    addTearDown(syncEngine.dispose);
    final controller = FilesController(
      serverConnection: serverConnection,
      vaultKeyStore: vaultKeyStore,
      syncEngine: syncEngine,
    );
    addTearDown(controller.dispose);

    final tempDir = await Directory.systemTemp.createTemp(
      'homebox_files_test_',
    );
    addTearDown(() => tempDir.delete(recursive: true));
    final existing = File('${tempDir.path}/existing.bin');
    await existing.writeAsBytes(
      Uint8List.fromList(List<int>.generate(5 * 1024, (i) => i % 256)),
    );
    expect(
      await controller.uploadFile(existing.path),
      isTrue,
      reason: controller.errorMessage,
    );
    final existingEntry = controller.entries.single;

    final second = File('${tempDir.path}/second.bin');
    await second.writeAsBytes(
      Uint8List.fromList(List<int>.generate(64 * 1024, (i) => i % 256)),
    );
    // Kicked off but not awaited, so it's still in flight (busy == true)
    // while the assertions below run against it concurrently.
    final inFlight = controller.uploadFiles([second.path]);
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!controller.busy) {
      if (DateTime.now().isAfter(deadline)) {
        fail('uploadFiles never reported busy within the test timeout.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }

    final completionOrder = <String>[];
    final replaced = controller
        .replaceFileContent(existingEntry, second.path)
        .whenComplete(() => completionOrder.add('replace'));
    final downloaded = controller
        .downloadFile(existingEntry, '${tempDir.path}/downloaded.bin')
        .whenComplete(() => completionOrder.add('download'));
    expect(controller.queuedTransfers, 2);

    final result = await inFlight;
    completionOrder.insert(0, 'upload');
    expect(
      result.succeeded,
      1,
      reason: 'the original in-flight upload must complete undisturbed',
    );
    expect(await replaced, isTrue, reason: controller.errorMessage);
    expect(await downloaded, isTrue, reason: controller.errorMessage);
    expect(completionOrder, ['upload', 'replace', 'download']);
    expect(controller.queuedTransfers, 0);
    expect(controller.busy, isFalse);
    expect(
      await File('${tempDir.path}/downloaded.bin').readAsBytes(),
      await existing.readAsBytes(),
      reason: 'the queued download keeps the version it was requested for',
    );
  });

  test(
    'two downloadFile calls started back to back run one after the other',
    () async {
      final fakeServer = _FakeServer();
      final httpServer = await fakeServer.start();
      addTearDown(() => httpServer.close(force: true));
      final serverConnection = await _connectedAndSignedIn(httpServer);
      addTearDown(serverConnection.dispose);
      final vaultKeyStore = VaultKeyStore(MemoryVaultKeyStorage());
      final recoverySecret = await vaultKeyStore.createVault(
        userId: _FakeServer.userId,
      );
      recoverySecret.destroy();
      final syncEngine = SyncEngine(
        serverConnection: serverConnection,
        localDatabase: LocalDatabase.openInMemory(),
      );
      addTearDown(syncEngine.dispose);
      final controller = FilesController(
        serverConnection: serverConnection,
        vaultKeyStore: vaultKeyStore,
        syncEngine: syncEngine,
      );
      addTearDown(controller.dispose);

      final tempDir = await Directory.systemTemp.createTemp(
        'homebox_files_test_',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final sourceFile = File('${tempDir.path}/note.txt');
      await sourceFile.writeAsBytes(utf8.encode('shared by both calls'));
      expect(
        await controller.uploadFile(sourceFile.path),
        isTrue,
        reason: controller.errorMessage,
      );
      final entry = controller.entries.single;

      // No await between these two calls: each must claim its queue slot
      // synchronously, or both would run at once.
      final first = controller.downloadFile(entry, '${tempDir.path}/first.txt');
      final second = controller.downloadFile(
        entry,
        '${tempDir.path}/second.txt',
      );
      expect(controller.queuedTransfers, 2);
      final order = <String>[];
      final results = await Future.wait([
        first.whenComplete(() => order.add('first')),
        second.whenComplete(() => order.add('second')),
      ]);

      expect(results, [isTrue, isTrue], reason: controller.errorMessage);
      expect(order, ['first', 'second']);
      for (final name in ['first.txt', 'second.txt']) {
        expect(
          await File('${tempDir.path}/$name').readAsString(),
          'shared by both calls',
        );
      }
    },
  );

  test('uploadFiles keeps a dropped batch in its opening folder and continues after one bad path', () async {
    final fakeServer = _FakeServer();
    final httpServer = await fakeServer.start();
    addTearDown(() => httpServer.close(force: true));
    final serverConnection = await _connectedAndSignedIn(httpServer);
    addTearDown(serverConnection.dispose);
    final vaultKeyStore = VaultKeyStore(MemoryVaultKeyStorage());
    final recoverySecret = await vaultKeyStore.createVault(
      userId: _FakeServer.userId,
    );
    recoverySecret.destroy();
    final syncEngine = SyncEngine(
      serverConnection: serverConnection,
      localDatabase: LocalDatabase.openInMemory(),
    );
    addTearDown(syncEngine.dispose);
    final controller = FilesController(
      serverConnection: serverConnection,
      vaultKeyStore: vaultKeyStore,
      syncEngine: syncEngine,
    );
    addTearDown(controller.dispose);

    expect(await controller.createFolder('Dropped files'), isTrue);
    controller.openFolder(controller.entries.single);
    await pumpEventQueue();

    final tempDir = await Directory.systemTemp.createTemp('homebox_drop_test_');
    addTearDown(() => tempDir.delete(recursive: true));
    final first = File('${tempDir.path}/first.txt');
    final second = File('${tempDir.path}/second.txt');
    await first.writeAsString('first');
    await second.writeAsString('second');

    final result = await controller.uploadFiles([
      first.path,
      '${tempDir.path}/no-longer-here.txt',
      second.path,
    ]);

    expect(result.succeeded, 2);
    expect(result.failed, 1);
    expect(controller.entries.map((entry) => entry.name), [
      'first.txt',
      'second.txt',
    ]);
    for (final entry in controller.entries) {
      expect(fakeServer._nodes[entry.node.id]!['parentId'], isNotNull);
    }
  });

  test('replaceFileContent adds a new version without creating a new node, and download fetches the latest', () async {
    final fakeServer = _FakeServer();
    final httpServer = await fakeServer.start();
    addTearDown(() => httpServer.close(force: true));
    final serverConnection = await _connectedAndSignedIn(httpServer);
    addTearDown(serverConnection.dispose);
    final vaultKeyStore = VaultKeyStore(MemoryVaultKeyStorage());
    final recoverySecret = await vaultKeyStore.createVault(
      userId: _FakeServer.userId,
    );
    recoverySecret.destroy();
    final syncEngine = SyncEngine(
      serverConnection: serverConnection,
      localDatabase: LocalDatabase.openInMemory(),
    );
    addTearDown(syncEngine.dispose);
    final controller = FilesController(
      serverConnection: serverConnection,
      vaultKeyStore: vaultKeyStore,
      syncEngine: syncEngine,
    );
    addTearDown(controller.dispose);

    final tempDir = await Directory.systemTemp.createTemp(
      'homebox_files_test_',
    );
    addTearDown(() => tempDir.delete(recursive: true));
    final sourceFile = File('${tempDir.path}/note.txt');
    await sourceFile.writeAsBytes(utf8.encode('version one'));
    expect(
      await controller.uploadFile(sourceFile.path),
      isTrue,
      reason: controller.errorMessage,
    );
    final firstVersion = controller.entries.single;
    final revisionAfterFirstUpload = firstVersion.node.revision;
    final updatedAtAfterFirstUpload = firstVersion.node.updatedAt;

    // A measurable gap before the overwrite, so its updatedAt is provably
    // later rather than coincidentally equal down to the millisecond.
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await sourceFile.writeAsBytes(
      utf8.encode('version two, replacing the first'),
    );
    expect(
      await controller.replaceFileContent(firstVersion, sourceFile.path),
      isTrue,
      reason: controller.errorMessage,
    );
    expect(
      controller.entries,
      hasLength(1),
      reason: 'no new node should have been created',
    );
    final secondVersion = controller.entries.single;
    expect(secondVersion.node.id, firstVersion.node.id);
    expect(secondVersion.node.revision, greaterThan(revisionAfterFirstUpload));
    expect(
      secondVersion.node.updatedAt.isAfter(updatedAtAfterFirstUpload),
      isTrue,
      reason:
          'the Files page shows this as the file\'s "Updated" date, so '
          'overwriting content must be reflected in it',
    );
    expect(
      secondVersion.metadata.plaintextSize,
      'version two, replacing the first'.length,
    );
    expect(
      fakeServer._fileVersions[firstVersion.node.id],
      hasLength(2),
      reason: 'the earlier version must remain retrievable',
    );

    final destinationPath = '${tempDir.path}/downloaded.txt';
    expect(
      await controller.downloadFile(secondVersion, destinationPath),
      isTrue,
      reason: controller.errorMessage,
    );
    expect(
      await File(destinationPath).readAsString(),
      'version two, replacing the first',
    );

    // A download already holding the first snapshot must receive that
    // immutable version, not combine its old metadata/key with the node's
    // now-current second blob.
    final firstDestinationPath = '${tempDir.path}/downloaded-first.txt';
    expect(
      await controller.downloadFile(firstVersion, firstDestinationPath),
      isTrue,
      reason: controller.errorMessage,
    );
    expect(await File(firstDestinationPath).readAsString(), 'version one');
  });

  test('renameNode and deleteNode apply locally right away and reach the server through the outbox', () async {
    final fakeServer = _FakeServer();
    final httpServer = await fakeServer.start();
    addTearDown(() => httpServer.close(force: true));
    final serverConnection = await _connectedAndSignedIn(httpServer);
    addTearDown(serverConnection.dispose);
    final vaultKeyStore = VaultKeyStore(MemoryVaultKeyStorage());
    final recoverySecret = await vaultKeyStore.createVault(
      userId: _FakeServer.userId,
    );
    recoverySecret.destroy();
    final syncEngine = SyncEngine(
      serverConnection: serverConnection,
      localDatabase: LocalDatabase.openInMemory(),
    );
    addTearDown(syncEngine.dispose);
    final controller = FilesController(
      serverConnection: serverConnection,
      vaultKeyStore: vaultKeyStore,
      syncEngine: syncEngine,
    );
    addTearDown(controller.dispose);

    expect(await controller.createFolder('Docs'), isTrue);
    await _awaitBackgroundSync(
      syncEngine,
    ); // let the background push (fired by createFolder) reach the fake server.
    await controller.refresh(); // pick up the confirmed revision, not the pre-push optimistic one.
    final folder = controller.entries.single;
    expect(
      fakeServer._nodes[folder.node.id],
      isNotNull,
      reason: 'the create should have reached the fake server',
    );
    expect(
      folder.node.revision,
      1,
      reason:
          'the local cache should reflect the server-confirmed revision by now',
    );

    expect(await controller.renameNode(folder, 'Renamed'), isTrue);
    expect(
      controller.entries.single.name,
      'Renamed',
      reason: 'the local cache reflects the rename immediately, offline or not',
    );
    await _awaitBackgroundSync(syncEngine);
    expect(
      fakeServer._nodes[folder.node.id]!['revision'],
      2,
      reason: 'the rename should have reached the fake server',
    );

    expect(await controller.deleteNode(controller.entries.single), isTrue);
    expect(
      controller.entries,
      isEmpty,
      reason:
          'a soft-deleted node disappears from its parent listing immediately',
    );
    await _awaitBackgroundSync(syncEngine);
    expect(
      fakeServer._nodes[folder.node.id]!['deletedAt'],
      isNotNull,
      reason: 'the delete should have reached the fake server',
    );
  });

  test('downloadFile refuses to save content whose plaintext hash does not match the encrypted metadata', () async {
    final fakeServer = _FakeServer();
    final httpServer = await fakeServer.start();
    addTearDown(() => httpServer.close(force: true));
    final serverConnection = await _connectedAndSignedIn(httpServer);
    addTearDown(serverConnection.dispose);
    final vaultKeyStore = VaultKeyStore(MemoryVaultKeyStorage());
    final recoverySecret = await vaultKeyStore.createVault(
      userId: _FakeServer.userId,
    );
    recoverySecret.destroy();
    final syncEngine = SyncEngine(
      serverConnection: serverConnection,
      localDatabase: LocalDatabase.openInMemory(),
    );
    addTearDown(syncEngine.dispose);
    final controller = FilesController(
      serverConnection: serverConnection,
      vaultKeyStore: vaultKeyStore,
      syncEngine: syncEngine,
    );
    addTearDown(controller.dispose);

    final tempDir = await Directory.systemTemp.createTemp(
      'homebox_files_test_',
    );
    addTearDown(() => tempDir.delete(recursive: true));
    final sourceFile = File('${tempDir.path}/note.txt');
    await sourceFile.writeAsBytes(utf8.encode('original content'));
    await controller.uploadFile(sourceFile.path);
    final uploaded = controller.entries.single;

    // Corrupt the stored ciphertext blob directly, simulating a server-side
    // corruption or tampering event the AEAD tag alone might not catch if
    // it happened to hit only unauthenticated padding — the plaintext hash
    // check is the client's last line of defense either way.
    fakeServer._blobs[uploaded.node.currentVersionId]![0] ^= 0xff;

    final destinationPath = '${tempDir.path}/should-not-exist.txt';
    final result = await controller.downloadFile(uploaded, destinationPath);
    expect(result, isFalse);
    expect(await File(destinationPath).exists(), isFalse);
  });

  test('version history lists versions and restoring an old one makes it current again', () async {
    final fakeServer = _FakeServer();
    final httpServer = await fakeServer.start();
    addTearDown(() => httpServer.close(force: true));
    final serverConnection = await _connectedAndSignedIn(httpServer);
    addTearDown(serverConnection.dispose);
    final vaultKeyStore = VaultKeyStore(MemoryVaultKeyStorage());
    final recoverySecret = await vaultKeyStore.createVault(
      userId: _FakeServer.userId,
    );
    recoverySecret.destroy();
    final syncEngine = SyncEngine(
      serverConnection: serverConnection,
      localDatabase: LocalDatabase.openInMemory(),
    );
    addTearDown(syncEngine.dispose);
    final controller = FilesController(
      serverConnection: serverConnection,
      vaultKeyStore: vaultKeyStore,
      syncEngine: syncEngine,
    );
    addTearDown(controller.dispose);

    final tempDir = await Directory.systemTemp.createTemp(
      'homebox_files_test_',
    );
    addTearDown(() => tempDir.delete(recursive: true));
    final sourceFile = File('${tempDir.path}/notes.kdbx');
    await sourceFile.writeAsBytes(utf8.encode('first database'));
    expect(await controller.uploadFile(sourceFile.path), isTrue);
    await sourceFile.writeAsBytes(utf8.encode('second database, edited'));
    expect(
      await controller.replaceFileContent(
        controller.entries.single,
        sourceFile.path,
      ),
      isTrue,
      reason: controller.errorMessage,
    );
    final entry = controller.entries.single;

    final versions = await controller.fileVersions(entry);
    expect(versions, isNotNull, reason: controller.errorMessage);
    expect(versions, hasLength(2));
    expect(versions!.first.isCurrent, isTrue);
    expect(versions.last.isCurrent, isFalse);
    expect(versions.last.plaintextSize, 'first database'.length);

    // An older version has no plaintext hash in the current metadata; its
    // download is authenticated by AEAD alone and must still round-trip.
    final oldCopy = '${tempDir.path}/old-copy.kdbx';
    expect(
      await controller.downloadFileVersion(entry, versions.last, oldCopy),
      isTrue,
      reason: controller.errorMessage,
    );
    expect(await File(oldCopy).readAsString(), 'first database');

    expect(
      await controller.restoreFileVersion(entry, versions.last),
      isTrue,
      reason: controller.errorMessage,
    );
    expect(
      fakeServer._fileVersions[entry.node.id],
      hasLength(3),
      reason: 'a restore adds a new version instead of rewriting history',
    );
    final restored = controller.entries.single;
    expect(restored.metadata.plaintextSize, 'first database'.length);
    final current = '${tempDir.path}/current.kdbx';
    expect(await controller.downloadFile(restored, current), isTrue);
    expect(await File(current).readAsString(), 'first database');
    expect(
      await controller.restoreFileVersion(
        restored,
        (await controller.fileVersions(restored))!.first,
      ),
      isFalse,
      reason: 'the current version cannot be restored onto itself',
    );
  });

  test(
    'photo metadata is removed before encryption, and a restore stays exact',
    () async {
      final fakeServer = _FakeServer();
      final httpServer = await fakeServer.start();
      addTearDown(() => httpServer.close(force: true));
      final serverConnection = await _connectedAndSignedIn(httpServer);
      addTearDown(serverConnection.dispose);
      final vaultKeyStore = VaultKeyStore(MemoryVaultKeyStorage());
      final recoverySecret = await vaultKeyStore.createVault(
        userId: _FakeServer.userId,
      );
      recoverySecret.destroy();
      final syncEngine = SyncEngine(
        serverConnection: serverConnection,
        localDatabase: LocalDatabase.openInMemory(),
      );
      addTearDown(syncEngine.dispose);
      var strip = false;
      final controller = FilesController(
        serverConnection: serverConnection,
        vaultKeyStore: vaultKeyStore,
        syncEngine: syncEngine,
        uploadPreparer: PhotoMetadataUploadSourcePreparer(enabled: () => strip),
      );
      addTearDown(controller.dispose);

      final tempDir = await Directory.systemTemp.createTemp(
        'homebox_files_test_',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final photo = await File('test/fixtures/photo_with_metadata.jpg')
          .copy('${tempDir.path}/IMG_20261115_102030.jpg');
      final original = await photo.readAsBytes();
      final cleaned = stripPhotoMetadata(original)!;

      // Turned off: stored exactly as selected.
      final asIs = await controller.uploadFiles([photo.path]);
      expect(asIs.succeeded, 1, reason: controller.errorMessage);
      expect(asIs.cleanedPaths, isEmpty);

      // Turned on: the new version is the cleaned copy, the local file stays.
      strip = true;
      final entry = controller.entries.single;
      final replaced = await controller.replaceFileContentWithResult(
        entry,
        photo.path,
      );
      expect(replaced.failed, 0, reason: controller.errorMessage);
      expect(replaced.cleanedPaths, {photo.path});
      expect(await photo.readAsBytes(), original);
      final current = controller.entries.single;
      expect(current.metadata.plaintextSize, cleaned.length);
      final downloaded = '${tempDir.path}/downloaded.jpg';
      expect(await controller.downloadFile(current, downloaded), isTrue);
      expect(await File(downloaded).readAsBytes(), cleaned);

      // Restoring the old version re-uploads it byte for byte, even with
      // cleaning on: it is the user's own history, not a new photo.
      final versions = (await controller.fileVersions(current))!;
      expect(
        await controller.restoreFileVersion(current, versions.last),
        isTrue,
        reason: controller.errorMessage,
      );
      final restored = '${tempDir.path}/restored.jpg';
      expect(
        await controller.downloadFile(controller.entries.single, restored),
        isTrue,
      );
      expect(await File(restored).readAsBytes(), original);

      // A new upload with cleaning on reports the path as cleaned.
      final second = await photo.copy('${tempDir.path}/IMG_2.jpg');
      final batch = await controller.uploadFiles([second.path]);
      expect(batch.succeeded, 1, reason: controller.errorMessage);
      expect(batch.cleanedPaths, {second.path});
    },
  );

  test(
    'restoreFromTrash brings back a file together with its deleted folder',
    () async {
      final fakeServer = _FakeServer();
      final httpServer = await fakeServer.start();
      addTearDown(() => httpServer.close(force: true));
      final serverConnection = await _connectedAndSignedIn(httpServer);
      addTearDown(serverConnection.dispose);
      final vaultKeyStore = VaultKeyStore(MemoryVaultKeyStorage());
      final recoverySecret = await vaultKeyStore.createVault(
        userId: _FakeServer.userId,
      );
      recoverySecret.destroy();
      final syncEngine = SyncEngine(
        serverConnection: serverConnection,
        localDatabase: LocalDatabase.openInMemory(),
      );
      addTearDown(syncEngine.dispose);
      final controller = FilesController(
        serverConnection: serverConnection,
        vaultKeyStore: vaultKeyStore,
        syncEngine: syncEngine,
      );
      addTearDown(controller.dispose);

      expect(await controller.createFolder('Taxes'), isTrue);
      await _awaitBackgroundSync(syncEngine);
      await controller.refresh();
      final folder = controller.entries.single;
      controller.openFolder(folder);
      await pumpEventQueue();

      final tempDir = await Directory.systemTemp.createTemp(
        'homebox_files_test_',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final sourceFile = File('${tempDir.path}/2025.pdf');
      await sourceFile.writeAsBytes(utf8.encode('return'));
      expect(await controller.uploadFile(sourceFile.path), isTrue);
      final file = controller.entries.single;

      expect(await controller.deleteNode(file), isTrue);
      await _awaitBackgroundSync(syncEngine);
      controller.goToRoot();
      await pumpEventQueue();
      await controller.refresh();
      expect(await controller.deleteNode(controller.entries.single), isTrue);
      await _awaitBackgroundSync(syncEngine);

      final trash = await controller.trashEntries();
      expect(
        trash.map((item) => item.entry.name),
        unorderedEquals(['Taxes', '2025.pdf']),
      );
      expect(
        trash.singleWhere((item) => item.entry.name == '2025.pdf').location,
        'Taxes',
      );

      final deletedFile = trash.singleWhere(
        (item) => item.entry.name == '2025.pdf',
      );
      expect(
        await controller.restoreFromTrash(deletedFile.entry),
        isTrue,
        reason: controller.errorMessage,
      );
      expect(await controller.trashEntries(), isEmpty);
      expect(controller.entries.single.name, 'Taxes');
      await _awaitBackgroundSync(syncEngine);
      expect(fakeServer._nodes[folder.node.id]!['deletedAt'], isNull);
      expect(fakeServer._nodes[file.node.id]!['deletedAt'], isNull);
    },
  );

  test(
    'restoreFromTrash refuses to create a second item with the same name',
    () async {
      final fakeServer = _FakeServer();
      final httpServer = await fakeServer.start();
      addTearDown(() => httpServer.close(force: true));
      final serverConnection = await _connectedAndSignedIn(httpServer);
      addTearDown(serverConnection.dispose);
      final vaultKeyStore = VaultKeyStore(MemoryVaultKeyStorage());
      final recoverySecret = await vaultKeyStore.createVault(
        userId: _FakeServer.userId,
      );
      recoverySecret.destroy();
      final syncEngine = SyncEngine(
        serverConnection: serverConnection,
        localDatabase: LocalDatabase.openInMemory(),
      );
      addTearDown(syncEngine.dispose);
      final controller = FilesController(
        serverConnection: serverConnection,
        vaultKeyStore: vaultKeyStore,
        syncEngine: syncEngine,
      );
      addTearDown(controller.dispose);

      expect(await controller.createFolder('Photos'), isTrue);
      await _awaitBackgroundSync(syncEngine);
      await controller.refresh();
      expect(await controller.deleteNode(controller.entries.single), isTrue);
      await _awaitBackgroundSync(syncEngine);
      expect(await controller.createFolder('photos'), isTrue);
      await _awaitBackgroundSync(syncEngine);

      final trashed = (await controller.trashEntries()).single.entry;
      expect(await controller.restoreFromTrash(trashed), isFalse);
      expect(controller.errorMessage, contains('same name'));
      expect(await controller.trashEntries(), hasLength(1));
    },
  );
}
