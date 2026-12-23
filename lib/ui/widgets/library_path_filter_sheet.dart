import 'package:flutter/material.dart';

import '../../data/emby_api.dart';
import '../../library/library_path_filter.dart';
import '../../library/library_raw_page_cursor.dart';
import '../../models/emby_models.dart';

Future<LibraryPathFilter?> showLibraryPathFilter(
  BuildContext context, {
  required EmbyApi api,
  required EmbyItem root,
  required LibraryPathFilter initial,
}) => showModalBottomSheet<LibraryPathFilter>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (_) => _PathSheet(api: api, root: root, initial: initial),
);

class _PathSheet extends StatefulWidget {
  const _PathSheet({
    required this.api,
    required this.root,
    required this.initial,
  });

  final EmbyApi api;
  final EmbyItem root;
  final LibraryPathFilter initial;

  @override
  State<_PathSheet> createState() => _PathSheetState();
}

class _PathSheetState extends State<_PathSheet> {
  late var _mode = widget.initial.mode;
  late final _paths = {...widget.initial.paths};
  final _parents = <EmbyItem>[];

  Future<void> _edit() async {
    var text = _paths.join('\n');
    final result = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('输入路径'),
        scrollable: true,
        content: SizedBox(
          width: 440,
          child: TextFormField(
            key: const ValueKey('library-path-input'),
            autofocus: true,
            autocorrect: false,
            enableSuggestions: false,
            initialValue: text,
            minLines: 2,
            maxLines: 6,
            onChanged: (value) => text = value,
            decoration: const InputDecoration(
              hintText: '/媒体/电影/花絮\n预告片',
              helperText: '每行一个路径或文件夹名，包含子目录',
              helperMaxLines: 2,
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('library-path-input-confirm'),
            onPressed: () => Navigator.pop(context, text),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    if (result == null || !mounted) return;
    setState(() {
      _paths
        ..clear()
        ..addAll(LibraryPathFilter(result.split('\n')).paths);
    });
  }

  @override
  Widget build(BuildContext context) {
    final parent = _parents.lastOrNull ?? widget.root;
    return SafeArea(
      child: FractionallySizedBox(
        heightFactor: 0.86,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('取消'),
                  ),
                  Text('路径筛选', style: Theme.of(context).textTheme.titleLarge),
                  FilledButton(
                    key: const ValueKey('library-path-confirm'),
                    onPressed: () => Navigator.pop(
                      context,
                      LibraryPathFilter(_paths, mode: _mode),
                    ),
                    child: const Text('完成'),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                children: [
                  SegmentedButton<LibraryPathMode>(
                    segments: const [
                      ButtonSegment(
                        value: LibraryPathMode.exclude,
                        label: Text('排除'),
                      ),
                      ButtonSegment(
                        value: LibraryPathMode.include,
                        label: Text('仅显示'),
                      ),
                    ],
                    selected: {_mode},
                    onSelectionChanged: (modes) =>
                        setState(() => _mode = modes.single),
                  ),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '已选 ${_paths.length} 条路径，包含子目录',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                      TextButton.icon(
                        key: const ValueKey('library-path-manual'),
                        onPressed: _edit,
                        icon: const Icon(Icons.edit_outlined, size: 18),
                        label: const Text('输入路径'),
                      ),
                    ],
                  ),
                  for (final path in _paths)
                    Row(
                      children: [
                        Expanded(child: Text(path)),
                        IconButton(
                          tooltip: '移除路径',
                          onPressed: () => setState(() => _paths.remove(path)),
                          icon: const Icon(Icons.close, size: 18),
                        ),
                      ],
                    ),
                  const Divider(),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      _parents.isEmpty
                          ? Icons.video_library_outlined
                          : Icons.arrow_upward,
                    ),
                    title: Text(
                      parent.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onTap: _parents.isEmpty
                        ? null
                        : () => setState(_parents.removeLast),
                  ),
                  _FolderChoices(
                    key: ValueKey(parent.id),
                    api: widget.api,
                    parentId: parent.id,
                    selected: _paths,
                    onToggle: (path) => setState(() {
                      if (!_paths.remove(path)) _paths.add(path);
                    }),
                    onOpen: (folder) => setState(() => _parents.add(folder)),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FolderChoices extends StatefulWidget {
  const _FolderChoices({
    super.key,
    required this.api,
    required this.parentId,
    required this.selected,
    required this.onToggle,
    required this.onOpen,
  });

  final EmbyApi api;
  final String parentId;
  final Set<String> selected;
  final ValueChanged<String> onToggle;
  final ValueChanged<EmbyItem> onOpen;

  @override
  State<_FolderChoices> createState() => _FolderChoicesState();
}

class _FolderChoicesState extends State<_FolderChoices> {
  final _folders = <String, EmbyItem>{};
  int _start = 0;
  bool _loading = true;
  bool _failed = false;
  bool _hasMore = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    const limit = 60;
    try {
      final page = await widget.api.getLibraryFolders(
        parentId: widget.parentId,
        startIndex: _start,
        limit: limit,
      );
      if (!mounted) return;
      final cursor = advanceLibraryRawPageCursor(
        currentStartIndex: _start,
        rawItemCount: page.rawItemCount,
        reportedTotalCount: page.totalRecordCount,
        pageSize: limit,
      );
      setState(() {
        for (final folder in page.items.where((item) => item.isFolder)) {
          _folders[folder.id] = folder;
        }
        _loading = false;
        _failed = cursor.paginationStalled;
        _hasMore = cursor.hasMore;
        _start = cursor.nextStartIndex;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _loading = false;
          _failed = true;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        for (final folder in _folders.values) _row(folder),
        if (_loading)
          const LinearProgressIndicator()
        else if (_failed || _hasMore)
          TextButton(
            onPressed: () {
              setState(() => _loading = true);
              _load();
            },
            child: Text(_failed ? '加载失败，点击重试' : '加载更多文件夹'),
          )
        else if (_folders.isEmpty)
          const Text('没有子文件夹，可手动输入路径'),
      ],
    );
  }

  Widget _row(EmbyItem folder) {
    final path = LibraryPathFilter.normalize(folder.path ?? '');
    final canSelect = path.isNotEmpty;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Checkbox(
        key: ValueKey('library-path-select-${folder.id}'),
        value: widget.selected.contains(path),
        onChanged: canSelect ? (_) => widget.onToggle(path) : null,
      ),
      title: Text(folder.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        canSelect ? path : '服务器未提供路径',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: IconButton(
        tooltip: '进入文件夹',
        icon: const Icon(Icons.chevron_right),
        onPressed: () => widget.onOpen(folder),
      ),
      onTap: () => canSelect ? widget.onToggle(path) : widget.onOpen(folder),
    );
  }
}
