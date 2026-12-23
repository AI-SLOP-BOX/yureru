import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../app_state.dart';
import '../../domain/creator_names.dart';
import '../../playback/playback_controller.dart';
import '../i18n.dart';
import '../theme.dart';
import 'duration_text.dart';
import 'app_svg_icon.dart';
import 'frosted_panel.dart';
import 'thumb_image.dart';
import 'queue_lyrics_tabs.dart';
import 'lyrics_panel.dart';
import 'track_actions.dart';

/// Right panel: reorderable play queue (number, thumb, title, duration).
class QueuePanel extends ConsumerStatefulWidget {
  final double width;
  final VoidCallback? onToggleExpanded;
  final VoidCallback? onClose;
  final bool showCompactPreview;
  final Widget? compactPreview;
  final EdgeInsetsGeometry? margin;
  final bool ambient;
  final bool opaqueSurface;
  const QueuePanel({
    super.key,
    this.width = 336,
    this.onToggleExpanded,
    this.onClose,
    this.showCompactPreview = false,
    this.compactPreview,
    this.margin,
    this.ambient = false,
    this.opaqueSurface = false,
  });

  @override
  ConsumerState<QueuePanel> createState() => _QueuePanelState();
}

class _QueuePanelState extends ConsumerState<QueuePanel> {
  static const double _queueRowExtent = 68;
  final ScrollController _scrollController = ScrollController();
  final TextEditingController _queueSearchController = TextEditingController();
  String? _lastCurrentId;
  int? _lastCurrentQueueIndex;
  List<String>? _lastQueueOrder;
  String? _editingLyricsMediaId;
  String? _lyricsViewedFromMediaId;
  double _headerSwipeDistance = 0;

  void _onQueueSearchChanged(String _) {
    if (_scrollController.hasClients && _scrollController.offset != 0) {
      _scrollController.jumpTo(0);
    }
    setState(() {});
  }

  void _removeQueueItem(int queueIndex) {
    final removesCurrent = ref.read(queueProvider).index == queueIndex;
    ref.read(queueProvider.notifier).removeAt(queueIndex);
    if (!removesCurrent) return;
    final next = ref.read(queueProvider);
    if (next.hasCurrent) {
      unawaited(ref.read(playbackControllerProvider).openCurrent());
    } else {
      unawaited(ref.read(engineProvider).pause());
    }
  }

  Widget _queueSwipeBackground({
    required Widget icon,
    required String label,
    required Alignment alignment,
    required Color color,
  }) => Container(
    alignment: alignment,
    decoration: BoxDecoration(
      color: color,
      borderRadius: BorderRadius.circular(10),
    ),
    padding: const EdgeInsets.symmetric(horizontal: 18),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        icon,
        const SizedBox(width: 8),
        Text(
          label,
          style: const TextStyle(
            color: Colors.white,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    ),
  );

  void _addQueueItemToTemporarySpace(
    BuildContext context,
    WidgetRef ref,
    String mediaId,
  ) {
    if (ref.read(libraryProvider).byId(mediaId) == null) return;
    final current = ref.read(temporarySpaceProvider);
    ref.read(temporarySpaceProvider.notifier).state = [...current, mediaId];
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            ref.tr('added_to_temporary_space_count').replaceAll('{count}', '1'),
          ),
          duration: const Duration(seconds: 2),
        ),
      );
  }

  Widget _queueReorderHandle({
    required int index,
    required bool compact,
    required Color color,
    required bool touchPlatform,
  }) {
    final child = MouseRegion(
      cursor: SystemMouseCursors.grab,
      child: SizedBox(
        key: ValueKey('queue-reorder-handle-$index'),
        width: compact ? 44 : 48,
        height: compact ? 44 : 48,
        child: Center(
          child: AppSvgIcon(
            'playlist_reorder',
            size: compact ? 16 : 14,
            color: color.withValues(alpha: 0.75),
          ),
        ),
      ),
    );
    return touchPlatform
        ? ReorderableDelayedDragStartListener(index: index, child: child)
        : ReorderableDragStartListener(index: index, child: child);
  }

  @override
  void dispose() {
    _scrollController.dispose();
    _queueSearchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final q = ref.watch(queueProvider);
    // Keep queue behavior aligned with the shell's 1000px narrow-layout
    // breakpoint so touch tablets still get current-item tracking and the
    // compact queue's generous end padding.
    final compactQueue = MediaQuery.sizeOf(context).width < 1000;
    final lib = ref.watch(libraryProvider);
    final engine = ref.watch(engineProvider);
    final currentMedia = lib.byId(q.currentId ?? '');
    // Keep the lyrics destination visible while a track is selected. A track
    // with no lyric source can still be opened from here to inspect or edit
    // its lyrics state instead of silently losing the tab.
    final showLyricsTab = currentMedia != null;
    final requestedLyrics = ref.watch(lyricsPanelProvider);
    final lyricsPreference = ref.watch(queueLyricsPreferenceProvider);
    final showLyrics = showLyricsTab && requestedLyrics;
    if (showLyrics && _lyricsViewedFromMediaId == null) {
      _lyricsViewedFromMediaId = currentMedia.id;
    }
    final editingLyrics =
        q.currentId != null && _editingLyricsMediaId == q.currentId;
    final queueSearchQuery = _queueSearchController.text.trim().toLowerCase();
    final displayIndices = List<int>.generate(q.queue.length, (index) => index)
        .where((index) {
          if (queueSearchQuery.isEmpty) return true;
          final item = lib.byId(q.queue[index]);
          if (item == null) return false;
          return item.title.toLowerCase().contains(queueSearchQuery) ||
              formatCreatorNames(
                item.artist,
              ).toLowerCase().contains(queueSearchQuery);
        })
        .toList();
    final occurrenceByQueueIndex = <int, int>{};
    final occurrences = <String, int>{};
    for (var index = 0; index < q.queue.length; index++) {
      final id = q.queue[index];
      final ordinal = (occurrences[id] ?? 0) + 1;
      occurrences[id] = ordinal;
      occurrenceByQueueIndex[index] = ordinal;
    }
    final queueIndexWidth = (displayIndices.length.toString().length * 10.0)
        .clamp(22.0, 54.0)
        .toDouble();
    final queueOrderUnchanged = identical(_lastQueueOrder, q.queue);
    final currentTrackChanged = q.hasCurrent && q.currentId != _lastCurrentId;
    final currentQueuePositionChanged =
        q.hasCurrent &&
        queueOrderUnchanged &&
        q.index != _lastCurrentQueueIndex;
    if (q.hasCurrent) {
      _lastCurrentId = q.currentId;
      _lastCurrentQueueIndex = q.index;
    }
    if (currentTrackChanged) {
      if (lyricsPreference == QueueLyricsPreference.automatic) {
        // In automatic mode, try lyrics for each newly selected item. The
        // LyricsPanel reports an empty source and returns to the queue when
        // this item has no lyrics.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted &&
              ref.read(queueLyricsPreferenceProvider) ==
                  QueueLyricsPreference.automatic &&
              ref.read(queueProvider).currentId == q.currentId) {
            ref.read(lyricsPanelProvider.notifier).state =
                currentMedia != null && !currentMedia.lyricsButtonHidden;
          }
        });
      }
      // Keep the user's current queue viewport when playback advances.
      // Auto-scrolling to q.index on every track change moved the active row
      // to the top of the panel, which looked like the queue had reset.
    }
    if (compactQueue && (currentTrackChanged || currentQueuePositionChanged)) {
      final targetIndex = q.index;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scrollController.hasClients) return;
        final latest = ref.read(queueProvider);
        if (!latest.hasCurrent || latest.index != targetIndex) return;
        final visibleIndex = displayIndices.indexOf(targetIndex);
        if (visibleIndex < 0) return;
        final targetOffset = visibleIndex * _queueRowExtent;
        _scrollController.jumpTo(
          targetOffset.clamp(0.0, _scrollController.position.maxScrollExtent),
        );
      });
    }
    _lastQueueOrder = q.queue;
    final lyricsTabs = QueueLyricsTabs(
      showLyrics: showLyrics,
      queueCount: q.queue.length,
      showLyricsTab: showLyricsTab,
      showQueueTab: !editingLyrics,
      compact: compactQueue,
      onQueue: () {
        _lyricsViewedFromMediaId = null;
        ref.read(queueLyricsPreferenceProvider.notifier).state =
            QueueLyricsPreference.queue;
        ref.read(lyricsPanelProvider.notifier).state = false;
        ref.read(queueVisibleProvider.notifier).state = true;
      },
      onLyrics: () {
        _lyricsViewedFromMediaId = currentMedia?.id;
        ref.read(queueLyricsPreferenceProvider.notifier).state =
            QueueLyricsPreference.lyrics;
        ref.read(queueVisibleProvider.notifier).state = true;
        ref.read(lyricsPanelProvider.notifier).state = true;
      },
    );
    return SizedBox(
      width: widget.width,
      child: FrostedPanel(
        margin: widget.margin ?? const EdgeInsets.fromLTRB(0, 12, 12, 12),
        borderRadius: BorderRadius.circular(16),
        // The narrow queue is a modal sheet over the player. Keep the track
        // metadata and video controls underneath from ghosting through it.
        fillOpacity: widget.opaqueSurface
            ? 1.0
            : widget.ambient
            ? 0.45
            : null,
        borderOpacity: widget.opaqueSurface
            ? 0.08
            : widget.ambient
            ? 0.025
            : null,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.onToggleExpanded != null)
                  GestureDetector(
                    key: const ValueKey('queue-sheet-stage-handle'),
                    behavior: HitTestBehavior.opaque,
                    onTap: widget.onToggleExpanded,
                    onVerticalDragStart: (_) => _headerSwipeDistance = 0,
                    onVerticalDragUpdate: (details) {
                      _headerSwipeDistance += details.delta.dy;
                    },
                    onVerticalDragEnd: (_) {
                      if (_headerSwipeDistance < -16) {
                        widget.onToggleExpanded?.call();
                      } else if (_headerSwipeDistance > 16) {
                        if (widget.showCompactPreview) {
                          // In the expanded stage, a downward swipe on the
                          // handle returns to the half-height queue. Closing
                          // remains the downward gesture from the half stage.
                          widget.onToggleExpanded?.call();
                        } else {
                          widget.onClose?.call();
                        }
                      }
                    },
                    child: SizedBox(
                      height: 44,
                      width: double.infinity,
                      child: Center(
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 38,
                              height: 4,
                              decoration: BoxDecoration(
                                color: themeTextSub(
                                  context,
                                ).withValues(alpha: 0.55),
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Icon(
                              widget.showCompactPreview
                                  ? Icons.keyboard_arrow_down_rounded
                                  : Icons.keyboard_arrow_up_rounded,
                              size: 18,
                              color: themeTextSub(context),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                if (widget.showCompactPreview && q.currentId != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
                    child: Row(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(7),
                          child:
                              widget.compactPreview ??
                              ThumbImage(
                                seed: q.currentId!,
                                mediaId: lib.byId(q.currentId!)?.id,
                                localPath: lib.byId(q.currentId!)?.localPath,
                                imageContext: MediaImageContext.home,
                                size: 64,
                                radius: 7,
                              ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            lib.byId(q.currentId!) == null
                                ? ref.tr('playing')
                                : displayTitle(lib.byId(q.currentId!)!.title),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: themeTextPrimary(context),
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: ref.tr(
                            engine.snapshot.isPlaying ? 'pause' : 'play',
                          ),
                          onPressed: () =>
                              ref.read(playbackControllerProvider).toggle(),
                          icon: Icon(
                            engine.snapshot.isPlaying
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                          ),
                        ),
                      ],
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
                  child: Row(
                    children: [
                      if (compactQueue)
                        SizedBox(
                          key: const ValueKey('queue-tabs-boundary'),
                          height: 44,
                          child: Center(
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                              ),
                              child: lyricsTabs,
                            ),
                          ),
                        )
                      else
                        lyricsTabs,
                      if (compactQueue && !editingLyrics) ...[
                        const SizedBox(width: 8),
                        Expanded(
                          child: Container(
                            key: const ValueKey('queue-search-boundary'),
                            height: 44,
                            decoration: BoxDecoration(
                              color: themeCard(context).withValues(alpha: 0.58),
                              border: Border.all(
                                color: themeTextSub(
                                  context,
                                ).withValues(alpha: 0.38),
                                width: 1.2,
                              ),
                              borderRadius: BorderRadius.circular(22),
                            ),
                            child: LayoutBuilder(
                              builder: (context, constraints) {
                                final shortHint = constraints.maxWidth < 220;
                                return Row(
                                  children: [
                                    const SizedBox(width: 10),
                                    Transform.translate(
                                      offset: const Offset(0, -1),
                                      child: Icon(
                                        Icons.search_rounded,
                                        key: const ValueKey(
                                          'queue-search-icon',
                                        ),
                                        size: 20,
                                        color: themeTextSub(context),
                                      ),
                                    ),
                                    const SizedBox(width: 4),
                                    Expanded(
                                      child: Transform.translate(
                                        offset: const Offset(0, -3),
                                        child: TextField(
                                          key: const ValueKey(
                                            'queue-search-field',
                                          ),
                                          controller: _queueSearchController,
                                          textInputAction:
                                              TextInputAction.search,
                                          textAlignVertical:
                                              TextAlignVertical.top,
                                          onChanged: _onQueueSearchChanged,
                                          decoration: InputDecoration(
                                            isDense: true,
                                            filled: false,
                                            hintText: ref.tr(
                                              shortHint
                                                  ? 'search'
                                                  : 'search_queue',
                                            ),
                                            border: InputBorder.none,
                                            enabledBorder: InputBorder.none,
                                            focusedBorder: InputBorder.none,
                                            disabledBorder: InputBorder.none,
                                            errorBorder: InputBorder.none,
                                            focusedErrorBorder:
                                                InputBorder.none,
                                            contentPadding: EdgeInsets.zero,
                                          ),
                                        ),
                                      ),
                                    ),
                                    if (_queueSearchController.text.isNotEmpty)
                                      IconButton(
                                        key: const ValueKey(
                                          'queue-search-clear',
                                        ),
                                        tooltip: ref.tr('clear'),
                                        visualDensity: VisualDensity.compact,
                                        onPressed: () {
                                          _queueSearchController.clear();
                                          setState(() {});
                                        },
                                        icon: const Icon(
                                          Icons.close_rounded,
                                          size: 18,
                                        ),
                                      )
                                    else
                                      const SizedBox(width: 8),
                                  ],
                                );
                              },
                            ),
                          ),
                        ),
                      ],
                      if (compactQueue && widget.onClose != null) ...[
                        const SizedBox(width: 8),
                        IconButton(
                          key: const ValueKey('close-queue-panel'),
                          tooltip: ref.tr('close'),
                          visualDensity: VisualDensity.compact,
                          onPressed: widget.onClose,
                          icon: const Icon(Icons.close_rounded, size: 20),
                        ),
                      ],
                      if (widget.onClose != null && !compactQueue) ...[
                        const Spacer(),
                        IconButton(
                          key: const ValueKey('close-queue-panel'),
                          tooltip: ref.tr('close'),
                          visualDensity: VisualDensity.compact,
                          onPressed: widget.onClose,
                          icon: const Icon(Icons.close_rounded, size: 20),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
            Expanded(
              child: showLyrics
                  ? (q.currentId != null && lib.byId(q.currentId!) != null
                        ? LyricsPanel(
                            key: ValueKey('lyrics-${q.currentId}'),
                            media: lib.byId(q.currentId!)!,
                            engine: engine,
                            viewMode: ref.watch(playerViewModeProvider),
                            onEditingChanged: (editing) {
                              setState(() {
                                _editingLyricsMediaId = editing
                                    ? q.currentId
                                    : null;
                              });
                            },
                            onLyricsUnavailable: () {
                              if (lyricsPreference ==
                                      QueueLyricsPreference.automatic &&
                                  ref.read(queueProvider).currentId ==
                                      currentMedia.id) {
                                ref.read(lyricsPanelProvider.notifier).state =
                                    false;
                                _lyricsViewedFromMediaId = null;
                                return;
                              }
                              // Keep an explicit empty-lyrics view available
                              // for the current item. If playback advances
                              // while lyrics are open, return to the queue
                              // when the new item has no lyrics configured.
                              if (_lyricsViewedFromMediaId != null &&
                                  _lyricsViewedFromMediaId != currentMedia.id) {
                                ref.read(lyricsPanelProvider.notifier).state =
                                    false;
                                _lyricsViewedFromMediaId = null;
                              }
                            },
                          )
                        : Center(
                            child: Text(
                              ref.tr('nothing_playing'),
                              style: TextStyle(color: themeTextSub(context)),
                            ),
                          ))
                  : q.queue.isEmpty
                  ? Center(
                      child: Text(
                        ref.tr('queue_empty'),
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: themeTextSub(context),
                          fontSize: 13,
                          height: 1.6,
                        ),
                      ),
                    )
                  : ReorderableListView.builder(
                      key: const ValueKey('queue-list'),
                      scrollController: _scrollController,
                      itemExtent: _queueRowExtent,
                      buildDefaultDragHandles: false,
                      padding: EdgeInsets.fromLTRB(
                        10,
                        4,
                        10,
                        compactQueue
                            ? (MediaQuery.sizeOf(context).height - 150).clamp(
                                12.0,
                                double.infinity,
                              )
                            : 12,
                      ),
                      itemCount: displayIndices.length,
                      // ignore: deprecated_member_use
                      onReorder: (oldIndex, newIndex) {
                        if (newIndex > oldIndex) newIndex -= 1;
                        final fromQueueIndex = displayIndices[oldIndex];
                        final toQueueIndex = displayIndices[newIndex];
                        ref
                            .read(queueProvider.notifier)
                            .move(fromQueueIndex, toQueueIndex);
                      },
                      itemBuilder: (c, i) {
                        final queueIndex = displayIndices[i];
                        final id = q.queue[queueIndex];
                        final duplicateOrdinal =
                            occurrenceByQueueIndex[queueIndex]!;
                        final m = lib.byId(id);
                        final cur = queueIndex == q.index && q.hasCurrent;
                        final knownDur =
                            cur && engine.snapshot.duration > Duration.zero
                            ? engine.snapshot.duration
                            : (m?.durationMs != null
                                  ? Duration(milliseconds: m!.durationMs!)
                                  : null);
                        final isDark =
                            Theme.of(context).brightness == Brightness.dark;
                        final textPrimary = themeTextPrimary(context);
                        final textSub = themeTextSub(context);
                        final thumbnail = Container(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(6),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.3),
                                blurRadius: 4,
                                offset: const Offset(0, 1),
                              ),
                            ],
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: ThumbImage(
                            seed: id,
                            mediaId: m?.id,
                            localPath: m?.localPath,
                            imageContext: MediaImageContext.home,
                            size: 40,
                            radius: 6,
                          ),
                        );
                        final thumbnailFeedback = Material(
                          color: themeCard(context),
                          borderRadius: BorderRadius.circular(8),
                          elevation: 8,
                          child: Padding(
                            padding: const EdgeInsets.all(7),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                SizedBox(
                                  width: 40,
                                  height: 40,
                                  child: thumbnail,
                                ),
                                if (m != null) ...[
                                  const SizedBox(width: 8),
                                  ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      maxWidth: 220,
                                    ),
                                    child: Text(
                                      displayTitle(m.title),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        );
                        final isTouchPlatform =
                            defaultTargetPlatform == TargetPlatform.android ||
                            defaultTargetPlatform == TargetPlatform.iOS;
                        final draggableThumbnail = m == null
                            ? thumbnail
                            : isTouchPlatform
                            ? LongPressDraggable<List<String>>(
                                key: ValueKey(
                                  'queue-thumbnail-drag-$queueIndex',
                                ),
                                data: [m.id],
                                feedback: thumbnailFeedback,
                                childWhenDragging: Opacity(
                                  opacity: 0.35,
                                  child: thumbnail,
                                ),
                                child: thumbnail,
                              )
                            : Draggable<List<String>>(
                                key: ValueKey(
                                  'queue-thumbnail-drag-$queueIndex',
                                ),
                                data: [m.id],
                                feedback: thumbnailFeedback,
                                childWhenDragging: Opacity(
                                  opacity: 0.35,
                                  child: thumbnail,
                                ),
                                child: thumbnail,
                              );
                        return Dismissible(
                          key: ValueKey('queue-dismiss-$id-$duplicateOrdinal'),
                          direction: m == null
                              ? DismissDirection.endToStart
                              : DismissDirection.horizontal,
                          confirmDismiss: (direction) async {
                            if (direction == DismissDirection.startToEnd) {
                              _addQueueItemToTemporarySpace(
                                context,
                                ref,
                                m!.id,
                              );
                              return false;
                            }
                            return true;
                          },
                          onDismissed: (_) => _removeQueueItem(queueIndex),
                          background: _queueSwipeBackground(
                            icon: const Icon(
                              Icons.space_dashboard_outlined,
                              size: 24,
                              color: Colors.white,
                            ),
                            label: ref.tr('temporary_space'),
                            alignment: Alignment.centerLeft,
                            color: themeAccent(context),
                          ),
                          secondaryBackground: _queueSwipeBackground(
                            icon: const AppSvgIcon(
                              'delete',
                              size: 24,
                              color: Colors.white,
                            ),
                            label: ref.tr('remove_from_queue'),
                            alignment: Alignment.centerRight,
                            color: Colors.red,
                          ),
                          child: Container(
                            margin: const EdgeInsets.only(bottom: 3),
                            decoration: BoxDecoration(
                              color: cur
                                  ? (isDark
                                        ? themeAccent(
                                            context,
                                          ).withValues(alpha: 0.18)
                                        : themeAccent(
                                            context,
                                          ).withValues(alpha: 0.10))
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: cur
                                    ? (isDark
                                          ? themeAccent(
                                              context,
                                            ).withValues(alpha: 0.4)
                                          : themeAccent(
                                              context,
                                            ).withValues(alpha: 0.25))
                                    : Colors.transparent,
                              ),
                            ),
                            child: InkWell(
                              borderRadius: BorderRadius.circular(10),
                              hoverColor: isDark
                                  ? Colors.white.withValues(alpha: 0.05)
                                  : Colors.black.withValues(alpha: 0.04),
                              onTap: () {
                                showPlayerView(ref);
                                ref
                                    .read(queueProvider.notifier)
                                    .jumpTo(queueIndex);
                                ref
                                    .read(playbackControllerProvider)
                                    .openCurrent();
                              },
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 7,
                                ),
                                child: Row(
                                  children: [
                                    SizedBox(
                                      width: queueIndexWidth,
                                      child: cur
                                          ? Icon(
                                              Icons.equalizer_rounded,
                                              size: 16,
                                              color: isDark
                                                  ? themeAccentHighlight(
                                                      context,
                                                    )
                                                  : themeAccent(context),
                                            )
                                          : Text(
                                              '${queueIndex + 1}',
                                              textAlign: TextAlign.center,
                                              maxLines: 1,
                                              softWrap: false,
                                              style: TextStyle(
                                                fontSize: 12.5,
                                                fontWeight: FontWeight.w500,
                                                color: textSub,
                                              ),
                                            ),
                                    ),
                                    const SizedBox(width: 8),
                                    draggableThumbnail,
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: TrackContextMenuRegion(
                                        ref: ref,
                                        media: m,
                                        queueIndex: queueIndex,
                                        queueLength: q.queue.length,
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              m == null
                                                  ? ref.tr('unknown_video')
                                                  : displayTitle(m.title),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 13.5,
                                                fontWeight: cur
                                                    ? FontWeight.w600
                                                    : FontWeight.w400,
                                                color: cur
                                                    ? (isDark
                                                          ? Colors.white
                                                          : themeAccent(
                                                              context,
                                                            ))
                                                    : textPrimary,
                                              ),
                                            ),
                                            m?.artist?.trim().isNotEmpty == true
                                                ? Text(
                                                    formatCreatorNames(
                                                      m!.artist,
                                                    ),
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      fontSize: 11.5,
                                                      color: textSub,
                                                    ),
                                                  )
                                                : knownDur != null
                                                ? Text(
                                                    fmtDuration(knownDur),
                                                    style: TextStyle(
                                                      fontSize: 11.5,
                                                      color: textSub,
                                                    ),
                                                  )
                                                : (m == null
                                                      ? Text(
                                                          '—',
                                                          style: TextStyle(
                                                            fontSize: 11.5,
                                                            color: textSub,
                                                          ),
                                                        )
                                                      : DurationText(
                                                          mediaId: m.id,
                                                          localPath:
                                                              m.localPath,
                                                          style: TextStyle(
                                                            fontSize: 11.5,
                                                            color: textSub,
                                                          ),
                                                        )),
                                          ],
                                        ),
                                      ),
                                    ),
                                    IconButton(
                                      icon: const Icon(
                                        Icons.close_rounded,
                                        size: 16,
                                      ),
                                      color: textSub,
                                      splashRadius: 14,
                                      visualDensity: VisualDensity.compact,
                                      tooltip: ref.tr('remove_from_queue'),
                                      onPressed: () =>
                                          _removeQueueItem(queueIndex),
                                    ),
                                    const SizedBox(width: 2),
                                    _queueReorderHandle(
                                      index: i,
                                      compact:
                                          compactQueue ||
                                          defaultTargetPlatform ==
                                              TargetPlatform.android ||
                                          defaultTargetPlatform ==
                                              TargetPlatform.iOS,
                                      touchPlatform:
                                          defaultTargetPlatform ==
                                              TargetPlatform.android ||
                                          defaultTargetPlatform ==
                                              TargetPlatform.iOS,
                                      color: textSub,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
