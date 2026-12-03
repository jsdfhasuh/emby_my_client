import 'package:flutter/material.dart';

class MediaSkeleton extends StatelessWidget {
  const MediaSkeleton({super.key, this.shelf = false, this.detail = false});

  final bool shelf;
  final bool detail;

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.surfaceContainerHighest;
    Widget block({double? width, double? height}) => SizedBox(
      width: width,
      height: height,
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(8),
          color: color,
        ),
      ),
    );
    return Semantics(
      label: '正在加载',
      child: detail
          ? ListView(
              padding: const EdgeInsets.all(16),
              children: [
                block(height: 260),
                const SizedBox(height: 18),
                Align(
                  alignment: Alignment.centerLeft,
                  child: block(width: 160, height: 24),
                ),
                const SizedBox(height: 12),
                block(height: 56),
              ],
            )
          : GridView.builder(
              padding: const EdgeInsets.all(16),
              gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: shelf ? 260 : 170,
                crossAxisSpacing: 12,
                mainAxisSpacing: 16,
                childAspectRatio: shelf ? 16 / 9 : .63,
              ),
              itemCount: 12,
              itemBuilder: (_, _) => block(),
            ),
    );
  }
}
