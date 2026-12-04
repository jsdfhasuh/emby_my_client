import '../data/emby_api.dart';
import '../models/emby_models.dart';
import '../playback/multipart_media.dart';

class MultipartPlaybackChoice {
  const MultipartPlaybackChoice(
    this.selection, {
    this.sourceId,
    this.audioIndex,
    this.subtitleIndex,
    this.start = Duration.zero,
    this.localResume = false,
  });

  final MultipartSelection selection;
  final String? sourceId;
  final int? audioIndex;
  final int? subtitleIndex;
  final Duration start;
  final bool localResume;
}

typedef MultipartStatusLoader =
    Future<MultipartOptionsData?> Function(
      MultipartMedia media,
      bool Function() isCurrent,
    );

enum _MultipartWatchStatus { independent, shared, unknown, unavailable }

class MultipartOptionsData {
  MultipartOptionsData._(this.media, this._items, this._status, this.resume);

  final MultipartMedia media;
  final Map<String, EmbyItem>? _items;
  final _MultipartWatchStatus _status;
  final MultipartPlaybackChoice? resume;

  String? get message => switch (_status) {
    _MultipartWatchStatus.independent => null,
    _MultipartWatchStatus.shared => '当前服务器未按分段独立区分观看状态',
    _MultipartWatchStatus.unknown => '暂无法确认各段独立观看状态',
    _MultipartWatchStatus.unavailable => '暂无法获取观看状态',
  };

  String? labelFor(EmbyItem file) {
    final current = _items?[file.id];
    if (_status == _MultipartWatchStatus.independent && current != null) {
      final played = current.userData.playedState;
      if (played == true) return '已播放';
      if (played == null) return '状态未知';
      final sources = media.sourcesFor(file);
      final variants = sources.filter(current.mediaSources);
      final discovered = sources.filter(file.mediaSources);
      // UserData does not identify a version. The position must be valid on
      // every verified version before it can be attributed to this file.
      final durations = [
        for (final source in [...discovered, ...variants])
          sources.durationOf(source),
        if (discovered.isEmpty && variants.isEmpty) sources.durationOf(null),
      ];
      final position = current.resumePosition;
      if (position > Duration.zero &&
          durations.every((duration) => position < duration)) {
        return '观看中 · ${multipartDurationLabel(position)}';
      }
      return '未播放';
    }
    final local = resume;
    if (local != null &&
        local.localResume &&
        local.selection.current.id == file.id) {
      return '本机续播 · ${multipartDurationLabel(local.start)}';
    }
    return null;
  }

  static _MultipartWatchStatus _classify(
    MultipartMedia media,
    Map<String, EmbyItem>? items,
  ) {
    if (items == null) return _MultipartWatchStatus.unavailable;
    if (media.hasIndependentUserData(items)) {
      return _MultipartWatchStatus.independent;
    }
    if (media.incomplete || media.parts.length < 2) {
      return _MultipartWatchStatus.unknown;
    }
    final verified = <EmbyItem>[];
    for (final file in media.parts) {
      final item = items[file.id];
      if (item == null || item.id != file.id || !item.canPlay) {
        return _MultipartWatchStatus.unknown;
      }
      verified.add(item);
    }
    final updates = <(DateTime, int)>{};
    for (final item in verified) {
      final data = item.userData;
      final date = data.lastPlayedDate;
      final position = data.playbackPositionTicks;
      if (date != null &&
          position > 0 &&
          !updates.add((date.toUtc(), position))) {
        return _MultipartWatchStatus.shared;
      }
    }
    return _MultipartWatchStatus.unknown;
  }
}

String multipartDurationLabel(Duration duration) {
  if (duration <= Duration.zero) return '时长未知';
  final minutes = duration.inMinutes % 60;
  final seconds = (duration.inSeconds % 60).toString().padLeft(2, '0');
  return duration.inHours == 0
      ? '$minutes:$seconds'
      : '${duration.inHours}:${minutes.toString().padLeft(2, '0')}:$seconds';
}

Future<MultipartOptionsData?> loadMultipartOptionsData(
  EmbyApi api,
  MultipartMedia media, {
  required bool Function() isCurrent,
}) async {
  bool valid() => isCurrent() && api.isSessionActive;

  Map<String, EmbyItem>? items;
  EmbyApiException? failure;
  if (valid() &&
      !api.browseState.offline &&
      !api.browseState.authenticationRequired) {
    try {
      items = await api.getMultipartUserData(media);
    } on EmbyApiException catch (error) {
      failure = error;
    }
  }
  if (!valid()) return null;
  final status = MultipartOptionsData._classify(media, items);
  final resume = !api.browseState.authenticationRequired
      ? await _multipartResume(api, media, items, status, failure, valid)
      : null;
  return valid() ? MultipartOptionsData._(media, items, status, resume) : null;
}

Future<MultipartPlaybackChoice?> _multipartResume(
  EmbyApi api,
  MultipartMedia media,
  Map<String, EmbyItem>? server,
  _MultipartWatchStatus status,
  EmbyApiException? queryFailure,
  bool Function() isCurrent,
) async {
  final last = await api.multipartHistory.get(media.root.id);
  final selection = last?.resolve(media);
  if (selection == null || last == null || !isCurrent()) return null;
  final file = selection.current;
  final allowed = media.sourcesFor(file);
  final discovered = allowed.filter(file.mediaSources);
  final version = last.sourceId;

  MultipartPlaybackChoice? verifiedChoice(
    Duration? position,
    EmbyItem detail, {
    required bool local,
  }) {
    if (position == null || position <= Duration.zero || !detail.canPlay) {
      return null;
    }
    final variants = allowed.filter(detail.mediaSources);
    final source = variants.where((entry) => entry.id == version).firstOrNull;
    if (version != null && source == null) return null;
    final knownSource = discovered
        .where((entry) => entry.id == version)
        .firstOrNull;
    final knownDuration = allowed.durationOf(
      knownSource ?? discovered.firstOrNull,
    );
    final duration = allowed.durationOf(source ?? variants.firstOrNull);
    if (position >= duration ||
        (knownDuration > Duration.zero && position >= knownDuration)) {
      return null;
    }
    return MultipartPlaybackChoice(
      selection,
      sourceId: version,
      start: position,
      localResume: local,
    );
  }

  if (version != null &&
      discovered.isNotEmpty &&
      discovered.every((source) => source.id != version)) {
    return null;
  }
  if (server == null) {
    return queryFailure?.statusCode == 404 ||
            queryFailure?.isAuthenticationFailure == true
        ? null
        : verifiedChoice(last.localPosition, file, local: true);
  }
  try {
    final reported = server[file.id];
    final detail =
        reported == null || (version != null && reported.mediaSources.isEmpty)
        ? await api.getItem(file.id)
        : reported;
    if (!isCurrent() ||
        api.browseState.authenticationRequired ||
        detail.id != file.id) {
      return null;
    }
    final data = detail.userData;
    if (status == _MultipartWatchStatus.independent &&
        data.playedState == true) {
      return null;
    }
    final local = verifiedChoice(last.localPosition, detail, local: true);
    final date = data.lastPlayedDate;
    if (status != _MultipartWatchStatus.independent ||
        date == null ||
        (local != null &&
            last.lastLocalUpdate != null &&
            !date.isAfter(last.lastLocalUpdate!)) ||
        server.values.any(
          (other) =>
              other.id != detail.id &&
              other.resumePosition > Duration.zero &&
              (other.userData.lastPlayedDate == null ||
                  !other.userData.lastPlayedDate!.isBefore(date)),
        )) {
      return local;
    }
    return verifiedChoice(detail.resumePosition, detail, local: false) ?? local;
  } on EmbyApiException catch (error) {
    if (error.statusCode == 404 ||
        error.isAuthenticationFailure ||
        !isCurrent()) {
      return null;
    }
    return verifiedChoice(last.localPosition, file, local: true);
  }
}
