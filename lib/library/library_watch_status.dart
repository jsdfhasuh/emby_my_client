import '../models/emby_models.dart';

enum LibraryWatchState { unwatched, inProgress, watched }

/// File progress and folder completion use different server data.
class LibraryWatchStatus {
  const LibraryWatchStatus._({
    required this.state,
    required this.isPhoto,
    this.progress,
    this.remaining,
  });

  final LibraryWatchState state;
  final bool isPhoto;
  final double? progress;
  final int? remaining;

  static bool isDirectory(EmbyItem item) =>
      item.type == 'Folder' || item.type == 'CollectionFolder';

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
    double? progress = remaining != 0 && percentage > 0 && percentage < 100
        ? percentage / 100
        : null;
    if (remaining == null && progress == null) return null;
    final total = sample?.totalRecordCount;
    if (remaining != null &&
        remaining > 0 &&
        total != null &&
        total >= remaining) {
      if (total == 1 && sample!.items.length == 1) {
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
      isPhoto: false,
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
    0 => '已看完',
    final count? when progress != null =>
      '$count 项未看完 · ${(progress! * 100).round().clamp(1, 99)}%',
    final count? => '$count 项未看完',
    null => switch (state) {
      LibraryWatchState.unwatched => isPhoto ? '未查看' : '未观看',
      LibraryWatchState.watched => isPhoto ? '已查看' : '已观看',
      LibraryWatchState.inProgress =>
        progress == null ? '观看中' : '观看中 ${(progress! * 100).round()}%',
    },
  };
}
