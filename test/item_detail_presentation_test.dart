import 'package:emby_my_client/library/item_detail_presentation.dart';
import 'package:emby_my_client/models/emby_models.dart';
import 'package:emby_my_client/platform/platform_capabilities.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('ambient detail layout is limited to large iPad landscape', () {
    expect(
      usesAmbientIPadDetailLayout(
        PlatformCapabilities.ipad,
        const Size(1024, 768),
      ),
      isTrue,
    );
    expect(
      usesAmbientIPadDetailLayout(
        PlatformCapabilities.ipad,
        const Size(1366, 1024),
      ),
      isTrue,
    );
    expect(
      usesAmbientIPadDetailLayout(
        PlatformCapabilities.ipad,
        const Size(768, 1024),
      ),
      isFalse,
    );
    expect(
      usesAmbientIPadDetailLayout(
        PlatformCapabilities.ipad,
        const Size(844, 390),
      ),
      isFalse,
    );
    expect(
      usesAmbientIPadDetailLayout(
        PlatformCapabilities.android,
        const Size(1024, 768),
      ),
      isFalse,
    );
  });

  test('estimated finish subtracts resume position and clamps at now', () {
    final now = DateTime(2026, 8, 9, 10);
    final resumed = _item(
      runTimeTicks: 72000000000,
      userData: const EmbyUserData(playbackPositionTicks: 18000000000),
    );
    expect(estimatedPlaybackEndAt(resumed, now), DateTime(2026, 8, 9, 11, 30));

    final beyondEnd = _item(
      runTimeTicks: 600000000,
      userData: const EmbyUserData(playbackPositionTicks: 1200000000),
    );
    expect(estimatedPlaybackEndAt(beyondEnd, now), now);
    expect(estimatedPlaybackEndAt(_item(), now), isNull);
  });

  test(
    'technical details select the first playable source and default audio',
    () {
      final item = _item(
        mediaSources: [
          _source(id: 'unplayable', name: 'Wrong version', container: 'avi'),
          _source(
            id: 'playable',
            name: 'Main version',
            container: 'mkv',
            bitrate: 8500000,
            playable: true,
            defaultAudioStreamIndex: 3,
            defaultSubtitleStreamIndex: 4,
            streams: const [
              {
                'Index': 2,
                'Type': 'Audio',
                'Codec': 'aac',
                'Channels': 2,
                'Language': 'eng',
                'IsDefault': true,
              },
              {
                'Index': 0,
                'Type': 'Video',
                'Codec': 'h264',
                'Width': 1920,
                'Height': 1080,
              },
              {
                'Index': 3,
                'Type': 'Audio',
                'Codec': 'eac3',
                'ChannelLayout': '5.1',
                'Language': 'zho',
              },
              {
                'Index': 4,
                'Type': 'Subtitle',
                'DisplayTitle': '中文字幕',
                'Codec': 'ass',
                'Language': 'zho',
                'IsDefault': true,
              },
              {
                'Index': 5,
                'Type': 'Subtitle',
                'DisplayTitle': 'English',
                'Codec': 'srt',
                'Language': 'eng',
                'IsExternal': true,
              },
            ],
          ),
        ],
      );

      final presentation = technicalPresentationForItem(item);
      expect(presentation.source, 'Main version');
      expect(presentation.container, 'MKV');
      expect(presentation.video, 'H264 · 1920×1080');
      expect(presentation.audio, 'EAC3 · 5.1 · zho');
      expect(presentation.bitrate, '8.5 Mbps');
      expect(presentation.subtitle, '字幕 2 条');
      expect(subtitleTracksForItem(item), hasLength(2));
      expect(defaultSubtitleStreamIndexForItem(item), 4);
    },
  );

  test('audio selection falls back to IsDefault and then first audio', () {
    final markedDefault = technicalPresentationForItem(
      _item(
        mediaSources: [
          _source(
            id: 'source',
            playable: true,
            streams: const [
              {'Index': 1, 'Type': 'Audio', 'Codec': 'aac'},
              {'Index': 2, 'Type': 'Audio', 'Codec': 'opus', 'IsDefault': true},
            ],
          ),
        ],
      ),
    );
    expect(markedDefault.audio, 'OPUS');

    final first = technicalPresentationForItem(
      _item(
        mediaSources: [
          _source(
            id: 'source',
            playable: true,
            streams: const [
              {'Index': 4, 'Type': 'Audio', 'Codec': 'flac'},
              {'Index': 5, 'Type': 'Audio', 'Codec': 'aac'},
            ],
          ),
        ],
      ),
    );
    expect(first.audio, 'FLAC');
  });

  test(
    'file information uses item fields and never exposes signed source URLs',
    () {
      final item = EmbyItem.fromJson({
        'Id': 'media',
        'Name': '示例',
        'Type': 'Movie',
        'Path': r'\\server\电影\示例.strm',
        'Container': 'strm',
        'Size': '242',
        'BitRate': 7500000,
        'RunTimeTicks': 36610000000,
        'MediaSources': [
          {
            'Id': 'main',
            'Name': 'https://user:secret@example.test/video',
            'Path': 'https://example.test/secret/video.mkv?signature=secret',
            'DirectStreamUrl': '/video?api_key=secret',
          },
        ],
        'MediaStreams': [
          {
            'Type': 'Video',
            'Codec': 'hevc',
            'Width': 3840,
            'Height': 2160,
            'AverageFrameRate': '23.976',
            'BitDepth': 10,
            'VideoRange': 'HDR10',
          },
        ],
      });
      expect(mediaFileInfoForItem(item.copyWith(partCount: 1)), {
        '文件名': '示例.strm',
        '文件路径': r'\\server\电影\示例.strm',
        '文件大小': '242 B',
        '封装格式': 'STRM',
        '总码率': '7.5 Mbps',
        '时长': '1:01:01',
        '视频': 'HEVC · 3840×2160 · 23.976 fps · 10 bit · HDR10',
      });
      expect(technicalPresentationForItem(item).source, isNull);
      expect(mediaFileInfoForItem(_item()), isEmpty);
    },
  );

  test('a different version does not inherit the main file or its tracks', () {
    final item = EmbyItem.fromJson({
      'Id': 'main',
      'Path': '/movies/main.mkv',
      'Size': 500,
      'MediaStreams': [
        {'Type': 'Audio', 'Codec': 'opus'},
      ],
      'MediaSources': [
        {'Id': 'main'},
        {'Id': 'alternate', 'Container': 'mp4'},
      ],
    });
    expect(mediaFileInfoForItem(item)['音轨'], 'OPUS');
    expect(mediaFileInfoForItem(item, sourceId: 'alternate'), {'封装格式': 'MP4'});
  });

  test('missing technical fields stay hidden', () {
    final presentation = technicalPresentationForItem(
      _item(mediaSources: [_source(id: 'source', playable: true)]),
    );

    expect(presentation.isEmpty, isTrue);
    expect(presentation.facts, isEmpty);
  });

  test('top-level media streams remain available as a detail fallback', () {
    final item = EmbyItem.fromJson({
      'Id': 'media-1',
      'Name': 'Top-level streams',
      'Type': 'Movie',
      'MediaType': 'Video',
      'Container': 'mp4',
      'MediaSources': [
        {
          'Id': 'source',
          'SupportsDirectPlay': true,
          'MediaStreams': const [
            {'Index': 0, 'Type': 'Video', 'Codec': 'h264'},
          ],
        },
      ],
      'MediaStreams': const [
        {
          'Index': 0,
          'Type': 'Video',
          'Codec': 'h264',
          'Width': 1920,
          'Height': 1080,
        },
        {
          'Index': 6,
          'Type': 'Subtitle',
          'DisplayTitle': '简体中文',
          'Language': 'zho',
          'IsDefault': true,
        },
      ],
    });

    expect(item.mediaStreams, hasLength(2));
    final presentation = technicalPresentationForItem(item);
    expect(presentation.video, 'H264 · 1920×1080');
    expect(presentation.subtitle, '字幕 1 条');
    expect(subtitleTracksForItem(item).single.title, '简体中文');
    expect(defaultSubtitleStreamIndexForItem(item), 6);
  });
}

PlaybackMediaSource _source({
  required String id,
  String? name,
  String? container,
  int? bitrate,
  int? defaultAudioStreamIndex,
  int? defaultSubtitleStreamIndex,
  bool playable = false,
  List<Map<String, dynamic>> streams = const [],
}) => PlaybackMediaSource(
  id: id,
  name: name,
  container: container,
  bitrate: bitrate,
  defaultAudioStreamIndex: defaultAudioStreamIndex,
  defaultSubtitleStreamIndex: defaultSubtitleStreamIndex,
  supportsDirectPlay: playable,
  supportsDirectStream: false,
  supportsTranscoding: false,
  mediaStreams: streams,
  transcodingReasons: const [],
);

EmbyItem _item({
  int? runTimeTicks,
  EmbyUserData userData = const EmbyUserData(),
  List<PlaybackMediaSource> mediaSources = const [],
}) => EmbyItem(
  id: 'media-1',
  name: 'Test media',
  type: 'Movie',
  mediaType: 'Video',
  runTimeTicks: runTimeTicks,
  imageTags: const {},
  backdropImageTags: const [],
  genres: const [],
  userData: userData,
  mediaSources: mediaSources,
);
