import '../core/strm_diagnostics.dart';
import 'source_input_failure.dart';
import 'dart:async';

import '../core/diagnostic_log.dart';
import '../data/emby_api.dart';
import '../models/emby_models.dart';
import 'playback_settings.dart';

abstract interface class PlaybackReporter {
  void activate(PlaybackPlan plan);
  void updatePlan(PlaybackPlan plan);
  Future<void> reportStart(Duration position, {required bool isPaused});
  Future<void> reportProgress({
    required Duration position,
    required bool isPaused,
  });
  Future<void> stop(Duration position);
  Future<void> cleanup(PlaybackPlan plan);
}

/// One instance per video. A later rewind or the engine resetting to zero at
/// end of file must not undo a completion already observed in this visit.
abstract class PlaybackProgressReporter implements PlaybackReporter {
  PlaybackProgressReporter({
    int playedThresholdPercent = defaultPlayedThresholdPercent,
  }) : playedThresholdPercent = normalizePlayedThresholdPercent(
         playedThresholdPercent,
       );

  final int playedThresholdPercent;
  int? get runtimeTicks;
  int? _engineTicks;
  bool _reached = false;
  bool get thresholdReached => _reached;

  bool recordPosition(
    Duration position, {
    Duration? duration,
    bool completed = false,
  }) {
    if (_reached) return true;
    if (duration != null && duration > Duration.zero) {
      _engineTicks = duration.inMicroseconds * 10;
    }
    final ticks = _engineTicks ?? runtimeTicks;
    _reached =
        completed ||
        (ticks != null &&
            ticks > 0 &&
            position.inMicroseconds * 1000 >= ticks * playedThresholdPercent);
    return _reached;
  }
}

class PlaybackSessionReporter extends PlaybackProgressReporter {
  PlaybackSessionReporter({
    required this.api,
    required this.item,
    this.trace,
    super.playedThresholdPercent,
  });
  final StrmTrace? trace;

  final EmbyApi api;
  final EmbyItem item;

  _PlaybackReportingCycle? _cycle;
  Future<void> _retirement = Future<void>.value();

  PlaybackPlan? get plan => _cycle?.plan;
  bool get hasStarted => _cycle?.started ?? false;
  bool _checkedDuringPlayback = false;

  @override
  int? get runtimeTicks {
    final duration = plan?.duration;
    return duration != null && duration > Duration.zero
        ? duration.inMicroseconds * 10
        : item.runTimeTicks;
  }

  @override
  void activate(PlaybackPlan plan) {
    _cycle = _PlaybackReportingCycle(
      plan,
      _retirement,
      trace ?? plan.controlledInputRequest?.trace,
    );
  }

  @override
  void updatePlan(PlaybackPlan plan) {
    final cycle = _cycle;
    if (cycle != null) cycle.plan = plan;
  }

  @override
  Future<void> reportStart(Duration position, {required bool isPaused}) {
    final cycle = _cycle;
    if (cycle == null || cycle.started || cycle.stopped) {
      return Future<void>.value();
    }
    final existing = cycle.startOperation;
    if (existing != null) return existing;
    if (cycle.startAttempted) return Future<void>.value();
    final plan = cycle.plan;
    final attempt = cycle.trace?.currentAttempt;
    late final Future<void> operation;
    operation = cycle.enqueue(() async {
      try {
        if (cycle.stopped) return;
        cycle.startAttempted = true;
        await _report(
          cycle,
          'start',
          attempt,
          () => api.reportPlaybackStart(
            item,
            plan,
            position: position,
            isPaused: isPaused,
          ),
        );
        cycle.started = true;
      } finally {
        if (identical(cycle.startOperation, operation)) {
          cycle.startOperation = null;
        }
      }
    });
    cycle.startOperation = operation;
    return operation;
  }

  @override
  Future<void> reportProgress({
    required Duration position,
    required bool isPaused,
  }) async {
    final cycle = _cycle;
    if (cycle == null || !cycle.started || cycle.stopped) return;
    final plan = cycle.plan;
    await cycle.enqueue(() async {
      if (cycle.stopped) return;
      await api.reportPlaybackProgress(
        item,
        plan,
        position: position,
        isPaused: isPaused,
      );
      if (!cycle.stopped &&
          !_checkedDuringPlayback &&
          recordPosition(position)) {
        _checkedDuringPlayback = true;
        await _ensurePlayed(cycle);
      }
    });
  }

  Future<void> _ensurePlayed(_PlaybackReportingCycle cycle) async {
    // Normal Emby progress/stop reports may already have marked this video.
    // Never mark a multipart title based on just one physical file.
    if (!api.isSessionActive ||
        !identical(cycle, _cycle) ||
        !item.isPlayable ||
        item.userData.isPlayed ||
        (cycle.plan.liveStreamId?.isNotEmpty ?? false) ||
        item.hasAdditionalParts ||
        api.knownMultipart(item.id)?.isMultipart == true) {
      return;
    }
    try {
      final data = await api.getUserDataForItems([item.id]);
      if (!api.isSessionActive ||
          !identical(cycle, _cycle) ||
          data[item.id]?.isPlayed != false) {
        return;
      }
      await api.userData.setPlayed(item.id, played: true);
    } catch (error) {
      DiagnosticLog.instance.warning(
        'playback',
        'event=playback_mark_played_failed errorType=${error.runtimeType}',
      );
    }
  }

  @override
  Future<void> stop(Duration position) {
    final cycle = _cycle;
    if (cycle == null) return Future<void>.value();
    final existing = cycle.stopOperation;
    if (existing != null) return existing;
    final operation = _stop(cycle, position);
    cycle.stopOperation = operation;
    _retirement = operation.catchError((Object _) {});
    return operation;
  }

  Future<void> _stop(_PlaybackReportingCycle cycle, Duration position) async {
    if (cycle.stopped) return;
    cycle.stopped = true;
    final plan = cycle.plan;
    final attempt = cycle.trace?.currentAttempt;
    final cleanupOperation = cleanup(plan);
    await cycle.tail;
    final startOperation = cycle.startOperation;
    if (startOperation != null) {
      try {
        await startOperation;
      } catch (_) {
        // A failed Start is still followed by a conservative Stopped report;
        // the server may have accepted the request before the client failed.
      }
    }
    try {
      if (cycle.startAttempted) {
        try {
          await _report(
            cycle,
            'stopped',
            attempt,
            () => api.reportPlaybackStopped(item, plan, position: position),
          );
        } catch (error) {
          DiagnosticLog.instance.warning(
            'playback',
            'event=playback_stopped_report_failed '
                'errorType=${error.runtimeType}',
          );
        }
        // Stopped can race the first threshold report or update the server's
        // resume state. Read it back after the final position has been sent.
        if (cycle.started && recordPosition(position)) {
          await _ensurePlayed(cycle);
        }
      }
    } finally {
      await cleanupOperation;
    }
  }

  Future<void> _report(
    _PlaybackReportingCycle cycle,
    String operation,
    int? attempt,
    Future<void> Function() send,
  ) async {
    final watch = Stopwatch()..start();
    void event(String outcome) => cycle.trace?.emit('strm_reporting', {
      'openAttempt': attempt,
      'cycle': cycle.number,
      'operation': operation,
      'outcome': outcome,
      'elapsedMs': watch.elapsedMilliseconds,
      'stale': !identical(_cycle, cycle),
    });
    event('started');
    try {
      await send();
      event('succeeded');
    } catch (error) {
      event('failed');
      if (cycle.trace != null) {
        SourceInputFailure(
          error: SourceInputException(
            'server_error',
            stage: 'reporting',
            httpStatus: error is EmbyApiException ? error.statusCode : null,
          ),
          trace: cycle.trace!,
          openAttempt: attempt ?? 0,
          request: 0,
          stale: !identical(_cycle, cycle),
        ).record();
      }
      rethrow;
    }
  }

  @override
  Future<void> cleanup(PlaybackPlan plan) async {
    await Future.wait<void>([
      _closeLiveStreamSafely(plan),
      _stopActiveEncodingSafely(plan),
    ]);
  }

  Future<void> _closeLiveStreamSafely(PlaybackPlan plan) async {
    try {
      await api.closeLiveStream(plan);
    } catch (error) {
      DiagnosticLog.instance.warning(
        'playback',
        'event=playback_live_stream_cleanup_failed '
            'errorType=${error.runtimeType}',
      );
    }
  }

  Future<void> _stopActiveEncodingSafely(PlaybackPlan plan) async {
    try {
      await api.stopActiveEncoding(plan);
    } catch (error) {
      DiagnosticLog.instance.warning(
        'playback',
        'event=playback_encoding_cleanup_failed '
            'errorType=${error.runtimeType}',
      );
    }
  }
}

class _PlaybackReportingCycle {
  _PlaybackReportingCycle(this.plan, this.tail, this.trace)
    : number = trace?.nextCycle();
  final StrmTrace? trace;
  final int? number;

  Future<void> tail;
  Future<void> enqueue(Future<void> Function() operation) {
    final result = tail.then((_) => operation());
    tail = result.catchError((Object _) {});
    return result;
  }

  PlaybackPlan plan;
  bool startAttempted = false;
  bool started = false;
  bool stopped = false;
  Future<void>? startOperation;
  Future<void>? stopOperation;
}
