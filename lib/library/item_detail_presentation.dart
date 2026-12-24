import 'dart:ui' show Size;

import 'package:flutter/foundation.dart';

import '../core/media_file_size.dart';
import '../core/token_redactor.dart';
import '../models/emby_models.dart';
import '../platform/platform_capabilities.dart';
import '../playback/track_mapper.dart';

bool usesAmbientIPadDetailLayout(
  PlatformCapabilities capabilities,
  Size viewport,
) =>
    capabilities.targetDeviceFamily == 'iPad' &&
    viewport.width > viewport.height &&
    viewport.shortestSide >= 600;

DateTime? estimatedPlaybackEndAt(EmbyItem item, DateTime now) {
  final ticks = item.runTimeTicks;
  if (ticks == null || ticks <= 0) return null;
  final runtime = Duration(microseconds: ticks ~/ 10);
  final remaining = runtime - item.resumePosition;
  return now.add(remaining.isNegative ? Duration.zero : remaining);
}

@immutable
class ItemDetailTechnicalPresentation {
  const ItemDetailTechnicalPresentation({
    this.source,
    this.container,
    this.video,
    this.audio,
    this.bitrate,
    this.subtitle,
  });

  final String? source;
  final String? container;
  final String? video;
  final String? audio;
  final String? bitrate;
  final String? subtitle;

  List<String> get facts => [
    source,
    container,
    video,
    audio,
    bitrate,
    subtitle,
  ].whereType<String>().toList(growable: false);

  bool get isEmpty => facts.isEmpty;
}

ItemDetailTechnicalPresentation technicalPresentationForItem(
  EmbyItem item, {
  String? sourceId,
}) {
  final source = detailMediaSource(item.mediaSources, sourceId: sourceId);
  final fallback = _canUseItemFields(item, source);
  final streams = fallback
      ? _streamsForItem(item, source)
      : source!.mediaStreams;
  final video = _firstStream(streams, 'Video');
  final audio = _selectAudioStream(source, streams);
  final subtitles = const TrackMapper().fromStreams(streams, 'subtitle');
  return ItemDetailTechnicalPresentation(
    source: _displayText(source?.name),
    container: _containerLabel(item, source, fallback),
    video: _videoLabel(video),
    audio: _audioLabel(audio),
    bitrate: _bitrateLabel(
      source?.bitrate ??
          (fallback ? item.bitrate : null) ??
          _streamInt(video, const ['BitRate', 'Bitrate']),
    ),
    subtitle: streams.isEmpty
        ? null
        : subtitles.isEmpty
        ? '无字幕'
        : '字幕 ${subtitles.length} 条',
  );
}

List<PlaybackTrack> subtitleTracksForItem(EmbyItem item) {
  final source = detailMediaSource(item.mediaSources);
  return const TrackMapper().fromStreams(
    _streamsForItem(item, source),
    'subtitle',
  );
}

int? defaultSubtitleStreamIndexForItem(EmbyItem item) {
  final source = detailMediaSource(item.mediaSources);
  final sourceDefault = source?.defaultSubtitleStreamIndex;
  if (sourceDefault != null) return sourceDefault;
  for (final track in subtitleTracksForItem(item)) {
    if (track.isDefault) return track.index;
  }
  return null;
}

PlaybackMediaSource? detailMediaSource(
  List<PlaybackMediaSource> sources, {
  String? sourceId,
}) {
  if (sources.isEmpty) return null;
  if (sourceId != null) {
    final selected = sources
        .where((source) => source.id == sourceId)
        .firstOrNull;
    if (selected != null) return selected;
  }
  for (final source in sources) {
    if (source.supportsDirectPlay ||
        source.supportsDirectStream ||
        source.supportsTranscoding) {
      return source;
    }
  }
  return sources.first;
}

// The top-level fields describe one file, not every version in MediaSources.
bool _canUseItemFields(EmbyItem item, PlaybackMediaSource? source) =>
    item.mediaSources.length <= 1 ||
    (item.path?.isNotEmpty == true && source?.path == item.path) ||
    (source?.id == item.id && source?.path == null);

String? _containerLabel(
  EmbyItem item,
  PlaybackMediaSource? source,
  bool fallback,
) =>
    (_cleanText(source?.container) ??
            (fallback ? _cleanText(item.container) : null))
        ?.toUpperCase();

// A remote source can be a signed URL, including secrets in its path.
String? _displayText(Object? value) {
  final text = _cleanText(value);
  if (text == null || text.contains('://')) return null;
  return TokenRedactor.redact(text);
}

String? _filePath(String? value) {
  final path = _displayText(value);
  if (path == null || path.contains('?')) return null;
  if (RegExp(r'^[a-zA-Z][\w+.-]+:|^[/\\]{2}[^/\\]*@').hasMatch(path)) {
    return null;
  }
  return path;
}

Map<String, String> mediaFileInfoForItem(
  EmbyItem item, {
  String? sourceId,
  String? listPath,
}) {
  final source = detailMediaSource(item.mediaSources, sourceId: sourceId);
  final fallback = _canUseItemFields(item, source);
  final streams = fallback
      ? _streamsForItem(item, source)
      : source!.mediaStreams;
  final path =
      _filePath(source?.path) ??
      (fallback ? _filePath(item.path) ?? _filePath(listPath) : null);
  final fileName = path?.replaceAll(r'\', '/').split('/').last;
  final size = source?.size ?? (fallback ? item.size : null);
  final ticks = source?.runTimeTicks ?? (fallback ? item.runTimeTicks : null);
  final bitrate = source?.bitrate ?? (fallback ? item.bitrate : null);
  final name = _displayText(source?.name);
  final fields = <String, String>{
    if (fileName != null && fileName.isNotEmpty) '文件名': fileName,
    if (name != null && name != fileName && name != path) '媒体版本': name,
    if (path != null && path != fileName) '文件路径': path,
    if (size != null && size > 0) '文件大小': formatMediaFileSize(size),
    '封装格式': ?_containerLabel(item, source, fallback),
    if (ticks != null && ticks > 0)
      '时长': Duration(microseconds: ticks ~/ 10).toString().split('.').first,
    '总码率': ?_bitrateLabel(bitrate),
  };
  for (final stream in streams) {
    final type = _streamType(stream);
    final label = switch (type) {
      'video' => '视频',
      'audio' => '音轨',
      'subtitle' => '字幕',
      _ => null,
    };
    if (label == null) continue;
    final description = _streamDescription(stream, type, source);
    if (description == null) continue;
    fields.update(
      label,
      (previous) => '$previous\n$description',
      ifAbsent: () => description,
    );
  }
  return fields;
}

String? _streamDescription(
  Map<String, dynamic> stream,
  String type,
  PlaybackMediaSource? source,
) {
  final index = _streamInt(stream, const ['Index']);
  final defaultIndex = switch (type) {
    'audio' => source?.defaultAudioStreamIndex,
    'subtitle' => source?.defaultSubtitleStreamIndex,
    _ => null,
  };
  final rate = _streamInt(stream, const ['SampleRate']);
  final fps = num.tryParse(
    '${stream['AverageFrameRate'] ?? stream['RealFrameRate']}',
  );
  final depth = _streamInt(stream, const ['BitDepth']);
  final details = switch (type) {
    'video' => _videoLabel(stream),
    'audio' => _audioLabel(stream),
    _ => _joinFacts([
      _cleanText(stream['Language']),
      _cleanText(stream['Codec'])?.toUpperCase(),
    ]),
  };
  final title =
      _displayText(stream['Title']) ??
      (type == 'subtitle' || details == null
          ? _displayText(stream['DisplayTitle'])
          : null);
  return _joinFacts([
    if (title != details) title,
    details,
    if (type == 'video' && fps != null && fps.isFinite && fps > 0) '$fps fps',
    if (type == 'video' && depth != null && depth > 0) '$depth bit',
    if (type == 'video') _cleanText(stream['VideoRange']),
    if (type == 'audio' && rate != null && rate > 0) '$rate Hz',
    _bitrateLabel(_streamInt(stream, const ['BitRate', 'Bitrate'])),
    if (type != 'video' &&
        (defaultIndex == null
            ? stream['IsDefault'] == true
            : index == defaultIndex))
      '默认',
    if (stream['IsForced'] == true) '强制',
    if (stream['IsExternal'] == true) '外挂',
  ]);
}

List<Map<String, dynamic>> _streamsForItem(
  EmbyItem item,
  PlaybackMediaSource? source,
) => mergeMediaStreams(source?.mediaStreams ?? const [], item.mediaStreams);

Map<String, dynamic>? _selectAudioStream(
  PlaybackMediaSource? source,
  List<Map<String, dynamic>> streams,
) {
  final audio = streams
      .where((stream) => _streamType(stream) == 'audio')
      .toList(growable: false);
  if (audio.isEmpty) return null;
  final defaultIndex = source?.defaultAudioStreamIndex;
  if (defaultIndex != null) {
    for (final stream in audio) {
      if (_streamInt(stream, const ['Index']) == defaultIndex) return stream;
    }
  }
  for (final stream in audio) {
    if (stream['IsDefault'] == true) return stream;
  }
  return audio.first;
}

Map<String, dynamic>? _firstStream(
  List<Map<String, dynamic>> streams,
  String type,
) {
  final expected = type.toLowerCase();
  for (final stream in streams) {
    if (_streamType(stream) == expected) return stream;
  }
  return null;
}

String _streamType(Map<String, dynamic> stream) =>
    _cleanText(stream['Type'])?.toLowerCase() ?? '';

String? _videoLabel(Map<String, dynamic>? stream) {
  if (stream == null) return null;
  final codec = _cleanText(stream['Codec'])?.toUpperCase();
  final width = _streamInt(stream, const ['Width']);
  final height = _streamInt(stream, const ['Height']);
  final resolution = width != null && width > 0 && height != null && height > 0
      ? '$width×$height'
      : null;
  return _joinFacts([codec, resolution]);
}

String? _audioLabel(Map<String, dynamic>? stream) {
  if (stream == null) return null;
  final codec = _cleanText(stream['Codec'])?.toUpperCase();
  final layout = _cleanText(stream['ChannelLayout']);
  final channels = _streamInt(stream, const ['Channels']);
  final channelLabel =
      layout ?? (channels != null && channels > 0 ? '$channels 声道' : null);
  final language = _cleanText(stream['Language']);
  return _joinFacts([codec, channelLabel, language]);
}

String? _bitrateLabel(int? bitrate) {
  if (bitrate == null || bitrate <= 0) return null;
  if (bitrate >= 1000000) {
    final mbps = bitrate / 1000000;
    final value = mbps >= 10
        ? mbps.toStringAsFixed(0)
        : mbps.toStringAsFixed(1);
    return '$value Mbps';
  }
  return '${(bitrate / 1000).round()} kbps';
}

String? _joinFacts(Iterable<String?> values) {
  final facts = values.whereType<String>().toList(growable: false);
  return facts.isEmpty ? null : facts.join(' · ');
}

String? _cleanText(Object? value) {
  if (value is! String) return null;
  final text = value.trim();
  return text.isEmpty ? null : text;
}

int? _streamInt(Map<String, dynamic>? stream, List<String> keys) {
  if (stream == null) return null;
  for (final key in keys) {
    final value = stream[key];
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) {
      final parsed = int.tryParse(value);
      if (parsed != null) return parsed;
    }
  }
  return null;
}
