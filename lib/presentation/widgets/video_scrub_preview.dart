import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

/// Drives a silent, temporary video surface while the main player keeps its
/// audio clock running. The main engine seeks normally when scrubbing ends.
class VideoScrubPreviewController extends ChangeNotifier {
  static const _nativePreviewChannel = MethodChannel('yureru/scrub_preview');
  VideoScrubPreviewController({bool forceAndroidFramePreview = false})
    : _forceAndroidFramePreview = forceAndroidFramePreview;

  final bool _forceAndroidFramePreview;
  VideoPlayerController? _player;
  Timer? _seekTimer;
  Timer? _hideTimer;
  Future<void>? _preparing;
  String? _source;
  Duration _position = Duration.zero;
  Duration? _nativePendingPosition;
  Duration? _pendingPosition;
  int _generation = 0;
  bool _active = false;
  bool _seeking = false;
  int _seekRequestGeneration = 0;
  bool _frameReady = false;
  bool _nativePrepared = false;
  bool _hideAfterLatestNativeFrame = false;
  Uint8List? _nativeFrame;
  Duration? _nativeFramePosition;
  Duration? _nativePreparedAt;

  VideoPlayerController? get player => _player;
  bool get active => _active;
  bool get _usesAndroidFramePreview =>
      !kIsWeb && (_forceAndroidFramePreview || Platform.isAndroid);
  bool get _usesNativeFramePreview =>
      !kIsWeb && (Platform.isMacOS || _usesAndroidFramePreview);
  bool get frameReady =>
      _usesNativeFramePreview ? _nativeFrame != null : _frameReady;
  Uint8List? get nativeFrame => _nativeFrame;

  bool get _isSupported =>
      !kIsWeb &&
      (Platform.isMacOS || Platform.isIOS || _usesAndroidFramePreview);

  Future<void> prepare(String source, {Duration? position}) async {
    if (!_isSupported || source.startsWith('http')) return;
    if (_usesNativeFramePreview) {
      final warmPosition = position ?? Duration.zero;
      if (_source == source &&
          _nativePrepared &&
          (_nativePreparedAt == null ||
              (_nativePreparedAt! - warmPosition).abs() <=
                  const Duration(seconds: 1))) {
        return;
      }
      if (_source == source && _preparing != null) {
        await _preparing;
        if (_nativePreparedAt != null &&
            (_nativePreparedAt! - warmPosition).abs() <=
                const Duration(seconds: 1)) {
          return;
        }
      }
      if (_source != null && _source != source) {
        _generation++;
        _nativeFrame = null;
        _nativeFramePosition = null;
        _nativePrepared = false;
      }
      _source = source;
      final generation = ++_generation;
      final preparing = _warmNativeSource(source, warmPosition, generation);
      _preparing = preparing;
      await preparing;
      if (identical(_preparing, preparing)) _preparing = null;
      return;
    }
    if (_source == source && _player?.value.isInitialized == true) return;
    if (_source == source && _preparing != null) {
      await _preparing;
      return;
    }
    if (_source != null && _source != source) {
      _generation++;
      _nativeFrame = null;
      _nativeFramePosition = null;
      _nativePrepared = false;
      final previous = _player;
      _player = null;
      if (previous != null) unawaited(previous.dispose());
    }
    _source = source;
    final generation = ++_generation;
    final player = VideoPlayerController.file(
      File(source),
      videoPlayerOptions: VideoPlayerOptions(mixWithOthers: true),
    );
    _player = player;
    final preparing = _initializePlayer(player, generation);
    _preparing = preparing;
    await preparing;
    if (identical(_preparing, preparing)) _preparing = null;
  }

  Future<void> _warmNativeSource(
    String source,
    Duration position,
    int generation,
  ) async {
    try {
      final response = await _nativePreviewChannel.invokeMethod<Object?>(
        'frameAt',
        {'path': source, 'positionMs': position.inMilliseconds},
      );
      if (_generation == generation &&
          _source == source &&
          response is Map &&
          response['image'] is Uint8List) {
        final framePositionMs =
            (response['positionMs'] as num?)?.toInt() ??
            position.inMilliseconds;
        final framePosition = Duration(milliseconds: framePositionMs);
        _nativePrepared = true;
        _nativePreparedAt = framePosition;
        _nativeFrame = response['image'] as Uint8List;
        _nativeFramePosition = framePosition;
        notifyListeners();
      }
    } catch (_) {
      // Dragging can still try to decode frames if prewarming fails.
    }
  }

  Future<void> _initializePlayer(
    VideoPlayerController player,
    int generation,
  ) async {
    try {
      await player.initialize();
      if (!_isCurrent(generation, player)) return;
      await player.setVolume(0);
      await player.pause();
      if (!_isCurrent(generation, player)) return;
      notifyListeners();
    } catch (_) {
      if (_isCurrent(generation, player)) {
        _active = false;
        _player = null;
        unawaited(player.dispose());
        notifyListeners();
      }
    }
  }

  Future<void> begin(String source, Duration position) async {
    if (!_isSupported || source.startsWith('http')) return;
    _hideTimer?.cancel();
    _active = true;
    _position = position;
    _frameReady = false;
    if (_usesNativeFramePreview &&
        _nativeFramePosition != null &&
        (_nativeFramePosition! - position).abs() > const Duration(seconds: 1)) {
      _nativeFrame = null;
      _nativeFramePosition = null;
    }
    notifyListeners();
    if (_usesAndroidFramePreview && _usesNativeFramePreview) {
      // Don't decode a separate frame at the playback position before the
      // first drag target. That extraction used to block the Android decoder
      // queue, so the visible preview could lag a fast thumb movement by a
      // full frame-decode cycle.
      if (_source != source) {
        _generation++;
        _nativeFrame = null;
        _nativeFramePosition = null;
        _nativePrepared = false;
        _source = source;
      }
      // Wait for the slider's first changed value. Decoding the starting point
      // here makes Android spend its only retriever worker on a frame the user
      // is already dragging away from.
      return;
    }
    await prepare(source, position: position);
    if (_source == source && _usesNativeFramePreview) {
      _scheduleSeek(_position, immediate: true);
    } else if (_source == source && _player?.value.isInitialized == true) {
      _scheduleSeek(_position, immediate: true);
    }
  }

  void update(Duration position) {
    if (!_active) return;
    _position = position;
    _scheduleSeek(position);
  }

  void finish() {
    if (!_active) return;
    if (_usesAndroidFramePreview && _usesNativeFramePreview) {
      _hideTimer?.cancel();
      _hideAfterLatestNativeFrame = true;
      _scheduleSeek(_position, immediate: true);
      return;
    }
    _scheduleSeek(_position, immediate: true);
    _hideTimer?.cancel();
    // The real player has already received the committed seek before finish
    // is called. Keep the preview only as a short handoff while its first
    // decoded frame becomes visible; a long hold makes the seek look delayed.
    _hideTimer = Timer(const Duration(milliseconds: 180), () {
      _active = false;
      notifyListeners();
    });
  }

  bool _isCurrent(int generation, VideoPlayerController player) =>
      generation == _generation && identical(_player, player);

  void _scheduleSeek(Duration position, {bool immediate = false}) {
    _seekRequestGeneration++;
    if (_usesNativeFramePreview) {
      _position = position;
      _nativePendingPosition = position;
      if (!immediate && (_seekTimer?.isActive ?? false)) return;
      _seekTimer?.cancel();
      _seekTimer = Timer(
        immediate
            ? Duration.zero
            : Duration(milliseconds: _usesAndroidFramePreview ? 45 : 150),
        () {
          _seekTimer = null;
          final target = _nativePendingPosition;
          _nativePendingPosition = null;
          if (target != null) unawaited(_requestNativeFrame(target));
        },
      );
      return;
    }
    _pendingPosition = position;
    _seekTimer?.cancel();
    _seekTimer = Timer(
      immediate
          ? Duration.zero
          : Duration(milliseconds: Platform.isAndroid ? 50 : 110),
      _drainSeeks,
    );
  }

  Future<void> _requestNativeFrame(Duration position) async {
    if (_seeking) {
      _nativePendingPosition = position;
      return;
    }
    final source = _source;
    if (!_active || source == null) return;
    _seeking = true;
    final requestGeneration = _seekRequestGeneration;
    try {
      final response = await _nativePreviewChannel.invokeMethod<Object?>(
        'frameAt',
        {'path': source, 'positionMs': position.inMilliseconds},
      );
      if (!_active ||
          source != _source ||
          requestGeneration != _seekRequestGeneration ||
          response is! Map) {
        return;
      }
      final frame = response['image'];
      final framePositionMs = (response['positionMs'] as num?)?.toInt();
      if (frame is! Uint8List || framePositionMs == null) return;
      _nativeFrame = frame;
      _nativeFramePosition = Duration(milliseconds: framePositionMs);
      notifyListeners();
    } catch (_) {
      // Keep the last frame visible if one target cannot be decoded.
    } finally {
      _seeking = false;
      final pending = _nativePendingPosition;
      _nativePendingPosition = null;
      if (_active &&
          pending != null &&
          (pending != position ||
              requestGeneration != _seekRequestGeneration)) {
        unawaited(_requestNativeFrame(pending));
      } else if (_active && _hideAfterLatestNativeFrame) {
        _hideAfterLatestNativeFrame = false;
        _hideTimer?.cancel();
        _hideTimer = Timer(const Duration(milliseconds: 180), () {
          _active = false;
          notifyListeners();
        });
      }
    }
  }

  Future<void> _drainSeeks() async {
    if (_seeking) return;
    final player = _player;
    final position = _pendingPosition;
    if (player == null || !player.value.isInitialized || position == null) {
      return;
    }
    _pendingPosition = null;
    _seeking = true;
    final requestGeneration = _seekRequestGeneration;
    try {
      await player.seekTo(position);
      if (identical(_player, player) &&
          requestGeneration == _seekRequestGeneration) {
        // Never flash an old Android decoder result after the finger has
        // already moved to a newer position. The queued seek will publish
        // the latest frame as soon as this decoder operation completes.
        if (_active) _frameReady = true;
        notifyListeners();
      }
    } catch (_) {
      // A failed preview must not interrupt the real audio/video playback.
    } finally {
      _seeking = false;
      if (_pendingPosition != null) unawaited(_drainSeeks());
    }
  }

  @override
  void dispose() {
    _generation++;
    _seekTimer?.cancel();
    _hideTimer?.cancel();
    final player = _player;
    _player = null;
    if (player != null) unawaited(player.dispose());
    super.dispose();
  }
}

class VideoScrubPreviewSurface extends StatelessWidget {
  const VideoScrubPreviewSurface({super.key, required this.preview});

  final VideoScrubPreviewController preview;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: preview,
    builder: (context, _) {
      final player = preview.player;
      if (!preview.active ||
          !preview.frameReady ||
          (preview._usesNativeFramePreview
              ? preview.nativeFrame == null
              : player == null || !player.value.isInitialized)) {
        return const SizedBox.shrink();
      }
      if (preview._usesNativeFramePreview) {
        return Positioned.fill(
          child: IgnorePointer(
            child: Image.memory(
              preview.nativeFrame!,
              width: double.infinity,
              height: double.infinity,
              fit: BoxFit.contain,
              gaplessPlayback: true,
              filterQuality: FilterQuality.low,
            ),
          ),
        );
      }
      if (player == null) return const SizedBox.shrink();
      final ratio = player.value.aspectRatio;
      return Positioned.fill(
        child: IgnorePointer(
          child: Center(
            child: AspectRatio(
              aspectRatio: ratio.isFinite && ratio > 0 ? ratio : 16 / 9,
              child: VideoPlayer(player),
            ),
          ),
        ),
      );
    },
  );
}
