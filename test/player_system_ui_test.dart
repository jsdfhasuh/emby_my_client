import 'dart:async';

import 'package:emby_my_client/platform/platform_capabilities.dart';
import 'package:emby_my_client/core/player_diagnostics.dart';
import 'package:emby_my_client/playback/sleep_timer_controller.dart';
import 'package:emby_my_client/playback/video_viewport_transform.dart';
import 'package:emby_my_client/ui/player_system_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('zoom clamps against the video inside the letterboxed viewport', () {
    const view = Size(600, 300);
    const video = Size(300, 300);
    const center = Offset(300, 150);
    const drag = Offset(500, 400);
    final transform = VideoViewportTransformController();

    transform.update(
      viewport: view,
      video: video,
      focal: center + drag,
      delta: drag,
      nextScale: 1.5,
    );
    expect(transform.offset, const Offset(0, 75));

    transform.update(
      viewport: view,
      video: video,
      focal: center + drag,
      delta: drag,
      nextScale: 3.5,
    );
    expect(transform.scale, 3);
    expect(transform.offset, const Offset(150, 300));
    final visible = transform.visibleBounds(view, video);
    expect(visible.left, closeTo(0, .001));
    expect(visible.top, closeTo(0, .001));
    expect(visible.width, closeTo(2 / 3, .001));
    expect(visible.height, closeTo(1 / 3, .001));

    transform.reset();
    expect(
      transform.visibleBounds(view, video),
      const Rect.fromLTWH(0, 0, 1, 1),
    );
    expect(transform.isZoomed, isFalse);
  });

  test('zoom, pinch and edge gestures keep the expected targets', () {
    const viewport = Size(300, 200);
    expect(
      PlayerGestureArbiter.accepts(const Offset(23, 60), viewport),
      isFalse,
    );
    expect(
      PlayerGestureArbiter.accepts(const Offset(100, 31), viewport),
      isFalse,
    );
    expect(
      PlayerGestureArbiter.accepts(const Offset(100, 173), viewport),
      isFalse,
    );
    expect(
      PlayerGestureArbiter.accepts(const Offset(100, 90), viewport),
      isTrue,
    );
    for (final (zoomed, pinching, expected) in [
      (false, false, PlayerDragMode.seek),
      (true, false, PlayerDragMode.viewport),
      (false, true, PlayerDragMode.viewport),
    ]) {
      expect(
        PlayerGestureArbiter.choose(
          delta: const Offset(80, 0),
          zoomed: zoomed,
          pinching: pinching,
        ),
        expected,
      );
    }
  });

  testWidgets('timed sleep keeps the original deadline until expiry', (
    tester,
  ) async {
    final start = DateTime.utc(2026, 1, 1, 20);
    var now = start;
    var pauses = 0;
    final sleep = SleepTimerController(() => pauses++, now: () => now);
    addTearDown(sleep.dispose);
    for (final minutes in [15, 30, 60]) {
      now = start;
      final duration = Duration(minutes: minutes);
      sleep.set(duration: duration);
      final deadline = start.add(duration);
      expect(sleep.deadline, deadline);
      now = deadline.subtract(const Duration(seconds: 1));
      expect(sleep.checkDeadline(), isFalse);
      expect(sleep.deadline, deadline);
      final before = pauses;
      now = deadline;
      if (minutes == 15) {
        await tester.pump(duration);
      } else {
        expect(sleep.checkDeadline(), isTrue);
      }
      expect(pauses, before + 1);
      expect(sleep.deadline, isNull);
      expect(sleep.checkDeadline(), isFalse);
    }
    sleep.set(duration: const Duration(minutes: 15));
    sleep.set(atEnd: true);
    expect(sleep.stopAtEnd, isTrue);
    expect(sleep.deadline, isNull);
    await tester.pump(const Duration(minutes: 16));
    expect(pauses, 3);
  });

  test('immersive playback leaves rotation to the saved preference', () async {
    final chrome = _FakePlayerSystemChrome();
    final controller = DefaultPlayerSystemUiController(
      capabilities: PlatformCapabilities.ipad,
      chrome: chrome,
    );

    await controller.enterPlayback();

    expect(chrome.operations, ['ui:${SystemUiMode.immersiveSticky}']);
    await controller.applyVideoOrientation(portrait: false);
    expect(chrome.operations.last, 'orient:landscapeLeft,landscapeRight');
  });

  test('a late immersive reply cannot override portrait playback', () async {
    final immersive = Completer<void>();
    final chrome = _FakePlayerSystemChrome()..uiReply = immersive.future;
    final controller = DefaultPlayerSystemUiController(
      capabilities: PlatformCapabilities.android,
      chrome: chrome,
    );

    final entering = controller.enterPlayback();
    await controller.applyVideoOrientation(portrait: true);
    immersive.complete();
    await entering;

    expect(chrome.operations, [
      'ui:${SystemUiMode.immersiveSticky}',
      'orient:portraitUp',
    ]);
  });

  test(
    'iPad playback restores edge-to-edge and system default orientation',
    () async {
      final chrome = _FakePlayerSystemChrome();
      final controller = DefaultPlayerSystemUiController(
        capabilities: PlatformCapabilities.ipad,
        chrome: chrome,
      );

      await controller.restoreAfterPlayback();

      expect(chrome.operations, ['ui:${SystemUiMode.edgeToEdge}', 'orient:']);
    },
  );

  test(
    'Android playback keeps the existing portrait default restoration',
    () async {
      final chrome = _FakePlayerSystemChrome();
      final controller = DefaultPlayerSystemUiController(
        capabilities: PlatformCapabilities.android,
        chrome: chrome,
      );

      await controller.restoreAfterPlayback();

      expect(chrome.operations, [
        'ui:${SystemUiMode.edgeToEdge}',
        'orient:portraitUp',
      ]);
    },
  );

  test(
    'restore still attempts orientation after a system UI failure',
    () async {
      final chrome = _FakePlayerSystemChrome()..failUi = true;
      final controller = DefaultPlayerSystemUiController(
        capabilities: PlatformCapabilities.ipad,
        chrome: chrome,
      );

      await expectLater(controller.restoreAfterPlayback(), throwsStateError);
      expect(chrome.operations, ['ui:${SystemUiMode.edgeToEdge}', 'orient:']);
    },
  );

  test(
    'close is single-flight and pops once after all restoration steps',
    () async {
      final calls = <String>[];
      final coordinator = PlayerCloseCoordinator(
        stopPlayback: () async => calls.add('stop'),
        resetBrightness: () async => calls.add('brightness'),
        restoreSystemUi: () async => calls.add('system-ui'),
        popRoute: () async => calls.add('pop'),
        onExitRequested: (reason) => calls.add('exit:${reason.code}'),
        onFailure: (type, error) => calls.add('failure:${type.code}'),
      );

      final first = coordinator.close(PlayerExitReason.userBack);
      final second = coordinator.close(PlayerExitReason.remoteStop);
      await Future.wait([first, second]);

      expect(calls, [
        'exit:user_back',
        'stop',
        'brightness',
        'system-ui',
        'pop',
      ]);
    },
  );

  test(
    'restore failures still pop and do not escape the close future',
    () async {
      final calls = <String>[];
      final coordinator = PlayerCloseCoordinator(
        stopPlayback: () async => calls.add('stop'),
        resetBrightness: () async => throw StateError('brightness fixture'),
        restoreSystemUi: () async => throw StateError('orientation fixture'),
        popRoute: () async => calls.add('pop'),
        onExitRequested: (reason) => calls.add('exit:${reason.code}'),
        onFailure: (type, error) => calls.add('failure:${type.code}'),
      );

      await coordinator.close(PlayerExitReason.playbackError);

      expect(calls, [
        'exit:playback_error',
        'stop',
        'failure:SystemUiError',
        'failure:OrientationError',
        'pop',
      ]);
    },
  );

  test('diagnostic callback failure cannot block route close', () async {
    final calls = <String>[];
    final coordinator = PlayerCloseCoordinator(
      stopPlayback: () async => calls.add('stop'),
      resetBrightness: () async => throw StateError('brightness fixture'),
      restoreSystemUi: () async => calls.add('system-ui'),
      popRoute: () async => calls.add('pop'),
      onExitRequested: (reason) => calls.add('exit:${reason.code}'),
      onFailure: (_, _) => throw StateError('diagnostic fixture'),
    );

    await coordinator.close(PlayerExitReason.userBack);

    expect(calls, ['exit:user_back', 'stop', 'system-ui', 'pop']);
  });
}

class _FakePlayerSystemChrome implements PlayerSystemChrome {
  final operations = <String>[];
  Future<void>? uiReply;
  bool failUi = false;
  bool failOrientation = false;

  @override
  Future<void> setEnabledSystemUIMode(SystemUiMode mode) async {
    operations.add('ui:$mode');
    if (failUi) throw StateError('system UI fixture');
    await uiReply;
  }

  @override
  Future<void> setPreferredOrientations(
    List<DeviceOrientation> orientations,
  ) async {
    operations.add(
      'orient:${orientations.map((value) => value.name).join(',')}',
    );
    if (failOrientation) throw StateError('orientation fixture');
  }
}
