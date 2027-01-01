import '../models/emby_models.dart';
import 'library_browse_state.dart';
import 'library_watch_status.dart';

bool hidesCompletedFolders(
  LibraryBrowseState state, {
  bool photoOnly = false,
}) =>
    state.scope == LibraryBrowseScope.directory &&
    state.playedFilter == LibraryPlayedFilter.unplayed &&
    !photoOnly &&
    state.mediaType != LibraryMediaType.photo;

/// Keep unverified directories navigable, including after failed count requests.
///
/// The source count and cursor belong to the unfiltered directory response.
/// Keeping them intact lets callers advance past pages with no matching media;
/// callers must not present [EmbyItemPage.totalRecordCount] as a filtered total.
EmbyItemPage filterLibraryDirectoryPage(
  EmbyItemPage page,
  LibraryBrowseState state, {
  bool photoOnly = false,
  Map<String, int?> folderCounts = const {},
}) {
  if (state.mediaType == LibraryMediaType.all &&
      state.playedFilter == LibraryPlayedFilter.all) {
    return page;
  }
  return EmbyItemPage(
    items: page.items
        .where(
          (item) => libraryDirectoryItemMatches(
            item,
            state,
            photoOnly: photoOnly,
            folderRemaining: folderCounts[item.id],
          ),
        )
        .toList(growable: false),
    totalRecordCount: page.totalRecordCount,
    rawItemCount: page.rawItemCount,
  );
}

bool libraryDirectoryItemMatches(
  EmbyItem item,
  LibraryBrowseState state, {
  bool photoOnly = false,
  int? folderRemaining,
}) {
  if (item.isLibraryContainer) {
    if (!hidesCompletedFolders(state, photoOnly: photoOnly) ||
        !LibraryWatchStatus.isFilterableDirectory(item)) {
      return true;
    }
    return LibraryWatchStatus.forDirectory(
          item,
          remaining: folderRemaining,
        )?.remaining !=
        0;
  }

  final matchesType = switch (state.mediaType) {
    LibraryMediaType.all => true,
    LibraryMediaType.movie => item.type == 'Movie',
    LibraryMediaType.series => item.type == 'Series',
    LibraryMediaType.video => item.type == 'Video',
    LibraryMediaType.photo => item.isPhoto,
  };
  if (!matchesType) return false;
  if (state.playedFilter == LibraryPlayedFilter.all) return true;

  final status = LibraryWatchStatus.forItem(item);
  if (status == null) return false;
  return switch (state.playedFilter) {
    LibraryPlayedFilter.all => true,
    LibraryPlayedFilter.played => status.state == LibraryWatchState.watched,
    LibraryPlayedFilter.unplayed => status.state != LibraryWatchState.watched,
    LibraryPlayedFilter.inProgress =>
      status.state == LibraryWatchState.inProgress,
  };
}
