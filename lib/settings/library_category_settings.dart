import 'package:shared_preferences/shared_preferences.dart';

import '../core/server_scope.dart';
import '../photos/photo_viewing_delay.dart';

class LibraryCategorySettings {
  const LibraryCategorySettings({
    this.showMovies = false,
    this.showSeries = false,
    this.showVideos = false,
    this.showPhotos = true,
    this.showFavorites = true,
    this.showFolders = true,
    this.showHomeSpotlight = true,
    this.photoViewingDelay = PhotoViewingDelay.defaultValue,
  });

  final bool showMovies;
  final bool showSeries;
  final bool showVideos;
  final bool showPhotos;
  final bool showFavorites;
  final bool showFolders;
  final bool showHomeSpotlight;
  final PhotoViewingDelay photoViewingDelay;

  LibraryCategorySettings copyWith({
    bool? showMovies,
    bool? showSeries,
    bool? showVideos,
    bool? showPhotos,
    bool? showFavorites,
    bool? showFolders,
    bool? showHomeSpotlight,
    PhotoViewingDelay? photoViewingDelay,
  }) => LibraryCategorySettings(
    showMovies: showMovies ?? this.showMovies,
    showSeries: showSeries ?? this.showSeries,
    showVideos: showVideos ?? this.showVideos,
    showPhotos: showPhotos ?? this.showPhotos,
    showFavorites: showFavorites ?? this.showFavorites,
    showFolders: showFolders ?? this.showFolders,
    showHomeSpotlight: showHomeSpotlight ?? this.showHomeSpotlight,
    photoViewingDelay: photoViewingDelay ?? this.photoViewingDelay,
  );

  @override
  bool operator ==(Object other) =>
      other is LibraryCategorySettings &&
      other.showMovies == showMovies &&
      other.showSeries == showSeries &&
      other.showVideos == showVideos &&
      other.showPhotos == showPhotos &&
      other.showFavorites == showFavorites &&
      other.showFolders == showFolders &&
      other.showHomeSpotlight == showHomeSpotlight &&
      other.photoViewingDelay == photoViewingDelay;

  @override
  int get hashCode => Object.hash(
    showMovies,
    showSeries,
    showVideos,
    showPhotos,
    showFavorites,
    showFolders,
    showHomeSpotlight,
    photoViewingDelay,
  );
}

abstract interface class LibraryCategorySettingsStore {
  Future<LibraryCategorySettings> load(ServerScope scope);

  Future<void> save(ServerScope scope, LibraryCategorySettings settings);

  Future<void> clear(ServerScope scope);
}

class SharedPreferencesLibraryCategorySettingsStore
    implements LibraryCategorySettingsStore {
  SharedPreferencesLibraryCategorySettingsStore({
    SharedPreferencesAsync? preferences,
  }) : _preferences = preferences ?? SharedPreferencesAsync();

  final SharedPreferencesAsync _preferences;

  @override
  Future<LibraryCategorySettings> load(ServerScope scope) async {
    const defaults = LibraryCategorySettings();
    return LibraryCategorySettings(
      showMovies:
          await _preferences.getBool(_key(scope, 'movies')) ??
          defaults.showMovies,
      showSeries:
          await _preferences.getBool(_key(scope, 'series')) ??
          defaults.showSeries,
      showVideos:
          await _preferences.getBool(_key(scope, 'videos')) ??
          defaults.showVideos,
      showPhotos:
          await _preferences.getBool(_key(scope, 'photos')) ??
          defaults.showPhotos,
      showFavorites:
          await _preferences.getBool(_key(scope, 'favorites')) ??
          defaults.showFavorites,
      showFolders:
          await _preferences.getBool(_key(scope, 'folders')) ??
          defaults.showFolders,
      showHomeSpotlight:
          await _preferences.getBool(_spotlightKey(scope)) ??
          defaults.showHomeSpotlight,
      photoViewingDelay: PhotoViewingDelay.fromMilliseconds(
        await _preferences.getInt(_photoViewingDelayKey(scope)),
      ),
    );
  }

  @override
  Future<void> save(ServerScope scope, LibraryCategorySettings settings) async {
    await Future.wait([
      _preferences.setBool(_key(scope, 'movies'), settings.showMovies),
      _preferences.setBool(_key(scope, 'series'), settings.showSeries),
      _preferences.setBool(_key(scope, 'videos'), settings.showVideos),
      _preferences.setBool(_key(scope, 'photos'), settings.showPhotos),
      _preferences.setBool(_key(scope, 'favorites'), settings.showFavorites),
      _preferences.setBool(_key(scope, 'folders'), settings.showFolders),
      _preferences.setBool(_spotlightKey(scope), settings.showHomeSpotlight),
      _preferences.setInt(
        _photoViewingDelayKey(scope),
        settings.photoViewingDelay.duration.inMilliseconds,
      ),
    ]);
  }

  @override
  Future<void> clear(ServerScope scope) async {
    await Future.wait([
      _preferences.remove(_key(scope, 'movies')),
      _preferences.remove(_key(scope, 'series')),
      _preferences.remove(_key(scope, 'videos')),
      _preferences.remove(_key(scope, 'photos')),
      _preferences.remove(_key(scope, 'favorites')),
      _preferences.remove(_key(scope, 'folders')),
      _preferences.remove(_spotlightKey(scope)),
      _preferences.remove(_photoViewingDelayKey(scope)),
    ]);
  }

  String _key(ServerScope scope, String category) =>
      'library.${scope.databaseKey}.category.$category';

  String _spotlightKey(ServerScope scope) =>
      'home.${scope.databaseKey}.spotlight';

  String _photoViewingDelayKey(ServerScope scope) =>
      'library.${scope.databaseKey}.photoViewingDelayMs';
}

class MemoryLibraryCategorySettingsStore
    implements LibraryCategorySettingsStore {
  final Map<ServerScope, LibraryCategorySettings> _settings = {};

  @override
  Future<LibraryCategorySettings> load(ServerScope scope) async =>
      _settings[scope] ?? const LibraryCategorySettings();

  @override
  Future<void> save(ServerScope scope, LibraryCategorySettings settings) async {
    _settings[scope] = settings;
  }

  @override
  Future<void> clear(ServerScope scope) async {
    _settings.remove(scope);
  }
}
