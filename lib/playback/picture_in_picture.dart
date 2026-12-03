import 'dart:async';

import 'package:flutter/services.dart';

import '../platform/platform_capabilities.dart';

class PictureInPictureController {
  PictureInPictureController({
    required this.onToggle,
    required this.onClose,
    this.onSeek,
    this.onAutoEnter,
    this.onModeChanged,
    PlatformCapabilities? capabilities,
  }) : _capabilities = capabilities ?? PlatformCapabilities.current();

  static const _channel = MethodChannel('emby_my_client/picture_in_picture');

  final Future<void> Function() onToggle;
  final void Function() onClose;
  final void Function(bool forward)? onSeek;
  final VoidCallback? onAutoEnter;
  final void Function(bool active)? onModeChanged;
  final PlatformCapabilities _capabilities;

  bool isActive = false;
  bool isEntering = false;
  Timer? _entryTimeout;

  Future<void> configure({
    double? aspect,
    required bool automatic,
    required bool backgroundAudio,
    bool ending = false,
  }) async {
    if (!_capabilities.supportsPictureInPicture) return;
    try {
      await _channel.invokeMethod<void>('configurePlayback', {
        'aspect': ?aspect,
        'automatic': automatic,
        'backgroundAudio': backgroundAudio,
        'ending': ending,
      });
    } on MissingPluginException {
      // The host can play without system-level playback actions.
    } on PlatformException {
      // Platform denial leaves the original player available.
    }
  }

  Future<void> initialize() async {
    if (!_capabilities.supportsPictureInPicture) return;
    _channel.setMethodCallHandler(_handleMethodCall);
  }

  Future<bool> get isSupported async {
    if (!_capabilities.supportsPictureInPicture) return false;
    try {
      return await _channel.invokeMethod<bool>('isSupported') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<bool> enter({required bool isPlaying}) async {
    if (isActive || isEntering) return true;
    isEntering = true;
    var accepted = false;
    try {
      if (!await isSupported || !isEntering) return isActive;
      await updatePlaying(isPlaying);
      if (!isEntering) return isActive;
      try {
        accepted = await _channel.invokeMethod<bool>('enter') ?? false;
        if (accepted && isEntering) {
          _entryTimeout = Timer(const Duration(seconds: 1), _finishEntry);
        }
        return accepted;
      } on MissingPluginException {
        return false;
      } on PlatformException {
        return false;
      }
    } finally {
      if (!accepted) _finishEntry();
    }
  }

  void _finishEntry() {
    _entryTimeout?.cancel();
    _entryTimeout = null;
    isEntering = false;
  }

  Future<bool> confirmActive() async {
    if (isActive) return true;
    if (!_capabilities.supportsPictureInPicture) return false;
    try {
      final active = await _channel
          .invokeMethod<bool>('isActive')
          .timeout(const Duration(milliseconds: 450));
      if (active == true) _setMode(true);
    } on MissingPluginException {
      return isActive;
    } on PlatformException {
      return isActive;
    } on TimeoutException {
      return isActive;
    }
    return isActive;
  }

  void _setMode(bool active) {
    _finishEntry();
    if (isActive == active) return;
    isActive = active;
    onModeChanged?.call(active);
  }

  Future<void> updatePlaying(bool isPlaying) async {
    if (!_capabilities.supportsPictureInPicture) return;
    try {
      await _channel.invokeMethod<void>('updatePlaying', isPlaying);
    } on MissingPluginException {
      // iOS has no native channel in the Core milestone.
    } on PlatformException {
      // A missing or unavailable native implementation is a safe no-op.
    }
  }

  Future<void> _handleMethodCall(MethodCall call) async {
    switch (call.method) {
      case 'pipAction':
        if (call.arguments == 'toggle') {
          await onToggle();
        } else if (call.arguments == 'close') {
          onClose();
        } else if (call.arguments == 'back' || call.arguments == 'forward') {
          onSeek?.call(call.arguments == 'forward');
        }
      case 'pipAutoEntering':
        onAutoEnter?.call();
      case 'pipModeChanged':
        _setMode(call.arguments == true);
    }
  }

  void dispose() {
    _finishEntry();
    if (_capabilities.supportsPictureInPicture) {
      _channel.setMethodCallHandler(null);
    }
  }
}
