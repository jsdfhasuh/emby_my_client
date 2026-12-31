import 'subtitle_target.dart';
import 'subtitle_problem.dart';
import 'subtitle_preference_binding.dart';
import '../core/strm_diagnostics.dart';
import 'source_input_failure.dart';
import 'strm_direct_play_policy.dart';
import 'dart:async';
import 'dart:io';
import 'subtitle_presentation.dart';

import 'package:flutter/foundation.dart';

import '../core/diagnostic_log.dart';
import '../models/emby_models.dart';
import 'cache/playback_cache_capabilities.dart';
import 'cache/playback_cache_coordinator.dart';
import 'cache/playback_cache_evidence.dart';
import 'cache/playback_cache_engine.dart';
import 'cache/playback_cache_policy.dart';
import 'cache/playback_cache_settings.dart';
import 'cache/playback_cache_storage.dart';
import 'cache/playback_cache_telemetry.dart';
import 'emby_stream_resolver.dart';
import 'external_subtitle_loader.dart';
import 'playback_diagnostics.dart';
import 'playback_diagnostics_test_overrides.dart';
import 'playback_engine.dart';
import 'native_failure_evidence.dart';
import 'playback_resource_request.dart';
import 'playback_operation_coordinator.dart';
import 'playback_recovery_policy.dart';
import 'playback_session_reporter.dart';
import 'playback_seek_statistics.dart';
import 'playback_state.dart';
import 'track_mapper.dart';
import 'subtitle_application_queue.dart';

typedef PlaybackEngineRecreator =
    Future<PlaybackEngine> Function(PlaybackItemSession session);
typedef PlaybackClock = DateTime Function();
typedef PlaybackEngineDisposalUnconfirmed = void Function();

class PlaybackController extends ChangeNotifier {
  PlaybackController({
    required this.item,
    required PlaybackEngine engine,
    required this.resolver,
    required this.reporter,
    required this.playbackHeaders,
    this.subtitleLoader,
    StrmTrace? trace,
    this.engineRecreator,
    PlaybackItemSession? session,
    this.cacheSettings = const PlaybackCacheSettings(),
    this.testOverrides,
    PlaybackCacheStorage? cacheStorage,
    PlaybackDiagnostics? diagnostics,
    int maxStreamingBitrate = 120000000,
    this.readyTimeout = const Duration(seconds: 18),
    this.sourceReadyIdleTimeout = const Duration(seconds: 30),
    this.sourceReadyTimeout = const Duration(seconds: 120),
    this.openTimeout = const Duration(seconds: 18),
    this.sourceOpenTimeout = const Duration(seconds: 120),
    this.resumeVerificationTimeout = const Duration(seconds: 2),
    this.seekCallTimeout = const Duration(seconds: 8),
    this.playPauseTimeout = const Duration(seconds: 3),
    this.propertyWriteTimeout = const Duration(seconds: 2),
    this.lifecycleQuiesceTimeout = const Duration(seconds: 2),
    this.retirementQuiesceTimeout = const Duration(seconds: 3),
    this.shutdownBarrierTimeout = const Duration(seconds: 5),
    this.stopTimeout = const Duration(seconds: 5),
    this.disposeTimeout = const Duration(seconds: 5),
    this.reporterTimeout = const Duration(seconds: 3),
    this.cacheCleanupTimeout = const Duration(seconds: 3),
    this.progressInterval = const Duration(seconds: 10),
    this.trackWaitTimeout = const Duration(seconds: 2),
    this.lateSubtitleTrackWaitTimeout = const Duration(seconds: 8),
    this.cacheStatePollInterval = const Duration(seconds: 1),
    this.cacheSpacePollInterval = const Duration(seconds: 10),
    this.recoveryPolicy = const PlaybackRecoveryPolicy(),
    this.onEngineDisposalUnconfirmed,
    PlaybackClock? clock,
  }) : assert(trackWaitTimeout > Duration.zero),
       assert(lateSubtitleTrackWaitTimeout > Duration.zero),
       _engine = engine,
       session = session ?? PlaybackItemSession.create(),
       cacheStorage = cacheStorage ?? PlatformPlaybackCacheStorage(),
       trace = trace ?? diagnostics?.trace ?? StrmTrace(),
       _clock = clock ?? DateTime.now,
       _maxStreamingBitrate = maxStreamingBitrate {
    _diagnostics = diagnostics ?? PlaybackDiagnostics(trace: this.trace);
    if (trace == null && diagnostics?.trace == null) {
      this.trace?.emit('strm_entry', {
        'entry': 'unavailable',
        'outcome': 'started',
      });
    }
    _testSeekFailurePending =
        testOverrides?.injectApprovedSeekFailureAfterNextExecutedSeek ?? false;
    _testCacheFailureObservationPending =
        testOverrides?.forceCacheCreateFailureObservation ?? false;
    _createOperationCoordinator();
  }

  final StrmTrace? trace;
  final Set<SourceInputFailure> _handledSourceFailures = {};
  SourceInputFailure? _lastSourceFailure;
  final EmbyItem item;
  PlaybackEngine _engine;
  final PlaybackStreamResolver resolver;
  final PlaybackReporter reporter;
  final Map<String, String> playbackHeaders;
  final ExternalSubtitleLoader? subtitleLoader;
  final PlaybackEngineRecreator? engineRecreator;
  final PlaybackItemSession session;
  final PlaybackCacheSettings cacheSettings;
  final PlaybackDiagnosticsTestOverrides? testOverrides;
  final PlaybackCacheStorage cacheStorage;
  late final PlaybackDiagnostics _diagnostics;
  final Duration readyTimeout;
  final Duration sourceReadyIdleTimeout;
  final Duration sourceReadyTimeout;
  final Duration openTimeout;
  final Duration sourceOpenTimeout;
  final Duration resumeVerificationTimeout;
  final Duration seekCallTimeout;
  final Duration playPauseTimeout;
  final Duration propertyWriteTimeout;
  final Duration lifecycleQuiesceTimeout;
  final Duration retirementQuiesceTimeout;
  final Duration shutdownBarrierTimeout;
  final Duration stopTimeout;
  final Duration disposeTimeout;
  final Duration reporterTimeout;
  final Duration cacheCleanupTimeout;
  final Duration progressInterval;
  final Duration trackWaitTimeout;
  final Duration lateSubtitleTrackWaitTimeout;
  final Duration cacheStatePollInterval;
  final Duration cacheSpacePollInterval;
  final PlaybackRecoveryPolicy recoveryPolicy;
  final PlaybackEngineDisposalUnconfirmed? onEngineDisposalUnconfirmed;
  final PlaybackClock _clock;
  final TrackMapper _trackMapper = const TrackMapper();
  final _subtitleQueues = Expando<SubtitleApplicationQueue>();

  final List<StreamSubscription<dynamic>> _subscriptions = [];
  late PlaybackOperationCoordinator _operationCoordinator;
  PlaybackState _state = const PlaybackState();
  Completer<void>? _readyCompleter;
  Timer? _progressTimer;
  Future<void>? _shutdownOperation;
  Future<void>? _retirementQuiescenceOperation;
  Future<void>? _lifecycleQuiescenceOperation;
  Future<void>? _lifecycleResumeOperation;
  String? _selectedMediaSourceId;
  int? _selectedAudioStreamIndex;
  int _subtitleSelectionRevision = 0;
  SubtitleSelection _subtitleSelection =
      const SubtitleSelection.followServerDefault();
  SubtitleSelection get _desiredSubtitleSelection => _subtitleSelection;
  set _desiredSubtitleSelection(SubtitleSelection value) {
    _subtitleSelection = value.withRevision(
      ++_subtitleSelectionRevision,
      _subtitleInputEpoch,
    );
  }

  int get subtitleInputEpoch => _subtitleInputEpoch;
  int get _subtitleInputEpoch => engine is SubtitleInputEpochProvider
      ? (engine as SubtitleInputEpochProvider).subtitleInputEpoch
      : _generation;
  SubtitleInputBinding get _subtitleBinding => SubtitleInputBinding(
    itemId: item.id,
    itemSession: session.id,
    engine: engine,
    generation: _generation,
    inputEpoch: _subtitleInputEpoch,
  );
  bool _isSubtitleBindingCurrent(SubtitleInputBinding binding) =>
      binding.itemId == item.id &&
      identical(binding.itemSession, session.id) &&
      _isCurrentEngine(binding.generation, binding.engine) &&
      binding.inputEpoch == _subtitleInputEpoch;

  List<NativeSubtitleTrack> get nativeSubtitleChoices {
    if (_state.plan?.method != PlayMethod.directPlay ||
        !_isCurrent(_generation)) {
      return const [];
    }
    final tracks = _state.subtitleTracks
        .where(TrackMapper.isRealTrack)
        .toList();
    return [
      for (final track in tracks)
        if (tracks.where((other) => other.id == track.id).length == 1)
          NativeSubtitleTrack(track, _subtitleBinding),
    ];
  }

  List<LocalExternalAsset> get localSubtitleChoices {
    final plan = _state.plan;
    if (plan == null ||
        plan.transportKind != PlaybackTransportKind.offlineLocal) {
      return const [];
    }
    final assets = <LocalExternalAsset>[];
    for (final track in _trackMapper.fromPlan(plan, 'subtitle')) {
      if (track.deliveryFor(plan) != SubtitleDelivery.external ||
          track.deliveryUrl == null) {
        continue;
      }
      try {
        final uri = resolver.resolveExternalUrl(track.deliveryUrl!);
        if (uri.scheme == 'file') {
          assets.add(LocalExternalAsset(track.index, uri, _subtitleBinding));
        }
      } on FormatException {
        // Keep the sheet usable; selecting this server row reports the error.
      }
    }
    return assets;
  }

  /// A pending manual choice could not be uniquely rebound after safety reopen.
  /// Keep video ready and expose the failure while late tracks can still arrive.
  void reportSubtitleRestoreUnavailable({required int inputEpoch}) {
    if (!_isCurrent(_generation) ||
        _state.phase != PlaybackPhase.ready ||
        inputEpoch != _subtitleInputEpoch ||
        (_state.desiredSubtitleSelection.source !=
                SubtitleSelectionSource.serverDefault &&
            !_state.desiredSubtitleSelection.isDisabled) ||
        _state.subtitleSelectionStatus == SubtitleSelectionStatus.failed) {
      return;
    }
    _markSubtitleFailed(
      selection: _desiredSubtitleSelection,
      token: _generation,
      boundEngine: engine,
      error: const SubtitleSelectionFailure(
        SubtitleFailureReason.nativeTrackUnavailable,
      ),
    );
  }

  Future<void> selectNativeSubtitle(
    NativeSubtitleTrack target, {
    bool automatic = false,
  }) {
    return _selectBoundSubtitle(
      SubtitleSelection.nativeTrack(target),
      target.binding,
      automatic: automatic,
    );
  }

  Future<void> selectLocalSubtitle(
    LocalExternalAsset target, {
    bool automatic = false,
  }) {
    return _selectBoundSubtitle(
      SubtitleSelection.localExternal(target),
      target.binding,
      automatic: automatic,
    );
  }

  Future<void> _selectBoundSubtitle(
    SubtitleSelection requested,
    SubtitleInputBinding binding, {
    bool automatic = false,
  }) async {
    final plan = _state.plan;
    if (plan == null ||
        plan.method != PlayMethod.directPlay ||
        !_isSubtitleBindingCurrent(binding)) {
      return;
    }
    if (!automatic) subtitlePreferences?.manualSelectionRequested();
    _cancelLateSubtitleTask();
    subtitleLoader?.cancel();
    _desiredSubtitleSelection = requested;
    final selection = _desiredSubtitleSelection;
    _setState(
      _state.copyWith(
        desiredSubtitleSelection: selection,
        subtitleSelectionStatus: SubtitleSelectionStatus.applying,
        clearAppliedSubtitleStreamIndex: true,
        clearAppliedNativeSubtitleId: true,
        clearSubtitleSelectionError: true,
      ),
    );
    try {
      await _applySubtitleSelection(plan, binding.generation, binding.engine);
      if (_isSubtitleApplied(selection, binding.generation, binding.engine)) {
        await _reportProgress();
      }
    } on _PlaybackCancelled {
      return;
    }
  }

  PlaybackEngine? _appliedAudioEngine;
  PlaybackEngine? _appliedSubtitleEngine;
  PlaybackEngine? _subtitleApplicationEngine;
  Future<void>? _subtitleApplication;
  SubtitleSelection? _subtitleApplicationSelection;
  int? _subtitleApplicationGeneration;
  _LateSubtitleTask? _lateSubtitleTask;
  final Set<Completer<void>> _subtitleTrackWaitCancellations = {};
  int _maxStreamingBitrate;
  int _generation = 0;
  bool _sawBuffering = false;
  bool _startupFailureSignaled = false;
  bool _disposed = false;
  bool _shuttingDown = false;
  bool _engineDisposed = false;
  PlaybackRetirementState _retirementState = PlaybackRetirementState.active;
  bool _engineDisposalUnconfirmedReported = false;
  PlaybackCacheSession? _cacheSession;
  PlaybackCacheCoordinator? _cacheCoordinator;
  PlaybackCacheFallbackReason? _forcedCacheFallbackReason;
  bool _runtimeRecoveryScheduled = false;
  // The optional HTTP adapter gets one fallback for the whole item session,
  // shared with the existing bounded automatic-open budget.
  bool _progressiveInputDisabled = false;
  bool _pendingProgressiveFallback = false;
  ({
    PlaybackPlan plan,
    PlaybackResourceRequest request,
    Duration position,
    int generation,
  })?
  _deferredProgressiveFallback;
  DateTime? _lastExecutedSeekAt;
  DateTime? _stablePlaybackSince;
  Duration? _lastStabilityPosition;
  bool _seekBecameStable = false;
  bool _lifecycleSuspended = false;
  int _lifecycleQuiescenceRevision = 0;
  PlaybackRecoveryFingerprint? _pendingRecoveryFingerprint;
  final Map<PlaybackRecoveryFingerprint, DateTime>
  _recoveryFingerprintLastSeen = {};
  double _desiredPlaybackRate = 1;
  bool _desiredPlaying = true;
  int _playbackIntentRevision = 0;
  int _appliedPlaybackIntentRevision = -1;
  bool _inputAcceptsPlaybackCommands = false;
  ({
    int generation,
    int revision,
    PlaybackEngine engine,
    PlaybackNativeOperation operation,
  })?
  _playbackIntentOperation;
  Duration _desiredAudioDelay = Duration.zero;
  Duration _desiredSubtitleDelay = Duration.zero;
  _SubtitleStyle? _desiredSubtitleStyle;
  final Map<String, DateTime> _engineLogLastWritten = {};
  bool _testSeekFailurePending = false;
  bool _testCacheFailureObservationPending = false;
  bool _cacheSnapshotUnavailableLogged = false;
  PlaybackSeekStatisticsSnapshot? _frozenSeekStatistics;
  final Set<Future<void>> _activeSeekBookkeeping = {};
  PlaybackCacheEvidence? _lastNativeCacheEvidence;
  PlaybackCacheRuntimeMode? _lastNativeConfirmedMode;
  int _cacheFailureObservationGeneration = 0;
  final Set<PlaybackCacheSafetyReason> _cacheSafetyDiagnosticsWritten = {};
  int _memoryPressureHandlingCount = 0;
  int _cacheSafetyReopenPendingCount = 0;
  int? _cacheSafetyErrorSuppressionGeneration;
  String? _cacheSafetyDeferredEngineError;
  int? _cacheSafetyDeferredEngineErrorGeneration;
  SourceInputFailure? _cacheSafetyDeferredSourceFailure;
  int? _cacheSafetyDeferredSourceFailureGeneration;
  late final PlaybackCacheEvidenceAccumulator _cacheEvidence =
      PlaybackCacheEvidenceAccumulator(
        sessionId: session.id,
        clock: _clock,
        settingsMode: cacheSettings.mode,
        onObservationApplied: _onCacheObservationApplied,
      );

  SubtitlePreferenceBinding? subtitlePreferences;
  bool get acceptsSubtitlePreferences =>
      !_retiring && !_shuttingDown && !_disposed && !_engineDisposed;
  PlaybackState get state => _state;
  PlaybackEngine get engine => _engine;
  int get maxStreamingBitrate => _maxStreamingBitrate;
  PlaybackItemSessionId get sessionId => session.id;
  PlaybackRetirementState get retirementState => _retirementState;

  bool get _retiring => _retirementState != PlaybackRetirementState.active;

  Future<void> start({
    String? mediaSourceId,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
    bool subtitleDisabled = false,
    Duration? resumePosition,
    bool playAfterReady = true,
  }) {
    if (_retiring || _shuttingDown || _disposed || _engineDisposed) {
      return Future<void>.value();
    }
    _selectedMediaSourceId = mediaSourceId;
    _selectedAudioStreamIndex = audioStreamIndex;
    _desiredSubtitleSelection = subtitleDisabled
        ? const SubtitleSelection.disabled()
        : subtitleStreamIndex == null
        ? const SubtitleSelection.followServerDefault()
        : SubtitleSelection.explicitStream(subtitleStreamIndex);
    if (!_tryReserveAutomaticOpen(AutomaticPlaybackOpenReason.initial)) {
      return Future.error(StateError('Initial playback open is unavailable'));
    }
    _desiredPlaying = playAfterReady;
    _playbackIntentRevision++;
    return _startPlayback(resumePosition: resumePosition);
  }

  final _nativeFailureEvidence = NativeFailureEvidence();
  NativeStartupStep _nativeStartupStep = NativeStartupStep.idle;
  String _lastAction = 'start';
  int _lastActionMs = 0;
  int? _lastSeekLogMs;

  // Keep these events on the same trace as the input and cache. Only fixed
  // labels, enums and counters belong here, never native text or media URLs.
  void _playerDiagnostic(String event, {bool warning = false}) {
    final current = trace;
    if (current == null) return;
    final line =
        '$event trace=${current.id} '
        'openAttempt=${current.currentAttempt} elapsedMs=${current.clock.elapsedMilliseconds}';
    if (warning) {
      current.log.warning('player', line);
    } else {
      current.log.info('player', line);
    }
  }

  void _noteAction(String action, {SeekSource? seek, Duration? target}) {
    final now = trace?.clock.elapsedMilliseconds ?? 0;
    _lastAction = seek == null ? action : 'seek_${seek.name}';
    _lastActionMs = now;
    if (seek != null) {
      // A drag can emit many intermediate seeks. Always keep the last action
      // for a failure snapshot, but don't log every movement.
      if (_lastSeekLogMs != null && now - _lastSeekLogMs! < 1000) return;
      _lastSeekLogMs = now;
    }
    _playerDiagnostic(
      'event=playback_action action=$_lastAction '
      'phase=${_state.phase.name} completed=${_state.isCompleted} '
      'positionMs=${_state.position.inMilliseconds}'
      '${target == null ? '' : ' targetMs=${target.inMilliseconds}'}',
    );
  }

  void _recordPlaybackFailure(
    String origin, {
    Object? error,
    NativeStartupStep? failedStep,
    String? reason,
  }) {
    if (_state.phase == PlaybackPhase.failed) return;
    final step = failedStep ?? _nativeStartupStep;
    final source = error is SourceInputException ? error : null;
    final kind =
        reason ??
        switch (error) {
          SourceInputException e => e.reason,
          TimeoutException() ||
          _PlaybackOperationTimedOut() ||
          PlaybackNativeOperationTimedOut() => 'timeout',
          PlaybackResolveException e => e.failure.name,
          _ => _engineDiagnosticFingerprint(error.toString()),
        };
    final stage =
        source?.safeStage ??
        switch (step) {
          NativeStartupStep.resolving ||
          NativeStartupStep.binding => 'metadata',
          NativeStartupStep.ready
              when kind != 'open_failed' && kind != 'http-open' =>
            'native_read',
          _ => 'native_open',
        };
    final now = trace?.clock.elapsedMilliseconds ?? 0;
    final plan = _state.plan;
    _playerDiagnostic(
      'event=playback_failure_snapshot outcome=failed origin=$origin '
      'reason=$kind stage=$stage step=${step.name} phase=${_state.phase.name} '
      'generation=$_generation inputEpoch=$_subtitleInputEpoch '
      'method=${plan?.method.serverValue ?? 'unavailable'} '
      'controlledInput=${plan?.usesControlledInput ?? false} '
      'positionMs=${_state.position.inMilliseconds} durationMs=${_state.duration.inMilliseconds} '
      'bufferMs=${_state.buffer.inMilliseconds} buffering=${_state.isBuffering} '
      'completed=${_state.isCompleted} playing=${_state.isPlaying} '
      'lifecycleSuspended=$_lifecycleSuspended lastAction=$_lastAction '
      'actionAgeMs=${now - _lastActionMs} '
      'http=${source?.safeHttp ?? 'unavailable'}'
      '${error is _PlaybackOperationTimedOut ? ' operation=${error.kind.code}' : ''}'
      '${error is PlaybackNativeOperationTimedOut ? ' operation=${error.kind.name}' : ''}',
      warning: true,
    );
  }

  void _recordNativeFailure(String message, {required bool fromLog}) {
    final event = _nativeFailureEvidence.record(
      message: message,
      fromLog: fromLog,
      generation: _generation,
      inputEpoch: _subtitleInputEpoch,
      phase: _state.phase,
      step: _nativeStartupStep,
      lifecycleSuspended: _lifecycleSuspended,
    );
    if (event != null) {
      _playerDiagnostic(event, warning: true);
    }
  }

  Future<void> _startPlayback({
    Duration? resumePosition,
    bool forceTranscodeInitially = false,
    AutomaticPlaybackOpenReason transcodeFallbackReason =
        AutomaticPlaybackOpenReason.startupTranscodeFallback,
    String? openingStatusMessage,
    PlaybackPlan? preparedPlan,
    bool continueReporting = false,
  }) async {
    _lastSourceFailure = null;
    trace?.emit('strm_recovery', {
      'outcome': 'started',
      'continuingCycle': continueReporting,
      'recoveryExecuted': continueReporting,
    });
    final token = _advanceGeneration();
    _nativeStartupStep = NativeStartupStep.binding;
    await _bindEngine(token);
    _throwIfStale(token);
    var currentOpeningStatusMessage = openingStatusMessage;
    _setState(
      PlaybackState(
        phase: PlaybackPhase.resolving,
        isBuffering: true,
        playbackRate: _desiredPlaybackRate,
        desiredSubtitleSelection: _desiredSubtitleSelection,
        subtitleSelectionStatus: SubtitleSelectionStatus.notApplied,
        appliedSubtitleKind: AppliedSubtitleKind.none,
        audioSelectionStatus: AudioSelectionStatus.notApplied,
        statusMessage: currentOpeningStatusMessage,
      ),
    );
    var forceTranscode = forceTranscodeInitially;
    var retriedWithTranscode = forceTranscodeInitially;
    var fellBackToTranscode = false;
    final requestedStart = _requestedPosition(resumePosition);

    while (_isCurrent(token)) {
      _inputAcceptsPlaybackCommands = false;
      _appliedPlaybackIntentRevision = -1;
      _cacheFailureObservationGeneration++;
      PlaybackPlan? plan;
      var engineOpenTimedOut = false;
      try {
        _nativeStartupStep = NativeStartupStep.resolving;
        plan =
            preparedPlan ??
            await resolver.resolve(
              item,
              mediaSourceId: _selectedMediaSourceId,
              startTimeTicks: requestedStart.inMicroseconds * 10,
              audioStreamIndex: _selectedAudioStreamIndex,
              subtitleStreamIndex: _desiredSubtitleSelection.streamIndex,
              subtitleDisabled: _desiredSubtitleSelection.isDisabled,
              maxStreamingBitrate: _maxStreamingBitrate,
              forceTranscode: forceTranscode,
            );
        preparedPlan = null;
        if (!_isCurrent(token)) {
          await reporter.cleanup(plan);
          return;
        }

        if (_progressiveInputDisabled && plan.progressiveRequest != null) {
          plan = _withoutProgressiveInput(plan);
        }
        final resume = _resumePositionForPlan(plan, resumePosition);
        _selectedMediaSourceId = plan.mediaSourceId;
        if (!continueReporting) reporter.activate(plan);
        _nativeStartupStep = NativeStartupStep.cacheSetup;
        plan = await _prepareCacheForPlan(plan, token, readAheadAnchor: resume);
        reporter.updatePlan(plan);
        _throwIfStale(token);
        _setState(
          _state.copyWith(
            phase: PlaybackPhase.opening,
            plan: plan,
            duration: plan.duration ?? Duration.zero,
            desiredSubtitleSelection: _desiredSubtitleSelection,
            subtitleSelectionStatus: SubtitleSelectionStatus.applying,
            appliedSubtitleKind: AppliedSubtitleKind.none,
            clearAppliedSubtitleStreamIndex: true,
            clearAppliedNativeSubtitleId: true,
            clearSubtitleSelectionError: true,
            audioSelectionStatus: AudioSelectionStatus.applying,
            clearAppliedAudioStreamIndex: true,
            clearError: true,
            isBuffering: true,
            statusMessage: currentOpeningStatusMessage,
          ),
        );
        _nativeStartupStep = NativeStartupStep.engineOpen;
        _prepareReadyWait();
        final openingIntentRevision = _playbackIntentRevision;
        final openingPlaying =
            resume == Duration.zero && _desiredPlaying && !_lifecycleSuspended;
        try {
          final boundEngine = engine;
          final openingPlan = plan;
          final openingTimeout = plan.isSourceDirect
              ? sourceOpenTimeout
              : openTimeout;
          await _withDeadline(
            _operationCoordinator.runTrackedNativeOperation(
              kind: PlaybackNativeOperationKind.open,
              operation: () => openingPlan.usesControlledInput
                  ? (boundEngine is SourceDirectPlaybackEngine
                        ? (boundEngine as SourceDirectPlaybackEngine)
                              .openSource(
                                openingPlan.controlledInputRequest!,
                                play: openingPlaying,
                              )
                        : Future<void>.error(
                            StateError('Source input unavailable'),
                          ))
                  : boundEngine.open(
                      openingPlan.uri,
                      headers: openingPlan.usesServerAuthentication
                          ? playbackHeaders
                          : const <String, String>{},
                      play: openingPlaying,
                    ),
              barrierTimeout: openingTimeout,
            ),
            openingTimeout,
            PlaybackOperationTimeoutKind.engineOpen,
          );
        } on PlaybackNativeOperationTimedOut catch (error) {
          if (error.kind == PlaybackNativeOperationKind.open) {
            engineOpenTimedOut = true;
            _diagnostics.operationTimeout(
              PlaybackOperationTimeoutKind.engineOpen,
            );
            throw const _PlaybackOperationTimedOut(
              PlaybackOperationTimeoutKind.engineOpen,
            );
          }
          rethrow;
        } on _PlaybackOperationTimedOut catch (error) {
          engineOpenTimedOut =
              error.kind == PlaybackOperationTimeoutKind.engineOpen;
          rethrow;
        }
        _throwIfStale(token);
        _setState(
          _state.copyWith(
            phase: PlaybackPhase.waitingForReady,
            isBuffering: true,
            statusMessage: currentOpeningStatusMessage,
          ),
        );
        _nativeStartupStep = NativeStartupStep.waitingReady;
        await _waitUntilReady(token, plan);
        _throwIfStale(token);
        _nativeStartupStep = NativeStartupStep.tracks;
        if (plan.method == PlayMethod.directPlay) {
          await _applySelectedDirectPlayTracks(plan, token);
        } else {
          await _applyInitialSubtitles(plan, token, engine);
        }
        _nativeStartupStep = NativeStartupStep.presentation;
        await _restoreEnginePresentation(token);

        if (resume > Duration.zero) {
          _nativeStartupStep = NativeStartupStep.resumeSeek;
          final target = _clampToDuration(resume);
          _setState(_state.copyWith(phase: PlaybackPhase.seekingResume));
          final result = await seekAbsolute(target, source: SeekSource.resume);
          switch (result.disposition) {
            case SeekDisposition.executed:
            case SeekDisposition.superseded:
              break;
            case SeekDisposition.cancelled:
              throw const _PlaybackCancelled();
            case SeekDisposition.failed:
              switch (result.failureKind) {
                case SeekFailureKind.callTimeout ||
                    SeekFailureKind.settleTimeout:
                  throw TimeoutException('Resume seek did not settle');
                case SeekFailureKind.higherPriorityOperation ||
                    SeekFailureKind.staleSession:
                  throw const _PlaybackCancelled();
                case SeekFailureKind.engineError:
                case null:
                  throw StateError('Resume seek failed');
              }
          }
          _throwIfStale(token);
        }

        // Explicit requests made while stop/open/seek was in flight belong to
        // this item, not to the obsolete input. Apply them only after preparation.
        _nativeStartupStep = NativeStartupStep.playbackIntent;
        _inputAcceptsPlaybackCommands = true;
        if (resume == Duration.zero &&
            openingIntentRevision == _playbackIntentRevision) {
          _appliedPlaybackIntentRevision = openingIntentRevision;
        }
        await _settleOpeningPlaybackIntent(token);
        _throwIfStale(token);

        _setState(
          _state.copyWith(
            phase: PlaybackPhase.ready,
            isBuffering: false,
            clearError: true,
            clearStatus: true,
          ),
        );
        _throwIfStale(token);
        // A ready listener may itself submit a newer explicit command.
        await _settleOpeningPlaybackIntent(token);
        _throwIfStale(token);
        try {
          _syncAppliedTrackReportingPlan();
          await reporter
              .reportStart(
                _state.position,
                isPaused: _lifecycleSuspended || !_desiredPlaying,
              )
              .timeout(reporterTimeout);
        } catch (error) {
          DiagnosticLog.instance.warning(
            'playback',
            'event=playback_start_report_failed '
                'errorType=${error.runtimeType}',
          );
        }
        _throwIfStale(token);
        _startProgressTimer();
        await _startCacheMonitoring(token);
        trace?.emit('strm_recovery', {
          'outcome': 'succeeded',
          'openAttempt': trace?.currentAttempt,
          'continuingCycle': continueReporting,
          'recoveryExecuted': continueReporting,
        });
        _nativeStartupStep = NativeStartupStep.ready;
        _playerDiagnostic(
          'event=playback_ready method=${plan.method.serverValue}',
        );
        return;
      } on _PlaybackCancelled {
        if (plan != null) await _stopReporterSafely();
        return;
      } catch (error) {
        final failedStep = _nativeStartupStep;
        if (_isCurrent(token)) {
          _recordNativeFailure(error.toString(), fromLog: false);
          _nativeStartupStep = NativeStartupStep.cleanup;
          _inputAcceptsPlaybackCommands = false;
          _appliedPlaybackIntentRevision = -1;
        }
        // A logical timeout does not mean the native operation has settled.
        // Neither optimization fallback nor transcode may race that operation.
        engineOpenTimedOut =
            engineOpenTimedOut ||
            error is PlaybackNativeOperationTimedOut ||
            error is PlaybackCacheProbeUnsettled;
        if (error is SourceInputException) {
          (error.failure ??
                  SourceInputFailure(
                    error: error,
                    trace: trace ?? StrmTrace(),
                    openAttempt: trace?.currentAttempt ?? 0,
                    request: 0,
                    stale: !_isCurrent(token),
                  ))
              .record();
        }
        if (!_isCurrent(token)) return;
        _discardReadyWaitAfterStartupError();
        final progressive = plan?.progressiveRequest;
        if (!engineOpenTimedOut &&
            progressive != null &&
            progressive.sessionActive &&
            progressive.allowsNativeFallback &&
            error is! _PlaybackOperationTimedOut &&
            _mayFallbackProgressiveInput(error) &&
            !_progressiveInputDisabled &&
            _tryReserveAutomaticOpen(
              AutomaticPlaybackOpenReason.progressiveInputFallback,
            )) {
          _progressiveInputDisabled = true;
          preparedPlan = _withoutProgressiveInput(plan!);
          continueReporting = true;
          _setState(
            _state.copyWith(
              phase: PlaybackPhase.resolving,
              plan: preparedPlan,
              isBuffering: true,
              clearError: true,
            ),
          );
          // Keep the reporting cycle and use exactly the original server plan.
          // Unlike best-effort teardown, this stop must actually settle first.
          try {
            await _stopForControlledRestart(
              _state.position,
              preserveReporting: true,
              requireSettledStop: true,
            );
            _throwIfStale(token);
            await _cleanupCacheSessionSafely();
            _throwIfStale(token);
            _requireProgressiveFallback(progressive);
            _lastSourceFailure = null;
            DiagnosticLog.instance.info(
              'player',
              'event=progressive_input_fallback stage=startup',
            );
            continue;
          } on _PlaybackCancelled {
            return;
          } catch (_) {
            // Stop failure/timeout must reach terminal cleanup, never another
            // open against a still-running input.
            engineOpenTimedOut = true;
          }
        }
        final safeAlternateInput =
            progressive == null ||
            (progressive.allowsNativeFallback &&
                _mayFallbackProgressiveInput(error));
        final canRetryCacheInMemory =
            !engineOpenTimedOut &&
            safeAlternateInput &&
            plan != null &&
            _state.diskCacheFailureObserved &&
            _state.cacheProfile?.runtimeMode == PlaybackCacheRuntimeMode.disk &&
            _tryReserveAutomaticOpen(
              AutomaticPlaybackOpenReason.cacheCreateMemoryRetry,
            );
        if (canRetryCacheInMemory) {
          _forcedCacheFallbackReason =
              PlaybackCacheFallbackReason.mpvCacheCreateFailed;
          currentOpeningStatusMessage = '文件缓存不可用，正在使用内存缓存…';
          _setState(
            _state.copyWith(
              phase: PlaybackPhase.resolving,
              isBuffering: true,
              statusMessage: currentOpeningStatusMessage,
              cacheFallbackReason: _forcedCacheFallbackReason,
              clearError: true,
            ),
          );
          if (plan.usesControlledInput) {
            preparedPlan = plan;
            continueReporting = true;
          } else {
            continueReporting = false;
          }
          await _stopForControlledRestart(
            _state.position,
            preserveReporting: plan.usesControlledInput,
          );
          await _cleanupCacheSessionSafely();
          continue;
        }
        final canRetry =
            !engineOpenTimedOut &&
            safeAlternateInput &&
            !retriedWithTranscode &&
            resolver.canForceTranscode &&
            plan != null &&
            !plan.isSourceDirect &&
            plan.method != PlayMethod.transcode &&
            _state.phase != PlaybackPhase.ready &&
            _tryReserveAutomaticOpen(transcodeFallbackReason);
        if (canRetry) {
          retriedWithTranscode = true;
          fellBackToTranscode = true;
          forceTranscode = true;
          currentOpeningStatusMessage = '直连失败，正在切换到服务器转码…';
          DiagnosticLog.instance.warning(
            'player',
            'Playback did not become ready; retrying once with Transcode '
                'errorType=${error.runtimeType}',
          );
          _setState(
            _state.copyWith(
              phase: PlaybackPhase.retryingWithTranscode,
              isBuffering: true,
              statusMessage: currentOpeningStatusMessage,
            ),
          );
          await _stopCacheCoordinator();
          await _stopForControlledRestart(_state.position);
          continueReporting = false;
          await _cleanupCacheSessionSafely();
          continue;
        }

        _playerDiagnostic(
          'event=playback_start_failed errorType=${error.runtimeType}',
          warning: true,
        );
        if (_isCurrent(token)) {
          _recordPlaybackFailure(
            'startup',
            error: error,
            failedStep: failedStep,
          );
          final friendly = friendlyPlaybackError(error);
          _setState(
            _state.copyWith(
              phase: PlaybackPhase.failed,
              isBuffering: false,
              errorMessage: fellBackToTranscode
                  ? '直连失败，服务器转码也不可用：$friendly'
                  : friendly,
              clearStatus: true,
            ),
          );
          _advanceGeneration();
        }
        final quiescence = quiesce();
        _shuttingDown = true;
        final nativeBarrier = _operationCoordinator.shutdown();
        await _awaitQuiescenceSafely(quiescence);
        await nativeBarrier;
        await _waitForSeekBookkeeping();
        _frozenSeekStatistics ??= _diagnostics.snapshotSeekStatistics();
        await _cancelSubscriptions();
        final pendingSubtitleApplication = _subtitleApplication;
        if (pendingSubtitleApplication != null) {
          await _awaitSubtitleApplication(pendingSubtitleApplication);
        }
        await _stopCacheCoordinator();
        if (plan != null) await _stopReporterSafely();
        await _stopEngine();
        await _disposeEngine();
        await _cleanupCacheSessionSafely();
        _writeTerminalSummaries();
        trace?.finish();
        return;
      }
    }
  }

  void _requireProgressiveFallback(PlaybackResourceRequest request) {
    if (!request.sessionActive) throw const _PlaybackCancelled();
    if (!request.allowsNativeFallback) {
      throw const SourceInputException('destination');
    }
  }

  // A failed security/authentication/source-identity check is not evidence
  // that handing the URL to a less constrained transport would be safe.
  bool _mayFallbackProgressiveInput(Object error) {
    if (error is TimeoutException) return true; // Settled readiness wait only.
    if (error is! SourceInputException) return false;
    if (error.reason == 'range_unsupported') {
      return error.safeHttp == null ||
          const {200, 206}.contains(error.safeHttp);
    }
    return const {
      'unsupported_container',
      'native_unavailable',
      'native_api_version',
      'native_registration',
      'native_policy_option',
      'truncated',
      'timeout',
    }.contains(error.code);
  }

  PlaybackPlan _withoutProgressiveInput(PlaybackPlan plan) => plan.copyWith(
    clearProgressiveRequest: true,
    // Do not carry evidence from a failed/changed byte stream into fallback.
    clearSourceSizeBytes: true,
  );

  Future<PlaybackPlan> _prepareCacheForPlan(
    PlaybackPlan plan,
    int token, {
    Duration readAheadAnchor = Duration.zero,
  }) async {
    final request = plan.controlledInputRequest;
    if (request != null) {
      final sourceEngine = engine;
      final optional = plan.progressiveRequest != null;
      if (!request.sessionActive) throw const _PlaybackCancelled();
      if (optional &&
          (sourceEngine is! SourceDirectPreparationEngine ||
              sourceEngine is! SourceDirectPlaybackEngine)) {
        _requireProgressiveFallback(request);
        plan = _withoutProgressiveInput(plan);
      } else if (sourceEngine is SourceDirectPreparationEngine) {
        try {
          VerifiedSourceInput? verified;
          await _operationCoordinator.runTrackedNativeOperation(
            kind: PlaybackNativeOperationKind.open,
            operation: () async {
              verified = await (sourceEngine as SourceDirectPreparationEngine)
                  .prepareSource(request);
            },
            barrierTimeout: plan.isSourceDirect
                ? sourceOpenTimeout
                : openTimeout,
          );
          _throwIfStale(token);
          if (!request.sessionActive) throw const _PlaybackCancelled();
          plan = plan.withVerifiedSourceInput(verified!);
        } catch (error) {
          _throwIfStale(token);
          if (!request.sessionActive ||
              error is _PlaybackCancelled ||
              (error is SourceInputException && error.reason == 'cancelled')) {
            throw const _PlaybackCancelled();
          }
          if (!optional ||
              error is PlaybackNativeOperationTimedOut ||
              !request.allowsNativeFallback ||
              !_mayFallbackProgressiveInput(error)) {
            rethrow;
          }
          // No native media opened and prepareSource has settled. The adapter
          // closes failed HTTP inputs itself. Continue without a new resolve,
          // reporter activation, or automatic-open allowance.
          _progressiveInputDisabled = true;
          plan = _withoutProgressiveInput(plan);
          _lastSourceFailure = null;
          DiagnosticLog.instance.info(
            'player',
            'event=progressive_input_fallback stage=prepare',
          );
        }
      } else if (plan.isSourceDirect) {
        // Unverified STRM transport cannot promote cache eligibility.
        plan = plan.copyWith(transportKind: PlaybackTransportKind.unknown);
      }
    }
    final cacheEngine = engine is PlaybackCacheEngine
        ? engine as PlaybackCacheEngine
        : null;
    PlaybackCacheEngineCapabilities capabilities;
    try {
      capabilities = cacheEngine == null
          ? PlaybackCacheEngineCapabilities.unsupported()
          : await cacheEngine.probeCacheCapabilities();
    } on PlaybackCacheProbeUnsettled {
      rethrow;
    } catch (_) {
      capabilities = PlaybackCacheEngineCapabilities.unsupported();
    }
    _throwIfStale(token);
    _diagnostics.cacheCapabilitiesResolved(capabilities);

    final effectiveCacheSettings = testOverrides?.sessionTargetBytes == null
        ? cacheSettings
        : cacheSettings.copyWith(
            mode: PlaybackCacheMode.custom,
            customSessionTargetBytes: testOverrides!.sessionTargetBytes,
          );
    final effectiveSpacePollInterval =
        effectiveCacheSettings.mode == PlaybackCacheMode.fullReadAhead &&
            isFullReadAheadEligible(plan)
        ? const Duration(seconds: 2)
        : cacheSpacePollInterval;
    PlaybackCacheStorageSnapshot storageSnapshot =
        const PlaybackCacheStorageSnapshot.unavailable(
          PlaybackCacheStorageFailureReason.storageCapacityUnknown,
        );
    final mayUseDisk =
        plan.transportKind == PlaybackTransportKind.progressiveHttp &&
        effectiveCacheSettings.mode != PlaybackCacheMode.memoryOnly &&
        _forcedCacheFallbackReason == null &&
        capabilities.diskGatePassed;
    if (mayUseDisk) {
      storageSnapshot = await cacheStorage.prepareSession();
      _throwIfStale(token);
      _diagnostics.cacheDirectoryResult(storageSnapshot);
      _cacheSession = storageSnapshot.session;
      storageSnapshot =
          testOverrides?.applyStorageSimulation(storageSnapshot) ??
          storageSnapshot;
      if (!storageSnapshot.isAvailable &&
          storageSnapshot.failureReason ==
              PlaybackCacheStorageFailureReason.storageCapacityUnknown &&
          !_cacheSnapshotUnavailableLogged) {
        _cacheEvidence.recordCacheSnapshotUnavailable();
        _cacheSnapshotUnavailableLogged = true;
        _diagnostics.cacheSnapshotUnavailable();
      }
      final preliminaryRate = ((plan.bitrate ?? 0) / 8 * 2)
          .round()
          .clamp(8 * 1024 * 1024, 1 << 62)
          .toInt();
      final preliminaryLowSpaceTrigger = cacheLowSpaceTriggerBytes(
        reservedFreeBytes: effectiveCacheSettings.reservedFreeBytes,
        inputRateBytesPerSecond: preliminaryRate,
        pollInterval: effectiveSpacePollInterval,
        expectedCloseLatency: const Duration(seconds: 2),
      );
      final available = storageSnapshot.freeBytes;
      if (available != null && available <= preliminaryLowSpaceTrigger) {
        _forcedCacheFallbackReason = PlaybackCacheFallbackReason.lowSpace;
        _recordCacheSafetyDiagnostic(PlaybackCacheSafetyReason.lowSpace);
      }
    }

    var profile = const PlaybackCacheProfileResolver().resolve(
      plan: plan,
      settings: effectiveCacheSettings,
      capabilities: capabilities,
      storage: storageSnapshot,
      readAheadAnchor: readAheadAnchor,
      spacePollInterval: effectiveSpacePollInterval,
    );
    final forcedReason = _forcedCacheFallbackReason;
    if (forcedReason != null &&
        profile.runtimeMode != PlaybackCacheRuntimeMode.disabled) {
      profile = profile.memoryFallback(
        forcedReason,
        sizeConfidence: profile.sizeConfidence,
        readAheadAnchor: profile.readAheadAnchor,
        estimatedSourceBytes: profile.estimatedSourceBytes,
      );
    }
    final streamBufferBytes = testOverrides?.streamBufferBytes;
    if (streamBufferBytes != null) {
      profile = profile.copyWith(streamBufferBytes: streamBufferBytes);
    }
    if (profile.runtimeMode == PlaybackCacheRuntimeMode.disk) {
      final inputRate = ((plan.bitrate ?? 0) / 8 * 2).round().clamp(
        8 * 1024 * 1024,
        1 << 62,
      );
      final lowSpaceTrigger = cacheLowSpaceTriggerBytes(
        reservedFreeBytes: profile.reservedFreeBytes,
        inputRateBytesPerSecond: inputRate,
        pollInterval: effectiveSpacePollInterval,
        expectedCloseLatency: const Duration(seconds: 2),
      );
      if ((storageSnapshot.freeBytes ?? 0) <= lowSpaceTrigger) {
        _forcedCacheFallbackReason = PlaybackCacheFallbackReason.lowSpace;
        _recordCacheSafetyDiagnostic(PlaybackCacheSafetyReason.lowSpace);
        profile = profile.memoryFallback(PlaybackCacheFallbackReason.lowSpace);
      }
    }
    _diagnostics.cacheProfileResolved(profile);
    _cacheEvidence.recordProfileResolved(profile.runtimeMode);
    PlaybackCacheApplyResult applyResult;
    if (cacheEngine == null) {
      applyResult = PlaybackCacheApplyResult(
        requestedMode: profile.runtimeMode,
        actualMode: profile.runtimeMode == PlaybackCacheRuntimeMode.disabled
            ? PlaybackCacheRuntimeMode.disabled
            : PlaybackCacheRuntimeMode.unconfirmed,
        fallbackReason: profile.runtimeMode == PlaybackCacheRuntimeMode.disabled
            ? profile.fallbackReason
            : PlaybackCacheFallbackReason.engineCapabilityUnavailable,
        requiresPlayerRecreation: false,
        readBack: const {},
      );
    } else {
      applyResult = await cacheEngine.configureCache(profile, capabilities);
    }
    _throwIfStale(token);
    if (applyResult.requiresPlayerRecreation) {
      await _cleanupCacheSessionSafely();
      await _recreateEngine(token);
      return _prepareCacheForPlan(
        plan,
        token,
        readAheadAnchor: readAheadAnchor,
      );
    }
    _diagnostics.cacheApplyResult(applyResult);
    if (applyResult.cacheEvidence != PlaybackCacheEvidence.unconfirmed) {
      _lastNativeCacheEvidence = applyResult.cacheEvidence;
      _lastNativeConfirmedMode = applyResult.actualMode;
    }
    final cacheCreateResult = _cacheCreateResult(applyResult);
    if (cacheCreateResult != null) {
      _cacheEvidence.recordCacheCreate(cacheCreateResult);
    }
    _cacheEvidence.observe(
      PlaybackCacheEvidenceObservation(
        cacheEvidence: applyResult.cacheEvidence,
        requestedMode: applyResult.requestedMode,
        confirmedMode: applyResult.actualMode,
        fallbackReason: applyResult.fallbackReason,
        readAheadStrategy: profile.readAheadStrategy,
        budgetPolicy: profile.budgetPolicy,
        sizeConfidence: profile.sizeConfidence,
        fullReadAheadEligible:
            profile.readAheadStrategy ==
            PlaybackCacheReadAheadStrategy.mediaEnd,
        settingsMode: cacheSettings.mode,
        optionalTuningDegraded: applyResult.optionalTuningDegraded,
        optionalTuningUnavailableCount:
            applyResult.optionalTuningUnavailable.length,
        optionalTuningUnavailable: applyResult.optionalTuningUnavailable,
        cacheCreateResult: cacheCreateResult,
        cacheEnabled:
            applyResult.actualMode != PlaybackCacheRuntimeMode.disabled,
        cacheOnDisk: applyResult.actualMode == PlaybackCacheRuntimeMode.disk,
        testOverrideActive: testOverrides?.isActive ?? false,
      ),
    );
    if (applyResult.actualMode != PlaybackCacheRuntimeMode.disk) {
      await _cleanupCacheSessionSafely();
    }
    _setState(
      _state.copyWith(
        cacheProfile: profile,
        cacheCapabilities: capabilities,
        cacheRuntimeMode: applyResult.actualMode,
        cacheFallbackReason: applyResult.fallbackReason,
        clearCacheSnapshot: true,
        clearCacheObservation: true,
        diskCacheFailureObserved: false,
      ),
    );
    if (_testCacheFailureObservationPending) {
      _testCacheFailureObservationPending = false;
      _handleEngineLog('Failed to create file cache');
    }
    return plan;
  }

  Future<void> playOrPause() async {
    if (_state.isPlaying) {
      await pause();
    } else {
      await play();
    }
  }

  Future<void> play() async {
    if (_retiring || _shuttingDown || _disposed || _lifecycleSuspended) return;
    _noteAction(_state.isCompleted ? 'replay' : 'play');
    _desiredPlaying = true;
    final revision = ++_playbackIntentRevision;
    final token = _generation;
    final boundEngine = engine;
    if (!_inputAcceptsPlaybackCommands || _engineDisposed) return;
    if (_state.phase == PlaybackPhase.ready &&
        _state.isCompleted &&
        _state.plan?.usesControlledInput == true) {
      // media_kit replays a completed item by opening its old playlist URI.
      // An embyinput handle is single-use, so prepare a fresh one instead.
      await reconfigure(replayCompleted: true);
      return;
    }
    final applied = await _applyPlaybackIntent(token, boundEngine);
    if (applied && _isCurrent(token) && revision == _playbackIntentRevision) {
      await _reportProgress(isPaused: false);
    }
  }

  Future<void> pause() async {
    if (_retiring || _shuttingDown || _disposed) return;
    _noteAction('pause');
    _desiredPlaying = false;
    final revision = ++_playbackIntentRevision;
    final token = _generation;
    final boundEngine = engine;
    if (_state.isPlaying) _setState(_state.copyWith(isPlaying: false));
    if (!_inputAcceptsPlaybackCommands || _engineDisposed) return;
    await _applyPlaybackIntent(token, boundEngine);
    if (_isCurrent(token) && revision == _playbackIntentRevision) {
      await _reportProgress(isPaused: true);
    }
  }

  bool _canApplyPlaybackIntent(int token, PlaybackEngine boundEngine) =>
      _isCurrent(token) &&
      identical(engine, boundEngine) &&
      !_engineDisposed &&
      !_lifecycleSuspended &&
      _inputAcceptsPlaybackCommands;

  Future<bool> _applyPlaybackIntent(
    int token,
    PlaybackEngine boundEngine, {
    bool force = false,
    bool propagateTimeout = false,
  }) async {
    while (_canApplyPlaybackIntent(token, boundEngine)) {
      final revision = _playbackIntentRevision;
      if (!force && _appliedPlaybackIntentRevision == revision) return true;
      final playing = _desiredPlaying;
      final pending = _playbackIntentOperation;
      final operation =
          !force &&
              pending?.generation == token &&
              pending?.revision == revision &&
              identical(pending?.engine, boundEngine)
          ? pending!.operation
          : _operationCoordinator.startTrackedNativeOperation(
              kind: playing
                  ? PlaybackNativeOperationKind.play
                  : PlaybackNativeOperationKind.pause,
              operation: playing ? boundEngine.play : boundEngine.pause,
              barrierTimeout: playPauseTimeout,
            );
      _playbackIntentOperation = (
        generation: token,
        revision: revision,
        engine: boundEngine,
        operation: operation,
      );
      try {
        await operation.logicalFuture;
      } on PlaybackNativeOperationTimedOut {
        final superseded =
            revision != _playbackIntentRevision || !_isCurrent(token);
        // A stale timeout must not revoke a subsequent play/pause request.
        if (_canApplyPlaybackIntent(token, boundEngine) &&
            revision == _playbackIntentRevision &&
            playing) {
          // This is a failed command, not a newer explicit user request.
          // Other awaiters of this same operation must still see its timeout.
          _desiredPlaying = false;
          if (_state.isPlaying) _setState(_state.copyWith(isPlaying: false));
        }
        unawaited(
          operation.nativeFuture.then<void>(
            (_) => _reassertCurrentPlaybackIntent(boundEngine),
            onError: (Object _, StackTrace _) {},
          ),
        );
        if (superseded) {
          return _applyPlaybackIntent(
            token,
            boundEngine,
            propagateTimeout: propagateTimeout,
          );
        }
        if (propagateTimeout) rethrow;
        return false;
      } finally {
        if (identical(_playbackIntentOperation?.operation, operation)) {
          _playbackIntentOperation = null;
        }
      }
      if (!_canApplyPlaybackIntent(token, boundEngine)) {
        await _reassertCurrentPlaybackIntent(boundEngine);
        return false;
      }
      if (revision == _playbackIntentRevision) {
        _appliedPlaybackIntentRevision = revision;
        return true;
      }
      // An older native completion may physically undo a newer command. Reapply
      // the current intent without changing its revision or reporting the old one.
      force = true;
    }
    return false;
  }

  Future<void> _settleOpeningPlaybackIntent(int token) async {
    if (await _applyPlaybackIntent(token, engine, propagateTimeout: true)) {
      return;
    }
    _throwIfStale(token);
    if (_lifecycleSuspended) {
      // Lifecycle quiescence has priority over autoplay or an earlier play tap.
      final quiescence = _lifecycleQuiescenceOperation;
      if (quiescence != null) await quiescence;
      _throwIfStale(token);
      return;
    }
    throw StateError('Playback intent did not settle during input preparation');
  }

  Future<void> _reassertCurrentPlaybackIntent(
    PlaybackEngine boundEngine,
  ) async {
    if (!_canApplyPlaybackIntent(_generation, boundEngine)) return;
    try {
      await _applyPlaybackIntent(_generation, boundEngine, force: true);
    } catch (error) {
      DiagnosticLog.instance.warning(
        'player',
        'event=playback_intent_reassert_failed errorType=${error.runtimeType}',
      );
    }
  }

  Future<void> quiesce() {
    final existing = _retirementQuiescenceOperation;
    if (existing != null) return existing;

    if (_retirementState == PlaybackRetirementState.active) {
      _retirementState = PlaybackRetirementState.quiescing;
    }
    _desiredPlaying = false;
    _playbackIntentRevision++;
    _advanceGeneration();
    _cacheCoordinator?.pause();
    if (_state.isPlaying) _setState(_state.copyWith(isPlaying: false));
    if (_engineDisposed) {
      if (_retirementState != PlaybackRetirementState.quarantined) {
        _retirementState = PlaybackRetirementState.closed;
      }
      return _retirementQuiescenceOperation = Future<void>.value();
    }
    final boundEngine = engine;
    final operation = _operationCoordinator.beginQuiescence(
      kind: PlaybackNativeOperationKind.retirementQuiesce,
      operation: boundEngine.quiesce,
      barrierTimeout: retirementQuiesceTimeout,
      onTimeout: () {
        _retirementState = PlaybackRetirementState.quarantined;
      },
    );
    return _retirementQuiescenceOperation = operation.then<void>(
      (_) {
        if (_retirementState == PlaybackRetirementState.quiescing) {
          _retirementState = PlaybackRetirementState.retiring;
        }
      },
      onError: (Object _, StackTrace _) {
        _retirementState = PlaybackRetirementState.quarantined;
      },
    );
  }

  Future<void> quiesceForLifecycle() {
    _lifecycleQuiescenceRevision++;
    final resumeInFlight = _lifecycleResumeOperation != null;
    _lifecycleSuspended = true;
    _cacheCoordinator?.pause();
    if (_state.isPlaying) _setState(_state.copyWith(isPlaying: false));
    if (_retiring || _shuttingDown || _disposed || _engineDisposed) {
      return Future<void>.value();
    }
    final existing = _lifecycleQuiescenceOperation;
    if (existing != null && !resumeInFlight) return existing;

    final boundEngine = engine;
    final operation = _operationCoordinator.beginQuiescence(
      kind: PlaybackNativeOperationKind.lifecycleQuiesce,
      operation: boundEngine.quiesceForLifecycle,
      barrierTimeout: lifecycleQuiesceTimeout,
    );
    _lifecycleQuiescenceOperation = operation;
    unawaited(
      operation.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    );
    return operation;
  }

  Future<void> pauseForLifecycle() async {
    await quiesceForLifecycle();
    await _reportProgress();
  }

  Future<void> resumeForLifecycle() {
    final existing = _lifecycleResumeOperation;
    if (existing != null) return existing;
    if (_retiring || _shuttingDown || _disposed || _engineDisposed) {
      return Future<void>.value();
    }
    final revision = _lifecycleQuiescenceRevision;
    late final Future<void> operation;
    operation = _resumeForLifecycle(revision).whenComplete(() {
      if (identical(_lifecycleResumeOperation, operation)) {
        _lifecycleResumeOperation = null;
      }
    });
    _lifecycleResumeOperation = operation;
    return operation;
  }

  Future<void> _resumeForLifecycle(int revision) async {
    final quiescence = _lifecycleQuiescenceOperation;
    if (quiescence != null) await quiescence;
    if (!_canResumeLifecycle(revision)) return;

    final boundEngine = engine;
    await _operationCoordinator.runTrackedNativeOperation(
      kind: PlaybackNativeOperationKind.lifecycleQuiesce,
      operation: boundEngine.resumeFromLifecycleQuiescence,
      barrierTimeout: lifecycleQuiesceTimeout,
    );
    if (!_canResumeLifecycle(revision)) {
      if (!_retiring && identical(engine, boundEngine)) {
        await _operationCoordinator.beginQuiescence(
          kind: PlaybackNativeOperationKind.lifecycleQuiesce,
          operation: boundEngine.quiesceForLifecycle,
          barrierTimeout: lifecycleQuiesceTimeout,
        );
      }
      return;
    }

    await _cacheCoordinator?.resume();
    if (!_canResumeLifecycle(revision)) {
      _cacheCoordinator?.pause();
      if (!_retiring && identical(engine, boundEngine)) {
        await _operationCoordinator.beginQuiescence(
          kind: PlaybackNativeOperationKind.lifecycleQuiesce,
          operation: boundEngine.quiesceForLifecycle,
          barrierTimeout: lifecycleQuiesceTimeout,
        );
      }
      return;
    }
    _lifecycleSuspended = false;
    _lifecycleQuiescenceOperation = null;
    if (_pendingRecoveryFingerprint != null) _scheduleRuntimeRecovery();
    _resumeDeferredProgressiveFallback();
  }

  void _resumeDeferredProgressiveFallback() {
    final pending = _deferredProgressiveFallback;
    if (pending == null || _lifecycleSuspended) return;
    _deferredProgressiveFallback = null;
    if (!_isCurrent(pending.generation)) return;
    unawaited(
      _operationCoordinator.runControlOperation(
        priority: PlaybackControlOperationPriority.runtimeRecovery,
        operation: (lease) async {
          if (!lease.isCurrent || !_isCurrent(pending.generation)) return;
          if (_lifecycleSuspended) {
            _deferredProgressiveFallback = pending;
            return;
          }
          try {
            _requireProgressiveFallback(pending.request);
            await _startPlayback(
              resumePosition: pending.position,
              preparedPlan: pending.plan,
              continueReporting: true,
              transcodeFallbackReason:
                  AutomaticPlaybackOpenReason.runtimeTranscodeRecovery,
              openingStatusMessage: '正在恢复播放…',
            ).timeout(recoveryPolicy.recoveryAttemptTimeout);
          } catch (_) {
            if (lease.isCurrent && !_disposed && !_shuttingDown) {
              _failProgressiveRecovery(null);
            }
          }
        },
      ),
    );
  }

  Future<void> handleMemoryPressure() async {
    final coordinator = _cacheCoordinator;
    if (coordinator == null) {
      if (_state.plan?.usesControlledInput == true &&
          _state.phase == PlaybackPhase.ready &&
          !_lifecycleSuspended &&
          !_retiring) {
        // Source input needs the memory-pressure cap even without disk monitoring.
        await _handleCacheSafetyReopen(
          PlaybackCacheSafetyReason.memoryPressure,
        );
      }
      return;
    }
    if (!coordinator.isActive || coordinator.safetyReopenRequested) return;
    final errorSuppressionGeneration = _generation;
    _beginCacheSafetyErrorSuppression(errorSuppressionGeneration);
    _memoryPressureHandlingCount++;
    try {
      await coordinator.handleMemoryPressure();
    } finally {
      _memoryPressureHandlingCount--;
      _clearCacheSafetyErrorSuppressionIfIdle(errorSuppressionGeneration);
    }
  }

  Future<SeekResult> seekAbsolute(
    Duration position, {
    required SeekSource source,
  }) {
    if (_retiring || _lifecycleSuspended || _shuttingDown || _disposed) {
      return Future.value(_cancelledSeekResult(position));
    }
    final bookkeeping = Completer<void>();
    return _trackSeekOperation(
      _seekAbsolute(position, source: source, bookkeeping: bookkeeping),
      bookkeeping,
    );
  }

  Future<SeekResult> _seekAbsolute(
    Duration position, {
    required SeekSource source,
    required Completer<void> bookkeeping,
  }) async {
    _noteAction('seek', seek: source, target: position);
    _diagnostics.seekRequested();
    _cacheEvidence.recordSeekRequested();
    late final SeekResult result;
    try {
      result = await _operationCoordinator.seekAbsolute(
        position,
        source: source,
      );
    } catch (_) {
      _cacheEvidence.recordSeekCompleted(SeekDisposition.failed);
      _completeSeekBookkeeping(bookkeeping);
      rethrow;
    }
    _cacheEvidence.recordSeekCompleted(result.disposition);
    _diagnostics.seekCompleted(result);
    _completeSeekBookkeeping(bookkeeping);
    if (result.disposition == SeekDisposition.executed) {
      _recordExecutedSeek();
      final committedPosition = result.committedPosition ?? _state.position;
      _updateReadAheadAnchorAfterExecutedSeek(committedPosition);
      _injectApprovedSeekFailureIfPending();
      await _reportProgress();
      await _cacheCoordinator?.afterExecutedSeek(
        committedPosition: committedPosition,
      );
    }
    return result;
  }

  Future<SeekResult> seekRelative(
    Duration offset, {
    required SeekSource source,
  }) {
    if (_retiring || _lifecycleSuspended || _shuttingDown || _disposed) {
      return Future.value(
        _cancelledSeekResult(_state.displayPosition + offset),
      );
    }
    final bookkeeping = Completer<void>();
    return _trackSeekOperation(
      _seekRelative(offset, source: source, bookkeeping: bookkeeping),
      bookkeeping,
    );
  }

  Future<SeekResult> _seekRelative(
    Duration offset, {
    required SeekSource source,
    required Completer<void> bookkeeping,
  }) async {
    _noteAction('seek', seek: source, target: _state.displayPosition + offset);
    _diagnostics.seekRequested();
    _cacheEvidence.recordSeekRequested();
    late final SeekResult result;
    try {
      result = await _operationCoordinator.seekRelative(offset, source: source);
    } catch (_) {
      _cacheEvidence.recordSeekCompleted(SeekDisposition.failed);
      _completeSeekBookkeeping(bookkeeping);
      rethrow;
    }
    _cacheEvidence.recordSeekCompleted(result.disposition);
    _diagnostics.seekCompleted(result);
    _completeSeekBookkeeping(bookkeeping);
    if (result.disposition == SeekDisposition.executed) {
      _recordExecutedSeek();
      final committedPosition = result.committedPosition ?? _state.position;
      _updateReadAheadAnchorAfterExecutedSeek(committedPosition);
      _injectApprovedSeekFailureIfPending();
      await _reportProgress();
      await _cacheCoordinator?.afterExecutedSeek(
        committedPosition: committedPosition,
      );
    }
    return result;
  }

  void _handleRequestedPositionChanged(Duration? position) {
    if (_disposed) return;
    _setState(
      _state.copyWith(
        requestedPosition: position,
        clearRequestedPosition: position == null,
      ),
    );
  }

  Future<void> selectMediaSource(String mediaSourceId) =>
      reconfigure(mediaSourceId: mediaSourceId);

  Future<void> setMaximumBitrate(int bitrate) =>
      reconfigure(maxStreamingBitrate: bitrate);

  Future<void> selectAudioStream(int streamIndex) async {
    final plan = _state.plan;
    if (plan == null) return;
    final boundEngine = engine;
    final token = _generation;
    if (_isAudioApplied(streamIndex, token, boundEngine)) return;
    _selectedAudioStreamIndex = streamIndex;
    _setState(
      _state.copyWith(
        audioSelectionStatus: AudioSelectionStatus.applying,
        clearAppliedAudioStreamIndex: true,
      ),
    );
    try {
      if (plan.method == PlayMethod.directPlay) {
        final tracks = await _waitForTracks(
          audio: true,
          token: token,
          boundEngine: boundEngine,
        );
        _throwIfCurrentEngine(token, boundEngine);
        final serverTrack = _trackMapper.findByIndex(
          plan,
          'audio',
          streamIndex,
        );
        final engineTrackId = serverTrack == null
            ? null
            : _trackMapper.engineTrackId(serverTrack, tracks);
        if (engineTrackId != null) {
          await _runPropertyWrite(
            boundEngine,
            () => boundEngine.selectAudioTrack(engineTrackId),
          );
          _throwIfCurrentEngine(token, boundEngine);
          _markAudioApplied(streamIndex, token, boundEngine);
          final updated = (_state.plan ?? plan).copyWith(
            audioStreamIndex: streamIndex,
          );
          _setState(_state.copyWith(plan: updated));
          reporter.updatePlan(updated);
          await _reportProgress();
          return;
        }
      }
      if (plan.isSourceDirect) {
        throw StateError('Audio track could not be confirmed');
      }
      await reconfigure(
        audioStreamIndex: streamIndex,
        forceTranscode: plan.method == PlayMethod.directPlay,
      );
    } on _PlaybackCancelled {
      return;
    } catch (error) {
      if (_isCurrent(token)) {
        _setState(
          _state.copyWith(audioSelectionStatus: AudioSelectionStatus.failed),
        );
      }
      DiagnosticLog.instance.warning(
        'playback',
        'event=playback_audio_apply_failed errorType=${error.runtimeType}',
      );
    }
  }

  Future<void> selectSubtitleStream(
    int? streamIndex, {
    bool automatic = false,
  }) async {
    if (!automatic) subtitlePreferences?.manualSelectionRequested();
    final plan = _state.plan;
    if (plan == null) return;
    final requested = streamIndex == null
        ? const SubtitleSelection.disabled()
        : SubtitleSelection.explicitStream(streamIndex);
    final boundEngine = engine;
    final token = _generation;
    if (_isSubtitleApplied(requested, token, boundEngine)) {
      _desiredSubtitleSelection = requested;
      _setState(
        _state.copyWith(desiredSubtitleSelection: _desiredSubtitleSelection),
      );
      return;
    }
    _cancelLateSubtitleTask();
    subtitleLoader?.cancel();
    _desiredSubtitleSelection = requested;
    final selection = _desiredSubtitleSelection;
    _setState(
      _state.copyWith(
        desiredSubtitleSelection: selection,
        subtitleSelectionStatus: SubtitleSelectionStatus.applying,
        clearAppliedSubtitleStreamIndex: true,
        clearAppliedNativeSubtitleId: true,
        clearSubtitleSelectionError: true,
      ),
    );
    try {
      if (plan.method == PlayMethod.directPlay) {
        await _applySubtitleSelection(plan, token, boundEngine);
        if (_isSubtitleApplied(selection, token, boundEngine)) {
          await _reportProgress();
        }
        return;
      }
      await reconfigure(
        subtitleStreamIndex: streamIndex,
        clearSubtitle: streamIndex == null,
      );
    } on _PlaybackCancelled {
      return;
    } catch (error) {
      _markSubtitleFailed(
        selection: selection,
        token: token,
        boundEngine: boundEngine,
        error: error,
      );
    }
  }

  Future<void> setPlaybackRate(double rate) async {
    if (_retiring || _shuttingDown || _disposed || _engineDisposed) return;
    final safeRate = rate.clamp(0.25, 3.0).toDouble();
    final boundEngine = engine;
    await _runPropertyWrite(boundEngine, () => boundEngine.setRate(safeRate));
    _desiredPlaybackRate = safeRate;
    _setState(_state.copyWith(playbackRate: safeRate));
  }

  Future<void> setAudioDelay(Duration delay) async {
    if (_retiring || _shuttingDown || _disposed || _engineDisposed) return;
    final boundEngine = engine;
    await _runPropertyWrite(
      boundEngine,
      () => boundEngine.setAudioDelay(delay),
    );
    _desiredAudioDelay = delay;
  }

  Future<void> setSubtitleDelay(Duration delay) async {
    if (_retiring || _shuttingDown || _disposed || _engineDisposed) return;
    final boundEngine = engine;
    await _runPropertyWrite(
      boundEngine,
      () => boundEngine.setSubtitleDelay(delay),
    );
    _desiredSubtitleDelay = delay;
  }

  Future<void> configureSubtitleStyle({
    required double fontSize,
    required int color,
    required int outlineColor,
    required int position,
  }) async {
    if (_retiring || _shuttingDown || _disposed || _engineDisposed) return;
    final boundEngine = engine;
    await _runPropertyWrite(
      boundEngine,
      () => boundEngine.configureSubtitleStyle(
        fontSize: fontSize,
        color: color,
        outlineColor: outlineColor,
        position: position,
      ),
    );
    _desiredSubtitleStyle = _SubtitleStyle(
      fontSize: fontSize,
      color: color,
      outlineColor: outlineColor,
      position: position,
    );
  }

  Future<void> reconfigure({
    String? mediaSourceId,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
    bool clearSubtitle = false,
    int? maxStreamingBitrate,
    bool forceTranscode = false,
    bool replayCompleted = false,
  }) {
    if (_retiring || _shuttingDown || _disposed || _engineDisposed) {
      return Future<void>.value();
    }
    final requestedGeneration = _generation;
    return _operationCoordinator.runControlOperation(
      priority: PlaybackControlOperationPriority.userReconfigure,
      operation: (lease) async {
        if (_retiring ||
            _disposed ||
            _shuttingDown ||
            _engineDisposed ||
            !lease.isCurrent) {
          return;
        }
        if (replayCompleted) {
          if (!_isCurrent(requestedGeneration) || !_state.isCompleted) return;
          _playerDiagnostic(
            'event=playback_replay outcome=started generation=$_generation',
          );
        }
        final switchingSource =
            mediaSourceId != null &&
            mediaSourceId !=
                (_selectedMediaSourceId ?? _state.plan?.mediaSourceId);
        if (!switchingSource &&
            _state.plan?.isSourceDirect == true &&
            (forceTranscode || maxStreamingBitrate != null)) {
          _setState(_state.copyWith(statusMessage: '源站直连不支持服务器转码或码率切换'));
          return;
        }
        PlaybackPlan? candidate;
        if (switchingSource) {
          // Preflight is a draft: the current source and its selection remain
          // untouched until a valid candidate has been accepted.
          try {
            if (audioStreamIndex != null || subtitleStreamIndex != null) {
              throw StateError(
                'New source selection requires target track evidence',
              );
            }
            candidate = await resolver.resolve(
              item,
              mediaSourceId: mediaSourceId,
              startTimeTicks: _state.position.inMicroseconds * 10,
              subtitleDisabled:
                  clearSubtitle ||
                  (subtitlePreferences == null &&
                      _desiredSubtitleSelection.isDisabled),
              maxStreamingBitrate: maxStreamingBitrate ?? _maxStreamingBitrate,
              forceTranscode: forceTranscode,
            );
            if (!lease.isCurrent || _shuttingDown || _retiring) {
              await reporter.cleanup(candidate);
              return;
            }
            if (candidate.mediaSourceId != mediaSourceId) {
              await reporter.cleanup(candidate);
              throw StateError('Requested source is unavailable');
            }
          } catch (_) {
            if (lease.isCurrent && !_shuttingDown && !_retiring) {
              _setState(_state.copyWith(statusMessage: '所选版本不可用，继续当前播放'));
            }
            return;
          }
        }
        final position = _state.position;
        Future<bool> abandonCandidateIfStale() async {
          if (lease.isCurrent && !_shuttingDown && !_retiring) return false;
          if (candidate != null) await reporter.cleanup(candidate);
          return true;
        }

        _advanceGeneration();
        _progressTimer?.cancel();
        await _stopCacheCoordinator();
        if (await abandonCandidateIfStale()) return;
        _setState(
          _state.copyWith(
            phase: PlaybackPhase.resolving,
            isBuffering: true,
            clearError: true,
          ),
        );
        await _stopForControlledRestart(position);
        if (await abandonCandidateIfStale()) return;
        await _cleanupCacheSessionSafely();
        if (await abandonCandidateIfStale()) return;

        if (mediaSourceId != null &&
            mediaSourceId !=
                (_selectedMediaSourceId ?? _state.plan?.mediaSourceId)) {
          // Numeric indices are identities within one source, not preferences.
          _selectedAudioStreamIndex = null;
          if (!_desiredSubtitleSelection.isDisabled ||
              subtitlePreferences != null) {
            _desiredSubtitleSelection =
                const SubtitleSelection.followServerDefault();
          }
          _appliedAudioEngine = null;
          _appliedSubtitleEngine = null;
        }
        if (mediaSourceId != null) _selectedMediaSourceId = mediaSourceId;
        if (audioStreamIndex != null) {
          _selectedAudioStreamIndex = audioStreamIndex;
        }
        if (clearSubtitle) {
          _desiredSubtitleSelection = const SubtitleSelection.disabled();
        } else if (subtitleStreamIndex != null) {
          _desiredSubtitleSelection = SubtitleSelection.explicitStream(
            subtitleStreamIndex,
          );
        }
        if (maxStreamingBitrate != null) {
          _maxStreamingBitrate = maxStreamingBitrate;
        }
        if (await abandonCandidateIfStale()) return;
        try {
          if (replayCompleted) {
            _operationCoordinator.updateCommittedPosition(Duration.zero);
          }
          await _startPlayback(
            resumePosition: replayCompleted ? Duration.zero : position,
            forceTranscodeInitially: forceTranscode,
            preparedPlan: candidate,
          );
          if (replayCompleted && lease.isCurrent) {
            _playerDiagnostic(
              'event=playback_replay outcome=${_state.phase.name} generation=$_generation',
            );
          }
        } catch (_) {
          if (candidate != null) await reporter.cleanup(candidate);
          rethrow;
        }
      },
    );
  }

  Future<void> shutdown() {
    subtitlePreferences?.dispose();
    final existing = _shutdownOperation;
    if (existing != null) return existing;
    final quiescence = quiesce();
    _shuttingDown = true;
    final nativeBarrier = _operationCoordinator.shutdown();
    final operation = _shutdown(quiescence, nativeBarrier);
    _shutdownOperation = operation;
    return operation;
  }

  Future<void> _shutdown(
    Future<void> quiescence,
    Future<void> nativeBarrier,
  ) async {
    final nativeBudget = _ShutdownNativeBarrierBudget(shutdownBarrierTimeout);
    await subtitleLoader?.dispose();
    _advanceGeneration();
    _pendingRecoveryFingerprint = null;
    _progressTimer?.cancel();
    _setState(
      _state.copyWith(
        phase: PlaybackPhase.stopping,
        isPlaying: false,
        isBuffering: false,
      ),
    );
    final completer = _readyCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.completeError(const _PlaybackCancelled());
    }
    await _cancelSubscriptions();
    await _stopCacheCoordinator(flushEvidence: false);
    final pendingSubtitleApplication = _subtitleApplication;
    if (pendingSubtitleApplication != null) {
      await _awaitSubtitleApplication(pendingSubtitleApplication);
    }
    await _waitForSeekBookkeeping();
    _frozenSeekStatistics ??= _diagnostics.snapshotSeekStatistics();

    final initialNativeBarrier = Future.wait<void>([
      _awaitQuiescenceSafely(quiescence),
      nativeBarrier,
    ]);
    if (!await nativeBudget.wait(initialNativeBarrier)) {
      _retirementState = PlaybackRetirementState.quarantined;
      DiagnosticLog.instance.warning(
        'player',
        'event=playback_shutdown_barrier_timeout phase=quiescence',
      );
    }

    _playerDiagnostic('event=playback_closing');
    await _stopEngine(timeout: nativeBudget.remaining);
    await _stopReporterSafely();
    final disposalConfirmed = await _disposeEngine(
      timeout: nativeBudget.remaining,
    );
    await _cleanupCacheSessionSafely();
    _writeTerminalSummaries();
    trace?.finish();
    if (disposalConfirmed &&
        _retirementState != PlaybackRetirementState.quarantined) {
      _retirementState = PlaybackRetirementState.closed;
    }
    _setState(
      _state.copyWith(
        phase: PlaybackPhase.idle,
        isPlaying: false,
        isBuffering: false,
      ),
    );
  }

  Future<void> _bindEngine(int token) async {
    final pendingSubtitleApplication = _subtitleApplication;
    _cancelLateSubtitleTask();
    _cancelSubtitleTrackWaits();
    if (pendingSubtitleApplication != null) {
      await _awaitSubtitleApplication(pendingSubtitleApplication);
    }
    await _cancelSubscriptions();
    _throwIfStale(token);
    final boundEngine = engine;
    _appliedAudioEngine = null;
    _appliedSubtitleEngine = null;
    _subtitleApplicationEngine = null;
    _subtitleApplication = null;
    _subtitleApplicationSelection = null;
    _subtitleApplicationGeneration = null;
    _setState(
      _state.copyWith(
        audioTracks: const [],
        subtitleTracks: const [],
        audioSelectionStatus: AudioSelectionStatus.notApplied,
        clearAppliedAudioStreamIndex: true,
        desiredSubtitleSelection: _desiredSubtitleSelection,
        subtitleSelectionStatus: SubtitleSelectionStatus.notApplied,
        appliedSubtitleKind: AppliedSubtitleKind.none,
        clearAppliedSubtitleStreamIndex: true,
        clearAppliedNativeSubtitleId: true,
        subtitleApplicationGeneration: token,
        clearSubtitleSelectionError: true,
      ),
    );
    bool eventIsCurrent() =>
        identical(engine, boundEngine) && _isCurrent(token);
    if (boundEngine is SourceFailureEmitter) {
      _subscriptions.add(
        (boundEngine as SourceFailureEmitter).sourceFailureStream.listen((
          failure,
        ) {
          if (!eventIsCurrent() || failure.stale || failure.cancelled) return;
          _handleSourceFailure(failure, engineGeneration: token);
        }),
      );
    }
    _subscriptions.addAll([
      boundEngine.positionStream.listen((position) {
        if (!eventIsCurrent()) return;
        _operationCoordinator.updateCommittedPosition(position);
        _updateStablePlayback(position);
        _setState(_state.copyWith(position: position));
        _checkPlayedThreshold();
        if (position > Duration.zero) _markReady();
      }),
      boundEngine.durationStream.listen((duration) {
        if (!eventIsCurrent() ||
            duration <= Duration.zero ||
            _state.phase == PlaybackPhase.resolving) {
          return;
        }
        _setState(_state.copyWith(duration: duration));
        _markReady();
      }),
      boundEngine.bufferStream.listen((buffer) {
        if (!eventIsCurrent()) return;
        _setState(_state.copyWith(buffer: buffer));
        if (buffer > Duration.zero) _markReady();
      }),
      boundEngine.playingStream.listen((playing) {
        if (!eventIsCurrent()) return;
        _setState(
          _state.copyWith(
            isPlaying:
                playing &&
                _desiredPlaying &&
                !_retiring &&
                !_lifecycleSuspended,
          ),
        );
      }),
      boundEngine.bufferingStream.listen((buffering) {
        if (!eventIsCurrent()) return;
        if (buffering) _sawBuffering = true;
        if (buffering) _stablePlaybackSince = null;
        _setState(_state.copyWith(isBuffering: buffering));
        if (!buffering && _sawBuffering) _markReady();
      }),
      boundEngine.completedStream.listen((completed) {
        if (!eventIsCurrent()) return;
        if (completed) _checkPlayedThreshold(completed: true);
        _setState(_state.copyWith(isCompleted: completed));
      }),
      boundEngine.errorStream.listen((error) {
        if (!eventIsCurrent()) return;
        _handleEngineError(error, engineGeneration: token);
      }),
      boundEngine.logStream.listen((log) {
        if (!eventIsCurrent()) return;
        _handleEngineLog(log);
      }),
      boundEngine.audioTracksStream.listen((tracks) {
        if (!eventIsCurrent()) return;
        _setState(_state.copyWith(audioTracks: tracks));
      }),
      boundEngine.subtitleTracksStream.listen((tracks) {
        if (!eventIsCurrent()) return;
        _setState(_state.copyWith(subtitleTracks: tracks));
      }),
    ]);
  }

  void _handleSourceFailure(
    SourceInputFailure failure, {
    required int engineGeneration,
  }) {
    if (_state.plan?.usesControlledInput != true) {
      failure.record(staleOverride: true);
      return;
    }
    if (trace != null &&
        (!identical(trace, failure.trace) ||
            failure.openAttempt != trace!.currentAttempt)) {
      failure.record(staleOverride: true);
      return;
    }
    if (!_handledSourceFailures.add(failure)) return;
    if (_handledSourceFailures.length > 64) {
      _handledSourceFailures.remove(_handledSourceFailures.first);
    }
    _lastSourceFailure = failure;
    final pending = _readyCompleter;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(failure.error);
      return;
    }
    if (_shouldDeferCacheSafetyError(engineGeneration)) {
      if (_cacheSafetyDeferredSourceFailureGeneration != engineGeneration) {
        _cacheSafetyDeferredSourceFailure = failure;
        _cacheSafetyDeferredSourceFailureGeneration = engineGeneration;
      } else {
        _cacheSafetyDeferredSourceFailure ??= failure;
      }
      _diagnostics.engineErrorSuppressedForCacheSafety();
      return;
    }
    _applySourceFailure(failure);
  }

  void _applySourceFailure(SourceInputFailure failure) {
    _lastSourceFailure = failure;
    final eligible = failure.error.allowsSeekRecovery;
    final scheduled = _state.plan?.progressiveRequest != null
        ? _mayFallbackProgressiveInput(failure.error) &&
              _requestRuntimeRecovery('partial file', progressiveFallback: true)
        : eligible && _requestRuntimeRecovery('partial file');
    failure.record(recoverable: scheduled, recoveryExecuted: false);
    if (scheduled) return;
    if (_state.phase == PlaybackPhase.ready) {
      _recordPlaybackFailure('source', error: failure.error);
      _setState(
        _state.copyWith(
          phase: PlaybackPhase.failed,
          isBuffering: false,
          errorMessage: friendlyPlaybackError(
            failure.error,
            fallbackMessage: '源站读取失败，请返回后重试',
          ),
        ),
      );
    }
  }

  int? _nativeSubtitleFailureRevision;
  int? _nativeSubtitleFailureInputEpoch;
  String? _nativeSubtitleFailureCodec;
  bool _handleSubtitleDecoderError(String error) {
    // Native logging can publish one failure through both log and error streams.
    // Once attributed, repeats for this exact failed request remain subtitle
    // failures even though its applied codec has been cleared from the UI state.
    if (_state.subtitleSelectionStatus == SubtitleSelectionStatus.failed &&
        _nativeSubtitleFailureRevision ==
            _desiredSubtitleSelection.requestRevision &&
        _nativeSubtitleFailureInputEpoch == _subtitleInputEpoch &&
        _desiredSubtitleSelection.inputEpoch == _subtitleInputEpoch &&
        SubtitleProblem.fromNative(error, _nativeSubtitleFailureCodec) !=
            null) {
      return true;
    }
    if (_state.subtitleSelectionStatus == SubtitleSelectionStatus.applying ||
        _state.subtitleSelectionStatus ==
            SubtitleSelectionStatus.waitingForTracks) {
      // Native log messages have no selection revision. Do not attribute an
      // old decoder callback to a newer choice, or make it a video failure.
      // Current selection completion and attributed failures own its state.
      return const [
        'ass',
        'ssa',
        'subrip',
        'webvtt',
        'hdmv_pgs_subtitle',
        'dvd_subtitle',
        'dvb_subtitle',
        'xsub',
      ].any((codec) => SubtitleProblem.fromNative(error, codec) != null);
    }
    if (_state.subtitleSelectionStatus !=
            SubtitleSelectionStatus.appliedEmbedded &&
        _state.subtitleSelectionStatus !=
            SubtitleSelectionStatus.appliedExternal) {
      return false;
    }
    final codec = SubtitlePresentation.activeCodec(_state);
    final problem = SubtitleProblem.fromNative(error, codec);
    if (problem == null ||
        _state.appliedSubtitleKind == AppliedSubtitleKind.none) {
      return false;
    }
    _nativeSubtitleFailureRevision = _desiredSubtitleSelection.requestRevision;
    _nativeSubtitleFailureInputEpoch = _subtitleInputEpoch;
    _nativeSubtitleFailureCodec = codec;
    _markSubtitleFailed(
      selection: _desiredSubtitleSelection,
      token: _generation,
      boundEngine: engine,
      error: const SourceInputException('subtitle_decoder_unsupported'),
    );
    return true;
  }

  void _handleEngineError(String error, {required int engineGeneration}) {
    _recordNativeFailure(error, fromLog: false);
    if (_handleSubtitleDecoderError(error)) return;
    if (_lastSourceFailure != null) return;
    final fingerprint = _approvedRecoveryFingerprint(error);
    final diagnosticFingerprint = _engineDiagnosticFingerprint(error);
    // Warning text and error signals have independent bounded rate limits.
    // Otherwise a preceding native log can hide the terminal error event.
    if (_shouldWriteEngineFingerprint('error-$diagnosticFingerprint')) {
      _diagnostics.engineError(
        fingerprint: diagnosticFingerprint,
        generation: engineGeneration,
        duringOpen: _isStartupPhase(_state.phase),
      );
    }
    final completer = _readyCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.completeError(error);
      return;
    }
    if (_shouldDeferCacheSafetyError(engineGeneration)) {
      if (_cacheSafetyDeferredEngineErrorGeneration != engineGeneration) {
        _cacheSafetyDeferredEngineError = error;
        _cacheSafetyDeferredEngineErrorGeneration = engineGeneration;
      } else {
        _cacheSafetyDeferredEngineError ??= error;
      }
      _diagnostics.engineErrorSuppressedForCacheSafety();
      return;
    }
    if (_state.phase == PlaybackPhase.ready) {
      if (_requestRuntimeRecovery(
        error,
        progressiveFallback: _state.plan?.progressiveRequest != null,
      )) {
        return;
      }
      if (fingerprint != null &&
          session.hasUsed(
            AutomaticPlaybackOpenReason.runtimeSameMethodRecovery,
          )) {
        _setRuntimeRecoveryFailed(fingerprint);
        return;
      }
      _recordPlaybackFailure('engine', error: error);
      _setState(
        _state.copyWith(
          phase: PlaybackPhase.failed,
          isBuffering: false,
          errorMessage: friendlyPlaybackError(error),
        ),
      );
    }
  }

  void _handleEngineLog(String log) {
    _recordNativeFailure(log, fromLog: true);
    if (_handleSubtitleDecoderError(log)) return;
    if (_lastSourceFailure != null) return;
    final lower = log.toLowerCase();
    if (lower.contains('failed to create file cache') &&
        !_state.diskCacheFailureObserved) {
      _cacheEvidence.recordCacheCreate(PlaybackCacheCreateResult.failed);
      _diagnostics.cacheMpvCreateFailed();
      _setState(
        _state.copyWith(
          diskCacheFailureObserved: true,
          cacheRuntimeMode: PlaybackCacheRuntimeMode.unconfirmed,
          cacheFallbackReason:
              PlaybackCacheFallbackReason.actualModeUnconfirmed,
        ),
      );
      unawaited(
        _resolveObservedCacheFailure(
          _generation,
          _cacheFailureObservationGeneration,
        ),
      );
    }
    final fingerprint = _engineDiagnosticFingerprint(log);
    if (_shouldWriteEngineFingerprint(fingerprint)) {
      if (fingerprint == 'playlist_restart') {
        _playerDiagnostic(
          'event=playback_playlist_restart completed=${_state.isCompleted} lastAction=$_lastAction',
          warning: true,
        );
      }
      DiagnosticLog.instance.warning(
        'libmpv',
        'event=libmpv_log fingerprint=$fingerprint message=$log',
      );
    }
    if ((_state.phase == PlaybackPhase.ready ||
            _state.phase == PlaybackPhase.recoveryPending ||
            _state.phase == PlaybackPhase.recovering) &&
        _requestRuntimeRecovery(log)) {
      return;
    }

    if (_startupFailureSignaled || !_isStartupPhase(_state.phase)) return;
    if (!_isFatalStartupLog(lower)) return;

    final completer = _readyCompleter;
    if (completer == null || completer.isCompleted) return;
    _startupFailureSignaled = true;
    completer.completeError(log);
  }

  Future<void> _resolveObservedCacheFailure(
    int token,
    int observationGeneration,
  ) async {
    final cacheEngine = engine is PlaybackCacheEngine
        ? engine as PlaybackCacheEngine
        : null;
    PlaybackCacheEngineSnapshot? snapshot;
    try {
      snapshot = cacheEngine == null
          ? null
          : await _withDeadline(
              cacheEngine.readCacheSnapshot(),
              cacheCleanupTimeout,
              PlaybackOperationTimeoutKind.cacheSnapshotRead,
            );
    } catch (_) {
      snapshot = null;
    }
    if (!_isCurrent(token) ||
        observationGeneration != _cacheFailureObservationGeneration) {
      return;
    }
    if (snapshot == null && !_cacheSnapshotUnavailableLogged) {
      _cacheEvidence.recordCacheSnapshotUnavailable();
      _cacheSnapshotUnavailableLogged = true;
      _diagnostics.cacheSnapshotUnavailable();
    }
    final mode = snapshot?.cacheOnDisk == false
        ? PlaybackCacheRuntimeMode.memoryFallback
        : (snapshot?.fileCacheBytes ?? 0) > 0
        ? PlaybackCacheRuntimeMode.disk
        : PlaybackCacheRuntimeMode.unconfirmed;
    final reason = switch (mode) {
      PlaybackCacheRuntimeMode.disk => PlaybackCacheFallbackReason.none,
      PlaybackCacheRuntimeMode.memoryFallback =>
        PlaybackCacheFallbackReason.mpvCacheCreateFailed,
      _ => PlaybackCacheFallbackReason.actualModeUnconfirmed,
    };
    _setState(
      _state.copyWith(
        cacheSnapshot: snapshot,
        clearCacheSnapshot: snapshot == null,
        cacheRuntimeMode: mode,
        cacheFallbackReason: reason,
      ),
    );
  }

  Future<void> _startCacheMonitoring(int token) async {
    await _stopCacheCoordinator();
    _throwIfStale(token);
    final cacheEngine = engine is PlaybackCacheEngine
        ? engine as PlaybackCacheEngine
        : null;
    final profile = _state.cacheProfile;
    final cacheSession = _cacheSession;
    if (cacheEngine == null ||
        profile == null ||
        cacheSession == null ||
        _state.cacheRuntimeMode != PlaybackCacheRuntimeMode.disk) {
      return;
    }
    late final PlaybackCacheCoordinator coordinator;
    coordinator = PlaybackCacheCoordinator(
      engine: cacheEngine,
      storage: cacheStorage,
      session: cacheSession,
      profile: profile,
      mediaBitrate: _state.plan?.bitrate,
      committedPosition: () => _state.position,
      generation: token,
      isGenerationCurrent: _isCurrent,
      playbackItemSessionIdentity: session.id,
      isReadIdentityCurrent: (identity) =>
          identity.sessionIdentity == session.id &&
          identical(identity.engineIdentity, engine) &&
          _isCurrent(identity.operationGeneration),
      onObservation: (observation) {
        if (_disposed ||
            !_isCurrent(token) ||
            !identical(_cacheCoordinator, coordinator)) {
          return;
        }
        if (observation.engineSnapshot == null &&
            !_cacheSnapshotUnavailableLogged) {
          _cacheEvidence.recordCacheSnapshotUnavailable();
          _cacheSnapshotUnavailableLogged = true;
          _diagnostics.cacheSnapshotUnavailable();
        }
        _setState(
          _state.copyWith(
            cacheSnapshot: observation.engineSnapshot,
            clearCacheSnapshot: observation.engineSnapshot == null,
            cacheObservation: observation,
          ),
        );
        final evidenceObservation = _cacheEvidenceObservation(observation);
        _cacheEvidence.observe(evidenceObservation);
      },
      onSafetyReopen: _handleCacheSafetyReopen,
      statePollInterval: cacheStatePollInterval,
      spacePollInterval:
          profile.readAheadStrategy == PlaybackCacheReadAheadStrategy.mediaEnd
          ? const Duration(seconds: 2)
          : cacheSpacePollInterval,
      mediaDuration: _state.plan?.duration,
    );
    _cacheCoordinator = coordinator;
    try {
      await _withDeadline(
        coordinator.start(),
        cacheCleanupTimeout,
        PlaybackOperationTimeoutKind.cacheMonitorStart,
      );
    } catch (error) {
      if (identical(_cacheCoordinator, coordinator)) {
        _cacheCoordinator = null;
      }
      coordinator.cancel();
      if (_isCurrent(token)) {
        if (!_cacheSnapshotUnavailableLogged) {
          _cacheEvidence.recordCacheSnapshotUnavailable();
          _cacheSnapshotUnavailableLogged = true;
          _diagnostics.cacheSnapshotUnavailable();
        }
        _setState(
          _state.copyWith(
            cacheRuntimeMode: PlaybackCacheRuntimeMode.unconfirmed,
            cacheFallbackReason:
                PlaybackCacheFallbackReason.actualModeUnconfirmed,
            clearCacheObservation: true,
          ),
        );
      }
      DiagnosticLog.instance.warning(
        'playback-cache',
        'event=playback_cache_monitor_start_failed '
            'errorType=${error.runtimeType}',
      );
    }
    _throwIfStale(token);
  }

  Future<void> _stopCacheCoordinator({bool flushEvidence = true}) async {
    final coordinator = _cacheCoordinator;
    _cacheCoordinator = null;
    if (coordinator == null) {
      if (flushEvidence) _flushCacheEvidenceObservation();
      return;
    }
    try {
      await _withDeadline(
        coordinator.stop(),
        cacheCleanupTimeout,
        PlaybackOperationTimeoutKind.cacheCleanup,
      );
    } catch (error) {
      DiagnosticLog.instance.warning(
        'playback-cache',
        'event=playback_cache_monitor_stop_failed '
            'errorType=${error.runtimeType}',
      );
    } finally {
      if (flushEvidence) _flushCacheEvidenceObservation();
    }
  }

  void _cancelCacheCoordinator() {
    final coordinator = _cacheCoordinator;
    _cacheCoordinator = null;
    coordinator?.cancel();
  }

  Future<void> _handleCacheSafetyReopen(
    PlaybackCacheSafetyReason safetyReason,
  ) {
    if (_disposed || _shuttingDown || _engineDisposed) {
      return Future<void>.value();
    }
    _cacheEvidence.recordReopen(_reopenReason(safetyReason));
    if (!_tryReserveAutomaticOpen(
      AutomaticPlaybackOpenReason.cacheSafetyReopen,
    )) {
      return Future<void>.value();
    }
    _recordCacheSafetyDiagnostic(safetyReason);
    _forcedCacheFallbackReason = switch (safetyReason) {
      PlaybackCacheSafetyReason.budget =>
        PlaybackCacheFallbackReason.sessionBudgetReached,
      PlaybackCacheSafetyReason.lowSpace =>
        PlaybackCacheFallbackReason.lowSpace,
      PlaybackCacheSafetyReason.memoryPressure =>
        PlaybackCacheFallbackReason.memoryPressure,
    };
    final errorSuppressionGeneration = _generation;
    _beginCacheSafetyErrorSuppression(errorSuppressionGeneration);
    _cacheSafetyReopenPendingCount++;
    if (_state.phase == PlaybackPhase.ready) {
      _setState(
        _state.copyWith(
          isBuffering: true,
          statusMessage: '正在调整缓存…',
          clearError: true,
        ),
      );
    }
    final operation = _operationCoordinator.runControlOperation(
      priority: PlaybackControlOperationPriority.cacheSafety,
      operation: (lease) async {
        if (_disposed || _shuttingDown || _engineDisposed || !lease.isCurrent) {
          return;
        }
        await _performCacheSafetyReopen(lease).timeout(
          recoveryPolicy.recoveryAttemptTimeout,
          onTimeout: () {
            if (!lease.isCurrent || _disposed || _shuttingDown) return;
            _recordPlaybackFailure('cache', reason: 'cache_reopen_timeout');
            _invalidateCurrentControllerOperation();
            _setState(
              _state.copyWith(
                phase: PlaybackPhase.failed,
                isBuffering: false,
                errorMessage: '缓存调整失败，请返回后重试',
                clearStatus: true,
              ),
            );
          },
        );
      },
    );
    return operation.whenComplete(() {
      if (_cacheSafetyReopenPendingCount > 0) {
        _cacheSafetyReopenPendingCount--;
      }
      _clearCacheSafetyErrorSuppressionIfIdle(errorSuppressionGeneration);
    });
  }

  void _beginCacheSafetyErrorSuppression(int generation) {
    if (_cacheSafetyErrorSuppressionGeneration == generation) return;
    _cacheSafetyErrorSuppressionGeneration = generation;
    _cacheSafetyDeferredEngineError = null;
    _cacheSafetyDeferredEngineErrorGeneration = null;
    _cacheSafetyDeferredSourceFailure = null;
    _cacheSafetyDeferredSourceFailureGeneration = null;
  }

  bool _shouldDeferCacheSafetyError(int engineGeneration) =>
      _state.phase == PlaybackPhase.ready &&
      engineGeneration == _cacheSafetyErrorSuppressionGeneration &&
      (_memoryPressureHandlingCount > 0 || _cacheSafetyReopenPendingCount > 0);

  void _clearCacheSafetyErrorSuppressionIfIdle(int generation) {
    if (_memoryPressureHandlingCount == 0 &&
        _cacheSafetyReopenPendingCount == 0 &&
        _cacheSafetyErrorSuppressionGeneration == generation) {
      _cacheSafetyErrorSuppressionGeneration = null;
      final deferredError =
          _cacheSafetyDeferredEngineErrorGeneration == generation
          ? _cacheSafetyDeferredEngineError
          : null;
      final deferredSourceFailure =
          _cacheSafetyDeferredSourceFailureGeneration == generation
          ? _cacheSafetyDeferredSourceFailure
          : null;
      _cacheSafetyDeferredEngineError = null;
      _cacheSafetyDeferredEngineErrorGeneration = null;
      _cacheSafetyDeferredSourceFailure = null;
      _cacheSafetyDeferredSourceFailureGeneration = null;
      if (_generation == generation &&
          _state.phase == PlaybackPhase.ready &&
          !_disposed &&
          !_shuttingDown) {
        if (deferredSourceFailure != null) {
          // The event was already deduplicated when deferred. Replay its typed
          // policy directly rather than dropping it as a duplicate, and prefer
          // it over a less specific native error from the same failed input.
          _applySourceFailure(deferredSourceFailure);
        } else if (deferredError != null) {
          _handleEngineError(deferredError, engineGeneration: generation);
        }
      }
    }
  }

  Future<void> _performCacheSafetyReopen(
    PlaybackControlOperationLease lease,
  ) async {
    _lastSourceFailure?.record(recoverable: true, recoveryExecuted: true);
    final position = _state.requestedPosition ?? _state.position;
    final retained = _state.plan?.usesControlledInput == true
        ? _state.plan
        : null;
    final preferences = subtitlePreferences;
    final subtitleIntent = preferences?.capturePendingSafetyIntent();
    try {
      _advanceGeneration();
      if (subtitleIntent != null) {
        // A different server default must not flash while rebinding the user's
        // pending choice. Only a fresh unique match may enable subtitles again.
        _desiredSubtitleSelection = const SubtitleSelection.disabled();
      }
      _progressTimer?.cancel();
      _cancelCacheCoordinator();
      if (!lease.isCurrent || _shuttingDown) return;
      _setState(
        _state.copyWith(
          isBuffering: true,
          statusMessage: '正在调整缓存…',
          cacheFallbackReason: _forcedCacheFallbackReason,
        ),
      );
      await _stopForControlledRestart(
        position,
        preserveReporting: retained != null,
      );
      if (!lease.isCurrent || _shuttingDown) return;
      await _cleanupCacheSessionSafely();
      if (_disposed || _shuttingDown || !lease.isCurrent) return;
      await _startPlayback(
        resumePosition: position,
        openingStatusMessage: '正在调整缓存…',
        preparedPlan: retained,
        continueReporting: retained != null,
      );
      if (!_disposed &&
          !_shuttingDown &&
          lease.isCurrent &&
          _state.phase == PlaybackPhase.failed) {
        _setState(
          _state.copyWith(errorMessage: '缓存调整失败，请返回后重试', clearStatus: true),
        );
      }
    } finally {
      preferences?.finishSafetyReopen(
        subtitleIntent,
        completed: lease.isCurrent,
      );
    }
  }

  Future<void> _stopForControlledRestart(
    Duration position, {
    bool preserveReporting = false,
    bool requireSettledStop = false,
  }) async {
    if (!preserveReporting) {
      try {
        await _withDeadline(
          reporter.stop(position),
          reporterTimeout,
          PlaybackOperationTimeoutKind.reporterStop,
        );
      } catch (_) {
        DiagnosticLog.instance.warning(
          'playback',
          'event=playback_reporter_stop_failed operation=controlled_restart',
        );
      }
    }
    try {
      await _withDeadline(
        _operationCoordinator.runTrackedNativeOperation(
          kind: PlaybackNativeOperationKind.stop,
          operation: engine.stop,
          barrierTimeout: stopTimeout,
        ),
        stopTimeout,
        PlaybackOperationTimeoutKind.engineStop,
      );
    } catch (_) {
      DiagnosticLog.instance.warning(
        'playback',
        'event=playback_engine_stop_failed operation=controlled_restart',
      );
      if (requireSettledStop) rethrow;
    }
  }

  Future<void> _runPropertyWrite(
    PlaybackEngine boundEngine,
    PlaybackEngineOperation operation,
  ) {
    if (!identical(engine, boundEngine) || _engineDisposed || _retiring) {
      return Future<void>.value();
    }
    return _operationCoordinator.runTrackedNativeOperation(
      kind: PlaybackNativeOperationKind.propertyWrite,
      operation: operation,
      barrierTimeout: propertyWriteTimeout,
    );
  }

  Future<void> _restoreEnginePresentation(int token) async {
    final boundEngine = engine;
    await _runPropertyWrite(
      boundEngine,
      () => boundEngine.setRate(_desiredPlaybackRate),
    );
    _throwIfStale(token);
    await _runPropertyWrite(
      boundEngine,
      () => boundEngine.setAudioDelay(_desiredAudioDelay),
    );
    _throwIfStale(token);
    await _runPropertyWrite(
      boundEngine,
      () => boundEngine.setSubtitleDelay(_desiredSubtitleDelay),
    );
    _throwIfStale(token);
    final style = _desiredSubtitleStyle;
    if (style == null) return;
    await _runPropertyWrite(
      boundEngine,
      () => boundEngine.configureSubtitleStyle(
        fontSize: style.fontSize,
        color: style.color,
        outlineColor: style.outlineColor,
        position: style.position,
      ),
    );
    _throwIfStale(token);
  }

  void _recordExecutedSeek() {
    _lastExecutedSeekAt = _clock();
    _stablePlaybackSince = null;
    _lastStabilityPosition = _state.position;
    _seekBecameStable = false;
  }

  void _updateReadAheadAnchorAfterExecutedSeek(Duration committedPosition) {
    final profile = _state.cacheProfile;
    if (profile == null ||
        profile.readAheadStrategy != PlaybackCacheReadAheadStrategy.mediaEnd) {
      return;
    }
    final candidate = committedPosition < Duration.zero
        ? Duration.zero
        : committedPosition;
    if (candidate >= profile.readAheadAnchor) return;
    final updatedProfile = profile.copyWith(readAheadAnchor: candidate);
    _setState(_state.copyWith(cacheProfile: updatedProfile));
    _cacheCoordinator?.lowerReadAheadAnchor(candidate);
  }

  void _injectApprovedSeekFailureIfPending() {
    if (!_testSeekFailurePending || _state.phase != PlaybackPhase.ready) return;
    _testSeekFailurePending = false;
    _handleEngineError('partial file', engineGeneration: _generation);
  }

  void _updateStablePlayback(Duration position) {
    final lastSeek = _lastExecutedSeekAt;
    if (lastSeek == null || _seekBecameStable) {
      _lastStabilityPosition = position;
      return;
    }
    final now = _clock();
    if (now.difference(lastSeek) > recoveryPolicy.seekRecoveryWindow ||
        !_state.isPlaying ||
        _state.isBuffering) {
      _stablePlaybackSince = null;
      _lastStabilityPosition = position;
      return;
    }
    final previous = _lastStabilityPosition;
    _lastStabilityPosition = position;
    if (previous == null || position <= previous) {
      _stablePlaybackSince = null;
      return;
    }
    final stableSince = _stablePlaybackSince ?? now;
    _stablePlaybackSince = stableSince;
    if (now.difference(stableSince) >= recoveryPolicy.stablePlaybackWindow) {
      _seekBecameStable = true;
    }
  }

  bool _requestRuntimeRecovery(
    String rawFailure, {
    bool progressiveFallback = false,
  }) {
    final fingerprint = _approvedRecoveryFingerprint(rawFailure);
    if (fingerprint == null) return false;
    if (_state.phase == PlaybackPhase.recoveryPending ||
        _state.phase == PlaybackPhase.recovering) {
      return true;
    }
    if (_state.phase != PlaybackPhase.ready || _disposed || _shuttingDown) {
      return false;
    }
    final plan = _state.plan;
    final lastSeek = _lastExecutedSeekAt;
    if (plan == null) return false;
    if (progressiveFallback) {
      if (plan.progressiveRequest == null ||
          !plan.progressiveRequest!.sessionActive ||
          !plan.progressiveRequest!.allowsNativeFallback ||
          _progressiveInputDisabled ||
          session.hasUsed(
            AutomaticPlaybackOpenReason.progressiveInputFallback,
          )) {
        return false;
      }
    } else if ((!plan.isSourceDirect &&
            plan.transportKind != PlaybackTransportKind.progressiveHttp) ||
        lastSeek == null ||
        _seekBecameStable ||
        session.hasUsed(
          AutomaticPlaybackOpenReason.runtimeSameMethodRecovery,
        )) {
      return false;
    }
    final now = _clock();
    if (!progressiveFallback &&
        now.difference(lastSeek!) > recoveryPolicy.seekRecoveryWindow) {
      return false;
    }
    final lastFingerprint = _recoveryFingerprintLastSeen[fingerprint];
    if (lastFingerprint != null &&
        now.difference(lastFingerprint) <
            recoveryPolicy.fingerprintDedupeWindow) {
      return true;
    }
    _recoveryFingerprintLastSeen[fingerprint] = now;
    _pendingRecoveryFingerprint = fingerprint;
    _pendingProgressiveFallback = progressiveFallback;
    _stablePlaybackSince = null;
    _setState(
      _state.copyWith(
        phase: PlaybackPhase.recoveryPending,
        isBuffering: true,
        statusMessage: '正在恢复播放…',
        clearError: true,
      ),
    );
    _diagnostics.seekRecovery(
      PlaybackRecoveryDiagnosticEvent.pending,
      fingerprint: fingerprint,
    );
    if (!_lifecycleSuspended) _scheduleRuntimeRecovery();
    return true;
  }

  void _scheduleRuntimeRecovery() {
    if (_runtimeRecoveryScheduled ||
        _pendingRecoveryFingerprint == null ||
        _disposed ||
        _shuttingDown ||
        _lifecycleSuspended) {
      return;
    }
    _runtimeRecoveryScheduled = true;
    final fingerprint = _pendingRecoveryFingerprint!;
    final progressiveFallback = _pendingProgressiveFallback;
    unawaited(
      _operationCoordinator
          .runControlOperation(
            priority: PlaybackControlOperationPriority.runtimeRecovery,
            operation: (lease) async {
              try {
                await _performRuntimeRecovery(lease, fingerprint).timeout(
                  recoveryPolicy.recoveryAttemptTimeout,
                  onTimeout: () {
                    if (!lease.isCurrent || _disposed || _shuttingDown) return;
                    if (progressiveFallback) {
                      _failProgressiveRecovery(fingerprint);
                    } else {
                      _invalidateCurrentControllerOperation();
                      _setRuntimeRecoveryFailed(fingerprint);
                    }
                  },
                );
              } catch (_) {
                if (lease.isCurrent && !_disposed && !_shuttingDown) {
                  if (progressiveFallback) {
                    _failProgressiveRecovery(fingerprint);
                  } else {
                    _invalidateCurrentControllerOperation();
                    _setRuntimeRecoveryFailed(fingerprint);
                  }
                }
              }
            },
          )
          .whenComplete(() => _runtimeRecoveryScheduled = false),
    );
  }

  Future<void> _performRuntimeRecovery(
    PlaybackControlOperationLease lease,
    PlaybackRecoveryFingerprint fingerprint,
  ) async {
    if (_pendingRecoveryFingerprint != fingerprint ||
        _disposed ||
        _shuttingDown ||
        _lifecycleSuspended ||
        !lease.isCurrent) {
      _recordRuntimeRecoveryCancelled();
      return;
    }
    _pendingRecoveryFingerprint = null;
    final progressiveFallback = _pendingProgressiveFallback;
    _pendingProgressiveFallback = false;
    final plan = _state.plan;
    if (plan == null ||
        !_tryReserveAutomaticOpen(
          progressiveFallback
              ? AutomaticPlaybackOpenReason.progressiveInputFallback
              : AutomaticPlaybackOpenReason.runtimeSameMethodRecovery,
        )) {
      _setRuntimeRecoveryFailed(fingerprint);
      return;
    }
    final fallbackRequest = progressiveFallback
        ? plan.progressiveRequest
        : null;
    if (progressiveFallback) {
      if (fallbackRequest == null) {
        _setRuntimeRecoveryFailed(fingerprint);
        return;
      }
      _requireProgressiveFallback(fallbackRequest);
    }
    _lastSourceFailure?.record(recoverable: true, recoveryExecuted: true);
    final position = _state.requestedPosition ?? _state.position;
    final wasTranscoding = plan.method == PlayMethod.transcode;
    if (progressiveFallback) _progressiveInputDisabled = true;
    final retained = progressiveFallback
        ? _withoutProgressiveInput(plan)
        : plan.usesControlledInput
        ? plan
        : null;
    _advanceGeneration();
    _progressTimer?.cancel();
    _cancelCacheCoordinator();
    _setState(
      _state.copyWith(
        phase: PlaybackPhase.recovering,
        isBuffering: true,
        statusMessage: '正在恢复播放…',
        clearError: true,
      ),
    );
    _diagnostics.seekRecovery(
      PlaybackRecoveryDiagnosticEvent.started,
      fingerprint: fingerprint,
    );
    await _stopForControlledRestart(
      position,
      preserveReporting: retained != null,
      requireSettledStop: progressiveFallback,
    );
    if (!lease.isCurrent || _disposed || _shuttingDown) {
      _recordRuntimeRecoveryCancelled();
      return;
    }
    await _cleanupCacheSessionSafely();
    if (_disposed || _shuttingDown || !lease.isCurrent) {
      _recordRuntimeRecoveryCancelled();
      return;
    }
    if (fallbackRequest != null) _requireProgressiveFallback(fallbackRequest);
    if (_lifecycleSuspended) {
      if (progressiveFallback) {
        // The one-shot allowance was already consumed and the old input stopped.
        // Retain a generation-bound continuation instead of losing the reopen
        // or attempting to consume the allowance a second time after resume.
        _deferredProgressiveFallback = (
          plan: retained!,
          request: fallbackRequest!,
          position: position,
          generation: _generation,
        );
        _setState(_state.copyWith(phase: PlaybackPhase.recoveryPending));
      } else {
        _recordRuntimeRecoveryCancelled();
      }
      return;
    }
    await _startPlayback(
      resumePosition: position,
      forceTranscodeInitially: wasTranscoding,
      transcodeFallbackReason:
          AutomaticPlaybackOpenReason.runtimeTranscodeRecovery,
      openingStatusMessage: '正在恢复播放…',
      preparedPlan: retained,
      continueReporting: retained != null,
    );
    if (_disposed || _shuttingDown || !lease.isCurrent) {
      _recordRuntimeRecoveryCancelled();
      return;
    }
    if (_state.phase == PlaybackPhase.ready) {
      _diagnostics.seekRecovery(
        PlaybackRecoveryDiagnosticEvent.succeeded,
        fingerprint: fingerprint,
      );
      _cacheEvidence.recordRuntimeRecovery(
        PlaybackCacheRuntimeRecovery.succeeded,
      );
      return;
    }
    _setRuntimeRecoveryFailed(fingerprint);
  }

  void _failProgressiveRecovery(PlaybackRecoveryFingerprint? fingerprint) {
    // A timed-out open may still complete natively. Revoke output permission
    // immediately, so its late completion cannot restart audio/video.
    final quiescence = quiesce();
    _setRuntimeRecoveryFailed(fingerprint);
    unawaited(_awaitQuiescenceSafely(quiescence));
  }

  void _setRuntimeRecoveryFailed(PlaybackRecoveryFingerprint? fingerprint) {
    if (_disposed || _shuttingDown) return;
    _recordPlaybackFailure('recovery', reason: 'recovery_failed');
    _setState(
      _state.copyWith(
        phase: PlaybackPhase.failed,
        isBuffering: false,
        errorMessage: '播放连接异常，自动恢复失败，请返回后重试',
        clearStatus: true,
      ),
    );
    _diagnostics.seekRecovery(
      PlaybackRecoveryDiagnosticEvent.failed,
      fingerprint: fingerprint,
    );
    _cacheEvidence.recordRuntimeRecovery(PlaybackCacheRuntimeRecovery.failed);
  }

  void _recordRuntimeRecoveryCancelled() {
    if (_cacheEvidence.isFinalized) return;
    _cacheEvidence.recordRuntimeRecovery(
      PlaybackCacheRuntimeRecovery.cancelled,
    );
  }

  static PlaybackRecoveryFingerprint? _approvedRecoveryFingerprint(
    String failure,
  ) {
    final normalized = failure.toLowerCase();
    if (normalized.contains('seek failed')) {
      return PlaybackRecoveryFingerprint.seekFailed;
    }
    if (normalized.contains('partial file')) {
      return PlaybackRecoveryFingerprint.partialFile;
    }
    if (normalized.contains('input/output error') ||
        normalized.contains('i/o error')) {
      return PlaybackRecoveryFingerprint.inputOutputError;
    }
    if (normalized.contains('error reading packet')) {
      return PlaybackRecoveryFingerprint.packetReadError;
    }
    return null;
  }

  void _createOperationCoordinator() {
    _operationCoordinator = PlaybackOperationCoordinator(
      sessionId: session.id,
      seekEngine: engine.seek,
      clampTarget: _clampToDuration,
      onRequestedPositionChanged: _handleRequestedPositionChanged,
      onControlOperationInvalidated: _invalidateCurrentControllerOperation,
      isSessionCurrent: (candidate) =>
          identical(candidate, session.id) && !_disposed && !_shuttingDown,
      seekCallTimeout: seekCallTimeout,
      seekSettleTimeout: resumeVerificationTimeout,
      nativeOperationTimeouts: PlaybackNativeOperationTimeouts(
        open: openTimeout,
        sourceOpen: sourceOpenTimeout,
        play: playPauseTimeout,
        pause: playPauseTimeout,
        seek: seekCallTimeout,
        stop: stopTimeout,
        propertyWrite: propertyWriteTimeout,
        lifecycleQuiesce: lifecycleQuiesceTimeout,
        retirementQuiesce: retirementQuiesceTimeout,
        dispose: disposeTimeout,
        shutdownBarrier: shutdownBarrierTimeout,
      ),
    );
  }

  void _invalidateCurrentControllerOperation() {
    _advanceGeneration();
    final completer = _readyCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.completeError(const _PlaybackCancelled());
    }
  }

  static bool _isStartupPhase(PlaybackPhase phase) =>
      phase == PlaybackPhase.opening ||
      phase == PlaybackPhase.waitingForReady ||
      phase == PlaybackPhase.retryingWithTranscode;

  static bool _isFatalStartupLog(String lower) {
    if (lower.contains('failed to resolve hostname') ||
        lower.contains('no address associated with hostname') ||
        lower.contains('unknown host')) {
      return true;
    }
    if (lower.contains('inflate return value') &&
        lower.contains('incorrect header check')) {
      return true;
    }
    if (lower.contains('failed to open http://') ||
        lower.contains('failed to open https://')) {
      return true;
    }
    return lower.contains('http error 4') ||
        lower.contains('http error 5') ||
        lower.contains('server returned 4') ||
        lower.contains('server returned 5');
  }

  static String _engineLogFingerprint(String lower) {
    if (lower.contains('inflate return value')) return 'http-inflate';
    if (lower.contains('log message buffer overflow')) return 'log-overflow';
    if (lower.contains('failed to resolve hostname')) return 'dns-resolution';
    if (lower.contains('failed to open http')) return 'http-open';
    return 'other';
  }

  static String _engineDiagnosticFingerprint(String value) {
    final fingerprint =
        _approvedRecoveryFingerprint(value)?.code ??
        _engineLogFingerprint(value.toLowerCase());
    if (fingerprint != 'other') return fingerprint;
    if (value.contains('playlist-pos') &&
        value.contains('currently restarts')) {
      return 'playlist_restart';
    }
    return NativeFailureEvidence.classify(value);
  }

  bool _isCurrentEngine(int token, PlaybackEngine boundEngine) =>
      _isCurrent(token) && identical(engine, boundEngine);

  void _throwIfCurrentEngine(int token, PlaybackEngine boundEngine) {
    if (_isCurrentEngine(token, boundEngine)) return;
    _diagnostics.subtitleApplySkippedStale(generation: token);
    throw const _PlaybackCancelled();
  }

  bool _isAudioApplied(
    int streamIndex,
    int token,
    PlaybackEngine boundEngine,
  ) =>
      _state.audioSelectionStatus == AudioSelectionStatus.applied &&
      _state.appliedAudioStreamIndex == streamIndex &&
      _isCurrentEngine(token, boundEngine) &&
      identical(_appliedAudioEngine, boundEngine);

  bool _isSubtitleApplied(
    SubtitleSelection selection,
    int token,
    PlaybackEngine boundEngine,
  ) {
    if (!_isCurrentEngine(token, boundEngine) ||
        !identical(_appliedSubtitleEngine, boundEngine) ||
        _state.desiredSubtitleSelection.inputEpoch != _subtitleInputEpoch ||
        _state.subtitleApplicationGeneration != token) {
      return false;
    }
    if (selection.isDisabled) {
      return _state.subtitleSelectionStatus == SubtitleSelectionStatus.disabled;
    }
    if (selection.target case final NativeSubtitleTrack target) {
      return _isSubtitleBindingCurrent(target.binding) &&
          _state.subtitleSelectionStatus ==
              SubtitleSelectionStatus.appliedEmbedded &&
          _state.appliedNativeSubtitleId == target.track.id;
    }
    if (selection.source == SubtitleSelectionSource.explicit ||
        selection.source == SubtitleSelectionSource.localExternal) {
      return (_state.subtitleSelectionStatus ==
                  SubtitleSelectionStatus.appliedEmbedded ||
              _state.subtitleSelectionStatus ==
                  SubtitleSelectionStatus.appliedExternal ||
              _state.subtitleSelectionStatus ==
                  SubtitleSelectionStatus.appliedServer) &&
          _state.appliedSubtitleStreamIndex == selection.streamIndex;
    }
    return _state.subtitleSelectionStatus == SubtitleSelectionStatus.disabled ||
        _state.subtitleSelectionStatus == SubtitleSelectionStatus.appliedNone ||
        _state.subtitleSelectionStatus ==
            SubtitleSelectionStatus.appliedEmbedded ||
        _state.subtitleSelectionStatus ==
            SubtitleSelectionStatus.appliedExternal ||
        _state.subtitleSelectionStatus == SubtitleSelectionStatus.appliedServer;
  }

  bool _isCurrentSubtitleSelection(
    SubtitleSelection selection,
    int token,
    PlaybackEngine boundEngine,
  ) =>
      _isCurrentEngine(token, boundEngine) &&
      _desiredSubtitleSelection.requestRevision == selection.requestRevision &&
      selection.inputEpoch == _subtitleInputEpoch;

  void _throwIfCurrentSubtitleSelection(
    SubtitleSelection selection,
    int token,
    PlaybackEngine boundEngine,
  ) {
    if (_isCurrentSubtitleSelection(selection, token, boundEngine)) return;
    _diagnostics.subtitleApplySkippedStale(generation: token);
    throw const _PlaybackCancelled();
  }

  void _markAudioApplied(
    int streamIndex,
    int token,
    PlaybackEngine boundEngine,
  ) {
    if (!_isCurrentEngine(token, boundEngine)) return;
    _appliedAudioEngine = boundEngine;
    _setState(
      _state.copyWith(
        audioSelectionStatus: AudioSelectionStatus.applied,
        appliedAudioStreamIndex: streamIndex,
      ),
    );
  }

  bool _markSubtitleApplied({
    required SubtitleSelection selection,
    required SubtitleSelectionStatus status,
    required AppliedSubtitleKind kind,
    required int? streamIndex,
    required int token,
    required PlaybackEngine boundEngine,
    String? nativeCodec,
  }) {
    if (!_isCurrentSubtitleSelection(selection, token, boundEngine)) {
      return false;
    }
    if (_nativeSubtitleFailureRevision == selection.requestRevision) {
      return false;
    }
    nativeCodec ??= boundEngine is SubtitleCodecProvider
        ? (boundEngine as SubtitleCodecProvider).activeSubtitleCodec
        : null;
    _appliedSubtitleEngine = boundEngine;
    _setState(
      _state.copyWith(
        desiredSubtitleSelection: selection,
        subtitleSelectionStatus: status,
        appliedSubtitleKind: kind,
        actualSubtitleCodec: nativeCodec,
        clearActualSubtitleCodec: nativeCodec == null,
        appliedNativeSubtitleId: selection.target is NativeSubtitleTrack
            ? (selection.target as NativeSubtitleTrack).track.id
            : null,
        clearAppliedNativeSubtitleId: selection.target is! NativeSubtitleTrack,
        appliedSubtitleStreamIndex: streamIndex,
        clearAppliedSubtitleStreamIndex: streamIndex == null,
        subtitleApplicationGeneration: token,
        clearSubtitleSelectionError: true,
      ),
    );
    // Listeners may synchronously fail this decoder or request a new selection.
    // Only the still-confirmed operation may publish success or update reporting.
    return _isCurrentSubtitleSelection(selection, token, boundEngine) &&
        _nativeSubtitleFailureRevision != selection.requestRevision &&
        _state.subtitleSelectionStatus == status &&
        _isSubtitleApplied(selection, token, boundEngine);
  }

  void _markSubtitleFailed({
    required SubtitleSelection selection,
    required int token,
    required PlaybackEngine boundEngine,
    required Object error,
    int? streamIndex,
  }) {
    if (!_isCurrentSubtitleSelection(selection, token, boundEngine)) {
      _diagnostics.subtitleApplySkippedStale(generation: token);
      return;
    }
    _appliedSubtitleEngine = null;
    _setState(
      _state.copyWith(
        subtitleSelectionStatus: SubtitleSelectionStatus.failed,
        appliedSubtitleKind: AppliedSubtitleKind.none,
        clearAppliedSubtitleStreamIndex: true,
        clearAppliedNativeSubtitleId: true,
        subtitleApplicationGeneration: token,
        subtitleProblem: SubtitleProblem.classify(error),
        subtitleSelectionError: SubtitleProblem.classify(error).message,
      ),
    );
    _diagnostics.subtitleApplyFailed(
      selectionSource: selection.source.name,
      subtitleKind: 'embedded_or_external',
      streamIndex: streamIndex ?? selection.streamIndex,
      generation: token,
      error: error,
    );
  }

  void _markSubtitleWaitingForTracks({
    required SubtitleSelection selection,
    required int token,
    required PlaybackEngine boundEngine,
  }) {
    if (!_isCurrentSubtitleSelection(selection, token, boundEngine)) return;
    _appliedSubtitleEngine = null;
    _setState(
      _state.copyWith(
        desiredSubtitleSelection: selection,
        subtitleSelectionStatus: SubtitleSelectionStatus.waitingForTracks,
        appliedSubtitleKind: AppliedSubtitleKind.none,
        clearAppliedSubtitleStreamIndex: true,
        clearAppliedNativeSubtitleId: true,
        subtitleApplicationGeneration: token,
        clearSubtitleSelectionError: true,
      ),
    );
  }

  void _updateReporterSubtitlePlan(
    PlaybackPlan plan,
    SubtitleSelection selection,
    int? streamIndex,
  ) {
    final token = _generation;
    final boundEngine = engine;
    if (!_isCurrentSubtitleSelection(selection, token, boundEngine) ||
        _nativeSubtitleFailureRevision == selection.requestRevision ||
        !_isSubtitleApplied(selection, token, boundEngine)) {
      return;
    }
    final confirmedStatus = _state.subtitleSelectionStatus;
    final current = _state.plan;
    if (current == null ||
        current.mediaSourceId != plan.mediaSourceId ||
        current.playSessionId != plan.playSessionId) {
      return;
    }
    final appliedAudio = current.method == PlayMethod.directPlay
        ? current.copyWith(
            audioStreamIndex: _state.appliedAudioStreamIndex,
            clearAudioStreamIndex: _state.appliedAudioStreamIndex == null,
          )
        : current;
    final subtitleDisabled =
        selection.isDisabled ||
        (selection.source == SubtitleSelectionSource.serverDefault &&
            _state.subtitleSelectionStatus == SubtitleSelectionStatus.disabled);
    final updated = subtitleDisabled
        ? appliedAudio.copyWith(
            clearSubtitleStreamIndex: true,
            subtitleDisabled: true,
          )
        : appliedAudio.copyWith(
            clearSubtitleStreamIndex: streamIndex == null,
            subtitleStreamIndex: streamIndex,
            subtitleDisabled: false,
          );
    _setState(_state.copyWith(plan: updated));
    // The plan notification can also invalidate this confirmed selection.
    if (!_isCurrentSubtitleSelection(selection, token, boundEngine) ||
        _nativeSubtitleFailureRevision == selection.requestRevision ||
        _state.subtitleSelectionStatus != confirmedStatus ||
        !_isSubtitleApplied(selection, token, boundEngine) ||
        !identical(_state.plan, updated)) {
      return;
    }
    reporter.updatePlan(updated);
  }

  void _markExternalSubtitleApplied({
    required PlaybackPlan plan,
    required SubtitleSelection selection,
    required int streamIndex,
    required int token,
    required PlaybackEngine boundEngine,
  }) {
    if (!_markSubtitleApplied(
      selection: selection,
      status: SubtitleSelectionStatus.appliedExternal,
      kind: AppliedSubtitleKind.external,
      streamIndex: streamIndex,
      token: token,
      boundEngine: boundEngine,
    )) {
      return;
    }
    _diagnostics.subtitleApplied(
      selectionSource: selection.source.name,
      subtitleKind: 'external',
      streamIndex: streamIndex,
      generation: token,
      nativeCodec: _state.actualSubtitleCodec,
    );
    _updateReporterSubtitlePlan(plan, selection, streamIndex);
  }

  Future<void> _applySelectedDirectPlayTracks(
    PlaybackPlan plan,
    int token,
  ) async {
    final boundEngine = engine;
    final audioIndex = _selectedAudioStreamIndex ?? plan.audioStreamIndex;
    if (audioIndex != null) {
      final tracks = await _waitForTracks(
        audio: true,
        token: token,
        boundEngine: boundEngine,
      );
      _throwIfCurrentEngine(token, boundEngine);
      final track = _trackMapper.findByIndex(plan, 'audio', audioIndex);
      final engineId = track == null
          ? null
          : _trackMapper.engineTrackId(track, tracks);
      if (engineId == null) {
        // A default without positive mapping evidence must not force a new
        // server stream. Keep the engine default and report it as unapplied.
        _setState(
          _state.copyWith(
            audioSelectionStatus: AudioSelectionStatus.failed,
            clearAppliedAudioStreamIndex: true,
          ),
        );
      } else {
        await _runPropertyWrite(
          boundEngine,
          () => boundEngine.selectAudioTrack(engineId),
        );
        _throwIfCurrentEngine(token, boundEngine);
        _markAudioApplied(audioIndex, token, boundEngine);
      }
    } else if (_isCurrent(token)) {
      _setState(
        _state.copyWith(audioSelectionStatus: AudioSelectionStatus.applied),
      );
    }

    await _applyInitialSubtitles(plan, token, boundEngine);
  }

  Future<void> _applyInitialSubtitles(
    PlaybackPlan plan,
    int token,
    PlaybackEngine boundEngine,
  ) async {
    final index =
        _desiredSubtitleSelection.streamIndex ?? plan.subtitleStreamIndex;
    final track = index == null
        ? null
        : _trackMapper.findByIndex(plan, 'subtitle', index);
    if (track?.deliveryFor(plan) == SubtitleDelivery.external &&
        !_desiredSubtitleSelection.isDisabled &&
        subtitleLoader != null &&
        plan.transportKind != PlaybackTransportKind.offlineLocal) {
      // Network delivery must not block the video ready/resume path.
      unawaited(
        _applySubtitleSelection(plan, token, boundEngine).catchError((
          Object error,
        ) {
          if (error is! _PlaybackCancelled) throw error;
        }),
      );
    } else {
      await _applySubtitleSelection(plan, token, boundEngine);
    }
  }

  Future<void> _applySubtitleSelection(
    PlaybackPlan plan,
    int token,
    PlaybackEngine boundEngine,
  ) async {
    _throwIfCurrentEngine(token, boundEngine);
    if (_desiredSubtitleSelection.inputEpoch != _subtitleInputEpoch) {
      _desiredSubtitleSelection = _desiredSubtitleSelection;
    }
    final selection = _desiredSubtitleSelection;
    final existing = _subtitleApplication;
    if (existing != null &&
        identical(_subtitleApplicationEngine, boundEngine) &&
        identical(_subtitleApplicationSelection, selection) &&
        _subtitleApplicationGeneration == token) {
      await existing;
      return;
    }

    _setState(
      _state.copyWith(
        desiredSubtitleSelection: selection,
        subtitleSelectionStatus: SubtitleSelectionStatus.applying,
        clearAppliedNativeSubtitleId: true,
        clearSubtitleSelectionError: true,
      ),
    );
    final operation = _applySubtitleSelectionInternal(
      plan,
      selection,
      token,
      boundEngine,
    );
    _subtitleApplication = operation;
    _subtitleApplicationEngine = boundEngine;
    _subtitleApplicationSelection = selection;
    _subtitleApplicationGeneration = token;
    try {
      await operation;
    } finally {
      if (identical(_subtitleApplication, operation)) {
        _subtitleApplication = null;
        _subtitleApplicationEngine = null;
        _subtitleApplicationSelection = null;
        _subtitleApplicationGeneration = null;
      }
    }
  }

  Future<void> _applySubtitleSelectionInternal(
    PlaybackPlan plan,
    SubtitleSelection selection,
    int token,
    PlaybackEngine boundEngine,
  ) async {
    int? resolvedSubtitleIndex;
    try {
      _throwIfCurrentSubtitleSelection(selection, token, boundEngine);
      // Emby uses -1 to explicitly disable its default subtitle. Keep the
      // server-default preference while turning off any native auto selection.
      final serverDefaultDisabled =
          selection.source == SubtitleSelectionSource.serverDefault &&
          plan.subtitleStreamIndex == disabledSubtitleStreamIndex;
      resolvedSubtitleIndex = selection.isDisabled || serverDefaultDisabled
          ? null
          : selection.source != SubtitleSelectionSource.serverDefault
          ? selection.streamIndex
          : plan.subtitleStreamIndex;
      _diagnostics.subtitleApplyRequested(
        selectionSource: selection.source.name,
        subtitleKind: selection.isDisabled ? 'none' : 'embedded_or_external',
        streamIndex: resolvedSubtitleIndex,
        generation: token,
      );

      if (selection.isDisabled || serverDefaultDisabled) {
        await _runPropertyWrite(
          boundEngine,
          () => _submitSubtitleWrite(
            selection,
            token,
            boundEngine,
            () => boundEngine.selectSubtitleTrack(null),
          ),
        );
        _throwIfCurrentSubtitleSelection(selection, token, boundEngine);
        if (!_markSubtitleApplied(
          selection: selection,
          status: SubtitleSelectionStatus.disabled,
          kind: AppliedSubtitleKind.none,
          streamIndex: null,
          token: token,
          boundEngine: boundEngine,
        )) {
          return;
        }
        _diagnostics.subtitleDisabled(generation: token);
        _updateReporterSubtitlePlan(plan, selection, null);
        return;
      }

      if (selection.target case final NativeSubtitleTrack target) {
        void validate() {
          _throwIfCurrentSubtitleSelection(selection, token, boundEngine);
          if (!_isSubtitleBindingCurrent(target.binding) ||
              _state.subtitleTracks
                      .where(
                        (track) =>
                            TrackMapper.isRealTrack(track) &&
                            track.id == target.track.id,
                      )
                      .length !=
                  1) {
            throw const SubtitleSelectionFailure(
              SubtitleFailureReason.nativeTrackUnavailable,
            );
          }
        }

        validate();
        await _runPropertyWrite(
          boundEngine,
          () => _submitSubtitleWrite(selection, token, boundEngine, () {
            validate();
            return boundEngine.selectSubtitleTrack(target.track.id);
          }),
        );
        validate();
        if (!_markSubtitleApplied(
          selection: selection,
          status: SubtitleSelectionStatus.appliedEmbedded,
          kind: AppliedSubtitleKind.embedded,
          streamIndex: null,
          token: token,
          boundEngine: boundEngine,
          nativeCodec: target.track.codec,
        )) {
          return;
        }
        _diagnostics.subtitleApplied(
          selectionSource: selection.source.name,
          subtitleKind: 'native',
          streamIndex: null,
          generation: token,
          nativeCodec: target.track.codec,
          nativeId: target.track.id,
        );
        _updateReporterSubtitlePlan(plan, selection, null);
        return;
      }

      if (resolvedSubtitleIndex == null) {
        if (!_markSubtitleApplied(
          selection: selection,
          status: SubtitleSelectionStatus.appliedNone,
          kind: AppliedSubtitleKind.none,
          streamIndex: null,
          token: token,
          boundEngine: boundEngine,
        )) {
          return;
        }
        _diagnostics.subtitleApplied(
          selectionSource: selection.source.name,
          subtitleKind: 'none',
          streamIndex: null,
          generation: token,
        );
        _updateReporterSubtitlePlan(plan, selection, null);
        return;
      }

      final track = _trackMapper.findByIndex(
        plan,
        'subtitle',
        resolvedSubtitleIndex,
      );
      if (track == null) {
        if (plan.transportKind == PlaybackTransportKind.offlineLocal) {
          throw const SourceInputException('subtitle_missing');
        }
        throw const SubtitleSelectionFailure(
          SubtitleFailureReason.mappingUnconfirmed,
        );
      }
      final delivery = track.deliveryFor(plan);
      _diagnostics.subtitleDeliveryResolved(track, delivery);
      if (selection.target case final LocalExternalAsset target) {
        if (!_isSubtitleBindingCurrent(target.binding) ||
            plan.transportKind != PlaybackTransportKind.offlineLocal ||
            track.deliveryUrl == null ||
            resolver.resolveExternalUrl(track.deliveryUrl!) != target.uri) {
          throw const _PlaybackCancelled();
        }
      }
      if (delivery == SubtitleDelivery.encode) {
        if (plan.method == PlayMethod.directPlay ||
            plan.subtitleStreamIndex != resolvedSubtitleIndex) {
          throw const SubtitleSelectionFailure(
            SubtitleFailureReason.mappingUnconfirmed,
          );
        }
        if (!_markSubtitleApplied(
          selection: selection,
          status: SubtitleSelectionStatus.appliedServer,
          kind: AppliedSubtitleKind.server,
          streamIndex: resolvedSubtitleIndex,
          token: token,
          boundEngine: boundEngine,
        )) {
          return;
        }
        _diagnostics.subtitleApplied(
          selectionSource: selection.source.name,
          subtitleKind: 'encoded',
          streamIndex: resolvedSubtitleIndex,
          generation: token,
        );
        return;
      }
      if (delivery == SubtitleDelivery.unspecified) {
        throw const SubtitleSelectionFailure(
          SubtitleFailureReason.deliveryUnknown,
        );
      }
      if (delivery == SubtitleDelivery.hls ||
          delivery == SubtitleDelivery.unsupported) {
        throw const SubtitleSelectionFailure(
          SubtitleFailureReason.unsupportedDelivery,
        );
      }
      if (delivery == SubtitleDelivery.external) {
        if (track.deliveryUrl == null || track.deliveryUrl!.trim().isEmpty) {
          _diagnostics.subtitleMappingFailed(
            selectionSource: selection.source.name,
            subtitleKind: 'external',
            streamIndex: resolvedSubtitleIndex,
            generation: token,
            result: _trackMapper
                .match(track, _state.subtitleTracks)
                .asUnavailable(TrackMappingReason.externalLocationMissing),
            source: _trackMapper.sourceEvidence(plan, resolvedSubtitleIndex),
          );
          throw const SubtitleSelectionFailure(
            SubtitleFailureReason.externalLocationMissing,
          );
        }
        _throwIfCurrentSubtitleSelection(selection, token, boundEngine);
        final offline =
            plan.transportKind == PlaybackTransportKind.offlineLocal;
        if (offline &&
            resolver.resolveExternalUrl(track.deliveryUrl!).scheme != 'file') {
          throw const SubtitleSelectionFailure(
            SubtitleFailureReason.offlineNetworkForbidden,
          );
        }
        final loader = offline ? null : subtitleLoader;
        if (!offline && loader == null) {
          throw const SubtitleSelectionFailure(
            SubtitleFailureReason.externalLoaderUnavailable,
          );
        }
        if (loader != null) {
          final file = await loader.load(
            track.deliveryUrl!,
            itemId: item.id,
            sourceId: plan.mediaSourceId,
          );
          try {
            _throwIfCurrentSubtitleSelection(selection, token, boundEngine);
            _diagnostics.subtitleContentDetected(
              format: file.detectedFormat,
              streamIndex: resolvedSubtitleIndex,
              generation: token,
            );
            await _submitSubtitleWrite(selection, token, boundEngine, () async {
              _throwIfCurrentSubtitleSelection(selection, token, boundEngine);
              if (boundEngine is! PlaybackNativeResourceOwner) {
                throw StateError('Subtitle lease owner unavailable');
              }
              file.attached = true;
              (boundEngine as PlaybackNativeResourceOwner)
                  .retainUntilNativeDisposal(file.release);
              await boundEngine.loadExternalSubtitle(
                file.file.uri,
                title: track.title,
                language: track.language,
              );
            }).timeout(trackWaitTimeout);
            _throwIfCurrentSubtitleSelection(selection, token, boundEngine);
            _markExternalSubtitleApplied(
              plan: plan,
              selection: selection,
              streamIndex: resolvedSubtitleIndex,
              token: token,
              boundEngine: boundEngine,
            );
          } finally {
            if (!file.attached) await file.release();
          }
          return;
        }
        final externalLoad = _submitSubtitleWrite(
          selection,
          token,
          boundEngine,
          () async {
            final uri = resolver.resolveExternalUrl(track.deliveryUrl!);
            if (uri.scheme == 'file') {
              final file = File.fromUri(uri);
              if (!await file.exists()) {
                throw const SourceInputException('subtitle_missing');
              }
              if (await file.length() == 0) {
                throw const SourceInputException('subtitle_unreadable');
              }
            }
            _throwIfCurrentSubtitleSelection(selection, token, boundEngine);
            await boundEngine.loadExternalSubtitle(
              uri,
              title: track.title,
              language: track.language,
            );
          },
        );
        try {
          await externalLoad.timeout(
            trackWaitTimeout,
            onTimeout: () {
              _diagnostics.operationTimeout(
                PlaybackOperationTimeoutKind.subtitleTrackWait,
              );
              throw const _InitialSubtitleWaitTimedOut();
            },
          );
        } on _InitialSubtitleWaitTimedOut {
          _throwIfCurrentSubtitleSelection(selection, token, boundEngine);
          _markSubtitleWaitingForTracks(
            selection: selection,
            token: token,
            boundEngine: boundEngine,
          );
          _scheduleLateExternalSubtitle(
            plan: plan,
            selection: selection,
            streamIndex: resolvedSubtitleIndex,
            token: token,
            boundEngine: boundEngine,
            externalLoad: externalLoad,
          );
          return;
        }
        _throwIfCurrentSubtitleSelection(selection, token, boundEngine);
        _markExternalSubtitleApplied(
          plan: plan,
          selection: selection,
          streamIndex: resolvedSubtitleIndex,
          token: token,
          boundEngine: boundEngine,
        );
        return;
      }

      late final List<EngineTrack> tracks;
      try {
        tracks = await _waitForTracks(
          audio: false,
          token: token,
          boundEngine: boundEngine,
        );
      } on TimeoutException {
        _throwIfCurrentSubtitleSelection(selection, token, boundEngine);
        _markSubtitleWaitingForTracks(
          selection: selection,
          token: token,
          boundEngine: boundEngine,
        );
        _scheduleLateEmbeddedSubtitle(
          plan: plan,
          selection: selection,
          streamIndex: resolvedSubtitleIndex,
          token: token,
          boundEngine: boundEngine,
        );
        return;
      }
      _throwIfCurrentSubtitleSelection(selection, token, boundEngine);
      final context = boundEngine is SubtitleMappingContextProvider
          ? await (boundEngine as SubtitleMappingContextProvider)
                .readSubtitleMappingContext()
          : const SubtitleMappingContext.unknown();
      _throwIfCurrentSubtitleSelection(selection, token, boundEngine);
      final mapping = _trackMapper.match(
        track.mappingTrack(plan),
        tracks,
        context: context,
      );
      final engineId = mapping.engineId;
      if (engineId == null) {
        _diagnostics.subtitleMappingFailed(
          selectionSource: selection.source.name,
          subtitleKind: 'embedded',
          streamIndex: resolvedSubtitleIndex,
          generation: token,
          result: mapping,
          usesDeliveredFormat: track.usesDeliveredFormat(plan),
          source: _trackMapper.sourceEvidence(plan, resolvedSubtitleIndex),
        );
        throw const SubtitleSelectionFailure(
          SubtitleFailureReason.mappingUnconfirmed,
        );
      }
      await _runPropertyWrite(
        boundEngine,
        () => _submitSubtitleWrite(
          selection,
          token,
          boundEngine,
          () => boundEngine.selectSubtitleTrack(engineId),
        ),
      );
      _throwIfCurrentSubtitleSelection(selection, token, boundEngine);
      if (!_markSubtitleApplied(
        selection: selection,
        status: SubtitleSelectionStatus.appliedEmbedded,
        kind: AppliedSubtitleKind.embedded,
        streamIndex: resolvedSubtitleIndex,
        token: token,
        boundEngine: boundEngine,
        nativeCodec: tracks.where((track) => track.id == engineId).single.codec,
      )) {
        return;
      }
      _diagnostics.subtitleApplied(
        selectionSource: selection.source.name,
        subtitleKind: 'embedded',
        streamIndex: resolvedSubtitleIndex,
        generation: token,
        nativeCodec: tracks.where((track) => track.id == engineId).single.codec,
        nativeId: engineId,
      );
      _updateReporterSubtitlePlan(plan, selection, resolvedSubtitleIndex);
    } on SubtitleApplicationSuperseded {
      _diagnostics.subtitleApplyCancelled(generation: token);
    } on _PlaybackCancelled {
      _diagnostics.subtitleApplyCancelled(generation: token);
      rethrow;
    } catch (error) {
      _markSubtitleFailed(
        selection: selection,
        token: token,
        boundEngine: boundEngine,
        streamIndex: resolvedSubtitleIndex,
        error: error,
      );
    }
  }

  Future<void> _submitSubtitleWrite(
    SubtitleSelection selection,
    int token,
    PlaybackEngine boundEngine,
    Future<void> Function() apply,
  ) {
    final attempt = trace?.currentAttempt;
    final task = trace?.nextTask();
    void event(String outcome) => trace?.emit('strm_subtitle', {
      'openAttempt': attempt,
      'task': task,
      'stage': 'subtitle_apply',
      'outcome': outcome,
      'stale': !_isCurrentSubtitleSelection(selection, token, boundEngine),
    });
    event('queued');
    final queue = _subtitleQueues[boundEngine] ??= SubtitleApplicationQueue();
    return queue.submit(
      isCurrent: () =>
          _isCurrentSubtitleSelection(selection, token, boundEngine),
      apply: () async {
        event('started');
        try {
          await apply();
          event(
            _isCurrentSubtitleSelection(selection, token, boundEngine)
                ? 'succeeded'
                : 'late',
          );
        } catch (_) {
          event('failed');
          rethrow;
        }
      },
    );
  }

  void _scheduleLateEmbeddedSubtitle({
    required PlaybackPlan plan,
    required SubtitleSelection selection,
    required int streamIndex,
    required int token,
    required PlaybackEngine boundEngine,
  }) {
    final task = _beginLateSubtitleTask(
      plan: plan,
      selection: selection,
      resolvedStreamIndex: streamIndex,
      token: token,
      boundEngine: boundEngine,
    );
    _observeLateSubtitleTask(
      task,
      _continueLateEmbeddedSubtitle(
        task: task,
        plan: plan,
        selection: selection,
        token: token,
        boundEngine: boundEngine,
      ),
    );
  }

  void _scheduleLateExternalSubtitle({
    required PlaybackPlan plan,
    required SubtitleSelection selection,
    required int streamIndex,
    required int token,
    required PlaybackEngine boundEngine,
    required Future<void> externalLoad,
  }) {
    final task = _beginLateSubtitleTask(
      plan: plan,
      selection: selection,
      resolvedStreamIndex: streamIndex,
      token: token,
      boundEngine: boundEngine,
    );
    _observeLateSubtitleTask(
      task,
      _continueLateExternalSubtitle(
        task: task,
        plan: plan,
        selection: selection,
        streamIndex: streamIndex,
        token: token,
        boundEngine: boundEngine,
        externalLoad: externalLoad,
      ),
    );
  }

  _LateSubtitleTask _beginLateSubtitleTask({
    required PlaybackPlan plan,
    required SubtitleSelection selection,
    required int resolvedStreamIndex,
    required int token,
    required PlaybackEngine boundEngine,
  }) {
    _cancelLateSubtitleTask();
    final task = _LateSubtitleTask(
      identity: _LateSubtitleTaskIdentity(
        itemId: item.id,
        playbackItemSessionId: session.id,
        playbackSessionId: plan.playSessionId,
        controllerGeneration: token,
        engineIdentity: boundEngine,
        selection: selection,
        resolvedStreamIndex: resolvedStreamIndex,
      ),
    );
    _lateSubtitleTask = task;
    return task;
  }

  void _observeLateSubtitleTask(
    _LateSubtitleTask task,
    Future<void> operation,
  ) {
    unawaited(
      operation.whenComplete(() {
        if (identical(_lateSubtitleTask, task)) _lateSubtitleTask = null;
      }),
    );
  }

  Future<void> _continueLateEmbeddedSubtitle({
    required _LateSubtitleTask task,
    required PlaybackPlan plan,
    required SubtitleSelection selection,
    required int token,
    required PlaybackEngine boundEngine,
  }) async {
    try {
      await _waitForTracks(
        audio: false,
        token: token,
        boundEngine: boundEngine,
        timeout: lateSubtitleTrackWaitTimeout,
        cancellationSignal: task.cancellation,
      );
      if (!_isCurrentLateSubtitleTask(task)) return;
      await Future<void>.delayed(Duration.zero);
      if (!_isCurrentLateSubtitleTask(task)) return;
      await _applySubtitleSelection(plan, token, boundEngine);
    } on _PlaybackCancelled {
      return;
    } on TimeoutException catch (error) {
      _markLateSubtitleFailed(task, error);
    } catch (error) {
      _markLateSubtitleFailed(task, error);
    }
  }

  Future<void> _continueLateExternalSubtitle({
    required _LateSubtitleTask task,
    required PlaybackPlan plan,
    required SubtitleSelection selection,
    required int streamIndex,
    required int token,
    required PlaybackEngine boundEngine,
    required Future<void> externalLoad,
  }) async {
    try {
      await Future.any<void>([
        externalLoad,
        task.cancellation.future.then<void>((_) {
          throw const _PlaybackCancelled();
        }),
      ]).timeout(
        lateSubtitleTrackWaitTimeout,
        onTimeout: () {
          _diagnostics.operationTimeout(
            PlaybackOperationTimeoutKind.subtitleTrackWait,
          );
          throw TimeoutException(
            'External subtitle did not arrive within the remaining '
            '$lateSubtitleTrackWaitTimeout',
          );
        },
      );
      if (!_isCurrentLateSubtitleTask(task)) return;
      _markExternalSubtitleApplied(
        plan: plan,
        selection: selection,
        streamIndex: streamIndex,
        token: token,
        boundEngine: boundEngine,
      );
    } on _PlaybackCancelled {
      return;
    } on TimeoutException catch (error) {
      _markLateSubtitleFailed(task, error);
    } catch (error) {
      _markLateSubtitleFailed(task, error);
    }
  }

  void _markLateSubtitleFailed(_LateSubtitleTask task, Object error) {
    if (!_isCurrentLateSubtitleTask(task)) return;
    final identity = task.identity;
    final plan = _state.plan;
    if (error is TimeoutException && plan != null) {
      final track = _trackMapper.findByIndex(
        plan,
        'subtitle',
        identity.resolvedStreamIndex,
      );
      if (track?.isExternal != true) {
        final mapping = _trackMapper.match(track, _state.subtitleTracks);
        _diagnostics.subtitleMappingFailed(
          selectionSource: identity.selection.source.name,
          subtitleKind: 'embedded',
          streamIndex: identity.resolvedStreamIndex,
          generation: identity.controllerGeneration,
          result: mapping.status == TrackMappingStatus.matched
              ? mapping.asUnavailable(TrackMappingReason.trackWaitTimedOut)
              : mapping,
          source: _trackMapper.sourceEvidence(
            plan,
            identity.resolvedStreamIndex,
          ),
        );
      }
    }
    _markSubtitleFailed(
      selection: identity.selection,
      token: identity.controllerGeneration,
      boundEngine: identity.engineIdentity,
      streamIndex: identity.resolvedStreamIndex,
      error: error,
    );
  }

  bool _isCurrentLateSubtitleTask(_LateSubtitleTask task) {
    final identity = task.identity;
    return identical(_lateSubtitleTask, task) &&
        item.id == identity.itemId &&
        identical(session.id, identity.playbackItemSessionId) &&
        _state.plan?.playSessionId == identity.playbackSessionId &&
        _generation == identity.controllerGeneration &&
        identical(engine, identity.engineIdentity) &&
        _isCurrentSubtitleSelection(
          identity.selection,
          identity.controllerGeneration,
          identity.engineIdentity,
        ) &&
        _isCurrent(identity.controllerGeneration);
  }

  void _cancelLateSubtitleTask() {
    final task = _lateSubtitleTask;
    _lateSubtitleTask = null;
    task?.cancel();
  }

  Future<List<EngineTrack>> _waitForTracks({
    required bool audio,
    required int token,
    required PlaybackEngine boundEngine,
    Duration? timeout,
    Completer<void>? cancellationSignal,
  }) async {
    _throwIfCurrentEngine(token, boundEngine);
    if (cancellationSignal?.isCompleted ?? false) {
      throw const _PlaybackCancelled();
    }
    final existing = audio ? _state.audioTracks : _state.subtitleTracks;
    if (existing.any(TrackMapper.isRealTrack)) return existing;

    final completer = Completer<List<EngineTrack>>();
    final cancellation = cancellationSignal ?? Completer<void>();
    _subtitleTrackWaitCancellations.add(cancellation);
    final stream = audio
        ? boundEngine.audioTracksStream
        : boundEngine.subtitleTracksStream;
    late final StreamSubscription<List<EngineTrack>> subscription;
    subscription = stream.listen(
      (tracks) {
        if (!_isCurrentEngine(token, boundEngine)) {
          if (!completer.isCompleted) {
            completer.completeError(const _PlaybackCancelled());
          }
          return;
        }
        if (tracks.any(TrackMapper.isRealTrack) && !completer.isCompleted) {
          completer.complete(List<EngineTrack>.unmodifiable(tracks));
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!completer.isCompleted) completer.completeError(error, stackTrace);
      },
    );
    try {
      return await Future.any<List<EngineTrack>>([
        completer.future,
        cancellation.future.then<List<EngineTrack>>((_) {
          throw const _PlaybackCancelled();
        }),
      ]).timeout(
        timeout ?? trackWaitTimeout,
        onTimeout: () {
          _diagnostics.operationTimeout(
            PlaybackOperationTimeoutKind.subtitleTrackWait,
          );
          throw TimeoutException(
            'Subtitle track list did not arrive within '
            '${timeout ?? trackWaitTimeout}',
          );
        },
      );
    } finally {
      _subtitleTrackWaitCancellations.remove(cancellation);
      await subscription.cancel();
    }
  }

  void _cancelSubtitleTrackWaits() {
    final waits = List<Completer<void>>.of(_subtitleTrackWaitCancellations);
    for (final wait in waits) {
      if (!wait.isCompleted) wait.complete();
    }
  }

  Future<void> _awaitSubtitleApplication(Future<void> operation) async {
    try {
      await operation.timeout(disposeTimeout);
    } on TimeoutException {
      _diagnostics.operationTimeout(
        PlaybackOperationTimeoutKind.subtitleApplication,
      );
      unawaited(
        operation.then<void>(
          (_) {},
          onError: (Object error, StackTrace stackTrace) {},
        ),
      );
    } catch (_) {
      // Stale and already-recorded subtitle failures must not block teardown.
    }
  }

  void _prepareReadyWait() {
    _sawBuffering = false;
    _startupFailureSignaled = false;
    final completer = Completer<void>();
    _readyCompleter = completer;
    unawaited(
      completer.future.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    );
  }

  void _discardReadyWaitAfterStartupError() {
    final completer = _readyCompleter;
    if (completer != null && !completer.isCompleted) completer.complete();
    _readyCompleter = null;
  }

  void _markReady() {
    final completer = _readyCompleter;
    if (completer != null && !completer.isCompleted) completer.complete();
  }

  Future<void> _waitUntilReady(int token, PlaybackPlan plan) async {
    _throwIfStale(token);
    final completer = _readyCompleter;
    if (completer == null) {
      throw StateError('Playback ready wait was not initialized');
    }
    if (plan.usesControlledInput) {
      await plan.controlledInputRequest!.startupProgress.waitUntilReady(
        completer.future,
        idleTimeout: sourceReadyIdleTimeout,
        totalTimeout: sourceReadyTimeout,
      );
      return;
    }
    await completer.future.timeout(
      readyTimeout,
      onTimeout: () => throw TimeoutException(
        'Media did not become ready within ${readyTimeout.inSeconds}s',
      ),
    );
  }

  void _checkPlayedThreshold({bool completed = false}) {
    final progress = reporter;
    if (_state.phase != PlaybackPhase.ready ||
        progress is! PlaybackProgressReporter ||
        progress.thresholdReached) {
      return;
    }
    // Only committed engine positions count. Leave EOF, queue changes and
    // sleep timers to the normal playback lifecycle.
    if (progress.recordPosition(
      _state.position,
      duration: _state.duration,
      completed: completed,
    )) {
      unawaited(_reportProgress());
    }
  }

  void _startProgressTimer() {
    _progressTimer?.cancel();
    _progressTimer = Timer.periodic(
      progressInterval,
      (_) => unawaited(_reportProgress()),
    );
  }

  void _syncAppliedTrackReportingPlan() {
    final plan = _state.plan;
    if (plan == null || plan.method != PlayMethod.directPlay) return;
    final audio = _state.audioSelectionStatus == AudioSelectionStatus.applied
        ? _state.appliedAudioStreamIndex
        : null;
    final subtitle = switch (_state.subtitleSelectionStatus) {
      SubtitleSelectionStatus.appliedEmbedded ||
      SubtitleSelectionStatus.appliedExternal =>
        _state.appliedSubtitleStreamIndex,
      _ => null,
    };
    reporter.updatePlan(
      plan.copyWith(
        audioStreamIndex: audio,
        clearAudioStreamIndex: audio == null,
        subtitleStreamIndex: subtitle,
        clearSubtitleStreamIndex: subtitle == null,
        subtitleDisabled:
            _state.subtitleSelectionStatus == SubtitleSelectionStatus.disabled,
      ),
    );
  }

  Future<void> _reportProgress({bool? isPaused}) async {
    _syncAppliedTrackReportingPlan();
    try {
      await reporter.reportProgress(
        position: _state.position,
        isPaused: isPaused ?? !_state.isPlaying,
      );
    } catch (error) {
      DiagnosticLog.instance.warning(
        'playback',
        'event=playback_progress_report_failed '
            'errorType=${error.runtimeType}',
      );
    }
  }

  Duration _resumePositionForPlan(PlaybackPlan plan, Duration? requested) {
    final nonnegative = _requestedPosition(requested);
    final duration = plan.duration;
    if (duration != null &&
        duration > Duration.zero &&
        nonnegative > duration) {
      return duration;
    }
    return nonnegative;
  }

  Duration _requestedPosition(Duration? requested) {
    final candidate =
        requested ??
        (item.resumePosition > const Duration(seconds: 10)
            ? item.resumePosition
            : Duration.zero);
    return candidate < Duration.zero ? Duration.zero : candidate;
  }

  Duration _clampToDuration(Duration position) {
    if (position < Duration.zero) return Duration.zero;
    final duration = _state.duration;
    if (duration > Duration.zero && position > duration) return duration;
    return position;
  }

  bool _isCurrent(int token) =>
      !_disposed && !_shuttingDown && !_retiring && token == _generation;

  bool _canResumeLifecycle(int revision) =>
      !_retiring &&
      !_shuttingDown &&
      !_disposed &&
      !_engineDisposed &&
      _lifecycleSuspended &&
      revision == _lifecycleQuiescenceRevision;

  int _advanceGeneration() {
    _inputAcceptsPlaybackCommands = false;
    _appliedPlaybackIntentRevision = -1;
    _deferredProgressiveFallback = null;
    _generation++;
    // A native/local choice belongs to one input, including reopening the same URI.
    _desiredSubtitleSelection =
        _desiredSubtitleSelection.target is NativeSubtitleTrack ||
            _desiredSubtitleSelection.target is LocalExternalAsset
        ? const SubtitleSelection.followServerDefault()
        : _desiredSubtitleSelection;
    final boundResolver = resolver;
    if (boundResolver is EmbyStreamResolver) boundResolver.cancelPending();
    subtitleLoader?.cancel();
    _cancelLateSubtitleTask();
    _cancelSubtitleTrackWaits();
    return _generation;
  }

  void _throwIfStale(int token) {
    if (!_isCurrent(token)) throw const _PlaybackCancelled();
  }

  void _setState(PlaybackState next) {
    _state = next;
    if (!_disposed) notifyListeners();
  }

  Future<void> _cancelSubscriptions() async {
    final subscriptions = List<StreamSubscription<dynamic>>.of(_subscriptions);
    _subscriptions.clear();
    await Future.wait(
      subscriptions.map((subscription) => subscription.cancel()),
    );
  }

  Future<bool> _disposeEngine({Duration? timeout}) async {
    if (_engineDisposed) {
      return _retirementState == PlaybackRetirementState.closed;
    }
    _engineDisposed = true;
    try {
      await _withDeadline(
        engine.dispose(),
        _minimumDuration(disposeTimeout, timeout),
        PlaybackOperationTimeoutKind.engineDispose,
      );
      return true;
    } catch (error) {
      _markEngineDisposalUnconfirmed();
      DiagnosticLog.instance.warning(
        'player',
        'event=playback_engine_dispose_failed '
            'errorType=${error.runtimeType}',
      );
      return false;
    }
  }

  Future<void> _stopEngine({Duration? timeout}) async {
    if (_engineDisposed) return;
    try {
      await _withDeadline(
        engine.stop(),
        _minimumDuration(stopTimeout, timeout),
        PlaybackOperationTimeoutKind.engineStop,
      );
    } catch (error) {
      DiagnosticLog.instance.warning(
        'player',
        'event=playback_engine_stop_failed '
            'errorType=${error.runtimeType}',
      );
    }
  }

  void _markEngineDisposalUnconfirmed() {
    _retirementState = PlaybackRetirementState.quarantined;
    if (_engineDisposalUnconfirmedReported) return;
    _engineDisposalUnconfirmedReported = true;
    onEngineDisposalUnconfirmed?.call();
  }

  static Duration _minimumDuration(Duration configured, Duration? remaining) {
    if (remaining == null || configured <= remaining) return configured;
    return remaining;
  }

  Future<void> _stopReporterSafely() async {
    try {
      await _withDeadline(
        reporter.stop(_state.position),
        reporterTimeout,
        PlaybackOperationTimeoutKind.reporterStop,
      );
    } catch (error) {
      DiagnosticLog.instance.warning(
        'playback',
        'event=playback_reporter_stop_failed '
            'errorType=${error.runtimeType}',
      );
    }
  }

  Future<void> _cleanupCacheSessionSafely() async {
    final cacheSession = _cacheSession;
    _cacheSession = null;
    if (cacheSession == null) {
      if (!_cacheEvidence.isFinalized) {
        _cacheEvidence.recordCleanup(PlaybackCacheCleanupResult.notApplicable);
      }
      return;
    }
    try {
      await _withDeadline(
        cacheStorage.cleanupSession(cacheSession),
        cacheCleanupTimeout,
        PlaybackOperationTimeoutKind.cacheCleanup,
      );
      if (!_cacheEvidence.isFinalized) {
        _cacheEvidence.recordCleanup(PlaybackCacheCleanupResult.succeeded);
      }
      _diagnostics.cacheSessionCleaned();
    } catch (error) {
      if (!_cacheEvidence.isFinalized) {
        _cacheEvidence.recordCleanup(
          error is _PlaybackOperationTimedOut
              ? PlaybackCacheCleanupResult.timedOut
              : PlaybackCacheCleanupResult.failed,
        );
      }
      DiagnosticLog.instance.warning(
        'playback-cache',
        'Cache session cleanup failed',
      );
    }
  }

  Future<void> _recreateEngine(int token) async {
    final recreate = engineRecreator;
    if (recreate == null) throw const _PlaybackEngineRecreationRequired();
    final retiringEngine = engine;
    final quiescence = _operationCoordinator.beginQuiescence(
      kind: PlaybackNativeOperationKind.retirementQuiesce,
      operation: retiringEngine.quiesce,
      barrierTimeout: retirementQuiesceTimeout,
    );
    await _awaitQuiescenceSafely(quiescence);
    await _operationCoordinator.waitForNativeOperations();
    await _cancelSubscriptions();
    await _disposeEngine();
    _throwIfStale(token);
    final replacement = await recreate(session);
    if (!_isCurrent(token)) {
      await _disposeReplacementEngine(replacement);
      throw const _PlaybackCancelled();
    }
    _engine = replacement;
    _engineDisposed = false;
    _operationCoordinator.replaceSeekEngine(replacement.seek);
    if (_lifecycleSuspended) {
      _lifecycleQuiescenceOperation = null;
      await quiesceForLifecycle();
    }
    await _bindEngine(token);
  }

  Future<void> _disposeReplacementEngine(PlaybackEngine replacement) async {
    try {
      await replacement.quiesce();
    } catch (_) {
      // Disposal is still required when a replacement becomes stale.
    }
    try {
      await replacement.dispose();
    } catch (_) {
      // The original cancellation remains the caller-visible result.
    }
  }

  Future<void> _awaitQuiescenceSafely(Future<void> operation) async {
    try {
      await operation;
    } catch (_) {
      // Native teardown must continue even when an urgent pause fails.
    }
  }

  bool _tryReserveAutomaticOpen(AutomaticPlaybackOpenReason reason) {
    final reserved = session.tryReserveAutomaticOpen(reason);
    if (!reserved &&
        session.automaticOpenCount >=
            PlaybackItemSession.maximumAutomaticOpenCount) {
      _diagnostics.automaticOpenBudgetExhausted(
        reason: reason,
        automaticOpenCount: session.automaticOpenCount,
      );
    }
    return reserved;
  }

  void _recordCacheSafetyDiagnostic(PlaybackCacheSafetyReason reason) {
    if (_cacheSafetyDiagnosticsWritten.add(reason)) {
      _diagnostics.cacheSafetyTriggered(
        reason,
        subtitleStatus: _state.subtitleSelectionStatus,
        subtitleSource: _state.desiredSubtitleSelection.source,
        subtitleRevision: _state.desiredSubtitleSelection.requestRevision,
        inputEpoch: _subtitleInputEpoch,
      );
    }
  }

  PlaybackCacheEvidenceObservation _cacheEvidenceObservation(
    PlaybackCacheObservation observation,
  ) {
    final snapshot = observation.engineSnapshot;
    final runtimeMode = _state.cacheRuntimeMode;
    final evidence =
        playbackCacheHasObservedDiskData(
          telemetryStatus: snapshot?.telemetryStatus,
          fileCacheBytes: snapshot?.fileCacheBytes,
          cacheOnDisk: snapshot?.cacheOnDisk,
        )
        ? PlaybackCacheEvidence.diskDataObserved
        : snapshot?.cacheOnDisk == true &&
              runtimeMode == PlaybackCacheRuntimeMode.disk
        ? PlaybackCacheEvidence.diskConfiguredOnly
        : snapshot?.cacheOnDisk == false &&
              snapshot?.telemetryStatus !=
                  PlaybackCacheTelemetryStatus.readFailed &&
              (runtimeMode == PlaybackCacheRuntimeMode.memory ||
                  runtimeMode == PlaybackCacheRuntimeMode.memoryFallback)
        ? PlaybackCacheEvidence.memoryProfileConfirmed
        : _lastNativeCacheEvidence == PlaybackCacheEvidence.disabled
        ? PlaybackCacheEvidence.disabled
        : PlaybackCacheEvidence.unconfirmed;
    final confirmedMode = switch (evidence) {
      PlaybackCacheEvidence.diskDataObserved ||
      PlaybackCacheEvidence.diskConfiguredOnly => _lastNativeConfirmedMode,
      PlaybackCacheEvidence.memoryProfileConfirmed =>
        _lastNativeConfirmedMode == PlaybackCacheRuntimeMode.memoryFallback
            ? PlaybackCacheRuntimeMode.memoryFallback
            : PlaybackCacheRuntimeMode.memory,
      PlaybackCacheEvidence.disabled => PlaybackCacheRuntimeMode.disabled,
      PlaybackCacheEvidence.unconfirmed => null,
    };
    return PlaybackCacheEvidenceObservation(
      cacheEvidence: evidence,
      telemetryStatus: snapshot?.telemetryStatus,
      fileCacheBytes: snapshot?.fileCacheBytes,
      actualForward: observation.actualForward,
      actualBackward: observation.actualBackward,
      cacheSnapshotResult: snapshot == null
          ? PlaybackCacheSnapshotResult.unavailable
          : PlaybackCacheSnapshotResult.available,
      snapshotUnavailableAlreadyRecorded: snapshot == null,
      requestedMode: _state.cacheProfile?.runtimeMode,
      confirmedMode: confirmedMode,
      fallbackReason: _state.cacheFallbackReason,
      readAheadStrategy: _state.cacheProfile?.readAheadStrategy,
      budgetPolicy: _state.cacheProfile?.budgetPolicy,
      sizeConfidence: _state.cacheProfile?.sizeConfidence,
      fullReadAheadEligible: observation.fullReadAheadEligible,
      fullReadAheadReachedEnd: observation.fullReadAheadEligible
          ? observation.fullReadAheadReachedEnd
          : false,
      settingsMode: cacheSettings.mode,
      cacheEnabled: runtimeMode != PlaybackCacheRuntimeMode.disabled,
      cacheOnDisk: snapshot?.cacheOnDisk,
      testOverrideActive: testOverrides?.isActive ?? false,
    );
  }

  static PlaybackCacheCreateResult? _cacheCreateResult(
    PlaybackCacheApplyResult result,
  ) {
    if (result.requestedMode != PlaybackCacheRuntimeMode.disk) return null;
    if (result.fallbackReason ==
        PlaybackCacheFallbackReason.mpvCacheCreateFailed) {
      return PlaybackCacheCreateResult.failed;
    }
    if (result.actualMode == PlaybackCacheRuntimeMode.disk) {
      return PlaybackCacheCreateResult.succeeded;
    }
    return PlaybackCacheCreateResult.unavailable;
  }

  void _flushCacheEvidenceObservation() {
    _cacheEvidence.flush();
  }

  void _onCacheObservationApplied(
    PlaybackCacheEvidenceObservation observation,
  ) {
    _diagnostics.cacheObservation(observation);
  }

  Future<SeekResult> _trackSeekOperation(
    Future<SeekResult> operation,
    Completer<void> bookkeeping,
  ) {
    final bookkeepingFuture = bookkeeping.future;
    _activeSeekBookkeeping.add(bookkeepingFuture);
    unawaited(
      operation.then<void>(
        (_) => _completeSeekBookkeeping(bookkeeping),
        onError: (Object _, StackTrace _) =>
            _completeSeekBookkeeping(bookkeeping),
      ),
    );
    unawaited(
      bookkeepingFuture.then<void>(
        (_) => _activeSeekBookkeeping.remove(bookkeepingFuture),
        onError: (Object _, StackTrace _) {
          _activeSeekBookkeeping.remove(bookkeepingFuture);
        },
      ),
    );
    return operation;
  }

  Future<void> _waitForSeekBookkeeping() async {
    while (_activeSeekBookkeeping.isNotEmpty) {
      final operations = List<Future<void>>.of(_activeSeekBookkeeping);
      await Future.wait<void>(
        operations.map(
          (bookkeeping) => bookkeeping.then<void>(
            (_) {},
            onError: (Object _, StackTrace _) {},
          ),
        ),
      );
    }
  }

  static void _completeSeekBookkeeping(Completer<void> bookkeeping) {
    if (!bookkeeping.isCompleted) bookkeeping.complete();
  }

  void _writeTerminalSummaries() {
    final seekStatistics = _frozenSeekStatistics;
    if (seekStatistics == null || _cacheEvidence.summaryWritten) return;
    final summary = _cacheEvidence.claimSummaryForWrite(
      seekStatistics: seekStatistics,
    );
    if (summary == null) return;
    _diagnostics.cacheSessionSummary(summary);
    _diagnostics.flushSeekSummary(snapshot: seekStatistics);
  }

  SeekResult _cancelledSeekResult(Duration target) => SeekResult(
    disposition: SeekDisposition.cancelled,
    requestedTarget: _clampToDuration(target),
    settled: false,
    committedPosition: _state.position,
    failureKind: SeekFailureKind.staleSession,
  );

  static PlaybackCacheReopenReason _reopenReason(
    PlaybackCacheSafetyReason reason,
  ) => switch (reason) {
    PlaybackCacheSafetyReason.budget => PlaybackCacheReopenReason.budget,
    PlaybackCacheSafetyReason.lowSpace => PlaybackCacheReopenReason.lowSpace,
    PlaybackCacheSafetyReason.memoryPressure =>
      PlaybackCacheReopenReason.memoryPressure,
  };

  bool _shouldWriteEngineFingerprint(String fingerprint) {
    final now = _clock();
    final lastWritten = _engineLogLastWritten[fingerprint];
    if (lastWritten != null &&
        now.difference(lastWritten) < const Duration(seconds: 2)) {
      return false;
    }
    if (_engineLogLastWritten.length >= 64) {
      _engineLogLastWritten.clear();
    }
    _engineLogLastWritten[fingerprint] = now;
    return true;
  }

  Future<T> _withDeadline<T>(
    Future<T> operation,
    Duration timeout,
    PlaybackOperationTimeoutKind timeoutKind,
  ) async {
    return operation.timeout(
      timeout,
      onTimeout: () {
        _diagnostics.operationTimeout(timeoutKind);
        throw _PlaybackOperationTimedOut(timeoutKind);
      },
    );
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    unawaited(shutdown());
    super.dispose();
  }

  static String friendlyPlaybackError(
    Object error, {
    String fallbackMessage = '播放失败，请返回后重试',
  }) {
    final SourceInputException? sourceError;
    if (error is SourceInputException) {
      sourceError = error;
    } else if (error is SourceInputFailure) {
      sourceError = error.error;
    } else {
      sourceError = null;
    }

    if (sourceError != null) {
      final http = sourceError.safeHttp;
      final status = http == null ? '' : '（HTTP $http）';
      final sourceMessage = switch (sourceError.reason) {
        'source_server_error' => '片源服务返回错误$status，请稍后重试',
        'source_http_error' => '片源 HTTP 请求失败$status',
        'source_denied' => '片源访问被拒绝$status，请检查访问权限',
        'range_unsupported' => '片源分段读取响应不符合要求$status',
        _ => null,
      };
      if (sourceMessage != null) return sourceMessage;
    }
    final message = (sourceError ?? error).toString().toLowerCase();
    if (message.contains('resume seek did not settle')) {
      return '恢复播放位置超时，请重试';
    }
    if (message.contains('resume seek failed')) {
      return '恢复播放位置失败，请重试';
    }
    if (message.contains('failed to resolve hostname') ||
        message.contains('no address associated with hostname') ||
        message.contains('unknown host')) {
      return '无法解析媒体地址，请检查 .strm 链接或 DNS';
    }
    if (message.contains('inflate return value') ||
        message.contains('incorrect header check')) {
      return '服务器返回的转码流格式异常';
    }
    if (message.contains('timeout') ||
        message.contains('did not become ready')) {
      return '媒体连接超时';
    }
    if (message.contains('failed to open') ||
        message.contains('http') ||
        message.contains('network')) {
      return '无法连接媒体流';
    }
    if (message.contains('codec') || message.contains('decoder')) {
      return '设备无法解码这个媒体';
    }
    return fallbackMessage;
  }
}

class _PlaybackCancelled implements Exception {
  const _PlaybackCancelled();
}

class _LateSubtitleTaskIdentity {
  const _LateSubtitleTaskIdentity({
    required this.itemId,
    required this.playbackItemSessionId,
    required this.playbackSessionId,
    required this.controllerGeneration,
    required this.engineIdentity,
    required this.selection,
    required this.resolvedStreamIndex,
  });

  final String itemId;
  final PlaybackItemSessionId playbackItemSessionId;
  final String? playbackSessionId;
  final int controllerGeneration;
  final PlaybackEngine engineIdentity;
  final SubtitleSelection selection;
  final int resolvedStreamIndex;
}

class _LateSubtitleTask {
  _LateSubtitleTask({required this.identity});

  final _LateSubtitleTaskIdentity identity;
  final Completer<void> cancellation = Completer<void>();

  void cancel() {
    if (!cancellation.isCompleted) cancellation.complete();
  }
}

class _InitialSubtitleWaitTimedOut implements Exception {
  const _InitialSubtitleWaitTimedOut();
}

class _ShutdownNativeBarrierBudget {
  _ShutdownNativeBarrierBudget(this.timeout)
    : _stopwatch = Stopwatch()..start();

  final Duration timeout;
  final Stopwatch _stopwatch;

  Duration get remaining {
    final value = timeout - _stopwatch.elapsed;
    return value > Duration.zero ? value : Duration.zero;
  }

  Future<bool> wait(Future<void> operation) async {
    final allowance = remaining;
    if (allowance <= Duration.zero) return false;
    try {
      await operation.timeout(allowance);
      return true;
    } on TimeoutException {
      return false;
    }
  }
}

class _PlaybackOperationTimedOut implements Exception {
  const _PlaybackOperationTimedOut(this.kind);

  final PlaybackOperationTimeoutKind kind;

  @override
  String toString() => 'Playback operation timeout: ${kind.code}';
}

class _PlaybackEngineRecreationRequired implements Exception {
  const _PlaybackEngineRecreationRequired();
}

class _SubtitleStyle {
  const _SubtitleStyle({
    required this.fontSize,
    required this.color,
    required this.outlineColor,
    required this.position,
  });

  final double fontSize;
  final int color;
  final int outlineColor;
  final int position;
}
