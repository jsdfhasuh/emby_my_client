enum PhotoViewingDelay {
  immediate(Duration.zero, '立即'),
  quick(Duration(milliseconds: 300), '0.3 秒'),
  halfSecond(Duration(milliseconds: 500), '0.5 秒'),
  oneSecond(Duration(seconds: 1), '1 秒'),
  twoSeconds(Duration(seconds: 2), '2 秒');

  const PhotoViewingDelay(this.duration, this.label);

  static const defaultValue = PhotoViewingDelay.quick;

  final Duration duration;
  final String label;

  static PhotoViewingDelay fromMilliseconds(int? value) => values.firstWhere(
    (delay) => delay.duration.inMilliseconds == value,
    orElse: () => defaultValue,
  );
}
