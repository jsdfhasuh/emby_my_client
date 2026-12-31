import 'dart:convert';

/// Used only for bounded storage and export. Never infer a playback association
/// from adjacent lines, free-form messages or the contents of a JSON detail.
abstract final class DiagnosticLogRetention {
  static final _prefix = RegExp(r'^\S+ \[([A-Z]+)\] \[[^\]]+\] ');
  static final _failure = RegExp(
    r'^event=(?:playback_failure_snapshot|playback_native_open_rejected|\w+_(?:error|failure|failed|timeout))(?: |$)',
  );
  static final _context = RegExp(
    r'^event=(strm_entry|playback_action|playback_transition|playback_replay|playback_playlist_restart|'
    r'player_completed|player_exit_requested|continue_watching_\w+|strm_recovery|strm_summary)(?: |$)',
  );
  static final _trace = RegExp(r' trace=([0-9a-f]{16})(?: |$)');
  static final _failedOutcome = RegExp(r' outcome=failed(?: |$)');
  static final _freeText = RegExp(r' (?:message|details)=');

  static String _fields(String line, [int start = 0]) => line.substring(
    start,
    _freeText.allMatches(line, start).firstOrNull?.start,
  );

  static bool isFailure(String level, String message) {
    if (level == 'ERROR') return true;
    if (!message.startsWith('event=')) return false;
    final fields = _fields(message);
    if (fields.contains(' stale=true') || fields.contains(' cancelled=true')) {
      return false;
    }
    return _failure.hasMatch(fields) || _failedOutcome.hasMatch(fields);
  }

  /// Each input line excludes its LF. Reserve at most a third of the budget
  /// for earlier failures, then keep the newest complete lines in file order.
  static List<String> select(List<String> lines, int maxBytes) {
    if (maxBytes <= 0) return const [];
    final sizes = [for (final line in lines) utf8.encode(line).length + 1];
    var excess = sizes.fold<int>(-maxBytes, (sum, size) => sum + size);
    if (excess <= 0) return lines;

    final reserve = (maxBytes ~/ 3).clamp(0, 96 * 1024);
    final protected = <int>{};
    final failedTraces = <String>{};
    final failures = <int, String?>{};
    final context = <int, String>{};
    int? latestEntry, latestFailure;
    var used = 0;
    bool protect(int index, int limit) {
      if (used + sizes[index] > limit || !protected.add(index)) return false;
      used += sizes[index];
      return true;
    }

    for (var i = lines.length - 1; i >= 0; i--) {
      final line = lines[i];
      // A retained prefix of an oversized entry must stay with its marker.
      // Leave both to the contiguous tail instead of pinning the prefix alone.
      if (i + 1 < lines.length &&
          lines[i + 1].contains('eventDetail=diagnostic_entry_truncated')) {
        continue;
      }
      final prefix = _prefix.firstMatch(line);
      final fields = _fields(line, prefix?.end ?? 0);
      if (isFailure(prefix?[1] ?? '', fields)) {
        final trace = fields.startsWith('event=')
            ? _trace.firstMatch(fields)?.group(1)
            : null;
        failures[i] = trace;
        if (trace != null &&
            fields.startsWith('event=playback_failure_snapshot ') &&
            _failedOutcome.hasMatch(fields)) {
          latestFailure ??= i;
        }
      } else if (_context.hasMatch(fields) &&
          !fields.contains(' outcome=periodic')) {
        final trace = _trace.firstMatch(fields)?[1];
        if (trace == null) continue;
        if (fields.startsWith('event=strm_entry ')) latestEntry ??= i;
        context[i] = trace;
      }
    }
    // A burst of recoverable errors must not evict the last terminal failure.
    if (latestFailure != null && protect(latestFailure, reserve)) {
      failedTraces.add(failures[latestFailure]!);
    }
    for (final entry in failures.entries) {
      if (protect(entry.key, reserve * 2 ~/ 3) && entry.value != null) {
        failedTraces.add(entry.value!);
      }
    }
    // The UI chooses the last strm_entry. An older retained failure must not
    // silently replace a more recent, successful playback in that selection.
    if (latestEntry != null) protect(latestEntry, reserve);
    for (final entry in context.entries) {
      if (failedTraces.contains(entry.value)) protect(entry.key, reserve);
    }
    var first = 0;
    while (excess > 0) {
      if (!protected.contains(first)) excess -= sizes[first];
      first++;
    }
    return [
      for (var i = 0; i < lines.length; i++)
        if (i >= first || protected.contains(i)) lines[i],
    ];
  }
}
