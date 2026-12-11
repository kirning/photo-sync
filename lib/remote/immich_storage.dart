import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../core/app_log.dart';
import '../core/remote_path.dart';
import 'options.dart';
import 'remote_storage.dart';

/// 一次 Immich HTTP 调用的原始结果。
class ImmichResponse {
  const ImmichResponse(this.status, this.body);

  final int status;
  final String body;

  bool get ok => status >= 200 && status < 300;

  Map<String, dynamic>? get jsonObject {
    if (body.isEmpty) return null;
    try {
      final value = jsonDecode(body);
      return value is Map<String, dynamic> ? value : null;
    } catch (_) {
      return null;
    }
  }

  List<dynamic>? get jsonArray {
    if (body.isEmpty) return null;
    try {
      final value = jsonDecode(body);
      return value is List ? value : null;
    } catch (_) {
      return null;
    }
  }
}

/// Immich 存储实现：走官方 REST API（`/api/assets` 上传、`/api/albums` 归档）。
///
/// Immich 没有目录树，照片按「相册（album）」组织。这里把本项目的目录路径映射
/// 成相册名：目录 `相机/2026/12` + 相册前缀 `PhotoSync` → 相册 `PhotoSync/相机/2026/12`，
/// 这样时间线/相册结构和其他存储保持一致。
///
/// 与文件系统型存储的差异：
/// - 不做「远端同名文件」检查（Immich 允许同名，且默认按文件校验和去重），
///   重复上传时服务端返回 `status=duplicate`，这里视为成功并补加进相册；
/// - [delete] 通过「相册 + 原始文件名」检索到资产 ID 再删除；
/// - [list] 不支持（Immich 的浏览交给它自己的界面）。
class ImmichStorage extends RemoteStorage {
  ImmichStorage(super.config);

  static const Duration _connectTimeout = Duration(seconds: 20);
  static const Duration _requestTimeout = Duration(seconds: 60);
  static const Duration _uploadTimeout = Duration(minutes: 30);

  ImmichOptions? _opts;
  HttpClient? _client;
  String? _userLabel;
  final Map<String, String> _albumIds = <String, String>{};

  @override
  Future<void> open() async {
    final options = ImmichOptions.from(config);
    _opts = options;
    final stale = _client;
    _client = null;
    stale?.close(force: true);
    _albumIds.clear();
    final client = HttpClient()
      ..connectionTimeout = _connectTimeout
      ..idleTimeout = const Duration(seconds: 15);
    if (options.allowBadCert) {
      client.badCertificateCallback = (cert, host, port) => true;
    }
    _client = client;

    // 用 /users/me 提前校验地址与密钥，避免传到一半才发现没权限。
    final me = await _request('GET', '/users/me');
    if (me.status == 401 || me.status == 403) {
      throw RemoteException(
        'API Key 无效或权限不足：请在 Immich「账号设置 → API 密钥」新建密钥，'
        '并确保拥有资源上传与相册管理权限',
        statusCode: me.status,
      );
    }
    if (!me.ok) throw _errorFor('连接 Immich 服务器', me);
    final json = me.jsonObject;
    _userLabel = '${json?['email'] ?? json?['name'] ?? ''}'.trim();
    AppLog.instance.info(
      'immich',
      '已连接 ${options.apiBase}（账号 ${_userLabel?.isEmpty ?? true ? '-' : _userLabel}）',
    );
  }

  @override
  Future<void> close() async {
    final client = _client;
    _client = null;
    client?.close(force: true);
  }

  @override
  Future<String?> test() async {
    try {
      final version = await _request('GET', '/server/version');
      if (version.ok) {
        final j = version.jsonObject;
        AppLog.instance.info(
          'immich',
          '服务器版本 ${j?['major']}.${j?['minor']}.${j?['patch']}',
        );
      }
    } catch (error) {
      // 版本接口不可用不影响上传，/_users/me 已经验证过连通性。
      AppLog.instance.warn('immich', '读取服务器版本失败：$error');
    }
    return null;
  }

  /// 相册名（目录 → 相册）。
  String albumNameFor(String folder) => _requireOpts().albumNameFor(folder);

  @override
  Future<void> ensureDir(String dir) async {
    await _ensureAlbum(albumNameFor(dir));
  }

  @override
  Future<bool> exists(String path) async => (await stat(path)) != null;

  /// Immich 没有“路径”，是否已上传以本地索引为准，这里不做远端探测。
  @override
  Future<RemoteEntry?> stat(String path) async => null;

  @override
  Future<List<RemoteEntry>> list(String dir) async => const <RemoteEntry>[];

  @override
  Future<void> delete(String path) async {
    final cleaned = RemotePathUtil.join(<String>[path]);
    if (cleaned.isEmpty) throw RemoteException('缺少要删除的云端文件路径');
    final slash = cleaned.lastIndexOf('/');
    final folder = slash < 0 ? '' : cleaned.substring(0, slash);
    final name = slash < 0 ? cleaned : cleaned.substring(slash + 1);
    final albumName = albumNameFor(folder);
    final albumId = await _findAlbum(albumName);
    if (albumId == null) {
      throw RemoteException('云端没有找到相册「$albumName」，可能已经被删除');
    }
    final found = await _searchInAlbum(albumId, name);
    if (found == null) {
      throw RemoteException('云端相册「$albumName」里没有找到「$name」，可能已经被删除');
    }
    final response = await _request(
      'DELETE',
      '/assets',
      body: <String, dynamic>{
        'ids': <String>[found],
      },
    );
    if (!response.ok) throw _errorFor('删除「$name」', response);
    AppLog.instance.info('immich', '已删除云端照片「$albumName/$name」');
  }

  @override
  Future<void> uploadOnce(
    File file,
    String remotePath, {
    UploadProgress? onProgress,
    CancelCheck? isCancelled,
  }) async {
    if (isCancelled?.call() ?? false) throw const UploadCancelledException();
    if (!await file.exists()) {
      throw RemoteException('本地文件不存在：${file.path}');
    }
    final cleaned = RemotePathUtil.join(<String>[remotePath]);
    final slash = cleaned.lastIndexOf('/');
    final folder = slash < 0 ? '' : cleaned.substring(0, slash);
    final name = slash < 0 ? cleaned : cleaned.substring(slash + 1);
    final size = await file.length();
    final modified = await file.lastModified().catchError(
          (_) => DateTime.now(),
        );
    final created = _isoUtc(modified);

    final response = await _uploadAsset(
      file,
      filename: name,
      fileCreatedAt: created,
      fileModifiedAt: created,
      onProgress: onProgress,
      isCancelled: isCancelled,
    );
    if (response.status == 401 || response.status == 403) {
      throw _errorFor('上传「$name」', response);
    }
    if (!response.ok) throw _errorFor('上传「$name」', response);
    final json = response.jsonObject;
    final assetId = '${json?['id'] ?? ''}'.trim();
    if (assetId.isEmpty) {
      throw RemoteException('上传「$name」失败：服务器没有返回资产 ID');
    }
    final duplicate = '${json?['status'] ?? ''}' == 'duplicate';

    // 归档到相册：Immich 上传接口本身不带相册参数，需要单独加一次。
    final albumName = albumNameFor(folder);
    try {
      final albumId = await _ensureAlbum(albumName);
      await _addToAlbum(albumId, assetId);
    } on RemoteException catch (error) {
      // 照片已经在服务器上了，归档失败不算上传失败，但要让用户看到原因。
      AppLog.instance.warn(
        'immich',
        '「$name」已上传，但归档到相册「$albumName」失败：${error.message}',
      );
    }

    // 进度在 _uploadAsset 里按“文件字节”回调，这里不再重复上报。
    AppLog.instance.info(
      'immich',
      '${duplicate ? '已存在' : '上传完成'}「$albumName/$name」（${_formatSize(size)}），资产 $assetId',
    );
  }

  // ---------------------------------------------------------------- 相册

  Future<String> _ensureAlbum(String name) async {
    final cached = _albumIds[name];
    if (cached != null) return cached;
    final existing = await _findAlbum(name);
    if (existing != null) return existing;

    final created = await _request(
      'POST',
      '/albums',
      body: <String, dynamic>{'albumName': name},
    );
    if (created.status == 400) {
      // 并发上传时另一个 worker 可能刚好创建了同名相册，再查一次。
      final again = await _findAlbum(name);
      if (again != null) return again;
      throw _errorFor('创建相册「$name」', created);
    }
    if (!created.ok) throw _errorFor('创建相册「$name」', created);
    final id = '${created.jsonObject?['id'] ?? ''}'.trim();
    if (id.isEmpty) throw RemoteException('创建相册「$name」失败：服务器没有返回相册 ID');
    _albumIds[name] = id;
    AppLog.instance.info('immich', '已创建相册「$name」');
    return id;
  }

  Future<String?> _findAlbum(String name) async {
    final cached = _albumIds[name];
    if (cached != null) return cached;
    final response = await _request('GET', '/albums', query: {'name': name});
    if (!response.ok) throw _errorFor('查询相册', response);
    final list = response.jsonArray ?? const <dynamic>[];
    for (final item in list) {
      if (item is! Map) continue;
      if ('${item['albumName']}' == name) {
        final id = '${item['id']}';
        if (id.isNotEmpty && id != 'null') {
          _albumIds[name] = id;
          return id;
        }
      }
    }
    return null;
  }

  Future<void> _addToAlbum(String albumId, String assetId) async {
    final response = await _request(
      'PUT',
      '/albums/$albumId/assets',
      body: <String, dynamic>{
        'ids': <String>[assetId],
      },
    );
    if (!response.ok) throw _errorFor('归档到相册', response);
  }

  /// 在指定相册里按原始文件名找资产，返回资产 ID。
  Future<String?> _searchInAlbum(String albumId, String fileName) async {
    final response = await _request(
      'POST',
      '/search/metadata',
      body: <String, dynamic>{
        'albumIds': <String>[albumId],
        'originalFileName': fileName,
      },
    );
    if (!response.ok) throw _errorFor('检索云端照片', response);
    final assets = response.jsonObject?['assets'];
    final items = assets is Map ? assets['items'] : null;
    if (items is! List) return null;
    for (final item in items) {
      if (item is! Map) continue;
      if ('${item['originalFileName']}' != fileName) continue;
      final id = '${item['id']}';
      if (id.isNotEmpty && id != 'null') return id;
    }
    return null;
  }

  // ---------------------------------------------------------------- HTTP

  ImmichOptions _requireOpts() {
    final options = _opts;
    if (options == null) throw RemoteException('存储服务尚未连接');
    return options;
  }

  HttpClient _requireClient() {
    final client = _client;
    if (client == null) throw RemoteException('存储服务尚未连接');
    return client;
  }

  Future<ImmichResponse> _request(
    String method,
    String path, {
    Object? body,
    Map<String, String>? query,
    Duration timeout = _requestTimeout,
  }) async {
    final client = _requireClient();
    final options = _requireOpts();
    final uri = options.uri(path, query);
    HttpClientRequest request;
    try {
      request = await client.openUrl(method, uri).timeout(_connectTimeout);
    } on TimeoutException {
      throw RemoteException(
        '连接 Immich 超时（${_connectTimeout.inSeconds} 秒），请检查地址与网络',
        retryable: true,
      );
    } on SocketException catch (error) {
      throw RemoteException('无法连接 Immich：${error.message}', retryable: true);
    } on HandshakeException catch (error) {
      throw RemoteException(
        '与 Immich 建立 TLS 连接失败：${error.message}'
        '${options.allowBadCert ? '' : '（自签名证书可打开“允许自签名证书”）'}',
        retryable: true,
      );
    }
    request.headers.set('x-api-key', options.apiKey);
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    if (body != null) {
      final bytes = utf8.encode(jsonEncode(body));
      request.headers.contentType = ContentType.json;
      request.headers.contentLength = bytes.length;
      request.add(bytes);
    }
    request.done.ignore();
    HttpClientResponse response;
    try {
      response = await request.close().timeout(timeout);
    } on TimeoutException {
      throw RemoteException('Immich 响应超时（${timeout.inSeconds} 秒）', retryable: true);
    }
    final text = await utf8.decoder.bind(response).join();
    return ImmichResponse(response.statusCode, text);
  }

  /// multipart/form-data 上传单个资产，边读边发并回调进度。
  Future<ImmichResponse> _uploadAsset(
    File file, {
    required String filename,
    required String fileCreatedAt,
    required String fileModifiedAt,
    UploadProgress? onProgress,
    CancelCheck? isCancelled,
  }) async {
    final client = _requireClient();
    final options = _requireOpts();
    final size = await file.length();
    final boundary = '----photo-sync-${DateTime.now().microsecondsSinceEpoch}';
    final fields = <String, String>{
      'fileCreatedAt': fileCreatedAt,
      'fileModifiedAt': fileModifiedAt,
      'filename': filename,
    };
    final head = StringBuffer();
    for (final entry in fields.entries) {
      head.write('--$boundary\r\n');
      head.write('Content-Disposition: form-data; name="${entry.key}"\r\n\r\n');
      head.write('${entry.value}\r\n');
    }
    head.write('--$boundary\r\n');
    head.write(
      'Content-Disposition: form-data; name="assetData"; '
      'filename="${_escapeQuoted(filename)}"\r\n',
    );
    head.write('Content-Type: ${_mimeTypeFor(filename)}\r\n\r\n');
    final headBytes = utf8.encode(head.toString());
    final tailBytes = utf8.encode('\r\n--$boundary--\r\n');
    final total = headBytes.length + size + tailBytes.length;

    HttpClientRequest request;
    try {
      request = await client
          .openUrl('POST', options.uri('/assets'))
          .timeout(_connectTimeout);
    } on TimeoutException {
      throw RemoteException(
        '连接 Immich 超时（${_connectTimeout.inSeconds} 秒）',
        retryable: true,
      );
    } on SocketException catch (error) {
      throw RemoteException('无法连接 Immich：${error.message}', retryable: true);
    }
    request.done.ignore();
    request.headers.set('x-api-key', options.apiKey);
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    request.headers.contentType =
        ContentType('multipart', 'form-data', parameters: {'boundary': boundary});
    request.headers.contentLength = total;

    final deadline = DateTime.now().add(_uploadTimeout);
    // 对外回调的进度以「文件字节数」为单位（不含 multipart 头尾），
    // 与任务总进度（各文件大小之和）保持同一口径。
    var sentFile = 0;
    try {
      request.add(headBytes);
      onProgress?.call(0, size);
      await for (final chunk in file.openRead()) {
        if (isCancelled?.call() ?? false) {
          _abortQuietly(request);
          throw const UploadCancelledException();
        }
        request.add(chunk);
        sentFile += chunk.length;
        await request.flush();
        onProgress?.call(sentFile, size);
        if (DateTime.now().isAfter(deadline)) {
          _abortQuietly(request);
          throw RemoteException('上传超时（超过 30 分钟）', retryable: true);
        }
      }
      request.add(tailBytes);
      final response = await request.close().timeout(_uploadTimeout);
      final text = await utf8.decoder.bind(response).join();
      onProgress?.call(size, size);
      return ImmichResponse(response.statusCode, text);
    } on UploadCancelledException {
      throw const UploadCancelledException();
    } on TimeoutException {
      throw RemoteException('上传「$filename」超时', retryable: true);
    } on SocketException catch (error) {
      throw RemoteException('上传「$filename」时连接中断：${error.message}', retryable: true);
    }
  }

  void _abortQuietly(HttpClientRequest request) {
    try {
      request.abort();
    } catch (_) {
      // 忽略中断时的异常
    }
  }

  RemoteException _errorFor(String action, ImmichResponse response) {
    final message = '${response.jsonObject?['message'] ?? ''}'.trim();
    final reason = switch (response.status) {
      400 => '请求被服务器拒绝',
      401 => 'API Key 无效或已过期',
      403 => 'API Key 没有对应权限',
      404 => '接口不存在（请确认填的是 Immich 服务器地址，程序会自动补 /api）',
      409 => '服务器状态冲突',
      413 => '文件超过服务器允许的大小',
      429 => '请求过于频繁，请稍后再试',
      >= 500 => 'Immich 服务器内部错误',
      _ => 'HTTP ${response.status}',
    };
    return RemoteException(
      '$action失败：$reason${message.isEmpty ? '' : '（$message）'}',
      statusCode: response.status,
      retryable: response.status >= 500 || response.status == 429,
    );
  }

  /// Immich 的 `fileCreatedAt` / `fileModifiedAt` 用 UTC ISO-8601（带 `Z`）。
  static String _isoUtc(DateTime value) => value.toUtc().toIso8601String();

  static String _escapeQuoted(String value) =>
      value.replaceAll('\\', '\\\\').replaceAll('"', '\\"');

  static String _mimeTypeFor(String name) {
    final lower = name.toLowerCase();
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.heic') || lower.endsWith('.heif')) return 'image/heic';
    if (lower.endsWith('.webp')) return 'image/webp';
    if (lower.endsWith('.gif')) return 'image/gif';
    if (lower.endsWith('.mp4')) return 'video/mp4';
    if (lower.endsWith('.mov')) return 'video/quicktime';
    return 'application/octet-stream';
  }

  static String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }
}
