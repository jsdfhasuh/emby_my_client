import 'dart:async';
import 'dart:io';
import 'package:emby_my_client/core/diagnostic_log.dart';

import 'package:emby_my_client/data/emby_api.dart';
import 'package:emby_my_client/models/emby_models.dart';
import 'package:emby_my_client/playback/cache/playback_cache_storage.dart';
import 'package:emby_my_client/playback/cache/playback_cache_storage_scope.dart';
import 'package:emby_my_client/ui/library_screen.dart';
import 'package:emby_my_client/playback/multipart_media.dart';
import 'package:emby_my_client/playback/playback_queue.dart';
import 'package:emby_my_client/playback/playback_engine.dart';
import 'package:emby_my_client/playback/playback_controller.dart';
import 'package:emby_my_client/playback/playback_state.dart';
import 'package:emby_my_client/playback/subtitle_problem.dart';
import 'package:emby_my_client/ui/widgets/playback_subtitle_options.dart';
import 'package:emby_my_client/playback/playback_settings.dart';
import 'package:emby_my_client/playback/playback_settings_repository.dart';
import 'package:emby_my_client/playback/playback_settings_scope.dart';
import 'package:emby_my_client/platform/platform_capabilities.dart';
import 'package:emby_my_client/ui/player_playback_backend.dart';
import 'package:emby_my_client/ui/player_screen.dart';
import 'package:emby_my_client/ui/player_system_ui.dart';
import 'package:emby_my_client/ui/widgets/playback_timeline.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' show VideoParams;

import 'shared_preferences_async_test_backend.dart';
import 'support/route_playback_engine.dart';
import 'support/synthetic_playback_origin.dart';

final _diagnostics = <String>[];

void main() {
  testWidgets(
    'production online player closes and recreates a fresh route twice',
    (tester) async {
      final fixture = await _mount(tester);
      VoidCallback? retiredSelection;
      for (var cycle = 0; cycle < 2; cycle++) {
        final engine = await fixture.open(tester);
        if (retiredSelection != null) {
          retiredSelection();
          await _flush(tester);
          expect(engine.subtitleSelections, [null]);
        }
        await _subtitles(tester);
        expect(
          _diagnostics
              .where((line) => line.contains('event=playback_options'))
              .map((line) => RegExp(r'phase=([a-z_]+)').firstMatch(line)![1])
              .toList()
              .reversed
              .take(3)
              .toList()
              .reversed,
          ['entry', 'push_requested', 'mapping'],
        );
        expect(
          _diagnostics.lastWhere((line) => line.contains('phase=entry')),
          contains('open=false released=false controller=true plan=true'),
        );
        final initialState = tester
            .widget<PlaybackSubtitleOptions>(
              find.byType(PlaybackSubtitleOptions),
            )
            .playbackState;
        expect(initialState.phase, PlaybackPhase.ready);
        expect(
          initialState.subtitleSelectionStatus,
          SubtitleSelectionStatus.disabled,
        );
        expect(initialState.subtitleProblem, isNull);
        final row = find.byKey(const ValueKey('native-subtitle-1'));
        retiredSelection = tester.widget<ListTile>(row).onTap;
        await tester.tap(row);
        await _flush(tester);
        expect(engine.subtitleSelections, [null, '1']);
        expect(
          _diagnostics.lastWhere(
            (line) => line.contains('event=playback_options'),
          ),
          contains('phase=closed reason=none mounted=true open=false'),
        );
        expect(find.byType(PlayerScreen), findsOneWidget);
        expect(engine.disposals, 0);
        await _close(tester);
        expect(find.byType(PlayerScreen), findsNothing);
        expect(engine.stops, 1);
        expect(engine.disposals, 1);
        expect(fixture.systemUi.restores, cycle + 1);
        expect(
          find.byKey(const ValueKey('open-generated-player')),
          findsOneWidget,
        );
      }
      expect(fixture.engines, hasLength(2));
      expect(identical(fixture.engines[0], fixture.engines[1]), isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('playback options single tap survives resolving plan', (
    tester,
  ) async {
    final fixture = await _mount(tester);
    final engine = await fixture.open(tester);
    await _subtitles(tester);
    final controller = _optionsController(tester);
    Navigator.of(tester.element(find.byType(BottomSheet))).pop();
    await _flush(tester);
    fixture.origin.holdPlaybackInfo = true;
    final reopening = controller.reconfigure(maxStreamingBitrate: 90000000);
    await _until(
      tester,
      () => controller.state.phase == PlaybackPhase.resolving,
    );
    expect(controller.state.plan, isNull);
    await tester.tap(find.byKey(const ValueKey('player-options')));
    await _flush(tester);
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(
      find.byKey(const ValueKey('playback-options-loading')),
      findsOneWidget,
    );
    expect(find.byType(PlaybackSubtitleOptions), findsNothing);
    fixture.origin.releasePlaybackInfo();
    await _until(tester, () => controller.state.phase == PlaybackPhase.ready);
    await reopening;
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(
      find.byKey(const ValueKey('playback-options-loading')),
      findsNothing,
    );
    await tester.tap(
      find.descendant(of: find.byType(TabBar), matching: find.text('字幕')),
    );
    await _flush(tester);
    await tester.tap(find.byKey(const ValueKey('native-subtitle-2')));
    await _flush(tester);
    expect(find.byType(BottomSheet), findsNothing);
    expect(engine.subtitleSelections.last, '2');
    await _close(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'playback options refresh epoch without accepting stale callback',
    (tester) async {
      final fixture = await _mount(tester);
      final engine = await fixture.open(tester);
      await _subtitles(tester);
      final controller = _optionsController(tester);
      final oldEpoch = controller.subtitleInputEpoch;
      final stale = tester
          .widget<ListTile>(find.byKey(const ValueKey('native-subtitle-1')))
          .onTap!;
      fixture.origin.holdPlaybackInfo = true;
      final reopening = controller.reconfigure(maxStreamingBitrate: 90000000);
      await _until(
        tester,
        () => controller.state.phase == PlaybackPhase.resolving,
      );
      expect(
        find.byKey(const ValueKey('playback-options-loading')),
        findsOneWidget,
      );
      stale();
      await _flush(tester);
      expect(find.byType(BottomSheet), findsOneWidget);
      fixture.origin.releasePlaybackInfo();
      await _until(tester, () => controller.state.phase == PlaybackPhase.ready);
      await reopening;
      expect(controller.subtitleInputEpoch, greaterThan(oldEpoch));
      final selections = engine.subtitleSelections.toList();
      stale();
      await _flush(tester);
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(engine.subtitleSelections, selections);
      await tester.tap(find.byKey(const ValueKey('native-subtitle-2')));
      await _flush(tester);
      expect(find.byType(BottomSheet), findsNothing);
      expect(engine.subtitleSelections.last, '2');
      await _close(tester);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('playback options shows unavailable after resolution fails', (
    tester,
  ) async {
    final fixture = await _mount(tester);
    await fixture.open(tester);
    await _subtitles(tester);
    final controller = _optionsController(tester);
    fixture.origin.holdPlaybackInfo = true;
    fixture.origin.playbackInfoStatus = 503;
    final reopening = controller.reconfigure(maxStreamingBitrate: 90000000);
    await _until(
      tester,
      () => controller.state.phase == PlaybackPhase.resolving,
    );
    fixture.origin.releasePlaybackInfo();
    await _until(tester, () => controller.state.phase == PlaybackPhase.failed);
    await reopening;
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(
      find.byKey(const ValueKey('playback-options-loading')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('playback-options-unavailable')),
      findsOneWidget,
    );
    expect(find.byType(PlaybackSubtitleOptions), findsNothing);
    await _close(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('quick settings closes on the same playback info HTTP 503', (
    tester,
  ) async {
    final fixture = await _mount(tester);
    await fixture.open(tester);
    await _subtitles(tester);
    final controller = _optionsController(tester);
    Navigator.of(tester.element(find.byType(BottomSheet))).pop();
    await _flush(tester);
    await _openQuickRate(tester);
    await _flush(tester);
    expect(_quickSettings, findsOneWidget);
    fixture.origin.holdPlaybackInfo = true;
    fixture.origin.playbackInfoStatus = 503;
    final reopening = controller.reconfigure(maxStreamingBitrate: 90000000);
    await _until(
      tester,
      () => controller.state.phase == PlaybackPhase.resolving,
    );
    expect(_quickSettings, findsOneWidget);
    fixture.origin.releasePlaybackInfo();
    await _until(tester, () => controller.state.phase == PlaybackPhase.failed);
    await reopening;
    await _flush(tester);
    expect(find.byType(BottomSheet), findsNothing);
    expect(_quickSettings, findsNothing);
    expect(
      find.byKey(const ValueKey('player-error-back')).hitTestable(),
      findsOneWidget,
    );
    await _close(tester);
  });

  for (final wide in [false, true]) {
    testWidgets(
      'quick settings holds the HUD during play resume (wide=$wide)',
      (tester) async {
        final fixture = await _mount(
          tester,
          size: wide ? const Size(1040, 600) : const Size(700, 400),
        );
        final engine = await fixture.open(tester);
        await tester.tap(find.byKey(const ValueKey('player-options')));
        await _flush(tester);
        final controller = _optionsController(tester);
        if (wide) {
          await tester.tap(find.byTooltip('关闭面板'));
        } else {
          Navigator.of(tester.element(find.byType(BottomSheet))).pop();
        }
        await _flush(tester);
        await tester.tap(find.byKey(const ValueKey('player-play-pause')));
        await _until(tester, () => !engine.isPlaying);
        await _openQuickRate(tester);
        await _flush(tester);
        expect(_quickSettings, findsOneWidget);
        expect(find.byType(BottomSheet), wide ? findsNothing : findsOneWidget);
        unawaited(controller.play());
        await _until(tester, () => controller.state.isPlaying);
        await tester.pump(const Duration(seconds: 4));
        expect(_quickSettings, findsOneWidget);
        expect(find.byType(PlaybackTimeline), findsOneWidget);
        if (wide) {
          await tester.tap(find.byTooltip('关闭面板'));
        } else {
          Navigator.of(tester.element(_quickSettings)).pop();
        }
        await _flush(tester);
        expect(find.byType(PlaybackTimeline).hitTestable(), findsOneWidget);
        await tester.pump(const Duration(seconds: 4));
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byType(PlaybackTimeline), findsNothing);
        await tester.tapAt(
          tester.getTopLeft(find.byKey(const ValueKey('player-video'))) +
              const Offset(30, 140),
        );
        await _flush(tester);
        await _close(tester);
      },
    );
  }

  testWidgets('the HUD and both option panels display 1.25×', (tester) async {
    final fixture = await _mount(tester);
    final engine = await fixture.open(tester);
    await _chooseQuarterRate(tester);
    expect(engine.rates.last, 1.25);
    await _openQuickMenu(tester);
    expect(find.text('播放速度 1.25×'), findsOneWidget);
    await tester.tap(_quickRate);
    await _flush(tester);
    final ratePick = find.descendant(
      of: _quickSettings,
      matching: find.widgetWithText(ListTile, '1.25×'),
    );
    expect(tester.widget<ListTile>(ratePick).selected, isTrue);
    Navigator.of(tester.element(_quickSettings)).pop();
    await _flush(tester);
    await tester.tap(find.byKey(const ValueKey('player-options')));
    await _flush(tester);
    await tester.tap(
      find.descendant(of: find.byType(TabBar), matching: find.text('播放')),
    );
    await _flush(tester);
    final fullRate = find.byWidgetPredicate(
      (widget) => widget is SegmentedButton<double>,
    );
    final settingsList = find.descendant(
      of: find.byType(TabBarView),
      matching: find.byType(ListView),
    );
    await tester.scrollUntilVisible(
      fullRate,
      150,
      scrollable: find
          .descendant(of: settingsList, matching: find.byType(Scrollable))
          .first,
    );
    expect(tester.widget<SegmentedButton<double>>(fullRate).selected, {1.25});
    expect(
      (await fixture.settings.load(fixture.api.session)).settings.playbackRate,
      1,
    );
    await _close(tester);
    final reopened = await fixture.open(tester);
    expect(reopened.rates.last, 1);
    await _close(tester);
  });

  testWidgets(
    'player controls share the saved orientation across videos and reopening',
    (tester) async {
      final chrome = _OrientationChrome();
      final fixture = await _mount(
        tester,
        capabilities: PlatformCapabilities.ipad,
        chrome: chrome,
        episodeQueue: true,
      );
      final first = await fixture.open(tester);
      expect(chrome.requests, isEmpty);
      first.params.add(const VideoParams(dw: 1920, dh: 1080, rotate: 90));
      expect(chrome.requests.last, _portrait);
      await tester.tap(find.byKey(const ValueKey('player-options')));
      await _flush(tester);
      await tester.tap(
        find.descendant(of: find.byType(TabBar), matching: find.text('播放')),
      );
      await _flush(tester);
      await _selectLandscape(tester);
      expect(chrome.requests.last, _landscape);
      await _close(tester);
      expect(chrome.requests.last, isEmpty);

      chrome.requests.clear();
      final second = await fixture.open(tester);
      second.params.add(const VideoParams(w: 1080, h: 1920));
      expect(chrome.requests, [_landscape]);
      await _openQuickMenu(tester);
      await tester.tap(find.text('屏幕方向'));
      await _flush(tester);
      expect(
        tester.widget<ListTile>(find.widgetWithText(ListTile, '横屏')).selected,
        isTrue,
      );
      await tester.tap(find.text('竖屏'));
      await _flush(tester);
      expect(chrome.requests.last, _portrait);
      expect(
        (await fixture.settings.load(fixture.api.session)).settings.orientation,
        PlaybackOrientation.portrait,
      );
      await _close(tester);

      chrome.requests.clear();
      final reopened = await fixture.open(tester);
      const horizontal = VideoParams(w: 1920, h: 1080);
      reopened.params.add(horizontal);
      expect(chrome.requests, [_portrait]);
      final middle = tester.getCenter(
        find.byKey(const ValueKey('player-video')),
      );
      await tester.dragFrom(
        middle - const Offset(0, 100),
        const Offset(0, -160),
      );
      await _until(
        tester,
        () => fixture.engines.length == 4 && fixture.engines.last.isPlaying,
      );
      fixture.engines.last.params.add(horizontal);
      expect(chrome.requests, [_portrait, _portrait]);
      await _openQuickMenu(tester);
      await tester.tap(find.text('屏幕方向'));
      await _flush(tester);
      await tester.tap(find.text('自动方向'));
      await _flush(tester);
      expect(chrome.requests.last, _landscape);
      expect(
        (await fixture.settings.load(fixture.api.session)).settings.orientation,
        PlaybackOrientation.automatic,
      );
      await _close(tester);
    },
  );

  testWidgets('Android rotation during a pause tap keeps the user intent', (
    tester,
  ) async {
    final fixture = await _mount(
      tester,
      capabilities: PlatformCapabilities.android,
      chrome: _OrientationChrome(),
      size: const Size(390, 844),
    );
    final engine = await fixture.open(tester);
    engine.params.add(const VideoParams(w: 1920, h: 1080));
    final pause = find.byKey(const ValueKey('player-play-pause'));
    await tester.tap(pause);
    // Android can briefly lose focus after pointer-up, before Flutter
    // resolves the single tap against the video double-tap recognizer.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump(const Duration(milliseconds: 200));
    expect(engine.isPlaying, isTrue);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _flush(tester);
    expect(engine.isPlaying, isFalse);

    await tester.tap(pause);
    await _flush(tester);
    expect(engine.isPlaying, isTrue);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(engine.isPlaying, isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _flush(tester);
    await _close(tester);
  });

  testWidgets(
    'Android restores landscape only after PiP and background both end',
    (tester) async {
      final chrome = _OrientationChrome();
      final fixture = await _mount(
        tester,
        capabilities: PlatformCapabilities.android,
        chrome: chrome,
      );
      await fixture.settings.load(fixture.api.session);
      await fixture.settings.patch(
        fixture.api.session,
        const PlaybackSettingsPatch(orientation: PlaybackOrientation.landscape),
      );
      final engine = await fixture.open(tester);
      for (final resumeFirst in [true, false]) {
        await _deliverPip(tester, true);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        chrome.requests.clear();
        engine.params.add(const VideoParams(w: 1080, h: 1920));
        if (resumeFirst) {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          expect(chrome.requests, isEmpty);
          await _deliverPip(tester, false);
        } else {
          await _deliverPip(tester, false);
          expect(chrome.requests, isEmpty);
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
        }
        await _flush(tester);
        expect(chrome.requests, [_landscape]);
      }
      await tester.tapAt(
        tester.getTopLeft(find.byKey(const ValueKey('player-video'))) +
            const Offset(30, 140),
      );
      await _flush(tester);
      await _close(tester);
      expect(chrome.requests.last, _portrait);
    },
  );

  testWidgets(
    'automatic orientation retries failures and resets on a new episode',
    (tester) async {
      final chrome = _OrientationChrome();
      final fixture = await _mount(
        tester,
        capabilities: PlatformCapabilities.ipad,
        chrome: chrome,
        episodeQueue: true,
      );
      final first = await fixture.open(tester);
      chrome.requests.clear();
      const vertical = VideoParams(w: 1080, h: 1920);
      chrome.rejectNext = true;
      first.params.add(vertical);
      await tester.pump();
      first.params.add(vertical);
      first.params.add(vertical);
      expect(chrome.requests, [_portrait, _portrait]);
      first.positions.add(const Duration(seconds: 4));
      await tester.pump();
      await tester.pump(const Duration(seconds: 11));
      await _until(
        tester,
        () => fixture.engines.length == 2 && fixture.engines.last.isPlaying,
      );
      expect(chrome.requests, [_portrait, _portrait]);
      final second = fixture.engines.last;
      second.params.add(const VideoParams(w: 1920, h: 1080));
      expect(chrome.requests.last, _landscape);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      second.params.add(vertical);
      expect(chrome.requests.last, _landscape);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _flush(tester);
      expect(chrome.requests.last, _portrait);
      second.params.add(const VideoParams(w: 1920, h: 1080));
      expect(chrome.requests.last, _landscape);
      await _close(tester);
    },
  );

  testWidgets('quick ratio saves and Android PiP closes just the panel', (
    tester,
  ) async {
    final fixture = await _mount(
      tester,
      capabilities: PlatformCapabilities.android,
    );
    await fixture.open(tester);
    final fit = find.byKey(const ValueKey('player-quick-fit'));
    await _openQuickMenu(tester);
    await tester.tap(fit);
    await _flush(tester);
    await tester.tap(
      find.descendant(of: _quickSettings, matching: find.text('裁剪')),
    );
    await _flush(tester);
    expect(
      (await fixture.settings.load(fixture.api.session)).settings.videoFit,
      'cover',
    );

    await _openQuickMenu(tester);
    await tester.tap(fit);
    await _flush(tester);
    expect(_quickSettings, findsOneWidget);
    await _deliverPip(tester, true);
    await _flush(tester);
    expect(_quickSettings, findsNothing);
    expect(find.byType(PlayerScreen), findsOneWidget);
    expect(find.byType(PlaybackTimeline), findsNothing);
    await _deliverPip(tester, false);
    await tester.pump();
    await tester.tapAt(
      tester.getTopLeft(find.byKey(const ValueKey('player-video'))) +
          const Offset(30, 140),
    );
    await _flush(tester);
    await _close(tester);
  });

  testWidgets(
    'folder playback starts at the tapped video, seeks, swipes and pages in order',
    (tester) async {
      final fixture = await _mount(tester, episodeQueue: true);
      final pages = <int>[];
      final refreshed = <String>{};
      final entries = [
        {'Id': 'earlier', 'Name': 'Earlier', 'Type': 'Video'},
        {'Id': 'generated', 'Name': 'Tapped', 'Type': 'Video'},
        {'Id': 'subfolder', 'Name': 'Folder', 'Type': 'Folder'},
        for (var i = 3; i < 120; i++)
          {'Id': 'photo-$i', 'Name': 'Photo', 'Type': 'Photo'},
        {'Id': 'generated-next', 'Name': 'Later', 'Type': 'Video'},
      ];
      fixture.origin.itemsResponse = (uri) {
        final query = uri.queryParameters;
        if (query['Ids'] case final ids?) {
          refreshed.addAll(ids.split(','));
          return {
            'Items': entries
                .where((entry) => refreshed.contains(entry['Id']))
                .toList(),
          };
        }
        if (query['ParentId'] != 'folder') {
          return {'Items': [], 'TotalRecordCount': 0};
        }
        final start = int.parse(query['StartIndex']!);
        pages.add(start);
        return {
          'Items': entries.skip(start).take(60).toList(),
          'TotalRecordCount': entries.length,
        };
      };
      await tester.pumpWidget(
        PlayerPlaybackBackendScope(
          create: () {
            final engine = _Engine();
            fixture.engines.add(engine);
            return PlayerPlaybackBackend(
              engine: engine,
              buildVideo: (_) => const SizedBox.expand(),
            );
          },
          child: PlaybackSettingsRepositoryScope(
            repository: fixture.settings,
            child: PlaybackCacheStorageScope(
              storage: PlatformPlaybackCacheStorage(
                rootResolver: () async => fixture.directory,
                freeBytesResolver: (_) async => 1000000000,
              ),
              child: MaterialApp(
                home: LibraryBrowseScreen.directory(
                  api: fixture.api,
                  view: EmbyItem.fromJson({
                    'Id': 'folder',
                    'Type': 'Folder',
                    'Name': 'Folder',
                  }),
                ),
              ),
            ),
          ),
        ),
      );
      final card = find.byKey(const ValueKey('library-group-generated'));
      await _until(tester, () => card.hitTestable().evaluate().isNotEmpty);
      await tester.tap(card);
      await _until(
        tester,
        () => fixture.engines.isNotEmpty && fixture.engines.last.isPlaying,
      );
      final player = tester.widget<PlayerScreen>(find.byType(PlayerScreen));
      final queue = player.queue! as FolderPlaybackQueue;
      expect(player.item.id, 'generated');
      expect(queue.items.map((item) => item.id), ['earlier', 'generated']);
      expect(pages, [0]);
      expect(queue.hasDeferredItems, isTrue);
      final first = fixture.engines.single;
      first.positions.add(const Duration(seconds: 4));
      await tester.pump();
      expect(find.text('10 秒后播放下一集'), findsNothing);
      final viewport = tester.getRect(
        find.byKey(const ValueKey('player-video')),
      );
      final middle = viewport.center - const Offset(0, 100);
      await tester.dragFrom(middle, const Offset(-110, 0));
      await _flush(tester);
      expect(first.seeks, isNotEmpty);
      await tester.dragFrom(middle, const Offset(0, -36));
      final cancelled = await tester.startGesture(middle);
      await cancelled.moveBy(const Offset(0, -130));
      await cancelled.cancel();
      await _flush(tester);
      expect(pages, [0]);
      expect(fixture.engines, hasLength(1));
      await tester.dragFrom(middle, const Offset(0, -160));
      await _until(
        tester,
        () => fixture.engines.length == 2 && fixture.engines.last.isPlaying,
      );
      expect(pages, [0, 60, 120]);
      expect(queue.items.map((item) => item.id), [
        'earlier',
        'generated',
        'generated-next',
      ]);
      expect(queue.currentItemId, 'generated-next');
      expect(first.disposals, 1);
      await tester.tap(find.text('视频列表'));
      await _flush(tester);
      expect(find.text('Earlier'), findsOneWidget);
      expect(find.text('Tapped'), findsOneWidget);
      expect(find.text('Later'), findsOneWidget);
      expect(find.text('Photo'), findsNothing);
      Navigator.of(tester.element(find.byType(BottomSheet))).pop();
      await _flush(tester);
      await tester.dragFrom(middle, const Offset(0, 160));
      await _until(
        tester,
        () => fixture.engines.length == 3 && fixture.engines.last.isPlaying,
      );
      expect(queue.currentItemId, 'generated');
      await _close(tester);
      await _until(tester, () => refreshed.isNotEmpty);
      expect(refreshed, {'generated', 'generated-next'});
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('folder autoplay has no idle or clip-count prompt by default', (
    tester,
  ) async {
    final fixture = await _mount(tester, folderQueue: true);
    await fixture.open(tester);
    await tester.pump(const Duration(minutes: 15));
    for (var i = 2; i <= 5; i++) {
      fixture.finishVideo();
      await fixture.waitForVideo(tester, i);
      expect(find.text('还在观看吗？'), findsNothing);
    }
    await _close(tester);
  });

  testWidgets('idle confirmation follows user activity across folder videos', (
    tester,
  ) async {
    final fixture = await _mount(tester, folderQueue: true);
    await fixture.enableIdleConfirmation();
    await fixture.open(tester);
    await tester.pump(const Duration(minutes: 14));
    await tester.tapAt(
      tester.getTopLeft(find.byKey(const ValueKey('player-video'))) +
          const Offset(30, 140),
    );
    await tester.pump(const Duration(minutes: 2));
    fixture.finishVideo();
    await fixture.waitForVideo(tester, 2);
    expect(find.text('还在观看吗？'), findsNothing);

    await tester.pump(const Duration(minutes: 13));
    expect(find.text('还在观看吗？'), findsNothing);
    fixture.finishVideo();
    await _until(tester, () => find.text('还在观看吗？').evaluate().isNotEmpty);
    expect(fixture.engines, hasLength(2));
    await tester.tap(find.text('继续播放'));
    await fixture.waitForVideo(tester, 3);
    fixture.finishVideo();
    await fixture.waitForVideo(tester, 4);

    await tester.pump(const Duration(minutes: 15));
    fixture.finishVideo();
    await _until(
      tester,
      () => find.text('暂停连播').hitTestable().evaluate().isNotEmpty,
    );
    await tester.tap(find.text('暂停连播'));
    await _flush(tester);
    await tester.pump(const Duration(seconds: 15));
    expect(find.text('还在观看吗？'), findsNothing);
    expect(fixture.engines, hasLength(4));
    expect(
      _diagnostics.where((line) => line.contains('event=continue_watching_')),
      orderedEquals([
        contains('continue_watching_shown'),
        contains('continue_watching_accepted'),
        contains('continue_watching_shown'),
        contains('continue_watching_paused'),
      ]),
    );
    await tester.binding.handlePopRoute();
    await _until(tester, () => find.byType(PlayerScreen).evaluate().isEmpty);
  });

  testWidgets('idle confirmation is skipped at the end of the queue', (
    tester,
  ) async {
    final fixture = await _mount(tester);
    await fixture.enableIdleConfirmation();
    await fixture.open(tester);
    await tester.pump(const Duration(minutes: 15));
    fixture.finishVideo();
    await _until(tester, () => find.byType(PlayerScreen).evaluate().isEmpty);
    expect(find.text('还在观看吗？'), findsNothing);
    expect(fixture.engines, hasLength(1));
  });

  testWidgets('a single episode advances when the countdown expires', (
    tester,
  ) async {
    final chrome = _OrientationChrome();
    final fixture = await _mount(
      tester,
      episodeQueue: true,
      capabilities: PlatformCapabilities.android,
      chrome: chrome,
    );
    await fixture.settings.load(fixture.api.session);
    await fixture.settings.patch(
      fixture.api.session,
      const PlaybackSettingsPatch(orientation: PlaybackOrientation.landscape),
    );
    final engine = await fixture.open(tester);
    chrome.requests.clear();
    engine.positions.add(const Duration(seconds: 4));
    await tester.pump();
    expect(find.text('10 秒后播放下一集'), findsOneWidget);
    expect(find.text('跳过片尾'), findsNothing);
    await tester.pump(const Duration(seconds: 11));
    await _until(
      tester,
      () => fixture.engines.length == 2 && fixture.engines.last.isPlaying,
    );
    expect(
      fixture.origin.requests.any(
        (path) => path.contains('/generated-next/PlaybackInfo'),
      ),
      isTrue,
    );
    fixture.engines.last.params.add(const VideoParams(w: 1080, h: 1920));
    expect(chrome.requests, [_landscape]);
    await _close(tester);
  });

  testWidgets(
    'multipart credits and next actions share space and wait for EOF',
    (tester) async {
      final fixture = await _mount(
        tester,
        episodeQueue: true,
        multipart: true,
        size: const Size(750, 430),
        textScale: 2,
      );
      await fixture.open(tester);
      await _chooseQuarterRate(tester);
      await tester.tap(find.byTooltip('下一段'));
      await _until(
        tester,
        () => fixture.engines.length == 2 && fixture.engines.last.isPlaying,
      );
      final lastPart = fixture.engines.last;
      expect(lastPart.rates.last, 1.25);
      lastPart.positions.add(const Duration(seconds: 4));
      await tester.pump();
      final skip = find.text('跳过片尾');
      final upcoming = find.text('播完后播放下一项');
      expect(skip.hitTestable(), findsOneWidget);
      expect(find.text('取消').hitTestable(), findsOneWidget);
      expect(find.text('立即播放').hitTestable(), findsOneWidget);
      expect(
        tester.getRect(skip).bottom,
        lessThan(tester.getRect(upcoming).top),
      );
      expect(
        tester.getRect(upcoming).bottom,
        lessThan(tester.getRect(find.byType(PlaybackTimeline)).top),
      );
      await _openQuickRate(tester);
      await _flush(tester);
      expect(_quickSettings, findsOneWidget);
      expect(
        tester.getRect(skip).right,
        lessThanOrEqualTo(
          tester.getRect(find.byKey(const ValueKey('player-video'))).right,
        ),
      );
      await tester.tap(find.byTooltip('关闭面板'));
      await _flush(tester);
      await tester.pump(const Duration(seconds: 11));
      expect(fixture.engines, hasLength(2));
      expect(lastPart.isPlaying, isTrue);
      expect(find.byType(PlaybackTimeline), findsNothing);
      expect(skip.hitTestable(), findsOneWidget);
      await tester.tap(skip);
      await _flush(tester);
      expect(lastPart.seeks.last, const Duration(seconds: 8));
      expect(fixture.engines, hasLength(2));
      await tester.tapAt(
        tester.getTopLeft(find.byKey(const ValueKey('player-video'))) +
            const Offset(30, 140),
      );
      await _flush(tester);
      await _openQuickRate(tester);
      await _flush(tester);
      final staleRate = tester
          .widget<ListTile>(
            find.descendant(
              of: _quickSettings,
              matching: find.widgetWithText(ListTile, '1.25×'),
            ),
          )
          .onTap!;
      lastPart.positions.add(const Duration(seconds: 12));
      lastPart.completion.add(true);
      await _until(
        tester,
        () => fixture.engines.length == 3 && fixture.engines.last.isPlaying,
      );
      expect(_quickSettings, findsNothing);
      staleRate();
      expect(fixture.engines.last.rates.last, 1);
      await _close(tester);
    },
  );

  testWidgets('stale subtitle sheet cannot select against a new input epoch', (
    tester,
  ) async {
    final fixture = await _mount(tester);
    final engine = await fixture.open(tester);
    await _subtitles(tester);
    final oldOptions = tester.widget<PlaybackSubtitleOptions>(
      find.byType(PlaybackSubtitleOptions),
    );
    engine.inputEpoch++;
    await HttpOverrides.runZoned(() async {
      oldOptions.onSelect(5);
      await _flush(tester);
    }, createHttpClient: SyntheticPlaybackOrigin.fixtureClient);
    expect(
      fixture.origin.requests.where((p) => p.contains('/Subtitles/')),
      isEmpty,
    );
    expect(engine.externalUris, isEmpty);
    expect(engine.subtitleSelections, [null]);
    expect(find.byType(BottomSheet), findsOneWidget);
    Navigator.of(tester.element(find.byType(BottomSheet))).pop();
    await _flush(tester);
    await _subtitles(tester);
    await _external(tester);
    await _until(tester, () => engine.externalUris.length == 1);
    expect(
      fixture.origin.requests.where((p) => p.contains('/Subtitles/')),
      hasLength(1),
    );
    await _close(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'production route lifecycle interrupts playback and explicit UI resumes',
    (tester) async {
      final fixture = await _mount(tester);
      final engine = await fixture.open(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await _flush(tester);
      expect(engine.lifecyclePauses, greaterThanOrEqualTo(1));
      expect(engine.isPlaying, isFalse);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _flush(tester);
      expect(engine.lifecycleResumes, 1);
      expect(engine.isPlaying, isFalse);
      await tester.tap(find.byKey(const ValueKey('player-play-pause')));
      await _flush(tester);
      expect(engine.isPlaying, isTrue);
      final slider = find.descendant(
        of: find.byType(PlaybackTimeline),
        matching: find.byType(Slider),
      );
      final gesture = await tester.startGesture(tester.getCenter(slider));
      await gesture.moveBy(const Offset(100, 0));
      await tester.pump();
      expect(find.byType(PlaybackTimeline), findsOneWidget);
      expect(
        find.byKey(const ValueKey('horizontal-seek-preview-timeline')),
        findsNothing,
      );
      expect(
        find.byKey(const PageStorageKey('player-hud-actions')),
        findsNothing,
      );
      await gesture.up();
      await _flush(tester);
      expect(engine.seeks, isNotEmpty);
      await _close(tester);
      expect(engine.disposals, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'delayed external response after exit cannot attach to reopened route',
    (tester) async {
      final fixture = await _mount(tester);
      fixture.origin.holdSubtitle = true;
      final old = await fixture.open(tester);
      await _subtitles(tester);
      await _external(tester);
      await _until(
        tester,
        () => fixture.origin.requests.any((p) => p.contains('/Subtitles/')),
      );
      await _close(tester);
      expect(old.disposals, 1);
      expect(old.externalUris, isEmpty);
      fixture.origin.holdSubtitle = false;
      final current = await fixture.open(tester);
      expect(current.externalUris, isEmpty);
      final oldRequests = fixture.origin.requests
          .where((p) => p.contains('/Subtitles/'))
          .length;
      fixture.origin.releaseSubtitle();
      await _flush(tester);
      expect(old.externalUris, isEmpty);
      expect(current.externalUris, isEmpty);
      expect(current.subtitleSelections, [null]);
      expect(
        fixture.origin.requests.where((p) => p.contains('/Subtitles/')),
        hasLength(oldRequests),
      );
      await _subtitles(tester);
      await _external(tester);
      await _until(tester, () => current.externalUris.isNotEmpty);
      expect(
        fixture.origin.requests.where((p) => p.contains('/Subtitles/')).length,
        greaterThan(oldRequests),
      );
      final file = File.fromUri(current.externalUris.single);
      expect(await tester.runAsync(file.exists), isTrue);
      expect(old.externalUris, isEmpty);
      expect(current.disposals, 0);
      await _close(tester);
      expect(current.disposals, 1);
      expect(await tester.runAsync(file.exists), isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'attributed native subtitle decoder failure leaves video and UI usable',
    (tester) async {
      final fixture = await _mount(tester);
      final engine = await fixture.open(tester);
      await _subtitles(tester);
      await tester.tap(find.byKey(const ValueKey('native-subtitle-1')));
      await _flush(tester);
      engine.errors.add('No decoder found for hdmv_pgs_subtitle');
      await _flush(tester);
      await _subtitles(tester);
      final state = tester
          .widget<PlaybackSubtitleOptions>(find.byType(PlaybackSubtitleOptions))
          .playbackState;
      expect(state.phase, PlaybackPhase.ready);
      expect(state.subtitleProblem?.kind, SubtitleProblemKind.unsupported);
      expect(state.subtitleSelectionStatus, SubtitleSelectionStatus.failed);
      expect(engine.isPlaying, isTrue);
      expect(engine.disposals, 0);
      expect(
        find.byKey(const ValueKey('subtitle-export-diagnostics')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('native-subtitle-2')));
      await _flush(tester);
      expect(engine.subtitleSelections.last, '2');
      expect(engine.isPlaying, isTrue);
      await _close(tester);
      expect(engine.disposals, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'HTTP subtitle failure leaves production route usable for retry',
    (tester) async {
      final fixture = await _mount(tester);
      fixture.origin.subtitleStatus = 503;
      final engine = await fixture.open(tester);
      await _subtitles(tester);
      await _external(tester);
      await _flush(tester);
      expect(find.byType(PlayerScreen), findsOneWidget);
      expect(engine.isPlaying, isTrue);
      expect(engine.externalUris, isEmpty);
      expect(engine.disposals, 0);
      expect(
        fixture.origin.requests.any((p) => p.contains('/Subtitles/')),
        isTrue,
      );
      expect(_diagnostics.any((line) => line.contains('http=503')), isTrue);
      fixture.origin.subtitleStatus = 200;
      await _subtitles(tester);
      await _external(tester);
      await _until(tester, () => engine.externalUris.length == 1);
      await _close(tester);
      expect(engine.disposals, 1);
      expect(tester.takeException(), isNull);
    },
  );
}

PlaybackController _optionsController(WidgetTester tester) => tester
    .widgetList<ListenableBuilder>(find.byType(ListenableBuilder))
    .map((widget) => widget.listenable)
    .whereType<PlaybackController>()
    .first;

Future<void> _subtitles(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('player-options')));
  await _flush(tester);
  await tester.tap(
    find.descendant(of: find.byType(TabBar), matching: find.text('字幕')),
  );
  await _flush(tester);
}

Future<void> _external(WidgetTester tester) async {
  final row = find.byKey(const ValueKey('server-subtitle-5-3'));
  final subtitleScrollable = find.descendant(
    of: find.byType(PlaybackSubtitleOptions),
    matching: find.byType(Scrollable),
  );
  expect(subtitleScrollable, findsOneWidget);
  await tester.scrollUntilVisible(row, 200, scrollable: subtitleScrollable);
  await Scrollable.ensureVisible(tester.element(row), alignment: .5);
  await tester.pump();
  expect(row.hitTestable(), findsOneWidget);
  expect(tester.widget<ListTile>(row).onTap, isNotNull);
  // SourceHttpInput creates its own client. Keep real generated-origin I/O
  // confined to this interaction; the widget binding otherwise returns HTTP 400.
  await HttpOverrides.runZoned(() async {
    await tester.tap(row);
    await _flush(tester);
  }, createHttpClient: SyntheticPlaybackOrigin.fixtureClient);
}

Future<void> _flush(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump(const Duration(milliseconds: 40));
  }
}

final _quickRate = find.byKey(const ValueKey('player-quick-rate'));
final _quickSettings = find.byKey(const ValueKey('player-quick-panel'));

Future<void> _deliverPip(WidgetTester tester, bool active) {
  const channel = MethodChannel('emby_my_client/picture_in_picture');
  return tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    channel.name,
    channel.codec.encodeMethodCall(MethodCall('pipModeChanged', active)),
    null,
  );
}

Future<void> _selectLandscape(WidgetTester tester) async {
  final tile = find.byKey(const ValueKey('player-orientation'));
  final list = find.descendant(
    of: find.byType(TabBarView),
    matching: find.byType(ListView),
  );
  await tester.scrollUntilVisible(
    tile,
    150,
    scrollable: find
        .descendant(of: list, matching: find.byType(Scrollable))
        .first,
  );
  Set<PlaybackOrientation> selection() =>
      tester.widget<SegmentedButton<PlaybackOrientation>>(tile).selected;
  expect(selection(), {PlaybackOrientation.automatic});
  await tester.tap(find.descendant(of: tile, matching: find.text('横屏')));
  await _flush(tester);
  expect(selection(), {PlaybackOrientation.landscape});
}

Future<void> _openQuickMenu(WidgetTester tester) async {
  await tester.longPress(find.byKey(const ValueKey('player-options')));
  await _flush(tester);
}

Future<void> _openQuickRate(WidgetTester tester) async {
  await _openQuickMenu(tester);
  await tester.tap(_quickRate);
}

Future<void> _chooseQuarterRate(WidgetTester tester) async {
  await _openQuickRate(tester);
  await _flush(tester);
  final option = find.descendant(
    of: _quickSettings,
    matching: find.text('1.25×'),
  );
  await tester.ensureVisible(option);
  await tester.tap(option);
  await _flush(tester);
}

Future<void> _until(WidgetTester tester, bool Function() check) async {
  for (var i = 0; i < 50; i++) {
    if (check()) return;
    await _flush(tester);
  }
  fail(
    'Synthetic route did not reach expected state; diagnostics=${_diagnostics.reversed.take(15).toList()}',
  );
}

Future<void> _close(WidgetTester tester) async {
  if (find.byType(BottomSheet).evaluate().isNotEmpty) {
    Navigator.of(tester.element(find.byType(BottomSheet))).pop();
    await _flush(tester);
  }
  final errorReturn = find.byKey(const ValueKey('player-error-back'));
  final back = errorReturn.evaluate().isNotEmpty
      ? errorReturn
      : find.byKey(const ValueKey('player-back'));
  expect(back.hitTestable(), findsOneWidget);
  await tester.tap(back);
  await _until(tester, () => find.byType(PlayerScreen).evaluate().isEmpty);
}

Future<_Fixture> _mount(
  WidgetTester tester, {
  Size size = const Size(860, 700),
  double textScale = 1,
  bool episodeQueue = false,
  bool folderQueue = false,
  bool multipart = false,
  PlatformCapabilities capabilities = PlatformCapabilities.unsupported,
  PlayerSystemChrome? chrome,
}) async {
  if (chrome != null) {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  }
  _diagnostics.clear();
  DiagnosticLog.instance.setTestSink(_diagnostics.add);
  if (multipart) {
    final preferences = SharedPreferencesAsyncTestBackend.install();
    addTearDown(preferences.restore);
  }
  await tester.binding.setSurfaceSize(size);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  late final _Fixture fixture;
  await tester.runAsync(() async {
    final origin = await SyntheticPlaybackOrigin.start(
      await File('test/fixtures/subtitles/synthetic-pgs.mkv').readAsBytes(),
    );
    fixture = _Fixture(
      origin,
      origin.createApi(),
      await Directory.systemTemp.createTemp('player-route-regression-'),
    );
  });
  final (queue, parts) = episodeQueue || folderQueue
      ? _queueFixture(fixture, multipart: multipart, folderQueue: folderQueue)
      : (null, null);
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await _flush(tester);
    await tester.runAsync(() async {
      await fixture.api.dispose();
      await fixture.origin.close();
      await fixture.directory.delete(recursive: true);
    });
    // The repository futures belong to the widget fake zone; await them here,
    // not inside runAsync where that zone cannot deliver their microtasks.
    final settingsDisposed = fixture.settings.dispose();
    await tester.pump();
    await settingsDisposed;
    DiagnosticLog.instance.setTestSink(null);
    await tester.binding.setSurfaceSize(null);
  });
  await tester.pumpWidget(
    PlayerPlaybackBackendScope(
      create: () {
        final engine = _Engine();
        fixture.engines.add(engine);
        return PlayerPlaybackBackend(
          engine: engine,
          videoParams: engine.params.stream,
          buildVideo: (_) => const ColoredBox(color: Colors.black),
        );
      },
      child: PlaybackSettingsRepositoryScope(
        repository: fixture.settings,
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: FilledButton(
                  key: const ValueKey('open-generated-player'),
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => PlayerScreen(
                        api: fixture.api,
                        item: fixture.origin.item,
                        queue: queue,
                        multipart: parts,
                        capabilities: capabilities,
                        systemControls: _Controls(),
                        systemUiController: chrome == null
                            ? fixture.systemUi
                            : DefaultPlayerSystemUiController(
                                capabilities: capabilities,
                                chrome: chrome,
                              ),
                        cacheStorage: PlatformPlaybackCacheStorage(
                          rootResolver: () async => fixture.directory,
                          freeBytesResolver: (_) async => 1000000000,
                        ),
                      ),
                    ),
                  ),
                  child: const Text('Open generated player'),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await _flush(tester);
  return fixture;
}

(PlaybackQueue, MultipartSelection?) _queueFixture(
  _Fixture fixture, {
  required bool multipart,
  required bool folderQueue,
}) {
  final origin = fixture.origin;
  Map<String, dynamic> video(String id, {bool credits = false}) => {
    'Id': id,
    'Name': id,
    'Type': folderQueue ? 'Video' : 'Episode',
    'Path': '/generated/$id.mkv',
    'RunTimeTicks': 120000000,
    'MediaSources': [
      {
        ...origin.source,
        'Id': '$id-source',
        'ItemId': id,
        'Path': '/generated/$id.mkv',
      },
    ],
    if (credits)
      'Chapters': [
        {
          'Name': 'Credits',
          'StartPositionTicks': 40000000,
          'MarkerType': 'CreditsStart',
        },
        {
          'Name': 'End credits',
          'StartPositionTicks': 80000000,
          'MarkerType': 'CreditsEnd',
        },
      ],
  };
  if (folderQueue) {
    final items = [
      video('generated'),
      for (var i = 2; i <= 5; i++) video('clip-$i'),
    ];
    for (final item in items) {
      origin.itemOverrides[item['Id'] as String] = item;
    }
    return (
      FolderPlaybackQueue(
        api: fixture.api,
        initialItems: items.map(EmbyItem.fromJson).toList(),
        hasMore: false,
        loadPage: () async => (videos: <EmbyItem>[], hasMore: false),
      ),
      null,
    );
  }
  final next = video('generated-next');
  final part = video('generated-part', credits: true);
  origin.itemOverrides.addAll({
    'generated': video('generated', credits: !multipart),
    'generated-next': next,
    if (multipart) 'generated-part': part,
  });
  final root = origin.item;
  final queue = PlaybackQueue(
    api: fixture.api,
    initialItems: [root, EmbyItem.fromJson(next)],
  );
  if (!multipart) return (queue, null);
  final media = MultipartMedia(
    root: root,
    parts: [root, EmbyItem.fromJson(part)],
  );
  return (
    queue,
    MultipartSelection(
      media: media,
      mode: MultipartMode.all,
      queue: media.parts,
    ),
  );
}

class _Fixture {
  _Fixture(this.origin, this.api, this.directory);
  final SyntheticPlaybackOrigin origin;
  final EmbyApi api;
  final Directory directory;
  final engines = <_Engine>[];
  final systemUi = _SystemUi();
  final settings = PlaybackSettingsRepository(storage: _Storage());

  Future<void> enableIdleConfirmation() async {
    await settings.load(api.session);
    await settings.patch(
      api.session,
      const PlaybackSettingsPatch(continuousPlaybackIdleMinutes: 15),
    );
  }

  void finishVideo() {
    engines.last.positions.add(const Duration(seconds: 12));
    engines.last.completion.add(true);
  }

  Future<void> waitForVideo(WidgetTester tester, int number) async {
    await _until(
      tester,
      () =>
          engines.length == number &&
          engines.last.isPlaying &&
          engines.last.subtitleSelections.isNotEmpty,
    );
    await _flush(tester);
  }

  Future<_Engine> open(WidgetTester tester) async {
    final previousRoutes = engines.length;
    await tester.tap(find.byKey(const ValueKey('open-generated-player')));
    await _until(
      tester,
      () =>
          engines.length == previousRoutes + 1 &&
          engines.last.isPlaying &&
          engines.last.subtitleSelections.isNotEmpty,
    );
    await _flush(tester);
    expect(find.byType(PlayerScreen), findsOneWidget);
    expect(engines.last.subtitleSelections, [null]);
    return engines.last;
  }
}

class _Engine extends RoutePlaybackEngine
    implements PlaybackNativeResourceOwner, SubtitleInputEpochProvider {
  int inputEpoch = 0;
  @override
  int get subtitleInputEpoch => inputEpoch;
  final _nativeReleases = <Future<void> Function()>[];
  final errors = StreamController<String>.broadcast(sync: true);
  final params = StreamController<VideoParams>.broadcast(sync: true);
  @override
  Stream<String> get errorStream => errors.stream;
  @override
  void retainUntilNativeDisposal(Future<void> Function() release) {
    _nativeReleases.add(release);
  }

  @override
  Future<void> dispose() async {
    await super.dispose();
    await errors.close();
    await params.close();
    for (final release in _nativeReleases) {
      await release();
    }
    _nativeReleases.clear();
  }

  @override
  Future<void> stop() async {
    inputEpoch++;
    await super.stop();
  }

  final externalUris = <Uri>[];
  final seeks = <Duration>[];
  final rates = <double>[];
  int lifecyclePauses = 0;
  int lifecycleResumes = 0;
  @override
  Future<void> open(
    Uri uri, {
    required Map<String, String> headers,
    required bool play,
  }) async {
    inputEpoch++;
    openedUri = uri;
    durations.add(const Duration(seconds: 12));
    subtitles.add(const [
      EngineTrack(
        id: '1',
        title: 'PGS ALPHA',
        language: 'eng',
        codec: 'hdmv_pgs_subtitle',
      ),
      EngineTrack(
        id: '2',
        title: 'PGS BETA',
        language: 'eng',
        codec: 'hdmv_pgs_subtitle',
      ),
      EngineTrack(id: '3', title: 'TEXT', language: 'eng', codec: 'ass'),
    ]);
    if (play) await this.play();
  }

  @override
  Future<void> seek(Duration position) async {
    seeks.add(position);
    await super.seek(position);
  }

  @override
  Future<void> setRate(double rate) async => rates.add(rate);

  @override
  Future<void> loadExternalSubtitle(
    Uri uri, {
    String? title,
    String? language,
  }) async {
    externalUris.add(uri);
  }

  @override
  Future<void> quiesceForLifecycle() async {
    lifecyclePauses++;
    await pause();
  }

  @override
  Future<void> resumeFromLifecycleQuiescence() async {
    lifecycleResumes++;
  }
}

class _Storage implements PlaybackSettingsStorage {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

const _landscape = [
  DeviceOrientation.landscapeLeft,
  DeviceOrientation.landscapeRight,
];
const _portrait = [DeviceOrientation.portraitUp];

class _OrientationChrome implements PlayerSystemChrome {
  final requests = <List<DeviceOrientation>>[];
  bool rejectNext = false;

  @override
  Future<void> setEnabledSystemUIMode(SystemUiMode mode) async {}

  @override
  Future<void> setPreferredOrientations(
    List<DeviceOrientation> orientations,
  ) async {
    requests.add(orientations);
    if (rejectNext) {
      rejectNext = false;
      throw StateError('orientation unavailable');
    }
  }
}

class _SystemUi implements PlayerSystemUiController {
  int restores = 0;
  @override
  Future<void> enterPlayback() async {}
  @override
  Future<void> applyVideoOrientation({required bool portrait}) async {}
  @override
  Future<void> restoreAfterPlayback() async {
    restores++;
  }
}

class _Controls implements PlayerSystemControls {
  @override
  Future<double> readBrightness() async => .5;
  @override
  Future<double> readVolume() async => .5;
  @override
  Future<void> setBrightness(double value) async {}
  @override
  Future<void> setVolume(double value) async {}
  @override
  Future<void> resetBrightness() async {}
}
