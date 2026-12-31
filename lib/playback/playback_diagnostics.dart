import 'playback_state.dart';
import 'subtitle_target.dart';
import '../core/strm_diagnostics.dart';
import 'source_input_failure.dart';
import 'dart:async';

import 'track_mapper.dart';

import '../core/diagnostic_log.dart';
import 'cache/native_playback_property_access.dart';
import 'cache/playback_cache_capabilities.dart';
import 'cache/playback_cache_coordinator.dart';
import 'cache/playback_cache_evidence.dart';
import 'cache/playback_cache_engine.dart';
import 'cache/playback_cache_option_bindings.dart';
import 'cache/playback_cache_policy.dart';
import 'cache/playback_cache_settings.dart';
import 'cache/playback_cache_storage.dart';
import 'playback_operation_coordinator.dart';
import 'playback_seek_statistics.dart';

enum PlaybackDiagnosticLevel { info, warning }

enum PlaybackDiagnosticEvent {
  cacheCapabilitiesResolved('playback_cache_capabilities_resolved'),
  cacheProfileSwitchStrategyResolved(
    'playback_cache_profile_switch_strategy_resolved',
  ),
  cacheSettingsLoaded('playback_cache_settings_loaded'),
  cacheProfileResolved('playback_cache_profile_resolved'),
  cacheDirectoryReady('playback_cache_directory_ready'),
  cacheDirectoryFailed('playback_cache_directory_failed'),
  cacheDiskEnabled('playback_cache_disk_enabled'),
  cacheMemoryFallback('playback_cache_memory_fallback'),
  cacheActualModeUnconfirmed('playback_cache_actual_mode_unconfirmed'),
  cacheMpvCreateFailed('playback_cache_mpv_create_failed'),
  cacheBudgetGuardReached('playback_cache_budget_guard_reached'),
  cacheLowSpace('playback_cache_low_space'),
  cacheMemoryPressure('playback_cache_memory_pressure'),
  cacheSessionCleaned('playback_cache_session_cleaned'),
  cacheStaleCleanup('playback_cache_stale_cleanup'),
  cacheSnapshotUnavailable('playback_cache_snapshot_unavailable'),
  cacheObservation('playback_cache_observation'),
  cacheSessionSummary('playback_cache_session_summary'),
  operationTimeout('playback_operation_timeout'),
  automaticOpenBudgetExhausted('playback_automatic_open_budget_exhausted'),
  seekRequested('playback_seek_requested'),
  seekCoalesced('playback_seek_coalesced'),
  seekExecuted('playback_seek_executed'),
  seekFailed('playback_seek_failed'),
  seekCancelled('playback_seek_cancelled'),
  seekRecoveryPending('playback_seek_recovery_pending'),
  seekRecoveryStarted('playback_seek_recovery_started'),
  seekRecoverySucceeded('playback_seek_recovery_succeeded'),
  seekRecoveryFailed('playback_seek_recovery_failed'),
  engineError('playback_engine_error'),
  engineErrorSuppressed('playback_engine_error_suppressed'),
  subtitleApplyRequested('playback_subtitle_apply_requested'),
  subtitleApplied('playback_subtitle_applied'),
  subtitleDelivery('playback_subtitle_delivery'),
  subtitleContentDetected('playback_subtitle_content_detected'),
  subtitleDisabled('playback_subtitle_disabled'),
  subtitleApplyFailed('playback_subtitle_apply_failed'),
  subtitleMappingFailed('playback_subtitle_mapping_failed'),
  subtitleApplyCancelled('playback_subtitle_apply_cancelled'),
  subtitleApplySkippedStale('playback_subtitle_apply_skipped_stale');

  const PlaybackDiagnosticEvent(this.code);

  final String code;
}

enum PlaybackOperationTimeoutKind {
  nativePropertyRead('native_property_read'),
  nativePropertyWrite('native_property_write'),
  engineOpen('engine_open'),
  seekCall('seek_call'),
  seekSettle('seek_settle'),
  engineStop('engine_stop'),
  engineDispose('engine_dispose'),
  subtitleTrackWait('subtitle_track_wait'),
  subtitleApplication('subtitle_application'),
  reporterStop('reporter_stop'),
  cacheSnapshotRead('cache_snapshot_read'),
  cacheMonitorStart('cache_monitor_start'),
  cacheCleanup('cache_cleanup');

  const PlaybackOperationTimeoutKind(this.code);

  final String code;
}

enum PlaybackRecoveryFingerprint {
  seekFailed('seek_failed'),
  partialFile('partial_file'),
  inputOutputError('input_output_error'),
  packetReadError('packet_read_error');

  const PlaybackRecoveryFingerprint(this.code);

  final String code;
}

enum PlaybackRecoveryDiagnosticEvent { pending, started, succeeded, failed }

typedef PlaybackDiagnosticWriter =
    void Function(
      PlaybackDiagnosticLevel level,
      String component,
      String message,
    );
typedef PlaybackDiagnosticClock = DateTime Function();

class PlaybackDiagnostics {
  PlaybackDiagnostics({
    PlaybackDiagnosticWriter? writer,
    this.trace,
    this.seekFlushInterval = const Duration(milliseconds: 250),
    this.timeoutRateLimit = const Duration(seconds: 2),
    PlaybackDiagnosticClock? clock,
  }) : _writer = writer ?? _writeToDiagnosticLog,
       _clock = clock ?? DateTime.now;

  final StrmTrace? trace;
  final Map<int, int> _subtitleAttempts = {};
  final PlaybackDiagnosticWriter _writer;
  final Duration seekFlushInterval;
  final Duration timeoutRateLimit;
  final PlaybackDiagnosticClock _clock;

  Timer? _seekFlushTimer;
  int _seekRequested = 0;
  int _seekCoalesced = 0;
  int _seekExecuted = 0;
  int _seekFailed = 0;
  int _seekCancelled = 0;
  int _sessionSeekRequested = 0;
  int _sessionSeekCoalesced = 0;
  int _sessionSeekExecuted = 0;
  int _sessionSeekFailed = 0;
  int _sessionSeekCancelled = 0;
  final Map<PlaybackOperationTimeoutKind, DateTime> _timeoutLastWritten = {};

  void cacheCapabilitiesResolved(PlaybackCacheEngineCapabilities capabilities) {
    final manifest = capabilities.bindings.toSafeDiagnosticManifest();
    _emit(PlaybackDiagnosticEvent.cacheCapabilitiesResolved, [
      'mpvVersionFingerprint=${_safeToken(capabilities.mpvVersionFingerprint)}',
      'platform=${_platform(capabilities.platform)}',
      'cacheDirectoryVariant=${manifest['cacheDirectoryVariant']}',
      'cacheDirectoryModernStatus=${manifest['cacheDirectoryModernStatus']}',
      'cacheDirectoryLegacyStatus=${manifest['cacheDirectoryLegacyStatus']}',
      'cacheUnlinkVariant=${manifest['cacheUnlinkVariant']}',
      'cacheUnlinkModernStatus=${manifest['cacheUnlinkModernStatus']}',
      'cacheUnlinkLegacyStatus=${manifest['cacheUnlinkLegacyStatus']}',
      'diskCache=${capabilities.supportsDiskCache}',
      'cacheDirectory=${capabilities.supportsCacheDirectory}',
      'immediateUnlink=${capabilities.supportsImmediateUnlink}',
      'nativeCacheState=${capabilities.supportsNativeCacheState}',
      'seekableRanges=${capabilities.supportsSeekableRanges}',
      'fileCacheBytes=${capabilities.supportsFileCacheBytes}',
      'rawInputRate=${capabilities.supportsRawInputRate}',
      'streamBufferSize=${capabilities.supportsStreamBufferSize}',
      'diskGatePassed=${capabilities.diskGatePassed}',
    ]);
    _emit(PlaybackDiagnosticEvent.cacheProfileSwitchStrategyResolved, [
      'strategy=${capabilities.profileSwitchStrategy.name}',
    ]);
  }

  void cacheSettingsLoaded(PlaybackCacheMode mode) {
    _emit(PlaybackDiagnosticEvent.cacheSettingsLoaded, ['mode=${mode.name}']);
  }

  void cacheDirectoryResult(PlaybackCacheStorageSnapshot snapshot) {
    if (snapshot.isAvailable) {
      _emit(PlaybackDiagnosticEvent.cacheDirectoryReady, const [
        'cacheDirectoryReady=true',
      ]);
      return;
    }
    _emit(
      PlaybackDiagnosticEvent.cacheDirectoryFailed,
      ['cacheDirectoryReady=false', 'reason=${snapshot.failureReason.name}'],
      level: PlaybackDiagnosticLevel.warning,
    );
  }

  void cacheProfileResolved(ResolvedPlaybackCacheProfile profile) {
    _emit(PlaybackDiagnosticEvent.cacheProfileResolved, [
      'mode=${profile.runtimeMode.name}',
      'forwardTarget=${_durationBucket(profile.forwardTarget)}',
      'backTarget=${_durationBucket(profile.backwardTarget)}',
      'sessionTarget=${_bytesBucket(profile.sessionTargetBytes)}',
      'fallbackReason=${profile.fallbackReason.name}',
      'readAheadStrategy=${profile.readAheadStrategy.name}',
      'budgetPolicy=${profile.budgetPolicy.name}',
      'sizeConfidence=${profile.sizeConfidence.name}',
      'fullReadAheadEligible=${profile.readAheadStrategy == PlaybackCacheReadAheadStrategy.mediaEnd}',
      'fullReadAheadReachedEnd=unavailable',
    ]);
  }

  void cacheApplyResult(PlaybackCacheApplyResult result) {
    switch (result.actualMode) {
      case PlaybackCacheRuntimeMode.disk:
        _emit(PlaybackDiagnosticEvent.cacheDiskEnabled, [
          'mode=${result.actualMode.name}',
        ]);
      case PlaybackCacheRuntimeMode.memoryFallback:
        _emit(
          PlaybackDiagnosticEvent.cacheMemoryFallback,
          [
            'mode=${result.actualMode.name}',
            'fallbackReason=${result.fallbackReason.name}',
          ],
          level: PlaybackDiagnosticLevel.warning,
        );
      case PlaybackCacheRuntimeMode.unconfirmed:
        _emit(
          PlaybackDiagnosticEvent.cacheActualModeUnconfirmed,
          [
            'mode=${result.actualMode.name}',
            'fallbackReason=${result.fallbackReason.name}',
          ],
          level: PlaybackDiagnosticLevel.warning,
        );
      case PlaybackCacheRuntimeMode.disabled:
      case PlaybackCacheRuntimeMode.memory:
        break;
    }
  }

  void cacheMpvCreateFailed() {
    _emit(
      PlaybackDiagnosticEvent.cacheMpvCreateFailed,
      const ['observed=true'],
      level: PlaybackDiagnosticLevel.warning,
    );
  }

  void cacheSafetyTriggered(
    PlaybackCacheSafetyReason reason, {
    SubtitleSelectionStatus? subtitleStatus,
    SubtitleSelectionSource? subtitleSource,
    int? subtitleRevision,
    int? inputEpoch,
  }) {
    final event = switch (reason) {
      PlaybackCacheSafetyReason.budget =>
        PlaybackDiagnosticEvent.cacheBudgetGuardReached,
      PlaybackCacheSafetyReason.lowSpace =>
        PlaybackDiagnosticEvent.cacheLowSpace,
      PlaybackCacheSafetyReason.memoryPressure =>
        PlaybackDiagnosticEvent.cacheMemoryPressure,
    };
    _emit(event, [
      'reason=${reason.name}',
      if (subtitleStatus != null) 'subtitleStatus=${subtitleStatus.name}',
      if (subtitleSource != null) 'subtitleSource=${subtitleSource.name}',
      if (subtitleRevision != null) 'subtitleRevision=$subtitleRevision',
      if (inputEpoch != null) 'inputEpoch=$inputEpoch',
    ], level: PlaybackDiagnosticLevel.warning);
  }

  void engineErrorSuppressedForCacheSafety() {
    _emit(
      PlaybackDiagnosticEvent.engineErrorSuppressed,
      const ['context=cache_safety_reopen'],
      level: PlaybackDiagnosticLevel.warning,
    );
  }

  void cacheSessionCleaned() {
    _emit(PlaybackDiagnosticEvent.cacheSessionCleaned, const [
      'cacheDirectoryReady=false',
    ]);
  }

  void cacheStaleCleanup() {
    _emit(PlaybackDiagnosticEvent.cacheStaleCleanup, const ['completed=true']);
  }

  void cacheSnapshotUnavailable() {
    _emit(
      PlaybackDiagnosticEvent.cacheSnapshotUnavailable,
      const ['snapshotAvailable=false'],
      level: PlaybackDiagnosticLevel.warning,
    );
  }

  void cacheObservation(PlaybackCacheEvidenceObservation observation) {
    _emit(
      PlaybackDiagnosticEvent.cacheObservation,
      _cacheObservationFields(observation),
    );
  }

  void cacheSessionSummary(PlaybackCacheEvidenceSummary summary) {
    _emit(PlaybackDiagnosticEvent.cacheSessionSummary, [
      'eventSchemaVersion=1',
      'settingsMode=${summary.settingsMode.name}',
      'requestedMode=${playbackCacheRequestedModeName(summary.requestedMode)}',
      'finalConfirmedMode=${playbackCacheConfirmedModeName(summary.finalConfirmedMode)}',
      'cacheEvidence=${summary.cacheEvidence.name}',
      'telemetryStatusEver=${summary.telemetryStatusEver.name}',
      'cacheCreateFailedObserved=${summary.cacheCreateFailedObserved}',
      'cacheSnapshotUnavailableObserved=${summary.cacheSnapshotUnavailableObserved}',
      'observedNonZeroFileCache=${summary.observedNonzeroBytes}',
      'peakFileCacheBytes=${_bytesBucket(summary.peakBytes)}',
      'maxActualForward=${_durationBucket(summary.maxActualForward)}',
      'maxActualBackward=${_durationBucket(summary.maxActualBackward)}',
      'safetyReopenReason=${summary.safetyReopenReason.name}',
      'runtimeRecovery=${summary.runtimeRecovery.name}',
      'cleanupResult=${_cleanupResultName(summary.cleanupResult)}',
      'cleanupAttemptCountBucket=${_cleanupAttemptBucket(summary.cleanupAttemptCount)}',
      'seekRequestedCount=${summary.seekRequested}',
      'seekExecutedCount=${summary.seekExecuted}',
      'seekSupersededCount=${summary.seekSuperseded}',
      'seekFailedCount=${summary.seekFailed}',
      'seekCancelledCount=${summary.seekCancelled}',
      'optionalTuningDegraded=${summary.optionalTuningDegraded}',
      'optionalTuningUnavailable=${_optionalTuningName(summary.optionalTuningUnavailable)}',
      'testOverrideUsed=${summary.testOverrideUsed}',
      'readAheadStrategy=${summary.readAheadStrategy?.name ?? 'unavailable'}',
      'budgetPolicy=${summary.budgetPolicy?.name ?? 'unavailable'}',
      'sizeConfidence=${summary.sizeConfidence?.name ?? 'unavailable'}',
      'fullReadAheadEligible=${summary.fullReadAheadEligible?.toString() ?? 'unavailable'}',
      'fullReadAheadReachedEnd=${summary.fullReadAheadReachedEnd?.toString() ?? 'unavailable'}',
    ]);
  }

  void operationTimeout(PlaybackOperationTimeoutKind kind) {
    final now = _clock();
    final lastWritten = _timeoutLastWritten[kind];
    if (lastWritten != null && now.difference(lastWritten) < timeoutRateLimit) {
      return;
    }
    _timeoutLastWritten[kind] = now;
    _emit(
      PlaybackDiagnosticEvent.operationTimeout,
      ['kind=${kind.code}'],
      level: PlaybackDiagnosticLevel.warning,
    );
  }

  void nativeOperationTimeout(NativePlaybackOperationKind operation) {
    operationTimeout(switch (operation) {
      NativePlaybackOperationKind.propertyRead =>
        PlaybackOperationTimeoutKind.nativePropertyRead,
      NativePlaybackOperationKind.propertyWrite =>
        PlaybackOperationTimeoutKind.nativePropertyWrite,
    });
  }

  void automaticOpenBudgetExhausted({
    required AutomaticPlaybackOpenReason reason,
    required int automaticOpenCount,
  }) {
    _emit(
      PlaybackDiagnosticEvent.automaticOpenBudgetExhausted,
      [
        'reason=${reason.name}',
        'automaticOpenCount=${_openCountBucket(automaticOpenCount)}',
      ],
      level: PlaybackDiagnosticLevel.warning,
    );
  }

  void seekRequested() {
    _seekRequested++;
    _sessionSeekRequested++;
    _scheduleSeekFlush();
  }

  void seekCompleted(SeekResult result) {
    switch (result.disposition) {
      case SeekDisposition.executed:
        _seekExecuted++;
        _sessionSeekExecuted++;
      case SeekDisposition.superseded:
        _seekCoalesced++;
        _sessionSeekCoalesced++;
      case SeekDisposition.cancelled:
        _seekCancelled++;
        _sessionSeekCancelled++;
      case SeekDisposition.failed:
        _seekFailed++;
        _sessionSeekFailed++;
        switch (result.failureKind) {
          case SeekFailureKind.callTimeout:
            operationTimeout(PlaybackOperationTimeoutKind.seekCall);
          case SeekFailureKind.settleTimeout:
            operationTimeout(PlaybackOperationTimeoutKind.seekSettle);
          case SeekFailureKind.engineError:
          case SeekFailureKind.higherPriorityOperation:
          case SeekFailureKind.staleSession:
          case null:
            break;
        }
    }
    _scheduleSeekFlush();
  }

  void seekRecovery(
    PlaybackRecoveryDiagnosticEvent recoveryEvent, {
    PlaybackRecoveryFingerprint? fingerprint,
  }) {
    final event = switch (recoveryEvent) {
      PlaybackRecoveryDiagnosticEvent.pending =>
        PlaybackDiagnosticEvent.seekRecoveryPending,
      PlaybackRecoveryDiagnosticEvent.started =>
        PlaybackDiagnosticEvent.seekRecoveryStarted,
      PlaybackRecoveryDiagnosticEvent.succeeded =>
        PlaybackDiagnosticEvent.seekRecoverySucceeded,
      PlaybackRecoveryDiagnosticEvent.failed =>
        PlaybackDiagnosticEvent.seekRecoveryFailed,
    };
    _emit(
      event,
      [if (fingerprint != null) 'fingerprint=${fingerprint.code}'],
      level: recoveryEvent == PlaybackRecoveryDiagnosticEvent.succeeded
          ? PlaybackDiagnosticLevel.info
          : PlaybackDiagnosticLevel.warning,
    );
  }

  /// A fixed error classification belongs to the playback trace; native text,
  /// URLs, paths and codec names are never copied into this event.
  void engineError({
    required String fingerprint,
    required int generation,
    required bool duringOpen,
  }) {
    const allowed = {
      'seek_failed',
      'partial_file',
      'input_output_error',
      'packet_read_error',
      'http-inflate',
      'log-overflow',
      'dns-resolution',
      'http-open',
      'open_failed',
      'file_missing',
      'permission_denied',
      'invalid_media',
      'decoder_missing',
      'decoder_failed',
      'audio_output_failed',
      'video_output_failed',
      'out_of_memory',
      'io_error',
      'other',
    };
    final opening =
        duringOpen ||
        fingerprint == 'open_failed' ||
        fingerprint == 'http-open';
    _emit(PlaybackDiagnosticEvent.engineError, [
      'fingerprint=${allowed.contains(fingerprint) ? fingerprint : 'other'}',
      'generation=${generation.clamp(0, 999999)}',
      'stage=${opening ? 'native_open' : 'native_read'}',
      'outcome=failed',
    ], level: PlaybackDiagnosticLevel.warning);
  }

  void subtitleApplyRequested({
    required String selectionSource,
    required String subtitleKind,
    required int? streamIndex,
    required int generation,
  }) {
    if (_subtitleAttempts.length > 64) {
      _subtitleAttempts.remove(_subtitleAttempts.keys.first);
    }
    _subtitleAttempts[generation] = trace?.currentAttempt ?? 0;
    _emit(PlaybackDiagnosticEvent.subtitleApplyRequested, [
      'selectionSource=$selectionSource',
      'subtitleKind=$subtitleKind',
      'streamIndex=${streamIndex ?? 'none'}',
      'generation=$generation',
    ]);
  }

  void subtitleApplied({
    required String selectionSource,
    required String subtitleKind,
    required int? streamIndex,
    required int generation,
    String? nativeCodec,
    String? nativeId,
  }) {
    _emit(PlaybackDiagnosticEvent.subtitleApplied, [
      'selectionSource=$selectionSource',
      'subtitleKind=$subtitleKind',
      'streamIndex=${streamIndex ?? 'none'}',
      'generation=$generation',
      if (nativeCodec != null) 'nativeFormat=${_nativeCodec(nativeCodec).name}',
      if (nativeId != null)
        'nativeId=${RegExp(r'^(?:0|[1-9][0-9]{0,3}|auto|no)$').hasMatch(nativeId) ? nativeId : 'unavailable'}',
    ]);
  }

  // Keep the same closed codec vocabulary used by track mapping evidence.
  static TrackCodecLabel _nativeCodec(String value) =>
      switch (value.trim().toLowerCase()) {
        'ass' => TrackCodecLabel.ass,
        'ssa' => TrackCodecLabel.ssa,
        'srt' => TrackCodecLabel.srt,
        'subrip' => TrackCodecLabel.subrip,
        'pgs' => TrackCodecLabel.pgs,
        'hdmv_pgs_subtitle' => TrackCodecLabel.hdmvPgsSubtitle,
        'dvd_subtitle' => TrackCodecLabel.dvdSubtitle,
        'vtt' || 'webvtt' => TrackCodecLabel.webvtt,
        'mov_text' => TrackCodecLabel.movText,
        'text' => TrackCodecLabel.text,
        _ => TrackCodecLabel.other,
      };

  void subtitleDeliveryResolved(
    PlaybackTrack track,
    SubtitleDelivery delivery,
  ) {
    _emit(PlaybackDiagnosticEvent.subtitleDelivery, [
      'delivery=${delivery.name}',
      'streamIndex=${track.index}',
      'format=${track.safeFormat.name}',
      'urlPresent=${track.deliveryUrl?.isNotEmpty == true}',
    ]);
  }

  void subtitleContentDetected({
    required String format,
    required int streamIndex,
    required int generation,
  }) {
    final safeFormat = const {'ass', 'srt', 'vtt'}.contains(format)
        ? format
        : 'unknown';
    _emit(PlaybackDiagnosticEvent.subtitleContentDetected, [
      'format=$safeFormat',
      'streamIndex=$streamIndex',
      'generation=$generation',
    ]);
  }

  void subtitleDisabled({required int generation}) {
    _emit(PlaybackDiagnosticEvent.subtitleDisabled, ['generation=$generation']);
  }

  void subtitleApplyFailed({
    required String selectionSource,
    required String subtitleKind,
    required int? streamIndex,
    required int generation,
    required Object error,
  }) {
    if (error is SourceInputException && trace != null) {
      SourceInputFailure(
        error: error,
        trace: trace!,
        openAttempt: _subtitleAttempts[generation] ?? 0,
        request: 0,
        stale: false,
      ).record();
    }
    _emit(
      PlaybackDiagnosticEvent.subtitleApplyFailed,
      [
        'selectionSource=$selectionSource',
        'subtitleKind=$subtitleKind',
        'streamIndex=${streamIndex ?? 'none'}',
        'generation=$generation',
        'errorType=${error.runtimeType}',
        if (error is SubtitleSelectionFailure) 'reason=${error.reason.name}',
      ],
      level: PlaybackDiagnosticLevel.warning,
    );
  }

  void subtitleMappingFailed({
    required String selectionSource,
    required String subtitleKind,
    required int streamIndex,
    required int generation,
    required TrackMappingResult result,
    required TrackSourceEvidence source,
    bool usesDeliveredFormat = false,
  }) {
    _emit(
      PlaybackDiagnosticEvent.subtitleMappingFailed,
      [
        'selectionSource=$selectionSource',
        'subtitleKind=$subtitleKind',
        'streamIndex=$streamIndex',
        'generation=$generation',
        'mappingResult=${result.status.name}',
        'mappingReason=${result.reason.name}',
        'realTrackCount=${result.realTrackCount.clamp(0, 9999)}',
        'candidateCount=${result.candidateCount.clamp(0, 9999)}',
        'serverFields=${_trackFields(result.serverFields)}',
        'engineFields=${_trackFields(result.engineFields)}',
        'conflictFields=${_trackFields(result.conflictFields)}',
        'conflictFieldsScope=allTracksUnion',
        'comparisonBasis=normalizedRawMetadata',
        'trackComparisonSides=server,native',
        'trackIdentity=realTrackOrdinal',
        'displayTitleRole=labelOnly',
        'serverCodec=${result.serverCodec.name}',
        'codecBasis=${usesDeliveredFormat ? 'deliveryFormat' : 'sourceCodec'}',
        'codecEvidenceOrder=nativeName,serverFamily,nativeFamily,context',
        'trackEvidenceCount=${result.trackEvidence.length.clamp(0, 16)}',
        'trackEvidenceOmitted=${(result.trackEvidence.length - 16).clamp(0, 9999)}',
        for (
          var index = 0;
          index < result.trackEvidence.length && index < 16;
          index++
        )
          'track$index=${result.trackEvidence[index].eligible ? 'eligible' : 'rejected'}:${_trackComparisons(result.trackEvidence[index].fields)}'
              ' track${index}Codec=${_trackCodecEvidence(result.trackEvidence[index])}',
        'planTransport=${source.transport.name}',
        'planInput=${source.input.name}',
        'selectedSourceLookup=${source.sourceLookup.name}',
        'selectedSourceStreamLookup=${source.streamLookup.name}',
        'planSourceFields=${_trackComparisons(source.planSourceFields)}',
        'planSourceComparisonSides=plan,selectedSource',
        'planSourceEvidence=metadataSelfConsistencyOnly',
        'nativeSourceIdentity=unverified',
      ],
      level: PlaybackDiagnosticLevel.warning,
    );
  }

  static String _trackCodecEvidence(TrackCandidateEvidence evidence) =>
      '${evidence.nativeCodec.name},${evidence.serverCodecFamily.name},'
      '${evidence.nativeCodecFamily.name},${evidence.codecContext.name}';

  static String _trackFields(Set<TrackMetadataField> fields) => fields.isEmpty
      ? 'none'
      : TrackMetadataField.values
            .where(fields.contains)
            .map((field) => field.name)
            .join(',');

  static String _trackComparisons(
    Map<TrackMetadataField, TrackFieldComparison> fields,
  ) => TrackMetadataField.values
      .where(fields.containsKey)
      .map((field) => '${field.name}.${fields[field]!.name}')
      .join(',');

  void subtitleApplyCancelled({required int generation}) {
    _emit(PlaybackDiagnosticEvent.subtitleApplyCancelled, [
      'generation=$generation',
    ]);
  }

  void subtitleApplySkippedStale({required int generation}) {
    _emit(PlaybackDiagnosticEvent.subtitleApplySkippedStale, [
      'generation=$generation',
    ]);
  }

  PlaybackSeekStatisticsSnapshot snapshotSeekStatistics() =>
      PlaybackSeekStatisticsSnapshot(
        requested: _sessionSeekRequested,
        executed: _sessionSeekExecuted,
        superseded: _sessionSeekCoalesced,
        failed: _sessionSeekFailed,
        cancelled: _sessionSeekCancelled,
      );

  void flushSeekSummary({PlaybackSeekStatisticsSnapshot? snapshot}) {
    _seekFlushTimer?.cancel();
    _seekFlushTimer = null;
    final counts =
        snapshot ??
        PlaybackSeekStatisticsSnapshot(
          requested: _seekRequested,
          executed: _seekExecuted,
          superseded: _seekCoalesced,
          failed: _seekFailed,
          cancelled: _seekCancelled,
        );
    _emitSeekCount(PlaybackDiagnosticEvent.seekRequested, counts.requested);
    _emitSeekCount(PlaybackDiagnosticEvent.seekCoalesced, counts.superseded);
    _emitSeekCount(PlaybackDiagnosticEvent.seekExecuted, counts.executed);
    _emitSeekCount(PlaybackDiagnosticEvent.seekFailed, counts.failed);
    _emitSeekCount(PlaybackDiagnosticEvent.seekCancelled, counts.cancelled);
    _seekRequested = 0;
    _seekCoalesced = 0;
    _seekExecuted = 0;
    _seekFailed = 0;
    _seekCancelled = 0;
    if (snapshot != null) {
      _sessionSeekRequested = 0;
      _sessionSeekCoalesced = 0;
      _sessionSeekExecuted = 0;
      _sessionSeekFailed = 0;
      _sessionSeekCancelled = 0;
    }
  }

  void _scheduleSeekFlush() {
    _seekFlushTimer ??= Timer(seekFlushInterval, flushSeekSummary);
  }

  void _emitSeekCount(PlaybackDiagnosticEvent event, int count) {
    if (count == 0) return;
    _emit(event, ['count=${count.clamp(1, 9999)}']);
  }

  void _emit(
    PlaybackDiagnosticEvent event,
    List<String> fields, {
    PlaybackDiagnosticLevel level = PlaybackDiagnosticLevel.info,
  }) {
    if (const {
      PlaybackDiagnosticEvent.subtitleApplyRequested,
      PlaybackDiagnosticEvent.subtitleApplied,
      PlaybackDiagnosticEvent.subtitleDisabled,
      PlaybackDiagnosticEvent.subtitleApplyFailed,
      PlaybackDiagnosticEvent.subtitleMappingFailed,
      PlaybackDiagnosticEvent.subtitleApplyCancelled,
      PlaybackDiagnosticEvent.subtitleApplySkippedStale,
    }.contains(event)) {
      final generationField = fields
          .where((f) => f.startsWith('generation='))
          .firstOrNull;
      final generation = int.tryParse(generationField?.split('=').last ?? '');
      trace?.emit('strm_subtitle', {
        'stage': 'subtitle_apply',
        'task': generation,
        'openAttempt': _subtitleAttempts[generation],
        'outcome': switch (event) {
          PlaybackDiagnosticEvent.subtitleApplyRequested => 'queued',
          PlaybackDiagnosticEvent.subtitleApplied ||
          PlaybackDiagnosticEvent.subtitleDisabled => 'confirmed',
          PlaybackDiagnosticEvent.subtitleApplyCancelled => 'cancelled',
          PlaybackDiagnosticEvent.subtitleApplySkippedStale => 'stale',
          _ => 'failed',
        },
      });
    }
    final suffix = fields.isEmpty ? '' : ' ${fields.join(' ')}';
    final association = trace == null ? '' : ' trace=${trace!.id}';
    _writer(level, 'playback', 'event=${event.code}$association$suffix');
  }

  static void _writeToDiagnosticLog(
    PlaybackDiagnosticLevel level,
    String component,
    String message,
  ) {
    switch (level) {
      case PlaybackDiagnosticLevel.info:
        DiagnosticLog.instance.info(component, message);
      case PlaybackDiagnosticLevel.warning:
        DiagnosticLog.instance.warning(component, message);
    }
  }

  static String _safeToken(String value) {
    if (value.length > 63) return 'unavailable';
    return RegExp(
          r'^(?:mpv-[0-9]+(?:\.[0-9]+){1,3}(?:[-+][A-Za-z0-9._-]+)?|unavailable)$',
          caseSensitive: false,
        ).hasMatch(value)
        ? value
        : 'unavailable';
  }

  static String _platform(String value) => switch (value.toLowerCase()) {
    'ipados' || 'ios' || 'darwin' => 'iPadOS',
    'android' => 'Android',
    _ => 'unsupported',
  };

  static String _durationBucket(Duration? value) => switch (value?.inSeconds) {
    null => 'unavailable',
    <= 0 => 'zero',
    <= 30 => 'lte30s',
    <= 60 => 'lte60s',
    <= 120 => 'lte120s',
    <= 180 => 'lte180s',
    <= 300 => 'lte300s',
    _ => 'gt300s',
  };

  static String _bytesBucket(int? value) => switch (value) {
    null => 'unavailable',
    <= 0 => 'zero',
    <= 16 * 1024 * 1024 => 'lte16MiB',
    <= 64 * 1024 * 1024 => 'lte64MiB',
    <= 256 * 1024 * 1024 => 'lte256MiB',
    <= 512 * 1024 * 1024 => 'lte512MiB',
    <= 1024 * 1024 * 1024 => 'lte1GiB',
    _ => 'gt1GiB',
  };

  static String _openCountBucket(int count) => switch (count) {
    <= 0 => '0',
    <= 2 => '1_2',
    <= 4 => '3_4',
    <= PlaybackItemSession.maximumAutomaticOpenCount => '5_6',
    _ => 'exhausted',
  };

  static List<String> _cacheObservationFields(
    PlaybackCacheEvidenceObservation observation,
  ) => [
    'eventSchemaVersion=1',
    'settingsMode=${observation.settingsMode.name}',
    'requestedMode=${playbackCacheRequestedModeName(observation.requestedMode)}',
    'confirmedMode=${playbackCacheConfirmedModeName(observation.confirmedMode)}',
    'cacheEvidence=${observation.cacheEvidence.name}',
    'telemetryStatus=${observation.telemetryStatus?.name ?? 'fieldTemporarilyAbsent'}',
    'cacheOnDisk=${observation.cacheOnDisk?.toString() ?? 'unknown'}',
    'fileCacheBytes=${_bytesBucket(observation.fileCacheBytes)}',
    'actualForward=${_durationBucket(observation.actualForward)}',
    'actualBackward=${_durationBucket(observation.actualBackward)}',
    'fallbackReason=${observation.fallbackReason?.name ?? 'none'}',
    'readAheadStrategy=${observation.readAheadStrategy?.name ?? 'unavailable'}',
    'budgetPolicy=${observation.budgetPolicy?.name ?? 'unavailable'}',
    'sizeConfidence=${observation.sizeConfidence?.name ?? 'unavailable'}',
    'fullReadAheadEligible=${observation.fullReadAheadEligible?.toString() ?? 'unavailable'}',
    'fullReadAheadReachedEnd=${observation.fullReadAheadReachedEnd?.toString() ?? 'unavailable'}',
    'optionalTuningDegraded=${observation.optionalTuningDegraded}',
    'optionalTuningUnavailable=${_optionalTuningName(observation.optionalTuningUnavailable)}',
    'testOverrideActive=${observation.testOverrideActive}',
  ];

  static String _optionalTuningName(Set<PlaybackCacheLogicalOption> values) {
    final names = <String>{};
    var hasUnrepresentableOption = false;
    for (final value in values) {
      switch (value) {
        case PlaybackCacheLogicalOption.streamBufferSize:
          names.add('streamBufferSize');
        case PlaybackCacheLogicalOption.cachePause:
          names.add('cachePause');
        case PlaybackCacheLogicalOption.cachePauseWait:
          names.add('cachePauseWait');
        case PlaybackCacheLogicalOption.donateBuffer:
        case PlaybackCacheLogicalOption.seekableCache:
          hasUnrepresentableOption = true;
        case PlaybackCacheLogicalOption.cache:
        case PlaybackCacheLogicalOption.cacheOnDisk:
        case PlaybackCacheLogicalOption.cacheDirectory:
        case PlaybackCacheLogicalOption.cacheUnlinkFiles:
        case PlaybackCacheLogicalOption.cacheSeconds:
        case PlaybackCacheLogicalOption.forwardMetadataBytes:
        case PlaybackCacheLogicalOption.backwardMetadataBytes:
          break;
      }
    }
    if (hasUnrepresentableOption) return 'multiple';
    if (names.isEmpty) return 'none';
    if (names.length > 1) return 'multiple';
    return names.single;
  }

  static String _cleanupAttemptBucket(int count) => switch (count) {
    <= 0 => 'zero',
    1 => 'one',
    2 => 'two',
    _ => 'threeOrMore',
  };

  static String _cleanupResultName(PlaybackCacheCleanupResult? value) =>
      switch (value) {
        null || PlaybackCacheCleanupResult.notApplicable => 'notApplicable',
        PlaybackCacheCleanupResult.succeeded => 'success',
        PlaybackCacheCleanupResult.failed => 'failed',
        PlaybackCacheCleanupResult.timedOut => 'timeout',
      };
}
