import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
    this.sortPreferenceStore,
    this.libraryScanService,
    this.navigationActions,
  });

  final EmbyApi api;
  final DownloadService? downloads;
  final LibraryCategorySettings categorySettings;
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
  bool _showSpotlight = true;
  int _spotlightIndex = 0;
  SharedPreferencesAsync get _homePreferences => SharedPreferencesAsync();
  String get _spotlightKey => 'home.${widget.api.scope.databaseKey}.spotlight';
  int _loadGeneration = 0;
  bool _openingLibrary = false;

  @override
  void initState() {
    super.initState();
    _future = _loadHome(_loadGeneration);
    unawaited(_loadSpotlightPreference());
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
      _latestSections.clear();
      _nextUp = const [];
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

  Future<void> _loadSpotlightPreference() async {
    try {
      final enabled = await _homePreferences.getBool(_spotlightKey);
      if (mounted && enabled != null) setState(() => _showSpotlight = enabled);
    } catch (_) {}
  }

  void _toggleSpotlight() {
    setState(() => _showSpotlight = !_showSpotlight);
    unawaited(_saveSpotlightPreference());
  }

  Future<void> _saveSpotlightPreference() async {
    try {
      await _homePreferences.setBool(_spotlightKey, _showSpotlight);
    } catch (_) {}
  }

  Widget _spotlight(List<EmbyItem> entries) {
    final index = _spotlightIndex % entries.length;
    final featured = entries[index];
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: AspectRatio(
        aspectRatio: 2.4,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Stack(
            fit: StackFit.expand,
            children: [
              EmbyImage(
                request: widget.api.imageRequest(
                  featured,
                  type: 'Backdrop',
                  maxWidth: 1000,
                ),
              ),
              const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.bottomCenter,
                    end: Alignment.topCenter,
                    colors: [Colors.black87, Colors.transparent],
                    stops: [0, .72],
                  ),
                ),
              ),
              Align(
                alignment: Alignment.bottomLeft,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: FilledButton.tonalIcon(
                    onPressed: () => _openDetail(featured),
                    icon: const Icon(Icons.info_outline),
                    label: Text(
                      featured.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ),
              if (entries.length > 1)
                Align(
                  alignment: Alignment.topRight,
                  child: IconButton.filledTonal(
                    tooltip: '下一部精选',
                    icon: const Icon(Icons.navigate_next),
                    onPressed: () => setState(() => _spotlightIndex++),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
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
          if (!mounted || generation != _loadGeneration || section == null) {
            return;
          }
          setState(() => _latestSections[library.id] = section);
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
            ),
          ),
        );
      case LibraryEntryAction.openPhoto:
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

  Future<void> _openLibrary(EmbyItem library) async {
    if (_openingLibrary) return;
    _openingLibrary = true;
    try {
      final initialState = await restoreLibraryRootSortState(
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
            initialState: initialState,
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
        final featured = latestSections
            .expand((section) => section.items)
            .where(
              (item) =>
                  item.backdropImageTags.isNotEmpty &&
                  spotlightIds.add(item.id),
            )
            .take(6)
            .toList();
        return RefreshIndicator(
          onRefresh: _refresh,
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.only(top: 6, bottom: 30),
            children: [
              if (featured.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Row(
                    children: [
                      const Expanded(child: _SectionHeader(title: '精选')),
                      IconButton(
                        tooltip: _showSpotlight ? '隐藏精选' : '显示精选',
                        onPressed: _toggleSpotlight,
                        icon: Icon(
                          _showSpotlight
                              ? Icons.visibility_off_outlined
                              : Icons.visibility_outlined,
                        ),
                      ),
                    ],
                  ),
                ),
              if (_showSpotlight && featured.isNotEmpty) _spotlight(featured),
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
            : 270.0;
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
                        api.imageRequest(item, maxWidth: 700) ??
                        api.imageRequest(item, type: 'Backdrop', maxWidth: 700);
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
            : (constraints.maxWidth * 0.43).clamp(320.0, 380.0);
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
