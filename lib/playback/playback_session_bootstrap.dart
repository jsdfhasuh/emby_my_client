import '../core/strm_diagnostics.dart';
import 'playback_diagnostics.dart';
import '../data/emby_api.dart';
import '../models/emby_models.dart';
import 'cache/playback_cache_storage.dart';
import 'emby_stream_resolver.dart';
import 'external_subtitle_loader.dart';
import 'multipart_media.dart';
import 'playback_controller.dart';
import 'playback_diagnostics_test_overrides.dart';
import 'playback_engine.dart';
import 'playback_operation_coordinator.dart';
import 'playback_session_reporter.dart';
import 'playback_settings.dart';
import 'subtitle_preference_binding.dart';
import 'subtitle_preferences_repository.dart';

abstract final class PlaybackSessionBootstrap {
  static PlaybackController createOnlineController({
    required EmbyApi api,
    required EmbyItem item,
    required PlaybackEngine engine,
    required PlaybackItemSession session,
    required PlaybackSettings settings,
    PhysicalPlaybackSources? physicalSources,
    PlaybackEngineRecreator? engineRecreator,
    PlaybackEngineDisposalUnconfirmed? onEngineDisposalUnconfirmed,
    PlaybackNativeOperationTimeouts nativeOperationTimeouts =
        const PlaybackNativeOperationTimeouts(),
    PlaybackCacheStorage? cacheStorage,
    PlaybackDiagnosticsTestOverrides? testOverrides,
    String entry = 'unavailable',
    StrmTrace? trace,
    SubtitlePreferencesRepository? subtitlePreferencesRepository,
  }) {
    trace ??= StrmTrace();
    trace.emit('strm_entry', {'entry': entry, 'outcome': 'started'});
    final controller = PlaybackController(
      trace: trace,
      diagnostics: PlaybackDiagnostics(trace: trace),
      item: item,
      engine: engine,
      resolver: EmbyStreamResolver(
        api,
        trace: trace,
        physicalSources: physicalSources,
      ),
      subtitleLoader: ExternalSubtitleLoader(api, trace: trace),
      reporter: PlaybackSessionReporter(
        api: api,
        item: item,
        trace: trace,
        playedThresholdPercent: settings.playedThresholdPercent,
      ),
      playbackHeaders: api.playbackHeaders,
      engineRecreator: engineRecreator,
      onEngineDisposalUnconfirmed: onEngineDisposalUnconfirmed,
      session: session,
      cacheSettings: settings.cache,
      cacheStorage: cacheStorage,
      testOverrides: testOverrides,
      maxStreamingBitrate: settings.maxStreamingBitrate,
      openTimeout: nativeOperationTimeouts.open,
      sourceOpenTimeout: nativeOperationTimeouts.sourceOpen,
      seekCallTimeout: nativeOperationTimeouts.seek,
      playPauseTimeout: nativeOperationTimeouts.play,
      propertyWriteTimeout: nativeOperationTimeouts.propertyWrite,
      lifecycleQuiesceTimeout: nativeOperationTimeouts.lifecycleQuiesce,
      retirementQuiesceTimeout: nativeOperationTimeouts.retirementQuiesce,
      shutdownBarrierTimeout: nativeOperationTimeouts.shutdownBarrier,
      stopTimeout: nativeOperationTimeouts.stop,
      disposeTimeout: nativeOperationTimeouts.dispose,
    );
    SubtitlePreferenceBinding(
      controller: controller,
      session: api.session,
      repository:
          subtitlePreferencesRepository ??
          SubtitlePreferencesRepository.instance,
    );
    return controller;
  }

  static Future<void> configureAndStart({
    required PlaybackController controller,
    required PlaybackSettings settings,
    double? playbackRate,
    String? mediaSourceId,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
    bool subtitleDisabled = false,
    Duration? resumePosition,
    bool Function()? playAfterReady,
  }) async {
    await controller.setPlaybackRate(playbackRate ?? settings.playbackRate);
    await controller.setAudioDelay(
      Duration(milliseconds: settings.audioDelayMilliseconds),
    );
    await controller.setSubtitleDelay(
      Duration(milliseconds: settings.subtitleDelayMilliseconds),
    );
    await controller.configureSubtitleStyle(
      fontSize: settings.subtitleFontSize,
      color: settings.subtitleColor,
      outlineColor: settings.subtitleOutlineColor,
      position: settings.subtitlePosition,
    );
    await controller.start(
      mediaSourceId: mediaSourceId,
      audioStreamIndex: audioStreamIndex,
      subtitleStreamIndex: subtitleStreamIndex,
      subtitleDisabled: subtitleDisabled,
      resumePosition: resumePosition,
      playAfterReady: playAfterReady?.call() ?? true,
    );
  }
}
