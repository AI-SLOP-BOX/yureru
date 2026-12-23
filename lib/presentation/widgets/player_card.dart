import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:file_picker/file_picker.dart';
import '../../app_state.dart';
import '../../ambient/video_lyrics_settings.dart';
import '../../data/thumbnails.dart';
import '../../platform/desktop_pip_platform.dart';
import '../../platform/keyboard_shortcuts.dart';
import '../../domain/creator_names.dart';
import '../../domain/models.dart';
import '../../playback/playback_controller.dart';
import '../../playback/playback_engine.dart';
import '../i18n.dart';
import '../layout_metrics.dart';
import '../theme.dart';
import 'queue_panel.dart';
import 'app_svg_icon.dart';
import 'favorite_button.dart';
import 'sleep_timer_button.dart';
import 'playback_options.dart';
import '../screens/media_metadata_editor.dart';
import 'repeat_icon.dart';
import 'skip_next_icon.dart';
import 'transport_icon.dart';
import 'semantics_safe_slider.dart';
import 'thumb_image.dart';
import 'picture_in_picture_button.dart';
import 'pip_video_surface.dart';
import 'video_lyrics_overlay.dart';
import 'player_controls.dart';
import 'video_scrub_preview.dart';
import 'press_and_hold_speed.dart';

/// Playing screen:
/// - Video and artwork playback surface
/// - IINA / macOS inspired floating frosted-glass OSC (On Screen Controller)
/// - Auto-hiding controls with mouse motion tracking and cursor blanking
/// - Two-finger / mouse linear horizontal drag scrubbing over video area
/// - Hover / drag floating time bubble preview above the seekbar
/// - Quiet play/pause state change
/// - Smooth volume toggle with expandable slider ("niyoki-to" animation)
/// - mpv video track toggle (`setVideoTrackEnabled`) for low-power audio mode
class PlayerCard extends ConsumerStatefulWidget {
  const PlayerCard({
    super.key,
    this.leadingChromeInset = 0,
    this.trailingChromeInset = 0,
  });

  final double leadingChromeInset;
  final double trailingChromeInset;

  @override
  ConsumerState<PlayerCard> createState() => _PlayerCardState();
}

class _PlayerCardState extends ConsumerState<PlayerCard> {
  final VideoScrubPreviewController _videoScrubPreview =
      VideoScrubPreviewController();
  final GlobalKey _playerHoverBoundsKey = GlobalKey();
  final GlobalKey _ambientVideoBoundsKey = GlobalKey();
  final GlobalKey _ambientArtworkBoundsKey = GlobalKey();
  final GlobalKey _ambientVideoCaptureKey = GlobalKey();
  final GlobalKey _compactPlayerStackKey = GlobalKey();
  final GlobalKey _compactPlayerVisualKey = GlobalKey();
  final GlobalKey _compactPlayerTitleKey = GlobalKey();
  late StateController<Rect?> _ambientApertureController;
  late StateController<Rect?> _pictureInPictureSourceRectController;
  late PlaybackEngine _engine;
  Rect? _lastAmbientAperture;
  bool _ambientBoundsReportScheduled = false;
  bool _pipSourceBoundsReportScheduled = false;
  bool _ambientBoundsNeeded = false;
  bool _ambientSourceInstallScheduled = false;
  bool? _ambientSourceEnabled;
  String? _scrubPreviewWarmSource;
  StreamSubscription? _sub;
  bool _controlsVisible = false;
  bool _isPlaybackPlaying = false;
  bool _pointerOverPlayer = false;
  bool _pointerPressed = false;
  Offset? _lastPointerActivityPosition;
  Timer? _hideTimer;
  Timer? _pendingVideoTapTimer;
  Timer? _compactCinemaHideTimer;
  bool _compactCinemaControlsVisible = false;
  double _compactCinemaSwipeDistance = 0;
  bool _compactCinemaSwipeStartedInTopHalf = false;
  int? _compactCinemaSwipePointer;
  Offset? _compactCinemaSwipeStart;
  int? _playerReturnSwipePointer;
  Offset? _playerReturnSwipeStart;
  int? _compactCinemaPanZoomPointer;
  double _compactCinemaPanZoomDistance = 0;
  double _compactCinemaScrollDistance = 0;
  Timer? _compactCinemaScrollResetTimer;

  // Linear drag scrub over the video
  bool _isLinearDragging = false;
  double _dragAccumulatedDelta = 0.0;
  Duration _dragStartPos = Duration.zero;
  Duration _dragTargetPos = Duration.zero;
  double? _cinemaSeekPositionMs;
  bool _queueSheetExpanded = false;
  double _queueButtonSwipeDistance = 0;
  double _playerExpandSwipeDistance = 0;
  int? _playerExpandSwipePointer;
  Offset? _playerExpandSwipeStart;
  bool _queuePositionReportScheduled = false;
  double? _queueSheetTop;
  String? _visualAspectRatioKey;

  GlobalKey get _activeVisualBoundsKey {
    final artworkMode =
        ref.read(playerViewModeProvider) == PlayerViewMode.image;
    if (artworkMode && _ambientArtworkBoundsKey.currentContext != null) {
      return _ambientArtworkBoundsKey;
    }
    if (!artworkMode && _ambientVideoBoundsKey.currentContext != null) {
      return _ambientVideoBoundsKey;
    }
    return artworkMode ? _ambientVideoBoundsKey : _ambientArtworkBoundsKey;
  }

  double? _visualAspectRatio;

  void _scheduleQueueSheetPositionUpdate() {
    if (_queuePositionReportScheduled) return;
    _queuePositionReportScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _queuePositionReportScheduled = false;
      if (!mounted || _queueSheetExpanded) return;
      final stackObject = _compactPlayerStackKey.currentContext
          ?.findRenderObject();
      final visualObject = _compactPlayerVisualKey.currentContext
          ?.findRenderObject();
      final titleObject = _compactPlayerTitleKey.currentContext
          ?.findRenderObject();
      if (stackObject is! RenderBox ||
          visualObject is! RenderBox ||
          titleObject is! RenderBox ||
          !stackObject.hasSize ||
          !visualObject.hasSize ||
          !titleObject.hasSize) {
        return;
      }
      final visualBottom = visualObject
          .localToGlobal(
            Offset(0, visualObject.size.height),
            ancestor: stackObject,
          )
          .dy;
      final titleTop = titleObject
          .localToGlobal(Offset.zero, ancestor: stackObject)
          .dy;
      final minVisibleSheet = math.min(240.0, stackObject.size.height * 0.36);
      final maxTop = math.max(0.0, stackObject.size.height - minVisibleSheet);
      // Leave a small breathing gap below the image when the queue is opened.
      // This keeps the sheet handle from touching the artwork while still
      // covering the title and metadata below it.
      final belowVideo = visualBottom + 24;
      // If responsive spacing or scrolling puts the title above the measured
      // image edge, start the sheet before the title so it cannot peek above
      // the queue surface.
      final nextTop = math
          .min(belowVideo, titleTop - 8)
          .clamp(0.0, maxTop)
          .toDouble();
      if (_queueSheetTop == null || (_queueSheetTop! - nextTop).abs() > 2) {
        setState(() => _queueSheetTop = nextTop);
      }
    });
  }

  void _requestVisualAspectRatio(MediaItem media, PlayerViewMode mode) {
    final preferArtwork = mode == PlayerViewMode.image;
    final key =
        '${media.id}:${mode.name}:${media.artworkPath}:${media.thumbnailPath}';
    if (_visualAspectRatioKey == key) return;
    _visualAspectRatioKey = key;
    _visualAspectRatio = null;
    unawaited(
      ThumbnailService.aspectRatioForMedia(
            mediaId: media.id,
            localPath: media.localPath,
            artworkPath: media.artworkPath,
            thumbnailPath: media.thumbnailPath,
            preferArtwork: preferArtwork,
          )
          .then((ratio) {
            if (!mounted || _visualAspectRatioKey != key || ratio == null) {
              return;
            }
            setState(() => _visualAspectRatio = ratio);
          })
          .catchError((_) {}),
    );
  }

  void _reportAmbientVideoBounds() {
    _ambientBoundsNeeded = true;
    if (_ambientBoundsReportScheduled) return;
    _ambientBoundsReportScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _ambientBoundsReportScheduled = false;
      if (!mounted) return;
      if (!_ambientBoundsNeeded) {
        _clearAmbientVideoBounds();
        return;
      }
      final renderObject = _activeVisualBoundsKey.currentContext
          ?.findRenderObject();
      final window = MediaQuery.sizeOf(context);
      if (renderObject is! RenderBox ||
          !renderObject.hasSize ||
          window.width <= 0 ||
          window.height <= 0) {
        return;
      }
      // The video frame sits inside FittedBox/RotatedBox in several layouts.
      // RenderBox.size is pre-transform, so use its transformed bounds or the
      // ambient aperture will be the wrong size and shifted from the video.
      final transformed = MatrixUtils.transformRect(
        renderObject.getTransformTo(null),
        Offset.zero & renderObject.size,
      );
      if (transformed.isEmpty) return;
      _storePictureInPictureSourceBounds(transformed, window);
      // Keep the full media bounds even when the window clips part of the
      // player. Clamping here to the visible slice recenters and stretches
      // the edge profile, which makes the ambient continuation lean to one
      // side whenever the video extends beyond the screen edge.
      final aperture = Rect.fromLTWH(
        transformed.left / window.width,
        transformed.top / window.height,
        transformed.width / window.width,
        transformed.height / window.height,
      );
      final previous = _lastAmbientAperture;
      if (previous != null &&
          (previous.left - aperture.left).abs() < 0.001 &&
          (previous.top - aperture.top).abs() < 0.001 &&
          (previous.width - aperture.width).abs() < 0.001 &&
          (previous.height - aperture.height).abs() < 0.001) {
        return;
      }
      _lastAmbientAperture = aperture;
      _ambientApertureController.state = aperture;
    });
  }

  void _schedulePictureInPictureSourceBoundsReport() {
    if (_pipSourceBoundsReportScheduled) return;
    _pipSourceBoundsReportScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pipSourceBoundsReportScheduled = false;
      if (!mounted) return;
      final renderObject = _activeVisualBoundsKey.currentContext
          ?.findRenderObject();
      final window = MediaQuery.sizeOf(context);
      if (renderObject is! RenderBox ||
          !renderObject.hasSize ||
          window.width <= 0 ||
          window.height <= 0) {
        return;
      }
      final transformed = MatrixUtils.transformRect(
        renderObject.getTransformTo(null),
        Offset.zero & renderObject.size,
      );
      if (!transformed.isEmpty) {
        _storePictureInPictureSourceBounds(transformed, window);
      }
    });
  }

  void _storePictureInPictureSourceBounds(Rect bounds, Size window) {
    final normalized = Rect.fromLTWH(
      bounds.left / window.width,
      bounds.top / window.height,
      bounds.width / window.width,
      bounds.height / window.height,
    );
    final previous = ref.read(pictureInPictureSourceRectProvider);
    if (previous != null &&
        (previous.left - normalized.left).abs() < 0.002 &&
        (previous.top - normalized.top).abs() < 0.002 &&
        (previous.width - normalized.width).abs() < 0.002 &&
        (previous.height - normalized.height).abs() < 0.002) {
      return;
    }
    ref.read(pictureInPictureSourceRectProvider.notifier).state = normalized;
  }

  void _clearAmbientVideoBounds() {
    _ambientBoundsNeeded = false;
    final previous = _lastAmbientAperture;
    if (previous == null) return;
    _lastAmbientAperture = null;
    // dispose can run while Flutter is finalizing the widget tree. Defer the
    // provider write until the frame is over, and avoid clearing a newer
    // aperture published by another player surface in the meantime.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_ambientApertureController.mounted) return;
      if (_ambientApertureController.state == previous) {
        _ambientApertureController.state = null;
      }
    });
  }

  void _trackGlobalMousePosition(PointerEvent event) {
    if (event.kind != PointerDeviceKind.mouse || event is! PointerHoverEvent) {
      return;
    }
    final renderObject = _playerHoverBoundsKey.currentContext
        ?.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.hasSize) return;
    final bounds = renderObject.localToGlobal(Offset.zero) & renderObject.size;
    final isInsidePlayer = bounds.contains(event.position);
    if (isInsidePlayer) {
      _showControlsForPointer(event.position);
    } else if (_pointerOverPlayer) {
      _hideTimer?.cancel();
      _pointerOverPlayer = false;
      _lastPointerActivityPosition = null;
      if ((_isPlaybackPlaying || _autoHideVideoControls) &&
          !_isLinearDragging &&
          mounted) {
        setState(() => _controlsVisible = false);
      }
    }
  }

  @override
  void initState() {
    super.initState();
    _pictureInPictureSourceRectController = ref.read(
      pictureInPictureSourceRectProvider.notifier,
    );
    _ambientApertureController = ref.read(
      ambientVideoApertureProvider.notifier,
    );
    WidgetsBinding.instance.pointerRouter.addGlobalRoute(
      _trackGlobalMousePosition,
    );
    _videoScrubPreview.addListener(_refreshAmbientForScrubPreview);
    final engine = _engine = ref.read(engineProvider);
    bool lastInit = engine.snapshot.initialized;
    bool lastPlaying = engine.snapshot.isPlaying;
    _isPlaybackPlaying = lastPlaying;
    double? lastVideoAspectRatio = engine.videoAspectRatio;

    _sub = engine.snapshots.listen((s) {
      if (!mounted) return;
      final videoAspectRatio = engine.videoAspectRatio;
      final previousAspectRatio = lastVideoAspectRatio;
      final aspectRatioChanged =
          (videoAspectRatio == null) != (previousAspectRatio == null) ||
          (videoAspectRatio != null &&
              previousAspectRatio != null &&
              (videoAspectRatio - previousAspectRatio).abs() > 0.001);
      lastVideoAspectRatio = videoAspectRatio;
      if (s.initialized != lastInit) {
        lastInit = s.initialized;
        setState(() {});
      }
      if (s.isPlaying != lastPlaying) {
        lastPlaying = s.isPlaying;
        _isPlaybackPlaying = s.isPlaying;
        if (s.isPlaying) {
          _startHideTimer(reset: true);
        } else if (_autoHideVideoControls) {
          // Video controls follow pointer activity even while paused. Show
          // them briefly on pause, then let the same idle timer hide them.
          _controlsVisible = true;
          _startHideTimer(reset: true);
        } else {
          // Keep the music/image transport available while playback is paused.
          _hideTimer?.cancel();
          _controlsVisible = true;
        }
        setState(() {});
      }
      // media_kit can mark a new source initialized before its video output
      // reports dimensions. Rebuild when the aspect ratio arrives as well;
      // otherwise the new frame can stay hidden behind the artwork until a
      // pause or seek happens to trigger another widget update.
      if (aspectRatioChanged) setState(() {});
    }, onError: (_) {});
    _startHideTimer();
  }

  void _startHideTimer({bool reset = false}) {
    // Rebuilds, stream notifications, and duplicate hover routes must not
    // restart an already-running countdown. Only actual user activity opts in
    // to resetting it.
    if (!reset && _hideTimer?.isActive == true) return;
    _hideTimer?.cancel();
    // Keep video controls available for as long as the pointer remains over
    // the player. The idle timeout starts only after the pointer leaves.
    if (_pointerOverPlayer) return;
    if (!_isPlaybackPlaying && !_autoHideVideoControls) {
      // Paused playback has no idle timeout: users may need time to choose a
      // seek position or another queued item in the music/image player.
      if (!_controlsVisible && mounted) {
        setState(() => _controlsVisible = true);
      }
      return;
    }
    if (!_controlsVisible || _pointerPressed || _isLinearDragging) {
      return;
    }
    _hideTimer = Timer(const Duration(milliseconds: 2400), () {
      if (mounted &&
          _controlsVisible &&
          !_isLinearDragging &&
          !_pointerPressed) {
        setState(() {
          _controlsVisible = false;
        });
      }
    });
  }

  bool get _autoHideVideoControls =>
      ref.read(playerViewModeProvider) == PlayerViewMode.media &&
      !ref.read(cinemaModeProvider);

  void _showControlsForPointer(Offset position) {
    // The global pointer route and this player's MouseRegion both receive each
    // move. Ignore duplicate events and tiny trackpad jitter so they cannot
    // continually restart the idle timer while the pointer is effectively at
    // rest. Comparing against the last accepted position still lets gradual
    // real movement accumulate until it crosses the threshold.
    final previous = _lastPointerActivityPosition;
    if (previous != null && (position - previous).distance < 3) return;
    _lastPointerActivityPosition = position;
    if (!_pointerOverPlayer || !_controlsVisible) {
      setState(() {
        _pointerOverPlayer = true;
        _controlsVisible = true;
      });
    }
    _hideTimer?.cancel();
  }

  void _onPointerHover() {
    if (!_controlsVisible) {
      setState(() {
        _controlsVisible = true;
      });
    }
    _startHideTimer(reset: true);
  }

  void _onControlsExit() {
    if (_pointerOverPlayer) {
      _startHideTimer();
    } else if (!_isLinearDragging && !_pointerPressed && mounted) {
      _hideTimer?.cancel();
      setState(() => _controlsVisible = false);
    }
  }

  void _onPointerDown(PointerDownEvent _) {
    _pointerPressed = true;
    _hideTimer?.cancel();
    if (!_controlsVisible) {
      setState(() => _controlsVisible = true);
    }
  }

  void _onPointerUp(PointerEvent _) {
    _pointerPressed = false;
    _startHideTimer(reset: true);
  }

  void _showCompactCinemaControls() {
    _compactCinemaHideTimer?.cancel();
    _compactCinemaScrollResetTimer?.cancel();
    if (!_compactCinemaControlsVisible && mounted) {
      setState(() => _compactCinemaControlsVisible = true);
    }
    _compactCinemaHideTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) {
        setState(() => _compactCinemaControlsVisible = false);
      }
    });
  }

  Widget _buildCinemaVideoLayer({
    required MediaItem media,
    required PlaybackSnapshot snap,
    required PlaybackEngine engine,
    bool rotateForPhone = false,
  }) {
    if (supportsDetachedDesktopPip && ref.watch(pictureInPictureProvider)) {
      // Queue changes temporarily reset the host snapshot while the next
      // source opens. Keep the PiP notice visible instead of falling back to
      // the item's low-resolution library thumbnail during that gap.
      return _pipNoticeSurface(engine);
    }
    if (snap.initialized) {
      if (rotateForPhone) {
        return RotatedBox(
          key: _ambientVideoBoundsKey,
          quarterTurns: 1,
          child: engine.videoAspectRatio == null
              ? const SizedBox.shrink()
              : PipVideoSurface(engine: engine, fit: BoxFit.cover),
        );
      }
      return Stack(
        fit: StackFit.expand,
        children: [
          // Leave space outside the source frame black instead of stretching
          // a thumbnail into a blurred, unrelated-looking backdrop.
          const Positioned.fill(child: ColoredBox(color: Colors.black)),
          Center(
            child: AspectRatio(
              key: _ambientVideoBoundsKey,
              aspectRatio: engine.videoAspectRatio ?? (16 / 9),
              child: engine.videoAspectRatio == null
                  ? const SizedBox.shrink()
                  : PipVideoSurface(engine: engine, fit: BoxFit.contain),
            ),
          ),
        ],
      );
    }
    return ThumbImage(
      seed: media.id,
      mediaId: media.id,
      localPath: media.localPath,
      expand: true,
    );
  }

  Widget _cinemaMetadata(MediaItem media, {double bottom = 32, bool? visible}) {
    final creator = formatCreatorNames(media.artist);
    final isVisible = visible ?? _pointerOverPlayer;
    return Positioned(
      left: 28,
      bottom: bottom,
      child: AnimatedOpacity(
        opacity: isVisible ? 1 : 0,
        duration: const Duration(milliseconds: 180),
        child: IgnorePointer(
          ignoring: !isVisible,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: MediaQuery.sizeOf(context).width * 0.55,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                InkWell(
                  borderRadius: BorderRadius.circular(4),
                  onTap: () =>
                      ref.read(videoOpenRequestProvider.notifier).state =
                          media.id,
                  child: Text(
                    key: const ValueKey('cinema-title'),
                    displayTitle(media.title),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                      shadows: [Shadow(color: Colors.black87, blurRadius: 10)],
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  key: const ValueKey('cinema-creator'),
                  creator.isEmpty ? ref.tr('creator_not_set') : creator,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 14,
                    shadows: [Shadow(color: Colors.black87, blurRadius: 8)],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// The PiP notice should occupy the same frame the video would have used,
  /// not the whole center pane. Letterbox the surrounding area instead.
  Widget _pipNoticeSurface(PlaybackEngine engine) {
    final reported = engine.videoAspectRatio;
    // media_kit can briefly report a stale or nonsensical ratio while a new
    // source opens. Fall back to a normal video shape instead of stretching
    // the notice into a bizarre wide strip.
    final ratio =
        reported != null &&
            reported.isFinite &&
            reported >= 0.5 &&
            reported <= 2.5
        ? reported
        : 16 / 9;
    return Stack(
      fit: StackFit.expand,
      children: [
        // The area outside the video frame keeps the surrounding page
        // background; only the frame itself is black.
        Center(
          child: AspectRatio(
            aspectRatio: ratio.isFinite && ratio > 0 ? ratio : 16 / 9,
            child: PipVideoSurface(engine: engine, fit: BoxFit.contain),
          ),
        ),
      ],
    );
  }

  Widget _videoSurface(PlaybackEngine engine, {BoxFit fit = BoxFit.contain}) {
    // Video stays as an untouched foreground surface. Ambient colors are
    // rendered only in the surrounding app canvas beneath this aperture.
    return PipVideoSurface(engine: engine, fit: fit);
  }

  void _refreshAmbientForScrubPreview() {
    if (!_videoScrubPreview.active || !_videoScrubPreview.frameReady) return;
    ref.read(ambientFrameProvider.notifier).captureScrubPreview();
  }

  Widget _artworkImageSurface(
    MediaItem media,
    PlaybackEngine engine, {
    bool highRes = false,
    double radius = 8,
  }) {
    return Stack(
      fit: StackFit.expand,
      children: [
        // iOS PiP needs an attached AVPlayerLayer. Keep the layer mounted
        // behind the artwork so the system can take it over when PiP starts.
        if (defaultTargetPlatform == TargetPlatform.iOS)
          Positioned.fill(
            child: IgnorePointer(
              child: Opacity(opacity: 0.001, child: _videoSurface(engine)),
            ),
          ),
        ThumbImage(
          seed: media.id,
          mediaId: media.id,
          localPath: media.localPath,
          forceArtwork: true,
          expand: true,
          highRes: highRes,
          radius: radius,
        ),
      ],
    );
  }

  Future<ui.Image?> _captureAmbientVideoFrame() async {
    final renderObject = _ambientVideoCaptureKey.currentContext
        ?.findRenderObject();
    if (renderObject is! RenderRepaintBoundary || !renderObject.hasSize) {
      return null;
    }
    final size = renderObject.size;
    if (size.width <= 0 || size.height <= 0) return null;
    final pixelRatio = math.min(
      1.0,
      math.min(480 / size.width, 320 / size.height),
    );
    try {
      return await renderObject.toImage(pixelRatio: pixelRatio);
    } catch (_) {
      return null;
    }
  }

  void _onSwitchMode(PlayerViewMode newMode) {
    _onPointerHover();
    ref.read(playerViewModeProvider.notifier).select(newMode);
    // Keep the player layout in place while the visual smoothly changes mode.
    unawaited(ref.read(playbackControllerProvider).syncCurrentViewSource());
  }

  void _openCompactQueue() {
    ref.read(queueLyricsPreferenceProvider.notifier).state =
        QueueLyricsPreference.queue;
    ref.read(lyricsPanelProvider.notifier).state = false;
    ref.read(queueVisibleProvider.notifier).state = true;
    setState(() => _queueSheetExpanded = false);
  }

  void _closeCompactQueue() {
    ref.read(queueVisibleProvider.notifier).state = false;
    setState(() => _queueSheetExpanded = false);
  }

  void _returnToLibrary() {
    ref.read(viewingPlayerProvider.notifier).state = false;
    ref.read(queueVisibleProvider.notifier).state = false;
  }

  Widget _playPauseGlyph(bool isPlaying, double size, Color color) =>
      AnimatedSwitcher(
        duration: const Duration(milliseconds: 90),
        switchInCurve: Curves.easeOut,
        switchOutCurve: Curves.easeIn,
        transitionBuilder: (child, animation) =>
            FadeTransition(opacity: animation, child: child),
        child: Icon(
          isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
          key: ValueKey(isPlaying),
          color: color,
          size: size,
        ),
      );

  Future<void> _saveTemporaryToLibrary(
    BuildContext context,
    MediaItem media,
  ) async {
    try {
      await ref.read(libraryProvider.notifier).saveTemporaryMedia(media.id);
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(ref.tr('saved_to_library'))));
      }
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              ref.tr('file_open_failed').replaceAll('{error}', '$error'),
            ),
          ),
        );
      }
    }
  }

  void _showAddToPlaylist(BuildContext context, MediaItem media) {
    final playlists = ref
        .read(libraryProvider)
        .playlists
        .where((playlist) => !playlist.isSmart)
        .toList();
    if (playlists.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(ref.tr('empty_playlist'))));
      return;
    }
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(20, 18, 20, 8),
              child: Text(
                ref.tr('add_playlist'),
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
              ),
            ),
            for (final playlist in playlists)
              ListTile(
                leading: const Icon(Icons.playlist_add_rounded),
                title: Text(displayTitle(playlist.name)),
                onTap: () async {
                  Navigator.pop(sheetContext);
                  await ref
                      .read(libraryProvider.notifier)
                      .addToPlaylist(playlist.id, media.id);
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(
                          ref
                              .tr('added_to_playlist')
                              .replaceAll(
                                '{name}',
                                displayTitle(playlist.name),
                              ),
                        ),
                        duration: const Duration(seconds: 2),
                      ),
                    );
                  }
                },
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _openSubtitleFile(PlaybackEngine engine) async {
    try {
      String? path;
      if (Platform.isMacOS) {
        path = await const MethodChannel(
          'yureru/media_picker',
        ).invokeMethod<String>('pickSubtitleFile');
      } else {
        final result = await FilePicker.platform.pickFiles(
          type: FileType.custom,
          allowedExtensions: const ['srt', 'ass', 'ssa'],
          allowMultiple: false,
          withData: false,
        );
        path = result?.files.single.path;
      }
      if (path == null) return;
      await engine.openSubtitleTrack(path);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${ref.tr('file_open_failed')}: $error')),
      );
    }
  }

  Future<void> _selectSubtitle(PlaybackEngine engine, String value) async {
    try {
      if (value == 'find_embedded') {
        await engine.enableSubtitleTracks();
      } else {
        await engine.selectSubtitleTrack(value == 'off' ? null : value);
      }
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${ref.tr('file_open_failed')}: $error')),
      );
    }
  }

  Future<void> _selectAudioTrack(PlaybackEngine engine, String? id) async {
    try {
      await engine.selectAudioTrack(id);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${ref.tr('file_open_failed')}: $error')),
      );
    }
  }

  Future<void> _openAudioTrackPicker(PlaybackEngine engine) async {
    try {
      await engine.enableAudioTracks();
      if (!mounted) return;
      final tracks = engine.audioTracks;
      if (tracks.length < 2) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(ref.tr('audio_tracks_none'))));
        return;
      }
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(ref.tr('audio_tracks')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: Icon(
                  tracks.every((track) => !track.selected)
                      ? Icons.check_rounded
                      : Icons.volume_off_outlined,
                ),
                title: Text(ref.tr('audio_off')),
                onTap: () {
                  Navigator.of(dialogContext).pop();
                  unawaited(_selectAudioTrack(engine, null));
                },
              ),
              for (final track in tracks)
                ListTile(
                  leading: Icon(
                    track.selected
                        ? Icons.check_rounded
                        : Icons.audiotrack_outlined,
                  ),
                  title: Text(track.label),
                  selected: track.selected,
                  onTap: () {
                    Navigator.of(dialogContext).pop();
                    unawaited(_selectAudioTrack(engine, track.id));
                  },
                ),
            ],
          ),
        ),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${ref.tr('file_open_failed')}: $error')),
      );
    }
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _pendingVideoTapTimer?.cancel();
    _compactCinemaHideTimer?.cancel();
    _sub?.cancel();
    _videoScrubPreview.removeListener(_refreshAmbientForScrubPreview);
    WidgetsBinding.instance.pointerRouter.removeGlobalRoute(
      _trackGlobalMousePosition,
    );
    _clearAmbientVideoBounds();
    final pictureInPictureSourceRect =
        _pictureInPictureSourceRectController.state;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_pictureInPictureSourceRectController.mounted &&
          _pictureInPictureSourceRectController.state ==
              pictureInPictureSourceRect) {
        _pictureInPictureSourceRectController.state = null;
      }
    });
    _engine.setAmbientFrameSource(null);
    _videoScrubPreview.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final availableWidth = constraints.hasBoundedWidth
          ? constraints.maxWidth
          : MediaQuery.sizeOf(context).width;
      return _buildForWidth(context, availableWidth);
    },
  );

  Widget _buildForWidth(BuildContext context, double screenWidth) {
    final q = ref.watch(queueProvider);
    final lib = ref.watch(libraryProvider);
    final engine = ref.watch(engineProvider);
    final ctl = ref.read(playbackControllerProvider);
    final mode = ref.watch(playerViewModeProvider);
    final ambientLightEnabled = ref.watch(ambientLightProvider);
    final videoLyricsSettings = ref.watch(videoLyricsSettingsProvider);
    final fullPlayerView = ref.watch(viewingPlayerProvider);
    final snap = engine.snapshot;
    final media = q.currentId == null ? null : lib.byId(q.currentId!);
    if (media == null) return const SizedBox.shrink();
    _schedulePictureInPictureSourceBoundsReport();
    final canSwitchMode = media.viewAvailability == MediaViewAvailability.both;
    _requestVisualAspectRatio(media, mode);
    final reportedAspectRatio = engine.videoAspectRatio;
    final pipActive =
        supportsDetachedDesktopPip && ref.watch(pictureInPictureProvider);
    final hasValidVideoAspectRatio =
        reportedAspectRatio != null &&
        reportedAspectRatio.isFinite &&
        reportedAspectRatio > 0;
    final isSelectedThumbnailJacket =
        mode == PlayerViewMode.image &&
        media.artworkPath == null &&
        media.thumbnailPath != null;
    final videoAspectRatio = hasValidVideoAspectRatio
        ? reportedAspectRatio
        : (16 / 9);
    // Video mode must follow the decoder's actual frame ratio. The thumbnail
    // can have been cropped or encoded at a different ratio, so using its
    // dimensions here makes the player jump after the image metadata loads.
    // Jacket mode uses the selected image's own dimensions instead.
    final visualAspectRatio = mode == PlayerViewMode.media
        ? videoAspectRatio
        : (_visualAspectRatio ??
              (isSelectedThumbnailJacket ? 1.0 : videoAspectRatio));
    final videoLayoutWidth = screenWidth;
    // The player lives inside the center pane, which is already narrower than
    // the window when the sidebar and queue are open. Keep the desktop layout
    // until that actual pane can no longer fit its toolbar and transport row.
    // Keep the player in its touch layout throughout the tablet shell range.
    // The app switches to the desktop shell at 1000px, where the queue is a
    // side panel; below that width the compact player's queue sheet is used.
    final isCompact = screenWidth < LayoutMetrics.largeDesktopQueueBreakpoint;
    final isUltraCompact = screenWidth < 380;
    final previousNextIconSize = isUltraCompact
        ? 24.0
        : (isCompact ? 28.0 : 34.0);
    // Preserve the desktop proportion (60px play glyph to 34px skip glyph)
    // at every responsive size so the primary action remains visually primary.
    final playPauseIconSize = previousNextIconSize * 60 / 34;
    final isCinema = ref.watch(cinemaModeProvider);
    if (Platform.isAndroid &&
        mode == PlayerViewMode.media &&
        !isCinema &&
        snap.initialized &&
        _scrubPreviewWarmSource != media.localPath) {
      _scrubPreviewWarmSource = media.localPath;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            ref.read(queueProvider).currentId != media.id ||
            ref.read(playerViewModeProvider) != PlayerViewMode.media ||
            ref.read(cinemaModeProvider)) {
          return;
        }
        // Android's decoder startup can take longer than a finger stays on
        // the seek bar. Warm a muted, paused preview decoder while the video
        // is already playing so drag updates can show frames immediately.
        unawaited(
          _videoScrubPreview.prepare(
            media.localPath,
            position: engine.snapshot.position,
          ),
        );
      });
    }
    final exitExpandedShortcut = ref
        .watch(keyboardShortcutsProvider)[AppShortcutAction.exitExpandedView]!
        .label(macOS: defaultTargetPlatform == TargetPlatform.macOS);
    final useVideoOverlay = mode == PlayerViewMode.media && !isCinema;
    if (_ambientSourceEnabled != useVideoOverlay &&
        !_ambientSourceInstallScheduled) {
      _ambientSourceInstallScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _ambientSourceInstallScheduled = false;
        if (!mounted) return;
        // A quick video ↔ jacket or cinema transition can happen before this
        // frame callback runs. Read the current mode here so an older build
        // cannot detach the live video capture source after the user returned
        // to video mode.
        final shouldCaptureVideo =
            ref.read(playerViewModeProvider) == PlayerViewMode.media &&
            !ref.read(cinemaModeProvider);
        _ambientSourceEnabled = shouldCaptureVideo;
        engine.setAmbientFrameSource(
          shouldCaptureVideo ? _captureAmbientVideoFrame : null,
        );
        if (shouldCaptureVideo) {
          ref.read(ambientFrameProvider.notifier).captureSourceChanged();
        }
      });
    }
    if (snap.initialized && mode == PlayerViewMode.media && !isCinema) {
      _reportAmbientVideoBounds();
    } else {
      _ambientBoundsNeeded = false;
      if (_lastAmbientAperture != null && !_ambientBoundsReportScheduled) {
        _ambientBoundsReportScheduled = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _ambientBoundsReportScheduled = false;
          if (!mounted) return;
          if (_ambientBoundsNeeded) {
            _reportAmbientVideoBounds();
          } else {
            _clearAmbientVideoBounds();
          }
        });
      }
    }

    if (isCompact) {
      return AnimatedSwitcher(
        duration: const Duration(milliseconds: 320),
        switchInCurve: Curves.easeOutCubic,
        switchOutCurve: Curves.easeInCubic,
        transitionBuilder: (child, animation) {
          final scale = Tween<double>(begin: 0.9, end: 1).animate(animation);
          return ClipRect(
            child: FadeTransition(
              opacity: animation,
              child: ScaleTransition(scale: scale, child: child),
            ),
          );
        },
        child: isCinema
            ? _buildCompactCinemaPlayer(
                context,
                key: const ValueKey('compact-cinema'),
                media: media,
                snap: snap,
                mode: mode,
                engine: engine,
              )
            : _buildCompactPlayer(
                context,
                key: const ValueKey('compact-player'),
                media: media,
                snap: snap,
                mode: mode,
                ctl: ctl,
                q: q,
                lib: lib,
                engine: engine,
              ),
      );
    }

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final textPrimary = themeTextPrimary(context);
    final textSub = themeTextSub(context);
    // Video controls sit on a bright, blurred player surface in light theme
    // even when ambient lighting is turned off. Keep their foreground dark
    // for the whole light-theme video mode so it never falls back to white on
    // the plain light scaffold.
    final useLightAmbientControls = useVideoOverlay && !isDark;
    final darkAmbientGlass = useVideoOverlay && ambientLightEnabled && isDark;
    final playerTextPrimary = useVideoOverlay && !useLightAmbientControls
        ? Colors.white
        : textPrimary;
    final playerTextSub = useVideoOverlay && !useLightAmbientControls
        ? Colors.white70
        : textSub;
    final transportIconColor = useVideoOverlay && !useLightAmbientControls
        ? Colors.white70
        : (isDark ? const Color(0xFFA9A9A9) : const Color(0xFF5D5D5D));
    final playIconColor = transportIconColor;
    return MouseRegion(
      key: _playerHoverBoundsKey,
      // Hide the cursor only with the same idle state that hides the video
      // controls; movement reveals both together so the cursor cannot linger
      // over an otherwise clean playback frame.
      cursor: _controlsVisible
          ? SystemMouseCursors.basic
          : SystemMouseCursors.none,
      // Do not reveal on enter alone: on macOS this may be synthesized when
      // the window/widget appears beneath a stationary cursor. Actual pointer
      // movement arrives through onHover and the global pointer route.
      onHover: (event) {
        if (mounted) _showControlsForPointer(event.position);
      },
      onExit: (_) {
        if (mounted) {
          _hideTimer?.cancel();
          // A release can be swallowed when the pointer exits through an
          // overlapping pane. Leaving the player ends ordinary press state;
          // active seek drags remain tracked separately.
          _pointerPressed = false;
          setState(() {
            _pointerOverPlayer = false;
            _lastPointerActivityPosition = null;
            if (!_isLinearDragging) {
              _controlsVisible = false;
            }
          });
        }
      },
      child: Listener(
        key: const ValueKey('player-return-to-library-swipe'),
        onPointerDown: (event) {
          _onPointerDown(event);
          if (isCinema || event.kind != PointerDeviceKind.touch) return;
          if (event.localPosition.dy >
              MediaQuery.sizeOf(context).height * 0.5) {
            _playerReturnSwipePointer = null;
            _playerReturnSwipeStart = null;
            return;
          }
          _playerReturnSwipePointer = event.pointer;
          _playerReturnSwipeStart = event.localPosition;
        },
        onPointerMove: (event) {
          if (event.pointer != _playerReturnSwipePointer) return;
          final start = _playerReturnSwipeStart;
          if (start == null) return;
          final delta = event.localPosition - start;
          if (delta.dy > 40 && delta.dy > delta.dx.abs() * 1.15) {
            _playerReturnSwipePointer = null;
            _playerReturnSwipeStart = null;
            _returnToLibrary();
          }
        },
        onPointerUp: (event) {
          _onPointerUp(event);
          if (event.pointer != _playerReturnSwipePointer) return;
          final start = _playerReturnSwipeStart;
          _playerReturnSwipePointer = null;
          _playerReturnSwipeStart = null;
          if (start == null) return;
          final delta = event.localPosition - start;
          if (delta.dy > 40 && delta.dy > delta.dx.abs() * 1.15) {
            _returnToLibrary();
          }
        },
        onPointerCancel: (event) {
          _onPointerUp(event);
          if (event.pointer == _playerReturnSwipePointer) {
            _playerReturnSwipePointer = null;
            _playerReturnSwipeStart = null;
          }
        },
        child: Stack(
          alignment: Alignment.center,
          children: [
            // Main Visual Layer (Video or Artwork with smooth cross-fade animation)
            // Also supports two-finger/mouse linear horizontal drag to scrub through video seamlessly
            Positioned.fill(
              child: Padding(
                padding: isCinema
                    ? EdgeInsets.zero
                    : EdgeInsets.fromLTRB(
                        (isCompact ? 16 : 32) +
                            (isCompact ? 0 : widget.leadingChromeInset),
                        mode == PlayerViewMode.image
                            ? (isCompact ? 48 : 52)
                            : (isCompact ? 68 : 80),
                        (isCompact ? 16 : 32) +
                            (isCompact ? 0 : widget.trailingChromeInset),
                        mode == PlayerViewMode.image
                            ? (isCompact ? 88 : 96)
                            : (isCompact ? 120 : 150),
                      ),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onHorizontalDragStart: (details) {
                    _onPointerHover();
                    _isLinearDragging = true;
                    _dragAccumulatedDelta = 0.0;
                    _dragStartPos = engine.snapshot.position;
                    _dragTargetPos = _dragStartPos;
                    if (media.localPath.isNotEmpty) {
                      unawaited(
                        _videoScrubPreview.begin(
                          media.localPath,
                          _dragStartPos,
                        ),
                      );
                    }
                  },
                  onHorizontalDragUpdate: (details) {
                    _onPointerHover();
                    _dragAccumulatedDelta += details.delta.dx;
                    final dur = engine.snapshot.duration;
                    if (dur.inMilliseconds > 0 && videoLayoutWidth > 0) {
                      // Scale the drag to total duration so the same gesture
                      // covers a comparable fraction of short clips and
                      // feature-length videos on any center-pane width.
                      final dragFraction =
                          _dragAccumulatedDelta / videoLayoutWidth;
                      final deltaMs = (dragFraction * dur.inMilliseconds)
                          .round();
                      final targetMs = (_dragStartPos.inMilliseconds + deltaMs)
                          .clamp(0, dur.inMilliseconds);
                      _dragTargetPos = Duration(milliseconds: targetMs);
                      _videoScrubPreview.update(_dragTargetPos);
                    }
                  },
                  onHorizontalDragEnd: (details) async {
                    try {
                      await ctl.seekTo(_dragTargetPos);
                    } finally {
                      _videoScrubPreview.finish();
                      _isLinearDragging = false;
                      _startHideTimer(reset: true);
                    }
                  },
                  onHorizontalDragCancel: () {
                    _isLinearDragging = false;
                    _videoScrubPreview.finish();
                    _startHideTimer(reset: true);
                  },
                  onTap: () {
                    // Delay the single-tap action just beyond Flutter's
                    // double-tap recognition window so the first tap of a
                    // fullscreen gesture cannot also pause the video.
                    _pendingVideoTapTimer?.cancel();
                    _pendingVideoTapTimer = Timer(
                      const Duration(milliseconds: 330),
                      () {
                        if (!mounted) return;
                        if (isCompact) {
                          // Touch layouts keep the seek and transport controls
                          // visible; tapping the video must not hide them.
                        } else {
                          _onPointerHover();
                          ctl.toggle();
                        }
                      },
                    );
                  },
                  onDoubleTap: () {
                    // Keep double-tapping the video from unexpectedly
                    // switching to cinema mode. Use the explicit fullscreen
                    // control for that action.
                    _pendingVideoTapTimer?.cancel();
                  },
                  child: PressAndHoldSpeedSurface(
                    enabled: mode == PlayerViewMode.media,
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 280),
                      switchInCurve: Curves.easeInOut,
                      switchOutCurve: Curves.easeInOut,
                      child:
                          supportsDetachedDesktopPip &&
                              ref.watch(pictureInPictureProvider)
                          ? SizedBox.expand(
                              key: const ValueKey('detached-pip-placeholder'),
                              child: _pipNoticeSurface(engine),
                            )
                          : mode == PlayerViewMode.media
                          ? SizedBox.expand(
                              key: const ValueKey('player-mode-media'),
                              child: isCinema
                                  ? _buildCinemaVideoLayer(
                                      media: media,
                                      snap: snap,
                                      engine: engine,
                                      rotateForPhone:
                                          isCompact &&
                                          MediaQuery.sizeOf(context).height >
                                              screenWidth,
                                    )
                                  : FittedBox(
                                      fit: isCinema
                                          ? BoxFit.cover
                                          : BoxFit.contain,
                                      clipBehavior: Clip.none,
                                      child: SizedBox(
                                        width: videoLayoutWidth,
                                        height:
                                            videoLayoutWidth /
                                            visualAspectRatio,
                                        child: Stack(
                                          clipBehavior: Clip.none,
                                          children: [
                                            Container(
                                              key: _ambientVideoBoundsKey,
                                              decoration: BoxDecoration(
                                                color: Colors.black,
                                                borderRadius: isCinema
                                                    ? BorderRadius.zero
                                                    : BorderRadius.circular(20),
                                                boxShadow:
                                                    isCinema ||
                                                        ambientLightEnabled
                                                    ? null
                                                    : [
                                                        BoxShadow(
                                                          color: Colors.black
                                                              .withValues(
                                                                alpha: isDark
                                                                    ? 0.7
                                                                    : 0.2,
                                                              ),
                                                          blurRadius: 40,
                                                          offset: const Offset(
                                                            0,
                                                            14,
                                                          ),
                                                        ),
                                                      ],
                                              ),
                                              // Preserve one fine outline so
                                              // the video remains distinct from
                                              // its blurred ambient spill.
                                              foregroundDecoration:
                                                  ambientLightEnabled &&
                                                      !isCinema
                                                  ? BoxDecoration(
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            20,
                                                          ),
                                                      border: Border.all(
                                                        // The player itself is
                                                        // dark even in light UI;
                                                        // use a light keyline in
                                                        // both themes so the
                                                        // video/glow boundary
                                                        // stays visible.
                                                        color: Colors.white
                                                            .withValues(
                                                              alpha: 0.16,
                                                            ),
                                                        width: 1,
                                                      ),
                                                    )
                                                  : null,
                                              clipBehavior: Clip.antiAlias,
                                              child: snap.initialized
                                                  ? RepaintBoundary(
                                                      key:
                                                          _ambientVideoCaptureKey,
                                                      child: Stack(
                                                        fit: StackFit.expand,
                                                        children: [
                                                          if (hasValidVideoAspectRatio)
                                                            const ColoredBox(
                                                              color:
                                                                  Colors.black,
                                                            )
                                                          else
                                                            ThumbImage(
                                                              seed: media.id,
                                                              mediaId: media.id,
                                                              localPath: media
                                                                  .localPath,
                                                              expand: true,
                                                            ),
                                                          if (hasValidVideoAspectRatio)
                                                            AnimatedSwitcher(
                                                              duration:
                                                                  const Duration(
                                                                    milliseconds:
                                                                        260,
                                                                  ),
                                                              switchInCurve: Curves
                                                                  .easeOutCubic,
                                                              switchOutCurve:
                                                                  Curves
                                                                      .easeInCubic,
                                                              transitionBuilder:
                                                                  (
                                                                    child,
                                                                    animation,
                                                                  ) => FadeTransition(
                                                                    opacity:
                                                                        animation,
                                                                    child: ScaleTransition(
                                                                      scale:
                                                                          Tween<double>(
                                                                            begin:
                                                                                0.9,
                                                                            end:
                                                                                1,
                                                                          ).animate(
                                                                            animation,
                                                                          ),
                                                                      child:
                                                                          child,
                                                                    ),
                                                                  ),
                                                              child: KeyedSubtree(
                                                                key: ValueKey(
                                                                  pipActive
                                                                      ? 'player-pip-surface'
                                                                      : 'player-video-surface',
                                                                ),
                                                                child: pipActive
                                                                    ? _pipNoticeSurface(
                                                                        engine,
                                                                      )
                                                                    : _videoSurface(
                                                                        engine,
                                                                      ),
                                                              ),
                                                            ),
                                                          if (!pipActive &&
                                                              mode ==
                                                                  PlayerViewMode
                                                                      .media)
                                                            VideoScrubPreviewSurface(
                                                              preview:
                                                                  _videoScrubPreview,
                                                            ),
                                                          if (videoLyricsSettings
                                                              .enabled)
                                                            VideoLyricsOverlay(
                                                              key: ValueKey(
                                                                'video-lyrics-${media.id}',
                                                              ),
                                                              media: media,
                                                              engine: engine,
                                                              settings:
                                                                  videoLyricsSettings,
                                                            ),
                                                        ],
                                                      ),
                                                    )
                                                  : Stack(
                                                      fit: StackFit.expand,
                                                      children: [
                                                        ThumbImage(
                                                          seed: media.id,
                                                          mediaId: media.id,
                                                          localPath:
                                                              media.localPath,
                                                          expand: true,
                                                        ),
                                                        Container(
                                                          color: Colors.black45,
                                                          child: Column(
                                                            mainAxisAlignment:
                                                                MainAxisAlignment
                                                                    .center,
                                                            children: [
                                                              CircularProgressIndicator(
                                                                strokeWidth: 3,
                                                              ),
                                                              SizedBox(
                                                                height: 14,
                                                              ),
                                                              Text(
                                                                ref.tr(
                                                                  'loading',
                                                                ),
                                                                style: TextStyle(
                                                                  fontSize: 13,
                                                                  color: Colors
                                                                      .white70,
                                                                ),
                                                              ),
                                                            ],
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                            )
                          : Center(
                              key: const ValueKey('player-mode-image'),
                              child: AspectRatio(
                                // Artwork sets its own frame. When the image
                                // loads this becomes its natural aspect ratio.
                                aspectRatio: visualAspectRatio,
                                child: Container(
                                  key: _ambientArtworkBoundsKey,
                                  decoration: BoxDecoration(
                                    color: themeCard(context),
                                    borderRadius: BorderRadius.circular(24),
                                    // Ambient light already gives the sleeve a
                                    // soft separation from the room. The usual
                                    // heavy drop shadow reads as a thin second
                                    // outline against that moving background.
                                    boxShadow: ambientLightEnabled
                                        ? const []
                                        : [
                                            BoxShadow(
                                              color: Colors.black.withValues(
                                                alpha: isDark ? 0.6 : 0.15,
                                              ),
                                              blurRadius: 48,
                                              spreadRadius: 4,
                                              offset: const Offset(0, 16),
                                            ),
                                          ],
                                  ),
                                  clipBehavior: Clip.antiAlias,
                                  child: Stack(
                                    children: [
                                      Center(
                                        child: Container(
                                          width: 72,
                                          height: 72,
                                          decoration: BoxDecoration(
                                            color: Colors.black,
                                            borderRadius: BorderRadius.circular(
                                              12,
                                            ),
                                          ),
                                          child: Image.asset(
                                            'assets/yureru_logo.png',
                                            fit: BoxFit.contain,
                                          ),
                                        ),
                                      ),
                                      _artworkImageSurface(
                                        media,
                                        engine,
                                        radius: 0,
                                        highRes: true,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                    ),
                  ),
                ),
              ),
            ),

            if (isCinema) _cinemaMetadata(media),

            // 3. Top Floating Capsule: Collapse Button + Media / Image Mode Switcher (or pure cinema exit button)
            Positioned(
              top: 14,
              left: 16 + widget.leadingChromeInset,
              right: 16 + widget.trailingChromeInset,
              child: MouseRegion(
                onExit: (_) => _onControlsExit(),
                child: IgnorePointer(
                  ignoring: !(isCinema
                      ? _pointerOverPlayer
                      : useVideoOverlay
                      ? _controlsVisible
                      : _controlsVisible),
                  child: ExcludeSemantics(
                    excluding: !(isCinema
                        ? _pointerOverPlayer
                        : useVideoOverlay
                        ? _controlsVisible
                        : _controlsVisible),
                    child: AnimatedOpacity(
                      // In cinema mode, reveal the exit affordance only while
                      // the pointer is over the player. Touch layouts keep
                      // their always-visible exit button below.
                      opacity:
                          (isCinema
                              ? _pointerOverPlayer
                              : useVideoOverlay
                              ? _controlsVisible
                              : _controlsVisible)
                          ? 1.0
                          : 0.0,
                      duration: const Duration(milliseconds: 240),
                      curve: Curves.easeInOut,
                      child: isCinema
                          ? Align(
                              alignment: Alignment.topRight,
                              child: ClipOval(
                                child: BackdropFilter(
                                  filter: ui.ImageFilter.blur(
                                    sigmaX: 18,
                                    sigmaY: 18,
                                  ),
                                  child: Container(
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: isDark
                                          ? const Color(0xFFE2E2E2)
                                          : const Color(0xFF232323),
                                      border: Border.all(
                                        color: isDark
                                            ? Colors.white.withValues(
                                                alpha: 0.2,
                                              )
                                            : Colors.black.withValues(
                                                alpha: 0.15,
                                              ),
                                        width: 1,
                                      ),
                                      boxShadow: [
                                        BoxShadow(
                                          color: Colors.black.withValues(
                                            alpha: 0.5,
                                          ),
                                          blurRadius: 16,
                                          offset: const Offset(0, 4),
                                        ),
                                      ],
                                    ),
                                    child: IconButton(
                                      tooltip:
                                          '${ref.tr('close_fullscreen')} ($exitExpandedShortcut)',
                                      icon: const Icon(
                                        Icons.fullscreen_exit_rounded,
                                        size: 26,
                                      ),
                                      color: isDark
                                          ? const Color(0xFF353535)
                                          : Colors.white,
                                      onPressed: () {
                                        _onPointerHover();
                                        ref
                                                .read(
                                                  cinemaModeProvider.notifier,
                                                )
                                                .state =
                                            false;
                                      },
                                    ),
                                  ),
                                ),
                              ),
                            )
                          : Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                // Collapse / Back to library button (especially important for mobile/narrow view)
                                ClipOval(
                                  child: BackdropFilter(
                                    filter: ui.ImageFilter.blur(
                                      sigmaX: 18,
                                      sigmaY: 18,
                                    ),
                                    child: Container(
                                      decoration: BoxDecoration(
                                        shape: BoxShape.circle,
                                        color: isDark
                                            ? Colors.black.withValues(
                                                alpha: 0.5,
                                              )
                                            : Colors.white.withValues(
                                                alpha: 0.85,
                                              ),
                                        border: Border.all(
                                          color: themeBorder(context),
                                          width: 1,
                                        ),
                                        boxShadow: [
                                          BoxShadow(
                                            color: Colors.black.withValues(
                                              alpha: isDark ? 0.3 : 0.1,
                                            ),
                                            blurRadius: 16,
                                            offset: const Offset(0, 4),
                                          ),
                                        ],
                                      ),
                                      child: IconButton(
                                        tooltip: ref.tr('library'),
                                        icon: const Icon(
                                          Icons.keyboard_arrow_down_rounded,
                                          size: 26,
                                        ),
                                        color: textPrimary,
                                        onPressed: _returnToLibrary,
                                      ),
                                    ),
                                  ),
                                ),

                                // Media / Image Mode Switcher capsule
                                if (canSwitchMode)
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(24),
                                    child: BackdropFilter(
                                      filter: ui.ImageFilter.blur(
                                        sigmaX: 18,
                                        sigmaY: 18,
                                      ),
                                      child: Container(
                                        decoration: BoxDecoration(
                                          color: isDark
                                              ? Colors.black.withValues(
                                                  alpha: 0.5,
                                                )
                                              : Colors.white.withValues(
                                                  alpha: 0.85,
                                                ),
                                          borderRadius: BorderRadius.circular(
                                            24,
                                          ),
                                          border: Border.all(
                                            color: themeBorder(context),
                                            width: 1,
                                          ),
                                          boxShadow: [
                                            BoxShadow(
                                              color: Colors.black.withValues(
                                                alpha: isDark ? 0.3 : 0.1,
                                              ),
                                              blurRadius: 20,
                                              offset: const Offset(0, 6),
                                            ),
                                          ],
                                        ),
                                        padding: const EdgeInsets.all(4),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            PlayerModeButton(
                                              label: ref.tr('media'),
                                              icon: Icons.smart_display_rounded,
                                              selected:
                                                  mode == PlayerViewMode.media,
                                              onTap: () => _onSwitchMode(
                                                PlayerViewMode.media,
                                              ),
                                            ),
                                            PlayerModeButton(
                                              label: ref.tr('image'),
                                              icon: Icons.image_rounded,
                                              selected:
                                                  mode == PlayerViewMode.image,
                                              onTap: () => _onSwitchMode(
                                                PlayerViewMode.image,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),

                                const SleepTimerButton(),
                                FavoriteButton(mediaId: media.id),
                                Tooltip(
                                  message: ref.tr('immersive'),
                                  child: TextButton.icon(
                                    label: Text(ref.tr('immersive')),
                                    icon: const AppSvgIcon('immersive'),
                                    onPressed: () =>
                                        ref
                                                .read(
                                                  immersiveModeProvider
                                                      .notifier,
                                                )
                                                .state =
                                            true,
                                  ),
                                ),
                                // Complete big screen / Cinema mode toggle button
                                ClipOval(
                                  child: BackdropFilter(
                                    filter: ui.ImageFilter.blur(
                                      sigmaX: 18,
                                      sigmaY: 18,
                                    ),
                                    child: Container(
                                      decoration: BoxDecoration(
                                        shape: BoxShape.circle,
                                        color: isDark
                                            ? Colors.black.withValues(
                                                alpha: 0.5,
                                              )
                                            : Colors.white.withValues(
                                                alpha: 0.85,
                                              ),
                                        border: Border.all(
                                          color: themeBorder(context),
                                          width: 1,
                                        ),
                                        boxShadow: [
                                          BoxShadow(
                                            color: Colors.black.withValues(
                                              alpha: isDark ? 0.3 : 0.1,
                                            ),
                                            blurRadius: 16,
                                            offset: const Offset(0, 4),
                                          ),
                                        ],
                                      ),
                                      child: IconButton(
                                        tooltip: ref.tr('fullscreen_video'),
                                        icon: const Icon(
                                          Icons.fullscreen_rounded,
                                          size: 24,
                                        ),
                                        color: textPrimary,
                                        onPressed: () {
                                          _onPointerHover();
                                          ref
                                                  .read(
                                                    cinemaModeProvider.notifier,
                                                  )
                                                  .state =
                                              true;
                                        },
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                    ),
                  ),
                ),
              ),
            ),

            // 4. Bottom Floating IINA-style Frosted Glass OSC (On Screen Controller)
            // Hidden when in pure cinema mode so nothing blocks the video
            if (isCinema)
              Positioned(
                bottom: 30,
                left: 24,
                right: 24,
                child: MouseRegion(
                  onExit: (_) => _onControlsExit(),
                  child: IgnorePointer(
                    ignoring: !_pointerOverPlayer,
                    child: AnimatedOpacity(
                      opacity: _pointerOverPlayer ? 1 : 0,
                      duration: const Duration(milliseconds: 180),
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.48),
                            borderRadius: BorderRadius.circular(32),
                            border: Border.all(
                              color: Colors.white.withValues(alpha: 0.12),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              PlaybackShuffleButton(
                                activeColor: Colors.white70,
                                inactiveColor: Colors.white70,
                              ),
                              IconButton(
                                tooltip: ref.tr('prev_video'),
                                icon: TransportIcon.previous(
                                  size: 26,
                                  color: Colors.white,
                                ),
                                onPressed: q.hasCurrent ? ctl.playPrev : null,
                              ),
                              StreamBuilder<bool>(
                                stream: engine.playingStream,
                                initialData: engine.snapshot.isPlaying,
                                builder: (context, state) => IconButton(
                                  tooltip: ref.tr(
                                    state.data == true ? 'pause' : 'play',
                                  ),
                                  iconSize: 42,
                                  color: Colors.white,
                                  onPressed: q.hasCurrent ? ctl.toggle : null,
                                  icon: Icon(
                                    state.data == true
                                        ? Icons.pause_rounded
                                        : Icons.play_arrow_rounded,
                                  ),
                                ),
                              ),
                              IconButton(
                                tooltip: ref.tr('next_video'),
                                icon: SkipNextIcon(
                                  size: 26,
                                  color: Colors.white,
                                ),
                                onPressed: q.hasCurrent ? ctl.playNext : null,
                              ),
                              PlaybackRepeatButton(
                                activeColor: Colors.white70,
                                inactiveColor: Colors.white70,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            if (isCinema && !isCompact)
              Positioned(
                left: 24 + widget.leadingChromeInset,
                right: 24 + widget.trailingChromeInset,
                bottom: 8,
                child: MouseRegion(
                  onExit: (_) => _onControlsExit(),
                  child: IgnorePointer(
                    ignoring: !_pointerOverPlayer,
                    child: AnimatedOpacity(
                      opacity: _pointerOverPlayer ? 1 : 0,
                      duration: const Duration(milliseconds: 180),
                      child: StreamBuilder<PlaybackSnapshot>(
                        stream: engine.snapshots,
                        initialData: engine.snapshot,
                        builder: (context, snapshot) {
                          final playback = snapshot.data ?? engine.snapshot;
                          final durationMs = playback.duration.inMilliseconds
                              .toDouble();
                          final positionMs =
                              (_cinemaSeekPositionMs ??
                                      playback.position.inMilliseconds
                                          .toDouble())
                                  .clamp(
                                    0.0,
                                    durationMs > 0 ? durationMs : 1.0,
                                  );
                          return SliderTheme(
                            data: SliderTheme.of(context).copyWith(
                              trackHeight: 3,
                              thumbShape: const RoundSliderThumbShape(
                                enabledThumbRadius: 5,
                              ),
                              overlayShape: const RoundSliderOverlayShape(
                                overlayRadius: 11,
                              ),
                              activeTrackColor: Colors.white,
                              inactiveTrackColor: Colors.white38,
                              thumbColor: Colors.white,
                              overlayColor: Colors.white24,
                            ),
                            child: semanticsSafeSlider(
                              Slider(
                                min: 0,
                                max: durationMs > 0 ? durationMs : 1,
                                value: positionMs,
                                onChangeStart:
                                    playback.initialized && durationMs > 0
                                    ? (value) {
                                        _hideTimer?.cancel();
                                        setState(() {
                                          _pointerPressed = true;
                                          _cinemaSeekPositionMs = value;
                                        });
                                      }
                                    : null,
                                onChanged:
                                    playback.initialized && durationMs > 0
                                    ? (value) => setState(
                                        () => _cinemaSeekPositionMs = value,
                                      )
                                    : null,
                                onChangeEnd:
                                    playback.initialized && durationMs > 0
                                    ? (value) async {
                                        await ctl.seekTo(
                                          Duration(milliseconds: value.round()),
                                        );
                                        if (!mounted) return;
                                        setState(() {
                                          _pointerPressed = false;
                                          _cinemaSeekPositionMs = null;
                                        });
                                        _startHideTimer(reset: true);
                                      }
                                    : null,
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
            // In full-player artwork mode, the shell's bottom transport row
            // owns the now-playing details and controls. Avoid showing a
            // second floating info card over the artwork.
            if (!isCinema && !(fullPlayerView && mode == PlayerViewMode.image))
              AnimatedPositioned(
                duration: const Duration(milliseconds: 240),
                curve: Curves.easeOutCubic,
                bottom: isCompact ? 10 : 34,
                // The desktop sidebar and queue are edge overlays above the
                // player. Keep the whole transport (including its title and
                // creator row) in the unobstructed center area while either
                // overlay is open. Compact layouts never use these overlays.
                left:
                    (isCompact ? 10.0 : 24.0) +
                    (isCompact ? 0 : widget.leadingChromeInset),
                right:
                    (isCompact ? 10.0 : 24.0) +
                    (isCompact ? 0 : widget.trailingChromeInset),
                child: MouseRegion(
                  onExit: (_) => _onControlsExit(),
                  child: AnimatedOpacity(
                    key: useVideoOverlay
                        ? const ValueKey('player-hover-transport')
                        : null,
                    opacity: useVideoOverlay
                        ? (_controlsVisible ? 1.0 : 0.0)
                        : (_controlsVisible ? 1.0 : 0.0),
                    duration: const Duration(milliseconds: 240),
                    curve: Curves.easeInOut,
                    child: IgnorePointer(
                      ignoring: useVideoOverlay
                          ? !_controlsVisible
                          : !_controlsVisible,
                      child: Center(
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: useVideoOverlay ? double.infinity : 660,
                          ),
                          child: SizedBox(
                            width: useVideoOverlay ? double.infinity : null,
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(
                                isCompact ? 18 : 22,
                              ),
                              child: BackdropFilter(
                                filter: ui.ImageFilter.blur(
                                  sigmaX: isCompact ? 22 : (isDark ? 48 : 36),
                                  sigmaY: isCompact ? 22 : (isDark ? 48 : 36),
                                ),
                                child: Container(
                                  padding: EdgeInsets.symmetric(
                                    horizontal: isCompact ? 12 : 20,
                                    vertical: isCompact ? 10 : 12,
                                  ),
                                  decoration: BoxDecoration(
                                    color: isCompact
                                        ? (isDark
                                              ? const Color(0x73181822)
                                              : Colors.white.withValues(
                                                  alpha: 0.88,
                                                ))
                                        : (isDark
                                              ? (darkAmbientGlass
                                                    ? const Color(0xB532323A)
                                                    : const Color(0x704B4B52))
                                              : Colors.white.withValues(
                                                  alpha: 0.24,
                                                )),
                                    gradient: !isCompact && isDark
                                        ? LinearGradient(
                                            begin: Alignment.topCenter,
                                            end: Alignment.bottomCenter,
                                            colors: darkAmbientGlass
                                                ? const [
                                                    Color(0x0AFFFFFF),
                                                    Color(0x06000000),
                                                    Color(0x04000000),
                                                  ]
                                                : const [
                                                    Color(0x2AFFFFFF),
                                                    Color(0x12FFFFFF),
                                                    Color(0x08000000),
                                                  ],
                                          )
                                        : null,
                                    borderRadius: BorderRadius.circular(
                                      isCompact ? 18 : 22,
                                    ),
                                    border: Border.all(
                                      color: isDark
                                          ? Colors.white.withValues(alpha: 0.17)
                                          : themeBorder(context),
                                      width: 1,
                                    ),
                                    boxShadow: [
                                      BoxShadow(
                                        color: Colors.black.withValues(
                                          alpha: isDark ? 0.55 : 0.15,
                                        ),
                                        blurRadius: 32,
                                        offset: const Offset(0, 10),
                                      ),
                                    ],
                                  ),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      // Keep the current title and searchable
                                      // creator directly above the transport,
                                      // including while a video is playing.
                                      Padding(
                                        padding: EdgeInsets.fromLTRB(
                                          isCompact ? 2 : 6,
                                          2,
                                          isCompact ? 2 : 6,
                                          isCompact ? 4 : 8,
                                        ),
                                        child: Row(
                                          children: [
                                            Container(
                                              decoration: BoxDecoration(
                                                borderRadius:
                                                    BorderRadius.circular(8),
                                                boxShadow: [
                                                  BoxShadow(
                                                    color: Colors.black
                                                        .withValues(
                                                          alpha: isDark
                                                              ? 0.35
                                                              : 0.15,
                                                        ),
                                                    blurRadius: 6,
                                                    offset: const Offset(0, 2),
                                                  ),
                                                ],
                                              ),
                                              child: ThumbImage(
                                                seed: media.id,
                                                mediaId: media.id,
                                                localPath: media.localPath,
                                                size: isCompact ? 36 : 42,
                                                radius: 8,
                                              ),
                                            ),
                                            const SizedBox(width: 10),
                                            Expanded(
                                              child: Column(
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.start,
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  InkWell(
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          3,
                                                        ),
                                                    onTap: () =>
                                                        ref
                                                            .read(
                                                              videoOpenRequestProvider
                                                                  .notifier,
                                                            )
                                                            .state = media
                                                            .id,
                                                    child: Text(
                                                      key: const ValueKey(
                                                        'player-title',
                                                      ),
                                                      displayTitle(media.title),
                                                      maxLines: 1,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                      style: TextStyle(
                                                        fontSize: isCompact
                                                            ? 13.5
                                                            : 15,
                                                        fontWeight:
                                                            FontWeight.w700,
                                                        color:
                                                            playerTextPrimary,
                                                        letterSpacing: -0.2,
                                                      ),
                                                    ),
                                                  ),
                                                  const SizedBox(height: 2),
                                                  if (media.artist
                                                          ?.trim()
                                                          .isNotEmpty ==
                                                      true)
                                                    InkWell(
                                                      key: const ValueKey(
                                                        'player-creator-search',
                                                      ),
                                                      onTap: () =>
                                                          ref
                                                                  .read(
                                                                    creatorVideosRequestProvider
                                                                        .notifier,
                                                                  )
                                                                  .state =
                                                              formatCreatorNames(
                                                                media.artist,
                                                              ),
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            4,
                                                          ),
                                                      child: Text(
                                                        key: const ValueKey(
                                                          'player-creator',
                                                        ),
                                                        formatCreatorNames(
                                                          media.artist,
                                                        ),
                                                        maxLines: 1,
                                                        overflow: TextOverflow
                                                            .ellipsis,
                                                        style: TextStyle(
                                                          fontSize: isCompact
                                                              ? 11
                                                              : 12,
                                                          fontWeight:
                                                              FontWeight.w500,
                                                          color: playerTextSub,
                                                        ),
                                                      ),
                                                    ),
                                                ],
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            // Expandable volume slider
                                            ExpandableVolume(
                                              onHoverActivity: _onPointerHover,
                                              iconColor: transportIconColor,
                                            ),
                                            const SizedBox(width: 6),
                                            // Speed Indicator Pill
                                            PlayerSpeedButton(
                                              speed: q.speed,
                                              tooltip: ref.tr('playback_speed'),
                                              onSelected: (s) =>
                                                  ctl.setSpeed(s),
                                            ),
                                          ],
                                        ),
                                      ),
                                      // Floating Timeline Slider with Bubble Preview
                                      if (useVideoOverlay || !fullPlayerView)
                                        FloatingTimeline(
                                          key: const ValueKey(
                                            'player-hover-timeline',
                                          ),
                                          desktop: !isCompact,
                                          foregroundColor: playerTextPrimary,
                                          onHoverActivity: _onPointerHover,
                                          onTimelineHover: (position) =>
                                              unawaited(
                                                _videoScrubPreview.prepare(
                                                  media.localPath,
                                                  position: position,
                                                ),
                                              ),
                                          onScrubStart: (position) =>
                                              _videoScrubPreview.begin(
                                                media.localPath,
                                                position,
                                              ),
                                          onScrubUpdate:
                                              _videoScrubPreview.update,
                                          onScrubEnd: _videoScrubPreview.finish,
                                        ),
                                      // In full-player jacket mode, the shell's
                                      // bottom TransportBar is the single
                                      // transport surface. Keep this in-card
                                      // row for video hover controls and
                                      // non-full-player layouts only.
                                      if (useVideoOverlay || !fullPlayerView)
                                        Row(
                                          mainAxisAlignment:
                                              MainAxisAlignment.center,
                                          children: [
                                            // Shuffle
                                            PlaybackShuffleButton(
                                              buttonWidth: null,
                                              buttonHeight: null,
                                              buttonPadding: EdgeInsets.all(
                                                isUltraCompact
                                                    ? 4
                                                    : (isCompact ? 8 : 10),
                                              ),
                                              buttonConstraints: isUltraCompact
                                                  ? const BoxConstraints()
                                                  : null,
                                              iconSize: isUltraCompact
                                                  ? 18
                                                  : (isCompact ? 20 : 22),
                                              activeColor: transportIconColor,
                                              inactiveColor: transportIconColor,
                                              onToggle: _onPointerHover,
                                            ),
                                            SizedBox(
                                              width: isUltraCompact
                                                  ? 6
                                                  : (isCompact ? 10 : 12),
                                            ),

                                            // Prev
                                            IconButton(
                                              padding: EdgeInsets.all(
                                                isUltraCompact
                                                    ? 4
                                                    : (isCompact ? 8 : 10),
                                              ),
                                              constraints: isUltraCompact
                                                  ? const BoxConstraints()
                                                  : null,
                                              tooltip: ref.tr('prev_video'),
                                              icon: TransportIcon.previous(
                                                size: previousNextIconSize,
                                                color: transportIconColor,
                                              ),
                                              onPressed: () {
                                                _onPointerHover();
                                                ctl.playPrev();
                                              },
                                            ),
                                            SizedBox(
                                              width: isUltraCompact
                                                  ? 6
                                                  : (isCompact ? 10 : 12),
                                            ),

                                            // Center Play / Pause button
                                            Material(
                                              color: isCompact
                                                  ? (isDark
                                                        ? Colors.white
                                                        : const Color(
                                                            0xFF2B2B2B,
                                                          ))
                                                  : Colors.transparent,
                                              shape: const CircleBorder(),
                                              elevation: isCompact ? 6 : 0,
                                              child: InkWell(
                                                customBorder:
                                                    const CircleBorder(),
                                                onTap: () {
                                                  _onPointerHover();
                                                  ctl.toggle();
                                                },
                                                child: Padding(
                                                  padding: EdgeInsets.all(
                                                    isUltraCompact
                                                        ? 8
                                                        : (isCompact ? 10 : 18),
                                                  ),
                                                  child: _playPauseGlyph(
                                                    snap.isPlaying,
                                                    playPauseIconSize,
                                                    playIconColor,
                                                  ),
                                                ),
                                              ),
                                            ),
                                            SizedBox(
                                              width: isUltraCompact
                                                  ? 6
                                                  : (isCompact ? 10 : 12),
                                            ),

                                            // Next
                                            IconButton(
                                              padding: EdgeInsets.all(
                                                isUltraCompact
                                                    ? 4
                                                    : (isCompact ? 8 : 10),
                                              ),
                                              constraints: isUltraCompact
                                                  ? const BoxConstraints()
                                                  : null,
                                              tooltip: ref.tr('next_video'),
                                              icon: SkipNextIcon(
                                                size: previousNextIconSize,
                                                color: transportIconColor,
                                              ),
                                              onPressed: () {
                                                _onPointerHover();
                                                ctl.playNext();
                                              },
                                            ),
                                            SizedBox(
                                              width: isUltraCompact
                                                  ? 6
                                                  : (isCompact ? 10 : 12),
                                            ),

                                            // Repeat
                                            IconButton(
                                              padding: EdgeInsets.all(
                                                isUltraCompact
                                                    ? 4
                                                    : (isCompact ? 8 : 10),
                                              ),
                                              constraints: isUltraCompact
                                                  ? const BoxConstraints()
                                                  : null,
                                              tooltip: q.repeat == 'one'
                                                  ? ref.tr('repeat_one')
                                                  : (q.repeat == 'off'
                                                        ? ref.tr('repeat_off')
                                                        : ref.tr('repeat_all')),
                                              icon: RepeatIcon(
                                                size: isUltraCompact
                                                    ? 18
                                                    : (isCompact ? 20 : 22),
                                                color: transportIconColor,
                                                repeatMode: q.repeat,
                                              ),
                                              onPressed: () {
                                                _onPointerHover();
                                                ref
                                                    .read(
                                                      queueProvider.notifier,
                                                    )
                                                    .cycleRepeat();
                                              },
                                            ),
                                          ],
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildCompactCinemaPlayer(
    BuildContext context, {
    Key? key,
    required MediaItem media,
    required PlaybackSnapshot snap,
    required PlayerViewMode mode,
    required PlaybackEngine engine,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isSelectedThumbnailJacket =
        mode == PlayerViewMode.image &&
        media.artworkPath == null &&
        media.thumbnailPath != null;
    final queue = ref.watch(queueProvider);
    final controller = ref.read(playbackControllerProvider);
    return Scaffold(
      key: key,
      backgroundColor: mode == PlayerViewMode.media
          ? Colors.black
          : Theme.of(context).scaffoldBackgroundColor,
      body: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerSignal: (event) {
          if (event is! PointerScrollEvent ||
              event.localPosition.dy >
                  MediaQuery.sizeOf(context).height * 0.35) {
            return;
          }
          if (event.scrollDelta.dy <= 0) {
            _compactCinemaScrollDistance = 0;
            _compactCinemaScrollResetTimer?.cancel();
            return;
          }
          _compactCinemaScrollDistance += event.scrollDelta.dy;
          _compactCinemaScrollResetTimer?.cancel();
          _compactCinemaScrollResetTimer = Timer(
            const Duration(milliseconds: 280),
            () => _compactCinemaScrollDistance = 0,
          );
          if (_compactCinemaScrollDistance > 64) {
            _compactCinemaScrollDistance = 0;
            _compactCinemaScrollResetTimer?.cancel();
            ref.read(cinemaModeProvider.notifier).state = false;
          }
        },
        onPointerPanZoomStart: (event) {
          if (event.localPosition.dy >
              MediaQuery.sizeOf(context).height * 0.35) {
            _compactCinemaPanZoomPointer = null;
            _compactCinemaPanZoomDistance = 0;
            return;
          }
          _compactCinemaPanZoomPointer = event.pointer;
          _compactCinemaPanZoomDistance = 0;
        },
        onPointerPanZoomUpdate: (event) {
          if (event.pointer != _compactCinemaPanZoomPointer) return;
          _compactCinemaPanZoomDistance += event.localPanDelta.dy;
          if (_compactCinemaPanZoomDistance > 48) {
            _compactCinemaPanZoomPointer = null;
            ref.read(cinemaModeProvider.notifier).state = false;
          }
        },
        onPointerPanZoomEnd: (event) {
          if (event.pointer != _compactCinemaPanZoomPointer) return;
          final shouldExit = _compactCinemaPanZoomDistance > 40;
          _compactCinemaPanZoomPointer = null;
          _compactCinemaPanZoomDistance = 0;
          if (shouldExit) {
            ref.read(cinemaModeProvider.notifier).state = false;
          }
        },
        onPointerDown: (event) {
          // A downward exit gesture should also work when the finger starts
          // on the video itself. The native video surface can win Flutter's
          // drag arena, so track the touch at Listener level across the frame.
          if (event.kind != PointerDeviceKind.touch) return;
          if (event.localPosition.dy >
              MediaQuery.sizeOf(context).height * 0.5) {
            _compactCinemaSwipePointer = null;
            _compactCinemaSwipeStart = null;
            return;
          }
          _compactCinemaSwipePointer = event.pointer;
          _compactCinemaSwipeStart = event.localPosition;
        },
        onPointerMove: (event) {
          if (event.pointer != _compactCinemaSwipePointer) return;
          final start = _compactCinemaSwipeStart;
          if (start == null) return;
          final delta = event.localPosition - start;
          if (delta.dy > 40 && delta.dy > delta.dx.abs() * 1.15) {
            _compactCinemaSwipePointer = null;
            _compactCinemaSwipeStart = null;
            ref.read(cinemaModeProvider.notifier).state = false;
          }
        },
        onPointerUp: (event) {
          if (event.pointer != _compactCinemaSwipePointer) return;
          final start = _compactCinemaSwipeStart;
          _compactCinemaSwipePointer = null;
          _compactCinemaSwipeStart = null;
          if (start != null && event.localPosition.dy > start.dy + 40) {
            ref.read(cinemaModeProvider.notifier).state = false;
          }
        },
        onPointerCancel: (event) {
          if (event.pointer == _compactCinemaSwipePointer) {
            _compactCinemaSwipePointer = null;
            _compactCinemaSwipeStart = null;
          }
        },
        child: GestureDetector(
          key: const ValueKey('compact-cinema-swipe-surface'),
          behavior: HitTestBehavior.opaque,
          onTap: _showCompactCinemaControls,
          onVerticalDragStart: (details) {
            _compactCinemaSwipeStartedInTopHalf =
                details.localPosition.dy <=
                MediaQuery.sizeOf(context).height * 0.5;
            _compactCinemaSwipeDistance = 0;
          },
          onVerticalDragUpdate: (details) {
            if (_compactCinemaSwipeStartedInTopHalf) {
              _compactCinemaSwipeDistance += details.delta.dy;
            }
          },
          onVerticalDragEnd: (_) {
            final shouldExit =
                _compactCinemaSwipeStartedInTopHalf &&
                _compactCinemaSwipeDistance > 48;
            _compactCinemaSwipeStartedInTopHalf = false;
            _compactCinemaSwipeDistance = 0;
            if (shouldExit) {
              ref.read(cinemaModeProvider.notifier).state = false;
            }
          },
          onVerticalDragCancel: () {
            _compactCinemaSwipeStartedInTopHalf = false;
            _compactCinemaSwipeDistance = 0;
          },
          child: Stack(
            fit: StackFit.expand,
            children: [
              mode == PlayerViewMode.media
                  ? Positioned.fill(
                      child: PressAndHoldSpeedSurface(
                        child: _buildCinemaVideoLayer(
                          media: media,
                          snap: snap,
                          engine: engine,
                          rotateForPhone:
                              MediaQuery.sizeOf(context).height >
                              MediaQuery.sizeOf(context).width,
                        ),
                      ),
                    )
                  : Center(
                      child: AspectRatio(
                        aspectRatio:
                            _visualAspectRatio ??
                            (isSelectedThumbnailJacket
                                ? 1.0
                                : engine.videoAspectRatio ?? (16 / 9)),
                        child: Container(
                          key: _ambientArtworkBoundsKey,
                          child: _artworkImageSurface(
                            media,
                            engine,
                            highRes: true,
                          ),
                        ),
                      ),
                    ),
              _cinemaMetadata(
                media,
                bottom: 112,
                visible: _compactCinemaControlsVisible,
              ),
              Positioned(
                top: MediaQuery.paddingOf(context).top + 8,
                right: 12,
                child: IgnorePointer(
                  ignoring: !_compactCinemaControlsVisible,
                  child: ExcludeSemantics(
                    excluding: !_compactCinemaControlsVisible,
                    child: AnimatedOpacity(
                      opacity: _compactCinemaControlsVisible ? 1 : 0,
                      duration: const Duration(milliseconds: 180),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Material(
                            color: isDark
                                ? Colors.white
                                : const Color(0xFF232323),
                            shape: const CircleBorder(),
                            elevation: 4,
                            child: PictureInPictureButton(
                              engine: engine,
                              iconSize: 22,
                              color: isDark
                                  ? const Color(0xFF181818)
                                  : Colors.white,
                              enabled: queue.hasCurrent,
                            ),
                          ),
                          Material(
                            color: isDark
                                ? Colors.white
                                : const Color(0xFF232323),
                            shape: const CircleBorder(),
                            elevation: 4,
                            child: IconButton(
                              tooltip: ref.tr('restore_window'),
                              icon: const Icon(Icons.fullscreen_exit_rounded),
                              color: isDark
                                  ? const Color(0xFF181818)
                                  : Colors.white,
                              onPressed: () {
                                ref.read(cinemaModeProvider.notifier).state =
                                    false;
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              Positioned(
                left: 0,
                right: 0,
                bottom: MediaQuery.paddingOf(context).bottom + 24,
                child: IgnorePointer(
                  ignoring: !_compactCinemaControlsVisible,
                  child: ExcludeSemantics(
                    excluding: !_compactCinemaControlsVisible,
                    child: AnimatedOpacity(
                      opacity: _compactCinemaControlsVisible ? 1 : 0,
                      duration: const Duration(milliseconds: 180),
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.48),
                            borderRadius: BorderRadius.circular(32),
                            border: Border.all(
                              color: Colors.white.withValues(alpha: 0.12),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              PlaybackShuffleButton(
                                activeColor: Colors.white,
                                inactiveColor: Colors.white60,
                              ),
                              IconButton(
                                tooltip: ref.tr('prev_video'),
                                icon: TransportIcon.previous(
                                  size: 26,
                                  color: Colors.white,
                                ),
                                onPressed: queue.hasCurrent
                                    ? controller.playPrev
                                    : null,
                              ),
                              StreamBuilder<bool>(
                                stream: engine.playingStream,
                                initialData: engine.snapshot.isPlaying,
                                builder: (context, state) => IconButton(
                                  tooltip: ref.tr(
                                    state.data == true ? 'pause' : 'play',
                                  ),
                                  iconSize: 42,
                                  color: Colors.white,
                                  onPressed: queue.hasCurrent
                                      ? controller.toggle
                                      : null,
                                  icon: Icon(
                                    state.data == true
                                        ? Icons.pause_rounded
                                        : Icons.play_arrow_rounded,
                                  ),
                                ),
                              ),
                              IconButton(
                                tooltip: ref.tr('next_video'),
                                icon: SkipNextIcon(
                                  size: 26,
                                  color: Colors.white,
                                ),
                                onPressed: queue.hasCurrent
                                    ? controller.playNext
                                    : null,
                              ),
                              PlaybackRepeatButton(
                                activeColor: Colors.white,
                                inactiveColor: Colors.white60,
                              ),
                            ],
                          ),
                        ),
                      ),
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

  Widget _buildCompactPlayer(
    BuildContext context, {
    Key? key,
    required MediaItem media,
    required PlaybackSnapshot snap,
    required PlayerViewMode mode,
    required PlaybackController ctl,
    required QueueState q,
    required LibraryState lib,
    required PlaybackEngine engine,
  }) {
    final showQueue = ref.watch(queueVisibleProvider);
    final lockQueueOpen = LayoutMetrics.isLargeDesktop(context);
    final supportsPictureInPicture =
        !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.macOS ||
            defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.linux ||
            defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS);
    final windowWidth = MediaQuery.sizeOf(context).width;
    final isSelectedThumbnailJacket =
        mode == PlayerViewMode.image &&
        media.artworkPath == null &&
        media.thumbnailPath != null;
    final isNarrowWindow = windowWidth < 1000;
    final isPhoneSize = windowWidth < 600;
    final showQueueSheet = showQueue && isNarrowWindow;
    final useVideoOverlay = mode == PlayerViewMode.media;
    // Compact layouts are touch-first: keep the transport and seek bar visible
    // instead of relying on hover, which mobile devices do not have.
    final keepVideoControlsVisible = useVideoOverlay;
    final ambientLightEnabled = ref.watch(ambientLightProvider);
    final videoLyricsSettings = ref.watch(videoLyricsSettingsProvider);
    final title = displayTitle(media.title);
    final artist = formatCreatorNames(media.artist);

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final textPrimary = themeTextPrimary(context);
    final textSub = themeTextSub(context);
    final transportArrowColor = playerTransportColor(context);
    final playIconColor = transportArrowColor;
    final compactPlayPauseSize = (MediaQuery.sizeOf(context).width * 0.14)
        .clamp(48.0, 56.0)
        .toDouble();
    final compactSkipSize = compactPlayPauseSize * 34 / 60;

    return MouseRegion(
      key: _playerHoverBoundsKey,
      cursor: useVideoOverlay && !_controlsVisible && !keepVideoControlsVisible
          ? SystemMouseCursors.none
          : SystemMouseCursors.basic,
      onHover: (event) {
        if (useVideoOverlay && mounted) {
          _showControlsForPointer(event.position);
        }
      },
      onExit: (_) {
        if (!useVideoOverlay || !mounted) return;
        _hideTimer?.cancel();
        _pointerOverPlayer = false;
        _lastPointerActivityPosition = null;
        if (!_isLinearDragging) setState(() => _controlsVisible = false);
      },
      child: Scaffold(
        key: key,
        backgroundColor: ambientLightEnabled && mode == PlayerViewMode.media
            ? Colors.transparent
            : Theme.of(context).scaffoldBackgroundColor,
        body: Listener(
          key: const ValueKey('player-return-to-library-swipe'),
          onPointerDown: (event) {
            if (!isNarrowWindow || event.kind != PointerDeviceKind.touch) {
              return;
            }
            final height = MediaQuery.sizeOf(context).height;
            if (event.localPosition.dy >= height - 180) {
              _playerExpandSwipePointer = event.pointer;
              _playerExpandSwipeStart = event.localPosition;
            } else if (event.localPosition.dy <= height * 0.5) {
              _playerReturnSwipePointer = event.pointer;
              _playerReturnSwipeStart = event.localPosition;
            }
          },
          onPointerMove: (event) {
            if (event.pointer != _playerReturnSwipePointer) return;
            final start = _playerReturnSwipeStart;
            if (start == null) return;
            final delta = event.localPosition - start;
            if (delta.dy > 40 && delta.dy > delta.dx.abs() * 1.15) {
              _playerReturnSwipePointer = null;
              _playerReturnSwipeStart = null;
              _returnToLibrary();
            }
          },
          onPointerUp: (event) {
            if (event.pointer == _playerExpandSwipePointer) {
              final start = _playerExpandSwipeStart;
              _playerExpandSwipePointer = null;
              _playerExpandSwipeStart = null;
              if (start != null && event.localPosition.dy < start.dy - 48) {
                ref.read(cinemaModeProvider.notifier).state = true;
              }
            }
            if (event.pointer == _playerReturnSwipePointer) {
              final start = _playerReturnSwipeStart;
              _playerReturnSwipePointer = null;
              _playerReturnSwipeStart = null;
              if (start == null) return;
              final delta = event.localPosition - start;
              if (delta.dy > 40 && delta.dy > delta.dx.abs() * 1.15) {
                _returnToLibrary();
              }
            }
          },
          onPointerCancel: (event) {
            if (event.pointer == _playerExpandSwipePointer) {
              _playerExpandSwipePointer = null;
              _playerExpandSwipeStart = null;
            }
            if (event.pointer == _playerReturnSwipePointer) {
              _playerReturnSwipePointer = null;
              _playerReturnSwipeStart = null;
            }
          },
          child: Stack(
            key: _compactPlayerStackKey,
            children: [
              // Keep the tap-away layer behind playback controls. The queue sheet
              // itself remains above them, while controls outside it stay usable.
              if (showQueueSheet)
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      ref.read(queueVisibleProvider.notifier).state = false;
                      setState(() => _queueSheetExpanded = false);
                    },
                    child: const SizedBox.expand(),
                  ),
                ),
              SafeArea(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    _scheduleQueueSheetPositionUpdate();
                    final verticalGap = constraints.maxHeight < 480
                        ? 8.0
                        : constraints.maxHeight < 720
                        ? 12.0
                        : 32.0;
                    return SingleChildScrollView(
                      physics: const ClampingScrollPhysics(),
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          minHeight: constraints.maxHeight,
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            // 1. Top Bar: Down arrow (collapse) and Options
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                              child: SizedBox(
                                height: 48,
                                child: LayoutBuilder(
                                  builder: (context, toolbarConstraints) {
                                    final narrowToolbar =
                                        toolbarConstraints.maxWidth < 360;
                                    final trailingButtonCount =
                                        1 +
                                        (!isPhoneSize ? 1 : 0) +
                                        (supportsPictureInPicture ? 1 : 0) +
                                        (!isPhoneSize && !narrowToolbar
                                            ? 1
                                            : 0);
                                    final tabletCenterCorrection =
                                        toolbarConstraints.maxWidth >= 600 &&
                                            toolbarConstraints.maxWidth < 1000
                                        ? (trailingButtonCount - 1) * 24.0
                                        : 0.0;
                                    return Row(
                                      mainAxisAlignment:
                                          MainAxisAlignment.spaceBetween,
                                      children: [
                                        IconButton(
                                          icon: const Icon(
                                            Icons.keyboard_arrow_down_rounded,
                                            size: 30,
                                          ),
                                          color: textPrimary,
                                          tooltip: ref.tr('library'),
                                          onPressed: _returnToLibrary,
                                        ),
                                        Expanded(
                                          child: Transform.translate(
                                            offset: Offset(
                                              tabletCenterCorrection,
                                              0,
                                            ),
                                            child: Center(
                                              child:
                                                  media.viewAvailability ==
                                                      MediaViewAvailability.both
                                                  ? ToggleButtons(
                                                      isSelected: [
                                                        mode ==
                                                            PlayerViewMode
                                                                .media,
                                                        mode ==
                                                            PlayerViewMode
                                                                .image,
                                                      ],
                                                      onPressed: (index) =>
                                                          _onSwitchMode(
                                                            index == 0
                                                                ? PlayerViewMode
                                                                      .media
                                                                : PlayerViewMode
                                                                      .image,
                                                          ),
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            12,
                                                          ),
                                                      constraints:
                                                          const BoxConstraints(
                                                            minWidth: 68,
                                                            minHeight: 38,
                                                          ),
                                                      color: textPrimary,
                                                      selectedColor:
                                                          textPrimary,
                                                      fillColor:
                                                          Colors.transparent,
                                                      borderColor: themeBorder(
                                                        context,
                                                      ),
                                                      selectedBorderColor:
                                                          themeBorder(context),
                                                      children: [
                                                        Tooltip(
                                                          message: ref.tr(
                                                            'video',
                                                          ),
                                                          child: SizedBox(
                                                            height: 38,
                                                            child: Padding(
                                                              padding:
                                                                  const EdgeInsets.symmetric(
                                                                    horizontal:
                                                                        8,
                                                                  ),
                                                              child: Center(
                                                                child: Text(
                                                                  ref.tr(
                                                                    'video',
                                                                  ),
                                                                  style: TextStyle(
                                                                    fontWeight:
                                                                        mode ==
                                                                            PlayerViewMode.media
                                                                        ? FontWeight
                                                                              .w700
                                                                        : FontWeight
                                                                              .w500,
                                                                  ),
                                                                ),
                                                              ),
                                                            ),
                                                          ),
                                                        ),
                                                        Tooltip(
                                                          message: ref.tr(
                                                            'image',
                                                          ),
                                                          child: SizedBox(
                                                            height: 38,
                                                            child: Padding(
                                                              padding:
                                                                  const EdgeInsets.symmetric(
                                                                    horizontal:
                                                                        8,
                                                                  ),
                                                              child: Center(
                                                                child: Text(
                                                                  ref.tr(
                                                                    'image',
                                                                  ),
                                                                  style: TextStyle(
                                                                    fontWeight:
                                                                        mode ==
                                                                            PlayerViewMode.image
                                                                        ? FontWeight
                                                                              .w700
                                                                        : FontWeight
                                                                              .w500,
                                                                  ),
                                                                ),
                                                              ),
                                                            ),
                                                          ),
                                                        ),
                                                      ],
                                                    )
                                                  : const SizedBox.shrink(),
                                            ),
                                          ),
                                        ),
                                        Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            if (supportsPictureInPicture)
                                              SizedBox.square(
                                                dimension: narrowToolbar
                                                    ? 40
                                                    : 48,
                                                child: PictureInPictureButton(
                                                  engine: engine,
                                                  iconSize: 22,
                                                  color: textPrimary,
                                                  enabled: q.hasCurrent,
                                                ),
                                              ),
                                            if (!isPhoneSize)
                                              IconButton(
                                                visualDensity: narrowToolbar
                                                    ? VisualDensity.compact
                                                    : VisualDensity.standard,
                                                icon: const Icon(
                                                  Icons.fullscreen_rounded,
                                                  size: 24,
                                                ),
                                                color: textPrimary,
                                                tooltip:
                                                    '${ref.tr('fullscreen')} (F)',
                                                onPressed: () {
                                                  ref
                                                          .read(
                                                            cinemaModeProvider
                                                                .notifier,
                                                          )
                                                          .state =
                                                      true;
                                                },
                                              ),
                                            if (!isPhoneSize && !narrowToolbar)
                                              IconButton(
                                                tooltip: ref.tr('immersive'),
                                                icon: const AppSvgIcon(
                                                  'immersive',
                                                ),
                                                onPressed: () =>
                                                    ref
                                                            .read(
                                                              immersiveModeProvider
                                                                  .notifier,
                                                            )
                                                            .state =
                                                        true,
                                              ),
                                            // Queue visibility is controlled by the
                                            // responsive content panel, not a separate
                                            // queue button in the player toolbar.
                                            PopupMenuButton<String>(
                                              constraints: BoxConstraints(
                                                minWidth: narrowToolbar
                                                    ? 40
                                                    : 48,
                                              ),
                                              icon: isPhoneSize
                                                  ? null
                                                  : Icon(
                                                      Icons.more_vert_rounded,
                                                      size: 24,
                                                      color: textPrimary,
                                                    ),
                                              padding: isPhoneSize
                                                  ? EdgeInsets.zero
                                                  : const EdgeInsets.all(8),
                                              iconSize: isPhoneSize ? 22 : 24,
                                              child: isPhoneSize
                                                  ? SizedBox.square(
                                                      dimension: 40,
                                                      child: Center(
                                                        child: Icon(
                                                          Icons
                                                              .more_vert_rounded,
                                                          size: 22,
                                                          color: textPrimary,
                                                        ),
                                                      ),
                                                    )
                                                  : null,
                                              color: themePanelSolid(context),
                                              shape: RoundedRectangleBorder(
                                                borderRadius:
                                                    BorderRadius.circular(14),
                                                side: BorderSide(
                                                  color: themeBorder(context),
                                                ),
                                              ),
                                              onSelected: (val) {
                                                if (val == 'add_to_playlist') {
                                                  _showAddToPlaylist(
                                                    context,
                                                    media,
                                                  );
                                                } else if (val ==
                                                    'save_to_library') {
                                                  unawaited(
                                                    _saveTemporaryToLibrary(
                                                      context,
                                                      media,
                                                    ),
                                                  );
                                                } else if (val == 'immersive') {
                                                  ref
                                                          .read(
                                                            immersiveModeProvider
                                                                .notifier,
                                                          )
                                                          .state =
                                                      true;
                                                } else if (val ==
                                                    'subtitle_open_file') {
                                                  unawaited(
                                                    _openSubtitleFile(engine),
                                                  );
                                                } else if (val ==
                                                    'audio_tracks_load') {
                                                  unawaited(
                                                    _openAudioTrackPicker(
                                                      engine,
                                                    ),
                                                  );
                                                } else if (val.startsWith(
                                                  'audio_track:',
                                                )) {
                                                  final id = val.substring(
                                                    'audio_track:'.length,
                                                  );
                                                  unawaited(
                                                    _selectAudioTrack(
                                                      engine,
                                                      id == 'off' ? null : id,
                                                    ),
                                                  );
                                                } else if (val.startsWith(
                                                  'subtitle_track:',
                                                )) {
                                                  unawaited(
                                                    _selectSubtitle(
                                                      engine,
                                                      val.substring(
                                                        'subtitle_track:'
                                                            .length,
                                                      ),
                                                    ),
                                                  );
                                                } else if (val.startsWith(
                                                  'subtitle_',
                                                )) {
                                                  unawaited(
                                                    _selectSubtitle(
                                                      engine,
                                                      val.substring(
                                                        'subtitle_'.length,
                                                      ),
                                                    ),
                                                  );
                                                }
                                              },
                                              itemBuilder: (ctx) => [
                                                if (narrowToolbar ||
                                                    isPhoneSize) ...[
                                                  PopupMenuItem(
                                                    value: 'immersive',
                                                    child: Row(
                                                      children: [
                                                        const AppSvgIcon(
                                                          'immersive',
                                                        ),
                                                        const SizedBox(
                                                          width: 10,
                                                        ),
                                                        Text(
                                                          ref.tr('immersive'),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                ],
                                                if (media.isTemporary)
                                                  PopupMenuItem(
                                                    value: 'save_to_library',
                                                    child: Row(
                                                      children: [
                                                        Icon(
                                                          Icons
                                                              .library_add_rounded,
                                                          size: 18,
                                                        ),
                                                        SizedBox(width: 10),
                                                        Text(
                                                          ref.tr(
                                                            'save_library',
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                if (Platform.isIOS &&
                                                    engine
                                                        .supportsAudioTracks &&
                                                    engine.audioTracks.length <=
                                                        1 &&
                                                    mode ==
                                                        PlayerViewMode.media &&
                                                    media.viewAvailability !=
                                                        MediaViewAvailability
                                                            .artworkOnly)
                                                  PopupMenuItem(
                                                    value: 'audio_tracks_load',
                                                    child: Row(
                                                      children: [
                                                        const Icon(
                                                          Icons
                                                              .audiotrack_rounded,
                                                          size: 18,
                                                        ),
                                                        const SizedBox(
                                                          width: 10,
                                                        ),
                                                        Text(
                                                          ref.tr(
                                                            'audio_tracks',
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                if (engine
                                                        .supportsAudioTracks &&
                                                    engine.audioTracks.length >
                                                        1 &&
                                                    mode ==
                                                        PlayerViewMode.media &&
                                                    media.viewAvailability !=
                                                        MediaViewAvailability
                                                            .artworkOnly) ...[
                                                  const PopupMenuDivider(),
                                                  PopupMenuItem(
                                                    enabled: false,
                                                    child: Row(
                                                      children: [
                                                        const Icon(
                                                          Icons
                                                              .audiotrack_rounded,
                                                          size: 18,
                                                        ),
                                                        const SizedBox(
                                                          width: 10,
                                                        ),
                                                        Text(
                                                          ref.tr(
                                                            'audio_tracks',
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                  PopupMenuItem(
                                                    value: 'audio_track:off',
                                                    child: Text(
                                                      ref.tr('audio_off'),
                                                    ),
                                                  ),
                                                  for (final track
                                                      in engine.audioTracks)
                                                    PopupMenuItem(
                                                      value:
                                                          'audio_track:${track.id}',
                                                      child: Row(
                                                        mainAxisSize:
                                                            MainAxisSize.min,
                                                        children: [
                                                          Icon(
                                                            track.selected
                                                                ? Icons
                                                                      .check_rounded
                                                                : Icons
                                                                      .audiotrack_outlined,
                                                            size: 18,
                                                          ),
                                                          const SizedBox(
                                                            width: 8,
                                                          ),
                                                          Flexible(
                                                            child: Text(
                                                              track.label,
                                                              overflow:
                                                                  TextOverflow
                                                                      .ellipsis,
                                                            ),
                                                          ),
                                                        ],
                                                      ),
                                                    ),
                                                ],
                                                if (engine
                                                        .supportsSubtitleTracks &&
                                                    mode ==
                                                        PlayerViewMode.media &&
                                                    media.viewAvailability !=
                                                        MediaViewAvailability
                                                            .artworkOnly) ...[
                                                  const PopupMenuDivider(),
                                                  PopupMenuItem(
                                                    enabled: false,
                                                    child: Row(
                                                      children: [
                                                        const Icon(
                                                          Icons
                                                              .closed_caption_rounded,
                                                          size: 18,
                                                        ),
                                                        const SizedBox(
                                                          width: 10,
                                                        ),
                                                        Text(
                                                          ref.tr(
                                                            'subtitle_tracks',
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                  if (engine
                                                      .subtitleTracks
                                                      .isEmpty)
                                                    PopupMenuItem(
                                                      value:
                                                          'subtitle_find_embedded',
                                                      child: Text(
                                                        ref.tr(
                                                          'find_embedded_subtitles',
                                                        ),
                                                      ),
                                                    ),
                                                  PopupMenuItem(
                                                    value: 'subtitle_off',
                                                    child: Text(
                                                      ref.tr('subtitle_off'),
                                                    ),
                                                  ),
                                                  for (final track
                                                      in engine.subtitleTracks)
                                                    PopupMenuItem(
                                                      value:
                                                          'subtitle_track:${track.id}',
                                                      child: Row(
                                                        mainAxisSize:
                                                            MainAxisSize.min,
                                                        children: [
                                                          Icon(
                                                            track.selected
                                                                ? Icons
                                                                      .check_rounded
                                                                : Icons
                                                                      .closed_caption_outlined,
                                                            size: 18,
                                                          ),
                                                          const SizedBox(
                                                            width: 8,
                                                          ),
                                                          Flexible(
                                                            child: Text(
                                                              track.label,
                                                              overflow:
                                                                  TextOverflow
                                                                      .ellipsis,
                                                            ),
                                                          ),
                                                        ],
                                                      ),
                                                    ),
                                                  PopupMenuItem(
                                                    value: 'subtitle_open_file',
                                                    child: Text(
                                                      ref.tr(
                                                        'open_subtitle_file',
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                                if (mode ==
                                                    PlayerViewMode.image)
                                                  PopupMenuItem(
                                                    value: 'add_to_playlist',
                                                    child: Row(
                                                      children: [
                                                        Icon(
                                                          Icons
                                                              .playlist_add_rounded,
                                                          color: textPrimary,
                                                          size: 18,
                                                        ),
                                                        const SizedBox(
                                                          width: 10,
                                                        ),
                                                        Text(
                                                          ref.tr(
                                                            'add_playlist',
                                                          ),
                                                          style: TextStyle(
                                                            color: textPrimary,
                                                            fontSize: 13,
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                if ((narrowToolbar &&
                                                        !isPhoneSize) ||
                                                    media.isTemporary ||
                                                    mode ==
                                                        PlayerViewMode.image)
                                                  const PopupMenuDivider(),
                                                PopupMenuItem(
                                                  enabled: false,
                                                  child: Row(
                                                    children: [
                                                      Icon(
                                                        Icons.speed_rounded,
                                                        color: textSub,
                                                        size: 18,
                                                      ),
                                                      const SizedBox(width: 10),
                                                      Text(
                                                        '${ref.tr('playback_speed')}: ${q.speed}x',
                                                        style: TextStyle(
                                                          color: textSub,
                                                          fontSize: 13,
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                                for (final s in const [
                                                  0.5,
                                                  0.75,
                                                  1.0,
                                                  1.25,
                                                  1.5,
                                                  2.0,
                                                ].reversed)
                                                  PopupMenuItem(
                                                    onTap: () =>
                                                        ctl.setSpeed(s),
                                                    height: 34,
                                                    child: Padding(
                                                      padding:
                                                          const EdgeInsets.only(
                                                            left: 28,
                                                          ),
                                                      child: Text(
                                                        '${s == s.toInt() ? s.toInt() : s}x',
                                                        style: TextStyle(
                                                          color: q.speed == s
                                                              ? themeAccentHighlight(
                                                                  context,
                                                                )
                                                              : textPrimary,
                                                          fontWeight:
                                                              q.speed == s
                                                              ? FontWeight.bold
                                                              : FontWeight
                                                                    .normal,
                                                          fontSize: 12,
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                              ],
                                            ),
                                          ],
                                        ),
                                      ],
                                    );
                                  },
                                ),
                              ),
                            ),

                            SizedBox(height: verticalGap),

                            // 2. Main Visual Area (source-sized video or square artwork)
                            if (!_queueSheetExpanded)
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                ),
                                child: Center(
                                  child: Builder(
                                    builder: (context) {
                                      final safePadding = MediaQuery.paddingOf(
                                        context,
                                      );
                                      // Match media mode to the thumbnail's
                                      // dimensions and artwork mode to the
                                      // artwork image's dimensions.
                                      final reportedRatio =
                                          engine.videoAspectRatio;
                                      final fallbackRatio =
                                          reportedRatio != null &&
                                              reportedRatio.isFinite &&
                                              reportedRatio > 0
                                          ? reportedRatio
                                          : 16 / 9;
                                      final aspectRatio =
                                          mode == PlayerViewMode.media
                                          ? fallbackRatio
                                          : (_visualAspectRatio ??
                                                (isSelectedThumbnailJacket
                                                    ? 1.0
                                                    : fallbackRatio));
                                      final heightFactor = isPhoneSize
                                          ? (aspectRatio < 0.8
                                                ? 0.34
                                                : aspectRatio < 1.15
                                                ? 0.40
                                                : 0.46)
                                          : constraints.maxHeight < 720
                                          ? 0.36
                                          : 0.48;
                                      final maxVisualHeight =
                                          constraints.maxHeight * heightFactor;
                                      final maxVisualWidth =
                                          MediaQuery.sizeOf(context).width -
                                          safePadding.horizontal -
                                          32;
                                      // Fit the source frame inside the available player area.
                                      final visualWidth = math.min(
                                        maxVisualWidth,
                                        maxVisualHeight * aspectRatio,
                                      );
                                      final visualHeight =
                                          visualWidth / aspectRatio;
                                      return AnimatedSize(
                                        duration: const Duration(
                                          milliseconds: 320,
                                        ),
                                        curve: Curves.easeInOutCubic,
                                        alignment: Alignment.center,
                                        onEnd:
                                            _scheduleQueueSheetPositionUpdate,
                                        child: KeyedSubtree(
                                          key: const ValueKey(
                                            'compact-player-visual-frame',
                                          ),
                                          child: SizedBox(
                                            key: _compactPlayerVisualKey,
                                            width: visualWidth,
                                            height: visualHeight,
                                            child: Stack(
                                              clipBehavior: Clip.none,
                                              children: [
                                                Positioned.fill(
                                                  child: Container(
                                                    decoration: BoxDecoration(
                                                      color:
                                                          mode ==
                                                              PlayerViewMode
                                                                  .media
                                                          ? Colors.black
                                                          : Theme.of(
                                                              context,
                                                            ).scaffoldBackgroundColor,
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            16,
                                                          ),
                                                      boxShadow:
                                                          ambientLightEnabled
                                                          ? null
                                                          : [
                                                              BoxShadow(
                                                                color: Colors
                                                                    .black
                                                                    .withValues(
                                                                      alpha:
                                                                          isDark
                                                                          ? 0.6
                                                                          : 0.15,
                                                                    ),
                                                                blurRadius: 24,
                                                                offset:
                                                                    const Offset(
                                                                      0,
                                                                      8,
                                                                    ),
                                                              ),
                                                            ],
                                                    ),
                                                    key: _ambientVideoBoundsKey,
                                                    clipBehavior:
                                                        Clip.antiAlias,
                                                    child: GestureDetector(
                                                      behavior: HitTestBehavior
                                                          .opaque,
                                                      onTap: () => ctl.toggle(),
                                                      child: PressAndHoldSpeedSurface(
                                                        enabled:
                                                            mode ==
                                                            PlayerViewMode
                                                                .media,
                                                        child: AnimatedSwitcher(
                                                          duration:
                                                              const Duration(
                                                                milliseconds:
                                                                    240,
                                                              ),
                                                          switchInCurve:
                                                              Curves.easeOut,
                                                          switchOutCurve:
                                                              Curves.easeIn,
                                                          transitionBuilder:
                                                              (
                                                                child,
                                                                animation,
                                                              ) => FadeTransition(
                                                                opacity:
                                                                    animation,
                                                                child: child,
                                                              ),
                                                          child: SizedBox.expand(
                                                            key: ValueKey(mode),
                                                            child:
                                                                supportsDetachedDesktopPip &&
                                                                    ref.watch(
                                                                      pictureInPictureProvider,
                                                                    )
                                                                ? _pipNoticeSurface(
                                                                    engine,
                                                                  )
                                                                : mode ==
                                                                      PlayerViewMode
                                                                          .media
                                                                ? (snap.initialized
                                                                      ? RepaintBoundary(
                                                                          key:
                                                                              _ambientVideoCaptureKey,
                                                                          child: Stack(
                                                                            key: const ValueKey(
                                                                              'compact-player-video-capture',
                                                                            ),
                                                                            fit:
                                                                                StackFit.expand,
                                                                            children: [
                                                                              ThumbImage(
                                                                                seed: media.id,
                                                                                mediaId: media.id,
                                                                                localPath: media.localPath,
                                                                                expand: true,
                                                                              ),
                                                                              if (engine.videoAspectRatio !=
                                                                                  null)
                                                                                _videoSurface(
                                                                                  engine,
                                                                                ),
                                                                              VideoScrubPreviewSurface(
                                                                                preview: _videoScrubPreview,
                                                                              ),
                                                                              if (videoLyricsSettings.enabled)
                                                                                VideoLyricsOverlay(
                                                                                  key: ValueKey(
                                                                                    'compact-video-lyrics-${media.id}',
                                                                                  ),
                                                                                  media: media,
                                                                                  engine: engine,
                                                                                  settings: videoLyricsSettings,
                                                                                ),
                                                                            ],
                                                                          ),
                                                                        )
                                                                      : ThumbImage(
                                                                          seed:
                                                                              media.id,
                                                                          mediaId:
                                                                              media.id,
                                                                          localPath:
                                                                              media.localPath,
                                                                          expand:
                                                                              true,
                                                                        ))
                                                                : _artworkImageSurface(
                                                                    media,
                                                                    engine,
                                                                    highRes:
                                                                        true,
                                                                  ),
                                                          ),
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      );
                                    },
                                  ),
                                ),
                              ),

                            SizedBox(height: verticalGap),

                            // 3. Track Info (Title & Artist)
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 24,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: InkWell(
                                          borderRadius: BorderRadius.circular(
                                            6,
                                          ),
                                          onTap: () =>
                                              ref
                                                      .read(
                                                        videoOpenRequestProvider
                                                            .notifier,
                                                      )
                                                      .state =
                                                  media.id,
                                          child: Text(
                                            title,
                                            key: _compactPlayerTitleKey,
                                            maxLines: 2,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 22,
                                              fontWeight: FontWeight.w800,
                                              color: textPrimary,
                                              letterSpacing: -0.5,
                                              height: 1.2,
                                            ),
                                          ),
                                        ),
                                      ),
                                      const SleepTimerButton(),
                                      FavoriteButton(mediaId: media.id),
                                    ],
                                  ),
                                  if (artist.isNotEmpty) ...[
                                    const SizedBox(height: 6),
                                    InkWell(
                                      onTap: () =>
                                          ref
                                                  .read(
                                                    creatorVideosRequestProvider
                                                        .notifier,
                                                  )
                                                  .state =
                                              artist,
                                      borderRadius: BorderRadius.circular(6),
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(
                                          vertical: 2,
                                        ),
                                        child: Text(
                                          artist,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 15,
                                            fontWeight: FontWeight.w500,
                                            color: textSub,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                  if (media.artist == null ||
                                      media.artist!.isEmpty)
                                    SizedBox(
                                      width: 240,
                                      height: 28,
                                      child: InkWell(
                                        key: const ValueKey(
                                          'player-empty-creator-edit',
                                        ),
                                        onTap: () => showMediaMetadataEditor(
                                          context,
                                          ref,
                                          media,
                                          focusCreator: true,
                                        ),
                                        child: const SizedBox.expand(),
                                      ),
                                    ),
                                ],
                              ),
                            ),

                            // 4. Seekbar + Time indicators underneath
                            AnimatedOpacity(
                              key: const ValueKey('compact-player-timeline'),
                              opacity:
                                  useVideoOverlay && !keepVideoControlsVisible
                                  ? (_controlsVisible ? 1 : 0)
                                  : 1,
                              duration: const Duration(milliseconds: 240),
                              curve: Curves.easeInOut,
                              child: IgnorePointer(
                                ignoring:
                                    useVideoOverlay &&
                                    !keepVideoControlsVisible &&
                                    !_controlsVisible,
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                  ),
                                  child: MobileTimeline(
                                    engine: engine,
                                    ctl: ctl,
                                    preview: useVideoOverlay
                                        ? _videoScrubPreview
                                        : null,
                                    previewSource: useVideoOverlay
                                        ? media.localPath
                                        : null,
                                  ),
                                ),
                              ),
                            ),

                            const SizedBox(height: 12),

                            // 5. Transport Bar (Shuffle, Prev, Play/Pause Circle, Repeat)
                            GestureDetector(
                              key: const ValueKey(
                                'compact-player-expand-swipe',
                              ),
                              behavior: HitTestBehavior.opaque,
                              onVerticalDragStart: isNarrowWindow
                                  ? (_) => _playerExpandSwipeDistance = 0
                                  : null,
                              onVerticalDragUpdate: isNarrowWindow
                                  ? (details) => _playerExpandSwipeDistance +=
                                        details.delta.dy
                                  : null,
                              onVerticalDragEnd: isNarrowWindow
                                  ? (_) {
                                      if (_playerExpandSwipeDistance < -48) {
                                        ref
                                                .read(
                                                  cinemaModeProvider.notifier,
                                                )
                                                .state =
                                            true;
                                      }
                                    }
                                  : null,
                              child: AnimatedOpacity(
                                key: const ValueKey('compact-player-transport'),
                                opacity:
                                    useVideoOverlay && !keepVideoControlsVisible
                                    ? (_controlsVisible ? 1 : 0)
                                    : 1,
                                duration: const Duration(milliseconds: 240),
                                curve: Curves.easeInOut,
                                child: IgnorePointer(
                                  ignoring:
                                      useVideoOverlay &&
                                      !keepVideoControlsVisible &&
                                      !_controlsVisible,
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 16,
                                    ),
                                    child: Row(
                                      mainAxisAlignment:
                                          MainAxisAlignment.spaceEvenly,
                                      children: [
                                        // Shuffle
                                        PlaybackShuffleButton(
                                          iconSize: 26,
                                          activeColor: transportArrowColor,
                                          inactiveColor: transportArrowColor,
                                        ),

                                        // Skip Previous
                                        IconButton(
                                          tooltip: ref.tr('prev_video'),
                                          icon: TransportIcon.previous(
                                            size: compactSkipSize,
                                            color: transportArrowColor,
                                          ),
                                          onPressed: () => ctl.playPrev(),
                                        ),

                                        // Play / Pause Button
                                        Material(
                                          color: Colors.transparent,
                                          shape: const CircleBorder(),
                                          elevation: 0,
                                          child: InkWell(
                                            customBorder: const CircleBorder(),
                                            onTap: () => ctl.toggle(),
                                            child: Padding(
                                              padding: const EdgeInsets.all(16),
                                              child: _playPauseGlyph(
                                                snap.isPlaying,
                                                compactPlayPauseSize,
                                                playIconColor,
                                              ),
                                            ),
                                          ),
                                        ),

                                        // Skip Next
                                        IconButton(
                                          tooltip: ref.tr('next_video'),
                                          icon: SkipNextIcon(
                                            size: compactSkipSize,
                                            color: transportArrowColor,
                                          ),
                                          onPressed: () => ctl.playNext(),
                                        ),

                                        // Repeat
                                        IconButton(
                                          tooltip: q.repeat == 'one'
                                              ? ref.tr('repeat_one')
                                              : (q.repeat == 'off'
                                                    ? ref.tr('repeat_off')
                                                    : ref.tr('repeat_all')),
                                          icon: RepeatIcon(
                                            size: 26,
                                            color: transportArrowColor,
                                            repeatMode: q.repeat,
                                          ),
                                          onPressed: () {
                                            ref
                                                .read(queueProvider.notifier)
                                                .cycleRepeat();
                                          },
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),

                            const SizedBox(height: 18),

                            // Keep queue access below the playback controls so
                            // it does not interrupt the video, timeline, or
                            // transport row.
                            if (!lockQueueOpen && !showQueueSheet)
                              GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onVerticalDragStart: (_) =>
                                    _queueButtonSwipeDistance = 0,
                                onVerticalDragUpdate: (details) {
                                  _queueButtonSwipeDistance += details.delta.dy;
                                },
                                onVerticalDragEnd: (_) {
                                  if (_queueButtonSwipeDistance < -16) {
                                    _openCompactQueue();
                                  }
                                },
                                child: Align(
                                  alignment: Alignment.center,
                                  child: TextButton.icon(
                                    key: const ValueKey(
                                      'compact-next-content-button',
                                    ),
                                    onPressed: _openCompactQueue,
                                    icon: const Icon(
                                      Icons.keyboard_arrow_up_rounded,
                                      size: 26,
                                    ),
                                    label: Text(ref.tr('next_contents')),
                                    style: TextButton.styleFrom(
                                      foregroundColor: textSub,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 16,
                                        vertical: 4,
                                      ),
                                      minimumSize: const Size(0, 44),
                                      textStyle: const TextStyle(
                                        fontSize: 16,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                ),
                              ),

                            SizedBox(height: verticalGap),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),

              // Slide-up queue sheet for mobile
              if (showQueueSheet)
                Positioned.fill(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      // The player body is shorter than the window when the
                      // transport bar is outside it. Size the sheet from this
                      // actual body, otherwise an expanded sheet can start above
                      // the window and clip its handle/header.
                      // The expanded sheet covers the whole player body so the
                      // track title and controls behind it cannot peek above it.
                      final sheetTop = _queueSheetExpanded
                          ? 0.0
                          : (_queueSheetTop ?? constraints.maxHeight * 0.48)
                                .clamp(
                                  0.0,
                                  math.max(0.0, constraints.maxHeight - 120),
                                )
                                .toDouble();
                      return Stack(
                        children: [
                          AnimatedPositioned(
                            duration: const Duration(milliseconds: 320),
                            curve: Curves.easeOutCubic,
                            top: sheetTop,
                            left: 0,
                            right: 0,
                            bottom: 0,
                            child: SafeArea(
                              top: _queueSheetExpanded,
                              bottom: false,
                              child: QueuePanel(
                                width: double.infinity,
                                ambient: ambientLightEnabled,
                                opaqueSurface: true,
                                margin: EdgeInsets.zero,
                                showCompactPreview: _queueSheetExpanded,
                                compactPreview: SizedBox(
                                  width: 112,
                                  height: 63,
                                  child: ThumbImage(
                                    seed: media.id,
                                    mediaId: media.id,
                                    localPath: media.localPath,
                                    expand: true,
                                  ),
                                ),
                                onToggleExpanded: () {
                                  setState(
                                    () => _queueSheetExpanded =
                                        !_queueSheetExpanded,
                                  );
                                },
                                onClose: _closeCompactQueue,
                              ),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
