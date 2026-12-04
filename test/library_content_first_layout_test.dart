import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:emby_my_client/core/server_scope.dart';
import 'package:emby_my_client/data/emby_api.dart';
import 'package:emby_my_client/library/library_alphabet_filter.dart';
import 'package:emby_my_client/library/library_browse_state.dart';
import 'package:emby_my_client/library/library_content_profile.dart';
import 'package:emby_my_client/library/library_grid_geometry.dart';
import 'package:emby_my_client/library/library_local_media_scan_service.dart';
import 'package:emby_my_client/models/emby_models.dart';
import 'package:emby_my_client/platform/platform_capabilities.dart';
import 'package:emby_my_client/settings/library_category_settings.dart';
import 'package:emby_my_client/settings/library_sort_preferences.dart';
import 'package:emby_my_client/ui/home_shell_navigation.dart';
import 'package:emby_my_client/ui/library_screen.dart';
import 'package:emby_my_client/ui/widgets/library_mixed_entry_card.dart';
import 'package:emby_my_client/ui/widgets/library_photo_card.dart';
import 'package:emby_my_client/ui/widgets/media_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'library_filter_test_helpers.dart';

void main() {
  test('all iPad library geometries use five columns', () {
    expect(libraryIPadMediaGridGeometry.crossAxisCount, 5);
    expect(libraryIPadPhotoGridGeometry.crossAxisCount, 5);
    expect(libraryIPadMixedGridGeometry.crossAxisCount, 5);
    expect(libraryIPadDirectoryGridGeometry.crossAxisCount, 5);
    expect(libraryIPadFacetGridGeometry.crossAxisCount, 5);
  });

  testWidgets('cancel, barrier, and back discard the filter draft', (
    tester,
  ) async {
    final api = _LayoutApi();
    await tester.pumpWidget(_libraryApp(api));
    await tester.pumpAndSettle();
    expect(api.calls, hasLength(1));

    await openLibraryFilter(tester);
    await selectLibraryMediaType(tester, 'movie');
    await tester.tap(find.byKey(const ValueKey('library-filter-cancel')));
    await _finishSheetAnimation(tester);
    expect(api.calls, hasLength(1));

    await openLibraryFilter(tester);
    expect(_isSelected(tester, 'library-media-type-all'), isTrue);
    await selectLibraryMediaType(tester, 'movie');
    await tester.tapAt(const Offset(8, 80));
    await _finishSheetAnimation(tester);
    expect(find.byKey(const ValueKey('library-filter-apply')), findsNothing);
    expect(api.calls, hasLength(1));

    await openLibraryFilter(tester);
    expect(_isSelected(tester, 'library-media-type-all'), isTrue);
    await selectLibraryPlayedFilter(tester, 'unplayed');
    await tester.binding.handlePopRoute();
    await _finishSheetAnimation(tester);
    expect(api.calls, hasLength(1));

    await openLibraryFilter(tester);
    expect(_isSelected(tester, 'library-media-type-all'), isTrue);
    expect(_isSelected(tester, 'library-played-all'), isTrue);
    await tester.tap(find.byKey(const ValueKey('library-filter-cancel')));
    await _finishSheetAnimation(tester);
    expect(tester.takeException(), isNull);

    await _dispose(tester, api);
  });

  testWidgets('reset changes only the draft until apply', (tester) async {
    final api = _LayoutApi();
    await tester.pumpWidget(
      _libraryApp(
        api,
        initialState: const LibraryBrowseState(
          mediaType: LibraryMediaType.movie,
          playedFilter: LibraryPlayedFilter.unplayed,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(api.calls, hasLength(1));

    await openLibraryFilter(tester);
    expect(_isSelected(tester, 'library-media-type-movie'), isTrue);
    expect(_isSelected(tester, 'library-played-unplayed'), isTrue);
    await tester.tap(find.byKey(const ValueKey('library-filter-reset')));
    await tester.pump();
    expect(_isSelected(tester, 'library-media-type-all'), isTrue);
    expect(_isSelected(tester, 'library-played-all'), isTrue);
    expect(api.calls, hasLength(1));

    await tester.tap(find.byKey(const ValueKey('library-filter-cancel')));
    await _finishSheetAnimation(tester);
    await openLibraryFilter(tester);
    expect(_isSelected(tester, 'library-media-type-movie'), isTrue);
    expect(_isSelected(tester, 'library-played-unplayed'), isTrue);
    await tester.tap(find.byKey(const ValueKey('library-filter-cancel')));
    await _finishSheetAnimation(tester);

    await _dispose(tester, api);
  });

  testWidgets('apply changes all draft dimensions in one request', (
    tester,
  ) async {
    final api = _LayoutApi();
    final scanService = _scanService(api);
    await tester.pumpWidget(_libraryApp(api, scanService: scanService));
    await tester.pumpAndSettle();

    await openLibraryFilter(tester);
    await selectLibraryMediaType(tester, 'all');
    await selectLibraryLocalFilter(tester, 'all');
    await selectLibraryPlayedFilter(tester, 'all');
    await applyLibraryFilter(tester);
    expect(api.calls, hasLength(1));

    await openLibraryFilter(tester);
    await selectLibraryMediaType(tester, 'movie');
    await selectLibraryPlayedFilter(tester, 'unplayed');
    expect(api.calls, hasLength(1));
    await applyLibraryFilter(tester);

    expect(api.calls, hasLength(2));
    expect(api.calls.last.mediaType, LibraryMediaType.movie);
    expect(api.calls.last.playedFilter, LibraryPlayedFilter.unplayed);
    await _dispose(tester, api, scanService: scanService);
  });

  testWidgets('photo draft keeps viewed state and clears source filters', (
    tester,
  ) async {
    final api = _LayoutApi();
    final scanService = _scanService(api);
    await tester.pumpWidget(
      _libraryApp(api, view: _homeVideosLibrary, scanService: scanService),
    );
    await tester.pumpAndSettle();

    await openLibraryFilter(tester);
    await selectLibraryLocalFilter(tester, 'strm');
    await selectLibraryPlayedFilter(tester, 'unplayed');
    await selectLibraryMediaType(tester, 'photo');
    expect(find.text('来源'), findsNothing);
    expect(find.text('播放状态'), findsNothing);
    expect(find.text('查看状态'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('library-played-inProgress')),
      findsNothing,
    );
    expect(api.calls, hasLength(1));
    await applyLibraryFilter(tester);

    expect(api.calls, hasLength(2));
    expect(api.calls.last.mediaType, LibraryMediaType.photo);
    expect(api.calls.last.playedFilter, LibraryPlayedFilter.unplayed);
    expect(find.byTooltip('筛选 · 图片 · 未查看'), findsOneWidget);

    await openLibraryFilter(tester);
    expect(_isSelected(tester, 'library-media-type-photo'), isTrue);
    expect(find.text('来源'), findsNothing);
    expect(find.text('播放状态'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('library-filter-cancel')));
    await _finishSheetAnimation(tester);
    await _dispose(tester, api, scanService: scanService);
  });

  testWidgets('unavailable scanning hides source filters on iPad and Android', (
    tester,
  ) async {
    for (final capabilities in [
      PlatformCapabilities.ipad,
      PlatformCapabilities.android,
    ]) {
      final api = _LayoutApi();
      await tester.pumpWidget(
        _libraryApp(api, view: _homeVideosLibrary, capabilities: capabilities),
      );
      await tester.pumpAndSettle();

      await openLibraryFilter(tester);
      expect(find.text('来源'), findsNothing);
      expect(find.text('STRM'), findsNothing);
      expect(find.text('普通媒体'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('library-filter-cancel')));
      await _finishSheetAnimation(tester);
      expect(api.calls, hasLength(1));
      await _dispose(tester, api);
    }
  });

  testWidgets('historical STRM state normalizes before its first query', (
    tester,
  ) async {
    for (final capabilities in [
      PlatformCapabilities.ipad,
      PlatformCapabilities.android,
    ]) {
      final api = _LayoutApi();
      await tester.pumpWidget(
        _libraryApp(
          api,
          view: _homeVideosLibrary,
          initialState: const LibraryBrowseState(
            localFilter: LibraryLocalMediaFilter.strm,
          ),
          capabilities: capabilities,
        ),
      );
      await tester.pumpAndSettle();

      expect(api.calls, hasLength(1));
      expect(api.scanCalls, 0);
      expect(find.byTooltip('筛选 · STRM'), findsNothing);
      expect(find.textContaining('STRM 统计'), findsNothing);
      expect(find.byKey(const ValueKey('library-item-grid-0')), findsOneWidget);
      await _dispose(tester, api);
    }
  });

  testWidgets('a shutting down scan service falls back to one media query', (
    tester,
  ) async {
    final api = _LayoutApi();
    final scanService = _scanService(api);
    await tester.pumpWidget(
      _libraryApp(
        api,
        view: _homeVideosLibrary,
        initialState: const LibraryBrowseState(
          localFilter: LibraryLocalMediaFilter.strm,
        ),
        scanService: scanService,
      ),
    );
    await tester.pumpAndSettle();
    expect(api.scanCalls, 1);
    expect(api.calls, isEmpty);

    await scanService.cancelAll();
    await tester.pumpAndSettle();

    expect(scanService.isAvailable, isFalse);
    expect(api.calls, hasLength(1));
    expect(api.scanCalls, 1);
    await openLibraryFilter(tester);
    expect(find.text('来源'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('library-filter-cancel')));
    await _finishSheetAnimation(tester);
    await _dispose(tester, api, scanService: scanService);
  });

  testWidgets('pure photo libraries expose viewed state filtering', (
    tester,
  ) async {
    final api = _LayoutApi();
    await tester.pumpWidget(_libraryApp(api, view: _photoLibrary));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('library-filter-button')), findsOneWidget);
    await openLibraryFilter(tester);
    expect(find.text('媒体类型'), findsNothing);
    expect(find.text('查看状态'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('library-played-unplayed')),
        matching: find.text('未查看'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('library-played-played')),
        matching: find.text('已查看'),
      ),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('library-played-inProgress')),
      findsNothing,
    );
    await selectLibraryPlayedFilter(tester, 'played');
    await applyLibraryFilter(tester);
    expect(api.calls.last.playedFilter, LibraryPlayedFilter.played);
    expect(tester.takeException(), isNull);
    await _dispose(tester, api);
  });

  testWidgets('iPad landscape shows one chrome and a visible five-column row', (
    tester,
  ) async {
    _setView(tester, const Size(1024, 768));
    final api = _LayoutApi(itemCount: 12, longTitles: true);
    var homeCalls = 0;
    var searchCalls = 0;
    var settingsCalls = 0;
    var accountCalls = 0;
    final navigation = HomeShellNavigationActions(
      showHome: () => homeCalls++,
      showSearch: () => searchCalls++,
      openSettings: () async => settingsCalls++,
      openAccount: () async => accountCalls++,
    );

    await tester.pumpWidget(
      _libraryApp(
        api,
        capabilities: PlatformCapabilities.ipad,
        navigationActions: navigation,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(AppBar), findsOneWidget);
    expect(find.text('浏览方式'), findsNothing);
    expect(find.byKey(const ValueKey('library-section-bar')), findsOneWidget);
    for (final scope in const [
      'media',
      'directories',
      'genres',
      'tags',
      'favorites',
    ]) {
      expect(
        find.byKey(ValueKey<String>('library-section-$scope')),
        findsOneWidget,
      );
    }
    expect(find.text('媒体类型'), findsNothing);
    expect(find.byKey(const ValueKey('library-filter-button')), findsOneWidget);
    _expectWideToolbarLayout(tester);
    expect(find.byKey(const ValueKey('large-screen-home')), findsOneWidget);
    expect(find.byKey(const ValueKey('large-screen-search')), findsOneWidget);
    expect(find.byKey(const ValueKey('large-screen-settings')), findsOneWidget);
    expect(find.byKey(const ValueKey('large-screen-account')), findsOneWidget);

    final grid = tester.widget<SliverGrid>(find.byType(SliverGrid));
    final geometry = grid.gridDelegate as LibraryGridGeometry;
    expect(geometry.crossAxisCount, 5);
    expect(geometry.mainAxisExtent, isNotNull);
    final firstRow = [
      for (var index = 0; index < 5; index++)
        tester.getRect(find.byKey(ValueKey('library-item-grid-$index'))),
    ];
    for (final rect in firstRow.skip(1)) {
      expect(rect.top, closeTo(firstRow.first.top, 0.1));
    }
    final secondRow = tester.getRect(
      find.byKey(const ValueKey('library-item-grid-5')),
    );
    expect(secondRow.top, greaterThan(firstRow.first.top));
    expect(firstRow.first.top, greaterThanOrEqualTo(0));
    expect(firstRow.first.bottom, lessThanOrEqualTo(768));

    final firstCard = find.byKey(const ValueKey('library-item-grid-0'));
    final firstTitle = tester.getRect(
      find.descendant(
        of: firstCard,
        matching: find.text('测试项目 0 这是一个很长的媒体标题用于布局测试'),
      ),
    );
    final firstSubtitle = tester.getRect(
      find.descendant(of: firstCard, matching: find.text('Movie')),
    );
    final firstContentBottom = math.max(
      firstTitle.bottom,
      firstSubtitle.bottom,
    );
    final secondPoster = tester.getRect(
      find.descendant(
        of: find.byKey(const ValueKey('library-item-grid-5')),
        matching: find.byType(AspectRatio),
      ),
    );
    final visibleGap = secondPoster.top - firstContentBottom;
    expect(visibleGap, inInclusiveRange(18.0, 44.0));

    await tester.tap(find.byKey(const ValueKey('large-screen-home')));
    await tester.tap(find.byKey(const ValueKey('large-screen-search')));
    await tester.tap(find.byKey(const ValueKey('large-screen-settings')));
    await tester.tap(find.byKey(const ValueKey('large-screen-account')));
    await tester.pump();
    expect((homeCalls, searchCalls, settingsCalls, accountCalls), (1, 1, 1, 1));
    expect(tester.takeException(), isNull);
    await _dispose(tester, api);
  });

  testWidgets(
    'wide iPad centers toolbar actions independently from result summary',
    (tester) async {
      _setView(tester, const Size(1366, 1024));
      final shortSummaryApi = _LayoutApi(itemCount: 60);

      await tester.pumpWidget(
        _libraryApp(shortSummaryApi, capabilities: PlatformCapabilities.ipad),
      );
      await tester.pumpAndSettle();
      final shortSummaryActionCenter = tester
          .getRect(find.byKey(const ValueKey('library-toolbar-action-group')))
          .center
          .dx;
      _expectWideToolbarLayout(tester);
      await _dispose(tester, shortSummaryApi);

      final longSummaryApi = _LayoutApi(
        itemCount: 60,
        reportedTotalCount: 3786,
      );
      await tester.pumpWidget(
        _libraryApp(longSummaryApi, capabilities: PlatformCapabilities.ipad),
      );
      await tester.pumpAndSettle();

      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('library-result-summary')))
            .data,
        '共 3,786 项',
      );
      final longSummaryActionCenter = tester
          .getRect(find.byKey(const ValueKey('library-toolbar-action-group')))
          .center
          .dx;
      _expectWideToolbarLayout(tester);
      expect(longSummaryActionCenter, closeTo(shortSummaryActionCenter, 1));

      await _dispose(tester, longSummaryApi);
    },
  );

  testWidgets('1024px iPad keeps toolbar actions centered without overlap', (
    tester,
  ) async {
    _setView(tester, const Size(1024, 768));
    final api = _LayoutApi(itemCount: 60, reportedTotalCount: 3786);

    await tester.pumpWidget(
      _libraryApp(api, capabilities: PlatformCapabilities.ipad),
    );
    await tester.pumpAndSettle();

    _expectWideToolbarLayout(tester);
    expect(tester.takeException(), isNull);
    await _dispose(tester, api);
  });

  testWidgets('narrow iPad keeps toolbar actions horizontally scrollable', (
    tester,
  ) async {
    _setView(tester, const Size(300, 844));
    final api = _LayoutApi(itemCount: 5);

    await tester.pumpWidget(
      _libraryApp(api, capabilities: PlatformCapabilities.ipad),
    );
    await tester.pumpAndSettle();

    final toolbar = tester.getRect(
      find.byKey(const ValueKey('library-action-bar')),
    );
    final scroll = find.byKey(const ValueKey('library-toolbar-scroll'));
    final more = find.byKey(const ValueKey('library-more-button'));
    expect(tester.getRect(more).right, greaterThan(toolbar.right));

    await tester.drag(scroll, const Offset(-300, 0));
    await tester.pumpAndSettle();
    expect(tester.getRect(more).right, lessThanOrEqualTo(toolbar.right + 1));
    await tester.tap(more);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('library-more-refresh')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('library-more-refresh')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    await _dispose(tester, api);
  });

  testWidgets('wide iPad centers the complete scope button group', (
    tester,
  ) async {
    _setView(tester, const Size(1366, 1024));
    final api = _LayoutApi(itemCount: 5);

    await tester.pumpWidget(
      _libraryApp(api, capabilities: PlatformCapabilities.ipad),
    );
    await tester.pumpAndSettle();

    final bar = tester.getRect(
      find.byKey(const ValueKey('library-section-bar')),
    );
    final first = tester.getRect(
      find.byKey(const ValueKey('library-section-media')),
    );
    final category = tester.getRect(
      find.byKey(const ValueKey('library-section-genres')),
    );
    final last = tester.getRect(
      find.byKey(const ValueKey('library-section-favorites')),
    );
    final groupCenter = (first.left + last.right) / 2;
    expect(groupCenter, closeTo(bar.center.dx, 1.0));
    expect(category.center.dx, closeTo(bar.center.dx, 48.0));
    expect(tester.takeException(), isNull);

    await _dispose(tester, api);
  });

  testWidgets('narrow iPad keeps the scope group horizontally scrollable', (
    tester,
  ) async {
    _setView(tester, const Size(300, 844));
    final api = _LayoutApi(itemCount: 5);

    await tester.pumpWidget(
      _libraryApp(api, capabilities: PlatformCapabilities.ipad),
    );
    await tester.pumpAndSettle();

    final scroll = find.byKey(const ValueKey('library-section-scroll'));
    final bar = tester.getRect(
      find.byKey(const ValueKey('library-section-bar')),
    );
    final lastBefore = tester.getRect(
      find.byKey(const ValueKey('library-section-favorites')),
    );
    expect(lastBefore.right, greaterThan(bar.right));

    await tester.drag(scroll, const Offset(-240, 0));
    await tester.pumpAndSettle();
    final lastAfter = tester.getRect(
      find.byKey(const ValueKey('library-section-favorites')),
    );
    expect(lastAfter.right, lessThanOrEqualTo(bar.right + 1));
    expect(tester.takeException(), isNull);

    await _dispose(tester, api);
  });

  testWidgets('mixed iPad results use typed four-by-three cards', (
    tester,
  ) async {
    _setView(tester, const Size(1024, 768));
    final api = _LayoutApi(itemCount: 8);

    await tester.pumpWidget(
      _libraryApp(
        api,
        view: _homeVideosLibrary,
        capabilities: PlatformCapabilities.ipad,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(LibraryMixedEntryCard), findsWidgets);
    expect(find.byType(LibraryPhotoCard), findsNothing);
    final geometry =
        tester.widget<SliverGrid>(find.byType(SliverGrid)).gridDelegate
            as LibraryGridGeometry;
    expect(geometry, isA<LibraryMixedGridGeometry>());
    expect(geometry.crossAxisCount, 5);
    expect(geometry.childAspectRatio, 4 / 3);
    expect(tester.takeException(), isNull);
    await _dispose(tester, api);
  });

  testWidgets('pure photo iPad results use square photo cards', (tester) async {
    _setView(tester, const Size(1024, 768));
    final api = _LayoutApi(itemCount: 8);

    await tester.pumpWidget(
      _libraryApp(
        api,
        view: _photoLibrary,
        capabilities: PlatformCapabilities.ipad,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(LibraryPhotoCard), findsWidgets);
    expect(find.byType(LibraryMixedEntryCard), findsNothing);
    final geometry =
        tester.widget<SliverGrid>(find.byType(SliverGrid)).gridDelegate
            as LibraryGridGeometry;
    expect(geometry, isA<LibraryPhotoGridGeometry>());
    expect(geometry.crossAxisCount, 5);
    expect(geometry.childAspectRatio, 1);
    expect(tester.takeException(), isNull);
    await _dispose(tester, api);
  });

  testWidgets(
    'auto samples the first video grid and freezes across later pages',
    (tester) async {
      _setView(tester, const Size(1024, 768));
      var wideCount = 40;
      final api = _LayoutApi(
        itemCount: 120,
        ratioForItem: (index, type) =>
            type == LibraryMediaType.video && index < wideCount ? 1.49 : 0.67,
      );
      await tester.pumpWidget(
        _libraryApp(
          api,
          view: _homeVideosLibrary,
          capabilities: PlatformCapabilities.ipad,
        ),
      );
      await tester.pumpAndSettle();
      expect(_visibleGeometry(tester), isA<LibraryMixedGridGeometry>());
      expect(_visibleGeometry(tester).childAspectRatio, 4 / 3);
      await _filterMediaType(tester, 'photo');
      expect(_visibleGeometry(tester), isA<LibraryPhotoGridGeometry>());
      expect(_visibleGeometry(tester).childAspectRatio, 1);
      await _filterMediaType(tester, 'video');
      expect(_visibleGeometry(tester), isA<LibraryLandscapeGridGeometry>());
      expect(_visibleGeometry(tester).crossAxisCount, 4);
      expect(find.byType(MediaLandscapeCard), findsWidgets);

      final browse = find.byType(LibraryBrowseScreen);
      final scrollable = tester.state<ScrollableState>(
        find.descendant(
          of: browse,
          matching: find.byWidgetPredicate(
            (widget) =>
                widget is Scrollable &&
                widget.axisDirection == AxisDirection.down,
          ),
        ),
      );
      scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(api.calls.last.startIndex, 60);
      expect(_visibleGeometry(tester), isA<LibraryLandscapeGridGeometry>());

      wideCount = 0;
      scrollable.position.jumpTo(0);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('library-more-button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('library-more-refresh')));
      await tester.pumpAndSettle();
      expect(_visibleGeometry(tester), isA<LibraryLandscapeGridGeometry>());
      await tester.tap(find.byKey(const ValueKey('library-sort-button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('library-sort-dateAdded')));
      await tester.pumpAndSettle();
      expect(_visibleGeometry(tester), isA<LibraryLandscapeGridGeometry>());
      await _filterMediaType(tester, 'photo');
      await _filterMediaType(tester, 'video');
      expect(_visibleGeometry(tester), isA<LibraryLandscapeGridGeometry>());
      final calls = api.calls.length;
      await _selectView(tester, LibraryViewDensity.auto);
      expect(_visibleGeometry(tester), isA<LibraryMediaGridGeometry>());
      expect(_visibleGeometry(tester).crossAxisCount, 5);
      expect(api.calls, hasLength(calls));
      expect(tester.takeException(), isNull);
      await _dispose(tester, api);
    },
  );

  testWidgets('music videos use raw collection type for a short sample', (
    tester,
  ) async {
    _setView(tester, const Size(1024, 768));
    final api = _LayoutApi(itemCount: 4);
    await tester.pumpWidget(
      _libraryApp(
        api,
        view: _musicVideoLibrary,
        initialState: const LibraryBrowseState(
          mediaType: LibraryMediaType.video,
        ),
        capabilities: PlatformCapabilities.ipad,
      ),
    );
    await tester.pumpAndSettle();
    expect(
      LibraryContentProfile.fromCollectionType(
        _musicVideoLibrary.collectionType,
      ),
      LibraryContentProfile.unknown,
    );
    expect(_visibleGeometry(tester), isA<LibraryLandscapeGridGeometry>());
    expect(api.calls, hasLength(1));
    expect(tester.takeException(), isNull);
    await _dispose(tester, api);
  });

  testWidgets(
    'switching view while scrolled keeps a visible item and the query',
    (tester) async {
      _setView(tester, const Size(1024, 768));
      final api = _LayoutApi(itemCount: 60);
      await tester.pumpWidget(
        _libraryApp(api, capabilities: PlatformCapabilities.ipad),
      );
      await tester.pumpAndSettle();
      final scroller = find.byWidgetPredicate(
        (widget) =>
            widget is Scrollable && widget.axisDirection == AxisDirection.down,
      );
      tester.state<ScrollableState>(scroller).position.jumpTo(1470);
      await tester.pumpAndSettle();
      final bar = tester.getRect(
        find.byKey(const ValueKey('library-action-bar')),
      );
      final visibleBefore = <Key>[
        for (final element in find.byType(MediaPosterCard).evaluate())
          if (tester.getRect(find.byKey(element.widget.key!)).bottom >
                  bar.bottom &&
              tester.getRect(find.byKey(element.widget.key!)).top < 768)
            element.widget.key!,
      ];
      expect(visibleBefore, isNotEmpty);

      await _selectView(tester, LibraryViewDensity.landscape);
      expect(_visibleGeometry(tester), isA<LibraryLandscapeGridGeometry>());
      expect(
        visibleBefore.any((key) {
          final card = find.byKey(key);
          if (card.evaluate().isEmpty) return false;
          final rect = tester.getRect(card);
          return rect.bottom > bar.bottom && rect.top < 768;
        }),
        isTrue,
      );
      expect(api.calls, hasLength(1));
      await _dispose(tester, api);
    },
  );

  testWidgets('details keeps marks, progress and long-press at 2x', (
    tester,
  ) async {
    _setView(tester, const Size(390, 844));
    final api = _LayoutApi(itemCount: 5, showMarkers: true, longTitles: true);
    await tester.pumpWidget(_libraryApp(api, textScale: 2));
    await tester.pumpAndSettle();
    await _selectView(tester, LibraryViewDensity.details);
    final first = find.byKey(const ValueKey('library-item-grid-0'));
    expect(
      find.descendant(of: first, matching: find.text('STRM')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: first, matching: find.text('3 Part')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: first,
        matching: find.byKey(const ValueKey('library-watch-progress')),
      ),
      findsOneWidget,
    );
    expect(tester.widget<InkWell>(first).onTap, isNotNull);
    expect(tester.widget<InkWell>(first).onLongPress, isNotNull);
    expect(api.calls, hasLength(1));
    expect(tester.takeException(), isNull);
    await _dispose(tester, api);
  });

  testWidgets('800dp non-iPad uses wide chrome and narrows at 390dp', (
    tester,
  ) async {
    _setView(tester, const Size(800, 600));
    final api = _LayoutApi(itemCount: 8);
    final navigation = HomeShellNavigationActions(
      showHome: () {},
      showSearch: () {},
      openSettings: () async {},
      openAccount: () async {},
    );

    await tester.pumpWidget(
      _libraryApp(
        api,
        capabilities: PlatformCapabilities.android,
        navigationActions: navigation,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('large-screen-home')), findsOneWidget);
    expect(find.byKey(const ValueKey('large-screen-search')), findsOneWidget);
    final grid = tester.widget<SliverGrid>(find.byType(SliverGrid));
    final geometry = grid.gridDelegate as LibraryGridGeometry;
    expect(geometry.crossAxisCount, isNull);
    tester.view.physicalSize = const Size(390, 844);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('large-screen-home')), findsNothing);
    expect(find.byKey(const ValueKey('large-screen-search')), findsNothing);
    expect(api.calls, hasLength(1));
    expect(tester.takeException(), isNull);
    await _dispose(tester, api);
  });

  for (final entry in const [
    (Size(1024, 768), 2.0),
    (Size(1366, 1024), 1.3),
    (Size(768, 1024), 2.0),
    (Size(390, 844), 2.0),
  ]) {
    testWidgets(
      'iPad library fits ${entry.$1.width}x${entry.$1.height} at ${entry.$2}x text',
      (tester) async {
        _setView(tester, entry.$1);
        final api = _LayoutApi(itemCount: 8);
        await tester.pumpWidget(
          _libraryApp(
            api,
            capabilities: PlatformCapabilities.ipad,
            textScale: entry.$2,
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('library-item-grid-0')),
          findsOneWidget,
        );
        expect(find.text('浏览方式'), findsNothing);
        expect(tester.takeException(), isNull);
        await _dispose(tester, api);
      },
    );
  }
}

void _expectWideToolbarLayout(WidgetTester tester) {
  final toolbar = tester.getRect(
    find.byKey(const ValueKey('library-action-bar')),
  );
  final summary = tester.getRect(
    find.byKey(const ValueKey('library-toolbar-summary-region')),
  );
  final actionGroup = tester.getRect(
    find.byKey(const ValueKey('library-toolbar-action-group')),
  );

  expect(actionGroup.center.dx, closeTo(toolbar.center.dx, 3));
  expect(summary.left, greaterThanOrEqualTo(toolbar.left));
  expect(summary.right, lessThan(actionGroup.left));
  for (final key in const [
    'library-play-all-button',
    'library-shuffle-button',
    'library-sort-button',
    'library-sort-direction-button',
    'library-filter-button',
    'library-density-button',
    'library-more-button',
  ]) {
    expect(find.byKey(ValueKey(key)), findsOneWidget);
    final rect = tester.getRect(find.byKey(ValueKey(key)));
    expect(rect.left, greaterThanOrEqualTo(toolbar.left));
    expect(rect.right, lessThanOrEqualTo(toolbar.right));
  }
  expect(tester.takeException(), isNull);
}

bool _isSelected(WidgetTester tester, String key) =>
    tester.widget<ChoiceChip>(find.byKey(ValueKey(key))).selected;

LibraryGridGeometry _visibleGeometry(WidgetTester tester) =>
    tester.widget<SliverGrid>(find.byType(SliverGrid)).gridDelegate
        as LibraryGridGeometry;

Future<void> _filterMediaType(WidgetTester tester, String name) async {
  await openLibraryFilter(tester);
  await selectLibraryMediaType(tester, name);
  await applyLibraryFilter(tester);
}

Future<void> _selectView(
  WidgetTester tester,
  LibraryViewDensity density,
) async {
  final button = find.byKey(const ValueKey('library-density-button'));
  if (button.hitTestable().evaluate().isEmpty) {
    await tester.drag(
      find.byKey(const ValueKey('library-toolbar-scroll')),
      const Offset(-280, 0),
    );
    await tester.pumpAndSettle();
  }
  await tester.tap(button);
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(ValueKey('library-density-${density.name}')));
  await tester.pumpAndSettle();
}

Future<void> _finishSheetAnimation(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

void _setView(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _dispose(
  WidgetTester tester,
  EmbyApi api, {
  LibraryLocalMediaScanService? scanService,
}) async {
  await tester.pumpWidget(const SizedBox.shrink());
  if (scanService != null) {
    await scanService.cancelAll();
    scanService.dispose();
  }
  await api.dispose();
}

Widget _libraryApp(
  EmbyApi api, {
  EmbyItem view = _movieLibrary,
  LibraryBrowseState initialState = const LibraryBrowseState(),
  PlatformCapabilities capabilities = PlatformCapabilities.android,
  HomeShellNavigationActions? navigationActions,
  LibraryLocalMediaScanService? scanService,
  double textScale = 1,
}) => MaterialApp(
  theme: ThemeData.dark(useMaterial3: true),
  builder: (context, child) => MediaQuery(
    data: MediaQuery.of(
      context,
    ).copyWith(textScaler: TextScaler.linear(textScale)),
    child: child!,
  ),
  home: LibraryBrowseScreen.root(
    api: api,
    view: view,
    initialState: initialState,
    profile: LibraryContentProfile.fromCollectionType(view.collectionType),
    categorySettings: _allSettings,
    platformCapabilities: capabilities,
    navigationActions: navigationActions,
    libraryScanService: scanService,
  ),
);

class _LayoutCall {
  const _LayoutCall({
    required this.mediaType,
    required this.playedFilter,
    required this.startIndex,
  });

  final LibraryMediaType mediaType;
  final LibraryPlayedFilter playedFilter;
  final int startIndex;
}

class _LayoutApi extends EmbyApi {
  _LayoutApi({
    this.itemCount = 1,
    this.longTitles = false,
    this.reportedTotalCount,
    this.ratioForItem,
    this.showMarkers = false,
  }) : super(_session, dio: Dio());

  final int itemCount;
  final bool longTitles;
  final int? reportedTotalCount;
  final double? Function(int index, LibraryMediaType type)? ratioForItem;
  final bool showMarkers;
  final List<_LayoutCall> calls = [];
  int scanCalls = 0;

  @override
  int? confirmedPartCount(String itemId) => showMarkers ? 3 : null;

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
    calls.add(
      _LayoutCall(
        mediaType: mediaType,
        playedFilter: playedFilter,
        startIndex: startIndex,
      ),
    );
    return _page(
      mediaType: mediaType,
      profile: profile,
      startIndex: startIndex,
      limit: limit,
    );
  }

  @override
  Future<EmbyItemPage> getLocalMediaScanCandidates({
    required String parentId,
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
    scanCalls++;
    return _page(
      mediaType: mediaType,
      profile: LibraryContentProfile.homeVideosAndPhotos,
      startIndex: startIndex,
      limit: limit,
    );
  }

  EmbyItemPage _page({
    required LibraryMediaType mediaType,
    required LibraryContentProfile profile,
    required int startIndex,
    required int limit,
  }) {
    final type =
        mediaType == LibraryMediaType.photo ||
            profile.kind == LibraryContentProfileKind.photos
        ? 'Photo'
        : 'Movie';
    final items = [
      for (
        var index = startIndex;
        index < math.min(itemCount, startIndex + limit);
        index++
      )
        EmbyItem(
          id: 'grid-$index',
          name: longTitles ? '测试项目 $index 这是一个很长的媒体标题用于布局测试' : '测试项目 $index',
          type: type,
          mediaType: type == 'Photo' ? 'Photo' : 'Video',
          primaryImageAspectRatio: ratioForItem?.call(index, mediaType),
          path: showMarkers ? '/media/sample.strm' : null,
          partCount: showMarkers ? 3 : null,
          imageTags: const {},
          backdropImageTags: const [],
          genres: const [],
          userData: EmbyUserData(playedPercentage: showMarkers ? 40 : 0),
        ),
    ];
    return EmbyItemPage(
      items: items,
      totalRecordCount: reportedTotalCount ?? itemCount,
      rawItemCount: items.length,
    );
  }
}

LibraryLocalMediaScanService _scanService(EmbyApi api) =>
    LibraryLocalMediaScanService(
      api: api,
      scope: ServerScope.fromSession(api.session),
      delay: (_) => Future<void>.value(),
    );

const _allSettings = LibraryCategorySettings(
  showMovies: true,
  showSeries: true,
  showVideos: true,
  showPhotos: true,
  showFavorites: true,
  showFolders: true,
);

const _movieLibrary = EmbyItem(
  id: 'library-movie',
  name: '电影',
  type: 'CollectionFolder',
  collectionType: 'movies',
  imageTags: {},
  backdropImageTags: [],
  genres: [],
  userData: EmbyUserData(),
);

const _homeVideosLibrary = EmbyItem(
  id: 'library-homevideos',
  name: '家庭视频和照片',
  type: 'CollectionFolder',
  collectionType: 'homevideos',
  imageTags: {},
  backdropImageTags: [],
  genres: [],
  userData: EmbyUserData(),
);

const _photoLibrary = EmbyItem(
  id: 'library-photos',
  name: '图片',
  type: 'CollectionFolder',
  collectionType: 'photos',
  imageTags: {},
  backdropImageTags: [],
  genres: [],
  userData: EmbyUserData(),
);

const _musicVideoLibrary = EmbyItem(
  id: 'library-musicvideos',
  name: '音乐视频',
  type: 'CollectionFolder',
  collectionType: 'musicvideos',
  imageTags: {},
  backdropImageTags: [],
  genres: [],
  userData: EmbyUserData(),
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
