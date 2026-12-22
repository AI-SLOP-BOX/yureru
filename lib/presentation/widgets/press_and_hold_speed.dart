import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ambient/video_lyrics_settings.dart';
import '../../app_state.dart';
import '../../playback/playback_controller.dart';
import '../theme.dart';

/// Temporarily raises playback speed while the user holds the video surface.
class PressAndHoldSpeedSurface extends ConsumerStatefulWidget {
  const PressAndHoldSpeedSurface({
    super.key,
    required this.child,
    this.enabled = true,
  });

  final Widget child;
  final bool enabled;

  @override
  ConsumerState<PressAndHoldSpeedSurface> createState() =>
      _PressAndHoldSpeedSurfaceState();
}

class _PressAndHoldSpeedSurfaceState
    extends ConsumerState<PressAndHoldSpeedSurface> {
  double? _restoreSpeed;
  double? _activeSpeed;
  PlaybackController? _controller;
  Future<void> _speedChanges = Future<void>.value();

  void _queueSpeed(double speed) {
    _speedChanges = _speedChanges
        .catchError((_) {})
        .then((_) => _controller?.setSpeed(speed) ?? Future<void>.value());
  }

  void _startHold() {
    if (!widget.enabled || _activeSpeed != null) return;
    _controller = ref.read(playbackControllerProvider);
    final speed = ref.read(videoLyricsSettingsProvider).pressAndHoldSpeed;
    _restoreSpeed = ref.read(queueProvider).speed;
    _activeSpeed = speed;
    setState(() {});
    _queueSpeed(speed);
  }

  void _endHold() {
    final previousSpeed = _restoreSpeed;
    _restoreSpeed = null;
    final wasActive = _activeSpeed != null;
    _activeSpeed = null;
    if (wasActive && previousSpeed != null) _queueSpeed(previousSpeed);
    if (wasActive && mounted) setState(() {});
  }

  @override
  void dispose() {
    final previousSpeed = _restoreSpeed;
    if (_activeSpeed != null && previousSpeed != null) {
      _queueSpeed(previousSpeed);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onLongPressStart: widget.enabled ? (_) => _startHold() : null,
    onLongPressEnd: widget.enabled ? (_) => _endHold() : null,
    onLongPressCancel: widget.enabled ? _endHold : null,
    child: Stack(
      fit: StackFit.expand,
      children: [
        widget.child,
        if (_activeSpeed case final speed?)
          Positioned(
            top: 14,
            left: 0,
            right: 0,
            child: IgnorePointer(
              child: Center(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: themePanel(context).withValues(alpha: 0.88),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: themeBorder(context)),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 7,
                    ),
                    child: Text(
                      '${speed.toStringAsFixed(speed == speed.roundToDouble() ? 0 : 1)}×',
                      style: TextStyle(
                        color: themeTextPrimary(context),
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    ),
  );
}
