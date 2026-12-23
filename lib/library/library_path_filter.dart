import 'package:flutter/foundation.dart';

import '../models/emby_models.dart';

enum LibraryPathMode { exclude, include }

@immutable
class LibraryPathFilter {
  const LibraryPathFilter.none()
    : paths = const {},
      mode = LibraryPathMode.exclude;

  factory LibraryPathFilter(
    Iterable<String> paths, {
    LibraryPathMode mode = LibraryPathMode.exclude,
  }) {
    final normalized = paths.map(normalize).where((path) => path.isNotEmpty);
    final unique = Set<String>.unmodifiable(normalized);
    return unique.isEmpty
        ? const LibraryPathFilter.none()
        : LibraryPathFilter._(unique, mode);
  }

  const LibraryPathFilter._(this.paths, this.mode);

  final Set<String> paths;
  final LibraryPathMode mode;

  bool get isActive => paths.isNotEmpty;

  static final _windowsDrive = RegExp(r'^[a-zA-Z]:($|/)');
  static final _slashes = RegExp('/+');

  static String normalize(String value) {
    var path = value.trim().replaceAll(r'\', '/');
    if (path.isEmpty) return '';
    final unc = path.startsWith('//');
    path = path.replaceAll(_slashes, '/');
    if (path.length > 1 && path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }
    return unc && path != '/' ? '/$path' : path;
  }

  bool _matchesPath(String? value) {
    if (value == null || value.isEmpty) return false;
    final path = normalize(value);
    final windows = path.startsWith('//') || _windowsDrive.hasMatch(path);
    final candidate = windows ? path.toLowerCase() : path;
    for (final folder in paths) {
      final prefix = windows ? folder.toLowerCase() : folder;
      if (prefix == '/' && candidate.startsWith('/')) return true;
      if (candidate == prefix || candidate.startsWith('$prefix/')) return true;
      // A relative path matches complete components at any depth.
      if (!prefix.startsWith('/') &&
          !_windowsDrive.hasMatch(prefix) &&
          '$candidate/'.contains('/$prefix/')) {
        return true;
      }
    }
    return false;
  }

  bool matches(EmbyItem item) {
    if (!isActive) return true;
    // The library path identifies a STRM file, even if its source is remote.
    final hit = (item.path?.trim().isNotEmpty ?? false)
        ? _matchesPath(item.path)
        : item.mediaSources.any((source) => _matchesPath(source.path));
    return mode == LibraryPathMode.include ? hit : !hit;
  }

  EmbyItemPage apply(EmbyItemPage page) {
    if (!isActive) return page;
    return EmbyItemPage(
      items: page.items.where(matches).toList(growable: false),
      rawItemCount: page.rawItemCount,
      totalRecordCount: page.totalRecordCount,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LibraryPathFilter &&
          mode == other.mode &&
          setEquals(paths, other.paths);

  @override
  int get hashCode => Object.hash(mode, Object.hashAllUnordered(paths));
}
