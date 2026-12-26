import 'package:flutter/widgets.dart';

class PhotoViewingDelayScope extends InheritedWidget {
  const PhotoViewingDelayScope({
    super.key,
    required this.delay,
    required super.child,
  });

  final Duration delay;

  static Duration? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<PhotoViewingDelayScope>()
      ?.delay;

  @override
  bool updateShouldNotify(PhotoViewingDelayScope oldWidget) =>
      delay != oldWidget.delay;
}
