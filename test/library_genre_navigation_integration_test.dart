import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:emby_my_client/data/emby_api.dart';
import 'package:emby_my_client/library/library_alphabet_filter.dart';
import 'package:emby_my_client/library/library_browse_state.dart';
import 'package:emby_my_client/library/library_content_profile.dart';
import 'package:emby_my_client/library/library_genre_resolver.dart';
import 'package:emby_my_client/library/library_root_resolver.dart';
import 'package:emby_my_client/models/emby_models.dart';
import 'package:emby_my_client/platform/platform_capabilities.dart';
import 'package:emby_my_client/playback/cache/playback_cache_storage_scope.dart';
import 'package:emby_my_client/playback/playback_settings_scope.dart';
import 'package:emby_my_client/realtime/emby_websocket_client.dart';
import 'package:emby_my_client/settings/library_category_settings.dart';
import 'package:emby_my_client/state/app_controller.dart';
import 'package:emby_my_client/ui/home_shell.dart';
import 'package:emby_my_client/ui/home_shell_navigation.dart';
import 'package:emby_my_client/ui/item_detail_screen.dart';
import 'package:emby_my_client/ui/library_screen.dart';
import 'package:emby_my_client/ui/player_screen.dart';
import 'package:emby_my_client/ui/widgets/media_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';

import 'shared_preferences_async_test_backend.dart';

const _genreNavigationChildEnvironment = 'EMBY_GENRE_NAVIGATION_CHILD';
const _pendingPlayerTestName =
    'pending genre navigation cannot cover the real player route';
const _facetDetailPlayerTestName =
    'facet detail playback returns with pagination and position intact';
const _facetPlayAllPlayerTestName =
    'facet play all returns directly to the preserved facet route';

void main() {
  test(
    'genre navigation maps every resolver failure to fixed Snackbar text',
    () {
      expect(
        genreNavigationErrorMessage(
          const LibraryRootResolutionException(
            LibraryRootResolutionFailure.requestFailed,
          ),
        ),
        '分类加载失败，请重试',
      );
      for (final failure in [
        LibraryRootResolutionFailure.rootUnavailable,
        LibraryRootResolutionFailure.ancestorLoop,
        LibraryRootResolutionFailure.ancestorDepthExceeded,
      ]) {
        expect(
          genreNavigationErrorMessage(LibraryRootResolutionException(failure)),
          '无法确定该媒体所属的媒体库',
        );
      }

      for (final failure in [
        LibraryGenreResolutionFailure.requestFailed,
        LibraryGenreResolutionFailure.paginationStalled,
      ]) {
        expect(
          genreNavigationErrorMessage(LibraryGenreResolutionException(failure)),
          '分类加载失败，请重试',
        );
      }
      for (final failure in [
        LibraryGenreResolutionFailure.notFound,
        LibraryGenreResolutionFailure.ambiguous,
        LibraryGenreResolutionFailure.unsupportedProfile,
      ]) {
        expect(
          genreNavigationErrorMessage(LibraryGenreResolutionException(failure)),
          '当前媒体库没有找到该分类',
        );
      }

      expect(
        genreNavigationErrorMessage(StateError('raw error')),
        '分类加载失败，请重试',
      );
    },
  );

  testWidgets(
    'HomeShell opens one facet route with the resolved library query',
    (tester) async {
      _setViewport(tester);
      final preferences = SharedPreferencesAsyncTestBackend.install();
      addTearDown(preferences.restore);
      final api = _IntegrationApi();
      final controller = _IntegrationController(api);
      addTearDown(controller.dispose);
      addTearDown(api.dispose);

      await _pumpShell(tester, controller);
      await _openResumeDetail(tester);

      final gate = Completer<EmbyItemPage>();
      api.genreGate = gate;
      final genreChip = find.byKey(const ValueKey('item-detail-genre-0'));
      await tester.ensureVisible(genreChip);
      await tester.tap(genreChip);
      await tester.pump();
      await tester.tap(genreChip);
      await tester.pump();

      expect(api.genreRequests, hasLength(1));
      gate.complete(_genrePage);
      await tester.pumpAndSettle();

      expect(find.byType(LibraryBrowseScreen), findsOneWidget);
      expect(find.widgetWithText(AppBar, 'Sci-Fi & Fantasy'), findsOneWidget);
      expect(api.genreRequests.single.parentId, 'library-1');
      expect(api.genreRequests.single.startIndex, 0);
      expect(api.mediaRequests, hasLength(1));
      expect(api.mediaRequests.single.parentId, 'library-1');
      expect(api.mediaRequests.single.genreId, 'genre-1');
      expect(api.mediaRequests.single.startIndex, 0);
    },
  );

  if (Platform.environment[_genreNavigationChildEnvironment] == '1' ||
      Platform.isWindows) {
    testWidgets(_pendingPlayerTestName, skip: Platform.isWindows, (
      tester,
    ) async {
      final videoOutput = _installMediaKitVideoTestChannel();
      MediaKit.ensureInitialized();
      _setViewport(tester);
      final preferences = SharedPreferencesAsyncTestBackend.install();
      addTearDown(preferences.restore);
      final api = _IntegrationApi();
      final controller = _IntegrationController(api);
      addTearDown(controller.dispose);
      addTearDown(api.dispose);
      _registerMediaKitVideoTeardown(tester, videoOutput);

      await _pumpShell(tester, controller);
      await _openResumeDetail(tester);

      final gate = Completer<EmbyItemPage>();
      api.genreGate = gate;
      await tester.tap(find.byKey(const ValueKey('item-detail-genre-0')));
      await tester.pump();
      expect(api.genreRequests, hasLength(1));

      await tester.tap(find.text('播放'));
      await _pumpUntilFound(tester, find.byType(PlayerScreen));
      _trackPlayerRelease(tester, videoOutput);
      await _pumpUntilCompleted(tester, videoOutput.ready);
      expect(find.byType(PlayerScreen), findsOneWidget);

      gate.complete(_genrePage);
      await tester.pump(const Duration(milliseconds: 10));
      expect(find.byType(LibraryBrowseScreen), findsNothing);
      expect(find.byType(SnackBar), findsNothing);

      await _tapVisiblePlayerReturn(tester);
      await _pumpUntilGone(
        tester,
        find.byType(PlayerScreen, skipOffstage: false),
      );
      await _finishMediaKitVideoTeardown(tester, videoOutput);
      expect(find.byType(LibraryBrowseScreen), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets(_facetDetailPlayerTestName, skip: Platform.isWindows, (
      tester,
    ) async {
      final videoOutput = _installMediaKitVideoTestChannel();
      MediaKit.ensureInitialized();
      _setViewport(tester);
      final preferences = SharedPreferencesAsyncTestBackend.install();
      addTearDown(preferences.restore);
      final api = _IntegrationApi(largeFacetResult: true);
      final controller = _IntegrationController(api);
      addTearDown(controller.dispose);
      addTearDown(api.dispose);
      _registerMediaKitVideoTeardown(tester, videoOutput);

      await _pumpShell(tester, controller);
      await _openResumeDetail(tester);
      await tester.tap(find.byKey(const ValueKey('item-detail-genre-0')));
      await tester.pumpAndSettle();
      final scrollable = _verticalScrollable();
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('library-item-facet-media-60')),
        700,
        scrollable: scrollable,
      );
      await tester.pumpAndSettle();
      final position = tester.state<ScrollableState>(scrollable).position;
      final before = position.pixels;
      expect(api.mediaRequests.map((request) => request.startIndex), [0, 60]);

      await tester.tap(
        find.byKey(const ValueKey('library-item-facet-media-60')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ItemDetailScreen), findsOneWidget);

      await tester.tap(find.text('播放'));
      await _pumpUntilFound(tester, find.byType(PlayerScreen));
      _trackPlayerRelease(tester, videoOutput);
      await _pumpUntilCompleted(tester, videoOutput.ready);
      expect(find.byType(PlayerScreen), findsOneWidget);
      await _tapVisiblePlayerReturn(tester);
      await _pumpUntilGone(
        tester,
        find.byType(PlayerScreen, skipOffstage: false),
      );
      await _finishMediaKitVideoTeardown(tester, videoOutput);
      await _pumpUntilFound(tester, find.byType(ItemDetailScreen));
      expect(find.byType(ItemDetailScreen), findsOneWidget);

      await tester.pageBack();
      await _pumpUntilFound(tester, find.byType(LibraryBrowseScreen));
      expect(find.byType(LibraryBrowseScreen), findsOneWidget);
      expect(api.mediaRequests.map((request) => request.startIndex), [0, 60]);
      expect(position.pixels, closeTo(before, 1));
      expect(
        find.byKey(const ValueKey('library-item-facet-media-60')),
        findsOneWidget,
      );
    });

    testWidgets(_facetPlayAllPlayerTestName, skip: Platform.isWindows, (
      tester,
    ) async {
      final videoOutput = _installMediaKitVideoTestChannel();
      MediaKit.ensureInitialized();
      _setViewport(tester);
      final preferences = SharedPreferencesAsyncTestBackend.install();
      addTearDown(preferences.restore);
      final api = _IntegrationApi(largeFacetResult: true);
      final controller = _IntegrationController(api);
      addTearDown(controller.dispose);
      addTearDown(api.dispose);
      _registerMediaKitVideoTeardown(tester, videoOutput);

      await _pumpShell(tester, controller);
      await _openResumeDetail(tester);
      await tester.tap(find.byKey(const ValueKey('item-detail-genre-0')));
      await tester.pumpAndSettle();
      final scrollable = _verticalScrollable();
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('library-item-facet-media-60')),
        700,
        scrollable: scrollable,
      );
      await tester.pumpAndSettle();
      final position = tester.state<ScrollableState>(scrollable).position;
      position.jumpTo(0);
      await tester.pumpAndSettle();
      final playAll = find.byKey(const ValueKey('library-play-all-button'));
      expect(playAll, findsOneWidget);
      await tester.ensureVisible(playAll);
      await tester.pumpAndSettle();
      final before = position.pixels;
      await tester.tap(playAll);
      await _pumpUntilFound(tester, find.byType(PlayerScreen));
      _trackPlayerRelease(tester, videoOutput);
      await _pumpUntilCompleted(tester, videoOutput.ready);

      expect(find.byType(ItemDetailScreen), findsNothing);
      expect(find.byType(PlayerScreen), findsOneWidget);
      await _tapVisiblePlayerReturn(tester);
      await _pumpUntilGone(
        tester,
        find.byType(PlayerScreen, skipOffstage: false),
        maxPumps: 400,
      );
      await _finishMediaKitVideoTeardown(tester, videoOutput);
      await _pumpUntilFound(tester, find.byType(LibraryBrowseScreen));

      expect(find.byType(PlayerScreen), findsNothing);
      expect(find.byType(LibraryBrowseScreen), findsOneWidget);
      expect(api.mediaRequests.map((request) => request.startIndex), [0, 60]);
      expect(position.pixels, closeTo(before, 1));
      final facetItem = find.byKey(
        const ValueKey('library-item-facet-media-60'),
        skipOffstage: false,
      );
      await tester.scrollUntilVisible(facetItem, 700, scrollable: scrollable);
      await tester.ensureVisible(facetItem);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('library-item-facet-media-60')),
        findsOneWidget,
      );
    });
  } else {
    _registerIsolatedPlayerTests();
  }

  testWidgets('library changes invalidate root and genre navigation caches', (
    tester,
  ) async {
    _setViewport(tester);
    final preferences = SharedPreferencesAsyncTestBackend.install();
    addTearDown(preferences.restore);
    final api = _IntegrationApi();
    final controller = _IntegrationController(api);
    addTearDown(controller.dispose);
    addTearDown(api.dispose);
    addTearDown(api.realtime.stop);

    await _pumpShell(tester, controller);
    await _openResumeDetail(tester);
    await tester.tap(find.byKey(const ValueKey('item-detail-genre-0')));
    await tester.pumpAndSettle();
    expect(api.genreRequests, hasLength(1));
    expect(api.genreRequests.single.parentId, 'library-1');
    expect(api.mediaRequests.single.parentId, 'library-1');
    expect(api.mediaRequests.single.genreId, 'genre-1');

    await tester.pageBack();
    await tester.pumpAndSettle();
    await api.realtime.start();
    api.libraryVersion = 2;
    api.realtimeSocket.emitLibraryChanged();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('item-detail-genre-0')));
    await tester.pumpAndSettle();
    expect(api.genreRequests, hasLength(2));
    expect(api.genreRequests.last.parentId, 'library-2');
    expect(api.mediaRequests.last.parentId, 'library-2');
    expect(api.mediaRequests.last.genreId, 'genre-2');
    expect(api.viewRequests, greaterThan(1));
    await tester.runAsync(api.realtime.stop);
  });

  testWidgets(
    'facet pagination and scroll position survive a detail round trip',
    (tester) async {
      _setViewport(tester);
      final preferences = SharedPreferencesAsyncTestBackend.install();
      addTearDown(preferences.restore);
      final api = _IntegrationApi(largeFacetResult: true);
      final controller = _IntegrationController(api);
      addTearDown(controller.dispose);
      addTearDown(api.dispose);

      await _pumpShell(tester, controller);
      await _openResumeDetail(tester);
      await tester.tap(find.byKey(const ValueKey('item-detail-genre-0')));
      await tester.pumpAndSettle();

      final scrollable = _verticalScrollable();
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('library-item-facet-media-55')),
        700,
        scrollable: scrollable,
      );
      await tester.pumpAndSettle();
      expect(api.mediaRequests.map((request) => request.startIndex), [0, 60]);

      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('library-item-facet-media-60')),
        700,
        scrollable: scrollable,
      );
      await tester.pumpAndSettle();
      final position = tester.state<ScrollableState>(scrollable).position;
      final before = position.pixels;

      await tester.tap(
        find.byKey(const ValueKey('library-item-facet-media-60')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ItemDetailScreen), findsOneWidget);

      await tester.pageBack();
      await tester.pumpAndSettle();

      expect(find.byType(LibraryBrowseScreen), findsOneWidget);
      expect(api.mediaRequests.map((request) => request.startIndex), [0, 60]);
      expect(position.pixels, closeTo(before, 1));
      expect(
        find.byKey(const ValueKey('library-item-facet-media-60')),
        findsOneWidget,
      );
    },
  );
}

void _registerIsolatedPlayerTests() {
  for (final testName in const [
    _pendingPlayerTestName,
    _facetDetailPlayerTestName,
    _facetPlayAllPlayerTestName,
  ]) {
    test(
      'isolated media_kit player test: $testName',
      () => _runIsolatedPlayerTest(testName),
      skip: Platform.isWindows,
      // The child has a three-minute timeout and up to ten seconds to exit.
      timeout: const Timeout(Duration(minutes: 4)),
    );
  }
}

Future<void> _runIsolatedPlayerTest(String testName) async {
  final flutterRoot = Platform.environment['FLUTTER_ROOT'];
  final flutterCommand = flutterRoot == null
      ? 'flutter'
      : '$flutterRoot${Platform.pathSeparator}bin${Platform.pathSeparator}'
            'flutter${Platform.isWindows ? '.bat' : ''}';
  final environment = Map<String, String>.from(Platform.environment)
    ..[_genreNavigationChildEnvironment] = '1';
  final process = await Process.start(
    flutterCommand,
    [
      'test',
      'test/library_genre_navigation_integration_test.dart',
      '--plain-name',
      testName,
      '--reporter',
      'expanded',
    ],
    workingDirectory: Directory.current.path,
    environment: environment,
    runInShell: Platform.isWindows,
  );
  final stdoutBuffer = StringBuffer();
  final stderrBuffer = StringBuffer();
  final stdoutDone = process.stdout.transform(utf8.decoder).forEach((chunk) {
    stdoutBuffer.write(chunk);
    stdout.write(chunk);
  });
  final stderrDone = process.stderr.transform(utf8.decoder).forEach((chunk) {
    stderrBuffer.write(chunk);
    stderr.write(chunk);
  });

  var timedOut = false;
  int exitCode;
  try {
    exitCode = await process.exitCode.timeout(const Duration(minutes: 3));
  } on TimeoutException {
    timedOut = true;
    process.kill();
    exitCode = await process.exitCode.timeout(
      const Duration(seconds: 10),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
  }
  await Future.wait([stdoutDone, stderrDone]);

  final output = '${stdoutBuffer.toString()}${stderrBuffer.toString()}';
  if (timedOut) {
    fail('Timed out running isolated player test "$testName".\n$output');
  }
  if (exitCode != 0) {
    fail(
      'Isolated player test "$testName" exited with code $exitCode.\n$output',
    );
  }
  if (!output.contains(testName)) {
    fail('Isolated player test "$testName" did not run.\n$output');
  }
}

Future<void> _pumpShell(
  WidgetTester tester,
  _IntegrationController controller,
) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData.dark(useMaterial3: true),
      navigatorObservers: [homeShellRouteObserver],
      builder: (context, child) => PlaybackCacheStorageScope(
        storage: controller.playbackCacheStorage,
        child: PlaybackSettingsRepositoryScope(
          repository: controller.playbackSettingsRepository,
          child: child ?? const SizedBox.shrink(),
        ),
      ),
      home: HomeShell(controller: controller),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _openResumeDetail(WidgetTester tester) async {
  expect(find.byType(MediaLandscapeCard), findsOneWidget);
  await tester.tap(find.byType(MediaLandscapeCard));
  await tester.pumpAndSettle();
  expect(find.byType(ItemDetailScreen), findsOneWidget);
}

Finder _verticalScrollable() => find.byWidgetPredicate(
  (widget) =>
      widget is Scrollable && widget.axisDirection == AxisDirection.down,
);

_MediaKitVideoTestChannel _installMediaKitVideoTestChannel() {
  const channel = MethodChannel('com.alexmercerind/media_kit_video');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final ready = Completer<void>();
  final disposed = Completer<void>();
  var nextTextureId = 1;
  messenger.setMockMethodCallHandler(channel, (call) async {
    if (call.method == 'VideoOutputManager.Create') {
      final arguments = call.arguments as Map<Object?, Object?>;
      final handle = int.tryParse('${arguments['handle']}') ?? 0;
      final resize = const StandardMethodCodec().encodeMethodCall(
        MethodCall('VideoOutput.Resize', <String, Object?>{
          'handle': handle,
          'id': nextTextureId++,
          'rect': <String, Object?>{
            'left': 0,
            'top': 0,
            'width': 1,
            'height': 1,
          },
        }),
      );
      await messenger.handlePlatformMessage(channel.name, resize, null);
      if (!ready.isCompleted) ready.complete();
    } else if (call.method == 'VideoOutputManager.Dispose') {
      if (!disposed.isCompleted) disposed.complete();
    }
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  return _MediaKitVideoTestChannel(
    ready: ready,
    disposed: disposed,
    playerReleased: Completer<void>(),
  );
}

void _registerMediaKitVideoTeardown(
  WidgetTester tester,
  _MediaKitVideoTestChannel channel,
) {
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await _finishMediaKitVideoTeardown(tester, channel);
  });
}

Future<void> _finishMediaKitVideoTeardown(
  WidgetTester tester,
  _MediaKitVideoTestChannel channel,
) async {
  if (channel.teardownCompleted || !channel.ready.isCompleted) return;
  await _pumpUntilCompleted(
    tester,
    channel.disposed,
    maxPumps: 600,
    failureMessage: 'Timed out waiting for the media video output to dispose.',
  );
  await _pumpUntilCompleted(
    tester,
    channel.playerReleased,
    maxPumps: 600,
    failureMessage: 'Timed out waiting for the player to release.',
  );
  final player = channel.player;
  if (player?.platform is NativePlayer) {
    await tester.runAsync(() async {
      await NativePlayer.lock.synchronized(() {});
    });
  }
  // NativePlayer schedules mpv destruction after release using this test's
  // fake clock, so the clock must advance after the release callback fires.
  await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  await tester.pump(const Duration(seconds: 6));
  await tester.runAsync(() => Future<void>.delayed(const Duration(seconds: 6)));
  channel.teardownCompleted = true;
}

class _MediaKitVideoTestChannel {
  _MediaKitVideoTestChannel({
    required this.ready,
    required this.disposed,
    required this.playerReleased,
  });

  final Completer<void> ready;
  final Completer<void> disposed;
  final Completer<void> playerReleased;
  Player? player;
  bool teardownCompleted = false;
}

void _trackPlayerRelease(
  WidgetTester tester,
  _MediaKitVideoTestChannel channel,
) {
  final video = tester.widget<Widget>(
    find.byWidgetPredicate(
      (widget) => widget.runtimeType.toString() == 'Video',
    ),
  );
  final player = (video as dynamic).controller.player as Player;
  channel.player = player;
  player.platform?.release.add(() async {
    if (!channel.playerReleased.isCompleted) {
      channel.playerReleased.complete();
    }
  });
}

Future<void> _tapVisiblePlayerReturn(WidgetTester tester) async {
  // This navigation fixture returns no playable source. A failed player keeps
  // its normal controls mounted but ignores their pointers; use the real error
  // action when present, and require the selected button to receive the tap.
  final errorReturn = find.byKey(const ValueKey('player-error-back'));
  final back = errorReturn.evaluate().isNotEmpty
      ? errorReturn
      : find.byKey(const ValueKey('player-back'));
  expect(back.hitTestable(), findsOneWidget);
  await tester.tap(back.hitTestable());
}

Future<void> _pumpUntilFound(
  WidgetTester tester,
  Finder finder, {
  int maxPumps = 100,
}) async {
  for (var attempt = 0; attempt < maxPumps; attempt++) {
    if (finder.evaluate().isNotEmpty) return;
    await tester.pump(const Duration(milliseconds: 20));
  }
  fail('Timed out waiting for $finder after $maxPumps pumps.');
}

Future<void> _pumpUntilCompleted(
  WidgetTester tester,
  Completer<void> completer, {
  int maxPumps = 500,
  String failureMessage =
      'Timed out waiting for the media video output to initialize.',
}) async {
  for (var attempt = 0; attempt < maxPumps; attempt++) {
    if (completer.isCompleted) return;
    await tester.pump(const Duration(milliseconds: 20));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
  }
  fail(failureMessage);
}

Future<void> _pumpUntilGone(
  WidgetTester tester,
  Finder finder, {
  int maxPumps = 300,
}) async {
  var emptyFrames = 0;
  for (var attempt = 0; attempt < maxPumps; attempt++) {
    if (finder.evaluate().isEmpty) {
      emptyFrames++;
      if (emptyFrames >= 3) {
        await _drainPlayerNativeTeardown(tester);
        return;
      }
    } else {
      emptyFrames = 0;
    }
    await tester.pump(const Duration(milliseconds: 50));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
  }
  fail('Timed out waiting for $finder to disappear after $maxPumps pumps.');
}

Future<void> _drainPlayerNativeTeardown(WidgetTester tester) async {
  for (var attempt = 0; attempt < 20; attempt++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 250)),
    );
    await tester.pump(const Duration(seconds: 5));
  }
}

void _setViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

class _IntegrationController extends AppController {
  _IntegrationController(this._integrationApi)
    : super(
        capabilities: PlatformCapabilities.ipad,
        libraryCategorySettingsStore: MemoryLibraryCategorySettingsStore(),
      );

  final EmbyApi _integrationApi;

  @override
  EmbyApi get api => _integrationApi;

  @override
  EmbySession? get session => _session;
}

class _IntegrationApi extends EmbyApi {
  factory _IntegrationApi({bool largeFacetResult = false}) =>
      _IntegrationApi._(largeFacetResult, _IntegrationSocket());

  _IntegrationApi._(this.largeFacetResult, this.realtimeSocket)
    : super(
        _session,
        dio: _integrationDio(),
        realtimeConnector: (_) async => realtimeSocket,
      );

  final bool largeFacetResult;
  final _IntegrationSocket realtimeSocket;
  final genreRequests = <_GenreRequest>[];
  final mediaRequests = <_MediaRequest>[];
  Completer<EmbyItemPage>? genreGate;
  int libraryVersion = 1;
  int viewRequests = 0;

  String get currentLibraryId => 'library-$libraryVersion';
  String get currentGenreId => 'genre-$libraryVersion';

  @override
  Future<HomeData> getHomeBase() async =>
      const HomeData(views: [_library], resume: [_resume], latestSections: []);

  @override
  Future<HomeLatestSection?> getHomeLatestSection(EmbyItem library) async =>
      null;

  @override
  Future<List<EmbyItem>> getViews() async {
    viewRequests++;
    return [_libraryFor(currentLibraryId)];
  }

  @override
  Future<EmbyItem> getItem(String itemId) async {
    if (itemId == _resume.id) return _resume;
    if (itemId == _folder.id) return _folderFor(currentLibraryId);
    if (itemId.startsWith('facet-media-')) {
      return _facetItem(itemId, parentId: currentLibraryId);
    }
    return _resume;
  }

  @override
  Future<EmbyItemPage> getLibraryGenres({
    required String parentId,
    LibraryContentProfile profile = LibraryContentProfile.unknown,
    int startIndex = 0,
    int limit = 60,
  }) async {
    genreRequests.add(
      _GenreRequest(
        parentId: parentId,
        profile: profile,
        startIndex: startIndex,
        limit: limit,
      ),
    );
    final gate = genreGate;
    if (gate != null) {
      genreGate = null;
      return gate.future;
    }
    return EmbyItemPage(
      items: [
        EmbyItem(
          id: currentGenreId,
          name: 'Sci-Fi & Fantasy',
          type: 'Genre',
          imageTags: const {},
          backdropImageTags: const [],
          genres: const [],
          userData: const EmbyUserData(),
        ),
      ],
      rawItemCount: 1,
      totalRecordCount: 1,
    );
  }

  @override
  Future<EmbyItemPage> getLibraryMediaItems({
    required String parentId,
    LibraryContentProfile profile = LibraryContentProfile.unknown,
    int startIndex = 0,
    int limit = 60,
    LibraryMediaType mediaType = LibraryMediaType.all,
    LibraryPlayedFilter playedFilter = LibraryPlayedFilter.all,
    bool favorites = false,
    LibrarySortBy sortBy = LibrarySortBy.name,
    LibrarySortOrder sortOrder = LibrarySortOrder.ascending,
    LibraryAlphabetFilter alphabetFilter = const AllItems(),
    String? genreId,
    String? tagId,
  }) async {
    mediaRequests.add(
      _MediaRequest(
        parentId: parentId,
        profile: profile,
        startIndex: startIndex,
        genreId: genreId,
      ),
    );
    if (!largeFacetResult) {
      return EmbyItemPage(
        items: [_facetItem('facet-media-0', parentId: currentLibraryId)],
        rawItemCount: 1,
        totalRecordCount: 1,
      );
    }
    if (startIndex == 0) {
      return EmbyItemPage(
        items: [
          for (var index = 0; index < 60; index++)
            _facetItem('facet-media-$index', parentId: currentLibraryId),
        ],
        rawItemCount: 60,
        totalRecordCount: 61,
      );
    }
    if (startIndex == 60) {
      return EmbyItemPage(
        items: [_facetItem('facet-media-60', parentId: currentLibraryId)],
        rawItemCount: 1,
        totalRecordCount: 61,
      );
    }
    return const EmbyItemPage(items: [], totalRecordCount: 61);
  }

  @override
  Future<Map<String, EmbyUserData>> getUserDataForItems(
    Iterable<String> itemIds,
  ) async => const {};
}

class _GenreRequest {
  const _GenreRequest({
    required this.parentId,
    required this.profile,
    required this.startIndex,
    required this.limit,
  });

  final String parentId;
  final LibraryContentProfile profile;
  final int startIndex;
  final int limit;
}

class _MediaRequest {
  const _MediaRequest({
    required this.parentId,
    required this.profile,
    required this.startIndex,
    required this.genreId,
  });

  final String parentId;
  final LibraryContentProfile profile;
  final int startIndex;
  final String? genreId;
}

Dio _integrationDio() => Dio()
  ..interceptors.add(
    InterceptorsWrapper(
      onRequest: (options, handler) {
        handler.resolve(
          Response<dynamic>(requestOptions: options, statusCode: 204),
        );
      },
    ),
  );

class _IntegrationSocket implements EmbySocket {
  final StreamController<dynamic> _messages =
      StreamController<dynamic>.broadcast();
  bool _closed = false;

  @override
  Stream<dynamic> get messages => _messages.stream;

  void emitLibraryChanged() {
    _messages.add(
      jsonEncode({
        'MessageType': 'LibraryChanged',
        'Data': {
          'ItemsUpdated': ['resume-1'],
        },
      }),
    );
  }

  @override
  void add(String data) {}

  @override
  Future<void> close() {
    if (_closed) return Future<void>.value();
    _closed = true;
    unawaited(_messages.close());
    return Future<void>.value();
  }
}

EmbyItem _libraryFor(String id) => EmbyItem(
  id: id,
  name: 'Movies',
  type: 'CollectionFolder',
  collectionType: 'movies',
  imageTags: const {},
  backdropImageTags: const [],
  genres: const [],
  userData: const EmbyUserData(),
);

EmbyItem _folderFor(String parentId) => EmbyItem(
  id: _folder.id,
  name: _folder.name,
  type: _folder.type,
  parentId: parentId,
  imageTags: const {},
  backdropImageTags: const [],
  genres: const [],
  userData: const EmbyUserData(),
);

EmbyItem _facetItem(String id, {required String parentId}) => EmbyItem(
  id: id,
  name: id,
  type: 'Movie',
  parentId: parentId,
  imageTags: const {},
  backdropImageTags: const [],
  genres: const [],
  userData: const EmbyUserData(),
);

const _genrePage = EmbyItemPage(
  items: [_genre],
  rawItemCount: 1,
  totalRecordCount: 1,
);

const _genre = EmbyItem(
  id: 'genre-1',
  name: 'Sci-Fi & Fantasy',
  type: 'Genre',
  imageTags: {},
  backdropImageTags: [],
  genres: [],
  userData: EmbyUserData(),
);

const _library = EmbyItem(
  id: 'library-1',
  name: 'Movies',
  type: 'CollectionFolder',
  collectionType: 'movies',
  imageTags: {},
  backdropImageTags: [],
  genres: [],
  userData: EmbyUserData(),
);

const _folder = EmbyItem(
  id: 'folder-1',
  name: 'Movies Folder',
  type: 'Folder',
  parentId: 'library-1',
  imageTags: {},
  backdropImageTags: [],
  genres: [],
  userData: EmbyUserData(),
);

const _resume = EmbyItem(
  id: 'resume-1',
  name: 'Resume Movie',
  type: 'Movie',
  parentId: 'folder-1',
  imageTags: {},
  backdropImageTags: [],
  genres: ['Sci-Fi & Fantasy'],
  userData: EmbyUserData(playbackPositionTicks: 1),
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
