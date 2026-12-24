import 'package:flutter/material.dart';

import '../data/emby_api.dart';
import '../downloads/download_service.dart';
import '../models/emby_models.dart';
import '../playback/multipart_media.dart';
import 'item_detail_screen.dart';
import 'media_file_info_sheet.dart';
import 'media_playback_launcher.dart';

enum _Action { play, details, fileInfo, watched, favorite, series, download }

Future<void> showMediaQuickActions(
  BuildContext context, {
  required EmbyApi api,
  required EmbyItem item,
  DownloadService? downloads,
  Future<void> Function()? onPlay,
  Future<void> Function()? onDetails,
  Future<void> Function()? refresh,
}) async {
  final hasParts =
      hasMultipartDiscoveryHint(item) ||
      api.knownMultipart(item.id)?.isMultipart == true;
  final action = await showModalBottomSheet<_Action>(
    context: context,
    showDragHandle: true,
    builder: (context) {
      Widget row(
        _Action action,
        IconData icon,
        String title, {
        String? hint,
        bool enabled = true,
      }) => ListTile(
        leading: Icon(icon),
        title: Text(title),
        subtitle: hint == null ? null : Text(hint),
        enabled: enabled,
        onTap: enabled ? () => Navigator.pop(context, action) : null,
      );
      return SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            row(_Action.play, Icons.play_arrow, '立即播放'),
            if (onDetails != null)
              row(_Action.details, Icons.info_outline, '查看详情'),
            row(_Action.fileInfo, Icons.description_outlined, '媒体文件信息'),
            row(
              _Action.watched,
              Icons.check_circle_outline,
              item.userData.isPlayed ? '标记为未观看' : '标记为已观看',
              enabled: !api.browseState.offline,
            ),
            row(
              _Action.favorite,
              Icons.favorite_outline,
              item.userData.isFavorite ? '取消收藏' : '收藏',
              enabled: !api.browseState.offline,
            ),
            if (item.type == 'Episode' && item.seriesId != null)
              row(_Action.series, Icons.tv, '前往所属剧集'),
            if (downloads != null)
              row(
                _Action.download,
                Icons.download_outlined,
                '加入离线下载',
                enabled: !hasParts && !api.browseState.offline,
                hint: hasParts ? '暂不支持分段媒体整组下载' : null,
              ),
          ],
        ),
      );
    },
  );
  if (!context.mounted || action == null || !api.isSessionActive) return;
  try {
    switch (action) {
      case _Action.play:
        if (onPlay != null) {
          await onPlay();
          return;
        }
        await openMediaPlayback(
          context,
          api: api,
          item: item,
          downloads: downloads,
        );
      case _Action.details:
        await onDetails?.call();
      case _Action.fileInfo:
        await showMediaFileInfo(context, api: api, item: item);
        return;
      case _Action.watched:
        await api.userData.setPlayed(item.id, played: !item.userData.isPlayed);
        await api.multipartHistory.remove(
          api.knownMultipart(item.id)?.root.id ?? item.id,
        );
      case _Action.favorite:
        await api.userData.setFavorite(
          item.id,
          favorite: !item.userData.isFavorite,
        );
      case _Action.series:
        await openParentSeries(
          context,
          api: api,
          item: item,
          downloads: downloads,
        );
      case _Action.download:
        await downloads?.enqueue(item);
    }
    if (context.mounted) await refresh?.call();
  } on EmbyApiException catch (error) {
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(error.message)));
    }
  }
}

Future<void> openParentSeries(
  BuildContext context, {
  required EmbyApi api,
  required EmbyItem item,
  DownloadService? downloads,
}) async {
  final seriesId = item.seriesId;
  if (seriesId == null) return;
  final series = await api.getItem(seriesId);
  if (!context.mounted || !series.isSeries) return;
  await Navigator.of(context).push(
    MaterialPageRoute(
      builder: (_) =>
          ItemDetailScreen(api: api, initialItem: series, downloads: downloads),
    ),
  );
}
