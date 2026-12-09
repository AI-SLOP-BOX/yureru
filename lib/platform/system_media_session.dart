import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_media_session/flutter_media_session.dart';

import '../domain/models.dart';
import '../playback/playback_engine.dart';

typedef MediaAction = Future<void> Function();

/// A small platform boundary: the OS controls the existing engine/queue.
class SystemMediaSession {
  SystemMediaSession({
    required this.engine,
    required this.play,
    required this.pause,
    required this.toggle,
    required this.next,
    required this.previous,
    required this.seek,
    required this.refresh,
    MethodChannel? channel = const MethodChannel('yureru/system_media'),
  }) : _channel = channel,
       _platformSession = channel == null ? FlutterMediaSession() : null {
    _channel?.setMethodCallHandler(_handleCommand);
  }

  final PlaybackEngine engine;
  final MediaAction play, pause, toggle, next, previous;
  final Future<void> Function(Duration) seek;
  final VoidCallback refresh;
  final MethodChannel? _channel;
  final FlutterMediaSession? _platformSession;
  Map<String, Object?>? _signature;
  Map<String, Object?>? _pending;
  bool _active = false;
  bool _sending = false;
  bool _disposed = false;
  bool _platformActive = false;

  void update({
    required MediaItem? media,
    required PlaybackSnapshot snapshot,
    required double rate,
    required bool canNext,
    required bool canPrevious,
  }) {
    if (_disposed) return;
    _active = media != null && snapshot.initialized;
    final position = snapshot.position.inMilliseconds.clamp(0, 1 << 53);
    final payload = <String, Object?>{
      'active': _active,
      if (_active) ...{
        'mediaId': media!.id,
        'title': media.title,
        'artist': media.artist ?? '',
        // The system player should identify the current video. Use its frame
        // thumbnail before jacket art, while artwork-only items keep the
        // selected jacket image.
        'artworkPath':
            media.viewAvailability == MediaViewAvailability.artworkOnly
            ? media.preferredImagePath
            : media.thumbnailPath ?? media.artworkPath,
        'durationMs': snapshot.duration.inMilliseconds.clamp(0, 1 << 53),
        'positionMs': position,
        'playing': snapshot.isPlaying,
        'rate': rate,
        'canNext': canNext,
        'canPrevious': canPrevious,
      },
    };
    // macOS extrapolates progress using playback rate; publish positions at 1Hz.
    final signature = {...payload, if (_active) 'positionMs': position ~/ 1000};
    if (mapEquals(_signature, signature)) return;
    _signature = signature;
    _pending = payload;
    unawaited(_flush());
  }

  String? _systemArtworkPath(String? artworkPath) {
    if (artworkPath == null || artworkPath.isEmpty) return null;
    if (Platform.isAndroid || Platform.isLinux) {
      return Uri.file(artworkPath).toString();
    }
    return artworkPath;
  }

  void _bindPlatformActions() {
    final session = _platformSession;
    if (session == null) return;
    session.setActionHandler(
      onPlay: () => unawaited(_perform(play)),
      onPause: () => unawaited(_perform(pause)),
      onSkipToNext: () => unawaited(_perform(next)),
      onSkipToPrevious: () => unawaited(_perform(previous)),
      onSeekTo: (position) => unawaited(_performSeek(position)),
    );
  }

  Future<void> _perform(MediaAction action) async {
    if (_disposed || !_active) return;
    try {
      await action();
      if (!_disposed) refresh();
    } catch (_) {}
  }

  Future<void> _performSeek(Duration position) async {
    if (_disposed || !_active) return;
    final duration = engine.snapshot.duration;
    if (duration <= Duration.zero) return;
    try {
      await seek(
        Duration(
          milliseconds: position.inMilliseconds.clamp(
            0,
            duration.inMilliseconds,
          ),
        ),
      );
      if (!_disposed) refresh();
    } catch (_) {}
  }

  Future<void> _sendPlatformPayload(Map<String, Object?> payload) async {
    final session = _platformSession!;
    if (payload['active'] != true) {
      if (_platformActive) {
        await session.deactivate();
        _platformActive = false;
      }
      return;
    }
    if (!_platformActive) {
      await session.activate();
      _platformActive = true;
      _bindPlatformActions();
    }

    final artworkPath = payload['artworkPath'] as String?;
    await FlutterMediaSessionPlatform.instance.updateMetadata(
      MediaMetadata(
        title: payload['title'] as String?,
        artist: payload['artist'] as String?,
        album: payload['album'] as String?,
        artworkUri: _systemArtworkPath(artworkPath),
        duration: Duration(
          milliseconds: (payload['durationMs'] as num?)?.toInt() ?? 0,
        ),
      ),
    );
    await FlutterMediaSessionPlatform.instance.updatePlaybackState(
      PlaybackState(
        status: payload['playing'] == true
            ? PlaybackStatus.playing
            : PlaybackStatus.paused,
        position: Duration(
          milliseconds: (payload['positionMs'] as num?)?.toInt() ?? 0,
        ),
        speed: (payload['rate'] as num?)?.toDouble() ?? 1,
      ),
    );
  }

  Future<void> _flush() async {
    if (_sending || _disposed) return;
    _sending = true;
    try {
      while (!_disposed && _pending != null) {
        final payload = _pending;
        _pending = null;
        try {
          final channel = _channel;
          if (channel != null) {
            await channel.invokeMethod<void>('update', payload);
          } else if (_platformSession != null && payload != null) {
            await _sendPlatformPayload(payload);
          }
        } on MissingPluginException {
          /* Platform integration is optional. */
        } on PlatformException {
          /* Playback must remain available. */
        }
      }
    } finally {
      _sending = false;
    }
  }

  Future<bool> _handleCommand(MethodCall call) async {
    if (_disposed || !_active) return false;
    try {
      switch (call.method) {
        case 'play':
          await play();
        case 'pause':
          await pause();
        case 'toggle':
          await toggle();
        case 'next':
          await next();
        case 'previous':
          await previous();
        case 'seek':
          final value = call.arguments;
          if (value is! num || !value.isFinite || value < 0) return false;
          final duration = engine.snapshot.duration.inMilliseconds;
          if (duration <= 0) return false;
          await seek(Duration(milliseconds: value.clamp(0, duration).round()));
        default:
          return false;
      }
      if (!_disposed) refresh();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _pending = null;
    final channel = _channel;
    if (channel != null) {
      channel.setMethodCallHandler(null);
      try {
        await channel.invokeMethod<void>('clear');
      } on MissingPluginException {
        /* No native session to clear. */
      } on PlatformException {
        /* The app may already be terminating. */
      }
    }
    if (_platformActive) {
      try {
        await _platformSession?.deactivate();
      } catch (_) {}
      _platformActive = false;
    }
  }
}
