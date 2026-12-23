import 'package:flutter/foundation.dart';

import 'library_alphabet_filter.dart';
import 'library_path_filter.dart';

enum LibraryBrowseScope { media, directory, genres, tags, favorites, facet }

extension LibraryBrowseScopeCapabilities on LibraryBrowseScope {
  bool get supportsFiltering =>
      supportsMediaFilters || this == LibraryBrowseScope.directory;

  bool get supportsMediaFilters => switch (this) {
    LibraryBrowseScope.media ||
    LibraryBrowseScope.favorites ||
    LibraryBrowseScope.facet => true,
    LibraryBrowseScope.directory ||
    LibraryBrowseScope.genres ||
    LibraryBrowseScope.tags => false,
  };

  bool get supportsSorting => switch (this) {
    LibraryBrowseScope.media ||
    LibraryBrowseScope.directory ||
    LibraryBrowseScope.favorites ||
    LibraryBrowseScope.facet => true,
    LibraryBrowseScope.genres || LibraryBrowseScope.tags => false,
  };
}

enum LibraryMediaType { all, movie, series, video, photo }

extension LibraryMediaTypeCapabilities on LibraryMediaType {
  bool get supportsLocalSourceFilter => switch (this) {
    LibraryMediaType.all ||
    LibraryMediaType.movie ||
    LibraryMediaType.video => true,
    LibraryMediaType.series || LibraryMediaType.photo => false,
  };
}

enum LibraryLocalMediaFilter { all, strm, regular }

enum LibraryPlayedFilter {
  all(null),
  played('IsPlayed'),
  unplayed('IsUnplayed'),
  inProgress('IsResumable,IsUnplayed');

  const LibraryPlayedFilter(this.apiValue);

  final String? apiValue;
}

enum LibrarySortBy {
  name('SortName'),
  dateAdded('DateCreated'),
  premiereDate('PremiereDate'),
  productionYear('ProductionYear'),
  communityRating('CommunityRating'),
  runtime('Runtime'),
  playCount('PlayCount');

  const LibrarySortBy(this.apiValue);

  final String apiValue;
}

enum LibrarySortOrder {
  ascending('Ascending'),
  descending('Descending');

  const LibrarySortOrder(this.apiValue);

  final String apiValue;
}

enum LibraryFacetKind { genre, tag }

@immutable
class LibraryFacet {
  const LibraryFacet({
    required this.id,
    required this.name,
    required this.kind,
  });

  final String id;
  final String name;
  final LibraryFacetKind kind;

  bool get isValid => id.trim().isNotEmpty && name.trim().isNotEmpty;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LibraryFacet &&
          id == other.id &&
          name == other.name &&
          kind == other.kind;

  @override
  int get hashCode => Object.hash(id, name, kind);
}

@immutable
class LibraryBrowseState {
  const LibraryBrowseState({
    this.scope = LibraryBrowseScope.media,
    this.mediaType = LibraryMediaType.all,
    this.playedFilter = LibraryPlayedFilter.all,
    this.localFilter = LibraryLocalMediaFilter.all,
    this.pathFilter = const LibraryPathFilter.none(),
    this.sortBy = LibrarySortBy.name,
    this.sortOrder = LibrarySortOrder.ascending,
    this.alphabetFilter = const AllItems(),
    this.facet,
  });

  const LibraryBrowseState.favorites()
    : scope = LibraryBrowseScope.favorites,
      pathFilter = const LibraryPathFilter.none(),
      mediaType = LibraryMediaType.all,
      playedFilter = LibraryPlayedFilter.all,
      localFilter = LibraryLocalMediaFilter.all,
      sortBy = LibrarySortBy.name,
      sortOrder = LibrarySortOrder.ascending,
      alphabetFilter = const AllItems(),
      facet = null;

  const LibraryBrowseState.directory({
    this.mediaType = LibraryMediaType.all,
    this.playedFilter = LibraryPlayedFilter.all,
    this.sortBy = LibrarySortBy.name,
    this.sortOrder = LibrarySortOrder.ascending,
  }) : scope = LibraryBrowseScope.directory,
       pathFilter = const LibraryPathFilter.none(),
       localFilter = LibraryLocalMediaFilter.all,
       alphabetFilter = const AllItems(),
       facet = null;

  const LibraryBrowseState.facet(
    LibraryFacet this.facet, {
    this.pathFilter = const LibraryPathFilter.none(),
  }) : scope = LibraryBrowseScope.facet,
       mediaType = LibraryMediaType.all,
       playedFilter = LibraryPlayedFilter.all,
       localFilter = LibraryLocalMediaFilter.all,
       sortBy = LibrarySortBy.name,
       sortOrder = LibrarySortOrder.ascending,
       alphabetFilter = const AllItems();

  final LibraryBrowseScope scope;
  final LibraryMediaType mediaType;
  final LibraryPlayedFilter playedFilter;
  final LibraryLocalMediaFilter localFilter;
  final LibraryPathFilter pathFilter;
  final LibrarySortBy sortBy;
  final LibrarySortOrder sortOrder;
  final LibraryAlphabetFilter alphabetFilter;
  final LibraryFacet? facet;

  bool get alphabetEnabled =>
      scope.supportsMediaFilters &&
      sortBy == LibrarySortBy.name &&
      sortOrder == LibrarySortOrder.ascending;

  int get activeFilterCount =>
      (playedFilter == LibraryPlayedFilter.all ? 0 : 1) +
      (localFilter == LibraryLocalMediaFilter.all ? 0 : 1) +
      (pathFilter.isActive ? 1 : 0) +
      (alphabetFilter.isAll ? 0 : 1);

  LibraryBrowseState copyWith({
    LibraryBrowseScope? scope,
    LibraryMediaType? mediaType,
    LibraryPlayedFilter? playedFilter,
    LibraryLocalMediaFilter? localFilter,
    LibraryPathFilter? pathFilter,
    LibrarySortBy? sortBy,
    LibrarySortOrder? sortOrder,
    LibraryAlphabetFilter? alphabetFilter,
    LibraryFacet? facet,
    bool clearFacet = false,
  }) => LibraryBrowseState(
    scope: scope ?? this.scope,
    mediaType: mediaType ?? this.mediaType,
    playedFilter: playedFilter ?? this.playedFilter,
    localFilter: localFilter ?? this.localFilter,
    pathFilter: pathFilter ?? this.pathFilter,
    sortBy: sortBy ?? this.sortBy,
    sortOrder: sortOrder ?? this.sortOrder,
    alphabetFilter: alphabetFilter ?? this.alphabetFilter,
    facet: clearFacet ? null : facet ?? this.facet,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LibraryBrowseState &&
          scope == other.scope &&
          mediaType == other.mediaType &&
          playedFilter == other.playedFilter &&
          localFilter == other.localFilter &&
          pathFilter == other.pathFilter &&
          sortBy == other.sortBy &&
          sortOrder == other.sortOrder &&
          alphabetFilter == other.alphabetFilter &&
          facet == other.facet;

  @override
  int get hashCode => Object.hash(
    scope,
    mediaType,
    playedFilter,
    localFilter,
    pathFilter,
    sortBy,
    sortOrder,
    alphabetFilter,
    facet,
  );
}

LibraryBrowseState normalizeLibraryBrowseState(LibraryBrowseState state) {
  switch (state.scope) {
    case LibraryBrowseScope.media:
    case LibraryBrowseScope.favorites:
      return _preserveIdentity(
        state,
        _normalizeMediaFilters(
          state.copyWith(
            alphabetFilter: _normalizedAlphabet(state),
            clearFacet: true,
          ),
        ),
      );
    case LibraryBrowseScope.facet:
      final facet = state.facet;
      if (facet == null || !facet.isValid) return const LibraryBrowseState();
      return _preserveIdentity(
        state,
        _normalizeMediaFilters(
          state.copyWith(alphabetFilter: _normalizedAlphabet(state)),
        ),
      );
    case LibraryBrowseScope.directory:
      return _preserveIdentity(
        state,
        LibraryBrowseState.directory(
          mediaType: state.mediaType,
          playedFilter:
              state.mediaType == LibraryMediaType.photo &&
                  state.playedFilter == LibraryPlayedFilter.inProgress
              ? LibraryPlayedFilter.all
              : state.playedFilter,
          sortBy: state.sortBy,
          sortOrder: state.sortOrder,
        ),
      );
    case LibraryBrowseScope.genres:
    case LibraryBrowseScope.tags:
      return _preserveIdentity(state, LibraryBrowseState(scope: state.scope));
  }
}

LibraryBrowseState _normalizeMediaFilters(LibraryBrowseState state) {
  if (state.mediaType == LibraryMediaType.photo) {
    return state.copyWith(
      playedFilter: state.playedFilter == LibraryPlayedFilter.inProgress
          ? LibraryPlayedFilter.all
          : state.playedFilter,
      localFilter: LibraryLocalMediaFilter.all,
    );
  }
  if (!state.mediaType.supportsLocalSourceFilter) {
    return state.copyWith(localFilter: LibraryLocalMediaFilter.all);
  }
  return state;
}

LibraryBrowseState _preserveIdentity(
  LibraryBrowseState original,
  LibraryBrowseState normalized,
) => normalized == original ? original : normalized;

LibraryAlphabetFilter _normalizedAlphabet(LibraryBrowseState state) =>
    state.sortBy == LibrarySortBy.name &&
        state.sortOrder == LibrarySortOrder.ascending
    ? state.alphabetFilter
    : const AllItems();

sealed class LibraryBrowseEvent {
  const LibraryBrowseEvent();
}

final class LibraryScopeSelected extends LibraryBrowseEvent {
  const LibraryScopeSelected(this.scope);

  final LibraryBrowseScope scope;
}

final class LibraryMediaTypeSelected extends LibraryBrowseEvent {
  const LibraryMediaTypeSelected(this.mediaType);

  final LibraryMediaType mediaType;
}

final class LibraryPlayedFilterSelected extends LibraryBrowseEvent {
  const LibraryPlayedFilterSelected(this.playedFilter);

  final LibraryPlayedFilter playedFilter;
}

final class LibraryLocalFilterSelected extends LibraryBrowseEvent {
  const LibraryLocalFilterSelected(this.localFilter);

  final LibraryLocalMediaFilter localFilter;
}

@immutable
class LibraryFilterDraft {
  const LibraryFilterDraft({
    this.mediaType = LibraryMediaType.all,
    this.localFilter = LibraryLocalMediaFilter.all,
    this.playedFilter = LibraryPlayedFilter.all,
    this.pathFilter = const LibraryPathFilter.none(),
  });

  factory LibraryFilterDraft.fromState(LibraryBrowseState state) =>
      LibraryFilterDraft(
        mediaType: state.mediaType,
        localFilter: state.localFilter,
        playedFilter: state.playedFilter,
        pathFilter: state.pathFilter,
      );

  final LibraryMediaType mediaType;
  final LibraryLocalMediaFilter localFilter;
  final LibraryPlayedFilter playedFilter;
  final LibraryPathFilter pathFilter;

  LibraryFilterDraft copyWith({
    LibraryMediaType? mediaType,
    LibraryLocalMediaFilter? localFilter,
    LibraryPlayedFilter? playedFilter,
    LibraryPathFilter? pathFilter,
  }) {
    final type = mediaType ?? this.mediaType;
    final played = playedFilter ?? this.playedFilter;
    return LibraryFilterDraft(
      mediaType: type,
      localFilter: type.supportsLocalSourceFilter
          ? localFilter ?? this.localFilter
          : LibraryLocalMediaFilter.all,
      playedFilter:
          type == LibraryMediaType.photo &&
              played == LibraryPlayedFilter.inProgress
          ? LibraryPlayedFilter.all
          : played,
      pathFilter: pathFilter ?? this.pathFilter,
    );
  }

  LibraryFilterDraft reset() => const LibraryFilterDraft();

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LibraryFilterDraft &&
          mediaType == other.mediaType &&
          localFilter == other.localFilter &&
          pathFilter == other.pathFilter &&
          playedFilter == other.playedFilter;

  @override
  int get hashCode =>
      Object.hash(mediaType, localFilter, playedFilter, pathFilter);
}

final class LibraryFiltersApplied extends LibraryBrowseEvent {
  const LibraryFiltersApplied(this.draft);

  final LibraryFilterDraft draft;
}

final class LibrarySortChanged extends LibraryBrowseEvent {
  const LibrarySortChanged({required this.sortBy, required this.sortOrder});

  final LibrarySortBy sortBy;
  final LibrarySortOrder sortOrder;
}

final class LibraryAlphabetFilterSelected extends LibraryBrowseEvent {
  const LibraryAlphabetFilterSelected(this.alphabetFilter);

  final LibraryAlphabetFilter alphabetFilter;
}

final class LibraryBrowseReset extends LibraryBrowseEvent {
  const LibraryBrowseReset();
}

final class LibraryCategoryVisibilityChanged extends LibraryBrowseEvent {
  const LibraryCategoryVisibilityChanged({
    required this.showMovies,
    required this.showSeries,
    required this.showVideos,
    this.showPhotos = true,
    required this.showFavorites,
    required this.showDirectory,
  });

  final bool showMovies;
  final bool showSeries;
  final bool showVideos;
  final bool showPhotos;
  final bool showFavorites;
  final bool showDirectory;

  bool showsMediaType(LibraryMediaType mediaType) => switch (mediaType) {
    LibraryMediaType.all => true,
    LibraryMediaType.movie => showMovies,
    LibraryMediaType.series => showSeries,
    LibraryMediaType.video => showVideos,
    LibraryMediaType.photo => showPhotos,
  };
}

final class LibraryCapabilitiesChanged extends LibraryBrowseEvent {
  const LibraryCapabilitiesChanged({
    required this.allowedScopes,
    required this.allowedMediaTypes,
    required this.supportsPlayedFilter,
    required this.supportsLocalSourceFilter,
  });

  final Set<LibraryBrowseScope> allowedScopes;
  final Set<LibraryMediaType> allowedMediaTypes;
  final bool supportsPlayedFilter;
  final bool supportsLocalSourceFilter;
}

LibraryBrowseState reduceLibraryBrowseState(
  LibraryBrowseState state,
  LibraryBrowseEvent event,
) {
  final current = normalizeLibraryBrowseState(state);
  final next = switch (event) {
    LibraryScopeSelected(:final scope) => _selectScope(current, scope),
    LibraryMediaTypeSelected(:final mediaType) =>
      current.scope.supportsFiltering
          ? current.copyWith(mediaType: mediaType)
          : current,
    LibraryPlayedFilterSelected(:final playedFilter) =>
      current.scope.supportsFiltering
          ? current.copyWith(playedFilter: playedFilter)
          : current,
    LibraryLocalFilterSelected(:final localFilter) =>
      current.scope.supportsMediaFilters
          ? current.copyWith(localFilter: localFilter)
          : current,
    LibraryFiltersApplied(:final draft) =>
      current.scope.supportsFiltering
          ? current.copyWith(
              mediaType: draft.mediaType,
              localFilter: draft.localFilter,
              playedFilter: draft.playedFilter,
              pathFilter: draft.pathFilter,
            )
          : current,
    LibrarySortChanged(:final sortBy, :final sortOrder) =>
      current.scope.supportsSorting
          ? current.copyWith(sortBy: sortBy, sortOrder: sortOrder)
          : current,
    LibraryAlphabetFilterSelected(:final alphabetFilter) =>
      current.alphabetEnabled
          ? current.copyWith(alphabetFilter: alphabetFilter)
          : current,
    LibraryBrowseReset() => const LibraryBrowseState(),
    LibraryCategoryVisibilityChanged() => _applyCategoryVisibility(
      current,
      event,
    ),
    LibraryCapabilitiesChanged() => _applyCapabilities(current, event),
  };
  if (identical(next, current)) return current;
  final normalized = normalizeLibraryBrowseState(next);
  return normalized == current ? current : normalized;
}

LibraryBrowseState _applyCapabilities(
  LibraryBrowseState current,
  LibraryCapabilitiesChanged capabilities,
) {
  var next = current;
  if (current.scope != LibraryBrowseScope.facet &&
      !capabilities.allowedScopes.contains(current.scope)) {
    next = _selectScope(current, LibraryBrowseScope.media);
  }
  if (next.scope.supportsFiltering &&
      !capabilities.allowedMediaTypes.contains(next.mediaType)) {
    next = next.copyWith(
      mediaType: capabilities.allowedMediaTypes.contains(LibraryMediaType.all)
          ? LibraryMediaType.all
          : capabilities.allowedMediaTypes.firstOrNull ?? LibraryMediaType.all,
    );
  }
  if (!capabilities.supportsPlayedFilter) {
    next = next.copyWith(playedFilter: LibraryPlayedFilter.all);
  }
  if (!capabilities.supportsLocalSourceFilter) {
    next = next.copyWith(localFilter: LibraryLocalMediaFilter.all);
  }
  return next;
}

LibraryBrowseState _applyCategoryVisibility(
  LibraryBrowseState current,
  LibraryCategoryVisibilityChanged visibility,
) {
  var next = current;
  if ((current.scope == LibraryBrowseScope.directory &&
          !visibility.showDirectory) ||
      (current.scope == LibraryBrowseScope.favorites &&
          !visibility.showFavorites)) {
    next = _selectScope(current, LibraryBrowseScope.media);
  }
  if (next.scope.supportsFiltering &&
      !visibility.showsMediaType(next.mediaType)) {
    next = next.copyWith(mediaType: LibraryMediaType.all);
  }
  return next;
}

LibraryBrowseState _selectScope(
  LibraryBrowseState current,
  LibraryBrowseScope selected,
) {
  if (selected == current.scope || selected == LibraryBrowseScope.facet) {
    return current;
  }
  final currentIsMediaScope = switch (current.scope) {
    LibraryBrowseScope.media || LibraryBrowseScope.favorites => true,
    _ => false,
  };
  final selectedIsMediaScope = switch (selected) {
    LibraryBrowseScope.media || LibraryBrowseScope.favorites => true,
    _ => false,
  };
  if (currentIsMediaScope && selectedIsMediaScope) {
    return current.copyWith(scope: selected);
  }
  return switch (selected) {
    LibraryBrowseScope.media => const LibraryBrowseState(),
    LibraryBrowseScope.favorites => const LibraryBrowseState.favorites(),
    LibraryBrowseScope.directory => LibraryBrowseState.directory(
      mediaType: current.mediaType,
      playedFilter: current.playedFilter,
      sortBy: current.sortBy,
      sortOrder: current.sortOrder,
    ),
    LibraryBrowseScope.genres ||
    LibraryBrowseScope.tags => LibraryBrowseState(scope: selected),
    LibraryBrowseScope.facet => current,
  };
}
