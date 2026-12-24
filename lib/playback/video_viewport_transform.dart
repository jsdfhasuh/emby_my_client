import 'dart:ui';

enum PlayerDragMode { idle, blocked, seek, adjust, changeVideo, viewport }

class PlayerGestureArbiter {
  static bool inCenter(Offset start, Size viewport) =>
      start.dx >= viewport.width * .3 && start.dx <= viewport.width * .7;

  static bool commitsVideoSwipe(Offset delta, Size viewport) =>
      delta.dy.abs() >= (viewport.height * .12).clamp(48.0, 96.0) &&
      delta.dy.abs() > delta.dx.abs() * 1.25;

  static bool accepts(Offset start, Size viewport) =>
      start.dx >= 24 &&
      start.dx <= viewport.width - 24 &&
      start.dy >= 32 &&
      start.dy <= viewport.height - 28;

  static PlayerDragMode choose({
    required Offset delta,
    required bool zoomed,
    required bool pinching,
    bool inCenter = false,
  }) {
    if (zoomed || pinching) return PlayerDragMode.viewport;
    if (delta.distance < 6) return PlayerDragMode.idle;
    if (delta.dx.abs() >= delta.dy.abs()) return PlayerDragMode.seek;
    return inCenter ? PlayerDragMode.changeVideo : PlayerDragMode.adjust;
  }
}

class VideoViewportTransformController {
  double scale = 1;
  Offset offset = Offset.zero;
  bool get isZoomed => scale > 1.02;

  Rect visibleBounds(Size viewport, Size video) {
    if (viewport.isEmpty || video.isEmpty) {
      return const Rect.fromLTWH(0, 0, 1, 1);
    }
    final width = (viewport.width / (video.width * scale)).clamp(0.0, 1.0);
    final height = (viewport.height / (video.height * scale)).clamp(0.0, 1.0);
    final center = Offset(
      (.5 - offset.dx / (video.width * scale)).clamp(width / 2, 1 - width / 2),
      (.5 - offset.dy / (video.height * scale)).clamp(
        height / 2,
        1 - height / 2,
      ),
    );
    return Rect.fromCenter(center: center, width: width, height: height);
  }

  void update({
    required Size viewport,
    required Size video,
    required Offset focal,
    required Offset delta,
    required double nextScale,
  }) {
    final next = nextScale.clamp(1.0, 3.0);
    final center = viewport.center(Offset.zero);
    final previousFocal = focal - delta - center;
    final target = focal - center - (previousFocal - offset) * (next / scale);
    scale = next;
    offset = target;
    constrain(viewport, video);
  }

  void constrain(Size viewport, Size video) {
    final maxX = ((video.width * scale - viewport.width) / 2).clamp(
      0.0,
      double.infinity,
    );
    final maxY = ((video.height * scale - viewport.height) / 2).clamp(
      0.0,
      double.infinity,
    );
    offset = Offset(offset.dx.clamp(-maxX, maxX), offset.dy.clamp(-maxY, maxY));
  }

  void reset() {
    scale = 1;
    offset = Offset.zero;
  }
}
