import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app_state.dart';
import '../../playback/playback_controller.dart';
import '../../playback/playback_engine.dart';
import '../i18n.dart';
import '../theme.dart';
import 'semantics_safe_slider.dart';
import 'video_scrub_preview.dart';

/// Floating OSC Seekbar with exact time bubble popup hovering over the mouse position
class FloatingTimeline extends ConsumerStatefulWidget {
  final bool desktop;
  final Color? foregroundColor;
  final VoidCallback onHoverActivity;
  final ValueChanged<Duration>? onScrubStart;
  final ValueChanged<Duration>? onScrubUpdate;
  final VoidCallback? onScrubEnd;
  final ValueChanged<Duration>? onTimelineHover;
  const FloatingTimeline({
    super.key,
    required this.desktop,
    this.foregroundColor,
    required this.onHoverActivity,
    this.onScrubStart,
    this.onScrubUpdate,
    this.onScrubEnd,
    this.onTimelineHover,
  });

  @override
  ConsumerState<FloatingTimeline> createState() => _FloatingTimelineState();
}

class _FloatingTimelineState extends ConsumerState<FloatingTimeline> {
  bool _isDragging = false;
  double _draggedMs = 0.0;
  double? _pendingSeekMs;
  bool _seekCommandReturned = false;
  int _seekGeneration = 0;
  Timer? _seekSettleTimer;
  bool _hover = false;
  double _hoverFraction = 0.0;
  double _hoverPixelX = 0.0;
  StreamSubscription? _sub;

  @override
  void initState() {
    super.initState();
    final engine = ref.read(engineProvider);
    _sub = engine.snapshots.listen((_) {
      if (!mounted) return;
      final target = _pendingSeekMs;
      if (_seekCommandReturned &&
          target != null &&
          (engine.snapshot.position.inMilliseconds - target).abs() <= 250) {
        _seekSettleTimer?.cancel();
        _pendingSeekMs = null;
        _seekCommandReturned = false;
        _isDragging = false;
      }
      setState(() {});
    }, onError: (_) {});
  }

  @override
  void dispose() {
    _sub?.cancel();
    _seekSettleTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final engine = ref.watch(engineProvider);
    final ctl = ref.read(playbackControllerProvider);
    final snap = engine.snapshot;
    final primaryControlColor =
        widget.foregroundColor ?? themeTextPrimary(context);
    final activeSeekColor = widget.desktop
        ? const Color(0xFFA1A1A1)
        : primaryControlColor;
    final inactiveSeekColor = widget.desktop
        ? const Color(0xFF676767)
        : Colors.white24;
    final seekThumbColor = widget.desktop
        ? const Color(0xFFD0D0D2)
        : primaryControlColor;
    final dur = snap.duration;
    final displayPos = _isDragging
        ? Duration(milliseconds: _draggedMs.toInt())
        : snap.position;

    final isInteracting = _hover || _isDragging;
    final double timeLabelWidth = dur.inHours > 0 ? 54.0 : 42.0;

    final hoverTargetMs = (dur.inMilliseconds * _hoverFraction).toInt();
    final hoverTargetDuration = Duration(milliseconds: hoverTargetMs);

    return LayoutBuilder(
      builder: (context, timelineConstraints) {
        final timelineWidth = timelineConstraints.maxWidth;
        final bubbleWidth = timeLabelWidth + 16;
        final maxBubbleLeft = math.max(
          0.0,
          timelineWidth - timeLabelWidth - bubbleWidth,
        );
        final minBubbleLeft = math.min(timeLabelWidth, maxBubbleLeft);
        final bubbleLeft = (_hoverPixelX - bubbleWidth / 2)
            .clamp(minBubbleLeft, maxBubbleLeft)
            .toDouble();
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Hover / Drag Time Bubble preview positioned directly above the cursor
            SizedBox(
              height: 22,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  if (isInteracting && dur.inMilliseconds > 0)
                    Positioned(
                      left: bubbleLeft,
                      bottom: 2,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.8),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.25),
                            width: 1,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.3),
                              blurRadius: 8,
                              offset: const Offset(0, 2),
                            ),
                          ],
                        ),
                        child: Text(
                          fmtDuration(
                            _isDragging ? displayPos : hoverTargetDuration,
                          ),
                          style: const TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),

            Row(
              children: [
                SizedBox(
                  width: timeLabelWidth,
                  child: Text(
                    fmtDuration(displayPos),
                    style:
                        const TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ).copyWith(
                          color: primaryControlColor.withValues(alpha: 0.72),
                        ),
                  ),
                ),
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      return MouseRegion(
                        onEnter: (e) {
                          widget.onHoverActivity();
                          final hoverPositionMs = dur.inMilliseconds == 0
                              ? 0
                              : (dur.inMilliseconds *
                                        (e.localPosition.dx /
                                                constraints.maxWidth)
                                            .clamp(0.0, 1.0))
                                    .round();
                          widget.onTimelineHover?.call(
                            Duration(milliseconds: hoverPositionMs),
                          );
                          setState(() {
                            _hover = true;
                            _hoverPixelX = e.localPosition.dx + timeLabelWidth;
                            _hoverFraction =
                                (e.localPosition.dx / constraints.maxWidth)
                                    .clamp(0.0, 1.0);
                          });
                        },
                        onHover: (e) {
                          widget.onHoverActivity();
                          setState(() {
                            _hover = true;
                            _hoverPixelX = e.localPosition.dx + timeLabelWidth;
                            _hoverFraction =
                                (e.localPosition.dx / constraints.maxWidth)
                                    .clamp(0.0, 1.0);
                          });
                        },
                        onExit: (_) => setState(() => _hover = false),
                        child: SliderTheme(
                          data: SliderTheme.of(context).copyWith(
                            trackHeight: isInteracting ? 5 : 3.5,
                            thumbShape: RoundSliderThumbShape(
                              enabledThumbRadius: isInteracting ? 7 : 4.5,
                              elevation: 2,
                            ),
                            activeTrackColor: activeSeekColor,
                            inactiveTrackColor: inactiveSeekColor,
                            thumbColor: seekThumbColor,
                            overlayColor: activeSeekColor.withValues(
                              alpha: 0.15,
                            ),
                            overlayShape: const RoundSliderOverlayShape(
                              overlayRadius: 10,
                            ),
                          ),
                          child: semanticsSafeSlider(
                            Slider(
                              value: dur.inMilliseconds == 0
                                  ? 0
                                  : displayPos.inMilliseconds
                                        .clamp(0, dur.inMilliseconds)
                                        .toDouble(),
                              max:
                                  (dur.inMilliseconds <= 0
                                          ? 1
                                          : dur.inMilliseconds)
                                      .toDouble(),
                              onChangeStart: (v) {
                                widget.onHoverActivity();
                                _seekSettleTimer?.cancel();
                                _seekGeneration++;
                                _pendingSeekMs = null;
                                _seekCommandReturned = false;
                                setState(() {
                                  _isDragging = true;
                                  _draggedMs = v;
                                });
                                widget.onScrubStart?.call(
                                  Duration(milliseconds: v.round()),
                                );
                              },
                              onChanged: (v) {
                                widget.onHoverActivity();
                                setState(() {
                                  _draggedMs = v;
                                  if (dur.inMilliseconds > 0) {
                                    _hoverPixelX =
                                        (v / dur.inMilliseconds) *
                                            constraints.maxWidth +
                                        timeLabelWidth;
                                  }
                                });
                                widget.onScrubUpdate?.call(
                                  Duration(milliseconds: v.round()),
                                );
                              },
                              onChangeEnd: (v) async {
                                widget.onHoverActivity();
                                final generation = ++_seekGeneration;
                                final targetMs = v.toDouble();
                                setState(() {
                                  _draggedMs = targetMs;
                                  _pendingSeekMs = targetMs;
                                  _seekCommandReturned = false;
                                  _isDragging = true;
                                });
                                widget.onScrubUpdate?.call(
                                  Duration(milliseconds: targetMs.round()),
                                );
                                try {
                                  await ctl.seekTo(
                                    Duration(milliseconds: targetMs.toInt()),
                                  );
                                } catch (_) {
                                  // Keep the requested thumb position visible briefly
                                  // even when the engine reports a seek failure.
                                }
                                if (!mounted || generation != _seekGeneration) {
                                  return;
                                }
                                widget.onScrubEnd?.call();
                                _seekCommandReturned = true;
                                if ((engine.snapshot.position.inMilliseconds -
                                            targetMs)
                                        .abs() <=
                                    250) {
                                  _seekSettleTimer?.cancel();
                                  _pendingSeekMs = null;
                                  _seekCommandReturned = false;
                                  setState(() => _isDragging = false);
                                  return;
                                }
                                _seekSettleTimer?.cancel();
                                _seekSettleTimer = Timer(
                                  const Duration(milliseconds: 900),
                                  () {
                                    if (!mounted ||
                                        generation != _seekGeneration) {
                                      return;
                                    }
                                    setState(() {
                                      _pendingSeekMs = null;
                                      _seekCommandReturned = false;
                                      _isDragging = false;
                                    });
                                  },
                                );
                              },
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
                SizedBox(
                  width: timeLabelWidth,
                  child: Text(
                    fmtDuration(dur),
                    textAlign: TextAlign.right,
                    style:
                        const TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ).copyWith(
                          color: primaryControlColor.withValues(alpha: 0.72),
                        ),
                  ),
                ),
              ],
            ),
          ],
        );
      },
    );
  }
}

/// Expandable volume control that expands into a slider when hovered
class ExpandableVolume extends ConsumerStatefulWidget {
  final VoidCallback onHoverActivity;
  final Color? iconColor;
  const ExpandableVolume({
    super.key,
    required this.onHoverActivity,
    this.iconColor,
  });

  @override
  ConsumerState<ExpandableVolume> createState() => _ExpandableVolumeState();
}

class _ExpandableVolumeState extends ConsumerState<ExpandableVolume> {
  bool _isHovered = false;

  @override
  Widget build(BuildContext context) {
    final volume = ref.watch(volumeProvider);
    final playback = ref.read(playbackControllerProvider);
    final primaryControlColor = themeTextPrimary(context);

    return MouseRegion(
      onEnter: (_) {
        widget.onHoverActivity();
        setState(() => _isHovered = true);
      },
      onExit: (_) => setState(() => _isHovered = false),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
        decoration: BoxDecoration(
          color: _isHovered
              ? Colors.white.withValues(alpha: 0.12)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              iconSize: 20,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
              tooltip: ref.tr(volume == 0 ? 'unmute' : 'mute'),
              icon: Icon(
                volume == 0
                    ? Icons.volume_off_rounded
                    : Icons.volume_up_rounded,
                color: widget.iconColor ?? primaryControlColor,
              ),
              onPressed: () async {
                widget.onHoverActivity();
                await playback.toggleMute();
              },
            ),
            AnimatedSize(
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
              child: SizedBox(
                width: _isHovered ? 78 : 0,
                child: _isHovered
                    ? SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: 3.5,
                          thumbShape: const RoundSliderThumbShape(
                            enabledThumbRadius: 5.5,
                            elevation: 2,
                          ),
                          activeTrackColor: primaryControlColor,
                          inactiveTrackColor: themeBorder(context),
                          thumbColor: primaryControlColor,
                          overlayShape: const RoundSliderOverlayShape(
                            overlayRadius: 8,
                          ),
                        ),
                        child: semanticsSafeSlider(
                          Slider(
                            value: volume.clamp(0.0, 1.0),
                            onChanged: (v) {
                              widget.onHoverActivity();
                              unawaited(playback.setVolume(v));
                            },
                          ),
                        ),
                      )
                    : const SizedBox.shrink(),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class PlayerModeButton extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;
  const PlayerModeButton({
    super.key,
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final textSub = themeTextSub(context);

    return InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        decoration: BoxDecoration(
          color: selected
              ? (isDark ? Colors.white : const Color(0xFF2B2B2B))
              : Colors.transparent,
          borderRadius: BorderRadius.circular(20),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 15,
              color: selected
                  ? (isDark ? Colors.black : Colors.white)
                  : textSub,
            ),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: selected
                    ? (isDark ? Colors.black : Colors.white)
                    : textSub,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Compact Apple-style Speed Button for PlayerCard OSC
class PlayerSpeedButton extends StatelessWidget {
  final double speed;
  final String tooltip;
  final ValueChanged<double> onSelected;
  const PlayerSpeedButton({
    super.key,
    required this.speed,
    required this.tooltip,
    required this.onSelected,
  });

  static const _speeds = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0];

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final textPrimary = themeTextPrimary(context);
    final textSub = themeTextSub(context);

    return PopupMenuButton<double>(
      tooltip: tooltip,
      initialValue: speed,
      onSelected: onSelected,
      color: themePanelSolid(context),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: themeBorder(context)),
      ),
      elevation: 8,
      itemBuilder: (ctx) {
        final rev = _speeds.reversed.toList();
        return [
          for (final s in rev)
            PopupMenuItem<double>(
              value: s,
              height: 38,
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                decoration: speed == s
                    ? BoxDecoration(
                        color: themeAccent(context),
                        borderRadius: BorderRadius.circular(8),
                      )
                    : null,
                child: Row(
                  children: [
                    if (speed == s) ...[
                      const Icon(
                        Icons.check_rounded,
                        color: Colors.white,
                        size: 16,
                      ),
                      const SizedBox(width: 8),
                    ] else ...[
                      const SizedBox(width: 24),
                    ],
                    Text(
                      '${s == s.toInt() ? s.toInt() : s}x',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: speed == s
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: speed == s ? Colors.white : textPrimary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ];
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: isDark
              ? Colors.white.withValues(alpha: 0.1)
              : Colors.black.withValues(alpha: 0.06),
          border: Border.all(color: themeBorder(context)),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.speed_rounded,
              size: 13,
              color: speed == 1.0 ? textSub : themeAccentHighlight(context),
            ),
            const SizedBox(width: 3),
            Text(
              '${speed}x',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: speed == 1.0 ? textSub : themeAccentHighlight(context),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Mobile style Timeline with full width bar and time stamps below
class MobileTimeline extends StatefulWidget {
  final PlaybackEngine engine;
  final PlaybackController ctl;
  final VideoScrubPreviewController? preview;
  final String? previewSource;

  const MobileTimeline({
    super.key,
    required this.engine,
    required this.ctl,
    this.preview,
    this.previewSource,
  });

  @override
  State<MobileTimeline> createState() => _MobileTimelineState();
}

class _MobileTimelineState extends State<MobileTimeline> {
  bool _isDragging = false;
  double _draggedMs = 0.0;
  StreamSubscription? _sub;

  @override
  void initState() {
    super.initState();
    _sub = widget.engine.snapshots.listen((_) {
      if (mounted && !_isDragging) setState(() {});
    }, onError: (_) {});
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final snap = widget.engine.snapshot;
    final dur = snap.duration;
    final primaryControlColor = themeTextPrimary(context);
    final displayPos = _isDragging
        ? Duration(milliseconds: _draggedMs.toInt())
        : snap.position;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 3.5,
            thumbShape: const RoundSliderThumbShape(
              enabledThumbRadius: 6,
              elevation: 2,
            ),
            activeTrackColor: primaryControlColor,
            inactiveTrackColor: themeBorder(context),
            thumbColor: primaryControlColor,
            overlayColor: primaryControlColor.withValues(alpha: 0.15),
            overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
          ),
          child: semanticsSafeSlider(
            Slider(
              value: dur.inMilliseconds == 0
                  ? 0
                  : displayPos.inMilliseconds
                        .clamp(0, dur.inMilliseconds)
                        .toDouble(),
              max: (dur.inMilliseconds <= 0 ? 1 : dur.inMilliseconds)
                  .toDouble(),
              onChangeStart: (v) {
                setState(() {
                  _isDragging = true;
                  _draggedMs = v;
                });
                final source = widget.previewSource;
                if (source != null) {
                  unawaited(
                    widget.preview?.begin(
                      source,
                      Duration(milliseconds: v.round()),
                    ),
                  );
                }
              },
              onChanged: (v) {
                setState(() {
                  _draggedMs = v;
                });
                widget.preview?.update(Duration(milliseconds: v.round()));
              },
              onChangeEnd: (v) async {
                _draggedMs = v;
                try {
                  await widget.ctl.seekTo(
                    Duration(milliseconds: v.toInt()),
                  );
                } finally {
                  widget.preview?.finish();
                }
                if (mounted) {
                  setState(() {
                    _isDragging = false;
                  });
                }
              },
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                fmtDuration(displayPos),
                style: TextStyle(
                  fontSize: 12,
                  color: themeTextSub(context),
                  fontWeight: FontWeight.w500,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              Text(
                fmtDuration(dur),
                style: TextStyle(
                  fontSize: 12,
                  color: themeTextSub(context),
                  fontWeight: FontWeight.w500,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
