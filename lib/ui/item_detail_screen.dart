import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../core/diagnostic_log.dart';
import '../data/emby_api.dart';
import '../data/browse_refresh_binding.dart';
import '../downloads/download_models.dart';
import '../downloads/download_service.dart';
import '../images/emby_image_request.dart';
import '../library/item_detail_presentation.dart';
import '../library/library_navigation_context.dart';
import '../models/emby_models.dart';
import '../platform/platform_capabilities.dart';
import '../playback/playback_queue.dart';
import '../playback/multipart_media.dart';
import '../playback/track_mapper.dart';
import '../realtime/realtime_refresh_binding.dart';
import 'home_shell_navigation.dart';
import 'person_detail_screen.dart';
import 'player_screen.dart';
import 'media_file_info_sheet.dart';
import 'media_playback_launcher.dart';
import 'media_quick_actions.dart';
import 'multipart_playback_options_data.dart';
import 'widgets/offline_browse_banner.dart';
import 'widgets/media_widgets.dart';
import 'widgets/media_skeleton.dart';
import 'widgets/person_widgets.dart';

double detailHeroHeightForViewport(Size size) {
  final preferred = size.width > size.height
      ? size.height * 0.48
      : size.width * 0.72;
  return preferred.clamp(300.0, 480.0).toDouble();
}

class ItemDetailScreen extends StatefulWidget {
  const ItemDetailScreen({
    super.key,
    required this.api,
    required this.initialItem,
    this.downloads,
    this.navigationActions,
    this.platformCapabilities,
    this.libraryOrigin,
    this.now,
  });

  final EmbyApi api;
  final EmbyItem initialItem;
  final DownloadService? downloads;
  final HomeShellNavigationActions? navigationActions;
  final PlatformCapabilities? platformCapabilities;
  final LibraryBrowseOrigin? libraryOrigin;
  final DateTime Function()? now;

  @override
  State<ItemDetailScreen> createState() => _ItemDetailScreenState();
}

class _ItemDetailScreenState extends State<ItemDetailScreen> with RouteAware {
  EmbyItem? _item;
  MultipartMedia? _multipartMedia;
  MultipartOptionsData? _multipartStatus;
  Future<MultipartOptionsData?>? _multipartStatusForNextPanel;
  bool _launchingPlayback = false;
  List<EmbyItem> _seasons = const [];
  List<EmbyItem> _episodes = const [];
  List<EmbyItem> _sameSeason = const [];
  List<EmbyItem> _similar = const [];
  bool _overviewExpanded = false;
  bool _reverseEpisodes = false;
  final _audioSelections = <String, int>{};
  final _sourceSelections = <String, String>{};
  final Set<String> _updatingUserData = {};
  final Set<String> _startingDownloads = {};
  final Set<String> _openingGenres = {};
  final Map<String, int> _subtitleSelections = {};
  String? _openingGenreRequestKey;
  ModalRoute<dynamic>? _subscribedRoute;
  int _genreNavigationGeneration = 0;
  late final RealtimeRefreshBinding _realtimeRefresh;
  late final BrowseRefreshBinding _browseRefresh;
  String? _seasonId;
  bool _loadFailed = false;
  bool _loading = true;
  bool _loadingEpisodes = false;
  bool _episodesUnavailable = false;
  int _episodesGeneration = 0;

  PlatformCapabilities get _platformCapabilities =>
      widget.platformCapabilities ?? PlatformCapabilities.current();

  @override
  void initState() {
    super.initState();
    _browseRefresh = BrowseRefreshBinding(
      state: widget.api.browseState,
      refresh: _refreshCurrentData,
    );
    _realtimeRefresh = RealtimeRefreshBinding(
      client: widget.api.realtime,
      refresh: _refreshCurrentData,
      shouldRefresh: (event) =>
          isLibraryRefreshEvent(event, userId: widget.api.session.userId),
    );
    _load();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (route == null || identical(route, _subscribedRoute)) return;
    final previous = _subscribedRoute;
    if (previous != null) homeShellRouteObserver.unsubscribe(this);
    _subscribedRoute = route;
    homeShellRouteObserver.subscribe(this, route);
  }

  @override
  void didPushNext() => _invalidateGenreNavigation();

  @override
  void didPop() => _invalidateGenreNavigation();

  @override
  void dispose() {
    _invalidateGenreNavigation(updateState: false);
    if (_subscribedRoute != null) homeShellRouteObserver.unsubscribe(this);
    _browseRefresh.dispose();
    unawaited(_realtimeRefresh.dispose());
    super.dispose();
  }

  Future<void> _load({bool showLoading = true}) async {
    final generation = ++_episodesGeneration;
    setState(() {
      _loading = showLoading && _item == null;
      _loadingEpisodes = _item?.isSeries == true;
      _loadFailed = false;
    });
    try {
      final detail = await widget.api.getItem(widget.initialItem.id);
      final initialPartCount = widget.initialItem.partCount;
      final item = detail.partCount == null && initialPartCount != null
          ? detail.copyWith(partCount: initialPartCount)
          : detail;
      if (!mounted || generation != _episodesGeneration) return;
      _item = item;
      var seasons = <EmbyItem>[];
      var episodes = <EmbyItem>[];
      String? seasonId;
      if (item.isSeries) {
        seasons = await widget.api.getSeasons(item.id);
        seasonId = seasons.any((season) => season.id == _seasonId)
            ? _seasonId
            : seasons.firstOrNull?.id;
        if (!mounted || generation != _episodesGeneration) return;
        _seasons = seasons;
        _seasonId = seasonId;
        episodes = await widget.api.getEpisodes(item.id, seasonId: seasonId);
      }
      if (!mounted || generation != _episodesGeneration) return;
      setState(() {
        _item = item;
        _seasons = seasons;
        _episodes = episodes;
        _seasonId = seasonId;
        _episodesUnavailable = false;
      });
      if (item.isPlayable &&
          !widget.api.browseState.offline &&
          (hasMultipartDiscoveryHint(item) ||
              (item.partCount == null && item.path != null))) {
        unawaited(_loadMultipart(item, generation));
      }
      if (item.isPlayable || item.isSeries) {
        unawaited(_loadRelated(item, generation));
      }
    } catch (error, stackTrace) {
      _logFailure('Item detail initial load failed', error, stackTrace);
      if (mounted && generation == _episodesGeneration) {
        setState(() {
          _loadFailed = _item == null;
          _episodesUnavailable = _item?.isSeries == true;
        });
      }
    } finally {
      if (mounted && generation == _episodesGeneration) {
        setState(() {
          _loading = false;
          _loadingEpisodes = false;
        });
      }
    }
  }

  Future<void> _selectSeason(String seasonId) async {
    final item = _item;
    if (item == null || seasonId == _seasonId) return;
    final generation = ++_episodesGeneration;
    setState(() {
      _seasonId = seasonId;
      _loadingEpisodes = true;
      _episodesUnavailable = false;
      _episodes = const [];
    });
    try {
      final episodes = await widget.api.getEpisodes(
        item.id,
        seasonId: seasonId,
      );
      if (mounted && generation == _episodesGeneration) {
        setState(() => _episodes = episodes);
      }
    } catch (error, stackTrace) {
      if (!mounted || generation != _episodesGeneration) return;
      if (mounted) setState(() => _episodesUnavailable = true);
      _showOperationFailure(
        event: 'Item detail season load failed',
        message: '剧集加载失败，请重试',
        error: error,
        stackTrace: stackTrace,
      );
    } finally {
      if (mounted && generation == _episodesGeneration) {
        setState(() => _loadingEpisodes = false);
      }
    }
  }

  Future<void> _loadMultipart(EmbyItem item, int generation) async {
    final api = widget.api;
    bool isCurrent() =>
        mounted &&
        identical(widget.api, api) &&
        generation == _episodesGeneration &&
        _item?.id == item.id &&
        api.isSessionActive;
    final media = await api.findMultipartMedia(item, hasDetails: true);
    if (!isCurrent()) return;
    final status = media.isMultipart
        ? loadMultipartOptionsData(api, media, isCurrent: isCurrent)
        : null;
    setState(() {
      _multipartMedia = media;
      _multipartStatus = null;
      _multipartStatusForNextPanel = status;
    });
    if (status == null) return;
    final data = await status;
    if (data != null && isCurrent() && identical(_multipartMedia, media)) {
      setState(() => _multipartStatus = data);
    }
  }

  Future<void> _loadRelated(EmbyItem item, int generation) async {
    Future<void> load(
      Future<List<EmbyItem>> entries,
      void Function(List<EmbyItem>) apply,
    ) async {
      try {
        final items = await entries;
        if (mounted && generation == _episodesGeneration) {
          setState(
            () => apply(items.where((value) => value.id != item.id).toList()),
          );
        }
      } on EmbyApiException {
        // These shelves can load independently of the detail page.
      }
    }

    await Future.wait([
      load(widget.api.getSimilarItems(item.id), (items) => _similar = items),
      if (item.type == 'Episode' && item.seriesId != null)
        load(
          widget.api.getEpisodes(item.seriesId!, seasonId: item.parentId),
          (items) => _sameSeason = items,
        ),
    ]);
  }

  Future<void> _play(
    EmbyItem item, {
    Duration? start,
    MultipartSelection? selection,
  }) async {
    if (_launchingPlayback) return;
    _launchingPlayback = true;
    _invalidateGenreNavigation();
    final series = _item;
    final queue = item.type == 'Episode' && series?.isSeries == true
        ? PlaybackQueue(
            api: widget.api,
            initialItems: _episodes,
            seriesId: series!.id,
            seasons: _seasons,
            currentSeasonId: _seasonId,
          )
        : null;
    final media = _multipartMedia?.root.id == item.id ? _multipartMedia : null;
    final prefetchedStatus = media == null
        ? null
        : _multipartStatusForNextPanel;
    if (prefetchedStatus != null) _multipartStatusForNextPanel = null;
    final api = widget.api;
    try {
      await openMediaPlayback(
        context,
        api: widget.api,
        downloads: widget.downloads,
        item: item,
        queue: queue,
        media: media,
        loadMultipartStatus: prefetchedStatus == null
            ? null
            : (current, isCurrent) => identical(current, media)
                  ? prefetchedStatus
                  : loadMultipartOptionsData(
                      api,
                      current,
                      isCurrent: () =>
                          mounted && identical(widget.api, api) && isCurrent(),
                    ),
        hasDetails: _item?.id == item.id,
        initialMultipart: selection,
        start: start,
        mediaSourceId: _sourceSelections[item.id],
        audioIndex: _audioSelections[item.id],
        subtitleIndex: _subtitleSelections[item.id],
      );
      if (mounted) await _refreshCurrentData();
    } finally {
      _launchingPlayback = false;
    }
  }

  Future<void> _handleDownload(EmbyItem item, DownloadTaskRecord? task) async {
    final downloads = widget.downloads;
    if (downloads == null || _startingDownloads.contains(item.id)) return;
    try {
      if (task == null) {
        setState(() => _startingDownloads.add(item.id));
        await downloads.enqueue(item);
      } else {
        switch (task.status) {
          case DownloadStatus.queued:
          case DownloadStatus.running:
          case DownloadStatus.waitingForNetwork:
          case DownloadStatus.waitingForStorage:
            await downloads.pause(task.id);
          case DownloadStatus.paused:
          case DownloadStatus.failed:
            if (task.requiresFreshDownload) {
              await downloads.redownload(task.id);
            } else {
              await downloads.resume(task.id);
            }
          case DownloadStatus.completed:
            await _playOffline(task);
          case DownloadStatus.cancelling:
            break;
        }
      }
    } catch (error, stackTrace) {
      _showOperationFailure(
        event: 'Item detail download action failed',
        message: '下载操作失败，请重试',
        error: error,
        stackTrace: stackTrace,
      );
    } finally {
      if (mounted) setState(() => _startingDownloads.remove(item.id));
    }
  }

  Future<void> _playOffline(DownloadTaskRecord task) async {
    _invalidateGenreNavigation();
    final downloads = widget.downloads;
    if (downloads == null) return;
    final offlineItem = await downloads.offlineItem(task.itemId);
    if (!mounted) return;
    if (offlineItem == null) {
      final current = downloads.taskForItem(task.itemId);
      final message = switch (current?.lastErrorCode) {
        'localMediaCorrupt' => '本地文件损坏，请重新下载',
        'missingFile' => '本地文件丢失，请重新下载',
        _ => '离线文件记录不存在',
      };
      _showMessage(message);
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PlayerScreen(
          api: widget.api,
          item: offlineItem.toEmbyItem(),
          offlineItem: offlineItem,
          downloads: downloads,
        ),
      ),
    );
  }

  Future<void> _refreshCurrentData() => _load(showLoading: false);

  Future<void> _toggleFavorite(EmbyItem item) async {
    await _updateUserData(
      item,
      action: () => widget.api.userData.setFavorite(
        item.id,
        favorite: !item.userData.isFavorite,
      ),
      successMessage: item.userData.isFavorite ? '已取消收藏' : '已添加收藏',
    );
  }

  Future<void> _togglePlayed(EmbyItem item) async {
    await _updateUserData(
      item,
      action: () async {
        await widget.api.userData.setPlayed(
          item.id,
          played: !item.userData.isPlayed,
        );
        await widget.api.multipartHistory.remove(
          widget.api.knownMultipart(item.id)?.root.id ?? item.id,
        );
      },
      successMessage: item.userData.isPlayed ? '已标记为未观看' : '已标记为已观看',
      refreshEpisodes: item.isSeries,
    );
  }

  Future<void> _updateUserData(
    EmbyItem item, {
    required Future<void> Function() action,
    required String successMessage,
    bool refreshEpisodes = false,
  }) async {
    if (_updatingUserData.contains(item.id)) return;
    setState(() => _updatingUserData.add(item.id));
    try {
      await action();
      final refreshed = await widget.api.getItem(item.id);
      List<EmbyItem>? refreshedEpisodes;
      final seasonId = _seasonId;
      if (refreshEpisodes && seasonId != null) {
        refreshedEpisodes = await widget.api.getEpisodes(
          item.id,
          seasonId: seasonId,
        );
      }
      if (!mounted) return;
      setState(() {
        if (_item?.id == refreshed.id) {
          _item = refreshed;
          if (refreshedEpisodes != null && seasonId == _seasonId) {
            _episodes = refreshedEpisodes;
          }
        } else {
          _episodes = [
            for (final episode in _episodes)
              if (episode.id == refreshed.id) refreshed else episode,
          ];
        }
      });
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(successMessage)));
    } catch (error, stackTrace) {
      _showOperationFailure(
        event: 'Item detail user data update failed',
        message: '状态更新失败，请重试',
        error: error,
        stackTrace: stackTrace,
      );
    } finally {
      if (mounted) setState(() => _updatingUserData.remove(item.id));
    }
  }

  void _showOperationFailure({
    required String event,
    required String message,
    required Object error,
    required StackTrace stackTrace,
  }) {
    _logFailure(event, error, stackTrace);
    if (mounted) _showMessage(message);
  }

  void _logFailure(String event, Object error, StackTrace stackTrace) {
    DiagnosticLog.instance.error(
      'library',
      event,
      error: error,
      stackTrace: stackTrace,
    );
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _openPerson(EmbyPerson person) async {
    final personId = person.id;
    if (personId == null || personId.isEmpty) return;
    _invalidateGenreNavigation();
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PersonDetailScreen(
          api: widget.api,
          personId: personId,
          initialPerson: person,
          downloads: widget.downloads,
          navigationActions: widget.navigationActions,
          platformCapabilities: widget.platformCapabilities,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Scaffold(body: MediaSkeleton(detail: true));
    }
    if (_loadFailed || _item == null) {
      return Scaffold(
        appBar: AppBar(),
        bottomNavigationBar: OfflineBrowseBanner(
          api: widget.api,
          onRetry: _load,
        ),
        body: _ItemDetailLoadError(onRetry: _load),
      );
    }

    final item = _item!;
    final backdrop = widget.api.imageRequest(
      item,
      type: 'Backdrop',
      maxWidth: 1800,
    );
    final poster = widget.api.imageRequest(item, maxWidth: 500);
    if (usesAmbientIPadDetailLayout(
      _platformCapabilities,
      MediaQuery.sizeOf(context),
    )) {
      return _buildAmbientDetail(
        context,
        item: item,
        backdrop: backdrop,
        poster: poster,
      );
    }
    return _buildCompactDetail(
      context,
      item: item,
      backdrop: backdrop,
      poster: poster,
    );
  }

  Widget _buildAmbientDetail(
    BuildContext context, {
    required EmbyItem item,
    required EmbyImageRequest? backdrop,
    required EmbyImageRequest? poster,
  }) {
    final size = MediaQuery.sizeOf(context);
    final posterWidth = (size.width * 0.25).clamp(220.0, 320.0);
    final technical = technicalPresentationForItem(
      item,
      sourceId: _sourceSelections[item.id],
    );
    final estimatedEnd = estimatedPlaybackEndAt(
      item,
      widget.now?.call() ?? DateTime.now(),
    );
    final navigationActions = widget.navigationActions;

    return Scaffold(
      bottomNavigationBar: OfflineBrowseBanner(api: widget.api, onRetry: _load),
      appBar: navigationActions == null || !usesWideHomeNavigation(context)
          ? AppBar(
              title: Text(
                item.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            )
          : LargeScreenPageChrome(
              title: item.name,
              navigationActions: navigationActions,
            ),
      body: Stack(
        key: const ValueKey('item-detail-ambient-layout'),
        fit: StackFit.expand,
        children: [
          DetailAmbientBackground(backdrop: backdrop, primary: poster),
          CustomScrollView(
            key: const ValueKey('item-detail-ambient-scroll'),
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(28, 28, 28, 48),
                sliver: SliverToBoxAdapter(
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 1280),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              SizedBox(
                                width: posterWidth,
                                child: AspectRatio(
                                  aspectRatio: 2 / 3,
                                  child: ClipRRect(
                                    borderRadius: BorderRadius.circular(6),
                                    child: ColoredBox(
                                      color: const Color(0x990D1012),
                                      child: EmbyImage(
                                        key: const ValueKey(
                                          'item-detail-ambient-poster',
                                        ),
                                        request: poster,
                                        fit: BoxFit.contain,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 32),
                              Expanded(
                                child: Column(
                                  key: const ValueKey(
                                    'item-detail-ambient-info',
                                  ),
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      item.name,
                                      key: const ValueKey('item-detail-title'),
                                      style: Theme.of(context)
                                          .textTheme
                                          .headlineMedium
                                          ?.copyWith(
                                            fontWeight: FontWeight.w800,
                                            height: 1.12,
                                          ),
                                    ),
                                    const SizedBox(height: 12),
                                    Text(
                                      _metadataLabel(item),
                                      style: const TextStyle(
                                        color: Color(0xFFD2D7D9),
                                        height: 1.45,
                                      ),
                                    ),
                                    if (estimatedEnd != null) ...[
                                      const SizedBox(height: 12),
                                      _DetailFact(
                                        key: const ValueKey(
                                          'item-detail-estimated-finish',
                                        ),
                                        icon: Icons.schedule,
                                        label:
                                            '预计 ${_clockLabel(estimatedEnd)} 结束',
                                      ),
                                    ],
                                    if (!technical.isEmpty) ...[
                                      const SizedBox(height: 10),
                                      _buildTechnicalInfo(technical),
                                    ],
                                    const SizedBox(height: 20),
                                    _buildPrimaryActions(item),
                                    if (_hasCast(item)) ...[
                                      const SizedBox(height: 24),
                                      _buildCast(item),
                                    ],
                                  ],
                                ),
                              ),
                            ],
                          ),
                          if (item.genres.isNotEmpty) ...[
                            const SizedBox(height: 28),
                            _buildGenres(item),
                          ],
                          if (_hasOverview(item)) ...[
                            const SizedBox(height: 28),
                            _buildOverview(context, item),
                          ],
                          if (item.isSeries) ...[
                            const SizedBox(height: 32),
                            _buildEpisodes(item),
                          ],
                          ..._relatedSections(item),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildCompactDetail(
    BuildContext context, {
    required EmbyItem item,
    required EmbyImageRequest? backdrop,
    required EmbyImageRequest? poster,
  }) {
    final heroHeight = _heroHeight(context);
    final technical = technicalPresentationForItem(
      item,
      sourceId: _sourceSelections[item.id],
    );
    final navigationActions = widget.navigationActions;
    final wide = navigationActions != null && usesWideHomeNavigation(context);
    final hero = Stack(
      fit: StackFit.expand,
      children: [
        DetailHeroArtwork(backdrop: backdrop, primary: poster),
        const DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Color(0x22000000), Color(0x990D1012), Color(0xFF0D1012)],
              stops: [0, 0.7, 1],
            ),
          ),
        ),
      ],
    );

    return Scaffold(
      appBar: wide
          ? LargeScreenPageChrome(
              title: item.name,
              navigationActions: navigationActions,
            )
          : null,
      bottomNavigationBar: OfflineBrowseBanner(api: widget.api, onRetry: _load),
      body: CustomScrollView(
        slivers: [
          SliverAppBar(
            automaticallyImplyLeading: !wide,
            primary: !wide,
            toolbarHeight: wide ? 0 : kToolbarHeight,
            pinned: !wide,
            expandedHeight: heroHeight,
            flexibleSpace: FlexibleSpaceBar(background: hero),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      SizedBox(
                        width: 104,
                        child: AspectRatio(
                          aspectRatio: 2 / 3,
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(6),
                            child: EmbyImage(request: poster),
                          ),
                        ),
                      ),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                item.name,
                                key: const ValueKey('item-detail-title'),
                                style: Theme.of(context).textTheme.headlineSmall
                                    ?.copyWith(
                                      fontWeight: FontWeight.w800,
                                      height: 1.08,
                                    ),
                              ),
                              const SizedBox(height: 9),
                              Text(
                                _metadataLabel(item),
                                style: const TextStyle(
                                  color: Color(0xFFB6BDBF),
                                  height: 1.4,
                                ),
                              ),
                              const SizedBox(height: 14),
                              _buildPrimaryActions(item),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (!technical.isEmpty) ...[
                    const SizedBox(height: 18),
                    _buildTechnicalInfo(technical),
                  ],
                  if (item.genres.isNotEmpty) ...[
                    const SizedBox(height: 22),
                    _buildGenres(item),
                  ],
                  if (_hasOverview(item)) ...[
                    const SizedBox(height: 24),
                    _buildOverview(context, item),
                  ],
                  if (_hasCast(item)) ...[
                    const SizedBox(height: 28),
                    _buildCast(item),
                  ],
                  if (item.isSeries) ...[
                    const SizedBox(height: 28),
                    _buildEpisodes(item),
                  ],
                  ..._relatedSections(item),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  String _metadataLabel(EmbyItem item) => [
    item.subtitle,
    item.runtimeLabel,
    item.officialRating,
    item.communityRating == null
        ? null
        : '★ ${item.communityRating!.toStringAsFixed(1)}',
  ].whereType<String>().where((value) => value.isNotEmpty).join(' · ');

  Widget _buildTechnicalInfo(ItemDetailTechnicalPresentation technical) => Wrap(
    key: const ValueKey('item-detail-technical-info'),
    spacing: 16,
    runSpacing: 8,
    children: [
      for (final fact in [
        technical.source,
        technical.container,
        technical.video,
        technical.audio,
        technical.bitrate,
      ].whereType<String>())
        _DetailFact(icon: Icons.high_quality_outlined, label: fact),
      if (technical.subtitle != null)
        _DetailFact(
          key: const ValueKey('item-detail-subtitle-fact'),
          icon: technical.subtitle == '无字幕'
              ? Icons.subtitles_off_outlined
              : Icons.subtitles_outlined,
          label: technical.subtitle!,
        ),
    ],
  );

  bool _hasOverview(EmbyItem item) => item.overview?.isNotEmpty ?? false;

  bool _hasCast(EmbyItem item) =>
      (item.type == 'Movie' ||
          item.type == 'Series' ||
          item.type == 'Episode') &&
      item.people.any((person) => person.isCast);

  Widget _buildGenres(EmbyItem item) => Wrap(
    spacing: 8,
    runSpacing: 8,
    children: [
      for (var index = 0; index < item.genres.length; index++)
        _buildGenreChip(item, item.genres[index], index),
    ],
  );

  Widget _buildGenreChip(EmbyItem item, String genre, int index) {
    final navigationActions = widget.navigationActions;
    final openGenre = navigationActions?.openGenre;
    final openGenreRequest = navigationActions?.openGenreRequest;
    final key = ValueKey<String>('item-detail-genre-$index');
    if (openGenre == null && openGenreRequest == null) {
      return Chip(key: key, label: Text(genre));
    }

    final requestKey = _genreRequestKey(item, genre);
    final loading = _openingGenres.contains(requestKey);
    final tooltip = '查看“$genre”分类';
    return Semantics(
      button: true,
      label: tooltip,
      child: ActionChip(
        key: key,
        tooltip: tooltip,
        onPressed: loading || _openingGenreRequestKey != null
            ? null
            : () => unawaited(
                _openGenre(item, genre, openGenre, openGenreRequest),
              ),
        label: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(child: Text(genre, softWrap: true)),
            const SizedBox(width: 6),
            SizedBox.square(
              dimension: 14,
              child: loading
                  ? const CircularProgressIndicator(strokeWidth: 2)
                  : const SizedBox.shrink(),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openGenre(
    EmbyItem item,
    String genre,
    LegacyGenreNavigationCallback? openGenre,
    Future<void> Function(GenreNavigationRequest request)? openGenreRequest,
  ) async {
    final requestKey = _genreRequestKey(item, genre);
    if (genre.trim().isEmpty ||
        _openingGenreRequestKey != null ||
        _openingGenres.contains(requestKey) ||
        !mounted) {
      return;
    }
    final generation = ++_genreNavigationGeneration;
    setState(() {
      _openingGenres.add(requestKey);
      _openingGenreRequestKey = requestKey;
    });
    final sourceRoute = ModalRoute.of(context);
    bool isStillValid() =>
        mounted &&
        _genreNavigationGeneration == generation &&
        sourceRoute != null &&
        identical(ModalRoute.of(context), sourceRoute) &&
        sourceRoute.isCurrent;
    try {
      if (openGenreRequest != null) {
        await openGenreRequest(
          GenreNavigationRequest(
            sourceContext: context,
            item: item,
            genreName: genre,
            knownOrigin: widget.libraryOrigin,
            platformCapabilities: widget.platformCapabilities,
            isStillValid: isStillValid,
          ),
        );
      } else if (openGenre != null) {
        await openGenre(
          context,
          item,
          genre,
          widget.libraryOrigin,
          widget.platformCapabilities,
        );
      }
    } finally {
      if (mounted &&
          _genreNavigationGeneration == generation &&
          _openingGenreRequestKey == requestKey) {
        setState(() {
          _openingGenres.remove(requestKey);
          _openingGenreRequestKey = null;
        });
      }
    }
  }

  void _invalidateGenreNavigation({bool updateState = true}) {
    _genreNavigationGeneration++;
    final requestKey = _openingGenreRequestKey;
    _openingGenreRequestKey = null;
    if (requestKey == null) return;
    _openingGenres.remove(requestKey);
    if (updateState && mounted) setState(() {});
  }

  String _genreRequestKey(EmbyItem item, String genre) =>
      '${item.id}\u0000${genre.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase()}';

  Widget _buildOverview(BuildContext context, EmbyItem item) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        '简介',
        style: Theme.of(
          context,
        ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800),
      ),
      const SizedBox(height: 10),
      Text(
        item.overview!,
        maxLines: _overviewExpanded ? null : 4,
        overflow: _overviewExpanded ? null : TextOverflow.ellipsis,
        style: const TextStyle(
          color: Color(0xFFC4CACC),
          fontSize: 15,
          height: 1.65,
        ),
      ),
      if (item.overview!.length > 96 ||
          '\n'.allMatches(item.overview!).length >= 4)
        TextButton(
          onPressed: () =>
              setState(() => _overviewExpanded = !_overviewExpanded),
          child: Text(_overviewExpanded ? '收起简介' : '展开简介'),
        ),
    ],
  );

  Iterable<Widget> _relatedSections(EmbyItem item) sync* {
    if (_multipartMedia case final media? when media.isMultipart) {
      yield const SizedBox(height: 22);
      yield Text('分段', style: Theme.of(context).textTheme.titleLarge);
      final status = _multipartStatus;
      final message = status?.message ?? (status == null ? '正在获取观看状态…' : null);
      if (message != null) yield Text(message);
      for (final (index, file) in media.parts.indexed) {
        final sources = media.sourcesFor(file);
        final duration = sources.durationOf(
          sources.filter(file.mediaSources).firstOrNull,
        );
        final label = status?.labelFor(file);
        yield ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.movie_outlined),
          title: Text(
            '第 ${index + 1} 段 · ${multipartFileName(file) ?? file.name}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: label == null ? null : Text(label),
          trailing: Text(multipartDurationLabel(duration)),
          onTap: () => _play(
            item,
            selection: MultipartSelection(
              media: media,
              mode: media.incomplete ? MultipartMode.single : MultipartMode.all,
              queue: media.incomplete ? [file] : media.parts,
              index: media.incomplete ? 0 : index,
            ),
          ),
        );
      }
    }
    if (item.chapters.isNotEmpty &&
        !hasMultipartDiscoveryHint(item) &&
        _multipartMedia?.isMultipart != true) {
      yield const SizedBox(height: 24);
      yield Text('章节', style: Theme.of(context).textTheme.titleLarge);
      yield SizedBox(
        height: 56,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          itemCount: item.chapters.length,
          separatorBuilder: (_, _) => const SizedBox(width: 8),
          itemBuilder: (_, index) {
            final chapter = item.chapters[index];
            return ActionChip(
              label: Text(chapter.name),
              avatar: const Icon(Icons.bookmark_outline),
              onPressed: () => _play(item, start: chapter.position),
            );
          },
        ),
      );
    }
    if (_sameSeason.isNotEmpty) {
      yield const SizedBox(height: 24);
      yield _detailShelf('同季剧集', _sameSeason, landscape: true);
    }
    if (_similar.isNotEmpty) {
      yield const SizedBox(height: 24);
      yield _detailShelf('相似推荐', _similar);
    }
  }

  Widget _detailShelf(
    String title,
    List<EmbyItem> entries, {
    bool landscape = false,
  }) {
    final height = landscape
        ? 112.5 + MediaLandscapeCard.minimumMetadataHeight(context)
        : 180 + MediaPosterCard.minimumMetadataHeight(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 12),
        SizedBox(
          height: height,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            separatorBuilder: (_, _) => const SizedBox(width: 12),
            itemCount: entries.length,
            itemBuilder: (context, index) {
              final item = entries[index];
              final image = widget.api.imageRequest(item);
              void open() => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => ItemDetailScreen(
                    api: widget.api,
                    initialItem: item,
                    navigationActions: widget.navigationActions,
                    downloads: widget.downloads,
                  ),
                ),
              );
              return landscape
                  ? MediaLandscapeCard(
                      item: item,
                      width: 200,
                      imageRequest: image,
                      onTap: open,
                      onPlay: () => _play(item),
                      confirmedPartCount: widget.api.confirmedPartCount(
                        item.id,
                      ),
                    )
                  : MediaPosterCard(
                      item: item,
                      width: 120,
                      imageRequest: image,
                      onTap: open,
                      confirmedPartCount: widget.api.confirmedPartCount(
                        item.id,
                      ),
                    );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildCast(EmbyItem item) => CastRow(
    people: item.people,
    imageRequestFor: (person) => widget.api.imageRequestForTag(
      itemId: person.id ?? '',
      type: 'Primary',
      tag: person.primaryImageTag,
      maxWidth: 240,
      maxHeight: 360,
    ),
    onTap: _openPerson,
  );

  double _heroHeight(BuildContext context) {
    return detailHeroHeightForViewport(MediaQuery.sizeOf(context));
  }

  Widget _buildEpisodes(EmbyItem series) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '剧集',
                style: Theme.of(
                  context,
                ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800),
              ),
            ),
            if (_episodes.length > 1)
              IconButton(
                tooltip: _reverseEpisodes ? '剧集正序' : '剧集倒序',
                onPressed: () =>
                    setState(() => _reverseEpisodes = !_reverseEpisodes),
                icon: const Icon(Icons.swap_vert),
              ),
            if (_seasons.isNotEmpty)
              Container(
                constraints: const BoxConstraints(maxWidth: 180),
                padding: const EdgeInsets.symmetric(horizontal: 12),
                decoration: BoxDecoration(
                  color: const Color(0xFF1A1F21),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: const Color(0xFF343C3F)),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    value: _seasonId,
                    isExpanded: true,
                    items: _seasons
                        .map(
                          (season) => DropdownMenuItem(
                            value: season.id,
                            child: Text(
                              season.name,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        )
                        .toList(),
                    onChanged: _loadingEpisodes
                        ? null
                        : (value) {
                            if (value != null) _selectSeason(value);
                          },
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 12),
        if (_loadingEpisodes)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 26),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (_episodesUnavailable)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 20),
            child: Column(
              children: [
                const Text('此季剧集暂不可用；未缓存的内容需联网后查看'),
                TextButton(onPressed: _load, child: const Text('重试')),
              ],
            ),
          )
        else if (_episodes.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 28),
            child: EmptyState(icon: Icons.playlist_remove, title: '这一季没有剧集'),
          )
        else
          SizedBox(
            height: (_episodes.length * 90.0).clamp(90.0, 450.0),
            child: CustomScrollView(
              primary: false,
              slivers: [
                SliverList.builder(
                  itemCount: _episodes.length,
                  itemBuilder: (context, index) {
                    final episode =
                        _episodes[_reverseEpisodes
                            ? _episodes.length - index - 1
                            : index];
                    final imageRequest = widget.api.imageRequest(
                      episode,
                      maxWidth: 420,
                    );
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Material(
                        color: const Color(0xFF151A1C),
                        borderRadius: BorderRadius.circular(6),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          onTap: () => _play(episode),
                          child: Row(
                            children: [
                              SizedBox(
                                width: 132,
                                child: AspectRatio(
                                  aspectRatio: 16 / 9,
                                  child: Stack(
                                    fit: StackFit.expand,
                                    children: [
                                      EmbyImage(request: imageRequest),
                                      const Center(
                                        child: DecoratedBox(
                                          decoration: BoxDecoration(
                                            color: Color(0x99000000),
                                            shape: BoxShape.circle,
                                          ),
                                          child: Padding(
                                            padding: EdgeInsets.all(5),
                                            child: Icon(
                                              Icons.play_arrow_rounded,
                                              size: 22,
                                            ),
                                          ),
                                        ),
                                      ),
                                      if (episode.progress > 0 &&
                                          episode.progress < 1)
                                        Positioned(
                                          left: 0,
                                          right: 0,
                                          bottom: 0,
                                          child: LinearProgressIndicator(
                                            value: episode.progress,
                                            minHeight: 3,
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                              const SizedBox(width: 13),
                              Expanded(
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 10,
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        episode.name,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                      const SizedBox(height: 5),
                                      Text(
                                        [
                                          episode.indexNumber == null
                                              ? null
                                              : '第 ${episode.indexNumber} 集',
                                          episode.runtimeLabel,
                                        ].whereType<String>().join(' · '),
                                        style: const TextStyle(
                                          color: Color(0xFF9DA6A9),
                                          fontSize: 12,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              Padding(
                                padding: const EdgeInsets.only(right: 4),
                                child: _buildEpisodeStatusMenu(episode),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildPrimaryActions(EmbyItem item) {
    final updating = _updatingUserData.contains(item.id);
    final multipart = _multipartMedia;
    final hasParts =
        multipart?.isMultipart == true || hasMultipartDiscoveryHint(item);
    final source = item.mediaSources
        .where((value) => value.id == _sourceSelections[item.id])
        .firstOrNull;
    final subtitleTracks = source == null
        ? subtitleTracksForItem(item)
        : const TrackMapper().fromStreams(source.mediaStreams, 'Subtitle');
    final selectedSubtitle =
        _subtitleSelections[item.id] ??
        defaultSubtitleStreamIndexForItem(item) ??
        disabledSubtitleStreamIndex;
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (item.isPlayable)
          FilledButton.icon(
            onPressed: () => _play(item),
            icon: const Icon(Icons.play_arrow_rounded),
            label: Text(
              hasParts
                  ? '播放选项'
                  : item.resumePosition > const Duration(seconds: 30)
                  ? '继续播放'
                  : '播放',
            ),
          )
        else if (item.isSeries && _episodes.isNotEmpty)
          FilledButton.icon(
            onPressed: () => _play(
              _episodes.firstWhere(
                (episode) => !episode.userData.isPlayed,
                orElse: () => _episodes.first,
              ),
            ),
            icon: const Icon(Icons.play_arrow_rounded),
            label: const Text('播放剧集'),
          ),
        if (item.isPlayable &&
            !hasParts &&
            item.resumePosition > const Duration(seconds: 30))
          OutlinedButton.icon(
            onPressed: () => _play(item, start: Duration.zero),
            icon: const Icon(Icons.replay),
            label: const Text('从头播放'),
          ),
        if (item.isPlayable && !hasParts)
          IconButton.filledTonal(
            key: const ValueKey('item-detail-subtitle-selector'),
            tooltip: _subtitleSelectionLabel(subtitleTracks, selectedSubtitle),
            onPressed: subtitleTracks.isEmpty
                ? null
                : () => _showSubtitleSelector(item, subtitleTracks),
            icon: Icon(
              selectedSubtitle == disabledSubtitleStreamIndex
                  ? Icons.subtitles_off_outlined
                  : Icons.subtitles_outlined,
            ),
          ),
        if (item.isPlayable && !hasParts && item.mediaSources.isNotEmpty)
          IconButton.filledTonal(
            tooltip: '版本和音轨',
            onPressed: () => _showInitialStreams(item),
            icon: const Icon(Icons.tune),
          ),
        if (item.type == 'Episode' && item.seriesId != null)
          TextButton.icon(
            icon: const Icon(Icons.tv),
            onPressed: () => openParentSeries(
              context,
              api: widget.api,
              item: item,
              downloads: widget.downloads,
            ),
            label: Text(item.seriesName ?? '所属剧集'),
          ),
        IconButton.filledTonal(
          tooltip: item.userData.isFavorite ? '取消收藏' : '收藏',
          onPressed: updating ? null : () => _toggleFavorite(item),
          icon: Icon(
            item.userData.isFavorite ? Icons.favorite : Icons.favorite_border,
          ),
        ),
        IconButton.filledTonal(
          tooltip: item.userData.isPlayed ? '标记为未观看' : '标记为已观看',
          onPressed: updating ? null : () => _togglePlayed(item),
          icon: Icon(
            item.userData.isPlayed
                ? Icons.check_circle
                : Icons.check_circle_outline,
          ),
        ),
        if (hasParts && widget.downloads?.taskForItem(item.id) == null)
          IconButton.filledTonal(
            tooltip: '下载分段媒体',
            icon: const Icon(Icons.download_for_offline_outlined),
            onPressed: () => ScaffoldMessenger.of(
              context,
            ).showSnackBar(const SnackBar(content: Text('暂不支持分段媒体整组离线下载'))),
          )
        else
          _buildDownloadAction(item, filled: true),
        if (item.isPlayable)
          TextButton.icon(
            onPressed: () => showMediaFileInfo(
              context,
              api: widget.api,
              item: widget.initialItem,
              details: item,
              sourceId: _sourceSelections[item.id],
            ),
            icon: const Icon(Icons.description_outlined),
            label: const Text('媒体文件信息'),
          ),
        if (updating)
          const SizedBox.square(
            dimension: 22,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
      ],
    );
  }

  Future<void> _showInitialStreams(EmbyItem item) async {
    var source = detailMediaSource(
      item.mediaSources,
      sourceId: _sourceSelections[item.id],
    )!;
    var audio = _audioSelections[item.id];
    final chosen = await showModalBottomSheet<(String, int?)>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: StatefulBuilder(
          builder: (context, modalState) {
            final tracks = const TrackMapper().fromStreams(
              source.mediaStreams,
              'Audio',
            );
            return ListView(
              shrinkWrap: true,
              children: [
                if (item.mediaSources.length > 1)
                  ListTile(
                    title: const Text('媒体版本'),
                    trailing: DropdownButton<String>(
                      value: source.id,
                      items: [
                        for (final (index, version)
                            in item.mediaSources.indexed)
                          DropdownMenuItem(
                            value: version.id,
                            child: Text('版本 ${index + 1}'),
                          ),
                      ],
                      onChanged: (id) => modalState(() {
                        source = item.mediaSources.firstWhere(
                          (version) => version.id == id,
                        );
                        audio = null;
                      }),
                    ),
                  ),
                ListTile(
                  title: const Text('音轨'),
                  trailing: DropdownButton<int>(
                    value: audio,
                    hint: const Text('默认'),
                    items: [
                      const DropdownMenuItem(value: null, child: Text('默认')),
                      for (final track in tracks)
                        DropdownMenuItem(
                          value: track.index,
                          child: Text(
                            track.displayTitle ??
                                track.language ??
                                '轨道 ${track.index}',
                          ),
                        ),
                    ],
                    onChanged: (index) => modalState(() => audio = index),
                  ),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(context, (source.id, audio)),
                  child: const Text('使用所选版本与音轨'),
                ),
              ],
            );
          },
        ),
      ),
    );
    if (chosen == null || !mounted) return;
    setState(() {
      if (_sourceSelections[item.id] != chosen.$1) {
        _subtitleSelections.remove(item.id);
      }
      _sourceSelections[item.id] = chosen.$1;
      _audioSelections.remove(item.id);
      if (chosen.$2 case final index?) _audioSelections[item.id] = index;
    });
  }

  Future<void> _showSubtitleSelector(
    EmbyItem item,
    List<PlaybackTrack> tracks,
  ) async {
    final current =
        _subtitleSelections[item.id] ??
        defaultSubtitleStreamIndexForItem(item) ??
        disabledSubtitleStreamIndex;
    final selected = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.only(bottom: 12),
          children: [
            ListTile(
              title: Text(
                '字幕',
                style: Theme.of(sheetContext).textTheme.titleLarge,
              ),
            ),
            ListTile(
              key: const ValueKey('item-detail-subtitle-off'),
              leading: const Icon(Icons.subtitles_off_outlined),
              title: const Text('关闭字幕'),
              trailing: current == disabledSubtitleStreamIndex
                  ? const Icon(Icons.check)
                  : null,
              onTap: () =>
                  Navigator.of(sheetContext).pop(disabledSubtitleStreamIndex),
            ),
            for (final track in tracks)
              ListTile(
                key: ValueKey('item-detail-subtitle-${track.index}'),
                leading: Icon(
                  track.isExternal
                      ? Icons.closed_caption_outlined
                      : Icons.subtitles_outlined,
                ),
                title: Text(_subtitleTrackTitle(track)),
                subtitle: Text(_subtitleTrackDetails(track)),
                trailing: current == track.index
                    ? const Icon(Icons.check)
                    : null,
                onTap: () => Navigator.of(sheetContext).pop(track.index),
              ),
          ],
        ),
      ),
    );
    if (!mounted || selected == null) return;
    setState(() => _subtitleSelections[item.id] = selected);
  }

  String _subtitleSelectionLabel(List<PlaybackTrack> tracks, int selected) {
    if (tracks.isEmpty) return '无可用字幕';
    if (selected == disabledSubtitleStreamIndex) return '字幕：关闭';
    for (final track in tracks) {
      if (track.index == selected) return '字幕：${_subtitleTrackTitle(track)}';
    }
    return '选择字幕';
  }

  String _subtitleTrackTitle(PlaybackTrack track) =>
      track.title ?? track.language ?? '字幕 ${track.index}';

  String _subtitleTrackDetails(PlaybackTrack track) => [
    track.language,
    track.codec?.toUpperCase(),
    if (track.isForced) '强制',
    if (track.isDefault) '默认',
    if (track.isExternal) '外挂',
  ].whereType<String>().join(' · ');

  Widget _buildEpisodeStatusMenu(EmbyItem episode) {
    if (_updatingUserData.contains(episode.id)) {
      return const SizedBox.square(
        dimension: 44,
        child: Padding(
          padding: EdgeInsets.all(12),
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _buildDownloadAction(episode),
        if (episode.userData.isFavorite)
          const Icon(Icons.favorite, size: 18, color: Color(0xFFE57373)),
        if (episode.userData.isPlayed)
          const Padding(
            padding: EdgeInsets.only(left: 5),
            child: Icon(Icons.check_circle, size: 19, color: Color(0xFF55B948)),
          ),
        PopupMenuButton<_UserDataAction>(
          tooltip: '剧集状态',
          icon: const Icon(Icons.more_vert),
          onSelected: (action) {
            switch (action) {
              case _UserDataAction.favorite:
                _toggleFavorite(episode);
              case _UserDataAction.played:
                _togglePlayed(episode);
              case _UserDataAction.fileInfo:
                showMediaFileInfo(context, api: widget.api, item: episode);
            }
          },
          itemBuilder: (context) => [
            const PopupMenuItem(
              value: _UserDataAction.fileInfo,
              child: ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(Icons.description_outlined),
                title: Text('媒体文件信息'),
              ),
            ),
            PopupMenuItem(
              value: _UserDataAction.favorite,
              child: ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  episode.userData.isFavorite
                      ? Icons.favorite
                      : Icons.favorite_border,
                ),
                title: Text(episode.userData.isFavorite ? '取消收藏' : '收藏'),
              ),
            ),
            PopupMenuItem(
              value: _UserDataAction.played,
              child: ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  episode.userData.isPlayed
                      ? Icons.check_circle
                      : Icons.check_circle_outline,
                ),
                title: Text(episode.userData.isPlayed ? '标记为未观看' : '标记为已观看'),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildDownloadAction(EmbyItem item, {bool filled = false}) {
    final downloads = widget.downloads;
    if (downloads == null || !item.isPlayable) {
      return const SizedBox.shrink();
    }
    return AnimatedBuilder(
      animation: downloads,
      builder: (context, _) {
        final task = downloads.taskForItem(item.id);
        final starting = _startingDownloads.contains(item.id);
        final status = task?.status;
        final tooltip = starting
            ? '准备下载'
            : switch (status) {
                null => '下载',
                DownloadStatus.queued ||
                DownloadStatus.running ||
                DownloadStatus.waitingForNetwork ||
                DownloadStatus.waitingForStorage => '暂停下载',
                DownloadStatus.failed
                    when task?.requiresFreshDownload == true =>
                  '重新下载',
                DownloadStatus.paused || DownloadStatus.failed => '继续下载',
                DownloadStatus.completed => '离线播放',
                DownloadStatus.cancelling => '正在删除',
              };
        final icon = starting
            ? const SizedBox.square(
                dimension: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Icon(switch (status) {
                null => Icons.download_outlined,
                DownloadStatus.queued ||
                DownloadStatus.running ||
                DownloadStatus.waitingForNetwork ||
                DownloadStatus.waitingForStorage => Icons.pause,
                DownloadStatus.paused ||
                DownloadStatus.failed => Icons.download_outlined,
                DownloadStatus.completed => Icons.offline_pin,
                DownloadStatus.cancelling => Icons.hourglass_top,
              });
        final onPressed = starting || status == DownloadStatus.cancelling
            ? null
            : () => _handleDownload(item, task);
        final action = filled
            ? IconButton.filledTonal(
                tooltip: tooltip,
                onPressed: onPressed,
                icon: icon,
              )
            : IconButton(tooltip: tooltip, onPressed: onPressed, icon: icon);
        if (task == null || !task.isComplete) return action;
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            action,
            IconButton(
              tooltip: '${task.metadata.subtitleStatusText}；检查并补下载字幕',
              onPressed: downloads.isRepairingSubtitles(task.id)
                  ? null
                  : () => downloads.repairSubtitles(task.id),
              icon: Icon(
                task.metadata.subtitlesNeedRepair
                    ? Icons.subtitles_off_outlined
                    : Icons.subtitles_outlined,
              ),
            ),
          ],
        );
      },
    );
  }
}

class DetailAmbientBackground extends StatelessWidget {
  const DetailAmbientBackground({
    super.key,
    required this.backdrop,
    required this.primary,
  });

  final EmbyImageRequest? backdrop;
  final EmbyImageRequest? primary;

  @override
  Widget build(BuildContext context) {
    final artwork = backdrop ?? primary;
    return Stack(
      key: const ValueKey('item-detail-ambient-background'),
      fit: StackFit.expand,
      children: [
        if (artwork == null)
          const DecoratedBox(
            key: ValueKey('item-detail-ambient-background-fallback'),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [Color(0xFF253036), Color(0xFF0D1012)],
              ),
            ),
          )
        else
          ClipRect(
            child: ImageFiltered(
              imageFilter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
              child: Transform.scale(
                scale: 1.06,
                child: ColorFiltered(
                  colorFilter: const ColorFilter.mode(
                    Color(0x99000000),
                    BlendMode.darken,
                  ),
                  child: EmbyImage(
                    key: const ValueKey('item-detail-ambient-background-image'),
                    request: artwork,
                    fit: BoxFit.cover,
                  ),
                ),
              ),
            ),
          ),
        const DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Color(0x33000000), Color(0xE60D1012)],
              stops: [0.25, 1],
            ),
          ),
        ),
      ],
    );
  }
}

class _DetailFact extends StatelessWidget {
  const _DetailFact({super.key, required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 17, color: const Color(0xFFB8C2C6)),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            label,
            style: const TextStyle(color: Color(0xFFD2D7D9), height: 1.35),
          ),
        ),
      ],
    );
  }
}

String _clockLabel(DateTime value) =>
    '${value.hour.toString().padLeft(2, '0')}:'
    '${value.minute.toString().padLeft(2, '0')}';

enum _UserDataAction { favorite, played, fileInfo }

class _ItemDetailLoadError extends StatelessWidget {
  const _ItemDetailLoadError({required this.onRetry});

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
              '详情加载失败，请重试',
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
