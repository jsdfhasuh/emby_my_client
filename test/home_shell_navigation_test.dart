import 'package:dio/dio.dart';
import 'package:emby_my_client/data/emby_api.dart';
import 'package:emby_my_client/images/emby_image_request.dart';
import 'package:emby_my_client/library/library_alphabet_filter.dart';
import 'package:emby_my_client/library/library_browse_state.dart';
import 'package:emby_my_client/library/library_content_profile.dart';
import 'package:emby_my_client/models/emby_models.dart';
import 'package:emby_my_client/platform/platform_capabilities.dart';
import 'package:emby_my_client/settings/library_category_settings.dart';
import 'package:emby_my_client/state/app_controller.dart';
import 'package:emby_my_client/ui/accounts/server_accounts_screen.dart';
import 'package:emby_my_client/ui/home_shell.dart';
import 'package:emby_my_client/ui/item_detail_screen.dart';
import 'package:emby_my_client/ui/photos/photo_viewer_screen.dart';
import 'package:emby_my_client/ui/settings_screen.dart';
import 'package:emby_my_client/ui/widgets/media_widgets.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'shared_preferences_async_test_backend.dart';

void main() {
  testWidgets('large-screen routes return through the owning HomeShell', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      tester.view.physicalSize = const Size(1024, 768);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final preferences = SharedPreferencesAsyncTestBackend.install();
      addTearDown(preferences.restore);
      final api = _ShellApi();
      final controller = _ShellController(api);
      addTearDown(controller.dispose);
      addTearDown(api.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: HomeShell(controller: controller),
        ),
      );
      await tester.pumpAndSettle();
      expect(_selectedShellTab(tester), 0);
      expect(find.byType(NavigationRail), findsNothing);
      expect(find.byType(NavigationBar), findsNothing);
      expect(
        tester.getSize(find.byKey(const ValueKey('home-shell-content'))).width,
        1024,
      );

      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      tester.view.physicalSize = const Size(720, 768);
      await tester.pumpAndSettle();
      expect(_selectedShellTab(tester), 0);
      expect(find.byType(NavigationBar), findsNothing);
      expect(tester.takeException(), isNull);
      tester.view.physicalSize = const Size(719, 768);
      await tester.pumpAndSettle();
      expect(find.byType(NavigationBar), findsOneWidget);
      expect(_selectedShellTab(tester), 0);
      tester.view.physicalSize = const Size(800, 768);
      tester.platformDispatcher.clearTextScaleFactorTestValue();
      await tester.pumpAndSettle();

      await _openLibrary(tester);
      await tester.tap(
        find.byKey(const ValueKey('library-section-directories')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(_directory.name).hitTestable());
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('large-screen-home')), findsOneWidget);
      tester.view.physicalSize = const Size(390, 844);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('large-screen-home')), findsNothing);
      expect(find.widgetWithText(AppBar, _directory.name), findsOneWidget);
      tester.view.physicalSize = const Size(800, 768);
      await tester.pumpAndSettle();
      final vertical = find.byWidgetPredicate(
        (widget) =>
            widget is Scrollable && widget.axisDirection == AxisDirection.down,
      );
      final visibleMovie = find.text('Test Movie 24').hitTestable();
      await tester.scrollUntilVisible(visibleMovie, 340, scrollable: vertical);
      await tester.pumpAndSettle();
      final parentPosition = tester.state<ScrollableState>(vertical).position;
      final offset = parentPosition.pixels;
      expect(offset, greaterThan(0));
      await tester.longPress(visibleMovie);
      await tester.pumpAndSettle();
      expect(find.text('媒体文件信息'), findsOneWidget);
      await tester.tap(find.text('查看详情'));
      await tester.pumpAndSettle();
      expect(find.byType(ItemDetailScreen), findsOneWidget);
      expect(find.byKey(const ValueKey('large-screen-home')), findsOneWidget);
      tester.view.physicalSize = const Size(390, 844);
      await tester.pumpAndSettle();
      expect(find.byType(ItemDetailScreen), findsOneWidget);
      expect(find.byKey(const ValueKey('large-screen-home')), findsNothing);
      expect(find.byType(BackButton), findsOneWidget);
      tester.view.physicalSize = const Size(800, 768);
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(visibleMovie, findsOneWidget);
      expect(parentPosition.pixels, offset);

      await tester.tap(find.byKey(const ValueKey('large-screen-settings')));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsScreen), findsOneWidget);
      expect(
        tester.widget<SettingsScreen>(find.byType(SettingsScreen)).accountName,
        'tester',
      );
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(_selectedShellTab(tester), 1);

      await _openCurrentLibrary(tester);
      await tester.tap(find.byKey(const ValueKey('large-screen-account')));
      await tester.pumpAndSettle();
      expect(find.text('Test Server'), findsOneWidget);
      expect(find.text('诊断日志'), findsOneWidget);
      expect(find.text('服务器管理'), findsOneWidget);
      await tester.tap(find.text('服务器管理'));
      await tester.pumpAndSettle();
      expect(find.byType(ServerAccountsScreen), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(_selectedShellTab(tester), 1);

      await _openCurrentLibrary(tester);
      await tester.tap(find.byKey(const ValueKey('large-screen-home')));
      await tester.pumpAndSettle();
      expect(_selectedShellTab(tester), 0);

      await _openLibrary(tester);
      await tester.tap(find.byKey(const ValueKey('large-screen-search')));
      await tester.pumpAndSettle();
      expect(_selectedShellTab(tester), 2);
      expect(
        find.byKey(const ValueKey('top-home-navigation-2')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('spotlight keeps the first row and opens its source shelf', (
    tester,
  ) async {
    final preferences = SharedPreferencesAsyncTestBackend.install();
    addTearDown(preferences.restore);
    tester.view.physicalSize = const Size(1024, 768);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 20);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPadding);
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (_) async => null,
    );
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final api = _SpotlightApi();
    final controller = _ShellController(api);
    addTearDown(controller.dispose);
    addTearDown(api.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: ListenableBuilder(
          listenable: controller,
          builder: (_, _) => HomeShell(controller: controller),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final spotlight = find.byKey(const ValueKey('home-spotlight'));
    final action = find.byKey(const ValueKey('home-spotlight-primary'));
    final resumeCard = find
        .byWidgetPredicate(
          (widget) =>
              widget is MediaLandscapeCard && widget.item.id == _episode.id,
        )
        .first;
    expect(tester.getBottomLeft(resumeCard).dy, lessThanOrEqualTo(748));
    expect(find.text('精选'), findsNothing);
    expect(
      find.descendant(of: action, matching: find.text('选集')),
      findsOneWidget,
    );
    await tester.tap(action);
    await tester.pumpAndSettle();
    expect(find.byType(ItemDetailScreen), findsOneWidget);
    expect(find.text(_episode.name), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('下一项精选'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: spotlight, matching: find.text(_episode.name)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: spotlight, matching: find.text(_previousPhoto.name)),
      findsNothing,
    );
    final scroll = find.byWidgetPredicate(
      (widget) =>
          widget is Scrollable && widget.axisDirection == AxisDirection.down,
    );
    final photo = find.text(_previousPhoto.name);
    await tester.scrollUntilVisible(photo, 150, scrollable: scroll);
    await tester.pumpAndSettle();
    final position = tester.state<ScrollableState>(scroll).position;
    final photoOffset = position.pixels;
    final beforePhoto = (api.homeRequests, api.latestRequests);
    await tester.tap(photo);
    await tester.pumpAndSettle();
    final viewer = find.byType(PhotoViewerScreen);
    expect(
      tester.widget<PhotoViewerScreen>(viewer).source.initialItemId,
      _previousPhoto.id,
    );
    await tester.tap(find.byTooltip('下一个'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: viewer, matching: find.text(_nextPhoto.name)),
      findsOneWidget,
    );
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(position.pixels, photoOffset);
    expect(photo.hitTestable(), findsOneWidget);
    expect((api.homeRequests, api.latestRequests), beforePhoto);
    position.jumpTo(0);
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: spotlight, matching: find.text(_episode.name)),
      findsOneWidget,
    );

    await tester.tap(find.byTooltip('精选选项'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('隐藏精选'));
    await tester.pumpAndSettle();
    expect(spotlight, findsNothing);
    await tester.tap(find.byTooltip('设置'));
    await tester.pumpAndSettle();
    final setting = find.widgetWithText(SwitchListTile, '显示首页精选');
    expect(tester.widget<SwitchListTile>(setting).value, isFalse);
    await tester.tap(setting);
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(spotlight, findsOneWidget);
    expect((api.homeRequests, api.latestRequests), beforePhoto);
    if (find.byTooltip('上一项精选').evaluate().isNotEmpty) {
      await tester.tap(find.byTooltip('上一项精选'));
      await tester.pumpAndSettle();
    }
    expect(
      find.descendant(of: spotlight, matching: find.text(_series.name)),
      findsOneWidget,
    );

    tester.view.physicalSize = const Size(390, 844);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    api.browseState.cached('offline-fixture', null, disconnected: true);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('offline-browse-status')), findsOneWidget);
    expect(find.byType(NavigationBar), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.drag(
      find.descendant(of: spotlight, matching: find.byType(PageView)),
      const Offset(-320, 0),
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: spotlight, matching: find.text(_episode.name)),
      findsOneWidget,
    );

    api.latest = [_series];
    await tester
        .widget<RefreshIndicator>(find.byType(RefreshIndicator))
        .onRefresh();
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: spotlight, matching: find.text(_series.name)),
      findsOneWidget,
    );
    api.latest = [];
    await tester
        .widget<RefreshIndicator>(find.byType(RefreshIndicator))
        .onRefresh();
    await tester.pumpAndSettle();
    expect(spotlight, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('logout failure is reported without an unhandled async error', (
    tester,
  ) async {
    final preferences = SharedPreferencesAsyncTestBackend.install();
    addTearDown(preferences.restore);
    final api = _ShellApi();
    final controller = _ShellController(
      api,
      signOutFailure: StateError('fixture sign-out failure'),
    );
    addTearDown(controller.dispose);
    addTearDown(api.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: HomeShell(controller: controller),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('账号'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('退出登录'));
    await tester.pumpAndSettle();

    expect(controller.signOutCalls, 1);
    expect(find.text('退出登录失败，请稍后重试'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

int _selectedShellTab(WidgetTester tester) {
  final bottom = find.byType(NavigationBar);
  if (bottom.evaluate().isNotEmpty) {
    return tester.widget<NavigationBar>(bottom).selectedIndex;
  }
  return List.generate(3, (index) => index).singleWhere(
    (index) => tester.widget<Semantics>(_topTab(index)).properties.selected!,
  );
}

Finder _topTab(int index) => find.byKey(ValueKey('top-home-navigation-$index'));

Future<void> _openLibrary(WidgetTester tester) async {
  await tester.tap(_topTab(1));
  await tester.pumpAndSettle();
  expect(_selectedShellTab(tester), 1);
  await _openCurrentLibrary(tester);
}

Future<void> _openCurrentLibrary(WidgetTester tester) async {
  await tester.tap(find.text('Test Library').hitTestable());
  await tester.pumpAndSettle();
  expect(find.byKey(const ValueKey('large-screen-home')), findsOneWidget);
}

class _ShellController extends AppController {
  _ShellController(this._shellApi, {this.signOutFailure})
    : super(
        capabilities: PlatformCapabilities.ipad,
        libraryCategorySettingsStore: MemoryLibraryCategorySettingsStore(),
      );

  final EmbyApi _shellApi;
  final Object? signOutFailure;
  int signOutCalls = 0;
  LibraryCategorySettings _settings = const LibraryCategorySettings();

  @override
  EmbyApi get api => _shellApi;

  @override
  EmbySession? get session => _session;

  @override
  LibraryCategorySettings get libraryCategorySettings => _settings;

  @override
  Future<void> updateLibraryCategorySettings(
    LibraryCategorySettings settings,
  ) async {
    _settings = settings;
    notifyListeners();
  }

  @override
  Future<void> signOut() async {
    signOutCalls++;
    if (signOutFailure != null) throw signOutFailure!;
  }
}

class _SpotlightApi extends _ShellApi {
  int homeRequests = 0;
  int latestRequests = 0;
  List<EmbyItem> latest = [_series, _previousPhoto, _episode, _nextPhoto];

  @override
  Future<HomeData> getHomeBase() async {
    homeRequests++;
    return const HomeData(
      views: [_spotlightLibrary],
      resume: [_episode],
      latestSections: [],
    );
  }

  @override
  Future<HomeLatestSection?> getHomeLatestSection(EmbyItem library) async {
    latestRequests++;
    return HomeLatestSection(library: library, items: latest);
  }

  @override
  Future<List<EmbyItem>> getNextUpItems({int limit = 20}) async => const [];

  @override
  Future<EmbyItem> getItem(String itemId) async => _series;

  @override
  Future<List<EmbyItem>> getSeasons(String seriesId) async => const [];

  @override
  Future<List<EmbyItem>> getEpisodes(
    String seriesId, {
    String? seasonId,
  }) async => const [_episode];

  @override
  EmbyImageRequest? imageRequest(
    EmbyItem item, {
    String type = 'Primary',
    int maxWidth = 600,
    int? maxHeight,
    int quality = 90,
  }) => null;
}

class _ShellApi extends EmbyApi {
  _ShellApi() : super(_session, dio: Dio());

  @override
  Future<HomeData> getHomeBase() async =>
      const HomeData(views: [_library], resume: [], latestSections: []);

  @override
  Future<HomeLatestSection?> getHomeLatestSection(EmbyItem library) async =>
      null;

  @override
  Future<List<EmbyItem>> getViews() async => const [_library];

  @override
  Future<EmbyItem> getItem(String itemId) async =>
      _movies.singleWhere((item) => item.id == itemId);

  @override
  Future<List<EmbyItem>> getSimilarItems(
    String itemId, {
    int limit = 16,
  }) async => const [];

  @override
  Future<EmbyItemPage> getDirectoryChildren({
    required String parentId,
    int startIndex = 0,
    int limit = 60,
    LibrarySortBy sortBy = LibrarySortBy.name,
    LibrarySortOrder sortOrder = LibrarySortOrder.ascending,
  }) async => parentId == _library.id
      ? const EmbyItemPage(items: [_directory], totalRecordCount: 1)
      : EmbyItemPage(items: _movies, totalRecordCount: _movies.length);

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
  }) async => EmbyItemPage(
    items: _movies,
    rawItemCount: _movies.length,
    totalRecordCount: _movies.length,
  );
}

const _session = EmbySession(
  serverUrl: 'https://emby.example.test',
  serverName: 'Test Server',
  serverId: 'server-1',
  userId: 'user-1',
  username: 'tester',
  accessToken: 'access-token',
  deviceId: 'device-1',
);

const _library = EmbyItem(
  id: 'library-1',
  name: 'Test Library',
  type: 'CollectionFolder',
  collectionType: 'movies',
  imageTags: {},
  backdropImageTags: [],
  genres: [],
  userData: EmbyUserData(),
);

const _spotlightLibrary = EmbyItem(
  id: 'library-1',
  name: 'Test Library',
  type: 'CollectionFolder',
  collectionType: 'mixed',
  imageTags: {},
  backdropImageTags: [],
  genres: [],
  userData: EmbyUserData(),
);

const _directory = EmbyItem(
  id: 'test-folder',
  name: 'Test Folder',
  type: 'Folder',
  imageTags: {},
  backdropImageTags: [],
  genres: [],
  userData: EmbyUserData(),
);

final _movies = [
  for (var index = 0; index < 40; index++)
    EmbyItem(
      id: 'movie-$index',
      name: 'Test Movie $index',
      type: 'Movie',
      imageTags: const {},
      backdropImageTags: const [],
      genres: const [],
      userData: const EmbyUserData(),
    ),
];

const _series = EmbyItem(
  id: 'series',
  name: 'Screen Test Series',
  type: 'Series',
  imageTags: {},
  backdropImageTags: ['series-image'],
  genres: [],
  userData: EmbyUserData(),
);

const _episode = EmbyItem(
  id: 'episode',
  name: 'Episode for screen test',
  type: 'Episode',
  imageTags: {},
  backdropImageTags: ['episode-image'],
  genres: [],
  userData: EmbyUserData(),
);

const _previousPhoto = EmbyItem(
  id: 'photo-a',
  name: 'Photo A in the shelf',
  type: 'Photo',
  imageTags: {},
  backdropImageTags: ['photo-a-image'],
  genres: [],
  userData: EmbyUserData(),
);

const _nextPhoto = EmbyItem(
  id: 'photo-b',
  name: 'Photo B in the shelf',
  type: 'Photo',
  imageTags: {},
  backdropImageTags: ['photo-b-image'],
  genres: [],
  userData: EmbyUserData(),
);
