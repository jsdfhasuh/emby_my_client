import 'dart:async';

import '../core/diagnostic_log.dart';
import '../core/server_scope.dart';
import '../data/emby_api.dart';
import '../downloads/download_models.dart';
import '../downloads/download_repository.dart';
import '../models/emby_models.dart';
import '../playback/multipart_media.dart';

class OfflineProgressSyncResult {
  const OfflineProgressSyncResult({
    required this.synced,
    required this.failed,
    required this.superseded,
  });

  final int synced;
  final int failed;
  final int superseded;
}

class OfflineProgressSync {
  OfflineProgressSync({
    required this.api,
    required this.scope,
    required DownloadStore store,
    this.retryDelay = const Duration(minutes: 5),
    DateTime Function()? now,
  }) : _store = store,
       _now = now ?? DateTime.now;

  final EmbyApi api;
  final ServerScope scope;
  final DownloadStore _store;
  final Duration retryDelay;
  final DateTime Function() _now;
  Future<OfflineProgressSyncResult>? _operation;

  Future<OfflineProgressSyncResult> sync({bool includeDeferred = false}) {
    final active = _operation;
    if (active != null) return active;
    final operation = _sync(includeDeferred: includeDeferred);
    _operation = operation;
    return operation.whenComplete(() {
      if (identical(_operation, operation)) _operation = null;
    });
  }

  Future<OfflineProgressSyncResult> _sync({
    required bool includeDeferred,
  }) async {
    final startedAt = _now().toUtc();
    final pending = (await _store.listPendingProgress(
      scope,
      now: startedAt,
      includeDeferred: includeDeferred,
    )).toList();
    final pendingIds = pending.map((record) => record.itemId).toSet();
    for (final id in api.takeOfflineProgressRechecks().difference(pendingIds)) {
      final record = await _store.loadProgress(scope, id);
      if (record?.syncStatus == 'local') pending.add(record!);
    }
    if (pending.isEmpty) {
      return const OfflineProgressSyncResult(
        synced: 0,
        failed: 0,
        superseded: 0,
      );
    }
    final offlineItems = {
      for (final item in await _store.listOfflineItems(scope))
        item.itemId: item,
    };
    final knownRoots = {
      for (final entry in (await api.multipartHistory.entries()).reversed)
        for (final partId in entry.relatedPartIds) partId: entry.rootId,
    };
    final groupStates = <String, Future<Map<String, EmbyItem>>>{};
    late final Map<String, EmbyItem> serverItems;
    try {
      serverItems = await api.getOfflineSyncItems(
        pending.map((record) => record.itemId),
      );
    } catch (error, stackTrace) {
      DiagnosticLog.instance.error(
        'offline-sync',
        'Failed to read server progress for ${pending.length} item(s)',
        error: error,
        stackTrace: stackTrace,
      );
      var failed = 0;
      var superseded = 0;
      for (final record in pending) {
        if (await _markFailedIfUnchanged(record, startedAt)) {
          failed++;
        } else {
          superseded++;
        }
      }
      return OfflineProgressSyncResult(
        synced: 0,
        failed: failed,
        superseded: superseded,
      );
    }

    var synced = 0;
    var failed = 0;
    var superseded = 0;
    for (final record in pending) {
      final media = offlineItems[record.itemId];
      if (media == null) {
        if (await _saveIfUnchanged(
          record,
          record.copyWith(syncStatus: 'synced', clearRetryAfter: true),
        )) {
          synced++;
        } else {
          superseded++;
        }
        continue;
      }
      final syncing = record.copyWith(
        syncStatus: 'syncing',
        clearRetryAfter: true,
      );
      if (!await _saveIfUnchanged(record, syncing)) {
        superseded++;
        continue;
      }
      try {
        final serverItem = serverItems[record.itemId];
        final known = api.knownMultipart(record.itemId);
        final rememberedRoot = knownRoots[record.itemId];
        if (serverItem == null ||
            known?.isMultipart == true ||
            rememberedRoot != null ||
            hasMultipartDiscoveryHint(serverItem) ||
            hasNumberedMultipartPath(serverItem) ||
            (serverItem.mediaSources.isNotEmpty &&
                !serverItem.mediaSources.any(
                  (source) => source.id == media.mediaSourceId,
                ))) {
          final verified = serverItem == null
              ? null
              : await _verifyMultipartRecord(
                  serverItem,
                  media,
                  record,
                  rememberedRoot: rememberedRoot,
                  groupStates: groupStates,
                );
          if (await _saveIfUnchanged(
            syncing,
            verified ??
                record.copyWith(syncStatus: 'local', clearRetryAfter: true),
          )) {
            synced++;
          } else {
            superseded++;
          }
          continue;
        }
        final server = serverItem.userData;
        if (server.isPlayed) {
          final adopted = record.copyWith(
            positionTicks: 0,
            played: true,
            syncStatus: 'synced',
            clearRetryAfter: true,
          );
          if (await _saveIfUnchanged(syncing, adopted)) {
            synced++;
          } else {
            superseded++;
          }
          continue;
        }
        final serverPosition = server.playbackPositionTicks;
        if (!record.played && serverPosition > record.positionTicks) {
          final adopted = record.copyWith(
            positionTicks: serverPosition,
            played: false,
            syncStatus: 'synced',
            clearRetryAfter: true,
          );
          if (await _saveIfUnchanged(syncing, adopted)) {
            synced++;
          } else {
            superseded++;
          }
          continue;
        }
        await _writeProgress(record, media);
        if (await _saveIfUnchanged(
          syncing,
          record.copyWith(syncStatus: 'synced', clearRetryAfter: true),
        )) {
          synced++;
        } else {
          superseded++;
        }
      } catch (error, stackTrace) {
        DiagnosticLog.instance.error(
          'offline-sync',
          'Failed to sync offline progress item=${record.itemId}',
          error: error,
          stackTrace: stackTrace,
        );
        if (await _markFailedIfUnchanged(syncing, startedAt)) {
          failed++;
        } else {
          superseded++;
        }
      }
    }
    return OfflineProgressSyncResult(
      synced: synced,
      failed: failed,
      superseded: superseded,
    );
  }

  Future<OfflineProgressRecord?> _verifyMultipartRecord(
    EmbyItem serverItem,
    OfflineMediaItem download,
    OfflineProgressRecord record, {
    required String? rememberedRoot,
    required Map<String, Future<Map<String, EmbyItem>>> groupStates,
  }) async {
    var root = serverItem;
    if (rememberedRoot != null &&
        rememberedRoot != serverItem.id &&
        api.knownMultipart(serverItem.id) == null) {
      try {
        root = await api.getItem(rememberedRoot);
      } on EmbyApiException catch (error) {
        if (error.isConnectionFailure ||
            (error.statusCode ?? 0) >= 500 ||
            error.statusCode == 429) {
          rethrow;
        }
        return null;
      }
    }
    final media = await api.findMultipartMedia(root, refresh: true);
    if (media.retryable) {
      throw const MultipartLookupUnavailable(retryable: true);
    }
    if (media.incomplete ||
        !media.isMultipart ||
        !media.parts.any((part) => part.id == record.itemId)) {
      return null;
    }
    final states = await groupStates.putIfAbsent(
      media.root.id,
      () => api.getOfflineSyncItems(media.parts.map((part) => part.id)),
    );
    if (!media.hasIndependentUserData(states)) return null;

    final physical = states[record.itemId]!;
    final sources = media.sourcesFor(physical);
    final selected = sources
        .filter(physical.mediaSources)
        .where((source) => source.id == download.mediaSourceId)
        .singleOrNull;
    final runtime = download.metadata.runTimeTicks ?? 0;
    final server = physical.userData;
    final remotePosition = server.isPlayed ? 0 : server.playbackPositionTicks;
    if (selected == null ||
        runtime <= 0 ||
        sources.durationOf(selected).inMicroseconds != runtime ~/ 10 ||
        record.positionTicks < 0 ||
        record.positionTicks > runtime ||
        remotePosition < 0 ||
        remotePosition > runtime) {
      return null;
    }

    final remoteDate = server.lastPlayedDate;
    final synced = record.copyWith(syncStatus: 'synced', clearRetryAfter: true);
    if (server.isPlayed == record.played &&
        (record.played || remotePosition == record.positionTicks)) {
      return synced;
    }
    if (server.isPlayed || remotePosition > 0 || remoteDate != null) {
      if (remoteDate == null || remoteDate.isAtSameMomentAs(record.updatedAt)) {
        return null;
      }
      if (remoteDate.isAfter(record.updatedAt)) {
        return synced.copyWith(
          positionTicks: remotePosition,
          played: server.isPlayed,
          updatedAt: remoteDate,
        );
      }
    }
    // Completing a downloaded first file cannot mark the logical title played.
    if (record.itemId == media.root.id &&
        (record.played || record.positionTicks >= runtime * .9)) {
      return null;
    }
    await _writeProgress(record, download);
    return synced;
  }

  Future<void> _writeProgress(
    OfflineProgressRecord record,
    OfflineMediaItem media,
  ) async {
    if (record.played) {
      await api.userData.setPlayed(record.itemId, played: true);
    } else if (record.positionTicks > 0) {
      await api.reportOfflineProgress(
        itemId: record.itemId,
        mediaSourceId: media.mediaSourceId,
        positionTicks: record.positionTicks,
      );
    }
  }

  Future<bool> _markFailedIfUnchanged(
    OfflineProgressRecord original,
    DateTime now,
  ) {
    return _saveIfUnchanged(
      original,
      original.copyWith(syncStatus: 'failed', retryAfter: now.add(retryDelay)),
    );
  }

  Future<bool> _saveIfUnchanged(
    OfflineProgressRecord expected,
    OfflineProgressRecord replacement,
  ) => _store.saveProgressIfUnchanged(expected, replacement);
}
