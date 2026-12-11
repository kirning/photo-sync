import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_sync/models/storage_config.dart';
import 'package:photo_sync/remote/immich_storage.dart';
import 'package:photo_sync/remote/options.dart';
import 'package:photo_sync/remote/remote_storage.dart';

/// 一个极简的进程内 Immich 服务，只实现本项目用到的接口：
/// `/users/me`、`/server/version`、`/albums`、`/albums/{id}/assets`、
/// `/assets`（multipart 上传与批量删除）、`/search/metadata`。
class _ImmichServer {
  _ImmichServer(this.apiKey);

  final String apiKey;
  HttpServer? _server;

  final Map<String, String> albums = <String, String>{}; // 相册名 → ID
  final Map<String, List<String>> albumAssets = <String, List<String>>{};
  final Map<String, String> assetFileNames = <String, String>{};
  final Map<String, String> assetChecksums = <String, String>{};
  final Map<String, List<String>> deleted = <String, List<String>>{};
  int _nextId = 1;
  int uploadCalls = 0;

  int get port => _server!.port;
  String get baseUrl => 'http://127.0.0.1:$port';

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen(_handle);
  }

  Future<void> stop() async => _server?.close(force: true);

  String _newId() => 'id-${_nextId++}';

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    final response = request.response;
    if (request.headers.value('x-api-key') != apiKey) {
      response.statusCode = HttpStatus.unauthorized;
      response.write(jsonEncode({'message': 'Invalid API key'}));
      await response.close();
      return;
    }
    try {
      if (request.method == 'GET' && path == '/api/users/me') {
        await _json(response, {'email': 'demo@example.com', 'name': 'Demo'});
      } else if (request.method == 'GET' && path == '/api/server/version') {
        await _json(response, {'major': 1, 'minor': 120, 'patch': 0});
      } else if (request.method == 'GET' && path == '/api/albums') {
        final name = request.uri.queryParameters['name'];
        final items = <Map<String, dynamic>>[];
        for (final entry in albums.entries) {
          if (name != null && entry.key != name) continue;
          items.add({'id': entry.value, 'albumName': entry.key});
        }
        await _json(response, items);
      } else if (request.method == 'POST' && path == '/api/albums') {
        final body = jsonDecode(await utf8.decoder.bind(request).join());
        final name = '${body['albumName']}';
        if (albums.containsKey(name)) {
          response.statusCode = HttpStatus.badRequest;
          response.write(jsonEncode({'message': 'album already exists'}));
          await response.close();
          return;
        }
        final id = _newId();
        albums[name] = id;
        albumAssets[id] = <String>[];
        response.statusCode = HttpStatus.created;
        await _json(response, {'id': id, 'albumName': name});
      } else if (request.method == 'PUT' && path.startsWith('/api/albums/')) {
        final parts = path.split('/');
        final albumId = parts[3];
        final body = jsonDecode(await utf8.decoder.bind(request).join());
        final ids = (body['ids'] as List).cast<String>();
        albumAssets.putIfAbsent(albumId, () => <String>[]).addAll(ids);
        await _json(response, [
          for (final id in ids) {'id': id, 'success': true, 'error': null},
        ]);
      } else if (request.method == 'POST' && path == '/api/assets') {
        await _upload(request);
      } else if (request.method == 'POST' && path == '/api/search/metadata') {
        final body = jsonDecode(await utf8.decoder.bind(request).join());
        final albumIds = (body['albumIds'] as List?)?.cast<String>() ?? const [];
        final fileName = '${body['originalFileName'] ?? ''}';
        final items = <Map<String, dynamic>>[];
        for (final albumId in albumIds) {
          for (final assetId in albumAssets[albumId] ?? const <String>[]) {
            if (assetFileNames[assetId] != fileName) continue;
            items.add({'id': assetId, 'originalFileName': fileName});
          }
        }
        await _json(response, {
          'assets': {'total': items.length, 'count': items.length, 'items': items},
        });
      } else if (request.method == 'DELETE' && path == '/api/assets') {
        final body = jsonDecode(await utf8.decoder.bind(request).join());
        final ids = (body['ids'] as List).cast<String>();
        for (final id in ids) {
          deleted.putIfAbsent(id, () => <String>[]).add(assetFileNames[id] ?? '');
          assetFileNames.remove(id);
        }
        response.statusCode = HttpStatus.noContent;
        await response.close();
      } else {
        response.statusCode = HttpStatus.notFound;
        response.write(jsonEncode({'message': 'not found: $path'}));
        await response.close();
      }
    } catch (error) {
      response.statusCode = HttpStatus.internalServerError;
      response.write(jsonEncode({'message': '$error'}));
      await response.close();
    }
  }

  Future<void> _upload(HttpRequest request) async {
    uploadCalls++;
    final bytes = await request.fold<List<int>>(<int>[], (all, chunk) => all..addAll(chunk));
    final text = latin1.decode(bytes, allowInvalid: true);
    final fileName = RegExp(r'filename="([^"]*)"').firstMatch(text)?.group(1) ?? '';
    // 只对 assetData 部分做校验和：multipart 的 boundary 每次都不同，
    // 用整段 body 算会让相同文件算出不同哈希，测不出“重复上传”的分支。
    final headerEnd = text.indexOf('name="assetData"');
    var payload = bytes;
    if (headerEnd >= 0) {
      final bodyStart = text.indexOf('\r\n\r\n', headerEnd);
      if (bodyStart >= 0) {
        final payloadStart = bodyStart + 4;
        final tailStart = text.lastIndexOf('\r\n--');
        final payloadEnd = tailStart > payloadStart ? tailStart : bytes.length;
        payload = bytes.sublist(payloadStart, payloadEnd);
      }
    }
    final checksum = sha256.convert(payload).toString();
    var existing = assetChecksums.entries
        .where((entry) => entry.value == checksum)
        .map((entry) => entry.key)
        .firstOrNull;
    final duplicate = existing != null;
    if (existing == null) {
      existing = _newId();
      assetChecksums[existing] = checksum;
      assetFileNames[existing] = fileName;
    }
    request.response.statusCode = duplicate ? HttpStatus.ok : HttpStatus.created;
    await _json(request.response, {
      'id': existing,
      'status': duplicate ? 'duplicate' : 'created',
    });
  }

  Future<void> _json(HttpResponse response, Object body) async {
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(body));
    await response.close();
  }
}

StorageConfig _config(String baseUrl, {String prefix = 'PhotoSync'}) => StorageConfig(
      id: 'storage-1',
      name: '家里的 Immich',
      type: StorageType.immich,
      fields: {
        'url': baseUrl,
        'apiKey': 'test-key',
        'root': prefix,
      },
      createdAt: DateTime.now(),
    );

void main() {
  group('ImmichOptions', () {
    test('自动补 /api，保留已有 /api，去掉末尾斜杠', () {
      final plain = ImmichOptions.from(StorageConfig(
        id: 'a',
        name: 'a',
        type: StorageType.immich,
        fields: {'url': 'https://immich.example.com/', 'apiKey': 'k'},
        createdAt: DateTime.now(),
      ));
      expect(plain.apiBase.toString(), 'https://immich.example.com/api');

      final withApi = ImmichOptions.from(StorageConfig(
        id: 'a',
        name: 'a',
        type: StorageType.immich,
        fields: {'url': 'https://immich.example.com/api/', 'apiKey': 'k'},
        createdAt: DateTime.now(),
      ));
      expect(withApi.apiBase.toString(), 'https://immich.example.com/api');
      expect(withApi.uri('/assets').toString(), 'https://immich.example.com/api/assets');
    });

    test('缺少地址或 API Key 时报中文错误', () {
      expect(
        () => ImmichOptions.from(StorageConfig(
          id: 'a',
          name: 'a',
          type: StorageType.immich,
          fields: {'apiKey': 'k'},
          createdAt: DateTime.now(),
        )),
        throwsA(isA<RemoteException>()),
      );
      expect(
        () => ImmichOptions.from(StorageConfig(
          id: 'a',
          name: 'a',
          type: StorageType.immich,
          fields: {'url': 'https://immich.example.com'},
          createdAt: DateTime.now(),
        )),
        throwsA(predicate((e) => '$e'.contains('API Key'))),
      );
    });

    test('目录映射成相册名，前缀可为空', () {
      expect(
        ImmichOptions.from(StorageConfig(
          id: 'a',
          name: 'a',
          type: StorageType.immich,
          fields: {'url': 'https://i.example.com', 'apiKey': 'k', 'root': 'PhotoSync'},
          createdAt: DateTime.now(),
        )).albumNameFor('相机/2026/12'),
        'PhotoSync/相机/2026/12',
      );
      expect(
        ImmichOptions.from(StorageConfig(
          id: 'a',
          name: 'a',
          type: StorageType.immich,
          fields: {'url': 'https://i.example.com', 'apiKey': 'k'},
          createdAt: DateTime.now(),
        )).albumNameFor(''),
        'PhotoSync',
      );
    });
  });

  group('ImmichStorage', () {
    late _ImmichServer server;

    setUp(() async {
      server = _ImmichServer('test-key');
      await server.start();
    });

    tearDown(() async {
      await server.stop();
    });

    test('API Key 错误时 open 直接失败并说明原因', () async {
      final storage = ImmichStorage(StorageConfig(
        id: 's',
        name: 's',
        type: StorageType.immich,
        fields: {'url': server.baseUrl, 'apiKey': 'wrong-key'},
        createdAt: DateTime.now(),
      ));
      await expectLater(
        storage.open(),
        throwsA(predicate((e) => '$e'.contains('API Key'))),
      );
      await storage.close();
    });

    test('上传会创建相册、上传资产并归档，进度覆盖全部字节', () async {
      final dir = await Directory.systemTemp.createTemp('immich_upload_');
      final file = File('${dir.path}/IMG_0001.jpg');
      await file.writeAsBytes(List<int>.generate(4096, (i) => i % 251));
      addTearDown(() => dir.delete(recursive: true));

      final storage = ImmichStorage(_config(server.baseUrl));
      await storage.open();
      expect(await storage.test(), isNull);

      const remotePath = '相机/2026/12/IMG_0001.jpg';
      await storage.ensureDir('相机/2026/12');
      final progress = <int>[];
      await storage.upload(
        file,
        remotePath,
        onProgress: (sent, total) => progress.add(sent),
      );

      expect(server.albums.keys, contains('PhotoSync/相机/2026/12'));
      final albumId = server.albums['PhotoSync/相机/2026/12'];
      final assetId = server.albumAssets[albumId]!.single;
      expect(server.assetFileNames[assetId], 'IMG_0001.jpg');
      // 进度按文件字节上报：从 0 单调递增到最后等于文件大小。
      expect(progress.first, 0);
      expect(progress.last, 4096);
      for (var i = 1; i < progress.length; i++) {
        expect(progress[i], greaterThanOrEqualTo(progress[i - 1]));
      }
      await storage.close();
    });

    test('同一张照片再次上传视为已存在，仍会补进相册', () async {
      final dir = await Directory.systemTemp.createTemp('immich_dup_');
      final file = File('${dir.path}/IMG_0002.jpg');
      await file.writeAsBytes(List<int>.filled(2048, 7));
      addTearDown(() => dir.delete(recursive: true));

      final storage = ImmichStorage(_config(server.baseUrl));
      await storage.open();
      await storage.upload(file, '截图/2026/12/IMG_0002.jpg');
      await storage.upload(file, '截图/2026/12/IMG_0002.jpg');

      final albumId = server.albums['PhotoSync/截图/2026/12'];
      expect(server.assetFileNames.length, 1);
      expect(server.albumAssets[albumId], contains(server.assetFileNames.keys.single));
      await storage.close();
    });

    test('删除按相册 + 文件名定位资产；找不到时给出中文提示', () async {
      final dir = await Directory.systemTemp.createTemp('immich_delete_');
      final file = File('${dir.path}/IMG_0003.jpg');
      await file.writeAsBytes(List<int>.filled(1024, 3));
      addTearDown(() => dir.delete(recursive: true));

      final storage = ImmichStorage(_config(server.baseUrl));
      await storage.open();
      await storage.upload(file, '相册A/2026/12/IMG_0003.jpg');

      await storage.delete('相册A/2026/12/IMG_0003.jpg');
      expect(server.deleted.values.expand((e) => e), contains('IMG_0003.jpg'));
      expect(server.assetFileNames, isEmpty);

      await expectLater(
        storage.delete('相册A/2026/12/nope.jpg'),
        throwsA(predicate((e) => '$e'.contains('没有找到'))),
      );
      await storage.close();
    });

    test('stat/list 对 Immich 不做远端探测', () async {
      final storage = ImmichStorage(_config(server.baseUrl));
      await storage.open();
      expect(await storage.stat('相册A/2026/12/a.jpg'), isNull);
      expect(await storage.exists('相册A/2026/12/a.jpg'), isFalse);
      expect(await storage.list('相册A'), isEmpty);
      await storage.close();
    });
  });
}
