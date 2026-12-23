import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:emby_my_client/core/server_scope.dart';
import 'package:emby_my_client/library/library_browse_state.dart';
import 'package:emby_my_client/library/library_path_filter.dart';
import 'package:emby_my_client/settings/library_sort_preferences.dart';

import 'shared_preferences_async_test_backend.dart';

const _firstScope = ServerScope(serverId: 'server-1', userId: 'user-1');
const _secondUserScope = ServerScope(serverId: 'server-1', userId: 'user-2');
const _secondServerScope = ServerScope(serverId: 'server-2', userId: 'user-1');
const _libraryA = 'library-a';
const _libraryB = 'library-b';
const _playCountDescending = LibrarySortPreference(
  sortBy: LibrarySortBy.playCount,
  sortOrder: LibrarySortOrder.descending,
);
const _dateAddedAscending = LibrarySortPreference(
  sortBy: LibrarySortBy.dateAdded,
  sortOrder: LibrarySortOrder.ascending,
);

void main() {
  late SharedPreferencesAsyncTestBackend backend;

  setUp(() {
    backend = SharedPreferencesAsyncTestBackend.install();
  });

  tearDown(() {
    backend.restore();
  });

  test('saves and loads a preference for the same scope and library', () async {
    final store = SharedPreferencesLibrarySortPreferenceStore(
      preferences: backend.preferences,
    );

    await store.save(_firstScope, _libraryA, _playCountDescending);

    expect(await store.load(_firstScope, _libraryA), _playCountDescending);
  });

  test('round trips both sort fields', () async {
    final store = MemoryLibrarySortPreferenceStore();

    await store.save(_firstScope, _libraryA, _dateAddedAscending);

    final value = await store.load(_firstScope, _libraryA);
    expect(value?.sortBy, LibrarySortBy.dateAdded);
    expect(value?.sortOrder, LibrarySortOrder.ascending);
  });

  test(
    'default sorting still persists a non-default tab across store instances',
    () async {
      final store = SharedPreferencesLibrarySortPreferenceStore(
        preferences: backend.preferences,
      );
      const preference = LibrarySortPreference(
        scope: LibraryBrowseScope.directory,
        sortBy: LibrarySortBy.name,
        sortOrder: LibrarySortOrder.ascending,
      );
      await store.save(_firstScope, _libraryA, preference);
      final reopened = SharedPreferencesLibrarySortPreferenceStore(
        preferences: backend.preferences,
      );
      expect(await reopened.load(_firstScope, _libraryA), preference);
    },
  );

  test('legacy sorting records restore the media tab', () async {
    await backend.preferences.setString(
      _key(_firstScope),
      jsonEncode({
        _libraryA: {'sortBy': 'playCount', 'sortOrder': 'descending'},
      }),
    );
    final store = SharedPreferencesLibrarySortPreferenceStore(
      preferences: backend.preferences,
    );
    expect(await store.load(_firstScope, _libraryA), _playCountDescending);
  });

  test(
    'directory filters survive density updates and store recreation',
    () async {
      final store = SharedPreferencesLibrarySortPreferenceStore(
        preferences: backend.preferences,
      );
      const preference = LibrarySortPreference(
        scope: LibraryBrowseScope.directory,
        sortBy: LibrarySortBy.dateAdded,
        sortOrder: LibrarySortOrder.descending,
        directoryMediaType: LibraryMediaType.video,
        directoryPlayedFilter: LibraryPlayedFilter.inProgress,
      );
      await store.updateSort(_firstScope, _libraryA, preference);
      await store.updateDensity(
        _firstScope,
        _libraryA,
        LibraryViewDensity.details,
      );
      final reopened = SharedPreferencesLibrarySortPreferenceStore(
        preferences: backend.preferences,
      );
      final restored = await reopened.load(_firstScope, _libraryA);
      expect(
        restored,
        preference.copyWith(density: LibraryViewDensity.details),
      );
      expect(restored?.browseState.mediaType, LibraryMediaType.video);
      expect(
        restored?.browseState.playedFilter,
        LibraryPlayedFilter.inProgress,
      );
      expect(await reopened.load(_secondUserScope, _libraryA), isNull);
      expect(
        LibrarySortPreference.fromJson({
          ...preference.toJson(),
          'directoryMediaType': 'future',
          'directoryPlayedFilter': 1,
        })?.browseState,
        const LibraryBrowseState.directory(
          sortBy: LibrarySortBy.dateAdded,
          sortOrder: LibrarySortOrder.descending,
        ),
      );
    },
  );

  test(
    'media paths survive tab and density changes and are scoped by library and user',
    () async {
      final store = SharedPreferencesLibrarySortPreferenceStore(
        preferences: backend.preferences,
      );
      final filter = LibraryPathFilter([
        '/film/短片',
        '/film/档案',
      ], mode: LibraryPathMode.include);
      await store.updateSort(
        _firstScope,
        _libraryA,
        LibrarySortPreference(
          scope: LibraryBrowseScope.directory,
          sortBy: LibrarySortBy.name,
          sortOrder: LibrarySortOrder.ascending,
          mediaPathFilter: filter,
        ),
      );
      await store.updateDensity(
        _firstScope,
        _libraryA,
        LibraryViewDensity.details,
      );
      final restored = await store.load(_firstScope, _libraryA);
      expect(restored!.mediaPathFilter, filter);
      expect(restored.browseState.pathFilter.isActive, isFalse);
      expect(await store.load(_firstScope, _libraryB), isNull);
      expect(await store.load(_secondUserScope, _libraryA), isNull);
    },
  );

  test('unknown densities fall back to auto without dropping sorting', () {
    expect(
      LibrarySortPreference.fromJson({
        ..._playCountDescending.toJson(),
        'density': 'future-value',
      }),
      _playCountDescending,
    );
  });

  test('legacy density does not migrate to any root library', () async {
    final store = SharedPreferencesLibrarySortPreferenceStore(
      preferences: backend.preferences,
    );
    final oldKey = 'library.${_firstScope.databaseKey}.density';
    final otherKey = 'library.${_secondUserScope.databaseKey}.density';
    await backend.preferences.setString(oldKey, 'compact');
    await backend.preferences.setString(otherKey, 'standard');
    await store.updateSort(_firstScope, _libraryA, _playCountDescending);

    expect(await store.load(_firstScope, _libraryA), _playCountDescending);
    expect(await store.load(_firstScope, _libraryB), isNull);
    expect(await backend.preferences.getString(oldKey), isNull);
    expect(await backend.preferences.getString(otherKey), 'standard');
  });

  test(
    'interleaved sort and view writes retain their respective last value',
    () async {
      final memory = MemoryLibrarySortPreferenceStore();
      final shared = SharedPreferencesLibrarySortPreferenceStore(
        preferences: backend.preferences,
      );
      for (final store in [memory, shared]) {
        await Future.wait([
          store.updateSort(_firstScope, _libraryA, _playCountDescending),
          store.updateDensity(
            _firstScope,
            _libraryA,
            LibraryViewDensity.landscape,
          ),
          store.updateSort(_firstScope, _libraryA, _dateAddedAscending),
        ]);
        expect(
          await store.load(_firstScope, _libraryA),
          _dateAddedAscending.copyWith(density: LibraryViewDensity.landscape),
        );
        await Future.wait([
          store.updateDensity(
            _firstScope,
            _libraryA,
            LibraryViewDensity.details,
          ),
          store.updateSort(_firstScope, _libraryA, _playCountDescending),
          store.updateDensity(
            _firstScope,
            _libraryA,
            LibraryViewDensity.poster,
          ),
          store.updateDensity(
            _firstScope,
            _libraryB,
            LibraryViewDensity.compact,
          ),
          store.updateDensity(
            _secondUserScope,
            _libraryA,
            LibraryViewDensity.landscape,
          ),
        ]);
        expect(
          await store.load(_firstScope, _libraryA),
          _playCountDescending.copyWith(density: LibraryViewDensity.poster),
        );
        await store.updateSort(
          _firstScope,
          _libraryA,
          defaultLibrarySortPreference,
        );
        expect(
          await store.load(_firstScope, _libraryA),
          defaultLibrarySortPreference.copyWith(
            density: LibraryViewDensity.poster,
          ),
        );
        await store.updateDensity(
          _firstScope,
          _libraryA,
          LibraryViewDensity.auto,
        );
        expect(await store.load(_firstScope, _libraryA), isNull);
        expect(
          (await store.load(_firstScope, _libraryB))?.density,
          LibraryViewDensity.compact,
        );
        expect(
          (await store.load(_secondUserScope, _libraryA))?.density,
          LibraryViewDensity.landscape,
        );
      }
    },
  );

  test('invalid root tabs fall back to media without discarding sorting', () {
    for (final scope in ['unknown', 'facet', 42]) {
      expect(
        LibrarySortPreference.fromJson({
          'scope': scope,
          'sortBy': 'playCount',
          'sortOrder': 'descending',
        }),
        _playCountDescending,
      );
    }
  });

  test('every root tab round trips with sorting', () async {
    final store = SharedPreferencesLibrarySortPreferenceStore(
      preferences: backend.preferences,
    );
    for (final scope in LibraryBrowseScope.values) {
      if (scope == LibraryBrowseScope.facet) continue;
      final preference = LibrarySortPreference(
        scope: scope,
        sortBy: LibrarySortBy.dateAdded,
        sortOrder: LibrarySortOrder.descending,
      );
      await store.save(_firstScope, _libraryA, preference);
      expect(await store.load(_firstScope, _libraryA), preference);
    }
  });

  test('does not persist the default name ascending preference', () async {
    final store = SharedPreferencesLibrarySortPreferenceStore(
      preferences: backend.preferences,
    );

    await store.save(_firstScope, _libraryA, defaultLibrarySortPreference);

    expect(await store.load(_firstScope, _libraryA), isNull);
    expect(await backend.preferences.getString(_key(_firstScope)), isNull);
  });

  test('clearLibrary only removes the selected library', () async {
    final store = MemoryLibrarySortPreferenceStore();
    await store.save(_firstScope, _libraryA, _playCountDescending);
    await store.save(_firstScope, _libraryB, _dateAddedAscending);

    await store.clearLibrary(_firstScope, _libraryA);

    expect(await store.load(_firstScope, _libraryA), isNull);
    expect(await store.load(_firstScope, _libraryB), _dateAddedAscending);
  });

  test('clear removes every library for the selected scope', () async {
    final store = MemoryLibrarySortPreferenceStore();
    await store.save(_firstScope, _libraryA, _playCountDescending);
    await store.save(_firstScope, _libraryB, _dateAddedAscending);

    await store.clear(_firstScope);

    expect(await store.load(_firstScope, _libraryA), isNull);
    expect(await store.load(_firstScope, _libraryB), isNull);
  });

  test('different library IDs remain isolated', () async {
    final store = MemoryLibrarySortPreferenceStore();

    await store.save(_firstScope, _libraryA, _playCountDescending);

    expect(await store.load(_firstScope, _libraryB), isNull);
  });

  test('different servers remain isolated', () async {
    final store = MemoryLibrarySortPreferenceStore();

    await store.save(_firstScope, _libraryA, _playCountDescending);

    expect(await store.load(_secondServerScope, _libraryA), isNull);
  });

  test('different users on one server remain isolated', () async {
    final store = MemoryLibrarySortPreferenceStore();

    await store.save(_firstScope, _libraryA, _playCountDescending);

    expect(await store.load(_secondUserScope, _libraryA), isNull);
  });

  test('corrupt JSON safely falls back to no preference', () async {
    final backend = SharedPreferencesAsyncTestBackend.install(
      initialValues: {_key(_firstScope): '{not-json'},
    );
    addTearDown(backend.restore);
    final store = SharedPreferencesLibrarySortPreferenceStore(
      preferences: backend.preferences,
    );

    expect(await store.load(_firstScope, _libraryA), isNull);
  });

  test('unknown sortBy safely ignores the entry', () async {
    final backend = SharedPreferencesAsyncTestBackend.install(
      initialValues: {
        _key(_firstScope): jsonEncode({
          _libraryA: {'sortBy': 'unknown', 'sortOrder': 'descending'},
        }),
      },
    );
    addTearDown(backend.restore);
    final store = SharedPreferencesLibrarySortPreferenceStore(
      preferences: backend.preferences,
    );

    expect(await store.load(_firstScope, _libraryA), isNull);
  });

  test('unknown sortOrder safely ignores the entry', () async {
    final backend = SharedPreferencesAsyncTestBackend.install(
      initialValues: {
        _key(_firstScope): jsonEncode({
          _libraryA: {'sortBy': 'playCount', 'sortOrder': 'unknown'},
        }),
      },
    );
    addTearDown(backend.restore);
    final store = SharedPreferencesLibrarySortPreferenceStore(
      preferences: backend.preferences,
    );

    expect(await store.load(_firstScope, _libraryA), isNull);
  });

  test('a damaged entry does not hide a valid entry', () async {
    final backend = SharedPreferencesAsyncTestBackend.install(
      initialValues: {
        _key(_firstScope): jsonEncode({
          _libraryA: {'sortBy': 'broken', 'sortOrder': 'descending'},
          _libraryB: _dateAddedAscending.toJson(),
        }),
      },
    );
    addTearDown(backend.restore);
    final store = SharedPreferencesLibrarySortPreferenceStore(
      preferences: backend.preferences,
    );

    expect(await store.load(_firstScope, _libraryA), isNull);
    expect(await store.load(_firstScope, _libraryB), _dateAddedAscending);
  });

  test('rapid saves leave the last value', () async {
    final store = MemoryLibrarySortPreferenceStore();

    await Future.wait([
      store.save(_firstScope, _libraryA, _playCountDescending),
      store.save(_firstScope, _libraryA, _dateAddedAscending),
      store.save(_firstScope, _libraryA, _playCountDescending),
    ]);

    expect(await store.load(_firstScope, _libraryA), _playCountDescending);
  });

  test('load after save observes the new value', () async {
    final store = MemoryLibrarySortPreferenceStore();

    final save = store.save(_firstScope, _libraryA, _playCountDescending);
    final load = store.load(_firstScope, _libraryA);

    await save;
    expect(await load, _playCountDescending);
  });

  test('clear after save prevents the old value from reappearing', () async {
    final store = MemoryLibrarySortPreferenceStore();

    final save = store.save(_firstScope, _libraryA, _playCountDescending);
    final clear = store.clearLibrary(_firstScope, _libraryA);

    await Future.wait([save, clear]);

    expect(await store.load(_firstScope, _libraryA), isNull);
  });

  test('empty library IDs are rejected for save', () async {
    final store = MemoryLibrarySortPreferenceStore();

    await expectLater(
      store.save(_firstScope, '  ', _playCountDescending),
      throwsArgumentError,
    );
  });

  test(
    'memory and SharedPreferences stores have the same lifecycle semantics',
    () async {
      final memory = MemoryLibrarySortPreferenceStore();
      final shared = SharedPreferencesLibrarySortPreferenceStore(
        preferences: backend.preferences,
      );

      for (final store in <LibrarySortPreferenceStore>[memory, shared]) {
        await store.save(_firstScope, _libraryA, _playCountDescending);
        expect(await store.load(_firstScope, _libraryA), _playCountDescending);
        await store.clearLibrary(_firstScope, _libraryA);
        expect(await store.load(_firstScope, _libraryA), isNull);
      }
    },
  );
}

String _key(ServerScope scope) =>
    'library.${scope.databaseKey}.sort_preferences.v1';
