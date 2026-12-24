import 'package:flutter/material.dart';

import '../../models/emby_models.dart';
import '../../playback/playback_queue.dart';
import 'media_widgets.dart';

class PlayerQueueList extends StatefulWidget {
  const PlayerQueueList({
    super.key,
    required this.queue,
    required this.current,
    required this.onSelected,
    required this.onNext,
  });

  final PlaybackQueue queue;
  final EmbyItem current;
  final ValueChanged<EmbyItem> onSelected;
  final VoidCallback onNext;

  @override
  State<PlayerQueueList> createState() => _PlayerQueueListState();
}

class _PlayerQueueListState extends State<PlayerQueueList> {
  bool _loading = false;
  bool _failed = false;

  Future<void> _loadMore(FolderPlaybackQueue queue) async {
    if (!mounted || _loading || !queue.hasDeferredItems) return;
    _loading = true;
    try {
      await queue.loadMore();
      _failed = false;
    } catch (_) {
      _failed = true;
    } finally {
      _loading = false;
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final queue = widget.queue;
    final items = queue.items;
    final more = queue is FolderPlaybackQueue
        ? queue.hasDeferredItems
        : queue.canPotentiallyAdvance(widget.current);
    return ListView.builder(
      itemCount: items.length + (more ? 1 : 0),
      itemBuilder: (context, index) {
        if (index == items.length) {
          if (queue is! FolderPlaybackQueue) {
            return ListTile(
              leading: const Icon(Icons.skip_next),
              title: const Text('下一项'),
              onTap: widget.onNext,
            );
          }
          if (_failed) {
            return TextButton.icon(
              icon: const Icon(Icons.refresh),
              label: const Text('加载失败，点击重试'),
              onPressed: () => _loadMore(queue),
            );
          }
          WidgetsBinding.instance.addPostFrameCallback((_) => _loadMore(queue));
          return const LinearProgressIndicator();
        }
        final item = items[index];
        final current = item.id == widget.current.id;
        return ListTile(
          selected: current,
          leading: SizedBox(
            width: 65,
            child: EmbyImage(
              request: queue.api.imageRequest(item, maxWidth: 240),
            ),
          ),
          title: Text(item.name),
          subtitle: Text(item.subtitle),
          trailing: item.userData.isPlayed ? const Icon(Icons.check) : null,
          onTap: current ? null : () => widget.onSelected(item),
        );
      },
    );
  }
}
