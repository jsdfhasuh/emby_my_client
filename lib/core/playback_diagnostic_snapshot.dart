import 'diagnostic_log.dart';
import 'export_credential_redactor.dart';
import 'strm_diagnostics.dart';

enum DiagnosticLogScope {
  currentPlayback('本次播放', '本次播放诊断'),
  latestFailure('最近失败', '最近失败诊断'),
  all('全部日志', '完整调试日志');

  const DiagnosticLogScope(this.label, this.reportTitle);
  final String label;
  final String reportTitle;
}

/// An immutable selection. Only explicit structured trace fields associate a
/// record with playback; timestamps, nearby lines and JSON values never do.
class PlaybackDiagnosticSnapshot {
  const PlaybackDiagnosticSnapshot._({
    required this.scope,
    required this.playbackTraceId,
    required this.content,
    required this.sourceTruncated,
    required this.summary,
  });

  final DiagnosticLogScope scope;
  final String? playbackTraceId;
  final String content;
  final bool sourceTruncated;
  final PlaybackDiagnosticSummary summary;

  static bool isTraceId(String value) =>
      RegExp(r'^[0-9a-f]{16}$').hasMatch(value);

  factory PlaybackDiagnosticSnapshot.capture(
    String log, {
    DiagnosticLogScope scope = DiagnosticLogScope.currentPlayback,
    String? playbackTraceId,
    bool resolveLatest = true,
  }) {
    if (playbackTraceId != null && !isTraceId(playbackTraceId)) {
      throw ArgumentError.value(playbackTraceId, 'playbackTraceId');
    }
    final lines = log.replaceAll('\r', '').split('\n');
    String? selected = playbackTraceId;
    if (scope == DiagnosticLogScope.latestFailure) {
      // A recoverable engine error or a cancelled request isn't a failed play.
      selected = null;
      for (final line in lines.reversed) {
        if (!line.contains('event=playback_failure_snapshot ')) continue;
        final fields = _fields(line);
        if (fields['event'] == 'playback_failure_snapshot' &&
            fields['outcome'] == 'failed' &&
            fields['stale'] != 'true') {
          selected = fields['trace'];
          break;
        }
      }
    } else if (scope == DiagnosticLogScope.currentPlayback &&
        selected == null &&
        resolveLatest) {
      // A late callback from an older trace must not change the selected item.
      for (final line in lines.reversed) {
        if (!line.contains('event=strm_entry ')) continue;
        final fields = _fields(line);
        if (fields['event'] == 'strm_entry' && fields['trace'] != null) {
          selected = fields['trace'];
          break;
        }
      }
    }
    final selectedLines = scope == DiagnosticLogScope.all
        ? lines.where((line) => line.isNotEmpty).toList()
        : lines
              .where(
                (line) =>
                    selected != null && _fields(line)['trace'] == selected,
              )
              .toList();
    final safeContent = ExportCredentialRedactor.redact(
      selectedLines.isEmpty ? '' : '${selectedLines.join('\n')}\n',
    );
    return PlaybackDiagnosticSnapshot._(
      scope: scope,
      playbackTraceId: scope == DiagnosticLogScope.all ? null : selected,
      content: safeContent,
      sourceTruncated: log.contains(DiagnosticLog.truncationMarker),
      summary: PlaybackDiagnosticSummary.fromLines(
        scope == DiagnosticLogScope.all ? const [] : selectedLines,
      ),
    );
  }

  String get scopeLabel => scope.label;

  String get associationLabel => scope == DiagnosticLogScope.all
      ? '范围：全部日志'
      : '播放标识：${playbackTraceId ?? '暂无播放会话'}';

  String get exportMarker =>
      'event=diagnostic_export scope=${scope.name} '
      'trace=${playbackTraceId ?? 'none'} credentialRedaction=credentials-v1';

  static Map<String, String> _fields(String line) {
    final payload = StrmDiagnosticSchema.payload(line);
    if (!payload.startsWith('event=')) return const {};
    // Stop before detailed JSON: a URL or quoted payload cannot impersonate
    // a trace, event, generation or subtitle field.
    final prefix = payload.split(' details=').first.split(' message=').first;
    final fields = <String, String>{};
    for (final part in prefix.split(' ')) {
      final match = RegExp(
        r'^([A-Za-z][A-Za-z0-9]*)=([A-Za-z0-9_.-]+)$',
      ).firstMatch(part);
      if (match == null) continue;
      if (fields.containsKey(match[1])) return const {};
      fields[match[1]!] = match[2]!;
    }
    final trace = fields['trace'];
    if (trace == null || !isTraceId(trace)) return const {};
    return fields;
  }
}

class PlaybackDiagnosticSummary {
  const PlaybackDiagnosticSummary({
    this.streamIndex,
    this.nativeId,
    this.actualFormat,
    this.declaredFormat,
    this.subtitleStage = 'unavailable',
    this.playbackStage = 'unavailable',
    this.closed = false,
    this.failureReason,
    this.failurePosition,
    this.failureHttp,
    this.failureTime,
    this.failureAction,
  });

  final int? streamIndex;
  final String? nativeId;
  final String? actualFormat;
  final String? declaredFormat;
  final String subtitleStage;
  final String playbackStage;
  final bool closed;
  final String? failureReason;
  final Duration? failurePosition;
  final int? failureHttp;
  final String? failureTime;
  final String? failureAction;

  factory PlaybackDiagnosticSummary.fromLines(List<String> lines) {
    int? stream, generation, downloadTask;
    String? actual, declared, nativeId;
    var subtitleStage = 'unavailable';
    var playbackStage = 'unavailable';
    var closed = false;
    String? failureReason, failureStage;
    Duration? failurePosition;
    int? failureHttp;
    String? failureTime, failureAction, failureAttempt;
    final rejected = <String, String>{};
    for (final line in lines) {
      final fields = PlaybackDiagnosticSnapshot._fields(line);
      final event = fields['event'];
      if (event == null ||
          fields['stale'] == 'true' ||
          fields['outcome'] == 'stale') {
        continue;
      }
      if (event == 'strm_summary' &&
          fields['scope'] == 'playback' &&
          fields['outcome'] == 'closed') {
        closed = true;
      }
      final stage = fields['stage'];
      if (stage != null &&
          StrmDiagnosticSchema.enums['stage']!.contains(stage)) {
        playbackStage = stage;
      }
      // Native polling and the engine error can arrive in either order.
      final attempt = fields['openAttempt'];
      if (event == 'playback_native_open_rejected' &&
          attempt != null &&
          fields['stale'] == 'false') {
        rejected[attempt] = fields['reason'] ?? 'other';
      }
      if (event == 'playback_failure_snapshot' &&
          fields['outcome'] == 'failed') {
        failureAttempt = attempt;
        failureTime = RegExp(
          r'^\d{4}-\d\d-\d\dT(\d\d:\d\d:\d\d)',
        ).firstMatch(line)?[1];
        failureAction = switch (fields['lastAction']) {
          'replay' => '重播',
          'play' => '播放',
          'pause' => '暂停',
          'seek_resume' => '恢复进度',
          'seek_recovery' => '自动恢复',
          final String action when action.startsWith('seek_') => '跳转进度',
          _ => null,
        };
        failureReason = fields['reason'] ?? 'other';
        failureStage = playbackStage;
        final ms = int.tryParse(fields['positionMs'] ?? '');
        failurePosition = ms != null && ms >= 0 && ms <= 999999999999
            ? Duration(milliseconds: ms)
            : null;
        final status = int.tryParse(fields['http'] ?? '');
        failureHttp = status != null && status >= 100 && status <= 599
            ? status
            : null;
      }
      if (event == 'strm_subtitle' && stage == 'subtitle_download') {
        final task = int.tryParse(fields['task'] ?? '');
        if (task != null && downloadTask != null && task < downloadTask) {
          continue;
        }
        if (task != null) downloadTask = task;
        subtitleStage = switch (fields['outcome']) {
          'started' => 'downloading',
          'succeeded' => 'downloaded',
          'failed' => 'failed',
          'cancelled' => 'cancelled',
          _ => subtitleStage,
        };
      }
      if (!event.startsWith('playback_subtitle_')) continue;
      final nextGeneration = int.tryParse(fields['generation'] ?? '');
      if (nextGeneration != null &&
          generation != null &&
          nextGeneration < generation) {
        continue;
      }
      if (event == 'playback_subtitle_apply_skipped_stale') continue;
      if (event == 'playback_subtitle_apply_requested') {
        generation = nextGeneration;
        stream = null;
        nativeId = null;
        actual = null;
        declared = null;
        subtitleStage = 'requested';
      }
      final nextStream = int.tryParse(fields['streamIndex'] ?? '');
      if (nextStream != null && nextStream >= 0 && nextStream <= 9999) {
        // Ignore late metadata for a different track in this generation.
        if (event != 'playback_subtitle_apply_requested' &&
            stream != null &&
            nextStream != stream) {
          continue;
        }
        stream = nextStream;
      }
      if (event == 'playback_subtitle_delivery') {
        declared = _format(fields['format']);
        subtitleStage = 'delivery';
      } else if (event == 'playback_subtitle_content_detected') {
        actual = _format(fields['format']);
        subtitleStage = 'downloaded';
      } else if (event == 'playback_subtitle_applied') {
        actual =
            _nativeFormat(fields['nativeFormat']) ??
            _format(fields['format']) ??
            actual;
        final id = fields['nativeId'];
        if (id != null &&
            RegExp(r'^(?:0|[1-9][0-9]{0,3}|auto|no)$').hasMatch(id)) {
          nativeId = id;
        }
        subtitleStage = 'applied';
      } else if (event == 'playback_subtitle_disabled') {
        stream = null;
        nativeId = null;
        actual = null;
        declared = null;
        subtitleStage = 'disabled';
      } else if (event == 'playback_subtitle_apply_failed' ||
          event == 'playback_subtitle_mapping_failed') {
        subtitleStage = 'failed';
      } else if (event == 'playback_subtitle_apply_cancelled') {
        subtitleStage = 'cancelled';
      }
    }
    if (failureReason == 'open_failed' && failureAttempt != null) {
      failureReason = switch (rejected[failureAttempt]) {
        'closed' => 'input_closed',
        'cancelled' || 'retired' => 'input_expired',
        'already_open' => 'input_already_open',
        _ => failureReason,
      };
    }
    return PlaybackDiagnosticSummary(
      streamIndex: stream,
      nativeId: nativeId,
      actualFormat: actual,
      declaredFormat: declared,
      subtitleStage: subtitleStage,
      playbackStage: failureStage ?? playbackStage,
      closed: closed,
      failureReason: failureReason,
      failurePosition: failurePosition,
      failureHttp: failureHttp,
      failureTime: failureTime,
      failureAction: failureAction,
    );
  }

  static String? _format(String? value) => switch (value) {
    'ass' || 'ssa' || 'srt' || 'vtt' || 'webvtt' => value,
    _ => null,
  };

  static String? _nativeFormat(String? value) => switch (value) {
    'ass' || 'ssa' || 'srt' || 'webvtt' || 'text' => value,
    'subrip' => 'srt',
    'pgs' || 'hdmvPgsSubtitle' => 'pgs',
    'dvdSubtitle' => 'dvd_subtitle',
    'movText' => 'mov_text',
    _ => null,
  };

  String get formatLabel => actualFormat?.toUpperCase() ?? '未确认';
  String get failureLabel {
    final reason = switch (failureReason) {
      'open_failed' || 'http-open' => '播放器无法打开视频',
      'input_closed' => '播放器尝试重新打开已关闭的视频流',
      'input_expired' => '视频流已失效',
      'input_already_open' => '播放器重复打开同一个视频流',
      'native_registration' => '播放器输入注册失败',
      'dns_failed' || 'dns-resolution' => '服务器地址解析失败',
      'connect_failed' => '无法连接服务器',
      'tls_certificate' => '证书验证失败',
      'timeout' => '操作超时',
      'truncated' || 'partial_file' => '视频数据不完整',
      'range_unsupported' || 'invalid_range' => '服务器分段响应异常',
      'source_changed' => '播放源发生变化',
      'source_denied' || 'permission_denied' || 'serverDenied' => '访问被拒绝',
      'source_server_error' ||
      'source_http_error' ||
      'serverError' => '服务器响应错误',
      'noCompatibleStream' => '找不到兼容的视频流',
      'sourceMissing' => '找不到播放源',
      'rateLimited' => '服务器限制请求频率',
      'out_of_memory' => '内存不足',
      'audio_output_failed' => '音频输出失败',
      'video_output_failed' => '视频输出失败',
      'file_missing' => '找不到文件',
      'decoder_missing' || 'decoder_failed' => '解码失败',
      'invalid_media' || 'unsupported_container' => '媒体格式异常',
      'io_error' || 'input_output_error' || 'packet_read_error' => '媒体读写失败',
      'cache_reopen_timeout' => '调整缓存超时',
      'recovery_failed' => '自动恢复失败',
      _ => '原因未确认',
    };
    final position = failurePosition;
    return [
      reason,
      if (failureHttp != null) 'HTTP $failureHttp',
      if (position != null)
        '${position.inMinutes}:${position.inSeconds.remainder(60).toString().padLeft(2, '0')}',
    ].join(' · ');
  }

  String get trackLabel => subtitleStage == 'disabled'
      ? '已关闭'
      : streamIndex == null
      ? (nativeId == null ? '未确认' : '原生 #$nativeId')
      : '#$streamIndex${nativeId == null ? '' : '（原生 #$nativeId）'}';
  String get playbackStageLabel => switch (playbackStage) {
    'metadata' => '读取媒体信息',
    'classification' => '识别播放来源',
    'dns' => '解析服务器地址',
    'connect' => '连接服务器',
    'tls' => '建立安全连接',
    'redirect' => '跟随重定向',
    'range_response' => '读取媒体范围',
    'body_read' => '读取媒体数据',
    'native_register' => '准备播放器',
    'native_open' => '打开视频',
    'native_read' => '读取视频',
    'subtitle_download' => '下载字幕',
    'subtitle_apply' => '应用字幕',
    'reporting' => '同步播放进度',
    _ => '暂无记录',
  };

  String get stageLabel => switch (subtitleStage) {
    'requested' => '已请求',
    'delivery' => '已解析交付方式',
    'downloading' => '下载中',
    'downloaded' => '内容已检测，等待应用',
    'applied' => '已应用',
    'disabled' => '已关闭',
    'failed' => '失败',
    'cancelled' => '已取消',
    _ => '暂无记录',
  };
}
