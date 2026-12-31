import 'dart:async';
import 'dart:io';
import 'dart:ui' show ImageFilter;

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path_provider/path_provider.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:volume_controller/volume_controller.dart';

import '../core/diagnostic_log.dart';
import '../core/player_diagnostics.dart';
import '../core/strm_diagnostics.dart';
import '../data/emby_api.dart';
import '../downloads/download_models.dart';
import '../downloads/download_service.dart';
import '../models/emby_models.dart';
import '../offline/offline_playback_reporter.dart';
import '../offline/offline_playback_resolver.dart';
import '../platform/platform_capabilities.dart';
import '../playback/cache/playback_cache_storage.dart';
import '../playback/cache/playback_cache_storage_scope.dart';
import '../playback/playback_controller.dart';
import '../playback/playback_diagnostics.dart';
import '../playback/playback_diagnostics_test_overrides.dart';
import '../playback/playback_diagnostics_test_overrides_scope.dart';
import '../playback/playback_engine.dart';
import '../playback/horizontal_scrub_mapping.dart';
import '../playback/playback_operation_coordinator.dart';
import '../playback/picture_in_picture.dart';
import '../playback/playback_queue.dart';
import '../playback/playback_session_bootstrap.dart';
import '../playback/multipart_media.dart';
import '../playback/sleep_timer_controller.dart';
import '../playback/video_viewport_transform.dart';
import '../playback/playback_settings.dart';
import '../playback/playback_settings_repository.dart';
import '../playback/playback_settings_scope.dart';
import '../playback/playback_state.dart';
import '../playback/subtitle_presentation.dart';
import '../playback/subtitle_preference_binding.dart';
import '../playback/subtitle_preferences.dart';
import '../playback/subtitle_preferences_scope.dart';
import '../playback/seek_preview_mode.dart';
import '../playback/trickplay/trickplay_detail_hydrator.dart';
import '../playback/ui_seek_dispatcher.dart';
import '../playback/player_session_coordinator.dart';
import 'widgets/playback_cache_status_section.dart';
import 'widgets/playback_subtitle_options.dart';
import 'widgets/configured_playback_video.dart';
import 'diagnostic_log_screen.dart';
import 'multipart_playback_options_data.dart';
import 'widgets/horizontal_seek_preview_overlay.dart';
import 'widgets/playback_timeline.dart';
import 'widgets/multipart_options.dart';
import 'widgets/media_widgets.dart';
import 'widgets/player_queue_list.dart';
import 'widgets/player_stats_overlay.dart';
import '../playback/track_mapper.dart';
import '../realtime/emby_event.dart';
import 'player_system_ui.dart';
import 'player_playback_backend.dart';

enum _QuickPlayerSetting { rate, fit, orientation }

const _playerRates = <double>[.5, 1, 1.25, 1.5, 2, 3];
const _playerFits = [
  ('contain', '适应', Icons.fit_screen),
  ('cover', '裁剪', Icons.crop),
  ('fill', '填充', Icons.aspect_ratio),
];

String _playerRateLabel(double rate) =>
    '${rate == rate.roundToDouble() ? rate.toInt() : rate}×';

abstract interface class PlayerSystemControls {
  Future<double> readBrightness();

  Future<void> setBrightness(double value);

  Future<void> resetBrightness();

  Future<double> readVolume();

  Future<void> setVolume(double value);
}

class PluginPlayerSystemControls implements PlayerSystemControls {
  const PluginPlayerSystemControls();

  @override
  Future<double> readBrightness() => ScreenBrightness.instance.application;

  @override
  Future<void> setBrightness(double value) =>
      ScreenBrightness.instance.setApplicationScreenBrightness(value);

  @override
  Future<void> resetBrightness() =>
      ScreenBrightness.instance.resetApplicationScreenBrightness();

  @override
  Future<double> readVolume() => VolumeController.instance.getVolume();

  @override
  Future<void> setVolume(double value) =>
      VolumeController.instance.setVolume(value);
}

class SafePlayerSystemControls {
  SafePlayerSystemControls(
    this.delegate, {
    void Function({required bool brightness, required Object error})? onFailure,
  }) : _onFailure = onFailure;

  final PlayerSystemControls delegate;
  final void Function({required bool brightness, required Object error})?
  _onFailure;
  bool brightnessAvailable = true;
  bool volumeAvailable = true;
  bool brightnessModified = false;

  Future<double?> readBrightness() async {
    if (!brightnessAvailable) return null;
    try {
      return await delegate.readBrightness();
    } catch (error) {
      _disable(brightness: true, error: error);
      return null;
    }
  }

  Future<void> setBrightness(double value) async {
    if (!brightnessAvailable) return;
    try {
      await delegate.setBrightness(value);
      brightnessModified = true;
    } catch (error) {
      _disable(brightness: true, error: error);
    }
  }

  Future<void> resetBrightness() async {
    if (!brightnessModified) return;
    try {
      await delegate.resetBrightness();
    } catch (error) {
      try {
        DiagnosticLog.instance.warning(
          'player',
          'Brightness reset failed errorType=${error.runtimeType}',
        );
      } catch (_) {
        // A diagnostic failure must not affect player shutdown.
      }
    } finally {
      brightnessModified = false;
    }
  }

  Future<double?> readVolume() async {
    if (!volumeAvailable) return null;
    try {
      return await delegate.readVolume();
    } catch (error) {
      _disable(brightness: false, error: error);
      return null;
    }
  }

  Future<void> setVolume(double value) async {
    if (!volumeAvailable) return;
    try {
      await delegate.setVolume(value);
    } catch (error) {
      _disable(brightness: false, error: error);
    }
  }

  void _disable({required bool brightness, required Object error}) {
    if (brightness) {
      if (!brightnessAvailable) return;
      brightnessAvailable = false;
    } else {
      if (!volumeAvailable) return;
      volumeAvailable = false;
    }
    try {
      _onFailure?.call(brightness: brightness, error: error);
    } catch (_) {
      // A diagnostic/UI callback must not reintroduce a plugin exception.
    }
  }
}

class PlayerScreen extends StatefulWidget {
  const PlayerScreen({
    super.key,
    required this.api,
    required this.item,
    this.queue,
    this.offlineItem,
    this.downloads,
    this.capabilities,
    this.systemControls,
    this.systemUiController,
    this.cacheStorage,
    this.diagnosticsTestOverrides,
    this.initialSubtitleStreamIndex,
    this.initialAudioStreamIndex,
    this.initialMediaSourceId,
    this.initialPosition,
    this.multipart,
  }) : assert(
         (offlineItem == null && downloads == null) ||
             (offlineItem != null && downloads != null),
       );

  final EmbyApi api;
  final EmbyItem item;
  final PlaybackQueue? queue;
  final OfflineMediaItem? offlineItem;
  final DownloadService? downloads;
  final PlatformCapabilities? capabilities;
  final PlayerSystemControls? systemControls;
  final PlayerSystemUiController? systemUiController;
  final PlaybackCacheStorage? cacheStorage;
  final PlaybackDiagnosticsTestOverridesController? diagnosticsTestOverrides;
  final int? initialSubtitleStreamIndex;
  final int? initialAudioStreamIndex;
  final String? initialMediaSourceId;
  final Duration? initialPosition;
  final MultipartSelection? multipart;

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen>
    with WidgetsBindingObserver {
  late PlayerPlaybackBackend _playbackBackend;
  late final PictureInPictureController _pipController;
  late final PlatformCapabilities _capabilities =
      widget.capabilities ?? PlatformCapabilities.current();
  late final PlayerSystemControls _systemControls =
      widget.systemControls ?? const PluginPlayerSystemControls();
  late final PlayerSystemUiController _systemUiController =
      widget.systemUiController ??
      DefaultPlayerSystemUiController(capabilities: _capabilities);
  late final SafePlayerSystemControls _safeSystemControls =
      SafePlayerSystemControls(
        _systemControls,
        onFailure: _handleSystemControlFailure,
      );
  late final PlaybackQueue _queue;
  late EmbyItem _currentItem;
  late EmbyItem _logicalItem;
  OfflineMediaItem? _currentOfflineItem;
  bool get _hasOnlineContext =>
      widget.offlineItem == null || widget.queue != null;
  MultipartSelection? _multipart;
  Duration? _initialPosition;
  Duration? _lastReadyPosition;
  String? _initialMediaSourceId;
  int? _initialAudioStreamIndex;
  double _sessionPlaybackRate = 1;
  bool _resolvingOuterQueue = false;
  bool _handledCompletion = false;
  bool _seekedToEnd = false;
  final _viewport = VideoViewportTransformController();
  PlayerDragMode _dragMode = PlayerDragMode.idle;
  Offset? _touchOrigin;
  Offset? _gestureOrigin;
  Offset _videoSwipe = Offset.zero;
  double _gestureScale = 1;
  double _lastPinchScale = 1;
  Size _videoViewport = Size.zero;
  double? _heldRate;
  Timer? _gestureFeedbackTimer;
  int _tapSeekSeconds = 0;
  int _tapSeekTotal = 0;
  late final _sleep = SleepTimerController(_onSleepElapsed);
  bool _pausedBySleep = false;
  bool? _syncSubtitles;
  Widget? _playerSidePanel;
  VoidCallback? _closeSidePanel;
  ModalRoute<dynamic>? _narrowPanelRoute;
  bool _playerPanelOpen = false;
  bool _quickPanelOpen = false;
  static const _presentationChannel = MethodChannel(
    'emby_my_client/player_presentation',
  );
  StreamSubscription<VideoParams>? _videoParamsSubscription;
  double? _videoAspect;
  bool _settingsLoaded = false;
  bool? _requestedPortrait;
  bool _volumeBoost = false;
  double _softwareVolume = 100;
  bool _dialogueMode = false;
  bool _showStats = false;
  bool _preserveAss = false;
  bool _nativeText = false;
  String? _importedPrimarySubtitle;
  final _importedSubtitles = <String, String>{};
  int _subtitleBackground = 0;
  double _subtitleBorder = 2;
  String? _secondarySubtitle;
  Duration? _loopA;
  Duration? _loopB;
  final _subtitleFiles = <File>[];
  Timer? _backgroundDecision;
  EmbyItem? _trickplayItem;
  late final TrickplayDetailHydrator _trickplayDetailHydrator;
  late final PlaybackSettingsRepository _settingsRepository;
  late final PlaybackCacheStorage _cacheStorage;
  PlaybackDiagnosticsTestOverridesController? _diagnosticsTestOverrides;
  final PlayerSessionCoordinator _playerSessionCoordinator =
      PlayerSessionCoordinator();
  late PlaybackItemSession _itemSession;
  final TrackMapper _trackMapper = const TrackMapper();
  PlaybackController? _playbackController;
  PlaybackSettings _settings = const PlaybackSettings();
  final ValueNotifier<int> _settingsChanges = ValueNotifier(0);
  PlaybackPlan? _plan;
  Timer? _controlsTimer;
  Timer? _nextCountdownTimer;
  StreamSubscription<EmbyEvent>? _realtimeSubscription;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  Duration _buffer = Duration.zero;
  HorizontalScrubSession? _horizontalScrubSession;
  bool _playing = false;
  bool _buffering = true;
  bool _controlsVisible = true;
  bool _seeking = false;
  bool _uiSeekPending = false;
  final UiSeekRequestGate _uiSeekRequestGate = UiSeekRequestGate();
  bool _controlsLocked = false;
  BoxFit _videoFit = BoxFit.contain;
  Offset? _doubleTapPosition;
  double? _verticalDragStartValue;
  double? _verticalDragValue;
  double? _verticalDragStartY;
  bool _verticalDragIsBrightness = false;
  bool _showSkipIntro = false;
  bool _autoNextCancelled = false;
  bool _switchingItem = false;
  bool _trickplayPreviewEnabled = true;
  int _trickplayResourceGeneration = 0;
  bool _completed = false;
  int? _nextCountdown;
  Timer? _watchingIdleTimer;
  bool _watchingConfirmationDue = false;
  String? _error;
  String? _playbackStatus;
  bool _brightnessFailureReported = false;
  bool _volumeFailureReported = false;
  late final PlayerCloseCoordinator _closeCoordinator;
  bool _playbackResourcesReleased = false;
  bool _playbackInitializationStarted = false;
  bool _playbackOptionsOpen = false;
  late int? _sessionSubtitleSelection;
  double? _lastMetricsWidth;
  double? _lastMetricsHeight;
  AppLifecycleState? _lastLifecycleState;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _logicalItem = widget.item;
    _multipart = widget.multipart;
    _currentOfflineItem = widget.offlineItem;
    _currentItem =
        _currentOfflineItem?.toEmbyItem() ??
        _multipart?.current ??
        _logicalItem;
    _initialPosition = widget.initialPosition;
    _initialMediaSourceId = widget.initialMediaSourceId;
    _initialAudioStreamIndex = widget.initialAudioStreamIndex;
    _trickplayItem = _currentItem;
    _trickplayDetailHydrator = TrickplayDetailHydrator(
      fetch: widget.api.getItem,
    );
    _sessionSubtitleSelection = widget.initialSubtitleStreamIndex;
    _itemSession = _playerSessionCoordinator.beginInitialItem();
    _queue = widget.queue ?? PlaybackQueue.single(widget.api, widget.item);
    if (_hasOnlineContext) {
      _realtimeSubscription = widget.api.realtime.events.listen((event) {
        if (event is EmbyPlaystateCommand) {
          unawaited(_handleRemotePlaystate(event));
        }
      });
      unawaited(widget.api.realtime.setBackgroundConnectionRequired(true));
    }
    _pipController = PictureInPictureController(
      capabilities: _capabilities,
      onToggle: _togglePlay,
      onSeek: (forward) {
        _recordViewerActivity();
        unawaited(
          _seekRelative(
            Duration(
              seconds: forward
                  ? _settings.seekForwardSeconds
                  : -_settings.seekBackwardSeconds,
            ),
          ),
        );
      },
      onAutoEnter: () => _scheduleBackgroundPause(),
      onClose: () {
        unawaited(_closePlayer(PlayerExitReason.systemBack));
      },
      onModeChanged: (active) {
        if (!mounted) return;
        DiagnosticLog.instance.info(
          'player',
          'event=pip_mode_changed active=$active',
        );
        if (active) {
          _backgroundDecision?.cancel();
          _closeQuickPanel();
        } else {
          unawaited(_applyOrientation(force: true));
        }
        setState(() {
          _trickplayPreviewEnabled = !active;
          if (active) _controlsVisible = false;
        });
      },
    );
    _createPlayer();
    _closeCoordinator = PlayerCloseCoordinator(
      stopPlayback: _stopPlaybackForClose,
      resetBrightness: _resetBrightnessSafely,
      restoreSystemUi: _restoreAfterPlayback,
      popRoute: () async {
        if (mounted) Navigator.of(context).pop();
      },
      onExitRequested: (reason) {
        _logPlayerEvent(
          PlayerDiagnosticEvent.playerExitRequested,
          exitReason: reason,
        );
      },
      onFailure: logPlayerFailure,
    );
    _logPlayerEvent(PlayerDiagnosticEvent.playerRouteEnter);
    unawaited(_pipController.initialize());
    try {
      VolumeController.instance.showSystemUI = false;
    } catch (error) {
      _handleSystemControlFailure(brightness: false, error: error);
    }
    unawaited(_enterFullscreen());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_playbackInitializationStarted) return;
    _playbackInitializationStarted = true;
    _settingsRepository = PlaybackSettingsRepositoryScope.of(context);
    _cacheStorage =
        widget.cacheStorage ?? PlaybackCacheStorageScope.of(context);
    _diagnosticsTestOverrides =
        widget.diagnosticsTestOverrides ??
        PlaybackDiagnosticsTestOverridesScope.maybeOf(context);
    unawaited(_initializePlaybackSafely());
  }

  void _createPlayer() {
    unawaited(_videoParamsSubscription?.cancel());
    _trickplayResourceGeneration++;
    final factory = PlayerPlaybackBackendScope.maybeFactory(context);
    _playbackBackend = factory?.call() ?? _createMediaKitBackend();
    _videoParamsSubscription = _playbackBackend.videoParams?.listen((params) {
      final width = params.dw ?? params.w ?? 0;
      final height = params.dh ?? params.h ?? 0;
      if (!mounted ||
          _playerSessionCoordinator.isShutdown ||
          width <= 0 ||
          height <= 0) {
        return;
      }
      final rotated = (params.rotate ?? 0) % 180 != 0;
      _applyVideoAspect(rotated ? height / width : width / height);
    });
  }

  PlayerPlaybackBackend _createMediaKitBackend() {
    final player = Player(
      configuration: const PlayerConfiguration(logLevel: MPVLogLevel.warn),
    );
    final videoController = VideoController(player);
    return PlayerPlaybackBackend(
      engine: MediaKitPlaybackEngine(player),
      videoParams: player.stream.videoParams,
      buildVideo: (fit) => ConfiguredPlaybackVideo(
        // The video widget subscribes to player dimensions when it mounts.
        key: ObjectKey(videoController),
        controller: videoController,
        fit: fit,
        settings: _settings,
        renderTextLayer: !_nativeText,
        subtitleBackground: _subtitleBackground,
        subtitleBorder: _subtitleBorder,
      ),
    );
  }

  Future<void> _initializePlayback() async {
    final snapshot = await _settingsRepository.load(widget.api.session);
    if (!mounted || _playerSessionCoordinator.isShutdown) return;
    PlaybackDiagnostics().cacheSettingsLoaded(snapshot.settings.cache.mode);
    _settings = snapshot.settings;
    _settingsLoaded = true;
    _recordViewerActivity();
    unawaited(_applyOrientation());
    _sessionPlaybackRate = _settings.playbackRate;
    _videoFit = _boxFit(snapshot.settings.videoFit);
    unawaited(_configurePlatformPlayback());
    await _startCurrentItem();
  }

  Future<void> _initializePlaybackSafely() async {
    try {
      await _initializePlayback();
    } catch (error) {
      DiagnosticLog.instance.warning(
        'player',
        'event=playback_initialization_failed '
            'errorType=${error.runtimeType}',
      );
      if (!mounted) return;
      setState(() {
        _error = '播放器初始化失败，请返回后重试';
        _buffering = false;
        _playing = false;
        _playbackStatus = null;
      });
    }
  }

  Future<void> _startCurrentItem({
    StrmTrace? previous,
    String cause = 'initial',
  }) async {
    if (_queue case final FolderPlaybackQueue folder) {
      folder.recordOpened(_logicalItem);
    }
    final offlineItem = _currentOfflineItem;
    final downloads = widget.downloads;
    late final PlaybackController controller;
    if (offlineItem != null && downloads != null) {
      if (_currentItem.id != offlineItem.itemId) {
        throw StateError('Offline playback cannot switch media items');
      }
      controller = PlaybackController(
        item: _currentItem,
        engine: _playbackBackend.engine,
        resolver: OfflinePlaybackResolver(offlineItem),
        reporter: OfflinePlaybackReporter(
          item: offlineItem,
          playedThresholdPercent: _settings.playedThresholdPercent,
          writeProgress: (position, played) => downloads.recordOfflineProgress(
            offlineItem,
            position,
            played: played,
          ),
        ),
        playbackHeaders: const {},
        engineRecreator: _recreatePlaybackEngine,
        session: _itemSession,
        cacheSettings: _settings.cache,
        cacheStorage: _cacheStorage,
        testOverrides: _diagnosticsTestOverrides?.consumeForPlayback(),
        maxStreamingBitrate: _settings.maxStreamingBitrate,
      );
      SubtitlePreferenceBinding(
        controller: controller,
        session: widget.api.session,
        repository: SubtitlePreferencesRepositoryScope.of(context),
      );
    } else {
      controller = PlaybackSessionBootstrap.createOnlineController(
        entry: 'fullscreen',
        subtitlePreferencesRepository: SubtitlePreferencesRepositoryScope.of(
          context,
        ),
        api: widget.api,
        item: _currentItem,
        engine: _playbackBackend.engine,
        engineRecreator: _recreatePlaybackEngine,
        session: _itemSession,
        settings: _settings,
        physicalSources: _multipart?.media.sourcesFor(_currentItem),
        cacheStorage: _cacheStorage,
        testOverrides: _diagnosticsTestOverrides?.consumeForPlayback(),
      );
    }
    controller.addListener(_syncPlaybackState);
    _playbackController = controller;
    _recordTransition(controller.trace, cause, 'opening', previous: previous);
    _hydrateTrickplayDetails(item: _currentItem, session: _itemSession);
    final subtitleSelection = _sessionSubtitleSelection;
    await PlaybackSessionBootstrap.configureAndStart(
      controller: controller,
      settings: _settings,
      playbackRate: _sessionPlaybackRate,
      mediaSourceId: _initialMediaSourceId,
      audioStreamIndex: _initialAudioStreamIndex,
      resumePosition: _initialPosition,
      subtitleStreamIndex: subtitleSelection == disabledSubtitleStreamIndex
          ? null
          : subtitleSelection,
      subtitleDisabled: subtitleSelection == disabledSubtitleStreamIndex,
      playAfterReady: () {
        _sleep.checkDeadline();
        return !_pausedBySleep;
      },
    );
    if (!mounted || !identical(_playbackController, controller)) return;
    if (_nativeEngine case final native?) {
      if (_volumeBoost && _softwareVolume > 100) {
        await native.setSoftwareVolume(_softwareVolume);
      }
      if (_dialogueMode) await native.setDialogueFilter(true);
    }
  }

  MediaKitPlaybackEngine? get _nativeEngine {
    final engine = _playbackController?.engine;
    return engine is MediaKitPlaybackEngine && engine.supportsNativePresentation
        ? engine
        : null;
  }

  Future<void> _setSubtitleRendering({
    bool? authored,
    String? secondary,
    bool clearSecondary = false,
    int? alpha,
    double? border,
  }) async {
    final native = _nativeEngine;
    if (native == null) return;
    final keep = authored ?? _preserveAss;
    final next = clearSecondary ? null : secondary ?? _secondarySubtitle;
    final background = alpha ?? _subtitleBackground;
    final thickness = border ?? _subtitleBorder;
    final applied = await native.setSubtitlePresentation(
      nativeText: keep || _importedPrimarySubtitle != null,
      preserveAss: keep,
      secondId: next,
      backgroundAlpha: background,
      borderSize: thickness,
    );
    if (!mounted || !identical(_nativeEngine, native) || applied == null) {
      return;
    }
    setState(() {
      _preserveAss = keep;
      _secondarySubtitle = applied.secondaryId;
      _nativeText = applied.nativeText;
      _subtitleBackground = background;
      _subtitleBorder = thickness;
    });
    _settingsChanges.value++;
  }

  Future<void> _chooseSubtitleFile() async {
    final native = _nativeEngine;
    final session = _itemSession.id;
    if (native == null) return;
    try {
      final path = await _presentationChannel.invokeMethod<String>(
        'pickSubtitle',
      );
      if (path == null) return;
      final file = File(path);
      if (!mounted ||
          _itemSession.id != session ||
          _closeCoordinator.isClosing) {
        await file.delete();
        return;
      }
      final imported =
          RegExp(r'\.(?:srt|ass)$', caseSensitive: false).hasMatch(path)
          ? await native.importSubtitle(path)
          : null;
      if (imported == null) {
        await file.delete();
        _playerMessage('无法加载所选字幕');
        return;
      }
      if (!mounted ||
          !identical(_nativeEngine, native) ||
          _itemSession.id != session ||
          _closeCoordinator.isClosing) {
        await file.delete();
        return;
      }
      _subtitleFiles.add(file);
      _importedSubtitles[imported.id] = '本地字幕 ${_importedSubtitles.length + 1}';
      if (imported.asPrimary) _importedPrimarySubtitle = imported.id;
      await _setSubtitleRendering(
        authored: imported.primaryIsAss ? true : null,
        secondary: imported.asPrimary ? null : imported.id,
      );
    } on MissingPluginException {
      _playerMessage('当前平台无法选择本地字幕');
    } catch (_) {
      _playerMessage('无法加载所选字幕');
    }
  }

  void _playerMessage(String message) {
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<void> _captureFrame() async {
    final engine = _nativeEngine;
    if (engine == null) return;
    try {
      final image = await engine.captureVideoFrame(withSubtitles: _nativeText);
      if (image == null || !mounted || !identical(engine, _nativeEngine)) {
        return;
      }
      final documents = await getApplicationDocumentsDirectory();
      final file = File(
        '${documents.path}${Platform.pathSeparator}emby-frame-${DateTime.now().millisecondsSinceEpoch}.png',
      );
      await file.writeAsBytes(image, flush: true);
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('视频截图'),
          content: Image.memory(image),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('完成'),
            ),
          ],
        ),
      );
    } catch (_) {
      _playerMessage('当前画面无法截图');
    }
  }

  void _markAbLoop() {
    final engine = _nativeEngine;
    if (engine == null || _duration <= Duration.zero) return;
    final start = _loopA;
    if (_loopB != null) {
      setState(() => _loopA = _loopB = null);
    } else if (start == null) {
      setState(() => _loopA = _position);
    } else if (start < _position && _position <= _duration) {
      setState(() => _loopB = _position);
    } else {
      _playerMessage('B 点需要在 A 点之后');
      return;
    }
    _settingsChanges.value++;
    unawaited(engine.setAbLoop(_loopA, _loopB));
  }

  void _applyVideoAspect(double ratio) {
    if (!ratio.isFinite || ratio <= 0) return;
    final changed = _videoAspect != ratio;
    _videoAspect = ratio;
    unawaited(_applyOrientation());
    if (changed && _supportsOrientation) {
      unawaited(_configurePlatformPlayback());
    }
  }

  Future<void> _applyOrientation({bool force = false}) async {
    // PiP exit and app resume can arrive in either order. Only the last
    // transition back to foreground fullscreen should restore orientation.
    if (!mounted ||
        !_settingsLoaded ||
        _playerSessionCoordinator.isShutdown ||
        !_supportsOrientation ||
        _pipController.isActive ||
        _pipController.isEntering ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    // In automatic mode wait for this video's dimensions before rotating.
    final aspect = _videoAspect;
    final portrait = switch (_settings.orientation) {
      PlaybackOrientation.automatic => aspect == null ? null : aspect < 1,
      PlaybackOrientation.landscape => false,
      PlaybackOrientation.portrait => true,
    };
    if (portrait == null || (!force && _requestedPortrait == portrait)) return;
    _requestedPortrait = portrait;
    final policy = portrait
        ? PlayerOrientationPolicy.portraitPlayback
        : PlayerOrientationPolicy.landscapePlayback;
    _logPlayerEvent(
      PlayerDiagnosticEvent.fullscreenOrientationRequested,
      orientationPolicy: policy,
    );
    try {
      await _systemUiController.applyVideoOrientation(portrait: portrait);
      _logPlayerEvent(
        PlayerDiagnosticEvent.fullscreenOrientationApplied,
        orientationPolicy: policy,
      );
    } catch (_) {
      if (_requestedPortrait == portrait) _requestedPortrait = null;
      _logPlayerEvent(
        PlayerDiagnosticEvent.fullscreenOrientationFailed,
        orientationPolicy: policy,
        errorType: PlayerDiagnosticErrorType.orientation,
      );
    }
  }

  Future<void> _configurePlatformPlayback({bool ending = false}) async {
    if (_capabilities.supportsPictureInPicture) {
      await _pipController.configure(
        aspect: _videoAspect,
        automatic: !ending && _settings.autoPictureInPicture,
        backgroundAudio: !ending && _settings.backgroundAudio,
        ending: ending,
      );
    }
    if (_capabilities.platformName == 'ios') {
      try {
        await _presentationChannel.invokeMethod<void>(
          'backgroundAudio',
          !ending && _settings.backgroundAudio,
        );
      } on MissingPluginException {
        // Playback is still available when the host has no background bridge.
      } on PlatformException {
        // The platform can reject a session category change.
      }
    }
  }

  void _hydrateTrickplayDetails({
    required EmbyItem item,
    required PlaybackItemSession session,
  }) {
    if (_currentOfflineItem != null) return;
    unawaited(
      _trickplayDetailHydrator.hydrate(
        item: item,
        isCurrent: () =>
            mounted &&
            !_playbackResourcesReleased &&
            _currentItem.id == item.id &&
            _itemSession.id == session.id,
        onResolved: (detail) => setState(() => _trickplayItem = detail),
        onFailure: (error) {
          DiagnosticLog.instance.warning(
            'player',
            'event=trickplay_detail_hydration_failed '
                'errorType=${error.runtimeType}',
          );
        },
      ),
    );
  }

  Future<PlaybackEngine> _recreatePlaybackEngine(PlaybackItemSession session) =>
      _playerSessionCoordinator.recreateCurrentResource(
        sessionId: session.id,
        recreate: () async {
          if (!mounted) throw StateError('Player route is unavailable');
          _createPlayer();
          setState(() {});
          return _playbackBackend.engine;
        },
      );

  void _syncPlaybackState() {
    if (!mounted) return;
    final playback = _playbackController?.state;
    if (playback == null) return;
    final startedPlaying = !_playing && playback.isPlaying;
    final playingChanged = _playing != playback.isPlaying;
    final justCompleted = !_completed && playback.isCompleted;
    if (_completed && !playback.isCompleted) _handledCompletion = false;
    if (playback.phase == PlaybackPhase.ready && !playback.isCompleted) {
      _lastReadyPosition = playback.position;
      if (_seekedToEnd &&
          !_uiSeekPending &&
          playback.position + const Duration(seconds: 1) < playback.duration) {
        _seekedToEnd = false;
      }
    }
    setState(() {
      if (!_seeking && !_uiSeekPending) _position = playback.displayPosition;
      _duration = playback.duration;
      _buffer = playback.buffer;
      _playing = playback.isPlaying;
      _buffering = playback.isBuffering;
      _plan = playback.plan;
      _error = playback.errorMessage;
      _playbackStatus = playback.statusMessage;
      _completed = playback.isCompleted;
    });
    if (playingChanged) {
      unawaited(_pipController.updatePlaying(playback.isPlaying));
    }
    if (playback.phase == PlaybackPhase.failed) _closeQuickPanel();
    if (startedPlaying) _restartControlsTimer();
    if (startedPlaying) {
      _logPlayerEvent(PlayerDiagnosticEvent.playerPlaybackStarted);
    }
    if (justCompleted) {
      _logPlayerEvent(
        PlayerDiagnosticEvent.playerCompleted,
        exitReason: PlayerExitReason.completed,
      );
    }
    _updateTimelineOverlays();
    if (justCompleted &&
        !_seeking &&
        !_uiSeekPending &&
        playback.phase == PlaybackPhase.ready) {
      unawaited(_handleCompleted());
    }
  }

  Future<void> _enterFullscreen() async {
    try {
      await _systemUiController.enterPlayback();
    } catch (error) {
      DiagnosticLog.instance.warning(
        'player',
        'event=playback_fullscreen_request_failed '
            'errorType=${error.runtimeType}',
      );
    }
  }

  Future<void> _restoreAfterPlayback() async {
    _logPlayerEvent(
      PlayerDiagnosticEvent.systemUiRestoreRequested,
      orientationPolicy: _restoreOrientationPolicy,
    );
    _logPlayerEvent(
      PlayerDiagnosticEvent.orientationRestoreRequested,
      orientationPolicy: _restoreOrientationPolicy,
    );
    try {
      await _systemUiController.restoreAfterPlayback();
      _logPlayerEvent(
        PlayerDiagnosticEvent.systemUiRestoreApplied,
        orientationPolicy: _restoreOrientationPolicy,
      );
      _logPlayerEvent(
        PlayerDiagnosticEvent.orientationRestoreApplied,
        orientationPolicy: _restoreOrientationPolicy,
      );
    } catch (error) {
      _logPlayerEvent(
        PlayerDiagnosticEvent.systemUiRestoreFailed,
        orientationPolicy: _restoreOrientationPolicy,
        errorType: PlayerDiagnosticErrorType.systemUi,
      );
      _logPlayerEvent(
        PlayerDiagnosticEvent.orientationRestoreFailed,
        orientationPolicy: _restoreOrientationPolicy,
        errorType: PlayerDiagnosticErrorType.orientation,
      );
      DiagnosticLog.instance.warning(
        'player',
        'event=playback_system_ui_restore_failed '
            'errorType=${error.runtimeType}',
      );
      rethrow;
    }
  }

  PlayerOrientationPolicy get _restoreOrientationPolicy =>
      _capabilities.platformName == 'ios'
      ? PlayerOrientationPolicy.systemDefault
      : PlayerOrientationPolicy.androidPortraitDefault;

  Future<void> _closePlayer(PlayerExitReason reason) {
    _invalidateUiSeek();
    return _closeCoordinator.close(reason);
  }

  Future<void> _stopPlaybackForClose() =>
      _playerSessionCoordinator.shutdown(_releasePlaybackResources);

  Future<void> _releasePlaybackResources() async {
    if (_playbackResourcesReleased) return;
    _playbackResourcesReleased = true;
    _watchingIdleTimer?.cancel();
    final parts = _multipart;
    final version = _plan?.mediaSourceId;
    final position = !_completed ? _lastReadyPosition : null;
    final duration = _duration;
    void clearPreview() {
      _trickplayPreviewEnabled = false;
      _horizontalScrubSession?.cancel();
      _horizontalScrubSession = null;
      _seeking = false;
    }

    if (mounted) {
      setState(clearPreview);
    } else {
      clearPreview();
    }
    _controlsTimer?.cancel();
    _backgroundDecision?.cancel();
    _sleep.dispose();
    unawaited(_videoParamsSubscription?.cancel());
    _closeCurrentPlayerPanel();
    _nextCountdownTimer?.cancel();
    unawaited(_configurePlatformPlayback(ending: true));
    _pipController.dispose();
    try {
      await _realtimeSubscription?.cancel();
    } catch (error) {
      DiagnosticLog.instance.warning(
        'player',
        'event=playback_realtime_subscription_cleanup_failed '
            'errorType=${error.runtimeType}',
      );
    }
    if (_hasOnlineContext) {
      try {
        await widget.api.realtime.setBackgroundConnectionRequired(false);
      } catch (error) {
        DiagnosticLog.instance.warning(
          'player',
          'event=playback_realtime_background_cleanup_failed '
              'errorType=${error.runtimeType}',
        );
      }
    }
    final controller = _playbackController;
    if (controller != null) {
      controller.removeListener(_syncPlaybackState);
      try {
        await controller.shutdown();
      } catch (error) {
        DiagnosticLog.instance.warning(
          'player',
          'event=playback_controller_shutdown_failed '
              'errorType=${error.runtimeType}',
        );
      } finally {
        controller.dispose();
      }
    } else {
      try {
        await _playbackBackend.engine.dispose();
      } catch (error) {
        DiagnosticLog.instance.warning(
          'player',
          'event=playback_player_cleanup_failed '
              'errorType=${error.runtimeType}',
        );
      }
    }
    for (final file in _subtitleFiles) {
      try {
        await file.delete();
      } on FileSystemException {
        // The viewer may already have removed its temporary file.
      }
    }
    _subtitleFiles.clear();
    if (parts != null && position != null) {
      await widget.api.rememberMultipartSelection(
        parts,
        position: position,
        duration: duration,
        version: version,
      );
    }
  }

  void _toggleControls() {
    if (_quickPanelOpen) return;
    if (_controlsLocked) {
      setState(() => _controlsVisible = !_controlsVisible);
      if (_controlsVisible) _restartControlsTimer();
      return;
    }
    setState(() => _controlsVisible = !_controlsVisible);
    if (_controlsVisible) _restartControlsTimer();
  }

  void _restartControlsTimer() {
    _controlsTimer?.cancel();
    if (_playerPanelOpen ||
        _playbackResourcesReleased ||
        _pipController.isActive ||
        _error != null) {
      return;
    }
    if (_controlsLocked) {
      _controlsTimer = Timer(const Duration(seconds: 3), () {
        if (mounted) setState(() => _controlsVisible = false);
      });
      return;
    }
    if (!_playing) return;
    _controlsTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _controlsVisible = false);
    });
  }

  void _recordViewerActivity() {
    _watchingIdleTimer?.cancel();
    _watchingConfirmationDue = false;
    final minutes = _settings.continuousPlaybackIdleMinutes;
    if (minutes <= 0 || _playbackResourcesReleased) return;
    // Automatic queue transitions keep the same idle window. Expiration
    // only arms the question for the next video and never pauses this one.
    _watchingIdleTimer = Timer(Duration(minutes: minutes), () {
      _watchingConfirmationDue = true;
    });
  }

  Future<void> _togglePlay() async {
    final controller = _playbackController;
    if (controller == null) return;
    _recordViewerActivity();
    _pausedBySleep = false;
    await controller.playOrPause();
    if (!mounted) return;
    setState(() => _controlsVisible = true);
    _restartControlsTimer();
  }

  KeyEventResult _handleKeyboard(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || _playerPanelOpen) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      unawaited(_closePlayer(PlayerExitReason.userBack));
    } else if (key == LogicalKeyboardKey.space ||
        key == LogicalKeyboardKey.mediaPlayPause) {
      unawaited(_togglePlay());
    } else if (key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowRight) {
      unawaited(
        _seekRelative(
          Duration(
            seconds: key == LogicalKeyboardKey.arrowLeft
                ? -_settings.seekBackwardSeconds
                : _settings.seekForwardSeconds,
          ),
        ),
      );
    } else if (key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.arrowDown ||
        key == LogicalKeyboardKey.keyM) {
      unawaited(_keyboardVolume(key));
    } else {
      return KeyEventResult.ignored;
    }
    _recordViewerActivity();
    return KeyEventResult.handled;
  }

  double _volumeBeforeMute = .5;

  Future<void> _keyboardVolume(LogicalKeyboardKey key) async {
    final value = await _safeSystemControls.readVolume();
    if (value == null) return;
    if (key == LogicalKeyboardKey.keyM) {
      if (value > 0) _volumeBeforeMute = value;
      await _safeSystemControls.setVolume(value > 0 ? 0 : _volumeBeforeMute);
    } else {
      final delta = key == LogicalKeyboardKey.arrowUp ? .05 : -.05;
      await _safeSystemControls.setVolume((value + delta).clamp(0.0, 1.0));
    }
  }

  Future<void> _seekRelative(
    Duration offset, {
    SeekSource source = SeekSource.controls,
  }) => _submitUiSeek(
    source: source,
    request: (controller) => controller.seekRelative(offset, source: source),
  );

  Future<void> _seekAbsolute(Duration target, {required SeekSource source}) =>
      _submitUiSeek(
        source: source,
        request: (controller) =>
            controller.seekAbsolute(target, source: source),
      );

  Future<SeekResult?> _submitUiSeek({
    required SeekSource source,
    required Future<SeekResult> Function(PlaybackController controller) request,
  }) async {
    final controller = _playbackController;
    if (controller == null || _switchingItem) return null;
    final generation = _uiSeekRequestGate.beginRequest();
    if (mounted) setState(() => _uiSeekPending = true);

    SeekResult? result;
    Object? failure;
    try {
      result = await request(controller);
    } catch (error) {
      failure = error;
      DiagnosticLog.instance.warning(
        'player',
        'event=playback_seek_ui_failed source=${source.name} '
            'errorType=${error.runtimeType}',
      );
    }

    if (!mounted ||
        !_uiSeekRequestGate.isCurrent(generation) ||
        !identical(_playbackController, controller) ||
        _switchingItem) {
      return result;
    }
    final completion = _uiSeekRequestGate.completionFor(
      generation: generation,
      result: result,
    );
    final displayPosition = controller.state.displayPosition;
    if (completion == UiSeekCompletion.committed) {
      final duration = controller.state.duration;
      final target = result?.requestedTarget ?? displayPosition;
      _seekedToEnd = duration > Duration.zero && target >= duration;
    }
    setState(() {
      _uiSeekPending = false;
      _position = completion == UiSeekCompletion.committed
          ? result?.committedPosition ??
                result?.requestedTarget ??
                displayPosition
          : displayPosition;
    });
    if (failure != null || completion == UiSeekCompletion.failed) {
      _showFixedSeekFailure();
    }
    _restartControlsTimer();
    return result;
  }

  void _invalidateUiSeek() {
    _uiSeekRequestGate.invalidate();
    if (!mounted || !_uiSeekPending) {
      _uiSeekPending = false;
      return;
    }
    setState(() => _uiSeekPending = false);
  }

  void _showFixedSeekFailure() {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(
      context,
    )?.showSnackBar(const SnackBar(content: Text(uiSeekFailureMessage)));
  }

  Future<void> _handleRemotePlaystate(EmbyPlaystateCommand message) async {
    if (_currentOfflineItem != null) return;
    final controller = _playbackController;
    if (controller == null || _switchingItem) return;
    if (message.itemId != null && message.itemId != _currentItem.id) {
      DiagnosticLog.instance.warning(
        'realtime',
        'Ignored Playstate command for another item',
      );
      return;
    }
    final currentSessionId = controller.state.plan?.playSessionId;
    if (message.playSessionId != null &&
        message.playSessionId != currentSessionId) {
      DiagnosticLog.instance.warning(
        'realtime',
        'Ignored Playstate command for another play session',
      );
      return;
    }

    _recordViewerActivity();
    switch (message.command.toLowerCase()) {
      case 'pause':
        await controller.pause();
      case 'unpause':
      case 'play':
        _pausedBySleep = false;
        await controller.play();
      case 'stop':
        await _closePlayer(PlayerExitReason.remoteStop);
      case 'seek':
        final ticks = message.seekPositionTicks;
        if (ticks != null) {
          await _submitUiSeek(
            source: SeekSource.remote,
            request: (activeController) => activeController.seekAbsolute(
              Duration(microseconds: ticks ~/ 10),
              source: SeekSource.remote,
            ),
          );
        }
      case 'nexttrack':
        await _playNext();
      case 'previoustrack':
        await _playPrevious();
      case 'rewind':
        await _seekRelative(
          Duration(seconds: -_settings.seekBackwardSeconds),
          source: SeekSource.remote,
        );
      case 'fastforward':
        await _seekRelative(
          Duration(seconds: _settings.seekForwardSeconds),
          source: SeekSource.remote,
        );
      default:
        DiagnosticLog.instance.info(
          'realtime',
          'event=remote_playstate_unsupported',
        );
    }
  }

  void _onHorizontalDragStart(DragStartDetails details) {
    if (_error != null || _duration == Duration.zero) return;

    _controlsTimer?.cancel();
    _invalidateUiSeek();
    final session = _settings.createHorizontalScrubSession(
      startPosition: _position,
      duration: _duration,
    );
    setState(() {
      _horizontalScrubSession = session;
      _seeking = true;
      _controlsVisible = false;
    });
  }

  void _onHorizontalDragUpdate(DragUpdateDetails details) {
    final session = _horizontalScrubSession;
    if (session == null || !session.isActive) return;

    final target = session.update(
      deltaDistance: details.delta.dx,
      viewportWidth: _videoViewport.width,
    );
    setState(() {
      _position = target;
    });
  }

  Future<void> _onHorizontalDragEnd(DragEndDetails details) async {
    final session = _horizontalScrubSession;
    final target = session?.complete();
    if (session == null || target == null) return;

    setState(() {
      _horizontalScrubSession = null;
      _seeking = false;
      _controlsVisible = true;
    });
    await _seekAbsolute(target, source: SeekSource.horizontalDrag);
  }

  void _onHorizontalDragCancel() {
    final session = _horizontalScrubSession;
    final startPosition = session?.cancel();
    if (startPosition == null) return;

    _invalidateUiSeek();
    setState(() {
      _position = startPosition;
      _horizontalScrubSession = null;
      _seeking = false;
      _controlsVisible = true;
      _uiSeekPending = false;
    });
    _restartControlsTimer();
  }

  @override
  void didChangeMetrics() {
    if (!mounted) return;
    final view = View.of(context);
    final size = view.physicalSize / view.devicePixelRatio;
    if (size.width == _lastMetricsWidth && size.height == _lastMetricsHeight) {
      return;
    }
    _lastMetricsWidth = size.width;
    _lastMetricsHeight = size.height;
    _logPlayerEvent(
      PlayerDiagnosticEvent.orientationMetricsChanged,
      logicalWidth: size.width,
      logicalHeight: size.height,
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != _lastLifecycleState) {
      _lastLifecycleState = state;
      if (state == AppLifecycleState.resumed) {
        unawaited(_applyOrientation(force: true));
      }
      _logPlayerEvent(
        PlayerDiagnosticEvent.appLifecycleChanged,
        lifecycleState: state.name,
      );
    }
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      if (_pipController.isActive) return;
      _setTrickplayPreviewEnabled(false);
      if (_settings.backgroundAudio) return;
      // Android can briefly lose focus while rotating, in between pointer-up
      // and the play/pause callback. A real background transition sends paused.
      final androidFocusChange =
          state == AppLifecycleState.inactive &&
          _capabilities.platformName == 'android';
      if (androidFocusChange ||
          _pipController.isEntering ||
          (_settings.autoPictureInPicture &&
              _playing &&
              _capabilities.supportsPictureInPicture)) {
        _scheduleBackgroundPause();
      } else {
        _backgroundDecision?.cancel();
        final controller = _playbackController;
        if (controller != null) unawaited(controller.pauseForLifecycle());
      }
    } else if (state == AppLifecycleState.resumed) {
      _backgroundDecision?.cancel();
      if (!_pipController.isActive) _setTrickplayPreviewEnabled(true);
      final controller = _playbackController;
      final elapsed = _sleep.checkDeadline();
      if (controller != null) {
        unawaited(() async {
          if (elapsed) await controller.pause();
          await controller.resumeForLifecycle();
        }());
      }
    }
  }

  void _scheduleBackgroundPause() {
    _backgroundDecision?.cancel();
    _backgroundDecision = Timer(const Duration(milliseconds: 850), () {
      unawaited(_pauseUnprotectedBackground());
    });
  }

  bool get _needsBackgroundPause =>
      mounted &&
      !_playbackResourcesReleased &&
      !_pipController.isActive &&
      !_settings.backgroundAudio &&
      _lastLifecycleState != AppLifecycleState.resumed;

  Future<void> _pauseUnprotectedBackground() async {
    final controller = _playbackController;
    if (controller == null || !_needsBackgroundPause) return;
    if (await _pipController.confirmActive()) return;
    if (_needsBackgroundPause && identical(controller, _playbackController)) {
      await controller.pauseForLifecycle();
    }
  }

  @override
  void didHaveMemoryPressure() {
    final controller = _playbackController;
    if (controller != null) unawaited(controller.handleMemoryPressure());
  }

  @override
  void dispose() {
    _gestureFeedbackTimer?.cancel();
    _sleep.dispose();
    _settingsChanges.dispose();
    _trickplayPreviewEnabled = false;
    _uiSeekRequestGate.invalidate();
    _uiSeekPending = false;
    _logPlayerEvent(
      PlayerDiagnosticEvent.playerRouteDispose,
      exitReason: PlayerExitReason.routeDisposed,
    );
    WidgetsBinding.instance.removeObserver(this);
    if (!_playbackResourcesReleased) {
      unawaited(_stopPlaybackForClose());
      unawaited(_restoreAfterPlayback().catchError((_) {}));
    }
    super.dispose();
  }

  void _setTrickplayPreviewEnabled(bool enabled) {
    if (_trickplayPreviewEnabled == enabled) return;
    if (mounted) {
      setState(() => _trickplayPreviewEnabled = enabled);
    } else {
      _trickplayPreviewEnabled = enabled;
    }
  }

  void _logPlayerEvent(
    PlayerDiagnosticEvent event, {
    StrmTrace? trace,
    PlayerExitReason? exitReason,
    PlayerOrientationPolicy? orientationPolicy,
    double? logicalWidth,
    double? logicalHeight,
    String? lifecycleState,
    PlayerDiagnosticErrorType? errorType,
  }) {
    try {
      DiagnosticLog.instance.playerEvent(
        event: event,
        trace: trace ?? _playbackController?.trace,
        position: _playbackController == null ? null : _position,
        exitReason: exitReason,
        orientationPolicy: orientationPolicy,
        logicalWidth: logicalWidth,
        logicalHeight: logicalHeight,
        lifecycleState: lifecycleState,
        errorType: errorType,
      );
    } catch (_) {
      // Diagnostics must not affect playback or route cleanup.
    }
  }

  Future<void> _patchSettings(PlaybackSettingsPatch patch) async {
    final snapshot = await _settingsRepository.patch(widget.api.session, patch);
    if (mounted && !_playerSessionCoordinator.isShutdown) {
      final orientationChanged =
          _settings.orientation != snapshot.settings.orientation;
      setState(() {
        _settings = snapshot.settings;
        _videoFit = _boxFit(snapshot.settings.videoFit);
      });
      _recordViewerActivity();
      if (orientationChanged) unawaited(_applyOrientation(force: true));
      _settingsChanges.value++;
    }
  }

  Future<void> _setOrientation(PlaybackOrientation orientation) async {
    try {
      await _patchSettings(PlaybackSettingsPatch(orientation: orientation));
    } catch (_) {
      if (mounted && !_playerSessionCoordinator.isShutdown) {
        _playerMessage('屏幕方向保存失败，请重试');
      }
    }
  }

  Future<void> _changeMaximumBitrate(int bitrate) async {
    final controller = _playbackController;
    if (controller == null || bitrate == _settings.maxStreamingBitrate) return;
    await _patchSettings(PlaybackSettingsPatch(maxStreamingBitrate: bitrate));
    await controller.setMaximumBitrate(bitrate);
  }

  Future<void> _changePlaybackRate(double rate) async {
    final controller = _playbackController;
    if (controller == null) return;
    setState(() => _sessionPlaybackRate = rate);
    _settingsChanges.value++;
    await controller.setPlaybackRate(rate);
  }

  Future<void> _changeVideoFit(String fit) =>
      _patchSettings(PlaybackSettingsPatch(videoFit: fit));

  Future<void> _setPlatformPlayback({bool? background, bool? autoPip}) async {
    await _patchSettings(
      PlaybackSettingsPatch(
        backgroundAudio: background,
        autoPictureInPicture: autoPip,
      ),
    );
    if (mounted && !_playbackResourcesReleased) {
      await _configurePlatformPlayback();
    }
  }

  Future<void> _changeAudioDelay(int milliseconds) async {
    await _playbackController?.setAudioDelay(
      Duration(milliseconds: milliseconds),
    );
    await _patchSettings(
      PlaybackSettingsPatch(audioDelayMilliseconds: milliseconds),
    );
  }

  Future<void> _changeSubtitleDelay(int milliseconds) async {
    await _playbackController?.setSubtitleDelay(
      Duration(milliseconds: milliseconds),
    );
    await _patchSettings(
      PlaybackSettingsPatch(subtitleDelayMilliseconds: milliseconds),
    );
  }

  Future<void> _selectSubtitleStream(int? streamIndex) async {
    final controller = _playbackController;
    if (controller == null) return;
    await controller.selectSubtitleStream(streamIndex);
    if (mounted && identical(controller, _playbackController)) {
      _sessionSubtitleSelection = streamIndex ?? disabledSubtitleStreamIndex;
      await _refreshSubtitleRenderingAfterPrimaryChange();
    }
  }

  Future<void> _refreshSubtitleRenderingAfterPrimaryChange() async {
    _importedPrimarySubtitle = null;
    if (_nativeText || _secondarySubtitle != null) {
      await _setSubtitleRendering();
    }
  }

  Future<void> _changeSubtitleStyle(PlaybackSettings settings) async {
    await _playbackController?.configureSubtitleStyle(
      fontSize: settings.subtitleFontSize,
      color: settings.subtitleColor,
      outlineColor: settings.subtitleOutlineColor,
      position: settings.subtitlePosition,
    );
    await _patchSettings(
      PlaybackSettingsPatch(
        subtitleFontSize: settings.subtitleFontSize,
        subtitleColor: settings.subtitleColor,
        subtitleOutlineColor: settings.subtitleOutlineColor,
        subtitlePosition: settings.subtitlePosition,
      ),
    );
  }

  BoxFit _boxFit(String value) => switch (value) {
    'cover' => BoxFit.cover,
    'fill' => BoxFit.fill,
    _ => BoxFit.contain,
  };

  Size get _displayedVideoSize {
    final aspect = _videoAspect;
    if (aspect == null || _videoViewport.isEmpty) return _videoViewport;
    return applyBoxFit(_videoFit, Size(aspect, 1), _videoViewport).destination;
  }

  void _onDoubleTapDown(TapDownDetails details) {
    _doubleTapPosition = details.localPosition;
  }

  void _onDoubleTap() {
    if (_controlsLocked) return;
    final position = _doubleTapPosition;
    if (position == null) return;
    final width = _videoViewport.width;
    if (width <= 0 || !PlayerGestureArbiter.accepts(position, _videoViewport)) {
      return;
    }
    if (PlayerGestureArbiter.inCenter(position, _videoViewport)) {
      unawaited(_togglePlay());
      return;
    }
    final seconds = position.dx < width * .3
        ? -_settings.seekBackwardSeconds
        : _settings.seekForwardSeconds;
    _gestureFeedbackTimer?.cancel();
    setState(() {
      _tapSeekTotal = _tapSeekSeconds.sign == seconds.sign
          ? _tapSeekTotal + seconds
          : seconds;
      _tapSeekSeconds = seconds;
    });
    _gestureFeedbackTimer = Timer(const Duration(milliseconds: 600), () {
      if (mounted) setState(() => _tapSeekSeconds = _tapSeekTotal = 0);
    });
    unawaited(
      _seekRelative(Duration(seconds: seconds), source: SeekSource.doubleTap),
    );
  }

  void _onScaleStart(ScaleStartDetails details) {
    _gestureScale = _viewport.scale;
    _lastPinchScale = 1;
    // ScaleStart can arrive after the first movement, even with down behavior.
    final origin = details.pointerCount == 1
        ? _touchOrigin ?? details.localFocalPoint
        : details.localFocalPoint;
    _gestureOrigin = origin;
    _videoSwipe = Offset.zero;
    _dragMode = PlayerGestureArbiter.accepts(origin, _videoViewport)
        ? PlayerDragMode.idle
        : PlayerDragMode.blocked;
  }

  void _onScaleUpdate(ScaleUpdateDetails details) {
    final origin = _gestureOrigin;
    if (_controlsLocked ||
        _dragMode == PlayerDragMode.blocked ||
        origin == null) {
      return;
    }
    final pinching = details.pointerCount > 1;
    if (pinching && _dragMode != PlayerDragMode.viewport) {
      _onHorizontalDragCancel();
      _onVerticalDragCancel();
      _dragMode = PlayerDragMode.viewport;
    }
    if (_dragMode == PlayerDragMode.idle) {
      _dragMode = PlayerGestureArbiter.choose(
        delta: details.localFocalPoint - origin,
        zoomed: _viewport.isZoomed,
        pinching: pinching,
        inCenter: PlayerGestureArbiter.inCenter(origin, _videoViewport),
      );
      final start = DragStartDetails(
        localPosition: origin,
        globalPosition: details.focalPoint,
      );
      if (_dragMode == PlayerDragMode.seek) _onHorizontalDragStart(start);
      if (_dragMode == PlayerDragMode.adjust) _onVerticalDragStart(start);
    }
    final update = DragUpdateDetails(
      localPosition: details.localFocalPoint,
      globalPosition: details.focalPoint,
      delta: details.focalPointDelta,
    );
    switch (_dragMode) {
      case PlayerDragMode.seek:
        _onHorizontalDragUpdate(update);
      case PlayerDragMode.adjust:
        _onVerticalDragUpdate(update);
      case PlayerDragMode.changeVideo:
        _videoSwipe = details.localFocalPoint - origin;
      case PlayerDragMode.viewport:
        if (pinching) _lastPinchScale = details.scale;
        setState(
          () => _viewport.update(
            viewport: _videoViewport,
            video: _displayedVideoSize,
            focal: details.localFocalPoint,
            delta: details.focalPointDelta,
            nextScale: _gestureScale * _lastPinchScale,
          ),
        );
      case PlayerDragMode.idle || PlayerDragMode.blocked:
        break;
    }
  }

  void _onScaleEnd(ScaleEndDetails details) {
    switch (_dragMode) {
      case PlayerDragMode.seek:
        unawaited(
          _onHorizontalDragEnd(DragEndDetails(velocity: details.velocity)),
        );
      case PlayerDragMode.adjust:
        _onVerticalDragEnd(DragEndDetails(velocity: details.velocity));
      case PlayerDragMode.changeVideo:
        if (details.pointerCount == 0 &&
            !_controlsLocked &&
            !_playerPanelOpen &&
            !_playbackResourcesReleased &&
            PlayerGestureArbiter.commitsVideoSwipe(
              _videoSwipe,
              _videoViewport,
            )) {
          if (_videoSwipe.dy < 0) {
            if (_queue.canPotentiallyAdvance(_logicalItem)) {
              unawaited(_playNext());
            }
          } else {
            unawaited(_playPrevious());
          }
        }
      case PlayerDragMode.viewport:
        if (!_viewport.isZoomed) setState(_viewport.reset);
      case PlayerDragMode.idle || PlayerDragMode.blocked:
        break;
    }
    _gestureOrigin = null;
    _dragMode = PlayerDragMode.idle;
  }

  void _setHeldRate(double rate) {
    if (_heldRate == rate || _controlsLocked || _playbackController == null) {
      return;
    }
    setState(() => _heldRate = rate);
    unawaited(HapticFeedback.selectionClick());
    unawaited(_playbackController!.setPlaybackRate(rate));
  }

  void _releaseHeldRate() {
    if (_heldRate == null) return;
    if (mounted) setState(() => _heldRate = null);
    final controller = _playbackController;
    if (controller != null) {
      unawaited(controller.setPlaybackRate(_sessionPlaybackRate));
    }
  }

  void _onVerticalDragStart(DragStartDetails details) {
    if (_controlsLocked || details.localPosition.dy < 32) return;
    _verticalDragIsBrightness =
        details.localPosition.dx < _videoViewport.width / 2;
    if (_verticalDragIsBrightness
        ? !_safeSystemControls.brightnessAvailable
        : !_safeSystemControls.volumeAvailable) {
      return;
    }
    _verticalDragStartY = details.localPosition.dy;
    unawaited(_loadVerticalDragValue());
  }

  Future<void> _loadVerticalDragValue() async {
    final isBrightness = _verticalDragIsBrightness;
    if (isBrightness
        ? !_safeSystemControls.brightnessAvailable
        : !_safeSystemControls.volumeAvailable) {
      return;
    }
    final value = isBrightness
        ? await _safeSystemControls.readBrightness()
        : await _safeSystemControls.readVolume();
    if (!mounted || _verticalDragStartY == null || value == null) return;
    setState(() {
      _verticalDragStartValue = value;
      _verticalDragValue = value;
      _controlsVisible = false;
    });
  }

  void _onVerticalDragUpdate(DragUpdateDetails details) {
    final startY = _verticalDragStartY;
    final startValue = _verticalDragStartValue;
    if (startY == null || startValue == null) return;
    if (_verticalDragIsBrightness
        ? !_safeSystemControls.brightnessAvailable
        : !_safeSystemControls.volumeAvailable) {
      return;
    }
    final height = MediaQuery.sizeOf(context).height;
    if (height <= 0) return;
    final gain =
        !_verticalDragIsBrightness && _volumeBoost && _nativeEngine != null;
    final start = gain && startValue >= .99
        ? _softwareVolume / 100
        : startValue;
    final value = (start + (startY - details.localPosition.dy) / height)
        .clamp(0.0, gain ? 2.0 : 1.0)
        .toDouble();
    setState(() => _verticalDragValue = value);
    if (_verticalDragIsBrightness) {
      unawaited(_setBrightnessSafely(value));
    } else {
      unawaited(_setVolumeSafely(value.clamp(0.0, 1.0)));
      if (gain) {
        final volume = (value.clamp(1, 2) * 100).toDouble();
        if (volume != _softwareVolume) {
          _softwareVolume = volume;
          unawaited(_nativeEngine?.setSoftwareVolume(volume));
        }
      }
    }
  }

  Future<void> _setBrightnessSafely(double value) async {
    await _safeSystemControls.setBrightness(value);
  }

  Future<void> _setVolumeSafely(double value) async {
    await _safeSystemControls.setVolume(value);
  }

  Future<void> _resetBrightnessSafely() async {
    await _safeSystemControls.resetBrightness();
  }

  void _handleSystemControlFailure({
    required bool brightness,
    required Object error,
  }) {
    var shouldReport = false;
    if (brightness) {
      shouldReport = !_brightnessFailureReported;
      _brightnessFailureReported = true;
    } else {
      shouldReport = !_volumeFailureReported;
      _volumeFailureReported = true;
    }
    if (shouldReport) {
      DiagnosticLog.instance.warning(
        'player',
        '${brightness ? 'Brightness' : 'Volume'} control disabled '
            'after plugin failure errorType=${error.runtimeType}',
      );
    }

    void clearDrag() {
      _verticalDragStartValue = null;
      _verticalDragValue = null;
      _verticalDragStartY = null;
      _controlsVisible = true;
    }

    if (mounted) {
      setState(clearDrag);
    } else {
      clearDrag();
    }
  }

  void _onVerticalDragEnd(DragEndDetails details) {
    if (_verticalDragStartY == null) return;
    setState(() {
      _verticalDragStartValue = null;
      _verticalDragValue = null;
      _verticalDragStartY = null;
      _controlsVisible = true;
    });
    _restartControlsTimer();
  }

  void _onVerticalDragCancel() {
    if (_verticalDragStartY == null) return;
    setState(() {
      _verticalDragStartValue = null;
      _verticalDragValue = null;
      _verticalDragStartY = null;
      _controlsVisible = true;
    });
    _restartControlsTimer();
  }

  void _updateTimelineOverlays() {
    final introStart = _chapterMarker('introstart')?.position;
    final introEnd = _chapterMarker('introend')?.position;
    final showSkipIntro =
        introStart != null &&
        introEnd != null &&
        _position >= introStart &&
        _position < introEnd;
    if (showSkipIntro != _showSkipIntro && mounted) {
      setState(() => _showSkipIntro = showSkipIntro);
    }

    // Folder clips can be shorter than the episode countdown. Play them
    // through to completion unless the user explicitly changes video.
    if (_queue is FolderPlaybackQueue ||
        !_allowAutomaticAdvance ||
        _seeking ||
        _uiSeekPending ||
        _nextCountdown != null ||
        !_queue.canPotentiallyAdvance(_logicalItem)) {
      return;
    }
    final creditsStart = _chapterMarker('creditsstart')?.position;
    final remaining = _duration - _position;
    final isCredits =
        creditsStart != null &&
        _position >= creditsStart &&
        _position < _duration;
    final isNearEnd =
        _duration > Duration.zero &&
        remaining > Duration.zero &&
        remaining <= const Duration(seconds: 20);
    if (!isCredits && !isNearEnd) return;
    final parts = _multipart;
    if (parts == null) {
      _startNextCountdown();
    } else if (!parts.single &&
        !parts.hasNext &&
        _upcomingItem != null &&
        mounted) {
      setState(() => _nextCountdown = 0);
    }
  }

  List<EmbyChapter> get _partChapters => (_trickplayItem ?? _currentItem)
      .chapters
      .where(
        (chapter) =>
            _duration <= Duration.zero || chapter.position <= _duration,
      )
      .toList(growable: false);

  EmbyChapter? _chapterMarker(String markerType) => _partChapters
      .where(
        (chapter) =>
            chapter.markerType?.toLowerCase() == markerType.toLowerCase(),
      )
      .firstOrNull;

  void _skipIntro() {
    final end = _chapterMarker('introend')?.position;
    if (end != null) {
      unawaited(_seekAbsolute(end, source: SeekSource.skipIntro));
    }
  }

  bool get _canSkipCredits {
    final from = _chapterMarker('creditsstart')?.position;
    final to = _chapterMarker('creditsend')?.position;
    return from != null &&
        to != null &&
        from < to &&
        _position >= from &&
        _position < to &&
        (_nextCountdown == null || _nextCountdown == 0) &&
        (_multipart?.hasNext != true);
  }

  EmbyItem? get _upcomingItem {
    final items = _queue.items;
    final index = items.indexWhere((item) => item.id == _logicalItem.id);
    return index >= 0 && index + 1 < items.length ? items[index + 1] : null;
  }

  String _clock(DateTime date) =>
      '${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';

  void _startNextCountdown() {
    if (_nextCountdown != null || _autoNextCancelled) return;
    setState(() => _nextCountdown = 10);
    _nextCountdownTimer?.cancel();
    _nextCountdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      final value = _nextCountdown;
      if (value == null) {
        timer.cancel();
      } else if (value <= 1) {
        timer.cancel();
        setState(() => _nextCountdown = null);
        unawaited(_playNext(automatic: true));
      } else {
        setState(() => _nextCountdown = value - 1);
      }
    });
  }

  void _cancelAutoNext() {
    _nextCountdownTimer?.cancel();
    setState(() {
      _nextCountdown = null;
      _autoNextCancelled = true;
    });
  }

  Future<void> _handleCompleted() async {
    if (_switchingItem ||
        _playerSessionCoordinator.isShutdown ||
        _handledCompletion ||
        _seekedToEnd ||
        _pausedBySleep) {
      return;
    }
    _handledCompletion = true;
    _nextCountdownTimer?.cancel();
    if (mounted) setState(() => _nextCountdown = null);
    if (_multipart case final parts?) {
      if (parts.hasNext) {
        await _switchPart(parts.index + 1);
        return;
      }
      await widget.api.multipartHistory.remove(parts.media.root.id);
      if (parts.single) {
        await _closePlayer(PlayerExitReason.completed);
        return;
      }
    }
    if (_sleep.stopAtEnd) {
      _sleep.set();
      await _closePlayer(PlayerExitReason.completed);
      return;
    }
    if (_autoNextCancelled) return;
    await _playNext(automatic: true);
  }

  Future<void> _pauseForSleep() async {
    final controller = _playbackController;
    if (controller != null) await controller.pause();
  }

  void _onSleepElapsed() {
    if (!mounted || _playbackResourcesReleased) return;
    _nextCountdownTimer?.cancel();
    setState(() {
      _pausedBySleep = true;
      _nextCountdown = null;
    });
    _settingsChanges.value++;
    unawaited(_pauseForSleep());
  }

  void _chooseSleepTimer(int minutes) {
    _sleep.set(
      duration: minutes > 0 ? Duration(minutes: minutes) : null,
      atEnd: minutes == -1,
    );
    if (_sleep.stopAtEnd) {
      _nextCountdownTimer?.cancel();
      _nextCountdown = null;
      if (_completed && !_seekedToEnd && _multipart?.hasNext != true) {
        unawaited(_closePlayer(PlayerExitReason.completed));
      }
    }
    setState(() {});
    _settingsChanges.value++;
  }

  Widget _buildSyncStepper() {
    final subtitle = _syncSubtitles == true;
    final value = subtitle
        ? _settings.subtitleDelayMilliseconds
        : _settings.audioDelayMilliseconds;
    void apply(int next) {
      final delay = next.clamp(-10000, 10000);
      unawaited(
        subtitle ? _changeSubtitleDelay(delay) : _changeAudioDelay(delay),
      );
    }

    return Positioned(
      left: 0,
      right: 0,
      bottom: 60,
      child: Center(
        child: Material(
          color: const Color(0xE6202427),
          borderRadius: BorderRadius.circular(12),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                tooltip: '提前 0.1 秒',
                icon: const Icon(Icons.remove),
                onPressed: () => apply(value - 100),
              ),
              TextButton(
                onPressed: () => apply(0),
                child: Text(
                  '${subtitle ? '字幕' : '音频'} ${(value / 1000).toStringAsFixed(1)} 秒',
                ),
              ),
              IconButton(
                tooltip: '延后 0.1 秒',
                icon: const Icon(Icons.add),
                onPressed: () => apply(value + 100),
              ),
              IconButton(
                tooltip: '完成',
                icon: const Icon(Icons.check),
                onPressed: () => setState(() => _syncSubtitles = null),
              ),
            ],
          ),
        ),
      ),
    );
  }

  bool get _allowAutomaticAdvance =>
      !_sleep.stopAtEnd &&
      !_pausedBySleep &&
      !_autoNextCancelled &&
      !_seekedToEnd;

  // Connect consecutive items through random playback traces only. Neither
  // the queue title nor the item, account or server session ID is needed.
  void _recordTransition(
    StrmTrace? trace,
    String cause,
    String outcome, {
    StrmTrace? previous,
  }) {
    if (trace == null) return;
    final event =
        'event=playback_transition trace=${trace.id} cause=$cause '
        'outcome=$outcome elapsedMs=${trace.clock.elapsedMilliseconds} '
        'completed=$_completed positionMs=${_position.inMilliseconds}'
        '${previous == null ? '' : ' previousTrace=${previous.id}'}';
    if (outcome == 'failed') {
      trace.log.warning('player', event);
    } else {
      trace.log.info('player', event);
    }
  }

  Future<void> _playNext({bool automatic = false}) async {
    if (_switchingItem ||
        _resolvingOuterQueue ||
        (automatic && !_allowAutomaticAdvance) ||
        _playerSessionCoordinator.isShutdown) {
      return;
    }
    _resolvingOuterQueue = true;
    try {
      await _advanceOuterQueue(automatic: automatic);
    } finally {
      _resolvingOuterQueue = false;
    }
  }

  Future<void> _advanceOuterQueue({required bool automatic}) async {
    final active = _itemSession.id;
    final trace = _playbackController?.trace;
    final cause = automatic
        ? (_completed ? 'completed' : 'countdown')
        : 'manual_next';
    _recordTransition(trace, cause, 'requested');
    EmbyItem? next;
    try {
      next = await _queue.next(_logicalItem);
      final seen = {_logicalItem.id};
      while (next != null &&
          widget.api.knownMultipart(next.id)?.root.id == _logicalItem.id) {
        if (!seen.add(next.id) || _playerSessionCoordinator.isShutdown) return;
        next = await _queue.next(next);
      }
    } catch (error) {
      _recordTransition(trace, cause, 'failed');
      DiagnosticLog.instance.warning(
        'player',
        'event=playback_queue_load_failed errorType=${error.runtimeType}',
      );
      if (mounted) {
        _cancelAutoNext();
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('播放队列加载失败，请稍后重试')));
      }
      return;
    }
    if (!mounted ||
        _playerSessionCoordinator.isShutdown ||
        (automatic && !_allowAutomaticAdvance) ||
        active != _itemSession.id) {
      return;
    }
    if (next == null) {
      _recordTransition(trace, cause, 'queue_end');
      _cancelAutoNext();
      if (automatic) await _closePlayer(PlayerExitReason.completed);
      return;
    }
    if (automatic && _watchingConfirmationDue) {
      _logPlayerEvent(PlayerDiagnosticEvent.continueWatchingShown);
      final keepWatching = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('还在观看吗？'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('暂停连播'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('继续播放'),
            ),
          ],
        ),
      );
      _logPlayerEvent(switch (keepWatching) {
        true => PlayerDiagnosticEvent.continueWatchingAccepted,
        false => PlayerDiagnosticEvent.continueWatchingPaused,
        null => PlayerDiagnosticEvent.continueWatchingDismissed,
      }, trace: trace);
      if (!mounted ||
          _playerSessionCoordinator.isShutdown ||
          active != _itemSession.id ||
          !_allowAutomaticAdvance) {
        return;
      }
      _recordViewerActivity();
      if (keepWatching != true) {
        _cancelAutoNext();
        return;
      }
    }
    await _openOuterItem(next, automatic: automatic, cause: cause);
  }

  Future<void> _playPrevious() async {
    if (_switchingItem ||
        _resolvingOuterQueue ||
        _playerSessionCoordinator.isShutdown) {
      return;
    }
    final previous = _queue.previous(_logicalItem);
    if (previous == null) return;
    _resolvingOuterQueue = true;
    try {
      await _openOuterItem(previous, cause: 'manual_previous');
    } finally {
      _resolvingOuterQueue = false;
    }
  }

  Future<void> _openOuterItem(
    EmbyItem item, {
    bool automatic = false,
    String cause = 'selection',
  }) async {
    final active = _itemSession.id;
    final found = await widget.api.findMultipartMedia(item);
    if (found.root.id == _logicalItem.id) return;
    if (!mounted ||
        _switchingItem ||
        _playerSessionCoordinator.isShutdown ||
        (automatic && !_allowAutomaticAdvance) ||
        active != _itemSession.id) {
      return;
    }
    MultipartPlaybackChoice? choice;
    if (found.incomplete) {
      choice = await showMultipartOptions(
        context,
        media: found,
        retry: () => widget.api.findMultipartMedia(found.root, refresh: true),
        loadStatus: (media, panelIsCurrent) => loadMultipartOptionsData(
          widget.api,
          media,
          isCurrent: () =>
              panelIsCurrent() &&
              mounted &&
              active == _itemSession.id &&
              !_playbackResourcesReleased,
        ),
      );
      if (choice == null ||
          !mounted ||
          active != _itemSession.id ||
          !widget.api.isSessionActive ||
          widget.api.browseState.authenticationRequired ||
          widget.api.browseState.offline) {
        return;
      }
    } else if (found.isMultipart) {
      choice = MultipartPlaybackChoice(
        MultipartSelection(
          media: found,
          mode: MultipartMode.all,
          queue: found.parts,
        ),
      );
    }
    if (automatic && !_allowAutomaticAdvance) return;
    await _switchToItem(
      choice?.selection.current ?? found.root,
      cause: cause,
      choice: choice,
    );
  }

  Future<void> _switchPart(int index) async {
    final parts = _multipart;
    if (parts == null || index < 0 || index >= parts.queue.length) return;
    final choice = MultipartPlaybackChoice(parts.at(index));
    await _switchToItem(
      choice.selection.current,
      choice: choice,
      cause: 'part',
    );
  }

  Future<void> _showMultipartOptions() async {
    final parts = _multipart;
    if (parts == null || _switchingItem) return;
    final active = _itemSession.id;
    final controller = _playbackController;
    bool isCurrent() =>
        mounted &&
        active == _itemSession.id &&
        widget.api.isSessionActive &&
        !_playbackResourcesReleased &&
        !_switchingItem;
    bool canPlay() =>
        isCurrent() &&
        !widget.api.browseState.authenticationRequired &&
        !widget.api.browseState.offline;
    MultipartPlaybackChoice? applied;
    await _showPlayerPanel(
      (panelContext) => SizedBox(
        height: MediaQuery.sizeOf(panelContext).height * .82,
        child: MultipartOptions(
          media: parts.media,
          initial: parts,
          retry: () =>
              widget.api.findMultipartMedia(_logicalItem, refresh: true),
          loadStatus: (media, panelIsCurrent) => loadMultipartOptionsData(
            widget.api,
            media,
            isCurrent: () => panelIsCurrent() && isCurrent(),
          ),
          playbackUpdates: controller,
          playingPart: () {
            final playback = controller?.state;
            if (!isCurrent() ||
                playback == null ||
                playback.phase != PlaybackPhase.ready ||
                !playback.isPlaying ||
                playback.isBuffering) {
              return null;
            }
            return (_currentItem.id, playback.position);
          },
          onPlay: (choice) {
            if (!canPlay()) return;
            applied = choice;
            _dismissPanel(panelContext);
          },
        ),
      ),
    );
    final choice = applied;
    if (choice == null || !canPlay()) return;
    await _switchToItem(
      choice.selection.current,
      cause: 'part_selection',
      choice: choice,
      allowSame: true,
    );
  }

  Future<void> _retryCurrentItem({String? sourceId}) async {
    final parts = _multipart;
    final position =
        _lastReadyPosition ?? _initialPosition ?? _currentItem.resumePosition;
    final version = sourceId ?? _plan?.mediaSourceId ?? _initialMediaSourceId;
    await _switchToItem(
      _currentItem,
      cause: sourceId == null ? 'retry' : 'switch_source',
      choice: parts == null
          ? null
          : MultipartPlaybackChoice(parts, start: position, sourceId: version),
      allowSame: true,
      retryPosition: position,
      retrySource: version,
      offlineItem: _currentOfflineItem,
      retainTracks: sourceId == null,
    );
  }

  Future<void> _switchToItem(
    EmbyItem item, {
    required String cause,
    MultipartPlaybackChoice? choice,
    OfflineMediaItem? offlineItem,
    bool allowSame = false,
    Duration? retryPosition,
    String? retrySource,
    bool retainTracks = false,
  }) async {
    if (_switchingItem ||
        _playerSessionCoordinator.isShutdown ||
        (!allowSame && item.id == _currentItem.id)) {
      return;
    }
    _switchingItem = true;
    final previous = _playbackController?.trace;
    _recordTransition(previous, cause, 'switching');
    _closeQuickPanel();
    _nextCountdownTimer?.cancel();
    final logical = choice?.selection.media.root ?? item;
    final transferredSubtitle = retainTracks
        ? _sessionSubtitleSelection
        : subtitleSelectionForNextQueueItem(_sessionSubtitleSelection);
    final transferredAudio = retainTracks
        ? _playbackController?.state.appliedAudioStreamIndex ??
              _initialAudioStreamIndex
        : null;
    var opened = false;
    try {
      await _playerSessionCoordinator.switchItem(
        closeCurrent: () async {
          final previousController = _playbackController;
          if (previousController == null) return;
          previousController.removeListener(_syncPlaybackState);
          await previousController.shutdown();
          previousController.dispose();
        },
        openNext: (session) async {
          if (!mounted) return;
          _itemSession = session;
          _sessionSubtitleSelection =
              choice?.subtitleIndex ?? transferredSubtitle;
          if (logical.id != _logicalItem.id) {
            _sessionPlaybackRate = _settings.playbackRate;
          }
          // Don't inherit the previous video's shape while waiting for dimensions.
          _videoAspect = null;
          _requestedPortrait = null;
          _createPlayer();
          setState(() {
            _logicalItem = logical;
            _multipart = choice?.selection;
            _initialPosition = choice?.start ?? retryPosition;
            _initialMediaSourceId = choice?.sourceId ?? retrySource;
            _initialAudioStreamIndex = choice?.audioIndex ?? transferredAudio;
            _lastReadyPosition = null;
            _handledCompletion = false;
            _seekedToEnd = false;
            _currentItem = item;
            _currentOfflineItem = offlineItem;
            _trickplayItem = item;
            _playbackController = null;
            _plan = null;
            _position = Duration.zero;
            _duration = Duration.zero;
            _buffer = Duration.zero;
            _playing = false;
            _buffering = true;
            _completed = false;
            _error = null;
            _playbackStatus = null;
            _showSkipIntro = false;
            _autoNextCancelled = false;
            _nextCountdown = null;
            _controlsVisible = !_pipController.isActive;
            _horizontalScrubSession?.cancel();
            _horizontalScrubSession = null;
            _seeking = false;
            _gestureOrigin = null;
            _dragMode = PlayerDragMode.idle;
            _viewport.reset();
            _heldRate = null;
            _nativeText = false;
            _importedPrimarySubtitle = null;
            _importedSubtitles.clear();
            _secondarySubtitle = null;
            _loopA = _loopB = null;
            _invalidateUiSeek();
          });
          opened = true;
        },
      );
      if (opened && mounted && !_playerSessionCoordinator.isShutdown) {
        unawaited(_applyOrientation());
        await _startCurrentItem(previous: previous, cause: cause);
      }
    } finally {
      _switchingItem = false;
    }
    if (opened && _completed && !_handledCompletion && mounted) {
      await _handleCompleted();
    }
  }

  // Fixed state fields only: this trace must never contain a media URL or ID.
  void _recordPlaybackOptions(String phase, {String reason = 'none'}) {
    try {
      final controller = _playbackController;
      DiagnosticLog.instance.info(
        'player',
        'event=playback_options phase=$phase reason=$reason '
            'mounted=$mounted open=$_playbackOptionsOpen '
            'released=$_playbackResourcesReleased '
            'controller=${controller != null} plan=${controller?.state.plan != null} '
            'current=${mounted && ModalRoute.of(context)?.isCurrent == true} '
            'playback=${controller?.state.phase.name ?? 'none'} '
            'epoch=${controller?.subtitleInputEpoch ?? -1}',
      );
    } catch (_) {
      // Observability must not change the callback or route lifecycle.
    }
  }

  Future<void> _showPlaybackOptions({int initialTab = 0}) async {
    _recordPlaybackOptions('entry');
    if (_playbackOptionsOpen || _playbackResourcesReleased) {
      _recordPlaybackOptions(
        'blocked',
        reason: _playbackOptionsOpen ? 'already_open' : 'resources_released',
      );
      return;
    }
    final controller = _playbackController;
    if (controller == null) {
      _recordPlaybackOptions('blocked', reason: 'no_controller');
      return;
    }
    _playbackOptionsOpen = true;
    _controlsTimer?.cancel();
    var selectionAccepted = false;
    int? mappedEpoch;
    String? mappedSource;
    try {
      _recordPlaybackOptions('push_requested');
      await _showPlayerPanel(
        (sheetContext) => DefaultTabController(
          length: 5,
          initialIndex: initialTab,
          child: SafeArea(
            child: SizedBox(
              height: MediaQuery.sizeOf(sheetContext).height * 0.82,
              child: ListenableBuilder(
                listenable: controller,
                builder: (context, _) {
                  final state = controller.state;
                  final plan = state.plan;
                  if (plan == null) {
                    final failed = state.phase == PlaybackPhase.failed;
                    return Center(
                      key: ValueKey(
                        failed
                            ? 'playback-options-unavailable'
                            : 'playback-options-loading',
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (!failed) const CircularProgressIndicator(),
                          if (!failed) const SizedBox(height: 16),
                          Text(failed ? '播放设置暂时不可用' : '正在加载播放设置…'),
                        ],
                      ),
                    );
                  }
                  // Each rebuilt menu belongs to the current input. Queued
                  // callbacks keep their original epoch and cannot select
                  // against a later input or close its refreshed menu.
                  final optionsInputEpoch = controller.subtitleInputEpoch;
                  final optionsMediaSourceId = plan.mediaSourceId;
                  bool closeForSelection(BuildContext sheetContext) {
                    // The parent owns this modal. A callback already queued by a gesture can
                    // outlive the sheet or run again while its exit animation is in flight.
                    if (selectionAccepted ||
                        !mounted ||
                        !sheetContext.mounted ||
                        _playbackResourcesReleased ||
                        !identical(controller, _playbackController) ||
                        controller.subtitleInputEpoch != optionsInputEpoch ||
                        controller.state.plan?.mediaSourceId !=
                            optionsMediaSourceId ||
                        ModalRoute.of(sheetContext)?.isCurrent != true) {
                      _recordPlaybackOptions('selection_blocked');
                      return false;
                    }
                    _recordPlaybackOptions('selection_pop');
                    selectionAccepted = true;
                    _dismissPanel(sheetContext);
                    return true;
                  }

                  if (_playbackOptionsOpen &&
                      (mappedEpoch != optionsInputEpoch ||
                          mappedSource != optionsMediaSourceId)) {
                    mappedEpoch = optionsInputEpoch;
                    mappedSource = optionsMediaSourceId;
                    _recordPlaybackOptions('mapping');
                  }
                  final audioTracks = _trackMapper.fromPlan(plan, 'audio');
                  final subtitleTracks = _trackMapper.fromPlan(
                    plan,
                    'subtitle',
                  );
                  return Column(
                    children: [
                      const TabBar(
                        tabs: [
                          Tab(text: '画质'),
                          Tab(text: '音轨'),
                          Tab(text: '字幕'),
                          Tab(text: '章节'),
                          Tab(text: '播放'),
                        ],
                      ),
                      Expanded(
                        child: TabBarView(
                          children: [
                            _buildQualityOptions(sheetContext, plan),
                            _buildAudioOptions(
                              audioTracks,
                              controller.state,
                              closeForSelection: () =>
                                  closeForSelection(sheetContext),
                            ),
                            Column(
                              children: [
                                if (_nativeEngine != null)
                                  _subtitleRenderingMenu(),
                                Expanded(
                                  child: PlaybackSubtitleOptions(
                                    tracks: subtitleTracks,
                                    nativeTracks:
                                        controller.nativeSubtitleChoices,
                                    localAssets:
                                        controller.localSubtitleChoices,
                                    onSelectNative: (target) {
                                      if (!closeForSelection(sheetContext)) {
                                        return;
                                      }
                                      _sessionSubtitleSelection = null;
                                      unawaited(
                                        controller
                                            .selectNativeSubtitle(target)
                                            .then((_) async {
                                              if (mounted &&
                                                  identical(
                                                    controller,
                                                    _playbackController,
                                                  )) {
                                                await _refreshSubtitleRenderingAfterPrimaryChange();
                                              }
                                            }),
                                      );
                                    },
                                    onSelectLocal: (target) {
                                      if (!closeForSelection(sheetContext)) {
                                        return;
                                      }
                                      _sessionSubtitleSelection = null;
                                      unawaited(
                                        controller
                                            .selectLocalSubtitle(target)
                                            .then((_) async {
                                              if (mounted &&
                                                  identical(
                                                    controller,
                                                    _playbackController,
                                                  )) {
                                                await _refreshSubtitleRenderingAfterPrimaryChange();
                                              }
                                            }),
                                      );
                                    },
                                    onExportDiagnostics: () {
                                      if (!closeForSelection(sheetContext)) {
                                        return;
                                      }
                                      Navigator.of(context).push(
                                        MaterialPageRoute<void>(
                                          builder: (_) => DiagnosticLogScreen(
                                            playbackTraceId:
                                                controller.trace?.id,
                                          ),
                                        ),
                                      );
                                    },
                                    playbackState: controller.state,
                                    onSelect: (index) {
                                      if (!closeForSelection(sheetContext)) {
                                        return;
                                      }
                                      unawaited(_selectSubtitleStream(index));
                                    },
                                  ),
                                ),
                              ],
                            ),
                            _buildChapterOptions(sheetContext),
                            _buildPlayerOptions(sheetContext),
                          ],
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      );
    } finally {
      _playbackOptionsOpen = false;
      _recordPlaybackOptions('closed');
      if (mounted && !_playbackResourcesReleased) _restartControlsTimer();
    }
  }

  Future<void> _showPlayerPanel(
    WidgetBuilder builder, {
    bool quick = false,
  }) async {
    if (_playerPanelOpen || _playbackResourcesReleased) return;
    final size = MediaQuery.sizeOf(context);
    final side =
        size.width >= 720 &&
        (size.width >= 900 && size.width > size.height ||
            size.width / size.height >= 1.55);
    _playerPanelOpen = true;
    _quickPanelOpen = quick;
    _controlsTimer?.cancel();
    final itemSession = _itemSession.id;
    try {
      if (!side) {
        await showModalBottomSheet<void>(
          context: context,
          backgroundColor: const Color(0xFF171A1C),
          isScrollControlled: true,
          builder: (context) {
            final route = ModalRoute.of(context);
            _narrowPanelRoute = route;
            if (quick &&
                (_playbackResourcesReleased ||
                    _error != null ||
                    _pipController.isActive ||
                    _switchingItem ||
                    _itemSession.id != itemSession)) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (identical(route, _narrowPanelRoute)) _closeQuickPanel();
              });
              return const SizedBox.shrink();
            }
            return builder(context);
          },
        );
        return;
      }
      final done = Completer<void>();
      setState(() {
        _playerSidePanel = Builder(builder: builder);
        _closeSidePanel = () {
          void clear() {
            _playerSidePanel = null;
            _closeSidePanel = null;
          }

          if (mounted && !_playbackResourcesReleased) {
            setState(clear);
          } else {
            clear();
          }
          if (!done.isCompleted) done.complete();
        };
      });
      await done.future;
    } finally {
      _playerPanelOpen = false;
      _quickPanelOpen = false;
      _narrowPanelRoute = null;
      if (mounted) _restartControlsTimer();
    }
  }

  void _closeQuickPanel() {
    if (_quickPanelOpen) _closeCurrentPlayerPanel();
  }

  void _closeCurrentPlayerPanel() {
    _closeSidePanel?.call();
    final modal = _narrowPanelRoute;
    if (mounted && modal != null && modal.isActive) {
      modal.navigator?.removeRoute(modal);
    }
  }

  void _dismissPanel(BuildContext context) {
    final close = _closeSidePanel;
    if (close != null) {
      close();
    } else {
      Navigator.of(context).pop();
    }
  }

  bool get _supportsOrientation =>
      _capabilities.platformName == 'android' ||
      _capabilities.platformName == 'ios';

  Future<void> _showQuickSetting(_QuickPlayerSetting setting) async {
    if (_error != null || _switchingItem || _playbackController == null) return;
    final session = _itemSession.id;
    var selectionAccepted = false;
    await _showPlayerPanel((panelContext) {
      ListTile option(String label, bool selected, VoidCallback apply) =>
          ListTile(
            title: Text(label),
            selected: selected,
            trailing: selected ? const Icon(Icons.check) : null,
            onTap: () {
              if (selectionAccepted ||
                  !mounted ||
                  !panelContext.mounted ||
                  !_quickPanelOpen ||
                  _playbackResourcesReleased ||
                  _itemSession.id != session ||
                  _switchingItem ||
                  _error != null ||
                  ModalRoute.of(panelContext)?.isCurrent != true) {
                return;
              }
              selectionAccepted = true;
              _dismissPanel(panelContext);
              apply();
            },
          );
      final title = switch (setting) {
        _QuickPlayerSetting.rate => '播放速度',
        _QuickPlayerSetting.fit => '画面比例',
        _QuickPlayerSetting.orientation => '屏幕方向',
      };
      return SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(panelContext).height * .75,
          ),
          child: ListView(
            key: const ValueKey('player-quick-panel'),
            shrinkWrap: true,
            children: [
              ListTile(title: Text(title)),
              ...switch (setting) {
                _QuickPlayerSetting.rate => [
                  for (final rate in _playerRates)
                    option(
                      _playerRateLabel(rate),
                      _sessionPlaybackRate == rate,
                      () => unawaited(_changePlaybackRate(rate)),
                    ),
                ],
                _QuickPlayerSetting.fit => [
                  for (final (fit, label, _) in _playerFits)
                    option(
                      label,
                      _settings.videoFit == fit,
                      () => unawaited(_changeVideoFit(fit)),
                    ),
                ],
                _QuickPlayerSetting.orientation => [
                  for (final mode in PlaybackOrientation.values)
                    option(
                      mode.label,
                      _settings.orientation == mode,
                      () => unawaited(_setOrientation(mode)),
                    ),
                ],
              },
            ],
          ),
        ),
      );
    }, quick: true);
  }

  Future<void> _showOuterQueue() async {
    final active = _itemSession.id;
    EmbyItem? selected;
    await _showPlayerPanel(
      (panelContext) => SizedBox(
        height: MediaQuery.sizeOf(panelContext).height * .82,
        child: SafeArea(
          child: Column(
            children: [
              ListTile(
                title: Text(_queue is FolderPlaybackQueue ? '视频列表' : '选集 / 队列'),
              ),
              Expanded(
                child: PlayerQueueList(
                  queue: _queue,
                  current: _logicalItem,
                  onSelected: (item) {
                    selected = item;
                    _dismissPanel(panelContext);
                  },
                  onNext: () {
                    _dismissPanel(panelContext);
                    unawaited(_playNext());
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (mounted && _itemSession.id == active && selected != null) {
      await _openOuterItem(selected!);
    }
  }

  Future<void> _enterPictureInPicture() async {
    _closeQuickPanel();
    try {
      await _pipController.enter(isPlaying: _playing);
    } catch (error) {
      DiagnosticLog.instance.warning(
        'player',
        'event=playback_pip_enter_failed errorType=${error.runtimeType}',
      );
    }
  }

  Widget _buildQualityOptions(BuildContext sheetContext, PlaybackPlan plan) {
    const bitrates = <(int, String)>[
      (120000000, '原画'),
      (40000000, '40 Mbps'),
      (20000000, '20 Mbps'),
      (10000000, '10 Mbps'),
      (5000000, '5 Mbps'),
      (2000000, '2 Mbps'),
    ];
    return ListView(
      children: [
        for (final source in plan.availableMediaSources)
          ListTile(
            leading: const Icon(Icons.video_file_outlined),
            title: Text(source.name ?? source.id),
            subtitle: Text(
              [
                if (source.container != null) source.container!.toUpperCase(),
                if (source.bitrate != null)
                  '${(source.bitrate! / 1000000).toStringAsFixed(1)} Mbps',
              ].join(' · '),
            ),
            trailing: source.id == plan.mediaSourceId
                ? const Icon(Icons.check, color: Color(0xFF80CBC4))
                : null,
            onTap: source.id == plan.mediaSourceId
                ? null
                : () {
                    _dismissPanel(sheetContext);
                    unawaited(
                      _playbackController?.selectMediaSource(source.id),
                    );
                  },
          ),
        const Divider(),
        if (plan.isSourceDirect)
          const ListTile(
            title: Text('源站直连 · 原画'),
            subtitle: Text('由源站提供视频，不使用服务器转码'),
          ),
        for (final option in plan.isSourceDirect ? <(int, String)>[] : bitrates)
          ListTile(
            leading: const Icon(Icons.network_check),
            title: Text(option.$2),
            trailing: option.$1 == _settings.maxStreamingBitrate
                ? const Icon(Icons.check, color: Color(0xFF80CBC4))
                : null,
            onTap: option.$1 == _settings.maxStreamingBitrate
                ? null
                : () {
                    _dismissPanel(sheetContext);
                    unawaited(_changeMaximumBitrate(option.$1));
                  },
          ),
      ],
    );
  }

  Widget _buildAudioOptions(
    List<PlaybackTrack> tracks,
    PlaybackState playbackState, {
    required bool Function() closeForSelection,
  }) => ListView(
    children: [
      if (_nativeEngine != null)
        ListenableBuilder(
          listenable: _settingsChanges,
          builder: (_, _) => Column(
            children: [
              SwitchListTile(
                title: const Text('软件音量增强'),
                subtitle: const Text('右半屏上滑最高 200%'),
                value: _volumeBoost,
                onChanged: (enabled) {
                  setState(() {
                    _volumeBoost = enabled;
                    if (!enabled) _softwareVolume = 100;
                  });
                  _settingsChanges.value++;
                  if (!enabled) {
                    unawaited(_nativeEngine?.setSoftwareVolume(100));
                  }
                },
              ),
              SwitchListTile(
                title: const Text('清晰人声 / 夜间模式'),
                value: _dialogueMode,
                onChanged: (enabled) {
                  setState(() => _dialogueMode = enabled);
                  _settingsChanges.value++;
                  unawaited(_nativeEngine?.setDialogueFilter(enabled));
                },
              ),
            ],
          ),
        ),
      for (final track in tracks)
        ListTile(
          leading: const Icon(Icons.audiotrack),
          title: Text(track.title ?? track.language ?? '音轨 ${track.index}'),
          subtitle: Text(
            [
              ?track.language,
              ?track.codec?.toUpperCase(),
              if (track.channels != null) '${track.channels} 声道',
              if (track.isDefault) '默认',
            ].join(' · '),
          ),
          trailing:
              track.index == playbackState.appliedAudioStreamIndex &&
                  playbackState.audioSelectionStatus ==
                      AudioSelectionStatus.applied
              ? const Icon(Icons.check, color: Color(0xFF80CBC4))
              : null,
          onTap:
              track.index == playbackState.appliedAudioStreamIndex &&
                  playbackState.audioSelectionStatus ==
                      AudioSelectionStatus.applied
              ? null
              : () {
                  if (!closeForSelection()) return;
                  unawaited(
                    _playbackController?.selectAudioStream(track.index),
                  );
                },
        ),
    ],
  );

  Widget _subtitleRenderingMenu() {
    return ListenableBuilder(
      listenable: _settingsChanges,
      builder: (context, _) {
        final controller = _playbackController;
        final main =
            _importedPrimarySubtitle ??
            controller?.state.appliedNativeSubtitleId;
        final tracks = {
          for (final choice in controller?.nativeSubtitleChoices ?? const [])
            if (const {
              'subrip',
              'srt',
              'ass',
              'ssa',
              'text',
              'webvtt',
            }.contains(choice.track.codec?.toLowerCase()))
              choice.track.id:
                  choice.track.title ??
                  choice.track.language ??
                  '字幕 ${choice.track.id}',
          ..._importedSubtitles,
        }..remove(main);
        return Wrap(
          spacing: 4,
          children: [
            if (tracks.isNotEmpty || _secondarySubtitle != null)
              PopupMenuButton<String>(
                tooltip: '选择副字幕',
                onSelected: (value) => unawaited(
                  _setSubtitleRendering(
                    secondary: value == 'off' ? null : value,
                    clearSecondary: value == 'off',
                  ),
                ),
                itemBuilder: (_) => [
                  const PopupMenuItem(value: 'off', child: Text('关闭副字幕')),
                  for (final track in tracks.entries)
                    PopupMenuItem(value: track.key, child: Text(track.value)),
                ],
                child: Chip(
                  label: Text(_secondarySubtitle == null ? '副字幕' : '副字幕已开启'),
                ),
              ),
            FilterChip(
              label: const Text('保留 ASS 排版'),
              selected: _preserveAss,
              onSelected: (value) =>
                  unawaited(_setSubtitleRendering(authored: value)),
            ),
            PopupMenuButton<(int?, double?)>(
              tooltip: '字幕底框和描边',
              onSelected: (value) => unawaited(
                _setSubtitleRendering(alpha: value.$1, border: value.$2),
              ),
              itemBuilder: (_) => const [
                PopupMenuItem(value: (0, null), child: Text('底框关闭')),
                PopupMenuItem(value: (92, null), child: Text('半透明底框')),
                PopupMenuItem(value: (168, null), child: Text('深色底框')),
                PopupMenuDivider(),
                PopupMenuItem(value: (null, 1.0), child: Text('细描边')),
                PopupMenuItem(value: (null, 2.0), child: Text('标准描边')),
                PopupMenuItem(value: (null, 4.0), child: Text('粗描边')),
              ],
              child: const Chip(label: Text('底框 / 描边')),
            ),
            if (Platform.isAndroid || Platform.isIOS)
              ActionChip(
                label: const Text('导入 SRT / ASS'),
                onPressed: _chooseSubtitleFile,
              ),
          ],
        );
      },
    );
  }

  Widget _buildChapterOptions(BuildContext sheetContext) => ListView(
    children: [
      for (var index = 0; index < _currentItem.chapters.length; index++)
        ListTile(
          leading: const Icon(Icons.bookmark_outline),
          title: Text(_currentItem.chapters[index].name),
          subtitle: Text(
            _formatDuration(_currentItem.chapters[index].position),
          ),
          trailing:
              _position >= _currentItem.chapters[index].position &&
                  (index == _currentItem.chapters.length - 1 ||
                      _position < _currentItem.chapters[index + 1].position)
              ? const Icon(Icons.play_arrow, color: Color(0xFF80CBC4))
              : null,
          onTap: () {
            _dismissPanel(sheetContext);
            unawaited(
              _seekAbsolute(
                _currentItem.chapters[index].position,
                source: SeekSource.chapter,
              ),
            );
          },
        ),
    ],
  );

  Widget _buildPlayerOptions(BuildContext sheetContext) {
    final controller = _playbackController;
    if (controller == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: Listenable.merge([
        controller,
        _settingsChanges,
        controller.subtitlePreferences,
      ]),
      builder: (context, _) => ListView(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
        children: [
          if (controller.subtitlePreferences case final preferences?) ...[
            ListTile(
              title: const Text('字幕语言偏好'),
              subtitle: const Text('本片手动选择优先；仅明确匹配时自动选择，下次打开生效'),
              trailing: DropdownButton<SubtitleLanguagePreference>(
                key: const ValueKey('subtitle-language-preference'),
                value: preferences.preferences.language,
                items: const [
                  DropdownMenuItem(
                    value: SubtitleLanguagePreference.chinese,
                    child: Text('中文优先'),
                  ),
                  DropdownMenuItem(
                    value: SubtitleLanguagePreference.simplifiedChinese,
                    child: Text('简体中文'),
                  ),
                  DropdownMenuItem(
                    value: SubtitleLanguagePreference.traditionalChinese,
                    child: Text('繁体中文'),
                  ),
                  DropdownMenuItem(
                    value: SubtitleLanguagePreference.bilingualChinese,
                    child: Text('中外双语'),
                  ),
                  DropdownMenuItem(
                    value: SubtitleLanguagePreference.serverDefault,
                    child: Text('服务器默认'),
                  ),
                ],
                onChanged: preferences.snapshot == null
                    ? null
                    : (value) {
                        if (value != null) {
                          unawaited(
                            preferences.setPreferences(
                              preferences.preferences.copyWith(language: value),
                            ),
                          );
                        }
                      },
              ),
            ),
            ListTile(
              title: const Text('强制字幕偏好'),
              subtitle: const Text('强制字幕通常仅翻译特定对白或画面文字'),
              trailing: DropdownButton<SubtitleForcedPreference>(
                key: const ValueKey('subtitle-forced-preference'),
                value: preferences.preferences.forced,
                items: const [
                  DropdownMenuItem(
                    value: SubtitleForcedPreference.avoid,
                    child: Text('优先完整字幕'),
                  ),
                  DropdownMenuItem(
                    value: SubtitleForcedPreference.allow,
                    child: Text('不限制'),
                  ),
                  DropdownMenuItem(
                    value: SubtitleForcedPreference.prefer,
                    child: Text('优先强制字幕'),
                  ),
                ],
                onChanged: preferences.snapshot == null
                    ? null
                    : (value) {
                        if (value != null) {
                          unawaited(
                            preferences.setPreferences(
                              preferences.preferences.copyWith(forced: value),
                            ),
                          );
                        }
                      },
              ),
            ),
            ListTile(
              title: const Text('清除此影片当前版本的字幕记忆'),
              subtitle: Text(
                preferences.saveError ?? '不会改变当前正在播放的字幕，下次打开使用语言偏好',
              ),
              trailing: TextButton(
                onPressed: preferences.snapshot == null
                    ? null
                    : () => unawaited(preferences.forgetCurrentChoice()),
                child: const Text('清除记忆'),
              ),
            ),
            const Divider(),
          ],
          const Text('播放速度'),
          const SizedBox(height: 8),
          SegmentedButton<double>(
            segments: [
              for (final rate in _playerRates)
                ButtonSegment(value: rate, label: Text(_playerRateLabel(rate))),
            ],
            emptySelectionAllowed: true,
            selected: _playerRates.contains(_sessionPlaybackRate)
                ? {_sessionPlaybackRate}
                : const {},
            onSelectionChanged: (values) {
              if (values.isNotEmpty) {
                unawaited(_changePlaybackRate(values.single));
              }
            },
          ),
          const SizedBox(height: 22),
          const Text('画面模式'),
          const SizedBox(height: 8),
          SegmentedButton<String>(
            segments: [
              for (final (fit, label, icon) in _playerFits)
                ButtonSegment(value: fit, icon: Icon(icon), label: Text(label)),
            ],
            selected: {_settings.videoFit},
            onSelectionChanged: (values) {
              unawaited(_changeVideoFit(values.single));
            },
          ),
          if (_supportsOrientation) ...[
            const SizedBox(height: 22),
            const Text('屏幕方向'),
            const SizedBox(height: 8),
            SegmentedButton<PlaybackOrientation>(
              key: const ValueKey('player-orientation'),
              segments: [
                for (final mode in PlaybackOrientation.values)
                  ButtonSegment(value: mode, label: Text(mode.label)),
              ],
              selected: {_settings.orientation},
              onSelectionChanged: (values) =>
                  unawaited(_setOrientation(values.single)),
            ),
          ],
          const SizedBox(height: 22),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.bedtime_outlined),
            title: const Text('睡眠定时'),
            subtitle: Text(
              _sleep.stopAtEnd
                  ? '播完本片/本集后停止'
                  : _sleep.deadline == null
                  ? '关闭'
                  : '${_clock(_sleep.deadline!)} 暂停',
            ),
            trailing: PopupMenuButton<int>(
              onSelected: _chooseSleepTimer,
              itemBuilder: (_) => const [
                PopupMenuItem(value: 0, child: Text('关闭')),
                PopupMenuItem(value: -1, child: Text('播完本片/本集后停止')),
                PopupMenuItem(value: 15, child: Text('15 分钟')),
                PopupMenuItem(value: 30, child: Text('30 分钟')),
                PopupMenuItem(value: 60, child: Text('60 分钟')),
              ],
            ),
          ),
          for (final subtitle in [false, true])
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(
                subtitle ? Icons.subtitles_outlined : Icons.graphic_eq,
              ),
              title: Text(subtitle ? '字幕同步微调' : '音频同步微调'),
              onTap: () {
                _dismissPanel(sheetContext);
                setState(() => _syncSubtitles = subtitle);
              },
            ),
          if (_capabilities.supportsPictureInPicture)
            SwitchListTile(
              title: const Text('离开时自动进入画中画'),
              value: _settings.autoPictureInPicture,
              onChanged: (enabled) =>
                  unawaited(_setPlatformPlayback(autoPip: enabled)),
            ),
          if (Platform.isAndroid || Platform.isIOS)
            SwitchListTile(
              title: const Text('后台继续播放音频'),
              value: _settings.backgroundAudio,
              onChanged: (enabled) =>
                  unawaited(_setPlatformPlayback(background: enabled)),
            ),
          SwitchListTile(
            title: const Text('播放统计信息'),
            value: _showStats,
            onChanged: (enabled) {
              setState(() => _showStats = enabled);
              _settingsChanges.value++;
            },
          ),
          if (_nativeEngine != null) ...[
            ListTile(
              title: Text(
                _loopB != null
                    ? '清除 A-B 循环'
                    : _loopA != null
                    ? '记为 B 点并循环'
                    : '记为 A 点',
              ),
              leading: const Icon(Icons.repeat),
              onTap: _duration > Duration.zero ? _markAbLoop : null,
            ),
            ListTile(
              title: const Text('视频截图'),
              leading: const Icon(Icons.camera_alt_outlined),
              onTap: _captureFrame,
            ),
          ],
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.fast_rewind),
            title: const Text('按钮/双击快退'),
            trailing: DropdownButton<int>(
              value: _settings.seekBackwardSeconds,
              items: [
                for (final seconds in playbackSeekStepSecondsOptions)
                  DropdownMenuItem(value: seconds, child: Text('$seconds 秒')),
              ],
              onChanged: (value) {
                if (value == null) return;
                unawaited(
                  _patchSettings(
                    PlaybackSettingsPatch(seekBackwardSeconds: value),
                  ),
                );
              },
            ),
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.fast_forward),
            title: const Text('按钮/双击快进'),
            trailing: DropdownButton<int>(
              value: _settings.seekForwardSeconds,
              items: [
                for (final seconds in playbackSeekStepSecondsOptions)
                  DropdownMenuItem(value: seconds, child: Text('$seconds 秒')),
              ],
              onChanged: (value) {
                if (value == null) return;
                unawaited(
                  _patchSettings(
                    PlaybackSettingsPatch(seekForwardSeconds: value),
                  ),
                );
              },
            ),
          ),
          ListTile(
            key: const ValueKey('horizontal-swipe-seek-span-setting'),
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.swap_horiz),
            title: const Text('横向滑动跨度'),
            subtitle: const Text('横跨整个屏幕对应的快进或快退时间'),
            trailing: DropdownButton<int>(
              value: _settings.horizontalSwipeSeekSpanSeconds,
              items: const [
                DropdownMenuItem(value: 30, child: Text('30 秒')),
                DropdownMenuItem(value: 60, child: Text('1 分钟')),
                DropdownMenuItem(value: 120, child: Text('2 分钟')),
                DropdownMenuItem(value: 300, child: Text('5 分钟')),
                DropdownMenuItem(value: 600, child: Text('10 分钟')),
              ],
              onChanged: (value) {
                if (value == null) return;
                unawaited(
                  _patchSettings(
                    PlaybackSettingsPatch(
                      horizontalSwipeSeekSpanSeconds: value,
                    ),
                  ),
                );
              },
            ),
          ),
          ListTile(
            key: const ValueKey('seek-preview-mode-setting'),
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.photo_library_outlined),
            title: const Text('滑动预览画面'),
            trailing: DropdownButton<SeekPreviewMode>(
              value: _settings.seekPreviewMode,
              items: const [
                DropdownMenuItem(
                  value: SeekPreviewMode.serverOnly,
                  child: Text('仅服务器缩略图'),
                ),
                DropdownMenuItem(
                  value: SeekPreviewMode.off,
                  child: Text('关闭画面预览'),
                ),
              ],
              onChanged: (value) {
                if (value == null) return;
                unawaited(
                  _patchSettings(PlaybackSettingsPatch(seekPreviewMode: value)),
                );
              },
            ),
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.graphic_eq),
            title: const Text('音频延迟'),
            trailing: DropdownButton<int>(
              value: _settings.audioDelayMilliseconds,
              items: const [
                DropdownMenuItem(value: -1000, child: Text('-1.0 秒')),
                DropdownMenuItem(value: -500, child: Text('-0.5 秒')),
                DropdownMenuItem(value: 0, child: Text('0 秒')),
                DropdownMenuItem(value: 500, child: Text('+0.5 秒')),
                DropdownMenuItem(value: 1000, child: Text('+1.0 秒')),
              ],
              onChanged: (value) {
                if (value != null) unawaited(_changeAudioDelay(value));
              },
            ),
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.subtitles),
            key: const ValueKey('subtitle-delay-setting'),
            title: const Text('字幕延迟'),
            subtitle: Text(
              SubtitlePresentation.fromState(controller.state).explanation,
            ),
            trailing: DropdownButton<int>(
              value: _settings.subtitleDelayMilliseconds,
              items: const [
                DropdownMenuItem(value: -1000, child: Text('-1.0 秒')),
                DropdownMenuItem(value: -500, child: Text('-0.5 秒')),
                DropdownMenuItem(value: 0, child: Text('0 秒')),
                DropdownMenuItem(value: 500, child: Text('+0.5 秒')),
                DropdownMenuItem(value: 1000, child: Text('+1.0 秒')),
              ],
              onChanged: !SubtitlePresentation.fromState(controller.state).delay
                  ? null
                  : (value) {
                      if (value != null) unawaited(_changeSubtitleDelay(value));
                    },
            ),
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.format_size),
            key: const ValueKey('subtitle-size-setting'),
            title: const Text('字幕字号'),
            trailing: DropdownButton<double>(
              value: _settings.subtitleFontSize,
              items: const [
                DropdownMenuItem(value: 32, child: Text('小')),
                DropdownMenuItem(value: 42, child: Text('中')),
                DropdownMenuItem(value: 52, child: Text('大')),
                DropdownMenuItem(value: 64, child: Text('特大')),
              ],
              onChanged:
                  !SubtitlePresentation.fromState(controller.state).textStyle
                  ? null
                  : (value) {
                      if (value == null) return;
                      unawaited(
                        _changeSubtitleStyle(
                          _settings.copyWith(subtitleFontSize: value),
                        ),
                      );
                    },
            ),
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.vertical_align_bottom),
            key: const ValueKey('subtitle-position-setting'),
            title: const Text('字幕位置'),
            trailing: DropdownButton<int>(
              value: _settings.subtitlePosition,
              items: const [
                DropdownMenuItem(value: 75, child: Text('偏上')),
                DropdownMenuItem(value: 88, child: Text('居中')),
                DropdownMenuItem(value: 100, child: Text('底部')),
              ],
              onChanged:
                  !SubtitlePresentation.fromState(controller.state).position
                  ? null
                  : (value) {
                      if (value == null) return;
                      unawaited(
                        _changeSubtitleStyle(
                          _settings.copyWith(subtitlePosition: value),
                        ),
                      );
                    },
            ),
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.palette_outlined),
            title: const Text('字幕颜色'),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final color in const [0xFFFFFFFF, 0xFFFFFF00, 0xFF80CBC4])
                  IconButton(
                    tooltip: switch (color) {
                      0xFFFFFF00 => '黄色',
                      0xFF80CBC4 => '青色',
                      _ => '白色',
                    },
                    onPressed:
                        !SubtitlePresentation.fromState(
                          controller.state,
                        ).textStyle
                        ? null
                        : () => unawaited(
                            _changeSubtitleStyle(
                              _settings.copyWith(subtitleColor: color),
                            ),
                          ),
                    icon: Icon(
                      color == _settings.subtitleColor
                          ? Icons.check_circle
                          : Icons.circle,
                      color: Color(color),
                    ),
                  ),
              ],
            ),
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.format_color_text),
            title: const Text('字幕描边'),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final color in const [0xFF000000, 0xFF404040, 0xFFFFFFFF])
                  IconButton(
                    tooltip: switch (color) {
                      0xFF404040 => '深灰',
                      0xFFFFFFFF => '白色',
                      _ => '黑色',
                    },
                    onPressed:
                        !SubtitlePresentation.fromState(
                          controller.state,
                        ).textStyle
                        ? null
                        : () => unawaited(
                            _changeSubtitleStyle(
                              _settings.copyWith(subtitleOutlineColor: color),
                            ),
                          ),
                    icon: Icon(
                      color == _settings.subtitleOutlineColor
                          ? Icons.check_circle
                          : Icons.circle,
                      color: Color(color),
                      shadows: const [
                        Shadow(color: Colors.white54, blurRadius: 2),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          PlaybackCacheStatusSection(
            settings: _settings.cache,
            state: controller.state,
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final inPictureInPicture = _pipController.isActive;
    final side = inPictureInPicture ? null : _playerSidePanel;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_closeSidePanel case final close?) {
          close();
        } else {
          unawaited(_closePlayer(PlayerExitReason.systemBack));
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Focus(
          autofocus: true,
          onKeyEvent: _handleKeyboard,
          child: Row(
            children: [
              Expanded(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    _videoViewport = constraints.biggest;
                    if (side == null && _viewport.isZoomed) {
                      _viewport.constrain(_videoViewport, _displayedVideoSize);
                    }
                    final gestures = GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      dragStartBehavior: DragStartBehavior.down,
                      onTap: _toggleControls,
                      onDoubleTapDown: _onDoubleTapDown,
                      onDoubleTap: _onDoubleTap,
                      onScaleStart: _controlsLocked || _error != null
                          ? null
                          : _onScaleStart,
                      onScaleUpdate: _controlsLocked || _error != null
                          ? null
                          : _onScaleUpdate,
                      onScaleEnd: _controlsLocked || _error != null
                          ? null
                          : _onScaleEnd,
                      onLongPressStart: _controlsLocked
                          ? null
                          : (details) {
                              if (PlayerGestureArbiter.accepts(
                                details.localPosition,
                                _videoViewport,
                              )) {
                                _setHeldRate(2);
                              }
                            },
                      onLongPressMoveUpdate: _controlsLocked
                          ? null
                          : (details) {
                              if (_heldRate == null) return;
                              final dx = details.offsetFromOrigin.dx;
                              _setHeldRate(
                                dx < -38
                                    ? 1.5
                                    : dx > 38
                                    ? 3
                                    : 2,
                              );
                            },
                      onLongPressEnd: (_) => _releaseHeldRate(),
                      onLongPressCancel: _releaseHeldRate,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          Center(
                            key: const ValueKey('player-video'),
                            child: ClipRect(
                              child: Transform.translate(
                                offset: side == null
                                    ? _viewport.offset
                                    : Offset.zero,
                                child: Transform.scale(
                                  scale: side == null ? _viewport.scale : 1,
                                  child: _playbackBackend.buildVideo(
                                    side == null ? _videoFit : BoxFit.contain,
                                  ),
                                ),
                              ),
                            ),
                          ),
                          if (!inPictureInPicture) ...[
                            if (_buffering && _error == null) _buildBuffering(),
                            if (_error != null) _buildError(),
                            IgnorePointer(
                              ignoring: !_controlsVisible || _error != null,
                              child: AnimatedOpacity(
                                opacity: _controlsVisible && _error == null
                                    ? 1
                                    : 0,
                                duration: const Duration(milliseconds: 180),
                                child: _buildControls(),
                              ),
                            ),
                            if (_horizontalScrubSession != null &&
                                _trickplayPreviewEnabled)
                              Positioned(
                                left: 0,
                                right: 0,
                                bottom: 0,
                                child: _buildHorizontalSeekOverlay(),
                              ),
                            if (_verticalDragValue != null)
                              _buildVerticalGestureOverlay(),
                            if (_viewport.isZoomed &&
                                _controlsVisible &&
                                !_controlsLocked &&
                                _error == null &&
                                side == null &&
                                !_videoViewport.isEmpty)
                              _buildZoomMap(),
                            if (_showStats &&
                                _playbackController?.state != null)
                              Positioned(
                                left: 12,
                                top: 64,
                                child: PlayerStatsOverlay(
                                  state: _playbackController!.state,
                                  engine: _nativeEngine,
                                  partLabel: _multipart == null
                                      ? null
                                      : _multipart!.single
                                      ? '单文件'
                                      : 'Part ${_multipart!.index + 1}/${_multipart!.queue.length}',
                                ),
                              ),
                            if (_heldRate case final rate?)
                              Positioned(
                                top: 48,
                                left: 0,
                                right: 0,
                                child: IgnorePointer(
                                  child: Center(
                                    child: Chip(
                                      label: Text(
                                        '${rate.toStringAsFixed(1)}×',
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            if (_tapSeekTotal != 0)
                              Align(
                                alignment: Alignment(
                                  _tapSeekTotal < 0 ? -.62 : .62,
                                  0,
                                ),
                                child: IgnorePointer(
                                  child: TweenAnimationBuilder<double>(
                                    key: ValueKey(_tapSeekTotal),
                                    duration: const Duration(milliseconds: 550),
                                    tween: Tween(begin: 1, end: 0),
                                    builder: (_, value, child) =>
                                        Opacity(opacity: value, child: child),
                                    child: Chip(
                                      avatar: Icon(
                                        _tapSeekTotal < 0
                                            ? Icons.fast_rewind
                                            : Icons.fast_forward,
                                      ),
                                      label: Text(
                                        '${_tapSeekTotal > 0 ? '+' : ''}$_tapSeekTotal 秒',
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            if (!_controlsLocked && _error == null)
                              Positioned.fill(child: _buildBottomOverlay()),
                            if (_syncSubtitles != null) _buildSyncStepper(),
                            if (_playbackController
                                        ?.state
                                        .subtitleSelectionStatus ==
                                    SubtitleSelectionStatus.failed &&
                                !_controlsLocked)
                              Positioned(
                                top: 56,
                                left: 16,
                                right: 16,
                                child: _buildSubtitleRecovery(),
                              ),
                          ],
                        ],
                      ),
                    );
                    return Listener(
                      onPointerDown: (event) {
                        _recordViewerActivity();
                        _touchOrigin = event.localPosition;
                      },
                      onPointerUp: (_) => _touchOrigin = null,
                      onPointerCancel: (_) {
                        _touchOrigin = null;
                        if (_dragMode == PlayerDragMode.changeVideo) {
                          _dragMode = PlayerDragMode.blocked;
                        }
                      },
                      child: gestures,
                    );
                  },
                ),
              ),
              if (side != null)
                SizedBox(
                  width: (MediaQuery.sizeOf(context).width * .75).clamp(
                    250.0,
                    360.0,
                  ),
                  child: Material(
                    color: const Color(0xE6202427),
                    elevation: 6,
                    child: SafeArea(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          IconButton(
                            tooltip: '关闭面板',
                            onPressed: _closeSidePanel,
                            icon: const Icon(Icons.close),
                          ),
                          Expanded(child: side),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSubtitleRecovery() {
    final controller = _playbackController!;
    return SafeArea(
      child: Material(
        color: const Color(0xDD242424),
        borderRadius: BorderRadius.circular(10),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            children: [
              Text(
                controller.state.subtitleSelectionError ?? '字幕加载失败',
                key: const ValueKey('subtitle-recovery-message'),
              ),
              TextButton(
                onPressed: () => _showPlaybackOptions(initialTab: 2),
                child: const Text('切换字幕'),
              ),
              TextButton(
                onPressed: () => unawaited(_selectSubtitleStream(null)),
                child: const Text('关闭字幕'),
              ),
              TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => DiagnosticLogScreen(
                      playbackTraceId: controller.trace?.id,
                    ),
                  ),
                ),
                child: const Text('本次日志'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHorizontalSeekOverlay() {
    final session = _horizontalScrubSession;
    final playback = _playbackController?.state;
    final target = session?.targetPosition ?? _position;
    final chapter = _partChapters
        .where((chapter) => chapter.position <= target)
        .lastOrNull;
    return TrickplaySeekPreviewOverlay(
      api: widget.api,
      item: _trickplayItem ?? _currentItem,
      plan: _plan,
      playerItemGeneration:
          '${_itemSession.id.value}:$_trickplayResourceGeneration',
      startPosition: session?.startPosition ?? playback?.position ?? target,
      targetPosition: target,
      chapterName: chapter?.name,
      duration: _duration,
      buffer: _buffer,
      cacheRuntimeMode: playback?.cacheRuntimeMode,
      cacheSnapshot: playback?.cacheSnapshot,
      previewDisabled: _settings.seekPreviewMode == SeekPreviewMode.off,
    );
  }

  Widget _buildVerticalGestureOverlay() {
    final value = _verticalDragValue ?? 0;
    return IgnorePointer(
      child: Align(
        alignment: _verticalDragIsBrightness
            ? Alignment.centerLeft
            : Alignment.centerRight,
        child: Container(
          width: 72,
          margin: const EdgeInsets.symmetric(horizontal: 28),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
          decoration: BoxDecoration(
            color: const Color(0xCC111315),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                _verticalDragIsBrightness
                    ? Icons.brightness_6
                    : Icons.volume_up,
                color: Colors.white,
              ),
              const SizedBox(height: 10),
              SizedBox(
                height: 120,
                child: RotatedBox(
                  quarterTurns: 3,
                  child: LinearProgressIndicator(
                    value: value.clamp(0.0, 1.0),
                    color: value > 1 ? const Color(0xFFFFB74D) : null,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '${(value * 100).round()}%',
                style: const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildNextEpisodeCountdown() {
    final upcoming = _upcomingItem;
    return Container(
      width: 320,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xE6171A1C),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFF3A4447)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            _nextCountdown == 0 ? '播完后播放下一项' : '$_nextCountdown 秒后播放下一集',
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
          if (upcoming != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Row(
                children: [
                  SizedBox(
                    width: 56,
                    height: 38,
                    child: EmbyImage(
                      request: widget.api.imageRequest(upcoming, maxWidth: 240),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      [
                        upcoming.subtitle,
                        upcoming.name,
                      ].where((label) => label.isNotEmpty).join(' · '),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          const SizedBox(height: 10),
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            spacing: 8,
            runSpacing: 4,
            children: [
              TextButton(onPressed: _cancelAutoNext, child: const Text('取消')),
              FilledButton(
                onPressed: () {
                  _nextCountdownTimer?.cancel();
                  setState(() => _nextCountdown = null);
                  unawaited(_playNext());
                },
                child: const Text('立即播放'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildBottomOverlay() {
    final prompts = [
      if (_showSkipIntro)
        FilledButton.icon(
          onPressed: _skipIntro,
          icon: const Icon(Icons.skip_next),
          label: const Text('跳过片头'),
        ),
      if (_canSkipCredits)
        OutlinedButton(
          style: OutlinedButton.styleFrom(backgroundColor: Colors.black87),
          onPressed: () {
            final end = _chapterMarker('creditsend')?.position;
            if (end != null) {
              unawaited(_seekAbsolute(end, source: SeekSource.controls));
            }
          },
          child: const Text('跳过片尾'),
        ),
      if (_nextCountdown != null) _buildNextEpisodeCountdown(),
    ];
    return SafeArea(
      minimum: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.end,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (prompts.isNotEmpty)
            Flexible(
              child: Align(
                alignment: Alignment.bottomRight,
                heightFactor: 1,
                child: SingleChildScrollView(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Column(
                    key: const ValueKey('player-timeline-prompts'),
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.end,
                    spacing: 8,
                    children: prompts,
                  ),
                ),
              ),
            ),
          if (_controlsVisible && _horizontalScrubSession == null)
            _buildBottomControls(),
        ],
      ),
    );
  }

  Widget _buildError() {
    return ColoredBox(
      color: Colors.black87,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.error_outline,
                size: 42,
                color: Color(0xFFFFA49C),
              ),
              const SizedBox(height: 14),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white),
              ),
              const SizedBox(height: 8),
              const Text(
                '详细信息已写入诊断日志',
                style: TextStyle(color: Color(0xFFADB5B7)),
              ),
              const SizedBox(height: 18),
              FilledButton.icon(
                onPressed: _retryCurrentItem,
                icon: const Icon(Icons.refresh),
                label: const Text('重试'),
              ),
              if ((_plan?.availableMediaSources.length ?? 0) > 1)
                for (final source in _plan!.availableMediaSources.where(
                  (source) => source.id != _plan!.mediaSourceId,
                ))
                  TextButton(
                    onPressed: () => _retryCurrentItem(sourceId: source.id),
                    child: Text(
                      '切换媒体版本 ${_plan!.availableMediaSources.indexOf(source) + 1}',
                    ),
                  ),
              TextButton.icon(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => DiagnosticLogScreen(
                      playbackTraceId: _playbackController?.trace?.id,
                    ),
                  ),
                ),
                icon: const Icon(Icons.description_outlined),
                label: const Text('查看本次诊断日志'),
              ),
              TextButton.icon(
                key: const ValueKey('player-error-back'),
                onPressed: () =>
                    unawaited(_closePlayer(PlayerExitReason.playbackError)),
                icon: const Icon(Icons.arrow_back),
                label: const Text('返回'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBuffering() {
    final artwork =
        widget.api.imageRequest(
          _logicalItem,
          type: 'Backdrop',
          maxWidth: 900,
        ) ??
        widget.api.imageRequest(_logicalItem, maxWidth: 480);
    return Stack(
      fit: StackFit.expand,
      children: [
        if (_lastReadyPosition == null && artwork != null)
          ImageFiltered(
            imageFilter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
            child: EmbyImage(request: artwork),
          ),
        if (_lastReadyPosition == null) const ColoredBox(color: Colors.black54),
        Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              if (_playbackStatus != null) ...[
                const SizedBox(height: 16),
                Text(
                  _playbackStatus!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildZoomMap() {
    const width = 86.0;
    final video = _displayedVideoSize;
    final height = (width / video.aspectRatio).clamp(36.0, 86.0);
    final visible = _viewport.visibleBounds(_videoViewport, video);
    return Positioned(
      top: 64,
      right: 14,
      child: IgnorePointer(
        child: Semantics(
          label: '缩放视野 ${_viewport.scale.toStringAsFixed(1)}×',
          child: Container(
            width: width,
            height: height,
            decoration: BoxDecoration(
              color: Colors.black54,
              border: Border.all(color: Colors.white30),
              borderRadius: BorderRadius.circular(5),
            ),
            clipBehavior: Clip.antiAlias,
            child: Stack(
              children: [
                Positioned.fill(
                  left: visible.left * (width - 2),
                  top: visible.top * (height - 2),
                  right: (1 - visible.right) * (width - 2),
                  bottom: (1 - visible.bottom) * (height - 2),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: Colors.white24,
                      border: Border.all(color: Colors.white70),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildControls() {
    final theme = TooltipTheme.of(context);
    final manual = theme.copyWith(triggerMode: TooltipTriggerMode.manual);
    final parts = _multipart;
    final compactHeader =
        _videoViewport.width < 560 ||
        MediaQuery.textScalerOf(context).scale(14) >= 21;
    Widget headerAction(String label, IconData icon, VoidCallback onPressed) =>
        compactHeader
        ? IconButton(tooltip: label, onPressed: onPressed, icon: Icon(icon))
        : TextButton(
            onPressed: onPressed,
            child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
          );
    if (_controlsLocked) {
      return ColoredBox(
        color: Colors.transparent,
        child: SafeArea(
          child: Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.only(left: 18),
              child: IconButton.filledTonal(
                tooltip: '解锁控制',
                onPressed: () {
                  setState(() => _controlsLocked = false);
                  _restartControlsTimer();
                },
                icon: const Icon(Icons.lock),
              ),
            ),
          ),
        ),
      );
    }
    return ColoredBox(
      color: const Color(0x55000000),
      child: SafeArea(
        child: Stack(
          children: [
            Positioned(
              top: 4,
              left: 6,
              right: 12,
              child: Row(
                children: [
                  IconButton(
                    key: const ValueKey('player-back'),
                    tooltip: '返回',
                    onPressed: () =>
                        unawaited(_closePlayer(PlayerExitReason.userBack)),
                    icon: const Icon(Icons.arrow_back),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _logicalItem.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (_queue is FolderPlaybackQueue &&
                      (_multipart == null || _videoViewport.width >= 400))
                    headerAction('视频列表', Icons.playlist_play, _showOuterQueue),
                  if (_multipart case final parts?)
                    headerAction(
                      parts.single
                          ? '单文件'
                          : 'Part ${parts.index + 1}/${parts.queue.length}',
                      Icons.segment,
                      _showMultipartOptions,
                    ),
                  if (_plan != null)
                    headerAction(
                      _plan!.isSourceDirect
                          ? '源站直连'
                          : switch (_plan!.method) {
                              PlayMethod.directPlay => '直接播放',
                              PlayMethod.directStream => '直接串流',
                              PlayMethod.transcode => '转码',
                            },
                      Icons.info_outline,
                      _showRouteDetails,
                    ),
                  const SizedBox(width: 8),
                  if (_capabilities.supportsPictureInPicture)
                    IconButton(
                      tooltip: '画中画',
                      onPressed: _enterPictureInPicture,
                      icon: const Icon(Icons.picture_in_picture_alt),
                    ),
                  TooltipTheme(
                    data: manual,
                    child: GestureDetector(
                      onLongPress: _showHudMenu,
                      child: IconButton(
                        key: const ValueKey('player-options'),
                        tooltip: '播放设置',
                        onPressed: _showPlaybackOptions,
                        icon: const Icon(Icons.tune),
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '锁定控制',
                    onPressed: () {
                      setState(() {
                        _controlsLocked = true;
                        _controlsVisible = true;
                      });
                      _restartControlsTimer();
                    },
                    icon: const Icon(Icons.lock_open),
                  ),
                ],
              ),
            ),
            Center(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: _multipart != null
                        ? '上一段'
                        : _queue is FolderPlaybackQueue
                        ? '上一个视频'
                        : '上一集',
                    iconSize: 28,
                    onPressed: parts != null
                        ? (parts.index > 0
                              ? () => _switchPart(parts.index - 1)
                              : null)
                        : (_queue.previous(_logicalItem) == null
                              ? null
                              : _playPrevious),
                    icon: const Icon(Icons.skip_previous),
                  ),
                  const SizedBox(width: 8),
                  IconButton(
                    tooltip: '后退 ${_settings.seekBackwardSeconds} 秒',
                    iconSize: 34,
                    onPressed: () => _seekRelative(
                      Duration(seconds: -_settings.seekBackwardSeconds),
                    ),
                    icon: const Icon(Icons.fast_rewind),
                  ),
                  const SizedBox(width: 22),
                  IconButton.filled(
                    key: const ValueKey('player-play-pause'),
                    tooltip: _playing ? '暂停' : '播放',
                    iconSize: 40,
                    onPressed: _togglePlay,
                    icon: Icon(
                      _playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                    ),
                  ),
                  const SizedBox(width: 22),
                  IconButton(
                    tooltip: '前进 ${_settings.seekForwardSeconds} 秒',
                    iconSize: 34,
                    onPressed: () => _seekRelative(
                      Duration(seconds: _settings.seekForwardSeconds),
                    ),
                    icon: const Icon(Icons.fast_forward),
                  ),
                  const SizedBox(width: 8),
                  IconButton(
                    tooltip: _multipart != null
                        ? '下一段'
                        : _queue is FolderPlaybackQueue
                        ? '下一个视频'
                        : '下一集',
                    iconSize: 28,
                    onPressed: parts != null
                        ? (parts.hasNext
                              ? () => _switchPart(parts.index + 1)
                              : null)
                        : (_queue.canPotentiallyAdvance(_logicalItem)
                              ? _playNext
                              : null),
                    icon: const Icon(Icons.skip_next),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBottomControls() {
    final playback = _playbackController?.state;
    final maxMs = _duration.inMilliseconds.toDouble().clamp(
      1.0,
      double.infinity,
    );
    final positionMs = _position.inMilliseconds.toDouble().clamp(0.0, maxMs);
    final bufferMs = _buffer.inMilliseconds.toDouble().clamp(positionMs, maxMs);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        PlaybackTimeline(
          key: const ValueKey('player-timeline'),
          duration: _duration,
          max: maxMs,
          value: positionMs,
          secondaryTrackValue: bufferMs,
          cacheRuntimeMode: playback?.cacheRuntimeMode,
          cacheSnapshot: playback?.cacheSnapshot,
          onChangeStart: _duration <= Duration.zero
              ? null
              : (_) {
                  _controlsTimer?.cancel();
                  _invalidateUiSeek();
                  setState(() => _seeking = true);
                },
          onChanged: _duration <= Duration.zero
              ? null
              : (value) {
                  setState(
                    () => _position = Duration(milliseconds: value.round()),
                  );
                },
          onChangeEnd: _duration <= Duration.zero
              ? null
              : (value) async {
                  final target = Duration(milliseconds: value.round());
                  if (mounted) {
                    setState(() => _seeking = false);
                  }
                  await _seekAbsolute(target, source: SeekSource.progressBar);
                },
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: Row(
            children: [
              Text(_formatDuration(_position)),
              const Spacer(),
              Text(
                _duration <= Duration.zero
                    ? '时长未知'
                    : _formatDuration(_duration),
              ),
            ],
          ),
        ),
      ],
    );
  }

  // Keep the former shortcuts available on demand, not on the video surface.
  Future<void> _showHudMenu() async {
    if (_playerPanelOpen || _controlsLocked || _error != null) return;
    _controlsTimer?.cancel();
    final session = _itemSession.id;
    PopupMenuItem<VoidCallback> entry(
      String label,
      VoidCallback action, {
      Key? key,
    }) => PopupMenuItem<VoidCallback>(
      key: key,
      value: action,
      child: Text(label),
    );
    final action = await showMenu<VoidCallback>(
      context: context,
      position: RelativeRect.fromLTRB(
        MediaQuery.sizeOf(context).width - 48,
        48,
        12,
        0,
      ),
      items: [
        if (_queue is FolderPlaybackQueue)
          entry('视频列表', _showOuterQueue)
        else if (_queue.items.length > 1 || _queue.hasDeferredItems)
          entry('选集', _showOuterQueue),
        entry(
          '播放速度 ${_playerRateLabel(_sessionPlaybackRate)}',
          () => _showQuickSetting(_QuickPlayerSetting.rate),
          key: const ValueKey('player-quick-rate'),
        ),
        entry(
          '画面比例',
          () => _showQuickSetting(_QuickPlayerSetting.fit),
          key: const ValueKey('player-quick-fit'),
        ),
        if (_supportsOrientation)
          entry(
            '屏幕方向',
            () => _showQuickSetting(_QuickPlayerSetting.orientation),
          ),
        if (_viewport.isZoomed)
          entry('还原 1.0×', () => setState(_viewport.reset)),
      ],
    );
    if (!mounted || _itemSession.id != session || _playbackResourcesReleased) {
      return;
    }
    if (_error == null && !_switchingItem) action?.call();
    _restartControlsTimer();
  }

  void _showRouteDetails() {
    final plan = _plan;
    if (plan == null) return;
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('播放链路'),
        content: Text(
          [
            if (plan.container != null) '容器 ${plan.container}',
            if (plan.bitrate != null)
              '码率 ${(plan.bitrate! / 1000000).toStringAsFixed(1)} Mbps',
            if (plan.transcodingReasons.isNotEmpty)
              '转码原因 ${plan.transcodingReasons.where((value) => RegExp(r'^[A-Za-z][A-Za-z0-9_]{0,64}$').hasMatch(value)).join('、')}',
            if (plan.isSourceDirect) '源站直连',
          ].join('\n'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  String _formatDuration(Duration duration) {
    final hours = duration.inHours;
    final minutes = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
    return hours > 0 ? '$hours:$minutes:$seconds' : '$minutes:$seconds';
  }
}
