import 'dart:async';

import 'package:flutter/material.dart';

import '../../models/emby_models.dart';
import '../../playback/multipart_media.dart';
import '../../playback/track_mapper.dart';
import '../multipart_playback_options_data.dart';

export '../multipart_playback_options_data.dart' show MultipartPlaybackChoice;

Future<MultipartPlaybackChoice?> showMultipartOptions(
  BuildContext context, {
  required MultipartMedia media,
  MultipartSelection? initial,
  MultipartStatusLoader? loadStatus,
  Future<MultipartMedia> Function()? retry,
}) => showModalBottomSheet<MultipartPlaybackChoice>(
  context: context,
  isScrollControlled: true,
  showDragHandle: true,
  builder: (context) => SafeArea(
    child: FractionallySizedBox(
      heightFactor: .86,
      child: MultipartOptions(
        media: media,
        initial: initial,
        loadStatus: loadStatus,
        retry: retry,
        onPlay: (choice) => Navigator.pop(context, choice),
      ),
    ),
  ),
);

class MultipartOptions extends StatefulWidget {
  const MultipartOptions({
    super.key,
    required this.media,
    required this.onPlay,
    this.initial,
    this.loadStatus,
    this.retry,
    this.playbackUpdates,
    this.playingPart,
  });

  final MultipartMedia media;
  final MultipartSelection? initial;
  final MultipartStatusLoader? loadStatus;
  final ValueChanged<MultipartPlaybackChoice> onPlay;
  final Future<MultipartMedia> Function()? retry;
  final Listenable? playbackUpdates;
  final (String, Duration)? Function()? playingPart;

  @override
  State<MultipartOptions> createState() => _MultipartOptionsState();
}

class _MultipartOptionsState extends State<MultipartOptions> {
  late MultipartMedia _media;
  late MultipartMode _mode;
  late List<EmbyItem> _queue;
  late String _startId;
  final _versions = <String, String>{};
  final _audio = <String, int>{};
  final _subtitle = <String, int>{};
  bool _retrying = false;
  int _statusGeneration = 0;
  MultipartOptionsData? _status;
  List<EmbyItem>? _draftOrder;
  Set<String>? _draftEnabled;

  @override
  void initState() {
    super.initState();
    _media = widget.media;
    final initial = widget.initial;
    _mode = _media.incomplete
        ? MultipartMode.single
        : initial?.mode ?? MultipartMode.all;
    _queue = _mode == MultipartMode.single
        ? _media.parts
        : initial?.queue ?? _media.parts;
    final selected = initial?.current.id;
    _startId = _queue.any((part) => part.id == selected)
        ? selected!
        : _queue.first.id;
    unawaited(_loadStatus());
  }

  Future<void> _loadStatus() async {
    final load = widget.loadStatus;
    if (load == null) return;
    final generation = ++_statusGeneration;
    final media = _media;
    bool isCurrent() => mounted && generation == _statusGeneration;
    final status = await load(media, isCurrent);
    if (status != null && isCurrent() && identical(status.media, media)) {
      setState(() => _status = status);
    }
  }

  int get _index => _queue.indexWhere((part) => part.id == _startId);

  void _selectMode(MultipartMode mode) {
    if (_mode == mode) return;
    setState(() {
      _mode = mode;
      _queue = mode == MultipartMode.numbered ? _media.numbered : _media.parts;
      if (mode != MultipartMode.single) _startId = _queue.first.id;
    });
  }

  void _editQueue() {
    setState(() {
      final selected = _queue.map((part) => part.id).toSet();
      _draftOrder = [
        ..._queue,
        ..._media.parts.where((part) => !selected.contains(part.id)),
      ];
      _draftEnabled = selected;
    });
  }

  bool _sameOrder(List<EmbyItem> a, List<EmbyItem> b) =>
      a.length == b.length &&
      a.asMap().entries.every((entry) => entry.value.id == b[entry.key].id);

  void _applyDraft() {
    final order = _draftOrder!
        .where((file) => _draftEnabled!.contains(file.id))
        .toList(growable: false);
    if (order.isEmpty) return;
    setState(() {
      if (_index == 0 || !order.any((part) => part.id == _startId)) {
        _startId = order.first.id;
      }
      _queue = order;
      _mode = _sameOrder(order, _media.parts)
          ? MultipartMode.all
          : _sameOrder(order, _media.numbered)
          ? MultipartMode.numbered
          : MultipartMode.custom;
      _draftOrder = null;
      _draftEnabled = null;
    });
  }

  Future<void> _retry() async {
    final retry = widget.retry;
    if (_retrying || retry == null) return;
    setState(() {
      _retrying = true;
      _status = null;
      _statusGeneration++;
    });
    try {
      final result = await retry();
      if (!mounted || result.root.id != _media.root.id) return;
      setState(() {
        _media = result;
        _mode = result.incomplete ? MultipartMode.single : MultipartMode.all;
        _queue = result.parts;
        if (!_queue.any((part) => part.id == _startId)) {
          _startId = _queue.first.id;
        }
        _draftOrder = null;
        _draftEnabled = null;
        _versions.clear();
        _audio.clear();
        _subtitle.clear();
      });
      unawaited(_loadStatus());
    } finally {
      if (mounted) setState(() => _retrying = false);
    }
  }

  List<PlaybackMediaSource> _sources(EmbyItem file) =>
      _media.sourcesFor(file).filter(file.mediaSources);

  PlaybackMediaSource? _source(
    EmbyItem file,
    List<PlaybackMediaSource> sources,
  ) =>
      sources.where((source) => source.id == _versions[file.id]).firstOrNull ??
      sources.firstOrNull;

  Duration _duration(EmbyItem file) =>
      _media.sourcesFor(file).durationOf(_source(file, _sources(file)));

  Widget? _partSubtitle(EmbyItem file, {required bool showFileName}) {
    final name = showFileName ? multipartFileName(file) ?? file.name : null;
    Widget? label() {
      final active = widget.playingPart?.call();
      final status = active?.$1 == file.id
          ? '正在播放 · ${active!.$2 == Duration.zero ? '0:00' : multipartDurationLabel(active.$2)}'
          : _status?.labelFor(file);
      if (status == null && name == null) return null;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (name != null)
            Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
          if (status != null) Text(status),
        ],
      );
    }

    final updates = widget.playbackUpdates;
    return updates == null
        ? label()
        : ListenableBuilder(
            listenable: updates,
            builder: (_, _) => label() ?? const SizedBox.shrink(),
          );
  }

  Widget? _resumeButton() {
    final resume = _status?.resume;
    if (resume == null || _media.incomplete) return null;
    final part = _media.parts.indexWhere(
      (file) => file.id == resume.selection.current.id,
    );
    return OutlinedButton.icon(
      onPressed: () => widget.onPlay(resume),
      icon: const Icon(Icons.history),
      label: Text(
        '续播第 ${part + 1} 段 · ${multipartDurationLabel(resume.start)}',
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_draftOrder != null) return _queueEditor(context);
    final single = _mode == MultipartMode.single;
    final remaining = single ? [_queue[_index]] : _queue.sublist(_index);
    final durations = remaining.map(_duration);
    final total = durations.any((duration) => duration <= Duration.zero)
        ? Duration.zero
        : durations.fold(Duration.zero, (sum, duration) => sum + duration);
    final statusMessage =
        _status?.message ??
        (_status == null && widget.loadStatus != null ? '正在获取观看状态…' : null);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '播放选项',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  if (!_media.incomplete && widget.retry != null)
                    IconButton(
                      onPressed: _retrying ? null : _retry,
                      tooltip: '刷新分段清单',
                      icon: const Icon(Icons.refresh),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              if (statusMessage != null) Text(statusMessage),
              if (_media.incomplete)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('分段清单尚未确认'),
                  subtitle: const Text('可先播放一个已确认的文件。'),
                  trailing: TextButton(
                    onPressed: _retrying || widget.retry == null
                        ? null
                        : _retry,
                    child: Text(_retrying ? '查找中…' : '重试'),
                  ),
                )
              else
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final mode in [
                      MultipartMode.all,
                      if (_media.numbered.isNotEmpty) MultipartMode.numbered,
                      MultipartMode.single,
                      if (_mode == MultipartMode.custom) MultipartMode.custom,
                    ])
                      ChoiceChip(
                        label: Text(mode.label),
                        selected: mode == _mode,
                        onSelected: (selected) {
                          if (selected) _selectMode(mode);
                        },
                      ),
                  ],
                ),
              if (!single)
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: TextButton.icon(
                    onPressed: _editQueue,
                    icon: const Icon(Icons.reorder),
                    label: const Text('编辑队列'),
                  ),
                ),
              for (final (index, file) in _queue.indexed)
                ListTile(
                  key: ValueKey('part-${file.id}'),
                  contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                  selected: _startId == file.id,
                  leading: Icon(
                    _startId == file.id
                        ? Icons.radio_button_checked
                        : Icons.radio_button_unchecked,
                  ),
                  title: Text(
                    single
                        ? (multipartFileName(file) ?? file.name)
                        : '第 ${index + 1} 段',
                  ),
                  subtitle: _partSubtitle(file, showFileName: !single),
                  trailing: Text(multipartDurationLabel(_duration(file))),
                  onTap: () => setState(() => _startId = file.id),
                ),
              ..._sourceControls(_queue[_index]),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '本次播放 ${remaining.length} 段 · ${multipartDurationLabel(total)}',
              ),
              ?_resumeButton(),
              FilledButton.icon(
                onPressed: _retrying ? null : _play,
                icon: const Icon(Icons.play_arrow),
                label: Text(single ? '播放此文件' : '从第 ${_index + 1} 段播放'),
              ),
              if (!single && _index > 0)
                TextButton(
                  onPressed: _retrying ? null : () => _play(fromHead: true),
                  child: const Text('从头播放'),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Iterable<Widget> _sourceControls(EmbyItem file) sync* {
    final sources = _sources(file);
    final source = _source(file, sources);
    if (sources.length > 1) {
      yield ListTile(
        title: const Text('版本'),
        trailing: DropdownButton<String>(
          value: source?.id,
          items: [
            for (final (index, item) in sources.indexed)
              DropdownMenuItem(value: item.id, child: Text('版本 ${index + 1}')),
          ],
          onChanged: (value) {
            if (value == null) return;
            setState(() {
              _versions[file.id] = value;
              _audio.remove(file.id);
              _subtitle.remove(file.id);
            });
          },
        ),
      );
    }
    if (source == null) return;
    for (final (label, type, selected) in [
      ('音轨', 'Audio', _audio),
      ('字幕', 'Subtitle', _subtitle),
    ]) {
      final tracks = const TrackMapper().fromStreams(source.mediaStreams, type);
      if (tracks.isEmpty) continue;
      yield ListTile(
        title: Text(label),
        trailing: DropdownButton<int>(
          value: selected[file.id],
          hint: const Text('默认'),
          items: [
            const DropdownMenuItem(value: null, child: Text('默认')),
            if (type == 'Subtitle')
              const DropdownMenuItem(
                value: disabledSubtitleStreamIndex,
                child: Text('关闭'),
              ),
            for (final track in tracks)
              DropdownMenuItem(
                value: track.index,
                child: Text(
                  track.displayTitle ?? track.language ?? '轨道 ${track.index}',
                ),
              ),
          ],
          onChanged: (value) => setState(() {
            if (value == null) {
              selected.remove(file.id);
            } else {
              selected[file.id] = value;
              _versions[file.id] = source.id;
            }
          }),
        ),
      );
    }
  }

  void _play({bool fromHead = false}) {
    final single = _mode == MultipartMode.single;
    final index = fromHead ? 0 : _index;
    final selection = MultipartSelection(
      media: _media,
      mode: _mode,
      queue: single ? [_queue[index]] : _queue,
      index: single ? 0 : index,
    );
    final id = selection.current.id;
    widget.onPlay(
      MultipartPlaybackChoice(
        selection,
        sourceId: _versions[id],
        audioIndex: _audio[id],
        subtitleIndex: _subtitle[id],
      ),
    );
  }

  Widget _queueEditor(BuildContext context) {
    final order = _draftOrder!;
    final enabled = _draftEnabled!;
    void move(int from, int to) =>
        setState(() => order.insert(to, order.removeAt(from)));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          title: const Text('编辑队列'),
          subtitle: Text('已选 ${enabled.length} 段'),
          trailing: TextButton(
            onPressed: () => setState(() {
              _draftOrder = [..._media.parts];
              _draftEnabled = _media.parts.map((part) => part.id).toSet();
            }),
            child: const Text('恢复默认队列'),
          ),
        ),
        Expanded(
          child: ReorderableListView.builder(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            buildDefaultDragHandles: false,
            itemCount: order.length,
            onReorder: (from, to) => move(from, to > from ? to - 1 : to),
            itemBuilder: (context, index) {
              final file = order[index];
              return ListTile(
                key: ValueKey('edit-${file.id}'),
                contentPadding: EdgeInsets.zero,
                leading: Checkbox(
                  value: enabled.contains(file.id),
                  onChanged: (checked) => setState(() {
                    if (checked == true) {
                      enabled.add(file.id);
                    } else {
                      enabled.remove(file.id);
                    }
                  }),
                ),
                title: Text(
                  multipartFileName(file) ?? file.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      icon: const Icon(Icons.arrow_upward),
                      tooltip: '上移',
                      onPressed: index == 0
                          ? null
                          : () => move(index, index - 1),
                    ),
                    IconButton(
                      icon: const Icon(Icons.arrow_downward),
                      tooltip: '下移',
                      onPressed: index == order.length - 1
                          ? null
                          : () => move(index, index + 1),
                    ),
                    ReorderableDragStartListener(
                      index: index,
                      child: const Padding(
                        padding: EdgeInsets.all(8),
                        child: Icon(Icons.drag_handle, semanticLabel: '拖动排序'),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              ?_resumeButton(),
              Wrap(
                children: [
                  TextButton(
                    onPressed: () => setState(() {
                      _draftOrder = null;
                      _draftEnabled = null;
                    }),
                    child: const Text('取消'),
                  ),
                  FilledButton(
                    onPressed: enabled.isEmpty ? null : _applyDraft,
                    child: const Text('使用这个队列'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}
