import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../app_state.dart';
import '../../domain/creator_names.dart';
import '../../playback/playback_controller.dart';
import '../../playback/playback_engine.dart';
import '../i18n.dart';
import '../theme.dart';
import 'thumb_image.dart';
import 'pip_video_surface.dart';
import 'frosted_panel.dart';
import 'semantics_safe_slider.dart';

/// Compact now-playing strip (used by the narrow fallback layout).
/// Tap (except the buttons) expands to the full-size player.
class MiniPlayer extends ConsumerWidget {
  final VoidCallback? onExpand;
  const MiniPlayer({super.key, this.onExpand});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final q = ref.watch(queueProvider);
    final lib = ref.watch(libraryProvider);
    if (!q.hasCurrent) return const SizedBox.shrink();
    final media = lib.byId(q.currentId!);
    if (media == null) return const SizedBox.shrink();
    final engine = ref.watch(engineProvider);
    final ctl = ref.read(playbackControllerProvider);
    final artworkMode =
        ref.watch(playerViewModeProvider) == PlayerViewMode.image;
    final showLiveVideo = engine.snapshot.initialized && !artworkMode;

    return FrostedPanel(
      padding: const EdgeInsets.fromLTRB(16, 8, 12, 3),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: onExpand,
                  child: Row(
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(6),
                        child: SizedBox.square(
                          dimension: 48,
                          child: showLiveVideo
                              ? FittedBox(
                                  fit: BoxFit.cover,
                                  clipBehavior: Clip.antiAlias,
                                  child: SizedBox(
                                    width: 160,
                                    height: 90,
                                    child: PipVideoSurface(engine: engine),
                                  ),
                                )
                              : ThumbImage(
                                  seed: media.id,
                                  mediaId: media.id,
                                  localPath: media.localPath,
                                  imageContext: MediaImageContext.home,
                                  forceArtwork: artworkMode,
                                  size: 48,
                                  radius: 0,
                                ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              displayTitle(media.title),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                                color: themeTextPrimary(context),
                              ),
                            ),
                            if (media.artist != null &&
                                media.artist!.trim().isNotEmpty) ...[
                              const SizedBox(height: 2),
                              Text(
                                formatCreatorNames(media.artist),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: themeTextSub(context),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              StreamBuilder<PlaybackSnapshot>(
                stream: engine.snapshots,
                initialData: engine.snapshot,
                builder: (context, snapshot) {
                  final isPlaying =
                      (snapshot.data ?? engine.snapshot).isPlaying;
                  return IconButton(
                    tooltip: ref.tr(isPlaying ? 'pause' : 'play'),
                    icon: Icon(
                      isPlaying
                          ? Icons.pause_rounded
                          : Icons.play_arrow_rounded,
                    ),
                    onPressed: () async {
                      await ctl.toggle();
                    },
                  );
                },
              ),
              IconButton(
                tooltip: ref.tr('next_video'),
                icon: const Icon(Icons.skip_next_rounded),
                onPressed: q.hasCurrent ? () => ctl.playNext() : null,
              ),
            ],
          ),
          _MiniPlayerSeekBar(engine: engine, ctl: ctl),
        ],
      ),
    );
  }
}

class _MiniPlayerSeekBar extends StatefulWidget {
  const _MiniPlayerSeekBar({required this.engine, required this.ctl});

  final PlaybackEngine engine;
  final PlaybackController ctl;

  @override
  State<_MiniPlayerSeekBar> createState() => _MiniPlayerSeekBarState();
}

class _MiniPlayerSeekBarState extends State<_MiniPlayerSeekBar> {
  double? _dragMs;
  StreamSubscription<PlaybackSnapshot>? _subscription;

  @override
  void initState() {
    super.initState();
    _subscription = widget.engine.snapshots.listen((_) {
      if (mounted && _dragMs == null) setState(() {});
    }, onError: (_) {});
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final playback = widget.engine.snapshot;
    final durationMs = playback.duration.inMilliseconds;
    final positionMs = (_dragMs ?? playback.position.inMilliseconds.toDouble())
        .clamp(0.0, durationMs > 0 ? durationMs.toDouble() : 1.0);
    return Row(
      children: [
        SizedBox(
          width: 34,
          child: Text(
            fmtDuration(Duration(milliseconds: positionMs.round())),
            style: TextStyle(
              fontSize: 10,
              color: themeTextSub(context),
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
        Expanded(
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 2,
              thumbShape: const RoundSliderThumbShape(
                enabledThumbRadius: 4,
                elevation: 1,
              ),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 9),
              activeTrackColor: themeTextPrimary(context),
              inactiveTrackColor: themeBorder(context),
              thumbColor: themeTextPrimary(context),
            ),
            child: semanticsSafeSlider(
              Slider(
                value: positionMs,
                max: durationMs > 0 ? durationMs.toDouble() : 1,
                onChangeStart: durationMs > 0
                    ? (value) => setState(() => _dragMs = value)
                    : null,
                onChanged: durationMs > 0
                    ? (value) => setState(() => _dragMs = value)
                    : null,
                onChangeEnd: durationMs > 0
                    ? (value) async {
                        setState(() => _dragMs = value);
                        try {
                          await widget.ctl.seekTo(
                            Duration(milliseconds: value.round()),
                          );
                        } finally {
                          if (mounted) setState(() => _dragMs = null);
                        }
                      }
                    : null,
              ),
            ),
          ),
        ),
        SizedBox(
          width: 34,
          child: Text(
            fmtDuration(playback.duration),
            textAlign: TextAlign.right,
            style: TextStyle(
              fontSize: 10,
              color: themeTextSub(context),
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    );
  }
}
