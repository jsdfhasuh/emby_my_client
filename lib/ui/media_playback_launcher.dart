import 'package:flutter/material.dart';

import '../data/emby_api.dart';
import '../downloads/download_service.dart';
import '../models/emby_models.dart';
import '../playback/multipart_media.dart';
import '../playback/playback_queue.dart';
import 'offline_playback_entry.dart';
import 'player_screen.dart';
import 'widgets/multipart_options.dart';

Future<PlaybackQueue> episodePlaybackQueue(EmbyApi api, EmbyItem item) async {
  final series = item.seriesId;
  if (item.type != 'Episode' || series == null || api.browseState.offline) {
    return PlaybackQueue.single(api, item);
  }
  try {
    final seasons = await api.getSeasons(series);
    final season = seasons
        .where(
          (value) =>
              value.id == item.parentId ||
              (item.parentIndexNumber != null &&
                  value.indexNumber == item.parentIndexNumber),
        )
        .firstOrNull;
    final episodes = await api.getEpisodes(series, seasonId: season?.id);
    if (!episodes.any((episode) => episode.id == item.id)) {
      return PlaybackQueue.single(api, item);
    }
    return PlaybackQueue(
      api: api,
      initialItems: episodes,
      seriesId: series,
      seasons: seasons,
      currentSeasonId: season?.id,
    );
  } on EmbyApiException {
    return PlaybackQueue.single(api, item);
  }
}

Future<void> openMediaPlayback(
  BuildContext context, {
  required EmbyApi api,
  required EmbyItem item,
  DownloadService? downloads,
  PlaybackQueue? queue,
  MultipartMedia? media,
  MultipartSelection? initialMultipart,
  bool hasDetails = false,
  Duration? start,
  String? mediaSourceId,
  int? audioIndex,
  int? subtitleIndex,
  Future<void> Function()? beforeOpen,
}) async {
  if (!api.isSessionActive) return;
  if (api.browseState.offline || api.browseState.authenticationRequired) {
    if (beforeOpen != null) return;
    await openCachedPlayback(
      context,
      api: api,
      downloads: downloads,
      item: item,
    );
    return;
  }
  var discovered =
      media ?? await api.findMultipartMedia(item, hasDetails: hasDetails);
  if (!discovered.isMultipart && item.resumePosition > Duration.zero) {
    final rootId = await api.multipartHistory.rootForPart(item.id);
    if (rootId != null && rootId != item.id) {
      try {
        final root = await api.getItem(rootId);
        final candidate = await api.findMultipartMedia(root, hasDetails: true);
        if (candidate.parts.any((file) => file.id == item.id)) {
          discovered = candidate;
        }
      } on EmbyApiException {
        // The previous relationship could have changed.
      }
    }
  }
  if (!context.mounted || !api.isSessionActive) return;
  if (api.browseState.authenticationRequired || api.browseState.offline) {
    if (beforeOpen != null) return;
    await openCachedPlayback(
      context,
      api: api,
      downloads: downloads,
      item: item,
    );
    return;
  }
  MultipartPlaybackChoice? choice;
  if (discovered.isMultipart) {
    final resume = await _multipartResume(api, discovered);
    if (!context.mounted || !api.isSessionActive) return;
    choice = await showMultipartOptions(
      context,
      media: discovered,
      initial: initialMultipart,
      resume: resume,
      retry: () => api.findMultipartMedia(discovered.root, refresh: true),
    );
    if (choice == null || !context.mounted || !api.isSessionActive) return;
  } else if (start == null &&
      mediaSourceId == null &&
      audioIndex == null &&
      beforeOpen == null) {
    final cached = await openCachedPlayback(
      context,
      api: api,
      downloads: downloads,
      item: item,
      onlineQueue: queue,
    );
    if (cached || !context.mounted || !api.isSessionActive) return;
  }
  final root = choice?.selection.media.root ?? discovered.root;
  final outer = queue ?? await episodePlaybackQueue(api, root);
  if (!context.mounted || !api.isSessionActive) return;
  await beforeOpen?.call();
  if (!context.mounted || !api.isSessionActive) return;
  await Navigator.of(context).push(
    MaterialPageRoute(
      builder: (_) => PlayerScreen(
        api: api,
        item: root,
        queue: outer,
        multipart: choice?.selection,
        initialPosition: choice?.start ?? start,
        initialMediaSourceId: choice == null ? mediaSourceId : choice.sourceId,
        initialAudioStreamIndex: choice == null
            ? audioIndex
            : choice.audioIndex,
        initialSubtitleStreamIndex: choice == null
            ? subtitleIndex
            : choice.subtitleIndex,
      ),
    ),
  );
}

Future<MultipartPlaybackChoice?> _multipartResume(
  EmbyApi api,
  MultipartMedia media,
) async {
  final last = await api.multipartHistory.get(media.root.id);
  final selection = last?.resolve(media);
  if (selection == null || last == null) return null;
  final allowed = media.sourcesFor(selection.current);
  MultipartPlaybackChoice? verifiedChoice(
    Duration? position,
    EmbyItem detail, {
    required bool local,
  }) {
    if (position == null || position <= Duration.zero || !detail.canPlay) {
      return null;
    }
    final variants = allowed.filter(detail.mediaSources);
    final source = variants
        .where((entry) => entry.id == last.sourceId)
        .firstOrNull;
    if (last.sourceId != null && source == null) return null;
    final duration = allowed.durationOf(source ?? variants.firstOrNull);
    if (duration <= Duration.zero || position >= duration) return null;
    return MultipartPlaybackChoice(
      selection,
      sourceId: last.sourceId,
      start: position,
      localResume: local,
    );
  }

  try {
    final server = await api.getMultipartUserData(media);
    final reported = server[selection.current.id];
    final current =
        reported == null ||
            (last.sourceId != null && reported.mediaSources.isEmpty)
        ? await api.getItem(selection.current.id)
        : reported;
    if (current.id != selection.current.id ||
        !current.canPlay ||
        (last.sourceId != null &&
            !allowed
                .filter(current.mediaSources)
                .any((source) => source.id == last.sourceId))) {
      await api.multipartHistory.remove(media.root.id);
      return null;
    }
    final userData = current.userData;
    final date = userData.lastPlayedDate;
    final position = current.resumePosition;
    final local = verifiedChoice(last.localPosition, current, local: true);
    // A shared marker or a newer position for another file cannot be applied
    // to the physical time axis recorded by this selection.
    final uncertain =
        date == null ||
        position <= Duration.zero ||
        userData.isPlayed ||
        server.length != media.parts.length ||
        server.values.any(
          (other) =>
              other.id != current.id &&
              (other.resumePosition > Duration.zero &&
                  (other.userData.lastPlayedDate == null ||
                      !other.userData.lastPlayedDate!.isBefore(date))),
        );
    final lastLocalUpdate = last.lastLocalUpdate;
    if (uncertain ||
        (local != null &&
            lastLocalUpdate != null &&
            !date.isAfter(lastLocalUpdate))) {
      return local;
    }
    return verifiedChoice(position, current, local: false) ?? local;
  } on EmbyApiException catch (error) {
    if (error.statusCode == 404 || error.isAuthenticationFailure) {
      await api.multipartHistory.remove(media.root.id);
      return null;
    }
    return verifiedChoice(last.localPosition, selection.current, local: true);
  }
}
