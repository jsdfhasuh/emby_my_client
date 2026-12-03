import 'dart:async';

import 'package:flutter/material.dart';

import '../../models/emby_models.dart';
import '../../playback/playback_engine.dart';
import '../../playback/playback_state.dart';

class PlayerStatsOverlay extends StatefulWidget {
  const PlayerStatsOverlay({
    super.key,
    required this.state,
    required this.engine,
    this.partLabel,
  });
  final PlaybackState state;
  final MediaKitPlaybackEngine? engine;
  final String? partLabel;

  @override
  State<PlayerStatsOverlay> createState() => _PlayerStatsOverlayState();
}

class _PlayerStatsOverlayState extends State<PlayerStatsOverlay> {
  Timer? _timer;
  Map<String, String> _metrics = const {};
  final _rates = <int>[];
  bool _polling = false;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => unawaited(_refresh()),
    );
    unawaited(_refresh());
  }

  @override
  void didUpdateWidget(covariant PlayerStatsOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.engine, oldWidget.engine)) {
      _rates.clear();
      _metrics = const {};
    }
  }

  Future<void> _refresh() async {
    if (_polling) return;
    _polling = true;
    final engine = widget.engine;
    try {
      final metrics =
          await engine?.readPresentationMetrics() ?? const <String, String>{};
      if (!mounted || !identical(engine, widget.engine)) return;
      setState(() {
        _metrics = metrics;
        final rate = widget.state.cacheSnapshot?.rawInputRateBytesPerSecond;
        if (rate != null) {
          if (_rates.length == 30) _rates.removeAt(0);
          _rates.add(rate);
        }
      });
    } finally {
      _polling = false;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  String? _safe(dynamic value) {
    final text = value?.toString();
    return text != null && RegExp(r'^[A-Za-z0-9_.+-]{1,32}$').hasMatch(text)
        ? text
        : null;
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final plan = state.plan;
    final params = widget.engine?.player.state.videoParams;
    final position = state.position;
    final range = state.cacheSnapshot?.seekableRanges
        .where((range) => range.start <= position && range.end >= position)
        .firstOrNull;
    final ahead = range == null ? null : (range.end - position).inSeconds;
    final codecs =
        plan?.mediaStreams
            .where(
              (stream) =>
                  stream['Type'] == 'Video' || stream['Type'] == 'Audio',
            )
            .map((stream) => _safe(stream['Codec']))
            .whereType<String>()
            .toSet() ??
        const {};
    final data = [
      ?widget.partLabel,
      if (plan != null)
        plan.isSourceDirect
            ? 'STRM 源站直连'
            : switch (plan.method) {
                PlayMethod.directPlay => 'DirectPlay',
                PlayMethod.directStream => 'DirectStream',
                PlayMethod.transcode => 'Transcode',
              },
      [?_safe(plan?.container), ...codecs].join(' · '),
      if (params?.w != null && params?.h != null)
        '${params!.w} × ${params.h}${_metrics['estimated-vf-fps'] == null ? '' : ' · ${_metrics['estimated-vf-fps']} fps'}',
      if (_safe(params?.gamma) case final gamma?) '动态范围 $gamma',
      if (_metrics['hwdec-current'] case final decoder?) '硬解 $decoder',
      '缓存 ${state.cacheRuntimeMode.name}${ahead == null ? '' : ' · 前向 $ahead 秒'}',
      if (state.cacheSnapshot?.fileCacheBytes case final bytes?)
        '占用 ${(bytes / 1048576).toStringAsFixed(1)} MiB',
      if (_metrics['decoder-frame-drop-count'] case final drops?) '解码掉帧 $drops',
    ].where((line) => line.isNotEmpty).join('\n');
    return IgnorePointer(
      child: Material(
        color: const Color(0xDB14181A),
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('播放统计', style: TextStyle(fontWeight: FontWeight.w700)),
              Text(data, style: const TextStyle(fontSize: 12)),
              if (_rates.length > 1) ...[
                const SizedBox(height: 4),
                Text(
                  '输入 ${(_rates.last / 1024).round()} KiB/s · 近 30 秒',
                  style: const TextStyle(fontSize: 11),
                ),
                CustomPaint(
                  size: const Size(150, 25),
                  painter: _RatePlot(_rates.toList()),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _RatePlot extends CustomPainter {
  const _RatePlot(this.rates);
  final List<int> rates;
  @override
  void paint(Canvas canvas, Size size) {
    final peak = rates.fold<int>(1, (max, value) => value > max ? value : max);
    final line = Path();
    for (final (index, rate) in rates.indexed) {
      final x = size.width * index / (rates.length - 1);
      final y = size.height * (1 - rate / peak);
      if (index == 0) {
        line.moveTo(x, y);
      } else {
        line.lineTo(x, y);
      }
    }
    canvas.drawPath(
      line,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..color = const Color(0xFF85E5AD),
    );
  }

  @override
  bool shouldRepaint(covariant _RatePlot oldDelegate) => true;
}
