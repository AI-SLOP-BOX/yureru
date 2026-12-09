import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../app_state.dart';
import '../data/session.dart';
import '../platform/desktop_pip_platform.dart';
import '../platform/desktop_pip_window.dart';
import '../domain/models.dart';
import 'playback_engine.dart';
import 'sleep_timer_provider.dart';

/// UI-agnostic controller: Playlist -> yureru Queue -> current Media ID ->
/// engine.load ONE item. Owns auto-advance (completed -> next).
/// Operable from audio_service later (no BuildContext, no widgets).
class PlaybackController {
  final Ref ref;
  bool _hooked = false;
  double _lastAudibleVolume = 1;
  DateTime _lastPosSave = DateTime.fromMillisecondsSinceEpoch(0);
  Future<void> _positionWrites = Future<void>.value();
  Future<void> _openOperations = Future<void>.value();
  int _openGeneration = 0;
  String? _positionSaveId;

  /// Media id currently loaded in the engine (for position bookkeeping).
  String? _loadedId;
  String? _loadedSourceUri;
  PlayerViewMode? _loadedViewMode;
  int _loadedTimelineOffsetMs = 0;
  int _loadedTrimEndMs = 0;
  bool _loadedViewSyncEnabled = false;
  int _loadedVideoSyncPositionMs = 0;
  int _loadedArtworkSyncPositionMs = 0;
  final Set<String> _openingIds = {};

  PlaybackController(this.ref) {
    if (engine.volume > 0) _lastAudibleVolume = engine.volume;
    _hookCompleted();
    _hookPositionSaver();
  }

  PlaybackEngine get engine => ref.read(engineProvider);

  /// ID whose source is currently loaded. The detached PiP sync waits for
  /// this to catch up with the queue before sending a new track's position.
  String? get loadedMediaId => _loadedId;

  Future<void> setVolume(double volume) async {
    final value = volume.clamp(0.0, 1.0).toDouble();
    if (value > 0) _lastAudibleVolume = value;
    ref.read(volumeProvider.notifier).state = value;
    if (supportsDetachedDesktopPip &&
        ref.read(pictureInPictureProvider) &&
        DesktopPipWindowBridge.instance.isOpen) {
      await engine.setVolume(0);
      await DesktopPipWindowBridge.instance.setVolume(value);
    } else {
      await engine.setVolume(value);
    }
  }

  /// Shared across layouts, so leaving a muted view preserves the restore level.
  Future<void> toggleMute() =>
      setVolume(ref.read(volumeProvider) == 0 ? _lastAudibleVolume : 0);

  void _hookCompleted() {
    if (_hooked) return;
    _hooked = true;
    // Engine is a singleton; hook once. Engines may fire both
    // completedStream and onEnded — _onEnded debounces.
    engine.completedStream.listen((_) => _onEnded(), onError: (_) {});
    // Legacy callback path (engines that use onEnded instead of stream).
    engine.onEnded = () => _onEnded();
  }

  DateTime _lastEnded = DateTime.fromMillisecondsSinceEpoch(0);

  /// Periodically remember the active video's position so a restart resumes
  /// mid-video. Switching videos clears this resume point; pausing and app exit
  /// still save it.
  void _hookPositionSaver() {
    engine.snapshots.listen((snap) {
      if (!snap.isPlaying || !snap.initialized) return;
      final id = _loadedId ?? ref.read(queueProvider).currentId;
      if (id == null || id != _positionSaveId) return;
      final ms = _videoTimelinePositionMs(id, snap.position.inMilliseconds);
      if (ms < 3000) return;
      final now = DateTime.now();
      if (now.difference(_lastPosSave).inSeconds < 10) return;
      _lastPosSave = now;
      unawaited(
        _queuePositionWrite(() async {
          if (_positionSaveId != id) return;
          await ref.read(sessionStoreProvider).savePosition(id, ms);
        }),
      );
    }, onError: (_) {});
  }

  void saveCurrentPosition() => unawaited(_saveNow());

  Future<void> _saveNow() async {
    final id = _loadedId ?? ref.read(queueProvider).currentId;
    final ms = _videoTimelinePositionMs(
      id,
      engine.snapshot.position.inMilliseconds,
    );
    if (id == null || ms < 3000 || id != _positionSaveId) return;
    await _queuePositionWrite(() async {
      if (_positionSaveId != id) return;
      await ref.read(sessionStoreProvider).savePosition(id, ms);
    });
  }

  Future<void> _queuePositionWrite(Future<void> Function() write) {
    final next = _positionWrites.then((_) async {
      try {
        await write();
      } catch (_) {}
    });
    _positionWrites = next;
    return next;
  }

  int _videoTimelinePositionMs(String? id, int viewPositionMs) {
    if (id == null || _loadedId != id || _loadedViewMode == null) {
      return viewPositionMs;
    }
    if (_loadedViewSyncEnabled) {
      return viewPositionMs + _loadedVideoSyncPositionMs;
    }
    if (_loadedViewMode != PlayerViewMode.image) return viewPositionMs;
    return viewPositionMs + _loadedTimelineOffsetMs;
  }

  int _viewAnchorMs(MediaItem media, PlayerViewMode mode) {
    return media.playbackAnchorMs(artwork: mode == PlayerViewMode.image);
  }

  Future<void> pauseAndRemember() async {
    if (engine.snapshot.initialized) await engine.pause();
    await _saveNow();
  }

  Future<void> prepareForAppExit() async {
    await _saveNow();
    if (engine.snapshot.initialized) await engine.pause();
    await engine.shutdown();
  }

  /// End-of-track handler honoring repeat mode. Debounced because some engines
  /// fire both completedStream and onEnded for the same completion.
  Future<void> _onEnded() async {
    final now = DateTime.now();
    if (now.difference(_lastEnded).inMilliseconds < 400) return;
    _lastEnded = now;
    final endedId = ref.read(queueProvider).currentId;
    final sleep = await ref
        .read(sleepTimerProvider.notifier)
        .trackEnded(endedId);
    if (endedId != null) {
      await ref.read(sessionStoreProvider).clearPosition(endedId);
    }
    if (sleep) return;
    // Sleep-timer and position persistence are asynchronous. The user may
    // change repeat mode (or select another item) while they are pending, so
    // make the end-of-track decision from the latest queue state.
    final q = ref.read(queueProvider);
    if (q.currentId != endedId) return;
    if (q.repeat == 'one') {
      try {
        await engine.seekTo(Duration.zero);
        await engine.play();
      } catch (_) {
        await openCurrent();
      }
      return;
    }
    if (q.repeat == 'off' &&
        q.queue.isNotEmpty &&
        q.index >= q.queue.length - 1) {
      await engine.pause();
      return;
    }
    await playNext();
    // A one-item queue (or adjacent duplicate entries) can advance to the
    // same media ID. openCurrent then intentionally keeps the loaded source,
    // so explicitly rewind the active player after the end event.
    if (endedId != null && ref.read(queueProvider).currentId == endedId) {
      await engine.seekTo(Duration.zero);
      await engine.play();
    }
  }

  Future<void> startPlaylist(String playlistId, {required bool shuffle}) async {
    final lib = ref.read(libraryProvider);
    final pl = lib.playlistById(playlistId);
    if (pl == null || pl.mediaIds.isEmpty) return;
    ref
        .read(queueProvider.notifier)
        .start(pl.mediaIds, playlistId: playlistId, shuffle: shuffle);
    await openCurrent();
  }

  Future<void> openCurrent({bool usePreferredViewMode = true}) {
    final generation = ++_openGeneration;
    final operation = _openOperations.then(
      (_) => _openCurrentImpl(
        generation,
        usePreferredViewMode: usePreferredViewMode,
      ),
    );
    _openOperations = operation.then<void>((_) {}, onError: (_, _) {});
    return operation;
  }

  Future<void> _openCurrentImpl(
    int generation, {
    bool usePreferredViewMode = true,
  }) async {
    final viewNotifier = ref.read(playerViewModeProvider.notifier);
    await viewNotifier.ready;
    if (generation != _openGeneration) return;
    final q = ref.read(queueProvider);
    final lib = ref.read(libraryProvider);
    final id = q.currentId;
    if (id == null) return;
    final m = lib.byId(id);
    if (m == null) {
      // Library entry vanished (deleted) but queue still holds the id:
      // drop it and advance instead of silently keeping old playback.
      ref.read(queueProvider.notifier).removeId(id);
      final next = ref.read(queueProvider);
      if (next.hasCurrent && next.currentId != id) {
        await _openCurrentImpl(generation);
      } else {
        await engine.pause();
      }
      return;
    }
    final desiredMode = usePreferredViewMode
        ? viewNotifier.preferred
        : ref.read(playerViewModeProvider);
    final effectiveMode = switch (m.viewAvailability) {
      MediaViewAvailability.both => desiredMode,
      MediaViewAvailability.mediaOnly => PlayerViewMode.media,
      MediaViewAvailability.artworkOnly => PlayerViewMode.image,
    };
    viewNotifier.setEffective(effectiveMode);
    final isArtworkView = effectiveMode == PlayerViewMode.image;
    // Queue taps can arrive through both the row and its play affordance.
    // Do not open the same media twice while its first load is still running.
    if (_loadedId == id && engine.snapshot.initialized) {
      await syncCurrentViewSource();
      return;
    }
    if (!_openingIds.add(id)) return;
    try {
      await ref.read(audioSettingsProvider.notifier).ready;
      if (generation != _openGeneration) return;
      // Push rate first so engine.load() opens with the right speed.
      await engine.setPlaybackRate(q.speed);
      if (generation != _openGeneration) return;
      await engine.setVideoTrackEnabled(
        ref.read(playerViewModeProvider) == PlayerViewMode.media &&
            !(supportsDetachedDesktopPip && ref.read(pictureInPictureProvider)),
      );
      if (generation != _openGeneration) return;
      final switchingMedia = _loadedId != id;
      if (switchingMedia) {
        // A resume point is useful only for the currently selected video.
        // Invalidate queued writes from the old source before clearing storage
        // so a delayed position tick cannot bring the old point back.
        _positionSaveId = id;
        await _queuePositionWrite(() async {
          final store = ref.read(sessionStoreProvider);
          await store.clearAllPositions();
          await store.markActiveMedia(id);
        });
        if (generation != _openGeneration) return;
      }
      final sourceMedia = _sourceMediaForView(m);
      final videoStart = switchingMedia
          ? null
          : await _savedStart(id, m.durationMs);
      if (generation != _openGeneration) return;
      var start = videoStart ?? Duration.zero;
      var timelineOffset = Duration.zero;
      if (m.viewSyncEnabled) {
        final mode = ref.read(playerViewModeProvider);
        final videoAnchorMs = m.videoSyncPositionMs;
        final modeAnchorMs = _viewAnchorMs(m, mode);
        final elapsedMs = videoStart == null
            ? 0
            : (videoStart.inMilliseconds - videoAnchorMs).clamp(0, 1 << 62);
        start = Duration(milliseconds: modeAnchorMs + elapsedMs);
        timelineOffset = Duration(milliseconds: modeAnchorMs);
      } else if (ref.read(playerViewModeProvider) == PlayerViewMode.image) {
        timelineOffset = Duration(milliseconds: m.artworkAudioOffsetMs);
        start = Duration(
          milliseconds:
              (start.inMilliseconds - m.artworkAudioOffsetMs).clamp(
                0,
                1 << 62,
              ) +
              m.artworkAudioOffsetMs,
        );
        final sourceDurationMs = sourceMedia.durationMs;
        if (sourceDurationMs != null &&
            start.inMilliseconds >= sourceDurationMs) {
          start = Duration(
            milliseconds: sourceDurationMs > 500 ? sourceDurationMs - 500 : 0,
          );
        }
      }
      try {
        if (generation != _openGeneration) return;
        await engine.load(
          PlaybackSource(
            mediaId: id,
            uri: sourceMedia.localPath,
            start: start,
            timelineOffset: timelineOffset,
            end: isArtworkView && m.artworkAudioEndMs > 0
                ? Duration(milliseconds: m.artworkAudioEndMs)
                : null,
            pipArtworkPath: isArtworkView
                ? m.artworkPath ?? m.thumbnailPath
                : null,
          ),
          autoplay: true,
        );
        _loadedId = id;
        _loadedSourceUri = sourceMedia.localPath;
        _loadedViewMode = ref.read(playerViewModeProvider);
        _loadedTimelineOffsetMs = timelineOffset.inMilliseconds;
        _loadedTrimEndMs = isArtworkView ? m.artworkAudioEndMs : 0;
        _loadedViewSyncEnabled = m.viewSyncEnabled;
        _loadedVideoSyncPositionMs = m.videoSyncPositionMs;
        _loadedArtworkSyncPositionMs = m.artworkSyncPositionMs;
        _positionSaveId = id;
        if (generation != _openGeneration) return;
        await _recordPlayback(id);
        if (generation != _openGeneration) return;
        await _syncDetachedPipSource(m);
      } catch (_) {
        if (generation != _openGeneration) return;
        if (sourceMedia.localPath != m.localPath) {
          try {
            if (generation != _openGeneration) return;
            await engine.load(
              PlaybackSource(
                mediaId: id,
                uri: m.localPath,
                start: m.viewSyncEnabled
                    ? videoStart ??
                          Duration(milliseconds: m.videoSyncPositionMs)
                    : videoStart ?? Duration.zero,
                timelineOffset: m.viewSyncEnabled
                    ? Duration(milliseconds: m.videoSyncPositionMs)
                    : Duration.zero,
              ),
              autoplay: true,
            );
            _loadedId = id;
            _loadedSourceUri = m.localPath;
            _loadedViewMode = ref.read(playerViewModeProvider);
            _loadedTimelineOffsetMs = m.viewSyncEnabled
                ? m.videoSyncPositionMs
                : 0;
            _loadedTrimEndMs = 0;
            _loadedViewSyncEnabled = m.viewSyncEnabled;
            _loadedVideoSyncPositionMs = m.videoSyncPositionMs;
            _loadedArtworkSyncPositionMs = m.artworkSyncPositionMs;
            _positionSaveId = id;
            if (generation != _openGeneration) return;
            await _recordPlayback(id);
            if (generation != _openGeneration) return;
            await _syncDetachedPipSource(m);
            return;
          } catch (_) {}
        }
        // Missing/unreadable file: drop and move on instead of hanging.
        ref.read(queueProvider.notifier).removeId(id);
        final next = ref.read(queueProvider);
        if (next.hasCurrent) {
          await _openCurrentImpl(generation);
        }
      }
    } finally {
      _openingIds.remove(id);
    }
  }

  MediaItem _sourceMediaForView(MediaItem media) {
    if (ref.read(playerViewModeProvider) != PlayerViewMode.image) return media;
    final sourceId = media.artworkAudioMediaId;
    if (sourceId != null) {
      return ref.read(libraryProvider).byId(sourceId) ?? media;
    }
    final sourcePath = media.artworkAudioPath;
    if (sourcePath != null && sourcePath.trim().isNotEmpty) {
      return media.copyWith(localPath: sourcePath, durationMs: null);
    }
    return media;
  }

  Future<void> _syncDetachedPipSource(MediaItem media) async {
    final bridge = DesktopPipWindowBridge.instance;
    if (!supportsDetachedDesktopPip ||
        !ref.read(pictureInPictureProvider) ||
        !bridge.isOpen) {
      return;
    }
    final artworkMode =
        ref.read(playerViewModeProvider) == PlayerViewMode.image;
    final sourceMedia = _sourceMediaForView(media);
    final snapshot = engine.snapshot;
    final queue = ref.read(queueProvider);
    final videoSize = artworkMode ? null : engine.videoSize;
    final aspectRatio = artworkMode
        ? 1.0
        : engine.videoAspectRatio ??
              (videoSize == null ? null : videoSize.width / videoSize.height);
    await bridge.update({
      'mediaId': media.id,
      'title': media.title,
      'uri': sourceMedia.localPath,
      'artworkMode': artworkMode,
      'artworkPath': media.artworkPath ?? media.thumbnailPath,
      'timelineOffsetMs': _viewAnchorMs(
        media,
        artworkMode ? PlayerViewMode.image : PlayerViewMode.media,
      ),
      'trimEndMs': artworkMode && media.artworkAudioEndMs > 0
          ? media.artworkAudioEndMs
          : null,
      'positionMs': snapshot.position.inMilliseconds,
      'durationMs': snapshot.duration.inMilliseconds,
      'playing': snapshot.isPlaying,
      'speed': queue.speed,
      'volume': ref.read(volumeProvider),
      if (aspectRatio != null) 'aspectRatio': aspectRatio,
      if (videoSize != null) 'videoWidth': videoSize.width,
      if (videoSize != null) 'videoHeight': videoSize.height,
    });
  }

  /// Swap only the underlying audio when the user changes video/jacket mode.
  /// The queue and displayed media item remain the same.
  Future<void> syncCurrentViewSource() async {
    final queue = ref.read(queueProvider);
    final media = queue.currentId == null
        ? null
        : ref.read(libraryProvider).byId(queue.currentId!);
    if (media == null) return;
    final sourceMedia = _sourceMediaForView(media);
    final useVideoTrack =
        ref.read(playerViewModeProvider) == PlayerViewMode.media;
    final snapshot = engine.snapshot;
    final targetMode = ref.read(playerViewModeProvider);
    final videoTimelineMs = _loadedViewSyncEnabled
        ? _loadedVideoSyncPositionMs + snapshot.position.inMilliseconds
        : snapshot.position.inMilliseconds +
              (_loadedViewMode == PlayerViewMode.image
                  ? _loadedTimelineOffsetMs
                  : 0);
    final targetTimelineOffset = _viewAnchorMs(media, targetMode);
    final targetTrimEnd = targetMode == PlayerViewMode.image
        ? media.artworkAudioEndMs
        : 0;
    final targetElapsedMs = media.viewSyncEnabled
        ? (videoTimelineMs - media.videoSyncPositionMs).clamp(0, 1 << 62)
        : snapshot.position.inMilliseconds;
    final targetStartMs = media.viewSyncEnabled
        ? targetTimelineOffset + targetElapsedMs
        : (targetMode == PlayerViewMode.image
                  ? (videoTimelineMs - media.artworkAudioOffsetMs).clamp(
                          0,
                          1 << 62,
                        ) +
                        media.artworkAudioOffsetMs
                  : videoTimelineMs)
              .clamp(0, 1 << 62);
    final targetStart = Duration(milliseconds: targetStartMs);
    await engine.setVideoTrackEnabled(
      useVideoTrack &&
          !(supportsDetachedDesktopPip && ref.read(pictureInPictureProvider)),
    );
    if (_loadedId == media.id &&
        _loadedSourceUri == sourceMedia.localPath &&
        _loadedTimelineOffsetMs == targetTimelineOffset &&
        _loadedTrimEndMs == targetTrimEnd &&
        _loadedViewMode == targetMode &&
        _loadedViewSyncEnabled == media.viewSyncEnabled &&
        _loadedVideoSyncPositionMs == media.videoSyncPositionMs &&
        _loadedArtworkSyncPositionMs == media.artworkSyncPositionMs) {
      return;
    }
    if (_loadedId == media.id &&
        _loadedSourceUri == sourceMedia.localPath &&
        _loadedTimelineOffsetMs == targetTimelineOffset &&
        _loadedTrimEndMs == targetTrimEnd &&
        _loadedViewSyncEnabled == media.viewSyncEnabled &&
        _loadedVideoSyncPositionMs == media.videoSyncPositionMs &&
        _loadedArtworkSyncPositionMs == media.artworkSyncPositionMs) {
      _loadedViewMode = targetMode;
      return;
    }
    var start = targetStart;
    final maxMs = sourceMedia.durationMs;
    if (maxMs != null && start.inMilliseconds >= maxMs) {
      start = Duration(milliseconds: maxMs > 500 ? maxMs - 500 : 0);
    }
    await engine.setPlaybackRate(queue.speed);
    try {
      await engine.load(
        PlaybackSource(
          mediaId: media.id,
          uri: sourceMedia.localPath,
          start: start,
          timelineOffset: Duration(milliseconds: targetTimelineOffset),
          end: targetTrimEnd > 0 ? Duration(milliseconds: targetTrimEnd) : null,
          pipArtworkPath: targetMode == PlayerViewMode.image
              ? media.artworkPath ?? media.thumbnailPath
              : null,
        ),
        autoplay: snapshot.isPlaying,
      );
      _loadedId = media.id;
      _loadedSourceUri = sourceMedia.localPath;
      _loadedViewMode = targetMode;
      _loadedTimelineOffsetMs = targetTimelineOffset;
      _loadedTrimEndMs = targetTrimEnd;
      _loadedViewSyncEnabled = media.viewSyncEnabled;
      _loadedVideoSyncPositionMs = media.videoSyncPositionMs;
      _loadedArtworkSyncPositionMs = media.artworkSyncPositionMs;
    } catch (_) {
      if (sourceMedia.localPath == media.localPath) return;
      await engine.load(
        PlaybackSource(
          mediaId: media.id,
          uri: media.localPath,
          start: Duration(milliseconds: videoTimelineMs),
          timelineOffset: media.viewSyncEnabled
              ? Duration(milliseconds: media.videoSyncPositionMs)
              : Duration.zero,
        ),
        autoplay: snapshot.isPlaying,
      );
      _loadedId = media.id;
      _loadedSourceUri = media.localPath;
      _loadedViewMode = targetMode;
      _loadedTimelineOffsetMs = media.viewSyncEnabled
          ? media.videoSyncPositionMs
          : 0;
      _loadedTrimEndMs = 0;
      _loadedViewSyncEnabled = media.viewSyncEnabled;
      _loadedVideoSyncPositionMs = media.videoSyncPositionMs;
      _loadedArtworkSyncPositionMs = media.artworkSyncPositionMs;
    }
  }

  Future<Duration?> _savedStart(String id, int? durationMs) async {
    try {
      final store = ref.read(sessionStoreProvider);
      final ms = (await store.loadPositions())[id];
      if (ms == null || ms <= 3000) return null;
      // A position at the end is stale; start a completed video from the top.
      if (durationMs != null && ms >= durationMs - 1000) {
        await store.clearPosition(id);
        return null;
      }
      return Duration(milliseconds: ms);
    } catch (_) {
      // A failed position lookup must not prevent the video from playing.
      return null;
    }
  }

  Future<void> playNext() async {
    final previousId = ref.read(queueProvider).currentId;
    final spaceIds = ref.read(temporarySpaceProvider);
    ref.read(queueProvider.notifier).next();
    final nextId = ref.read(queueProvider).currentId;
    if (ref.read(queueProvider).sourceTemporarySpace &&
        previousId != null &&
        spaceIds.contains(previousId) &&
        nextId != null &&
        !spaceIds.contains(nextId)) {
      ref.read(temporarySpaceProvider.notifier).state = [...spaceIds, nextId];
    }
    await openCurrent();
  }

  Future<void> playPrev() async {
    ref.read(queueProvider.notifier).previous();
    await openCurrent();
  }

  Future<void> toggle() async {
    // Empty queue + never-loaded engine: no-op (avoids creating a
    // player with nothing to play). If the engine already holds media
    // (initialized), still allow play/pause delegation.
    if (!ref.read(queueProvider).hasCurrent && !engine.snapshot.initialized) {
      return;
    }
    final s = engine.snapshot;
    if (s.isPlaying) {
      await engine.pause();
      unawaited(_saveNow());
    } else {
      await engine.play();
      await _recordPlayback(
        _loadedId ?? ref.read(queueProvider).currentId,
        countAsPlay: false,
      );
    }
  }

  Future<void> _recordPlayback(String? id, {bool countAsPlay = true}) async {
    if (id == null) return;
    try {
      await ref
          .read(libraryProvider.notifier)
          .recordPlayback(id, countAsPlay: countAsPlay);
    } catch (_) {
      // History storage must never make a playable source get skipped.
    }
  }

  Future<void> seekTo(Duration pos) async {
    await engine.seekTo(pos);
  }

  Future<void> seekBy(Duration delta) async {
    final snap = engine.snapshot;
    final cur = snap.position;
    var target = cur + delta;
    if (target < Duration.zero) target = Duration.zero;
    if (snap.duration > Duration.zero && target > snap.duration) {
      target = snap.duration;
    }
    await seekTo(target);
  }

  Future<void> setSpeed(double speed) async {
    ref.read(queueProvider.notifier).setSpeed(speed);
    await engine.setPlaybackRate(speed);
    if (supportsDetachedDesktopPip &&
        ref.read(pictureInPictureProvider) &&
        DesktopPipWindowBridge.instance.isOpen) {
      await DesktopPipWindowBridge.instance.setSpeed(speed);
    }
  }

  Future<void> cycleSpeed(List<double> speeds) async {
    if (speeds.isEmpty) return;
    final q = ref.read(queueProvider);
    final i = speeds.indexOf(q.speed);
    final n = speeds[(i + 1) % speeds.length];
    await setSpeed(n);
  }

  /// Restore last session: queue layout (unknown ids pruned) plus the
  /// paused engine preloaded at the saved position. No autoplay, no
  /// screen change — the user resumes with one tap.
  Future<void> restoreSession() async {
    try {
      final store = ref.read(sessionStoreProvider);
      final saved = await store.loadQueue();
      if (saved == null) return;
      final lib = ref.read(libraryProvider);
      ref.read(queueProvider.notifier).restore(saved, {
        for (final m in lib.media) m.id,
      });
      final q = ref.read(queueProvider);
      final id = q.currentId;
      if (id == null) return;
      final m = lib.byId(id);
      if (m == null) return;
      _positionSaveId = id;
      final viewNotifier = ref.read(playerViewModeProvider.notifier);
      await viewNotifier.ready;
      viewNotifier.setEffective(switch (m.viewAvailability) {
        MediaViewAvailability.both => viewNotifier.preferred,
        MediaViewAvailability.mediaOnly => PlayerViewMode.media,
        MediaViewAvailability.artworkOnly => PlayerViewMode.image,
      });
      final sourceMedia = _sourceMediaForView(m);
      final savedStart = await _savedStart(id, m.durationMs);
      var start = savedStart ?? Duration.zero;
      var timelineOffset = Duration.zero;
      if (m.viewSyncEnabled) {
        final mode = ref.read(playerViewModeProvider);
        final videoAnchorMs = m.videoSyncPositionMs;
        final modeAnchorMs = _viewAnchorMs(m, mode);
        final elapsedMs = savedStart == null
            ? 0
            : (savedStart.inMilliseconds - videoAnchorMs).clamp(0, 1 << 62);
        start = Duration(milliseconds: modeAnchorMs + elapsedMs);
        timelineOffset = Duration(milliseconds: modeAnchorMs);
      } else if (ref.read(playerViewModeProvider) == PlayerViewMode.image) {
        timelineOffset = Duration(milliseconds: m.artworkAudioOffsetMs);
        start = Duration(
          milliseconds:
              (start.inMilliseconds - m.artworkAudioOffsetMs).clamp(
                0,
                1 << 62,
              ) +
              m.artworkAudioOffsetMs,
        );
      }
      await ref.read(audioSettingsProvider.notifier).ready;
      await engine.setPlaybackRate(q.speed);
      await engine.setVideoTrackEnabled(
        ref.read(playerViewModeProvider) == PlayerViewMode.media &&
            !(supportsDetachedDesktopPip && ref.read(pictureInPictureProvider)),
      );
      await engine.load(
        PlaybackSource(
          mediaId: id,
          uri: sourceMedia.localPath,
          start: start,
          timelineOffset: timelineOffset,
          end:
              ref.read(playerViewModeProvider) == PlayerViewMode.image &&
                  m.artworkAudioEndMs > 0
              ? Duration(milliseconds: m.artworkAudioEndMs)
              : null,
          pipArtworkPath:
              ref.read(playerViewModeProvider) == PlayerViewMode.image
              ? m.artworkPath ?? m.thumbnailPath
              : null,
        ),
        autoplay: false,
      );
      _loadedId = id;
      _loadedSourceUri = sourceMedia.localPath;
      _loadedViewMode = ref.read(playerViewModeProvider);
      _loadedTimelineOffsetMs = timelineOffset.inMilliseconds;
      _loadedViewSyncEnabled = m.viewSyncEnabled;
      _loadedVideoSyncPositionMs = m.videoSyncPositionMs;
      _loadedArtworkSyncPositionMs = m.artworkSyncPositionMs;
      _loadedTrimEndMs =
          ref.read(playerViewModeProvider) == PlayerViewMode.image
          ? m.artworkAudioEndMs
          : 0;
      ref.read(viewingPlayerProvider.notifier).state = true;
    } catch (_) {
      // Session restore must never break launch.
    }
  }

  /// Handler called when a media item is deleted from the library.
  /// Removes it from queue and advances or pauses if it was currently loaded.
  Future<void> handleMediaRemoved(String id) async {
    final q = ref.read(queueProvider);
    if (!q.queue.contains(id)) return;
    final wasCurrent = q.currentId == id;
    ref.read(queueProvider.notifier).removeId(id);
    if (wasCurrent) {
      final next = ref.read(queueProvider);
      if (next.hasCurrent) {
        await openCurrent();
      } else {
        await engine.pause();
        _loadedId = null;
        _loadedSourceUri = null;
        _loadedViewMode = null;
        _loadedTimelineOffsetMs = 0;
        _loadedTrimEndMs = 0;
        _loadedViewSyncEnabled = false;
        _loadedVideoSyncPositionMs = 0;
        _loadedArtworkSyncPositionMs = 0;
      }
    }
  }
}

final playbackControllerProvider = Provider<PlaybackController>(
  (ref) => PlaybackController(ref),
);
