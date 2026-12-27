import '../models/emby_models.dart';

/// Checked cards keep their display index but do not count as unplayed results.
class LibraryGridSlots {
  const LibraryGridSlots({this.retained = const []});

  final List<int> retained;

  int get extraCount => retained.length;

  int resultsBefore(int slot) =>
      slot - retained.takeWhile((index) => index < slot).length;
}

/// Keep watched videos in place for this visit, even when the player is on top
/// or the card scrolls off screen. Only a fresh query or explicit refresh
/// clears the retained positions.
class LibraryUnplayedGrid {
  final _held = <String, ({int index, EmbyItem item})>{};
  String? _openedId;
  List<EmbyItem> cards = const [];
  LibraryGridSlots slots = const LibraryGridSlots();

  Iterable<EmbyItem> get heldItems => _held.values.map((entry) => entry.item);
  bool get hasHeldCards => _held.isNotEmpty;

  void clear() {
    _held.clear();
    _openedId = null;
    cards = const [];
    slots = const LibraryGridSlots();
  }

  void remember(EmbyItem item) {
    if (!item.isPlayable || item.isPhoto) return;
    _openedId = item.id;
    if (_held.containsKey(item.id)) return;
    final index = cards.indexWhere((card) => card.id == item.id);
    if (index >= 0) _held[item.id] = (index: index, item: item);
  }

  bool releaseUnconfirmed(String id) {
    if (id == _openedId) _openedId = null;
    if (_held[id]?.item.userData.isPlayed != false) return false;
    _held.remove(id);
    return true;
  }

  Set<String> update(
    Map<String, EmbyUserData> changes, {
    required bool favorites,
  }) {
    final watched = <String>{};
    for (final (index, card) in cards.indexed) {
      final data = changes[card.id];
      if (data == null || !card.isPlayable || card.isPhoto) continue;
      if (favorites && !data.isFavorite) {
        _held.remove(card.id);
      } else if (data.isPlayed || _held.containsKey(card.id)) {
        // Keep a tapped item through intermediate progress updates, even
        // when a library change reaches us before the final played flag.
        _held[card.id] = (index: index, item: card.copyWith(userData: data));
        if (data.isPlayed) watched.add(card.id);
      }
    }
    return watched;
  }

  /// Run only when the data changes, never on an ordinary scroll frame.
  void bind(List<EmbyItem> results) {
    final retained = <int>[];
    if (_held.isEmpty) {
      cards = results;
    } else {
      final present = {
        for (final item in results)
          if (_held.containsKey(item.id)) item.id,
      };
      // A video can re-enter the result after "mark unplayed". Use its
      // server position again without displaying a second copy.
      _held.removeWhere((id, _) => id != _openedId && present.contains(id));
      final missing =
          _held.values
              .where((entry) => !present.contains(entry.item.id))
              .toList()
            ..sort((a, b) => a.index.compareTo(b.index));
      cards = [];
      var next = 0;
      for (final entry in missing) {
        final end = (entry.index - retained.length).clamp(next, results.length);
        cards.addAll(results.getRange(next, end));
        next = end;
        retained.add(cards.length);
        cards.add(entry.item);
      }
      cards.addAll(results.skip(next));
    }
    slots = LibraryGridSlots(retained: retained);
  }
}
