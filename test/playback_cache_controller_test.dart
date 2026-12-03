import 'package:emby_my_client/core/strm_diagnostics.dart';
import 'package:emby_my_client/playback/source_http_input.dart';
import 'package:emby_my_client/playback/playback_resource_request.dart';
import 'source_http_input_test.dart' show fixtureRequest;
import 'strm_diagnostics_test.dart' show fileLog, report;
import 'dart:async';
import 'dart:io';

import 'package:emby_my_client/core/diagnostic_log.dart';
import 'package:emby_my_client/models/emby_models.dart';
import 'package:emby_my_client/playback/cache/playback_cache_capabilities.dart';
import 'package:emby_my_client/playback/cache/playback_cache_engine.dart';
import 'package:emby_my_client/playback/cache/playback_cache_option_bindings.dart';
import 'package:emby_my_client/playback/cache/playback_cache_policy.dart';
import 'package:emby_my_client/playback/cache/playback_cache_settings.dart';
import 'package:emby_my_client/playback/cache/playback_cache_storage.dart';
import 'package:emby_my_client/playback/emby_stream_resolver.dart';
import 'package:emby_my_client/playback/playback_controller.dart';
import 'package:emby_my_client/playback/playback_diagnostics.dart';
import 'package:emby_my_client/playback/playback_diagnostics_test_overrides.dart';
import 'package:emby_my_client/playback/playback_engine.dart';
import 'package:emby_my_client/playback/playback_operation_coordinator.dart';
import 'package:emby_my_client/playback/playback_recovery_policy.dart';
import 'package:emby_my_client/playback/playback_session_reporter.dart';
import 'package:emby_my_client/playback/playback_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'unsettled cache probe forbids media open and transcode fallback',
    () async {
      final events = <String>[];
      final engine = _CacheEngine(events: events)
        ..probeError = const PlaybackCacheProbeUnsettled();
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
      );
      addTearDown(controller.shutdown);
      await controller.start();
      expect(controller.state.phase, PlaybackPhase.failed);
      expect(events.where((e) => e == 'probe'), hasLength(1));
      expect(engine.openCalls, 0);
      expect(engine.configuredProfiles, isEmpty);
      expect(events.where((e) => e == 'dispose'), hasLength(1));
    },
  );
  test(
    'shared ready play timeout cannot masquerade as a newer explicit intent',
    () async {
      final events = <String>[];
      final engine = _IntentEngine(events: events);
      final reporter = _IntentReporter();
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        reporter: reporter,
        playPauseTimeout: const Duration(milliseconds: 30),
      );
      addTearDown(controller.shutdown);
      final gate = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      var requested = false;
      Future<void>? play;
      controller.addListener(() {
        if (!requested && controller.state.phase == PlaybackPhase.ready) {
          requested = true;
          engine.nextPlayGate = gate;
          play = controller.play();
        }
      });
      await controller.start(playAfterReady: false);
      await play;
      expect(controller.state.phase, PlaybackPhase.failed);
      expect(engine.openCalls, 1);
      expect(reporter.starts, isEmpty);
      gate.complete();
    },
  );

  test(
    'ready settlement ignores timeout of an intent already superseded by successful play',
    () async {
      final events = <String>[];
      final engine = _IntentEngine(events: events);
      final reporter = _IntentReporter();
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        reporter: reporter,
        playPauseTimeout: const Duration(milliseconds: 40),
      );
      addTearDown(controller.shutdown);
      final gate = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      var requested = false;
      Future<void>? oldPlay;
      controller.addListener(() {
        if (!requested && controller.state.phase == PlaybackPhase.ready) {
          requested = true;
          engine.nextPlayGate = gate;
          oldPlay = controller.play();
        }
      });
      final start = controller.start(playAfterReady: false);
      await _waitUntil(() => engine.blockedPlay);
      await controller.pause();
      await controller.play();
      await oldPlay;
      await start;
      expect(controller.state.phase, PlaybackPhase.ready);
      expect(engine.openCalls, 1);
      expect(engine.nativePlaying, isTrue);
      expect(reporter.starts, [false]);
      gate.complete();
      await _waitUntil(() => !engine.blockedPlay);
      expect(engine.nativePlaying, isTrue);
    },
  );

  test(
    'opening playback timeout cannot start fallback over the unsettled native operation',
    () async {
      final events = <String>[];
      final engine = _IntentEngine(events: events);
      final reporter = _IntentReporter();
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        reporter: reporter,
        playPauseTimeout: const Duration(milliseconds: 30),
      );
      addTearDown(controller.shutdown);
      final gate = Completer<void>();
      engine.nextPlayGate = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final start = controller.start(
        resumePosition: const Duration(seconds: 3),
      );
      await _waitUntil(() => engine.blockedPlay);
      await start;
      expect(
        engine.openCalls,
        1,
        reason: 'typed timeout preserves the native barrier',
      );
      expect(controller.state.phase, PlaybackPhase.failed);
      expect(reporter.starts, isEmpty);
      gate.complete();
    },
  );

  test(
    'latest playback intent survives a timed out pause completing after play',
    () async {
      final events = <String>[];
      final engine = _IntentEngine(events: events);
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        playPauseTimeout: const Duration(milliseconds: 30),
      );
      addTearDown(controller.shutdown);
      await controller.start();
      final gate = Completer<void>();
      engine.nextPauseGate = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final oldPause = controller.pause();
      await _waitUntil(() => engine.blockedPause);
      await controller.play();
      await oldPause;
      expect(engine.nativePlaying, isTrue);
      gate.complete();
      await _waitUntil(() => !engine.blockedPause && engine.nativePlaying);
      expect(controller.state.isPlaying, isTrue);
    },
  );

  test(
    'latest playback intent remains subordinate to lifecycle during open',
    () async {
      final events = <String>[];
      final engine = _IntentEngine(events: events);
      final reporter = _IntentReporter();
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        reporter: reporter,
      );
      addTearDown(controller.shutdown);
      await controller.start();
      // A nonzero resume seek is independently cancelled by lifecycle
      // quiescence. Zero exercises successful paused readiness/reporting.
      engine.positionController.add(Duration.zero);
      final gate = Completer<void>();
      engine.gateWindow = 'open';
      engine.inputGate = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final restart = controller.handleMemoryPressure();
      await _waitUntil(() => engine.waitingWindow == 'open');
      await controller.quiesceForLifecycle();
      gate.complete();
      await restart;
      expect(engine.nativePlaying, isFalse);
      expect(controller.state.isPlaying, isFalse);
      expect(reporter.starts.last, isTrue);
    },
  );

  test(
    'latest playback intent survives an older native pause completion',
    () async {
      final events = <String>[];
      final engine = _IntentEngine(events: events);
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
      );
      addTearDown(controller.shutdown);
      await controller.start();
      final gate = Completer<void>();
      engine.nextPauseGate = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final oldPause = controller.pause();
      await _waitUntil(() => engine.blockedPause);
      await controller.play();
      expect(engine.nativePlaying, isTrue);
      gate.complete();
      await oldPause;
      expect(engine.nativePlaying, isTrue);
      expect(controller.state.isPlaying, isTrue);
    },
  );

  test(
    'latest playback intent reports lifecycle suspension as paused at ready',
    () async {
      final events = <String>[];
      final engine = _IntentEngine(events: events);
      final reporter = _IntentReporter();
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        reporter: reporter,
      );
      addTearDown(controller.shutdown);
      var suspended = false;
      Future<void>? quiescence;
      controller.addListener(() {
        if (!suspended && controller.state.phase == PlaybackPhase.ready) {
          suspended = true;
          quiescence = controller.quiesceForLifecycle();
        }
      });
      await controller.start();
      await quiescence;
      expect(engine.nativePlaying, isFalse);
      expect(controller.state.isPlaying, isFalse);
      expect(reporter.starts, [true]);
    },
  );

  test(
    'latest playback intent cannot report Start before a native pause settles',
    () async {
      final events = <String>[];
      final engine = _IntentEngine(events: events);
      final reporter = _IntentReporter();
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        reporter: reporter,
      );
      addTearDown(controller.shutdown);
      final gate = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      var requested = false;
      Future<void>? pause;
      controller.addListener(() {
        if (!requested && controller.state.phase == PlaybackPhase.ready) {
          requested = true;
          engine.nextPauseGate = gate;
          pause = controller.pause();
        }
      });
      final start = controller.start();
      await _waitUntil(() => engine.blockedPause);
      expect(reporter.starts, isEmpty);
      expect(engine.nativePlaying, isTrue);
      gate.complete();
      await start;
      await pause;
      expect(engine.nativePlaying, isFalse);
      expect(reporter.starts, [true]);
    },
  );

  test(
    'latest playback intent survives an older native play completion',
    () async {
      final events = <String>[];
      final engine = _IntentEngine(events: events);
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
      );
      addTearDown(controller.shutdown);
      await controller.start(playAfterReady: false);
      final gate = Completer<void>();
      engine.nextPlayGate = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final oldPlay = controller.play();
      await _waitUntil(() => engine.blockedPlay);
      await controller.pause();
      expect(engine.nativePlaying, isFalse);
      gate.complete();
      await oldPlay;
      expect(
        engine.nativePlaying,
        isFalse,
        reason: 'late native play must be corrected',
      );
      expect(controller.state.isPlaying, isFalse);
    },
  );

  test('latest playback intent survives an older play timeout', () async {
    final events = <String>[];
    final engine = _IntentEngine(events: events);
    final controller = _controller(
      engine: engine,
      storage: _CacheStorage(events),
      playPauseTimeout: const Duration(milliseconds: 30),
    );
    addTearDown(controller.shutdown);
    await controller.start(playAfterReady: false);
    final gate = Completer<void>();
    engine.nextPlayGate = gate;
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    final oldPlay = controller.play();
    await _waitUntil(() => engine.blockedPlay);
    await controller.pause();
    await controller.play();
    await oldPlay;
    expect(
      controller.state.isPlaying,
      isTrue,
      reason: 'stale timeout cannot revoke latest play',
    );
    engine.positionController.add(const Duration(seconds: 3));
    await controller.handleMemoryPressure();
    expect(
      engine.nativePlaying,
      isTrue,
      reason: 'latest intent remains authoritative for reopen',
    );
    gate.complete();
    await _waitUntil(() => !engine.blockedPlay);
    expect(controller.state.isPlaying, isTrue);
  });

  test(
    'latest playback intent wins over old completion after a new input',
    () async {
      final events = <String>[];
      final engine = _IntentEngine(events: events);
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        playPauseTimeout: const Duration(milliseconds: 30),
      );
      addTearDown(controller.shutdown);
      await controller.start(playAfterReady: false);
      final gate = Completer<void>();
      engine.nextPlayGate = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final oldPlay = controller.play();
      await _waitUntil(() => engine.blockedPlay);
      await controller.pause();
      await oldPlay;
      engine.positionController.add(const Duration(seconds: 3));
      await controller.handleMemoryPressure();
      expect(engine.openCalls, 2);
      gate.complete();
      await _waitUntil(() => !engine.blockedPlay && !engine.nativePlaying);
      expect(controller.state.isPlaying, isFalse);
    },
  );

  for (final latestPlaying in [false, true]) {
    test(
      'latest playback intent supersedes two commands while open: $latestPlaying',
      () async {
        final events = <String>[];
        final engine = _IntentEngine(events: events);
        final controller = _controller(
          engine: engine,
          storage: _CacheStorage(events),
        );
        addTearDown(controller.shutdown);
        await controller.start(playAfterReady: false);
        engine.positionController.add(const Duration(seconds: 3));
        final gate = Completer<void>();
        engine.gateWindow = 'open';
        engine.inputGate = gate;
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        final restart = controller.handleMemoryPressure();
        await _waitUntil(() => engine.waitingWindow == 'open');
        if (latestPlaying) {
          await controller.pause();
          await controller.play();
        } else {
          await controller.play();
          await controller.pause();
        }
        gate.complete();
        await restart;
        expect(engine.nativePlaying, latestPlaying);
        expect(controller.state.isPlaying, latestPlaying);
      },
    );
  }

  for (final window in ['stop', 'open', 'seek']) {
    for (final initialPlaying in [false, true]) {
      test(
        'latest playback intent wins during safety $window from $initialPlaying',
        () async {
          final events = <String>[];
          final engine = _IntentEngine(events: events);
          final reporter = _IntentReporter();
          final controller = _controller(
            engine: engine,
            storage: _CacheStorage(events),
            reporter: reporter,
          );
          addTearDown(controller.shutdown);
          await controller.start(playAfterReady: initialPlaying);
          engine.positionController.add(const Duration(milliseconds: 3500));
          final gate = Completer<void>();
          engine.gateWindow = window;
          engine.inputGate = gate;
          addTearDown(() {
            if (!gate.isCompleted) gate.complete();
          });
          final restart = controller.handleMemoryPressure();
          await _waitUntil(() => engine.waitingWindow == window);
          if (initialPlaying) {
            await controller.pause();
          } else {
            await controller.play();
          }
          gate.complete();
          await restart;
          expect(controller.state.phase, PlaybackPhase.ready);
          expect(
            engine.nativePlaying,
            !initialPlaying,
            reason: 'latest command survives $window',
          );
          expect(controller.state.isPlaying, !initialPlaying);
          expect(
            reporter.starts.last,
            initialPlaying,
            reason: 'Start reflects final playback intent',
          );
        },
      );
    }
  }

  for (final initialPlaying in [false, true]) {
    test(
      'latest playback intent wins at ready notification from $initialPlaying',
      () async {
        final events = <String>[];
        final engine = _IntentEngine(events: events);
        final reporter = _IntentReporter();
        final controller = _controller(
          engine: engine,
          storage: _CacheStorage(events),
          reporter: reporter,
        );
        addTearDown(controller.shutdown);
        var requested = false;
        Future<void>? latest;
        controller.addListener(() {
          if (!requested && controller.state.phase == PlaybackPhase.ready) {
            requested = true;
            latest = initialPlaying ? controller.pause() : controller.play();
          }
        });
        await controller.start(playAfterReady: initialPlaying);
        await latest;
        expect(engine.nativePlaying, !initialPlaying);
        expect(reporter.starts.last, initialPlaying);
      },
    );
  }

  for (final mode in [
    PlaybackCacheMode.automatic,
    PlaybackCacheMode.aggressive,
    PlaybackCacheMode.fullReadAhead,
    PlaybackCacheMode.memoryOnly,
  ]) {
    test(
      'verified finite STRM honors ${mode.name} before native open',
      () async {
        final events = <String>[];
        final source = fixtureRequest('https://source.invalid/video.mp4');
        final engine = _PreparingCacheEngine(events: events);
        final storage = _CacheStorage(events);
        final controller = _controller(
          engine: engine,
          storage: storage,
          resolver: _Resolver(sourceRequest: source, sizeBytes: 42),
          cacheSettings: PlaybackCacheSettings(mode: mode),
        );
        addTearDown(controller.shutdown);
        await controller.start();
        expect(controller.state.phase, PlaybackPhase.ready);
        expect(controller.state.plan!.sourceRequest, same(source));
        expect(controller.state.plan!.sourceSizeBytes, 4 << 30);
        expect(
          controller.state.plan!.transportKind,
          PlaybackTransportKind.progressiveHttp,
        );
        final disk = mode != PlaybackCacheMode.memoryOnly;
        expect(
          engine.lastProfile!.runtimeMode,
          disk
              ? PlaybackCacheRuntimeMode.disk
              : PlaybackCacheRuntimeMode.memory,
        );
        expect(storage.prepares, disk ? 1 : 0);
        expect(events.indexOf('verify'), lessThan(events.indexOf('configure')));
        expect(events.indexOf('configure'), lessThan(events.indexOf('open')));
        if (mode == PlaybackCacheMode.fullReadAhead) {
          expect(
            engine.lastProfile!.readAheadStrategy,
            PlaybackCacheReadAheadStrategy.mediaEnd,
          );
        }
      },
    );
  }

  for (final duration in [null, Duration.zero]) {
    test(
      'verified STRM without finite duration stays in memory ($duration)',
      () async {
        final events = <String>[];
        final engine = _PreparingCacheEngine(events: events);
        final storage = _CacheStorage(events);
        final controller = _controller(
          engine: engine,
          storage: storage,
          resolver: _Resolver(
            sourceRequest: fixtureRequest('https://source.invalid/video'),
            duration: duration,
          ),
        );
        addTearDown(controller.shutdown);
        await controller.start();
        expect(controller.state.phase, PlaybackPhase.ready);
        expect(
          controller.state.cacheRuntimeMode,
          PlaybackCacheRuntimeMode.memoryFallback,
        );
        expect(
          controller.state.cacheFallbackReason,
          PlaybackCacheFallbackReason.liveOrUnknownLength,
        );
        expect(storage.prepares, 0);
      },
    );
  }

  test(
    'live STRM cannot become disk eligible from a finite range alone',
    () async {
      final events = <String>[];
      final engine = _PreparingCacheEngine(events: events);
      final storage = _CacheStorage(events);
      final controller = _controller(
        engine: engine,
        storage: storage,
        resolver: _Resolver(
          sourceRequest: fixtureRequest('https://source.invalid/video'),
          liveStreamId: 'live',
        ),
      );
      addTearDown(controller.shutdown);
      await controller.start();
      expect(storage.prepares, 0);
      expect(
        controller.state.cacheRuntimeMode,
        PlaybackCacheRuntimeMode.memoryFallback,
      );
    },
  );

  test(
    'failed range verification cannot create disk cache or fall back to server',
    () async {
      final events = <String>[];
      final engine = _PreparingCacheEngine(events: events)
        ..prepareError = const SourceInputException('range_unsupported');
      final storage = _CacheStorage(events);
      final controller = _controller(
        engine: engine,
        storage: storage,
        resolver: _Resolver(
          sourceRequest: fixtureRequest('https://source.invalid/video'),
        ),
      );
      addTearDown(controller.shutdown);
      await controller.start();
      expect(controller.state.phase, PlaybackPhase.failed);
      expect(engine.openCalls, 0);
      expect(storage.prepares, 0);
      expect(engine.configuredProfiles, isEmpty);
    },
  );

  test('verified STRM still falls back when disk space is low', () async {
    final events = <String>[];
    final engine = _PreparingCacheEngine(events: events);
    final storage = _CacheStorage(events)..freeBytes = 64 << 20;
    final controller = _controller(
      engine: engine,
      storage: storage,
      resolver: _Resolver(
        sourceRequest: fixtureRequest('https://source.invalid/video'),
      ),
    );
    addTearDown(controller.shutdown);
    await controller.start();
    expect(controller.state.phase, PlaybackPhase.ready);
    expect(
      controller.state.cacheRuntimeMode,
      PlaybackCacheRuntimeMode.memoryFallback,
    );
    expect(
      controller.state.cacheFallbackReason,
      PlaybackCacheFallbackReason.lowSpace,
    );
    expect(storage.activeSessions, 0);
  });

  test(
    'cache recreation prepares source again on replacement engine',
    () async {
      final events = <String>[];
      final source = fixtureRequest('https://source.invalid/video');
      final first = _PreparingCacheEngine(
        events: events,
        requireRecreationAfterOpen: true,
      );
      final second = _PreparingCacheEngine(events: events)
        ..verifiedBytes = 5 << 30;
      final controller = _controller(
        engine: first,
        storage: _CacheStorage(events),
        resolver: _Resolver(sourceRequest: source),
        engineRecreator: (_) async => second,
      );
      addTearDown(controller.shutdown);
      await controller.start();
      await controller.handleMemoryPressure();
      expect(controller.state.phase, PlaybackPhase.ready);
      expect(second.openCalls, 1);
      expect(controller.state.plan!.sourceSizeBytes, 5 << 30);
      expect(controller.state.plan!.sourceRequest, same(source));
      expect(
        events.where((event) => event == 'verify').length,
        greaterThanOrEqualTo(3),
      );
    },
  );

  for (final reason in [
    'truncated',
    'source_denied',
    'tls_certificate',
    'cancelled',
    'unknown',
  ]) {
    test(
      'typed source $reason then late native error preserves recovery policy',
      () async {
        final logs = await fileLog();
        final trace = StrmTrace(log: logs.log);
        final events = <String>[];
        final engine = _CacheEngine(events: events);
        final source = fixtureRequest(
          'https://source.invalid/private',
          trace: trace,
        );
        final controller = _controller(
          engine: engine,
          storage: _CacheStorage(events),
          resolver: _Resolver(sourceRequest: source),
          recoveryPolicy: const PlaybackRecoveryPolicy(
            seekRecoveryWindow: Duration(minutes: 1),
            stablePlaybackWindow: Duration(minutes: 1),
          ),
        );
        await controller.start();
        await controller.seekAbsolute(
          const Duration(minutes: 5),
          source: SeekSource.horizontalDrag,
        );
        final failure = SourceInputFailure(
          error: SourceInputException(
            reason,
            httpStatus: reason == 'source_denied' ? 403 : null,
          ),
          trace: trace,
          openAttempt: trace.currentAttempt,
          request: 2,
          stale: false,
        );
        failure.record();
        engine.sourceFailures.add(failure);
        engine.sourceFailures.add(failure);
        if (reason != 'cancelled') {
          engine.errorController.add('source_input_failed');
          engine.logController.add('partial file');
        }
        if (reason == 'truncated') {
          await _waitUntil(() => engine.openCalls == 2);
          expect(controller.state.plan!.sourceRequest, same(source));
          expect(controller.state.plan!.method, PlayMethod.directPlay);
        } else {
          expect(engine.openCalls, 1);
          expect(
            controller.state.phase,
            reason == 'cancelled' ? PlaybackPhase.ready : PlaybackPhase.failed,
          );
        }
        await controller.shutdown();
        await engine.sourceFailures.close();
        trace.finish();
        final exported = await report(logs.log, 'controller-$reason');
        expect(exported.content, contains('reason=$reason'));
        if (reason == 'truncated') {
          expect(exported.content, contains('recoveryExecuted=true'));
        } else {
          expect(exported.content, isNot(contains('recoveryExecuted=true')));
        }
      },
    );
  }

  test(
    'typed source failures require the current trace and open attempt',
    () async {
      final events = <String>[];
      final engine = _CacheEngine(events: events);
      final source = fixtureRequest('https://source.invalid/video');
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        resolver: _Resolver(sourceRequest: source),
      );
      addTearDown(controller.shutdown);
      addTearDown(engine.sourceFailures.close);
      await controller.start();
      final firstAttempt = source.trace.currentAttempt;
      expect(firstAttempt, 1);
      expect(controller.trace, same(source.trace));
      await controller.handleMemoryPressure();
      expect(source.trace.currentAttempt, 2);
      expect(engine.openCalls, 2);

      for (final staleFailure in [
        SourceInputFailure(
          error: const SourceInputException('unknown'),
          trace: StrmTrace(),
          openAttempt: source.trace.currentAttempt,
          request: 2,
          stale: false,
        ),
        SourceInputFailure(
          error: const SourceInputException('unknown'),
          trace: source.trace,
          openAttempt: firstAttempt,
          request: 2,
          stale: false,
        ),
      ]) {
        engine.sourceFailures.add(staleFailure);
        expect(controller.state.phase, PlaybackPhase.ready);
        expect(controller.state.errorMessage, isNull);
      }

      engine.sourceFailures.add(_cacheSourceFailure(controller));
      expect(controller.state.phase, PlaybackPhase.failed);
      expect(controller.state.errorMessage, '源站读取失败，请返回后重试');
    },
  );

  test(
    'cache is resolved and applied before open then cleaned after dispose',
    () async {
      final events = <String>[];
      final diagnostics = <String>[];
      final engine = _CacheEngine(events: events);
      final storage = _CacheStorage(events);
      final controller = _controller(
        engine: engine,
        storage: storage,
        diagnostics: _diagnostics(diagnostics),
      );

      await controller.start();

      expect(events.take(4), ['probe', 'prepare', 'configure', 'open']);
      expect(controller.state.phase, PlaybackPhase.ready);
      expect(controller.state.cacheRuntimeMode, PlaybackCacheRuntimeMode.disk);
      expect(
        controller.state.cacheProfile?.runtimeMode,
        PlaybackCacheRuntimeMode.disk,
      );
      await controller.shutdown();
      expect(events.indexOf('stop'), lessThan(events.indexOf('dispose')));
      expect(events.indexOf('dispose'), lessThan(events.indexOf('cleanup')));
      expect(storage.activeSessions, 0);
      expect(
        diagnostics,
        contains(contains('event=playback_cache_capabilities_resolved')),
      );
      expect(
        diagnostics,
        contains(contains('event=playback_cache_profile_resolved')),
      );
      expect(
        diagnostics,
        contains(contains('event=playback_cache_disk_enabled')),
      );
      expect(
        diagnostics,
        contains(contains('event=playback_cache_snapshot_unavailable')),
      );
      expect(
        diagnostics,
        contains(contains('event=playback_cache_session_cleaned')),
      );
    },
  );

  test(
    'cache creation failure remains nonfatal and confirms memory mode',
    () async {
      final events = <String>[];
      final engine = _CacheEngine(
        events: events,
        snapshot: const PlaybackCacheEngineSnapshot(
          fileCacheBytes: null,
          rawInputRateBytesPerSecond: null,
          seekableRanges: [],
          pausedForCache: false,
          cacheBufferingPercent: null,
          cacheOnDisk: false,
        ),
      );
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
      );
      await controller.start();

      engine.logController.add('Failed to create file cache');
      await Future<void>.delayed(Duration.zero);

      expect(controller.state.phase, PlaybackPhase.ready);
      expect(controller.state.diskCacheFailureObserved, isTrue);
      expect(
        controller.state.cacheRuntimeMode,
        PlaybackCacheRuntimeMode.memoryFallback,
      );
      expect(
        controller.state.cacheFallbackReason,
        PlaybackCacheFallbackReason.mpvCacheCreateFailed,
      );
      await controller.shutdown();
    },
  );

  test('cache failure snapshot errors degrade without escaping', () async {
    final events = <String>[];
    final engine = _CacheEngine(events: events)
      ..snapshotError = StateError('private native read failure');
    final controller = _controller(
      engine: engine,
      storage: _CacheStorage(events),
    );
    await controller.start();

    engine.logController.add('Failed to create file cache');
    await Future<void>.delayed(Duration.zero);

    expect(controller.state.phase, PlaybackPhase.ready);
    expect(
      controller.state.cacheRuntimeMode,
      PlaybackCacheRuntimeMode.unconfirmed,
    );
    expect(
      controller.state.cacheFallbackReason,
      PlaybackCacheFallbackReason.actualModeUnconfirmed,
    );
    await controller.shutdown();
  });

  test('cache failure snapshot reads have a fixed deadline', () async {
    final events = <String>[];
    final diagnostics = <String>[];
    final engine = _CacheEngine(events: events);
    final controller = _controller(
      engine: engine,
      storage: _CacheStorage(events),
      diagnostics: _diagnostics(diagnostics),
      cacheCleanupTimeout: const Duration(milliseconds: 10),
    );
    await controller.start();
    final snapshotGate = Completer<void>();
    engine.snapshotOperation = snapshotGate.future;

    engine.logController.add('Failed to create file cache');
    await _waitUntil(
      () => diagnostics.contains(
        'event=playback_operation_timeout kind=cache_snapshot_read',
      ),
    );

    expect(controller.state.phase, PlaybackPhase.ready);
    expect(
      controller.state.cacheRuntimeMode,
      PlaybackCacheRuntimeMode.unconfirmed,
    );
    snapshotGate.complete();
    await controller.shutdown();
  });

  test(
    'cache creation plus startup failure retries once with memory',
    () async {
      final events = <String>[];
      final session = PlaybackItemSession.forTest('cache-create-retry');
      final engine = _CacheEngine(
        events: events,
        noReadyOnOpen: const {1},
        logsOnOpen: const {
          1: [
            'Failed to create file cache',
            'http: HTTP error 502 Bad Gateway',
          ],
        },
      );
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        session: session,
      );

      await controller.start();

      expect(engine.openCalls, 2);
      expect(controller.state.phase, PlaybackPhase.ready);
      expect(controller.state.plan?.method, PlayMethod.directPlay);
      expect(engine.configuredProfiles.map((profile) => profile.runtimeMode), [
        PlaybackCacheRuntimeMode.disk,
        PlaybackCacheRuntimeMode.memoryFallback,
      ]);
      expect(
        session.hasUsed(AutomaticPlaybackOpenReason.cacheCreateMemoryRetry),
        isTrue,
      );
      expect(session.automaticOpenCount, 2);
      await controller.shutdown();
    },
  );

  test('cache creation memory retry cannot recurse', () async {
    final events = <String>[];
    final session = PlaybackItemSession.forTest('cache-create-one-shot');
    final engine = _CacheEngine(
      events: events,
      noReadyOnOpen: const {1, 2},
      logsOnOpen: const {
        1: ['Failed to create file cache', 'http: HTTP error 502 Bad Gateway'],
      },
    );
    final controller = _controller(
      engine: engine,
      storage: _CacheStorage(events),
      session: session,
      readyTimeout: const Duration(milliseconds: 20),
    );

    await controller.start();

    expect(engine.openCalls, 3);
    expect(controller.state.plan?.method, PlayMethod.transcode);
    expect(
      session.hasUsed(AutomaticPlaybackOpenReason.cacheCreateMemoryRetry),
      isTrue,
    );
    expect(
      session.hasUsed(AutomaticPlaybackOpenReason.startupTranscodeFallback),
      isTrue,
    );
    expect(session.automaticOpenCount, 3);
    await controller.shutdown();
  });

  test('profile recreation preserves the logical item session', () async {
    final events = <String>[];
    final first = _CacheEngine(
      events: events,
      requireRecreationAfterOpen: true,
    );
    final second = _CacheEngine(events: events);
    final storage = _CacheStorage(events);
    final session = PlaybackItemSession.forTest('stable-session');
    final recreatedSessions = <PlaybackItemSessionId>[];
    final controller = _controller(
      engine: first,
      storage: storage,
      session: session,
      engineRecreator: (itemSession) async {
        recreatedSessions.add(itemSession.id);
        return second;
      },
    );
    await controller.start();
    first.positionController.add(const Duration(minutes: 5));
    first.playingController.add(true);

    await controller.setMaximumBitrate(10000000);

    expect(recreatedSessions, [session.id]);
    expect(controller.sessionId, session.id);
    expect(second.openCalls, 1);
    expect(controller.state.phase, PlaybackPhase.ready);
    await controller.shutdown();
  });

  test('engine recreation reapplies an explicit subtitle disable', () async {
    final events = <String>[];
    final first = _CacheEngine(
      events: events,
      requireRecreationAfterOpen: true,
    );
    final second = _CacheEngine(events: events);
    final storage = _CacheStorage(events);
    final controller = _controller(
      engine: first,
      storage: storage,
      engineRecreator: (_) async => second,
    );

    await controller.start();
    await controller.selectSubtitleStream(null);
    await controller.setMaximumBitrate(10000000);

    expect(first.selectedSubtitleTrackIds, [null]);
    expect(second.selectedSubtitleTrackIds, [null]);
    expect(
      controller.state.subtitleSelectionStatus,
      SubtitleSelectionStatus.disabled,
    );
    await controller.shutdown();
  });

  test(
    'late subtitle tracks from the old engine cannot affect the new engine',
    () async {
      final events = <String>[];
      final diagnostics = <String>[];
      final first = _CacheEngine(
        events: events,
        requireRecreationAfterOpen: true,
        keepSubtitleStreamOpenAfterDispose: true,
      );
      final second = _CacheEngine(events: events);
      second.onOpen = () {
        Timer.run(() {
          first.subtitleController.add(const [
            EngineTrack(id: '3', title: 'Chinese'),
          ]);
          second.subtitleController.add(const [
            EngineTrack(id: '3', title: 'Chinese'),
          ]);
        });
      };
      final controller = _controller(
        engine: first,
        storage: _CacheStorage(events),
        resolver: const _SubtitleResolver(),
        engineRecreator: (_) async => second,
        diagnostics: _diagnostics(diagnostics),
      );

      await controller.start();
      final pendingSelection = controller.selectSubtitleStream(3);
      await _waitUntil(() => first.subtitleController.hasListener);

      await controller.setMaximumBitrate(10000000);
      await pendingSelection;

      expect(first.selectedSubtitleTrackIds, isEmpty);
      expect(second.selectedSubtitleTrackIds, ['3']);
      expect(
        controller.state.subtitleSelectionStatus,
        SubtitleSelectionStatus.appliedEmbedded,
      );
      expect(controller.state.appliedSubtitleStreamIndex, 3);
      await first.subtitleController.close();
      await controller.shutdown();
    },
  );

  test(
    'resume anchor is resolved before cache setup and reused for seek',
    () async {
      final events = <String>[];
      final engine = _CacheEngine(events: events);
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        item: _item.copyWith(
          userData: const EmbyUserData(playbackPositionTicks: 3000000000),
        ),
        cacheSettings: const PlaybackCacheSettings(
          mode: PlaybackCacheMode.fullReadAhead,
        ),
      );

      await controller.start();

      expect(engine.lastProfile?.readAheadAnchor, const Duration(minutes: 5));
      expect(engine.seekCalls, 1);
      expect(controller.state.position, const Duration(minutes: 5));
      expect(
        engine.lastProfile?.readAheadStrategy,
        PlaybackCacheReadAheadStrategy.mediaEnd,
      );
      await controller.shutdown();
    },
  );

  test('full read-ahead does not reopen at the bounded budget', () async {
    final events = <String>[];
    final engine = _CacheEngine(
      events: events,
      snapshot: const PlaybackCacheEngineSnapshot(
        fileCacheBytes: 500 << 20,
        rawInputRateBytesPerSecond: 8 << 20,
        seekableRanges: [],
        pausedForCache: false,
        cacheBufferingPercent: 0,
        cacheOnDisk: true,
      ),
    );
    final controller = _controller(
      engine: engine,
      storage: _CacheStorage(events),
      cacheSettings: const PlaybackCacheSettings(
        mode: PlaybackCacheMode.fullReadAhead,
        reservedFreeBytes: 2 << 30,
      ),
    );

    await controller.start();
    expect(
      controller.state.cacheProfile?.budgetPolicy,
      PlaybackCacheBudgetPolicy.lowSpaceOnly,
    );
    expect(engine.openCalls, 1);

    await controller.seekAbsolute(
      const Duration(minutes: 5),
      source: SeekSource.controls,
    );

    expect(engine.openCalls, 1);
    await controller.shutdown();
  });

  test(
    'executed seeks only move the full read-ahead anchor backward',
    () async {
      final events = <String>[];
      final engine = _CacheEngine(events: events);
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        item: _item.copyWith(
          userData: const EmbyUserData(playbackPositionTicks: 3000000000),
        ),
        cacheSettings: const PlaybackCacheSettings(
          mode: PlaybackCacheMode.fullReadAhead,
          reservedFreeBytes: 2 << 30,
        ),
      );

      await controller.start();
      expect(
        controller.state.cacheProfile?.readAheadAnchor,
        const Duration(minutes: 5),
      );

      await controller.seekAbsolute(
        const Duration(minutes: 3),
        source: SeekSource.controls,
      );
      expect(
        controller.state.cacheProfile?.readAheadAnchor,
        const Duration(minutes: 3),
      );

      await controller.seekAbsolute(
        const Duration(minutes: 10),
        source: SeekSource.controls,
      );
      expect(
        controller.state.cacheProfile?.readAheadAnchor,
        const Duration(minutes: 3),
      );
      await controller.shutdown();
    },
  );

  test('reaching the confirmed media end does not reopen the player', () async {
    final events = <String>[];
    final engine = _CacheEngine(
      events: events,
      snapshot: const PlaybackCacheEngineSnapshot(
        fileCacheBytes: 500 << 20,
        rawInputRateBytesPerSecond: 8 << 20,
        seekableRanges: [
          PlaybackCacheRange(start: Duration.zero, end: Duration(hours: 1)),
        ],
        pausedForCache: false,
        cacheBufferingPercent: 100,
        cacheOnDisk: true,
      ),
    );
    final controller = _controller(
      engine: engine,
      storage: _CacheStorage(events),
      cacheSettings: const PlaybackCacheSettings(
        mode: PlaybackCacheMode.fullReadAhead,
        reservedFreeBytes: 2 << 30,
      ),
    );

    await controller.start();

    expect(controller.state.fullReadAheadReachedEnd, isTrue);
    expect(
      controller.state.cacheObservation?.actualContinuousEnd,
      const Duration(hours: 1),
    );
    engine.completedController.add(true);
    await Future<void>.delayed(Duration.zero);
    expect(controller.state.isCompleted, isTrue);
    expect(engine.openCalls, 1);
    await controller.shutdown();
  });

  test(
    'executed seek enforces the cache budget with one memory reopen',
    () async {
      final events = <String>[];
      final engine = _CacheEngine(
        events: events,
        snapshot: const PlaybackCacheEngineSnapshot(
          fileCacheBytes: 0,
          rawInputRateBytesPerSecond: 8 << 20,
          seekableRanges: [],
          pausedForCache: false,
          cacheBufferingPercent: 0,
          cacheOnDisk: true,
        ),
      );
      final session = PlaybackItemSession.forTest('budget-session');
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        session: session,
      );
      await controller.start();
      engine.snapshot = const PlaybackCacheEngineSnapshot(
        fileCacheBytes: 500 << 20,
        rawInputRateBytesPerSecond: 8 << 20,
        seekableRanges: [],
        pausedForCache: false,
        cacheBufferingPercent: 0,
        cacheOnDisk: true,
      );

      final result = await controller.seekAbsolute(
        const Duration(minutes: 5),
        source: SeekSource.controls,
      );

      expect(result.disposition, SeekDisposition.executed);
      expect(engine.openCalls, 2);
      expect(
        controller.state.cacheRuntimeMode,
        PlaybackCacheRuntimeMode.memoryFallback,
      );
      expect(
        controller.state.cacheFallbackReason,
        PlaybackCacheFallbackReason.sessionBudgetReached,
      );
      expect(
        session.hasUsed(AutomaticPlaybackOpenReason.cacheSafetyReopen),
        isTrue,
      );
      await controller.handleMemoryPressure();
      expect(engine.openCalls, 2);
      await controller.shutdown();
    },
  );

  test('approved seek failure is deduped and recovered once', () async {
    final events = <String>[];
    final engine = _CacheEngine(events: events);
    final session = PlaybackItemSession.forTest('recovery-session');
    final controller = _controller(
      engine: engine,
      storage: _CacheStorage(events),
      session: session,
      recoveryPolicy: const PlaybackRecoveryPolicy(
        seekRecoveryWindow: Duration(minutes: 1),
        stablePlaybackWindow: Duration(minutes: 1),
      ),
    );
    await controller.start();
    engine.playingController.add(true);
    await controller.seekAbsolute(
      const Duration(minutes: 5),
      source: SeekSource.horizontalDrag,
    );

    engine.logController.add('partial file');
    engine.errorController.add('partial file');
    await _waitUntil(() => engine.openCalls == 2);

    expect(controller.state.phase, PlaybackPhase.ready);
    expect(engine.openCalls, 2);
    expect(
      session.hasUsed(AutomaticPlaybackOpenReason.runtimeSameMethodRecovery),
      isTrue,
    );

    await controller.seekAbsolute(
      const Duration(minutes: 6),
      source: SeekSource.horizontalDrag,
    );
    engine.errorController.add('Seek failed');
    await _waitUntil(() => controller.state.phase == PlaybackPhase.failed);
    expect(controller.state.errorMessage, '播放连接异常，自动恢复失败，请返回后重试');
    expect(engine.openCalls, 2);
    await controller.shutdown();
  });

  test('stable playback closes the seek recovery window', () async {
    final events = <String>[];
    final engine = _CacheEngine(events: events);
    var now = DateTime.utc(2026, 8, 10);
    final controller = _controller(
      engine: engine,
      storage: _CacheStorage(events),
      clock: () => now,
      recoveryPolicy: const PlaybackRecoveryPolicy(
        seekRecoveryWindow: Duration(seconds: 30),
        stablePlaybackWindow: Duration(seconds: 5),
      ),
    );
    await controller.start();
    engine.playingController.add(true);
    await controller.seekAbsolute(
      const Duration(minutes: 5),
      source: SeekSource.controls,
    );
    now = now.add(const Duration(seconds: 1));
    engine.positionController.add(const Duration(minutes: 5, seconds: 1));
    now = now.add(const Duration(seconds: 6));
    engine.positionController.add(const Duration(minutes: 5, seconds: 7));

    engine.errorController.add('error reading packet');
    await _waitUntil(() => controller.state.phase == PlaybackPhase.failed);

    expect(engine.openCalls, 1);
    await controller.shutdown();
  });

  test(
    'approved failure outside the absolute seek window never recovers',
    () async {
      final events = <String>[];
      final engine = _CacheEngine(events: events);
      var now = DateTime.utc(2026, 8, 10);
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        clock: () => now,
        recoveryPolicy: const PlaybackRecoveryPolicy(
          seekRecoveryWindow: Duration(seconds: 15),
          stablePlaybackWindow: Duration(minutes: 1),
        ),
      );
      await controller.start();
      await controller.seekAbsolute(
        const Duration(minutes: 5),
        source: SeekSource.controls,
      );
      now = now.add(const Duration(seconds: 15, microseconds: 1));

      engine.errorController.add('partial file');
      await _waitUntil(() => controller.state.phase == PlaybackPhase.failed);

      expect(engine.openCalls, 1);
      await controller.shutdown();
    },
  );

  test('low space before open prevents a disk cache session', () async {
    final events = <String>[];
    final diagnostics = <String>[];
    final storage = _CacheStorage(events)..freeBytes = (2 << 30) + (100 << 20);
    final engine = _CacheEngine(events: events);
    final controller = _controller(
      engine: engine,
      storage: storage,
      diagnostics: _diagnostics(diagnostics),
    );

    await controller.start();

    expect(engine.openCalls, 1);
    expect(
      controller.state.cacheRuntimeMode,
      PlaybackCacheRuntimeMode.memoryFallback,
    );
    expect(
      controller.state.cacheFallbackReason,
      PlaybackCacheFallbackReason.lowSpace,
    );
    expect(events, contains('cleanup'));
    expect(
      diagnostics
          .where((line) => line.contains('event=playback_cache_low_space'))
          .length,
      1,
    );
    await controller.shutdown();
  });

  test(
    'memory pressure uses the shared safety reopen and 64 MiB cap',
    () async {
      final events = <String>[];
      final diagnostics = <String>[];
      final engine = _CacheEngine(events: events);
      final session = PlaybackItemSession.forTest('memory-pressure-session');
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        session: session,
        diagnostics: _diagnostics(diagnostics),
      );
      await controller.start();

      await controller.handleMemoryPressure();

      expect(engine.openCalls, 2);
      expect(
        controller.state.cacheFallbackReason,
        PlaybackCacheFallbackReason.memoryPressure,
      );
      expect(
        diagnostics,
        contains(contains('event=playback_cache_memory_pressure')),
      );
      expect(
        controller.state.cacheProfile?.totalMetadataBytes,
        lessThanOrEqualTo(64 << 20),
      );
      expect(
        session.hasUsed(AutomaticPlaybackOpenReason.cacheSafetyReopen),
        isTrue,
      );
      await controller.shutdown();
    },
  );

  test('memory pressure recovery suppresses stale connection errors', () async {
    final events = <String>[];
    final diagnostics = <String>[];
    final engine = _CacheEngine(events: events);
    final controller = _controller(
      engine: engine,
      storage: _CacheStorage(events),
      diagnostics: _diagnostics(diagnostics),
    );
    final observedErrors = <String>[];
    controller.addListener(() {
      final error = controller.state.errorMessage;
      if (error != null) observedErrors.add(error);
    });
    await controller.start();
    final snapshotGate = Completer<void>();
    engine.snapshotOperation = snapshotGate.future;

    final pressure = controller.handleMemoryPressure();
    await _waitUntil(() => engine.snapshotReads >= 2);
    engine.errorController.add('network connection failed');
    await Future<void>.delayed(Duration.zero);

    expect(controller.state.phase, PlaybackPhase.ready);
    expect(controller.state.errorMessage, isNull);
    expect(observedErrors, isEmpty);

    snapshotGate.complete();
    await pressure;

    expect(engine.openCalls, 2);
    expect(controller.state.phase, PlaybackPhase.ready);
    expect(controller.state.errorMessage, isNull);
    expect(
      diagnostics,
      contains(
        contains(
          'event=playback_engine_error_suppressed '
          'context=cache_safety_reopen',
        ),
      ),
    );

    engine.errorController.add('network connection failed');
    await Future<void>.delayed(Duration.zero);

    expect(controller.state.phase, PlaybackPhase.failed);
    expect(controller.state.errorMessage, '无法连接媒体流');
    expect(observedErrors, ['无法连接媒体流']);
    await controller.shutdown();
  });

  test('cache safety does not suppress replacement engine errors', () async {
    final events = <String>[];
    final engine = _CacheEngine(events: events);
    final controller = _controller(
      engine: engine,
      storage: _CacheStorage(events),
    );
    await controller.start();
    final pressureSnapshotGate = Completer<void>();
    final replacementSnapshotGate = Completer<void>();
    engine.snapshotOperation = pressureSnapshotGate.future;
    engine.onOpen = () {
      if (engine.openCalls == 2) {
        engine.snapshotOperation = replacementSnapshotGate.future;
      }
    };

    final pressure = controller.handleMemoryPressure();
    await _waitUntil(() => engine.snapshotReads >= 2);
    pressureSnapshotGate.complete();
    await _waitUntil(
      () =>
          engine.openCalls == 2 &&
          controller.state.phase == PlaybackPhase.ready,
    );

    engine.errorController.add('network connection failed');
    await Future<void>.delayed(Duration.zero);

    expect(controller.state.phase, PlaybackPhase.failed);
    expect(controller.state.errorMessage, '无法连接媒体流');

    replacementSnapshotGate.complete();
    await pressure;
    await controller.shutdown();
  });

  test(
    'deferred cache safety errors surface when reopen is unavailable',
    () async {
      final events = <String>[];
      final engine = _CacheEngine(events: events);
      final session = PlaybackItemSession.forTest('deferred-safety-error');
      expect(
        session.tryReserveAutomaticOpen(
          AutomaticPlaybackOpenReason.cacheSafetyReopen,
        ),
        isTrue,
      );
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        session: session,
      );
      await controller.start();

      final snapshotReadsBefore = engine.snapshotReads;
      final snapshotGate = Completer<void>();
      engine.snapshotOperation = snapshotGate.future;
      final pressure = controller.handleMemoryPressure();
      await _waitUntil(() => engine.snapshotReads > snapshotReadsBefore);

      engine.errorController.add('network connection failed');
      await Future<void>.delayed(Duration.zero);

      expect(controller.state.phase, PlaybackPhase.ready);
      expect(controller.state.errorMessage, isNull);

      snapshotGate.complete();
      await pressure;

      expect(controller.state.phase, PlaybackPhase.failed);
      expect(controller.state.errorMessage, '无法连接媒体流');
      expect(engine.openCalls, 1);
      await controller.shutdown();
    },
  );

  test('memory pressure recovery defers typed source failures', () async {
    final events = <String>[];
    final diagnostics = <String>[];
    final engine = _PreparingCacheEngine(events: events);
    final controller = _controller(
      engine: engine,
      storage: _CacheStorage(events),
      resolver: _Resolver(
        sourceRequest: fixtureRequest('https://source.invalid/video'),
      ),
      diagnostics: _diagnostics(diagnostics),
    );
    final observedErrors = <String>[];
    controller.addListener(() {
      final error = controller.state.errorMessage;
      if (error != null) observedErrors.add(error);
    });
    await controller.start();
    expect(controller.state.cacheRuntimeMode, PlaybackCacheRuntimeMode.disk);
    final snapshotReadsBefore = engine.snapshotReads;
    final snapshotGate = Completer<void>();
    engine.snapshotOperation = snapshotGate.future;

    final pressure = controller.handleMemoryPressure();
    await _waitUntil(() => engine.snapshotReads > snapshotReadsBefore);
    final failure = _cacheSourceFailure(controller);
    engine.sourceFailures.add(failure);
    engine.sourceFailures.add(failure);
    engine.errorController.add('source_input_failed');

    expect(controller.state.phase, PlaybackPhase.ready);
    expect(controller.state.errorMessage, isNull);
    expect(observedErrors, isEmpty);

    snapshotGate.complete();
    await pressure;

    expect(engine.openCalls, 2);
    expect(controller.state.phase, PlaybackPhase.ready);
    expect(controller.state.errorMessage, isNull);
    expect(observedErrors, isEmpty);
    expect(
      diagnostics.where(
        (line) => line.contains('event=playback_engine_error_suppressed'),
      ),
      hasLength(1),
    );
    await controller.shutdown();
    await engine.sourceFailures.close();
  });

  test(
    'cache safety does not defer replacement typed source failures',
    () async {
      final events = <String>[];
      final engine = _PreparingCacheEngine(events: events);
      final reporter = _GatedStartReporter();
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        resolver: _Resolver(
          sourceRequest: fixtureRequest('https://source.invalid/video'),
        ),
        reporter: reporter,
      );
      await controller.start();
      final replacementStartGate = Completer<void>();
      reporter.startGate = replacementStartGate.future;
      var pressureCompleted = false;
      final pressure = controller.handleMemoryPressure().whenComplete(() {
        pressureCompleted = true;
      });
      await _waitUntil(() => reporter.startCalls == 2);
      expect(controller.state.phase, PlaybackPhase.ready);
      expect(pressureCompleted, isFalse);

      engine.sourceFailures.add(_cacheSourceFailure(controller));
      engine.errorController.add('source_input_failed');

      expect(controller.state.phase, PlaybackPhase.failed);
      expect(controller.state.errorMessage, '源站读取失败，请返回后重试');
      replacementStartGate.complete();
      await pressure;
      await controller.shutdown();
      await engine.sourceFailures.close();
    },
  );

  test('cache safety keeps replacement typed startup failures fatal', () async {
    final events = <String>[];
    final diagnostics = <String>[];
    final engine = _PreparingCacheEngine(events: events);
    final controller = _controller(
      engine: engine,
      storage: _CacheStorage(events),
      resolver: _Resolver(
        sourceRequest: fixtureRequest('https://source.invalid/video'),
      ),
      diagnostics: _diagnostics(diagnostics),
    );
    await controller.start();
    engine.onOpen = () {
      if (engine.openCalls == 2) {
        engine.sourceFailures.add(_cacheSourceFailure(controller));
      }
    };

    await controller.handleMemoryPressure();

    expect(engine.openCalls, 2);
    expect(controller.state.phase, PlaybackPhase.failed);
    expect(controller.state.errorMessage, '播放失败，请返回后重试');
    expect(
      diagnostics.where(
        (line) => line.contains('event=playback_engine_error_suppressed'),
      ),
      isEmpty,
    );
    await controller.shutdown();
    await engine.sourceFailures.close();
  });

  test(
    'deferred typed source failures surface when reopen is unavailable',
    () async {
      final events = <String>[];
      final engine = _PreparingCacheEngine(events: events);
      final session = PlaybackItemSession.forTest(
        'deferred-typed-safety-error',
      );
      expect(
        session.tryReserveAutomaticOpen(
          AutomaticPlaybackOpenReason.cacheSafetyReopen,
        ),
        isTrue,
      );
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        resolver: _Resolver(
          sourceRequest: fixtureRequest('https://source.invalid/video'),
        ),
        session: session,
      );
      await controller.start();
      final snapshotReadsBefore = engine.snapshotReads;
      final snapshotGate = Completer<void>();
      engine.snapshotOperation = snapshotGate.future;
      final pressure = controller.handleMemoryPressure();
      await _waitUntil(() => engine.snapshotReads > snapshotReadsBefore);

      // A typed failure must supersede a less specific native error, without
      // being lost to the event-deduplication guard when it is replayed.
      engine.errorController.add('network connection failed');
      final failure = _cacheSourceFailure(controller);
      engine.sourceFailures.add(failure);
      engine.sourceFailures.add(failure);
      expect(controller.state.phase, PlaybackPhase.ready);
      expect(controller.state.errorMessage, isNull);

      snapshotGate.complete();
      await pressure;

      expect(engine.openCalls, 1);
      expect(controller.state.phase, PlaybackPhase.failed);
      expect(controller.state.errorMessage, '源站读取失败，请返回后重试');
      await controller.shutdown();
      await engine.sourceFailures.close();
    },
  );

  test('resume seek timeout is not reported as a connection failure', () {
    expect(
      PlaybackController.friendlyPlaybackError(
        TimeoutException('Resume seek did not settle'),
      ),
      '恢复播放位置超时，请重试',
    );
  });

  test('resume seek settle timeout keeps its specific startup error', () async {
    final events = <String>[];
    final engine = _CacheEngine(events: events, emitPositionOnSeek: false);
    final controller = _controller(
      engine: engine,
      storage: _CacheStorage(events),
      item: _item.copyWith(
        userData: const EmbyUserData(playbackPositionTicks: 3000000000),
      ),
      resumeVerificationTimeout: const Duration(milliseconds: 10),
    );

    await controller.start();

    expect(controller.state.phase, PlaybackPhase.failed);
    expect(controller.state.errorMessage, '直连失败，服务器转码也不可用：恢复播放位置超时，请重试');
    expect(controller.state.errorMessage, isNot(contains('连接')));
    expect(engine.seekCalls, 2);
    await controller.shutdown();
  });

  test('repeated memory pressure requests perform one safety reopen', () async {
    final events = <String>[];
    final engine = _CacheEngine(events: events);
    final controller = _controller(
      engine: engine,
      storage: _CacheStorage(events),
    );
    await controller.start();

    await Future.wait([
      controller.handleMemoryPressure(),
      controller.handleMemoryPressure(),
    ]);

    expect(engine.openCalls, 2);
    await controller.shutdown();
  });

  test('cache safety reopen has one fixed total deadline', () async {
    final events = <String>[];
    final engine = _CacheEngine(events: events, noReadyOnOpen: const {2});
    final controller = _controller(
      engine: engine,
      storage: _CacheStorage(events),
      readyTimeout: const Duration(hours: 1),
      recoveryPolicy: const PlaybackRecoveryPolicy(
        recoveryAttemptTimeout: Duration(milliseconds: 20),
      ),
    );
    await controller.start();

    await controller.handleMemoryPressure().timeout(
      const Duration(milliseconds: 500),
    );

    expect(engine.openCalls, 2);
    expect(controller.state.phase, PlaybackPhase.failed);
    expect(controller.state.errorMessage, '缓存调整失败，请返回后重试');
    engine.durationController.add(const Duration(hours: 2));
    engine.positionController.add(const Duration(minutes: 45));
    await Future<void>.delayed(Duration.zero);
    expect(engine.openCalls, 2);
    expect(controller.state.phase, PlaybackPhase.failed);
    expect(controller.state.position, isNot(const Duration(minutes: 45)));
    await controller.shutdown();
  });

  test('shutdown bounds an in-flight cache status refresh', () async {
    final events = <String>[];
    final diagnostics = <String>[];
    final storage = _CacheStorage(events);
    final engine = _CacheEngine(events: events);
    final controller = _controller(
      engine: engine,
      storage: storage,
      diagnostics: _diagnostics(diagnostics),
      cacheCleanupTimeout: const Duration(milliseconds: 10),
    );
    await controller.start();
    final freeBytesGate = Completer<void>();
    storage.freeBytesGate = freeBytesGate.future;

    final seek = controller.seekAbsolute(
      const Duration(minutes: 5),
      source: SeekSource.controls,
    );
    await _waitUntil(() => storage.freeReads >= 2);

    await controller.shutdown().timeout(const Duration(milliseconds: 200));

    expect(controller.state.phase, PlaybackPhase.idle);
    expect(
      diagnostics,
      contains('event=playback_operation_timeout kind=cache_cleanup'),
    );
    freeBytesGate.complete();
    expect((await seek).disposition, SeekDisposition.executed);
  });

  test('initial cache monitor refresh has a fixed deadline', () async {
    final events = <String>[];
    final diagnostics = <String>[];
    final freeBytesGate = Completer<void>();
    final storage = _CacheStorage(events)..freeBytesGate = freeBytesGate.future;
    final controller = _controller(
      engine: _CacheEngine(events: events),
      storage: storage,
      diagnostics: _diagnostics(diagnostics),
      cacheCleanupTimeout: const Duration(milliseconds: 10),
    );

    await controller.start().timeout(const Duration(milliseconds: 200));

    expect(controller.state.phase, PlaybackPhase.ready);
    expect(
      controller.state.cacheRuntimeMode,
      PlaybackCacheRuntimeMode.unconfirmed,
    );
    expect(
      diagnostics,
      contains('event=playback_operation_timeout kind=cache_monitor_start'),
    );
    freeBytesGate.complete();
    await controller.shutdown();
    expect(storage.activeSessions, 0);
  });

  test(
    'recovery waits while inactive and resumes with prior play intent',
    () async {
      final events = <String>[];
      final engine = _CacheEngine(events: events);
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        recoveryPolicy: const PlaybackRecoveryPolicy(
          seekRecoveryWindow: Duration(minutes: 1),
          stablePlaybackWindow: Duration(minutes: 1),
        ),
      );
      await controller.start();
      engine.playingController.add(true);
      await controller.seekAbsolute(
        const Duration(minutes: 5),
        source: SeekSource.remote,
      );
      await controller.pauseForLifecycle();
      engine.errorController.add('Input/output error');
      await Future<void>.delayed(Duration.zero);

      expect(controller.state.phase, PlaybackPhase.recoveryPending);
      expect(engine.openCalls, 1);

      await controller.resumeForLifecycle();
      await _waitUntil(() => engine.openCalls == 2);

      expect(controller.state.phase, PlaybackPhase.ready);
      expect(controller.state.isPlaying, isTrue);
      await controller.shutdown();
    },
  );

  test('100 requests perform only two post-seek cache checks', () async {
    final events = <String>[];
    final seekGate = Completer<void>();
    final engine = _CacheEngine(events: events, seekGate: seekGate);
    final storage = _CacheStorage(events);
    final controller = _controller(engine: engine, storage: storage);
    await controller.start();
    final readsBefore = engine.snapshotReads;
    final freeReadsBefore = storage.freeReads;

    final requests = List<Future<SeekResult>>.generate(
      100,
      (index) => controller.seekAbsolute(
        Duration(seconds: index + 1),
        source: SeekSource.horizontalDrag,
      ),
    );
    await _waitUntil(() => engine.seekCalls == 1);
    seekGate.complete();
    final results = await Future.wait(requests);

    expect(engine.seekCalls, 2);
    expect(engine.maxConcurrentSeeks, 1);
    expect(
      results.where((result) => result.disposition == SeekDisposition.executed),
      hasLength(2),
    );
    expect(engine.snapshotReads - readsBefore, 2);
    expect(storage.freeReads - freeReadsBefore, 2);
    await controller.shutdown();
  });

  test(
    'acceptance overrides replace profile targets for one controller',
    () async {
      final events = <String>[];
      final engine = _CacheEngine(events: events);
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        testOverrides: const PlaybackDiagnosticsTestOverrides(
          streamBufferBytes: 2 << 20,
          sessionTargetBytes: 256 << 20,
        ),
      );

      await controller.start();

      expect(engine.lastProfile?.streamBufferBytes, 2 << 20);
      expect(engine.lastProfile?.sessionTargetBytes, 256 << 20);
      await controller.shutdown();
    },
  );

  test('simulated low storage uses the normal safe fallback path', () async {
    final events = <String>[];
    final engine = _CacheEngine(events: events);
    final controller = _controller(
      engine: engine,
      storage: _CacheStorage(events),
      testOverrides: const PlaybackDiagnosticsTestOverrides(
        storageSimulation: PlaybackDiagnosticsStorageSimulation.lowSpace,
      ),
    );

    await controller.start();

    expect(
      controller.state.cacheRuntimeMode,
      PlaybackCacheRuntimeMode.memoryFallback,
    );
    expect(
      controller.state.cacheFallbackReason,
      PlaybackCacheFallbackReason.lowSpace,
    );
    await controller.shutdown();
  });

  test(
    'acceptance failure observations are bounded and use real recovery',
    () async {
      final events = <String>[];
      final engine = _CacheEngine(
        events: events,
        snapshot: const PlaybackCacheEngineSnapshot(
          fileCacheBytes: null,
          rawInputRateBytesPerSecond: null,
          seekableRanges: [],
          pausedForCache: false,
          cacheBufferingPercent: null,
          cacheOnDisk: false,
        ),
      );
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        recoveryPolicy: const PlaybackRecoveryPolicy(
          seekRecoveryWindow: Duration(minutes: 1),
          stablePlaybackWindow: Duration(minutes: 1),
        ),
        testOverrides: const PlaybackDiagnosticsTestOverrides(
          injectApprovedSeekFailureAfterNextExecutedSeek: true,
          forceCacheCreateFailureObservation: true,
        ),
      );

      await controller.start();
      expect(controller.state.diskCacheFailureObserved, isTrue);
      expect(
        controller.state.cacheRuntimeMode,
        PlaybackCacheRuntimeMode.memoryFallback,
      );
      await controller.seekAbsolute(
        const Duration(minutes: 5),
        source: SeekSource.controls,
      );
      await _waitUntil(() => engine.openCalls == 2);

      expect(controller.state.phase, PlaybackPhase.ready);
      expect(engine.openCalls, 2);
      await controller.shutdown();
    },
  );

  test(
    'same-method recovery failure uses one transcode fallback transaction',
    () async {
      final events = <String>[];
      final reporter = _TrackingReporter();
      final session = PlaybackItemSession.forTest('recovery-transcode');
      final engine = _CacheEngine(events: events, noReadyOnOpen: const {2});
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        session: session,
        reporter: reporter,
        readyTimeout: const Duration(milliseconds: 20),
        recoveryPolicy: const PlaybackRecoveryPolicy(
          seekRecoveryWindow: Duration(minutes: 1),
          stablePlaybackWindow: Duration(minutes: 1),
        ),
      );

      await controller.start();
      await controller.seekAbsolute(
        const Duration(minutes: 5),
        source: SeekSource.horizontalDrag,
      );
      engine.errorController.add('partial file');
      await _waitUntil(() => engine.openCalls == 3);

      expect(controller.state.phase, PlaybackPhase.ready);
      expect(controller.state.plan?.method, PlayMethod.transcode);
      expect(controller.sessionId, session.id);
      expect(reporter.activateCalls, 3);
      expect(reporter.stopCalls, 2);
      expect(
        session.hasUsed(AutomaticPlaybackOpenReason.runtimeSameMethodRecovery),
        isTrue,
      );
      expect(
        session.hasUsed(AutomaticPlaybackOpenReason.runtimeTranscodeRecovery),
        isTrue,
      );

      await controller.shutdown();
      expect(reporter.stopCalls, 3);
    },
  );

  test('runtime recovery has one fixed total deadline', () async {
    final events = <String>[];
    final diagnostics = <String>[];
    final engine = _CacheEngine(events: events, noReadyOnOpen: const {2});
    final controller = _controller(
      engine: engine,
      storage: _CacheStorage(events),
      diagnostics: _diagnostics(diagnostics),
      readyTimeout: const Duration(hours: 1),
      recoveryPolicy: const PlaybackRecoveryPolicy(
        seekRecoveryWindow: Duration(minutes: 1),
        stablePlaybackWindow: Duration(minutes: 1),
        recoveryAttemptTimeout: Duration(milliseconds: 20),
      ),
    );
    await controller.start();
    await controller.seekAbsolute(
      const Duration(minutes: 5),
      source: SeekSource.controls,
    );

    engine.errorController.add('partial file');
    await _waitUntil(() => controller.state.phase == PlaybackPhase.failed);

    expect(engine.openCalls, 2);
    expect(controller.state.errorMessage, '播放连接异常，自动恢复失败，请返回后重试');
    expect(
      diagnostics,
      contains('event=playback_seek_recovery_failed fingerprint=partial_file'),
    );
    engine.durationController.add(const Duration(hours: 2));
    engine.positionController.add(const Duration(minutes: 45));
    await Future<void>.delayed(Duration.zero);
    expect(engine.openCalls, 2);
    expect(controller.state.phase, PlaybackPhase.failed);
    expect(controller.state.position, isNot(const Duration(minutes: 45)));
    await controller.shutdown();
  });

  test('stale engine events cannot write through a new generation', () async {
    final events = <String>[];
    final stopGate = Completer<void>();
    final engine = _CacheEngine(events: events, stopGate: stopGate);
    final controller = _controller(
      engine: engine,
      storage: _CacheStorage(events),
    );
    await controller.start();
    engine.positionController.add(const Duration(minutes: 5));

    final reconfigure = controller.setMaximumBitrate(10 * 1000 * 1000);
    await _waitUntil(() => events.contains('stop'));
    engine.positionController.add(const Duration(minutes: 55));
    engine.errorController.add('late old-engine failure');

    expect(controller.state.position, const Duration(minutes: 5));
    expect(controller.state.phase, isNot(PlaybackPhase.failed));
    stopGate.complete();
    await reconfigure;
    expect(controller.state.position, const Duration(minutes: 5));
    await controller.shutdown();
  });

  test(
    'shutdown cancels queued reconfiguration before it can reopen',
    () async {
      final events = <String>[];
      final stopGate = Completer<void>();
      final engine = _CacheEngine(events: events, stopGate: stopGate);
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
      );
      await controller.start();

      final first = controller.setMaximumBitrate(10 * 1000 * 1000);
      await _waitUntil(() => events.contains('stop'));
      final pending = controller.setMaximumBitrate(20 * 1000 * 1000);
      final shutdown = controller.shutdown();

      await Future.wait([
        first,
        pending,
      ]).timeout(const Duration(milliseconds: 200));
      stopGate.complete();
      await shutdown;
      expect(engine.openCalls, 1);
      expect(controller.state.phase, PlaybackPhase.idle);
    },
  );

  test(
    'shutdown cancels active runtime recovery before it can reopen',
    () async {
      final events = <String>[];
      final stopGate = Completer<void>();
      final engine = _CacheEngine(events: events, stopGate: stopGate);
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        recoveryPolicy: const PlaybackRecoveryPolicy(
          seekRecoveryWindow: Duration(minutes: 1),
          stablePlaybackWindow: Duration(minutes: 1),
        ),
      );
      await controller.start();
      await controller.seekAbsolute(
        const Duration(minutes: 5),
        source: SeekSource.controls,
      );

      engine.errorController.add('partial file');
      await _waitUntil(
        () => controller.state.phase == PlaybackPhase.recovering,
      );
      await _waitUntil(() => events.contains('stop'));
      final shutdown = controller.shutdown();
      await Future<void>.delayed(Duration.zero);

      expect(engine.openCalls, 1);
      stopGate.complete();
      await shutdown;
      expect(engine.openCalls, 1);
      expect(controller.state.phase, PlaybackPhase.idle);
    },
  );

  test('shutdown cancels active cache safety before it can reopen', () async {
    final events = <String>[];
    final stopGate = Completer<void>();
    final engine = _CacheEngine(events: events, stopGate: stopGate);
    final controller = _controller(
      engine: engine,
      storage: _CacheStorage(events),
    );
    await controller.start();

    final safety = controller.handleMemoryPressure();
    await _waitUntil(() => events.contains('stop'));
    final shutdown = controller.shutdown();
    await safety.timeout(const Duration(milliseconds: 200));

    expect(engine.openCalls, 1);
    stopGate.complete();
    await shutdown;
    expect(engine.openCalls, 1);
    expect(controller.state.phase, PlaybackPhase.idle);
  });

  test('100 playback cycles leave no active cache sessions', () async {
    for (var index = 0; index < 100; index++) {
      final events = <String>[];
      final storage = _CacheStorage(events);
      final engine = _CacheEngine(events: events);
      final controller = _controller(engine: engine, storage: storage);

      await controller.start();
      await controller.shutdown();

      expect(storage.activeSessions, 0, reason: 'cycle ${index + 1}');
      expect(
        events.where((event) => event == 'cleanup'),
        hasLength(1),
        reason: 'cycle ${index + 1}',
      );
      expect(engine.hasAnyListener, isFalse, reason: 'cycle ${index + 1}');
    }
  });

  test(
    'engine errors and native logs each keep a two-second fingerprint limit',
    () async {
      final lines = <String>[];
      DiagnosticLog.instance.setTestSink(lines.add);
      addTearDown(() => DiagnosticLog.instance.setTestSink(null));
      final events = <String>[];
      final engine = _CacheEngine(events: events);
      var now = DateTime.utc(2026, 8, 10);
      final controller = _controller(
        engine: engine,
        storage: _CacheStorage(events),
        clock: () => now,
      );
      await controller.start();

      void emitBurst() {
        // Neither signal ordering may hide a terminal error or flood logs.
        engine.logController.add('partial file');
        engine.errorController.add('partial file');
        engine.errorController.add('partial file');
        engine.logController.add('partial file');
        engine.errorController.add('failed to resolve hostname');
        engine.logController.add('failed to resolve hostname');
        engine.logController.add('failed to resolve hostname');
        engine.errorController.add('failed to resolve hostname');
      }

      void expectCounts(int count) {
        for (final fingerprint in ['partial_file', 'dns-resolution']) {
          for (final event in ['playback_engine_error', 'libmpv_log']) {
            final matches = lines.where(
              (line) =>
                  line.contains('event=$event ') &&
                  line.contains('fingerprint=$fingerprint '),
            );
            expect(matches, hasLength(count), reason: '$event/$fingerprint');
            if (event == 'playback_engine_error') {
              for (final line in matches) {
                expect(line, contains('trace=${controller.trace!.id} '));
                expect(
                  line,
                  contains('generation=1 stage=native_read outcome=failed'),
                );
              }
            }
          }
        }
      }

      emitBurst();
      await Future<void>.delayed(Duration.zero);
      expectCounts(1);
      now = now.add(const Duration(milliseconds: 1999));
      emitBurst();
      await Future<void>.delayed(Duration.zero);
      expectCounts(1);
      now = now.add(const Duration(milliseconds: 1));
      emitBurst();
      await Future<void>.delayed(Duration.zero);
      expectCounts(2);
      await controller.shutdown();
    },
  );

  test('raw engine details are preserved except token values', () async {
    final lines = <String>[];
    DiagnosticLog.instance.setTestSink(lines.add);
    addTearDown(() => DiagnosticLog.instance.setTestSink(null));
    final events = <String>[];
    final engine = _CacheEngine(events: events);
    final controller = _controller(
      engine: engine,
      storage: _CacheStorage(events),
    );
    await controller.start();

    engine.logController.add(
      r'Authorization: Bearer secret-token https://private.example/media/'
      r'secret-title.mkv C:\Users\owner\private-cache',
    );
    engine.errorController.add('secret-title.mkv raw failure');
    await Future<void>.delayed(Duration.zero);
    await controller.shutdown();

    final joined = lines.join('\n').toLowerCase();
    expect(joined, contains('event=libmpv_log fingerprint=other'));
    expect(joined, isNot(contains('secret-token')));
    expect(joined, contains('authorization: bearer <redacted-token>'));
    for (final retained in const [
      'secret-title',
      'private.example',
      r'c:\users',
    ]) {
      expect(joined, contains(retained));
    }
  });

  test('shutdown summary is emitted once after successful cleanup', () async {
    final diagnostics = <String>[];
    final events = <String>[];
    final controller = _controller(
      engine: _CacheEngine(events: events),
      storage: _CacheStorage(events),
      diagnostics: _diagnostics(diagnostics),
    );

    await controller.start();
    await controller.shutdown();
    await controller.shutdown();

    expect(
      diagnostics.where(
        (line) => line.contains('event=playback_cache_session_summary'),
      ),
      hasLength(1),
    );
    expect(diagnostics.join('\n'), isNot(contains('private-item-id')));
  });

  test('shutdown summary retains failed cleanup outcome', () async {
    final diagnostics = <String>[];
    final storage = _CacheStorage(<String>[])
      ..cleanupError = StateError('private cleanup failure');
    final controller = _controller(
      engine: _CacheEngine(events: <String>[]),
      storage: storage,
      diagnostics: _diagnostics(diagnostics),
    );

    await controller.start();
    await controller.shutdown();

    expect(
      diagnostics.where(
        (line) =>
            line.contains('event=playback_cache_session_summary') &&
            line.contains('cleanupResult=failed'),
      ),
      hasLength(1),
    );
    expect(diagnostics.join('\n'), isNot(contains('private cleanup failure')));
  });

  test('shutdown summary retains timed out cleanup outcome', () async {
    final diagnostics = <String>[];
    final storage = _CacheStorage(<String>[])
      ..cleanupGate = Completer<void>().future;
    final controller = _controller(
      engine: _CacheEngine(events: <String>[]),
      storage: storage,
      diagnostics: _diagnostics(diagnostics),
      cacheCleanupTimeout: const Duration(milliseconds: 10),
    );

    await controller.start();
    await controller.shutdown().timeout(const Duration(milliseconds: 300));

    expect(
      diagnostics.where(
        (line) =>
            line.contains('event=playback_cache_session_summary') &&
            line.contains('cleanupResult=timeout'),
      ),
      hasLength(1),
    );
  });
}

PlaybackController _controller({
  required _CacheEngine engine,
  required _CacheStorage storage,
  EmbyItem item = _item,
  PlaybackStreamResolver resolver = const _Resolver(),
  PlaybackCacheSettings cacheSettings = const PlaybackCacheSettings(
    mode: PlaybackCacheMode.balanced,
    reservedFreeBytes: 2 << 30,
  ),
  PlaybackItemSession? session,
  PlaybackEngineRecreator? engineRecreator,
  PlaybackRecoveryPolicy recoveryPolicy = const PlaybackRecoveryPolicy(),
  PlaybackDiagnosticsTestOverrides? testOverrides,
  PlaybackDiagnostics? diagnostics,
  PlaybackReporter? reporter,
  Duration playPauseTimeout = const Duration(seconds: 3),
  Duration readyTimeout = const Duration(seconds: 18),
  Duration resumeVerificationTimeout = const Duration(seconds: 2),
  Duration cacheCleanupTimeout = const Duration(seconds: 3),
  PlaybackClock? clock,
}) => PlaybackController(
  item: item,
  engine: engine,
  resolver: resolver,
  // Production bootstrap shares the resource trace with its controller.
  trace: resolver is _Resolver ? resolver.sourceRequest?.trace : null,
  reporter: reporter ?? _Reporter(),
  playbackHeaders: const {},
  session: session,
  engineRecreator: engineRecreator,
  cacheStorage: storage,
  cacheSettings: cacheSettings,
  testOverrides: testOverrides,
  diagnostics: diagnostics,
  playPauseTimeout: playPauseTimeout,
  readyTimeout: readyTimeout,
  resumeVerificationTimeout: resumeVerificationTimeout,
  cacheCleanupTimeout: cacheCleanupTimeout,
  progressInterval: const Duration(hours: 1),
  cacheStatePollInterval: const Duration(hours: 1),
  cacheSpacePollInterval: const Duration(hours: 1),
  recoveryPolicy: recoveryPolicy,
  clock: clock,
);

class _CacheStorage implements PlaybackCacheStorage {
  _CacheStorage(this.events);

  final List<String> events;
  int prepares = 0;
  int freeReads = 0;
  int freeBytes = 20 << 30;
  int activeSessions = 0;
  Future<void>? freeBytesGate;
  Future<void>? cleanupGate;
  Object? cleanupError;

  @override
  Future<void> cleanupNonActiveMarkedSessions() async {}

  @override
  Future<void> cleanupSession(PlaybackCacheSession session) async {
    events.add('cleanup');
    await cleanupGate;
    if (cleanupError != null) throw cleanupError!;
    activeSessions--;
  }

  @override
  Future<int?> freeBytesFor(Directory directory) async {
    freeReads++;
    await freeBytesGate;
    return freeBytes;
  }

  @override
  Future<PlaybackCacheStorageSnapshot> prepareSession() async {
    prepares++;
    activeSessions++;
    events.add('prepare');
    return PlaybackCacheStorageSnapshot.available(
      session: PlaybackCacheSession(
        directory: Directory.systemTemp,
        nonce: '0123456789abcdef0123456789abcdef',
      ),
      freeBytes: freeBytes,
    );
  }
}

class _CacheEngine
    implements
        PlaybackEngine,
        PlaybackCacheEngine,
        SourceFailureEmitter,
        SourceDirectPlaybackEngine {
  final sourceFailures = StreamController<SourceInputFailure>.broadcast(
    sync: true,
  );
  @override
  Stream<SourceInputFailure> get sourceFailureStream => sourceFailures.stream;
  @override
  Future<void> openSource(
    PlaybackResourceRequest request, {
    required bool play,
  }) {
    // Mirror the native custom-input adapter advancing each open attempt.
    request.trace.nextOpen();
    return open(
      Uri.parse('embyinput://fixture'),
      headers: const {},
      play: play,
    );
  }

  _CacheEngine({
    required this.events,
    this.snapshot,
    this.requireRecreationAfterOpen = false,
    this.keepSubtitleStreamOpenAfterDispose = false,
    this.emitPositionOnSeek = true,
    this.seekGate,
    this.stopGate,
    this.noReadyOnOpen = const {},
    this.logsOnOpen = const {},
  });

  final List<String> events;
  PlaybackCacheEngineSnapshot? snapshot;
  Object? snapshotError;
  Object? probeError;
  Future<void>? snapshotOperation;
  final bool requireRecreationAfterOpen;
  final bool keepSubtitleStreamOpenAfterDispose;
  final bool emitPositionOnSeek;
  final Completer<void>? seekGate;
  final Completer<void>? stopGate;
  final Set<int> noReadyOnOpen;
  final Map<int, List<String>> logsOnOpen;
  final positionController = StreamController<Duration>.broadcast(sync: true);
  final durationController = StreamController<Duration>.broadcast(sync: true);
  final bufferController = StreamController<Duration>.broadcast(sync: true);
  final playingController = StreamController<bool>.broadcast(sync: true);
  final bufferingController = StreamController<bool>.broadcast(sync: true);
  final completedController = StreamController<bool>.broadcast(sync: true);
  final errorController = StreamController<String>.broadcast(sync: true);
  final logController = StreamController<String>.broadcast(sync: true);
  final audioController = StreamController<List<EngineTrack>>.broadcast(
    sync: true,
  );
  final subtitleController = StreamController<List<EngineTrack>>.broadcast(
    sync: true,
  );
  int openCalls = 0;
  int snapshotReads = 0;
  int seekCalls = 0;
  int concurrentSeeks = 0;
  int maxConcurrentSeeks = 0;
  ResolvedPlaybackCacheProfile? lastProfile;
  final List<ResolvedPlaybackCacheProfile> configuredProfiles = [];
  final List<String?> selectedSubtitleTrackIds = [];
  void Function()? onOpen;

  bool get hasAnyListener =>
      positionController.hasListener ||
      durationController.hasListener ||
      bufferController.hasListener ||
      playingController.hasListener ||
      bufferingController.hasListener ||
      completedController.hasListener ||
      errorController.hasListener ||
      logController.hasListener ||
      audioController.hasListener ||
      subtitleController.hasListener;

  @override
  Stream<List<EngineTrack>> get audioTracksStream => audioController.stream;
  @override
  Stream<Duration> get bufferStream => bufferController.stream;
  @override
  Stream<bool> get bufferingStream => bufferingController.stream;
  @override
  Stream<bool> get completedStream => completedController.stream;
  @override
  Stream<Duration> get durationStream => durationController.stream;
  @override
  Stream<String> get errorStream => errorController.stream;
  @override
  Stream<String> get logStream => logController.stream;
  @override
  Stream<bool> get playingStream => playingController.stream;
  @override
  Stream<Duration> get positionStream => positionController.stream;
  @override
  Stream<List<EngineTrack>> get subtitleTracksStream =>
      subtitleController.stream;

  @override
  Future<PlaybackCacheApplyResult> configureCache(
    ResolvedPlaybackCacheProfile profile,
    PlaybackCacheEngineCapabilities capabilities,
  ) async {
    events.add('configure');
    lastProfile = profile;
    configuredProfiles.add(profile);
    if (requireRecreationAfterOpen && openCalls > 0) {
      return PlaybackCacheApplyResult(
        requestedMode: profile.runtimeMode,
        actualMode: PlaybackCacheRuntimeMode.unconfirmed,
        fallbackReason: PlaybackCacheFallbackReason.actualModeUnconfirmed,
        requiresPlayerRecreation: true,
        readBack: const {},
      );
    }
    return PlaybackCacheApplyResult(
      requestedMode: profile.runtimeMode,
      actualMode: profile.runtimeMode,
      fallbackReason: profile.fallbackReason,
      requiresPlayerRecreation: false,
      readBack: const {'cache-on-disk': 'yes'},
    );
  }

  @override
  Future<void> configureSubtitleStyle({
    required double fontSize,
    required int color,
    required int outlineColor,
    required int position,
  }) async {}

  @override
  Future<void> dispose() async {
    events.add('dispose');
    final closeOperations = <Future<void>>[
      positionController.close(),
      durationController.close(),
      bufferController.close(),
      playingController.close(),
      bufferingController.close(),
      completedController.close(),
      errorController.close(),
      logController.close(),
      audioController.close(),
    ];
    if (!keepSubtitleStreamOpenAfterDispose) {
      closeOperations.add(subtitleController.close());
    }
    await Future.wait(closeOperations);
  }

  @override
  Future<void> loadExternalSubtitle(
    Uri uri, {
    String? title,
    String? language,
  }) async {}

  @override
  Future<void> open(
    Uri uri, {
    required Map<String, String> headers,
    required bool play,
  }) async {
    openCalls++;
    events.add('open');
    for (final log in logsOnOpen[openCalls] ?? const <String>[]) {
      logController.add(log);
    }
    onOpen?.call();
    if (!noReadyOnOpen.contains(openCalls)) {
      durationController.add(const Duration(hours: 1));
    }
  }

  @override
  Future<void> pause() async => playingController.add(false);

  @override
  Future<void> play() async => playingController.add(true);

  @override
  Future<void> quiesce() async => playingController.add(false);

  @override
  Future<void> quiesceForLifecycle() async => playingController.add(false);

  @override
  Future<void> resumeFromLifecycleQuiescence() async {}

  @override
  Future<PlaybackCacheEngineCapabilities> probeCacheCapabilities() async {
    events.add('probe');
    if (probeError case final error?) throw error;
    return _capabilities();
  }

  @override
  Future<PlaybackCacheEngineSnapshot?> readCacheSnapshot() async {
    snapshotReads++;
    await snapshotOperation;
    if (snapshotError case final error?) throw error;
    return snapshot;
  }

  @override
  Future<void> seek(Duration position) async {
    seekCalls++;
    concurrentSeeks++;
    if (concurrentSeeks > maxConcurrentSeeks) {
      maxConcurrentSeeks = concurrentSeeks;
    }
    await seekGate?.future;
    if (emitPositionOnSeek) positionController.add(position);
    concurrentSeeks--;
  }

  @override
  Future<void> selectAudioTrack(String trackId) async {}

  @override
  Future<void> selectSubtitleTrack(String? trackId) async {
    selectedSubtitleTrackIds.add(trackId);
  }

  @override
  Future<void> setAudioDelay(Duration delay) async {}

  @override
  Future<void> setRate(double rate) async {}

  @override
  Future<void> setSubtitleDelay(Duration delay) async {}

  @override
  Future<void> stop() async {
    events.add('stop');
    await stopGate?.future;
  }
}

class _PreparingCacheEngine extends _CacheEngine
    implements SourceDirectPreparationEngine {
  _PreparingCacheEngine({
    required super.events,
    super.requireRecreationAfterOpen,
  });
  int verifiedBytes = 4 << 30;
  Object? prepareError;
  @override
  Future<VerifiedSourceInput> prepareSource(
    PlaybackResourceRequest request,
  ) async {
    events.add('verify');
    if (prepareError != null) throw prepareError!;
    return VerifiedSourceInput(request: request, sizeBytes: verifiedBytes);
  }
}

class _Resolver implements PlaybackStreamResolver {
  const _Resolver({
    this.sourceRequest,
    this.duration = const Duration(hours: 1),
    this.sizeBytes,
    this.liveStreamId,
  });
  final PlaybackResourceRequest? sourceRequest;
  final Duration? duration;
  final int? sizeBytes;
  final String? liveStreamId;

  @override
  bool get canForceTranscode => true;

  @override
  Future<PlaybackPlan> resolve(
    EmbyItem item, {
    String? mediaSourceId,
    int? startTimeTicks,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
    bool subtitleDisabled = false,
    int maxStreamingBitrate = 120000000,
    bool forceTranscode = false,
  }) async => PlaybackPlan(
    uri: Uri.https('media.test', '/video.mp4'),
    sourceRequest: sourceRequest,
    mediaSourceId: 'source',
    playSessionId: 'play-session',
    method: forceTranscode ? PlayMethod.transcode : PlayMethod.directPlay,
    usesServerAuthentication: false,
    mediaStreams: const [],
    transcodingReasons: const [],
    availableMediaSources: const [],
    bitrate: 8 * 1000 * 1000,
    duration: duration,
    sourceSizeBytes: sizeBytes,
    liveStreamId: liveStreamId,
    transportKind: PlaybackTransportKind.progressiveHttp,
  );

  @override
  Uri resolveExternalUrl(String rawUrl) => Uri.parse(rawUrl);
}

class _SubtitleResolver implements PlaybackStreamResolver {
  const _SubtitleResolver();

  @override
  bool get canForceTranscode => true;

  @override
  Future<PlaybackPlan> resolve(
    EmbyItem item, {
    String? mediaSourceId,
    int? startTimeTicks,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
    bool subtitleDisabled = false,
    int maxStreamingBitrate = 120000000,
    bool forceTranscode = false,
  }) async => PlaybackPlan(
    uri: Uri.https('media.test', '/video.mp4'),
    mediaSourceId: 'source',
    playSessionId: 'play-session',
    method: forceTranscode ? PlayMethod.transcode : PlayMethod.directPlay,
    usesServerAuthentication: false,
    subtitleStreamIndex: subtitleDisabled ? null : subtitleStreamIndex,
    subtitleDisabled: subtitleDisabled,
    mediaStreams: const [
      {
        'Index': 3,
        'Type': 'Subtitle',
        'DisplayTitle': 'Chinese',
        'Title': 'Chinese',
      },
    ],
    transcodingReasons: const [],
    availableMediaSources: const [],
    bitrate: 8 * 1000 * 1000,
    duration: const Duration(hours: 1),
    transportKind: PlaybackTransportKind.progressiveHttp,
  );

  @override
  Uri resolveExternalUrl(String rawUrl) => Uri.parse(rawUrl);
}

SourceInputFailure _cacheSourceFailure(PlaybackController controller) =>
    SourceInputFailure(
      error: const SourceInputException('unknown'),
      trace: controller.trace!,
      openAttempt: controller.trace!.currentAttempt,
      request: 2,
      stale: false,
    );

class _GatedStartReporter extends _Reporter {
  int startCalls = 0;
  Future<void>? startGate;

  @override
  Future<void> reportStart(Duration position, {required bool isPaused}) async {
    startCalls++;
    await startGate;
  }
}

class _Reporter implements PlaybackReporter {
  @override
  void activate(PlaybackPlan plan) {}
  @override
  Future<void> cleanup(PlaybackPlan plan) async {}
  @override
  Future<void> reportProgress({
    required Duration position,
    required bool isPaused,
  }) async {}
  @override
  Future<void> reportStart(Duration position, {required bool isPaused}) async {}
  @override
  Future<void> stop(Duration position) async {}
  @override
  void updatePlan(PlaybackPlan plan) {}
}

class _TrackingReporter implements PlaybackReporter {
  int activateCalls = 0;
  int stopCalls = 0;

  @override
  void activate(PlaybackPlan plan) => activateCalls++;
  @override
  Future<void> cleanup(PlaybackPlan plan) async {}
  @override
  Future<void> reportProgress({
    required Duration position,
    required bool isPaused,
  }) async {}
  @override
  Future<void> reportStart(Duration position, {required bool isPaused}) async {}
  @override
  Future<void> stop(Duration position) async => stopCalls++;
  @override
  void updatePlan(PlaybackPlan plan) {}
}

PlaybackDiagnostics _diagnostics(List<String> lines) => PlaybackDiagnostics(
  writer: (_, _, message) => lines.add(message),
  seekFlushInterval: const Duration(hours: 1),
);

PlaybackCacheEngineCapabilities _capabilities() =>
    PlaybackCacheEngineCapabilities(
      mpvVersionFingerprint: 'mpv-0.40.0-test',
      platform: 'test',
      optionSupport: {
        for (final option in playbackCacheOptionNames) option: true,
      },
      propertySupport: {
        for (final property in playbackCachePropertyNames) property: true,
      },
      supportsImmediateUnlink: true,
      profileSwitchStrategy:
          PlaybackCacheProfileSwitchStrategy.inPlaceAfterMediaStop,
      resetValues: _completeResetValues(''),
      optionBindings: resolvePlaybackCacheOptionBindings(
        optionSupport: {
          for (final option in playbackCacheNativeOptionNames) option: true,
        },
        resetValues: _completeResetValues(''),
        requiredChoiceAvailable: {
          'demuxer-cache-unlink-files': true,
          'cache-unlink-files': true,
        },
        writeReadBackPassed: {
          'demuxer-cache-dir': true,
          'cache-dir': true,
          'demuxer-cache-unlink-files': true,
          'cache-unlink-files': true,
        },
      ),
    );

Map<String, String> _completeResetValues(String directory) => {
  for (final option in playbackCacheProfileOptionNames)
    option: switch (option) {
      'demuxer-cache-dir' => directory,
      'cache' ||
      'cache-on-disk' ||
      'demuxer-donate-buffer' ||
      'cache-pause' => 'no',
      'demuxer-cache-unlink-files' => 'whendone',
      'demuxer-seekable-cache' => 'auto',
      _ => '0',
    },
};

const _item = EmbyItem(
  id: 'private-item-id',
  name: 'secret-title',
  type: 'Movie',
  mediaType: 'Video',
  runTimeTicks: 36000000000,
  imageTags: {},
  backdropImageTags: [],
  genres: [],
  userData: EmbyUserData(),
);

Future<void> _waitUntil(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 2));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for the playback state');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

// Model the native pause bit separately: opening with play:false resets it even
// if an earlier input accepted play. Gates represent actual input operations.
class _IntentEngine extends _CacheEngine {
  _IntentEngine({required super.events});
  bool nativePlaying = false;
  bool lifecyclePaused = false;
  Completer<void>? nextPlayGate;
  Completer<void>? nextPauseGate;
  bool blockedPause = false;
  bool blockedPlay = false;
  String? gateWindow;
  String? waitingWindow;
  Completer<void>? inputGate;

  Future<void> _waitAt(String window) async {
    if (gateWindow != window) return;
    waitingWindow = window;
    await inputGate!.future;
  }

  void _playing(bool playing) {
    nativePlaying = playing;
    playingController.add(playing);
  }

  @override
  Future<void> open(
    Uri uri, {
    required Map<String, String> headers,
    required bool play,
  }) async {
    if (openCalls > 0) await _waitAt('open');
    await super.open(uri, headers: headers, play: play);
    _playing(play && !lifecyclePaused);
  }

  @override
  Future<void> stop() async {
    await _waitAt('stop');
    await super.stop();
    _playing(false);
  }

  @override
  Future<void> seek(Duration position) async {
    await _waitAt('seek');
    await super.seek(position);
  }

  @override
  Future<void> play() async {
    final gate = nextPlayGate;
    nextPlayGate = null;
    if (gate != null) {
      blockedPlay = true;
      await gate.future;
      blockedPlay = false;
    }
    _playing(true);
  }

  @override
  Future<void> pause() async {
    final gate = nextPauseGate;
    nextPauseGate = null;
    if (gate != null) {
      blockedPause = true;
      await gate.future;
      blockedPause = false;
    }
    _playing(false);
  }

  @override
  Future<void> quiesceForLifecycle() async {
    lifecyclePaused = true;
    _playing(false);
  }

  @override
  Future<void> resumeFromLifecycleQuiescence() async {
    lifecyclePaused = false;
  }
}

class _IntentReporter extends _Reporter {
  final starts = <bool>[];
  @override
  Future<void> reportStart(Duration position, {required bool isPaused}) async {
    starts.add(isPaused);
  }
}
