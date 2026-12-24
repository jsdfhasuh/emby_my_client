import '../models/emby_models.dart';
import '../photos/photo_sequence_source.dart';
import 'library_browse_state.dart';
import 'library_content_profile.dart';

enum LibraryEntryAction {
  openDirectory,
  playFolderVideo,
  openPhoto,
  openDetail,
  openFacet,
  unsupported,
}

bool isFolderVideo(EmbyItem item) =>
    item.isPlayable &&
    item.canPlay &&
    !item.isPhoto &&
    !item.isLibraryContainer &&
    !item.isSeries &&
    item.type != 'Season' &&
    item.id.isNotEmpty;

MediaViewerMode libraryViewerMode(
  LibraryContentProfile profile,
  LibraryBrowseScope scope,
) {
  if (scope == LibraryBrowseScope.directory) return MediaViewerMode.photosOnly;
  if (profile.kind == LibraryContentProfileKind.homeVideosAndPhotos) {
    return MediaViewerMode.homeMedia;
  }
  return MediaViewerMode.photosOnly;
}

LibraryEntryAction resolveLibraryEntryAction(
  LibraryContentProfile profile,
  LibraryBrowseScope scope,
  EmbyItem item,
) => switch (scope) {
  LibraryBrowseScope.genres ||
  LibraryBrowseScope.tags => LibraryEntryAction.openFacet,
  LibraryBrowseScope.directory when isFolderVideo(item) =>
    LibraryEntryAction.playFolderVideo,
  LibraryBrowseScope.media ||
  LibraryBrowseScope.directory ||
  LibraryBrowseScope.favorites ||
  LibraryBrowseScope.facet => _resolveContentEntry(profile, item),
};

LibraryEntryAction _resolveContentEntry(
  LibraryContentProfile profile,
  EmbyItem item,
) {
  if (item.isLibraryContainer) return LibraryEntryAction.openDirectory;
  if (item.isPhoto) {
    return profile.allowedMediaTypes.contains(LibraryMediaType.photo)
        ? LibraryEntryAction.openPhoto
        : LibraryEntryAction.unsupported;
  }
  return switch (item.type) {
    'Movie' ||
    'Series' ||
    'Episode' ||
    'Video' => LibraryEntryAction.openDetail,
    _ => LibraryEntryAction.unsupported,
  };
}
