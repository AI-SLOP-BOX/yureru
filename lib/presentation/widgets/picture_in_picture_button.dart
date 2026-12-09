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
    final pipState = ref.read(pictureInPictureProvider.notifier);
    var pipSurfacePrepared = false;
    var pipStarted = false;
    try {
      final platform = defaultTargetPlatform;
      final isDesktop =
          platform == TargetPlatform.macOS ||
          platform == TargetPlatform.windows ||
          platform == TargetPlatform.linux;
      final switchesShellToPip = platform == TargetPlatform.android;
      final artworkMode =
          ref.read(playerViewModeProvider) == PlayerViewMode.image;
      final videoSize = artworkMode
          ? null
          : await widget.engine.readVideoSize();
      final aspectRatio = artworkMode
          ? 1.0
          : widget.engine.videoAspectRatio ??
                (videoSize == null
                    ? 16 / 9
                    : videoSize.width / videoSize.height);
      if (switchesShellToPip || isDesktop) {
        // Switch the in-app surface before creating the detached window,
        // so a stale video frame never flashes while PiP is starting.
        pipState.state = true;
        pipSurfacePrepared = true;
        await WidgetsBinding.instance.endOfFrame;
      }
      final initialPlayback = await widget.engine.readCurrentSnapshot();
      String? artworkPath;
      final currentMediaId = ref.read(queueProvider).currentId;
      final currentMedia = currentMediaId == null
          ? null
          : ref.read(libraryProvider).byId(currentMediaId);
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
              ref.read(libraryProvider).byId(artworkAudioId)?.localPath ??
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
                'speed': ref.read(queueProvider).speed,
                'volume': ref.read(volumeProvider),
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
                      'hostPos=${widget.engine.snapshot.position.inMilliseconds} '
                      'initialized=${widget.engine.snapshot.initialized} '
                      'playing=${widget.engine.snapshot.isPlaying} '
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
                        widget.engine.snapshot.duration > Duration.zero) {
                      traceDetachedPip(
                        'ignored empty PiP bootstrap position=$target',
                      );
                      return false;
                    }
                    widget.engine.updateDetachedPictureInPicture(
                      position: Duration(milliseconds: target),
                      duration: Duration(
                        milliseconds: updateDurationMs > 0
                            ? updateDurationMs
                            : widget.engine.snapshot.duration.inMilliseconds,
                      ),
                      isPlaying:
                          update['playing'] as bool? ??
                          widget.engine.snapshot.isPlaying,
                      completed: update['completed'] as bool? ?? false,
                    );
                    if (updateMediaId != null &&
                        updateMediaId != _detachedMediaId) {
                      _detachedMediaId = updateMediaId;
                      _detachedCompletionHandled = false;
                    }
                    if (update['completed'] == true &&
                        !_detachedCompletionHandled &&
                        updateMediaId == ref.read(queueProvider).currentId) {
                      _detachedCompletionHandled = true;
                      // The detached window owns the decoder, so rewinding
                      // the paused host player does nothing here. Compute the
                      // real start first: timeline zero hides the leading
                      // artwork-audio offset, so a negative timeline value is
                      // needed to clamp the source position to zero.
                      final currentId = ref.read(queueProvider).currentId;
                      final media = currentId == null
                          ? null
                          : ref.read(libraryProvider).byId(currentId);
                      final artworkMode =
                          ref.read(playerViewModeProvider) ==
                          PlayerViewMode.image;
                      final offsetMs =
                          media?.playbackAnchorMs(artwork: artworkMode) ?? 0;
                      var restartInPip =
                          ref.read(queueProvider).repeat == 'one';
                      if (!restartInPip) {
                        final ended = widget.engine.onEnded;
                        if (ended != null) {
                          final result = (ended as dynamic)();
                          if (result is Future<void>) await result;
                        }
                        // "Repeat all" with a single item leaves the same
                        // track active; the host seek cannot reach the PiP
                        // decoder in that case either. Read repeat again
                        // after the async host completion handler so a mode
                        // change during end-of-track processing takes effect.
                        final latestQueue = ref.read(queueProvider);
                        restartInPip =
                            latestQueue.repeat == 'all' &&
                            latestQueue.currentId == updateMediaId;
                      }
                      if (restartInPip) {
                        await DesktopPipWindowBridge.instance.seekTo(
                          Duration(milliseconds: -offsetMs),
                        );
                        await DesktopPipWindowBridge.instance.setPlaying(true);
                        widget.engine.updateDetachedPictureInPicture(
                          position: Duration.zero,
                          duration: Duration(
                            milliseconds: updateDurationMs > 0
                                ? updateDurationMs
                                : widget
                                      .engine
                                      .snapshot
                                      .duration
                                      .inMilliseconds,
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
                    if (widget.engine.snapshot.isPlaying) {
                      await widget.engine.pause();
                    } else {
                      await widget.engine.play();
                    }
                    return widget.engine.snapshot.isPlaying;
                  case 'nextVideo':
                    await ref.read(playbackControllerProvider).playNext();
                    return true;
                  case 'seekBy':
                    final delta = (call.arguments as num?)?.toInt() ?? 0;
                    final nextPosition =
                        widget.engine.snapshot.position +
                        Duration(milliseconds: delta);
                    final maximum = widget.engine.snapshot.duration;
                    widget.engine.updateDetachedPictureInPicture(
                      position: Duration(
                        milliseconds: nextPosition.inMilliseconds
                            .clamp(0, maximum.inMilliseconds)
                            .toInt(),
                      ),
                      duration: maximum,
                      isPlaying: widget.engine.snapshot.isPlaying,
                    );
                    return true;
                  case 'seekTo':
                    final target = (call.arguments as num?)?.toInt() ?? 0;
                    widget.engine.updateDetachedPictureInPicture(
                      position: Duration(
                        milliseconds: target
                            .clamp(
                              0,
                              widget.engine.snapshot.duration.inMilliseconds,
                            )
                            .toInt(),
                      ),
                      duration: widget.engine.snapshot.duration,
                      isPlaying: widget.engine.snapshot.isPlaying,
                    );
                    return true;
                  case 'restore':
                    _acceptDetachedSnapshot(call.arguments);
                    await _restoreDetached(ref, windowAlreadyClosed: true);
                    return true;
                  case 'closePip':
                    _acceptDetachedSnapshot(call.arguments);
                    await _stopDetachedPlayback(ref);
                    return true;
                  case 'closed':
                    await _stopDetachedPlayback(ref);
                    return true;
                  default:
                    return null;
                }
              },
            )
          : await enterPictureInPictureWindow(
              engine: widget.engine,
              aspectRatio: aspectRatio,
              artworkPath: artworkPath,
            );
      pipStarted = started;
      if (started && isDesktop) {
        _detachedMediaId = currentMediaId;
        _detachedCompletionHandled = false;
        final handoffSnapshot = await widget.engine.readCurrentSnapshot();
        // The detached window owns playback now. Pause the host decoder before
        // starting PiP so two active decoders do not compete for CPU/GPU time.
        await widget.engine.pause();
        final pausedHost = await widget.engine.readCurrentSnapshot();
        await DesktopPipWindowBridge.instance.seekTo(pausedHost.position);
        widget.engine.beginDetachedPictureInPicture();
        widget.engine.setDetachedPictureInPictureSeekHandler(
          DesktopPipWindowBridge.instance.seekTo,
        );
        widget.engine.setDetachedPictureInPicturePlaybackHandler(
          DesktopPipWindowBridge.instance.setPlaying,
        );
        pipState.state = true;
        // Keep PiP visible without raising the host window over the user's
        // current app. The detached window is already shown and always-on-top.
        await widget.engine.setVideoTrackEnabled(false);
        // Detached PiP owns audio while open. Keep the app's preferred
        // volume in volumeProvider and silence only its duplicate player.
        await widget.engine.setVolume(0);
        await DesktopPipWindowBridge.instance.setPlaying(
          handoffSnapshot.isPlaying,
        );
      }
      if (!started && (switchesShellToPip || isDesktop)) {
        pipState.state = false;
      } else if (started && platform != TargetPlatform.iOS) {
        pipState.state = true;
      }
      if (!started && mounted) {
        final failure = widget.engine.pictureInPictureFailure;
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

  Future<void> _restore() async {
    if (_starting) return;
    setState(() => _starting = true);
    try {
      if (supportsDetachedDesktopPip &&
          DesktopPipWindowBridge.instance.isOpen) {
        await _restoreDetached(ref);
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
    WidgetRef ref, {
    bool windowAlreadyClosed = false,
  }) async {
    if (_restoringDetached) return;
    _restoringDetached = true;
    DesktopPipWindowBridge.instance.beginRestore();
    if (mounted && !_starting) setState(() => _starting = true);
    try {
      await _restoreDetachedSession(
        ref,
        windowAlreadyClosed: windowAlreadyClosed,
      );
    } finally {
      _restoringDetached = false;
      DesktopPipWindowBridge.instance.endRestore();
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<void> _restoreDetachedSession(
    WidgetRef ref, {
    required bool windowAlreadyClosed,
  }) async {
    var restorePosition = widget.engine.snapshot.position;
    var shouldResumePlayback =
        widget.engine.snapshot.isPlaying && !widget.engine.snapshot.completed;
    traceDetachedPip(
      'restore requested alreadyClosed=$windowAlreadyClosed '
      'position=${restorePosition.inMilliseconds} '
      'playing=${widget.engine.snapshot.isPlaying}',
    );
    // If the app's PiP button initiated restore, wait for the detached player
    // to release its decoder before touching the host player. The child's
    // close handler disposes its media_kit instance before acknowledging.
    if (!windowAlreadyClosed) {
      traceDetachedPip('restore closing detached window');
      final exactSnapshot = await DesktopPipWindowBridge.instance.close();
      _acceptDetachedSnapshot(exactSnapshot);
      restorePosition = widget.engine.snapshot.position;
      shouldResumePlayback =
          widget.engine.snapshot.isPlaying && !widget.engine.snapshot.completed;
      traceDetachedPip('restore detached window closed');
    }
    if (ref.read(pictureInPictureProvider)) {
      ref.read(pictureInPictureProvider.notifier).state = false;
      traceDetachedPip('restore waiting for app frame');
      await WidgetsBinding.instance.endOfFrame;
      traceDetachedPip('restore app frame ready');
    }
    try {
      traceDetachedPip('restore rebuilding host decoder');
      await widget.engine.endDetachedPictureInPicture();
      traceDetachedPip('restore host decoder ready');
      await widget.engine.setVideoTrackEnabled(
        ref.read(playerViewModeProvider) == PlayerViewMode.media,
      );
      traceDetachedPip('restore video track enabled');
      // Seek only after PiP releases its player and the host video track is
      // active. This is the position the user actually saw in PiP.
      if (restorePosition > Duration.zero) {
        await widget.engine.seekTo(restorePosition);
        traceDetachedPip('restore seek complete');
      }
      if (shouldResumePlayback) {
        await widget.engine.play();
        traceDetachedPip('restore playback started');
      } else {
        await widget.engine.pause();
        traceDetachedPip('restore playback paused');
      }
      await widget.engine.setVideoOutputSize();
      traceDetachedPip('restore complete');
    } finally {
      // PiP mutes the host player during handoff. Restore the user's chosen
      // level even if seeking or restarting the host decoder throws.
      await widget.engine.setVolume(ref.read(volumeProvider));
      traceDetachedPip('restore volume set');
    }
  }

  Future<void> _stopDetachedPlayback(WidgetRef ref) async {
    if (_restoringDetached) return;
    _restoringDetached = true;
    DesktopPipWindowBridge.instance.beginRestore();
    if (mounted && !_starting) setState(() => _starting = true);
    try {
      traceDetachedPip(
        'stop requested position=${widget.engine.snapshot.position.inMilliseconds}',
      );
      if (ref.read(pictureInPictureProvider)) {
        ref.read(pictureInPictureProvider.notifier).state = false;
        await WidgetsBinding.instance.endOfFrame;
      }
      try {
        await widget.engine.endDetachedPictureInPicture();
        await widget.engine.setVideoTrackEnabled(
          ref.read(playerViewModeProvider) == PlayerViewMode.media,
        );
        await widget.engine.pause();
        await widget.engine.setVideoOutputSize();
        traceDetachedPip('stop complete; playback paused');
      } finally {
        await widget.engine.setVolume(ref.read(volumeProvider));
        traceDetachedPip('stop volume restored');
      }
    } finally {
      _restoringDetached = false;
      DesktopPipWindowBridge.instance.endRestore();
      if (mounted && _starting) setState(() => _starting = false);
    }
  }

  void _acceptDetachedSnapshot(Object? value) {
    if (value is! Map) return;
    final positionMs = (value['positionMs'] as num?)?.toInt();
    if (positionMs == null) return;
    final current = widget.engine.snapshot;
    final durationMs = (value['durationMs'] as num?)?.toInt() ?? 0;
    widget.engine.updateDetachedPictureInPicture(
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
