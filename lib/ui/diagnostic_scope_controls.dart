import 'package:flutter/material.dart';

import '../core/playback_diagnostic_snapshot.dart';

class DiagnosticScopeControls extends StatelessWidget {
  const DiagnosticScopeControls({
    super.key,
    required this.scope,
    this.onChanged,
  });

  final DiagnosticLogScope scope;
  final ValueChanged<DiagnosticLogScope>? onChanged;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 8,
    runSpacing: 8,
    children: [
      for (final value in DiagnosticLogScope.values)
        ChoiceChip(
          key: ValueKey('diagnostic-scope-${value.name}'),
          label: Text(value.label),
          selected: scope == value,
          onSelected: onChanged == null ? null : (_) => onChanged!(value),
        ),
    ],
  );
}

class PlaybackDiagnosticSummaryCard extends StatelessWidget {
  const PlaybackDiagnosticSummaryCard({super.key, required this.summary});
  final PlaybackDiagnosticSummary summary;

  String get _title {
    if (summary.failureReason == null) {
      return summary.closed ? '最近一次播放（已结束）' : '本次播放状态';
    }
    final time = summary.failureTime;
    return time == null ? '播放失败' : '播放失败 · $time';
  }

  @override
  Widget build(BuildContext context) => Card(
    margin: const EdgeInsets.symmetric(vertical: 12),
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(_title, style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 8),
          if (summary.failureReason != null)
            Text(
              summary.failureLabel,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          if (summary.failureAction case final action?) Text('上次操作：$action'),
          Text('播放阶段：${summary.playbackStageLabel}'),
          Text('字幕轨道：${summary.trackLabel}'),
          Text('实际字幕格式：${summary.formatLabel}'),
          if (summary.declaredFormat != null)
            Text('服务端声明格式：${summary.declaredFormat!.toUpperCase()}'),
          Text('字幕阶段：${summary.stageLabel}'),
        ],
      ),
    ),
  );
}
