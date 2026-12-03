import '../models/emby_models.dart';

class MultipartMedia {
  MultipartMedia({
    required this.root,
    required Iterable<EmbyItem> parts,
    Iterable<EmbyItem> numbered = const [],
    this.incomplete = false,
    this.retryable = false,
  }) : parts = List.unmodifiable(parts),
       numbered = List.unmodifiable(numbered);

  final EmbyItem root;
  final List<EmbyItem> parts;
  final List<EmbyItem> numbered;
  final bool incomplete;
  final bool retryable;
  bool get isMultipart => parts.length > 1 || incomplete;

  bool hasIndependentUserData(Map<String, EmbyItem> items) {
    if (incomplete || parts.length < 2) return false;
    final keys = <String>{};
    final updates = <(DateTime, int)>{};
    for (final part in parts) {
      final item = items[part.id];
      if (item == null || !item.canPlay) return false;
      final data = item.userData;
      final key = data.dataKey;
      if (key == null ||
          key.isEmpty ||
          !keys.add(key) ||
          (data.dataItemId != null && data.dataItemId != part.id)) {
        return false;
      }
      final date = data.lastPlayedDate;
      if (date != null &&
          data.playbackPositionTicks > 0 &&
          !updates.add((date.toUtc(), data.playbackPositionTicks))) {
        return false;
      }
    }
    return true;
  }

  PhysicalPlaybackSources sourcesFor(EmbyItem item) => PhysicalPlaybackSources(
    item,
    otherPartIds: {
      for (final part in parts)
        if (part.id != item.id) part.id,
      if (incomplete)
        for (final source in item.mediaSources)
          if (_isNumberedSibling(item.path, source.path) &&
              source.itemId != null &&
              source.itemId != item.id)
            source.itemId!,
    },
    otherPartPaths: {
      for (final part in parts)
        if (part.id != item.id) ?_absolutePath(part.path),
    },
    itemDurationIsPhysical:
        !isMultipart || (item.id != root.id && !item.hasAdditionalParts),
  );
}

enum MultipartMode {
  all('全部连播'),
  numbered('仅编号段'),
  single('单文件'),
  custom('自选连播');

  const MultipartMode(this.label);
  final String label;
}

class MultipartSelection {
  MultipartSelection({
    required this.media,
    required this.mode,
    required Iterable<EmbyItem> queue,
    this.index = 0,
  }) : queue = List.unmodifiable(queue);

  final MultipartMedia media;
  final MultipartMode mode;
  final List<EmbyItem> queue;
  final int index;

  EmbyItem get current => queue[index];
  bool get single => mode == MultipartMode.single;
  bool get hasNext => index + 1 < queue.length;
  MultipartSelection at(int next) =>
      MultipartSelection(media: media, mode: mode, queue: queue, index: next);
}

/// Restricts source negotiation once a physical segment is selected. An
/// identity omitted by PlaybackInfo can be proved by that same source's ID
/// in detail. An explicit conflicting identity always takes precedence.
class PhysicalPlaybackSources {
  PhysicalPlaybackSources(
    this.item, {
    required this.otherPartIds,
    this.otherPartPaths = const {},
    required this.itemDurationIsPhysical,
  }) : _path = _absolutePath(item.path);

  final EmbyItem item;
  final Set<String> otherPartIds;
  final Set<String> otherPartPaths;
  final bool itemDurationIsPhysical;
  final String? _path;

  bool _hasOwnPath(PlaybackMediaSource source) =>
      _path != null && _absolutePath(source.path) == _path;

  bool _belongs(PlaybackMediaSource source, Set<String> authorized) {
    final owner = source.itemId;
    if (otherPartIds.contains(owner) ||
        otherPartPaths.contains(_absolutePath(source.path))) {
      return false;
    }
    if (owner == item.id || _hasOwnPath(source)) return true;
    return owner == null && authorized.contains(source.id);
  }

  List<PlaybackMediaSource> filter(
    List<PlaybackMediaSource> sources, {
    List<PlaybackMediaSource> detailSources = const [],
  }) {
    final authorized = {
      for (final source in [...item.mediaSources, ...detailSources])
        if (_belongs(source, const {})) source.id,
    };
    return sources
        .where((source) => _belongs(source, authorized))
        .toList(growable: false);
  }

  Duration durationOf(PlaybackMediaSource? source) {
    final ticks = source?.runTimeTicks ?? 0;
    final fallback = itemDurationIsPhysical ? item.runTimeTicks ?? 0 : 0;
    return Duration(
      microseconds:
          (ticks > 0
              ? ticks
              : fallback > 0
              ? fallback
              : 0) ~/
          10,
    );
  }
}

bool hasMultipartDiscoveryHint(EmbyItem item) =>
    item.hasAdditionalParts ||
    item.mediaSources.any(
      (source) =>
          _grouping(source, item.id) &&
          _isNumberedSibling(item.path, source.path),
    );

bool hasNumberedMultipartPath(EmbyItem item) => _partNumber(item.path) != null;

/// Discovers only server-linked items. Paths are used to check the identity of
/// a numbering sequence, never to search the library or infer IDs.
Future<MultipartMedia> discoverMultipartMedia(
  EmbyItem item, {
  required Future<EmbyItem> Function(String) getItem,
  required Future<List<EmbyItem>> Function(String) getParts,
}) async {
  final details = <String, Future<EmbyItem>>{item.id: Future.value(item)};
  final additional = <String, Future<List<EmbyItem>>>{};
  Future<EmbyItem> detail(String id) =>
      details.putIfAbsent(id, () => getItem(id));
  Future<List<EmbyItem>> parts(String id) =>
      additional.putIfAbsent(id, () => getParts(id));
  final known = <String, EmbyItem>{item.id: item};
  var root = item;
  var unexpectedCount = false;

  MultipartMedia result({bool incomplete = false, bool retryable = false}) {
    final files = known.values.toList();
    final numbered = files
        .where((file) => _partNumber(file.path) != null)
        .toList();
    return MultipartMedia(
      root: root,
      parts: files,
      numbered: numbered.length < files.length ? numbered : const [],
      incomplete: incomplete,
      retryable: retryable,
    );
  }

  void add(Iterable<EmbyItem> files) {
    for (final file in files) {
      if (file.id.isNotEmpty && file.isPlayable && file.canPlay) {
        known.putIfAbsent(file.id, () => file);
      }
    }
  }

  try {
    final direct = await parts(item.id);
    add(direct);
    unexpectedCount = (item.partCount ?? 0) > known.length;

    // A numbered entry may itself be the item returned by Resume.
    if (_partNumber(item.path) == 1) {
      final anchors = item.mediaSources
          .where(
            (source) =>
                _grouping(source, item.id) &&
                _partNumber(source.path) == null &&
                _isNumberedSibling(item.path, source.path),
          )
          .map((source) => source.itemId!)
          .toSet();
      if (anchors.length > 1) return result(incomplete: true);
      if (anchors.isNotEmpty) {
        final anchor = await detail(anchors.single);
        if (anchor.canPlay &&
            _partNumber(anchor.path) == null &&
            _isNumberedSibling(item.path, anchor.path) &&
            anchor.mediaSources.any(
              (source) =>
                  _grouping(source, anchor.id) && source.itemId == item.id,
            )) {
          root = anchor;
          final firstParts = await parts(root.id);
          final linked = [item, ...direct, ...firstParts];
          known
            ..clear()
            ..[root.id] = root;
          add(linked);
          return _orderNumbered(root, known, result);
        }
      }
    }

    if (known.length > 1 || _partNumber(item.path) != null) {
      return result(incomplete: unexpectedCount);
    }

    final candidates = item.mediaSources
        .where(
          (source) =>
              _grouping(source, item.id) &&
              _partNumber(source.path) == 1 &&
              _isNumberedSibling(item.path, source.path),
        )
        .map((source) => source.itemId!)
        .toSet();
    if (candidates.length > 1) return result(incomplete: true);
    if (candidates.isEmpty) return result(incomplete: unexpectedCount);
    final numbered = await detail(candidates.single);
    if (!numbered.canPlay ||
        !numbered.isPlayable ||
        _partNumber(numbered.path) != 1 ||
        !_isNumberedSibling(root.path, numbered.path)) {
      return result(incomplete: true);
    }
    final next = await parts(numbered.id);
    if (next.isEmpty &&
        ((numbered.partCount ?? 0) > 1 || !root.hasAdditionalParts)) {
      return result(incomplete: true);
    }
    add([numbered, ...next]);
    final ordered = _orderNumbered(root, known, result);
    if ((numbered.partCount ?? 0) > ordered.parts.length - 1) {
      return result(incomplete: true);
    }
    return ordered;
  } on MultipartLookupUnavailable catch (error) {
    return result(
      incomplete: hasMultipartDiscoveryHint(root) || known.length > 1,
      retryable: error.retryable,
    );
  }
}

/// Allows discovery to keep confirmed files when a request failed.
class MultipartLookupUnavailable implements Exception {
  const MultipartLookupUnavailable({this.retryable = false});
  final bool retryable;
}

MultipartMedia _orderNumbered(
  EmbyItem root,
  Map<String, EmbyItem> known,
  MultipartMedia Function({bool incomplete}) result,
) {
  final byNumber = <int, EmbyItem>{};
  for (final file in known.values) {
    if (file.id == root.id) continue;
    final index = _partNumber(file.path);
    if (index == null ||
        index < 1 ||
        !_isNumberedSibling(root.path, file.path) ||
        byNumber.containsKey(index)) {
      return result(incomplete: true);
    }
    byNumber[index] = file;
  }
  final numbered = [
    for (var n = 1; n <= byNumber.length; n++)
      if (byNumber.containsKey(n)) byNumber[n]!,
  ];
  if (numbered.isEmpty || numbered.length != byNumber.length) {
    return result(incomplete: true);
  }
  return MultipartMedia(
    root: root,
    parts: [root, ...numbered],
    numbered: numbered,
  );
}

bool _grouping(PlaybackMediaSource source, String self) =>
    source.type?.toLowerCase() == 'grouping' &&
    source.itemId != null &&
    source.itemId != self;

final _numberedSuffix = RegExp(
  r'[ ._-]+part[ ._-]*(\d+)$',
  caseSensitive: false,
);

String? _absolutePath(String? path) {
  if (path == null || path.contains('://')) return null;
  final value = path.replaceAll(r'\', '/');
  if (RegExp(r'^[A-Za-z]:/').hasMatch(value) || value.startsWith('//')) {
    return value.toLowerCase();
  }
  return value.startsWith('/') ? value : null;
}

String? _stem(String? path) {
  final value = _absolutePath(path);
  if (value == null) return null;
  final dot = value.lastIndexOf('.');
  return dot > value.lastIndexOf('/') ? value.substring(0, dot) : value;
}

int? _partNumber(String? path) {
  final stem = _stem(path);
  if (stem == null) return null;
  final match = _numberedSuffix.firstMatch(stem);
  return match == null ? null : int.tryParse(match.group(1)!);
}

bool _isNumberedSibling(String? first, String? second) {
  final a = _stem(first);
  final b = _stem(second);
  return a != null &&
      b != null &&
      a != b &&
      (_numberedSuffix.hasMatch(a) || _numberedSuffix.hasMatch(b)) &&
      a.replaceFirst(_numberedSuffix, '') ==
          b.replaceFirst(_numberedSuffix, '');
}

String? multipartFileName(EmbyItem file) {
  final path = file.path;
  if (_absolutePath(path) == null) return null;
  return path?.replaceAll(r'\', '/').split('/').last;
}
