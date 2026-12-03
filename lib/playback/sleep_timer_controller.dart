import 'dart:async';

class SleepTimerController {
  SleepTimerController(this.onElapsed, {DateTime Function()? now})
    : _now = now ?? DateTime.now;

  final void Function() onElapsed;
  final DateTime Function() _now;
  Timer? _timer;
  DateTime? deadline;
  bool stopAtEnd = false;

  void set({Duration? duration, bool atEnd = false}) {
    _timer?.cancel();
    stopAtEnd = atEnd;
    deadline = duration == null ? null : _now().add(duration);
    _timer = duration == null ? null : Timer(duration, checkDeadline);
  }

  bool checkDeadline() {
    final end = deadline;
    if (end == null || _now().isBefore(end)) return false;
    set();
    onElapsed();
    return true;
  }

  void dispose() => _timer?.cancel();
}
