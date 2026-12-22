import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:ffmpeg_kit_flutter_new_video/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_video/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new_video/return_code.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:media_kit_video/media_kit_video.dart' as mkv;
import 'package:path_provider/path_provider.dart';
import 'ambient_colors.dart';
import 'audio_effects_model.dart';
import '../platform/desktop_pip_trace.dart';
import 'playback_engine.dart';
import 'pip_artwork_movie.dart';

/// media_kit-backed engine. The ONLY place importing media_kit(_video).
/// Owns one mk.Player + lazily-created mkv.VideoController for the view.
/// yureru Queue stays outside: we open exactly one Media per load().
class MediaKitPlaybackEngine implements PlaybackEngine {
  static const _backgroundPlaybackChannel = MethodChannel(
    'yureru/media_picker',
  );
  static const _androidAudioFocusChannel = MethodChannel('yureru/audio_focus');
  static const _nativePipChannel = MethodChannel('yureru/native_pip');
  MediaKitPlaybackEngine() {
    _nativePipChannel.setMethodCallHandler(_handleNativePipCall);
    _androidAudioFocusChannel.setMethodCallHandler(
      _handleAndroidAudioFocusCall,
    );
    _stallWatchdog = Timer.periodic(const Duration(seconds: 3), (_) {
      unawaited(_checkForStalledPlayback());
    });
  }

  mk.Player? _player;
  mkv.VideoController? _vc;
  PlaybackSource? _activeSource;
  PlaybackSnapshot _snap = const PlaybackSnapshot();
  final _snapCtrl = StreamController<PlaybackSnapshot>.broadcast();
  final _completedCtrl = StreamController<void>.broadcast();
  final _positions = StreamController<Duration>.broadcast();
  final _durations = StreamController<Duration>.broadcast();
  final _playing = StreamController<bool>.broadcast();
  final _subtitleTracksController =
      StreamController<List<PlaybackSubtitleTrack>>.broadcast();
  final _audioTracksController =
      StreamController<List<PlaybackAudioTrack>>.broadcast();
  List<PlaybackSubtitleTrack> _subtitleTracks = const [];
  List<PlaybackAudioTrack> _audioTracks = const [];
  List<mk.SubtitleTrack> _embeddedSubtitleTracks = const [];
  List<mk.AudioTrack> _embeddedAudioTracks = const [];
  final Map<String, String> _externalSubtitlePaths = {};
  String? _selectedSubtitleTrackId;
  void Function()? _onEnded;
  bool _completedFired = false;
  bool _openingSource = false;
  Timer? _androidBackgroundStopTimer;
  bool _nativePipActive = false;
  bool _nativePipUsesWebKit = false;
  String? _pictureInPictureFailure;
  final List<StreamSubscription> _subs = [];
  double _rate = 1.0;
  double _volume = 1.0;
  bool _normalizationEnabled = false;
  Future<void> _audioFilterQueue = Future<void>.value();
  List<double>? _equalizerGains;
  AudioEffectsSettings _audioEffects = const AudioEffectsSettings();
  bool _detachedPipActive = false;
  Future<void> Function(Duration position)? _detachedPipSeekHandler;
  Future<void> Function(bool playing)? _detachedPipPlaybackHandler;
  int _timelineOffsetMs = 0;
  String? _lastPlayerError;
  final ValueNotifier<ui.Image?> _ambientMatteFrame = ValueNotifier(null);
  Future<ui.Image?> Function()? _ambientFrameSource;
  AmbientEdgeColors? _previousAmbientEdges;
  (Rect?, double, double, double)? _ambientGeometry;
  late final Timer _stallWatchdog;
  DateTime _lastPlaybackProgressAt = DateTime.now();
  Duration _lastObservedPosition = Duration.zero;
  bool _stallRecoveryAttempted = false;
  bool _stallRecoveryInFlight = false;
  bool _playbackRequested = false;
  bool _resumeAfterAudioFocusGain = false;

  Future<void> _checkForStalledPlayback() async {
    final player = _player;
    final source = _activeSource;
    if (player == null ||
        source == null ||
        !_snap.initialized ||
        // Keep transport intent separate from mpv's flag: mpv can report
        // playing=false after a decoder stall even while the user expects it
        // to continue.
        !_playbackRequested ||
        _nativePipActive ||
        _detachedPipActive ||
        _stallRecoveryInFlight) {
      return;
    }
    // A backgrounded app stops receiving clock ticks. That is not a decoder
    // stall; reopening the source here killed playback and only came back
    // when the app was foregrounded again.
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      _lastObservedPosition = player.state.position;
      _lastPlaybackProgressAt = DateTime.now();
      return;
    }
    final position = player.state.position;
    if (position > _lastObservedPosition) {
      _lastObservedPosition = position;
      _lastPlaybackProgressAt = DateTime.now();
      _stallRecoveryAttempted = false;
      return;
    }
    if (_stallRecoveryAttempted ||
        DateTime.now().difference(_lastPlaybackProgressAt) <
            const Duration(seconds: 15)) {
      return;
    }
    _stallRecoveryAttempted = true;
    _stallRecoveryInFlight = true;
    final timelinePosition = _toTimelinePosition(position);
    traceDetachedPip(
      'playback clock stalled; reopening same source at '
      '${timelinePosition.inMilliseconds}ms '
      'player=${identityHashCode(player)}',
    );
    try {
      // A decoder that stopped advancing can reject seeks and media opens on
      // the same mpv instance. Tear it down before reopening the same source.
      await _discardPlayerForRecovery();
      await load(
        PlaybackSource(
          mediaId: source.mediaId,
          uri: source.uri,
          start: timelinePosition + source.timelineOffset,
          end: source.end,
          timelineOffset: source.timelineOffset,
          pipArtworkPath: source.pipArtworkPath,
        ),
        autoplay: true,
      );
      _lastObservedPosition = _player?.state.position ?? Duration.zero;
      _lastPlaybackProgressAt = DateTime.now();
      // load() clears this flag for ordinary source changes. Keep it set for
      // this stall episode so a stuck decoder is not reopened every 15 sec.
      _stallRecoveryAttempted = true;
      traceDetachedPip(
        'stalled playback recovery completed '
        'player=${identityHashCode(_player)} '
        'position=${_snap.position.inMilliseconds}ms '
        'duration=${_snap.duration.inMilliseconds}ms',
      );
    } catch (error) {
      traceDetachedPip('stalled playback recovery failed: $error');
      debugPrint('media_kit: stalled playback recovery failed: $error');
    } finally {
      _stallRecoveryInFlight = false;
    }
  }

  Future<void> _discardPlayerForRecovery() async {
    final stalePlayer = _player;
    _player = null;
    _vc = null;
    for (final subscription in _subs) {
      await subscription.cancel();
    }
    _subs.clear();
    await stalePlayer?.dispose();
  }

  mk.Player _ensurePlayer() {
    final existing = _player;
    if (existing != null) return existing;
    final p = mk.Player();
    _player = p;
    p.setVolume(_volume * 100); // media_kit uses 0..100
    _subs.add(
      p.stream.log.listen((entry) {
        if (entry.level == 'error') {
          _lastPlayerError = entry.text;
          final sourceUri = _activeSource?.uri;
          final safeError = sourceUri == null
              ? entry.text
              : entry.text.replaceAll(sourceUri, '[source]');
          traceDetachedPip('media_kit playback error: $safeError');
          debugPrint('media_kit: ${entry.text}');
        }
      }),
    );
    _subs.add(
      p.stream.tracks.listen((tracks) {
        _embeddedAudioTracks = tracks.audio
            .where((track) => track.id != 'auto' && track.id != 'no')
            .toList(growable: false);
        _embeddedSubtitleTracks = tracks.subtitle
            .where((track) => track.id != 'auto' && track.id != 'no')
            .toList(growable: false);
        _publishSubtitleTracks(p);
      }),
    );
    _subs.add(
      p.stream.track.listen((track) {
        _publishAudioTracks(p);
        if (track.subtitle.id == 'no') {
          _selectedSubtitleTrackId = null;
        } else {
          _selectedSubtitleTrackId = track.subtitle.id;
          for (final entry in _externalSubtitlePaths.entries) {
            if (entry.value == track.subtitle.id) {
              _selectedSubtitleTrackId = entry.key;
              break;
            }
          }
        }
        _publishSubtitleTracks(p);
      }),
    );
    _subs.add(
      p.stream.position.listen((d) {
        // While PiP is active, its native player owns time. Late mpv ticks
        // from the paused in-app player must not pull the displayed state
        // backward or make the transport control look stopped.
        if (_nativePipActive || _detachedPipActive) return;
        if (d > _lastObservedPosition) {
          _lastObservedPosition = d;
          _lastPlaybackProgressAt = DateTime.now();
          _stallRecoveryAttempted = false;
        }
        final timelinePosition = _toTimelinePosition(d);
        _positions.add(timelinePosition);
        _snap = PlaybackSnapshot(
          position: timelinePosition,
          duration: _snap.duration,
          isPlaying: _snap.isPlaying,
          initialized: true,
          completed: false,
        );
        _snapCtrl.add(_snap);
        if (_nativePipActive) {
          unawaited(
            _nativePipChannel.invokeMethod<void>('updatePosition', {
              'position': d.inMicroseconds / Duration.microsecondsPerSecond,
              'duration':
                  _sourceDuration.inMicroseconds /
                  Duration.microsecondsPerSecond,
            }),
          );
        }
      }),
    );
    _subs.add(
      p.stream.duration.listen((d) {
        final timelineDuration = _toTimelineDuration(d);
        _durations.add(timelineDuration);
        _snap = PlaybackSnapshot(
          position: _snap.position,
          duration: timelineDuration,
          isPlaying: _snap.isPlaying,
          initialized: true,
          completed: false,
        );
        _snapCtrl.add(_snap);
      }),
    );
    _subs.add(
      p.stream.playing.listen((playing) {
        if (_nativePipActive || _detachedPipActive) return;
        _playing.add(playing);
        _snap = PlaybackSnapshot(
          position: _snap.position,
          duration: _snap.duration,
          isPlaying: playing,
          initialized: _snap.initialized,
          completed: false,
        );
        _snapCtrl.add(_snap);
        if (_nativePipActive) {
          unawaited(
            _nativePipChannel.invokeMethod<void>('setPlaying', playing),
          );
        }
        // Keep the foreground service alive during a temporary focus loss.
        // Android 15+ requires a foreground service (or a top activity) to
        // request focus again when the interrupted playback resumes.
        _updateAndroidBackgroundPlayback(playing);
      }),
    );
    _subs.add(
      p.stream.completed.listen((done) {
        // The detached PiP decoder is the active clock and completion source
        // while it is open. Ignore the muted host decoder's independent EOS.
        if (done == true && !_detachedPipActive && !_openingSource) {
          // MPV's EOF event is authoritative even when Android's background
          // position stream has stopped updating a little before the end.
          _fireCompleted(authoritativeEvent: true);
        }
      }),
    );
    return p;
  }

  Duration _toTimelinePosition(Duration sourcePosition) => Duration(
    milliseconds: (sourcePosition.inMilliseconds - _timelineOffsetMs).clamp(
      0,
      _timelineEndMs ?? (1 << 62),
    ),
  );

  int? get _timelineEndMs {
    final end = _activeSource?.end?.inMilliseconds;
    return end == null ? null : (end - _timelineOffsetMs).clamp(0, 1 << 62);
  }

  Duration get _timelineOffsetDuration =>
      Duration(milliseconds: _timelineOffsetMs);

  Duration get _sourcePosition => _snap.position + _timelineOffsetDuration;

  Duration get _sourceDuration => _snap.duration + _timelineOffsetDuration;

  Duration _toTimelineDuration(Duration sourceDuration) {
    final sourceEnd = _activeSource?.end?.inMilliseconds;
    final effectiveEnd = sourceEnd == null
        ? sourceDuration.inMilliseconds
        : sourceDuration.inMilliseconds.clamp(0, sourceEnd);
    return Duration(
      milliseconds: (effectiveEnd - _timelineOffsetMs).clamp(0, 1 << 62),
    );
  }

  void _fireCompleted({bool authoritativeEvent = false}) {
    if (_completedFired || _openingSource) return;
    final player = _player;
    final playerDuration = player == null
        ? Duration.zero
        : _toTimelineDuration(player.state.duration);
    final duration = playerDuration > Duration.zero
        ? playerDuration
        : _snap.duration;
    final playerPosition = player == null
        ? Duration.zero
        : _toTimelinePosition(player.state.position);
    final position = playerPosition > Duration.zero
        ? playerPosition
        : _snap.position;
    // mpv can emit a transient completed event while a new local file is
    // opening (notably after restoring PiP). Do not advance the queue unless
    // the active source has a known duration and its clock reached the end.
    if (!authoritativeEvent &&
        (duration <= Duration.zero ||
            position < duration - const Duration(seconds: 2))) {
      traceDetachedPip(
        'ignored early completion position=${position.inMilliseconds}ms '
        'duration=${duration.inMilliseconds}ms',
      );
      return;
    }
    traceDetachedPip(
      'accepted completion position=${position.inMilliseconds}ms '
      'duration=${duration.inMilliseconds}ms',
    );
    _completedFired = true;
    _playbackRequested = false;
    _snap = PlaybackSnapshot(
      position: _snap.position,
      duration: _snap.duration,
      isPlaying: false,
      initialized: true,
      completed: true,
    );
    _snapCtrl.add(_snap);
    _completedCtrl.add(null);
    _onEnded?.call();
  }

  @override
  Future<void> load(PlaybackSource source, {bool autoplay = true}) async {
    _androidBackgroundStopTimer?.cancel();
    _androidBackgroundStopTimer = null;
    final continueInNativePip = _nativePipActive;
    final continueInDetachedPip = _detachedPipActive;
    _resumeAfterAudioFocusGain = false;
    _activeSource = source;
    _playbackRequested = autoplay;
    if (Platform.isMacOS) {
      try {
        final path = _localPath(source.uri);
        final hasAccess = await _backgroundPlaybackChannel.invokeMethod<bool>(
          'startAccessingMedia',
          path,
        );
        if (hasAccess == false) {
          await _backgroundPlaybackChannel.invokeMethod<bool>(
            'requestMediaAccess',
            path,
          );
        }
      } catch (_) {
        // Detached Flutter windows share the main process's scoped resource.
      }
    }
    _timelineOffsetMs = source.timelineOffset.inMilliseconds;
    _completedFired = false;
    _embeddedSubtitleTracks = const [];
    _embeddedAudioTracks = const [];
    _audioTracks = const [];
    if (!_audioTracksController.isClosed) {
      _audioTracksController.add(_audioTracks);
    }
    _externalSubtitlePaths.clear();
    _externalSubtitleLabels.clear();
    _selectedSubtitleTrackId = null;
    _publishSubtitleTracks(_player);
    _previousAmbientEdges = null;
    _ambientGeometry = null;
    _replaceAmbientMatteFrame(null);
    final p = _ensurePlayer();
    // Apply saved processing before opening a source. Asynchronous filter
    // setup during player creation could let the first audio packets escape
    // without the user's EQ or stereo settings.
    await setEqualizerGains(_equalizerGains ?? const [0, 0, 0, 0, 0]);
    try {
      await setAudioEffects(_audioEffects);
    } catch (error) {
      // Audio processing is optional. A rejected filter must not prevent the
      // media itself from playing.
      debugPrint('media_kit: could not apply saved audio effects: $error');
    }
    if (Platform.isMacOS && p.platform is mk.NativePlayer) {
      // media_kit enables libmpv's disk packet cache unconditionally. The
      // cache temp file is not available in this sandboxed macOS app, causing
      // every main/PiP decoder to emit file-cache errors. Keep the normal
      // in-memory demuxer cache and let seekable local files read directly.
      await (p.platform as mk.NativePlayer).setProperty('cache-on-disk', 'no');
    }
    await _enableHardwareDecoding(p);
    await _ensureVideoController(p);
    _snap = const PlaybackSnapshot(initialized: false);
    _snapCtrl.add(_snap);
    var hasAndroidAudioFocus = true;
    if (Platform.isAndroid && autoplay) {
      hasAndroidAudioFocus = await _requestAndroidAudioFocus();
      if (!hasAndroidAudioFocus) _playbackRequested = false;
    } else if (Platform.isAndroid) {
      await _abandonAndroidAudioFocus();
    }
    _openingSource = true;
    try {
      await p.open(
        mk.Media(source.uri, start: source.start, end: source.end),
        // Start normalized tracks only after the filter is attached, so the
        // first audio samples receive the same processing as the rest.
        play:
            autoplay &&
            hasAndroidAudioFocus &&
            !_normalizationEnabled &&
            !continueInNativePip &&
            !continueInDetachedPip,
      );
    } catch (_) {
      if (Platform.isAndroid && autoplay) {
        await _abandonAndroidAudioFocus();
      }
      rethrow;
    } finally {
      _openingSource = false;
    }
    await _loadAdjacentSubtitleTracks(p, source.uri);
    // Some native backends treat Media.start as a hint and still report the
    // initial position as zero. PiP relies on this value to start its own
    // decoder at the host timeline, so make the requested start authoritative.
    final requestedStart = source.start;
    if (requestedStart != null && requestedStart > Duration.zero) {
      await p.seek(requestedStart);
    }
    if (_normalizationEnabled && !continueInNativePip) {
      final platform = p.platform;
      if (platform is mk.NativePlayer) {
        await _applyVolumeNormalization(platform, true);
      }
      if (autoplay && hasAndroidAudioFocus && !continueInDetachedPip) {
        await p.play();
      }
    }
    await _setAndroidBackgroundPlayback(
      autoplay && hasAndroidAudioFocus && p.state.playing,
    );
    if (_rate != 1.0) await p.setRate(_rate);
    _snap = PlaybackSnapshot(
      position: _toTimelinePosition(p.state.position),
      duration: _toTimelineDuration(p.state.duration),
      // The PiP window owns playback while detached. Keep its intended
      // transport state in the public snapshot while this host player remains
      // paused, so source changes can be forwarded without starting a second
      // decoder in the main window.
      isPlaying: continueInDetachedPip ? autoplay : p.state.playing,
      initialized: true,
    );
    _lastObservedPosition = p.state.position;
    _lastPlaybackProgressAt = DateTime.now();
    _stallRecoveryAttempted = false;
    _snapCtrl.add(_snap);
    traceDetachedPip(
      'media open state initialized=${_snap.initialized} '
      'playing=${_snap.isPlaying} '
      'durationMs=${_snap.duration.inMilliseconds} '
      'video=${p.state.width}x${p.state.height}',
    );
    if (continueInNativePip) {
      String pipUri;
      if (source.pipArtworkPath != null) {
        try {
          final audioPath = _localPath(source.uri);
          final extension = audioPath.split('.').last.toLowerCase();
          pipUri = await PipArtworkMovie.prepare(
            mediaId: source.mediaId,
            artworkPath: source.pipArtworkPath!,
            audioPath: audioPath,
            trimEndMs: source.end?.inMilliseconds,
            forceAac: !const {
              'aac',
              'm4a',
              'mp4',
              'mov',
              'mp3',
            }.contains(extension),
          );
        } catch (_) {
          // If the next jacket cannot be prepared, keep the PiP session alive
          // on the source video/audio instead of failing the queue transition.
          pipUri =
              _nativePipUsesWebKit &&
                  _localPath(source.uri).toLowerCase().endsWith('.webm')
              ? source.uri
              : await _pictureInPictureSource(source);
        }
      } else {
        pipUri =
            _nativePipUsesWebKit &&
                _localPath(source.uri).toLowerCase().endsWith('.webm')
            ? source.uri
            : await _pictureInPictureSource(source);
      }
      final updated = await _nativePipChannel.invokeMethod<bool>('update', {
        'uri': pipUri,
        'playing': autoplay,
        'position':
            p.state.position.inMicroseconds / Duration.microsecondsPerSecond,
        'duration':
            p.state.duration.inMicroseconds / Duration.microsecondsPerSecond,
        'rate': _rate,
      });
      if (updated != true) {
        _nativePipActive = false;
        _nativePipUsesWebKit = false;
        if (autoplay) await play();
      }
    }
  }

  void _publishSubtitleTracks(mk.Player? player) {
    final selected =
        _selectedSubtitleTrackId ??
        (player?.state.track.subtitle.id == 'no'
            ? null
            : player?.state.track.subtitle.id);
    final tracks = <PlaybackSubtitleTrack>[
      for (final track in _embeddedSubtitleTracks)
        PlaybackSubtitleTrack(
          id: track.id,
          label: _subtitleLabel(track.title, track.language, track.codec),
          selected: selected == track.id,
        ),
      for (final entry in _externalSubtitlePaths.entries)
        PlaybackSubtitleTrack(
          id: entry.key,
          label:
              _externalSubtitleLabels[entry.key] ??
              entry.key.substring('external:'.length),
          external: true,
          selected: selected == entry.key,
        ),
    ];
    _subtitleTracks = List.unmodifiable(tracks);
    if (!_subtitleTracksController.isClosed) {
      _subtitleTracksController.add(_subtitleTracks);
    }
  }

  String _subtitleLabel(String? title, String? language, String? codec) {
    final parts = <String>[];
    if (title?.trim().isNotEmpty == true) parts.add(title!.trim());
    if (language?.trim().isNotEmpty == true && !parts.contains(language)) {
      parts.add(language!.trim());
    }
    if (parts.isEmpty && codec?.trim().isNotEmpty == true) {
      parts.add(codec!.trim().toUpperCase());
    }
    return parts.isEmpty ? 'Subtitle' : parts.join(' · ');
  }

  String _audioTrackLabel(mk.AudioTrack track) {
    final parts = <String>[];
    if (track.title?.trim().isNotEmpty == true) parts.add(track.title!.trim());
    if (track.language?.trim().isNotEmpty == true &&
        !parts.contains(track.language)) {
      parts.add(track.language!.trim());
    }
    final channels = track.channels?.trim();
    if (channels?.isNotEmpty == true) parts.add(channels!);
    if (parts.isEmpty && track.codec?.trim().isNotEmpty == true) {
      parts.add(track.codec!.trim().toUpperCase());
    }
    if (parts.isEmpty && track.id == _player?.state.track.audio.id) {
      return 'Audio ${track.id}';
    }
    return parts.isEmpty ? 'Audio ${track.id}' : parts.join(' · ');
  }

  void _publishAudioTracks(mk.Player? player) {
    final selected = player?.state.track.audio.id;
    _audioTracks = List.unmodifiable([
      for (final track in _embeddedAudioTracks)
        PlaybackAudioTrack(
          id: track.id,
          label: _audioTrackLabel(track),
          selected: track.id == selected,
        ),
    ]);
    if (!_audioTracksController.isClosed) {
      _audioTracksController.add(_audioTracks);
    }
  }

  Future<void> _loadAdjacentSubtitleTracks(
    mk.Player player,
    String sourceUri,
  ) async {
    final sourcePath = _localPath(sourceUri);
    if (sourcePath.contains('://')) return;
    final sourceFile = File(sourcePath);
    final directory = sourceFile.parent;
    final filename = sourceFile.uri.pathSegments.last;
    final dot = filename.lastIndexOf('.');
    final baseName = dot > 0 ? filename.substring(0, dot) : filename;
    try {
      await for (final entity in directory.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last;
        final lower = name.toLowerCase();
        if (!lower.endsWith('.srt') &&
            !lower.endsWith('.ass') &&
            !lower.endsWith('.ssa')) {
          continue;
        }
        final sidecarBase = name.substring(0, name.lastIndexOf('.'));
        if (sidecarBase.toLowerCase() != baseName.toLowerCase() &&
            !sidecarBase.toLowerCase().startsWith(
              '${baseName.toLowerCase()}.',
            )) {
          continue;
        }
        if (Platform.isMacOS) {
          final allowed =
              await _backgroundPlaybackChannel.invokeMethod<bool>(
                'startAccessingMedia',
                entity.path,
              ) ??
              false;
          if (!allowed) continue;
        }
        _registerExternalSubtitle(entity.path);
        if (_externalSubtitlePaths.length >= 12) break;
      }
      _publishSubtitleTracks(player);
      if (_externalSubtitlePaths.isNotEmpty) {
        final firstId = _externalSubtitlePaths.keys.first;
        await selectSubtitleTrack(firstId);
      }
    } catch (error) {
      debugPrint('media_kit: adjacent subtitle scan skipped: $error');
    }
  }

  void _registerExternalSubtitle(String path) {
    final id = 'external:$path';
    final filename = File(path).uri.pathSegments.last;
    _externalSubtitlePaths[id] = path;
    // Subtitle files chosen or discovered by path are used directly by mpv.
    // The picker and app support directory hold access for the application.
    _externalSubtitleLabels[id] = filename;
  }

  final Map<String, String> _externalSubtitleLabels = {};

  @override
  bool get supportsSubtitleTracks => true;

  @override
  Stream<List<PlaybackSubtitleTrack>> get subtitleTracksStream =>
      _subtitleTracksController.stream;

  @override
  List<PlaybackSubtitleTrack> get subtitleTracks => _subtitleTracks;

  @override
  bool get supportsAudioTracks => true;

  @override
  Stream<List<PlaybackAudioTrack>> get audioTracksStream =>
      _audioTracksController.stream;

  @override
  List<PlaybackAudioTrack> get audioTracks => _audioTracks;

  @override
  Future<void> enableAudioTracks() async {}

  @override
  Future<void> selectAudioTrack(String? id) async {
    final player = _player;
    if (player == null) return;
    if (id == null) {
      await player.setAudioTrack(mk.AudioTrack.no());
    } else {
      for (final track in _embeddedAudioTracks) {
        if (track.id == id) {
          await player.setAudioTrack(track);
          break;
        }
      }
    }
    _publishAudioTracks(player);
  }

  @override
  Future<void> enableSubtitleTracks() async {}

  @override
  Future<void> selectSubtitleTrack(String? id) async {
    final player = _player;
    if (player == null) return;
    _selectedSubtitleTrackId = id;
    if (id == null) {
      await player.setSubtitleTrack(mk.SubtitleTrack.no());
    } else if (_externalSubtitlePaths.containsKey(id)) {
      final path = _externalSubtitlePaths[id]!;
      if (Platform.isMacOS) {
        var allowed = false;
        try {
          allowed =
              await _backgroundPlaybackChannel.invokeMethod<bool>(
                'startAccessingMedia',
                path,
              ) ??
              false;
          if (!allowed) {
            allowed =
                await _backgroundPlaybackChannel.invokeMethod<bool>(
                  'requestMediaAccess',
                  path,
                ) ??
                false;
          }
        } catch (_) {}
        if (!allowed) throw FileSystemException('Subtitle access denied', path);
      }
      await player.setSubtitleTrack(
        mk.SubtitleTrack.uri(path, title: _externalSubtitleLabels[id]),
      );
    } else {
      for (final track in _embeddedSubtitleTracks) {
        if (track.id == id) {
          await player.setSubtitleTrack(track);
          break;
        }
      }
    }
    _publishSubtitleTracks(player);
  }

  @override
  Future<void> openSubtitleTrack(String path) async {
    final lower = path.toLowerCase();
    if (!lower.endsWith('.srt') &&
        !lower.endsWith('.ass') &&
        !lower.endsWith('.ssa')) {
      throw const FormatException('Choose an .srt or .ass subtitle file.');
    }
    _registerExternalSubtitle(path);
    _publishSubtitleTracks(_player);
    await selectSubtitleTrack('external:$path');
  }

  Future<void> _enableHardwareDecoding(mk.Player player) async {
    // Ask mpv to use a safe hardware decoder when the platform provides one.
    // `auto-safe` falls back to software decoding for unsupported codecs or
    // devices, so AV1 playback remains available without requiring hardware
    // AV1 support.
    final platform = player.platform;
    if (platform is mk.NativePlayer) {
      try {
        await platform.setProperty('hwdec', 'auto-safe');
      } catch (_) {
        // Hardware decoding is an optimization; software playback can proceed.
      }
    }
  }

  Future<void> _ensureVideoController(mk.Player player) async {
    final controller = _vc ??= mkv.VideoController(player);
    try {
      await controller.platform.future;
    } catch (_) {
      // Audio playback can still proceed if native video output is unavailable.
    }
  }

  @override
  // Android's bundled libmpv does not include the dynaudnorm lavfi filter.
  // Advertising the setting there creates a broken audio filter graph and
  // logs "Audio filter initialized failed" during playback.
  bool get supportsVolumeNormalization =>
      !Platform.isMacOS && !Platform.isAndroid;

  @override
  Future<void> setVolumeNormalizationEnabled(bool enabled) async {
    return _queueAudioFilterUpdate(
      () => _setVolumeNormalizationEnabled(enabled),
    );
  }

  Future<void> _setVolumeNormalizationEnabled(bool enabled) async {
    if (enabled && !supportsVolumeNormalization) {
      throw UnsupportedError(
        'Volume normalization is unavailable in the macOS media backend',
      );
    }
    if (_normalizationEnabled == enabled) return;
    final player = _player;
    final platform = player?.platform;
    if (_activeSource != null) {
      if (platform is! mk.NativePlayer) {
        throw UnsupportedError('Native audio filtering is unavailable');
      }
      await _applyVolumeNormalization(platform, enabled);
    }
    _normalizationEnabled = enabled;
  }

  @override
  bool get supportsEqualizer => true;

  @override
  Future<void> setEqualizerGains(List<double> gains) async {
    final next = List<double>.from(gains);
    await _queueAudioFilterUpdate(() async {
      await _applyEqualizer(next);
      _equalizerGains = next;
    });
  }

  Future<void> _applyEqualizer(List<double> gains) async {
    final platform = _player?.platform;
    if (platform is! mk.NativePlayer) return;
    final flat = gains.every((gain) => gain.abs() < 0.05) || gains.isEmpty;
    // Use a named filter slot so volume normalization and other filters are
    // not removed when the equalizer changes. Replacing the whole af chain
    // could leave mpv with an invalid filter graph and a stalled clock.
    try {
      // Removing a filter that is not present is harmless; this also avoids
      // stacking duplicate curves when settings are changed repeatedly.
      await platform.command(const ['af', 'remove', '@yureru_eq']);
      if (!flat) {
        await platform.command([
          'af',
          'add',
          '@yureru_eq:lavfi=[${gains.asMap().entries.map((entry) {
            final frequency = const [60, 230, 900, 3600, 14000].elementAt(entry.key % 5);
            return 'equalizer=f=$frequency:t=q:w=1:g=${entry.value.toStringAsFixed(1)}';
          }).join(',')}]',
        ]);
      }
    } catch (_) {
      // An unsupported backend must not stop playback.
    }
  }

  @override
  bool get supportsAudioEffects => true;

  @override
  Future<void> setAudioEffects(AudioEffectsSettings settings) async {
    await _queueAudioFilterUpdate(() async {
      await _applyAudioEffects(settings);
      _audioEffects = settings;
    });
  }

  Future<void> _applyAudioEffects(AudioEffectsSettings settings) async {
    final platform = _player?.platform;
    if (platform is! mk.NativePlayer) return;
    try {
      await platform.command(const ['af', 'remove', '@yureru_spatial']);
      if (settings.isFlat) return;

      // Keep aformat in the graph so mono and multichannel sources are safely
      // folded to stereo before mid/side processing. A flat setting removes
      // the entire graph and leaves normal multichannel playback untouched.
      final sideLevel = 1 + settings.stereoWidth;
      final filters = <String>[
        'aformat=channel_layouts=stereo',
        'stereotools=slev=${sideLevel.toStringAsFixed(3)}:'
            'balance_out=${settings.balance.toStringAsFixed(3)}',
        if (settings.headphoneCrossfeed > 0.005)
          'crossfeed=strength=${settings.headphoneCrossfeed.toStringAsFixed(3)}',
      ];
      await platform.command([
        'af',
        'add',
        '@yureru_spatial:lavfi=[${filters.join(',')}]',
      ]);
      final activeFilters = await platform.getProperty('af');
      if (!activeFilters.contains('yureru_spatial')) {
        throw UnsupportedError('The audio backend rejected stereo processing');
      }
    } catch (error) {
      // A failed optional effect must leave the media filter chain usable.
      try {
        await platform.command(const ['af', 'remove', '@yureru_spatial']);
      } catch (_) {}
      rethrow;
    }
  }

  Future<void> _queueAudioFilterUpdate(Future<void> Function() update) {
    final result = _audioFilterQueue.then((_) => update());
    _audioFilterQueue = result.catchError((Object _) {});
    return result;
  }

  Future<void> _applyVolumeNormalization(
    mk.NativePlayer platform,
    bool enabled,
  ) async {
    _lastPlayerError = null;
    final filters = await platform.getProperty('af');
    final isApplied = filters.contains('yureru_normalize');
    if (isApplied == enabled) return;
    await platform.command(
      enabled
          ? [
              'af',
              'add',
              '@yureru_normalize:lavfi=[dynaudnorm=f=150:g=15:p=0.9:m=4:r=0.15]',
            ]
          : ['af', 'remove', '@yureru_normalize'],
    );
    final updatedFilters = await platform.getProperty('af');
    if (updatedFilters.contains('yureru_normalize') != enabled) {
      final playerError = _lastPlayerError;
      throw StateError(
        'Volume normalization filter was not added. '
        'Current filters: $updatedFilters'
        '${playerError == null ? '' : ' | mpv: $playerError'}',
      );
    }
  }

  @override
  Future<String?> readEmbeddedLyrics() async {
    final player = _player;
    if (player == null) return null;
    final platform = player.platform;
    if (platform is! mk.NativePlayer) return null;
    try {
      final count =
          int.tryParse(await platform.getProperty('metadata/list/count')) ?? 0;
      final tags = <String, String>{};
      for (var i = 0; i < count; i++) {
        final key = await platform.getProperty('metadata/list/$i/key');
        if (key.toLowerCase().contains('lyric')) {
          final normalizedKey = key.toLowerCase().replaceAll(
            RegExp(r'[^a-z]'),
            '',
          );
          tags[normalizedKey] = await platform.getProperty(
            'metadata/list/$i/value',
          );
        }
      }
      for (final preferred in const [
        'syncedlyrics',
        'synchronizedlyrics',
        'lyrics',
        'unsyncedlyrics',
      ]) {
        final value = tags[preferred];
        if (value?.trim().isNotEmpty == true) return value;
      }
      for (final value in tags.values) {
        if (value.trim().isNotEmpty) return value;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> open(String mediaId, String pathOrUrl) =>
      load(PlaybackSource(mediaId: mediaId, uri: pathOrUrl), autoplay: true);

  @override
  Future<void> play() async {
    _playbackRequested = true;
    _lastObservedPosition = _player?.state.position ?? Duration.zero;
    _lastPlaybackProgressAt = DateTime.now();
    _stallRecoveryAttempted = false;
    if (!await _requestAndroidAudioFocus()) {
      _playbackRequested = false;
      await _stopAndroidBackgroundPlayback();
      return;
    }
    if (_nativePipActive) {
      await _nativePipChannel.invokeMethod<void>('setPlaying', true);
      return;
    }
    if (_detachedPipActive) {
      updateDetachedPictureInPicture(
        position: _snap.position,
        duration: _snap.duration,
        isPlaying: true,
      );
      await _detachedPipPlaybackHandler?.call(true);
      return;
    }
    await _ensurePlayer().play();
    await _setAndroidBackgroundPlayback(true);
  }

  @override
  Future<void> pause() async {
    _playbackRequested = false;
    // A user pause during a temporary focus loss must win over the later
    // focus-gain callback; otherwise audio can unexpectedly resume.
    _resumeAfterAudioFocusGain = false;
    _lastObservedPosition = _player?.state.position ?? Duration.zero;
    _lastPlaybackProgressAt = DateTime.now();
    try {
      if (_nativePipActive) {
        await _nativePipChannel.invokeMethod<void>('setPlaying', false);
        return;
      }
      if (_detachedPipActive) {
        updateDetachedPictureInPicture(
          position: _snap.position,
          duration: _snap.duration,
          isPlaying: false,
        );
        await _detachedPipPlaybackHandler?.call(false);
        return;
      }
      await _ensurePlayer().pause();
      await _stopAndroidBackgroundPlayback();
    } finally {
      // Stop producing audio before handing focus to another app. Releasing
      // focus first can briefly overlap the next app with this player's tail.
      await _abandonAndroidAudioFocus();
    }
  }

  Future<void> _setAndroidBackgroundPlayback(bool playing) async {
    if (!Platform.isAndroid) return;
    try {
      await _backgroundPlaybackChannel.invokeMethod<void>(
        'setBackgroundPlayback',
        playing,
      );
    } catch (_) {
      // Foreground playback remains usable if the optional Android service
      // cannot be started (for example, on an older or restricted device).
    }
  }

  Future<void> _stopAndroidBackgroundPlayback() async {
    _androidBackgroundStopTimer?.cancel();
    _androidBackgroundStopTimer = null;
    await _setAndroidBackgroundPlayback(false);
  }

  void _updateAndroidBackgroundPlayback(bool playing) {
    if (!Platform.isAndroid) return;
    _androidBackgroundStopTimer?.cancel();
    _androidBackgroundStopTimer = null;
    if (playing || _playbackRequested || _resumeAfterAudioFocusGain) {
      unawaited(_setAndroidBackgroundPlayback(true));
      return;
    }
    // At EOF the playback request is cleared before the controller decides
    // whether to open another queue item or stop at the end. Let that
    // decision own the service transition; a queued track must inherit the
    // existing foreground service without a stop/start gap.
    if (_completedFired) return;

    // MPV reports playing=false just before completed=true at EOF. Keep the
    // Android foreground service alive through that event and the queue's
    // next-track load; stopping it immediately can prevent background restart.
    _androidBackgroundStopTimer = Timer(const Duration(seconds: 3), () {
      _androidBackgroundStopTimer = null;
      if (_snap.isPlaying ||
          _resumeAfterAudioFocusGain ||
          _completedFired ||
          _openingSource) {
        return;
      }
      unawaited(_setAndroidBackgroundPlayback(false));
    });
  }

  Future<bool> _requestAndroidAudioFocus() async {
    if (!Platform.isAndroid) return true;
    try {
      return await _androidAudioFocusChannel.invokeMethod<bool>('request') ??
          true;
    } catch (_) {
      // Playback should remain usable if Android focus handling is unavailable.
      return true;
    }
  }

  Future<void> _abandonAndroidAudioFocus() async {
    if (!Platform.isAndroid) return;
    try {
      await _androidAudioFocusChannel.invokeMethod<bool>('abandon');
    } catch (_) {
      // Playback teardown must not depend on the optional focus channel.
    }
  }

  Future<Object?> _handleAndroidAudioFocusCall(MethodCall call) async {
    if (call.method != 'focusChanged' || !Platform.isAndroid) return null;
    final change = (call.arguments as num?)?.toInt();
    if (change == null) return null;
    const focusGain = 1;
    const focusLoss = -1;
    const focusLossTransient = -2;
    if (change == focusLoss || change == focusLossTransient) {
      _resumeAfterAudioFocusGain =
          change == focusLossTransient && _playbackRequested;
      _playbackRequested = false;
      await _player?.pause();
      if (change == focusLoss) {
        await _stopAndroidBackgroundPlayback();
        await _abandonAndroidAudioFocus();
      }
    } else if (change == focusGain && _resumeAfterAudioFocusGain) {
      _resumeAfterAudioFocusGain = false;
      await play();
    }
    // Android applies its built-in ducking for transient duck requests.
    return null;
  }

  @override
  Future<void> seekTo(Duration pos) async {
    // Completion is latched per source to suppress duplicate mpv EOS events.
    // Clear that latch when seeking back into the media so repeat-one and
    // repeat-all with a single item can report the next completion too.
    if (_snap.duration <= Duration.zero ||
        pos < _snap.duration - const Duration(seconds: 1)) {
      _completedFired = false;
    }
    if (_nativePipActive) {
      await _nativePipChannel.invokeMethod<void>(
        'seekTo',
        (pos + _timelineOffsetDuration).inMicroseconds /
            Duration.microsecondsPerSecond,
      );
      return;
    }
    if (_detachedPipActive) {
      updateDetachedPictureInPicture(
        position: pos,
        duration: _snap.duration,
        isPlaying: _snap.isPlaying,
      );
      await _detachedPipSeekHandler?.call(pos);
      return;
    }
    final sourceMs = (pos.inMilliseconds + _timelineOffsetMs).clamp(0, 1 << 62);
    final endMs = _activeSource?.end?.inMilliseconds;
    final target = endMs == null ? sourceMs : sourceMs.clamp(0, endMs);
    await _ensurePlayer().seek(Duration(milliseconds: target));
    _lastObservedPosition = Duration(milliseconds: target);
    _lastPlaybackProgressAt = DateTime.now();
    _stallRecoveryAttempted = false;
  }

  @override
  void beginDetachedPictureInPicture() {
    _detachedPipActive = true;
  }

  @override
  void updateDetachedPictureInPicture({
    required Duration position,
    required Duration duration,
    required bool isPlaying,
    bool completed = false,
  }) {
    if (!_detachedPipActive) return;
    final maxMs = duration.inMilliseconds;
    final positionMs = position.inMilliseconds.clamp(
      0,
      maxMs > 0 ? maxMs : 1 << 62,
    );
    final snapshot = PlaybackSnapshot(
      position: Duration(milliseconds: positionMs),
      duration: duration,
      isPlaying: isPlaying,
      initialized: true,
      completed: completed,
    );
    _snap = snapshot;
    _positions.add(snapshot.position);
    _durations.add(snapshot.duration);
    _playing.add(snapshot.isPlaying);
    _snapCtrl.add(snapshot);
  }

  @override
  void setDetachedPictureInPictureSeekHandler(
    Future<void> Function(Duration position)? handler,
  ) {
    _detachedPipSeekHandler = handler;
  }

  @override
  void setDetachedPictureInPicturePlaybackHandler(
    Future<void> Function(bool playing)? handler,
  ) {
    _detachedPipPlaybackHandler = handler;
  }

  @override
  Future<void> endDetachedPictureInPicture() async {
    if (!_detachedPipActive) return;
    final latest = _snap;
    final source = _activeSource;
    _detachedPipSeekHandler = null;
    _detachedPipPlaybackHandler = null;
    _detachedPipActive = false;
    if (_player == null || source == null || !latest.initialized) return;

    // The host decoder can keep a stale native clock and renderer after the
    // detached window owned playback. Dispose it completely and create a
    // fresh player so returning from PiP restores both the clock and frames.
    final requestedPosition = latest.position + source.timelineOffset;
    final sourcePosition = source.end != null && requestedPosition > source.end!
        ? source.end!
        : requestedPosition;
    try {
      traceDetachedPip(
        'restore disposing stale host player at ${sourcePosition.inMilliseconds}',
      );
      await dispose();
      await load(
        PlaybackSource(
          mediaId: source.mediaId,
          uri: source.uri,
          start: sourcePosition,
          end: source.end,
          timelineOffset: source.timelineOffset,
          pipArtworkPath: source.pipArtworkPath,
        ),
        autoplay: false,
      );
      await _player?.pause();
      traceDetachedPip('restore created fresh host player');
    } catch (error) {
      debugPrint('media_kit: fresh host restore failed: $error');
      rethrow;
    }
  }

  @override
  Future<void> setSpeed(double speed) async {
    _rate = speed;
    if (_nativePipActive) {
      await _nativePipChannel.invokeMethod<void>('setRate', {
        'rate': speed,
        'playing': _snap.isPlaying,
      });
      return;
    }
    await _ensurePlayer().setRate(speed);
  }

  @override
  Future<void> setPlaybackRate(double rate) => setSpeed(rate);

  @override
  Future<void> setVolume(double volume) async {
    _volume = volume.clamp(0.0, 1.0);
    final p = _player;
    if (p != null) await p.setVolume(_volume * 100);
  }

  @override
  double get volume => _volume;

  @override
  Future<void> setVideoTrackEnabled(bool enabled) async {
    final p = _player;
    if (p != null) {
      // Toggle mpv video track: 'no' disables decoding, 'auto' selects default track
      await p.setVideoTrack(
        enabled ? mk.VideoTrack.auto() : mk.VideoTrack.no(),
      );
    }
  }

  @override
  Future<ui.Image?> captureAmbientFrame({
    Rect? aperture,
    double spread = 1,
    double depth = 1,
    double softness = 1,
  }) async {
    ui.Image? image;
    try {
      // media_kit's macOS screenshot API runs `screenshot-raw` against mpv
      // from a Dart worker. Crash reports show mpv aborting in its swscale
      // configuration path, so use Flutter's rendered surface capture instead
      // of risking a process-wide abort from an optional ambient effect.
      image = await _ambientFrameSource?.call();
      if (image == null) return null;
      var pixels = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      // Android may composite the decoder texture outside the RepaintBoundary.
      // In that case Flutter captures the black backing layer and the ambient
      // effect appears absent even though the video is visible. Use mpv's
      // native snapshot only for that empty Android capture. Keep the regular
      // lightweight Flutter capture on other platforms and for real dark
      // frames.
      if (Platform.isAndroid &&
          pixels != null &&
          _ambientCaptureLooksBlack(pixels)) {
        image.dispose();
        image = await _captureAndroidAmbientFrame();
        pixels = await image?.toByteData(format: ui.ImageByteFormat.rawRgba);
      }
      final capturedImage = image;
      if (pixels == null || capturedImage == null) return null;
      final sampled = sampleAmbientEdges(
        pixels.buffer.asUint8List(pixels.offsetInBytes, pixels.lengthInBytes),
        capturedImage.width,
        capturedImage.height,
      );
      final previous = _previousAmbientEdges;
      final smoothed = previous == null
          ? sampled
          : updateAmbientEdges(previous, sampled);
      final geometry = (aperture, spread, depth, softness);
      if (identical(previous, smoothed) && _ambientGeometry == geometry) {
        return null;
      }
      final frame = await renderAmbientGlow(
        smoothed,
        aperture: aperture,
        spread: spread,
        depth: depth,
        softness: softness,
        // This field is enlarged to the window and blurred by Flutter. A
        // 240×135 render keeps the gradients smooth while cutting per-frame
        // pixel work by about 44% compared with 320×180.
        renderWidth: 240,
        renderHeight: 135,
      );
      _previousAmbientEdges = smoothed;
      _ambientGeometry = geometry;
      // Ambient light belongs outside the rendered video only. Keep the
      // sampled frame out of the video texture so no picture or letterbox
      // pixels can be washed over by a foreground overlay.
      _replaceAmbientMatteFrame(null);
      return frame;
    } catch (_) {
      return null;
    } finally {
      image?.dispose();
    }
  }

  bool _ambientCaptureLooksBlack(ByteData pixels) {
    final bytes = pixels.buffer.asUint8List(
      pixels.offsetInBytes,
      pixels.lengthInBytes,
    );
    if (bytes.length < 4) return true;
    var samples = 0;
    var visibleSamples = 0;
    for (var offset = 0; offset + 3 < bytes.length; offset += 64) {
      samples++;
      if (bytes[offset] > 16 ||
          bytes[offset + 1] > 16 ||
          bytes[offset + 2] > 16) {
        visibleSamples++;
      }
    }
    return samples > 0 && visibleSamples / samples < 0.015;
  }

  Future<ui.Image?> _captureAndroidAmbientFrame() async {
    try {
      final bytes = await _player?.screenshot(format: 'image/jpeg');
      if (bytes == null || bytes.isEmpty) return null;
      final codec = await ui.instantiateImageCodec(bytes, targetWidth: 480);
      try {
        return (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
    } catch (_) {
      return null;
    }
  }

  @override
  void setAmbientFrameSource(Future<ui.Image?> Function()? capture) {
    _ambientFrameSource = capture;
  }

  @override
  Future<void> setVideoOutputSize({int? width, int? height}) async {
    // media_kit_video does not support changing output dimensions on Android.
    // The system owns the output size for native mobile PiP as well.
    if (Platform.isAndroid || Platform.isIOS) return;
    final controller = _vc;
    if (controller == null) return;
    try {
      await controller.platform.future;
      await controller.setSize(width: width, height: height);
    } catch (_) {
      // Keep PiP usable if a renderer does not support output resizing.
    }
  }

  @override
  bool get supportsPictureInPicture {
    // macOS PiP is owned by the detached Flutter window. Keep the legacy
    // AVKit implementation unreachable so callers cannot start system PiP.
    return false;
  }

  @override
  String? get pictureInPictureFailure => _pictureInPictureFailure;

  @override
  Future<bool> enterPictureInPicture({
    double? aspectRatio,
    String? artworkPath,
    Rect? sourceRect,
  }) async {
    if (Platform.isMacOS) return false;
    // Starting PiP is idempotent. Do not turn an already-visible PiP window
    // off just because the toolbar action is invoked again.
    if (_nativePipActive) return true;
    if (_activeSource == null) return false;
    _pictureInPictureFailure = null;
    final wasPlaying = _snap.isPlaying;
    try {
      final source = _activeSource!;
      final sourcePath = _localPath(source.uri);
      final isWebM = sourcePath.toLowerCase().endsWith('.webm');
      if (artworkPath != null) {
        final audioExtension = sourcePath.split('.').last.toLowerCase();
        final forceAac = !const {
          'aac',
          'm4a',
          'mp4',
          'mov',
          'mp3',
        }.contains(audioExtension);
        var stillMovie = await PipArtworkMovie.prepare(
          mediaId: source.mediaId,
          artworkPath: artworkPath,
          audioPath: sourcePath,
          trimEndMs: source.end?.inMilliseconds,
          forceAac: forceAac,
        );
        if (wasPlaying) await pause();
        var started = await _startNativePip(
          stillMovie,
          wasPlaying,
          sourceRect: sourceRect,
        );
        if (!started && !forceAac) {
          stillMovie = await PipArtworkMovie.prepare(
            mediaId: source.mediaId,
            artworkPath: artworkPath,
            audioPath: sourcePath,
            trimEndMs: source.end?.inMilliseconds,
            forceAac: true,
          );
          started = await _startNativePip(
            stillMovie,
            wasPlaying,
            sourceRect: sourceRect,
          );
        }
        if (!started) {
          if (wasPlaying) await play();
          return false;
        }
        _nativePipActive = true;
        _nativePipUsesWebKit = false;
        return true;
      }
      if (isWebM) {
        final videoCodec = await _videoCodec(sourcePath);
        if (videoCodec == 'av1') {
          // AVPlayer cannot open the WebM container, but Apple Silicon with
          // AV1 hardware decode can play AV1 in MP4. Remux the video stream
          // without decoding/re-encoding it, converting only Opus audio to
          // AAC, then hand the compatible file to system PiP.
          final pipUri = await _pictureInPictureSource(source);
          if (wasPlaying) await pause();
          final started = await _startNativePip(
            pipUri,
            wasPlaying,
            sourceRect: sourceRect,
          );
          if (started) {
            _nativePipActive = true;
            _nativePipUsesWebKit = false;
            return true;
          }
          // Older Macs without AV1 hardware decode may still play the source
          // through WebKit. Try that route without starting a long transcode.
          final webKitStarted = await _startWebKitPip(source, wasPlaying);
          if (webKitStarted) {
            _nativePipActive = true;
            _nativePipUsesWebKit = true;
            return true;
          }
          if (wasPlaying) await play();
          return false;
        }

        // Start the original WebM in the system WebKit PiP player first. A
        // full-file transcode can take a minute and must never block the
        // user's PiP button. Use a prior conversion only as a fast fallback.
        final started = await _startWebKitPip(source, wasPlaying);
        if (started) {
          _nativePipActive = true;
          _nativePipUsesWebKit = true;
          return true;
        }
        final cached = await _cachedPictureInPictureSource(source);
        if (cached == null) {
          if (wasPlaying) await play();
          return false;
        }
        if (wasPlaying) await pause();
        final startedCached = await _startNativePip(
          cached,
          wasPlaying,
          sourceRect: sourceRect,
        );
        if (!startedCached && wasPlaying) await play();
        if (startedCached) _nativePipActive = true;
        return startedCached;
      }

      var pipUri = await _pictureInPictureSource(source);
      if (wasPlaying) await pause();
      var started = await _startNativePip(
        pipUri,
        wasPlaying,
        sourceRect: sourceRect,
      );
      if (!started && Platform.isMacOS) {
        final converted = await _pictureInPictureSource(source, force: true);
        if (converted != pipUri) {
          pipUri = converted;
          if (wasPlaying) await pause();
          started = await _startNativePip(
            pipUri,
            wasPlaying,
            sourceRect: sourceRect,
          );
        }
      }
      if (!started) {
        if (wasPlaying) await play();
        return false;
      }
      _nativePipActive = true;
      _nativePipUsesWebKit = false;
      return true;
    } catch (error) {
      _pictureInPictureFailure = error.toString();
      if (wasPlaying) await play();
      return false;
    }
  }

  String _localPath(String uri) {
    final parsed = Uri.tryParse(uri);
    return parsed?.scheme == 'file' ? parsed!.toFilePath() : uri;
  }

  Future<bool> _startNativePip(
    String uri,
    bool playing, {
    Rect? sourceRect,
  }) async {
    final sourceRectMap = sourceRect == null
        ? null
        : <String, double>{
            'left': sourceRect.left,
            'top': sourceRect.top,
            'width': sourceRect.width,
            'height': sourceRect.height,
          };
    final arguments = <String, Object?>{
      'playing': playing,
      'uri': uri,
      'position':
          _sourcePosition.inMicroseconds / Duration.microsecondsPerSecond,
      'duration':
          _sourceDuration.inMicroseconds / Duration.microsecondsPerSecond,
      'rate': _rate,
    };
    if (sourceRectMap != null) arguments['sourceRect'] = sourceRectMap;
    final started =
        await _nativePipChannel.invokeMethod<bool>('start', arguments) ?? false;
    if (!started) {
      _pictureInPictureFailure = await _nativePipChannel.invokeMethod<String>(
        'lastStartFailure',
      );
    }
    return started;
  }

  Future<bool> _startWebKitPip(PlaybackSource source, bool playing) async {
    if (playing) await pause();
    return await _nativePipChannel.invokeMethod<bool>('startWebKit', {
          'uri': source.uri,
          'playing': playing,
          'position':
              _sourcePosition.inMicroseconds / Duration.microsecondsPerSecond,
          'duration':
              _sourceDuration.inMicroseconds / Duration.microsecondsPerSecond,
          'rate': _rate,
        }) ??
        false;
  }

  Future<String?> _videoCodec(String path) async {
    final session = await FFprobeKit.executeWithArguments([
      '-v',
      'error',
      '-select_streams',
      'v:0',
      '-show_entries',
      'stream=codec_name',
      '-of',
      'default=noprint_wrappers=1:nokey=1',
      path,
    ]);
    if (!ReturnCode.isSuccess(await session.getReturnCode())) return null;
    return (await session.getOutput())?.trim().split(RegExp(r'\r?\n')).first;
  }

  Future<String?> _cachedPictureInPictureSource(PlaybackSource source) async {
    if (!Platform.isMacOS) return null;
    final sourcePath = _localPath(source.uri);
    final input = File(sourcePath);
    if (!await input.exists()) return null;
    final stat = await input.stat();
    final cacheDir = Directory(
      '${(await getTemporaryDirectory()).path}/yureru_pip',
    );
    final safeId = source.mediaId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    for (final suffix in ['_av1.mp4', '_vtp.mp4', '_vt.mp4']) {
      final candidate = File(
        '${cacheDir.path}/${safeId}_${stat.size}_${stat.modified.millisecondsSinceEpoch}$suffix',
      );
      final valid = suffix == '_av1.mp4'
          ? await _isValidAv1PipMp4(candidate)
          : await _isValidPipMp4(candidate);
      if (valid) return candidate.path;
    }
    return null;
  }

  Future<String> _pictureInPictureSource(
    PlaybackSource source, {
    bool force = false,
  }) async {
    if (!Platform.isMacOS) return source.uri;
    final uri = Uri.tryParse(source.uri);
    final sourcePath = uri?.scheme == 'file' ? uri!.toFilePath() : source.uri;
    if (!force && !sourcePath.toLowerCase().endsWith('.webm')) {
      return source.uri;
    }

    final input = File(sourcePath);
    if (!await input.exists()) return source.uri;
    final stat = await input.stat();
    final remuxAv1 =
        !force &&
        sourcePath.toLowerCase().endsWith('.webm') &&
        await _videoCodec(sourcePath) == 'av1';
    final cacheDir = Directory(
      '${(await getTemporaryDirectory()).path}/yureru_pip',
    );
    await cacheDir.create(recursive: true);
    final safeId = source.mediaId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    final outputSuffix = remuxAv1 ? '_av1.mp4' : '_vtp.mp4';
    final output = File(
      '${cacheDir.path}/${safeId}_${stat.size}_${stat.modified.millisecondsSinceEpoch}$outputSuffix',
    );
    final validOutput = remuxAv1
        ? await _isValidAv1PipMp4(output)
        : await _isValidPipMp4(output);
    if (validOutput) return output.path;
    if (await output.exists()) await output.delete();

    // Never let AVPlayer see an MP4 while FFmpeg is still writing it. A
    // partially written MP4 can contain megabytes of media data but no moov
    // index, and is otherwise easy to mistake for a completed conversion.
    final temporaryOutput = File(
      '${cacheDir.path}/${safeId}_${stat.size}_${stat.modified.millisecondsSinceEpoch}$outputSuffix.partial.mp4',
    );
    if (await temporaryOutput.exists()) await temporaryOutput.delete();

    final arguments = remuxAv1
        ? <String>[
            '-hide_banner',
            '-y',
            '-i',
            sourcePath,
            '-map',
            '0:v:0',
            '-map',
            '0:a:0?',
            '-sn',
            '-dn',
            '-c:v',
            'copy',
            '-tag:v',
            'av01',
            '-c:a',
            'aac',
            '-b:a',
            '192k',
            '-movflags',
            '+faststart',
            temporaryOutput.path,
          ]
        : <String>[
            '-hide_banner',
            '-y',
            '-i',
            sourcePath,
            '-map',
            '0:v:0',
            '-map',
            '0:a:0?',
            '-sn',
            '-dn',
            '-vf',
            'scale=w=1280:h=1280:force_original_aspect_ratio=decrease:force_divisible_by=2',
            '-fps_mode',
            'passthrough',
            '-c:v',
            'h264_videotoolbox',
            '-b:v',
            '1800k',
            '-tag:v',
            'avc1',
            '-pix_fmt',
            'yuv420p',
            '-c:a',
            'aac',
            '-b:a',
            '192k',
            '-movflags',
            '+faststart',
            temporaryOutput.path,
          ];
    final session = await FFmpegKit.executeWithArguments(arguments);
    if (!ReturnCode.isSuccess(await session.getReturnCode()) ||
        !(remuxAv1
            ? await _isValidAv1PipMp4(temporaryOutput)
            : await _isValidPipMp4(temporaryOutput))) {
      try {
        await temporaryOutput.delete();
      } catch (_) {}
      throw StateError('Could not prepare this video for macOS system PiP.');
    }

    await temporaryOutput.rename(output.path);
    return output.path;
  }

  Future<bool> _isValidPipMp4(File file) async {
    if (!await file.exists() || await file.length() == 0) return false;
    final session = await FFprobeKit.executeWithArguments([
      '-v',
      'error',
      '-select_streams',
      'v:0',
      '-show_entries',
      'stream=codec_name,codec_tag_string',
      '-of',
      'csv=p=0',
      file.path,
    ]);
    final output = (await session.getOutput())?.trim() ?? '';
    return ReturnCode.isSuccess(await session.getReturnCode()) &&
        output
            .split(RegExp(r'\r?\n'))
            .any((line) => line.trim() == 'h264,avc1');
  }

  Future<bool> _isValidAv1PipMp4(File file) async {
    if (!await file.exists() || await file.length() == 0) return false;
    final session = await FFprobeKit.executeWithArguments([
      '-v',
      'error',
      '-select_streams',
      'v:0',
      '-show_entries',
      'stream=codec_name,codec_tag_string',
      '-of',
      'csv=p=0',
      file.path,
    ]);
    final output = (await session.getOutput())?.trim() ?? '';
    return ReturnCode.isSuccess(await session.getReturnCode()) &&
        output.split(RegExp(r'\r?\n')).any((line) => line.trim() == 'av1,av01');
  }

  Future<dynamic> _handleNativePipCall(MethodCall call) async {
    switch (call.method) {
      case 'playRequested':
        await play();
        break;
      case 'pauseRequested':
        await pause();
        break;
      case 'seekRequested':
        final seconds = (call.arguments as num?)?.toDouble();
        if (seconds != null && seconds.isFinite) {
          final current =
              _sourcePosition.inMicroseconds / Duration.microsecondsPerSecond;
          final duration =
              _sourceDuration.inMicroseconds / Duration.microsecondsPerSecond;
          final target = (current + seconds).clamp(
            0.0,
            duration > 0 ? duration : double.infinity,
          );
          await _ensurePlayer().seek(
            Duration(
              microseconds: (target * Duration.microsecondsPerSecond).round(),
            ),
          );
        }
        break;
      case 'stopped':
        _nativePipActive = false;
        _nativePipUsesWebKit = false;
        final state = call.arguments is Map
            ? Map<String, dynamic>.from(call.arguments as Map)
            : const <String, dynamic>{};
        final position = (state['position'] as num?)?.toDouble();
        if (position != null && position.isFinite) {
          await _ensurePlayer().seek(
            Duration(
              microseconds: (position * Duration.microsecondsPerSecond).round(),
            ),
          );
        }
        if (state['playing'] == true) await play();
        break;
      case 'completed':
        _fireCompleted(authoritativeEvent: true);
        break;
      case 'positionUpdated':
        final state = call.arguments is Map
            ? Map<String, dynamic>.from(call.arguments as Map)
            : const <String, dynamic>{};
        final seconds = (state['position'] as num?)?.toDouble();
        if (seconds != null && seconds.isFinite) {
          final position = Duration(
            microseconds: (seconds * Duration.microsecondsPerSecond).round(),
          );
          final durationSeconds = (state['duration'] as num?)?.toDouble();
          final duration = durationSeconds != null && durationSeconds.isFinite
              ? Duration(
                  microseconds:
                      (durationSeconds * Duration.microsecondsPerSecond)
                          .round(),
                )
              : _snap.duration;
          _positions.add(position);
          _playing.add(state['playing'] == true);
          _snap = PlaybackSnapshot(
            position: position,
            duration: duration,
            isPlaying: state['playing'] == true,
            initialized: true,
          );
          _snapCtrl.add(_snap);
        }
        break;
      case 'playbackStateChanged':
        // The native PiP surface is the active audio/video player. Starting
        // the in-app player here would play the same track a second time.
        final playing = call.arguments == true;
        _playing.add(playing);
        _snap = PlaybackSnapshot(
          position: _snap.position,
          duration: _snap.duration,
          isPlaying: playing,
          initialized: true,
          completed: false,
        );
        _snapCtrl.add(_snap);
        break;
    }
    return null;
  }

  @override
  Stream<Duration> get positionStream => _positions.stream;
  @override
  Stream<Duration> get durationStream => _durations.stream;
  @override
  Stream<bool> get playingStream => _playing.stream;
  @override
  Stream<void> get completedStream => _completedCtrl.stream;
  @override
  PlaybackSnapshot get snapshot => _snap;

  @override
  Future<PlaybackSnapshot> readCurrentSnapshot() async {
    if (_detachedPipActive) return _snap;
    final player = _player;
    if (player == null || !_snap.initialized) return _snap;
    final state = player.state;
    return PlaybackSnapshot(
      position: _toTimelinePosition(state.position),
      duration: _toTimelineDuration(state.duration) > Duration.zero
          ? _toTimelineDuration(state.duration)
          : _snap.duration,
      isPlaying: state.playing,
      initialized: true,
      completed: _snap.completed,
    );
  }

  @override
  Stream<PlaybackSnapshot> get snapshots => _snapCtrl.stream;
  @override
  double? get videoAspectRatio {
    final state = _player?.state;
    // `aspect` is already the display aspect ratio. Applying the demuxer's
    // rotation again turns landscape sources into portrait PiP windows even
    // though media_kit_video still renders them landscape.
    final displayAspect = state?.videoParams.aspect;
    if (displayAspect != null && displayAspect.isFinite && displayAspect > 0) {
      return displayAspect;
    }
    final width = state?.width;
    final height = state?.height;
    if (width != null && height != null && width > 0 && height > 0) {
      return width / height;
    }
    return null;
  }

  @override
  Size? get videoSize {
    final state = _player?.state;
    final width = state?.width;
    final height = state?.height;
    if (width == null || height == null || width <= 0 || height <= 0) {
      return null;
    }
    return Size(width.toDouble(), height.toDouble());
  }

  @override
  Future<Size?> readVideoSize() async {
    final current = videoSize;
    if (current != null) return current;
    final source = _activeSource;
    if (source == null || source.isNetwork) return null;
    try {
      final session = await FFprobeKit.executeWithArguments([
        '-v',
        'error',
        '-select_streams',
        'v:0',
        '-show_entries',
        'stream=width,height',
        '-of',
        'csv=s=x:p=0',
        _localPath(source.uri),
      ]);
      if (!ReturnCode.isSuccess(await session.getReturnCode())) return null;
      final values = (await session.getOutput())?.trim().split('x');
      if (values == null || values.length != 2) return null;
      final width = double.tryParse(values[0]);
      final height = double.tryParse(values[1]);
      if (width == null || height == null || width <= 0 || height <= 0) {
        return null;
      }
      return Size(width, height);
    } catch (_) {
      return null;
    }
  }

  @override
  ValueListenable<ui.Image?> get ambientMatteFrameListenable =>
      _ambientMatteFrame;

  void _replaceAmbientMatteFrame(ui.Image? image) {
    final previous = _ambientMatteFrame.value;
    if (identical(previous, image)) return;
    _ambientMatteFrame.value = image;
    if (previous != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => previous.dispose());
    }
  }

  @override
  Widget buildVideoView({Key? key, BoxFit fit = BoxFit.contain}) {
    final p = _ensurePlayer();
    _vc ??= mkv.VideoController(p);
    return mkv.Video(
      key: key,
      controller: _vc!,
      fit: fit,
      controls: mkv.NoVideoControls,
      // Android background playback is kept alive by the media playback
      // foreground service. media_kit_video pauses its player on lifecycle
      // pause by default, which cancels playback as soon as Home is pressed.
      pauseUponEnteringBackgroundMode: !Platform.isAndroid,
    );
  }

  @override
  Stream<dynamic> get events => snapshots;
  @override
  PlaybackSnapshot get last => snapshot;
  @override
  void Function()? get onEnded => _onEnded;
  @override
  set onEnded(void Function()? cb) => _onEnded = cb;

  @override
  Future<void> dispose() async {
    _stallWatchdog.cancel();
    if (_nativePipActive) {
      _nativePipActive = false;
      try {
        await _nativePipChannel.invokeMethod<void>('stop');
      } catch (_) {
        // App shutdown must still release the normal playback engine.
      }
    }
    await _player?.pause();
    await _stopAndroidBackgroundPlayback();
    await _abandonAndroidAudioFocus();
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    await _player?.dispose();
    _player = null;
    _vc = null;
    _replaceAmbientMatteFrame(null);
    // NOTE: snapshot/completed controllers stay open — the engine lives as a
    // singleton via provider for the whole app lifetime. Closing them here
    // would break any later load() with "add after close".
  }

  @override
  Future<void> shutdown() => dispose();
}
