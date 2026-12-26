import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../core/diagnostic_log.dart';
import '../core/server_scope.dart';
import '../data/emby_api.dart';
import '../data/browse_refresh_binding.dart';
import '../downloads/download_service.dart';
import '../images/emby_image_request.dart';
import '../library/library_alphabet_filter.dart';
import '../library/library_browse_state.dart';
import '../library/library_content_profile.dart';
import '../library/library_directory_filter.dart';
import '../library/library_entry_action.dart';
import '../library/library_grid_geometry.dart';
import '../library/library_item_membership.dart';
import '../library/library_local_media_scan_cache.dart';
import '../library/library_local_media_scan_service.dart';
import '../library/library_navigation_context.dart';
import '../library/library_playback_queue.dart';
import '../library/library_pagination_strategy.dart';
import '../library/library_raw_page_cursor.dart';
import '../library/library_result_statistics.dart';
import '../library/library_scroll_position_controller.dart';
import '../library/library_unplayed_grid.dart';
import '../library/library_watch_status.dart';
import '../models/emby_models.dart';
import '../photos/photo_sequence_source.dart';
import '../platform/platform_capabilities.dart';
import '../playback/playback_queue.dart';
import '../realtime/emby_event.dart';
import '../realtime/realtime_refresh_binding.dart';
import '../settings/library_category_settings.dart';
import '../settings/library_sort_preferences.dart';
import 'item_detail_screen.dart';
import 'home_shell_navigation.dart';
import 'photos/photo_viewer_screen.dart';
import 'media_playback_launcher.dart';
import 'media_quick_actions.dart';
import 'widgets/media_skeleton.dart';
import 'offline_playback_entry.dart';
import 'widgets/offline_browse_banner.dart';
import 'widgets/library_alphabet_navigation.dart';
import 'widgets/library_directory_entry_card.dart';
import 'widgets/library_mixed_entry_card.dart';
import 'widgets/library_path_filter_sheet.dart';
import 'widgets/library_photo_card.dart';
import 'widgets/library_position_overlay.dart';
import 'widgets/library_watch_status_badge.dart';
import 'widgets/media_widgets.dart';
import 'widgets/library_result_controls.dart';

class LibraryScreen extends StatefulWidget {
  const LibraryScreen({
    super.key,
    required this.api,
    this.downloads,
    this.categorySettings = const LibraryCategorySettings(),
    this.sortPreferenceStore,
    this.libraryScanService,
    this.navigationActions,
    this.platformCapabilities,
  });

  final EmbyApi api;
  final DownloadService? downloads;
  final LibraryCategorySettings categorySettings;
  final LibrarySortPreferenceStore? sortPreferenceStore;
  final LibraryLocalMediaScanService? libraryScanService;
  final HomeShellNavigationActions? navigationActions;
  final PlatformCapabilities? platformCapabilities;

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

@visibleForTesting
abstract interface class LibraryBrowseDebugState {
  List<String> get debugLoadedItemIds;
  int get debugNextStartIndex;
  int? get debugTotalCount;
  bool get debugTotalDirty;
  bool get debugHasMore;
  bool get debugLoadFailed;
  bool get debugLoading;
  int get debugGeneration;
  String get debugQueryFingerprint;
  Future<void> debugRefresh();
}

class _LibraryScreenState extends State<LibraryScreen> {
  late Future<List<EmbyItem>> _future;
  late final RealtimeRefreshBinding _realtimeRefresh;
  late final BrowseRefreshBinding _browseRefresh;
  bool _openingView = false;

  @override
  void initState() {
    super.initState();
    _future = _loadViews();
    _browseRefresh = BrowseRefreshBinding(
      state: widget.api.browseState,
      refresh: _refresh,
    );
    _realtimeRefresh = RealtimeRefreshBinding(
      client: widget.api.realtime,
      refresh: _refresh,
      shouldRefresh: (event) =>
          isLibraryRefreshEvent(event, userId: widget.api.session.userId),
    );
  }

  Future<List<EmbyItem>> _loadViews() async {
    try {
      return await widget.api.getViews();
    } catch (error, stackTrace) {
      DiagnosticLog.instance.error(
        'library',
        'Library roots failed to load',
        error: error,
        stackTrace: stackTrace,
      );
      rethrow;
    }
  }

  @override
  void dispose() {
    _browseRefresh.dispose();
    unawaited(_realtimeRefresh.dispose());
    super.dispose();
  }

  Future<void> _refresh() async {
    final future = _loadViews();
    setState(() {
      _future = future;
    });
    await future;
  }

  Future<void> _openView(EmbyItem view) async {
    if (_openingView) return;
    _openingView = true;
    final api = widget.api;
    final store = widget.sortPreferenceStore;
    try {
      final initialPreference = await restoreLibraryRootPreference(
        api: api,
        libraryId: view.id,
        store: store,
      );
      if (!mounted ||
          widget.api != api ||
          widget.sortPreferenceStore != store) {
        return;
      }
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => LibraryBrowseScreen.root(
            api: api,
            view: view,
            downloads: widget.downloads,
            categorySettings: widget.categorySettings,
            sortPreferenceStore: store,
            libraryScanService: widget.libraryScanService,
            navigationActions: widget.navigationActions,
            platformCapabilities: widget.platformCapabilities,
            initialPreference: initialPreference,
          ),
        ),
      );
    } finally {
      _openingView = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<List<EmbyItem>>(
      future: _future,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const MediaSkeleton(shelf: true);
        }
        if (snapshot.hasError) {
          return _FixedLibraryErrorState(onRetry: () => _refresh());
        }
        final views = snapshot.data ?? const [];
        if (views.isEmpty) {
          return const EmptyState(
            icon: Icons.video_library_outlined,
            title: '没有可用的媒体库',
          );
        }
        return RefreshIndicator(
          onRefresh: _refresh,
          child: GridView.builder(
            padding: const EdgeInsets.all(16),
            gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 360,
              childAspectRatio: 1.65,
              crossAxisSpacing: 12,
              mainAxisSpacing: 12,
            ),
            itemCount: views.length,
            itemBuilder: (context, index) {
              final view = views[index];
              final request =
                  widget.api.imageRequest(
                    view,
                    type: 'Backdrop',
                    maxWidth: 700,
                  ) ??
                  widget.api.imageRequest(view, maxWidth: 700);
              return Card(
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: () => _openView(view),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      EmbyImage(
                        request: request,
                        icon: Icons.video_library_outlined,
                      ),
                      const DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [Color(0x10000000), Color(0xD9000000)],
                          ),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.all(16),
                        child: Align(
                          alignment: Alignment.bottomLeft,
                          child: Text(
                            view.name,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }
}

enum _LibraryBrowsePageKind { root, directory, facet }

class _LibraryQuerySnapshot {
  const _LibraryQuerySnapshot({
    required this.items,
    required this.seenItemIds,
    required this.nextStartIndex,
    required this.totalCount,
    required this.totalDirty,
    required this.reportedTotalBelowLoaded,
    required this.hasMore,
    required this.loadFailed,
  });

  final List<EmbyItem> items;
  final Set<String> seenItemIds;
  final int nextStartIndex;
  final int? totalCount;
  final bool totalDirty;
  final bool reportedTotalBelowLoaded;
  final bool hasMore;
  final bool loadFailed;
}

class _LibraryPositionRestore {
  const _LibraryPositionRestore({
    required this.offset,
    required this.generation,
  });

  final double offset;
  final int generation;
}

/// Apply a row removal in the same layout pass. A post-frame jump would
/// display one shifted frame and also cancel an active drag or fling.
class _GridCorrection extends SingleChildRenderObjectWidget {
  const _GridCorrection({required this.delta, required super.child});

  final double delta;

  @override
  _RenderGridCorrection createRenderObject(BuildContext context) =>
      _RenderGridCorrection()..delta = delta;

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderGridCorrection renderObject,
  ) {
    if (delta != 0) {
      renderObject.delta = delta;
      renderObject.markNeedsLayout();
    }
  }
}

class _RenderGridCorrection extends RenderProxySliver {
  double delta = 0;

  @override
  void performLayout() {
    if (delta == 0) return super.performLayout();
    geometry = SliverGeometry(scrollOffsetCorrection: delta);
    delta = 0;
  }
}

Future<EmbyItemPage> _loadLibraryMediaPage({
  required EmbyApi api,
  required String parentId,
  required LibraryContentProfile profile,
  required LibraryBrowseState state,
  required int startIndex,
  required int limit,
}) => api
    .getLibraryMediaItems(
      parentId: parentId,
      profile: profile,
      startIndex: startIndex,
      limit: limit,
      mediaType: state.mediaType,
      playedFilter: state.playedFilter,
      favorites: state.scope == LibraryBrowseScope.favorites,
      sortBy: state.sortBy,
      sortOrder: state.sortOrder,
      alphabetFilter: state.alphabetFilter,
      genreId: state.facet?.kind == LibraryFacetKind.genre
          ? state.facet!.id
          : null,
      tagId: state.facet?.kind == LibraryFacetKind.tag ? state.facet!.id : null,
    )
    .then(state.pathFilter.apply);

Future<EmbyItemPage> _loadLocalMediaScanPage({
  required EmbyApi api,
  required String parentId,
  required LibraryBrowseState state,
  required int startIndex,
  required int limit,
}) => api
    .getLocalMediaScanCandidates(
      parentId: parentId,
      startIndex: startIndex,
      limit: limit,
      mediaType: state.mediaType,
      playedFilter: state.playedFilter,
      favorites: state.scope == LibraryBrowseScope.favorites,
      sortBy: state.sortBy,
      sortOrder: state.sortOrder,
      alphabetFilter: state.alphabetFilter,
      genreId: state.facet?.kind == LibraryFacetKind.genre
          ? state.facet!.id
          : null,
      tagId: state.facet?.kind == LibraryFacetKind.tag ? state.facet!.id : null,
    )
    .then(state.pathFilter.apply);

Future<LibraryBrowseState> restoreLibraryRootSortState({
  required EmbyApi api,
  required String libraryId,
  required LibrarySortPreferenceStore? store,
}) async => (await restoreLibraryRootPreference(
  api: api,
  libraryId: libraryId,
  store: store,
)).browseState;

Future<LibrarySortPreference> restoreLibraryRootPreference({
  required EmbyApi api,
  required String libraryId,
  required LibrarySortPreferenceStore? store,
}) async {
  const defaults = defaultLibrarySortPreference;
  if (store == null || libraryId.trim().isEmpty) return defaults;
  try {
    final preference = await store.load(
      ServerScope.fromSession(api.session),
      libraryId,
    );
    return preference ?? defaults;
  } catch (error, stackTrace) {
    DiagnosticLog.instance.error(
      'library',
      'Failed to restore library sort preference',
      error: error,
      stackTrace: stackTrace,
    );
    return defaults;
  }
}

class LibraryBrowseScreen extends StatefulWidget {
  LibraryBrowseScreen.root({
    super.key,
    required this.api,
    required this.view,
    this.downloads,
    this.categorySettings = const LibraryCategorySettings(),
    this.libraryScanService,
    this.navigationActions,
    this.platformCapabilities,
    this.sortPreferenceStore,
    LibraryBrowseState initialState = const LibraryBrowseState(),
    LibraryViewDensity? initialDensity,
    this.initialPreference,
    LibraryContentProfile? profile,
  }) : libraryRoot = view,
       initialState = initialPreference?.browseState ?? initialState,
       initialDensity = initialPreference?.density ?? initialDensity,
       ancestors = const [],
       viewSession = null,
       profile =
           profile ??
           LibraryContentProfile.fromCollectionType(view.collectionType),
       _pageKind = _LibraryBrowsePageKind.root;

  LibraryBrowseScreen.directory({
    super.key,
    required this.api,
    required this.view,
    this.downloads,
    this.categorySettings = const LibraryCategorySettings(),
    this.libraryScanService,
    this.navigationActions,
    this.platformCapabilities,
    this.initialState = const LibraryBrowseState.directory(),
    this.libraryRoot,
    this.ancestors = const [],
    this.sortPreferenceStore,
    this.viewSession,
    LibraryContentProfile? profile,
  }) : initialDensity = null,
       initialPreference = null,
       assert(initialState.scope == LibraryBrowseScope.directory),
       profile =
           profile ??
           LibraryContentProfile.fromCollectionType(view.collectionType),
       _pageKind = _LibraryBrowsePageKind.directory;

  LibraryBrowseScreen.facet({
    super.key,
    required this.api,
    required this.view,
    required LibraryFacet facet,
    this.downloads,
    this.categorySettings = const LibraryCategorySettings(),
    this.libraryScanService,
    this.navigationActions,
    this.platformCapabilities,
    this.sortPreferenceStore,
    this.viewSession,
    LibraryBrowseState? initialState,
    EmbyItem? libraryRoot,
    LibraryContentProfile? profile,
  }) : initialDensity = null,
       initialPreference = null,
       libraryRoot = libraryRoot ?? view,
       ancestors = const [],
       initialState = initialState ?? LibraryBrowseState.facet(facet),
       profile =
           profile ??
           LibraryContentProfile.fromCollectionType(view.collectionType),
       assert(
         initialState == null || initialState.scope == LibraryBrowseScope.facet,
       ),
       _pageKind = _LibraryBrowsePageKind.facet;

  final EmbyApi api;
  final EmbyItem view;
  final DownloadService? downloads;
  final LibraryCategorySettings categorySettings;
  final LibraryContentProfile profile;
  final LibraryLocalMediaScanService? libraryScanService;
  final HomeShellNavigationActions? navigationActions;
  final PlatformCapabilities? platformCapabilities;
  final EmbyItem? libraryRoot;
  final List<(String, Route<dynamic>)> ancestors;
  final LibrarySortPreferenceStore? sortPreferenceStore;
  final LibraryBrowseState initialState;
  final LibrarySortPreference? initialPreference;
  final LibraryViewDensity? initialDensity;
  final LibraryViewSession? viewSession;
  final _LibraryBrowsePageKind _pageKind;

  @override
  State<LibraryBrowseScreen> createState() => _LibraryBrowseScreenState();
}

extension on LibraryViewDensity {
  String get label => switch (this) {
    LibraryViewDensity.auto => '自动适配',
    LibraryViewDensity.poster => '竖版海报',
    LibraryViewDensity.landscape => '横版封面',
    LibraryViewDensity.compact => '紧凑网格',
    LibraryViewDensity.details => '详情列表',
  };
}

extension on LibraryBrowseScope {
  String get label => switch (this) {
    LibraryBrowseScope.media => '媒体',
    LibraryBrowseScope.directory => '目录',
    LibraryBrowseScope.genres => '分类',
    LibraryBrowseScope.tags => '标签',
    LibraryBrowseScope.favorites => '收藏',
    LibraryBrowseScope.facet => '媒体',
  };

  IconData get icon => switch (this) {
    LibraryBrowseScope.media => Icons.movie_outlined,
    LibraryBrowseScope.directory => Icons.folder_outlined,
    LibraryBrowseScope.genres => Icons.category_outlined,
    LibraryBrowseScope.tags => Icons.label_outline,
    LibraryBrowseScope.favorites => Icons.favorite_border,
    LibraryBrowseScope.facet => Icons.movie_outlined,
  };

  String get emptyTitle => switch (this) {
    LibraryBrowseScope.media => '这个媒体库是空的',
    LibraryBrowseScope.directory => '没有目录或媒体',
    LibraryBrowseScope.genres => '没有分类',
    LibraryBrowseScope.tags => '没有标签',
    LibraryBrowseScope.favorites => '还没有收藏的媒体',
    LibraryBrowseScope.facet => '该分类中没有媒体',
  };
}

extension on LibraryLocalMediaFilter {
  String get emptyTitle => switch (this) {
    LibraryLocalMediaFilter.all => '这个媒体库是空的',
    LibraryLocalMediaFilter.strm => '没有 STRM 媒体',
    LibraryLocalMediaFilter.regular => '没有普通媒体',
  };

  IconData get emptyIcon => switch (this) {
    LibraryLocalMediaFilter.all => Icons.movie_filter_outlined,
    LibraryLocalMediaFilter.strm => Icons.link_off_outlined,
    LibraryLocalMediaFilter.regular => Icons.movie_outlined,
  };
}

enum _LibraryMoreAction { refresh, reset, clearScan }

class _LibraryScopeBar extends StatelessWidget {
  const _LibraryScopeBar({
    required this.selected,
    required this.scopes,
    required this.onSelected,
  });

  final LibraryBrowseScope selected;
  final Set<LibraryBrowseScope> scopes;
  final ValueChanged<LibraryBrowseScope> onSelected;

  @override
  Widget build(BuildContext context) {
    final visibleScopes = LibraryBrowseScope.values
        .where(scopes.contains)
        .where((scope) => scope != LibraryBrowseScope.facet)
        .toList(growable: false);
    return Padding(
      key: const ValueKey('library-section-bar'),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final minWidth = constraints.hasBoundedWidth
              ? constraints.maxWidth
              : 0.0;
          return SingleChildScrollView(
            key: const ValueKey('library-section-scroll'),
            scrollDirection: Axis.horizontal,
            child: ConstrainedBox(
              constraints: BoxConstraints(minWidth: minWidth),
              child: Row(
                key: const ValueKey('library-section-content'),
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  for (final scope in visibleScopes) ...[
                    FilterChip(
                      key: ValueKey(
                        'library-section-${scope == LibraryBrowseScope.directory ? 'directories' : scope.name}',
                      ),
                      label: Text(scope.label),
                      selected: selected == scope,
                      showCheckmark: false,
                      onSelected: (isSelected) {
                        if (isSelected) onSelected(scope);
                      },
                    ),
                    if (scope != visibleScopes.last) const SizedBox(width: 8),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class _LibraryBrowseToolbar extends StatelessWidget {
  const _LibraryBrowseToolbar({
    required this.primaryResultLabel,
    required this.scanProgressLabel,
    required this.sortBy,
    required this.sortOrder,
    required this.showPlaybackActions,
    required this.canPlay,
    required this.showFilter,
    required this.filterSummary,
    required this.canReset,
    required this.canClearScan,
    required this.largeLayout,
    required this.videoOnly,
    required this.onPlayAll,
    required this.onShuffle,
    required this.onSortSelected,
    required this.onToggleSortOrder,
    required this.onShowFilter,
    required this.onMoreSelected,
    required this.density,
    required this.onDensitySelected,
  });

  final String primaryResultLabel;
  final String? scanProgressLabel;
  final LibrarySortBy sortBy;
  final LibrarySortOrder sortOrder;
  final bool showPlaybackActions;
  final bool canPlay;
  final bool showFilter;
  final String filterSummary;
  final bool canReset;
  final bool canClearScan;
  final bool largeLayout;
  final bool videoOnly;
  final VoidCallback onPlayAll;
  final VoidCallback onShuffle;
  final ValueChanged<LibrarySortBy> onSortSelected;
  final VoidCallback onToggleSortOrder;
  final VoidCallback onShowFilter;
  final ValueChanged<_LibraryMoreAction> onMoreSelected;
  final LibraryViewDensity? density;
  final ValueChanged<LibraryViewDensity>? onDensitySelected;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      key: const ValueKey('library-action-bar'),
      height: 64,
      child: largeLayout
          ? Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              child: Row(
                children: [
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: _buildSummaryRegion(context),
                    ),
                  ),
                  Expanded(flex: 4, child: _buildCenteredActionViewport()),
                  const Expanded(child: SizedBox()),
                ],
              ),
            )
          : LayoutBuilder(
              builder: (context, constraints) => SingleChildScrollView(
                key: const ValueKey('library-toolbar-scroll'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                scrollDirection: Axis.horizontal,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    minWidth: constraints.maxWidth > 28
                        ? constraints.maxWidth - 28
                        : 0,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _buildSummaryRegion(context),
                      const SizedBox(width: 8),
                      _buildActionGroup(context),
                    ],
                  ),
                ),
              ),
            ),
    );
  }

  Widget _buildSummaryRegion(BuildContext context) {
    return ConstrainedBox(
      key: const ValueKey('library-toolbar-summary-region'),
      constraints: BoxConstraints(
        minWidth: largeLayout ? 150 : 56,
        maxWidth: largeLayout ? 230 : 88,
      ),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerLeft,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              primaryResultLabel,
              key: const ValueKey('library-result-summary'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (scanProgressLabel case final progress?)
              Text(
                progress,
                key: const ValueKey('library-scan-progress'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: Theme.of(
                    context,
                  ).colorScheme.onSurfaceVariant.withValues(alpha: 0.78),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildCenteredActionViewport() {
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        key: const ValueKey('library-toolbar-scroll'),
        scrollDirection: Axis.horizontal,
        child: ConstrainedBox(
          constraints: BoxConstraints(minWidth: constraints.maxWidth),
          child: Align(
            alignment: Alignment.center,
            child: _buildActionGroup(context),
          ),
        ),
      ),
    );
  }

  Widget _buildActionGroup(BuildContext context) {
    final densityButton = switch (density) {
      final activeDensity? => PopupMenuButton<LibraryViewDensity>(
        key: const ValueKey('library-density-button'),
        tooltip: '切换浏览视图',
        icon: Icon(
          activeDensity == LibraryViewDensity.details
              ? Icons.view_list_outlined
              : Icons.grid_view,
        ),
        enabled: onDensitySelected != null,
        initialValue: activeDensity,
        onSelected: onDensitySelected,
        itemBuilder: (_) => [
          for (final option in LibraryViewDensity.values)
            PopupMenuItem(
              key: ValueKey('library-density-${option.name}'),
              value: option,
              child: Text(option.label),
            ),
        ],
      ),
      null => null,
    };
    return Row(
      key: const ValueKey('library-toolbar-action-group'),
      mainAxisSize: MainAxisSize.min,
      children: [
        if (showPlaybackActions) ...[
          _toolbarCommand(
            key: const ValueKey('library-play-all-button'),
            icon: Icons.play_arrow,
            label: videoOnly ? '播放视频' : '播放全部',
            enabled: canPlay,
            onPressed: onPlayAll,
          ),
          _toolbarCommand(
            key: const ValueKey('library-shuffle-button'),
            icon: Icons.shuffle,
            label: videoOnly ? '随机视频' : '随机播放',
            enabled: canPlay,
            onPressed: onShuffle,
          ),
        ],
        LibraryResultSortMenu(
          sortBy: sortBy,
          largeLayout: largeLayout,
          onSelected: onSortSelected,
        ),
        LibraryResultSortDirection(
          sortOrder: sortOrder,
          onPressed: onToggleSortOrder,
        ),
        if (showFilter)
          _toolbarCommand(
            key: const ValueKey('library-filter-button'),
            icon: filterSummary == '筛选' ? Icons.filter_list : Icons.filter_alt,
            label: filterSummary,
            enabled: true,
            onPressed: onShowFilter,
          ),
        if (largeLayout && densityButton != null) densityButton,
        PopupMenuButton<_LibraryMoreAction>(
          key: const ValueKey('library-more-button'),
          tooltip: '更多',
          icon: const Icon(Icons.more_horiz),
          onSelected: onMoreSelected,
          itemBuilder: (context) => [
            const PopupMenuItem(
              key: ValueKey('library-more-refresh'),
              value: _LibraryMoreAction.refresh,
              child: ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(Icons.refresh),
                title: Text('刷新'),
              ),
            ),
            if (canReset)
              const PopupMenuItem(
                key: ValueKey('library-more-reset'),
                value: _LibraryMoreAction.reset,
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.restart_alt),
                  title: Text('重置筛选和排序'),
                ),
              ),
            if (canClearScan)
              const PopupMenuItem(
                key: ValueKey('library-more-clear-scan'),
                value: _LibraryMoreAction.clearScan,
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.cleaning_services_outlined),
                  title: Text('清理扫描缓存'),
                ),
              ),
          ],
        ),
        if (!largeLayout && densityButton != null) densityButton,
      ],
    );
  }

  Widget _toolbarCommand({
    required Key key,
    required IconData icon,
    required String label,
    required bool enabled,
    required VoidCallback onPressed,
  }) {
    if (largeLayout) {
      return TextButton.icon(
        key: key,
        onPressed: enabled ? onPressed : null,
        icon: Icon(icon),
        label: Text(label, maxLines: 1),
      );
    }
    return IconButton(
      key: key,
      tooltip: enabled ? label : '统计完成后可用',
      onPressed: enabled ? onPressed : null,
      constraints: const BoxConstraints.tightFor(width: 40, height: 40),
      padding: EdgeInsets.zero,
      icon: Icon(icon),
    );
  }
}

enum _LibraryPlaybackPreparationStatus { ready, cancelled, empty, failed }

class _LibraryPlaybackPreparationResult {
  const _LibraryPlaybackPreparationResult(this.status, [this.queue]);

  final _LibraryPlaybackPreparationStatus status;
  final LazyLibraryPlaybackQueue? queue;
}

class _LibraryPlaybackPreparationDialog extends StatefulWidget {
  const _LibraryPlaybackPreparationDialog({
    required this.prepare,
    required this.onFailure,
  });

  final Future<LazyLibraryPlaybackQueue?> Function(
    LibraryPlaybackCancellation cancellation,
    LibraryPlaybackProgressCallback onProgress,
  )
  prepare;
  final void Function(Object error, StackTrace stackTrace) onFailure;

  @override
  State<_LibraryPlaybackPreparationDialog> createState() =>
      _LibraryPlaybackPreparationDialogState();
}

class _LibraryPlaybackPreparationDialogState
    extends State<_LibraryPlaybackPreparationDialog> {
  final _cancellation = LibraryPlaybackCancellation();
  LibraryPlaybackPreparationProgress? _progress;
  bool _cancelling = false;

  @override
  void initState() {
    super.initState();
    unawaited(_prepare());
  }

  Future<void> _prepare() async {
    try {
      final queue = await widget.prepare(_cancellation, (progress) {
        if (mounted) setState(() => _progress = progress);
      });
      if (!mounted) return;
      Navigator.of(context).pop(
        _LibraryPlaybackPreparationResult(
          queue == null
              ? _LibraryPlaybackPreparationStatus.empty
              : _LibraryPlaybackPreparationStatus.ready,
          queue,
        ),
      );
    } on LibraryPlaybackCancelled {
      if (mounted) {
        Navigator.of(context).pop(
          const _LibraryPlaybackPreparationResult(
            _LibraryPlaybackPreparationStatus.cancelled,
          ),
        );
      }
    } catch (error, stackTrace) {
      widget.onFailure(error, stackTrace);
      if (mounted) {
        Navigator.of(context).pop(
          const _LibraryPlaybackPreparationResult(
            _LibraryPlaybackPreparationStatus.failed,
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final progress = _progress;
    final total = progress?.totalCount;
    final scanned = progress?.rawScannedCount ?? 0;
    return AlertDialog(
      title: const Text('正在准备播放队列'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(),
          const SizedBox(height: 16),
          Text(total == null ? '正在读取完整结果' : '已读取 $scanned/$total 项'),
        ],
      ),
      actions: [
        TextButton(
          key: const ValueKey('library-playback-prepare-cancel'),
          onPressed: _cancelling
              ? null
              : () {
                  setState(() => _cancelling = true);
                  _cancellation.cancel();
                },
          child: Text(_cancelling ? '正在取消' : '取消'),
        ),
      ],
    );
  }
}

class _LibraryFacetCard extends StatelessWidget {
  const _LibraryFacetCard({
    super.key,
    required this.item,
    required this.icon,
    required this.imageRequest,
    required this.onTap,
  });

  final EmbyItem item;
  final IconData icon;
  final EmbyImageRequest? imageRequest;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: '打开${item.name}',
      child: Card(
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (imageRequest != null)
                EmbyImage(request: imageRequest)
              else
                ColoredBox(
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  child: Icon(icon, size: 42),
                ),
              const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Color(0x00000000), Color(0xD9000000)],
                  ),
                ),
              ),
              Positioned(
                left: 12,
                right: 12,
                bottom: 10,
                child: Row(
                  children: [
                    Icon(icon, size: 20, color: Colors.white),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        item.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _LibraryBrowseScreenState extends State<LibraryBrowseScreen>
    implements LibraryBrowseDebugState {
  static const _pageSize = 60;
  static const _scrollTolerance = 0.5;

  final _controller = ScrollController();
  final _grid = LibraryUnplayedGrid();
  int _scrollRevision = 0;
  final List<EmbyItem> _items = [];
  final Set<String> _seenItemIds = {};
  late final LibraryScrollPositionController _positionController;
  late final RealtimeRefreshBinding _realtimeRefresh;
  late final BrowseRefreshBinding _browseRefresh;
  late LibraryBrowseState _state;
  late LibrarySortPreference _rootPreference;

  bool _loading = false;
  Future<void>? _activeLoad;
  int? _activeLoadGeneration;
  Future<void>? _activeReload;
  int? _reloadGeneration;
  _LibraryQuerySnapshot? _reloadDisplaySnapshot;
  _LibraryPositionRestore? _pendingPositionRestore;
  bool _hasMore = true;
  bool _loadFailed = false;
  bool _pendingRealtimeLibraryRefresh = false;
  bool _pendingRealtimeUserDataRefreshAll = false;
  final Set<String> _pendingRealtimeUserDataIds = {};
  int _nextStartIndex = 0;
  int? _totalCount;
  bool _resultTotalDirty = false;
  bool _reportedTotalBelowLoaded = false;
  int _generation = 0;
  final _folderCounts = <String, Future<int?>>{};
  final _folderStatuses = <String, Future<LibraryWatchStatus?>>{};
  final _countWorkers = List.filled(3, Future<void>.value());
  int _nextCountWorker = 0;
  int _paginationRevision = 0;
  int _positionGeneration = 0;
  int _scrollSuppressionGeneration = 0;
  bool _suppressPositionNotifications = false;
  SliverConstraints? _latestGridConstraints;
  LibraryGridGeometry? _latestGridGeometry;
  LibraryScanKey? _activeScanKey;
  LibraryLocalScanSnapshot? _scanSnapshot;
  int _localScanRestoreToken = 0;
  double? _pendingLocalScanRestoreOffset;
  int? _pendingLocalScanRestoreGeneration;
  int? _pendingLocalScanRestoreToken;
  bool _preparingPlaybackQueue = false;
  bool _openingFolderVideo = false;
  late LibraryViewSession _viewSession;
  late int _viewRevision;
  bool _loadingDensity = false;

  LibraryViewDensity get _density => _viewSession.density;

  void _initializeViewSession() {
    final inherited = widget.viewSession;
    final initial = widget.initialDensity;
    _viewSession =
        inherited ?? LibraryViewSession(initial ?? LibraryViewDensity.auto);
    _viewRevision = _viewSession.revision;
    final rootId = widget.libraryRoot?.id;
    _loadingDensity =
        inherited == null &&
        initial == null &&
        rootId != null &&
        rootId.trim().isNotEmpty &&
        widget.sortPreferenceStore != null;
    if (_loadingDensity) unawaited(_restoreDensity(rootId!));
  }

  Future<void> _restoreDensity(String rootId) async {
    final session = _viewSession;
    final scope = widget.api.scope;
    final preference = await restoreLibraryRootPreference(
      api: widget.api,
      libraryId: rootId,
      store: widget.sortPreferenceStore,
    );
    if (!mounted ||
        !identical(_viewSession, session) ||
        widget.api.scope != scope ||
        widget.libraryRoot?.id != rootId) {
      return;
    }
    setState(() {
      session.density = preference.density;
      _loadingDensity = false;
    });
  }

  void _changeDensity(LibraryViewDensity density) {
    if (density == _density && density != LibraryViewDensity.auto) return;
    _viewSession.select(density);
    _syncViewDensity();
    unawaited(_saveDensity(density));
  }

  void _syncViewDensity() {
    if (!mounted || _viewRevision == _viewSession.revision) return;
    final geometry = _latestGridGeometry;
    final constraints = _latestGridConstraints;
    String? anchor;
    if (geometry != null && constraints != null) {
      final slot = geometry
          .getLayout(constraints)
          .getMinChildIndexForScrollOffset(_visibleGridStart(constraints));
      final index = _grid.slots.cardForSlot(slot);
      if (index != null && index < _grid.cards.length) {
        anchor = _grid.cards[index].id;
      }
    }
    setState(() => _viewRevision = _viewSession.revision);
    final suppressionGeneration = ++_scrollSuppressionGeneration;
    _suppressPositionNotifications = true;
    _scheduleViewerPositionRestore(anchor, viewRevision: _viewRevision);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || suppressionGeneration != _scrollSuppressionGeneration) {
        return;
      }
      _suppressPositionNotifications = false;
    });
  }

  Future<void> _saveDensity(LibraryViewDensity density) async {
    final store = widget.sortPreferenceStore;
    final rootId = widget.libraryRoot?.id.trim();
    if (store == null || rootId == null || rootId.isEmpty) return;
    try {
      await store.updateDensity(widget.api.scope, rootId, density);
    } catch (error, stackTrace) {
      DiagnosticLog.instance.error(
        'library',
        'Failed to save library view preference',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  @override
  List<String> get debugLoadedItemIds =>
      List<String>.unmodifiable(_items.map((item) => item.id));

  @override
  int get debugNextStartIndex => _nextStartIndex;

  @override
  int? get debugTotalCount => _totalCount;

  @override
  bool get debugTotalDirty => _resultTotalDirty;

  @override
  bool get debugHasMore => _hasMore;

  @override
  bool get debugLoadFailed => _loadFailed;

  @override
  bool get debugLoading => _loading;

  @override
  int get debugGeneration => _generation;

  @override
  String get debugQueryFingerprint => _photoQueryFingerprint(_state);

  @override
  Future<void> debugRefresh() => _refresh();

  bool get _isRoot => widget._pageKind == _LibraryBrowsePageKind.root;

  bool get _isSubdirectory =>
      widget._pageKind == _LibraryBrowsePageKind.directory;

  String get _preferenceKey {
    final id = widget.view.id.trim();
    return _isSubdirectory && id.isNotEmpty ? 'directory:$id' : id;
  }

  Set<LibraryBrowseScope> get _visibleScopes =>
      widget.profile.visibleScopes(widget.categorySettings);

  Set<LibraryBrowseScope> get _allowedScopesForPage =>
      widget._pageKind == _LibraryBrowsePageKind.directory
      ? const {LibraryBrowseScope.directory}
      : _visibleScopes;

  Set<LibraryMediaType> get _visibleMediaTypes =>
      widget.profile.visibleMediaTypes(widget.categorySettings);

  bool get _isMediaScope => _state.scope.supportsMediaFilters;

  bool get _localSourceFilterAvailable =>
      widget.profile.supportsLocalSourceFilter &&
      (widget.libraryScanService?.isAvailable ?? false);

  bool get _usesLocalScan => _state.localFilter != LibraryLocalMediaFilter.all;

  bool get _isReloadingCurrentGeneration => _reloadGeneration == _generation;

  List<EmbyItem> get _displayItems => _reloadDisplaySnapshot?.items ?? _items;

  LibraryPaginationStrategy get _paginationStrategy =>
      libraryPaginationStrategyFor(_state);

  bool get _positionEnabled => _displayItems.isNotEmpty;

  bool get _unplayed => _state.playedFilter == LibraryPlayedFilter.unplayed;

  bool get _alphabetEnabled => _state.alphabetEnabled;

  PlatformCapabilities get _platformCapabilities =>
      widget.platformCapabilities ?? PlatformCapabilities.current();

  List<LibraryMediaType> get _filterMediaTypes =>
      widget.profile.kind == LibraryContentProfileKind.photos
      ? const [LibraryMediaType.all]
      : LibraryMediaType.values
            .where(_visibleMediaTypes.contains)
            .toList(growable: false);

  bool get _showFilter =>
      _state.scope.supportsFiltering &&
      (_filterMediaTypes.length > 1 ||
          _localSourceFilterAvailable ||
          widget.profile.supportsPlayedFilter);

  String get _filterSummary {
    final labels = <String>[
      if (_state.mediaType != LibraryMediaType.all) _state.mediaType.label,
      if (_state.localFilter != LibraryLocalMediaFilter.all)
        _state.localFilter.label,
      if (_state.playedFilter != LibraryPlayedFilter.all)
        libraryPlayedFilterLabel(
          _state.playedFilter,
          photoOnly:
              _state.mediaType == LibraryMediaType.photo ||
              widget.profile.kind == LibraryContentProfileKind.photos,
          directory: _state.scope == LibraryBrowseScope.directory,
        ),
      if (_state.pathFilter.isActive) _state.pathFilter.summary,
    ];
    return labels.isEmpty ? '筛选' : '筛选 · ${labels.join(' · ')}';
  }

  bool _isLargeIPadLandscape(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    return _platformCapabilities.targetDeviceFamily == 'iPad' &&
        size.width > size.height &&
        size.shortestSide >= 600;
  }

  List<EmbyItem> get _playableItems =>
      _items.where((item) => item.isPlayable).toList(growable: false);

  bool get _canPlayCompleteResult =>
      !_preparingPlaybackQueue &&
      !_isReloadingCurrentGeneration &&
      !_loadFailed &&
      !_resultTotalDirty &&
      canPlayCompleteLibraryResult(
        state: _state,
        profile: widget.profile,
        playableLoadedCount: _playableItems.length,
        hasMore: _hasMore,
        localScan: _scanSnapshot,
      );

  LibraryLocalScanStatus get _scanStatus {
    if (!_usesLocalScan) {
      return LibraryLocalScanStatus.inactive;
    }
    final snapshot = _scanSnapshot;
    if (snapshot?.safeError == LibraryScanErrorKind.paginationStalled) {
      return LibraryLocalScanStatus.paginationStalled;
    }
    if (snapshot == null || snapshot.safeError != null) {
      return LibraryLocalScanStatus.interrupted;
    }
    return switch (snapshot.status) {
      LibraryScanStatus.complete => LibraryLocalScanStatus.complete,
      LibraryScanStatus.queued ||
      LibraryScanStatus.scanning ||
      LibraryScanStatus.paused => LibraryLocalScanStatus.scanning,
      LibraryScanStatus.cancelled => LibraryLocalScanStatus.interrupted,
    };
  }

  bool get _filtersPagesLocally =>
      (_state.pathFilter.isActive && !_usesLocalScan) ||
      (_state.scope == LibraryBrowseScope.directory &&
          (_state.mediaType != LibraryMediaType.all ||
              _state.playedFilter != LibraryPlayedFilter.all));

  LibraryResultStatistics get _statistics => LibraryResultStatistics(
    state: _state,
    loadedCount: _displayItems.length,
    totalCount: _filtersPagesLocally
        ? (_reloadDisplaySnapshot?.hasMore ?? _hasMore) ||
                  (_reloadDisplaySnapshot?.loadFailed ?? _loadFailed)
              ? null
              : _displayItems.length
        : _usesLocalScan && _scanStatus == LibraryLocalScanStatus.complete
        ? _items.length
        : _reloadDisplaySnapshot == null
        ? _totalCount
        : _reloadDisplaySnapshot!.totalCount,
    scannedCount:
        _scanSnapshot?.scannedRawCount ??
        _reloadDisplaySnapshot?.nextStartIndex ??
        _nextStartIndex,
    sourceTotalCount: _scanSnapshot?.sourceTotalCount,
    scanStatus: _scanStatus,
    dirty: _usesLocalScan
        ? _scanSnapshot?.dirty ?? false
        : _reloadDisplaySnapshot?.totalDirty ?? _resultTotalDirty,
    unknownClassificationCount: _scanSnapshot?.unknownCount ?? 0,
  );

  bool get _usesPhotoCards =>
      _isMediaScope &&
      (_state.mediaType == LibraryMediaType.photo ||
          widget.profile.kind == LibraryContentProfileKind.photos);

  bool get _usesMixedCards =>
      _isMediaScope &&
      !_usesPhotoCards &&
      _state.mediaType == LibraryMediaType.all &&
      widget.profile.allowedMediaTypes.contains(LibraryMediaType.photo);

  bool get _showsDensityControl =>
      _state.scope == LibraryBrowseScope.directory || _isMediaScope;

  LibraryViewDensity get _selectedGridDensity =>
      _showsDensityControl ? _density : LibraryViewDensity.poster;

  LibraryViewDensity _mediaGridDensity(BuildContext context) {
    if (_density != LibraryViewDensity.auto) return _density;
    final resolved = _viewSession.automaticLayout;
    if (resolved != null) return resolved;
    if (_loadingDensity ||
        _displayItems.isEmpty ||
        ModalRoute.isCurrentOf(context) == false) {
      return LibraryViewDensity.poster;
    }
    final ratios = _displayItems
        .take(_pageSize)
        .map((item) => item.primaryImageAspectRatio)
        .whereType<double>()
        .where((ratio) => ratio.isFinite && ratio > 0)
        .toList(growable: false);
    final collectionType = widget.libraryRoot?.collectionType
        ?.trim()
        .toLowerCase();
    final landscape = ratios.length >= 5
        ? ratios.where((ratio) => ratio >= 1.2).length * 5 >= ratios.length * 3
        : collectionType == 'homevideos' || collectionType == 'musicvideos';
    final layout = landscape
        ? LibraryViewDensity.landscape
        : LibraryViewDensity.poster;
    return _viewSession.automaticLayout = layout;
  }

  LibraryGridGeometry _mediaGridGeometry(
    BuildContext context,
    bool largeIPadLandscape,
    LibraryViewDensity density,
  ) {
    if (_usesPhotoCards) {
      return largeIPadLandscape
          ? libraryIPadPhotoGridGeometry
          : libraryPhotoGridGeometry;
    }
    if (_usesMixedCards) {
      return largeIPadLandscape
          ? libraryIPadMixedGridGeometry
          : libraryMixedGridGeometry;
    }
    if (density == LibraryViewDensity.landscape) {
      return LibraryLandscapeGridGeometry(
        crossAxisCount: largeIPadLandscape ? 4 : null,
        metadataHeight: MediaLandscapeCard.minimumMetadataHeight(context),
      );
    }
    if (!largeIPadLandscape) return _adaptivePosterGridGeometry(context);
    final textScaler = MediaQuery.textScalerOf(context);
    final base = libraryIPadMediaGridGeometry;
    return libraryIPadMediaGridGeometryForViewport(
      availableWidth:
          MediaQuery.sizeOf(context).width - base.padding.horizontal,
      titleLineHeight: textScaler.scale(13) * 1.2,
      subtitleLineHeight: textScaler.scale(11) * 1.2,
    );
  }

  LibraryGridGeometry _adaptivePosterGridGeometry(
    BuildContext context, {
    LibraryMediaGridGeometry base = libraryMediaGridGeometry,
  }) {
    return LibraryMediaGridGeometry(
      maxCrossAxisExtent: base.maxCrossAxisExtent,
      childAspectRatio: base.childAspectRatio,
      posterMetadataHeight: MediaPosterCard.minimumMetadataHeight(context),
    );
  }

  LibraryGridGeometry _gridGeometry(
    BuildContext context,
    bool largeIPadLandscape,
  ) {
    if (_selectedGridDensity == LibraryViewDensity.details) {
      final scaler = MediaQuery.textScalerOf(context);
      final textTheme = Theme.of(context).textTheme;
      final textHeight =
          (scaler.scale(textTheme.titleSmall?.fontSize ?? 14) * 2 +
              scaler.scale(textTheme.bodySmall?.fontSize ?? 12)) *
          1.3;
      return LibraryMediaGridGeometry(
        crossAxisCount: 1,
        mainAxisExtent: math.max(88, textHeight.ceilToDouble() + 21),
        mainAxisSpacing: 4,
      );
    }
    if (_selectedGridDensity == LibraryViewDensity.compact) {
      if (_state.scope == LibraryBrowseScope.directory || _usesMixedCards) {
        return const LibraryMixedGridGeometry(
          maxCrossAxisExtent: 170,
          childAspectRatio: 1,
        );
      }
      if (_usesPhotoCards) {
        return const LibraryPhotoGridGeometry(maxCrossAxisExtent: 140);
      }
      return _adaptivePosterGridGeometry(
        context,
        base: const LibraryMediaGridGeometry(
          maxCrossAxisExtent: 135,
          childAspectRatio: .43,
        ),
      );
    }
    return switch (_state.scope) {
      LibraryBrowseScope.directory =>
        largeIPadLandscape
            ? libraryIPadDirectoryGridGeometry
            : libraryDirectoryGridGeometry,
      LibraryBrowseScope.genres || LibraryBrowseScope.tags =>
        largeIPadLandscape
            ? libraryIPadFacetGridGeometry
            : libraryFacetGridGeometry,
      LibraryBrowseScope.media ||
      LibraryBrowseScope.favorites ||
      LibraryBrowseScope.facet => _mediaGridGeometry(
        context,
        largeIPadLandscape,
        _usesPhotoCards || _usesMixedCards
            ? LibraryViewDensity.poster
            : _mediaGridDensity(context),
      ),
    };
  }

  @override
  void initState() {
    super.initState();
    _initializeViewSession();
    _rootPreference =
        widget.initialPreference ??
        LibrarySortPreference(
          scope: widget.initialState.scope,
          mediaPathFilter: widget.initialState.pathFilter,
          sortBy: widget.initialState.sortBy,
          sortOrder: widget.initialState.sortOrder,
          directoryMediaType:
              widget.initialState.scope == LibraryBrowseScope.directory
              ? widget.initialState.mediaType
              : LibraryMediaType.all,
          directoryPlayedFilter:
              widget.initialState.scope == LibraryBrowseScope.directory
              ? widget.initialState.playedFilter
              : LibraryPlayedFilter.all,
        );
    _state = _restoreAvailableFilters(widget.initialState);
    if (_isRoot && _state.scope.supportsSorting) {
      _state = _state.copyWith(
        pathFilter: _state.scope.supportsMediaFilters
            ? _rootPreference.mediaPathFilter
            : null,
        sortBy: _rootPreference.sortBy,
        sortOrder: _rootPreference.sortOrder,
      );
    }
    _positionController = LibraryScrollPositionController();
    _controller.addListener(_onScroll);
    widget.libraryScanService?.addListener(_onLibraryScanChanged);
    _browseRefresh = BrowseRefreshBinding(
      state: widget.api.browseState,
      refresh: _refreshPreservingPosition,
    );
    _realtimeRefresh = RealtimeRefreshBinding(
      client: widget.api.realtime,
      refresh: _refreshRealtime,
      shouldRefresh: (event) {
        if (event is EmbyLibraryChanged) {
          _pendingRealtimeLibraryRefresh = true;
          return true;
        }
        if (event is EmbyUserDataChanged &&
            event.userId == widget.api.session.userId) {
          if (event.itemIds.isEmpty) {
            _pendingRealtimeUserDataRefreshAll = true;
          } else {
            _pendingRealtimeUserDataIds.addAll(event.itemIds);
          }
          return true;
        }
        return false;
      },
    );
    if (_isSubdirectory && widget.sortPreferenceStore != null) {
      unawaited(_restoreDirectory());
    } else {
      _startCurrentResultLoad();
    }
  }

  Future<void> _restoreDirectory() async {
    final generation = _generation;
    _loading = true;
    final preference = await restoreLibraryRootPreference(
      api: widget.api,
      libraryId: _preferenceKey,
      store: widget.sortPreferenceStore,
    );
    if (!mounted || generation != _generation) return;
    setState(() {
      _loading = false;
      // Without an explicit preference keep the state inherited from the parent.
      if (preference.scope == LibraryBrowseScope.directory) {
        _state = _restoreAvailableFilters(preference.browseState);
      }
    });
    _startCurrentResultLoad();
  }

  LibraryBrowseState _restoreAvailableFilters(LibraryBrowseState state) {
    final next = reduceLibraryBrowseState(state, _capabilitiesEvent());
    // Search can open this folder without knowing it belongs to a photo library.
    if (next.scope != LibraryBrowseScope.directory ||
        widget.profile.kind != LibraryContentProfileKind.photos) {
      return next;
    }
    return next.copyWith(
      mediaType: LibraryMediaType.all,
      playedFilter: next.playedFilter == LibraryPlayedFilter.inProgress
          ? LibraryPlayedFilter.all
          : next.playedFilter,
    );
  }

  @override
  void didUpdateWidget(covariant LibraryBrowseScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.api.scope != widget.api.scope ||
        oldWidget.libraryRoot?.id != widget.libraryRoot?.id ||
        oldWidget.sortPreferenceStore != widget.sortPreferenceStore ||
        oldWidget.viewSession != widget.viewSession) {
      _initializeViewSession();
    }
    if (!identical(oldWidget.libraryScanService, widget.libraryScanService)) {
      _cancelPendingLocalScanPositionRestore();
      oldWidget.libraryScanService?.removeListener(_onLibraryScanChanged);
      widget.libraryScanService?.addListener(_onLibraryScanChanged);
      final previousState = _state;
      _dispatch(_capabilitiesEvent());
      if (_state == previousState) {
        _activeScanKey = null;
        _scanSnapshot = null;
        _startCurrentResultLoad();
      }
      return;
    }
    if (!_isRoot || oldWidget.categorySettings == widget.categorySettings) {
      return;
    }
    final settings = widget.categorySettings;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_isRoot || widget.categorySettings != settings) return;
      _dispatch(_capabilitiesEvent());
    });
  }

  LibraryCapabilitiesChanged _capabilitiesEvent() => LibraryCapabilitiesChanged(
    allowedScopes: _allowedScopesForPage,
    allowedMediaTypes: _visibleMediaTypes,
    supportsPlayedFilter: widget.profile.supportsPlayedFilter,
    supportsLocalSourceFilter: _localSourceFilterAvailable,
  );

  @override
  void dispose() {
    _generation++;
    _reloadGeneration = null;
    _activeReload = null;
    _controller
      ..removeListener(_onScroll)
      ..dispose();
    widget.libraryScanService?.removeListener(_onLibraryScanChanged);
    _positionController.dispose();
    _browseRefresh.dispose();
    unawaited(_realtimeRefresh.dispose());
    super.dispose();
  }

  void _onScroll() {
    if (_suppressPositionNotifications ||
        _usesLocalScan ||
        _isReloadingCurrentGeneration ||
        _pendingPositionRestore != null ||
        _loadFailed) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _suppressPositionNotifications ||
          !_controller.hasClients ||
          _usesLocalScan ||
          _isReloadingCurrentGeneration ||
          _pendingPositionRestore != null ||
          _loadFailed ||
          _controller.position.extentAfter >= 700) {
        return;
      }
      unawaited(_loadMore());
    });
  }

  bool _onScrollNotification(ScrollNotification notification) {
    if (_suppressPositionNotifications ||
        !_positionEnabled ||
        notification.depth != 0 ||
        notification.metrics.axis != Axis.vertical) {
      return false;
    }
    // A delayed response has no authority to undo a newer scroll.
    if (notification is ScrollUpdateNotification &&
        (notification.dragDetails != null ||
            _controller.position.userScrollDirection != ScrollDirection.idle)) {
      _keepNewPosition(notification.metrics.pixels);
    }
    if (notification is ScrollStartNotification) {
      _positionController.onScrollStart();
    } else if (notification is ScrollUpdateNotification ||
        notification is OverscrollNotification) {
      _positionController.onScrollUpdate();
    } else if (notification is ScrollEndNotification) {
      _positionController.onScrollEnd();
    }
    return false;
  }

  void _keepNewPosition(double pixels) {
    _scrollRevision++;
    _pendingPositionRestore = null;
    if (_hasPendingLocalScanPositionRestore) {
      _pendingLocalScanRestoreOffset = pixels;
    }
  }

  void _schedulePositionUpdate({
    required SliverConstraints constraints,
    required LibraryGridGeometry geometry,
  }) {
    final generation = _positionGeneration;
    final statistics = _statistics;
    final slots = _grid.slots;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || generation != _positionGeneration || !_positionEnabled) {
        return;
      }
      _positionController.updateLayout(
        constraints: constraints,
        loadedCount: _displayItems.length,
        totalCount: statistics.effectiveTotal,
        geometry: geometry,
        slots: slots,
      );
    });
  }

  void _clearPosition({bool scrollToTop = false}) {
    _positionGeneration++;
    if (scrollToTop && _controller.hasClients && _controller.offset != 0) {
      _controller.jumpTo(0);
    }
    _positionController.clear();
  }

  void _schedulePendingPositionRestore() {
    final restore = _pendingPositionRestore;
    if (restore == null || _isReloadingCurrentGeneration) return;
    // An obscured route can rebuild without laying out its grid. Only restore
    // after the replacement sliver has laid out, so its extent is current.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          restore.generation != _generation ||
          !identical(restore, _pendingPositionRestore) ||
          !_controller.hasClients) {
        return;
      }
      _pendingPositionRestore = null;
      final position = _controller.position;
      final targetOffset = restore.offset
          .clamp(position.minScrollExtent, position.maxScrollExtent)
          .toDouble();
      _suppressPositionNotifications = true;
      try {
        if ((targetOffset - position.pixels).abs() > _scrollTolerance) {
          _controller.jumpTo(targetOffset);
        }
      } finally {
        _suppressPositionNotifications = false;
        _clearPosition();
      }
    });
  }

  double _visibleGridStart(SliverConstraints constraints) =>
      constraints.scrollOffset + math.max(0, constraints.overlap);

  void _scheduleViewerPositionRestore(
    String? mediaId, {
    int? viewRevision,
    int? scrollRevision,
  }) {
    if (mediaId == null || mediaId.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !_controller.hasClients ||
          (scrollRevision != null && scrollRevision != _scrollRevision) ||
          (viewRevision != null && viewRevision != _viewRevision)) {
        return;
      }
      final targetIndex = _grid.cards.indexWhere((item) => item.id == mediaId);
      final constraints = _latestGridConstraints;
      final geometry = _latestGridGeometry;
      if (targetIndex < 0 || constraints == null || geometry == null) return;

      final targetGeometry = geometry
          .getLayout(constraints)
          .getGeometryForChildIndex(_grid.slots.slotForCard(targetIndex));
      final visibleStart = _visibleGridStart(constraints);
      final visibleEnd =
          constraints.scrollOffset + constraints.remainingPaintExtent;
      final targetStart = targetGeometry.scrollOffset;
      final targetEnd = targetStart + targetGeometry.mainAxisExtent;
      final overlapsVisibleRange =
          targetEnd > visibleStart + _scrollTolerance &&
          targetStart < visibleEnd - _scrollTolerance;
      if (overlapsVisibleRange) return;

      final gridGlobalOrigin = constraints.precedingScrollExtent;
      final targetOffset =
          (gridGlobalOrigin + targetStart - math.max(0, constraints.overlap))
              .clamp(
                _controller.position.minScrollExtent,
                _controller.position.maxScrollExtent,
              )
              .toDouble();
      if ((targetOffset - _controller.offset).abs() <= _scrollTolerance) {
        return;
      }
      final suppressionGeneration = ++_scrollSuppressionGeneration;
      _suppressPositionNotifications = true;
      try {
        _controller.jumpTo(targetOffset);
      } catch (_) {
        if (suppressionGeneration == _scrollSuppressionGeneration) {
          _suppressPositionNotifications = false;
        }
        rethrow;
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || suppressionGeneration != _scrollSuppressionGeneration) {
          return;
        }
        _suppressPositionNotifications = false;
      });
    });
  }

  Future<void> _loadMore({int? expectedGeneration}) {
    final generation = expectedGeneration ?? _generation;
    if (!mounted || generation != _generation || !_hasMore) {
      return Future.value();
    }
    final activeLoad = _activeLoad;
    if (_loading && _activeLoadGeneration == generation && activeLoad != null) {
      return activeLoad;
    }
    final load = _performLoadMore(generation);
    _activeLoad = load;
    _activeLoadGeneration = generation;
    return load;
  }

  Future<void> _performLoadMore(int generation) async {
    if (_usesLocalScan) return;
    if (_paginationStrategy == LibraryPaginationStrategy.identityRescan) {
      await _performIdentityRescanLoad(generation);
      return;
    }
    await _performStableOffsetLoad(generation);
  }

  Future<void> _performStableOffsetLoad(int generation) async {
    final revision = _paginationRevision;
    final startIndex = _nextStartIndex;
    setState(() {
      _loading = true;
      _loadFailed = false;
    });
    try {
      final incomingItems = <EmbyItem>[];
      final incomingIds = <String>{};
      var requestStartIndex = startIndex;
      var requestTotalCount = _totalCount;
      var requestDirty = _resultTotalDirty;
      late LibraryRawPageCursorUpdate cursor;
      do {
        final page = await _requestPage(requestStartIndex);
        if (!mounted || generation != _generation) return;
        if (revision != _paginationRevision) {
          setState(() => _loading = false);
          return;
        }
        cursor = advanceLibraryRawPageCursor(
          currentStartIndex: requestStartIndex,
          currentTotalCount: requestTotalCount,
          reportedTotalCount: page.totalRecordCount,
          rawItemCount: page.rawItemCount,
          pageSize: _pageSize,
          dirty: requestDirty,
        );
        for (final item in page.items) {
          if (!_seenItemIds.contains(item.id) && incomingIds.add(item.id)) {
            incomingItems.add(item);
          }
        }
        requestStartIndex = cursor.nextStartIndex;
        requestTotalCount = cursor.totalCount;
        requestDirty = cursor.dirty;
        _recordCursorDiagnostics(cursor);
        // A narrow path can match just a handful of titles in a large library.
        // Show the first matches while the initial grid continues filling.
        if (_state.pathFilter.isActive &&
            _items.isEmpty &&
            incomingItems.isNotEmpty) {
          break;
        }
      } while (_filtersPagesLocally &&
          cursor.hasMore &&
          !cursor.paginationStalled &&
          incomingItems.length < _pageSize);
      final staleCursor = startIndex < _nextStartIndex;
      setState(() {
        for (final item in incomingItems) {
          if (!_seenItemIds.add(item.id)) continue;
          _items.add(item);
        }
        if (staleCursor) {
          _mergeNonRegressingTotal(cursor.totalCount, cursor.dirty);
        } else {
          _nextStartIndex = cursor.nextStartIndex;
          _totalCount = cursor.totalCount;
          _resultTotalDirty = cursor.dirty;
          _hasMore = cursor.hasMore || cursor.paginationStalled;
          _loadFailed = cursor.paginationStalled;
        }
        _loading = false;
      });
      _recordCursorDiagnostics(cursor);
    } catch (error, stackTrace) {
      if (!mounted || generation != _generation) return;
      if (revision != _paginationRevision) {
        setState(() => _loading = false);
        return;
      }
      final staleCursor = startIndex < _nextStartIndex;
      DiagnosticLog.instance.error(
        'library',
        'Library page load failed scope=${_state.scope.name}',
        error: error,
        stackTrace: stackTrace,
      );
      setState(() {
        _loading = false;
        if (!staleCursor) _loadFailed = true;
      });
    }
  }

  Future<void> _performIdentityRescanLoad(int generation) async {
    final revision = _paginationRevision;
    final previousIds = _items.map((item) => item.id).toList();
    final previousIdSet = previousIds.toSet();
    final previousRawCursor = _nextStartIndex;
    final rescannedItems = <EmbyItem>[];
    final rescannedIds = <String>{};
    var scanStartIndex = 0;
    var scanTotalCount = _totalCount;
    var scanDirty = _resultTotalDirty;
    var scanHasMore = true;
    var foundNewIdentity = false;
    setState(() {
      _loading = true;
      _loadFailed = false;
    });
    try {
      do {
        final page = await _requestPage(scanStartIndex);
        if (!mounted || generation != _generation) return;
        final cursor = advanceLibraryRawPageCursor(
          currentStartIndex: scanStartIndex,
          currentTotalCount: scanTotalCount,
          reportedTotalCount: page.totalRecordCount,
          rawItemCount: page.rawItemCount,
          pageSize: _pageSize,
          dirty: scanDirty,
        );
        for (final item in page.items) {
          if (!rescannedIds.add(item.id)) continue;
          rescannedItems.add(item);
          if (!previousIdSet.contains(item.id)) foundNewIdentity = true;
        }
        scanStartIndex = cursor.nextStartIndex;
        scanTotalCount = cursor.totalCount;
        scanDirty = cursor.dirty;
        scanHasMore = cursor.hasMore || cursor.paginationStalled;
        _recordCursorDiagnostics(cursor);
        if (cursor.paginationStalled) {
          throw const LibraryPaginationStalled();
        }
      } while (scanHasMore &&
          (scanStartIndex <= previousRawCursor ||
              !foundNewIdentity ||
              (_filtersPagesLocally &&
                  rescannedItems.length < previousIds.length + _pageSize)));
      if (!mounted || generation != _generation) return;
      if (revision != _paginationRevision) {
        setState(() => _loading = false);
        return;
      }
      scanDirty =
          scanDirty ||
          libraryIdentityPrefixChanged(
            previousIds: previousIds,
            rescannedIds: rescannedItems.map((item) => item.id),
          );
      setState(() {
        _items
          ..clear()
          ..addAll(rescannedItems);
        _seenItemIds
          ..clear()
          ..addAll(rescannedIds);
        _nextStartIndex = scanStartIndex;
        _totalCount = scanTotalCount;
        _resultTotalDirty = scanDirty;
        _hasMore = scanHasMore;
        _loading = false;
        _loadFailed = false;
      });
    } catch (error, stackTrace) {
      if (!mounted || generation != _generation) return;
      if (revision != _paginationRevision) {
        setState(() => _loading = false);
        return;
      }
      DiagnosticLog.instance.error(
        'library',
        'Library identity rescan failed scope=${_state.scope.name}',
        error: error,
        stackTrace: stackTrace,
      );
      setState(() {
        _loading = false;
        _loadFailed = true;
      });
    }
  }

  void _mergeNonRegressingTotal(int? incomingTotal, bool incomingDirty) {
    final currentTotal = _totalCount;
    final totalsDiffer =
        currentTotal != null &&
        incomingTotal != null &&
        currentTotal != incomingTotal;
    _resultTotalDirty = _resultTotalDirty || incomingDirty || totalsDiffer;
    if (incomingTotal == null) return;
    if (currentTotal == null || incomingTotal > currentTotal) {
      _totalCount = incomingTotal;
    }
  }

  void _mergeAuthoritativeTotal(int? incomingTotal, bool incomingDirty) {
    final currentTotal = _totalCount;
    final totalsDiffer =
        currentTotal != null &&
        incomingTotal != null &&
        currentTotal != incomingTotal;
    _resultTotalDirty = _resultTotalDirty || incomingDirty || totalsDiffer;
    if (incomingTotal != null) _totalCount = incomingTotal;
  }

  void _recordCursorDiagnostics(LibraryRawPageCursorUpdate cursor) {
    if (cursor.totalChanged) {
      DiagnosticLog.instance.warning(
        'library',
        'Library total changed scope=${_state.scope.name}; '
            'statistics require refresh',
      );
    }
    final total = cursor.totalCount;
    if (!_reportedTotalBelowLoaded && total != null && total < _items.length) {
      _reportedTotalBelowLoaded = true;
      DiagnosticLog.instance.warning(
        'library',
        'Library total below loaded count scope=${_state.scope.name} '
            'total=$total loaded=${_items.length}',
      );
    }
    if (cursor.paginationStalled) {
      DiagnosticLog.instance.warning(
        'library',
        'Library pagination stalled scope=${_state.scope.name}',
      );
    }
  }

  Future<void> _loadUntilDisplayCapacity({int? expectedGeneration}) async {
    final generation = expectedGeneration ?? _generation;
    do {
      final previousCursor = _nextStartIndex;
      await _loadMore(expectedGeneration: generation);
      if (!mounted || generation != _generation || _loadFailed) return;
      if (_nextStartIndex <= previousCursor) return;
    } while (_hasMore &&
        (_items.isEmpty ||
            (_filtersPagesLocally && _items.length < _pageSize)));
  }

  bool get _photoOnly =>
      widget.profile.kind == LibraryContentProfileKind.photos;

  Future<EmbyItemPage> _loadDirectoryPage({
    required EmbyApi api,
    required String parentId,
    required LibraryBrowseState state,
    required int startIndex,
    required int limit,
  }) async {
    final generation = _generation;
    final photoOnly = _photoOnly;
    final page = await api.getDirectoryChildren(
      parentId: parentId,
      startIndex: startIndex,
      limit: limit,
      sortBy: state.sortBy,
      sortOrder: state.sortOrder,
    );
    final counts = <String, int?>{};
    // Decide membership before advancing the raw cursor. An entire page of
    // completed folders must not strand matches on the following page.
    if (mounted &&
        generation == _generation &&
        !api.browseState.offline &&
        hidesCompletedFolders(state, photoOnly: photoOnly)) {
      await Future.wait(
        page.items.where(LibraryWatchStatus.isDirectory).map((item) async {
          counts[item.id] = await _remainingFor(item);
        }),
      );
    }
    return filterLibraryDirectoryPage(
      page,
      state,
      photoOnly: photoOnly,
      folderCounts: counts,
    );
  }

  Future<EmbyItemPage> _requestMediaPage(
    LibraryBrowseState state,
    int startIndex, [
    int limit = _pageSize,
  ]) => _loadLibraryMediaPage(
    api: widget.api,
    parentId: widget.view.id,
    profile: widget.profile,
    state: state,
    startIndex: startIndex,
    limit: limit,
  );

  Future<EmbyItemPage> _requestPage(int startIndex) => switch (_state.scope) {
    LibraryBrowseScope.media ||
    LibraryBrowseScope.favorites ||
    LibraryBrowseScope.facet => _requestMediaPage(_state, startIndex),
    LibraryBrowseScope.directory => _loadDirectoryPage(
      api: widget.api,
      state: _state,
      parentId: widget.view.id,
      startIndex: startIndex,
      limit: _pageSize,
    ),
    LibraryBrowseScope.genres => widget.api.getLibraryGenres(
      parentId: widget.view.id,
      profile: widget.profile,
      startIndex: startIndex,
      limit: _pageSize,
    ),
    LibraryBrowseScope.tags => widget.api.getLibraryTags(
      parentId: widget.view.id,
      profile: widget.profile,
      startIndex: startIndex,
      limit: _pageSize,
    ),
  };

  Future<void> _refresh() {
    if (_usesLocalScan) return _restartLocalScan();
    _grid.clear();
    return _restartQuery(
      targetStartIndex: _pageSize,
      restoreScrollPosition: false,
    );
  }

  Future<void> _refreshPreservingPosition() {
    if (_usesLocalScan) {
      return _restartLocalScan(restoreScrollPosition: true);
    }
    return _restartQuery(
      targetStartIndex: _nextStartIndex > _pageSize
          ? _nextStartIndex
          : _pageSize,
      restoreScrollPosition: true,
    );
  }

  LibraryScanKey _scanKeyForState(LibraryBrowseState state) =>
      LibraryScanKey.fromBrowseState(
        scopeNamespace: widget.libraryScanService!.scope.cacheNamespace,
        libraryId: widget.view.id,
        state: state,
      );

  LibraryLocalMediaScanRequest _scanRequestForState(LibraryBrowseState state) {
    final key = _scanKeyForState(state);
    final api = widget.api;
    final parentId = widget.view.id;
    return LibraryLocalMediaScanRequest(
      key: key,
      loadPage: ({required startIndex, required limit}) =>
          _loadLocalMediaScanPage(
            api: api,
            parentId: parentId,
            state: state,
            startIndex: startIndex,
            limit: limit,
          ),
    );
  }

  void _startCurrentResultLoad() {
    if (_usesLocalScan) {
      _subscribeToLocalScan();
    } else {
      _activeScanKey = null;
      _scanSnapshot = null;
      unawaited(_loadUntilDisplayCapacity());
    }
  }

  void _subscribeToLocalScan({bool restart = false}) {
    final service = widget.libraryScanService;
    if (service == null) {
      _cancelPendingLocalScanPositionRestore();
      setState(() {
        _loading = false;
        _loadFailed = true;
      });
      return;
    }
    final request = _scanRequestForState(_state);
    _activeScanKey = request.key;
    try {
      final snapshot = restart
          ? service.restartScan(request)
          : service.ensureScan(request);
      _applyLocalScanSnapshot(snapshot);
    } catch (error, stackTrace) {
      DiagnosticLog.instance.error(
        'library-scan',
        'Local media scan subscription failed',
        error: error,
        stackTrace: stackTrace,
      );
      if (!mounted) return;
      _cancelPendingLocalScanPositionRestore();
      setState(() {
        _loading = false;
        _loadFailed = true;
      });
    }
  }

  Future<void> _restartLocalScan({bool restoreScrollPosition = false}) async {
    if (!mounted) return;
    if (!restoreScrollPosition) _grid.clear();
    final preserveVisibleItems =
        restoreScrollPosition && _items.isNotEmpty && _controller.hasClients;
    final restoreToken = ++_localScanRestoreToken;
    _pendingLocalScanRestoreOffset = preserveVisibleItems
        ? _pendingPositionRestore?.offset ?? _controller.offset
        : null;
    _pendingPositionRestore = null;
    _pendingLocalScanRestoreGeneration = preserveVisibleItems
        ? _generation
        : null;
    _pendingLocalScanRestoreToken = preserveVisibleItems ? restoreToken : null;
    _clearPosition(scrollToTop: !preserveVisibleItems);
    setState(() {
      if (!preserveVisibleItems) {
        _items.clear();
        _seenItemIds.clear();
        _nextStartIndex = 0;
        _totalCount = null;
        _resultTotalDirty = false;
        _reportedTotalBelowLoaded = false;
        _hasMore = false;
        _scanSnapshot = null;
      }
      _loadFailed = false;
      _loading = true;
    });
    _subscribeToLocalScan(restart: true);
  }

  bool get _hasPendingLocalScanPositionRestore =>
      _pendingLocalScanRestoreOffset != null &&
      _pendingLocalScanRestoreGeneration == _generation &&
      _pendingLocalScanRestoreToken != null;

  void _cancelPendingLocalScanPositionRestore() {
    _localScanRestoreToken++;
    _pendingLocalScanRestoreOffset = null;
    _pendingLocalScanRestoreGeneration = null;
    _pendingLocalScanRestoreToken = null;
    _pendingPositionRestore = null;
  }

  void _scheduleLocalScanPositionRestore({
    required double offset,
    required int generation,
    required int restoreToken,
  }) {
    if (!mounted ||
        generation != _generation ||
        restoreToken != _localScanRestoreToken) {
      return;
    }
    _pendingPositionRestore = _LibraryPositionRestore(
      offset: offset,
      generation: generation,
    );
  }

  void _onLibraryScanChanged() {
    if (!mounted) return;
    if (!_localSourceFilterAvailable) {
      if (_usesLocalScan) _dispatch(_capabilitiesEvent());
      return;
    }
    if (!_usesLocalScan) return;
    final key = _activeScanKey;
    if (key == null) return;
    final snapshot = widget.libraryScanService?.snapshotFor(key);
    if (snapshot != null) _applyLocalScanSnapshot(snapshot);
  }

  void _applyLocalScanSnapshot(LibraryLocalScanSnapshot snapshot) {
    if (!mounted || !_usesLocalScan) return;
    final service = widget.libraryScanService;
    final key = _activeScanKey;
    if (service == null || key == null) return;
    final hasPendingRestore = _hasPendingLocalScanPositionRestore;
    final keepVisibleItems =
        hasPendingRestore &&
        snapshot.status != LibraryScanStatus.complete &&
        snapshot.status != LibraryScanStatus.cancelled;
    final restoreOffset =
        hasPendingRestore && snapshot.status == LibraryScanStatus.complete
        ? _pendingLocalScanRestoreOffset
        : null;
    final restoreGeneration = _pendingLocalScanRestoreGeneration;
    final restoreToken = _pendingLocalScanRestoreToken;
    if (restoreOffset != null) {
      _pendingLocalScanRestoreOffset = null;
      _pendingLocalScanRestoreGeneration = null;
      _pendingLocalScanRestoreToken = null;
    } else if (snapshot.status == LibraryScanStatus.cancelled) {
      _cancelPendingLocalScanPositionRestore();
    }
    if (keepVisibleItems) {
      setState(() {
        _scanSnapshot = snapshot;
        _loading = switch (snapshot.status) {
          LibraryScanStatus.queued || LibraryScanStatus.scanning => true,
          LibraryScanStatus.paused => false,
          LibraryScanStatus.complete || LibraryScanStatus.cancelled => false,
        };
        _loadFailed = snapshot.safeError != null;
      });
      return;
    }
    final items = service
        .itemsFor(key, _state.localFilter)
        .where(
          (item) => libraryItemMatchesServerMembership(_state, item.userData),
        )
        .toList(growable: false);
    setState(() {
      _scanSnapshot = snapshot;
      _items
        ..clear()
        ..addAll(items);
      _seenItemIds
        ..clear()
        ..addAll(items.map((item) => item.id));
      _nextStartIndex = snapshot.rawCursor;
      _totalCount = null;
      _resultTotalDirty = snapshot.dirty;
      _reportedTotalBelowLoaded = false;
      _hasMore = false;
      _loading = switch (snapshot.status) {
        LibraryScanStatus.queued || LibraryScanStatus.scanning => true,
        LibraryScanStatus.paused ||
        LibraryScanStatus.complete ||
        LibraryScanStatus.cancelled => false,
      };
      _loadFailed = snapshot.safeError != null;
    });
    if (restoreOffset != null &&
        restoreGeneration != null &&
        restoreToken != null) {
      _scheduleLocalScanPositionRestore(
        offset: restoreOffset,
        generation: restoreGeneration,
        restoreToken: restoreToken,
      );
    }
  }

  Future<void> _refreshRealtime() async {
    final reloadLibrary = _pendingRealtimeLibraryRefresh;
    final refreshAll = _pendingRealtimeUserDataRefreshAll;
    final userDataIds = Set<String>.of(_pendingRealtimeUserDataIds);
    _pendingRealtimeLibraryRefresh = false;
    _pendingRealtimeUserDataRefreshAll = false;
    _pendingRealtimeUserDataIds.clear();
    try {
      if (reloadLibrary &&
          (!_unplayed || (!refreshAll && userDataIds.isEmpty))) {
        await _refreshPreservingPosition();
      } else {
        await _refreshUserData(
          userDataIds,
          refreshAll: refreshAll,
          reloadLibrary: reloadLibrary,
        );
      }
    } catch (error, stackTrace) {
      DiagnosticLog.instance.error(
        'library',
        'Realtime library refresh failed',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _refreshUserData(
    Iterable<String> itemIds, {
    bool refreshAll = false,
    bool reloadLibrary = false,
  }) async {
    final generation = _generation;
    final state = _state;
    if (_unplayed && _isReloadingCurrentGeneration) {
      await _activeReload;
      if (!mounted || generation != _generation) return;
    }
    final loadedItems = {
      for (final item in _grid.heldItems) item.id: item,
      for (final item in _items) item.id: item,
    };
    final requestedIds = <String>{
      ...itemIds.where((id) => id.isNotEmpty),
      if (refreshAll) ...loadedItems.keys.where((id) => id.isNotEmpty),
    };
    final hasUnknownId = requestedIds.any((id) => !loadedItems.containsKey(id));
    final needsReload =
        reloadLibrary ||
        (refreshAll && state.sortBy == LibrarySortBy.playCount) ||
        (hasUnknownId &&
            (state.sortBy == LibrarySortBy.playCount ||
                libraryBrowseHasServerMembershipCondition(state)));
    final loadedRequestedIds = requestedIds
        .where(loadedItems.containsKey)
        .toSet();
    if (loadedRequestedIds.isEmpty || (needsReload && !_unplayed)) {
      if (needsReload) await _refreshPreservingPosition();
      return;
    }
    final userData = await widget.api.getUserDataForItems(loadedRequestedIds);
    if (!mounted || generation != _generation) return;
    if (_unplayed && userData.isNotEmpty) {
      final watched = _grid.update(
        userData,
        scrollable:
            _controller.hasClients && _controller.position.maxScrollExtent > 0,
        favorites: state.scope == LibraryBrowseScope.favorites,
      );
      // The played flag is authoritative even if fetching replacement pages
      // takes time. Keep only the visual card, including in the reload snapshot.
      if (watched.isNotEmpty) {
        final previousCount = _items.length;
        _items.removeWhere((item) => watched.contains(item.id));
        _seenItemIds.removeAll(watched);
        final removed = previousCount - _items.length;
        // Directory filtering is local, so its raw count and cursor don't move.
        if (state.scope != LibraryBrowseScope.directory &&
            _totalCount != null) {
          _totalCount = math.max(0, _totalCount! - removed);
        }
      }
    }
    if (needsReload) {
      await _refreshPreservingPosition();
      return;
    }
    if (userData.isEmpty) return;
    final playCountChanged =
        state.sortBy == LibrarySortBy.playCount &&
        userData.entries.any((entry) {
          final item = loadedItems[entry.key];
          return item != null &&
              item.userData.playCount != entry.value.playCount;
        });
    if (playCountChanged) {
      await _refreshPreservingPosition();
      return;
    }
    final membershipChanges = userData.entries
        .where((entry) {
          final item = loadedItems[entry.key];
          if (item != null && state.scope == LibraryBrowseScope.directory) {
            final updated = item.copyWith(userData: entry.value);
            // A push can omit both the count and the played flag. Recheck
            // membership using the same recursive probe as the initial load.
            if (LibraryWatchStatus.isDirectory(item) &&
                hidesCompletedFolders(state, photoOnly: _photoOnly) &&
                LibraryWatchStatus.forDirectory(updated)?.remaining == null) {
              return true;
            }
            return libraryDirectoryItemMatches(
                  item,
                  state,
                  photoOnly: _photoOnly,
                ) !=
                libraryDirectoryItemMatches(
                  updated,
                  state,
                  photoOnly: _photoOnly,
                );
          }
          return item != null &&
              libraryItemMatchesServerMembership(state, item.userData) !=
                  libraryItemMatchesServerMembership(state, entry.value);
        })
        .toList(growable: false);
    if (membershipChanges.isNotEmpty) {
      final scanKey = _activeScanKey;
      final scanService = widget.libraryScanService;
      // A completed local scan already has every classified candidate, so an
      // item leaving the active membership can be hidden without rescanning.
      // During an active scan the server-side result may have shifted, and a
      // restart remains necessary to avoid skipping a raw page item.
      final canUpdateCompletedLocalScan =
          _usesLocalScan &&
          scanKey != null &&
          scanService != null &&
          scanService.snapshotFor(scanKey)?.status ==
              LibraryScanStatus.complete &&
          membershipChanges.every((entry) {
            final item = loadedItems[entry.key]!;
            return libraryItemMatchesServerMembership(state, item.userData) &&
                !libraryItemMatchesServerMembership(state, entry.value);
          });
      if (canUpdateCompletedLocalScan) {
        scanService.updateUserData(scanKey, userData);
        return;
      }
      await _refreshPreservingPosition();
      return;
    }
    final scanKey = _activeScanKey;
    if (_usesLocalScan && scanKey != null) {
      widget.libraryScanService?.updateUserData(scanKey, userData);
      return;
    }
    setState(() {
      for (var index = 0; index < _items.length; index++) {
        final item = _items[index];
        final updated = userData[item.id];
        if (updated == null) continue;
        _folderCounts.remove(item.id);
        _folderStatuses.remove(item.id);
        _items[index] = item.copyWith(userData: updated);
      }
    });
  }

  Future<void> _restartQuery({
    required int targetStartIndex,
    required bool restoreScrollPosition,
  }) {
    if (!mounted) return Future.value();
    if (_isReloadingCurrentGeneration) {
      return _activeReload ?? Future.value();
    }
    final failureSnapshot = restoreScrollPosition
        ? _LibraryQuerySnapshot(
            items: List<EmbyItem>.of(_items),
            seenItemIds: Set<String>.of(_seenItemIds),
            nextStartIndex: _nextStartIndex,
            totalCount: _totalCount,
            totalDirty: _resultTotalDirty,
            reportedTotalBelowLoaded: _reportedTotalBelowLoaded,
            hasMore: _hasMore,
            loadFailed: _loadFailed,
          )
        : null;
    final previousOffset = restoreScrollPosition && _controller.hasClients
        ? _pendingPositionRestore?.offset ?? _controller.offset
        : null;
    _pendingPositionRestore = null;
    final generation = ++_generation;
    _folderCounts.clear();
    _folderStatuses.clear();
    _reloadGeneration = generation;
    late final Future<void> trackedReload;
    trackedReload =
        _runRestartQuery(
          generation: generation,
          targetStartIndex: targetStartIndex,
          restoreScrollPosition: restoreScrollPosition,
          previousOffset: previousOffset,
          failureSnapshot: failureSnapshot,
        ).whenComplete(() {
          if (_reloadGeneration == generation) _reloadGeneration = null;
          if (identical(_activeReload, trackedReload)) _activeReload = null;
        });
    _activeReload = trackedReload;
    return trackedReload;
  }

  Future<void> _runRestartQuery({
    required int generation,
    required int targetStartIndex,
    required bool restoreScrollPosition,
    required double? previousOffset,
    required _LibraryQuerySnapshot? failureSnapshot,
  }) async {
    if (!mounted || generation != _generation) return;
    final scrollRevision = _scrollRevision;
    setState(() {
      // Keep the complete previous grid visible while _items accumulates the
      // replacement pages. Partial results must not shrink the scroll extent.
      _reloadDisplaySnapshot = failureSnapshot;
      _items.clear();
      _seenItemIds.clear();
      _nextStartIndex = 0;
      _totalCount = null;
      _resultTotalDirty = false;
      _reportedTotalBelowLoaded = false;
      _hasMore = true;
      _loading = false;
      _loadFailed = false;
    });
    _clearPosition(scrollToTop: !restoreScrollPosition);
    while (mounted &&
        generation == _generation &&
        _nextStartIndex < targetStartIndex &&
        _hasMore &&
        !_loadFailed) {
      final previousCursor = _nextStartIndex;
      await _loadMore(expectedGeneration: generation);
      if (_nextStartIndex <= previousCursor) break;
    }
    if (mounted &&
        generation == _generation &&
        (_state.localFilter != LibraryLocalMediaFilter.all ||
            _filtersPagesLocally) &&
        (_items.isEmpty ||
            (_filtersPagesLocally && _items.length < _pageSize)) &&
        _hasMore &&
        !_loadFailed) {
      await _loadUntilDisplayCapacity(expectedGeneration: generation);
    }
    var restoredAfterFailure = false;
    if (failureSnapshot != null &&
        mounted &&
        generation == _generation &&
        _loadFailed) {
      setState(() {
        _items
          ..clear()
          ..addAll(failureSnapshot.items);
        _seenItemIds
          ..clear()
          ..addAll(failureSnapshot.seenItemIds);
        _nextStartIndex = failureSnapshot.nextStartIndex;
        _totalCount = failureSnapshot.totalCount;
        _resultTotalDirty = failureSnapshot.totalDirty;
        _reportedTotalBelowLoaded = failureSnapshot.reportedTotalBelowLoaded;
        _hasMore = failureSnapshot.hasMore;
        _loading = false;
        _loadFailed = failureSnapshot.loadFailed;
      });
      restoredAfterFailure = true;
    }
    if (mounted && generation == _generation) {
      setState(() {
        _reloadDisplaySnapshot = null;
        if (previousOffset != null && scrollRevision == _scrollRevision) {
          _pendingPositionRestore = _LibraryPositionRestore(
            offset: previousOffset,
            generation: generation,
          );
        }
      });
    }
    if (restoredAfterFailure && mounted && generation == _generation) {
      _showUserDataRefreshFailure();
    }
  }

  Future<void> _savePreference(LibrarySortPreference preference) async {
    final store = widget.sortPreferenceStore;
    final libraryId = _preferenceKey;
    if (store == null || libraryId.isEmpty) return;
    try {
      await store.updateSort(
        ServerScope.fromSession(widget.api.session),
        libraryId,
        preference,
      );
    } catch (error, stackTrace) {
      DiagnosticLog.instance.error(
        'library',
        'Failed to save library sort preference',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  void _dispatch(LibraryBrowseEvent event) {
    final shouldSaveSort =
        (_isRoot || _isSubdirectory) &&
        _state.scope.supportsSorting &&
        event is LibrarySortChanged;
    final shouldSaveFilters =
        event is LibraryFiltersApplied &&
        (_state.scope == LibraryBrowseScope.directory ||
            (_isRoot && event.draft.pathFilter != _state.pathFilter));
    final shouldSaveScope =
        _isRoot &&
        event is LibraryScopeSelected &&
        event.scope != LibraryBrowseScope.facet;
    final shouldClearSort = _isRoot && event is LibraryBrowseReset;
    var next = reduceLibraryBrowseState(_state, event);
    if (shouldClearSort) {
      _rootPreference = defaultLibrarySortPreference;
      unawaited(_savePreference(_rootPreference));
    } else if (_isRoot &&
        next.scope != _state.scope &&
        next.scope.supportsSorting) {
      // Category/tag lists normalize their sort; keep the user's media sort.
      final restoreFilters =
          next.scope == LibraryBrowseScope.directory &&
          (_rootPreference.directoryMediaType != LibraryMediaType.all ||
              _rootPreference.directoryPlayedFilter != LibraryPlayedFilter.all);
      next = _restoreAvailableFilters(
        next.copyWith(
          sortBy: _rootPreference.sortBy,
          sortOrder: _rootPreference.sortOrder,
          pathFilter: next.scope.supportsMediaFilters
              ? _rootPreference.mediaPathFilter
              : null,
          mediaType: restoreFilters ? _rootPreference.directoryMediaType : null,
          playedFilter: restoreFilters
              ? _rootPreference.directoryPlayedFilter
              : null,
        ),
      );
    }
    if (shouldSaveSort || shouldSaveScope || shouldSaveFilters) {
      final directory = next.scope == LibraryBrowseScope.directory;
      _rootPreference = LibrarySortPreference(
        scope: next.scope,
        mediaPathFilter: next.scope.supportsMediaFilters
            ? next.pathFilter
            : _rootPreference.mediaPathFilter,
        directoryMediaType: directory
            ? next.mediaType
            : _rootPreference.directoryMediaType,
        directoryPlayedFilter: directory
            ? next.playedFilter
            : _rootPreference.directoryPlayedFilter,
        sortBy: next.scope.supportsSorting
            ? next.sortBy
            : _rootPreference.sortBy,
        sortOrder: next.scope.supportsSorting
            ? next.sortOrder
            : _rootPreference.sortOrder,
      );
      unawaited(_savePreference(_rootPreference));
    }
    if (identical(next, _state) || next == _state) {
      if (event is LibraryFiltersApplied && _grid.hasTransientCards) {
        unawaited(_refresh());
      }
      return;
    }
    _grid.clear();
    _cancelPendingLocalScanPositionRestore();
    _generation++;
    _folderCounts.clear();
    _folderStatuses.clear();
    _reloadGeneration = null;
    _activeReload = null;
    setState(() {
      _state = next;
      _reloadDisplaySnapshot = null;
      _items.clear();
      _seenItemIds.clear();
      _nextStartIndex = 0;
      _totalCount = null;
      _resultTotalDirty = false;
      _reportedTotalBelowLoaded = false;
      _hasMore = true;
      _loading = false;
      _loadFailed = false;
      _activeScanKey = null;
      _scanSnapshot = null;
    });
    _clearPosition(scrollToTop: true);
    _startCurrentResultLoad();
  }

  Future<void> _showFilters() async {
    final selected = await showModalBottomSheet<LibraryFilterDraft>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => LibraryFilterSheet(
        initialDraft: LibraryFilterDraft.fromState(_state),
        mediaTypes: _filterMediaTypes,
        onEditPaths: _isMediaScope
            ? (initial) => showLibraryPathFilter(
                context,
                api: widget.api,
                root: widget.view,
                initial: initial,
              )
            : null,
        supportsLocalSource: _localSourceFilterAvailable,
        supportsPlayed: widget.profile.supportsPlayedFilter,
        directory: _state.scope == LibraryBrowseScope.directory,
        photoOnly: widget.profile.kind == LibraryContentProfileKind.photos,
      ),
    );
    if (selected != null && mounted) _dispatch(LibraryFiltersApplied(selected));
  }

  void _retryLoad() {
    if (_usesLocalScan) {
      final key = _activeScanKey;
      if (key != null) unawaited(widget.libraryScanService?.retry(key));
      return;
    }
    if (_loadFailed) setState(() => _loadFailed = false);
    unawaited(_loadUntilDisplayCapacity());
  }

  Future<void> _playAll({bool shuffle = false}) async {
    if (widget.api.browseState.offline) {
      final candidates = _playableItems.toList();
      if (shuffle) candidates.shuffle();
      final downloads = widget.downloads;
      final candidate = candidates
          .where((item) => downloads?.taskForItem(item.id)?.isComplete == true)
          .firstOrNull;
      if (candidate != null) {
        await openCachedPlayback(
          context,
          api: widget.api,
          downloads: downloads,
          item: candidate,
        );
      } else {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('当前已缓存列表没有已下载视频')));
      }
      return;
    }
    if (!_canPlayCompleteResult) return;
    setState(() => _preparingPlaybackQueue = true);
    final state = _state;
    late final PlaybackQueue queue;
    try {
      if (_usesLocalScan) {
        final items = _playableItems.toList(growable: false);
        if (shuffle) items.shuffle();
        if (items.isEmpty) return;
        queue = PlaybackQueue(api: widget.api, initialItems: items);
      } else {
        final initialItems = List<EmbyItem>.of(_items);
        final initialRawCursor = _nextStartIndex;
        final initialTotalCount = _totalCount;
        final query = LibraryPlaybackQuerySnapshot(
          libraryId: widget.view.id,
          state: state,
          profile: widget.profile,
          fingerprint:
              'library:${Object.hash(widget.view.id, state, widget.profile.kind).toUnsigned(32)}',
        );
        final result = await showDialog<_LibraryPlaybackPreparationResult>(
          context: context,
          barrierDismissible: false,
          builder: (_) => _LibraryPlaybackPreparationDialog(
            prepare: (cancellation, onProgress) =>
                LazyLibraryPlaybackQueue.prepare(
                  api: widget.api,
                  query: query,
                  initialItems: initialItems,
                  initialRawCursor: initialRawCursor,
                  totalCount: initialTotalCount,
                  loadPage: ({required startIndex, required limit}) =>
                      _requestMediaPage(state, startIndex, limit),
                  shuffle: shuffle,
                  pageSize: _pageSize,
                  cancellation: cancellation,
                  onProgress: onProgress,
                ),
            onFailure: (error, stackTrace) => DiagnosticLog.instance.error(
              'library',
              'Library playback queue preparation failed',
              error: error,
              stackTrace: stackTrace,
            ),
          ),
        );
        if (!mounted ||
            result == null ||
            result.status == _LibraryPlaybackPreparationStatus.cancelled) {
          return;
        }
        if (result.status == _LibraryPlaybackPreparationStatus.failed) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('播放队列准备失败，请稍后重试')));
          return;
        }
        final preparedQueue = result.queue;
        if (result.status == _LibraryPlaybackPreparationStatus.empty ||
            preparedQueue == null) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('当前筛选结果没有可播放项目')));
          return;
        }
        queue = preparedQueue;
      }
    } finally {
      if (mounted) setState(() => _preparingPlaybackQueue = false);
    }
    if (!mounted || queue.items.isEmpty) return;
    await openMediaPlayback(
      context,
      api: widget.api,
      downloads: widget.downloads,
      item: queue.items.first,
      queue: queue,
    );
    if (!mounted) return;
    try {
      await _refreshUserData(queue.items.map((item) => item.id));
    } catch (error, stackTrace) {
      _reportUserDataRefreshFailure(error, stackTrace);
    }
  }

  void _finishVideoVisit(String id) {
    if (_grid.releaseUnconfirmed(id) && mounted && !_seenItemIds.contains(id)) {
      setState(() {});
    }
  }

  Future<void> _playFolderVideo(EmbyItem item) async {
    if (_openingFolderVideo) return;
    if (_unplayed) _grid.remember(item);
    final scrollRevision = _scrollRevision;
    final api = widget.api;
    final state = _state;
    final folderId = widget.view.id;
    var cursor = _nextStartIndex;
    var active = true;
    bool sameFolder() =>
        mounted &&
        api.isSessionActive &&
        widget.view.id == folderId &&
        _state == state;
    const end = (videos: <EmbyItem>[], hasMore: false);
    final queue = FolderPlaybackQueue(
      api: api,
      initialItems: _grid.cards
          .where(
            (card) =>
                isFolderVideo(card) &&
                (card.id == item.id || !_unplayed || !card.userData.isPlayed),
          )
          .toList(),
      hasMore: _hasMore,
      loadPage: () async {
        if (!active || !sameFolder()) return end;
        if (_isReloadingCurrentGeneration) await _activeReload;
        if (!active || !sameFolder()) return end;
        // The grid may already have loaded the next page while opening.
        if (_nextStartIndex <= cursor && _hasMore) {
          final before = _nextStartIndex;
          await _loadMore();
          if (!active || !sameFolder()) return end;
          if (_loadFailed || (_hasMore && _nextStartIndex <= before)) {
            throw const LibraryPaginationStalled();
          }
        }
        cursor = _nextStartIndex;
        return (
          videos: _items.where(isFolderVideo).toList(),
          hasMore: _hasMore,
        );
      },
    );
    _openingFolderVideo = true;
    try {
      await openMediaPlayback(
        context,
        api: api,
        item: item,
        downloads: widget.downloads,
        queue: queue,
      );
    } on EmbyApiException catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(error.message)));
      }
    } finally {
      active = false;
      _openingFolderVideo = false;
      if (queue.openedIds.isEmpty || !sameFolder()) _finishVideoVisit(item.id);
    }
    if (!sameFolder() || queue.openedIds.isEmpty) return;
    try {
      await _refreshUserData(queue.openedIds);
    } catch (error, stackTrace) {
      _reportUserDataRefreshFailure(error, stackTrace);
    } finally {
      _finishVideoVisit(item.id);
    }
    if (sameFolder()) {
      _scheduleViewerPositionRestore(
        queue.currentItemId,
        scrollRevision: scrollRevision,
      );
    }
  }

  void _selectMore(_LibraryMoreAction action) {
    switch (action) {
      case _LibraryMoreAction.refresh:
        unawaited(_refresh());
      case _LibraryMoreAction.reset:
        if (_isRoot) _dispatch(const LibraryBrowseReset());
      case _LibraryMoreAction.clearScan:
        final key = _activeScanKey;
        if (key == null) return;
        widget.libraryScanService?.clearScan(key);
        if (_usesLocalScan) unawaited(_restartLocalScan());
    }
  }

  String _photoQueryFingerprint(LibraryBrowseState state) =>
      'library:${Object.hash(widget.view.id, state, widget.profile.kind).toUnsigned(32)}';

  PhotoSequenceSource _photoSequenceSource(EmbyItem initialItem) {
    final state = _state;
    final api = widget.api;
    final viewId = widget.view.id;
    final profile = widget.profile;
    final viewerMode = libraryViewerMode(profile, state.scope);
    Future<EmbyItemPage> loadPage({
      required int startIndex,
      required int limit,
    }) => switch (state.scope) {
      LibraryBrowseScope.directory => _loadDirectoryPage(
        api: api,
        state: state,
        parentId: viewId,
        startIndex: startIndex,
        limit: limit,
      ),
      LibraryBrowseScope.media ||
      LibraryBrowseScope.favorites ||
      LibraryBrowseScope.facet => _loadLibraryMediaPage(
        api: api,
        parentId: viewId,
        profile: profile,
        startIndex: startIndex,
        limit: limit,
        state: state,
      ),
      LibraryBrowseScope.genres || LibraryBrowseScope.tags => Future.value(
        const EmbyItemPage(items: [], totalRecordCount: 0),
      ),
    };

    final fingerprint = _photoQueryFingerprint(state);
    final initialItems = List<EmbyItem>.of(_items);
    final paginationStrategy = libraryPaginationStrategyFor(state);
    return state.scope == LibraryBrowseScope.directory
        ? DirectoryPhotoSource(
            mode: viewerMode,
            queryFingerprint: fingerprint,
            initialItems: initialItems,
            initialItemId: initialItem.id,
            initialRawCursor: _nextStartIndex,
            initialTotalCount: _totalCount,
            initialHasMore: _hasMore,
            initialTotalDirty: _resultTotalDirty,
            paginationStrategy: paginationStrategy,
            loadPage: loadPage,
          )
        : FilteredLibraryPhotoSource(
            mode: viewerMode,
            queryFingerprint: fingerprint,
            initialItems: initialItems,
            initialItemId: initialItem.id,
            initialRawCursor: _nextStartIndex,
            initialTotalCount: _totalCount,
            initialHasMore: _hasMore,
            initialTotalDirty: _resultTotalDirty,
            paginationStrategy: paginationStrategy,
            loadPage: loadPage,
          );
  }

  bool _mergeViewerResult(
    MediaViewerResult result, {
    required int expectedGeneration,
    required String expectedFingerprint,
  }) {
    if (_usesLocalScan ||
        expectedGeneration != _generation ||
        result.queryFingerprint != expectedFingerprint ||
        result.queryFingerprint != _photoQueryFingerprint(_state) ||
        result.paginationStrategy != _paginationStrategy) {
      return false;
    }
    _paginationRevision++;
    final previousCursor = _nextStartIndex;
    final resultAdvancesCursor = result.nextStartIndex > previousCursor;
    final resultItems = <EmbyItem>[];
    final resultIds = <String>{};
    final currentUserData = {for (final item in _items) item.id: item.userData};
    for (final item in result.rawItems) {
      if (!resultIds.add(item.id)) continue;
      final latestUserData = currentUserData[item.id];
      resultItems.add(
        latestUserData == null ? item : item.copyWith(userData: latestUserData),
      );
    }
    setState(() {
      if (result.paginationStrategy ==
          LibraryPaginationStrategy.identityRescan) {
        final identityChanged = libraryIdentityPrefixChanged(
          previousIds: _items.map((item) => item.id),
          rescannedIds: resultItems.map((item) => item.id),
        );
        _items
          ..clear()
          ..addAll(resultItems);
        _seenItemIds
          ..clear()
          ..addAll(resultIds);
        _nextStartIndex = result.nextStartIndex;
        _hasMore = result.hasMore;
        _loadFailed = false;
        _mergeAuthoritativeTotal(
          result.totalCount,
          result.totalDirty || identityChanged,
        );
      } else {
        for (final item in resultItems) {
          if (!_seenItemIds.add(item.id)) continue;
          _items.add(item);
        }
        if (resultAdvancesCursor) {
          _nextStartIndex = result.nextStartIndex;
          _hasMore = result.hasMore;
          _loadFailed = false;
        } else if (result.nextStartIndex == previousCursor) {
          _hasMore = _hasMore && result.hasMore;
        }
        _mergeNonRegressingTotal(result.totalCount, result.totalDirty);
      }
      final total = _totalCount;
      if (total != null && total < _items.length) {
        _resultTotalDirty = true;
        _reportedTotalBelowLoaded = true;
      }
    });
    return true;
  }

  Future<void> _open(EmbyItem item) async {
    switch (resolveLibraryEntryAction(widget.profile, _state.scope, item)) {
      case LibraryEntryAction.openDirectory:
        final route = ModalRoute.of(context);
        await Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => LibraryBrowseScreen.directory(
              api: widget.api,
              view: item,
              downloads: widget.downloads,
              categorySettings: widget.categorySettings,
              libraryScanService: widget.libraryScanService,
              navigationActions: widget.navigationActions,
              platformCapabilities: widget.platformCapabilities,
              libraryRoot: widget.libraryRoot,
              sortPreferenceStore: widget.sortPreferenceStore,
              viewSession: widget.libraryRoot == null ? null : _viewSession,
              ancestors: [
                ...widget.ancestors,
                if (route != null) (widget.view.name, route),
              ],
              profile: widget.profile,
              initialState: _state.scope == LibraryBrowseScope.directory
                  ? LibraryBrowseState.directory(
                      mediaType: _state.mediaType,
                      playedFilter: _state.playedFilter,
                      sortBy: _state.sortBy,
                      sortOrder: _state.sortOrder,
                    )
                  : const LibraryBrowseState.directory(),
            ),
          ),
        );
        _syncViewDensity();
        if (mounted &&
            LibraryWatchStatus.isDirectory(item) &&
            !widget.api.browseState.offline) {
          await _refreshFolder(item);
        }
      case LibraryEntryAction.openFacet:
        final kind = _state.scope == LibraryBrowseScope.genres
            ? LibraryFacetKind.genre
            : LibraryFacetKind.tag;
        final facet = LibraryFacet(id: item.id, name: item.name, kind: kind);
        await Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => LibraryBrowseScreen.facet(
              api: widget.api,
              view: widget.view,
              downloads: widget.downloads,
              categorySettings: widget.categorySettings,
              libraryScanService: widget.libraryScanService,
              navigationActions: widget.navigationActions,
              platformCapabilities: widget.platformCapabilities,
              libraryRoot: widget.libraryRoot,
              sortPreferenceStore: widget.sortPreferenceStore,
              viewSession: widget.libraryRoot == null ? null : _viewSession,
              profile: widget.profile,
              facet: facet,
              initialState: LibraryBrowseState.facet(
                facet,
                pathFilter: _rootPreference.mediaPathFilter,
              ),
            ),
          ),
        );
        _syncViewDensity();
      case LibraryEntryAction.playFolderVideo:
        await _playFolderVideo(item);
      case LibraryEntryAction.openDetail:
        if (_unplayed) _grid.remember(item);
        await _openDetails(item);
        if (!mounted) return;
        try {
          await _refreshUserData([item.id]);
        } catch (error, stackTrace) {
          _reportUserDataRefreshFailure(error, stackTrace);
        } finally {
          _finishVideoVisit(item.id);
        }
      case LibraryEntryAction.openPhoto:
        final generation = _generation;
        final source = _photoSequenceSource(item);
        final result = await Navigator.of(context).push<MediaViewerResult>(
          MaterialPageRoute<MediaViewerResult>(
            builder: (_) => PhotoViewerScreen(
              api: widget.api,
              source: source,
              downloads: widget.downloads,
            ),
          ),
        );
        if (!mounted || result == null) return;
        final merged = _mergeViewerResult(
          result,
          expectedGeneration: generation,
          expectedFingerprint: source.queryFingerprint,
        );
        if (result.userDataChangedItemIds.isNotEmpty &&
            source.queryFingerprint == _photoQueryFingerprint(_state)) {
          try {
            if (libraryBrowseHasServerMembershipCondition(_state) ||
                _state.sortBy == LibrarySortBy.playCount) {
              await _refreshPreservingPosition();
            } else {
              await _refreshUserData(result.userDataChangedItemIds);
            }
          } catch (error, stackTrace) {
            _reportUserDataRefreshFailure(error, stackTrace);
          }
        }
        if (!mounted) return;
        if (merged) _scheduleViewerPositionRestore(result.currentItemId);
      case LibraryEntryAction.unsupported:
        DiagnosticLog.instance.warning(
          'library',
          'Unsupported library entry type=${item.type}',
        );
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('暂不支持打开这个项目')));
        }
    }
  }

  LibraryBrowseOrigin? get _libraryBrowseOrigin {
    final root = widget.libraryRoot;
    if (root == null || root.id.trim().isEmpty) return null;
    return LibraryBrowseOrigin(
      rootView: root,
      profile: widget.profile,
      viewSession: _viewSession,
    );
  }

  void _reportUserDataRefreshFailure(Object error, StackTrace stackTrace) {
    DiagnosticLog.instance.error(
      'library',
      'Library item user data refresh failed',
      error: error,
      stackTrace: stackTrace,
    );
    _showUserDataRefreshFailure();
  }

  void _showUserDataRefreshFailure() {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('状态刷新失败，可稍后重试')));
  }

  // Counts for filtering and progress for visible cards share a concurrency cap.
  Future<T?> _queueFolderProbe<T>(Future<T?> Function() probe) {
    final generation = _generation;
    final worker = _nextCountWorker++ % _countWorkers.length;
    final result = _countWorkers[worker].then<T?>((_) async {
      if (!mounted ||
          generation != _generation ||
          widget.api.browseState.offline) {
        return null;
      }
      try {
        return await probe();
      } on Exception {
        // A failed optional count must not block navigation or imply completion.
        return null;
      }
    });
    _countWorkers[worker] = result.then<void>((_) {});
    return result;
  }

  Future<int?> _remainingFor(EmbyItem item) {
    final cached = _folderCounts[item.id];
    if (cached != null) return cached;
    final known = LibraryWatchStatus.forDirectory(item)?.remaining;
    if (known != null) return Future.value(known);
    return _folderCounts[item.id] = _queueFolderProbe<int>(
      () => widget.api.getFolderUnplayedCount(item.id),
    );
  }

  Future<LibraryWatchStatus?> _loadFolderStatus(
    EmbyItem item, {
    bool refresh = false,
  }) async {
    final generation = _generation;
    final remaining = await _remainingFor(item);
    if (refresh &&
        mounted &&
        generation == _generation &&
        remaining != 0 &&
        item.userData.playedPercentage > 0) {
      final fresh = await _queueFolderProbe<EmbyUserData>(() async {
        final data = await widget.api.getUserDataForItems([item.id]);
        return data[item.id];
      });
      if (fresh != null) item = item.copyWith(userData: fresh);
    }
    final status = LibraryWatchStatus.forDirectory(item, remaining: remaining);
    if (!mounted ||
        generation != _generation ||
        remaining == null ||
        remaining == 0 ||
        status?.progress != null) {
      return status;
    }
    final sample = await _queueFolderProbe<EmbyItemPage>(
      () => widget.api.getFolderMediaSample(item.id),
    );
    return LibraryWatchStatus.forDirectory(
      item,
      remaining: remaining,
      sample: sample,
    );
  }

  Future<void> _refreshFolder(EmbyItem item) async {
    final updated = _queueFolderProbe<int>(
      () => widget.api.getFolderUnplayedCount(item.id),
    );
    setState(() {
      _folderCounts[item.id] = updated;
      _folderStatuses[item.id] = _loadFolderStatus(item, refresh: true);
    });
    if (await updated != 0 ||
        !mounted ||
        !identical(_folderCounts[item.id], updated) ||
        !hidesCompletedFolders(_state, photoOnly: _photoOnly)) {
      return;
    }
    // This is a local filter. The source directory and its raw offset did
    // not change when the last file was watched.
    setState(() {
      _paginationRevision++;
      _items.removeWhere((entry) => entry.id == item.id);
      _seenItemIds.remove(item.id);
    });
    if (_hasMore && _items.length < _pageSize && !_loadFailed) {
      await _loadUntilDisplayCapacity();
    }
  }

  Widget _buildDirectoryEntry(EmbyItem item, int? count) {
    Widget entry(LibraryWatchStatus? status) {
      if (_selectedGridDensity == LibraryViewDensity.details) {
        return _buildDetailsRow(item, count, folderStatus: status);
      }
      return LibraryDirectoryEntryCard(
        key: ValueKey('library-group-${item.id}'),
        item: item,
        imageRequest: widget.api.imageRequest(item, maxWidth: 600),
        onTap: () => _open(item),
        confirmedPartCount: count,
        folderStatus: status,
        onLongPress: item.isPlayable ? () => _showQuickActions(item) : null,
      );
    }

    if (!LibraryWatchStatus.isDirectory(item) ||
        widget.api.browseState.offline) {
      return entry(null);
    }
    final embedded = LibraryWatchStatus.forDirectory(item);
    if (!_folderCounts.containsKey(item.id) &&
        embedded != null &&
        embedded.remaining != null &&
        (embedded.remaining == 0 || embedded.progress != null)) {
      return entry(embedded);
    }
    return FutureBuilder<LibraryWatchStatus?>(
      key: ValueKey('folder-count-${item.id}'),
      future: _folderStatuses.putIfAbsent(
        item.id,
        () => _loadFolderStatus(item),
      ),
      builder: (_, snapshot) => entry(snapshot.data),
    );
  }

  Widget _buildGrid(LibraryGridGeometry geometry) {
    final current = ModalRoute.isCurrentOf(context) ?? true;
    LibraryGridSlots? builtSlots;
    late SliverGrid grid;
    return SliverPadding(
      padding: geometry.padding,
      sliver: SliverLayoutBuilder(
        builder: (context, constraints) {
          _latestGridConstraints = constraints;
          _latestGridGeometry = geometry;
          final delta = current && _grid.hasTransientCards
              ? _grid.layout(
                  constraints,
                  geometry.getLayout(constraints)
                      as SliverGridRegularTileLayout,
                )
              : 0.0;
          if (delta != 0) _keepNewPosition(_controller.offset + delta);
          if (_grid.cards.isEmpty) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && _grid.cards.isEmpty) setState(() {});
            });
          }
          if (!identical(builtSlots, _grid.slots)) {
            builtSlots = _grid.slots;
            grid = _buildGridCards(geometry, _grid.cards, _grid.slots);
          }
          if (delta == 0) {
            _schedulePositionUpdate(
              constraints: constraints,
              geometry: geometry,
            );
            _schedulePendingPositionRestore();
          }
          return _GridCorrection(delta: delta, child: grid);
        },
      ),
    );
  }

  SliverGrid _buildGridCards(
    LibraryGridGeometry geometry,
    List<EmbyItem> items,
    LibraryGridSlots slots,
  ) {
    return SliverGrid(
      gridDelegate: geometry,
      delegate: SliverChildBuilderDelegate((context, slot) {
        final index = slots.cardForSlot(slot);
        if (index == null) return const SizedBox.shrink();
        final item = items[index];
        final count = widget.api.confirmedPartCount(item.id);
        if (_selectedGridDensity == LibraryViewDensity.details &&
            _state.scope != LibraryBrowseScope.directory) {
          return _buildDetailsRow(item, count);
        }
        return switch (_state.scope) {
          LibraryBrowseScope.directory => _buildDirectoryEntry(item, count),
          LibraryBrowseScope.genres ||
          LibraryBrowseScope.tags => _LibraryFacetCard(
            key: ValueKey('library-group-${item.id}'),
            item: item,
            icon: _state.scope.icon,
            imageRequest: widget.api.imageRequest(item, maxWidth: 500),
            onTap: () => _open(item),
          ),
          LibraryBrowseScope.media ||
          LibraryBrowseScope.favorites ||
          LibraryBrowseScope.facet => _buildMediaEntryCard(
            item,
            landscape: geometry is LibraryLandscapeGridGeometry,
          ),
        };
      }, childCount: items.length + slots.firstRowBlanks),
    );
  }

  Widget _buildDetailsRow(
    EmbyItem item,
    int? count, {
    LibraryWatchStatus? folderStatus,
  }) {
    final status = LibraryWatchStatus.isDirectory(item)
        ? folderStatus ?? LibraryWatchStatus.forDirectory(item)
        : LibraryWatchStatus.forItem(item);
    return InkWell(
      key: ValueKey('library-item-${item.id}'),
      onTap: () => _open(item),
      onLongPress: item.isPlayable ? () => _showQuickActions(item) : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Row(
          spacing: 12,
          children: [
            SizedBox(
              width: 96,
              height: 62,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    EmbyImage(
                      request: widget.api.imageRequest(item),
                      icon: item.isFolder
                          ? Icons.folder_outlined
                          : item.isPhoto
                          ? Icons.photo_outlined
                          : Icons.movie_outlined,
                    ),
                    LibraryWatchStatusOverlay(
                      status: status,
                      isFavorite: item.userData.isFavorite,
                      showBadge: false,
                    ),
                    MediaCardMarkers(item: item, confirmedPartCount: count),
                  ],
                ),
              ),
            ),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 4,
                children: [
                  Text(
                    item.name,
                    style: Theme.of(
                      context,
                    ).textTheme.titleSmall?.copyWith(height: 1.3),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  Row(
                    spacing: 8,
                    children: [
                      if (status != null)
                        Flexible(
                          child: LibraryWatchStatusBadge(status: status),
                        ),
                      Expanded(
                        child: Text(
                          item.subtitle,
                          style: Theme.of(
                            context,
                          ).textTheme.bodySmall?.copyWith(height: 1.3),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMediaEntryCard(EmbyItem item, {required bool landscape}) {
    final key = ValueKey('library-item-${item.id}');
    if (_usesPhotoCards && item.isPhoto) {
      return LibraryPhotoCard(
        key: key,
        item: item,
        imageRequest: widget.api.imageRequest(item, maxWidth: 600),
        onTap: () => _open(item),
      );
    }
    if (_usesPhotoCards || _usesMixedCards) {
      return LibraryMixedEntryCard(
        key: key,
        item: item,
        imageRequest: widget.api.imageRequest(item, maxWidth: 600),
        onTap: () => _open(item),
        confirmedPartCount: widget.api.confirmedPartCount(item.id),
        onLongPress: item.isPlayable ? () => _showQuickActions(item) : null,
      );
    }
    if (landscape) {
      return MediaLandscapeCard(
        key: key,
        item: item,
        width: double.infinity,
        imageRequest:
            widget.api.imageRequest(item, type: 'Backdrop', maxWidth: 600) ??
            widget.api.imageRequest(item),
        onTap: () => _open(item),
        confirmedPartCount: widget.api.confirmedPartCount(item.id),
        onLongPress: item.isPlayable ? () => _showQuickActions(item) : null,
      );
    }
    return MediaPosterCard(
      key: key,
      item: item,
      width: double.infinity,
      imageRequest: widget.api.imageRequest(item),
      onTap: () => _open(item),
      confirmedPartCount: widget.api.confirmedPartCount(item.id),
      onLongPress: item.isPlayable ? () => _showQuickActions(item) : null,
    );
  }

  Future<void> _openDetails(EmbyItem item) async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ItemDetailScreen(
          api: widget.api,
          initialItem: item,
          downloads: widget.downloads,
          navigationActions: widget.navigationActions,
          platformCapabilities: widget.platformCapabilities,
          libraryOrigin: _libraryBrowseOrigin,
        ),
      ),
    );
    _syncViewDensity();
  }

  Future<void> _showQuickActions(EmbyItem item) {
    if (_unplayed) _grid.remember(item);
    final folderVideo =
        resolveLibraryEntryAction(widget.profile, _state.scope, item) ==
        LibraryEntryAction.playFolderVideo;
    return showMediaQuickActions(
      context,
      api: widget.api,
      item: item,
      downloads: widget.downloads,
      onPlay: folderVideo ? () => _playFolderVideo(item) : null,
      onDetails: folderVideo ? () => _openDetails(item) : null,
      refresh: () => _refreshUserData([item.id]),
    ).whenComplete(() => _finishVideoVisit(item.id));
  }

  Widget _directoryBreadcrumbs() => SingleChildScrollView(
    key: const ValueKey('library-directory-breadcrumbs'),
    padding: const EdgeInsets.symmetric(horizontal: 16),
    scrollDirection: Axis.horizontal,
    child: Row(
      children: [
        for (final (label, route) in widget.ancestors) ...[
          TextButton(
            onPressed: () {
              if (route.isActive) {
                Navigator.of(
                  context,
                ).popUntil((current) => identical(current, route));
              }
            },
            child: Text(label),
          ),
          const Icon(Icons.chevron_right, size: 16),
        ],
        Text(widget.view.name),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final largeIPadLandscape = _isLargeIPadLandscape(context);
    _grid.bind(_displayItems);
    final geometry = _gridGeometry(context, largeIPadLandscape);
    final title = _state.facet?.name ?? widget.view.name;
    final navigationActions = widget.navigationActions;
    return Scaffold(
      bottomNavigationBar: OfflineBrowseBanner(
        api: widget.api,
        onRetry: () => unawaited(_refresh()),
      ),
      appBar: usesWideHomeNavigation(context) && navigationActions != null
          ? LargeScreenPageChrome(
              title: title,
              navigationActions: navigationActions,
            )
          : AppBar(title: Text(title)),
      body: Stack(
        fit: StackFit.expand,
        children: [
          NotificationListener<ScrollNotification>(
            onNotification: _onScrollNotification,
            child: RefreshIndicator(
              onRefresh: _refresh,
              child: CustomScrollView(
                controller: _controller,
                physics: const AlwaysScrollableScrollPhysics(),
                slivers: [
                  if (_isRoot)
                    SliverToBoxAdapter(
                      child: _LibraryScopeBar(
                        selected: _state.scope,
                        scopes: _visibleScopes,
                        onSelected: (scope) =>
                            _dispatch(LibraryScopeSelected(scope)),
                      ),
                    ),
                  if (_state.scope.supportsSorting || _isMediaScope)
                    PinnedHeaderSliver(
                      child: ColoredBox(
                        color: Theme.of(context).scaffoldBackgroundColor,
                        child: _LibraryBrowseToolbar(
                          primaryResultLabel: _countLabel,
                          scanProgressLabel: _statistics.scanProgressLabel,
                          sortBy: _state.sortBy,
                          sortOrder: _state.sortOrder,
                          showPlaybackActions:
                              _isMediaScope && widget.profile.supportsPlayAll,
                          canPlay: _canPlayCompleteResult,
                          showFilter: _showFilter,
                          filterSummary: _filterSummary,
                          canReset: _isRoot,
                          canClearScan: _activeScanKey != null,
                          largeLayout: MediaQuery.sizeOf(context).width >= 1024,
                          videoOnly:
                              _state.mediaType == LibraryMediaType.all &&
                              widget.profile.allowedMediaTypes.contains(
                                LibraryMediaType.photo,
                              ),
                          onPlayAll: () => unawaited(_playAll()),
                          onShuffle: () => unawaited(_playAll(shuffle: true)),
                          onSortSelected: (sortBy) => _dispatch(
                            LibrarySortChanged(
                              sortBy: sortBy,
                              sortOrder: _state.sortOrder,
                            ),
                          ),
                          onToggleSortOrder: () => _dispatch(
                            LibrarySortChanged(
                              sortBy: _state.sortBy,
                              sortOrder:
                                  _state.sortOrder == LibrarySortOrder.ascending
                                  ? LibrarySortOrder.descending
                                  : LibrarySortOrder.ascending,
                            ),
                          ),
                          onShowFilter: _showFilters,
                          onMoreSelected: _selectMore,
                          density: _showsDensityControl ? _density : null,
                          onDensitySelected: _loadingDensity
                              ? null
                              : _changeDensity,
                        ),
                      ),
                    )
                  else
                    SliverToBoxAdapter(child: _buildSectionSummary(context)),
                  if (_state.scope == LibraryBrowseScope.directory &&
                      widget.ancestors.isNotEmpty)
                    SliverToBoxAdapter(child: _directoryBreadcrumbs()),
                  if (_alphabetEnabled && !_state.alphabetFilter.isAll)
                    SliverToBoxAdapter(
                      child: LibraryAlphabetFilterChip(
                        filter: _state.alphabetFilter,
                        onClear: () => _dispatch(
                          const LibraryAlphabetFilterSelected(AllItems()),
                        ),
                      ),
                    ),
                  if (_grid.cards.isEmpty || _loadingDensity)
                    SliverLayoutBuilder(
                      builder: (context, constraints) {
                        _schedulePendingPositionRestore();
                        return SliverFillRemaining(
                          child: _loading || _loadingDensity
                              ? const MediaSkeleton()
                              : _loadFailed
                              ? _FixedLibraryErrorState(onRetry: _retryLoad)
                              : EmptyState(
                                  icon: _emptyIcon,
                                  title: _emptyTitle,
                                ),
                        );
                      },
                    )
                  else
                    _buildGrid(geometry),
                  if (!_loadingDensity &&
                      _grid.cards.isNotEmpty &&
                      (_loading ||
                          _loadFailed ||
                          _isReloadingCurrentGeneration))
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.all(20),
                        child: _loadFailed
                            ? Center(
                                child: TextButton.icon(
                                  key: const ValueKey('library-scan-retry'),
                                  onPressed: _retryLoad,
                                  icon: const Icon(Icons.refresh),
                                  label: const Text('统计中断，重试'),
                                ),
                              )
                            : const Center(child: CircularProgressIndicator()),
                      ),
                    ),
                ],
              ),
            ),
          ),
          LibraryPositionOverlay(
            controller: _positionController,
            statistics: _statistics,
          ),
          if (_alphabetEnabled)
            LibraryAlphabetNavigation(
              selected: _state.alphabetFilter,
              onSelected: (filter) =>
                  _dispatch(LibraryAlphabetFilterSelected(filter)),
            ),
        ],
      ),
    );
  }

  Widget _buildSectionSummary(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
    child: Text(
      _countLabel,
      key: const ValueKey('library-section-total'),
      style: Theme.of(context).textTheme.bodySmall?.copyWith(
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    ),
  );

  String get _countLabel => _statistics.primaryResultLabel;

  IconData get _emptyIcon => _state.localFilter != LibraryLocalMediaFilter.all
      ? _state.localFilter.emptyIcon
      : _state.scope.icon;

  String get _emptyTitle {
    if (_state.localFilter != LibraryLocalMediaFilter.all) {
      return _state.localFilter.emptyTitle;
    }
    if (_state.scope.supportsFiltering &&
        (_state.activeFilterCount > 0 ||
            _state.mediaType != LibraryMediaType.all)) {
      return '没有符合筛选条件的项目';
    }
    return _state.scope.emptyTitle;
  }
}

class _FixedLibraryErrorState extends StatelessWidget {
  const _FixedLibraryErrorState({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      key: const ValueKey('library-load-error'),
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.cloud_off_outlined, size: 44),
            const SizedBox(height: 12),
            const Text('加载失败，请重试'),
            const SizedBox(height: 12),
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
