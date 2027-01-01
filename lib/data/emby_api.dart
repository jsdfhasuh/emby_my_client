import '../core/strm_diagnostics.dart';
import '../core/token_redactor.dart';
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

import '../core/diagnostic_log.dart';
import '../core/server_scope.dart';
import '../images/emby_image_request.dart';
import '../library/library_alphabet_filter.dart';
import '../library/library_browse_state.dart' as browse;
import '../library/library_content_profile.dart';
import '../models/emby_models.dart';
import '../playback/cache/playback_cache_policy.dart';
import '../playback/multipart_media.dart';
import '../playback/multipart_history.dart';
import '../playback/strm_direct_play_policy.dart';
import '../playback/playback_resource_request.dart';
import '../realtime/emby_websocket_client.dart';
import 'emby_session_service.dart';
import 'emby_user_data_service.dart';
import 'browse_cache.dart';
import '../downloads/download_connection.dart';
import '../downloads/download_http_client.dart';

class _DownloadSession {
  _DownloadSession(this.lease, this.client);
  final DownloadRouteLease lease;
  final DownloadHttpClient client;
  Future<void>? _closing;
  Future<void> close() => _closing ??= _close();
  Future<void> _close() async {
    client.close();
    await lease.close();
  }
}

Stream<Uint8List> _downloadBody(
  Stream<List<int>> stream,
  Future<void> Function() close,
) async* {
  try {
    await for (final bytes in stream) {
      yield bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    }
  } finally {
    await close();
  }
}

bool isLocalNetworkAddress(String raw) {
  var value = raw.trim();
  if (value.isEmpty) return false;
  if (!value.contains('://')) value = 'http://$value';
  final uri = Uri.tryParse(value);
  if (uri == null || !uri.hasAuthority) return false;

  final host = uri.host.toLowerCase();
  if (host == 'localhost' || host == 'localhost.') return true;
  final address = InternetAddress.tryParse(host.split('%').first);
  if (address == null) return false;

  final bytes = address.rawAddress;
  if (address.type == InternetAddressType.IPv4) {
    final first = bytes[0];
    final second = bytes[1];
    return first == 127 ||
        first == 10 ||
        (first == 172 && second >= 16 && second <= 31) ||
        (first == 192 && second == 168);
  }

  final isLoopback =
      bytes.take(15).every((value) => value == 0) && bytes.last == 1;
  final isLinkLocal = bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80;
  final isUniqueLocal = (bytes[0] & 0xfe) == 0xfc;
  return isLoopback || isLinkLocal || isUniqueLocal;
}

class EmbyApiException implements Exception {
  const EmbyApiException(
    this.message, {
    this.statusCode,
    this.serverUrl,
    this.isConnectionFailure = false,
  });

  final String message;
  final int? statusCode;
  final String? serverUrl;
  final bool isConnectionFailure;

  bool get isAuthenticationFailure => statusCode == 401 || statusCode == 403;

  bool get isLocalNetworkConnectionFailure =>
      isConnectionFailure &&
      serverUrl != null &&
      isLocalNetworkAddress(serverUrl!);

  bool get allowsPlaybackInfoFallback =>
      statusCode == 400 || statusCode == 422 || statusCode == 500;

  @override
  String toString() => message;
}

class EmbyApi {
  EmbyApi(
    this.session, {
    Dio? dio,
    String deviceName = 'Android',
    FutureOr<void> Function()? onSessionExpired,
    FutureOr<void> Function()? onRemoteCapabilitiesReported,
    FutureOr<void> Function()? onRealtimeConnected,
    EmbySocketConnector? realtimeConnector,
    this.browseCache,
    DownloadConnectionManager? downloadConnections,
  }) : _deviceName = deviceName,
       _dio = dio ?? _createDio(session, deviceName),
       _onSessionExpired = onSessionExpired,
       _onRemoteCapabilitiesReported = onRemoteCapabilitiesReported,
       _onRealtimeConnected = onRealtimeConnected,
       _downloadConnections =
           downloadConnections ?? DownloadConnectionManager.instance {
    TokenRedactor.register(session.accessToken);
    if (dio != null) {
      _configureDio(dio, session, deviceName);
    }
    userData = EmbyUserDataService(
      session: session,
      dio: _dio,
      execute: _request,
    );
    sessionControl = EmbySessionService(dio: _dio, execute: _request);
    realtime = EmbyWebSocketClient(
      session,
      connector: realtimeConnector,
      onConnected: _handleRealtimeConnected,
    );
  }

  static const clientName = 'Emby Flutter Client';
  static const clientVersion = '1.0.0';
  static const _listItemFields =
      'PrimaryImageAspectRatio,DateCreated,OfficialRating,CommunityRating,'
      'RunTimeTicks,ProductionYear,ParentId,Path,Container,Tags,PartCount';
  static const _detailItemFields =
      'Overview,Genres,Tags,People,MediaSources,MediaStreams,'
      'PrimaryImageAspectRatio,'
      'DateCreated,OfficialRating,CommunityRating,RunTimeTicks,'
      'ProductionYear,ProviderIds,ParentId,Path,Container,Chapters,Trickplay,PartCount';

  final EmbySession session;
  ServerScope get scope => ServerScope.fromSession(session);
  final BrowseCacheRepository? browseCache;
  final BrowseCacheState browseState = BrowseCacheState();
  final Map<String, int> _browseRequestVersions = {};
  final Map<String, MultipartMedia> _knownMultipart = {};
  final _verifiedOfflinePartEvidence = <String, int>{};
  final _offlineProgressRechecks = <String>{};
  late final multipartHistory = MultipartHistory(scope);
  final Map<String, Future<MultipartMedia>> _multipartRequests = {};
  final String _deviceName;
  final Dio _dio;
  final DownloadConnectionManager _downloadConnections;
  final Map<CancelToken, Future<_DownloadSession>> _downloadSessions = {};
  final Set<_DownloadSession> _transientDownloadSessions = {};

  Future<void> beginDownloadTask(CancelToken token, {String? taskId}) async {
    await (_downloadSessions[token] ??= _createDownloadSession(
      token,
      taskId: taskId,
    ));
  }

  Future<_DownloadSession> _createDownloadSession(
    CancelToken token, {
    String? taskId,
  }) async {
    if (_disposed || token.isCancelled) {
      throw token.cancelError ??
          const DownloadConnectionException('connectionClosed');
    }
    final lease = await _downloadConnections.acquireDownload(scope);
    if (_disposed || token.isCancelled) {
      await lease.close();
      throw token.cancelError ??
          const DownloadConnectionException('connectionClosed');
    }
    return _DownloadSession(
      lease,
      DownloadHttpClient(
        server: Uri.parse(session.serverUrl),
        headers: playbackHeaders,
        proxy: lease.proxy,
        taskId: taskId,
      ),
    );
  }

  Future<void> endDownloadTask(CancelToken token) async {
    final pending = _downloadSessions.remove(token);
    if (pending == null) return;
    try {
      await (await pending).close();
    } catch (_) {
      // Startup errors are already delivered to the task; cleanup stays idempotent.
    }
  }

  final FutureOr<void> Function()? _onSessionExpired;
  final FutureOr<void> Function()? _onRemoteCapabilitiesReported;
  final FutureOr<void> Function()? _onRealtimeConnected;
  bool _imageAuthenticationFailureReported = false;
  bool _disposed = false;
  bool get isSessionActive => !_disposed;
  late final EmbyUserDataService userData;
  late final EmbySessionService sessionControl;
  late final EmbyWebSocketClient realtime;

  Map<String, String> get playbackHeaders => {
    'X-Emby-Token': session.accessToken,
    'X-Emby-Authorization': _authorizationHeader(
      session.deviceId,
      deviceName: _deviceName,
      token: session.accessToken,
    ),
  };

  Map<String, String> get imageHeaders => playbackHeaders;

  List<Uri> originalDownloadUris({
    required String itemId,
    required String mediaSourceId,
  }) {
    final encodedItemId = Uri.encodeComponent(itemId);
    final mediaSourceQuery = {'MediaSourceId': mediaSourceId};
    return [
      Uri.parse(
        '${session.serverUrl}/Items/$encodedItemId/Download',
      ).replace(queryParameters: mediaSourceQuery),
      Uri.parse('${session.serverUrl}/Items/$encodedItemId/Download'),
      Uri.parse(
        '${session.serverUrl}/Items/$encodedItemId/File',
      ).replace(queryParameters: mediaSourceQuery),
      Uri.parse(
        '${session.serverUrl}/Videos/$encodedItemId/stream',
      ).replace(queryParameters: {...mediaSourceQuery, 'Static': 'true'}),
    ];
  }

  Future<Response<ResponseBody>> openDownload(
    Uri uri, {
    required CancelToken cancelToken,
    int offset = 0,
    String? etag,
    bool followRedirects = true,
    CancelToken? downloadTaskToken,
  }) async {
    final taskToken = downloadTaskToken ?? cancelToken;
    final existing = _downloadSessions[taskToken];
    final transient = existing == null;
    final route = await (existing ?? _createDownloadSession(taskToken));
    if (transient) _transientDownloadSessions.add(route);
    try {
      final response = await route.client.open(
        uri,
        cancelToken: cancelToken,
        offset: offset,
        etag: etag,
        followRedirects: followRedirects,
      );
      Future<void> close() async {
        await response.close();
        if (transient) {
          _transientDownloadSessions.remove(route);
          await route.close();
        }
      }

      return Response<ResponseBody>(
        requestOptions: RequestOptions(path: uri.toString()),
        statusCode: response.statusCode,
        headers: Headers.fromMap(
          response.headers.map((name, value) => MapEntry(name, [value])),
        ),
        data: ResponseBody(
          _downloadBody(response.stream, close),
          response.statusCode,
        ),
        extra: {'downloadClose': close},
      );
    } on DownloadHttpStatusException catch (error) {
      _transientDownloadSessions.remove(route);
      if (transient) await route.close();
      if (!_disposed &&
          const {401, 403}.contains(error.statusCode) &&
          _onSessionExpired != null) {
        unawaited(Future<void>.sync(_onSessionExpired));
      }
      throw EmbyApiException('下载请求失败', statusCode: error.statusCode);
    } catch (_) {
      _transientDownloadSessions.remove(route);
      if (transient) await route.close();
      rethrow;
    }
  }

  static Future<EmbySession> authenticate({
    required String serverUrl,
    required String username,
    required String password,
    required String deviceId,
    String deviceName = 'Android',
  }) async {
    final normalized = normalizeServerUrl(serverUrl);
    DiagnosticLog.instance.info('auth', 'Connecting to $normalized');
    final dio = Dio(
      BaseOptions(
        baseUrl: normalized,
        connectTimeout: const Duration(seconds: 12),
        receiveTimeout: const Duration(seconds: 20),
        sendTimeout: const Duration(seconds: 20),
        headers: {
          'Accept': 'application/json',
          'X-Emby-Authorization': _authorizationHeader(
            deviceId,
            deviceName: deviceName,
          ),
        },
      ),
    );

    try {
      final infoResponse = await dio.get<dynamic>('/System/Info/Public');
      final info = _map(infoResponse.data);
      final response = await dio.post<dynamic>(
        '/Users/AuthenticateByName',
        data: {'Username': username, 'Pw': password},
      );
      final body = _map(response.data);
      final user = _map(body['User']);
      final token = body['AccessToken']?.toString();
      final userId = user['Id']?.toString();
      if (token == null || token.isEmpty || userId == null || userId.isEmpty) {
        throw const EmbyApiException('服务器没有返回有效的登录会话');
      }
      DiagnosticLog.instance.info('auth', 'Authentication succeeded');
      return EmbySession(
        serverUrl: normalized,
        serverName: info['ServerName']?.toString() ?? 'Emby',
        serverId: body['ServerId']?.toString() ?? info['Id']?.toString() ?? '',
        userId: userId,
        username: user['Name']?.toString() ?? username,
        accessToken: token,
        deviceId: deviceId,
        productName: info['ProductName']?.toString(),
        serverVersion: info['Version']?.toString(),
      );
    } on EmbyApiException {
      rethrow;
    } on DioException catch (error) {
      throw _friendlyError(error, duringLogin: true, serverUrl: normalized);
    } on FormatException {
      throw const EmbyApiException('服务器返回了无法识别的数据');
    }
  }

  static String normalizeServerUrl(String input) {
    var value = input.trim();
    if (value.isEmpty) {
      throw const EmbyApiException('请输入 Emby 服务器地址');
    }
    if (!value.contains('://')) value = 'http://$value';

    final uri = Uri.tryParse(value);
    if (uri == null ||
        !uri.hasAuthority ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      throw const EmbyApiException('服务器地址必须是有效的 HTTP 或 HTTPS 地址');
    }

    var path = uri.path.replaceFirst(RegExp(r'/+$'), '');
    final webIndex = path.toLowerCase().indexOf('/web');
    if (webIndex >= 0) path = path.substring(0, webIndex);
    return '${uri.scheme}://${uri.authority}$path';
  }

  static Dio _createDio(EmbySession session, String deviceName) => Dio(
    BaseOptions(
      baseUrl: session.serverUrl,
      connectTimeout: const Duration(seconds: 12),
      receiveTimeout: const Duration(seconds: 25),
      sendTimeout: const Duration(seconds: 20),
      headers: {
        'Accept': 'application/json',
        'X-Emby-Token': session.accessToken,
        'X-Emby-Authorization': _authorizationHeader(
          session.deviceId,
          deviceName: deviceName,
          token: session.accessToken,
        ),
      },
    ),
  );

  static void _configureDio(Dio dio, EmbySession session, String deviceName) {
    if (dio.options.baseUrl.isEmpty) {
      dio.options.baseUrl = session.serverUrl;
    }
    dio.options.headers.addAll({
      'Accept': 'application/json',
      'X-Emby-Token': session.accessToken,
      'X-Emby-Authorization': _authorizationHeader(
        session.deviceId,
        deviceName: deviceName,
        token: session.accessToken,
      ),
    });
  }

  static String _authorizationHeader(
    String deviceId, {
    required String deviceName,
    String? token,
  }) {
    final safeId = deviceId.replaceAll('"', '');
    final safeDeviceName = deviceName.replaceAll('"', '');
    return 'MediaBrowser Client="$clientName", Device="$safeDeviceName", '
        'DeviceId="$safeId", Version="$clientVersion"'
        '${token == null ? '' : ', Token="$token"'}';
  }

  Future<void> logout() async {
    await _request(() => _dio.post<dynamic>('/Sessions/Logout'));
  }

  Future<void> _reportRemoteCapabilities() async {
    await sessionControl.reportCapabilities();
    if (_disposed) return;
    final callback = _onRemoteCapabilitiesReported;
    if (callback != null) await Future<void>.sync(callback);
  }

  Future<void> _handleRealtimeConnected() async {
    if (_disposed) return;
    browseState.requestRecovery();
    final operations = <Future<void>>[
      _runConnectedAction(
        _reportRemoteCapabilities,
        'Failed to report WebSocket session capabilities',
      ),
    ];
    final callback = _onRealtimeConnected;
    if (callback != null) {
      operations.add(
        _runConnectedAction(
          () => Future<void>.sync(callback),
          'Failed to handle WebSocket reconnect',
        ),
      );
    }
    await Future.wait(operations);
  }

  Future<void> _runConnectedAction(
    Future<void> Function() action,
    String failureMessage,
  ) async {
    try {
      await action();
    } catch (error, stackTrace) {
      DiagnosticLog.instance.error(
        'realtime',
        failureMessage,
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    browseState.dispose();
    await realtime.dispose();
    for (final token in _downloadSessions.keys.toList()) {
      await endDownloadTask(token);
    }
    for (final route in _transientDownloadSessions.toList()) {
      await route.close();
    }
    _transientDownloadSessions.clear();
    _dio.close(force: true);
  }

  Future<HomeData> getHome() async {
    final base = await getHomeBase();
    final latestSections = <HomeLatestSection>[];
    const concurrency = 4;
    for (var start = 0; start < base.views.length; start += concurrency) {
      final end = (start + concurrency).clamp(0, base.views.length);
      final batch = await Future.wait(
        base.views.sublist(start, end).map(getHomeLatestSection),
      );
      latestSections.addAll(batch.whereType<HomeLatestSection>());
    }
    return HomeData(
      views: base.views,
      resume: base.resume,
      latestSections: latestSections,
    );
  }

  Future<HomeData> getHomeBase() async {
    final result = await Future.wait<List<EmbyItem>>([
      getViews(),
      getResumeItems(),
    ]);
    return HomeData(
      views: result[0],
      resume: result[1],
      latestSections: const [],
    );
  }

  Future<HomeLatestSection?> getHomeLatestSection(EmbyItem library) async {
    try {
      final items = await getLatestItems(parentId: library.id, limit: 18);
      if (items.isEmpty) return null;
      return HomeLatestSection(library: library, items: items);
    } catch (error, stackTrace) {
      DiagnosticLog.instance.error(
        'home',
        'Skipped latest shelf profile=${LibraryContentProfile.fromCollectionType(library.collectionType).kind.name}',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  Future<List<EmbyItem>> getViews() => _getItemPage(
    '/Users/${session.userId}/Views',
    query: {'Fields': _listItemFields},
  );

  Future<List<EmbyItem>> getResumeItems({int limit = 20}) => _getItemPage(
    '/Users/${session.userId}/Items/Resume',
    query: {
      'Limit': limit,
      'MediaTypes': 'Video',
      'Recursive': true,
      'Fields': _listItemFields,
      'EnableUserData': true,
      'EnableImages': true,
    },
  );

  Future<List<EmbyItem>> getNextUpItems({int limit = 20}) async {
    final response = await _request(
      () => _browseGet(
        '/Shows/NextUp',
        queryParameters: {
          'UserId': session.userId,
          'Limit': limit,
          'Fields': _listItemFields,
          'EnableUserData': true,
          'EnableImages': true,
        },
        cachedOnly: browseState.offline,
        trackConnectivity: false,
        options: Options(receiveTimeout: const Duration(seconds: 4)),
      ),
    );
    return _parseLibraryPage(response.data).items;
  }

  Future<List<EmbyItem>> getSimilarItems(
    String itemId, {
    int limit = 16,
  }) async {
    final response = await _request(
      () => _browseGet(
        '/Items/${Uri.encodeComponent(itemId)}/Similar',
        queryParameters: {
          'UserId': session.userId,
          'Limit': limit,
          'Fields': _listItemFields,
        },
        cachedOnly: browseState.offline,
        trackConnectivity: false,
      ),
    );
    return _parseLibraryPage(response.data).items;
  }

  Future<List<EmbyItem>> getLatestItems({String? parentId, int limit = 24}) =>
      _getItemPage(
        '/Users/${session.userId}/Items/Latest',
        query: {
          'ParentId': ?parentId,
          'Limit': limit,
          'IncludeItemTypes': 'Movie,Series,Episode,Video,Photo',
          'Fields': _listItemFields,
          'EnableUserData': true,
          'EnableImages': true,
          'GroupItems': true,
        },
      );

  Future<EmbyItemPage> getLibraryMediaItems({
    required String parentId,
    LibraryContentProfile profile = LibraryContentProfile.unknown,
    int startIndex = 0,
    int limit = 60,
    browse.LibraryMediaType mediaType = browse.LibraryMediaType.all,
    browse.LibraryPlayedFilter playedFilter = browse.LibraryPlayedFilter.all,
    bool favorites = false,
    browse.LibrarySortBy sortBy = browse.LibrarySortBy.name,
    browse.LibrarySortOrder sortOrder = browse.LibrarySortOrder.ascending,
    LibraryAlphabetFilter alphabetFilter = const AllItems(),
    String? genreId,
    String? tagId,
  }) async {
    if (genreId != null && tagId != null) {
      throw ArgumentError('genreId and tagId cannot both be set.');
    }
    final filters = <String>[
      if (favorites) 'IsFavorite',
      if (playedFilter.apiValue != null) playedFilter.apiValue!,
    ];
    final response = await _request(
      () => _browseGet(
        '/Users/${session.userId}/Items',
        queryParameters: {
          'ParentId': parentId,
          'StartIndex': startIndex,
          'Limit': limit,
          'Recursive': true,
          'IncludeItemTypes': profile.includeItemTypesFor(mediaType),
          'SortBy': sortBy.apiValue,
          'SortOrder': sortOrder.apiValue,
          if (filters.isNotEmpty) 'Filters': filters.join(','),
          'GenreIds': ?genreId,
          'TagIds': ?tagId,
          'NameStartsWith': ?alphabetFilter.nameStartsWith,
          'NameLessThan': ?alphabetFilter.nameLessThan,
          'Fields': '$_listItemFields,MediaSources',
          'EnableUserData': true,
          'EnableImages': true,
          'EnableTotalRecordCount': true,
        },
      ),
    );
    return _parseLibraryPage(response.data);
  }

  Future<EmbyItemPage> getLocalMediaScanCandidates({
    required String parentId,
    int startIndex = 0,
    int limit = 60,
    browse.LibraryMediaType mediaType = browse.LibraryMediaType.all,
    browse.LibraryPlayedFilter playedFilter = browse.LibraryPlayedFilter.all,
    bool favorites = false,
    browse.LibrarySortBy sortBy = browse.LibrarySortBy.name,
    browse.LibrarySortOrder sortOrder = browse.LibrarySortOrder.ascending,
    LibraryAlphabetFilter alphabetFilter = const AllItems(),
    String? genreId,
    String? tagId,
  }) async {
    if (genreId != null && tagId != null) {
      throw ArgumentError('genreId and tagId cannot both be set.');
    }
    final includeItemTypes = switch (mediaType) {
      browse.LibraryMediaType.all => 'Movie,Episode,Video',
      browse.LibraryMediaType.movie => 'Movie',
      browse.LibraryMediaType.video => 'Video',
      browse.LibraryMediaType.series ||
      browse.LibraryMediaType.photo => throw ArgumentError.value(
        mediaType,
        'mediaType',
        'Media type does not expose source-bearing scan candidates',
      ),
    };
    final filters = <String>[
      if (favorites) 'IsFavorite',
      if (playedFilter.apiValue != null) playedFilter.apiValue!,
    ];
    final response = await _request(
      () => _browseGet(
        '/Users/${session.userId}/Items',
        options: Options(extra: {'skipBrowseCache': true}),
        queryParameters: {
          'ParentId': parentId,
          'StartIndex': startIndex,
          'Limit': limit,
          'Recursive': true,
          'IncludeItemTypes': includeItemTypes,
          'SortBy': sortBy.apiValue,
          'SortOrder': sortOrder.apiValue,
          if (filters.isNotEmpty) 'Filters': filters.join(','),
          'GenreIds': ?genreId,
          'TagIds': ?tagId,
          'NameStartsWith': ?alphabetFilter.nameStartsWith,
          'NameLessThan': ?alphabetFilter.nameLessThan,
          'Fields': '$_listItemFields,MediaSources',
          'EnableUserData': true,
          'EnableImages': true,
          'EnableTotalRecordCount': true,
        },
      ),
    );
    return _parseLibraryPage(response.data);
  }

  Future<EmbyItemPage> getDirectoryChildren({
    required String parentId,
    int startIndex = 0,
    int limit = 60,
    browse.LibrarySortBy sortBy = browse.LibrarySortBy.name,
    browse.LibrarySortOrder sortOrder = browse.LibrarySortOrder.ascending,
  }) async {
    final response = await _request(
      () => _browseGet(
        '/Users/${session.userId}/Items',
        queryParameters: {
          'ParentId': parentId,
          'StartIndex': startIndex,
          'Limit': limit,
          'Recursive': false,
          'IncludeItemTypes':
              'Folder,CollectionFolder,PhotoAlbum,Movie,Series,Episode,Video,Photo',
          'SortBy': sortBy.apiValue,
          'SortOrder': sortOrder.apiValue,
          'Fields': _listItemFields,
          'EnableUserData': true,
          'EnableImages': true,
          'EnableTotalRecordCount': true,
        },
      ),
    );
    return _parseLibraryPage(response.data);
  }

  /// The photo sample doubles as the cover. Count-only queries need no images.
  Future<EmbyItemPage> getFolderMediaSample(
    String folderId, {
    FolderMediaKind kind = FolderMediaKind.all,
    bool unplayed = false,
  }) async {
    final cover = kind == FolderMediaKind.photos && !unplayed;
    final response = await _request(
      () => _dio.get<dynamic>(
        '/Users/${session.userId}/Items',
        queryParameters: {
          'ParentId': folderId,
          'Recursive': true,
          'IncludeItemTypes': kind.itemTypes,
          if (unplayed) 'Filters': 'IsUnplayed',
          if (!unplayed && !cover) 'Fields': 'RunTimeTicks',
          if (cover) 'SortBy': 'SortName',
          if (cover) 'SortOrder': 'Ascending',
          'Limit': cover ? 4 : 1,
          'EnableImages': cover,
          'EnableUserData': !unplayed,
          'EnableTotalRecordCount': true,
        },
      ),
    );
    return _parseLibraryPage(response.data);
  }

  Future<int?> getFolderUnplayedCount(String folderId) async {
    final pending = await getFolderMediaSample(folderId, unplayed: true);
    final count = pending.totalRecordCount;
    if (count == null || count < 0) return null;
    if (count > 0) return count;
    if (pending.rawItemCount > 0) return null;
    // Zero unplayed items alone can also mean the folder is empty.
    final any = await getFolderMediaSample(folderId);
    return any.rawItemCount > 0 ? 0 : null;
  }

  Future<EmbyItemPage> getLibraryFolders({
    required String parentId,
    int startIndex = 0,
    int limit = 60,
  }) async {
    final response = await _request(
      () => _browseGet(
        '/Users/${session.userId}/Items',
        queryParameters: {
          'ParentId': parentId,
          'StartIndex': startIndex,
          'Limit': limit,
          'Recursive': false,
          'IncludeItemTypes': 'Folder,CollectionFolder,PhotoAlbum',
          'SortBy': 'SortName',
          'SortOrder': 'Ascending',
          'Fields': 'Path',
          'EnableUserData': false,
          'EnableImages': false,
          'EnableTotalRecordCount': true,
        },
      ),
    );
    return _parseLibraryPage(response.data);
  }

  Future<EmbyItemPage> getLibraryGenres({
    required String parentId,
    LibraryContentProfile profile = LibraryContentProfile.unknown,
    int startIndex = 0,
    int limit = 60,
  }) => _getLibraryTerms(
    path: '/Genres',
    parentId: parentId,
    startIndex: startIndex,
    limit: limit,
    profile: profile,
  );

  Future<EmbyItemPage> getLibraryTags({
    required String parentId,
    LibraryContentProfile profile = LibraryContentProfile.unknown,
    int startIndex = 0,
    int limit = 60,
  }) => _getLibraryTerms(
    path: '/Tags',
    parentId: parentId,
    startIndex: startIndex,
    limit: limit,
    profile: profile,
  );

  Future<EmbyItemPage> _getLibraryTerms({
    required String path,
    required String parentId,
    required int startIndex,
    required int limit,
    required LibraryContentProfile profile,
  }) async {
    final response = await _request(
      () => _browseGet(
        path,
        queryParameters: {
          'UserId': session.userId,
          'ParentId': parentId,
          'StartIndex': startIndex,
          'Limit': limit,
          'Recursive': true,
          'IncludeItemTypes': profile.includeItemTypesFor(
            browse.LibraryMediaType.all,
          ),
          'SortBy': 'SortName',
          'SortOrder': 'Ascending',
          'Fields': _listItemFields,
          'EnableImages': true,
          'EnableTotalRecordCount': true,
        },
      ),
    );
    final data = _map(response.data);
    final rawItems = response.data is List
        ? response.data as List<dynamic>
        : data['Items'] as List<dynamic>? ?? const [];
    final items = rawItems
        .whereType<Map>()
        .map((item) => EmbyItem.fromJson(Map<String, dynamic>.from(item)))
        .where((item) => item.id.isNotEmpty)
        .toList(growable: false);
    final rawTotal = data['TotalRecordCount'];
    final total = rawTotal is num
        ? rawTotal.toInt()
        : int.tryParse(rawTotal?.toString() ?? '');
    return EmbyItemPage(
      items: items,
      totalRecordCount: total,
      rawItemCount: rawItems.length,
    );
  }

  EmbyItemPage _parseLibraryPage(
    dynamic responseData, {
    bool fromCache = false,
  }) {
    final data = _map(responseData);
    final rawItems = responseData is List
        ? responseData
        : data['Items'] as List<dynamic>? ?? const [];
    final items = rawItems
        .whereType<Map>()
        .map((item) => EmbyItem.fromJson(Map<String, dynamic>.from(item)))
        .where((item) => item.id.isNotEmpty)
        .toList(growable: false);
    final rawTotal = data['TotalRecordCount'];
    final total = rawTotal is num
        ? rawTotal.toInt()
        : int.tryParse(rawTotal?.toString() ?? '');
    return EmbyItemPage(
      items: items,
      totalRecordCount: total,
      rawItemCount: rawItems.length,
      fromCache: fromCache,
    );
  }

  Future<EmbyItemPage> search(
    String term, {
    int startIndex = 0,
    int limit = 60,
    SearchItemType itemType = SearchItemType.all,
    browse.LibraryPlayedFilter playedFilter = browse.LibraryPlayedFilter.all,
    browse.LibrarySortBy? sortBy,
    browse.LibrarySortOrder sortOrder = browse.LibrarySortOrder.ascending,
    bool? cachedOnly,
  }) async {
    final query = term.trim();
    if (query.isEmpty) {
      return const EmbyItemPage(items: [], totalRecordCount: 0);
    }
    final people = itemType == SearchItemType.person;
    final effectiveFilter =
        people ||
            itemType == SearchItemType.folder ||
            (itemType == SearchItemType.photo &&
                playedFilter == browse.LibraryPlayedFilter.inProgress)
        ? browse.LibraryPlayedFilter.all
        : playedFilter;
    final includeItemTypes =
        itemType == SearchItemType.all &&
            effectiveFilter != browse.LibraryPlayedFilter.all
        ? effectiveFilter == browse.LibraryPlayedFilter.inProgress
              ? 'Movie,Series,Episode,Video'
              : 'Movie,Series,Episode,Video,Photo'
        : itemType.apiValue;
    final response = await _request(
      () => _browseGet(
        people ? '/Persons' : '/Users/${session.userId}/Items',
        queryParameters: {
          if (people) 'UserId': session.userId,
          'SearchTerm': query,
          'StartIndex': startIndex,
          'Limit': limit,
          if (!people) 'Recursive': true,
          if (!people) 'IncludeItemTypes': includeItemTypes,
          if (!people && effectiveFilter.apiValue != null)
            'Filters': effectiveFilter.apiValue,
          if (!people && sortBy != null) 'SortBy': sortBy.apiValue,
          if (!people && sortBy != null) 'SortOrder': sortOrder.apiValue,
          'Fields': _listItemFields,
          'EnableUserData': true,
          'EnableImages': true,
          'EnableTotalRecordCount': true,
        },
        cachedOnly: cachedOnly ?? browseState.offline,
        trackConnectivity: !people,
      ),
    );
    final data = _map(response.data);
    final rawItems = data['Items'] as List<dynamic>? ?? const [];
    final items = rawItems
        .whereType<Map>()
        .map((item) => EmbyItem.fromJson(Map<String, dynamic>.from(item)))
        .where((item) => item.id.isNotEmpty)
        .toList(growable: false);
    final rawTotal = data['TotalRecordCount'];
    final total = rawTotal is num
        ? rawTotal.toInt()
        : int.tryParse(rawTotal?.toString() ?? '');
    return EmbyItemPage(
      items: items,
      totalRecordCount: total,
      rawItemCount: rawItems.length,
      fromCache: response.extra['offlineSnapshot'] == true,
    );
  }

  Future<EmbyItemPage> getPhotoItems({
    required String parentId,
    int startIndex = 0,
    int limit = 60,
    bool recursive = false,
    bool favorites = false,
    browse.LibrarySortBy sortBy = browse.LibrarySortBy.name,
    browse.LibrarySortOrder sortOrder = browse.LibrarySortOrder.ascending,
    String? genreId,
    String? tagId,
  }) async {
    if (genreId != null && tagId != null) {
      throw ArgumentError('genreId and tagId cannot both be set.');
    }
    final response = await _request(
      () => _browseGet(
        '/Users/${session.userId}/Items',
        queryParameters: {
          'ParentId': parentId,
          'StartIndex': startIndex,
          'Limit': limit,
          'Recursive': recursive,
          'IncludeItemTypes': 'Photo',
          'SortBy': sortBy.apiValue,
          'SortOrder': sortOrder.apiValue,
          if (favorites) 'Filters': 'IsFavorite',
          'GenreIds': ?genreId,
          'TagIds': ?tagId,
          'Fields': _listItemFields,
          'EnableUserData': true,
          'EnableImages': true,
          'EnableTotalRecordCount': true,
        },
      ),
    );
    return _parseLibraryPage(response.data);
  }

  Future<EmbyItemPage> getPhotoChildren({
    required String parentId,
    int startIndex = 0,
    int limit = 60,
  }) async {
    final response = await _request(
      () => _browseGet(
        '/Users/${session.userId}/Items',
        queryParameters: {
          'ParentId': parentId,
          'StartIndex': startIndex,
          'Limit': limit,
          'Recursive': false,
          'IncludeItemTypes': 'Photo,PhotoAlbum,Folder',
          'SortBy': 'SortName',
          'SortOrder': 'Ascending',
          'Fields': _listItemFields,
          'EnableImages': true,
          'EnableTotalRecordCount': true,
        },
      ),
    );
    return _parseLibraryPage(response.data);
  }

  Future<EmbyItem> getItem(String itemId) async {
    final response = await _request(
      () => _browseGet(
        '/Users/${session.userId}/Items/$itemId',
        queryParameters: {'Fields': _detailItemFields},
      ),
    );
    return EmbyItem.fromJson(_map(response.data));
  }

  MultipartMedia? knownMultipart(String itemId) => _knownMultipart[itemId];

  int? confirmedPartCount(String itemId) {
    final media = _knownMultipart[itemId];
    return media != null && !media.incomplete ? media.parts.length : null;
  }

  Future<List<EmbyItem>> getAdditionalParts(String itemId) async {
    final response = await _request(
      () => _dio.get<dynamic>(
        '/Videos/${Uri.encodeComponent(itemId)}/AdditionalParts',
        queryParameters: {
          'UserId': session.userId,
          'Fields': _detailItemFields,
          'EnableUserData': true,
        },
      ),
    );
    final items = response.data is List
        ? response.data as List
        : _map(response.data)['Items'];
    if (items is! List || items.any((item) => item is! Map)) {
      throw const EmbyApiException('服务器未返回有效的分段列表');
    }
    return items.map((item) => EmbyItem.fromJson(_map(item))).toList();
  }

  Future<MultipartMedia> findMultipartMedia(
    EmbyItem item, {
    bool hasDetails = false,
    bool refresh = false,
  }) {
    final known = _knownMultipart[item.id];
    final root = known?.root ?? item;
    if (!refresh && known != null && !known.incomplete) {
      return Future.value(known);
    }
    final active = _multipartRequests[root.id];
    if (active != null) return active;
    MultipartLookupUnavailable lookupFailure(EmbyApiException error) =>
        MultipartLookupUnavailable(
          retryable:
              error.isConnectionFailure ||
              (error.statusCode ?? 0) >= 500 ||
              error.statusCode == 429,
        );
    Future<MultipartMedia> discover() async {
      Future<EmbyItem> readDetails(String id) async {
        try {
          final detail = await getItem(id);
          if (detail.id != id || !detail.canPlay) {
            throw const MultipartLookupUnavailable();
          }
          return detail;
        } on EmbyApiException catch (error) {
          throw lookupFailure(error);
        }
      }

      try {
        final detail = hasDetails && root.id == item.id && !refresh
            ? item
            : await readDetails(root.id);
        final resolved = detail.copyWith(
          partCount: detail.partCount ?? root.partCount,
        );
        if (!resolved.canPlay || !resolved.isPlayable) {
          throw const MultipartLookupUnavailable();
        }
        final canProbe =
            hasMultipartDiscoveryHint(resolved) ||
            (resolved.partCount == null &&
                (resolved.path != null || resolved.mediaSources.isNotEmpty));
        if (!canProbe) return MultipartMedia(root: resolved, parts: [resolved]);
        final media = await discoverMultipartMedia(
          resolved,
          getItem: readDetails,
          getParts: (id) async {
            try {
              return await getAdditionalParts(id);
            } on EmbyApiException catch (error) {
              throw lookupFailure(error);
            }
          },
        );
        if (!_disposed && media.isMultipart) {
          for (final file in media.parts) {
            _knownMultipart[file.id] = media;
          }
        }
        return media;
      } on MultipartLookupUnavailable catch (error) {
        if (known != null) {
          return MultipartMedia(
            root: known.root,
            parts: known.parts,
            incomplete: true,
            retryable: error.retryable,
          );
        }
        return MultipartMedia(
          root: root,
          parts: [root],
          incomplete: hasMultipartDiscoveryHint(root),
          retryable: error.retryable,
        );
      } finally {
        _multipartRequests.remove(root.id);
      }
    }

    final pending = Future<MultipartMedia>.microtask(discover);
    return _multipartRequests[root.id] = pending;
  }

  Future<EmbyItemPage> getPersonItems({
    required String personId,
    int startIndex = 0,
    int limit = 60,
    PersonMediaFilter filter = PersonMediaFilter.all,
    browse.LibraryPlayedFilter playedFilter = browse.LibraryPlayedFilter.all,
    browse.LibrarySortBy sortBy = browse.LibrarySortBy.premiereDate,
    browse.LibrarySortOrder sortOrder = browse.LibrarySortOrder.descending,
  }) async {
    final normalizedPersonId = personId.trim();
    if (normalizedPersonId.isEmpty) {
      throw ArgumentError.value(personId, 'personId', '人物 ID 不能为空');
    }
    final response = await _request(
      () => _browseGet(
        '/Users/${session.userId}/Items',
        queryParameters: {
          'PersonIds': normalizedPersonId,
          'IncludeItemTypes': filter.apiValue,
          'Recursive': true,
          'SortBy': sortBy.apiValue,
          'SortOrder': sortOrder.apiValue,
          if (playedFilter.apiValue != null) 'Filters': playedFilter.apiValue,
          'StartIndex': startIndex,
          'Limit': limit,
          'Fields': _listItemFields,
          'EnableUserData': true,
          'EnableImages': true,
          'EnableTotalRecordCount': true,
        },
      ),
    );
    final data = _map(response.data);
    final rawItems = data['Items'] as List<dynamic>? ?? const [];
    final seen = <String>{};
    final items = rawItems
        .whereType<Map>()
        .map((item) => EmbyItem.fromJson(Map<String, dynamic>.from(item)))
        .where((item) => item.id.isNotEmpty && seen.add(item.id))
        .toList(growable: false);
    final rawTotal = data['TotalRecordCount'];
    final total = rawTotal is num
        ? rawTotal.toInt()
        : int.tryParse(rawTotal?.toString() ?? '');
    return EmbyItemPage(
      items: items,
      totalRecordCount: total,
      rawItemCount: rawItems.length,
    );
  }

  Future<List<EmbyItem>> getSeasons(String seriesId) => _getItemPage(
    '/Shows/$seriesId/Seasons',
    query: {
      'UserId': session.userId,
      'Fields': _listItemFields,
      'EnableUserData': true,
    },
  );

  Future<List<EmbyItem>> getEpisodes(String seriesId, {String? seasonId}) =>
      _getItemPage(
        '/Shows/$seriesId/Episodes',
        query: {
          'UserId': session.userId,
          'SeasonId': ?seasonId,
          'Fields': _listItemFields,
          'EnableUserData': true,
        },
      );

  Future<Map<String, EmbyUserData>> getUserDataForItems(
    Iterable<String> itemIds,
  ) async {
    final ids = itemIds.where((id) => id.isNotEmpty).toSet().toList();
    if (ids.isEmpty) return const {};
    final items = await _getItemPage(
      '/Users/${Uri.encodeComponent(session.userId)}/Items',
      query: {
        'Ids': ids.join(','),
        'Fields': 'UserData',
        'EnableUserData': true,
      },
    );
    return {for (final item in items) item.id: item.userData};
  }

  Future<Map<String, EmbyItem>> getOfflineSyncItems(
    Iterable<String> itemIds,
  ) async {
    final ids = itemIds.where((id) => id.isNotEmpty).toSet();
    if (ids.isEmpty) return const {};
    final response = await _request(
      () => _dio.get<dynamic>(
        '/Users/${Uri.encodeComponent(session.userId)}/Items',
        queryParameters: {
          'Ids': ids.join(','),
          'Fields': 'UserData,PartCount,MediaSources,Path,RunTimeTicks',
          'EnableUserData': true,
        },
      ),
    );
    final page = _parseLibraryPage(response.data);
    return {for (final item in page.items) item.id: item};
  }

  Future<Map<String, EmbyItem>> getMultipartUserData(
    MultipartMedia media,
  ) async {
    final items = await getOfflineSyncItems(media.parts.map((part) => part.id));
    if (!_disposed && media.hasIndependentUserData(items)) {
      for (final part in media.parts) {
        final item = items[part.id]!;
        final data = item.userData;
        final evidence = Object.hash(
          data.dataKey,
          data.lastPlayedDate,
          data.playedState,
          data.playbackPositionTicks,
          Object.hashAll(
            item.mediaSources.map((source) => (source.id, source.runTimeTicks)),
          ),
        );
        if (_verifiedOfflinePartEvidence[part.id] != evidence) {
          _verifiedOfflinePartEvidence[part.id] = evidence;
          _offlineProgressRechecks.add(part.id);
        }
      }
    }
    return items;
  }

  Set<String> takeOfflineProgressRechecks() {
    final pending = Set.of(_offlineProgressRechecks);
    _offlineProgressRechecks.clear();
    return pending;
  }

  Future<void> rememberMultipartSelection(
    MultipartSelection selection, {
    required Duration position,
    required Duration duration,
    required String? version,
  }) async {
    Duration? local;
    // Same nonzero position and update time on separate verified files is
    // observable evidence of shared account data. A missing result alone says
    // nothing about the server's resume thresholds.
    if (position > Duration.zero &&
        position < duration &&
        version != null &&
        !selection.media.incomplete) {
      final previous = await multipartHistory.get(selection.media.root.id);
      var keepLocal =
          previous?.localPosition != null &&
          previous?.partId == selection.current.id &&
          previous?.sourceId == version;
      try {
        final files = await getMultipartUserData(
          selection.media,
        ).timeout(const Duration(seconds: 2));
        final current = files[selection.current.id];
        if (current != null) {
          final sources = selection.media.sourcesFor(selection.current);
          final versionAvailable =
              current.mediaSources.isEmpty ||
              sources
                  .filter(current.mediaSources)
                  .any((source) => source.id == version);
          final date = current.userData.lastPlayedDate;
          final shared =
              date != null &&
              current.resumePosition > Duration.zero &&
              files.values.any(
                (other) =>
                    other.id != current.id &&
                    other.userData.lastPlayedDate == date &&
                    other.resumePosition == current.resumePosition,
              );
          keepLocal =
              current.canPlay && versionAvailable && (keepLocal || shared);
        }
      } on EmbyApiException catch (error) {
        if (error.isAuthenticationFailure || error.statusCode == 404) {
          keepLocal = false;
        }
      } on TimeoutException {
        // An earlier verified fallback remains usable during a temporary outage.
      }
      if (keepLocal) local = position;
    }
    if (!_disposed) {
      await multipartHistory.save(
        selection,
        version,
        observedSharedPosition: local,
      );
    }
  }

  EmbyImageRequest? imageRequest(
    EmbyItem item, {
    String type = 'Primary',
    int maxWidth = 600,
    int? maxHeight,
    int quality = 90,
  }) {
    final tag = type == 'Backdrop'
        ? item.backdropImageTags.firstOrNull
        : item.imageTags[type];
    return imageRequestForTag(
      itemId: item.id,
      type: type,
      tag: tag,
      maxWidth: maxWidth,
      maxHeight:
          maxHeight ??
          _defaultImageHeight(item, type: type, maxWidth: maxWidth),
      quality: quality,
    );
  }

  EmbyImageRequest? imageRequestForTag({
    required String itemId,
    required String type,
    required String? tag,
    required int maxWidth,
    int? maxHeight,
    int quality = 90,
  }) {
    if (itemId.isEmpty || tag == null || tag.isEmpty) return null;
    final width = EmbyImageRequest.bucketWidth(maxWidth);
    final height = EmbyImageRequest.bucketWidth(maxHeight ?? maxWidth * 2);
    final scope = ServerScope.fromSession(session);
    final uri =
        Uri.parse(
          '${session.serverUrl}/Items/${Uri.encodeComponent(itemId)}'
          '/Images/${Uri.encodeComponent(type)}',
        ).replace(
          queryParameters: {
            'tag': tag,
            'maxWidth': width.toString(),
            'maxHeight': height.toString(),
            'quality': quality.toString(),
          },
        );
    return EmbyImageRequest(
      uri: uri,
      headers: Map.unmodifiable(playbackHeaders),
      cacheKey:
          'emby-image-v2:${scope.cacheNamespace}:$itemId:'
          '${type.toLowerCase()}:$tag:w$width:h$height:q$quality',
      decodeWidth: width,
      decodeHeight: height,
      errorListener: _handleImageError,
    );
  }

  int _defaultImageHeight(
    EmbyItem item, {
    required String type,
    required int maxWidth,
  }) {
    if (type == 'Backdrop') return maxWidth;
    final aspectRatio = item.primaryImageAspectRatio;
    if (aspectRatio != null && aspectRatio.isFinite && aspectRatio > 0) {
      return (maxWidth / aspectRatio).ceil();
    }
    return maxWidth * 2;
  }

  void _handleImageError(Object error) {
    if (_disposed ||
        error is! HttpExceptionWithStatus ||
        (error.statusCode != 401 && error.statusCode != 403) ||
        _imageAuthenticationFailureReported) {
      return;
    }
    _imageAuthenticationFailureReported = true;
    browseState.authFailed();
    final callback = _onSessionExpired;
    if (callback != null) unawaited(Future<void>.sync(callback));
  }

  /// Online entry point: classification and the fixed source precede every
  /// compatibility request. Unknown is never permission for server streaming.
  Future<PlaybackPlan> resolveOnlinePlayback(
    EmbyItem item, {
    required Object itemSession,
    required int generation,
    required CancelToken cancelToken,
    required bool Function() isCurrent,
    String? mediaSourceId,
    int? startTimeTicks,
    PhysicalPlaybackSources? physicalSources,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
    bool subtitleDisabled = false,
    int maxStreamingBitrate = 120000000,
    bool forceTranscode = false,
    bool knownStrm = false,
    StrmTrace? trace,
  }) async {
    final effectiveStart =
        startTimeTicks ?? item.userData.playbackPositionTicks;
    trace ??= StrmTrace();
    final diagnosticTrace = trace;
    final clock = Stopwatch()..start();
    final timer = Timer(
      const Duration(seconds: 30),
      () => cancelToken.cancel('resolve_budget'),
    );
    void check() {
      if (_disposed || cancelToken.isCancelled || !isCurrent()) {
        throw const PlaybackResolveException(PlaybackResolveFailure.cancelled);
      }
    }

    Duration remaining() {
      check();
      final value = const Duration(seconds: 30) - clock.elapsed;
      if (value <= Duration.zero) {
        throw const PlaybackResolveException(
          PlaybackResolveFailure.budgetExceeded,
        );
      }
      return value;
    }

    EmbyItem? detail;
    Future<EmbyItem> fresh() async {
      if (detail != null) return detail!;
      final requestNumber = diagnosticTrace.nextRequest();
      final watch = Stopwatch()..start();
      diagnosticTrace.emit('strm_resolve', {
        'request': requestNumber,
        'group': 'detail',
        'outcome': 'started',
      });
      final response = await _request(
        () => _dio.get<dynamic>(
          '/Users/${session.userId}/Items/${Uri.encodeComponent(item.id)}',
          queryParameters: {'Fields': _detailItemFields},
          cancelToken: cancelToken,
          options: Options(
            sendTimeout: remaining(),
            receiveTimeout: remaining(),
          ),
        ),
      );
      check();
      diagnosticTrace.emit('strm_resolve', {
        'request': requestNumber,
        'group': 'detail',
        'outcome': 'succeeded',
        'http': response.statusCode,
        'elapsedMs': watch.elapsedMilliseconds,
      });
      final data = _map(response.data);
      if (data['PlayAccess']?.toString().toLowerCase() == 'none') {
        throw const PlaybackResolveException(
          PlaybackResolveFailure.serverDenied,
        );
      }
      final value = EmbyItem.fromJson(data);
      if (value.id != item.id) {
        throw const PlaybackResolveException(
          PlaybackResolveFailure.sourceIdentityConflict,
        );
      }
      return detail = value.copyWith(
        mediaSources: physicalSources?.filter(value.mediaSources),
      );
    }

    List<PlaybackMediaSource> forFile(List<PlaybackMediaSource> sources) =>
        physicalSources?.filter(
          sources,
          detailSources: detail?.mediaSources ?? const [],
        ) ??
        sources;

    String? selectedId = mediaSourceId;
    PlaybackMediaSource? selected;
    PlaybackInfoResult? strictInfo;
    Future<PlaybackInfoResult> strict() async {
      if (strictInfo != null) return strictInfo!;
      final payloads = StrmDirectPlayPolicy.strictPayloads(
        userId: session.userId,
        deviceProfile: _androidDeviceProfile(maxStreamingBitrate),
        mediaSourceId: selectedId,
        audioStreamIndex: audioStreamIndex,
        subtitleStreamIndex: subtitleStreamIndex,
        subtitleDisabled: subtitleDisabled,
        startTimeTicks: effectiveStart,
      );
      for (var attempt = 0; attempt < payloads.length; attempt++) {
        final requestNumber = diagnosticTrace.nextRequest();
        final watch = Stopwatch()..start();
        void event(String outcome, int? status) =>
            diagnosticTrace.emit('strm_resolve', {
              'request': requestNumber,
              'group': 'strict',
              'attempt': attempt + 1,
              'strict': true,
              'fixedSource': selectedId != null,
              'outcome': outcome,
              'http': status,
              'elapsedMs': watch.elapsedMilliseconds,
            });
        event('started', null);
        try {
          final response = await _request(
            () => _dio.post<dynamic>(
              '/Items/${Uri.encodeComponent(item.id)}/PlaybackInfo',
              data: payloads[attempt],
              queryParameters: {
                'UserId': session.userId,
                'StartTimeTicks': effectiveStart,
              },
              cancelToken: cancelToken,
              options: Options(
                sendTimeout: remaining(),
                receiveTimeout: remaining(),
              ),
            ),
          );
          event('succeeded', response.statusCode);
          check();
          return strictInfo = PlaybackInfoResult.fromJson(_map(response.data));
        } on EmbyApiException catch (error) {
          event('failed', error.statusCode);
          check();
          if (attempt == payloads.length - 1 ||
              !error.allowsPlaybackInfoFallback) {
            rethrow;
          }
        }
      }
      throw const PlaybackResolveException(PlaybackResolveFailure.serverError);
    }

    try {
      check();
      final initialSources = forFile(item.mediaSources);
      if (initialSources.isNotEmpty &&
          (selectedId == null ||
              initialSources.any((source) => source.id == selectedId))) {
        selected = StrmDirectPlayPolicy.selectOnce(
          initialSources,
          requestedId: selectedId,
        );
        selectedId = selected.id;
      }
      var classification = knownStrm
          ? SourceClassification.confirmedStrm
          : selected == null
          ? SourceClassification.unknown
          : StrmDirectPlayPolicy.classify(selected);
      if (classification == SourceClassification.confirmedStrm) {
        StrmDirectPlayPolicy.requireDirectRequest(
          forceTranscode: forceTranscode,
        );
      }
      if (classification != SourceClassification.confirmedStrm ||
          selected == null) {
        final value = await fresh();
        if (value.mediaSources.isNotEmpty) {
          selected = StrmDirectPlayPolicy.selectOnce(
            value.mediaSources,
            requestedId: selectedId,
          );
          selectedId = selected.id;
          classification = StrmDirectPlayPolicy.classify(
            selected,
            freshDetail: value,
          );
        } else if (selectedId != null && physicalSources == null) {
          throw const PlaybackResolveException(
            PlaybackResolveFailure.sourceMissing,
          );
        }
      }
      if (selected == null) {
        final identification = await strict();
        StrmDirectPlayPolicy.checkError(identification.errorCode);
        selected = StrmDirectPlayPolicy.selectOnce(
          forFile(identification.mediaSources),
          requestedId: selectedId,
        );
        selectedId = selected.id;
        classification = StrmDirectPlayPolicy.classify(selected);
      }
      diagnosticTrace.emit('strm_resolve', {
        'classification': switch (classification) {
          SourceClassification.confirmedStrm => 'strm',
          SourceClassification.confirmedRegular => 'regular',
          _ => 'unknown',
        },
        'fixedSource': selectedId != null,
        'conflict': false,
      });
      if (classification == SourceClassification.unknown) {
        throw const PlaybackResolveException(
          PlaybackResolveFailure.sourceIdentityUnresolved,
        );
      }
      if (classification == SourceClassification.confirmedRegular) {
        final info = await getPlaybackInfo(
          item,
          mediaSourceId: selectedId,
          startTimeTicks: effectiveStart,
          audioStreamIndex: audioStreamIndex,
          subtitleStreamIndex: subtitleStreamIndex,
          subtitleDisabled: subtitleDisabled,
          maxStreamingBitrate: maxStreamingBitrate,
          forceTranscode: forceTranscode,
          cancelToken: cancelToken,
          timeout: remaining(),
          trace: diagnosticTrace,
        );
        check();
        StrmDirectPlayPolicy.checkError(info.errorCode);
        selected = StrmDirectPlayPolicy.fixedSource(
          forFile(info.mediaSources),
          selectedId!,
        );
        if (!StrmDirectPlayPolicy.hasStrmEvidence(selected)) {
          return await getPlaybackPlan(
            item,
            mediaSourceId: selectedId,
            startTimeTicks: effectiveStart,
            physicalSources: physicalSources,
            audioStreamIndex: audioStreamIndex,
            subtitleStreamIndex: subtitleStreamIndex,
            subtitleDisabled: subtitleDisabled,
            maxStreamingBitrate: maxStreamingBitrate,
            forceTranscode: forceTranscode,
            authorizedInfo: info.withSources(forFile(info.mediaSources)),
            sourceDetail: detail,
            progressiveIdentity: PlaybackResourceIdentity(
              scope: ServerScope.fromSession(session),
              apiSession: this,
              itemId: item.id,
              sourceId: selectedId,
              itemSession: itemSession,
              generation: generation,
            ),
            progressiveTrace: diagnosticTrace,
          );
        }
        // The fixed source changed evidence; no server video is opened.
        classification = SourceClassification.confirmedStrm;
      }
      StrmDirectPlayPolicy.requireDirectRequest(forceTranscode: forceTranscode);
      // A fresh, authorized detail can expose the STRM URL without triggering
      // Emby's remote ffprobe. Never reuse a cached URL or graft old headers.
      var availableSources = (await fresh()).mediaSources;
      String? playSessionId;
      var resolution = 'detail_direct';
      if (availableSources.isEmpty && strictInfo != null) {
        // Older servers may expose sources only in the identification response.
        availableSources = forFile(strictInfo!.mediaSources);
        playSessionId = strictInfo!.playSessionId;
        resolution = 'playback_info';
      }
      selected = StrmDirectPlayPolicy.fixedSource(
        availableSources,
        selectedId!,
      );
      StrmDirectPlayPolicy.requireNoServerResource(selected);
      if (selected.path == null ||
          !selected.path!.startsWith(RegExp(r'https?://'))) {
        final info = await strict();
        StrmDirectPlayPolicy.checkError(info.errorCode);
        availableSources = forFile(info.mediaSources);
        selected = StrmDirectPlayPolicy.fixedSource(
          availableSources,
          selectedId,
        );
        StrmDirectPlayPolicy.requireNoServerResource(selected);
        playSessionId = info.playSessionId;
        resolution = 'playback_info';
      }
      check();
      diagnosticTrace.emit('strm_resolve', {
        'resolution': resolution,
        'fixedSource': true,
        'outcome': 'succeeded',
      });
      diagnosticTrace.detail('metadata', {
        'sourceUrl': selected.path,
        'itemId': item.id,
        'sourceId': selectedId,
        'requiredHttpHeaders': selected.requiredHttpHeaders,
      }, task: generation);
      final snapshot = SelectedSourceSnapshot(
        trace: diagnosticTrace,
        isSessionActive: () => !_disposed,
        source: selected,
        identity: PlaybackResourceIdentity(
          scope: ServerScope.fromSession(session),
          apiSession: this,
          itemId: item.id,
          sourceId: selectedId,
          itemSession: itemSession,
          generation: generation,
        ),
        embyServer: Uri.parse(session.serverUrl),
        playSessionId: playSessionId,
        duration: _playbackDuration(
          item: item,
          source: selected,
          physicalSources: physicalSources,
        ),
      );
      return PlaybackPlan(
        uri: Uri.parse('embyinput://pending'),
        mediaSourceId: selectedId,
        playSessionId: snapshot.playSessionId,
        method: PlayMethod.directPlay,
        usesServerAuthentication: false,
        sourceRequest: snapshot.request,
        mediaStreams: snapshot.mediaStreams,
        transcodingReasons: const [],
        availableMediaSources: availableSources,
        audioStreamIndex: audioStreamIndex ?? selected.defaultAudioStreamIndex,
        subtitleStreamIndex: subtitleDisabled
            ? null
            : subtitleStreamIndex ?? selected.defaultSubtitleStreamIndex,
        subtitleDisabled: subtitleDisabled,
        container: selected.container,
        duration: snapshot.duration,
        sourceSizeBytes: snapshot.sizeBytes,
        sourceProtocol: 'Http',
        transportKind: PlaybackTransportKind.unknown,
      );
    } finally {
      timer.cancel();
      clock.stop();
    }
  }

  /// Low-level snapshot entry for an already classified source. Online
  /// Bootstrap uses resolveOnlinePlayback to own classification and budgets.
  /// Snapshots must be opened through the controlled custom input adapter.
  Future<SelectedSourceSnapshot> getSourceDirectSnapshot(
    EmbyItem item, {
    required PlaybackResourceIdentity identity,
    required CancelToken cancelToken,
    required bool Function() isCurrent,
    int? startTimeTicks,
    PhysicalPlaybackSources? physicalSources,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
    bool subtitleDisabled = false,
    bool forceTranscode = false,
  }) async {
    StrmDirectPlayPolicy.requireDirectRequest(forceTranscode: forceTranscode);
    if (!identical(identity.apiSession, this) ||
        identity.scope != ServerScope.fromSession(session) ||
        identity.itemId != item.id ||
        identity.sourceId.isEmpty) {
      throw const PlaybackResolveException(
        PlaybackResolveFailure.sourceIdentityConflict,
      );
    }
    final requestCancellation = CancelToken();
    var expired = false;
    var finished = false;
    final clock = Stopwatch()..start();
    final timer = Timer(const Duration(seconds: 30), () {
      expired = true;
      requestCancellation.cancel('resolve_budget');
    });
    unawaited(
      cancelToken.whenCancel.then((_) {
        if (!finished) requestCancellation.cancel('resolve_cancelled');
      }),
    );
    void checkCurrent() {
      if (expired) {
        throw const PlaybackResolveException(
          PlaybackResolveFailure.budgetExceeded,
        );
      }
      if (_disposed || cancelToken.isCancelled || !isCurrent()) {
        requestCancellation.cancel('resolve_cancelled');
        throw const PlaybackResolveException(PlaybackResolveFailure.cancelled);
      }
    }

    Options options() {
      checkCurrent();
      final remaining = const Duration(seconds: 30) - clock.elapsed;
      if (remaining <= Duration.zero) {
        throw const PlaybackResolveException(
          PlaybackResolveFailure.budgetExceeded,
        );
      }
      return Options(sendTimeout: remaining, receiveTimeout: remaining);
    }

    EmbyItem? detail;
    Future<EmbyItem> readDetail() async {
      if (detail != null) return detail!;
      checkCurrent();
      final response = await _dio.get<dynamic>(
        '/Users/${session.userId}/Items/${Uri.encodeComponent(item.id)}',
        queryParameters: {'Fields': _detailItemFields},
        cancelToken: requestCancellation,
        options: options(),
      );
      checkCurrent();
      final value = EmbyItem.fromJson(_map(response.data));
      if (value.id != item.id) {
        throw const PlaybackResolveException(
          PlaybackResolveFailure.sourceIdentityConflict,
        );
      }
      if (!value.canPlay) {
        throw const PlaybackResolveException(
          PlaybackResolveFailure.serverDenied,
        );
      }
      return detail = value.copyWith(
        mediaSources: physicalSources?.filter(value.mediaSources),
      );
    }

    try {
      checkCurrent();
      var classification = SourceClassification.unknown;
      final initial =
          physicalSources?.filter(item.mediaSources) ?? item.mediaSources;
      if (initial.isNotEmpty &&
          (physicalSources == null ||
              initial.any((source) => source.id == identity.sourceId))) {
        final source = StrmDirectPlayPolicy.fixedSource(
          initial,
          identity.sourceId,
        );
        classification = StrmDirectPlayPolicy.classify(source);
        if (initial.length == 1 &&
            item.path?.toLowerCase().endsWith('.strm') == true) {
          classification = SourceClassification.confirmedStrm;
        }
      }
      if (classification != SourceClassification.confirmedStrm) {
        final fresh = await readDetail();
        final source = StrmDirectPlayPolicy.fixedSource(
          fresh.mediaSources,
          identity.sourceId,
        );
        classification = StrmDirectPlayPolicy.classify(
          source,
          freshDetail: fresh,
        );
      }
      if (classification != SourceClassification.confirmedStrm) {
        throw const PlaybackResolveException(
          PlaybackResolveFailure.sourceIdentityUnresolved,
        );
      }
      final bodies = StrmDirectPlayPolicy.strictPayloads(
        userId: session.userId,
        mediaSourceId: identity.sourceId,
        deviceProfile: _androidDeviceProfile(120000000),
        audioStreamIndex: audioStreamIndex,
        subtitleStreamIndex: subtitleStreamIndex,
        subtitleDisabled: subtitleDisabled,
        startTimeTicks: startTimeTicks ?? item.userData.playbackPositionTicks,
      );
      for (var index = 0; index < bodies.length; index++) {
        checkCurrent();
        late final Response<dynamic> response;
        try {
          response = await _dio.post<dynamic>(
            '/Items/${Uri.encodeComponent(item.id)}/PlaybackInfo',
            data: bodies[index],
            queryParameters: {
              'UserId': session.userId,
              'StartTimeTicks':
                  startTimeTicks ?? item.userData.playbackPositionTicks,
            },
            cancelToken: requestCancellation,
            options: options(),
          );
        } on DioException catch (error) {
          checkCurrent();
          if (index < bodies.length - 1 &&
              const [400, 422, 500].contains(error.response?.statusCode)) {
            continue;
          }
          rethrow;
        }
        checkCurrent();
        final info = PlaybackInfoResult.fromJson(_map(response.data));
        StrmDirectPlayPolicy.checkError(info.errorCode);
        var source = StrmDirectPlayPolicy.fixedSource(
          physicalSources?.filter(
                info.mediaSources,
                detailSources: detail?.mediaSources ?? const [],
              ) ??
              info.mediaSources,
          identity.sourceId,
        );
        StrmDirectPlayPolicy.requireNoServerResource(source);
        // Only a whole same-source detail snapshot may fill an absent URL.
        // Never graft old RequiredHttpHeaders onto the replacement Path.
        if (source.path == null ||
            !source.path!.startsWith(RegExp(r'https?://'))) {
          final fresh = await readDetail();
          source = StrmDirectPlayPolicy.fixedSource(
            fresh.mediaSources,
            identity.sourceId,
          );
        }
        checkCurrent();
        return SelectedSourceSnapshot(
          source: source,
          identity: identity,
          embyServer: Uri.parse(session.serverUrl),
          playSessionId: info.playSessionId,
          duration: _playbackDuration(
            item: item,
            source: source,
            physicalSources: physicalSources,
          ),
        );
      }
      throw const PlaybackResolveException(PlaybackResolveFailure.serverError);
    } on DioException catch (error) {
      checkCurrent();
      final status = error.response?.statusCode;
      if ((status == 401 || status == 403) &&
          !_disposed &&
          _onSessionExpired != null) {
        unawaited(Future<void>.sync(_onSessionExpired));
      }
      throw PlaybackResolveException(switch (status) {
        401 || 403 => PlaybackResolveFailure.serverDenied,
        429 => PlaybackResolveFailure.rateLimited,
        _ => PlaybackResolveFailure.serverError,
      });
    } finally {
      finished = true;
      timer.cancel();
      clock.stop();
    }
  }

  Future<PlaybackPlan> getPlaybackPlan(
    EmbyItem item, {
    int? mediaSourceIndex,
    String? mediaSourceId,
    int? startTimeTicks,
    PhysicalPlaybackSources? physicalSources,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
    bool subtitleDisabled = false,
    int maxStreamingBitrate = 120000000,
    bool forceTranscode = false,
    PlaybackInfoResult? authorizedInfo,
    EmbyItem? sourceDetail,
    PlaybackResourceIdentity? progressiveIdentity,
    StrmTrace? progressiveTrace,
  }) async {
    DiagnosticLog.instance.info(
      'playback',
      'event=playback_plan_requested '
          'hasResume=${(startTimeTicks ?? item.userData.playbackPositionTicks) > 0} '
          'forceTranscode=$forceTranscode',
    );

    final info =
        authorizedInfo ??
        await getPlaybackInfo(
          item,
          mediaSourceId: mediaSourceId,
          startTimeTicks: startTimeTicks,
          audioStreamIndex: audioStreamIndex,
          subtitleStreamIndex: subtitleStreamIndex,
          subtitleDisabled: subtitleDisabled,
          maxStreamingBitrate: maxStreamingBitrate,
          forceTranscode: forceTranscode,
        );
    final sources =
        physicalSources?.filter(
          info.mediaSources,
          detailSources: sourceDetail?.mediaSources ?? const [],
        ) ??
        info.mediaSources;
    StrmDirectPlayPolicy.validateIdentities(sources);
    if (sources.isEmpty) {
      final suffix = info.errorCode == null ? '' : '（${info.errorCode}）';
      throw EmbyApiException('服务器没有提供可播放的媒体源$suffix');
    }
    DiagnosticLog.instance.info(
      'playback',
      'event=playback_sources_received hasSources=${sources.isNotEmpty}',
    );

    PlaybackMediaSource? preferredSource;
    if (mediaSourceId != null && mediaSourceId.isNotEmpty) {
      preferredSource = StrmDirectPlayPolicy.fixedSource(
        sources,
        mediaSourceId,
      );
    } else if (mediaSourceIndex != null &&
        mediaSourceIndex >= 0 &&
        mediaSourceIndex < sources.length) {
      preferredSource = sources[mediaSourceIndex];
    }

    final source =
        preferredSource ?? _bestSource(sources, forceTranscode: forceTranscode);
    final selectedAudio = audioStreamIndex ?? source.defaultAudioStreamIndex;
    final selectedSubtitle = subtitleDisabled
        ? null
        : subtitleStreamIndex ?? source.defaultSubtitleStreamIndex;

    late final Uri negotiatedUri;
    late final PlayMethod method;
    if (forceTranscode) {
      if (!source.supportsTranscoding || source.transcodingUrl == null) {
        throw const EmbyApiException('服务器没有提供可用的转码流');
      }
      negotiatedUri = _streamUri(
        source.transcodingUrl!,
        audioStreamIndex: selectedAudio,
        subtitleStreamIndex: selectedSubtitle,
      );
      method = PlayMethod.transcode;
    } else if (_isStrmSource(source)) {
      negotiatedUri = _streamUri(
        '${session.serverUrl}/Videos/${item.id}/stream?'
        'MediaSourceId=${Uri.encodeQueryComponent(source.id)}&Static=true',
        audioStreamIndex: selectedAudio,
        subtitleStreamIndex: selectedSubtitle,
      );
      method = PlayMethod.directPlay;
    } else if (source.supportsDirectPlay) {
      negotiatedUri = _streamUri(
        '${session.serverUrl}/Videos/${item.id}/stream?'
        'MediaSourceId=${Uri.encodeQueryComponent(source.id)}&Static=true',
        audioStreamIndex: selectedAudio,
        subtitleStreamIndex: selectedSubtitle,
      );
      method = PlayMethod.directPlay;
    } else if (source.supportsDirectStream && source.directStreamUrl != null) {
      negotiatedUri = _streamUri(
        source.directStreamUrl!,
        audioStreamIndex: selectedAudio,
        subtitleStreamIndex: selectedSubtitle,
      );
      method = PlayMethod.directStream;
    } else if (source.supportsTranscoding && source.transcodingUrl != null) {
      negotiatedUri = _streamUri(
        source.transcodingUrl!,
        audioStreamIndex: selectedAudio,
        subtitleStreamIndex: selectedSubtitle,
      );
      method = PlayMethod.transcode;
    } else {
      throw const EmbyApiException('媒体源没有可用的播放地址');
    }

    final duration = _playbackDuration(
      item: item,
      source: source,
      physicalSources: physicalSources,
    );
    final usesServerAuthentication = _usesServerAuthentication(negotiatedUri);
    final uri =
        method != PlayMethod.directPlay &&
            usesServerAuthentication &&
            duration > Duration.zero &&
            !source.isInfiniteStream &&
            source.liveStreamId == null
        ? _fullHlsTimeline(negotiatedUri)
        : negotiatedUri;
    _logPlaybackDecision(
      method: method,
      usesServerAuthentication: usesServerAuthentication,
    );
    final transportKind = classifyPlaybackTransport(
      method: method,
      uri: uri,
      sourceProtocol: source.protocol,
      container: source.container,
      liveStreamId: source.liveStreamId,
      duration: duration,
      sourceUri: Uri.tryParse(source.path ?? ''),
    );
    PlaybackResourceRequest? progressiveRequest;
    if (progressiveIdentity != null &&
        identical(progressiveIdentity.apiSession, this) &&
        progressiveIdentity.scope == ServerScope.fromSession(session) &&
        progressiveIdentity.itemId == item.id &&
        progressiveIdentity.sourceId == source.id &&
        !StrmDirectPlayPolicy.hasStrmEvidence(source) &&
        (method == PlayMethod.directPlay ||
            method == PlayMethod.directStream) &&
        transportKind == PlaybackTransportKind.progressiveHttp &&
        duration > Duration.zero &&
        !source.isInfiniteStream &&
        !source.requiresOpening &&
        source.openToken == null &&
        source.liveStreamId == null &&
        _usesServerAuthentication(uri) &&
        const {
          'mp4',
          'm4v',
          'mov',
          'mkv',
          'matroska',
          'avi',
          'ts',
          'mpegts',
        }.contains(source.container?.trim().toLowerCase())) {
      try {
        progressiveRequest = PlaybackResourceRequest.progressive(
          rawUrl: uri.toString(),
          headers: playbackHeaders,
          identity: progressiveIdentity,
          embyServer: Uri.parse(session.serverUrl),
          // A source-switch preflight must not revoke the still-playing source.
          // Native input revisions own replacement; API disposal revokes all.
          isSessionActive: () => !_disposed,
          trace: progressiveTrace,
        );
      } on PlaybackResolveException {
        // An optimization must not reject an otherwise valid ordinary plan.
      }
    }
    return PlaybackPlan(
      uri: uri,
      mediaSourceId: source.id,
      playSessionId: info.playSessionId,
      method: method,
      usesServerAuthentication: _usesServerAuthentication(uri),
      audioStreamIndex: selectedAudio,
      subtitleStreamIndex: subtitleDisabled ? null : selectedSubtitle,
      subtitleDisabled: subtitleDisabled,
      liveStreamId: source.liveStreamId,
      mediaSourceName: source.name,
      container: source.container,
      bitrate: source.bitrate,
      errorCode: info.errorCode,
      sourceProtocol: source.protocol,
      duration: duration,
      sourceSizeBytes: source.size,
      transportKind: transportKind,
      progressiveRequest: progressiveRequest,
      mediaStreams: mergeMediaStreams(
        source.mediaStreams,
        physicalSources == null
            ? item.mediaStreams
            : (sourceDetail ?? item).mediaSources
                      .where((detail) => detail.id == source.id)
                      .firstOrNull
                      ?.mediaStreams ??
                  const [],
      ),
      transcodingReasons: source.transcodingReasons,
      availableMediaSources: sources,
    );
  }

  Duration _playbackDuration({
    required EmbyItem item,
    required PlaybackMediaSource source,
    PhysicalPlaybackSources? physicalSources,
  }) {
    if (physicalSources != null) return physicalSources.durationOf(source);
    final sourceTicks = source.runTimeTicks ?? 0;
    final ticks = sourceTicks > 0
        ? sourceTicks
        : item.hasAdditionalParts
        ? 0
        : item.runTimeTicks ?? 0;
    return Duration(microseconds: ticks ~/ 10);
  }

  Uri resolveMediaUrl(String rawUrl) => _streamUri(rawUrl);

  Uri trickplayTileUrl({
    required String itemId,
    required int width,
    required int imageIndex,
    String? mediaSourceId,
  }) {
    final encodedItemId = Uri.encodeComponent(itemId);
    return Uri.parse(
      '${session.serverUrl}/Videos/$encodedItemId/Trickplay/$width/$imageIndex.jpg',
    ).replace(queryParameters: {'MediaSourceId': ?mediaSourceId});
  }

  /// Fresh discovery for an existing original-file download. Never selects a
  /// different source or opens a live stream/transcoding session.
  Future<PlaybackMediaSource> getDownloadMediaSource(
    String itemId,
    String sourceId, {
    CancelToken? cancelToken,
  }) async {
    final response = await _request(
      () => _browseGet(
        '/Users/${session.userId}/Items/$itemId',
        queryParameters: {'Fields': _detailItemFields},
        cancelToken: cancelToken,
        options: Options(extra: {'skipBrowseCache': true}),
      ),
    );
    final item = EmbyItem.fromJson(_map(response.data));
    final source = item.mediaSources.where((s) => s.id == sourceId).firstOrNull;
    if (item.id != itemId || source == null) {
      throw const EmbyApiException('原下载媒体源已不可用');
    }
    late final PlaybackInfoResult info;
    try {
      info = await getPlaybackInfo(
        item,
        mediaSourceId: sourceId,
        cancelToken: cancelToken,
        forDownload: true,
      );
    } on EmbyApiException catch (error) {
      // Older servers may not implement negotiation. Fresh selected-source
      // metadata still identifies tracks for the documented subtitle endpoint.
      if ([400, 404, 405, 422].contains(error.statusCode) &&
          source.mediaStreams.isNotEmpty) {
        return source;
      }
      rethrow;
    }
    final discovered = info.mediaSources
        .where((s) => s.id == sourceId)
        .firstOrNull;
    if (discovered == null) throw const EmbyApiException('原下载媒体源已不可用');
    return discovered;
  }

  Future<PlaybackInfoResult> getPlaybackInfo(
    EmbyItem item, {
    String? mediaSourceId,
    int? startTimeTicks,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
    bool subtitleDisabled = false,
    int maxStreamingBitrate = 120000000,
    bool forceTranscode = false,
    CancelToken? cancelToken,
    Duration? timeout,
    StrmTrace? trace,
    bool forDownload = false,
  }) async {
    final requestedSubtitleIndex = subtitleDisabled ? -1 : subtitleStreamIndex;
    final effectiveStart =
        startTimeTicks ?? item.userData.playbackPositionTicks;
    final commonBody = <String, dynamic>{
      'UserId': session.userId,
      'MediaSourceId': ?mediaSourceId,
      'StartTimeTicks': effectiveStart,
      'MaxStreamingBitrate': maxStreamingBitrate,
      'AudioStreamIndex': audioStreamIndex,
      'SubtitleStreamIndex': requestedSubtitleIndex,
      'EnableDirectPlay': !forceTranscode,
      'EnableDirectStream': !forceTranscode,
      'EnableTranscoding': !forDownload,
      'AllowVideoStreamCopy': true,
      'AllowAudioStreamCopy': true,
      'AutoOpenLiveStream': !forDownload,
    }..removeWhere((_, value) => value == null);

    final fullBody = Map<String, dynamic>.from(commonBody)
      ..['DeviceProfile'] = _androidDeviceProfile(maxStreamingBitrate);
    final minimalBody = <String, dynamic>{
      'UserId': session.userId,
      'MediaSourceId': ?mediaSourceId,
      'StartTimeTicks': effectiveStart,
      'AudioStreamIndex': ?audioStreamIndex,
      'SubtitleStreamIndex': ?requestedSubtitleIndex,
      if (forDownload) ...{
        'EnableTranscoding': false,
        'AutoOpenLiveStream': false,
      },
      if (forceTranscode) ...{
        'EnableDirectPlay': false,
        'EnableDirectStream': false,
        'EnableTranscoding': true,
      },
    };
    final attempts = [fullBody, commonBody, minimalBody];

    for (var index = 0; index < attempts.length; index++) {
      final requestNumber = trace?.nextRequest();
      final watch = Stopwatch()..start();
      void event(String outcome, int? status) => trace?.emit('strm_resolve', {
        'request': requestNumber,
        'group': 'regular',
        'attempt': index + 1,
        'strict': false,
        'outcome': outcome,
        'http': status,
        'elapsedMs': watch.elapsedMilliseconds,
      });
      event('started', null);
      try {
        final response = await _request(
          () => _dio.post<dynamic>(
            '/Items/${item.id}/PlaybackInfo',
            data: attempts[index],
            cancelToken: cancelToken,
            options: timeout == null
                ? null
                : Options(sendTimeout: timeout, receiveTimeout: timeout),
            queryParameters: {
              'UserId': session.userId,
              'StartTimeTicks': effectiveStart,
            },
          ),
        );
        event('succeeded', response.statusCode);
        return PlaybackInfoResult.fromJson(_map(response.data));
      } on EmbyApiException catch (error) {
        event('failed', error.statusCode);
        final hasFallback = index < attempts.length - 1;
        if (!hasFallback || !error.allowsPlaybackInfoFallback) rethrow;
        DiagnosticLog.instance.warning(
          'playback',
          'PlaybackInfo attempt ${index + 1} failed with '
              'HTTP ${error.statusCode}; trying compatibility payload '
              '${index + 2}',
        );
      }
    }
    throw const EmbyApiException('服务器没有返回播放信息');
  }

  Future<void> reportPlaybackStart(
    EmbyItem item,
    PlaybackPlan plan, {
    Duration position = Duration.zero,
    required bool isPaused,
  }) => _report('/Sessions/Playing', item, plan, position, isPaused);

  Future<void> reportPlaybackProgress(
    EmbyItem item,
    PlaybackPlan plan, {
    required Duration position,
    required bool isPaused,
  }) => _report('/Sessions/Playing/Progress', item, plan, position, isPaused);

  Future<void> reportPlaybackStopped(
    EmbyItem item,
    PlaybackPlan plan, {
    required Duration position,
  }) => _report('/Sessions/Playing/Stopped', item, plan, position, true);

  Future<void> reportOfflineProgress({
    required String itemId,
    required String mediaSourceId,
    required int positionTicks,
  }) async {
    await _request(
      () => _dio.post<dynamic>(
        '/Sessions/Playing/Stopped',
        data: {
          'ItemId': itemId,
          'MediaSourceId': mediaSourceId,
          'PlayMethod': PlayMethod.directPlay.serverValue,
          'PositionTicks': positionTicks,
          'IsPaused': true,
          'IsMuted': false,
          'CanSeek': true,
        },
      ),
    );
  }

  Future<void> _report(
    String path,
    EmbyItem item,
    PlaybackPlan plan,
    Duration position,
    bool isPaused,
  ) async {
    await _request(
      () => _dio.post<dynamic>(
        path,
        data: {
          'ItemId': item.id,
          'MediaSourceId': plan.mediaSourceId,
          if (plan.playSessionId != null) 'PlaySessionId': plan.playSessionId,
          'PlayMethod': plan.method.serverValue,
          'PositionTicks': position.inMicroseconds * 10,
          'IsPaused': isPaused,
          'IsMuted': false,
          'CanSeek': true,
          if (plan.audioStreamIndex != null)
            'AudioStreamIndex': plan.audioStreamIndex,
          if (plan.subtitleDisabled)
            'SubtitleStreamIndex': -1
          else if (plan.subtitleStreamIndex != null)
            'SubtitleStreamIndex': plan.subtitleStreamIndex,
        },
      ),
    );
  }

  Future<void> stopActiveEncoding(PlaybackPlan plan) async {
    final playSessionId = plan.playSessionId;
    if (plan.method != PlayMethod.transcode ||
        playSessionId == null ||
        playSessionId.isEmpty) {
      return;
    }
    await _request(
      () => _dio.delete<dynamic>(
        '/Videos/ActiveEncodings',
        queryParameters: {
          'deviceId': session.deviceId,
          'playSessionId': playSessionId,
        },
      ),
    );
  }

  Future<void> closeLiveStream(PlaybackPlan plan) async {
    final liveStreamId = plan.liveStreamId;
    if (liveStreamId == null || liveStreamId.isEmpty) return;
    await _request(
      () => _dio.post<dynamic>(
        '/LiveStreams/Close',
        queryParameters: {'LiveStreamId': liveStreamId},
      ),
    );
  }

  Future<List<EmbyItem>> _getItemPage(
    String path, {
    Map<String, dynamic>? query,
  }) async {
    final response = await _request(
      () => _browseGet(path, queryParameters: query),
    );
    final data = response.data;
    final rawItems = data is List
        ? data
        : (_map(data)['Items'] as List<dynamic>? ?? const []);
    return rawItems
        .whereType<Map>()
        .map((e) => EmbyItem.fromJson(Map<String, dynamic>.from(e)))
        .where((item) => item.id.isNotEmpty)
        .toList();
  }

  Future<Response<dynamic>> _browseGet(
    String path, {
    Map<String, dynamic>? queryParameters,
    Options? options,
    CancelToken? cancelToken,
    bool cachedOnly = false,
    bool trackConnectivity = true,
  }) async {
    final cache = browseCache;
    final eligible =
        cache != null &&
        options?.extra?['skipBrowseCache'] != true &&
        (path.startsWith('/Users/${session.userId}/Items') ||
            path == '/Users/${session.userId}/Views' ||
            path == '/Shows/NextUp' ||
            RegExp(r'^/Items/[^/]+/Similar$').hasMatch(path) ||
            RegExp(r'^/Shows/[^/]+/(Seasons|Episodes)$').hasMatch(path) ||
            [
              '/Genres',
              '/MusicGenres',
              '/Tags',
              '/Studios',
              '/Persons',
              '/Items/Filters',
              '/Items/Filters2',
            ].contains(path));
    if (!eligible) {
      if (cachedOnly) {
        throw const EmbyApiException('此页面或分页尚未缓存，联网后可用');
      }
      return _dio.get<dynamic>(
        path,
        queryParameters: queryParameters,
        options: options,
        cancelToken: cancelToken,
      );
    }
    final key = BrowseCacheRepository.requestKey(path, queryParameters);
    final generation = cache.generation(scope);
    final request = browseState.beginRequest();
    _browseRequestVersions[key] = request;
    bool isCurrent() => !_disposed && _browseRequestVersions[key] == request;
    BrowseSnapshot? snapshot;
    try {
      snapshot = await cache.load(scope, key);
      final fields = queryParameters?['Fields'];
      if (snapshot == null &&
          fields is String &&
          fields.split(',').contains('PartCount')) {
        final previousFields = fields
            .split(',')
            .where((field) => field != 'PartCount')
            .join(',');
        snapshot = await cache.load(
          scope,
          BrowseCacheRepository.requestKey(path, {
            ...?queryParameters,
            'Fields': previousFields,
          }),
        );
      }
      if (snapshot != null && !_validBrowseData(snapshot.data, path)) {
        snapshot = null;
      }
    } catch (_) {
      if (isCurrent()) browseState.storageFailed();
    }
    if (_disposed) throw StateError('Server session is closed');
    try {
      if (cachedOnly) {
        if (snapshot == null ||
            browseState.authenticationRequired ||
            cache.generation(scope) != generation) {
          throw const EmbyApiException('此页面或分页尚未缓存，联网后可用');
        }
        return Response(
          data: snapshot.data,
          requestOptions: RequestOptions(path: path),
          statusCode: 200,
          extra: {'offlineSnapshot': true},
        );
      }
      final pendingResponse = _dio.get<dynamic>(
        path,
        queryParameters: queryParameters,
        cancelToken: cancelToken,
        options: snapshot == null
            ? options
            : (options ?? Options()).copyWith(
                receiveTimeout: const Duration(seconds: 3),
                sendTimeout: const Duration(seconds: 3),
              ),
      );
      final response = snapshot == null
          ? await pendingResponse
          : await pendingResponse.timeout(
              const Duration(seconds: 4),
              onTimeout: () => throw DioException(
                requestOptions: RequestOptions(path: path),
                type: DioExceptionType.connectionTimeout,
              ),
            );
      if (_disposed) throw StateError('Server session is closed');
      if (!_validBrowseData(response.data, path)) {
        if (snapshot != null &&
            !browseState.authenticationRequired &&
            cache.generation(scope) == generation) {
          if (isCurrent() && trackConnectivity) {
            browseState.cached(
              key,
              snapshot,
              disconnected: false,
              request: request,
            );
          }
          return Response(
            data: snapshot.data,
            requestOptions: response.requestOptions,
            statusCode: 200,
            extra: {'offlineSnapshot': true},
          );
        }
        throw const EmbyApiException('服务器返回了无效的浏览数据');
      }
      if (!isCurrent()) return response;
      if (trackConnectivity) browseState.online(key, request: request);
      try {
        await cache.save(
          scope,
          key,
          response.data,
          expectedGeneration: generation,
          isActive: isCurrent,
        );
        if (isCurrent()) browseState.storageRecovered();
      } catch (_) {
        if (isCurrent()) browseState.storageFailed();
      }
      return response;
    } on DioException catch (error) {
      if (_disposed || error.type == DioExceptionType.cancel) rethrow;
      final status = error.response?.statusCode;
      if (status == 401 || status == 403) {
        browseState.authFailed();
        rethrow;
      }
      final network =
          error.type == DioExceptionType.connectionError ||
          error.type == DioExceptionType.connectionTimeout ||
          error.type == DioExceptionType.receiveTimeout ||
          error.type == DioExceptionType.sendTimeout ||
          (error.type == DioExceptionType.unknown &&
              (error.error is SocketException || error.error is HttpException));
      if ((!network && (status == null || status < 500)) ||
          browseState.authenticationRequired) {
        rethrow;
      }
      // Clear/account removal invalidates already-read fallback data too.
      if (cache.generation(scope) != generation) snapshot = null;
      if (isCurrent() && trackConnectivity) {
        browseState.cached(
          key,
          snapshot,
          disconnected: network,
          request: request,
        );
      }
      if (snapshot == null) {
        throw const EmbyApiException('此页面或分页尚未缓存，联网后可用');
      }
      return Response(
        data: snapshot.data,
        requestOptions: error.requestOptions,
        statusCode: 200,
        extra: {'offlineSnapshot': true},
      );
    } finally {
      if (_browseRequestVersions[key] == request) {
        _browseRequestVersions.remove(key);
      }
    }
  }

  static bool _validBrowseData(dynamic data, String path) {
    bool hasId(dynamic item) =>
        item is Map &&
        item['Id'] is String &&
        (item['Id'] as String).isNotEmpty;
    if (data is List) {
      return data.every(hasId);
    }
    if (data is! Map) return false;
    if (path.startsWith('/Items/Filters')) {
      return data.containsKey('Genres') || data.containsKey('Tags');
    }
    if (data['Items'] is List) {
      return (data['Items'] as List).every(hasId);
    }
    return hasId(data) &&
        data['Id'] == Uri.decodeComponent(path.split('/').last);
  }

  Future<Response<dynamic>> _request(
    Future<Response<dynamic>> Function() action,
  ) async {
    try {
      return await action();
    } on DioException catch (error, stack) {
      DiagnosticLog.instance.error(
        'network',
        '${error.requestOptions.method} ${error.requestOptions.uri} '
            'failed with HTTP ${error.response?.statusCode ?? 'none'}',
        error: error,
        stackTrace: stack,
      );
      final friendly = _friendlyError(error);
      if (friendly.isAuthenticationFailure) browseState.authFailed();
      if (!_disposed &&
          friendly.isAuthenticationFailure &&
          _onSessionExpired != null) {
        unawaited(Future<void>.sync(_onSessionExpired));
      }
      throw friendly;
    }
  }

  PlaybackMediaSource _bestSource(
    List<PlaybackMediaSource> sources, {
    bool forceTranscode = false,
  }) {
    if (forceTranscode) {
      for (final source in sources) {
        if (source.supportsTranscoding && source.transcodingUrl != null) {
          return source;
        }
      }
      return sources.first;
    }
    for (final source in sources) {
      if (source.supportsDirectPlay) return source;
    }
    for (final source in sources) {
      if (source.supportsDirectStream && source.directStreamUrl != null) {
        return source;
      }
    }
    for (final source in sources) {
      if (_isStrmSource(source)) return source;
    }
    for (final source in sources) {
      if (source.supportsTranscoding && source.transcodingUrl != null) {
        return source;
      }
    }
    return sources.first;
  }

  bool _isStrmSource(PlaybackMediaSource source) =>
      source.container?.toLowerCase() == 'strm';

  bool _usesServerAuthentication(Uri uri) {
    if (!uri.hasAuthority) return false;
    final server = Uri.parse(session.serverUrl);
    return uri.scheme.toLowerCase() == server.scheme.toLowerCase() &&
        uri.host.toLowerCase() == server.host.toLowerCase() &&
        uri.port == server.port;
  }

  static Uri _fullHlsTimeline(Uri uri) {
    if (!uri.path.toLowerCase().endsWith('.m3u8')) return uri;
    final query = Map.of(uri.queryParameters);
    final starts = query.keys
        .where((key) => key.toLowerCase() == 'starttimeticks')
        .toList();
    if (!starts.any((key) => (int.tryParse(query[key] ?? '') ?? 0) > 0)) {
      return uri;
    }
    // MPV seeks in physical-file coordinates. Use the full VOD manifest so
    // its local seek, duration and reports share the same origin.
    for (final key in starts) {
      query.remove(key);
    }
    query['StartTimeTicks'] = '0';
    return uri.replace(queryParameters: query);
  }

  Uri _streamUri(
    String rawUrl, {
    int? audioStreamIndex,
    int? subtitleStreamIndex,
  }) {
    late Uri uri;
    if (rawUrl.startsWith('http://') || rawUrl.startsWith('https://')) {
      uri = Uri.parse(rawUrl);
    } else {
      final prefix = rawUrl.startsWith('/') ? '' : '/';
      uri = Uri.parse('${session.serverUrl}$prefix$rawUrl');
    }

    final parameters = <String, String>{};
    for (final entry in uri.queryParametersAll.entries) {
      final key = entry.key.toLowerCase();
      if (key == 'api_key' ||
          key == 'x-emby-token' ||
          key == 'audiostreamindex' ||
          key == 'subtitlestreamindex') {
        continue;
      }
      if (entry.value.isNotEmpty) parameters[entry.key] = entry.value.last;
    }
    if (audioStreamIndex != null) {
      parameters['AudioStreamIndex'] = audioStreamIndex.toString();
    }
    if (subtitleStreamIndex != null) {
      parameters['SubtitleStreamIndex'] = subtitleStreamIndex.toString();
    }
    return uri.replace(queryParameters: parameters);
  }

  void _logPlaybackDecision({
    required PlayMethod method,
    required bool usesServerAuthentication,
  }) {
    DiagnosticLog.instance.info(
      'playback',
      'event=playback_plan_selected method=${method.serverValue} '
          'usesServerAuthentication=$usesServerAuthentication',
    );
  }

  static Map<String, dynamic> _androidDeviceProfile(
    int maxStreamingBitrate,
  ) => {
    'Name': 'Flutter libmpv',
    'MaxStreamingBitrate': maxStreamingBitrate,
    'MaxStaticBitrate': maxStreamingBitrate,
    'MusicStreamingTranscodingBitrate': 384000,
    'DirectPlayProfiles': [
      {
        'Container': 'mp4,mkv,webm,mov,m4v,ts,mpegts,m2ts',
        'Type': 'Video',
        'VideoCodec': 'h264,hevc,vp8,vp9,av1,mpeg2video,mpeg4',
        'AudioCodec': 'aac,ac3,eac3,mp3,opus,vorbis,flac,alac,dts,pcm_s16le',
      },
      {'Container': 'mp3,aac,m4a,flac,ogg,opus,wav,wma,ape', 'Type': 'Audio'},
    ],
    'TranscodingProfiles': [
      {
        'Container': 'ts',
        'Type': 'Video',
        'VideoCodec': 'h264',
        'AudioCodec': 'aac',
        'Protocol': 'hls',
        'Context': 'Streaming',
        'MaxAudioChannels': '2',
        'MinSegments': 1,
        'BreakOnNonKeyFrames': true,
      },
    ],
    'CodecProfiles': [
      {
        'Type': 'Video',
        'Codec': 'h264',
        'Conditions': [
          {
            'Condition': 'LessThanEqual',
            'Property': 'VideoLevel',
            'Value': '52',
            'IsRequired': false,
          },
          {
            'Condition': 'LessThanEqual',
            'Property': 'Width',
            'Value': '4096',
            'IsRequired': true,
          },
          {
            'Condition': 'LessThanEqual',
            'Property': 'Height',
            'Value': '2160',
            'IsRequired': true,
          },
        ],
      },
      {
        'Type': 'Video',
        'Codec': 'hevc',
        'Conditions': [
          {
            'Condition': 'LessThanEqual',
            'Property': 'VideoLevel',
            'Value': '153',
            'IsRequired': false,
          },
          {
            'Condition': 'LessThanEqual',
            'Property': 'Width',
            'Value': '4096',
            'IsRequired': true,
          },
          {
            'Condition': 'LessThanEqual',
            'Property': 'Height',
            'Value': '2160',
            'IsRequired': true,
          },
        ],
      },
      {
        'Type': 'VideoAudio',
        'Conditions': [
          {
            'Condition': 'LessThanEqual',
            'Property': 'AudioChannels',
            'Value': '8',
            'IsRequired': true,
          },
        ],
      },
    ],
    'SubtitleProfiles': [
      {'Format': 'srt', 'Method': 'External'},
      {'Format': 'ass', 'Method': 'External'},
      {'Format': 'ssa', 'Method': 'External'},
      {'Format': 'vtt', 'Method': 'External'},
      {'Format': 'sub', 'Method': 'Embed'},
      {'Format': 'pgs', 'Method': 'Embed'},
    ],
  };

  static EmbyApiException _friendlyError(
    DioException error, {
    bool duringLogin = false,
    String? serverUrl,
  }) {
    final status = error.response?.statusCode;
    if (status == 401 || status == 403) {
      return EmbyApiException(
        duringLogin ? '用户名或密码错误，或账号没有登录权限' : '登录已失效，请重新登录',
        statusCode: status,
      );
    }
    if (status != null) {
      final serverMessage = _serverErrorMessage(error.response?.data);
      return EmbyApiException(
        serverMessage ?? '服务器请求失败（HTTP $status）',
        statusCode: status,
      );
    }
    final isConnectionFailure = switch (error.type) {
      DioExceptionType.connectionError ||
      DioExceptionType.connectionTimeout ||
      DioExceptionType.sendTimeout ||
      DioExceptionType.receiveTimeout => true,
      DioExceptionType.unknown => error.error is SocketException,
      _ => false,
    };
    return switch (error.type) {
      DioExceptionType.connectionTimeout ||
      DioExceptionType.sendTimeout ||
      DioExceptionType.receiveTimeout => EmbyApiException(
        '连接服务器超时，请检查地址和网络',
        serverUrl: serverUrl,
        isConnectionFailure: true,
      ),
      DioExceptionType.badCertificate => const EmbyApiException(
        '服务器 HTTPS 证书无效',
      ),
      _ => EmbyApiException(
        '无法连接 Emby 服务器，请检查地址和网络',
        serverUrl: serverUrl,
        isConnectionFailure: isConnectionFailure,
      ),
    };
  }

  static String? _serverErrorMessage(dynamic data) {
    if (data is Map) {
      final message = data['Message'] ?? data['message'] ?? data['Error'];
      if (message != null && message.toString().isNotEmpty) {
        return message.toString();
      }
    }
    if (data is String && data.isNotEmpty && data.length < 160) return data;
    return null;
  }

  static Map<String, dynamic> _map(dynamic value) {
    if (value is Map<String, dynamic>) return value;
    if (value is Map) return Map<String, dynamic>.from(value);
    return const {};
  }
}
