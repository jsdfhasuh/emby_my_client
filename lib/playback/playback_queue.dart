import '../data/emby_api.dart';
import '../models/emby_models.dart';

/// Carries only the item-independent subtitle state across queue items.
int? subtitleSelectionForNextQueueItem(int? currentSelection) =>
    currentSelection == disabledSubtitleStreamIndex
    ? disabledSubtitleStreamIndex
    : null;

class PlaybackQueue {
  PlaybackQueue({
    required this.api,
    required List<EmbyItem> initialItems,
    this.seriesId,
    List<EmbyItem> seasons = const [],
    String? currentSeasonId,
  }) : _items = List<EmbyItem>.of(initialItems),
       _seasons = List<EmbyItem>.of(seasons),
       _loadedSeasonId = currentSeasonId;

  factory PlaybackQueue.single(EmbyApi api, EmbyItem item) =>
      PlaybackQueue(api: api, initialItems: [item]);

  final EmbyApi api;
  final String? seriesId;
  final List<EmbyItem> _items;
  final List<EmbyItem> _seasons;
  String? _loadedSeasonId;

  List<EmbyItem> get items => List.unmodifiable(_items);

  bool get hasDeferredItems => false;

  int indexOf(EmbyItem item) =>
      _items.indexWhere((candidate) => candidate.id == item.id);

  EmbyItem? previous(EmbyItem item) {
    final index = indexOf(item);
    return index > 0 ? _items[index - 1] : null;
  }

  bool canPotentiallyAdvance(EmbyItem item) {
    final index = indexOf(item);
    if (index >= 0 && index + 1 < _items.length) return true;
    final currentSeasonIndex = _seasons.indexWhere(
      (season) => season.id == _loadedSeasonId,
    );
    return seriesId != null &&
        currentSeasonIndex >= 0 &&
        currentSeasonIndex + 1 < _seasons.length;
  }

  void appendUnique(Iterable<EmbyItem> items) {
    final ids = _items.map((item) => item.id).toSet();
    for (final item in items) {
      if (item.id.isNotEmpty && ids.add(item.id)) _items.add(item);
    }
  }

  Future<EmbyItem?> next(EmbyItem item) async {
    final index = indexOf(item);
    if (index >= 0 && index + 1 < _items.length) return _items[index + 1];
    final series = seriesId;
    if (series == null || _seasons.isEmpty) return null;

    final currentSeasonIndex = _seasons.indexWhere(
      (season) => season.id == _loadedSeasonId,
    );
    if (currentSeasonIndex < 0 || currentSeasonIndex + 1 >= _seasons.length) {
      return null;
    }
    final nextSeason = _seasons[currentSeasonIndex + 1];
    final episodes = await api.getEpisodes(series, seasonId: nextSeason.id);
    _loadedSeasonId = nextSeason.id;
    appendUnique(episodes);
    final refreshedIndex = indexOf(item);
    return refreshedIndex >= 0 && refreshedIndex + 1 < _items.length
        ? _items[refreshedIndex + 1]
        : null;
  }
}

/// The folder supplies pages in its current sort and filter order. Keep the
/// visited prefix even when watching a video removes it from an unwatched view.
class FolderPlaybackQueue extends PlaybackQueue {
  FolderPlaybackQueue({
    required super.api,
    required super.initialItems,
    required bool hasMore,
    required this.loadPage,
  }) : _hasMore = hasMore;

  final Future<({List<EmbyItem> videos, bool hasMore})> Function() loadPage;
  bool _hasMore;
  Future<void>? _pending;
  final openedIds = <String>{};
  String? currentItemId;

  void recordOpened(EmbyItem item) {
    currentItemId = item.id;
    openedIds.add(item.id);
  }

  @override
  bool get hasDeferredItems => _hasMore;

  @override
  bool canPotentiallyAdvance(EmbyItem item) =>
      super.canPotentiallyAdvance(item) || _hasMore;

  Future<void> loadMore() =>
      _pending ??= _loadMore().whenComplete(() => _pending = null);

  Future<void> _loadMore() async {
    final before = _items.length;
    while (_hasMore && _items.length == before) {
      final page = await loadPage();
      appendUnique(page.videos);
      _hasMore = page.hasMore;
    }
  }

  @override
  Future<EmbyItem?> next(EmbyItem item) async {
    final index = indexOf(item);
    if (index < 0) return null;
    if (index + 1 == _items.length && _hasMore) await loadMore();
    return super.next(item);
  }
}
