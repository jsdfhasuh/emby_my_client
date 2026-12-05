import 'package:dio/dio.dart';
import 'package:emby_my_client/core/server_scope.dart';
import 'package:emby_my_client/data/emby_api.dart';
import 'package:emby_my_client/library/library_browse_state.dart';
import 'package:emby_my_client/models/emby_models.dart';
import 'package:emby_my_client/search/search_history_store.dart';
import 'package:emby_my_client/ui/library_screen.dart';
import 'package:emby_my_client/ui/person_detail_screen.dart';
import 'package:emby_my_client/ui/search_screen.dart';
import 'package:emby_my_client/ui/photos/photo_viewer_screen.dart';
import 'package:emby_my_client/ui/widgets/library_directory_entry_card.dart';
import 'package:emby_my_client/ui/widgets/library_mixed_entry_card.dart';
import 'package:emby_my_client/ui/widgets/library_photo_card.dart';
import 'package:emby_my_client/ui/widgets/person_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('search combines keyword, server sort and played filter', () async {
    final requests = <RequestOptions>[];
    final api = _api((options, handler) {
      requests.add(options);
      handler.resolve(_searchResponse(options));
    });
    await api.search(
      '示例',
      startIndex: 60,
      itemType: SearchItemType.movie,
      playedFilter: LibraryPlayedFilter.unplayed,
      sortBy: LibrarySortBy.playCount,
      sortOrder: LibrarySortOrder.descending,
    );
    await api.search(
      '示例',
      itemType: SearchItemType.person,
      playedFilter: LibraryPlayedFilter.unplayed,
      sortBy: LibrarySortBy.playCount,
    );

    final media = requests.first.queryParameters;
    expect(media['SearchTerm'], '示例');
    expect(media['StartIndex'], 60);
    expect(media['IncludeItemTypes'], 'Movie');
    expect(media['Filters'], 'IsUnplayed');
    expect(media['SortBy'], 'PlayCount');
    expect(media['SortOrder'], 'Descending');
    expect(requests.last.path, '/Persons');
    expect(requests.last.queryParameters, isNot(contains('Filters')));
    expect(requests.last.queryParameters, isNot(contains('SortBy')));
  });

  testWidgets('search toolbar reloads the same keyword with filters', (
    tester,
  ) async {
    final requests = <RequestOptions>[];
    final api = _api((options, handler) {
      if (options.path == '/Persons') {
        handler.resolve(_noPeople(options));
        return;
      }
      requests.add(options);
      handler.resolve(
        _page(options, [_namedResult('movie-1', '示例电影', 'Movie')]),
      );
    });
    await _openSearch(tester, api);
    await tester.tap(find.byKey(const ValueKey('library-sort-button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('library-sort-playCount')));
    await tester.pumpAndSettle();
    expect(requests.last.queryParameters['SortBy'], 'PlayCount');

    await tester.tap(find.byKey(const ValueKey('library-filter-button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('library-played-unplayed')));
    await tester.tap(find.byKey(const ValueKey('library-filter-apply')));
    await tester.pumpAndSettle();
    expect(requests.last.queryParameters['SearchTerm'], '相关性');
    expect(requests.last.queryParameters['StartIndex'], 0);
    expect(requests.last.queryParameters['SortBy'], 'PlayCount');
    expect(requests.last.queryParameters['Filters'], 'IsUnplayed');
  });

  test(
    'search sends paging and type parameters without overriding relevance',
    () async {
      RequestOptions? captured;
      final api = _api((options, handler) {
        captured = options;
        handler.resolve(_searchResponse(options));
      });

      final page = await api.search(
        '示例',
        startIndex: 60,
        limit: 30,
        itemType: SearchItemType.folder,
      );

      expect(page.totalRecordCount, 1);
      expect(page.items.map((item) => item.id), ['folder-1']);
      expect(captured?.path, '/Users/user-1/Items');
      expect(captured?.queryParameters['SearchTerm'], '示例');
      expect(captured?.queryParameters['StartIndex'], 60);
      expect(captured?.queryParameters['Limit'], 30);
      expect(
        captured?.queryParameters['IncludeItemTypes'],
        'Folder,CollectionFolder,PhotoAlbum',
      );
      expect(captured?.queryParameters['EnableTotalRecordCount'], true);
      expect(captured?.queryParameters, isNot(contains('SortBy')));
    },
  );

  test('blank search returns an empty page without making a request', () async {
    var requestCount = 0;
    final api = _api((options, handler) {
      requestCount++;
      handler.resolve(_searchResponse(options));
    });

    final page = await api.search('   ');

    expect(requestCount, 0);
    expect(page.items, isEmpty);
    expect(page.totalRecordCount, 0);
  });

  test('photo search sends the exact Photo item type', () async {
    final requests = <RequestOptions>[];
    final api = _api((options, handler) {
      requests.add(options);
      handler.resolve(_searchResponse(options));
    });

    await api.search('图片', itemType: SearchItemType.photo);
    await api.search('全部');

    expect(requests.first.queryParameters['IncludeItemTypes'], 'Photo');
    expect(
      requests.last.queryParameters['IncludeItemTypes'],
      'Movie,Series,Episode,Video,Photo,Folder,CollectionFolder,PhotoAlbum',
    );
  });

  test('recent searches are case-insensitive, newest-first, and bounded', () {
    final history = updatedSearchHistory(
      ['Alien', 'Blade Runner', 'ALIEN', ''],
      '  alien  ',
      limit: 3,
    );
    expect(history, ['alien', 'Blade Runner']);

    var current = <String>[];
    for (var index = 0; index < 20; index++) {
      current = updatedSearchHistory(current, 'query-$index');
    }
    expect(current, hasLength(searchHistoryLimit));
    expect(current.first, 'query-19');
    expect(current.last, 'query-8');
  });

  testWidgets('search restores history and refetches for a selected type', (
    tester,
  ) async {
    final requests = <RequestOptions>[];
    final api = _api((options, handler) {
      if (options.path == '/Persons') {
        handler.resolve(_noPeople(options));
        return;
      }
      requests.add(options);
      handler.resolve(_searchResponse(options));
    });
    final history = MemorySearchHistoryStore();
    await history.add(ServerScope.fromSession(_session), '示例');

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: SearchScreen(api: api, historyStore: history),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('最近搜索'), findsOneWidget);
    expect(find.text('示例'), findsOneWidget);

    await tester.tap(find.widgetWithText(InputChip, '示例'));
    await tester.pumpAndSettle();

    expect(requests.last.queryParameters['SearchTerm'], '示例');
    expect(
      requests.last.queryParameters['IncludeItemTypes'],
      SearchItemType.all.apiValue,
    );

    final folderFilter = find.descendant(
      of: find.byType(ChoiceChip),
      matching: find.text('文件夹'),
    );
    await tester.tap(folderFilter);
    await tester.pumpAndSettle();

    expect(
      requests.last.queryParameters['IncludeItemTypes'],
      SearchItemType.folder.apiValue,
    );
    expect(find.text('目录 A'), findsOneWidget);
  });

  testWidgets('search paging advances by raw page size after deduplication', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final requests = <RequestOptions>[];
    final api = _api((options, handler) {
      if (options.path == '/Persons') {
        handler.resolve(_noPeople(options));
        return;
      }
      requests.add(options);
      final startIndex = options.queryParameters['StartIndex'] as int;
      final items = startIndex == 0
          ? List.generate(60, (index) => _resultItem(index == 59 ? 0 : index))
          : [_resultItem(60)];
      handler.resolve(
        Response<dynamic>(
          requestOptions: options,
          statusCode: 200,
          data: {'TotalRecordCount': 61, 'Items': items},
        ),
      );
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: SearchScreen(
            api: api,
            historyStore: MemorySearchHistoryStore(),
          ),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField), '分页');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();

    await tester.fling(
      find.byType(CustomScrollView),
      const Offset(0, -12000),
      12000,
    );
    await tester.pumpAndSettle();

    expect(requests, hasLength(2));
    expect(requests.last.queryParameters['StartIndex'], 60);
    expect(find.text('项目 60'), findsOneWidget);
  });

  testWidgets(
    'known-total empty search page retries from the same raw cursor',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final starts = <int>[];
      var cursorSixtyAttempts = 0;
      final api = _api((options, handler) {
        if (options.path == '/Persons') {
          handler.resolve(_noPeople(options));
          return;
        }
        final startIndex = options.queryParameters['StartIndex'] as int;
        starts.add(startIndex);
        if (startIndex == 0) {
          handler.resolve(
            Response<dynamic>(
              requestOptions: options,
              statusCode: 200,
              data: {
                'TotalRecordCount': 61,
                'Items': List.generate(60, _resultItem),
              },
            ),
          );
          return;
        }
        cursorSixtyAttempts++;
        handler.resolve(
          Response<dynamic>(
            requestOptions: options,
            statusCode: 200,
            data: {
              'TotalRecordCount': 61,
              'Items': cursorSixtyAttempts == 1
                  ? const <Map<String, dynamic>>[]
                  : [_resultItem(60)],
            },
          ),
        );
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: Scaffold(
            body: SearchScreen(
              api: api,
              historyStore: MemorySearchHistoryStore(),
            ),
          ),
        ),
      );
      await tester.enterText(find.byType(TextField), '停滞分页');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();

      await tester.fling(
        find.byType(CustomScrollView),
        const Offset(0, -12000),
        12000,
      );
      await tester.pumpAndSettle();

      expect(starts, [0, 60]);
      expect(find.widgetWithText(OutlinedButton, '继续加载'), findsOneWidget);
      await tester.tap(find.widgetWithText(OutlinedButton, '继续加载'));
      await tester.pumpAndSettle();

      expect(starts, [0, 60, 60]);
      expect(find.text('项目 60'), findsOneWidget);
      await tester.fling(
        find.byType(CustomScrollView),
        const Offset(0, -1200),
        3000,
      );
      await tester.pumpAndSettle();
      expect(find.text('共 61 项结果'), findsOneWidget);
    },
  );

  testWidgets('search total below loaded count uses a safe effective total', (
    tester,
  ) async {
    final api = _api((options, handler) {
      handler.resolve(
        Response<dynamic>(
          requestOptions: options,
          statusCode: 200,
          data: {
            'TotalRecordCount': 1,
            'Items': [_resultItem(0), _resultItem(1)],
          },
        ),
      );
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SearchScreen(
            api: api,
            historyStore: MemorySearchHistoryStore(),
          ),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField), '总数回退');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();

    expect(find.text('共 2 项结果'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('photo search opens the viewer instead of item details', (
    tester,
  ) async {
    final api = _api((options, handler) {
      handler.resolve(
        Response<dynamic>(
          requestOptions: options,
          statusCode: 200,
          data: {
            'TotalRecordCount': 1,
            'Items': [
              {
                'Id': 'photo-1',
                'Name': '测试图片',
                'Type': 'Photo',
                'ImageTags': const <String, String>{},
                'UserData': const <String, dynamic>{},
              },
            ],
          },
        ),
      );
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: SearchScreen(
            api: api,
            historyStore: MemorySearchHistoryStore(),
          ),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField), '图片');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试图片'));
    await tester.pumpAndSettle();

    expect(find.byType(PhotoViewerScreen), findsOneWidget);
  });

  testWidgets('all media results share a grid and keep server order', (
    tester,
  ) async {
    final api = _api((options, handler) {
      if (options.path == '/Persons') {
        handler.resolve(_noPeople(options));
        return;
      }
      handler.resolve(
        _page(options, [
          _namedResult('film-a', '电影 A', 'Movie'),
          _namedResult('video-a', '视频 A', 'Video'),
          _namedResult('film-b', '电影 B', 'Movie'),
          _namedResult('video-b', '视频 B', 'Video'),
        ]),
      );
    });
    await _openSearch(tester, api);

    expect(find.byType(SliverGrid), findsOneWidget);
    expect(
      tester
          .widgetList<LibraryMixedEntryCard>(find.byType(LibraryMixedEntryCard))
          .map((card) => card.item.id),
      ['film-a', 'video-a', 'film-b', 'video-b'],
    );
    final first = tester.getTopLeft(find.text('电影 A'));
    final second = tester.getTopLeft(find.text('视频 A'));
    expect(second.dy, closeTo(first.dy, 1));
    expect(second.dx, greaterThan(first.dx));
  });

  testWidgets('mixed search opens a paged photo sequence and directory', (
    tester,
  ) async {
    final cursors = <int>[];
    final api = _api((options, handler) {
      if (options.path == '/Persons') {
        handler.resolve(_noPeople(options));
        return;
      }
      if (options.queryParameters.containsKey('SearchTerm')) {
        final start = options.queryParameters['StartIndex'] as int;
        cursors.add(start);
        handler.resolve(
          _page(
            options,
            start == 0
                ? [
                    _namedResult('a', '照片 A', 'Photo'),
                    _namedResult('v', '视频', 'Video'),
                    _namedResult('b', '照片 B', 'Photo'),
                    _namedResult('f', '目录 F', 'Folder'),
                    for (var index = 4; index < 60; index++) _resultItem(index),
                  ]
                : [_namedResult('c', '照片 C', 'Photo')],
            total: 61,
          ),
        );
        return;
      }
      handler.resolve(_page(options, []));
    });
    await _openSearch(tester, api);
    expect(find.byType(LibraryPhotoCard), findsNWidgets(2));
    expect(find.byType(LibraryDirectoryEntryCard), findsOneWidget);
    await tester.tap(find.text('照片 B'));
    await tester.pumpAndSettle();
    final viewer = find.byType(PhotoViewerScreen);
    expect(
      find.descendant(of: viewer, matching: find.text('照片 B')),
      findsOneWidget,
    );
    await tester.tap(find.byTooltip('上一个'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: viewer, matching: find.text('照片 A')),
      findsOneWidget,
    );
    await tester.tap(find.byTooltip('下一个'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('下一个'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: viewer, matching: find.text('照片 C')),
      findsOneWidget,
    );
    expect(cursors, [0, 60]);
    Navigator.of(tester.element(viewer)).pop();
    await tester.pumpAndSettle();
    await tester.tap(find.text('目录 F'));
    await tester.pumpAndSettle();
    expect(find.byType(LibraryBrowseScreen), findsOneWidget);
    expect(cursors, [0, 60]);
  });

  testWidgets('people paginate and retry independently and open works', (
    tester,
  ) async {
    final peopleCursors = <int>[];
    final mediaCursors = <int>[];
    final works = <Object?>[];
    final api = _api((options, handler) {
      if (options.path == '/Persons') {
        final start = options.queryParameters['StartIndex'] as int;
        peopleCursors.add(start);
        if (start == 60 && peopleCursors.length == 2) {
          handler.reject(
            DioException(
              requestOptions: options,
              type: DioExceptionType.badResponse,
              response: Response(requestOptions: options, statusCode: 503),
            ),
          );
          return;
        }
        handler.resolve(
          _page(
            options,
            start == 0
                ? [
                    _namedResult('invalid', '无关条目', 'Movie'),
                    for (var index = 1; index < 60; index++)
                      _namedResult('person-$index', '人物 $index', 'Person'),
                  ]
                : [
                    {'Id': 'person-60', 'Name': '人物 60'},
                  ],
            total: 61,
          ),
        );
        return;
      }
      if (options.queryParameters.containsKey('SearchTerm')) {
        mediaCursors.add(options.queryParameters['StartIndex'] as int);
        handler.resolve(_page(options, [_namedResult('m', '结果', 'Movie')]));
        return;
      }
      works.add(options.queryParameters['PersonIds']);
      handler.resolve(_page(options, []));
    });
    await _openSearch(tester, api);
    expect(find.byType(PersonAvatar), findsWidgets);
    expect(find.text('无关条目'), findsNothing);
    final position = tester
        .state<ScrollableState>(
          find.descendant(
            of: find.byType(CustomScrollView),
            matching: find.byType(Scrollable),
          ),
        )
        .position;
    position.jumpTo(position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(peopleCursors, [0, 60]);
    await tester.tap(find.text('重试人物搜索'));
    await tester.pumpAndSettle();
    expect(peopleCursors, [0, 60, 60]);
    expect(mediaCursors, [0]);
    position.jumpTo(position.maxScrollExtent);
    await tester.pumpAndSettle();
    await tester.tap(find.text('人物 60'));
    await tester.pumpAndSettle();
    expect(find.byType(PersonDetailScreen), findsOneWidget);
    expect(works, contains('person-60'));
  });
}

Future<void> _openSearch(WidgetTester tester, EmbyApi api) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SearchScreen(api: api, historyStore: MemorySearchHistoryStore()),
      ),
    ),
  );
  await tester.enterText(find.byType(TextField), '相关性');
  await tester.testTextInput.receiveAction(TextInputAction.search);
  await tester.pumpAndSettle();
}

Response<dynamic> _page(
  RequestOptions options,
  List<Map<String, dynamic>> items, {
  int? total,
}) => Response(
  requestOptions: options,
  statusCode: 200,
  data: {'Items': items, 'TotalRecordCount': total ?? items.length},
);

Map<String, dynamic> _namedResult(String id, String name, String type) => {
  'Id': id,
  'Name': name,
  'Type': type,
};

Response<dynamic> _noPeople(RequestOptions options) => Response(
  requestOptions: options,
  statusCode: 200,
  data: const {'Items': [], 'TotalRecordCount': 0},
);

EmbyApi _api(
  void Function(RequestOptions options, RequestInterceptorHandler handler)
  onRequest,
) {
  final dio = Dio();
  dio.interceptors.add(InterceptorsWrapper(onRequest: onRequest));
  return EmbyApi(_session, dio: dio);
}

Response<dynamic> _searchResponse(RequestOptions options) {
  final isFolder =
      options.queryParameters['IncludeItemTypes'] ==
      SearchItemType.folder.apiValue;
  final item = isFolder
      ? {
          'Id': 'folder-1',
          'Name': '目录 A',
          'Type': 'Folder',
          'ImageTags': const <String, String>{},
          'BackdropImageTags': const <String>[],
          'Genres': const <String>[],
          'UserData': const <String, dynamic>{},
        }
      : {
          'Id': 'movie-1',
          'Name': '示例电影',
          'Type': 'Movie',
          'MediaType': 'Video',
          'ImageTags': const <String, String>{},
          'BackdropImageTags': const <String>[],
          'Genres': const <String>[],
          'UserData': const <String, dynamic>{},
        };
  return Response<dynamic>(
    requestOptions: options,
    statusCode: 200,
    data: {
      'TotalRecordCount': isFolder ? 1 : 87,
      'Items': [item],
    },
  );
}

Map<String, dynamic> _resultItem(int index) => {
  'Id': 'item-$index',
  'Name': '项目 $index',
  'Type': 'Video',
  'MediaType': 'Video',
  'ImageTags': const <String, String>{},
  'BackdropImageTags': const <String>[],
  'Genres': const <String>[],
  'UserData': const <String, dynamic>{},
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
