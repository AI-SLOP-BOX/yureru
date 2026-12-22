import 'dart:ui' as ui;

import 'audio_effects_model.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// Snapshot of playback state. Pure Dart/Flutter types only.
/// media_kit types must never leak past the engine implementation.
class PlaybackSnapshot {
  final Duration position;
  final Duration duration;
  final bool isPlaying;
  final bool initialized;
  final bool completed;
  const PlaybackSnapshot({
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.isPlaying = false,
    this.initialized = false,
    this.completed = false,
  });
}

class PlaybackSubtitleTrack {
  final String id;
  final String label;
  final bool external;
  final bool selected;

  const PlaybackSubtitleTrack({
    required this.id,
    required this.label,
    this.external = false,
    this.selected = false,
  });
}

class PlaybackAudioTrack {
  final String id;
  final String label;
  final bool selected;

  const PlaybackAudioTrack({
    required this.id,
    required this.label,
    this.selected = false,
  });
}

/// Immutable source: local file path or http(s) URL (future LAN streaming
/// `http://192.168.x.x:xxxx/media/{mediaId}`). Engine decides how to open it.
/// Optional [start]/[end] bound playback (mpv-native, no seek race).
class PlaybackSource {
  final String mediaId;
  final String uri;
  final Duration? start;
  final Duration? end;

  /// Source time hidden before the visible playback timeline begins.
  /// Position 0 is reported at [timelineOffset], and duration is shortened by
  /// the same amount. [end] optionally trims the source tail as well.
  final Duration timelineOffset;

  /// Still image to keep in system PiP when this source is an artwork view.
  final String? pipArtworkPath;
  const PlaybackSource({
    required this.mediaId,
    required this.uri,
    this.start,
    this.end,
    this.timelineOffset = Duration.zero,
    this.pipArtworkPath,
  });
  bool get isNetwork => uri.startsWith('http://') || uri.startsWith('https://');
}

/// Engine abstraction. UI talks only to this + PlaybackController.
/// Queue ownership stays in yureru (QueueNotifier); engines play ONE item.
abstract class PlaybackEngine {
  bool get supportsSubtitleTracks => false;
  Stream<List<PlaybackSubtitleTrack>> get subtitleTracksStream =>
      const Stream.empty();
  List<PlaybackSubtitleTrack> get subtitleTracks => const [];
  Future<void> enableSubtitleTracks() async {}
  Future<void> selectSubtitleTrack(String? id) async {}
  Future<void> openSubtitleTrack(String path) async {}
  bool get supportsAudioTracks => false;
  Stream<List<PlaybackAudioTrack>> get audioTracksStream =>
      const Stream.empty();
  List<PlaybackAudioTrack> get audioTracks => const [];
  Future<void> enableAudioTracks() async {}
  Future<void> selectAudioTrack(String? id) async {}

  /// Back-compat: open by id + path-or-url.
  Future<void> open(String mediaId, String pathOrUrl) =>
      load(PlaybackSource(mediaId: mediaId, uri: pathOrUrl), autoplay: true);
  Future<void> load(PlaybackSource source, {bool autoplay = true});
  Future<void> play();
  Future<void> pause();
  Future<void> seekTo(Duration pos);
  Future<void> setSpeed(double speed); // alias of setPlaybackRate
  Future<void> setPlaybackRate(double rate) => setSpeed(rate);

  /// Volume 0.0 (mute) .. 1.0 (full).
  Future<void> setVolume(double volume);
  double get volume;

  /// Whether this backend can apply dynamic loudness normalization.
  bool get supportsVolumeNormalization => false;
  Future<void> setVolumeNormalizationEnabled(bool enabled) async {
    if (enabled) throw UnsupportedError('Volume normalization is unavailable');
  }

  /// Whether this backend can apply a multi-band audio equalizer.
  bool get supportsEqualizer => false;
  Future<void> setEqualizerGains(List<double> gains) async {}

  /// Whether this backend can process optional stereo audio effects.
  bool get supportsAudioEffects => false;
  Future<void> setAudioEffects(AudioEffectsSettings settings) async {
    if (!settings.isFlat) {
      throw UnsupportedError('Stereo audio effects are unavailable');
    }
  }

  /// Enable or disable video track (for audio-only / battery saving mode)
  Future<void> setVideoTrackEnabled(bool enabled) async {}

  /// Detached desktop PiP has its own playback clock. Engines that support it
  /// can publish that clock to the app UI while keeping their local player
  /// ready to resume.
  void beginDetachedPictureInPicture() {}
  void updateDetachedPictureInPicture({
    required Duration position,
    required Duration duration,
    required bool isPlaying,
    bool completed = false,
  }) {}
  void setDetachedPictureInPictureSeekHandler(
    Future<void> Function(Duration position)? handler,
  ) {}
  void setDetachedPictureInPicturePlaybackHandler(
    Future<void> Function(bool playing)? handler,
  ) {}
  Future<void> endDetachedPictureInPicture() async {}

  /// Reads embedded lyric metadata when the backend exposes file tags.
  Future<String?> readEmbeddedLyrics() async => null;

  /// Request a smaller native video output while rendering in a compact
  /// window, or restore source-sized output with null dimensions.
  Future<void> setVideoOutputSize({int? width, int? height}) async {}

  /// A low-resolution color strip sampled from the video's upper edge.
  Future<ui.Image?> captureAmbientFrame({
    Rect? aperture,
    double spread = 1,
    double depth = 1,
    double softness = 1,
  }) async => null;

  /// Supplies a frame captured from the rendered video surface. This avoids
  /// native screenshot paths that are not safe during active playback.
  void setAmbientFrameSource(Future<ui.Image?> Function()? capture) {}

  /// Local video-frame overlay that fills static edge mattes with ambient
  /// colors while keeping the active picture transparent in the overlay.
  ValueListenable<ui.Image?>? get ambientMatteFrameListenable => null;

  /// Whether the current source can be handed to the system PiP player.
  bool get supportsPictureInPicture => false;

  /// Diagnostic detail from the most recent PiP start failure, if available.
  String? get pictureInPictureFailure => null;

  /// Start native PiP for engines that expose a platform video layer.
  Future<bool> enterPictureInPicture({
    double? aspectRatio,
    String? artworkPath,
    Rect? sourceRect,
  }) async => false;

  Future<void> dispose();

  /// Release native playback resources before the desktop process exits.
  Future<void> shutdown() => dispose();

  Stream<Duration> get positionStream;
  Stream<Duration> get durationStream;
  Stream<bool> get playingStream;
  Stream<void> get completedStream;

  PlaybackSnapshot get snapshot;

  /// Reads the backend's current clock directly when the cached stream snapshot
  /// may be stale (for example, when handing playback back from detached PiP).
  Future<PlaybackSnapshot> readCurrentSnapshot() async => snapshot;
  Stream<PlaybackSnapshot> get snapshots;
  double? get videoAspectRatio;
  Size? get videoSize;
  Future<Size?> readVideoSize() async => videoSize;

  /// Video output widget. Implemented by engines with video support.
  /// Returned as plain Widget so presentation never imports media_kit.
  Widget buildVideoView({Key? key, BoxFit fit = BoxFit.contain});

  // Legacy compat for existing UI (deprecated, prefer streams/snapshot).
  Stream<dynamic> get events => snapshots;
  PlaybackSnapshot get last => snapshot;
  void Function()? get onEnded;
  set onEnded(void Function()? cb);
}
