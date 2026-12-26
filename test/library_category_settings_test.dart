import 'package:emby_my_client/core/server_scope.dart';
import 'package:emby_my_client/models/emby_models.dart';
import 'package:emby_my_client/photos/photo_viewing_delay.dart';
import 'package:emby_my_client/playback/cache/playback_cache_storage.dart';
import 'package:emby_my_client/playback/playback_settings_repository.dart';
import 'package:emby_my_client/settings/library_category_settings.dart';
import 'package:emby_my_client/ui/settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'shared_preferences_async_test_backend.dart';

void main() {
  test('library category settings are isolated by server scope', () async {
    final store = MemoryLibraryCategorySettingsStore();

    expect(await store.load(_firstScope), const LibraryCategorySettings());
    expect((await store.load(_firstScope)).showPhotos, isTrue);
    await store.save(
      _firstScope,
      const LibraryCategorySettings(
        showMovies: true,
        showFolders: false,
        showHomeSpotlight: false,
      ),
    );

    expect((await store.load(_firstScope)).showMovies, isTrue);
    expect((await store.load(_firstScope)).showFolders, isFalse);
    expect((await store.load(_firstScope)).showHomeSpotlight, isFalse);
    expect(await store.load(_secondScope), const LibraryCategorySettings());
  });

  test('photo viewing delay is saved and cleared per account', () async {
    final backend = SharedPreferencesAsyncTestBackend.install();
    addTearDown(backend.restore);
    final store = SharedPreferencesLibraryCategorySettingsStore(
      preferences: backend.preferences,
    );
    final defaults = await store.load(_firstScope);
    expect(defaults.photoViewingDelay.duration.inMilliseconds, 300);
    for (final delay in PhotoViewingDelay.values) {
      final settings = defaults.copyWith(photoViewingDelay: delay);
      await store.save(_firstScope, settings);
      expect((await store.load(_firstScope)).photoViewingDelay, delay);
      expect(await store.load(_secondScope), defaults);
    }
    await store.clear(_firstScope);
    expect(await store.load(_firstScope), defaults);
  });

  test(
    'legacy spotlight key is read, written and cleared by account',
    () async {
      final firstKey = 'home.${_firstScope.databaseKey}.spotlight';
      final secondKey = 'home.${_secondScope.databaseKey}.spotlight';
      final backend = SharedPreferencesAsyncTestBackend.install(
        initialValues: {firstKey: false, secondKey: false},
      );
      addTearDown(backend.restore);
      final store = SharedPreferencesLibraryCategorySettingsStore(
        preferences: backend.preferences,
      );

      final first = await store.load(_firstScope);
      expect(first.showHomeSpotlight, isFalse);
      final restored = first.copyWith(showHomeSpotlight: true);
      await store.save(_firstScope, restored);
      expect(await backend.preferences.getBool(firstKey), isTrue);
      expect(await store.load(_firstScope), restored);

      await store.clear(_firstScope);
      expect(await backend.preferences.getBool(firstKey), isNull);
      expect((await store.load(_firstScope)).showHomeSpotlight, isTrue);
      expect((await store.load(_secondScope)).showHomeSpotlight, isFalse);
      expect(await backend.preferences.getBool(secondKey), isFalse);
    },
  );

  test(
    'missing legacy photos key defaults to visible and remains clearable',
    () async {
      final prefix = 'library.${_firstScope.databaseKey}.category';
      final backend = SharedPreferencesAsyncTestBackend.install(
        initialValues: {
          '$prefix.movies': true,
          '$prefix.series': false,
          '$prefix.videos': true,
          '$prefix.favorites': false,
          '$prefix.folders': true,
        },
      );
      addTearDown(backend.restore);
      final store = SharedPreferencesLibraryCategorySettingsStore(
        preferences: backend.preferences,
      );

      final migrated = await store.load(_firstScope);

      expect(migrated.showMovies, isTrue);
      expect(migrated.showSeries, isFalse);
      expect(migrated.showVideos, isTrue);
      expect(migrated.showFavorites, isFalse);
      expect(migrated.showFolders, isTrue);
      expect(migrated.showPhotos, isTrue);
      expect(await backend.preferences.getBool('$prefix.photos'), isNull);

      await store.save(_firstScope, migrated.copyWith(showPhotos: false));
      expect((await store.load(_firstScope)).showPhotos, isFalse);

      await store.clear(_firstScope);
      for (final category in const [
        'movies',
        'series',
        'videos',
        'photos',
        'favorites',
        'folders',
      ]) {
        expect(await backend.preferences.getBool('$prefix.$category'), isNull);
      }
    },
  );

  testWidgets('settings screen updates a media library category', (
    tester,
  ) async {
    final changes = <LibraryCategorySettings>[];

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: SettingsScreen(
          settings: const LibraryCategorySettings(),
          accountName: 'tester',
          session: _session,
          playbackSettingsRepository: _playbackRepository(),
          playbackCacheStorage: _UnavailablePlaybackCacheStorage(),
          onLibraryCategorySettingsChanged: (settings) async {
            changes.add(settings);
          },
          onDeleteAccountData: () async {},
        ),
      ),
    );

    expect(
      tester
          .widget<SwitchListTile>(find.widgetWithText(SwitchListTile, '电影'))
          .value,
      isFalse,
    );

    await tester.tap(find.text('电影'));
    await tester.pumpAndSettle();

    expect(changes.single.showMovies, isTrue);
    expect(
      tester
          .widget<SwitchListTile>(find.widgetWithText(SwitchListTile, '电影'))
          .value,
      isTrue,
    );
    await tester.scrollUntilVisible(find.text('目录'), 150);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(SwitchListTile, '目录'), findsOneWidget);
    expect(find.widgetWithText(SwitchListTile, '图片'), findsOneWidget);
    expect(find.widgetWithText(SwitchListTile, '文件夹'), findsNothing);
    expect(find.text('播放验收测试'), findsNothing);
  });

  testWidgets('account data deletion requires explicit confirmation', (
    tester,
  ) async {
    var deleteCalls = 0;

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: SettingsScreen(
          settings: const LibraryCategorySettings(),
          accountName: 'tester',
          session: _session,
          playbackSettingsRepository: _playbackRepository(),
          playbackCacheStorage: _UnavailablePlaybackCacheStorage(),
          onLibraryCategorySettingsChanged: (_) async {},
          onDeleteAccountData: () async {
            deleteCalls++;
          },
        ),
      ),
    );

    final deletion = find.text('删除此账户数据').hitTestable();
    await tester.scrollUntilVisible(deletion, 300);
    await tester.pumpAndSettle();
    await tester.tap(deletion);
    await tester.pumpAndSettle();
    expect(find.text('删除此账户数据？'), findsOneWidget);
    expect(find.textContaining('tester'), findsOneWidget);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(deleteCalls, 0);

    await tester.scrollUntilVisible(deletion, 300);
    await tester.pumpAndSettle();
    await tester.tap(deletion);
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除并退出'));
    await tester.pumpAndSettle();

    expect(deleteCalls, 1);
  });
}

const _firstScope = ServerScope(serverId: 'server-1', userId: 'user-1');
const _secondScope = ServerScope(serverId: 'server-1', userId: 'user-2');

const _session = EmbySession(
  serverUrl: 'https://example.test',
  serverName: 'Test',
  serverId: 'server-1',
  userId: 'user-1',
  username: 'tester',
  accessToken: 'token',
  deviceId: 'device',
);

PlaybackSettingsRepository _playbackRepository() =>
    PlaybackSettingsRepository(storage: _MemoryPlaybackSettingsStorage());

class _MemoryPlaybackSettingsStorage implements PlaybackSettingsStorage {
  final Map<String, String> values = {};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> delete(String key) async => values.remove(key);
}

class _UnavailablePlaybackCacheStorage implements PlaybackCacheStorage {
  @override
  Future<PlaybackCacheStorageSnapshot> prepareSession() async =>
      const PlaybackCacheStorageSnapshot.unavailable(
        PlaybackCacheStorageFailureReason.storageCapacityUnknown,
      );

  @override
  Future<int?> freeBytesFor(_) async => null;

  @override
  Future<void> cleanupSession(PlaybackCacheSession session) async {}

  @override
  Future<void> cleanupNonActiveMarkedSessions() async {}
}
