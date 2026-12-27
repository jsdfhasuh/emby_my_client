import 'dart:async';

import 'package:dio/dio.dart';
import 'package:emby_my_client/core/diagnostic_log.dart';
import 'package:emby_my_client/data/emby_api.dart';
import 'package:emby_my_client/models/emby_models.dart';
import 'package:emby_my_client/playback/cache/playback_cache_storage.dart';
import 'package:emby_my_client/playback/cache/playback_cache_storage_scope.dart';
import 'package:emby_my_client/playback/multipart_media.dart';
import 'package:emby_my_client/playback/playback_session_reporter.dart';
import 'package:emby_my_client/playback/playback_settings_repository.dart';
import 'package:emby_my_client/playback/playback_settings_scope.dart';
import 'package:emby_my_client/playback/strm_direct_play_policy.dart';
import 'package:emby_my_client/ui/home_screen.dart';
import 'package:emby_my_client/ui/item_detail_screen.dart';
import 'package:emby_my_client/ui/media_playback_launcher.dart';
import 'package:emby_my_client/ui/player_playback_backend.dart';
import 'package:emby_my_client/ui/player_screen.dart';
import 'package:emby_my_client/ui/widgets/multipart_options.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'shared_preferences_async_test_backend.dart';
import 'support/route_playback_engine.dart';

void main() {
  testWidgets('home spotlight starts B at zero while multipart state hangs', (
    tester,
  ) async {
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
    final fixture = _MultipartFixture(container: 'webm');
    final engines = <RoutePlaybackEngine>[];
    final negotiations = <RequestOptions>[];
    final states = <(RequestOptions, RequestInterceptorHandler)>[];
    final api = _api((options, handler) {
      final path = options.path;
      if (path == '/Users/user-1/Items' &&
          options.queryParameters.containsKey('Ids')) {
        states.add((options, handler));
        return;
      }
      if (path.endsWith('/PlaybackInfo')) negotiations.add(options);
      final Object data = switch (path) {
        '/Users/user-1/Views' => [
          {
            'Id': 'library',
            'Name': '电影库',
            'CollectionType': 'movies',
            'Type': 'CollectionFolder',
          },
        ],
        '/Users/user-1/Items/Latest' => [
          {
            ...fixture.detail('A'),
            'BackdropImageTags': [''],
          },
        ],
        _ => fixture.response(path),
      };
      handler.resolve(_response(options, data));
    });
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
    await tester.tap(find.byKey(const ValueKey('home-spotlight-primary')));
    await _settleFixture(
      tester,
      () => states.length == 1 && _part('B').evaluate().isNotEmpty,
    );
    expect(find.text('正在获取观看状态…'), findsOneWidget);
    expect(find.text('40:00'), findsNWidgets(3));
    await tester.pumpAndSettle();
    await tester.ensureVisible(_part('B'));
    await tester.tap(_part('B'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('从第 2 段播放'));
    await _settleFixture(tester, () => engines.firstOrNull?.openedUri != null);
    expect(engines.single.openedUri!.path, contains('/Videos/B/'));
    expect(negotiations.single.path, '/Items/B/PlaybackInfo');
    expect((negotiations.single.data as Map)['StartTimeTicks'], 0);
    void completeStatus(int query, Object data) {
      final (request, handler) = states[query];
      handler.resolve(_response(request, data));
    }

    completeStatus(0, _sharedMultipartStatus(fixture));
    await tester.pumpAndSettle();
    expect(negotiations, hasLength(1));
    expect(find.byType(MultipartOptions), findsNothing);

    Future<void> openDrawer(int expectedQueries) async {
      final partButton = find
          .widgetWithText(TextButton, 'Part $expectedQueries/3')
          .hitTestable();
      if (partButton.evaluate().isEmpty) {
        await tester.tapAt(
          tester.getTopLeft(find.byKey(const ValueKey('player-video'))) +
              const Offset(30, 140),
        );
        await tester.pump(const Duration(milliseconds: 500));
      }
      await tester.tap(partButton);
      await _settleFixture(
        tester,
        () =>
            states.length == expectedQueries &&
            find.byType(MultipartOptions).evaluate().isNotEmpty,
        describe: () =>
            'status requests ${states.length}; '
            'panel ${find.byType(MultipartOptions).evaluate().length}; '
            'session ${api.isSessionActive}; offline ${api.browseState.offline}',
      );
      await tester.pumpAndSettle();
      expect(states, hasLength(expectedQueries));
      expect(find.text('正在获取观看状态…'), findsOneWidget);
    }

    await openDrawer(2);
    Finder playingLabel(String part) =>
        find.descendant(of: _part(part), matching: find.text('正在播放 · 0:00'));
    expect(playingLabel('B'), findsOneWidget);
    await engines.single.pause();
    await tester.pump();
    expect(playingLabel('B'), findsNothing);
    await engines.single.play();
    await tester.pump();
    expect(playingLabel('B'), findsOneWidget);
    await Scrollable.ensureVisible(tester.element(_part('C')), alignment: .5);
    await tester.pump();
    await tester.tap(_part('C').hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(find.text('从第 3 段播放'));
    await _settleFixture(
      tester,
      () => engines.length == 2 && engines.last.openedUri != null,
    );
    expect(engines.last.openedUri!.path, contains('/Videos/C/'));
    await tester.pumpAndSettle();
    await openDrawer(3);
    completeStatus(1, _sharedMultipartStatus(fixture));
    await tester.pumpAndSettle();
    expect(find.text('当前服务器未按分段独立区分观看状态'), findsNothing);
    expect(playingLabel('C'), findsOneWidget);
    completeStatus(2, _independentMultipartStatus(fixture));
    await _settleFixture(tester, () => find.text('已播放').evaluate().isNotEmpty);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await _settleFixture(
      tester,
      () => find.byType(PlayerScreen).evaluate().isEmpty,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 4));
  });

  testWidgets('late C resume preserves the B selection and queue draft', (
    tester,
  ) async {
    final preferences = SharedPreferencesAsyncTestBackend.install();
    addTearDown(preferences.restore);
    final fixture = _MultipartFixture();
    late RequestInterceptorHandler pending;
    late RequestOptions statusRequest;
    final api = _api((options, handler) {
      if (options.queryParameters.containsKey('Ids')) {
        pending = handler;
        statusRequest = options;
        return;
      }
      handler.resolve(_response(options, fixture.response(options.path)));
    });
    addTearDown(api.dispose);
    final root = EmbyItem.fromJson(fixture.detail('A'));
    await tester.runAsync(() async {
      final media = await api.findMultipartMedia(root);
      await _saveCResume(api, media);
    });
    await _openMultipartFixture(tester, api, root);
    await tester.tap(_part('B'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('编辑队列'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('edit-A')),
        matching: find.byType(Checkbox),
      ),
    );
    await tester.pump();
    expect(find.text('已选 2 段'), findsOneWidget);
    pending.resolve(_response(statusRequest, _sharedMultipartStatus(fixture)));
    await _settleFixture(
      tester,
      () => find.text('续播第 3 段 · 4:00').evaluate().isNotEmpty,
    );
    expect(find.text('已选 2 段'), findsOneWidget);
    await tester.tap(find.text('使用这个队列'));
    await _settleFixture(
      tester,
      () => find.text('续播第 3 段 · 4:00').evaluate().isNotEmpty,
    );
    expect(_part('A'), findsNothing);
    expect(tester.widget<ListTile>(_part('B')).selected, isTrue);
    expect(tester.widget<ListTile>(_part('C')).selected, isFalse);
    expect(find.text('本机续播 · 4:00'), findsOneWidget);
    expect(find.text('观看状态未确认'), findsNothing);
    expect(find.byType(PlayerScreen), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('detail opens its ready manifest and shares one status query', (
    tester,
  ) async {
    final preferences = SharedPreferencesAsyncTestBackend.install();
    addTearDown(preferences.restore);
    final fixture = _MultipartFixture();
    late RequestInterceptorHandler pending;
    late RequestOptions statusRequest;
    var requests = 0;
    final api = _api((options, handler) {
      if (options.queryParameters.containsKey('Ids')) {
        requests++;
        pending = handler;
        statusRequest = options;
        return;
      }
      handler.resolve(_response(options, fixture.response(options.path)));
    });
    addTearDown(api.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: ItemDetailScreen(
          api: api,
          initialItem: EmbyItem.fromJson(fixture.detail('A')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(requests, 1);
    final download = find.byTooltip('下载分段媒体');
    await tester.ensureVisible(download);
    await tester.tap(download);
    await tester.pump();
    expect(find.text('暂不支持分段媒体整组离线下载'), findsOneWidget);
    final options = find.text('播放选项');
    await tester.ensureVisible(options);
    await tester.tap(options);
    await tester.pumpAndSettle();
    expect(_part('B'), findsOneWidget);
    expect(requests, 1);
    pending.resolve(
      _response(statusRequest, _independentMultipartStatus(fixture)),
    );
    await _settleFixture(tester, () => find.text('已播放').evaluate().isNotEmpty);
    expect(
      find.descendant(of: _part('A'), matching: find.text('已播放')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: _part('B'), matching: find.text('观看中 · 2:00')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: _part('C'), matching: find.text('状态未知')),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('closing and reopening multipart options ignores old results', (
    tester,
  ) async {
    final preferences = SharedPreferencesAsyncTestBackend.install();
    addTearDown(preferences.restore);
    final fixture = _MultipartFixture();
    final pending = <(RequestOptions, RequestInterceptorHandler)>[];
    final api = _api((options, handler) {
      if (options.queryParameters.containsKey('Ids')) {
        pending.add((options, handler));
        return;
      }
      handler.resolve(_response(options, fixture.response(options.path)));
    });
    addTearDown(api.dispose);
    await _openMultipartFixture(
      tester,
      api,
      EmbyItem.fromJson(fixture.detail('A')),
    );
    Navigator.of(tester.element(find.byType(MultipartOptions))).pop();
    await tester.pumpAndSettle();
    await tester.tap(find.text('打开样片'));
    await tester.pumpAndSettle();
    expect(pending, hasLength(2));
    final (oldOptions, oldHandler) = pending.first;
    oldHandler.resolve(_response(oldOptions, _sharedMultipartStatus(fixture)));
    await tester.pumpAndSettle();
    expect(find.text('正在获取观看状态…'), findsOneWidget);
    expect(find.text('当前服务器未按分段独立区分观看状态'), findsNothing);
    final (options, handler) = pending.last;
    handler.resolve(_response(options, _independentMultipartStatus(fixture)));
    await _settleFixture(tester, () => find.text('已播放').evaluate().isNotEmpty);
    expect(find.text('已播放'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'authentication failure on multipart state prevents online play',
    (tester) async {
      final preferences = SharedPreferencesAsyncTestBackend.install();
      addTearDown(preferences.restore);
      final fixture = _MultipartFixture();
      var expired = false;
      final api = _api((options, handler) {
        if (options.queryParameters.containsKey('Ids')) {
          handler.reject(_httpError(options, 401));
          return;
        }
        if (options.path.endsWith('/PlaybackInfo')) {
          fail('An expired account must not negotiate playback');
        }
        handler.resolve(_response(options, fixture.response(options.path)));
      }, onSessionExpired: () => expired = true);
      addTearDown(api.dispose);
      await _openMultipartFixture(
        tester,
        api,
        EmbyItem.fromJson(fixture.detail('A')),
      );
      expect(expired, isTrue);
      await tester.tap(find.text('从第 1 段播放'));
      await tester.pumpAndSettle();
      expect(find.text('登录已失效，请重新登录'), findsOneWidget);
      expect(find.byType(PlayerScreen), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'same A/B manifest retry revalidates completeness and ignores old status',
    (tester) async {
      final preferences = SharedPreferencesAsyncTestBackend.install();
      addTearDown(preferences.restore);
      final fixture = _MultipartFixture();
      var complete = false;
      late RequestInterceptorHandler pending;
      late RequestOptions oldStatus;
      var queries = 0;
      final api = _api((options, handler) {
        final path = options.path;
        if (options.queryParameters.containsKey('Ids')) {
          if (++queries == 1) {
            pending = handler;
            oldStatus = options;
            return;
          }
          handler.resolve(
            _response(
              options,
              _independentMultipartStatus(fixture, ids: ['A', 'B']),
            ),
          );
          return;
        }
        final Object data = switch (path) {
          '/Users/user-1/Items/A' => fixture.detail(
            'A',
          )..['PartCount'] = complete ? 2 : 3,
          '/Videos/A/AdditionalParts' => {
            'Items': [fixture.detail('B')],
          },
          _ => fixture.response(path),
        };
        handler.resolve(_response(options, data));
      });
      addTearDown(api.dispose);
      final root = EmbyItem.fromJson(fixture.detail('A'));
      final second = EmbyItem.fromJson(fixture.detail('B'));
      final previous = MultipartMedia(root: root, parts: [root, second]);
      await tester.runAsync(
        () => api.multipartHistory.save(
          MultipartSelection(
            media: previous,
            mode: MultipartMode.custom,
            queue: [second, root],
          ),
          'source-B',
          observedSharedPosition: const Duration(minutes: 4),
        ),
      );
      await _openMultipartFixture(tester, api, root);
      expect(find.text('分段清单尚未确认'), findsOneWidget);
      expect(_part('A'), findsOneWidget);
      expect(_part('B'), findsOneWidget);
      expect(find.text('续播第 2 段 · 4:00'), findsNothing);
      complete = true;
      await tester.tap(find.text('重试'));
      await _settleFixture(
        tester,
        () =>
            find.text('从第 1 段播放').evaluate().isNotEmpty &&
            find.text('已播放').evaluate().isNotEmpty,
      );
      pending.resolve(_response(oldStatus, {'Items': []}));
      await tester.pumpAndSettle();
      expect(find.text('暂无法确认各段独立观看状态'), findsNothing);
      expect(find.text('已播放'), findsOneWidget);
      expect(find.text('续播第 2 段 · 4:00'), findsOneWidget);
      expect(queries, 2);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final changed in ['版本', '时长']) {
    testWidgets('manifest retry removes C resume after a $changed change', (
      tester,
    ) async {
      final preferences = SharedPreferencesAsyncTestBackend.install();
      addTearDown(preferences.restore);
      final fixture = _MultipartFixture();
      var refreshed = false;
      var queries = 0;
      final api = _api((options, handler) {
        if (options.queryParameters.containsKey('Ids')) {
          queries++;
          handler.resolve(_response(options, _sharedMultipartStatus(fixture)));
          return;
        }
        if (options.path == '/Videos/B/AdditionalParts' && refreshed) {
          final source = fixture.source('C');
          if (changed == '版本') {
            source['Id'] = 'new-source-C';
          } else {
            source['RunTimeTicks'] = 2400000000;
          }
          final file = fixture.detail('C')..['MediaSources'] = [source];
          handler.resolve(
            _response(options, {
              'Items': [file],
            }),
          );
          return;
        }
        handler.resolve(_response(options, fixture.response(options.path)));
      });
      addTearDown(api.dispose);
      final root = EmbyItem.fromJson(fixture.detail('A'));
      await tester.runAsync(() async {
        final media = await api.findMultipartMedia(root);
        await _saveCResume(api, media);
      });
      await _openMultipartFixture(tester, api, root);
      await _settleFixture(
        tester,
        () => find.text('续播第 3 段 · 4:00').evaluate().isNotEmpty,
      );
      refreshed = true;
      await tester.tap(find.byTooltip('刷新分段清单'));
      await tester.pump();
      expect(find.text('续播第 3 段 · 4:00'), findsNothing);
      await _settleFixture(
        tester,
        () =>
            queries == 2 &&
            find.text('当前服务器未按分段独立区分观看状态').evaluate().isNotEmpty,
      );
      expect(find.text('续播第 3 段 · 4:00'), findsNothing);
      await tester.tap(_part('C'));
      await tester.pumpAndSettle();
      expect(find.text('从第 3 段播放'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final (variant, message) in [
    ('shared', '当前服务器未按分段独立区分观看状态'),
    ('partial', '暂无法确认各段独立观看状态'),
    ('zero', '暂无法确认各段独立观看状态'),
    ('equal with different dates', '暂无法确认各段独立观看状态'),
    ('failed', '暂无法获取观看状态'),
  ]) {
    testWidgets('multipart state reports $variant without local history', (
      tester,
    ) async {
      final preferences = SharedPreferencesAsyncTestBackend.install();
      addTearDown(preferences.restore);
      final fixture = _MultipartFixture();
      final api = _api((options, handler) {
        if (options.queryParameters.containsKey('Ids')) {
          if (variant == 'failed') {
            handler.reject(_httpError(options, 503));
            return;
          }
          final data = switch (variant) {
            'shared' => _sharedMultipartStatus(fixture),
            'partial' => _independentMultipartStatus(fixture, ids: ['B']),
            _ => {
              'Items': [
                for (final (index, id) in ['A', 'B', 'C'].indexed)
                  {
                    ...fixture.detail(id),
                    'UserData': {
                      'PlaybackPositionTicks': variant == 'zero'
                          ? 0
                          : 1200000000,
                      'LastPlayedDate': '2026-12-03T0$index:00:00Z',
                    },
                  },
              ],
            },
          };
          handler.resolve(_response(options, data));
          return;
        }
        handler.resolve(_response(options, fixture.response(options.path)));
      });
      addTearDown(api.dispose);
      await _openMultipartFixture(
        tester,
        api,
        EmbyItem.fromJson(fixture.detail('A')),
      );
      await _settleFixture(
        tester,
        () => find.text(message).evaluate().isNotEmpty,
      );
      expect(find.text(message), findsOneWidget);
      expect(find.text('已播放'), findsNothing);
      expect(find.text('未播放'), findsNothing);
      expect(find.textContaining('续播第'), findsNothing);
      expect(find.text('从第 1 段播放'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('retains a confirmed C resume when Emby returns no rows', (
    tester,
  ) async {
    final preferences = SharedPreferencesAsyncTestBackend.install();
    addTearDown(preferences.restore);
    final fixture = _MultipartFixture();
    var shared = false;
    final api = _api((options, handler) {
      final Object response = options.path == '/Users/user-1/Items' && shared
          ? {
              'Items': [
                for (final id in ['A', 'B', 'C'])
                  {
                    ...fixture.detail(id),
                    'UserData': {
                      'PlaybackPositionTicks': 1200000000,
                      'LastPlayedDate': '2026-12-03T01:00:00Z',
                    },
                  },
              ],
            }
          : fixture.response(options.path);
      handler.resolve(_response(options, response));
    });
    addTearDown(api.dispose);
    final root = EmbyItem.fromJson(fixture.detail('A'));
    late final MultipartMedia media;
    await tester.runAsync(() async {
      media = await api.findMultipartMedia(root);
      final selection = MultipartSelection(
        media: media,
        mode: MultipartMode.custom,
        queue: [media.parts.last, media.root],
      );
      Future<void> remember(int minutes) => api.rememberMultipartSelection(
        selection,
        position: Duration(minutes: minutes),
        duration: const Duration(minutes: 40),
        version: 'source-C',
      );

      await remember(2);
      expect((await api.multipartHistory.get('A'))?.localPosition, isNull);
      shared = true;
      await remember(2);
      expect(
        (await api.multipartHistory.get('A'))?.localPosition,
        const Duration(minutes: 2),
      );
      shared = false;
      await remember(4);
      final retained = await api.multipartHistory.get('A');
      expect(retained?.resolve(media)?.current.id, 'C');
      expect(retained?.order, ['C', 'A']);
      expect(retained?.localPosition, const Duration(minutes: 4));
      expect(await api.multipartHistory.rootForPart('B'), 'A');
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => FilledButton(
              onPressed: () => openMediaPlayback(
                context,
                api: api,
                item: root,
                media: media,
              ),
              child: const Text('打开样片'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开样片'));
    await _settleFixture(
      tester,
      () => find.text('本机续播 · 4:00').evaluate().isNotEmpty,
    );
    await tester.pumpAndSettle();
    expect(find.text('本机续播 · 4:00'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test(
    'discovers A/B/C and negotiates only the selected physical file',
    () async {
      final fixture = _MultipartFixture();
      final requests = <RequestOptions>[];
      var negotiationCount = 0;
      final api = _api((options, handler) {
        requests.add(options);
        final Object data;
        if (options.path == '/Items/A/PlaybackInfo') {
          if (++negotiationCount < 3) {
            handler.reject(_httpError(options, 400));
            return;
          }
          data = {
            'PlaySessionId': 'segment-session',
            'MediaSources': [
              fixture.source('B', grouped: true),
              fixture.source('A')..remove('ItemId'),
            ],
          };
        } else {
          data = fixture.response(options.path);
        }
        handler.resolve(_response(options, data));
      });
      addTearDown(api.dispose);

      final item = EmbyItem.fromJson(fixture.detail('A'));
      final media = await api.findMultipartMedia(item, hasDetails: true);
      expect(media.incomplete, isFalse);
      expect(media.parts.map((file) => file.id), ['A', 'B', 'C']);
      expect(media.numbered.map((file) => file.id), ['B', 'C']);
      expect(api.knownMultipart('C')?.root.id, 'A');
      expect(requests.map((request) => request.path), [
        '/Videos/A/AdditionalParts',
        '/Users/user-1/Items/B',
        '/Videos/B/AdditionalParts',
      ]);
      final plan = await api.resolveOnlinePlayback(
        item,
        itemSession: Object(),
        generation: 1,
        cancelToken: CancelToken(),
        isCurrent: () => true,
        physicalSources: media.sourcesFor(item),
        startTimeTicks: 0,
      );
      expect(plan.mediaSourceId, 'source-A');
      expect(plan.availableMediaSources.map((source) => source.id), [
        'source-A',
      ]);
      expect(plan.duration, const Duration(minutes: 40));
      expect(plan.uri.path, contains('/Videos/A/'));
      final negotiation = requests.where(
        (request) => request.path.endsWith('/PlaybackInfo'),
      );
      expect(negotiation, hasLength(3));
      for (final request in negotiation) {
        expect((request.data as Map)['StartTimeTicks'], 0);
        expect((request.data as Map)['MediaSourceId'], 'source-A');
        expect(request.queryParameters['StartTimeTicks'], 0);
      }
    },
  );

  test(
    'negotiates a nonzero HLS resume and opens the full file timeline',
    () async {
      const ticks = 900000000;
      final requests = <RequestOptions>[];
      final api = _api((options, handler) {
        requests.add(options);
        handler.resolve(
          _response(options, {
            'PlaySessionId': 'resume-session',
            'MediaSources': [
              _source(
                id: 'transcoded-source',
                transcode: true,
                transcodingUrl:
                    '/Videos/A/master.m3u8?startTimeTicks=$ticks&VideoCodec=h264',
              )..['RunTimeTicks'] = 18000000000,
            ],
          }),
        );
      });
      addTearDown(api.dispose);

      final plan = await api.getPlaybackPlan(
        EmbyItem.fromJson(_MultipartFixture().detail('A')),
        startTimeTicks: ticks,
      );
      final request = requests.single;
      expect((request.data as Map)['StartTimeTicks'], ticks);
      expect(request.queryParameters['StartTimeTicks'], ticks);
      expect(plan.method, PlayMethod.transcode);
      expect(plan.duration, const Duration(minutes: 30));
      expect(plan.uri.queryParameters, {
        'StartTimeTicks': '0',
        'VideoCodec': 'h264',
      });
    },
  );

  testWidgets(
    'custom C → A uses physical reports and zero on each EOF transition',
    (tester) async {
      final fixture = _MultipartFixture(container: 'webm');
      final requests = <RequestOptions>[];
      final engines = <RoutePlaybackEngine>[];
      final events = <String>[];
      DiagnosticLog.instance.setTestSink(events.add);
      addTearDown(() => DiagnosticLog.instance.setTestSink(null));
      final api = _api((options, handler) {
        requests.add(options);
        handler.resolve(_response(options, fixture.response(options.path)));
      });
      String progress() =>
          '${engines.map((engine) => engine.openedUri?.path).toList()} '
          '${requests.map((request) => request.path).toList()} '
          '${events.reversed.take(12).toList()}';
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final messenger = tester.binding.defaultBinaryMessenger;
      const pipChannel = MethodChannel('emby_my_client/picture_in_picture');
      for (final channel in [SystemChannels.platform, pipChannel]) {
        messenger.setMockMethodCallHandler(channel, (_) async => null);
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      }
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
                home: Scaffold(
                  body: Builder(
                    builder: (context) => FilledButton(
                      child: const Text('打开样片'),
                      onPressed: () => openMediaPlayback(
                        context,
                        api: api,
                        item: EmbyItem.fromJson(fixture.detail('A')),
                        hasDetails: true,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开样片'));
      await tester.pumpAndSettle();
      expect(find.text('从第 1 段播放'), findsOneWidget);
      await tester.tap(find.text('编辑队列'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('edit-B')),
          matching: find.byType(Checkbox),
        ),
      );
      for (var i = 0; i < 2; i++) {
        await tester.tap(
          find.descendant(
            of: find.byKey(const ValueKey('edit-C')),
            matching: find.byTooltip('上移'),
          ),
        );
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('使用这个队列'));
      await tester.pumpAndSettle();
      expect(engines, isEmpty);
      expect(find.text(MultipartMode.custom.label), findsOneWidget);
      await tester.tap(find.text('从第 1 段播放'));
      await _settleFixture(
        tester,
        () => engines.isNotEmpty && engines.first.openedUri != null,
        describe: progress,
      );
      expect(engines.first.openedUri!.path, contains('/Videos/C/'));
      await _settleFixture(
        tester,
        () => requests.any((request) => request.path == '/Sessions/Playing'),
      );
      engines.first.positions.add(const Duration(minutes: 10));
      engines.first.completion.add(true);
      engines.first.completion.add(true);
      await _settleFixture(
        tester,
        () => engines.length == 2 && engines.last.openedUri != null,
        describe: progress,
      );
      expect(engines.last.openedUri!.path, contains('/Videos/A/'));
      await _settleFixture(
        tester,
        () =>
            requests
                .where((request) => request.path == '/Sessions/Playing')
                .length ==
            2,
      );
      engines.last.positions.add(const Duration(minutes: 10));
      engines.last.completion.add(true);
      await _settleFixture(
        tester,
        () => find.byType(PlayerScreen).evaluate().isEmpty,
        describe: progress,
      );
      final negotiation = requests.where(
        (request) => request.path.endsWith('/PlaybackInfo'),
      );
      expect(negotiation.map((request) => request.path), [
        '/Items/C/PlaybackInfo',
        '/Items/A/PlaybackInfo',
      ]);
      expect(
        negotiation.map((request) => request.queryParameters['StartTimeTicks']),
        [0, 0],
      );
      Iterable<List<dynamic>> reports(String path) =>
          requests.where((request) => request.path == path).map((request) {
            final data = request.data as Map;
            return [
              data['ItemId'],
              data['MediaSourceId'],
              data['PositionTicks'],
            ];
          });
      expect(reports('/Sessions/Playing'), [
        ['C', 'source-C', 0],
        ['A', 'source-A', 0],
      ]);
      expect(reports('/Sessions/Playing/Stopped'), [
        ['C', 'source-C', 6000000000],
        ['A', 'source-A', 6000000000],
      ]);
      expect(engines.map((engine) => engine.disposals), [1, 1]);
      expect(tester.takeException(), isNull);
    },
  );

  group('PlaybackInfo compatibility', () {
    test('uses the full payload when the first request succeeds', () async {
      final requests = <RequestOptions>[];
      final api = _api((options, handler) {
        requests.add(options);
        handler.resolve(_response(options, _directResponse()));
      });

      final plan = await api.getPlaybackPlan(_item);

      expect(requests, hasLength(1));
      expect((requests.single.data as Map)['DeviceProfile'], isA<Map>());
      expect(plan.method, PlayMethod.directPlay);
      expect(plan.playSessionId, 'play-session');
    });

    test(
      'preserves explicit subtitle disable through compatibility fallback',
      () async {
        final requests = <RequestOptions>[];
        final api = _api((options, handler) {
          requests.add(options);
          if (requests.length == 1) {
            handler.reject(_httpError(options, 400));
          } else {
            handler.resolve(_response(options, _directResponse()));
          }
        });

        await api.getPlaybackPlan(_item, subtitleDisabled: true);

        expect(requests, hasLength(2));
        for (final request in requests) {
          expect((request.data as Map)['SubtitleStreamIndex'], -1);
        }
      },
    );

    for (final status in [400, 422, 500]) {
      test('retries a compatibility payload after HTTP $status', () async {
        final requests = <RequestOptions>[];
        final api = _api((options, handler) {
          requests.add(options);
          if (requests.length == 1) {
            handler.reject(_httpError(options, status));
          } else {
            handler.resolve(_response(options, _directResponse()));
          }
        });

        await api.getPlaybackPlan(_item);

        expect(requests, hasLength(2));
        expect((requests.first.data as Map), contains('DeviceProfile'));
        expect((requests.last.data as Map), isNot(contains('DeviceProfile')));
      });
    }

    test(
      'uses the minimal third payload after two compatible errors',
      () async {
        final requests = <RequestOptions>[];
        final api = _api((options, handler) {
          requests.add(options);
          if (requests.length == 1) {
            handler.reject(_httpError(options, 400));
          } else if (requests.length == 2) {
            handler.reject(_httpError(options, 500));
          } else {
            handler.resolve(_response(options, _directResponse()));
          }
        });

        await api.getPlaybackPlan(_item);

        expect(requests, hasLength(3));
        expect(
          (requests.last.data as Map).keys,
          unorderedEquals(['UserId', 'StartTimeTicks']),
        );
      },
    );

    for (final status in [401, 403]) {
      test('does not retry authentication failure HTTP $status', () async {
        final requests = <RequestOptions>[];
        var sessionExpired = false;
        final api = _api((options, handler) {
          requests.add(options);
          handler.reject(_httpError(options, status));
        }, onSessionExpired: () => sessionExpired = true);

        await expectLater(
          api.getPlaybackPlan(_item),
          throwsA(
            isA<EmbyApiException>()
                .having((error) => error.statusCode, 'statusCode', status)
                .having(
                  (error) => error.isAuthenticationFailure,
                  'isAuthenticationFailure',
                  isTrue,
                ),
          ),
        );
        expect(requests, hasLength(1));
        await Future<void>.delayed(Duration.zero);
        expect(sessionExpired, isTrue);
      });
    }
  });

  group('playback plan selection', () {
    test('logs only fixed playback-plan categories', () async {
      final logLines = <String>[];
      DiagnosticLog.instance.setTestSink(logLines.add);
      addTearDown(() => DiagnosticLog.instance.setTestSink(null));
      const privateItemId = 'private-item-id-42';
      const privateSourceId = 'private-source-id-73';
      const privateSourceName = 'Private Living Room Stream';
      const privateUrl = 'https://private.example.test/media/private.m3u8';
      final api = _api((options, handler) {
        handler.resolve(
          _response(options, {
            'MediaSources': [
              {
                ..._source(
                  id: privateSourceId,
                  directStream: true,
                  directStreamUrl: privateUrl,
                ),
                'Name': privateSourceName,
                'TranscodingReasons': ['Private media reason'],
              },
            ],
          }),
        );
      });
      const item = EmbyItem(
        id: privateItemId,
        name: 'Private Media Title',
        type: 'Movie',
        mediaType: 'Video',
        runTimeTicks: 36000000000,
        imageTags: {},
        backdropImageTags: [],
        genres: [],
        userData: EmbyUserData(),
      );

      await api.getPlaybackPlan(item, mediaSourceId: privateSourceId);
      await expectLater(
        api.getPlaybackPlan(item, mediaSourceId: 'missing-private-source'),
        throwsA(
          isA<PlaybackResolveException>().having(
            (error) => error.failure,
            'failure',
            PlaybackResolveFailure.sourceMissing,
          ),
        ),
      );

      final output = logLines.join('\n');
      expect(output, contains('event=playback_plan_requested'));
      expect(output, contains('event=playback_sources_received'));
      expect(output, isNot(contains('action=use_server_selection')));
      expect(output, contains('event=playback_plan_selected'));
      for (final sensitiveValue in [
        privateItemId,
        privateSourceId,
        privateSourceName,
        privateUrl,
        'private.example.test',
        'Private Media Title',
        'Private media reason',
        'missing-private-source',
      ]) {
        expect(output, isNot(contains(sensitiveValue)));
      }
      expect(output, isNot(contains('source=')));
      expect(output, isNot(contains('uri=')));
    });

    test('prioritizes DirectPlay over DirectStream and Transcode', () async {
      final api = _api((options, handler) {
        handler.resolve(
          _response(options, {
            'MediaSources': [
              _source(
                id: 'transcode',
                transcode: true,
                transcodingUrl: '/transcode/master.m3u8',
              ),
              _source(
                id: 'stream',
                directStream: true,
                directStreamUrl: '/stream/video.m3u8',
              ),
              _source(id: 'direct', directPlay: true),
            ],
          }),
        );
      });

      final plan = await api.getPlaybackPlan(_item);

      expect(plan.mediaSourceId, 'direct');
      expect(plan.method, PlayMethod.directPlay);
      expect(plan.usesServerAuthentication, isTrue);
      expect(plan.transportKind, PlaybackTransportKind.progressiveHttp);
      expect(plan.duration, const Duration(hours: 1));
    });

    test(
      'proxies remote strm through the authenticated Emby stream endpoint',
      () async {
        final api = _api((options, handler) {
          handler.resolve(
            _response(options, {
              'MediaSources': [
                _source(
                  id: 'remote-strm',
                  transcode: true,
                  path:
                      'https://upstream.example.test/live.m3u8'
                      '?api_key=upstream-key&quality=1080p',
                  protocol: 'Http',
                  container: 'strm',
                  transcodingUrl: '/Videos/item/master.m3u8',
                ),
              ],
            }),
          );
        });

        final plan = await api.getPlaybackPlan(_item);

        expect(plan.method, PlayMethod.directPlay);
        expect(plan.uri.origin, _session.serverUrl);
        expect(plan.uri.path, '/Videos/item-1/stream');
        expect(plan.uri.queryParameters['MediaSourceId'], 'remote-strm');
        expect(plan.uri.queryParameters['Static'], 'true');
        expect(plan.uri.queryParameters, isNot(contains('api_key')));
        expect(plan.usesServerAuthentication, isTrue);
      },
    );

    test(
      'uses finite media-source duration to enable progressive STRM caching',
      () async {
        final api = _api((options, handler) {
          handler.resolve(
            _response(options, {
              'MediaSources': [
                _source(
                  id: 'finite-strm',
                  path: 'https://upstream.example.test/video.mp4',
                  protocol: 'Http',
                  container: 'strm',
                  runTimeTicks: 900000000,
                  size: 900000000,
                ),
              ],
            }),
          );
        });

        final plan = await api.getPlaybackPlan(_itemWithoutRuntime);

        expect(plan.duration, const Duration(seconds: 90));
        expect(plan.transportKind, PlaybackTransportKind.progressiveHttp);
        expect(plan.sourceSizeBytes, 900000000);
      },
    );

    test(
      'keeps unknown-length and explicitly live STRM out of disk cache',
      () async {
        var requestCount = 0;
        final api = _api((options, handler) {
          requestCount++;
          handler.resolve(
            _response(options, {
              'MediaSources': [
                _source(
                  id: requestCount == 1 ? 'unknown-strm' : 'live-strm',
                  path: 'https://upstream.example.test/video.mp4',
                  protocol: 'Http',
                  container: 'strm',
                  runTimeTicks: requestCount == 1 ? null : 900000000,
                  liveStreamId: requestCount == 1 ? null : 'live-session',
                ),
              ],
            }),
          );
        });

        final unknown = await api.getPlaybackPlan(_itemWithoutRuntime);
        final live = await api.getPlaybackPlan(_itemWithoutRuntime);

        expect(unknown.duration, Duration.zero);
        expect(unknown.transportKind, PlaybackTransportKind.live);
        expect(live.duration, const Duration(seconds: 90));
        expect(live.transportKind, PlaybackTransportKind.live);
      },
    );

    test('keeps finite HLS STRM classified as segmented', () async {
      final api = _api((options, handler) {
        handler.resolve(
          _response(options, {
            'MediaSources': [
              _source(
                id: 'hls-strm',
                path: 'https://upstream.example.test/master.m3u8',
                protocol: 'Http',
                container: 'strm',
                runTimeTicks: 900000000,
              ),
            ],
          }),
        );
      });

      final plan = await api.getPlaybackPlan(_itemWithoutRuntime);

      expect(plan.duration, const Duration(seconds: 90));
      expect(plan.transportKind, PlaybackTransportKind.segmentedHttp);
    });

    test(
      'forced retry bypasses remote strm and uses server transcode',
      () async {
        final api = _api((options, handler) {
          handler.resolve(
            _response(options, {
              'MediaSources': [
                _source(
                  id: 'remote-strm',
                  transcode: true,
                  path: 'https://upstream.example.test/live.m3u8',
                  protocol: 'Http',
                  container: 'strm',
                  transcodingUrl: '/Videos/item/master.m3u8',
                ),
              ],
            }),
          );
        });

        final plan = await api.getPlaybackPlan(_item, forceTranscode: true);

        expect(plan.method, PlayMethod.transcode);
        expect(plan.uri.origin, _session.serverUrl);
        expect(plan.usesServerAuthentication, isTrue);
      },
    );

    test(
      'ignores unsafe strm paths and uses the Emby stream endpoint',
      () async {
        final api = _api((options, handler) {
          handler.resolve(
            _response(options, {
              'MediaSources': [
                _source(
                  id: 'loopback-strm',
                  transcode: true,
                  path: 'http://127.0.0.1/private.m3u8',
                  protocol: 'Http',
                  container: 'strm',
                  transcodingUrl: '/Videos/item/master.m3u8',
                ),
              ],
            }),
          );
        });

        final plan = await api.getPlaybackPlan(_item);

        expect(plan.method, PlayMethod.directPlay);
        expect(plan.uri.origin, _session.serverUrl);
        expect(plan.uri.path, '/Videos/item-1/stream');
        expect(plan.uri.queryParameters['MediaSourceId'], 'loopback-strm');
        expect(plan.usesServerAuthentication, isTrue);
      },
    );

    test(
      'uses a stable preferred source ID and rejects a missing source',
      () async {
        final requests = <RequestOptions>[];
        final api = _api((options, handler) {
          requests.add(options);
          handler.resolve(
            _response(options, {
              'MediaSources': [
                _source(id: 'direct', directPlay: true),
                _source(
                  id: 'stream',
                  directStream: true,
                  directStreamUrl: '/stream/video.m3u8',
                ),
              ],
            }),
          );
        });

        final preferred = await api.getPlaybackPlan(
          _item,
          mediaSourceId: 'stream',
        );
        await expectLater(
          api.getPlaybackPlan(_item, mediaSourceId: 'missing'),
          throwsA(
            isA<PlaybackResolveException>().having(
              (error) => error.failure,
              'failure',
              PlaybackResolveFailure.sourceMissing,
            ),
          ),
        );

        expect(preferred.mediaSourceId, 'stream');
        expect(preferred.method, PlayMethod.directStream);
        expect((requests[0].data as Map)['MediaSourceId'], 'stream');
        expect((requests[1].data as Map)['MediaSourceId'], 'missing');
      },
    );

    test('forces a transcoding source for the bounded retry', () async {
      RequestOptions? request;
      final api = _api((options, handler) {
        request = options;
        handler.resolve(
          _response(options, {
            'MediaSources': [
              _source(
                id: 'source',
                directPlay: true,
                transcode: true,
                transcodingUrl: '/Videos/item/master.m3u8',
              ),
            ],
          }),
        );
      });

      final plan = await api.getPlaybackPlan(
        _item,
        mediaSourceId: 'source',
        forceTranscode: true,
      );

      expect(plan.method, PlayMethod.transcode);
      expect((request!.data as Map)['EnableDirectPlay'], isFalse);
      expect((request!.data as Map)['EnableDirectStream'], isFalse);
    });

    test('normalizes stream URLs and canonicalizes track parameters', () async {
      var call = 0;
      final api = _api((options, handler) {
        call++;
        final url = call == 1
            ? '/Videos/item/master.m3u8?AudioStreamIndex=1&'
                  'audiostreamindex=2&SubtitleStreamIndex=3&'
                  'api_key=secret&foo=bar'
            : 'https://cdn.example.test/video.m3u8?x-emby-token=secret';
        handler.resolve(
          _response(options, {
            'MediaSources': [
              _source(id: 'stream', directStream: true, directStreamUrl: url),
            ],
          }),
        );
      });

      final relative = await api.getPlaybackPlan(
        _item,
        audioStreamIndex: 7,
        subtitleStreamIndex: 8,
      );
      final absolute = await api.getPlaybackPlan(_item);

      expect(relative.uri.origin, _session.serverUrl);
      expect(relative.uri.queryParameters['AudioStreamIndex'], '7');
      expect(relative.uri.queryParameters['SubtitleStreamIndex'], '8');
      expect(relative.uri.queryParameters['foo'], 'bar');
      expect(
        relative.uri.queryParameters.keys.where(
          (key) => key.toLowerCase() == 'audiostreamindex',
        ),
        hasLength(1),
      );
      expect(relative.uri.toString(), isNot(contains('secret')));
      expect(absolute.uri.host, 'cdn.example.test');
      expect(absolute.uri.toString(), isNot(contains('secret')));
      expect(relative.usesServerAuthentication, isTrue);
      expect(absolute.usesServerAuthentication, isFalse);
    });

    test(
      'encodes explicit subtitle disable separately from server default',
      () async {
        RequestOptions? request;
        final api = _api((options, handler) {
          request = options;
          handler.resolve(
            _response(options, {
              'MediaSources': [
                _source(
                  id: 'stream',
                  directStream: true,
                  directStreamUrl: '/Videos/item/master.m3u8',
                  defaultSubtitleStreamIndex: 8,
                ),
              ],
            }),
          );
        });

        final plan = await api.getPlaybackPlan(_item, subtitleDisabled: true);

        expect((request!.data as Map)['SubtitleStreamIndex'], -1);
        expect(plan.subtitleStreamIndex, isNull);
        expect(plan.subtitleDisabled, isTrue);
        expect(
          plan.uri.queryParameters,
          isNot(contains('SubtitleStreamIndex')),
        );
      },
    );

    test(
      'playback plan merges top-level tracks missing from the source',
      () async {
        final api = _api((options, handler) {
          handler.resolve(_response(options, _directResponse()));
        });
        const item = EmbyItem(
          id: 'item-with-top-level-subtitle',
          name: 'Top-level subtitle',
          type: 'Movie',
          mediaType: 'Video',
          imageTags: {},
          backdropImageTags: [],
          genres: [],
          userData: EmbyUserData(),
          mediaStreams: [
            {'Index': 0, 'Type': 'Video', 'Codec': 'h264'},
            {
              'Index': 4,
              'Type': 'Subtitle',
              'DisplayTitle': '简体中文',
              'Language': 'zho',
            },
          ],
        );

        final plan = await api.getPlaybackPlan(item);

        expect(
          plan.mediaStreams.where((stream) => stream['Type'] == 'Video').length,
          1,
        );
        expect(
          plan.mediaStreams.singleWhere(
            (stream) => stream['Type'] == 'Subtitle',
          )['Index'],
          4,
        );
      },
    );

    test(
      'keeps explicit subtitle disable through DirectStream and Transcode',
      () async {
        for (final scenario in [
          (
            forceTranscode: false,
            sourceId: 'stream',
            method: PlayMethod.directStream,
            directStream: true,
            directStreamUrl: '/Videos/item/stream.m3u8',
            transcode: true,
            transcodingUrl: '/Videos/item/transcode.m3u8',
          ),
          (
            forceTranscode: true,
            sourceId: 'transcode',
            method: PlayMethod.transcode,
            directStream: false,
            directStreamUrl: null,
            transcode: true,
            transcodingUrl: '/Videos/item/transcode.m3u8',
          ),
        ]) {
          RequestOptions? request;
          final api = _api((options, handler) {
            request = options;
            handler.resolve(
              _response(options, {
                'PlaySessionId': 'play-session',
                'MediaSources': [
                  _source(
                    id: scenario.sourceId,
                    directStream: scenario.directStream,
                    directStreamUrl: scenario.directStreamUrl,
                    transcode: scenario.transcode,
                    transcodingUrl: scenario.transcodingUrl,
                    defaultSubtitleStreamIndex: 8,
                  ),
                ],
              }),
            );
          });

          final plan = await api.getPlaybackPlan(
            _item,
            subtitleDisabled: true,
            forceTranscode: scenario.forceTranscode,
          );

          expect(plan.method, scenario.method);
          expect(plan.subtitleDisabled, isTrue);
          expect(plan.subtitleStreamIndex, isNull);
          expect((request!.data as Map)['SubtitleStreamIndex'], -1);
          expect(
            plan.uri.queryParameters,
            isNot(contains('SubtitleStreamIndex')),
          );
        }
      },
    );

    test(
      'resolves the server default subtitle when no override is given',
      () async {
        final api = _api((options, handler) {
          handler.resolve(
            _response(options, {
              'MediaSources': [
                _source(
                  id: 'direct',
                  directPlay: true,
                  defaultSubtitleStreamIndex: 3,
                  mediaStreams: const [
                    {'Index': 0, 'Type': 'Video'},
                    {'Index': 3, 'Type': 'Subtitle'},
                  ],
                ),
              ],
            }),
          );
        });

        final plan = await api.getPlaybackPlan(_item);

        expect(plan.subtitleStreamIndex, 3);
        expect(plan.subtitleDisabled, isFalse);
        expect(plan.uri.queryParameters['SubtitleStreamIndex'], '3');
      },
    );

    test('keeps a missing PlaySessionId nullable', () async {
      final api = _api((options, handler) {
        handler.resolve(
          _response(options, {
            'MediaSources': [_source(id: 'direct', directPlay: true)],
          }),
        );
      });

      final plan = await api.getPlaybackPlan(_item);

      expect(plan.playSessionId, isNull);
    });
  });

  group('reporting and authentication', () {
    test('builds a header-authenticated Trickplay tile URL', () {
      final api = _api((options, handler) {
        handler.resolve(_response(options, const {}));
      });

      final uri = api.trickplayTileUrl(
        itemId: 'item-1',
        width: 320,
        imageIndex: 4,
        mediaSourceId: 'source-1',
      );

      expect(uri.path, '/Videos/item-1/Trickplay/320/4.jpg');
      expect(uri.queryParameters['MediaSourceId'], 'source-1');
      expect(uri.toString(), isNot(contains(_session.accessToken)));
    });

    test('uses the actual single fallback source ID in the Trickplay URL', () {
      final api = _api((options, handler) {
        handler.resolve(_response(options, const {}));
      });
      final selection = EmbyTrickplay({
        'actual-source': [
          const EmbyTrickplayResolution(
            width: 640,
            height: 360,
            tileColumns: 4,
            tileRows: 4,
            intervalMilliseconds: 5000,
          ),
        ],
      }).selectionFor('playback-source');

      final uri = api.trickplayTileUrl(
        itemId: 'item-1',
        width: selection!.resolution.width,
        imageIndex: 2,
        mediaSourceId: selection.mediaSourceId,
      );

      expect(uri.path, '/Videos/item-1/Trickplay/640/2.jpg');
      expect(uri.queryParameters['MediaSourceId'], 'actual-source');
    });

    test(
      'sends playback headers through Dio and exposes them for libmpv',
      () async {
        RequestOptions? request;
        final api = _api((options, handler) {
          request = options;
          handler.resolve(_response(options, _directResponse()));
        });

        await api.getPlaybackPlan(_item);

        expect(request!.headers['X-Emby-Token'], _session.accessToken);
        expect(
          request!.headers['X-Emby-Authorization'].toString(),
          contains(_session.accessToken),
        );
        expect(api.playbackHeaders['X-Emby-Token'], _session.accessToken);
        expect(
          api.playbackHeaders['X-Emby-Authorization'],
          contains(_session.accessToken),
        );
      },
    );

    test('reports lifecycle payloads and cleans server resources', () async {
      final requests = <RequestOptions>[];
      final api = _api((options, handler) {
        requests.add(options);
        handler.resolve(_response(options, const {}));
      });
      final plan = _plan(
        method: PlayMethod.transcode,
        playSessionId: 'session-1',
        liveStreamId: 'live-1',
      );

      await api.reportPlaybackStart(
        _item,
        plan,
        position: const Duration(seconds: 1),
        isPaused: true,
      );
      await api.reportPlaybackProgress(
        _item,
        plan,
        position: const Duration(seconds: 2),
        isPaused: true,
      );
      await api.reportPlaybackStopped(
        _item,
        plan,
        position: const Duration(seconds: 3),
      );
      await api.closeLiveStream(plan);
      await api.stopActiveEncoding(plan);

      expect(requests.map((request) => request.path), [
        '/Sessions/Playing',
        '/Sessions/Playing/Progress',
        '/Sessions/Playing/Stopped',
        '/LiveStreams/Close',
        '/Videos/ActiveEncodings',
      ]);
      expect((requests[0].data as Map)['PositionTicks'], 10000000);
      expect((requests[0].data as Map)['IsPaused'], isTrue);
      expect((requests[1].data as Map)['IsPaused'], isTrue);
      expect((requests[2].data as Map)['PositionTicks'], 30000000);
      expect(requests[3].queryParameters['LiveStreamId'], 'live-1');
      expect(requests[4].queryParameters['playSessionId'], 'session-1');
    });

    test('omits a missing PlaySessionId from reports and cleanup', () async {
      final requests = <RequestOptions>[];
      final api = _api((options, handler) {
        requests.add(options);
        handler.resolve(_response(options, const {}));
      });
      final plan = _plan(method: PlayMethod.transcode, playSessionId: null);

      await api.reportPlaybackStart(_item, plan, isPaused: false);
      await api.stopActiveEncoding(plan);

      expect(requests, hasLength(1));
      expect((requests.single.data as Map), isNot(contains('PlaySessionId')));
    });

    test('reports explicit subtitle disable to the server', () async {
      final requests = <RequestOptions>[];
      final api = _api((options, handler) {
        requests.add(options);
        handler.resolve(_response(options, const {}));
      });
      final plan = _plan(
        method: PlayMethod.transcode,
        playSessionId: 'session-1',
      ).copyWith(subtitleDisabled: true);

      await api.reportPlaybackProgress(
        _item,
        plan,
        position: const Duration(seconds: 2),
        isPaused: false,
      );

      expect((requests.single.data as Map)['SubtitleStreamIndex'], -1);
    });

    for (final (seconds, serverPlayed, shouldMark) in const [
      (89, false, false),
      (90, false, true),
      (90, true, false),
    ]) {
      test(
        'stop at $seconds% checks server Played=$serverPlayed before marking',
        () async {
          final requests = <RequestOptions>[];
          final api = _api((options, handler) {
            requests.add(options);
            handler.resolve(
              _response(options, {
                'Items': [
                  {
                    'Id': _item.id,
                    'Name': _item.name,
                    'Type': _item.type,
                    'UserData': {'Played': serverPlayed},
                  },
                ],
              }),
            );
          });
          addTearDown(api.dispose);
          final reporter = PlaybackSessionReporter(api: api, item: _item)
            ..activate(
              _plan(
                method: PlayMethod.directPlay,
                playSessionId: 'visit',
              ).copyWith(duration: const Duration(seconds: 100)),
            );
          await reporter.reportStart(Duration.zero, isPaused: false);
          await reporter.stop(Duration(seconds: seconds));
          expect(requests.map((request) => request.path), [
            '/Sessions/Playing',
            '/Sessions/Playing/Stopped',
            if (seconds >= 90) '/Users/user-1/Items',
            if (shouldMark) '/Users/user-1/PlayedItems/item-1',
          ]);
          expect(requests[1].data['PositionTicks'], seconds * 10000000);
        },
      );
    }

    test(
      'unknown duration and live streams cannot trigger a percentage mark',
      () async {
        final requests = <RequestOptions>[];
        final api = _api((options, handler) {
          requests.add(options);
          handler.resolve(_response(options, const {}));
        });
        addTearDown(api.dispose);
        for (final live in [false, true]) {
          final reporter =
              PlaybackSessionReporter(api: api, item: _itemWithoutRuntime)
                ..activate(
                  _plan(
                    method: PlayMethod.directPlay,
                    playSessionId: 'visit',
                    liveStreamId: live ? 'live-1' : null,
                  ).copyWith(
                    duration: live ? const Duration(seconds: 100) : null,
                  ),
                );
          await reporter.reportStart(Duration.zero, isPaused: false);
          await reporter.stop(const Duration(seconds: 96));
        }
        expect(requests.where((r) => r.path.startsWith('/Users/')), isEmpty);
      },
    );

    test('reports stop and cleanup at most once', () async {
      final requests = <RequestOptions>[];
      final api = _api((options, handler) {
        requests.add(options);
        handler.resolve(_response(options, const {}));
      });
      final reporter = PlaybackSessionReporter(api: api, item: _item)
        ..activate(
          _plan(
            method: PlayMethod.transcode,
            playSessionId: 'session-1',
            liveStreamId: 'live-1',
          ),
        );
      await reporter.reportStart(Duration.zero, isPaused: false);

      await Future.wait([
        reporter.stop(const Duration(seconds: 3)),
        reporter.stop(const Duration(seconds: 4)),
      ]);

      expect(
        requests
            .where((request) => request.path == '/Sessions/Playing/Stopped')
            .length,
        1,
      );
      expect(
        requests
            .where((request) => request.path == '/LiveStreams/Close')
            .length,
        1,
      );
      expect(
        requests
            .where((request) => request.path == '/Videos/ActiveEncodings')
            .length,
        1,
      );
    });

    test(
      'serializes concurrent Start and cleans encoding during Start-Stop race',
      () async {
        final requests = <RequestOptions>[];
        final startGate = Completer<void>();
        final startSeen = Completer<void>();
        final encodingSeen = Completer<void>();
        final api = _api((options, handler) {
          requests.add(options);
          if (options.path == '/Sessions/Playing') {
            if (!startSeen.isCompleted) startSeen.complete();
            unawaited(
              startGate.future.then(
                (_) => handler.resolve(_response(options, const {})),
              ),
            );
            return;
          }
          if (options.path == '/Videos/ActiveEncodings' &&
              !encodingSeen.isCompleted) {
            encodingSeen.complete();
          }
          handler.resolve(_response(options, const {}));
        });
        final reporter = PlaybackSessionReporter(api: api, item: _item)
          ..activate(
            _plan(
              method: PlayMethod.transcode,
              playSessionId: 'session-race',
              liveStreamId: 'live-race',
            ),
          );

        final firstStart = reporter.reportStart(Duration.zero, isPaused: false);
        final secondStart = reporter.reportStart(
          const Duration(seconds: 1),
          isPaused: false,
        );
        await startSeen.future;
        final stop = reporter.stop(const Duration(seconds: 2));

        await encodingSeen.future;
        expect(
          requests.where((request) => request.path == '/Sessions/Playing'),
          hasLength(1),
        );
        expect(
          requests.where(
            (request) => request.path == '/Videos/ActiveEncodings',
          ),
          hasLength(1),
        );

        startGate.complete();
        await Future.wait([firstStart, secondStart, stop]);

        expect(
          requests.where(
            (request) => request.path == '/Sessions/Playing/Stopped',
          ),
          hasLength(1),
        );
        expect(
          requests.where((request) => request.path == '/LiveStreams/Close'),
          hasLength(1),
        );
      },
    );

    test(
      'B19 new Start waits for old actual Stopped after caller timeout',
      () async {
        final events = <String>[];
        final stoppedGate = Completer<void>();
        final stoppedSeen = Completer<void>();
        final api = _api((options, handler) {
          if (options.path.startsWith('/Sessions/Playing')) {
            events.add('${options.path}:${options.data['PlaySessionId']}');
          }
          if (options.path == '/Sessions/Playing/Stopped' &&
              options.data['PlaySessionId'] == 'old') {
            stoppedSeen.complete();
            unawaited(
              stoppedGate.future.then(
                (_) => handler.resolve(_response(options, {})),
              ),
            );
          } else {
            handler.resolve(_response(options, {}));
          }
        });
        addTearDown(api.dispose);
        final reporter = PlaybackSessionReporter(api: api, item: _item);
        reporter.activate(
          _plan(method: PlayMethod.directPlay, playSessionId: 'old'),
        );
        await reporter.reportStart(Duration.zero, isPaused: true);
        final oldStop = reporter.stop(const Duration(seconds: 4));
        await stoppedSeen.future;
        await expectLater(
          oldStop.timeout(const Duration(milliseconds: 5)),
          throwsA(isA<TimeoutException>()),
        );
        reporter.activate(
          _plan(method: PlayMethod.directPlay, playSessionId: 'new'),
        );
        final newStart = reporter.reportStart(
          const Duration(seconds: 4),
          isPaused: false,
        );
        await reporter.reportProgress(
          position: const Duration(seconds: 5),
          isPaused: false,
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(events, [
          '/Sessions/Playing:old',
          '/Sessions/Playing/Stopped:old',
        ]);
        stoppedGate.complete();
        await Future.wait([oldStop, newStart]);
        await reporter.stop(const Duration(seconds: 6));
        expect(events, [
          '/Sessions/Playing:old',
          '/Sessions/Playing/Stopped:old',
          '/Sessions/Playing:new',
          '/Sessions/Playing/Stopped:new',
        ]);
      },
    );

    test('redacts encoded URL, headers and exception text', () {
      const token = 'super-secret-token';
      final value = DiagnosticLog.redact(
        'api_key%3D$token X-Emby-Token: $token '
        'Token="$token" Bearer $token',
      );

      expect(value, isNot(contains(token)));
      expect(value, contains('<redacted-token'));
    });
  });
}

typedef _RequestHandler =
    void Function(RequestOptions options, RequestInterceptorHandler handler);

EmbyApi _api(
  _RequestHandler onRequest, {
  FutureOr<void> Function()? onSessionExpired,
}) {
  final dio = Dio();
  dio.interceptors.add(InterceptorsWrapper(onRequest: onRequest));
  return EmbyApi(_session, dio: dio, onSessionExpired: onSessionExpired);
}

Future<void> _settleFixture(
  WidgetTester tester,
  bool Function() condition, {
  String Function()? describe,
}) async {
  for (var i = 0; i < 150; i++) {
    await tester.pump(const Duration(milliseconds: 30));
    if (condition()) return;
    if (i % 5 == 0) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
    }
  }
  fail(
    'Playback route did not reach the expected state. ${describe?.call() ?? ''}',
  );
}

Finder _part(String id) => find.byKey(ValueKey('part-$id'));

Future<void> _openMultipartFixture(
  WidgetTester tester,
  EmbyApi api,
  EmbyItem item,
) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => FilledButton(
            onPressed: () => openMediaPlayback(context, api: api, item: item),
            child: const Text('打开样片'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开样片'));
  await tester.pumpAndSettle();
}

Future<void> _saveCResume(EmbyApi api, MultipartMedia media) =>
    api.multipartHistory.save(
      MultipartSelection(
        media: media,
        mode: MultipartMode.custom,
        queue: [media.parts.last, media.root],
      ),
      'source-C',
      observedSharedPosition: const Duration(minutes: 4),
    );

Object _sharedMultipartStatus(_MultipartFixture fixture) => {
  'Items': [
    for (final id in ['A', 'B', 'C'])
      {
        ...fixture.detail(id),
        'UserData': {
          'PlaybackPositionTicks': 1200000000,
          'LastPlayedDate': '2026-12-03T01:00:00Z',
        },
      },
  ],
};

Object _independentMultipartStatus(
  _MultipartFixture fixture, {
  List<String> ids = const ['A', 'B', 'C'],
}) => {
  'Items': [
    for (final (index, id) in ids.indexed)
      {
        ...fixture.detail(id),
        'UserData': {
          'Key': 'data-$id',
          if (id != 'C') 'Played': id == 'A',
          if (id != 'C') 'PlaybackPositionTicks': 1200000000,
          'LastPlayedDate': '2026-12-03T0$index:00:00Z',
        },
      },
  ],
};

class _MultipartFixture {
  _MultipartFixture({this.container = 'mp4'});
  final String container;
  static const _suffix = {'A': '', 'B': '-part1', 'C': '-part2'};
  Map<String, dynamic> detail(String id) => {
    'Id': id,
    'Name': 'Fixture',
    'Type': 'Movie',
    'Path': '/fixture/Movie${_suffix[id]}.mp4',
    'PartCount': id == 'C' ? 1 : 2,
    'RunTimeTicks': id == 'A' ? 72000000000 : 24000000000,
    'UserData': {'PlaybackPositionTicks': 150000000},
    'MediaSources': [
      if (id == 'A') source('B', grouped: true),
      if (id == 'B') source('A', grouped: true),
      source(id),
    ],
  };
  Map<String, dynamic> source(String id, {bool grouped = false}) => {
    'Id': 'source-$id',
    'ItemId': id,
    'Type': grouped ? 'Grouping' : 'Default',
    'Path': '/fixture/Movie${_suffix[id]}.mp4',
    'Protocol': 'File',
    'Container': container,
    'SupportsDirectPlay': id != 'A',
    'SupportsDirectStream': true,
    'DirectStreamUrl': '/Videos/$id/stream.$container',
    'RunTimeTicks': 24000000000,
  };

  Object response(String path) {
    final id = RegExp(r'/Items/([ABC])(?:/|$)').firstMatch(path)?.group(1);
    if (id != null) {
      final item = detail(id);
      return path.endsWith('/PlaybackInfo')
          ? {
              'PlaySessionId': 'session-$id',
              'MediaSources': item['MediaSources'],
            }
          : item;
    }
    if (path == '/Videos/B/AdditionalParts') {
      return {
        'Items': [detail('C'), detail('C')],
      };
    }
    if (path.endsWith('/AdditionalParts') || path.startsWith('/Users/')) {
      return {'Items': []};
    }
    if (path.startsWith('/Sessions/')) return const {};
    throw StateError('Unexpected fixture route: $path');
  }
}

Response<dynamic> _response(RequestOptions options, dynamic data) =>
    Response<dynamic>(requestOptions: options, data: data, statusCode: 200);

DioException _httpError(RequestOptions options, int statusCode) => DioException(
  requestOptions: options,
  response: Response<dynamic>(
    requestOptions: options,
    statusCode: statusCode,
    data: {'Message': 'HTTP $statusCode'},
  ),
  type: DioExceptionType.badResponse,
);

Map<String, dynamic> _directResponse() => {
  'PlaySessionId': 'play-session',
  'MediaSources': [_source(id: 'direct', directPlay: true)],
};

Map<String, dynamic> _source({
  required String id,
  bool directPlay = false,
  bool directStream = false,
  bool transcode = false,
  String? path,
  String? protocol,
  String container = 'mkv',
  String? directStreamUrl,
  String? transcodingUrl,
  int? runTimeTicks,
  int? size,
  String? liveStreamId,
  int? defaultSubtitleStreamIndex,
  List<Map<String, dynamic>>? mediaStreams,
}) => {
  'Id': id,
  'Name': id,
  'Path': ?path,
  'Protocol': ?protocol,
  'Container': container,
  'Bitrate': 8000000,
  'Size': ?size,
  'RunTimeTicks': ?runTimeTicks,
  'LiveStreamId': ?liveStreamId,
  'SupportsDirectPlay': directPlay,
  'SupportsDirectStream': directStream,
  'SupportsTranscoding': transcode,
  'DirectStreamUrl': ?directStreamUrl,
  'TranscodingUrl': ?transcodingUrl,
  'DefaultSubtitleStreamIndex': ?defaultSubtitleStreamIndex,
  'MediaStreams':
      mediaStreams ??
      [
        {
          'Index': 0,
          'Type': 'Video',
          'Codec': 'h264',
          'Profile': 'High',
          'Level': 41,
          'Width': 1920,
          'Height': 1080,
        },
      ],
};

PlaybackPlan _plan({
  required PlayMethod method,
  required String? playSessionId,
  String? liveStreamId,
}) => PlaybackPlan(
  uri: Uri.parse('https://media.example.test/video'),
  mediaSourceId: 'source-1',
  playSessionId: playSessionId,
  method: method,
  usesServerAuthentication: true,
  mediaStreams: const [],
  transcodingReasons: const [],
  availableMediaSources: const [],
  liveStreamId: liveStreamId,
);

const _session = EmbySession(
  serverUrl: 'https://emby.example.test',
  serverName: 'Test Emby',
  serverId: 'server-1',
  userId: 'user-1',
  username: 'tester',
  accessToken: 'access-token',
  deviceId: 'device-1',
);

const _item = EmbyItem(
  id: 'item-1',
  name: 'Movie',
  type: 'Movie',
  mediaType: 'Video',
  runTimeTicks: 36000000000,
  imageTags: {},
  backdropImageTags: [],
  genres: [],
  userData: EmbyUserData(),
);

const _itemWithoutRuntime = EmbyItem(
  id: 'item-1',
  name: 'Movie',
  type: 'Movie',
  mediaType: 'Video',
  imageTags: {},
  backdropImageTags: [],
  genres: [],
  userData: EmbyUserData(),
);
