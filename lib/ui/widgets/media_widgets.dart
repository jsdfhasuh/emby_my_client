import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';

import '../../images/emby_image_cache.dart';
import '../../images/emby_image_request.dart';
import '../../models/emby_models.dart';

class EmbyImage extends StatelessWidget {
  const EmbyImage({
    super.key,
    required this.request,
    this.fit = BoxFit.cover,
    this.icon = Icons.movie_outlined,
    this.alignment = Alignment.center,
    this.fadeInDuration = const Duration(milliseconds: 180),
    this.showFullArtwork = false,
    this.preserveDecodeAspectRatio = false,
  });

  final EmbyImageRequest? request;
  final BoxFit fit;
  final IconData icon;
  final Alignment alignment;
  final Duration fadeInDuration;
  final bool showFullArtwork;
  final bool preserveDecodeAspectRatio;

  @override
  Widget build(BuildContext context) {
    final placeholder = ColoredBox(
      color: const Color(0xFF202629),
      child: Center(
        child: Icon(icon, color: const Color(0xFF70797D), size: 32),
      ),
    );
    final imageRequest = request;
    if (imageRequest == null) return placeholder;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = constraints.maxWidth.isFinite
            ? (constraints.maxWidth * dpr).round()
            : imageRequest.decodeWidth;
        final maxHeight = constraints.maxHeight.isFinite
            ? (constraints.maxHeight * dpr).round()
            : imageRequest.decodeHeight;
        return CachedNetworkImage(
          imageUrl: imageRequest.uri.toString(),
          httpHeaders: imageRequest.headers,
          cacheKey: imageRequest.cacheKey,
          cacheManager: embyImageCacheManager,
          errorListener: imageRequest.errorListener,
          memCacheWidth: maxWidth.clamp(64, imageRequest.decodeWidth),
          // A single decode dimension keeps the intrinsic image ratio.
          memCacheHeight: preserveDecodeAspectRatio
              ? null
              : maxHeight.clamp(64, imageRequest.decodeHeight),
          fit: fit,
          alignment: alignment,
          fadeInDuration: fadeInDuration,
          imageBuilder: showFullArtwork
              ? (context, provider) => Stack(
                  fit: StackFit.expand,
                  children: [
                    Image(
                      image: provider,
                      fit: BoxFit.cover,
                      color: const Color(0x99000000),
                      colorBlendMode: BlendMode.srcATop,
                    ),
                    Image(image: provider, fit: BoxFit.contain),
                  ],
                )
              : null,
          placeholder: (_, _) => placeholder,
          errorWidget: (_, _, _) => Tooltip(
            message: '图片未缓存或暂不可用',
            child: Stack(
              fit: StackFit.expand,
              children: [
                placeholder,
                const Align(
                  alignment: Alignment.bottomCenter,
                  child: Padding(
                    padding: EdgeInsets.all(4),
                    child: Text(
                      '图片暂不可用',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 10, color: Color(0xFFADB5B7)),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class DetailHeroArtwork extends StatelessWidget {
  const DetailHeroArtwork({
    super.key,
    required this.backdrop,
    required this.primary,
  });

  final EmbyImageRequest? backdrop;
  final EmbyImageRequest? primary;

  @override
  Widget build(BuildContext context) {
    final foreground = backdrop ?? primary;
    return Stack(
      key: const ValueKey('item-detail-hero'),
      fit: StackFit.expand,
      children: [
        if (foreground != null)
          ColorFiltered(
            key: const ValueKey('item-detail-backdrop-underlay'),
            colorFilter: const ColorFilter.mode(
              Color(0x99000000),
              BlendMode.darken,
            ),
            child: EmbyImage(request: foreground),
          )
        else
          const ColoredBox(
            key: ValueKey('item-detail-backdrop-underlay'),
            color: Color(0xFF202629),
          ),
        if (backdrop != null)
          EmbyImage(
            key: const ValueKey('item-detail-backdrop-foreground'),
            request: backdrop,
            fit: BoxFit.contain,
          )
        else if (primary != null)
          EmbyImage(
            key: const ValueKey('item-detail-primary-fallback'),
            request: primary,
            fit: BoxFit.contain,
          )
        else
          const Center(
            key: ValueKey('item-detail-primary-fallback'),
            child: Icon(
              Icons.movie_outlined,
              color: Color(0xFF70797D),
              size: 42,
            ),
          ),
      ],
    );
  }
}

class MediaPosterCard extends StatelessWidget {
  const MediaPosterCard({
    super.key,
    required this.item,
    required this.imageRequest,
    required this.onTap,
    this.onLongPress,
    this.confirmedPartCount,
    this.showProgress = true,
    this.width = 132,
  });

  final EmbyItem item;
  final EmbyImageRequest? imageRequest;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final int? confirmedPartCount;
  final bool showProgress;
  final double width;

  static double minimumMetadataHeight(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    const lineHeight = 1.2;
    final titleHeight = scaler.scale(13) * lineHeight * 2;
    final subtitleHeight = scaler.scale(11) * lineHeight;
    return 8 + titleHeight + 2 + subtitleHeight + 12;
  }

  @override
  Widget build(BuildContext context) {
    final primaryRatio = item.primaryImageAspectRatio;
    final showFullArtwork =
        imageRequest?.uri.pathSegments.lastOrNull?.toLowerCase() == 'primary' &&
        primaryRatio != null &&
        primaryRatio.isFinite &&
        primaryRatio >= 1.15;
    return SizedBox(
      width: width,
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        borderRadius: BorderRadius.circular(6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AspectRatio(
              aspectRatio: 2 / 3,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    EmbyImage(
                      request: imageRequest,
                      showFullArtwork: showFullArtwork,
                      icon: item.isFolder
                          ? Icons.folder_outlined
                          : Icons.movie_outlined,
                    ),
                    if (item.userData.isPlayed)
                      const Positioned(top: 7, right: 7, child: _PlayedBadge())
                    else if (item.userData.unplayedItemCount > 0)
                      Positioned(
                        top: 7,
                        right: 7,
                        child: _UnplayedBadge(
                          count: item.userData.unplayedItemCount,
                        ),
                      ),
                    if (item.userData.isFavorite)
                      const Positioned(
                        top: 7,
                        left: 7,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: Color(0xDD9A3D46),
                            shape: BoxShape.circle,
                          ),
                          child: Padding(
                            padding: EdgeInsets.all(4),
                            child: Icon(Icons.favorite, size: 14),
                          ),
                        ),
                      ),
                    MediaCardMarkers(
                      item: item,
                      confirmedPartCount: confirmedPartCount,
                    ),
                    if (showProgress && item.progress > 0 && item.progress < 1)
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 0,
                        child: LinearProgressIndicator(
                          value: item.progress,
                          minHeight: 4,
                          backgroundColor: Colors.black54,
                        ),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              item.name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 13,
                height: 1.2,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              item.subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 11,
                height: 1.2,
                color: Color(0xFF9DA6A9),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class MediaLandscapeCard extends StatelessWidget {
  const MediaLandscapeCard({
    super.key,
    required this.item,
    required this.imageRequest,
    required this.onTap,
    this.onPlay,
    this.onLongPress,
    this.confirmedPartCount,
    this.subtitleOverride,
    this.showProgress = true,
    this.width = 280,
  });

  final EmbyItem item;
  final EmbyImageRequest? imageRequest;
  final VoidCallback onTap;
  final VoidCallback? onPlay;
  final VoidCallback? onLongPress;
  final int? confirmedPartCount;
  final String? subtitleOverride;
  final bool showProgress;
  final double width;

  static double minimumMetadataHeight(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    const lineHeight = 1.2;
    final titleHeight = scaler.scale(13) * lineHeight;
    final subtitleHeight = scaler.scale(11) * lineHeight;
    return 7 + titleHeight + 2 + subtitleHeight + 8;
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: width,
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        borderRadius: BorderRadius.circular(6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AspectRatio(
              aspectRatio: 16 / 9,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    EmbyImage(
                      request: imageRequest,
                      icon: item.isFolder
                          ? Icons.folder_outlined
                          : Icons.live_tv_outlined,
                    ),
                    if (item.userData.isPlayed)
                      const Positioned(top: 7, right: 7, child: _PlayedBadge())
                    else if (item.userData.unplayedItemCount > 0)
                      Positioned(
                        top: 7,
                        right: 7,
                        child: _UnplayedBadge(
                          count: item.userData.unplayedItemCount,
                        ),
                      ),
                    if (item.userData.isFavorite)
                      const Positioned(
                        top: 7,
                        left: 7,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: Color(0xDD9A3D46),
                            shape: BoxShape.circle,
                          ),
                          child: Padding(
                            padding: EdgeInsets.all(4),
                            child: Icon(Icons.favorite, size: 14),
                          ),
                        ),
                      ),
                    if (onPlay != null)
                      Positioned(
                        right: 8,
                        bottom: 8,
                        child: Material(
                          color: const Color(0xC7000000),
                          shape: const CircleBorder(),
                          child: IconButton(
                            tooltip: '播放',
                            onPressed: onPlay,
                            constraints: const BoxConstraints.tightFor(
                              width: 40,
                              height: 40,
                            ),
                            padding: EdgeInsets.zero,
                            icon: const Icon(
                              Icons.play_arrow_rounded,
                              size: 26,
                            ),
                          ),
                        ),
                      ),
                    MediaCardMarkers(
                      item: item,
                      confirmedPartCount: confirmedPartCount,
                      endInset: onPlay == null ? 7 : 54,
                    ),
                    if (showProgress && item.progress > 0 && item.progress < 1)
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 0,
                        child: LinearProgressIndicator(
                          value: item.progress,
                          minHeight: 4,
                          backgroundColor: Colors.black54,
                        ),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 7),
            Text(
              item.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 13,
                height: 1.2,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              subtitleOverride ?? item.subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 11,
                height: 1.2,
                color: Color(0xFF9DA6A9),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PlayedBadge extends StatelessWidget {
  const _PlayedBadge();

  @override
  Widget build(BuildContext context) {
    return const DecoratedBox(
      decoration: BoxDecoration(
        color: Color(0xDD55B948),
        shape: BoxShape.circle,
      ),
      child: Padding(
        padding: EdgeInsets.all(4),
        child: Icon(Icons.check, size: 14),
      ),
    );
  }
}

class _UnplayedBadge extends StatelessWidget {
  const _UnplayedBadge({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: const Color(0xEE46AE54),
        borderRadius: BorderRadius.circular(10),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 20, minHeight: 20),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
          child: Center(
            child: Text(
              count > 99 ? '99+' : '$count',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 10,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class MediaCardMarkers extends StatelessWidget {
  const MediaCardMarkers({
    super.key,
    required this.item,
    this.confirmedPartCount,
    this.endInset = 7,
    this.bottomInset,
  });
  final EmbyItem item;
  final int? confirmedPartCount;
  final double endInset;
  final double? bottomInset;

  @override
  Widget build(BuildContext context) {
    final count = confirmedPartCount ?? 0;
    if (!item.isStrm && !item.hasAdditionalParts && count < 2) {
      return const SizedBox.shrink();
    }
    return Positioned(
      left: 7,
      right: endInset,
      bottom: bottomInset ?? (item.progress > 0 && item.progress < 1 ? 9 : 7),
      child: Align(
        alignment: Alignment.centerLeft,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 4,
            children: [
              if (item.isStrm) _badge('STRM'),
              if (count > 1 || item.hasAdditionalParts)
                _badge(count > 1 ? '$count Part' : '多段'),
            ],
          ),
        ),
      ),
    );
  }

  Widget _badge(String label) => DecoratedBox(
    decoration: const BoxDecoration(
      color: Color(0xD9000000),
      borderRadius: BorderRadius.all(Radius.circular(3)),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
      child: Text(
        label,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 9,
          fontWeight: FontWeight.w700,
        ),
      ),
    ),
  );
}

class MediaGrid extends StatelessWidget {
  const MediaGrid({
    super.key,
    required this.items,
    required this.imageRequestFor,
    required this.onTap,
    this.padding = const EdgeInsets.all(16),
    this.shrinkWrap = false,
    this.physics,
  });

  final List<EmbyItem> items;
  final EmbyImageRequest? Function(EmbyItem item) imageRequestFor;
  final ValueChanged<EmbyItem> onTap;
  final EdgeInsets padding;
  final bool shrinkWrap;
  final ScrollPhysics? physics;

  @override
  Widget build(BuildContext context) {
    return GridView.builder(
      padding: padding,
      shrinkWrap: shrinkWrap,
      physics: physics,
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 180,
        childAspectRatio: 0.52,
        crossAxisSpacing: 12,
        mainAxisSpacing: 18,
      ),
      itemCount: items.length,
      itemBuilder: (context, index) {
        final item = items[index];
        return MediaPosterCard(
          item: item,
          width: double.infinity,
          imageRequest: imageRequestFor(item),
          onTap: () => onTap(item),
        );
      },
    );
  }
}

class EmptyState extends StatelessWidget {
  const EmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.message,
  });

  final IconData icon;
  final String title;
  final String? message;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 42, color: const Color(0xFF778084)),
            const SizedBox(height: 14),
            Text(
              title,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            if (message != null) ...[
              const SizedBox(height: 7),
              Text(
                message!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Color(0xFF9DA6A9)),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class ErrorState extends StatelessWidget {
  const ErrorState({super.key, required this.error, required this.onRetry});

  final Object error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.cloud_off_outlined,
              size: 42,
              color: Color(0xFFE2A93B),
            ),
            const SizedBox(height: 14),
            const Text(
              '加载失败，请重试',
              textAlign: TextAlign.center,
              style: TextStyle(color: Color(0xFFC8CECF)),
            ),
            const SizedBox(height: 18),
            OutlinedButton.icon(
              onPressed: onRetry,
              icon: const Icon(Icons.refresh),
              label: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }
}
