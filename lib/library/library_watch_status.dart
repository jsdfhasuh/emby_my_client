import '../models/emby_models.dart';

enum LibraryWatchState { unwatched, inProgress, watched }

class LibraryFolderSummary {
  const LibraryFolderSummary({this.videos, this.photos, this.cover = const []});

  final LibraryWatchStatus? videos;
  final LibraryWatchStatus? photos;
  final List<EmbyItem> cover;

  LibraryWatchStatus? get primary => videos ?? photos;
  LibraryWatchStatus? get secondary => videos == null ? null : photos;
}

/// File progress and folder completion use different server data.
class LibraryWatchStatus {
  const LibraryWatchStatus._({
    required this.state,
    required this.isPhoto,
    this.progress,
    this.remaining,
    this.kind = FolderMediaKind.all,
  });

  final LibraryWatchState state;
  final bool isPhoto;
  final double? progress;
  final int? remaining;
  final FolderMediaKind kind;

  // Albums stay navigable even under the unplayed video filter.
  static bool isFilterableDirectory(EmbyItem item) =>
      item.type == 'Folder' || item.type == 'CollectionFolder';

  static LibraryWatchStatus? forEntry(
    EmbyItem item,
    LibraryFolderSummary? summary,
  ) {
    if (summary != null) return summary.primary;
    return isFilterableDirectory(item) ? forDirectory(item) : forItem(item);
  }

  static LibraryWatchStatus? forDirectory(
    EmbyItem item, {
    int? remaining,
    EmbyItemPage? sample,
  }) {
    final data = item.userData;
    // A missing count is also parsed as zero. Require an explicit completion
    // flag or a verified zero for a nonempty directory before showing a tick.
    remaining ??= data.unplayedItemCount > 0
        ? data.unplayedItemCount
        : data.isPlayed
        ? 0
        : null;
    final percentage = data.playedPercentage;
    final progress = remaining != 0 && percentage > 0 && percentage < 100
        ? percentage / 100
        : null;
    if (remaining == null && progress == null) return null;
    return _group(FolderMediaKind.all, remaining, sample, progress);
  }

  static LibraryWatchStatus? forFolderMedia(
    FolderMediaKind kind,
    EmbyItemPage sample,
    int? remaining,
  ) {
    final total = sample.totalRecordCount;
    if (remaining == null ||
        remaining < 0 ||
        total == null ||
        total <= 0 ||
        remaining > total ||
        sample.items.isEmpty) {
      return null;
    }
    return _group(kind, remaining, sample, null);
  }

  static LibraryWatchStatus _group(
    FolderMediaKind kind,
    int? remaining,
    EmbyItemPage? sample,
    double? progress,
  ) {
    final total = sample?.totalRecordCount;
    if (remaining != null &&
        remaining > 0 &&
        total != null &&
        total >= remaining) {
      if (total == 1 &&
          kind != FolderMediaKind.photos &&
          sample!.items.length == 1) {
        progress = forItem(sample.items.single)?.progress;
      } else if (total > 1) {
        progress = (total - remaining) / total;
      }
    }
    if (progress == 0) progress = null;
    return LibraryWatchStatus._(
      state: remaining == 0
          ? LibraryWatchState.watched
          : progress == null
          ? LibraryWatchState.unwatched
          : LibraryWatchState.inProgress,
      kind: kind,
      isPhoto: kind == FolderMediaKind.photos,
      remaining: remaining,
      progress: progress,
    );
  }

  static LibraryWatchStatus? forItem(EmbyItem item) {
    if (item.isLibraryContainer || item.isSeries || item.type == 'Season') {
      return null;
    }
    if (!item.isPhoto && !item.isPlayable) return null;
    if (item.userData.isPlayed) {
      return LibraryWatchStatus._(
        state: LibraryWatchState.watched,
        isPhoto: item.isPhoto,
      );
    }
    if (item.isPhoto) {
      return const LibraryWatchStatus._(
        state: LibraryWatchState.unwatched,
        isPhoto: true,
      );
    }

    final percentage = item.userData.playedPercentage;
    final hasPercentage = percentage.isFinite && percentage > 0;
    final position = item.userData.playbackPositionTicks;
    if (!hasPercentage && position <= 0) {
      return const LibraryWatchStatus._(
        state: LibraryWatchState.unwatched,
        isPhoto: false,
      );
    }

    final duration = item.runTimeTicks;
    final progress = hasPercentage
        ? (percentage / 100).clamp(0.0, 1.0)
        : duration != null && duration > 0
        ? (position / duration).clamp(0.0, 1.0)
        : null;
    return LibraryWatchStatus._(
      state: LibraryWatchState.inProgress,
      isPhoto: false,
      progress: progress,
    );
  }

  String get label => switch (remaining) {
    0 => switch (kind) {
      FolderMediaKind.photos => '图片已查看',
      FolderMediaKind.videos => '视频已看完',
      FolderMediaKind.all => '已看完',
    },
    final count? => '$count $_remainingUnit$_percentage',
    null => switch (state) {
      LibraryWatchState.unwatched => isPhoto ? '未查看' : '未观看',
      LibraryWatchState.watched => isPhoto ? '已查看' : '已观看',
      LibraryWatchState.inProgress =>
        progress == null ? '观看中' : '观看中 ${(progress! * 100).round()}%',
    },
  };

  String get _remainingUnit => switch (kind) {
    FolderMediaKind.photos => '张未查看',
    FolderMediaKind.videos => '个未看完',
    FolderMediaKind.all => '项未看完',
  };

  String get _percentage =>
      progress == null ? '' : ' · ${(progress! * 100).round().clamp(1, 99)}%';
}
