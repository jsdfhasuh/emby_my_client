import 'dart:async';

import 'package:dio/dio.dart';
import 'package:emby_my_client/core/server_scope.dart';
import 'package:emby_my_client/data/emby_api.dart';
import 'package:emby_my_client/library/library_alphabet_filter.dart';
import 'package:emby_my_client/library/library_browse_state.dart';
import 'package:emby_my_client/library/library_content_profile.dart';
import 'package:emby_my_client/models/emby_models.dart';
import 'package:emby_my_client/settings/library_category_settings.dart';
import 'package:emby_my_client/settings/library_sort_preferences.dart';
import 'package:emby_my_client/ui/home_screen.dart';
import 'package:emby_my_client/ui/library_screen.dart';
import 'package:emby_my_client/ui/widgets/media_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'library_filter_test_helpers.dart';

void main() {
  test('root state restores the stored sort before it is pushed', () async {
    final store = MemoryLibrarySortPreferenceStore();
    final api = _SortApi();
    await store.save(_scope, _library.id, _playCountDescending);

    final state = await restoreLibraryRootSortState(
      api: api,
      libraryId: _library.id,
      store: store,
    );

    expect(state.sortBy, LibrarySortBy.playCount);
    expect(state.sortOrder, LibrarySortOrder.descending);
  });

  testWidgets('HomeScreen enters a library with the restored first query', (
    tester,
  ) async {
    final store = MemoryLibrarySortPreferenceStore();
    final api = _SortApi();
    await store.save(_scope, _library.id, _playCountDescending);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: HomeScreen(
            api: api,
            categorySettings: _allCategories,
            sortPreferenceStore: store,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text(_library.name));
    await tester.pumpAndSettle();

    expect(api.mediaCalls, isNotEmpty);
    expect(api.mediaCalls.first.sortBy, LibrarySortBy.playCount);
    expect(api.mediaCalls.first.sortOrder, LibrarySortOrder.descending);
  });

  testWidgets('LibraryScreen enters a library with the restored first query', (
    tester,
  ) async {
    final store = MemoryLibrarySortPreferenceStore();
    final api = _SortApi();
    await store.save(_scope, _library.id, _playCountDescending);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: LibraryScreen(
          api: api,
          categorySettings: _allCategories,
          sortPreferenceStore: store,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text(_library.name));
    await tester.pumpAndSettle();

    expect(api.mediaCalls, isNotEmpty);
    expect(api.mediaCalls.first.sortBy, LibrarySortBy.playCount);
    expect(api.mediaCalls.first.sortOrder, LibrarySortOrder.descending);
  });

  testWidgets(
    'root sort selection and direction are persisted asynchronously',
    (tester) async {
      final store = MemoryLibrarySortPreferenceStore();
      final api = _SortApi();

      await tester.pumpWidget(_rootApp(api, store));
      await tester.pumpAndSettle();

      await _selectSort(tester, 'playCount');
      expect(
        await store.load(_scope, _library.id),
        const LibrarySortPreference(
          sortBy: LibrarySortBy.playCount,
          sortOrder: LibrarySortOrder.ascending,
        ),
      );

      await tester.tap(
        find.byKey(const ValueKey('library-sort-direction-button')),
      );
      await tester.pumpAndSettle();
      expect(await store.load(_scope, _library.id), _playCountDescending);
    },
  );

  testWidgets('root favorites sorting persists in the favorites scope', (
    tester,
  ) async {
    final store = MemoryLibrarySortPreferenceStore();
    final api = _SortApi();

    await tester.pumpWidget(_rootApp(api, store));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('library-section-favorites')));
    await tester.pumpAndSettle();
    await _selectSort(tester, 'playCount');

    expect(
      await store.load(_scope, _library.id),
      const LibrarySortPreference(
        scope: LibraryBrowseScope.favorites,
        sortBy: LibrarySortBy.playCount,
        sortOrder: LibrarySortOrder.ascending,
      ),
    );
  });

  testWidgets(
    'root directory sorting persists the last selected sort and scope',
    (tester) async {
      final store = MemoryLibrarySortPreferenceStore();
      final api = _SortApi();
      await store.save(_scope, _library.id, _playCountDescending);

      await tester.pumpWidget(
        _rootApp(
          api,
          store,
          initialState: const LibraryBrowseState(
            sortBy: LibrarySortBy.playCount,
            sortOrder: LibrarySortOrder.descending,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey('library-section-directories')),
      );
      await tester.pumpAndSettle();
      await _selectSort(tester, 'dateAdded');
      await tester.tap(
        find.byKey(const ValueKey('library-sort-direction-button')),
      );
      await tester.pumpAndSettle();

      expect(
        await store.load(_scope, _library.id),
        const LibrarySortPreference(
          scope: LibraryBrowseScope.directory,
          sortBy: LibrarySortBy.dateAdded,
          sortOrder: LibrarySortOrder.ascending,
        ),
      );
    },
  );

  for (final collectionType in ['movies', 'homevideos', 'photos']) {
    for (final fromHome in [true, false]) {
      testWidgets(
        '$collectionType restores directory and sorting on reentry from '
        '${fromHome ? 'home' : 'libraries'}',
        (tester) async {
          final store = MemoryLibrarySortPreferenceStore();
          final library = EmbyItem(
            id: _library.id,
            name: _library.name,
            type: 'CollectionFolder',
            collectionType: collectionType,
            imageTags: const {},
            backdropImageTags: const [],
            genres: const [],
            userData: const EmbyUserData(),
          );
          final api = _SortApi(library: library);
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData.dark(useMaterial3: true),
              home: Scaffold(
                body: fromHome
                    ? HomeScreen(
                        api: api,
                        categorySettings: _allCategories,
                        sortPreferenceStore: store,
                      )
                    : LibraryScreen(
                        api: api,
                        categorySettings: _allCategories,
                        sortPreferenceStore: store,
                      ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text(library.name));
          await tester.pumpAndSettle();
          expect(api.mediaCalls.single.sortBy, LibrarySortBy.name);
          expect(api.mediaCalls.single.sortOrder, LibrarySortOrder.ascending);
          expect(api.directoryCalls, isEmpty);

          await tester.tap(
            find.byKey(const ValueKey('library-section-directories')),
          );
          await tester.pumpAndSettle();
          await _selectSort(tester, 'dateAdded');
          await tester.tap(
            find.byKey(const ValueKey('library-sort-direction-button')),
          );
          await tester.pumpAndSettle();
          await tester.pageBack();
          await tester.pumpAndSettle();
          api.mediaCalls.clear();
          api.directoryCalls.clear();

          await tester.tap(find.text(library.name));
          await tester.pumpAndSettle();
          expect(api.mediaCalls, isEmpty);
          expect(api.directoryCalls.single.sortBy, LibrarySortBy.dateAdded);
          expect(
            api.directoryCalls.single.sortOrder,
            LibrarySortOrder.descending,
          );

          await tester.tap(find.byKey(const ValueKey('library-section-media')));
          await tester.pumpAndSettle();
          expect(api.mediaCalls.single.sortBy, LibrarySortBy.dateAdded);
          expect(api.mediaCalls.single.sortOrder, LibrarySortOrder.descending);
          await tester.pageBack();
          await tester.pumpAndSettle();
          api.mediaCalls.clear();
          api.directoryCalls.clear();
          await tester.tap(find.text(library.name));
          await tester.pumpAndSettle();
          expect(api.directoryCalls, isEmpty);
          expect(api.mediaCalls.single.sortBy, LibrarySortBy.dateAdded);
          expect(api.mediaCalls.single.sortOrder, LibrarySortOrder.descending);
        },
      );
    }
  }

  testWidgets(
    'home video folders inherit filters and keep their own changes on reentry',
    (tester) async {
      final api = _SortApi(
        library: EmbyItem.fromJson({
          'Id': _library.id,
          'Name': _library.name,
          'Type': 'CollectionFolder',
          'CollectionType': 'homevideos',
        }),
        directoryItems: const [_folder, _movie],
      );
      final folder = find.byKey(ValueKey('library-group-${_folder.id}'));
      final movie = find.byKey(ValueKey('library-group-${_movie.id}'));
      Future<void> tapAndSettle(Finder entry) async {
        await tester.tap(entry);
        await tester.pumpAndSettle();
      }

      Future<void> openAndCheckFilters() async {
        await openLibraryFilter(tester);
        for (final key in [
          'library-media-type-video',
          'library-played-played',
        ]) {
          expect(
            tester.widget<ChoiceChip>(find.byKey(ValueKey(key))).selected,
            isTrue,
          );
        }
      }

      await tester.pumpWidget(
        MaterialApp(
          home: LibraryScreen(
            api: api,
            categorySettings: _allCategories,
            sortPreferenceStore: MemoryLibrarySortPreferenceStore(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tapAndSettle(find.text(_library.name));
      await tapAndSettle(
        find.byKey(const ValueKey('library-section-directories')),
      );
      await _selectSort(tester, 'dateAdded');
      await openLibraryFilter(tester);
      await selectLibraryMediaType(tester, 'video');
      await selectLibraryPlayedFilter(tester, 'played');
      await applyLibraryFilter(tester);
      await tester.pumpAndSettle();

      await tapAndSettle(folder);
      expect(api.directoryCalls.last.sortBy, LibrarySortBy.dateAdded);
      expect(movie, findsNothing);
      await openAndCheckFilters();
      await tester.tap(find.byKey(const ValueKey('library-filter-reset')));
      await tester.pump();
      await applyLibraryFilter(tester);
      await tester.pumpAndSettle();
      await _selectSort(tester, 'name');
      expect(movie, findsOneWidget);

      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(movie, findsNothing);
      await tester.pageBack();
      await tester.pumpAndSettle();
      api.directoryCalls.clear();
      await tapAndSettle(find.text(_library.name));
      expect(api.directoryCalls.single.sortBy, LibrarySortBy.dateAdded);
      expect(movie, findsNothing);
      await openAndCheckFilters();
      await tapAndSettle(find.byKey(const ValueKey('library-filter-cancel')));
      await tapAndSettle(folder);
      expect(api.directoryCalls, hasLength(2));
      expect(api.directoryCalls.last.sortBy, LibrarySortBy.name);
      expect(movie, findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await api.dispose();
    },
  );

  for (final scope in [LibraryBrowseScope.genres, LibraryBrowseScope.tags]) {
    testWidgets(
      '${scope.name} remembers its tab without losing media sorting',
      (tester) async {
        final store = MemoryLibrarySortPreferenceStore();
        final api = _SortApi();
        await tester.pumpWidget(_rootApp(api, store));
        await tester.pumpAndSettle();
        await _selectSort(tester, 'dateAdded');
        await tester.tap(find.byKey(ValueKey('library-section-${scope.name}')));
        await tester.pumpAndSettle();
        final restored = await restoreLibraryRootSortState(
          api: api,
          libraryId: _library.id,
          store: store,
        );
        expect(restored.scope, scope);
        expect(restored.sortBy, LibrarySortBy.dateAdded);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(_rootApp(api, store, initialState: restored));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('library-section-media')));
        await tester.pumpAndSettle();
        expect(api.mediaCalls.last.sortBy, LibrarySortBy.dateAdded);
        expect(
          (await store.load(_scope, _library.id))?.scope,
          LibraryBrowseScope.media,
        );
      },
    );
  }

  testWidgets(
    'hidden restored directory falls back to media with saved sorting',
    (tester) async {
      final api = _SortApi();
      await tester.pumpWidget(
        MaterialApp(
          home: LibraryBrowseScreen.root(
            api: api,
            view: _library,
            categorySettings: const LibraryCategorySettings(showFolders: false),
            initialState: const LibraryBrowseState.directory(
              sortBy: LibrarySortBy.dateAdded,
              sortOrder: LibrarySortOrder.descending,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(api.directoryCalls, isEmpty);
      expect(api.mediaCalls.single.sortBy, LibrarySortBy.dateAdded);
      expect(api.mediaCalls.single.sortOrder, LibrarySortOrder.descending);
    },
  );

  testWidgets('reset clears an existing sort preference', (tester) async {
    final store = MemoryLibrarySortPreferenceStore();
    final api = _SortApi();
    await store.save(_scope, _library.id, _playCountDescending);

    await tester.pumpWidget(
      _rootApp(
        api,
        store,
        initialState: const LibraryBrowseState(
          sortBy: LibrarySortBy.playCount,
          sortOrder: LibrarySortOrder.descending,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await _reset(tester);

    expect(await store.load(_scope, _library.id), isNull);
    expect(find.byTooltip('排序方式'), findsOneWidget);
    expect(api.mediaCalls.last.sortBy, LibrarySortBy.name);
    expect(api.mediaCalls.last.sortOrder, LibrarySortOrder.ascending);
  });

  testWidgets('reset clears a stored value even when the reducer is a no-op', (
    tester,
  ) async {
    final store = MemoryLibrarySortPreferenceStore();
    final api = _SortApi();
    await store.save(_scope, _library.id, _playCountDescending);

    await tester.pumpWidget(_rootApp(api, store));
    await tester.pumpAndSettle();
    await _reset(tester);

    expect(await store.load(_scope, _library.id), isNull);
  });

  testWidgets('reset clears both the selected tab and remembered sorting', (
    tester,
  ) async {
    final store = MemoryLibrarySortPreferenceStore();
    final api = _SortApi();
    await tester.pumpWidget(_rootApp(api, store));
    await tester.pumpAndSettle();
    await _selectSort(tester, 'dateAdded');
    await tester.tap(find.byKey(const ValueKey('library-section-directories')));
    await tester.pumpAndSettle();

    await _reset(tester);
    expect(await store.load(_scope, _library.id), isNull);
    expect(
      await restoreLibraryRootSortState(
        api: api,
        libraryId: _library.id,
        store: store,
      ),
      const LibraryBrowseState(),
    );
    await tester.tap(find.byKey(const ValueKey('library-section-directories')));
    await tester.pumpAndSettle();
    expect(api.directoryCalls.last.sortBy, LibrarySortBy.name);
    expect(api.directoryCalls.last.sortOrder, LibrarySortOrder.ascending);
  });

  testWidgets('preference load and save failures do not block browsing', (
    tester,
  ) async {
    final store = _FailingSortPreferenceStore();
    final api = _SortApi();

    final restored = await restoreLibraryRootSortState(
      api: api,
      libraryId: _library.id,
      store: store,
    );
    expect(restored, const LibraryBrowseState());

    await tester.pumpWidget(_rootApp(api, store));
    await tester.pumpAndSettle();
    await _selectSort(tester, 'playCount');

    expect(api.mediaCalls.last.sortBy, LibrarySortBy.playCount);
    expect(api.mediaCalls, isNotEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'known directory shares the library view and parent restores it',
    (tester) async {
      final store = MemoryLibrarySortPreferenceStore();
      final api = _SortApi(directoryItems: [_folder]);
      await store.updateDensity(
        _scope,
        _library.id,
        LibraryViewDensity.landscape,
      );
      await store.updateDensity(
        _scope,
        'other-library',
        LibraryViewDensity.compact,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: LibraryScreen(
            api: api,
            sortPreferenceStore: store,
            categorySettings: _allCategories,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(_library.name));
      await tester.pumpAndSettle();
      expect(find.byType(MediaLandscapeCard), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('library-section-directories')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('library-group-${_folder.id}')));
      await tester.pumpAndSettle();
      expect(_activeDensity(tester), LibraryViewDensity.landscape);
      expect(
        find.byKey(const ValueKey('library-directory-breadcrumbs')),
        findsOneWidget,
      );
      await _selectDensity(tester, LibraryViewDensity.details);
      expect(find.byKey(ValueKey('library-item-${_movie.id}')), findsOneWidget);
      expect(
        (await store.load(_scope, _library.id))?.density,
        LibraryViewDensity.details,
      );
      expect(await store.load(_scope, _folder.id), isNull);
      expect(
        (await store.load(_scope, 'other-library'))?.density,
        LibraryViewDensity.compact,
      );

      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(_activeDensity(tester), LibraryViewDensity.details);
      await _reset(tester);
      expect(_activeDensity(tester), LibraryViewDensity.details);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.text(_library.name));
      await tester.pumpAndSettle();
      expect(_activeDensity(tester), LibraryViewDensity.details);
      expect(find.byType(MediaLandscapeCard), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await api.dispose();
    },
  );

  testWidgets('unknown-root directories leave library preferences intact', (
    tester,
  ) async {
    final store = MemoryLibrarySortPreferenceStore();
    final api = _SortApi();

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: LibraryBrowseScreen.directory(
          api: api,
          view: _folder,
          sortPreferenceStore: store,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('library-section-bar')), findsNothing);
    await _selectSort(tester, 'dateAdded');
    await tester.tap(
      find.byKey(const ValueKey('library-sort-direction-button')),
    );
    await tester.pumpAndSettle();
    await _selectDensity(tester, LibraryViewDensity.details);
    expect(_activeDensity(tester), LibraryViewDensity.details);
    expect(await store.load(_scope, _folder.id), isNull);
    expect(await store.load(_scope, _library.id), isNull);
  });

  testWidgets('a photo folder ignores video-only filters saved from search', (
    tester,
  ) async {
    final store = MemoryLibrarySortPreferenceStore();
    final api = _SortApi();
    addTearDown(api.dispose);
    await store.save(
      _scope,
      'directory:${_folder.id}',
      const LibrarySortPreference(
        scope: LibraryBrowseScope.directory,
        sortBy: LibrarySortBy.dateAdded,
        sortOrder: LibrarySortOrder.descending,
        directoryMediaType: LibraryMediaType.video,
        directoryPlayedFilter: LibraryPlayedFilter.inProgress,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: LibraryBrowseScreen.directory(
          api: api,
          view: _folder,
          profile: LibraryContentProfile.photos,
          sortPreferenceStore: store,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(api.directoryCalls.single.sortBy, LibrarySortBy.dateAdded);
    expect(find.textContaining('观看中'), findsNothing);
    expect(find.byKey(ValueKey('library-group-${_movie.id}')), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('category index hides density while the facet shares it', (
    tester,
  ) async {
    final store = MemoryLibrarySortPreferenceStore();
    final api = _SortApi(genres: [_genre]);
    await store.updateDensity(
      _scope,
      _library.id,
      LibraryViewDensity.landscape,
    );
    await tester.pumpWidget(_rootApp(api, store));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('library-section-genres')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('library-density-button')), findsNothing);
    await tester.tap(find.byKey(ValueKey('library-group-${_genre.id}')));
    await tester.pumpAndSettle();
    expect(find.byType(MediaLandscapeCard), findsOneWidget);
    await _selectDensity(tester, LibraryViewDensity.poster);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('library-section-media')));
    await tester.pumpAndSettle();
    expect(_activeDensity(tester), LibraryViewDensity.poster);
    expect(find.byType(MediaPosterCard), findsOneWidget);
    expect(await store.load(_scope, _genre.id), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await api.dispose();
  });

  testWidgets('facet pages do not persist temporary sorting', (tester) async {
    final store = MemoryLibrarySortPreferenceStore();
    final api = _SortApi();

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: LibraryBrowseScreen.facet(
          api: api,
          view: _library,
          facet: const LibraryFacet(
            id: 'genre-1',
            name: 'Action',
            kind: LibraryFacetKind.genre,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await _selectSort(tester, 'dateAdded');
    await tester.tap(
      find.byKey(const ValueKey('library-sort-direction-button')),
    );
    await tester.pumpAndSettle();
    expect(await store.load(_scope, _library.id), isNull);
  });

  testWidgets(
    'HomeScreen allows only one library open and releases its navigation lock',
    (tester) async {
      final store = _DelayedSortPreferenceStore();
      final api = _SortApi();
      final observer = _CountingNavigatorObserver();

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          navigatorObservers: [observer],
          home: Scaffold(
            body: HomeScreen(
              api: api,
              categorySettings: _allCategories,
              sortPreferenceStore: store,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text(_library.name));
      await tester.pump();
      await tester.tap(find.text(_library.name));
      await tester.pump();
      expect(store.loadCalls, 1);

      store.completeNext();
      await tester.pumpAndSettle();
      expect(observer.pushedRoutes, 1);
      await tester.pageBack();
      await tester.pumpAndSettle();

      await tester.tap(find.text(_library.name));
      await tester.pump();
      expect(store.loadCalls, 2);
      store.failNext(StateError('fixture'));
      await tester.pumpAndSettle();
      expect(observer.pushedRoutes, 2);
      await tester.pageBack();
      await tester.pumpAndSettle();

      await tester.tap(find.text(_library.name));
      await tester.pump();
      expect(store.loadCalls, 3);
      store.completeNext();
      await tester.pumpAndSettle();
      expect(observer.pushedRoutes, 3);
    },
  );

  testWidgets(
    'LibraryScreen allows only one library open and releases its navigation lock',
    (tester) async {
      final store = _DelayedSortPreferenceStore();
      final api = _SortApi();
      final observer = _CountingNavigatorObserver();

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          navigatorObservers: [observer],
          home: LibraryScreen(
            api: api,
            categorySettings: _allCategories,
            sortPreferenceStore: store,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text(_library.name));
      await tester.pump();
      await tester.tap(find.text(_library.name));
      await tester.pump();
      expect(store.loadCalls, 1);

      store.completeNext();
      await tester.pumpAndSettle();
      expect(observer.pushedRoutes, 1);
      await tester.pageBack();
      await tester.pumpAndSettle();

      await tester.tap(find.text(_library.name));
      await tester.pump();
      expect(store.loadCalls, 2);
      store.failNext(StateError('fixture'));
      await tester.pumpAndSettle();
      expect(observer.pushedRoutes, 2);
      await tester.pageBack();
      await tester.pumpAndSettle();

      await tester.tap(find.text(_library.name));
      await tester.pump();
      expect(store.loadCalls, 3);
      store.completeNext();
      await tester.pumpAndSettle();
      expect(observer.pushedRoutes, 3);
    },
  );
}

MaterialApp _rootApp(
  _SortApi api,
  LibrarySortPreferenceStore store, {
  LibraryBrowseState initialState = const LibraryBrowseState(),
}) => MaterialApp(
  theme: ThemeData.dark(useMaterial3: true),
  home: LibraryBrowseScreen.root(
    api: api,
    view: _library,
    categorySettings: _allCategories,
    sortPreferenceStore: store,
    initialState: initialState,
  ),
);

Future<void> _selectSort(WidgetTester tester, String name) async {
  await tester.tap(find.byKey(const ValueKey('library-sort-button')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(ValueKey('library-sort-$name')));
  await tester.pumpAndSettle();
}

Future<void> _reset(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('library-more-button')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('library-more-reset')));
  await tester.pumpAndSettle();
}

LibraryViewDensity? _activeDensity(WidgetTester tester) => tester
    .widget<PopupMenuButton<LibraryViewDensity>>(
      find.byKey(const ValueKey('library-density-button')),
    )
    .initialValue;

Future<void> _selectDensity(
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

class _FailingSortPreferenceStore extends MemoryLibrarySortPreferenceStore {
  @override
  Future<LibrarySortPreference?> load(ServerScope scope, String libraryId) =>
      Future<LibrarySortPreference?>.error(StateError('fixture'));

  @override
  Future<void> updateSort(
    ServerScope scope,
    String libraryId,
    LibrarySortPreference preference,
  ) => Future<void>.error(StateError('fixture'));

  @override
  Future<void> clearLibrary(ServerScope scope, String libraryId) =>
      Future<void>.error(StateError('fixture'));

  @override
  Future<void> clear(ServerScope scope) =>
      Future<void>.error(StateError('fixture'));
}

class _DelayedSortPreferenceStore extends MemoryLibrarySortPreferenceStore {
  final List<Completer<LibrarySortPreference?>> _pendingLoads = [];
  int loadCalls = 0;

  @override
  Future<LibrarySortPreference?> load(ServerScope scope, String libraryId) {
    loadCalls++;
    final completer = Completer<LibrarySortPreference?>();
    _pendingLoads.add(completer);
    return completer.future;
  }

  void completeNext([LibrarySortPreference? preference]) {
    _pendingLoads.removeAt(0).complete(preference);
  }

  void failNext(Object error) {
    _pendingLoads.removeAt(0).completeError(error);
  }

  @override
  Future<void> save(
    ServerScope scope,
    String libraryId,
    LibrarySortPreference preference,
  ) => Future<void>.value();

  @override
  Future<void> clearLibrary(ServerScope scope, String libraryId) =>
      Future<void>.value();

  @override
  Future<void> clear(ServerScope scope) => Future<void>.value();
}

class _CountingNavigatorObserver extends NavigatorObserver {
  int pushedRoutes = 0;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (previousRoute != null) pushedRoutes++;
    super.didPush(route, previousRoute);
  }
}

class _SortApi extends EmbyApi {
  _SortApi({
    this.library = _library,
    this.directoryItems = const [_movie],
    this.genres = const [],
  }) : super(_session, dio: Dio());

  final EmbyItem library;
  final List<EmbyItem> directoryItems;
  final List<EmbyItem> genres;
  final List<_MediaCall> mediaCalls = [];
  final List<_MediaCall> directoryCalls = [];

  @override
  Future<HomeData> getHomeBase() async =>
      HomeData(views: [library], resume: const [], latestSections: const []);

  @override
  Future<HomeLatestSection?> getHomeLatestSection(EmbyItem library) async =>
      null;

  @override
  Future<List<EmbyItem>> getViews() async => [library];

  @override
  Future<EmbyItemPage> getLibraryGenres({
    required String parentId,
    LibraryContentProfile profile = LibraryContentProfile.unknown,
    int startIndex = 0,
    int limit = 60,
  }) async => EmbyItemPage(
    items: genres,
    rawItemCount: genres.length,
    totalRecordCount: genres.length,
  );

  @override
  Future<EmbyItemPage> getLibraryTags({
    required String parentId,
    LibraryContentProfile profile = LibraryContentProfile.unknown,
    int startIndex = 0,
    int limit = 60,
  }) async =>
      const EmbyItemPage(items: [], rawItemCount: 0, totalRecordCount: 0);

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
    mediaCalls.add(
      _MediaCall(sortBy: sortBy, sortOrder: sortOrder, parentId: parentId),
    );
    return const EmbyItemPage(
      items: [_movie],
      rawItemCount: 1,
      totalRecordCount: 1,
    );
  }

  @override
  Future<EmbyItemPage> getDirectoryChildren({
    required String parentId,
    int startIndex = 0,
    int limit = 60,
    LibrarySortBy sortBy = LibrarySortBy.name,
    LibrarySortOrder sortOrder = LibrarySortOrder.ascending,
  }) async {
    directoryCalls.add(
      _MediaCall(sortBy: sortBy, sortOrder: sortOrder, parentId: parentId),
    );
    final items = parentId == _folder.id ? const [_movie] : directoryItems;
    return EmbyItemPage(
      items: items,
      rawItemCount: items.length,
      totalRecordCount: items.length,
    );
  }
}

class _MediaCall {
  const _MediaCall({
    required this.sortBy,
    required this.sortOrder,
    required this.parentId,
  });

  final LibrarySortBy sortBy;
  final LibrarySortOrder sortOrder;
  final String parentId;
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

const _scope = ServerScope(serverId: 'server-1', userId: 'user-1');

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

const _movie = EmbyItem(
  id: 'movie-1',
  name: 'Test Movie',
  type: 'Movie',
  imageTags: {},
  backdropImageTags: [],
  genres: [],
  userData: EmbyUserData(),
);

const _folder = EmbyItem(
  id: 'folder-1',
  name: 'Test Folder',
  type: 'Folder',
  imageTags: {},
  backdropImageTags: [],
  genres: [],
  userData: EmbyUserData(),
);

const _genre = EmbyItem(
  id: 'genre-1',
  name: 'Action',
  type: 'Genre',
  imageTags: {},
  backdropImageTags: [],
  genres: [],
  userData: EmbyUserData(),
);

const _playCountDescending = LibrarySortPreference(
  sortBy: LibrarySortBy.playCount,
  sortOrder: LibrarySortOrder.descending,
);

const _allCategories = LibraryCategorySettings(
  showMovies: true,
  showSeries: true,
  showVideos: true,
  showFavorites: true,
  showFolders: true,
);
