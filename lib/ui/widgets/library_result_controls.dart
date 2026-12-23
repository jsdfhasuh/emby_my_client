import 'package:flutter/material.dart';

import '../../library/library_browse_state.dart';
import '../../library/library_path_filter.dart';

extension LibraryPathFilterLabel on LibraryPathFilter {
  String get summary => mode == LibraryPathMode.exclude
      ? '排除 ${paths.length} 条路径'
      : '仅显示 ${paths.length} 条路径';
}

extension LibraryMediaTypeLabel on LibraryMediaType {
  String get label => switch (this) {
    LibraryMediaType.all => '全部',
    LibraryMediaType.movie => '电影',
    LibraryMediaType.series => '剧集',
    LibraryMediaType.video => '视频',
    LibraryMediaType.photo => '图片',
  };
}

extension LibraryLocalMediaFilterLabel on LibraryLocalMediaFilter {
  String get label => switch (this) {
    LibraryLocalMediaFilter.all => '全部',
    LibraryLocalMediaFilter.strm => 'STRM',
    LibraryLocalMediaFilter.regular => '普通媒体',
  };
}

String libraryPlayedFilterLabel(
  LibraryPlayedFilter filter, {
  bool photoOnly = false,
  bool directory = false,
}) => switch (filter) {
  LibraryPlayedFilter.all => '全部',
  LibraryPlayedFilter.unplayed =>
    photoOnly
        ? '未查看'
        : directory
        ? '未看完'
        : '未播放',
  LibraryPlayedFilter.inProgress => '观看中',
  LibraryPlayedFilter.played =>
    photoOnly
        ? '已查看'
        : directory
        ? '已观看'
        : '已播放',
};

String librarySortLabel(LibrarySortBy sortBy) => switch (sortBy) {
  LibrarySortBy.name => '名称',
  LibrarySortBy.dateAdded => '加入日期',
  LibrarySortBy.premiereDate => '首映日期',
  LibrarySortBy.productionYear => '年份',
  LibrarySortBy.communityRating => '评分',
  LibrarySortBy.runtime => '时长',
  LibrarySortBy.playCount => '播放次数',
};

class LibraryFilterSheet extends StatefulWidget {
  const LibraryFilterSheet({
    super.key,
    required this.initialDraft,
    required this.mediaTypes,
    required this.supportsLocalSource,
    required this.supportsPlayed,
    this.onEditPaths,
    this.directory = false,
    this.photoOnly = false,
  });

  final LibraryFilterDraft initialDraft;
  final List<LibraryMediaType> mediaTypes;
  final bool supportsLocalSource;
  final bool supportsPlayed;
  final Future<LibraryPathFilter?> Function(LibraryPathFilter)? onEditPaths;
  final bool directory;
  final bool photoOnly;

  @override
  State<LibraryFilterSheet> createState() => _LibraryFilterSheetState();
}

class _LibraryFilterSheetState extends State<LibraryFilterSheet> {
  late LibraryFilterDraft _draft = widget.initialDraft;

  bool get _isPhoto =>
      widget.photoOnly || _draft.mediaType == LibraryMediaType.photo;

  bool get _supportsLocalSource =>
      !widget.directory &&
      widget.supportsLocalSource &&
      _draft.mediaType.supportsLocalSourceFilter;

  void _update(LibraryFilterDraft draft) => setState(() => _draft = draft);

  Future<void> _editPaths() async {
    final filter = await widget.onEditPaths!(_draft.pathFilter);
    if (mounted && filter != null) _update(_draft.copyWith(pathFilter: filter));
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '筛选',
              style: Theme.of(
                context,
              ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700),
            ),
            if (widget.mediaTypes.length > 1) ...[
              const SizedBox(height: 20),
              Text('媒体类型', style: Theme.of(context).textTheme.labelLarge),
              const SizedBox(height: 8),
              _choiceRow<LibraryMediaType>(
                values: widget.mediaTypes,
                selected: _draft.mediaType,
                keyFor: (value) => ValueKey('library-media-type-${value.name}'),
                labelFor: (value) => value.label,
                onSelected: (value) =>
                    _update(_draft.copyWith(mediaType: value)),
              ),
            ],
            if (_supportsLocalSource) ...[
              const SizedBox(height: 20),
              Text('来源', style: Theme.of(context).textTheme.labelLarge),
              const SizedBox(height: 8),
              _choiceRow<LibraryLocalMediaFilter>(
                values: LibraryLocalMediaFilter.values,
                selected: _draft.localFilter,
                keyFor: (value) => ValueKey('library-filter-${value.name}'),
                labelFor: (value) => value.label,
                onSelected: (value) =>
                    _update(_draft.copyWith(localFilter: value)),
              ),
            ],
            if (widget.supportsPlayed) ...[
              const SizedBox(height: 20),
              Text(
                _isPhoto
                    ? '查看状态'
                    : widget.directory
                    ? '观看状态'
                    : '播放状态',
                style: Theme.of(context).textTheme.labelLarge,
              ),
              const SizedBox(height: 8),
              _choiceRow<LibraryPlayedFilter>(
                values: [
                  LibraryPlayedFilter.all,
                  LibraryPlayedFilter.unplayed,
                  if (!_isPhoto) LibraryPlayedFilter.inProgress,
                  LibraryPlayedFilter.played,
                ],
                selected: _draft.playedFilter,
                keyFor: (value) => ValueKey('library-played-${value.name}'),
                labelFor: (value) => libraryPlayedFilterLabel(
                  value,
                  photoOnly: _isPhoto,
                  directory: widget.directory,
                ),
                onSelected: (value) =>
                    _update(_draft.copyWith(playedFilter: value)),
              ),
              if (widget.directory) ...[
                const SizedBox(height: 8),
                Text(
                  _isPhoto
                      ? '筛选当前目录的图片，子目录和相册入口始终保留。'
                      : '筛选当前目录的媒体，子目录和相册入口始终保留。未看完包含观看中；图片按是否已查看筛选。',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ],
            if (widget.onEditPaths != null) ...[
              const SizedBox(height: 12),
              ListTile(
                key: const ValueKey('library-filter-path'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.folder_outlined),
                title: const Text('路径筛选'),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _draft.pathFilter.isActive
                          ? _draft.pathFilter.summary
                          : '不限',
                    ),
                    const Icon(Icons.chevron_right),
                  ],
                ),
                onTap: _editPaths,
              ),
            ],
            const SizedBox(height: 16),
            OverflowBar(
              spacing: 8,
              overflowSpacing: 8,
              alignment: MainAxisAlignment.end,
              overflowAlignment: OverflowBarAlignment.end,
              children: [
                OutlinedButton.icon(
                  key: const ValueKey('library-filter-reset'),
                  onPressed: () => _update(_draft.reset()),
                  icon: const Icon(Icons.restart_alt),
                  label: const Text('重置'),
                ),
                TextButton(
                  key: const ValueKey('library-filter-cancel'),
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('取消'),
                ),
                FilledButton.icon(
                  key: const ValueKey('library-filter-apply'),
                  onPressed: () => Navigator.of(context).pop(_draft),
                  icon: const Icon(Icons.check),
                  label: const Text('查看结果'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _choiceRow<T>({
    required Iterable<T> values,
    required T selected,
    required Key Function(T value) keyFor,
    required String Function(T value) labelFor,
    required ValueChanged<T> onSelected,
  }) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final value in values)
          ChoiceChip(
            key: keyFor(value),
            label: Text(labelFor(value)),
            selected: selected == value,
            showCheckmark: false,
            onSelected: (isSelected) {
              if (isSelected) onSelected(value);
            },
          ),
      ],
    );
  }
}

class LibraryResultSortMenu extends StatelessWidget {
  const LibraryResultSortMenu({
    super.key,
    required this.sortBy,
    required this.onSelected,
    this.largeLayout = true,
    this.options = LibrarySortBy.values,
    this.onReset,
  });

  final LibrarySortBy? sortBy;
  final ValueChanged<LibrarySortBy> onSelected;
  final bool largeLayout;
  final List<LibrarySortBy> options;
  final VoidCallback? onReset;

  @override
  Widget build(BuildContext context) {
    final label = sortBy == null ? '默认顺序' : librarySortLabel(sortBy!);
    return PopupMenuButton<LibrarySortBy>(
      key: const ValueKey('library-sort-button'),
      tooltip: '排序方式',
      initialValue: sortBy,
      onSelected: onSelected,
      itemBuilder: (context) => [
        if (onReset != null)
          PopupMenuItem<LibrarySortBy>(
            key: const ValueKey('library-sort-default'),
            onTap: onReset,
            child: const Text('默认顺序'),
          ),
        for (final option in options)
          PopupMenuItem(
            key: ValueKey('library-sort-${option.name}'),
            value: option,
            child: Text(librarySortLabel(option)),
          ),
      ],
      child: largeLayout
          ? Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.sort),
                  const SizedBox(width: 6),
                  Text(label, maxLines: 1),
                  const Icon(Icons.arrow_drop_down),
                ],
              ),
            )
          : const SizedBox.square(dimension: 40, child: Icon(Icons.sort)),
    );
  }
}

class LibraryResultSortDirection extends StatelessWidget {
  const LibraryResultSortDirection({
    super.key,
    required this.sortOrder,
    required this.onPressed,
  });

  final LibrarySortOrder sortOrder;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      key: const ValueKey('library-sort-direction-button'),
      tooltip: sortOrder == LibrarySortOrder.ascending
          ? '当前升序，点击切换为降序'
          : '当前降序，点击切换为升序',
      onPressed: onPressed,
      icon: Icon(
        sortOrder == LibrarySortOrder.ascending
            ? Icons.arrow_upward
            : Icons.arrow_downward,
      ),
    );
  }
}

class MediaResultControls extends StatelessWidget {
  const MediaResultControls({
    super.key,
    required this.sortBy,
    required this.sortOrder,
    required this.playedFilter,
    required this.onSortSelected,
    required this.onToggleSortOrder,
    this.onPlayedFilterChanged,
    this.allowDefault = false,
    this.photoOnly = false,
    this.sortOptions = LibrarySortBy.values,
  });

  final LibrarySortBy? sortBy;
  final LibrarySortOrder sortOrder;
  final LibraryPlayedFilter playedFilter;
  final ValueChanged<LibrarySortBy?> onSortSelected;
  final VoidCallback onToggleSortOrder;
  final ValueChanged<LibraryPlayedFilter>? onPlayedFilterChanged;
  final bool allowDefault;
  final bool photoOnly;
  final List<LibrarySortBy> sortOptions;

  Future<void> _showFilters(BuildContext context) async {
    final selected = await showModalBottomSheet<LibraryFilterDraft>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => LibraryFilterSheet(
        initialDraft: LibraryFilterDraft(playedFilter: playedFilter),
        mediaTypes: const [LibraryMediaType.all],
        supportsLocalSource: false,
        supportsPlayed: true,
        photoOnly: photoOnly,
      ),
    );
    if (selected != null && context.mounted) {
      onPlayedFilterChanged?.call(selected.playedFilter);
    }
  }

  @override
  Widget build(BuildContext context) {
    final filtered = playedFilter != LibraryPlayedFilter.all;
    final filterLabel = libraryPlayedFilterLabel(
      playedFilter,
      photoOnly: photoOnly,
    );
    return Align(
      alignment: Alignment.centerRight,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            LibraryResultSortMenu(
              sortBy: sortBy,
              options: sortOptions,
              onSelected: onSortSelected,
              onReset: allowDefault ? () => onSortSelected(null) : null,
            ),
            LibraryResultSortDirection(
              sortOrder: sortOrder,
              onPressed: sortBy == null ? null : onToggleSortOrder,
            ),
            if (onPlayedFilterChanged != null)
              TextButton.icon(
                key: const ValueKey('library-filter-button'),
                onPressed: () => _showFilters(context),
                icon: Icon(filtered ? Icons.filter_alt : Icons.filter_list),
                label: Text(filtered ? '筛选 · $filterLabel' : '筛选'),
              ),
          ],
        ),
      ),
    );
  }
}
