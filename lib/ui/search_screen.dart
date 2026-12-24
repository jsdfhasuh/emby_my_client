import 'dart:async';

import 'package:flutter/material.dart';

import '../core/diagnostic_log.dart';
import '../core/server_scope.dart';
import '../data/emby_api.dart';
import '../downloads/download_service.dart';
import '../library/library_browse_state.dart';
import '../library/library_content_profile.dart';
import '../library/library_entry_action.dart';
import '../library/library_grid_geometry.dart';
import '../library/library_local_media_scan_service.dart';
import '../library/library_raw_page_cursor.dart';
import '../models/emby_models.dart';
import '../photos/photo_sequence_source.dart';
import '../realtime/realtime_refresh_binding.dart';
import '../search/search_history_store.dart';
import '../data/browse_refresh_binding.dart';
import 'person_detail_screen.dart';
import 'media_quick_actions.dart';
import 'widgets/media_skeleton.dart';
import '../settings/library_category_settings.dart';
import '../settings/library_sort_preferences.dart';
import 'item_detail_screen.dart';
import 'home_shell_navigation.dart';
import 'library_screen.dart';
import 'photos/photo_viewer_screen.dart';
import 'widgets/library_directory_entry_card.dart';
import 'widgets/library_mixed_entry_card.dart';
import 'widgets/library_photo_card.dart';
import 'widgets/library_result_controls.dart';
import 'widgets/media_widgets.dart';
import 'widgets/person_widgets.dart';

class SearchScreen extends StatefulWidget {
  const SearchScreen({
    super.key,
    required this.api,
    this.downloads,
    this.categorySettings = const LibraryCategorySettings(),
    this.sortPreferenceStore,
    this.libraryScanService,
    this.navigationActions,
    this.historyStore,
  });

  final EmbyApi api;
  final DownloadService? downloads;
  final LibraryCategorySettings categorySettings;
  final LibrarySortPreferenceStore? sortPreferenceStore;
  final LibraryLocalMediaScanService? libraryScanService;
  final HomeShellNavigationActions? navigationActions;
  final SearchHistoryStore? historyStore;

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  static const _pageSize = 60;

  final _controller = TextEditingController();
  final _scrollController = ScrollController();
  Timer? _debounce;
  final List<EmbyItem> _results = [];
  final List<EmbyItem> _people = [];
  int _peopleCursor = 0;
  int? _peopleTotal;
  bool _peopleHasMore = false;
  bool _peopleLoading = false;
  bool _peopleDirty = false;
  Object? _peopleError;
  List<String> _recentSearches = const [];
  SearchItemType _itemType = SearchItemType.all;
  LibraryPlayedFilter _playedFilter = LibraryPlayedFilter.all;
  LibrarySortBy? _sortBy;
  LibrarySortOrder _sortOrder = LibrarySortOrder.ascending;
  bool _waitingForDebounce = false;
  bool _loading = false;
  bool _hasSearched = false;
  bool _hasMore = false;
  Object? _error;
  int? _totalCount;
  bool _totalDirty = false;
  bool _reportedTotalBelowLoaded = false;
  int _generation = 0;
  int _nextStartIndex = 0;
  String _activeQuery = '';
  late final RealtimeRefreshBinding _realtimeRefresh;
  late final BrowseRefreshBinding _browseRefresh;
  late final SearchHistoryStore _historyStore;
  late final ServerScope _scope;

  @override
  void initState() {
    super.initState();
    _historyStore =
        widget.historyStore ?? SharedPreferencesSearchHistoryStore();
    _scope = ServerScope.fromSession(widget.api.session);
    _scrollController.addListener(_onScroll);
    _browseRefresh = BrowseRefreshBinding(
      state: widget.api.browseState,
      refresh: () async {
        if (_activeQuery.isNotEmpty) {
          await _startSearch(_activeQuery, probe: true);
        }
      },
    );
    _realtimeRefresh = RealtimeRefreshBinding(
      client: widget.api.realtime,
      refresh: _refreshRealtime,
      shouldRefresh: (event) =>
          isLibraryRefreshEvent(event, userId: widget.api.session.userId),
    );
    unawaited(_loadHistory());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _browseRefresh.dispose();
    _scrollController
      ..removeListener(_onScroll)
      ..dispose();
    unawaited(_realtimeRefresh.dispose());
    _controller.dispose();
    super.dispose();
  }

  Future<void> _loadHistory() async {
    final recent = await _historyStore.load(_scope);
    if (mounted) setState(() => _recentSearches = recent);
  }

  Future<void> _rememberSearch(String query) async {
    await _historyStore.add(_scope, query);
    await _loadHistory();
  }

  Future<void> _clearHistory() async {
    await _historyStore.clear(_scope);
    if (mounted) setState(() => _recentSearches = const []);
  }

  void _onScroll() {
    if (_scrollController.position.extentAfter >= 700) return;
    if (_error == null) unawaited(_loadMore());
    if (_peopleError == null) unawaited(_loadPeople(_activeQuery, _generation));
  }

  Future<void> _refreshRealtime() async {
    if (_activeQuery.isNotEmpty) await _startSearch(_activeQuery);
  }

  void _onChanged(String value) {
    _debounce?.cancel();
    final query = value.trim();
    if (query.isEmpty) {
      _resetToIdle();
      return;
    }

    final generation = _prepareSearch(query, waitingForDebounce: true);
    _debounce = Timer(
      const Duration(milliseconds: 450),
      () => _loadFirstPages(query, generation),
    );
  }

  int _prepareSearch(String query, {bool waitingForDebounce = false}) {
    final generation = ++_generation;
    setState(() {
      _activeQuery = query;
      _results.clear();
      _resetPeople();
      _peopleHasMore = _itemType == SearchItemType.all;
      _hasSearched = true;
      _hasMore = true;
      _totalCount = null;
      _totalDirty = false;
      _reportedTotalBelowLoaded = false;
      _nextStartIndex = 0;
      _waitingForDebounce = waitingForDebounce;
      _loading = false;
      _error = null;
    });
    return generation;
  }

  void _resetToIdle() {
    _generation++;
    setState(() {
      _activeQuery = '';
      _results.clear();
      _resetPeople();
      _hasSearched = false;
      _hasMore = false;
      _totalCount = null;
      _totalDirty = false;
      _reportedTotalBelowLoaded = false;
      _nextStartIndex = 0;
      _waitingForDebounce = false;
      _loading = false;
      _error = null;
    });
  }

  void _resetPeople() {
    _people.clear();
    _peopleCursor = 0;
    _peopleTotal = null;
    _peopleLoading = false;
    _peopleHasMore = false;
    _peopleError = null;
    _peopleDirty = false;
  }

  Future<void> _startSearch(
    String query, {
    bool remember = false,
    bool probe = false,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      _resetToIdle();
      return;
    }
    _debounce?.cancel();
    final generation = _prepareSearch(trimmed);
    if (remember) unawaited(_rememberSearch(trimmed));
    await _loadFirstPages(trimmed, generation, probe: probe);
  }

  Future<void> _loadFirstPages(
    String query,
    int generation, {
    bool probe = false,
  }) async {
    unawaited(_loadPeople(query, generation, probe: probe));
    await _performSearch(query, generation, probe: probe);
  }

  Future<void> _performSearch(
    String query,
    int generation, {
    bool probe = false,
  }) async {
    if (!mounted || generation != _generation || _loading) return;
    final startIndex = _nextStartIndex;
    setState(() {
      _waitingForDebounce = false;
      _loading = true;
      _error = null;
    });
    try {
      final page = await widget.api.search(
        query,
        startIndex: startIndex,
        limit: _pageSize,
        itemType: _itemType,
        playedFilter: _playedFilter,
        sortBy: _sortBy,
        sortOrder: _sortOrder,
        cachedOnly: probe ? false : null,
      );
      if (!mounted || generation != _generation) return;
      final cursor = advanceLibraryRawPageCursor(
        currentStartIndex: startIndex,
        currentTotalCount: _totalCount,
        reportedTotalCount: page.totalRecordCount,
        rawItemCount: page.rawItemCount,
        pageSize: _pageSize,
        dirty: _totalDirty,
      );
      setState(() {
        final knownIds = _results.map((item) => item.id).toSet();
        final items = _itemType == SearchItemType.person
            ? page.items.where(_isPersonResult)
            : page.items;
        _results.addAll(items.where((item) => knownIds.add(item.id)));
        _nextStartIndex = cursor.nextStartIndex;
        _totalCount = cursor.totalCount;
        _totalDirty = cursor.dirty;
        _hasMore = cursor.hasMore || cursor.paginationStalled;
        _error = cursor.paginationStalled
            ? const LibraryPaginationStalled()
            : null;
      });
      _recordCursorDiagnostics(cursor);
    } catch (error, stackTrace) {
      if (mounted && generation == _generation) {
        DiagnosticLog.instance.error(
          'search',
          'Search page load failed',
          error: error,
          stackTrace: stackTrace,
        );
        setState(() => _error = error);
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _loadPeople(
    String query,
    int generation, {
    bool probe = false,
  }) async {
    if (!mounted ||
        generation != _generation ||
        !_peopleHasMore ||
        _peopleLoading ||
        _itemType != SearchItemType.all ||
        query.isEmpty) {
      return;
    }
    setState(() {
      _peopleLoading = true;
      _peopleError = null;
    });
    try {
      final page = await widget.api.search(
        query,
        startIndex: _peopleCursor,
        limit: _pageSize,
        itemType: SearchItemType.person,
        cachedOnly: probe ? false : null,
      );
      if (!mounted || generation != _generation) return;
      final cursor = advanceLibraryRawPageCursor(
        currentStartIndex: _peopleCursor,
        currentTotalCount: _peopleTotal,
        reportedTotalCount: page.totalRecordCount,
        rawItemCount: page.rawItemCount,
        pageSize: _pageSize,
        dirty: _peopleDirty,
      );
      setState(() {
        final ids = _people.map((item) => item.id).toSet();
        _people.addAll(
          page.items.where(_isPersonResult).where((item) => ids.add(item.id)),
        );
        _peopleCursor = cursor.nextStartIndex;
        _peopleTotal = cursor.totalCount;
        _peopleDirty = cursor.dirty;
        _peopleHasMore = cursor.hasMore || cursor.paginationStalled;
        _peopleError = cursor.paginationStalled
            ? const LibraryPaginationStalled()
            : null;
      });
    } catch (error) {
      if (mounted && generation == _generation) {
        setState(() => _peopleError = error);
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _peopleLoading = false);
      }
    }
  }

  bool _isPersonResult(EmbyItem item) =>
      item.type == 'Person' || item.type == 'Unknown' || item.type.isEmpty;

  Future<void> _loadMore() async {
    if (_loading ||
        _waitingForDebounce ||
        !_hasSearched ||
        !_hasMore ||
        _error != null ||
        _activeQuery.isEmpty) {
      return;
    }
    await _performSearch(_activeQuery, _generation);
  }

  void _recordCursorDiagnostics(LibraryRawPageCursorUpdate cursor) {
    if (cursor.totalChanged) {
      DiagnosticLog.instance.warning(
        'search',
        'Search total changed; statistics require refresh',
      );
    }
    final total = cursor.totalCount;
    if (!_reportedTotalBelowLoaded &&
        total != null &&
        total < _results.length) {
      _reportedTotalBelowLoaded = true;
      DiagnosticLog.instance.warning(
        'search',
        'Search total below loaded count '
            'total=$total loaded=${_results.length}',
      );
    }
    if (cursor.paginationStalled) {
      DiagnosticLog.instance.warning(
        'search',
        'Search pagination stalled before reported total',
      );
    }
  }

  int? get _effectiveTotalCount {
    if (_totalDirty) return null;
    final total = _totalCount;
    if (total == null) return null;
    return total < _results.length ? _results.length : total;
  }

  Future<void> _refresh() => _startSearch(_activeQuery);

  void _selectRecent(String query) {
    _controller.value = TextEditingValue(
      text: query,
      selection: TextSelection.collapsed(offset: query.length),
    );
    unawaited(_startSearch(query, remember: true));
  }

  void _selectItemType(SearchItemType itemType) {
    if (_itemType == itemType) return;
    setState(() {
      _itemType = itemType;
      if (itemType == SearchItemType.folder ||
          (itemType == SearchItemType.photo &&
              _playedFilter == LibraryPlayedFilter.inProgress)) {
        _playedFilter = LibraryPlayedFilter.all;
      }
      if (itemType == SearchItemType.folder &&
          _sortBy != LibrarySortBy.name &&
          _sortBy != LibrarySortBy.dateAdded) {
        _sortBy = null;
      }
    });
    _reloadControls();
  }

  void _reloadControls() {
    if (_controller.text.trim().isEmpty) return;
    unawaited(_startSearch(_controller.text));
    if (_scrollController.hasClients) _scrollController.jumpTo(0);
  }

  void _selectSort(LibrarySortBy? sortBy) {
    if (sortBy == _sortBy) return;
    setState(() {
      _sortBy = sortBy;
      _sortOrder = sortBy == null || sortBy == LibrarySortBy.name
          ? LibrarySortOrder.ascending
          : LibrarySortOrder.descending;
    });
    _reloadControls();
  }

  void _toggleSortOrder() {
    setState(() {
      _sortOrder = _sortOrder == LibrarySortOrder.ascending
          ? LibrarySortOrder.descending
          : LibrarySortOrder.ascending;
    });
    _reloadControls();
  }

  void _selectPlayedFilter(LibraryPlayedFilter filter) {
    if (_playedFilter == filter) return;
    setState(() => _playedFilter = filter);
    _reloadControls();
  }

  Future<void> _open(EmbyItem item) async {
    if (item.type == 'Person' ||
        _itemType == SearchItemType.person ||
        _people.any((person) => identical(item, person))) {
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => PersonDetailScreen(
            api: widget.api,
            personId: item.id,
            initialPerson: EmbyPerson(
              id: item.id,
              name: item.name,
              type: 'Person',
              primaryImageTag: item.imageTags['Primary'],
            ),
            downloads: widget.downloads,
            navigationActions: widget.navigationActions,
          ),
        ),
      );
      return;
    }
    const profile = LibraryContentProfile.unknown;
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
              sortPreferenceStore: widget.sortPreferenceStore,
              downloads: widget.downloads,
              categorySettings: widget.categorySettings,
              libraryScanService: widget.libraryScanService,
              navigationActions: widget.navigationActions,
              profile: profile,
            ),
          ),
        );
      case LibraryEntryAction.openPhoto:
        final query = _activeQuery;
        final itemType = _itemType;
        final playedFilter = _playedFilter;
        final sortBy = _sortBy;
        final sortOrder = _sortOrder;
        final fingerprint = Object.hash(
          query,
          itemType,
          playedFilter,
          sortBy,
          sortOrder,
        ).toUnsigned(32);
        await Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => PhotoViewerScreen(
              api: widget.api,
              downloads: widget.downloads,
              source: FilteredLibraryPhotoSource(
                queryFingerprint: 'search:$fingerprint',
                initialItems: _results,
                initialItemId: item.id,
                initialRawCursor: _nextStartIndex,
                initialTotalCount: _effectiveTotalCount,
                initialHasMore: _hasMore,
                loadPage: ({required startIndex, required limit}) =>
                    widget.api.search(
                      query,
                      startIndex: startIndex,
                      limit: limit,
                      itemType: itemType,
                      playedFilter: playedFilter,
                      sortBy: sortBy,
                      sortOrder: sortOrder,
                    ),
              ),
            ),
          ),
        );
      case LibraryEntryAction.playFolderVideo:
      case LibraryEntryAction.openDetail:
        await Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => ItemDetailScreen(
              api: widget.api,
              initialItem: item,
              downloads: widget.downloads,
              navigationActions: widget.navigationActions,
            ),
          ),
        );
        await _refreshItemUserData(item.id);
      case LibraryEntryAction.openFacet:
      case LibraryEntryAction.unsupported:
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('暂不支持打开这个项目')));
        }
    }
  }

  Future<void> _refreshItemUserData(String itemId) async {
    if (!mounted || itemId.isEmpty) return;
    if (_playedFilter != LibraryPlayedFilter.all ||
        _sortBy == LibrarySortBy.playCount) {
      await _refresh();
      return;
    }
    final generation = _generation;
    try {
      final values = await widget.api.getUserDataForItems([itemId]);
      final userData = values[itemId];
      if (!mounted || generation != _generation || userData == null) return;
      setState(() {
        final index = _results.indexWhere((item) => item.id == itemId);
        if (index >= 0) {
          _results[index] = _results[index].copyWith(userData: userData);
        }
      });
    } catch (error, stackTrace) {
      DiagnosticLog.instance.error(
        'search',
        'Search result user data refresh failed',
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('状态刷新失败，可稍后重试')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isBusy = _waitingForDebounce || _loading;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
          child: TextField(
            controller: _controller,
            autofocus: false,
            textInputAction: TextInputAction.search,
            onChanged: _onChanged,
            onSubmitted: (value) => _startSearch(value, remember: true),
            decoration: InputDecoration(
              hintText: '搜索媒体和文件夹',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _controller.text.isEmpty
                  ? null
                  : IconButton(
                      tooltip: '清除',
                      onPressed: () {
                        _controller.clear();
                        _onChanged('');
                      },
                      icon: const Icon(Icons.close),
                    ),
            ),
          ),
        ),
        SizedBox(
          height: 2,
          child: isBusy
              ? const LinearProgressIndicator(minHeight: 2)
              : const SizedBox.shrink(),
        ),
        _buildTypeFilters(),
        if (_hasSearched && _itemType != SearchItemType.person)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: MediaResultControls(
              sortBy: _sortBy,
              sortOrder: _sortOrder,
              playedFilter: _playedFilter,
              allowDefault: true,
              photoOnly: _itemType == SearchItemType.photo,
              sortOptions: _itemType == SearchItemType.folder
                  ? const [LibrarySortBy.name, LibrarySortBy.dateAdded]
                  : LibrarySortBy.values,
              onSortSelected: _selectSort,
              onToggleSortOrder: _toggleSortOrder,
              onPlayedFilterChanged: _itemType == SearchItemType.folder
                  ? null
                  : _selectPlayedFilter,
            ),
          ),
        Expanded(child: _buildResult()),
      ],
    );
  }

  Widget _buildTypeFilters() {
    return SizedBox(
      height: 52,
      child: ListView.separated(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
        scrollDirection: Axis.horizontal,
        itemCount: SearchItemType.values.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final itemType = SearchItemType.values[index];
          return ChoiceChip(
            selected: _itemType == itemType,
            onSelected: (selected) {
              if (selected) _selectItemType(itemType);
            },
            avatar: Icon(itemType.icon, size: 17),
            label: Text(itemType.label),
          );
        },
      ),
    );
  }

  Widget _buildResult() {
    if (!_hasSearched) return _buildSearchLanding();
    final empty = _results.isEmpty && _people.isEmpty;
    if ((_waitingForDebounce || _loading || _peopleLoading) && empty) {
      return const MediaSkeleton();
    }
    if (_error != null && empty && !_peopleHasMore) {
      return ErrorState(
        error: _error!,
        onRetry: () => _performSearch(_activeQuery, _generation),
      );
    }
    if (empty && _peopleError == null) {
      return EmptyState(
        icon: Icons.search_off,
        title: '没有找到匹配的${_itemType.label}',
        message: _playedFilter == LibraryPlayedFilter.all
            ? '可以换一个关键词或媒体类型'
            : '可以调整筛选条件',
      );
    }
    return RefreshIndicator(
      onRefresh: _refresh,
      child: CustomScrollView(
        controller: _scrollController,
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          if (widget.api.browseState.offline &&
              (_error != null || _peopleError != null))
            const SliverToBoxAdapter(
              child: ListTile(
                leading: Icon(Icons.offline_pin_outlined),
                title: Text('当前显示部分缓存结果'),
                subtitle: Text('联网后可继续加载。'),
              ),
            ),
          if (_results.isNotEmpty) _resultGrid(_results, _itemType),
          if (_results.isEmpty &&
              !_loading &&
              _error == null &&
              _playedFilter != LibraryPlayedFilter.all)
            const SliverToBoxAdapter(
              child: ListTile(title: Text('没有符合筛选条件的媒体')),
            ),
          SliverToBoxAdapter(child: _buildResultFooter()),
          if (_people.isNotEmpty) ...[
            const SliverToBoxAdapter(child: ListTile(title: Text('人物'))),
            _resultGrid(_people, SearchItemType.person),
          ],
          if (_peopleHasMore && !_peopleLoading)
            SliverToBoxAdapter(
              child: Center(
                child: TextButton(
                  onPressed: () => _loadPeople(
                    _activeQuery,
                    _generation,
                    probe: !_apiOffline,
                  ),
                  child: Text(_peopleError == null ? '加载更多人物' : '重试人物搜索'),
                ),
              ),
            ),
        ],
      ),
    );
  }

  bool get _apiOffline => widget.api.browseState.offline;

  Widget _resultGrid(List<EmbyItem> items, SearchItemType type) {
    final geometry = switch (type) {
      SearchItemType.all => const LibraryMixedGridGeometry(
        maxCrossAxisExtent: 260,
      ),
      SearchItemType.photo => libraryPhotoGridGeometry,
      SearchItemType.folder => libraryDirectoryGridGeometry,
      SearchItemType.person => const LibraryMediaGridGeometry(
        maxCrossAxisExtent: 135,
        childAspectRatio: .7,
      ),
      _ => libraryMediaGridGeometry,
    };
    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 18),
      sliver: SliverLayoutBuilder(
        builder: (context, constraints) {
          final landscape =
              type == SearchItemType.episode || type == SearchItemType.video;
          final poster =
              type == SearchItemType.movie || type == SearchItemType.series;
          final SliverGridDelegate gridDelegate;
          if (landscape || poster) {
            final maxWidth = landscape ? 270.0 : 180.0;
            final spacing = geometry.crossAxisSpacing;
            final width = constraints.crossAxisExtent;
            final columns = (width / (maxWidth + spacing)).ceil().clamp(
              1,
              1000,
            );
            final cellWidth = (width - spacing * (columns - 1)) / columns;
            gridDelegate = LibraryMediaGridGeometry(
              crossAxisCount: columns,
              mainAxisExtent: landscape
                  ? cellWidth * 9 / 16 +
                        MediaLandscapeCard.minimumMetadataHeight(context)
                  : cellWidth * 3 / 2 +
                        MediaPosterCard.minimumMetadataHeight(context),
            );
          } else {
            gridDelegate = geometry;
          }
          return SliverGrid.builder(
            gridDelegate: gridDelegate,
            itemCount: items.length,
            itemBuilder: (context, index) =>
                _resultCard(context, items[index], type),
          );
        },
      ),
    );
  }

  Widget _resultCard(BuildContext context, EmbyItem item, SearchItemType type) {
    final api = widget.api;
    final picture =
        api.imageRequest(item) ?? api.imageRequest(item, type: 'Backdrop');
    final key = ValueKey('search-result-${item.id}');
    void onTap() => _open(item);
    if (type == SearchItemType.person) {
      return InkWell(
        key: key,
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(child: PersonAvatar(imageRequest: picture)),
            const SizedBox(height: 6),
            Text(item.name, maxLines: 2, overflow: TextOverflow.ellipsis),
          ],
        ),
      );
    }
    final count = api.confirmedPartCount(item.id);
    final onLongPress = item.isPlayable
        ? () => showMediaQuickActions(
            context,
            api: api,
            item: item,
            downloads: widget.downloads,
            refresh: () => _refreshItemUserData(item.id),
          )
        : null;
    if (item.isFolder) {
      return LibraryDirectoryEntryCard(
        key: key,
        item: item,
        imageRequest: picture,
        onTap: onTap,
      );
    }
    if (item.isPhoto) {
      return LibraryPhotoCard(
        key: key,
        item: item,
        imageRequest: picture,
        onTap: onTap,
      );
    }
    return switch (type) {
      SearchItemType.episode || SearchItemType.video => MediaLandscapeCard(
        key: key,
        item: item,
        width: double.infinity,
        imageRequest: picture,
        onTap: onTap,
        onLongPress: onLongPress,
        confirmedPartCount: count,
      ),
      SearchItemType.movie || SearchItemType.series => MediaPosterCard(
        key: key,
        item: item,
        width: double.infinity,
        imageRequest: picture,
        onTap: onTap,
        onLongPress: onLongPress,
        confirmedPartCount: count,
      ),
      _ => LibraryMixedEntryCard(
        key: key,
        item: item,
        imageRequest: picture,
        onTap: onTap,
        onLongPress: onLongPress,
        confirmedPartCount: count,
      ),
    };
  }

  Widget _buildSearchLanding() {
    if (_recentSearches.isEmpty) {
      return const EmptyState(
        icon: Icons.manage_search,
        title: '搜索你的媒体库',
        message: '支持电影、剧集、单集、视频和文件夹',
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 18, 16, 32),
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '最近搜索',
                style: Theme.of(
                  context,
                ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            IconButton(
              tooltip: '清空最近搜索',
              onPressed: _clearHistory,
              icon: const Icon(Icons.delete_outline),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final query in _recentSearches)
              InputChip(
                avatar: const Icon(Icons.history, size: 17),
                label: Text(query),
                onPressed: () => _selectRecent(query),
                deleteButtonTooltipMessage: '删除这条搜索',
                onDeleted: () async {
                  await _historyStore.remove(_scope, query);
                  await _loadHistory();
                },
              ),
          ],
        ),
      ],
    );
  }

  Widget _buildResultFooter() {
    if (_loading) {
      return const Padding(
        padding: EdgeInsets.only(bottom: 28),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (_error != null) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 28),
        child: Center(
          child: OutlinedButton.icon(
            onPressed: () => _performSearch(_activeQuery, _generation),
            icon: const Icon(Icons.refresh),
            label: const Text('继续加载'),
          ),
        ),
      );
    }
    if (!_hasMore) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 28),
        child: Center(
          child: Text(
            _totalDirty
                ? '结果已变化，请刷新'
                : _effectiveTotalCount == null
                ? '已显示全部结果'
                : '共 $_effectiveTotalCount 项结果',
            style: const TextStyle(color: Color(0xFF9DA6A9)),
          ),
        ),
      );
    }
    return const SizedBox(height: 28);
  }
}

extension on SearchItemType {
  String get label => switch (this) {
    SearchItemType.all => '全部',
    SearchItemType.movie => '电影',
    SearchItemType.series => '剧集',
    SearchItemType.episode => '单集',
    SearchItemType.video => '视频',
    SearchItemType.photo => '图片',
    SearchItemType.folder => '文件夹',
    SearchItemType.person => '人物',
  };

  IconData get icon => switch (this) {
    SearchItemType.all => Icons.apps,
    SearchItemType.movie => Icons.movie_outlined,
    SearchItemType.series => Icons.tv_outlined,
    SearchItemType.episode => Icons.play_circle_outline,
    SearchItemType.video => Icons.video_library_outlined,
    SearchItemType.photo => Icons.photo_outlined,
    SearchItemType.folder => Icons.folder_outlined,
    SearchItemType.person => Icons.person_outline,
  };
}
