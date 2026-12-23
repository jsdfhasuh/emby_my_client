import 'package:dio/dio.dart';
import 'package:emby_my_client/data/emby_api.dart';
import 'package:emby_my_client/library/library_browse_state.dart';
import 'package:emby_my_client/library/library_local_media_scan_cache.dart';
import 'package:emby_my_client/library/library_path_filter.dart';
import 'package:emby_my_client/models/emby_models.dart';
import 'package:emby_my_client/settings/library_category_settings.dart';
import 'package:emby_my_client/settings/library_sort_preferences.dart';
import 'package:emby_my_client/ui/library_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'library_filter_test_helpers.dart';

void main() {
  test('paths match whole folders, descendants and server path styles', () {
    final filter = LibraryPathFilter([
      ' /film/日本/ ',
      '/film/日本',
      r'D:\Movies\Archive',
      r'\\nas\film\old',
      '花絮',
    ]);
    expect(filter.paths, hasLength(4));
    expect(filter.matches(_item('/film/日本/2026/movie.mkv')), isFalse);
    expect(filter.matches(_item('/film/日本合集/movie.mkv')), isTrue);
    expect(filter.matches(_item('/other/film/日本/movie.mkv')), isTrue);
    expect(filter.matches(_item('d:/movies/archive/2026/movie.mkv')), isFalse);
    expect(filter.matches(_item('//NAS/FILM/Old/movie.mkv')), isFalse);
    expect(filter.matches(_item('/film/花絮/movie.mkv')), isFalse);
    expect(filter.matches(_item('/film/花絮集/movie.mkv')), isTrue);
    expect(filter.matches(_item(null)), isTrue);
    final only = LibraryPathFilter(filter.paths, mode: LibraryPathMode.include);
    expect(only.matches(_item(null)), isFalse);
    expect(only.matches(_item(null, source: '/film/日本/movie.mkv')), isTrue);
    expect(
      only.matches(_item('/other/movie.strm', source: '/film/日本/a.mp4')),
      isFalse,
    );
    expect(
      LibraryPathFilter(['  '], mode: LibraryPathMode.include),
      const LibraryPathFilter.none(),
    );
  });

  test(
    'filtering preserves raw metadata, sort order and distinct scan keys',
    () {
      final filter = LibraryPathFilter(['/skip']);
      final page = EmbyItemPage(
        items: [_item('/a'), _item('/skip/movie'), _item('/b')],
        rawItemCount: 5,
        totalRecordCount: 100,
      );
      final filtered = filter.apply(page);
      expect(filtered.items.map((item) => item.path), ['/a', '/b']);
      expect(filtered.rawItemCount, 5);
      expect(filtered.totalRecordCount, 100);
      expect(const LibraryPathFilter.none().apply(page), same(page));
      LibraryScanKey keyFor(LibraryPathFilter filter) =>
          LibraryScanKey.fromBrowseState(
            scopeNamespace: 'scope',
            libraryId: 'library',
            state: LibraryBrowseState(pathFilter: filter),
          );
      expect(keyFor(filter), isNot(keyFor(const LibraryPathFilter.none())));
      expect(keyFor(filter), keyFor(LibraryPathFilter(['/skip/'])));
    },
  );

  for (final collection in ['movies', 'mixed']) {
    testWidgets(
      '$collection path selection skips raw pages and survives reopening',
      (tester) async {
        final requests = <RequestOptions>[];
        final api = _api(requests);
        addTearDown(api.dispose);
        final store = MemoryLibrarySortPreferenceStore();
        final root = EmbyItem.fromJson({
          'Id': 'lib',
          'Name': '电影库',
          'Type': 'CollectionFolder',
          'CollectionType': collection,
        });
        Widget app([LibrarySortPreference? pref]) => MaterialApp(
          home: LibraryBrowseScreen.root(
            api: api,
            view: root,
            categorySettings: LibraryCategorySettings(
              showMovies: collection == 'mixed',
            ),
            initialPreference: pref,
            sortPreferenceStore: store,
          ),
        );
        await tester.pumpWidget(app());
        await tester.pumpAndSettle();
        expect(requests, hasLength(1));
        await openLibraryFilter(tester);
        if (collection == 'mixed') {
          await selectLibraryMediaType(tester, 'movie');
        }
        await _tap(tester, 'library-filter-path');
        await _tap(tester, 'library-path-select-archive');
        await _tap(tester, 'library-path-confirm');
        expect(find.text('排除 1 条路径'), findsOneWidget);
        expect(await store.load(api.scope, root.id), isNull);
        await applyLibraryFilter(tester);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('library-item-keep')), findsOneWidget);
        expect(find.byKey(const ValueKey('library-item-m0')), findsNothing);
        expect(find.text('共 1 项'), findsOneWidget);
        expect(requests.last.queryParameters['StartIndex'], 60);
        expect(requests.last.queryParameters['IncludeItemTypes'], 'Movie');
        final pref = await store.load(api.scope, root.id);
        expect(pref!.mediaPathFilter.paths, {'/film/old'});
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(app(pref));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('library-item-keep')), findsOneWidget);

        await openLibraryFilter(tester);
        await _tap(tester, 'library-filter-path');
        await tester.tap(find.text('仅显示'));
        await _tap(tester, 'library-path-manual');
        await tester.enterText(
          find.byKey(const ValueKey('library-path-input')),
          '/film/old\n/other',
        );
        await _tap(tester, 'library-path-input-confirm');
        await _tap(tester, 'library-path-confirm');
        expect(find.text('仅显示 2 条路径'), findsOneWidget);
        await _tap(tester, 'library-filter-cancel');
        expect(find.byKey(const ValueKey('library-item-keep')), findsOneWidget);
        expect(await store.load(api.scope, root.id), pref);

        await openLibraryFilter(tester);
        await _tap(tester, 'library-filter-reset');
        await applyLibraryFilter(tester);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('library-item-m0')), findsOneWidget);
        expect(await store.load(api.scope, root.id), isNull);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }
}

Future<void> _tap(WidgetTester tester, String key) async {
  await tester.tap(find.byKey(ValueKey(key)));
  await tester.pumpAndSettle();
}

EmbyItem _item(String? path, {String? source}) => EmbyItem.fromJson({
  'Id': 'id',
  'Type': 'Movie',
  'Path': path,
  if (source != null)
    'MediaSources': [
      {'Id': 's', 'Path': source},
    ],
});

EmbyApi _api(List<RequestOptions> requests) {
  final dio = Dio()
    ..interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          requests.add(options);
          final query = options.queryParameters;
          final folders = query['Recursive'] == false;
          handler.resolve(
            Response<dynamic>(
              requestOptions: options,
              statusCode: 200,
              data: {
                'TotalRecordCount': folders ? 1 : 61,
                'Items': [
                  if (folders)
                    {
                      'Id': 'archive',
                      'Name': '旧片',
                      'Type': 'Folder',
                      'Path': '/film/old',
                    }
                  else if (query['StartIndex'] == 0)
                    for (var i = 0; i < 60; i++)
                      {
                        'Id': 'm$i',
                        'Name': '影片$i',
                        'Type': 'Movie',
                        'Path': '/film/old/2025/$i.mkv',
                      }
                  else
                    {
                      'Id': 'keep',
                      'Name': '保留',
                      'Type': 'Movie',
                      'Path': '/film/older/a.mkv',
                    },
                ],
              },
            ),
          );
        },
      ),
    );
  return EmbyApi(
    const EmbySession(
      serverUrl: 'https://emby.example.test',
      serverName: 'Test',
      serverId: 'server',
      userId: 'user',
      username: 'user',
      accessToken: 'test',
      deviceId: 'device',
    ),
    dio: dio,
  );
}
