import 'package:flutter/material.dart';

import '../data/emby_api.dart';
import '../library/item_detail_presentation.dart';
import '../models/emby_models.dart';

Future<void> showMediaFileInfo(
  BuildContext context, {
  required EmbyApi api,
  required EmbyItem item,
  EmbyItem? details,
  String? sourceId,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  constraints: BoxConstraints(
    maxWidth: 640,
    maxHeight: MediaQuery.sizeOf(context).height * 0.88,
  ),
  builder: (_) => _MediaFileInfoSheet(
    item: details ?? item,
    listPath: item.path,
    sourceId: sourceId,
    load: details != null ? null : () => api.getItem(item.id),
  ),
);

class _MediaFileInfoSheet extends StatefulWidget {
  const _MediaFileInfoSheet({
    required this.item,
    this.listPath,
    this.sourceId,
    this.load,
  });

  final EmbyItem item;
  final String? listPath;
  final String? sourceId;
  final Future<EmbyItem> Function()? load;

  @override
  State<_MediaFileInfoSheet> createState() => _MediaFileInfoSheetState();
}

class _MediaFileInfoSheetState extends State<_MediaFileInfoSheet> {
  Future<EmbyItem>? _details;
  late String? _sourceId = widget.sourceId;

  @override
  Widget build(BuildContext context) => FutureBuilder<EmbyItem>(
    future: _details ??= widget.load?.call(),
    builder: (context, snapshot) {
      final item = snapshot.data ?? widget.item;
      final loading = snapshot.connectionState == ConnectionState.waiting;
      final fields = mediaFileInfoForItem(
        item,
        sourceId: _sourceId,
        listPath: widget.listPath,
      );
      final theme = Theme.of(context);
      final sources = item.mediaSources;
      final selected = detailMediaSource(sources, sourceId: _sourceId);
      return SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text('媒体文件信息', style: theme.textTheme.titleLarge),
                  ),
                  const CloseButton(),
                ],
              ),
              if (loading) const LinearProgressIndicator(),
              if (snapshot.hasError)
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    const Text('完整文件信息加载失败'),
                    TextButton(
                      onPressed: () => setState(() => _details = null),
                      child: const Text('重试'),
                    ),
                  ],
                ),
              if (sources.length > 1)
                Wrap(
                  spacing: 8,
                  children: [
                    for (final (index, version) in sources.indexed)
                      ChoiceChip(
                        label: Text('版本 ${index + 1}'),
                        selected: version == selected,
                        onSelected: (_) =>
                            setState(() => _sourceId = version.id),
                      ),
                  ],
                ),
              if (!loading && !snapshot.hasError && fields.isEmpty)
                const Padding(
                  padding: EdgeInsets.only(top: 12),
                  child: Text('服务器未提供可显示的媒体文件信息'),
                ),
              SelectionArea(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final entry in fields.entries) ...[
                      const SizedBox(height: 14),
                      Text(
                        entry.key,
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(entry.value, style: theme.textTheme.bodyLarge),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}
