import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app_state.dart';
import '../../data/thumbnails.dart';
import '../../platform/window_utils.dart';
import '../../platform/desktop_pip_window.dart';
import '../../platform/desktop_pip_platform.dart';
import '../../platform/desktop_pip_trace.dart';
import '../../playback/playback_controller.dart';
import '../../playback/playback_engine.dart';
import '../../playback/audio_effects_model.dart';
import '../../playback/equalizer_settings.dart';
import '../i18n.dart';
import 'pip_window_icon.dart';

/// Shared PiP action for the top bar and compact/full player controls.
class PictureInPictureButton extends ConsumerStatefulWidget {
  const PictureInPictureButton({
    super.key,
    required this.engine,
    this.color,
    this.iconSize = 21,
    this.enabled = true,
    this.handleExternalRequests = false,
  });

  final PlaybackEngine engine;
  final Color? color;
  final double iconSize;
  final bool enabled;
  final bool handleExternalRequests;

  @override
  ConsumerState<PictureInPictureButton> createState() =>
      _PictureInPictureButtonState();
}

class _PictureInPictureButtonState
    extends ConsumerState<PictureInPictureButton> {
  bool _starting = false;
  bool _restoringDetached = false;
  bool _detachedCompletionHandled = false;
  String? _detachedMediaId;

  bool get _isSupported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  Future<void> _start() async {
    if (_starting) return;
    setState(() => _starting = true);
    // PiP swaps this button's widget subtree. Keep an app-lifetime container
    // for async callbacks that outlive this ConsumerState.
    final container = ProviderScope.containerOf(context, listen: false);
    final engine = widget.engine;
    final pipState = container.read(pictureInPictureProvider.notifier);
    var pipSurfacePrepared = false;
    var pipStarted = false;
    try {
      final platform = defaultTargetPlatform;
      final isDesktop =
          platform == TargetPlatform.macOS ||
          platform == TargetPlatform.windows ||
          platform == TargetPlatform.linux;
      final artworkMode =
          container.read(playerViewModeProvider) == PlayerViewMode.image;
      final videoSize = artworkMode ? null : await engine.readVideoSize();
      final aspectRatio = artworkMode
          ? 1.0
          : engine.videoAspectRatio ??
                (videoSize == null
                    ? 16 / 9
                    : videoSize.width / videoSize.height);
      if (isDesktop) {
        // Switch the in-app surface before creating the detached window,
        // so a stale video frame never flashes while PiP is starting.
        pipState.state = true;
        pipSurfacePrepared = true;
        await WidgetsBinding.instance.endOfFrame;
      }
      final initialPlayback = await engine.readCurrentSnapshot();
      String? artworkPath;
      final currentMediaId = container.read(queueProvider).currentId;
      final currentMedia = currentMediaId == null
          ? null
          : container.read(libraryProvider).byId(currentMediaId);
      final timelineOffsetMs =
          currentMedia?.playbackAnchorMs(artwork: artworkMode) ?? 0;
      final trimEndMs =
          artworkMode && (currentMedia?.artworkAudioEndMs ?? 0) > 0
          ? currentMedia!.artworkAudioEndMs
          : null;
      var sourcePath = currentMedia?.localPath;
      if (artworkMode && currentMedia != null) {
        final artworkAudioPath = currentMedia.artworkAudioPath;
        final artworkAudioId = currentMedia.artworkAudioMediaId;
        if (artworkAudioPath?.trim().isNotEmpty == true) {
          sourcePath = artworkAudioPath;
        } else if (artworkAudioId != null) {
          sourcePath =
              container.read(libraryProvider).byId(artworkAudioId)?.localPath ??
              sourcePath;
        }
      }
      if (artworkMode) {
        final media = currentMedia;
        if (media != null) {
          for (final candidate in [media.artworkPath, media.thumbnailPath]) {
            if (candidate != null && await File(candidate).exists()) {
              artworkPath = candidate;
              break;
            }
          }
          artworkPath ??= (await ThumbnailService.forMedia(
            mediaId: media.id,
            localPath: media.localPath,
            highRes: true,
          ))?.path;
        }
      }
      final started = isDesktop
          ? await DesktopPipWindowBridge.instance.open(
              {
                'mediaId': currentMediaId,
                'title': currentMedia?.title ?? '',
                'uri': sourcePath,
                'artworkMode': artworkMode,
                'artworkPath': artworkPath,
                'positionMs': initialPlayback.position.inMilliseconds,
                'durationMs': initialPlayback.duration.inMilliseconds,
                // Load the detached decoder paused. The host keeps playing
                // while the new window initializes; starting both players
                // here would briefly duplicate audio before the host is muted.
                'playing': false,
                'timelineOffsetMs': timelineOffsetMs,
                'trimEndMs': trimEndMs,
                'speed': container.read(queueProvider).speed,
                'volume': container.read(volumeProvider),
                ..._audioProcessingState(),
                'aspectRatio': aspectRatio,
                'videoWidth': videoSize?.width,
                'videoHeight': videoSize?.height,
              },
              onMessage: (call) async {
                switch (call.method) {
                  case 'positionUpdate':
                    final update = call.arguments is Map
                        ? Map<String, Object?>.from(call.arguments as Map)
                        : <String, Object?>{'positionMs': call.arguments};
                    final target = (update['positionMs'] as num?)?.toInt();
                    final updateMediaId = update['mediaId'] as String?;
                    traceDetachedPip(
                      'host <- pip pos=$target '
                      'duration=${update['durationMs']} '
                      'hostPos=${engine.snapshot.position.inMilliseconds} '
                      'initialized=${engine.snapshot.initialized} '
                      'playing=${engine.snapshot.isPlaying} '
                      'open=${DesktopPipWindowBridge.instance.isOpen}',
                    );
                    if (target == null ||
                        !DesktopPipWindowBridge.instance.isOpen) {
                      return false;
                    }
                    final updateDurationMs =
                        (update['durationMs'] as num?)?.toInt() ?? 0;
                    // The detached decoder first emits a placeholder snapshot
                    // at 0:00 while its media is opening. Ignore that bootstrap
                    // update instead of replacing the host's real position.
                    if (updateDurationMs <= 0 &&
                        engine.snapshot.duration > Duration.zero) {
                      traceDetachedPip(
                        'ignored empty PiP bootstrap position=$target',
                      );
                      return false;
                    }
                    engine.updateDetachedPictureInPicture(
                      position: Duration(milliseconds: target),
                      duration: Duration(
                        milliseconds: updateDurationMs > 0
                            ? updateDurationMs
                            : engine.snapshot.duration.inMilliseconds,
                      ),
                      isPlaying:
                          update['playing'] as bool? ??
                          engine.snapshot.isPlaying,
                      completed: update['completed'] as bool? ?? false,
                    );
                    if (updateMediaId != null &&
                        updateMediaId != _detachedMediaId) {
                      _detachedMediaId = updateMediaId;
                      _detachedCompletionHandled = false;
                    }
                    if (update['completed'] == true &&
                        !_detachedCompletionHandled &&
                        updateMediaId ==
                            container.read(queueProvider).currentId) {
                      _detachedCompletionHandled = true;
                      // The detached window owns the decoder, so rewinding
                      // the paused host player does nothing here. Compute the
                      // real start first: timeline zero hides the leading
                      // artwork-audio offset, so a negative timeline value is
                      // needed to clamp the source position to zero.
                      final currentId = container.read(queueProvider).currentId;
                      final media = currentId == null
                          ? null
                          : container.read(libraryProvider).byId(currentId);
                      final artworkMode =
                          container.read(playerViewModeProvider) ==
                          PlayerViewMode.image;
                      final offsetMs =
                          media?.playbackAnchorMs(artwork: artworkMode) ?? 0;
                      var restartInPip =
                          container.read(queueProvider).repeat == 'one';
                      if (!restartInPip) {
                        final ended = engine.onEnded;
                        if (ended != null) {
                          final result = (ended as dynamic)();
                          if (result is Future<void>) await result;
                        }
                        // "Repeat all" with a single item leaves the same
                        // track active; the host seek cannot reach the PiP
                        // decoder in that case either. Read repeat again
                        // after the async host completion handler so a mode
                        // change during end-of-track processing takes effect.
                        final latestQueue = container.read(queueProvider);
                        restartInPip =
                            latestQueue.repeat == 'all' &&
                            latestQueue.currentId == updateMediaId;
                      }
                      if (restartInPip) {
                        await DesktopPipWindowBridge.instance.seekTo(
                          Duration(milliseconds: -offsetMs),
                        );
                        await DesktopPipWindowBridge.instance.setPlaying(true);
                        engine.updateDetachedPictureInPicture(
                          position: Duration.zero,
                          duration: Duration(
                            milliseconds: updateDurationMs > 0
                                ? updateDurationMs
                                : engine.snapshot.duration.inMilliseconds,
                          ),
                          isPlaying: true,
                        );
                      }
                    } else if (update['completed'] != true &&
                        updateMediaId == _detachedMediaId &&
                        target <
                            ((update['durationMs'] as num?)?.toInt() ?? 0) -
                                1000) {
                      _detachedCompletionHandled = false;
                    }
                    return true;
                  case 'togglePlayback':
                    if (engine.snapshot.isPlaying) {
                      await engine.pause();
                    } else {
                      await engine.play();
                    }
                    return engine.snapshot.isPlaying;
                  case 'nextVideo':
                    await container.read(playbackControllerProvider).playNext();
                    return true;
                  case 'seekBy':
                    final delta = (call.arguments as num?)?.toInt() ?? 0;
                    final nextPosition =
                        engine.snapshot.position +
                        Duration(milliseconds: delta);
                    final maximum = engine.snapshot.duration;
                    engine.updateDetachedPictureInPicture(
                      position: Duration(
                        milliseconds: nextPosition.inMilliseconds
                            .clamp(0, maximum.inMilliseconds)
                            .toInt(),
                      ),
                      duration: maximum,
                      isPlaying: engine.snapshot.isPlaying,
                    );
                    return true;
                  case 'seekTo':
                    final target = (call.arguments as num?)?.toInt() ?? 0;
                    engine.updateDetachedPictureInPicture(
                      position: Duration(
                        milliseconds: target
                            .clamp(0, engine.snapshot.duration.inMilliseconds)
                            .toInt(),
                      ),
                      duration: engine.snapshot.duration,
                      isPlaying: engine.snapshot.isPlaying,
                    );
                    return true;
                  case 'restore':
                    _acceptDetachedSnapshot(engine, call.arguments);
                    await _restoreDetached(
                      container,
                      engine,
                      windowAlreadyClosed: true,
                    );
                    return true;
                  case 'closePip':
                    _acceptDetachedSnapshot(engine, call.arguments);
                    await _stopDetachedPlayback(container, engine);
                    return true;
                  case 'closed':
                    await _stopDetachedPlayback(container, engine);
                    return true;
                  default:
                    return null;
                }
              },
            )
          : await enterPictureInPictureWindow(
              engine: engine,
              aspectRatio: aspectRatio,
              artworkPath: artworkPath,
            );
      pipStarted = started;
      if (started && isDesktop) {
        _detachedMediaId = currentMediaId;
        _detachedCompletionHandled = false;
        final handoffSnapshot = await engine.readCurrentSnapshot();
        // The detached window owns playback now. Pause the host decoder before
        // starting PiP so two active decoders do not compete for CPU/GPU time.
        await engine.pause();
        final pausedHost = await engine.readCurrentSnapshot();
        await DesktopPipWindowBridge.instance.seekTo(pausedHost.position);
        engine.beginDetachedPictureInPicture();
        engine.setDetachedPictureInPictureSeekHandler(
          DesktopPipWindowBridge.instance.seekTo,
        );
        engine.setDetachedPictureInPicturePlaybackHandler(
          DesktopPipWindowBridge.instance.setPlaying,
        );
        pipState.state = true;
        // Keep PiP visible without raising the host window over the user's
        // current app. The detached window is already shown and always-on-top.
        await engine.setVideoTrackEnabled(false);
        // Detached PiP owns audio while open. Keep the app's preferred
        // volume in volumeProvider and silence only its duplicate player.
        await engine.setVolume(0);
        await DesktopPipWindowBridge.instance.setPlaying(
          handoffSnapshot.isPlaying,
        );
      }
      if (!started && isDesktop) {
        pipState.state = false;
      } else if (started &&
          platform != TargetPlatform.iOS &&
          platform != TargetPlatform.android) {
        // Android's Activity callback is the source of truth for system PiP.
        // Avoid leaving the in-app compact surface active if Android exits
        // PiP before this asynchronous request completes.
        pipState.state = true;
      }
      if (!started && mounted) {
        final failure = engine.pictureInPictureFailure;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              failure == null || failure.isEmpty
                  ? ref.tr('pip_unavailable')
                  : '${ref.tr('pip_unavailable')}\n$failure',
            ),
          ),
        );
      }
    } finally {
      if (pipSurfacePrepared && !pipStarted && mounted) {
        pipState.state = false;
      }
      if (mounted) setState(() => _starting = false);
    }
  }

  Map<String, Object?> _audioProcessingState() {
    final effects =
        ref.read(audioEffectsProvider).valueOrNull ??
        const AudioEffectsSettings();
    final equalizer =
        ref.read(equalizerProvider).valueOrNull ?? const EqualizerSettings();
    return {
      'normalizationEnabled':
          ref.read(audioSettingsProvider).valueOrNull ?? false,
      'audioEffects': effects.toJson(),
      'equalizerGains': equalizer.enabled
          ? equalizer.gains
          : const [0, 0, 0, 0, 0],
    };
  }

  Future<void> _restore() async {
    if (_starting) return;
    setState(() => _starting = true);
    try {
      if (supportsDetachedDesktopPip &&
          DesktopPipWindowBridge.instance.isOpen) {
        await _restoreDetached(
          ProviderScope.containerOf(context, listen: false),
          widget.engine,
        );
        return;
      }
      final nativeSystemPip = ref.read(nativeSystemPictureInPictureProvider);
      if (!nativeSystemPip) {
        // Custom desktop PiP uses this same window. Restore its normal size
        // before showing the full player layout again.
        ref.read(pictureInPictureProvider.notifier).state = false;
        await WidgetsBinding.instance.endOfFrame;
      }
      await restorePictureInPictureWindow(engine: widget.engine);
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<void> _restoreDetached(
    ProviderContainer container,
    PlaybackEngine engine, {
    bool windowAlreadyClosed = false,
  }) async {
    if (_restoringDetached) return;
    _restoringDetached = true;
    DesktopPipWindowBridge.instance.beginRestore();
    if (mounted && !_starting) setState(() => _starting = true);
    try {
      await _restoreDetachedSession(
        container,
        engine,
        windowAlreadyClosed: windowAlreadyClosed,
      );
    } finally {
      _restoringDetached = false;
      DesktopPipWindowBridge.instance.endRestore();
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<void> _restoreDetachedSession(
    ProviderContainer container,
    PlaybackEngine engine, {
    required bool windowAlreadyClosed,
  }) async {
    var restorePosition = engine.snapshot.position;
    var shouldResumePlayback =
        engine.snapshot.isPlaying && !engine.snapshot.completed;
    traceDetachedPip(
      'restore requested alreadyClosed=$windowAlreadyClosed '
      'position=${restorePosition.inMilliseconds} '
      'playing=${engine.snapshot.isPlaying}',
    );
    // If the app's PiP button initiated restore, wait for the detached player
    // to release its decoder before touching the host player. The child's
    // close handler disposes its media_kit instance before acknowledging.
    if (!windowAlreadyClosed) {
      traceDetachedPip('restore closing detached window');
      final exactSnapshot = await DesktopPipWindowBridge.instance.close();
      _acceptDetachedSnapshot(engine, exactSnapshot);
      restorePosition = engine.snapshot.position;
      shouldResumePlayback =
          engine.snapshot.isPlaying && !engine.snapshot.completed;
      traceDetachedPip('restore detached window closed');
    }
    if (container.read(pictureInPictureProvider)) {
      container.read(pictureInPictureProvider.notifier).state = false;
      traceDetachedPip('restore waiting for app frame');
      await WidgetsBinding.instance.endOfFrame;
      traceDetachedPip('restore app frame ready');
    }
    try {
      traceDetachedPip('restore rebuilding host decoder');
      await engine.endDetachedPictureInPicture();
      traceDetachedPip('restore host decoder ready');
      await engine.setVideoTrackEnabled(
        container.read(playerViewModeProvider) == PlayerViewMode.media,
      );
      traceDetachedPip('restore video track enabled');
      // Seek only after PiP releases its player and the host video track is
      // active. This is the position the user actually saw in PiP.
      if (restorePosition > Duration.zero) {
        await engine.seekTo(restorePosition);
        traceDetachedPip('restore seek complete');
      }
      if (shouldResumePlayback) {
        await engine.play();
        traceDetachedPip('restore playback started');
      } else {
        await engine.pause();
        traceDetachedPip('restore playback paused');
      }
      await engine.setVideoOutputSize();
      traceDetachedPip('restore complete');
    } finally {
      // PiP mutes the host player during handoff. Restore the user's chosen
      // level even if seeking or restarting the host decoder throws.
      await engine.setVolume(container.read(volumeProvider));
      traceDetachedPip('restore volume set');
    }
  }

  Future<void> _stopDetachedPlayback(
    ProviderContainer container,
    PlaybackEngine engine,
  ) async {
    if (_restoringDetached) return;
    _restoringDetached = true;
    DesktopPipWindowBridge.instance.beginRestore();
    if (mounted && !_starting) setState(() => _starting = true);
    try {
      traceDetachedPip(
        'stop requested position=${engine.snapshot.position.inMilliseconds}',
      );
      if (container.read(pictureInPictureProvider)) {
        container.read(pictureInPictureProvider.notifier).state = false;
        await WidgetsBinding.instance.endOfFrame;
      }
      try {
        await engine.endDetachedPictureInPicture();
        await engine.setVideoTrackEnabled(
          container.read(playerViewModeProvider) == PlayerViewMode.media,
        );
        await engine.pause();
        await engine.setVideoOutputSize();
        traceDetachedPip('stop complete; playback paused');
      } finally {
        await engine.setVolume(container.read(volumeProvider));
        traceDetachedPip('stop volume restored');
      }
    } finally {
      _restoringDetached = false;
      DesktopPipWindowBridge.instance.endRestore();
      if (mounted && _starting) setState(() => _starting = false);
    }
  }

  void _acceptDetachedSnapshot(PlaybackEngine engine, Object? value) {
    if (value is! Map) return;
    final positionMs = (value['positionMs'] as num?)?.toInt();
    if (positionMs == null) return;
    final current = engine.snapshot;
    final durationMs = (value['durationMs'] as num?)?.toInt() ?? 0;
    engine.updateDetachedPictureInPicture(
      position: Duration(milliseconds: positionMs.clamp(0, 1 << 62)),
      duration: Duration(
        milliseconds: durationMs > 0
            ? durationMs
            : current.duration.inMilliseconds,
      ),
      isPlaying: value['playing'] as bool? ?? current.isPlaying,
      completed: value['completed'] as bool? ?? false,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_isSupported) return const SizedBox.shrink();
    if (widget.handleExternalRequests) {
      ref.listen<int>(pictureInPictureStartRequestProvider, (previous, next) {
        if (next > (previous ?? 0) &&
            !ref.read(pictureInPictureProvider) &&
            !DesktopPipWindowBridge.instance.isOpen) {
          unawaited(_start());
        }
      });
      ref.listen<int>(pictureInPictureRestoreRequestProvider, (previous, next) {
        if (next > (previous ?? 0)) unawaited(_restore());
      });
    }
    final normalizationEnabled =
        ref.watch(audioSettingsProvider).valueOrNull ?? false;
    ref.listen(audioSettingsProvider, (_, _) {
      unawaited(
        DesktopPipWindowBridge.instance.update(_audioProcessingState()),
      );
    });
    ref.listen(audioEffectsProvider, (_, _) {
      unawaited(
        DesktopPipWindowBridge.instance.update(_audioProcessingState()),
      );
    });
    ref.listen(equalizerProvider, (_, _) {
      unawaited(
        DesktopPipWindowBridge.instance.update(_audioProcessingState()),
      );
    });
    final isPipActive =
        ref.watch(pictureInPictureProvider) ||
        ref.watch(nativeSystemPictureInPictureProvider);
    return StreamBuilder<PlaybackSnapshot>(
      stream: widget.engine.snapshots,
      initialData: widget.engine.snapshot,
      builder: (context, _) {
        final isIos = defaultTargetPlatform == TargetPlatform.iOS;
        final artworkMode =
            ref.watch(playerViewModeProvider) == PlayerViewMode.image;
        final canStart =
            !_starting &&
            (isPipActive ||
                (widget.enabled &&
                    (!isIos ||
                        (!normalizationEnabled &&
                            (widget.engine.supportsPictureInPicture ||
                                artworkMode)))));
        return IconButton(
          tooltip: ref.tr(isPipActive ? 'restore_window' : 'pip'),
          icon: PipWindowIcon(
            size: widget.iconSize,
            isPipActive: isPipActive,
            color: widget.color ?? Colors.white,
          ),
          onPressed: canStart ? (isPipActive ? _restore : _start) : null,
        );
      },
    );
  }
}
