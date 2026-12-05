import 'dart:async';

import 'package:flutter/material.dart';

import '../core/diagnostic_log.dart';
import '../data/emby_api.dart';
import '../data/browse_refresh_binding.dart';
import '../downloads/download_service.dart';
import '../library/library_browse_state.dart';
import '../library/library_content_profile.dart';
import '../library/library_entry_action.dart';
import '../library/library_local_media_scan_service.dart';
import '../library/library_navigation_context.dart';
import '../images/emby_image_request.dart';
import '../models/emby_models.dart';
import '../photos/photo_sequence_source.dart';
import '../realtime/realtime_refresh_binding.dart';
import '../settings/library_category_settings.dart';
import '../settings/library_sort_preferences.dart';
import 'item_detail_screen.dart';
import 'home_shell_navigation.dart';
import 'library_screen.dart';
import 'photos/photo_viewer_screen.dart';
import 'media_playback_launcher.dart';
import 'media_quick_actions.dart';
import 'widgets/media_widgets.dart';
import 'widgets/media_skeleton.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    required this.api,
    this.downloads,
    this.categorySettings = const LibraryCategorySettings(),
    this.onCategorySettingsChanged,
    this.sortPreferenceStore,
    this.libraryScanService,
    this.navigationActions,
  });

  final EmbyApi api;
  final DownloadService? downloads;
  final LibraryCategorySettings categorySettings;
  final Future<void> Function(LibraryCategorySettings)?
  onCategorySettingsChanged;
  final LibrarySortPreferenceStore? sortPreferenceStore;
  final LibraryLocalMediaScanService? libraryScanService;
  final HomeShellNavigationActions? navigationActions;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  late Future<HomeData> _future;
  late final RealtimeRefreshBinding _realtimeRefresh;
  late final BrowseRefreshBinding _browseRefresh;
  final Map<String, HomeLatestSection> _latestSections = {};
  List<EmbyItem> _nextUp = const [];
  List<EmbyItem> _localResume = const [];
  Map<String, String> _localRoots = const {};
  String? _selectedSpotlightId;
  bool _savingSpotlight = false;
  int _loadGeneration = 0;
  bool _openingLibrary = false;

  @override
  void initState() {
    super.initState();
    _future = _loadHome(_loadGeneration);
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

  @override
  void dispose() {
    _browseRefresh.dispose();
    unawaited(_realtimeRefresh.dispose());
    super.dispose();
  }

  Future<void> _refresh() async {
    final generation = ++_loadGeneration;
    final future = _loadHome(generation);
    setState(() {
      _future = future;
    });
    await future;
  }

  Future<HomeData> _loadHome(int generation) async {
    final resume = _loadLocalResume(generation);
    final data = await widget.api.getHomeBase();
    if (mounted && generation == _loadGeneration) {
      unawaited(_loadLatestSections(data.views, generation));
      unawaited(_loadNextUp(generation));
    }
    await resume;
    return data;
  }

  Future<void> _loadLocalResume(int generation) async {
    final entries = await widget.api.multipartHistory.entries();
    if (mounted && generation == _loadGeneration) {
      setState(() {
        _localResume = entries
            .map((entry) => entry.localCard)
            .whereType<EmbyItem>()
            .toList();
        _localRoots = {
          for (final entry in entries.reversed)
            for (final partId in entry.relatedPartIds) partId: entry.rootId,
        };
      });
    }
  }

  Future<void> _loadNextUp(int generation) async {
    try {
      final entries = await widget.api.getNextUpItems();
      if (!mounted || generation != _loadGeneration) return;
      setState(() => _nextUp = entries);
    } on EmbyApiException {
      // This optional shelf has its own cache and failure boundary.
    }
  }

  Future<void> _hideSpotlight() async {
    final update = widget.onCategorySettingsChanged;
    if (update == null || _savingSpotlight) return;
    _savingSpotlight = true;
    try {
      await update(widget.categorySettings.copyWith(showHomeSpotlight: false));
    } catch (error, stackTrace) {
      DiagnosticLog.instance.error(
        'settings',
        'Homepage spotlight settings update failed',
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('设置保存失败，请重试')));
      }
    } finally {
      _savingSpotlight = false;
    }
  }

  List<EmbyItem> _resumeShelf(List<EmbyItem> entries) {
    final ids = <String>{};
    String rootId(EmbyItem entry) =>
        widget.api.knownMultipart(entry.id)?.root.id ??
        _localRoots[entry.id] ??
        entry.id;
    final roots = {
      for (final entry in entries)
        if (rootId(entry) == entry.id) entry.id: entry,
    };
    return [
      for (final entry in [..._localResume, ...entries])
        if (ids.add(rootId(entry)))
          _localResume.any((local) => local.id == entry.id)
              ? entry
              : roots[rootId(entry)] ??
                    widget.api.knownMultipart(entry.id)?.root ??
                    entry,
    ];
  }

  Future<void> _loadLatestSections(List<EmbyItem> views, int generation) async {
    const concurrency = 4;
    for (var start = 0; start < views.length; start += concurrency) {
      if (!mounted || generation != _loadGeneration) return;
      final end = (start + concurrency).clamp(0, views.length);
      await Future.wait(
        views.sublist(start, end).map((library) async {
          final section = await widget.api.getHomeLatestSection(library);
          if (!mounted || generation != _loadGeneration) return;
          setState(() {
            if (section == null) {
              _latestSections.remove(library.id);
            } else {
              _latestSections[library.id] = section;
            }
          });
        }),
      );
    }
  }

  List<HomeLatestSection> _orderedLatestSections(HomeData data) {
    final sections = <String, HomeLatestSection>{
      for (final section in data.latestSections) section.library.id: section,
      ..._latestSections,
    };
    return data.views
        .map((view) => sections[view.id])
        .whereType<HomeLatestSection>()
        .toList(growable: false);
  }

  Future<void> _openDetail(
    EmbyItem item, {
    LibraryBrowseOrigin? libraryOrigin,
  }) async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ItemDetailScreen(
          api: widget.api,
          initialItem: item,
          downloads: widget.downloads,
          navigationActions: widget.navigationActions,
          libraryOrigin: libraryOrigin,
        ),
      ),
    );
    if (mounted) await _refresh();
  }

  Future<void> _openLatest(HomeLatestSection section, EmbyItem item) async {
    final profile = LibraryContentProfile.fromCollectionType(
      section.library.collectionType,
    );
    switch (resolveLibraryEntryAction(
      profile,
      LibraryBrowseScope.media,
      item,
    )) {
      case LibraryEntryAction.openDirectory:
        await Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => LibraryBrowseScreen.directory(
              api: widget.api,
              view: item,
              downloads: widget.downloads,
              categorySettings: widget.categorySettings,
              profile: profile,
              libraryScanService: widget.libraryScanService,
              navigationActions: widget.navigationActions,
              libraryRoot: section.library,
              sortPreferenceStore: widget.sortPreferenceStore,
            ),
          ),
        );
      case LibraryEntryAction.openPhoto:
        await _openShelfPhoto(section, item);
        return;
      case LibraryEntryAction.openDetail:
        await _openDetail(
          item,
          libraryOrigin: LibraryBrowseOrigin(
            rootView: section.library,
            profile: profile,
          ),
        );
        return;
      case LibraryEntryAction.openFacet:
      case LibraryEntryAction.unsupported:
        return;
    }
    if (mounted) await _refresh();
  }

  Future<void> _openShelfPhoto(HomeLatestSection section, EmbyItem item) async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PhotoViewerScreen(
          api: widget.api,
          downloads: widget.downloads,
          source: FilteredLibraryPhotoSource(
            queryFingerprint: 'home-latest:${section.library.id.hashCode}',
            initialItems: section.items,
            initialItemId: item.id,
            initialRawCursor: section.items.length,
            initialTotalCount: section.items.length,
            initialHasMore: false,
            loadPage: ({required startIndex, required limit}) async =>
                const EmbyItemPage(items: [], totalRecordCount: 0),
          ),
        ),
      ),
    );
  }

  Future<void> _openLibrary(EmbyItem library) async {
    if (_openingLibrary) return;
    _openingLibrary = true;
    try {
      final preference = await restoreLibraryRootPreference(
        api: widget.api,
        libraryId: library.id,
        store: widget.sortPreferenceStore,
      );
      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => LibraryBrowseScreen.root(
            api: widget.api,
            view: library,
            downloads: widget.downloads,
            categorySettings: widget.categorySettings,
            sortPreferenceStore: widget.sortPreferenceStore,
            libraryScanService: widget.libraryScanService,
            navigationActions: widget.navigationActions,
            initialState: preference.browseState,
            initialDensity: preference.density,
          ),
        ),
      );
      if (mounted) await _refresh();
    } finally {
      _openingLibrary = false;
    }
  }

  Future<void> _play(EmbyItem item) async {
    if (_openingPlayback) return;
    _openingPlayback = true;
    try {
      await openMediaPlayback(
        context,
        api: widget.api,
        downloads: widget.downloads,
        item: item,
      );
    } finally {
      _openingPlayback = false;
    }
    if (mounted) await _refresh();
  }

  bool _openingPlayback = false;

  Future<void> _quickActions(EmbyItem item) => showMediaQuickActions(
    context,
    api: widget.api,
    item: item,
    downloads: widget.downloads,
    refresh: _refresh,
  );

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<HomeData>(
      future: _future,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting &&
            !snapshot.hasData) {
          return const MediaSkeleton(shelf: true);
        }
        if (snapshot.hasError) {
          return ErrorState(error: snapshot.error!, onRetry: () => _refresh());
        }
        final data = snapshot.data!;
        final latestSections = _orderedLatestSections(data);
        if (data.views.isEmpty &&
            data.resume.isEmpty &&
            latestSections.isEmpty &&
            _localResume.isEmpty &&
            _nextUp.isEmpty) {
          return RefreshIndicator(
            onRefresh: _refresh,
            child: const CustomScrollView(
              physics: AlwaysScrollableScrollPhysics(),
              slivers: [
                SliverFillRemaining(
                  child: EmptyState(
                    icon: Icons.video_library_outlined,
                    title: '媒体库是空的',
                    message: '在 Emby 服务器添加媒体后，下拉刷新即可看到。',
                  ),
                ),
              ],
            ),
          );
        }

        final resume = _resumeShelf(data.resume);
        final spotlightIds = <String>{};
        final featured = [
          for (final section in latestSections)
            for (final item in section.items)
              if (!item.isPhoto &&
                  (item.isPlayable || item.isSeries) &&
                  (item.backdropImageTags.isNotEmpty ||
                      item.imageTags['Primary']?.isNotEmpty == true) &&
                  spotlightIds.add(item.id))
                (section: section, item: item),
        ].take(6).toList(growable: false);
        return RefreshIndicator(
          onRefresh: _refresh,
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.only(top: 6, bottom: 30),
            children: [
              if (widget.categorySettings.showHomeSpotlight &&
                  featured.isNotEmpty)
                _HomeSpotlight(
                  key: const ValueKey('home-spotlight'),
                  api: widget.api,
                  entries: featured,
                  selectedId: _selectedSpotlightId,
                  onPageSelected: (id) => _selectedSpotlightId = id,
                  onPlay: _play,
                  onOpen: (entry) => _openLatest(entry.section, entry.item),
                  onHide: widget.onCategorySettingsChanged == null
                      ? null
                      : _hideSpotlight,
                ),
              if (data.views.isNotEmpty)
                _LibraryShelf(
                  items: data.views,
                  api: widget.api,
                  onTap: _openLibrary,
                ),
              if (resume.isNotEmpty)
                _LandscapeShelf(
                  title: '继续观看',
                  items: resume,
                  api: widget.api,
                  onTap: _openDetail,
                  onPlay: _play,
                  onActions: _quickActions,
                  localResumeIds: _localResume.map((entry) => entry.id).toSet(),
                ),
              if (_nextUp.isNotEmpty)
                _LandscapeShelf(
                  title: '接下来观看',
                  items: _nextUp,
                  api: widget.api,
                  onTap: _openDetail,
                  onPlay: _play,
                  onActions: _quickActions,
                ),
              for (final section in latestSections)
                if (_prefersLandscape(section))
                  _LandscapeShelf(
                    title: '最新${section.library.name}',
                    items: section.items,
                    api: widget.api,
                    onTap: (item) => _openLatest(section, item),
                    onActions: _quickActions,
                    onTitleTap: () => _openLibrary(section.library),
                  )
                else
                  _PosterShelf(
                    title: '最新${section.library.name}',
                    items: section.items,
                    api: widget.api,
                    onTap: (item) => _openLatest(section, item),
                    onActions: _quickActions,
                    onTitleTap: () => _openLibrary(section.library),
                  ),
            ],
          ),
        );
      },
    );
  }

  bool _prefersLandscape(HomeLatestSection section) {
    var landscape = 0;
    var portrait = 0;
    for (final item in section.items) {
      final ratio = item.primaryImageAspectRatio;
      if (ratio == null || ratio <= 0) continue;
      if (ratio >= 1.2) {
        landscape++;
      } else {
        portrait++;
      }
    }
    if (landscape + portrait > 0) return landscape > portrait;
    return switch (section.library.collectionType?.toLowerCase()) {
      'homevideos' || 'musicvideos' => true,
      _ => false,
    };
  }
}

typedef _SpotlightEntry = ({HomeLatestSection section, EmbyItem item});

class _HomeSpotlight extends StatefulWidget {
  const _HomeSpotlight({
    super.key,
    required this.api,
    required this.entries,
    required this.selectedId,
    required this.onPageSelected,
    required this.onPlay,
    required this.onOpen,
    required this.onHide,
  });

  final EmbyApi api;
  final List<_SpotlightEntry> entries;
  final String? selectedId;
  final ValueChanged<String> onPageSelected;
  final ValueChanged<EmbyItem> onPlay;
  final ValueChanged<_SpotlightEntry> onOpen;
  final VoidCallback? onHide;

  @override
  State<_HomeSpotlight> createState() => _HomeSpotlightState();
}

class _HomeSpotlightState extends State<_HomeSpotlight> {
  late int _index;
  late final PageController _pages;
  int? _pendingPage;

  @override
  void initState() {
    super.initState();
    final restored = widget.entries.indexWhere(
      (entry) => entry.item.id == widget.selectedId,
    );
    _index = restored < 0 ? 0 : restored;
    _pages = PageController(initialPage: _index, keepPage: false);
  }

  @override
  void didUpdateWidget(covariant _HomeSpotlight oldWidget) {
    super.didUpdateWidget(oldWidget);
    final previousId = oldWidget.entries[_index].item.id;
    final restored = widget.entries.indexWhere(
      (entry) => entry.item.id == previousId,
    );
    final next = restored < 0
        ? _index.clamp(0, widget.entries.length - 1)
        : restored;
    if (next == _index) return;
    _index = next;
    _pendingPage = next;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _pendingPage != next) return;
      if (_pages.hasClients) _pages.jumpToPage(next);
      _pendingPage = null;
      widget.onPageSelected(widget.entries[next].item.id);
    });
  }

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  void _selectPage(int index) {
    if (_pendingPage != null || index >= widget.entries.length) return;
    if (_index != index) setState(() => _index = index);
    widget.onPageSelected(widget.entries[index].item.id);
  }

  void _move(int delta) {
    unawaited(
      _pages.animateToPage(
        _index + delta,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
      ),
    );
  }

  Widget _page(_SpotlightEntry entry, bool wide) {
    final item = entry.item;
    final playable = item.canPlay && item.isPlayable && !item.isSeries;
    final detailLabel = item.isSeries ? '选集' : '详情';
    final actionLabel = playable ? '播放' : detailLabel;
    final image =
        widget.api.imageRequest(item, type: 'Backdrop', maxWidth: 1000) ??
        widget.api.imageRequest(item, maxWidth: 1000);
    final artwork = EmbyImage(
      key: const ValueKey('home-spotlight-artwork'),
      request: image,
      fit: BoxFit.contain,
      preserveDecodeAspectRatio: true,
    );
    final info = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          item.name,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.titleLarge?.copyWith(
            color: Colors.white,
            fontWeight: FontWeight.w800,
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            FilledButton.icon(
              key: const ValueKey('home-spotlight-primary'),
              onPressed: playable
                  ? () => widget.onPlay(item)
                  : () => widget.onOpen(entry),
              icon: Icon(
                playable
                    ? Icons.play_arrow_rounded
                    : item.isSeries
                    ? Icons.list
                    : Icons.info_outline,
              ),
              label: Text(actionLabel),
            ),
            if (playable)
              FilledButton.tonalIcon(
                onPressed: () => widget.onOpen(entry),
                icon: const Icon(Icons.info_outline),
                label: const Text('详情'),
              ),
          ],
        ),
      ],
    );
    return ColoredBox(
      color: const Color(0xFF202629),
      child: wide
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  flex: 4,
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(52, 12, 12, 12),
                      child: info,
                    ),
                  ),
                ),
                Expanded(
                  flex: 5,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(0, 12, 52, 18),
                    child: artwork,
                  ),
                ),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                    child: artwork,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
                  child: info,
                ),
              ],
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final wide = usesWideHomeNavigation(context);
    final canFlip = wide && widget.entries.length > 1;
    final textGrowth = (MediaQuery.textScalerOf(context).scale(20) - 20).clamp(
      0.0,
      40.0,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth - 32;
        final baseHeight = wide
            ? (width / 4.6).clamp(176.0, 240.0)
            : width * 9 / 16 + 124;
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: SizedBox(
            height: baseHeight + textGrowth * 3,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  PageView.builder(
                    controller: _pages,
                    onPageChanged: _selectPage,
                    itemCount: widget.entries.length,
                    itemBuilder: (_, index) => _page(widget.entries[index], wide),
                  ),
                  if (canFlip && _index > 0)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: IconButton.filledTonal(
                        tooltip: '上一项精选',
                        onPressed: () => _move(-1),
                        icon: const Icon(Icons.navigate_before),
                      ),
                    ),
                  if (canFlip && _index < widget.entries.length - 1)
                    Align(
                      alignment: Alignment.centerRight,
                      child: IconButton.filledTonal(
                        tooltip: '下一项精选',
                        onPressed: () => _move(1),
                        icon: const Icon(Icons.navigate_next),
                      ),
                    ),
                  if (widget.onHide != null)
                    Align(
                      alignment: Alignment.topRight,
                      child: PopupMenuButton<bool>(
                        tooltip: '精选选项',
                        icon: const Icon(Icons.more_vert, color: Colors.white),
                        onSelected: (_) => widget.onHide!(),
                        itemBuilder: (_) => const [
                          PopupMenuItem(value: true, child: Text('隐藏精选')),
                        ],
                      ),
                    ),
                  if (widget.entries.length > 1)
                    Positioned(
                      right: 12,
                      bottom: 10,
                      child: Semantics(
                        label: '精选第 ${_index + 1} 项，共 ${widget.entries.length} 项',
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            for (
                              var index = 0;
                              index < widget.entries.length;
                              index++
                            )
                              Container(
                                width: 6,
                                height: 6,
                                margin: const EdgeInsets.only(left: 4),
                                decoration: BoxDecoration(
                                  color: index == _index
                                      ? Colors.white
                                      : Colors.white54,
                                  shape: BoxShape.circle,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title, this.onTap});

  final String title;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final content = Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(
                context,
              ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
            ),
          ),
          if (onTap != null) ...[
            const SizedBox(width: 5),
            const Icon(Icons.chevron_right, size: 20),
          ],
        ],
      ),
    );
    if (onTap == null) return content;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(4),
      child: content,
    );
  }
}

class _LibraryShelf extends StatelessWidget {
  const _LibraryShelf({
    required this.items,
    required this.api,
    required this.onTap,
  });

  final List<EmbyItem> items;
  final EmbyApi api;
  final ValueChanged<EmbyItem> onTap;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth < 600
            ? (constraints.maxWidth * 0.68).clamp(210.0, 250.0)
            : (constraints.maxWidth * .19).clamp(180.0, 220.0);
        final labelHeight =
            7 + MediaQuery.textScalerOf(context).scale(13) * 1.2 + 8;
        return Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 16),
                child: _SectionHeader(title: '我的媒体'),
              ),
              const SizedBox(height: 9),
              SizedBox(
                height: width * 9 / 16 + labelHeight,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  itemCount: items.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 12),
                  itemBuilder: (context, index) {
                    final item = items[index];
                    final imageRequest =
                        api.imageRequest(
                          item,
                          type: 'Backdrop',
                          maxWidth: 700,
                        ) ??
                        api.imageRequest(item, maxWidth: 700);
                    return SizedBox(
                      width: width,
                      child: InkWell(
                        onTap: () => onTap(item),
                        borderRadius: BorderRadius.circular(6),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            AspectRatio(
                              aspectRatio: 16 / 9,
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(6),
                                child: EmbyImage(
                                  request: imageRequest,
                                  icon: Icons.video_library_outlined,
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
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _LandscapeShelf extends StatelessWidget {
  const _LandscapeShelf({
    required this.title,
    required this.items,
    required this.api,
    required this.onTap,
    this.onPlay,
    this.onTitleTap,
    this.onActions,
    this.localResumeIds = const {},
  });

  final String title;
  final List<EmbyItem> items;
  final EmbyApi api;
  final ValueChanged<EmbyItem> onTap;
  final ValueChanged<EmbyItem>? onPlay;
  final VoidCallback? onTitleTap;
  final ValueChanged<EmbyItem>? onActions;
  final Set<String> localResumeIds;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth < 600
            ? (constraints.maxWidth * 0.76).clamp(250.0, 320.0)
            : (constraints.maxWidth * .30).clamp(280.0, 350.0);
        return _ShelfFrame(
          title: title,
          onTitleTap: onTitleTap,
          height:
              width * 9 / 16 +
              MediaLandscapeCard.minimumMetadataHeight(context),
          children: [
            for (final item in items)
              MediaLandscapeCard(
                item: item,
                width: width,
                imageRequest: _landscapeImageRequest(api, item),
                onTap: () => onTap(item),
                onPlay: onPlay == null ? null : () => onPlay!(item),
                confirmedPartCount: api.confirmedPartCount(item.id),
                subtitleOverride: localResumeIds.contains(item.id)
                    ? '本机续播'
                    : null,
                onLongPress: onActions == null || !item.isPlayable
                    ? null
                    : () => onActions!(item),
              ),
          ],
        );
      },
    );
  }

  EmbyImageRequest? _landscapeImageRequest(EmbyApi api, EmbyItem item) {
    if (item.type == 'Movie' || item.type == 'Series') {
      return api.imageRequest(item, type: 'Backdrop', maxWidth: 900) ??
          api.imageRequest(item, maxWidth: 900);
    }
    return api.imageRequest(item, maxWidth: 900) ??
        api.imageRequest(item, type: 'Backdrop', maxWidth: 900);
  }
}

class _PosterShelf extends StatelessWidget {
  const _PosterShelf({
    required this.title,
    required this.items,
    required this.api,
    required this.onTap,
    required this.onTitleTap,
    this.onActions,
  });

  final String title;
  final List<EmbyItem> items;
  final EmbyApi api;
  final ValueChanged<EmbyItem> onTap;
  final VoidCallback onTitleTap;
  final ValueChanged<EmbyItem>? onActions;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth < 600
            ? (constraints.maxWidth * 0.31).clamp(112.0, 132.0)
            : constraints.maxWidth < 1000
            ? 142.0
            : 154.0;
        return _ShelfFrame(
          title: title,
          onTitleTap: onTitleTap,
          height: width * 1.5 + MediaPosterCard.minimumMetadataHeight(context),
          children: [
            for (final item in items)
              MediaPosterCard(
                item: item,
                width: width,
                imageRequest: api.imageRequest(item, maxWidth: 500),
                onTap: () => onTap(item),
                confirmedPartCount: api.confirmedPartCount(item.id),
                onLongPress: onActions == null || !item.isPlayable
                    ? null
                    : () => onActions!(item),
              ),
          ],
        );
      },
    );
  }
}

class _ShelfFrame extends StatelessWidget {
  const _ShelfFrame({
    required this.title,
    required this.height,
    required this.children,
    this.onTitleTap,
  });

  final String title;
  final double height;
  final List<Widget> children;
  final VoidCallback? onTitleTap;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: _SectionHeader(title: title, onTap: onTitleTap),
          ),
          const SizedBox(height: 8),
          SizedBox(
            height: height,
            child: ListView.separated(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              scrollDirection: Axis.horizontal,
              itemCount: children.length,
              separatorBuilder: (_, _) => const SizedBox(width: 12),
              itemBuilder: (_, index) => children[index],
            ),
          ),
        ],
      ),
    );
  }
}
