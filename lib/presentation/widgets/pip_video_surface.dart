import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app_state.dart';
import '../../platform/desktop_pip_platform.dart';
import '../../playback/playback_engine.dart';
import '../i18n.dart';
import 'pip_window_icon.dart';

/// Shows a clear in-app placeholder while macOS owns playback in system PiP.
class PipVideoSurface extends ConsumerStatefulWidget {
  const PipVideoSurface({
    super.key,
    required this.engine,
    this.fit = BoxFit.contain,
  });

  final PlaybackEngine engine;
  final BoxFit fit;

  @override
  ConsumerState<PipVideoSurface> createState() => _PipVideoSurfaceState();
}

class _PipVideoSurfaceState extends ConsumerState<PipVideoSurface> {
  StreamSubscription<PlaybackSnapshot>? _subscription;
  var _surfaceRevision = 0;
  bool? _wasInitialized;

  @override
  void initState() {
    super.initState();
    _listenToEngine();
  }

  @override
  void didUpdateWidget(covariant PipVideoSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.engine != widget.engine) _listenToEngine();
  }

  void _listenToEngine() {
    _subscription?.cancel();
    _wasInitialized = widget.engine.snapshot.initialized;
    _subscription = widget.engine.snapshots.listen((snapshot) {
      final wasInitialized = _wasInitialized;
      _wasInitialized = snapshot.initialized;
      if (wasInitialized == snapshot.initialized || !mounted) return;
      // Recreate media_kit's Video widget when the native decoder is reopened
      // after PiP or when the queue loads another source. Otherwise it can keep
      // rendering through the old, disposed VideoController.
      setState(() => _surfaceRevision++);
    });
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isSystemPipActive =
        defaultTargetPlatform == TargetPlatform.macOS &&
        ref.watch(nativeSystemPictureInPictureProvider);
    final isDetachedDesktopPipActive =
        supportsDetachedDesktopPip && ref.watch(pictureInPictureProvider);
    if (isDetachedDesktopPipActive) {
      // Keep the in-app video widget mounted while the detached window plays.
      // Removing media_kit's Video widget can detach its native renderer; when
      // PiP closes the reattached surface may stay frozen even though audio
      // and the playback clock continue.
      return Stack(
        fit: StackFit.expand,
        children: [
          // Keep the texture mounted so it can be reused when PiP closes, but
          // never let a stale/low-resolution frame show through the notice.
          Opacity(
            opacity: 0,
            child: widget.engine.buildVideoView(
              key: ValueKey(_surfaceRevision),
              fit: widget.fit,
            ),
          ),
          Positioned.fill(child: _playingNotice(context, ref)),
        ],
      );
    }
    if (!isSystemPipActive) {
      return widget.engine.buildVideoView(
        key: ValueKey(_surfaceRevision),
        fit: widget.fit,
      );
    }

    return _playingNotice(context, ref);
  }

  Widget _playingNotice(BuildContext context, WidgetRef ref) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.biggest;
        final shortestSide = size.shortestSide;
        final iconSize = (shortestSide * 0.17).clamp(40.0, 112.0);
        // PiP windows can be short even when they are fairly wide. Scale the
        // notice from both dimensions so translated text stays inside the
        // visible video surface instead of being clipped at the bottom.
        final fontSize = (shortestSide * 0.055).clamp(14.0, 25.0);
        return ColoredBox(
          color: const Color(0xFF101010),
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: size.width,
                maxHeight: size.height,
              ),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: SizedBox(
                  width: (size.width - 32).clamp(1.0, double.infinity),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 12,
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        PipWindowIcon(
                          size: iconSize,
                          isPipActive: true,
                          color: Colors.white,
                        ),
                        const SizedBox(height: 16),
                        Text(
                          ref.tr('pip_playing_message'),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: fontSize,
                            height: 1.25,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
