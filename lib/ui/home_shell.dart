import 'dart:async';

import 'package:flutter/material.dart';

import '../core/diagnostic_log.dart';
import '../images/emby_image_cache.dart';
import '../library/library_genre_resolver.dart';
import '../library/library_navigation_context.dart';
import '../library/library_root_resolver.dart';
import '../models/emby_models.dart';
import '../platform/platform_capabilities.dart';
import '../realtime/emby_event.dart';
import '../realtime/realtime_refresh_binding.dart';
import '../state/app_controller.dart';
import 'accounts/server_accounts_screen.dart';
import 'diagnostic_log_screen.dart';
import 'downloads/downloads_screen.dart';
import 'home_screen.dart';
import 'home_shell_navigation.dart';
import 'library_screen.dart';
import 'search_screen.dart';
import 'settings_screen.dart';
import 'widgets/offline_browse_banner.dart';

class HomeShell extends StatefulWidget {
  const HomeShell({super.key, required this.controller});

  final AppController controller;

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  int _index = 0;
  final Map<ModalRoute<dynamic>, GenreNavigationRequest>
  _openingGenreRequestObjects = {};

  late final LibraryRootResolver _libraryRootResolver = LibraryRootResolver(
    api: widget.controller.api,
  );
  late final LibraryGenreResolver _libraryGenreResolver = LibraryGenreResolver(
    api: widget.controller.api,
  );

  late final HomeShellNavigationActions _navigationActions =
      HomeShellNavigationActions(
        showHome: () => _showShellTab(0),
        showSearch: () => _showShellTab(2),
        openSettings: _openSettingsFromRoute,
        openAccount: _openAccountFromRoute,
        openDownloads: _openDownloads,
        canOpenDownloads: () => widget.controller.downloads != null,
        openGenre: _openGenre,
        openGenreRequest: _openGenreRequest,
      );

  late final RealtimeRefreshBinding _resolverInvalidation;

  @override
  void initState() {
    super.initState();
    _resolverInvalidation = RealtimeRefreshBinding(
      client: widget.controller.api.realtime,
      refresh: () async {
        if (!mounted) return;
        _libraryRootResolver.clear();
        _libraryGenreResolver.clear();
      },
      shouldRefresh: (event) => event is EmbyLibraryChanged,
    );
  }

  Future<void> _openGenre(
    BuildContext sourceContext,
    EmbyItem item,
    String genreName,
    LibraryBrowseOrigin? knownOrigin,
    PlatformCapabilities? platformCapabilities,
  ) {
    final sourceRoute = ModalRoute.of(sourceContext);
    return _openGenreRequest(
      GenreNavigationRequest(
        sourceContext: sourceContext,
        item: item,
        genreName: genreName,
        knownOrigin: knownOrigin,
        platformCapabilities: platformCapabilities,
        isStillValid: () =>
            sourceContext.mounted &&
            sourceRoute != null &&
            identical(ModalRoute.of(sourceContext), sourceRoute) &&
            sourceRoute.isCurrent,
      ),
    );
  }

  Future<void> _openGenreRequest(GenreNavigationRequest request) async {
    final sourceContext = request.sourceContext;
    final sourceRoute = ModalRoute.of(sourceContext);
    if (sourceRoute == null || !_isGenreRequestValid(request, sourceRoute)) {
      return;
    }

    final normalizedName = normalizeLibraryGenreName(request.genreName);
    if (normalizedName.isEmpty) return;
    final active = _openingGenreRequestObjects[sourceRoute];
    if (active != null) {
      final activeRoute = ModalRoute.of(active.sourceContext);
      if (_isGenreRequestValid(active, activeRoute)) return;
      _openingGenreRequestObjects.remove(sourceRoute);
    }
    _openingGenreRequestObjects[sourceRoute] = request;
    final navigator = Navigator.of(sourceContext);

    try {
      if (!_isGenreRequestValid(request, sourceRoute)) return;
      final origin = await _libraryRootResolver.resolve(
        item: request.item,
        knownOrigin: request.knownOrigin,
      );
      if (!_isGenreRequestValid(request, sourceRoute)) return;
      final facet = await _libraryGenreResolver.resolve(
        origin: origin,
        genreName: request.genreName,
      );
      if (!_isGenreRequestValid(request, sourceRoute)) return;
      await navigator.push(
        MaterialPageRoute(
          builder: (_) => LibraryBrowseScreen.facet(
            api: widget.controller.api,
            view: origin.rootView,
            facet: facet,
            downloads: widget.controller.downloads,
            categorySettings: widget.controller.libraryCategorySettings,
            sortPreferenceStore: widget.controller.librarySortPreferenceStore,
            libraryScanService: widget.controller.libraryScanService,
            navigationActions: _navigationActions,
            platformCapabilities: request.platformCapabilities,
            profile: origin.profile,
            libraryRoot: origin.rootView,
            viewSession: origin.viewSession,
          ),
        ),
      );
    } catch (error, stackTrace) {
      DiagnosticLog.instance.error(
        'library',
        'Media detail genre navigation failed',
        error: error,
        stackTrace: stackTrace,
      );
      if (!_isGenreRequestValid(request, sourceRoute)) return;
      if (!sourceContext.mounted) return;
      ScaffoldMessenger.of(sourceContext).showSnackBar(
        SnackBar(content: Text(genreNavigationErrorMessage(error))),
      );
    } finally {
      if (identical(_openingGenreRequestObjects[sourceRoute], request)) {
        _openingGenreRequestObjects.remove(sourceRoute);
      }
    }
  }

  bool _isGenreRequestValid(
    GenreNavigationRequest request,
    ModalRoute<dynamic>? sourceRoute,
  ) {
    if (!request.sourceContext.mounted || sourceRoute == null) return false;
    if (!identical(ModalRoute.of(request.sourceContext), sourceRoute)) {
      return false;
    }
    if (!sourceRoute.isCurrent) return false;
    return request.isStillValid();
  }

  @override
  void dispose() {
    unawaited(_resolverInvalidation.dispose());
    super.dispose();
  }

  void _showShellTab(int index) {
    Navigator.of(context).popUntil((route) => route.isFirst);
    if (mounted && _index != index) setState(() => _index = index);
  }

  Future<void> _openSettingsFromRoute() async {
    Navigator.of(context).popUntil((route) => route.isFirst);
    await Future<void>.delayed(Duration.zero);
    if (mounted) await _handleAccountAction('settings');
  }

  Future<void> _openDownloads() async {
    final downloads = widget.controller.downloads;
    if (downloads == null) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            DownloadsScreen(api: widget.controller.api, downloads: downloads),
      ),
    );
  }

  Future<void> _openAccountFromRoute() async {
    Navigator.of(context).popUntil((route) => route.isFirst);
    await Future<void>.delayed(Duration.zero);
    if (!mounted) return;
    final session = widget.controller.session;
    if (session == null) return;
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.account_circle_outlined),
                title: Text(session.username),
                subtitle: Text(session.serverName),
              ),
              const Divider(height: 1),
              for (final item in const [
                ('servers', Icons.dns_outlined, '服务器管理'),
                ('settings', Icons.settings_outlined, '设置'),
                ('logs', Icons.description_outlined, '诊断日志'),
                ('browse-cache', Icons.offline_pin_outlined, '浏览缓存'),
                ('clear-image-cache', Icons.delete_sweep_outlined, '清理图片缓存'),
                ('logout', Icons.logout, '退出登录'),
              ])
                ListTile(
                  leading: Icon(item.$2),
                  title: Text(item.$3),
                  onTap: () => Navigator.of(sheetContext).pop(item.$1),
                ),
            ],
          ),
        ),
      ),
    );
    if (action != null && mounted) await _handleAccountAction(action);
  }

  Future<void> _handleAccountAction(String value) async {
    if (value == 'logout') {
      try {
        await widget.controller.signOut();
      } catch (error, stackTrace) {
        DiagnosticLog.instance.error(
          'accounts',
          'Failed to sign out the current server account',
          error: error,
          stackTrace: stackTrace,
        );
        if (!mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('退出登录失败，请稍后重试')));
      }
      return;
    }
    if (value == 'logs') {
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => DiagnosticLogScreen(
            playbackTestOverrides:
                widget.controller.playbackDiagnosticsTestOverrides,
          ),
        ),
      );
      return;
    }
    if (value == 'servers') {
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => ServerAccountsScreen(controller: widget.controller),
        ),
      );
      return;
    }
    if (value == 'settings') {
      final session = widget.controller.session;
      if (session == null) return;
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => SettingsScreen(
            settings: widget.controller.libraryCategorySettings,
            accountName: session.username,
            session: session,
            playbackSettingsRepository:
                widget.controller.playbackSettingsRepository,
            playbackCacheStorage: widget.controller.playbackCacheStorage,
            onLibraryCategorySettingsChanged:
                widget.controller.updateLibraryCategorySettings,
            onDeleteAccountData: widget.controller.deleteCurrentAccountData,
          ),
        ),
      );
      return;
    }
    if (value == 'browse-cache') {
      final api = widget.controller.api;
      final cache = api.browseCache;
      if (cache == null) return;
      try {
        final usage = await cache.usage(api.scope);
        final images = await embyImageCacheManager.inspectUsage(
          scope: api.scope,
        );
        if (!mounted || !api.isSessionActive) return;
        final clear = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('当前账户的浏览缓存'),
            content: Text(
              '已保存 ${usage.entries} 个页面快照，'
              '${(usage.bytes / 1048576).toStringAsFixed(1)} MB；'
              '${images.objectCount} 张图片，${(images.bytes / 1048576).toStringAsFixed(1)} MB。\n\n'
              '只缓存已访问内容。页面上限 64 MB，图片总上限 256 MB；较早缓存可能被清理。'
              '断网时可浏览已缓存内容，未缓存的页面需联网。\n\n'
              '清理浏览缓存不会删除已下载视频、字幕和下载关联图片。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('关闭'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('清理浏览缓存'),
              ),
            ],
          ),
        );
        if (clear != true || !api.isSessionActive) return;
        await cache.clear(api.scope);
        await embyImageCacheManager.clearScope(api.scope);
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('已清理当前账户的浏览缓存')));
        }
      } catch (_) {
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('缓存操作失败，请重试')));
        }
      }
      return;
    }
    if (value != 'clear-image-cache') return;
    try {
      final scope = widget.controller.api.scope;
      final usage = await embyImageCacheManager.inspectUsage(scope: scope);
      await embyImageCacheManager.clearScope(scope);
      PaintingBinding.instance.imageCache
        ..clear()
        ..clearLiveImages();
      if (!mounted) return;
      final megabytes = usage.bytes / (1024 * 1024);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已清理图片缓存（${megabytes.toStringAsFixed(1)} MB）')),
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('图片缓存清理失败')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.controller.session;
    if (session == null) return const SizedBox.shrink();
    final api = widget.controller.api;
    final downloads = widget.controller.downloads;
    final pages = [
      HomeScreen(
        api: api,
        downloads: downloads,
        categorySettings: widget.controller.libraryCategorySettings,
        onCategorySettingsChanged:
            widget.controller.updateLibraryCategorySettings,
        sortPreferenceStore: widget.controller.librarySortPreferenceStore,
        libraryScanService: widget.controller.libraryScanService,
        navigationActions: _navigationActions,
      ),
      LibraryScreen(
        api: api,
        downloads: downloads,
        categorySettings: widget.controller.libraryCategorySettings,
        sortPreferenceStore: widget.controller.librarySortPreferenceStore,
        libraryScanService: widget.controller.libraryScanService,
        navigationActions: _navigationActions,
      ),
      SearchScreen(
        api: api,
        downloads: downloads,
        categorySettings: widget.controller.libraryCategorySettings,
        sortPreferenceStore: widget.controller.librarySortPreferenceStore,
        libraryScanService: widget.controller.libraryScanService,
        navigationActions: _navigationActions,
      ),
    ];
    const titles = ['首页', '媒体库', '搜索'];
    final wide = usesWideHomeNavigation(context);
    final sectionTitle = Row(
      children: [
        Container(
          width: 30,
          height: 30,
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.primary,
            borderRadius: BorderRadius.circular(5),
          ),
          child: const Icon(
            Icons.play_arrow_rounded,
            color: Colors.black,
            size: 23,
          ),
        ),
        const SizedBox(width: 11),
        Flexible(
          child: Text(
            titles[_index],
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(
              context,
            ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800),
          ),
        ),
      ],
    );

    return Scaffold(
      appBar: AppBar(
        titleSpacing: 16,
        automaticallyImplyLeading: false,
        centerTitle: wide,
        leadingWidth: wide ? 156 : null,
        leading: wide
            ? Padding(
                padding: const EdgeInsets.only(left: 16),
                child: sectionTitle,
              )
            : null,
        title: wide
            ? _TopHomeNavigation(
                selectedIndex: _index,
                onSelected: _showShellTab,
              )
            : sectionTitle,
        actions: [
          if (downloads != null)
            IconButton(
              tooltip: '离线下载',
              onPressed: _openDownloads,
              icon: const Icon(Icons.download_outlined),
            ),
          if (wide)
            IconButton(
              tooltip: '设置',
              onPressed: () => _handleAccountAction('settings'),
              icon: const Icon(Icons.settings_outlined),
            ),
          PopupMenuButton<String>(
            tooltip: '账号',
            icon: const Icon(Icons.account_circle_outlined),
            onSelected: _handleAccountAction,
            itemBuilder: (context) => [
              PopupMenuItem(
                enabled: false,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      session.username,
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    Text(
                      session.serverName,
                      style: const TextStyle(
                        fontSize: 12,
                        color: Color(0xFF9DA6A9),
                      ),
                    ),
                  ],
                ),
              ),
              const PopupMenuDivider(),
              const PopupMenuItem(
                value: 'servers',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.dns_outlined),
                  title: Text('服务器管理'),
                ),
              ),
              const PopupMenuItem(
                value: 'settings',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.settings_outlined),
                  title: Text('设置'),
                ),
              ),
              const PopupMenuItem(
                value: 'logs',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.description_outlined),
                  title: Text('诊断日志'),
                ),
              ),
              const PopupMenuItem(
                value: 'clear-image-cache',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.delete_sweep_outlined),
                  title: Text('清理图片缓存'),
                ),
              ),
              const PopupMenuItem(
                value: 'browse-cache',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.offline_pin_outlined),
                  title: Text('浏览缓存'),
                ),
              ),
              const PopupMenuItem(
                value: 'logout',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.logout),
                  title: Text('退出登录'),
                ),
              ),
            ],
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: Column(
        key: const ValueKey('home-shell-content'),
        children: [
          OfflineBrowseBanner(api: api),
          Expanded(
            child: IndexedStack(index: _index, children: pages),
          ),
        ],
      ),
      bottomNavigationBar: wide
          ? null
          : NavigationBar(
              selectedIndex: _index,
              onDestinationSelected: (index) => setState(() => _index = index),
              destinations: const [
                NavigationDestination(
                  icon: Icon(Icons.home_outlined),
                  selectedIcon: Icon(Icons.home),
                  label: '首页',
                ),
                NavigationDestination(
                  icon: Icon(Icons.video_library_outlined),
                  selectedIcon: Icon(Icons.video_library),
                  label: '媒体库',
                ),
                NavigationDestination(
                  icon: Icon(Icons.search),
                  selectedIcon: Icon(Icons.manage_search),
                  label: '搜索',
                ),
              ],
            ),
    );
  }
}

class _TopHomeNavigation extends StatelessWidget {
  const _TopHomeNavigation({
    required this.selectedIndex,
    required this.onSelected,
  });

  final int selectedIndex;
  final ValueChanged<int> onSelected;

  static const _tabs = [
    ('首页', Icons.home_outlined),
    ('媒体库', Icons.video_library_outlined),
    ('搜索', Icons.search),
  ];

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
        final showLabels = constraints.maxWidth >= 155 + 115 * textScale;
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (index, (label, icon)) in _tabs.indexed)
              Semantics(
                key: ValueKey('top-home-navigation-$index'),
                selected: selectedIndex == index,
                child: Tooltip(
                  message: label,
                  child: TextButton(
                    style: TextButton.styleFrom(
                      foregroundColor: selectedIndex == index
                          ? colors.primary
                          : colors.onSurfaceVariant,
                      backgroundColor: selectedIndex == index
                          ? colors.primary.withValues(alpha: .13)
                          : null,
                      minimumSize: const Size(48, 44),
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                    ),
                    onPressed: () => onSelected(index),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(icon, size: 20),
                        if (showLabels) ...[
                          const SizedBox(width: 8),
                          Text(label, maxLines: 1),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

String genreNavigationErrorMessage(Object error) {
  if (error is LibraryRootResolutionException) {
    return switch (error.failure) {
      LibraryRootResolutionFailure.requestFailed => '分类加载失败，请重试',
      LibraryRootResolutionFailure.rootUnavailable ||
      LibraryRootResolutionFailure.ancestorLoop ||
      LibraryRootResolutionFailure.ancestorDepthExceeded => '无法确定该媒体所属的媒体库',
    };
  }
  if (error is LibraryGenreResolutionException) {
    return switch (error.failure) {
      LibraryGenreResolutionFailure.requestFailed ||
      LibraryGenreResolutionFailure.paginationStalled => '分类加载失败，请重试',
      LibraryGenreResolutionFailure.notFound ||
      LibraryGenreResolutionFailure.ambiguous ||
      LibraryGenreResolutionFailure.unsupportedProfile => '当前媒体库没有找到该分类',
    };
  }
  return '分类加载失败，请重试';
}
