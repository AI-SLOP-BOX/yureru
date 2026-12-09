import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app_state.dart';

class AmbientRoomGlowCanvas extends ConsumerWidget {
  const AmbientRoomGlowCanvas({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final frame = ref.watch(ambientFrameProvider);
    final viewMode = ref.watch(playerViewModeProvider);
    if (!ref.watch(ambientLightProvider)) {
      return const SizedBox.expand();
    }
    final intensity = ref.watch(ambientIntensityProvider);
    // Jacket mode already places the artwork directly on the room surface;
    // adding a separate blurred layer only creates muddy dark patches around it.
    // This also prevents reusing the notifier's last sampled video frame.
    if (viewMode == PlayerViewMode.image) return const SizedBox.expand();
    final hasVideoFrameSource =
        ref.read(engineProvider).videoAspectRatio != null;
    // Do not turn a jacket or a stale frame from the previous track into the
    // ambient background when the current item has no video surface.
    if (!hasVideoFrameSource) {
      return ColoredBox(color: Theme.of(context).scaffoldBackgroundColor);
    }
    if (frame == null) {
      // Keep the themed surface visible until the current video's first frame
      // is sampled, rather than exposing black or a blurred jacket image.
      return ColoredBox(color: Theme.of(context).scaffoldBackgroundColor);
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final aperture = ref.watch(ambientVideoApertureProvider);
        final isVideoMode =
            ref.watch(playerViewModeProvider) == PlayerViewMode.media &&
            ref.read(engineProvider).videoAspectRatio != null;
        // Do not show an unmasked first frame while the player bounds are
        // still being measured. Once available, the glow remains in the app
        // area around the player and is cut out over the video itself.
        if (isVideoMode && aperture == null) return const SizedBox.expand();
        // A moderate final blur removes the last scanline-like edge streaks
        // while preserving the broad color gradients of the room glow.
        final sigma = (constraints.maxHeight * 0.015)
            .clamp(8.0, 16.0)
            .toDouble();
        return IgnorePointer(
          child: Opacity(
            opacity: intensity.clamp(0.0, 1.0).toDouble(),
            // This canvas sits below the player. Keep the glow continuous
            // under it instead of relying on a perfectly aligned transparent
            // aperture, which can reveal a hard black patch around native
            // video surfaces during responsive layout transitions.
            child: ImageFiltered(
              imageFilter: ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
              child: RawImage(
                image: frame,
                width: constraints.maxWidth,
                height: constraints.maxHeight,
                fit: BoxFit.fill,
                filterQuality: FilterQuality.medium,
              ),
            ),
          ),
        );
      },
    );
  }
}

class AmbientToolbarGlow extends ConsumerWidget {
  const AmbientToolbarGlow({super.key, this.opacity = 0.28});

  final double opacity;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final frame = ref.watch(ambientFrameProvider);
    if (frame == null) return const SizedBox.expand();
    final intensity = ref.watch(ambientIntensityProvider);
    final image = RawImage(
      image: frame,
      fit: BoxFit.fill,
      filterQuality: FilterQuality.medium,
    );
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 120),
      switchInCurve: Curves.linear,
      switchOutCurve: Curves.linear,
      child: IgnorePointer(
        key: ObjectKey(frame),
        child: Stack(
          fit: StackFit.expand,
          children: [
            Opacity(
              opacity: (opacity * intensity * 0.95).clamp(0.0, 0.7).toDouble(),
              child: ImageFiltered(
                imageFilter: ImageFilter.blur(sigmaX: 34, sigmaY: 24),
                child: image,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
