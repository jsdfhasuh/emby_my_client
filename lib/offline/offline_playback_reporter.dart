import '../downloads/download_models.dart';
import '../models/emby_models.dart';
import '../playback/playback_session_reporter.dart';

typedef OfflineProgressWriter =
    Future<void> Function(Duration position, bool played);

class OfflinePlaybackReporter extends PlaybackProgressReporter {
  OfflinePlaybackReporter({
    required this.item,
    super.playedThresholdPercent,
    required OfflineProgressWriter writeProgress,
  }) : _writeProgress = writeProgress;

  final OfflineMediaItem item;
  final OfflineProgressWriter _writeProgress;

  @override
  void activate(PlaybackPlan plan) {}

  @override
  void updatePlan(PlaybackPlan plan) {}

  @override
  Future<void> reportStart(Duration position, {required bool isPaused}) =>
      _save(position);

  @override
  Future<void> reportProgress({
    required Duration position,
    required bool isPaused,
  }) => _save(position);

  @override
  Future<void> stop(Duration position) => _save(position);

  @override
  Future<void> cleanup(PlaybackPlan plan) async {}

  @override
  int? get runtimeTicks => item.metadata.runTimeTicks;

  Future<void> _save(Duration position) =>
      _writeProgress(position, recordPosition(position));
}
