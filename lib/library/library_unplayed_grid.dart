import 'dart:math' as math;

import 'package:flutter/rendering.dart';

import '../models/emby_models.dart';

/// Slots include trailing blanks on the first row and videos still on screen.
/// Neither counts towards the server's filtered result or its paging cursor.
class LibraryGridSlots {
  const LibraryGridSlots({
    this.columns = 1,
    this.firstRowBlanks = 0,
    this.retained = const [],
  });

  final int columns;
  final int firstRowBlanks;
  final List<int> retained;

  int get extraCount => firstRowBlanks + retained.length;

  int slotForCard(int index) =>
      index < columns - firstRowBlanks ? index : index + firstRowBlanks;

  int? cardForSlot(int slot) {
    if (slot >= columns) return slot - firstRowBlanks;
    return slot < columns - firstRowBlanks ? slot : null;
  }

  int resultsBefore(int slot) {
    final cards = slot >= columns
        ? slot - firstRowBlanks
        : math.min(slot, columns - firstRowBlanks);
    return cards - retained.takeWhile((index) => index < cards).length;
  }
}

/// Display-only state for one unplayed query. The authoritative result can
/// change behind a detail/player route before its final user data arrives.
class LibraryUnplayedGrid {
  final _held = <String, ({int index, EmbyItem item})>{};
  String? _openedId;
  List<EmbyItem> cards = const [];
  LibraryGridSlots slots = const LibraryGridSlots();

  Iterable<EmbyItem> get heldItems => _held.values.map((entry) => entry.item);
  bool get hasTransientCards => _held.isNotEmpty || slots.firstRowBlanks > 0;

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
    required bool scrollable,
    required bool favorites,
  }) {
    final watched = <String>{};
    for (final (index, card) in cards.indexed) {
      final data = changes[card.id];
      if (data == null || !card.isPlayable || card.isPhoto) continue;
      if (favorites && !data.isFavorite) {
        _held.remove(card.id);
      } else if (_held.containsKey(card.id) ||
          (data.isPlayed &&
              (_openedId != null || (scrollable && cards.length > 1)))) {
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
    slots = LibraryGridSlots(
      columns: slots.columns,
      firstRowBlanks: cards.isEmpty ? 0 : slots.firstRowBlanks,
      retained: retained,
    );
  }

  /// Compact towards the edge a row left. A full row removed above the
  /// viewport needs a layout correction, including every single-column row.
  double layout(
    SliverConstraints constraints,
    SliverGridRegularTileLayout grid,
  ) {
    final columns = grid.crossAxisCount;
    if (slots.columns != columns) {
      slots = LibraryGridSlots(columns: columns, retained: slots.retained);
    }
    if (slots.retained.isEmpty || constraints.remainingPaintExtent <= 0) {
      return 0;
    }
    final start = constraints.scrollOffset + math.max(0.0, constraints.overlap);
    final end = constraints.scrollOffset + constraints.remainingPaintExtent;
    if (end <= start) return 0;
    var above = 0;
    final removed = <String>{};
    final remaining = <int>[];
    for (final index in slots.retained) {
      final tile = grid.getGeometryForChildIndex(slots.slotForCard(index));
      final before = tile.trailingScrollOffset <= start;
      final item = cards[index];
      if (item.userData.isPlayed && (before || tile.scrollOffset >= end)) {
        if (before) above++;
        _held.remove(item.id);
        removed.add(item.id);
      } else {
        remaining.add(index - removed.length);
      }
    }
    if (removed.isEmpty) return 0;
    cards.removeWhere((item) => removed.contains(item.id));
    if (_held.isNotEmpty) {
      for (final (index, item) in cards.indexed) {
        if (_held.containsKey(item.id)) {
          _held[item.id] = (index: index, item: item);
        }
      }
    }
    final blanks = slots.firstRowBlanks + above;
    slots = LibraryGridSlots(
      columns: columns,
      firstRowBlanks: cards.isEmpty ? 0 : blanks % columns,
      retained: remaining,
    );
    return -(blanks ~/ columns) * grid.mainAxisStride;
  }
}
