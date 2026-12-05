import 'package:dio/dio.dart';
import 'package:emby_my_client/data/emby_api.dart';
import 'package:emby_my_client/images/emby_image_request.dart';
import 'package:emby_my_client/models/emby_models.dart';
import 'package:emby_my_client/playback/cache/playback_cache_storage.dart';
import 'package:emby_my_client/playback/cache/playback_cache_storage_scope.dart';
import 'package:emby_my_client/playback/playback_settings_repository.dart';
import 'package:emby_my_client/playback/playback_settings_scope.dart';
import 'package:emby_my_client/ui/home_screen.dart';
import 'package:emby_my_client/ui/photos/photo_viewer_screen.dart';
import 'package:emby_my_client/ui/player_playback_backend.dart';
import 'package:emby_my_client/ui/player_screen.dart';
import 'package:emby_my_client/ui/widgets/media_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'shared_preferences_async_test_backend.dart';
import 'support/route_playback_engine.dart';

void main() {
  test(
    'home loads latest items per library and isolates shelf failures',
    () async {
      final requests = <RequestOptions>[];
      final api = _api((options, handler) {
        requests.add(options);
        if (options.path.endsWith('/Views')) {
          handler.resolve(_response(options, data: _views));
          return;
        }
        if (options.path.endsWith('/Items/Resume')) {
          handler.resolve(
            _response(
              options,
              data: {
                'Items': [_resumeItem],
              },
            ),
          );
          return;
        }
        if (options.path.endsWith('/Items/Latest')) {
          if (options.queryParameters['ParentId'] == 'library-2') {
            handler.reject(
              DioException(
                requestOptions: options,
                response: Response<dynamic>(
                  requestOptions: options,
                  statusCode: 500,
                ),
                type: DioExceptionType.badResponse,
              ),
            );
            return;
          }
          handler.resolve(
            _response(
              options,
              data: {
                'Items': [_latestItem],
              },
            ),
          );
          return;
        }
        handler.resolve(_response(options, data: {'Items': const []}));
      });

      final home = await api.getHome();

      expect(home.views, hasLength(2));
      expect(home.resume.single.id, 'resume-1');
      expect(home.latestSections, hasLength(1));
      expect(home.latestSections.single.library.id, 'library-1');
      expect(home.latestSections.single.items.single.id, 'latest-1');

      final latestRequests = requests
          .where((request) => request.path.endsWith('/Items/Latest'))
          .toList();
      expect(latestRequests, hasLength(2));
      expect(
        latestRequests.map((request) => request.queryParameters['ParentId']),
        containsAll(['library-1', 'library-2']),
      );
      expect(latestRequests.first.queryParameters['Limit'], 18);
      expect(latestRequests.first.queryParameters['EnableImages'], true);
      expect(
        latestRequests.first.queryParameters['IncludeItemTypes'],
        'Movie,Series,Episode,Video,Photo',
      );
    },
  );

  testWidgets('home renders responsive media shelves in reference order', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    final api = _api((options, handler) {
      if (options.path.endsWith('/Views')) {
        handler.resolve(_response(options, data: [_views.first]));
        return;
      }
      if (options.path.endsWith('/Items/Resume')) {
        handler.resolve(
          _response(
            options,
            data: {
              'Items': [_resumeItem],
            },
          ),
        );
        return;
      }
      if (options.path.endsWith('/Items/Latest')) {
        handler.resolve(
          _response(
            options,
            data: {
              'Items': [_latestItem],
            },
          ),
        );
        return;
      }
      handler.resolve(_response(options, data: {'Items': const []}));
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(body: HomeScreen(api: api)),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('我的媒体'), findsOneWidget);
    expect(find.text('继续观看'), findsOneWidget);
    expect(find.text('最新华语剧'), findsOneWidget);
    expect(find.byType(MediaLandscapeCard), findsOneWidget);
    expect(find.byType(MediaPosterCard), findsOneWidget);
    expect(find.text('12'), findsOneWidget);

    final libraryTop = tester.getTopLeft(find.text('我的媒体')).dy;
    final resumeTop = tester.getTopLeft(find.text('继续观看')).dy;
    final latestTop = tester.getTopLeft(find.text('最新华语剧')).dy;
    expect(libraryTop, lessThan(resumeTop));
    expect(resumeTop, lessThan(latestTop));
    expect(tester.takeException(), isNull);
  });

  testWidgets('slow and missing Next Up leaves the base shelves usable', (
    tester,
  ) async {
    RequestOptions? pendingOptions;
    RequestInterceptorHandler? pendingHandler;
    RequestOptions? nextUpOptions;
    RequestInterceptorHandler? nextUpHandler;
    final api = _api((options, handler) {
      if (options.path.endsWith('/Views')) {
        handler.resolve(_response(options, data: [_views.first]));
        return;
      }
      if (options.path.endsWith('/Items/Resume')) {
        handler.resolve(
          _response(
            options,
            data: {
              'Items': [_resumeItem],
            },
          ),
        );
        return;
      }
      if (options.path.endsWith('/Items/Latest')) {
        pendingOptions = options;
        pendingHandler = handler;
        return;
      }
      if (options.path == '/Shows/NextUp') {
        nextUpOptions = options;
        nextUpHandler = handler;
        return;
      }
      handler.resolve(_response(options, data: {'Items': const []}));
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(body: HomeScreen(api: api)),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('我的媒体'), findsOneWidget);
    expect(find.text('继续观看'), findsOneWidget);
    expect(find.text('最新华语剧'), findsNothing);
    expect(pendingHandler, isNotNull);
    expect(nextUpOptions?.queryParameters['UserId'], _session.userId);
    expect(nextUpOptions?.queryParameters['Limit'], 20);
    expect(find.text('接下来观看'), findsNothing);

    pendingHandler!.resolve(
      _response(
        pendingOptions!,
        data: {
          'Items': [_latestItem],
        },
      ),
    );
    nextUpHandler!.reject(
      DioException.badResponse(
        statusCode: 404,
        requestOptions: nextUpOptions!,
        response: Response<dynamic>(
          requestOptions: nextUpOptions!,
          statusCode: 404,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('最新华语剧'), findsOneWidget);
    expect(find.text('继续观看'), findsOneWidget);
    expect(find.text('接下来观看'), findsNothing);
    expect(api.browseState.offline, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('home latest photo opens the photo viewer', (tester) async {
    final api = _api((options, handler) {
      if (options.path.endsWith('/Views')) {
        handler.resolve(
          _response(
            options,
            data: [
              {
                'Id': 'mixed-1',
                'Name': '家庭内容',
                'Type': 'CollectionFolder',
                'CollectionType': 'homevideos',
                'ImageTags': const <String, String>{},
                'UserData': const <String, dynamic>{},
              },
            ],
          ),
        );
        return;
      }
      if (options.path.endsWith('/Items/Resume')) {
        handler.resolve(_response(options, data: {'Items': const []}));
        return;
      }
      if (options.path.endsWith('/Items/Latest')) {
        handler.resolve(
          _response(
            options,
            data: {
              'Items': [
                {
                  'Id': 'photo-1',
                  'Name': '最新图片',
                  'Type': 'Photo',
                  'ImageTags': const <String, String>{},
                  'UserData': const <String, dynamic>{},
                },
              ],
            },
          ),
        );
        return;
      }
      handler.resolve(_response(options, data: {'Items': const []}));
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(body: HomeScreen(api: api)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('最新图片'));
    await tester.pumpAndSettle();

    expect(find.byType(PhotoViewerScreen), findsOneWidget);
  });

  testWidgets('spotlight keeps artwork proportions and excludes photos', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1024, 768);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final api = _api((options, handler) {
      final Object response;
      if (options.path.endsWith('/Views')) {
        response = [_views.first];
      } else if (options.path.endsWith('/Items/Resume')) {
        response = {
          'Items': [_resumeItem],
        };
      } else if (options.path.endsWith('/Items/Latest')) {
        response = [
          for (var index = 0; index < 6; index++)
            {
              'Id': 'photo-$index',
              'Name': '普通照片 $index',
              'Type': 'Photo',
              'ImageTags': {'Primary': 'photo-tag-$index'},
            },
          {
            'Id': 'featured-movie',
            'Name': '精选电影',
            'Type': 'Movie',
            'BackdropImageTags': ['backdrop-tag'],
          },
          {
            'Id': 'featured-video',
            'Name': '精选视频',
            'Type': 'Video',
            'ImageTags': {'Primary': 'video-tag'},
          },
        ];
      } else {
        response = {'Items': const []};
      }
      handler.resolve(_response(options, data: response));
    }, withArtwork: false);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          appBar: AppBar(title: const Text('首页')),
          body: HomeScreen(api: api),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final spotlight = find.byKey(const ValueKey('home-spotlight'));
    final artwork = find
        .descendant(
          of: spotlight,
          matching: find.byKey(const ValueKey('home-spotlight-artwork')),
        )
        .hitTestable();
    final movie = find.descendant(of: spotlight, matching: find.text('精选电影'));
    expect(movie.hitTestable(), findsOneWidget);
    expect(
      find.descendant(of: spotlight, matching: find.text('普通照片 0')),
      findsNothing,
    );
    expect(artwork, findsOneWidget);
    final image = tester.widget<EmbyImage>(artwork);
    expect(image.fit, BoxFit.contain);
    expect(image.preserveDecodeAspectRatio, isTrue);
    expect(tester.getRect(movie).right, lessThan(tester.getRect(artwork).left));
    expect(tester.getSize(spotlight).height, inInclusiveRange(176, 184));
    expect(tester.getSize(artwork).height, greaterThanOrEqualTo(130));

    final resume = find.byWidgetPredicate(
      (widget) => widget is MediaLandscapeCard && widget.item.id == 'resume-1',
    );
    expect(tester.getRect(resume).bottom, lessThanOrEqualTo(768));

    await tester.tap(find.byTooltip('下一项精选'));
    await tester.pumpAndSettle();
    final video = find.descendant(of: spotlight, matching: find.text('精选视频'));
    expect(video.hitTestable(), findsOneWidget);

    tester.view.physicalSize = const Size(390, 844);
    await tester.pumpAndSettle();
    expect(video.hitTestable(), findsOneWidget);
    expect(tester.getRect(artwork).bottom, lessThan(tester.getRect(video).top));
    expect(find.byTooltip('下一项精选'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  for (final type in ['Movie', 'Episode']) {
    testWidgets('spotlight plays a regular $type directly', (tester) async {
      tester.view.physicalSize = const Size(1024, 768);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final preferences = SharedPreferencesAsyncTestBackend.install();
      addTearDown(preferences.restore);
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final messenger = tester.binding.defaultBinaryMessenger;
      for (final channel in [
        SystemChannels.platform,
        const MethodChannel('emby_my_client/picture_in_picture'),
      ]) {
        messenger.setMockMethodCallHandler(channel, (_) async => null);
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      }

      const id = 'spotlight-item';
      Map<String, dynamic> source(String id) => {
        'Id': 'source-$id',
        'ItemId': id,
        'Path': '/fixture/$id.webm',
        'Protocol': 'File',
        'Container': 'webm',
        'SupportsDirectPlay': true,
        'SupportsDirectStream': true,
        'DirectStreamUrl': '/Videos/$id/stream.webm',
        'RunTimeTicks': 24000000000,
      };
      Map<String, dynamic> entry(String id) => {
        'Id': id,
        'Name': id,
        'Type': type,
        'PartCount': 1,
        'BackdropImageTags': ['backdrop-$id'],
        'RunTimeTicks': 24000000000,
        'MediaSources': [source(id)],
      };
      final requests = <String>[];
      final api = _api((options, handler) {
        final path = options.path;
        final isItemPath = path.contains('/Items/$id');
        final Object response;
        if (path.endsWith('/Views')) {
          response = [_views.first];
        } else if (path.endsWith('/Items/Latest')) {
          response = [entry(id)];
        } else if (isItemPath && path.endsWith('/PlaybackInfo')) {
          requests.add(id);
          response = {
            'PlaySessionId': 'session-$id',
            'MediaSources': [source(id)],
          };
        } else if (isItemPath) {
          response = entry(id);
        } else {
          response = {'Items': const []};
        }
        handler.resolve(_response(options, data: response));
      }, withArtwork: false);
      final engines = <RoutePlaybackEngine>[];
      final settings = PlaybackSettingsRepository();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 4));
        final disposeApi = api.dispose();
        final disposeSettings = settings.dispose();
        await tester.pump();
        await Future.wait([disposeApi, disposeSettings]);
      });
      await tester.pumpWidget(
        PlayerPlaybackBackendScope(
          create: () {
            final engine = RoutePlaybackEngine();
            engines.add(engine);
            return PlayerPlaybackBackend(
              engine: engine,
              buildVideo: (_) => const ColoredBox(color: Colors.black),
            );
          },
          child: PlaybackSettingsRepositoryScope(
            repository: settings,
            child: PlaybackCacheStorageScope(
              storage: PlatformPlaybackCacheStorage(),
              child: MaterialApp(
                home: Scaffold(body: HomeScreen(api: api)),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final action = find.byKey(const ValueKey('home-spotlight-primary'));
      await tester.tap(action);
      for (var frame = 0; frame < 40 && requests.lastOrNull != id; frame++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      for (
        var frame = 0;
        frame < 40 && engines.lastOrNull?.openedUri == null;
        frame++
      ) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(
        tester.widget<PlayerScreen>(find.byType(PlayerScreen)).item.id,
        id,
      );
      expect(engines.last.openedUri!.path, contains('/Videos/$id/'));
      expect(requests, [id]);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('player-back')).hitTestable());
      for (
        var frame = 0;
        frame < 80 && find.byType(PlayerScreen).evaluate().isNotEmpty;
        frame++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.byType(PlayerScreen), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  }

  testWidgets('returning from a home photo preserves position without reload', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (_) async => null,
    );
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    final views = [
      for (var index = 0; index < 6; index++)
        {
          'Id': 'mixed-$index',
          'Name': '家庭内容 $index',
          'Type': 'CollectionFolder',
          'CollectionType': 'homevideos',
          'ImageTags': const <String, String>{},
          'UserData': const <String, dynamic>{},
        },
    ];
    var viewsRequests = 0;
    var resumeRequests = 0;
    var latestRequests = 0;
    final api = _api((options, handler) {
      if (options.path.endsWith('/Views')) {
        viewsRequests++;
        handler.resolve(_response(options, data: views));
        return;
      }
      if (options.path.endsWith('/Items/Resume')) {
        resumeRequests++;
        handler.resolve(_response(options, data: {'Items': const []}));
        return;
      }
      if (options.path.endsWith('/Items/Latest')) {
        latestRequests++;
        final libraryId = options.queryParameters['ParentId'] as String;
        final index = int.parse(libraryId.split('-').last);
        handler.resolve(
          _response(
            options,
            data: {
              'Items': [
                {
                  'Id': 'photo-$index',
                  'Name': '图片 $index',
                  'Type': 'Photo',
                  'ImageTags': const <String, String>{},
                  'UserData': const <String, dynamic>{},
                },
              ],
            },
          ),
        );
        return;
      }
      handler.resolve(_response(options, data: {'Items': const []}));
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(body: HomeScreen(api: api)),
      ),
    );
    await tester.pumpAndSettle();

    final verticalScrollable = find.byWidgetPredicate(
      (widget) =>
          widget is Scrollable && widget.axisDirection == AxisDirection.down,
    );
    await tester.scrollUntilVisible(
      find.text('图片 5'),
      500,
      scrollable: verticalScrollable,
    );
    await tester.pumpAndSettle();
    final before = tester
        .state<ScrollableState>(verticalScrollable)
        .position
        .pixels;
    final requestCounts = (viewsRequests, resumeRequests, latestRequests);

    await tester.tap(find.text('图片 5'));
    await tester.pumpAndSettle();
    expect(find.byType(PhotoViewerScreen), findsOneWidget);
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();

    final after = tester
        .state<ScrollableState>(verticalScrollable)
        .position
        .pixels;
    expect(after, before);
    expect((viewsRequests, resumeRequests, latestRequests), requestCounts);
    expect(tester.takeException(), isNull);
  });
}

EmbyApi _api(
  void Function(RequestOptions options, RequestInterceptorHandler handler)
  onRequest, {
  bool withArtwork = true,
}) {
  final dio = Dio();
  dio.interceptors.add(InterceptorsWrapper(onRequest: onRequest));
  return withArtwork ? EmbyApi(_session, dio: dio) : _NoArtworkApi(dio);
}

class _NoArtworkApi extends EmbyApi {
  _NoArtworkApi(Dio dio) : super(_session, dio: dio);

  @override
  EmbyImageRequest? imageRequest(
    EmbyItem item, {
    String type = 'Primary',
    int maxWidth = 600,
    int? maxHeight,
    int quality = 90,
  }) => null;
}

Response<dynamic> _response(RequestOptions options, {required dynamic data}) =>
    Response<dynamic>(requestOptions: options, statusCode: 200, data: data);

const _views = [
  {
    'Id': 'library-1',
    'Name': '华语剧',
    'Type': 'CollectionFolder',
    'CollectionType': 'tvshows',
    'ImageTags': <String, String>{},
    'UserData': <String, dynamic>{},
  },
  {
    'Id': 'library-2',
    'Name': '韩剧',
    'Type': 'CollectionFolder',
    'CollectionType': 'tvshows',
    'ImageTags': <String, String>{},
    'UserData': <String, dynamic>{},
  },
];

const _resumeItem = {
  'Id': 'resume-1',
  'Name': '继续观看示例',
  'Type': 'Episode',
  'MediaType': 'Video',
  'SeriesName': '示例剧集',
  'ParentIndexNumber': 1,
  'IndexNumber': 2,
  'PrimaryImageAspectRatio': 1.777,
  'ImageTags': <String, String>{},
  'UserData': <String, dynamic>{'PlayedPercentage': 42},
};

const _latestItem = {
  'Id': 'latest-1',
  'Name': '这是一个用于验证两行布局不会在放大字体下溢出的很长媒体标题',
  'Type': 'Series',
  'ProductionYear': 2026,
  'PrimaryImageAspectRatio': 0.666,
  'ImageTags': <String, String>{},
  'UserData': <String, dynamic>{'UnplayedItemCount': 12},
};

const _session = EmbySession(
  serverUrl: 'https://emby.example.test',
  serverName: 'Test Emby',
  serverId: 'server-1',
  userId: 'user-1',
  username: 'tester',
  accessToken: 'access-token',
  deviceId: 'device-1',
);
