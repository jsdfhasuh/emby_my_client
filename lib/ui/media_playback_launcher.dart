import 'package:flutter/material.dart';

import '../data/emby_api.dart';
import '../downloads/download_service.dart';
import '../models/emby_models.dart';
import '../playback/multipart_media.dart';
import '../playback/playback_queue.dart';
import 'multipart_playback_options_data.dart';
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
  MultipartStatusLoader? loadMultipartStatus,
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
    choice = await showMultipartOptions(
      context,
      media: discovered,
      initial: initialMultipart,
      loadStatus:
          loadMultipartStatus ??
          (media, isCurrent) => loadMultipartOptionsData(
            api,
            media,
            isCurrent: () => context.mounted && isCurrent(),
          ),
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
  final root = choice?.selection.media.root ?? discovered.root;
  final outer = queue ?? await episodePlaybackQueue(api, root);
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
  await beforeOpen?.call();
  if (!context.mounted ||
      !api.isSessionActive ||
      api.browseState.authenticationRequired ||
      api.browseState.offline) {
    return;
  }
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
