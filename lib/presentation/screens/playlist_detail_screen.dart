import 'dart:io';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import '../../app_state.dart';
import '../../domain/creator_names.dart';
import '../../domain/models.dart';
import '../../library/media_order.dart';
import '../../playback/playback_controller.dart';
import '../i18n.dart';
import '../layout_metrics.dart';
import '../selection_range.dart';
import '../theme.dart';
import '../widgets/duration_text.dart';
import '../widgets/app_svg_icon.dart';
import '../widgets/frosted_panel.dart';
import '../widgets/thumb_image.dart';
import '../widgets/track_actions.dart';
import '../widgets/unsaved_changes_guard.dart';

List<int> _playlistSourceIndices(List<String> visible, List<String> original) {
  final occurrences = <String, int>{};
  return [
    for (final id in visible)
      () {
        final occurrence = occurrences[id] ?? 0;
        occurrences[id] = occurrence + 1;
        var remaining = occurrence;
        for (var index = 0; index < original.length; index++) {
          if (original[index] != id) continue;
          if (remaining == 0) return index;
          remaining--;
        }
        return -1;
      }(),
  ];
}

/// Playlist detail (center-pane body; the shell owns nav/transport chrome).
class PlaylistDetailScreen extends ConsumerStatefulWidget {
  final String playlistId;
  final VoidCallback? onBack;
  const PlaylistDetailScreen({
    super.key,
    required this.playlistId,
    this.onBack,
  });

  @override
  ConsumerState<PlaylistDetailScreen> createState() =>
      _PlaylistDetailScreenState();
}

class _PlaylistDetailScreenState extends ConsumerState<PlaylistDetailScreen> {
  static const double _desktopContentMaxWidth = 1440;
  bool _selectionMode = false;
  final Set<String> _selectedEntryKeys = <String>{};
  String? _hoveredDragEntryKey;
  String? _selectionAnchor;
  List<String> _selectionOrder = const [];

  void _toggleSelected(String entryKey) {
    setState(() {
      _selectionMode = true;
      _selectionAnchor = toggleSelectionInRange(
        selected: _selectedEntryKeys,
        order: _selectionOrder,
        id: entryKey,
        anchor: _selectionAnchor,
        shift: isShiftSelectionPressed,
      );
    });
  }

  void _selectAllVisibleEntries(bool available) {
    if (!available || _selectionOrder.isEmpty) return;
    setState(() {
      _selectionMode = true;
      _selectedEntryKeys.addAll(_selectionOrder);
      _selectionAnchor = _selectionOrder.first;
    });
  }

  void _clearSelection() {
    if (!_selectionMode) return;
    setState(() {
      _selectionMode = false;
      _selectedEntryKeys.clear();
      _selectionAnchor = null;
    });
  }

  Future<void> _removeSelectedFromPlaylist(BuildContext context) async {
    final indices =
        _selectedEntryKeys.map(int.tryParse).whereType<int>().toList()
          ..sort((a, b) => b.compareTo(a));
    if (indices.isEmpty) return;
    await ref
        .read(libraryProvider.notifier)
        .removePlaylistEntriesAt(widget.playlistId, indices);
    if (!context.mounted) return;
    setState(() {
      _selectedEntryKeys.clear();
      _selectionAnchor = null;
      _selectionMode = false;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ref
              .tr('playlist_items_removed')
              .replaceAll('{count}', '${indices.length}'),
        ),
      ),
    );
  }

  String _sortLabel(PlaylistContentSort sort) => ref.tr(switch (sort) {
    PlaylistContentSort.playlistOrder => 'playlist_order',
    PlaylistContentSort.recentlyPlayed => 'recently_played_order',
    PlaylistContentSort.newestFirst => 'newest_first',
    PlaylistContentSort.oldestFirst => 'oldest_first',
    PlaylistContentSort.name => 'name_order',
    PlaylistContentSort.creator => 'creator_order',
  });

  Widget _sortSelector({
    required bool isDark,
    required PlaylistContentSort sort,
  }) {
    final quietFill = isDark
        ? Colors.white.withValues(alpha: 0.055)
        : Colors.black.withValues(alpha: 0.035);
    const options = PlaylistContentSort.values;
    return PopupMenuButton<PlaylistContentSort>(
      key: const ValueKey('playlist-sort-selector'),
      tooltip: ref.tr('sort'),
      initialValue: sort,
      onSelected: (value) =>
          ref.read(playlistContentSortProvider.notifier).state = value,
      itemBuilder: (_) => [
        for (final value in options)
          PopupMenuItem(
            value: value,
            child: Row(
              children: [
                SizedBox(
                  width: 24,
                  child: value == sort
                      ? const Icon(Icons.check_rounded, size: 18)
                      : null,
                ),
                const SizedBox(width: 6),
                Text(_sortLabel(value)),
              ],
            ),
          ),
      ],
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        decoration: BoxDecoration(
          color: quietFill,
          borderRadius: BorderRadius.circular(13),
          border: Border.all(
            color: themeBorder(context).withValues(alpha: 0.55),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.sort_rounded, size: 18),
            const SizedBox(width: 7),
            Text(
              _sortLabel(sort),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
            const SizedBox(width: 6),
            const Icon(Icons.expand_more_rounded, size: 18),
          ],
        ),
      ),
    );
  }

  Widget _selectionButton() => TextButton.icon(
    onPressed: () => setState(() => _selectionMode = true),
    icon: const Icon(Icons.checklist_rounded),
    label: Text(ref.tr('select_tracks')),
  );

  Widget _contentFrame({required Widget child}) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: _desktopContentMaxWidth),
      child: child,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final lib = ref.watch(libraryProvider);
    final currentId = ref.watch(queueProvider.select((q) => q.currentId));
    final sort = ref.watch(playlistContentSortProvider);
    final pl = lib.playlistById(widget.playlistId);
    if (pl == null) {
      return Center(
        child: Text(
          ref.tr('playlist_not_found'),
          style: TextStyle(color: kTextSub),
        ),
      );
    }
    final first = pl.mediaIds.isEmpty ? null : lib.byId(pl.mediaIds.first);
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final screenWidth = MediaQuery.sizeOf(context).width;
    final horizontalInset = LayoutMetrics.horizontalInset(context);
    // Keep short playlist names from making the header feel artwork-heavy on
    // desktop, while preserving a generous cover size on compact screens.
    final artworkSize = (screenWidth * (screenWidth < 600 ? 0.34 : 0.16))
        .clamp(
          screenWidth < 600 ? 108.0 : 184.0,
          screenWidth < 600 ? 152.0 : 220.0,
        )
        .toDouble();
    final artworkGap = screenWidth < 600 ? 14.0 : 20.0;

    // The shared top-bar search filters the current playlist while its detail
    // page is open, so there is only one search field in the app.
    final query = ref.watch(searchQueryProvider).trim().toLowerCase();
    final filteredMediaIds =
        (query.isEmpty
                ? pl.mediaIds
                : pl.mediaIds.where((id) {
                    final m = lib.byId(id);
                    if (m == null) return false;
                    final titleMatch = m.title.toLowerCase().contains(query);
                    final artistMatch = (m.artist ?? '')
                        .trim()
                        .toLowerCase()
                        .contains(query);
                    return titleMatch || artistMatch;
                  }).toList())
            .toList();
    switch (sort) {
      case PlaylistContentSort.playlistOrder:
        break;
      case PlaylistContentSort.recentlyPlayed:
        filteredMediaIds.sort((a, b) {
          final aMedia = lib.byId(a);
          final bMedia = lib.byId(b);
          if (aMedia == null) return bMedia == null ? 0 : 1;
          if (bMedia == null) return -1;
          return compareRecentlyPlayed(aMedia, bMedia);
        });
      case PlaylistContentSort.newestFirst:
        filteredMediaIds.sort((a, b) {
          final aMedia = lib.byId(a);
          final bMedia = lib.byId(b);
          if (aMedia == null) return bMedia == null ? 0 : 1;
          if (bMedia == null) return -1;
          return bMedia.createdAt.compareTo(aMedia.createdAt);
        });
      case PlaylistContentSort.oldestFirst:
        filteredMediaIds.sort((a, b) {
          final aMedia = lib.byId(a);
          final bMedia = lib.byId(b);
          if (aMedia == null) return bMedia == null ? 0 : 1;
          if (bMedia == null) return -1;
          return aMedia.createdAt.compareTo(bMedia.createdAt);
        });
      case PlaylistContentSort.name:
        filteredMediaIds.sort((a, b) {
          final aTitle = lib.byId(a)?.title ?? '';
          final bTitle = lib.byId(b)?.title ?? '';
          return aTitle.toLowerCase().compareTo(bTitle.toLowerCase());
        });
      case PlaylistContentSort.creator:
        filteredMediaIds.sort((a, b) {
          final aMedia = lib.byId(a);
          final bMedia = lib.byId(b);
          final aCreator = aMedia?.artist?.trim() ?? '';
          final bCreator = bMedia?.artist?.trim() ?? '';
          if (aCreator.isEmpty != bCreator.isEmpty) {
            return aCreator.isEmpty ? 1 : -1;
          }
          final creatorOrder = aCreator.toLowerCase().compareTo(
            bCreator.toLowerCase(),
          );
          if (creatorOrder != 0) return creatorOrder;
          return (aMedia?.title ?? '').toLowerCase().compareTo(
            (bMedia?.title ?? '').toLowerCase(),
          );
        });
    }
    final sourceIndices = _playlistSourceIndices(filteredMediaIds, pl.mediaIds);
    _selectionOrder = sourceIndices.map((index) => '$index').toList();

    return SelectionShortcutRegion(
      onSelectAll: () => _selectAllVisibleEntries(!pl.isSmart),
      onClear: _clearSelection,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Stack(
            children: [
              if (first?.localPath != null)
                Positioned.fill(
                  child: ClipRect(
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        ImageFiltered(
                          imageFilter: ImageFilter.blur(sigmaX: 36, sigmaY: 36),
                          child: ThumbImage(
                            seed: pl.id,
                            mediaId: first!.id,
                            localPath: first.localPath,
                            imageContext: MediaImageContext.playlist,
                            playlistId: pl.id,
                            playlistCover: true,
                            size: artworkSize,
                            expand: true,
                          ),
                        ),
                        DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [
                                theme.scaffoldBackgroundColor.withValues(
                                  alpha: isDark ? 0.42 : 0.5,
                                ),
                                theme.scaffoldBackgroundColor.withValues(
                                  alpha: isDark ? 0.68 : 0.76,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              _contentFrame(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    horizontalInset,
                    16,
                    horizontalInset,
                    16,
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      // Back button if applicable
                      if (widget.onBack != null) ...[
                        IconButton(
                          tooltip: ref.tr('back'),
                          icon: const Icon(Icons.arrow_back),
                          onPressed: widget.onBack,
                        ),
                        const SizedBox(width: 12),
                      ],
                      // Large Playlist Artwork
                      Container(
                        width: artworkSize,
                        height: artworkSize,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(16),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.45),
                              blurRadius: 20,
                              offset: const Offset(0, 8),
                            ),
                          ],
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: first?.localPath == null
                            ? Container(
                                decoration: BoxDecoration(
                                  gradient: thumbGradient(pl.id),
                                ),
                                child: const Icon(
                                  Icons.playlist_play_rounded,
                                  size: 64,
                                  color: Colors.white70,
                                ),
                              )
                            : ThumbImage(
                                seed: pl.id,
                                mediaId: first?.id,
                                localPath: first?.localPath,
                                imageContext: MediaImageContext.playlist,
                                playlistId: pl.id,
                                playlistCover: true,
                                size: artworkSize,
                                radius: 16,
                                expand: true,
                              ),
                      ),
                      SizedBox(width: artworkGap),
                      // Title, meta info & action buttons layout
                      Flexible(
                        fit: FlexFit.loose,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 560),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: isDark
                                      ? Colors.white10
                                      : Colors.black12,
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  ref.tr('playlists'),
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    letterSpacing: 0.5,
                                    color: isDark ? kTextSub : Colors.black54,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                displayTitle(pl.name),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 28,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: -0.5,
                                  color: isDark ? Colors.white : Colors.black,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                ref.tracksCount(pl.mediaIds.length),
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w500,
                                  color: isDark ? kTextSub : Colors.black54,
                                ),
                              ),
                              const SizedBox(height: 14),
                              // Circular action trio: [Edit] [Play] [More]
                              LayoutBuilder(
                                builder: (context, constraints) {
                                  final tight = constraints.maxWidth < 210;
                                  return Wrap(
                                    spacing: tight ? 4 : 14,
                                    runSpacing: 8,
                                    crossAxisAlignment:
                                        WrapCrossAlignment.center,
                                    children: [
                                      // 1. Edit playlist button (dark circular icon button)
                                      _actionCircle(
                                        context: context,
                                        tooltip: ref.tr('edit_playlist'),
                                        icon: Icons.edit_rounded,
                                        iconSize: 20,
                                        buttonSize: tight ? 40 : 44,
                                        isDark: isDark,
                                        onTap: () =>
                                            _showRenameDialog(context, pl),
                                      ),
                                      // 2. Center Large White Play Button
                                      Material(
                                        color: pl.mediaIds.isEmpty
                                            ? (isDark
                                                  ? Colors.white24
                                                  : Colors.black12)
                                            : Colors.white,
                                        shape: const CircleBorder(),
                                        elevation: pl.mediaIds.isEmpty ? 0 : 3,
                                        clipBehavior: Clip.antiAlias,
                                        child: InkWell(
                                          onTap: pl.mediaIds.isEmpty
                                              ? null
                                              : () {
                                                  showPlayerView(ref);
                                                  ref
                                                      .read(
                                                        playbackControllerProvider,
                                                      )
                                                      .startPlaylist(
                                                        pl.id,
                                                        shuffle: false,
                                                      );
                                                },
                                          child: Container(
                                            width: tight ? 44 : 52,
                                            height: tight ? 44 : 52,
                                            alignment: Alignment.center,
                                            child: Icon(
                                              Icons.play_arrow_rounded,
                                              size: tight ? 30 : 34,
                                              color: pl.mediaIds.isEmpty
                                                  ? Colors.white38
                                                  : Colors.black,
                                            ),
                                          ),
                                        ),
                                      ),
                                      // 3. More options (PopupMenuButton formatted as dark circular button)
                                      _moreMenuButton(
                                        context,
                                        pl,
                                        isDark,
                                        buttonSize: tight ? 40 : 44,
                                      ),
                                    ],
                                  );
                                },
                              ),
                            ],
                          ),
                        ),
                      ),
                      if (screenWidth >= 1200) ...[
                        const SizedBox(width: 28),
                        IntrinsicWidth(
                          child: FrostedPanel(
                            borderRadius: BorderRadius.circular(16),
                            padding: const EdgeInsets.all(9),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _sortSelector(isDark: isDark, sort: sort),
                                const SizedBox(width: 4),
                                _selectionMode
                                    ? Text(
                                        ref
                                            .tr('selected_count')
                                            .replaceAll(
                                              '{count}',
                                              '${_selectedEntryKeys.length}',
                                            ),
                                      )
                                    : pl.isSmart
                                    ? const SizedBox.shrink()
                                    : _selectionButton(),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),

          if (screenWidth < 1200 || _selectionMode)
            _contentFrame(
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  horizontalInset,
                  2,
                  horizontalInset,
                  2,
                ),
                child: _selectionMode
                    ? Wrap(
                        alignment: WrapAlignment.end,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 8,
                        runSpacing: 4,
                        children: [
                          if (screenWidth < 1200)
                            _sortSelector(isDark: isDark, sort: sort),
                          Tooltip(
                            message:
                                '${ref.tr('selection_shortcuts')} · ${ref.tr('selection_all_shortcut')}',
                            child: TextButton(
                              onPressed: () => setState(() {
                                _selectionMode = false;
                                _selectedEntryKeys.clear();
                                _selectionAnchor = null;
                              }),
                              child: Text(ref.tr('clear_selection')),
                            ),
                          ),
                          if (_selectedEntryKeys.isNotEmpty)
                            FilledButton.tonalIcon(
                              onPressed: () =>
                                  _removeSelectedFromPlaylist(context),
                              icon: const Icon(Icons.playlist_remove_rounded),
                              label: Text(ref.tr('remove_from_playlist')),
                            ),
                        ],
                      )
                    : Row(
                        children: [
                          Expanded(
                            child: _sortSelector(isDark: isDark, sort: sort),
                          ),
                          const SizedBox(width: 4),
                          if (!pl.isSmart) _selectionButton(),
                        ],
                      ),
              ),
            ),
          if (screenWidth < 1200 || _selectionMode)
            _contentFrame(
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: horizontalInset),
                child: Divider(
                  height: 1,
                  color: theme.dividerColor.withValues(alpha: 0.55),
                ),
              ),
            ),

          Expanded(
            child: pl.mediaIds.isEmpty
                ? Center(
                    child: Text(
                      ref.tr('playlist_empty_detail'),
                      textAlign: TextAlign.center,
                      style: TextStyle(color: kTextSub, height: 1.6),
                    ),
                  )
                : filteredMediaIds.isEmpty
                ? Center(
                    child: Text(
                      ref
                          .tr('no_playlist_matches')
                          .replaceAll(
                            '{query}',
                            ref.read(searchQueryProvider).trim(),
                          ),
                      style: const TextStyle(color: kTextSub),
                    ),
                  )
                : ReorderableListView(
                    buildDefaultDragHandles: false,
                    // ignore: deprecated_member_use
                    onReorder: (from, to) {
                      if (sort != PlaylistContentSort.playlistOrder ||
                          query.isNotEmpty) {
                        return;
                      }
                      if (to > from) to--;
                      ref
                          .read(libraryProvider.notifier)
                          .reorderPlaylist(pl.id, from, to);
                    },
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                    children: [
                      for (int i = 0; i < filteredMediaIds.length; i++) ...[
                        () {
                          final m = lib.byId(filteredMediaIds[i]);
                          if (m == null) {
                            return SizedBox.shrink(
                              key: ValueKey(
                                'playlist-row-missing-${filteredMediaIds[i]}-$i',
                              ),
                            );
                          }
                          final occurrence =
                              filteredMediaIds
                                  .take(i + 1)
                                  .where((id) => id == m.id)
                                  .length -
                              1;
                          final originalIndex = sourceIndices[i];
                          final selectionKey = '$originalIndex';
                          final pointerHovering =
                              _hoveredDragEntryKey == selectionKey;
                          final isDesktop = switch (defaultTargetPlatform) {
                            TargetPlatform.macOS ||
                            TargetPlatform.windows ||
                            TargetPlatform.linux => true,
                            _ => false,
                          };
                          final playlistThumbnail = ThumbImage(
                            seed: m.id,
                            mediaId: m.id,
                            localPath: m.localPath,
                            imageContext: MediaImageContext.playlist,
                            playlistId: pl.id,
                            size: 48,
                          );
                          final dragFeedback = Material(
                            color: themeCard(context),
                            borderRadius: BorderRadius.circular(10),
                            elevation: 8,
                            child: Padding(
                              padding: const EdgeInsets.all(8),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  SizedBox(
                                    width: 40,
                                    height: 40,
                                    child: ThumbImage(
                                      seed: m.id,
                                      mediaId: m.id,
                                      localPath: m.localPath,
                                      imageContext: MediaImageContext.playlist,
                                      playlistId: pl.id,
                                      size: 40,
                                    ),
                                  ),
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
                              ),
                            ),
                          );
                          final draggableThumbnail =
                              isDesktop || pointerHovering
                              ? Draggable<List<String>>(
                                  data: [m.id],
                                  feedback: dragFeedback,
                                  child: playlistThumbnail,
                                )
                              : LongPressDraggable<List<String>>(
                                  data: [m.id],
                                  feedback: dragFeedback,
                                  child: playlistThumbnail,
                                );
                          void playFromHere() {
                            showPlayerView(ref);
                            ref
                                .read(queueProvider.notifier)
                                .start(
                                  pl.mediaIds,
                                  playlistId: pl.id,
                                  shuffle: false,
                                );
                            ref
                                .read(queueProvider.notifier)
                                .jumpTo(originalIndex);
                            ref.read(playbackControllerProvider).openCurrent();
                          }

                          final row = Dismissible(
                            key: ValueKey('${m.id}:$occurrence'),
                            direction: pl.isSmart || _selectionMode
                                ? DismissDirection.none
                                : DismissDirection.endToStart,
                            confirmDismiss: (_) async {
                              return await showDialog<bool>(
                                    context: context,
                                    builder: (dialogContext) => AlertDialog(
                                      title: Text(
                                        ref.tr('remove_from_playlist'),
                                      ),
                                      content: Text(
                                        ref
                                            .tr('remove_from_playlist_confirm')
                                            .replaceAll(
                                              '{title}',
                                              displayTitle(m.title),
                                            ),
                                      ),
                                      actions: [
                                        TextButton(
                                          onPressed: () => Navigator.pop(
                                            dialogContext,
                                            false,
                                          ),
                                          child: Text(ref.tr('cancel')),
                                        ),
                                        FilledButton(
                                          onPressed: () => Navigator.pop(
                                            dialogContext,
                                            true,
                                          ),
                                          child: Text(ref.tr('delete')),
                                        ),
                                      ],
                                    ),
                                  ) ??
                                  false;
                            },
                            background: Container(
                              color: Colors.red,
                              alignment: Alignment.centerRight,
                              padding: const EdgeInsets.only(right: 16),
                              child: const Icon(
                                Icons.delete,
                                color: Colors.white,
                              ),
                            ),
                            onDismissed: (_) => ref
                                .read(libraryProvider.notifier)
                                .removePlaylistEntryAt(pl.id, originalIndex),
                            child: TrackContextMenuRegion(
                              ref: ref,
                              media: m,
                              playlistId: pl.id,
                              playlistEntryIndex: originalIndex,
                              longPressEnabled: false,
                              child: Container(
                                decoration: BoxDecoration(
                                  color: m.id == currentId
                                      ? (isDark
                                            ? themeCard(context)
                                            : const Color(0xFFF1F1F1))
                                      : Colors.transparent,
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                clipBehavior: Clip.antiAlias,
                                child: Material(
                                  color: Colors.transparent,
                                  child: ListTile(
                                    minLeadingWidth: 0,
                                    horizontalTitleGap: 10,
                                    leading: SizedBox(
                                      width: _selectionMode ? 126 : 78,
                                      child: Row(
                                        children: [
                                          if (_selectionMode)
                                            Checkbox(
                                              value: _selectedEntryKeys
                                                  .contains(selectionKey),
                                              onChanged: (_) =>
                                                  _toggleSelected(selectionKey),
                                            ),
                                          SizedBox(
                                            width: 22,
                                            child: Center(
                                              child: m.id == currentId
                                                  ? Icon(
                                                      Icons.equalizer_rounded,
                                                      size: 16,
                                                      color: themeTextSub(
                                                        context,
                                                      ),
                                                    )
                                                  : Text(
                                                      '${i + 1}'.padLeft(
                                                        2,
                                                        '0',
                                                      ),
                                                      style: TextStyle(
                                                        fontSize: 11,
                                                        color: themeTextSub(
                                                          context,
                                                        ),
                                                      ),
                                                    ),
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                          draggableThumbnail,
                                        ],
                                      ),
                                    ),
                                    title: TrackContextMenuRegion(
                                      ref: ref,
                                      media: m,
                                      playlistId: pl.id,
                                      playlistEntryIndex: originalIndex,
                                      child: Text(
                                        displayTitle(m.title),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                    subtitle: TrackContextMenuRegion(
                                      ref: ref,
                                      media: m,
                                      playlistId: pl.id,
                                      playlistEntryIndex: originalIndex,
                                      child: m.artist?.trim().isNotEmpty == true
                                          ? Text(
                                              formatCreatorNames(m.artist),
                                              style: TextStyle(
                                                fontSize: 12,
                                                color: themeTextSub(context),
                                              ),
                                            )
                                          : DurationText(
                                              mediaId: m.id,
                                              localPath: m.localPath,
                                              durationMs: m.durationMs,
                                            ),
                                    ),
                                    trailing: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        if (!_selectionMode)
                                          PopupMenuButton<String>(
                                            tooltip: ref.tr('menu'),
                                            icon: const AppSvgIcon(
                                              'more_horizontal',
                                            ),
                                            onSelected: (action) =>
                                                runTrackAction(
                                                  context,
                                                  ref,
                                                  m,
                                                  action,
                                                  playlistId: pl.id,
                                                ),
                                            itemBuilder: (_) =>
                                                trackActionItems(
                                                  ref,
                                                  m,
                                                  playlistId: pl.id,
                                                ),
                                          ),
                                        if (!pl.isSmart &&
                                            sort ==
                                                PlaylistContentSort
                                                    .playlistOrder &&
                                            query.isEmpty &&
                                            !_selectionMode)
                                          const SizedBox(width: 12),
                                        if (sort ==
                                                PlaylistContentSort
                                                    .playlistOrder &&
                                            query.isEmpty &&
                                            !_selectionMode)
                                          Tooltip(
                                            message: ref.tr('drag_to_reorder'),
                                            child:
                                                !isDesktop && !pointerHovering
                                                ? ReorderableDelayedDragStartListener(
                                                    index: i,
                                                    child: const SizedBox(
                                                      width: 48,
                                                      height: 48,
                                                      child: Center(
                                                        child: AppSvgIcon(
                                                          'playlist_reorder',
                                                          size: 12,
                                                        ),
                                                      ),
                                                    ),
                                                  )
                                                : ReorderableDragStartListener(
                                                    index: i,
                                                    child: const SizedBox(
                                                      width: 48,
                                                      height: 48,
                                                      child: Center(
                                                        child: AppSvgIcon(
                                                          'playlist_reorder',
                                                          size: 12,
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                          ),
                                      ],
                                    ),
                                    onTap:
                                        _selectionMode ||
                                            isShiftSelectionPressed
                                        ? () => _toggleSelected(selectionKey)
                                        : playFromHere,
                                  ),
                                ),
                              ),
                            ),
                          );
                          final centeredRow = Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(
                                maxWidth: _desktopContentMaxWidth,
                              ),
                              child: row,
                            ),
                          );
                          return MouseRegion(
                            key: ValueKey('playlist-row-${m.id}-$occurrence'),
                            onEnter: (_) {
                              if (_hoveredDragEntryKey != selectionKey) {
                                setState(
                                  () => _hoveredDragEntryKey = selectionKey,
                                );
                              }
                            },
                            onExit: (_) {
                              if (_hoveredDragEntryKey == selectionKey) {
                                setState(() => _hoveredDragEntryKey = null);
                              }
                            },
                            child: KeyedSubtree(
                              key: ValueKey('playlist-row-${m.id}-$occurrence'),
                              child: centeredRow,
                            ),
                          );
                        }(),
                      ],
                      // When playlist has few items, offer quick additions from remaining library
                      if (!pl.isSmart &&
                          lib.savedMedia.length > pl.mediaIds.length) ...[
                        const SizedBox(
                          key: ValueKey('playlist-add-gap'),
                          height: 24,
                        ),
                        KeyedSubtree(
                          key: const ValueKey('playlist-add-heading'),
                          child: Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(
                                maxWidth: _desktopContentMaxWidth,
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 8,
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      Icons.add_circle_outline_rounded,
                                      size: 18,
                                      color: themeTextSub(context),
                                    ),
                                    const SizedBox(width: 8),
                                    Text(
                                      ref.tr('add_from_library'),
                                      style: TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w700,
                                        color: isDark
                                            ? Colors.white
                                            : Colors.black87,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                        for (final cand in lib.savedMedia.take(5))
                          KeyedSubtree(
                            key: ValueKey('playlist-add-${cand.id}'),
                            child: Center(
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(
                                  maxWidth: _desktopContentMaxWidth,
                                ),
                                child: Container(
                                  margin: const EdgeInsets.symmetric(
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    borderRadius: BorderRadius.circular(10),
                                    color: isDark
                                        ? Colors.white.withValues(alpha: 0.03)
                                        : Colors.black.withValues(alpha: 0.02),
                                  ),
                                  child: Material(
                                    color: Colors.transparent,
                                    child: ListTile(
                                      dense: true,
                                      leading: ThumbImage(
                                        seed: cand.id,
                                        mediaId: cand.id,
                                        localPath: cand.localPath,
                                        imageContext:
                                            MediaImageContext.playlist,
                                        playlistId: pl.id,
                                        size: 40,
                                      ),
                                      title: Text(
                                        displayTitle(cand.title),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                      subtitle:
                                          formatCreatorNames(
                                            cand.artist,
                                          ).isEmpty
                                          ? DurationText(
                                              mediaId: cand.id,
                                              localPath: cand.localPath,
                                              durationMs: cand.durationMs,
                                            )
                                          : Text(
                                              formatCreatorNames(cand.artist),
                                              style: TextStyle(
                                                fontSize: 11.5,
                                                color: themeTextSub(context),
                                              ),
                                            ),
                                      trailing: IconButton(
                                        tooltip: ref.tr('add_playlist'),
                                        icon: Icon(
                                          Icons.add_rounded,
                                          size: 20,
                                          color: themeTextSub(context),
                                        ),
                                        onPressed: () async {
                                          await ref
                                              .read(libraryProvider.notifier)
                                              .addToPlaylist(pl.id, cand.id);
                                          if (context.mounted) {
                                            ScaffoldMessenger.of(
                                              context,
                                            ).showSnackBar(
                                              SnackBar(
                                                content: Text(
                                                  ref
                                                      .tr('added_media_title')
                                                      .replaceAll(
                                                        '{title}',
                                                        displayTitle(
                                                          cand.title,
                                                        ),
                                                      ),
                                                ),
                                                duration: const Duration(
                                                  seconds: 2,
                                                ),
                                              ),
                                            );
                                          }
                                        },
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _actionCircle({
    required BuildContext context,
    required String tooltip,
    required IconData icon,
    required double iconSize,
    double buttonSize = 44,
    required bool isDark,
    required VoidCallback onTap,
  }) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: isDark ? const Color(0xFF242424) : const Color(0xFFE4E4E4),
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Container(
            width: buttonSize,
            height: buttonSize,
            alignment: Alignment.center,
            child: Icon(
              icon,
              size: iconSize,
              color: playerTransportColor(context),
            ),
          ),
        ),
      ),
    );
  }

  Widget _moreMenuButton(
    BuildContext context,
    dynamic pl,
    bool isDark, {
    double buttonSize = 44,
  }) {
    return Theme(
      data: Theme.of(context).copyWith(
        popupMenuTheme: PopupMenuThemeData(
          color: isDark ? const Color(0xFF212121) : Colors.white,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
          elevation: 8,
        ),
      ),
      child: PopupMenuButton<String>(
        tooltip: ref.tr('menu'),
        offset: const Offset(0, 50),
        child: Material(
          color: isDark ? const Color(0xFF242424) : const Color(0xFFE4E4E4),
          shape: const CircleBorder(),
          clipBehavior: Clip.antiAlias,
          child: Container(
            width: buttonSize,
            height: buttonSize,
            alignment: Alignment.center,
            child: Icon(
              Icons.more_vert_rounded,
              size: 22,
              color: playerTransportColor(context),
            ),
          ),
        ),
        onSelected: (val) => _handleMenuAction(context, pl, val),
        itemBuilder: (ctx) => [
          _menuItem(
            'shuffle',
            'assets/icons/shuffle.svg',
            ref.tr('shuffle'),
            isDark,
          ),
          _menuItem(
            'play_next',
            'assets/icons/play_next.svg',
            ref.tr('add_next'),
            isDark,
          ),
          _menuItem(
            'add_to_queue',
            'assets/icons/queue_add.svg',
            ref.tr('add_queue'),
            isDark,
          ),
          if (!pl.isSmart)
            _menuItem(
              'add_videos',
              'assets/icons/video_add.svg',
              ref.tr('add_videos'),
              isDark,
            ),
          _menuItem(
            'delete',
            'assets/icons/delete.svg',
            ref.tr('delete_playlist'),
            isDark,
            isDestructive: true,
          ),
        ],
      ),
    );
  }

  PopupMenuItem<String> _menuItem(
    String value,
    String iconAsset,
    String label,
    bool isDark, {
    bool isDestructive = false,
  }) {
    final color = isDestructive
        ? Colors.redAccent
        : (isDark ? Colors.white : Colors.black87);
    final itemColor = isDestructive ? color : playerTransportColor(context);
    final labelColor = isDestructive ? color : themeTextSub(context);
    return PopupMenuItem<String>(
      value: value,
      height: 44,
      child: Row(
        children: [
          SvgPicture.asset(
            iconAsset,
            width: 22,
            height: 22,
            colorFilter: ColorFilter.mode(itemColor, BlendMode.srcIn),
            excludeFromSemantics: true,
          ),
          const SizedBox(width: 14),
          Text(
            label,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w500,
              color: labelColor,
            ),
          ),
        ],
      ),
    );
  }

  void _handleMenuAction(
    BuildContext context,
    dynamic pl,
    String action,
  ) async {
    switch (action) {
      case 'shuffle':
        if (pl.mediaIds.isNotEmpty) {
          showPlayerView(ref);
          ref
              .read(playbackControllerProvider)
              .startPlaylist(pl.id, shuffle: true);
        }
        break;

      case 'play_next':
        if (pl.mediaIds.isNotEmpty) {
          for (final id in (pl.mediaIds as List<String>).reversed) {
            ref.read(queueProvider.notifier).playNext(id);
          }
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(ref.tr('playlist_added_next')),
                duration: Duration(seconds: 2),
              ),
            );
          }
        }
        break;

      case 'add_to_queue':
        if (pl.mediaIds.isNotEmpty) {
          for (final id in pl.mediaIds as List<String>) {
            ref.read(queueProvider.notifier).append(id);
          }
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(ref.tr('playlist_added_queue')),
                duration: Duration(seconds: 2),
              ),
            );
          }
        }
        break;

      case 'add_videos':
        _addSheet(context, ref);
        break;

      case 'delete':
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(ref.tr('delete_playlist')),
            content: Text(
              ref.tr('delete_playlist_confirm').replaceAll('{name}', pl.name),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(ref.tr('cancel')),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: Colors.redAccent,
                ),
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(ref.tr('delete')),
              ),
            ],
          ),
        );
        if (confirmed == true && mounted) {
          await ref.read(libraryProvider.notifier).deletePlaylist(pl.id);
          if (context.mounted && widget.onBack != null) {
            widget.onBack!();
          }
        }
        break;
    }
  }

  Future<void> _showRenameDialog(BuildContext context, Playlist pl) async {
    final c = TextEditingController(text: pl.name);
    String? selectedArtworkPath;
    var clearArtwork = false;
    final save = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) {
          final hasDraft =
              c.text != pl.name || selectedArtworkPath != null || clearArtwork;
          final previewPath = clearArtwork
              ? null
              : selectedArtworkPath ?? pl.artworkPath;
          return PopScope<Object?>(
            canPop: !hasDraft,
            onPopInvokedWithResult: (didPop, _) async {
              if (!didPop &&
                  hasDraft &&
                  await confirmDiscardUnsavedChanges(context, ref.tr) &&
                  dialogContext.mounted) {
                Navigator.pop(dialogContext, false);
              }
            },
            child: AlertDialog(
              title: Text(ref.tr('edit_playlist')),
              content: SizedBox(
                width: 360,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    TextField(
                      controller: c,
                      autofocus: true,
                      onChanged: (_) => setDialogState(() {}),
                      decoration: InputDecoration(
                        labelText: ref.tr('playlist_name'),
                      ),
                    ),
                    const SizedBox(height: 18),
                    Text(
                      ref.tr('playlist_artwork'),
                      style: Theme.of(context).textTheme.labelLarge,
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(10),
                          child: SizedBox.square(
                            dimension: 72,
                            child: previewPath == null
                                ? ColoredBox(
                                    color: themeBorder(context),
                                    child: const Icon(
                                      Icons.queue_music_rounded,
                                    ),
                                  )
                                : Image.file(
                                    File(previewPath),
                                    fit: BoxFit.cover,
                                    errorBuilder: (_, _, _) =>
                                        const Icon(Icons.broken_image_outlined),
                                  ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Wrap(
                            spacing: 4,
                            children: [
                              TextButton.icon(
                                onPressed: () async {
                                  final result = await FilePicker.platform
                                      .pickFiles(
                                        type: FileType.image,
                                        allowMultiple: false,
                                        withData: false,
                                      );
                                  final path = result?.files.single.path;
                                  if (path != null) {
                                    setDialogState(() {
                                      selectedArtworkPath = path;
                                      clearArtwork = false;
                                    });
                                  }
                                },
                                icon: const Icon(Icons.image_outlined),
                                label: Text(ref.tr('choose_artwork')),
                              ),
                              if (previewPath != null)
                                IconButton(
                                  tooltip: ref.tr('clear_artwork'),
                                  onPressed: () => setDialogState(() {
                                    selectedArtworkPath = null;
                                    clearArtwork = true;
                                  }),
                                  icon: const Icon(
                                    Icons.delete_outline_rounded,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () async {
                    if (hasDraft &&
                        !await confirmDiscardUnsavedChanges(context, ref.tr)) {
                      return;
                    }
                    if (dialogContext.mounted) {
                      Navigator.pop(dialogContext, false);
                    }
                  },
                  child: Text(ref.tr('cancel')),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(dialogContext, true),
                  child: Text(ref.tr('save')),
                ),
              ],
            ),
          );
        },
      ),
    );
    if (save == true && context.mounted) {
      if (c.text.trim().isNotEmpty && c.text.trim() != pl.name) {
        await ref
            .read(libraryProvider.notifier)
            .renamePlaylist(pl.id, c.text.trim());
      }
      String? artworkPath = pl.artworkPath;
      if (selectedArtworkPath != null) {
        try {
          final support = await getApplicationSupportDirectory();
          final directory = Directory(
            '${support.path}/yureru_playlist_artwork',
          );
          await directory.create(recursive: true);
          final extension = selectedArtworkPath!.split('.').last.toLowerCase();
          final destination =
              '${directory.path}/${pl.id}_${DateTime.now().microsecondsSinceEpoch}.$extension';
          await File(selectedArtworkPath!).copy(destination);
          artworkPath = destination;
        } catch (error) {
          if (context.mounted) {
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(SnackBar(content: Text('$error')));
          }
          c.dispose();
          return;
        }
      } else if (clearArtwork) {
        artworkPath = null;
      }
      if (artworkPath != pl.artworkPath) {
        await ref
            .read(libraryProvider.notifier)
            .setPlaylistArtworkPath(pl.id, artworkPath);
      }
    }
    c.dispose();
  }

  Future<void> _importAndAddVideos(BuildContext context, WidgetRef ref) async {
    final library = ref.read(libraryProvider);
    try {
      final items = await ref
          .read(importerProvider)
          .pickForPlaylist(existingMedia: library.savedMedia);
      if (items.isEmpty) return;
      final notifier = ref.read(libraryProvider.notifier);
      final mappings = await notifier.addMedia(items);
      final addedToPlaylist = await notifier.addMediaToPlaylist(
        widget.playlistId,
        items.map((item) => mappings[item.id] ?? item.id).toList(),
      );
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              ref
                  .tr('added_media_count')
                  .replaceAll('{count}', '$addedToPlaylist'),
            ),
          ),
        );
      }
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              ref.tr('add_media_failed').replaceAll('{error}', '$error'),
            ),
          ),
        );
      }
    }
  }

  void _addSheet(BuildContext context, WidgetRef ref) {
    if (ref.read(libraryProvider).playlistById(widget.playlistId)?.isSmart ??
        true) {
      return;
    }
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => Consumer(
        builder: (sheetContext, ref, _) {
          final lib = ref.watch(libraryProvider);
          final playlist = lib.playlistById(widget.playlistId);
          final n = ref.read(libraryProvider.notifier);
          return SafeArea(
            child: SizedBox(
              height: MediaQuery.sizeOf(sheetContext).height * 0.78,
              child: ListView(
                children: [
                  ListTile(
                    leading: const Icon(Icons.video_library_outlined),
                    title: Text(ref.tr('add_from_device')),
                    subtitle: Text(ref.tr('add_from_device_desc')),
                    onTap: () {
                      Navigator.pop(sheetContext);
                      _importAndAddVideos(context, ref);
                    },
                  ),
                  const Divider(height: 1),
                  for (final m in lib.savedMedia)
                    Builder(
                      builder: (rowContext) {
                        final copies =
                            playlist?.mediaIds
                                .where((id) => id == m.id)
                                .length ??
                            0;
                        return ListTile(
                          leading: ThumbImage(
                            seed: m.id,
                            mediaId: m.id,
                            localPath: m.localPath,
                            imageContext: MediaImageContext.playlist,
                            playlistId: widget.playlistId,
                            size: 52,
                            radius: 7,
                          ),
                          title: Text(
                            displayTitle(m.title),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: m.artist?.trim().isNotEmpty == true
                              ? Text(
                                  formatCreatorNames(m.artist),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: themeTextSub(rowContext),
                                  ),
                                )
                              : DurationText(
                                  mediaId: m.id,
                                  localPath: m.localPath,
                                  durationMs: m.durationMs,
                                ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                tooltip: ref.tr('remove_from_playlist'),
                                visualDensity: VisualDensity.compact,
                                icon: const Icon(Icons.remove_circle_outline),
                                onPressed: copies == 0
                                    ? null
                                    : () => n.removePlaylistEntryAt(
                                        widget.playlistId,
                                        playlist!.mediaIds.lastIndexWhere(
                                          (id) => id == m.id,
                                        ),
                                      ),
                              ),
                              SizedBox(
                                width: 24,
                                child: Text(
                                  '$copies',
                                  textAlign: TextAlign.center,
                                ),
                              ),
                              IconButton(
                                tooltip: ref.tr('add_another_playlist_copy'),
                                visualDensity: VisualDensity.compact,
                                icon: const Icon(Icons.playlist_add_rounded),
                                onPressed: () =>
                                    n.addToPlaylist(widget.playlistId, m.id),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
