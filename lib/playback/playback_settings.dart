import 'cache/playback_cache_settings.dart';
import 'horizontal_scrub_mapping.dart';
import 'seek_preview_mode.dart';

const playbackSeekStepSecondsOptions = <int>[5, 10, 15, 30, 60];
const continuousPlaybackIdleMinuteOptions = <int>[0, 15, 30, 60, 120];
const defaultPlayedThresholdPercent = 90;

int _validIdleMinutes(Object? value) =>
    value is int && continuousPlaybackIdleMinuteOptions.contains(value)
    ? value
    : 0;

int normalizePlayedThresholdPercent(int? value) =>
    value != null && value >= 1 && value <= 100
    ? value
    : defaultPlayedThresholdPercent;

enum PlaybackOrientation {
  automatic('自动方向'),
  landscape('横屏'),
  portrait('竖屏');

  const PlaybackOrientation(this.label);
  final String label;
}

class PlaybackSettings {
  const PlaybackSettings({
    this.maxStreamingBitrate = 120000000,
    this.seekBackwardSeconds = 10,
    this.seekForwardSeconds = 10,
    this.horizontalSwipeSeekSpanSeconds = defaultHorizontalSwipeSeekSpanSeconds,
    this.seekPreviewMode = SeekPreviewMode.serverOnly,
    this.playedThresholdPercent = defaultPlayedThresholdPercent,
    this.continuousPlaybackIdleMinutes = 0,
    this.playbackRate = 1,
    this.videoFit = 'contain',
    this.orientation = PlaybackOrientation.automatic,
    this.subtitleDelayMilliseconds = 0,
    this.audioDelayMilliseconds = 0,
    this.subtitleFontSize = 42,
    this.subtitleColor = 0xFFFFFFFF,
    this.subtitleOutlineColor = 0xFF000000,
    this.subtitlePosition = 100,
    this.backgroundAudio = false,
    this.autoPictureInPicture = false,
    this.cache = const PlaybackCacheSettings(),
  });

  final int maxStreamingBitrate;
  final int seekBackwardSeconds;
  final int seekForwardSeconds;
  final int horizontalSwipeSeekSpanSeconds;
  final SeekPreviewMode seekPreviewMode;
  final int playedThresholdPercent;
  final int continuousPlaybackIdleMinutes;
  final double playbackRate;
  final String videoFit;
  final PlaybackOrientation orientation;
  final int subtitleDelayMilliseconds;
  final int audioDelayMilliseconds;
  final double subtitleFontSize;
  final int subtitleColor;
  final int subtitleOutlineColor;
  final int subtitlePosition;
  final bool backgroundAudio;
  final bool autoPictureInPicture;
  final PlaybackCacheSettings cache;

  HorizontalScrubSession createHorizontalScrubSession({
    required Duration startPosition,
    required Duration duration,
  }) => HorizontalScrubSession(
    startPosition: startPosition,
    duration: duration,
    spanSeconds: normalizeHorizontalSwipeSeekSpanSeconds(
      horizontalSwipeSeekSpanSeconds,
    ),
  );

  PlaybackSettings copyWith({
    int? maxStreamingBitrate,
    int? seekBackwardSeconds,
    int? seekForwardSeconds,
    int? horizontalSwipeSeekSpanSeconds,
    SeekPreviewMode? seekPreviewMode,
    int? playedThresholdPercent,
    int? continuousPlaybackIdleMinutes,
    double? playbackRate,
    String? videoFit,
    PlaybackOrientation? orientation,
    int? subtitleDelayMilliseconds,
    int? audioDelayMilliseconds,
    double? subtitleFontSize,
    int? subtitleColor,
    int? subtitleOutlineColor,
    int? subtitlePosition,
    bool? backgroundAudio,
    bool? autoPictureInPicture,
    PlaybackCacheSettings? cache,
  }) => PlaybackSettings(
    maxStreamingBitrate: maxStreamingBitrate ?? this.maxStreamingBitrate,
    seekBackwardSeconds: seekBackwardSeconds ?? this.seekBackwardSeconds,
    seekForwardSeconds: seekForwardSeconds ?? this.seekForwardSeconds,
    horizontalSwipeSeekSpanSeconds: normalizeHorizontalSwipeSeekSpanSeconds(
      horizontalSwipeSeekSpanSeconds ?? this.horizontalSwipeSeekSpanSeconds,
    ),
    seekPreviewMode: (seekPreviewMode ?? this.seekPreviewMode).normalized,
    playedThresholdPercent: normalizePlayedThresholdPercent(
      playedThresholdPercent ?? this.playedThresholdPercent,
    ),
    continuousPlaybackIdleMinutes: _validIdleMinutes(
      continuousPlaybackIdleMinutes ?? this.continuousPlaybackIdleMinutes,
    ),
    playbackRate: playbackRate ?? this.playbackRate,
    videoFit: videoFit ?? this.videoFit,
    orientation: orientation ?? this.orientation,
    subtitleDelayMilliseconds:
        subtitleDelayMilliseconds ?? this.subtitleDelayMilliseconds,
    audioDelayMilliseconds:
        audioDelayMilliseconds ?? this.audioDelayMilliseconds,
    subtitleFontSize: subtitleFontSize ?? this.subtitleFontSize,
    subtitleColor: subtitleColor ?? this.subtitleColor,
    subtitleOutlineColor: subtitleOutlineColor ?? this.subtitleOutlineColor,
    subtitlePosition: subtitlePosition ?? this.subtitlePosition,
    backgroundAudio: backgroundAudio ?? this.backgroundAudio,
    autoPictureInPicture: autoPictureInPicture ?? this.autoPictureInPicture,
    cache: cache ?? this.cache,
  );

  factory PlaybackSettings.fromJson(
    Map<String, dynamic> json,
  ) => PlaybackSettings(
    maxStreamingBitrate: _asInt(json['maxStreamingBitrate']) ?? 120000000,
    seekBackwardSeconds: _seekStep(json['seekBackwardSeconds']),
    seekForwardSeconds: _seekStep(json['seekForwardSeconds']),
    horizontalSwipeSeekSpanSeconds: normalizeHorizontalSwipeSeekSpanSeconds(
      _asInt(json['horizontalSwipeSeekSpanSeconds']),
    ),
    seekPreviewMode: seekPreviewModeFromJson(json['seekPreviewMode']),
    playedThresholdPercent: normalizePlayedThresholdPercent(
      _asInt(json['playedThresholdPercent']),
    ),
    continuousPlaybackIdleMinutes: _validIdleMinutes(
      json['continuousPlaybackIdleMinutes'],
    ),
    playbackRate: _asDouble(json['playbackRate']) ?? 1,
    videoFit: json['videoFit']?.toString() ?? 'contain',
    orientation: switch (json['orientation']) {
      'portrait' => PlaybackOrientation.portrait,
      'landscape' => PlaybackOrientation.landscape,
      null when json['forceLandscape'] == true => PlaybackOrientation.landscape,
      _ => PlaybackOrientation.automatic,
    },
    subtitleDelayMilliseconds: _asInt(json['subtitleDelayMilliseconds']) ?? 0,
    audioDelayMilliseconds: _asInt(json['audioDelayMilliseconds']) ?? 0,
    subtitleFontSize: _asDouble(json['subtitleFontSize']) ?? 42,
    subtitleColor: _asInt(json['subtitleColor']) ?? 0xFFFFFFFF,
    subtitleOutlineColor: _asInt(json['subtitleOutlineColor']) ?? 0xFF000000,
    subtitlePosition: _asInt(json['subtitlePosition']) ?? 100,
    backgroundAudio: json['backgroundAudio'] == true,
    autoPictureInPicture: json['autoPictureInPicture'] == true,
    cache: PlaybackCacheSettings.fromJsonValue(json['cache']),
  );

  Map<String, dynamic> toJson() => {
    'maxStreamingBitrate': maxStreamingBitrate,
    'seekBackwardSeconds': seekBackwardSeconds,
    'seekForwardSeconds': seekForwardSeconds,
    'horizontalSwipeSeekSpanSeconds': normalizeHorizontalSwipeSeekSpanSeconds(
      horizontalSwipeSeekSpanSeconds,
    ),
    'seekPreviewMode': seekPreviewMode.normalized.name,
    'playedThresholdPercent': normalizePlayedThresholdPercent(
      playedThresholdPercent,
    ),
    'continuousPlaybackIdleMinutes': _validIdleMinutes(
      continuousPlaybackIdleMinutes,
    ),
    'playbackRate': playbackRate,
    'videoFit': videoFit,
    'orientation': orientation.name,
    'subtitleDelayMilliseconds': subtitleDelayMilliseconds,
    'audioDelayMilliseconds': audioDelayMilliseconds,
    'subtitleFontSize': subtitleFontSize,
    'subtitleColor': subtitleColor,
    'subtitleOutlineColor': subtitleOutlineColor,
    'subtitlePosition': subtitlePosition,
    'backgroundAudio': backgroundAudio,
    'autoPictureInPicture': autoPictureInPicture,
    'cache': cache.toJson(),
  };
}

int? _asInt(dynamic value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse(value?.toString() ?? '');
}

double? _asDouble(dynamic value) {
  if (value is double) return value;
  if (value is num) return value.toDouble();
  return double.tryParse(value?.toString() ?? '');
}

int _seekStep(dynamic value) {
  final parsed = _asInt(value);
  return playbackSeekStepSecondsOptions.contains(parsed) ? parsed! : 10;
}
