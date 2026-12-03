import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../core/server_scope.dart';
import '../models/emby_models.dart';
import 'multipart_media.dart';

class MultipartResumeSelection {
  const MultipartResumeSelection({
    required this.rootId,
    required this.mode,
    required this.order,
    required this.partId,
    this.partIds = const [],
    this.sourceId,
    this.localPosition,
    this.lastLocalUpdate,
    this.rootName,
    this.rootType,
    this.rootImageTag,
  });

  final String rootId;
  final MultipartMode mode;
  final List<String> order;
  final String partId;
  final List<String> partIds;
  List<String> get relatedPartIds => partIds.isEmpty ? order : partIds;
  final String? sourceId;
  final Duration? localPosition;
  final DateTime? lastLocalUpdate;
  final String? rootName;
  final String? rootType;
  final String? rootImageTag;

  EmbyItem? get localCard {
    final position = localPosition;
    if (position == null || position <= Duration.zero || rootName == null) {
      return null;
    }
    return EmbyItem(
      id: rootId,
      name: rootName!,
      type: rootType ?? 'Video',
      mediaType: 'Video',
      imageTags: {'Primary': ?rootImageTag},
      backdropImageTags: const [],
      genres: const [],
      userData: EmbyUserData(
        playbackPositionTicks: position.inMicroseconds * 10,
      ),
    );
  }

  MultipartSelection? resolve(MultipartMedia media) {
    if (media.root.id != rootId || media.incomplete) return null;
    final files = {for (final file in media.parts) file.id: file};
    if (order.isEmpty ||
        order.toSet().length != order.length ||
        !order.every(files.containsKey)) {
      return null;
    }
    final index = order.indexOf(partId);
    if (index < 0) return null;
    return MultipartSelection(
      media: media,
      mode: mode,
      queue: order.map((id) => files[id]!),
      index: index,
    );
  }
}

class MultipartHistory {
  MultipartHistory(this.scope);
  final ServerScope scope;
  SharedPreferencesAsync get _preferences => SharedPreferencesAsync();
  Future<void> _updates = Future.value();
  String get _key => 'playback.multipart.${scope.databaseKey}.v1';

  Future<List<MultipartResumeSelection>> _load() async {
    try {
      final json = jsonDecode(await _preferences.getString(_key) ?? '[]');
      if (json is! List) return const [];
      return [
        for (final item in json.whereType<Map>())
          if (item['root'] is String &&
              item['part'] is String &&
              item['mode'] is String &&
              item['order'] is List)
            MultipartResumeSelection(
              rootId: item['root'] as String,
              mode:
                  MultipartMode.values
                      .where((mode) => mode.name == item['mode'])
                      .firstOrNull ??
                  MultipartMode.custom,
              partId: item['part'] as String,
              order: (item['order'] as List).whereType<String>().toList(
                growable: false,
              ),
              partIds: (item['parts'] as List?)?.whereType<String>().toList(
                    growable: false,
                  ) ??
                  const [],
              sourceId: item['source'] is String
                  ? item['source'] as String
                  : null,
              localPosition: item['localUs'] is int
                  ? Duration(microseconds: item['localUs'] as int)
                  : null,
              lastLocalUpdate: DateTime.tryParse(
                item['localDate']?.toString() ?? '',
              ),
              rootName: item['name'] is String ? item['name'] as String : null,
              rootType: item['type'] is String ? item['type'] as String : null,
              rootImageTag: item['image'] is String
                  ? item['image'] as String
                  : null,
            ),
      ];
    } catch (_) {
      return const [];
    }
  }

  Future<MultipartResumeSelection?> get(String rootId) async {
    await _updates;
    return (await _load()).where((item) => item.rootId == rootId).firstOrNull;
  }

  Future<List<EmbyItem>> localCards() async {
    return (await entries())
        .map((entry) => entry.localCard)
        .whereType<EmbyItem>()
        .toList();
  }

  Future<List<MultipartResumeSelection>> entries() async {
    await _updates;
    return _load();
  }

  Future<String?> rootForPart(String partId) async {
    await _updates;
    return (await _load())
        .where((item) => item.relatedPartIds.contains(partId))
        .firstOrNull
        ?.rootId;
  }

  Future<void> save(
    MultipartSelection selection,
    String? sourceId, {
    Duration? observedSharedPosition,
  }) => _update(
    (rows) => [
      MultipartResumeSelection(
        rootId: selection.media.root.id,
        mode: selection.mode,
        order: selection.queue.map((value) => value.id).toList(growable: false),
        partId: selection.current.id,
        partIds: selection.media.parts.map((part) => part.id).toList(growable: false),
        sourceId: sourceId,
        localPosition: observedSharedPosition,
        lastLocalUpdate: observedSharedPosition == null
            ? null
            : DateTime.now().toUtc(),
        rootName: observedSharedPosition == null
            ? null
            : selection.media.root.name,
        rootType: observedSharedPosition == null
            ? null
            : selection.media.root.type,
        rootImageTag: observedSharedPosition == null
            ? null
            : selection.media.root.imageTags['Primary'],
      ),
      ...rows.where((item) => item.rootId != selection.media.root.id).take(47),
    ],
  );

  Future<void> remove(String rootId) =>
      _update((rows) => rows.where((item) => item.rootId != rootId).toList());

  Future<void> clear() => _update((_) => const []);

  Future<void> _update(
    List<MultipartResumeSelection> Function(List<MultipartResumeSelection>)
    update,
  ) {
    _updates = _updates.then((_) async {
      try {
        final rows = update(await _load());
        if (rows.isEmpty) {
          await _preferences.remove(_key);
        } else {
          await _preferences.setString(
            _key,
            jsonEncode([
              for (final row in rows)
                {
                  'root': row.rootId,
                  'mode': row.mode.name,
                  'order': row.order,
                  'parts': row.partIds,
                  'part': row.partId,
                  'source': ?row.sourceId,
                  'localUs': ?row.localPosition?.inMicroseconds,
                  'localDate': ?row.lastLocalUpdate?.toIso8601String(),
                  'name': ?row.rootName,
                  'type': ?row.rootType,
                  'image': ?row.rootImageTag,
                },
            ]),
          );
        }
      } catch (_) {
        // Queue context is optional when local preferences cannot be accessed.
      }
    });
    return _updates;
  }
}
