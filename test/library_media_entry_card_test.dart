import 'dart:typed_data';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:emby_my_client/images/emby_image_request.dart';
import 'package:emby_my_client/models/emby_models.dart';
import 'package:emby_my_client/ui/widgets/library_mixed_entry_card.dart';
import 'package:emby_my_client/ui/widgets/library_photo_card.dart';
import 'package:emby_my_client/ui/widgets/media_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('photo card shows viewed status without playback progress', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      MaterialApp(
        home: SizedBox.square(
          dimension: 220,
          child: LibraryPhotoCard(
            item: _item('Photo', userData: const EmbyUserData(isPlayed: true)),
            imageRequest: null,
            onTap: () {},
          ),
        ),
      ),
    );

    expect(find.bySemanticsLabel('查看图片：Photo，已查看'), findsOneWidget);
    expect(find.text('已查看'), findsOneWidget);
    expect(find.text('图片'), findsOneWidget);
    expect(find.byIcon(Icons.image_outlined), findsWidgets);
    expect(find.byIcon(Icons.check), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('mixed videos expose resume progress and watched state', (
    tester,
  ) async {
    for (final played in [false, true]) {
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: 240,
              height: 180,
              child: LibraryMixedEntryCard(
                item: _item(
                  'Video',
                  userData: EmbyUserData(
                    isPlayed: played,
                    playedPercentage: 42,
                  ),
                ),
                imageRequest: null,
                onTap: () {},
              ),
            ),
          ),
        ),
      );

      expect(find.text(played ? '已观看' : '观看中 42%'), findsOneWidget);
      if (played) {
        expect(find.byType(LinearProgressIndicator), findsNothing);
      } else {
        expect(
          tester
              .widget<LinearProgressIndicator>(
                find.byType(LinearProgressIndicator),
              )
              .value,
          0.42,
        );
      }
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('mixed photos show viewing labels without video progress', (
    tester,
  ) async {
    for (final played in [false, true]) {
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: 240,
              height: 180,
              child: LibraryMixedEntryCard(
                item: _item(
                  'Photo',
                  userData: EmbyUserData(
                    isPlayed: played,
                    playedPercentage: 42,
                  ),
                ),
                imageRequest: null,
                onTap: () {},
              ),
            ),
          ),
        ),
      );

      expect(find.text(played ? '已查看' : '未查看'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('photo artwork preserves the complete foreground', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: SizedBox.square(
          dimension: 220,
          child: LibraryPhotoCard(
            item: _item('Photo'),
            imageRequest: _image,
            onTap: () {},
          ),
        ),
      ),
    );

    final images = tester.widgetList<EmbyImage>(find.byType(EmbyImage));
    expect(images.map((image) => image.fit), [BoxFit.cover, BoxFit.contain]);
  });

  for (final entry in const [
    ('Folder', '目录', Icons.folder_outlined),
    ('CollectionFolder', '目录', Icons.folder_outlined),
    ('PhotoAlbum', '相册', Icons.photo_album_outlined),
    ('Photo', '图片', Icons.image_outlined),
    ('Movie', '2024', Icons.movie_outlined),
    ('Series', '4 集未播放', Icons.tv_outlined),
    ('Episode', 'S02E03', Icons.play_circle_outline),
    ('Video', '2024', Icons.videocam_outlined),
  ]) {
    testWidgets('mixed card distinguishes ${entry.$1}', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: SizedBox(
            width: 240,
            height: 180,
            child: LibraryMixedEntryCard(
              item: _item(entry.$1),
              imageRequest: null,
              onTap: () {},
            ),
          ),
        ),
      );

      expect(find.text(entry.$2), findsOneWidget);
      expect(find.byIcon(entry.$3), findsWidgets);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('mixed artwork uses a dark cover and contained foreground', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: SizedBox(
          width: 240,
          height: 180,
          child: LibraryMixedEntryCard(
            item: _item('Video'),
            imageRequest: _image,
            onTap: () {},
          ),
        ),
      ),
    );

    final images = tester.widgetList<EmbyImage>(find.byType(EmbyImage));
    expect(images.map((image) => image.fit), [BoxFit.cover, BoxFit.contain]);
  });

  testWidgets('mixed card survives large text without overflow', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: const TextScaler.linear(2)),
          child: child!,
        ),
        home: SizedBox(
          width: 280,
          height: 210,
          child: LibraryMixedEntryCard(
            item: _item(
              'Video',
              name: 'A deliberately long mixed-library video title',
            ),
            imageRequest: null,
            onTap: () {},
          ),
        ),
      ),
    );

    expect(tester.takeException(), isNull);
  });

  testWidgets('poster contains a wide Primary image with the same provider', (
    tester,
  ) async {
    for (final (ratio, imageType, expectedLayers) in const [
      (1.49, 'Primary', true),
      (0.67, 'Primary', false),
      (null, 'Primary', false),
      (1.49, 'Backdrop', false),
      (1.49, null, false),
    ]) {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: MediaPosterCard(
                item: _item('Movie', primaryRatio: ratio),
                imageRequest: imageType == null
                    ? null
                    : EmbyImageRequest(
                        uri: Uri.parse(
                          'https://example.test/Items/sleeve/Images/$imageType',
                        ),
                        headers: const {},
                        cacheKey: 'sleeve-$imageType',
                        decodeWidth: 512,
                        decodeHeight: 512,
                      ),
                onTap: () {},
              ),
            ),
          ),
        ),
      );
      final artwork = find.byType(CachedNetworkImage);
      if (imageType == null) {
        expect(artwork, findsNothing);
        expect(find.byIcon(Icons.movie_outlined), findsOneWidget);
        continue;
      }
      final builder = tester.widget<CachedNetworkImage>(artwork).imageBuilder;
      expect(builder != null, expectedLayers);
      if (builder == null) continue;
      final provider = MemoryImage(Uint8List(0));
      final stack = builder(tester.element(artwork), provider) as Stack;
      final images = stack.children.cast<Image>();
      expect(images.map((image) => image.fit), [BoxFit.cover, BoxFit.contain]);
      expect(images.every((image) => identical(image.image, provider)), isTrue);
      expect(images.first.color, isNotNull);
      expect(images.last.color, isNull);
    }
    expect(tester.takeException(), isNull);
  });
}

EmbyItem _item(
  String type, {
  String? name,
  EmbyUserData? userData,
  double? primaryRatio,
}) => EmbyItem(
  id: type,
  name: name ?? type,
  type: type,
  mediaType: switch (type) {
    'Movie' || 'Episode' || 'Video' => 'Video',
    'Photo' => 'Photo',
    _ => null,
  },
  productionYear: 2024,
  parentIndexNumber: 2,
  indexNumber: 3,
  primaryImageAspectRatio: primaryRatio,
  imageTags: const {},
  backdropImageTags: const [],
  genres: const [],
  userData:
      userData ?? EmbyUserData(unplayedItemCount: type == 'Series' ? 4 : 0),
);

final _image = EmbyImageRequest(
  uri: Uri.parse('https://example.test/library-image.jpg'),
  headers: const {},
  cacheKey: 'library-image',
  decodeWidth: 512,
  decodeHeight: 512,
);
