import 'package:flutter/material.dart';

import '../../images/emby_image_request.dart';
import '../../models/emby_models.dart';
import '../../library/library_watch_status.dart';
import 'library_watch_status_badge.dart';
import 'media_widgets.dart';

class LibraryDirectoryEntryCard extends StatelessWidget {
  const LibraryDirectoryEntryCard({
    super.key,
    required this.item,
    required this.imageRequest,
    required this.onTap,
    this.onLongPress,
    this.confirmedPartCount,
    this.folderRemaining,
  });

  final EmbyItem item;
  final EmbyImageRequest? imageRequest;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final int? confirmedPartCount;
  final int? folderRemaining;

  IconData get icon => switch (item.type) {
    'Folder' || 'CollectionFolder' => Icons.folder_outlined,
    'PhotoAlbum' => Icons.photo_album_outlined,
    'Photo' => Icons.image_outlined,
    'Movie' => Icons.movie_outlined,
    'Series' => Icons.tv_outlined,
    'Episode' => Icons.play_circle_outline,
    'Video' => Icons.videocam_outlined,
    _ => Icons.insert_drive_file_outlined,
  };

  String get subtitle => switch (item.type) {
    'Folder' || 'CollectionFolder' => '目录',
    'PhotoAlbum' => '相册',
    'Photo' => '图片',
    'Movie' => item.productionYear?.toString() ?? '电影',
    'Series' when item.userData.unplayedItemCount > 0 =>
      '${item.userData.unplayedItemCount} 集未播放',
    'Series' => item.productionYear?.toString() ?? '剧集',
    'Episode' => _episodeLabel(item),
    'Video' => item.productionYear?.toString() ?? '视频',
    _ => '媒体',
  };

  @override
  Widget build(BuildContext context) {
    final request = imageRequest;
    final status = LibraryWatchStatus.isDirectory(item)
        ? LibraryWatchStatus.forDirectory(item, remaining: folderRemaining)
        : LibraryWatchStatus.forItem(item);
    final action = item.isFolder
        ? '打开目录'
        : item.isPhoto
        ? '查看图片'
        : '查看媒体';
    return Semantics(
      button: true,
      label: '$action：${item.name}${status == null ? '' : '，${status.label}'}',
      child: Card(
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          onLongPress: onLongPress,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (request != null) ...[
                ColorFiltered(
                  key: const ValueKey('library-directory-image-underlay'),
                  colorFilter: const ColorFilter.mode(
                    Color(0x99000000),
                    BlendMode.darken,
                  ),
                  child: EmbyImage(request: request, fit: BoxFit.cover),
                ),
                EmbyImage(
                  key: const ValueKey('library-directory-image-foreground'),
                  request: request,
                  fit: BoxFit.contain,
                  icon: icon,
                ),
              ] else
                ColoredBox(
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  child: Icon(icon, size: 42),
                ),
              const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.center,
                    end: Alignment.bottomCenter,
                    colors: [Color(0x00000000), Color(0xE6000000)],
                  ),
                ),
              ),
              LibraryWatchStatusOverlay(
                status: status,
                isFavorite: item.userData.isFavorite,
              ),
              MediaCardMarkers(
                item: item,
                confirmedPartCount: confirmedPartCount,
                bottomInset: 60,
              ),
              LibraryEntryCardCaption(
                title: item.name,
                subtitle: subtitle,
                icon: icon,
                hasTopBadge: status != null || item.userData.isFavorite,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

String _episodeLabel(EmbyItem item) {
  final season = item.parentIndexNumber;
  final episode = item.indexNumber;
  if (season == null || episode == null) return '单集';
  return 'S${season.toString().padLeft(2, '0')}'
      'E${episode.toString().padLeft(2, '0')}';
}
