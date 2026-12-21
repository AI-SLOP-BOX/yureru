import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../app_state.dart';
import '../../domain/models.dart';
import '../../library/media_order.dart';
import '../../domain/creator_names.dart';
import '../../playback/playback_controller.dart';
import '../i18n.dart';
import '../selection_range.dart';
import '../../library/media_collections.dart';
import 'collection_browser.dart';
import '../widgets/app_svg_icon.dart';
import '../theme.dart';
import '../widgets/page_header.dart';
import '../widgets/playlist_actions_menu.dart';
import '../widgets/duration_text.dart';
import '../widgets/thumb_image.dart';
import '../widgets/media_shelf.dart';
import 'settings_library_screen.dart';

/// Library home: playlist grid (player card sits above this in the shell).
class HomeScreen extends ConsumerStatefulWidget {
  final ValueChanged<String>? onOpenPlaylist;
  final VoidCallback? onOpenVideos;
  const HomeScreen({super.key, this.onOpenPlaylist, this.onOpenVideos});

  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends ConsumerState<HomeScreen> {
  int _section = 0;
  bool _selectionMode = false;
  final Set<String> _selectedIds = <String>{};
  String? _selectionAnchor;
  List<String> _selectionOrder = const [];
  static const _emptyLibraryGuideKey = 'yureru.empty_library_guide_seen_v1';
  final _libraryActionKey = GlobalKey();
  OverlayEntry? _libraryGuideEntry;
  bool _checkingLibraryGuide = false;
  bool _libraryGuideChecked = false;

  Widget _sections() => Padding(
    padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
    child: LayoutBuilder(
      builder: (context, constraints) => Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final entry in [
            (0, 'library_overview', 'collection_home'),
            (1, 'albums', 'collection_album'),
            (2, 'artists', 'collection_artist'),
          ])
            ChoiceChip(
              label: Text(ref.tr(entry.$2)),
              avatar: constraints.maxWidth >= 480
                  ? AppSvgIcon(entry.$3, size: 18)
                  : null,
              selected: _section == entry.$1,
              showCheckmark: false,
              onSelected: (_) => setState(() => _section = entry.$1),
            ),
        ],
      ),
    ),
  );

  final ScrollController _libraryScrollController = ScrollController();

  @override
  void dispose() {
    _libraryGuideEntry?.remove();
    _libraryScrollController.dispose();
    super.dispose();
  }

  void _maybeShowEmptyLibraryGuide() {
    if (_checkingLibraryGuide || _libraryGuideChecked) return;
    _checkingLibraryGuide = true;
    SharedPreferences.getInstance().then((preferences) {
      if (!mounted) return;
      _libraryGuideChecked = true;
      if (preferences.getBool(_emptyLibraryGuideKey) ?? false) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final renderObject = _libraryActionKey.currentContext
            ?.findRenderObject();
        if (renderObject is! RenderBox || !renderObject.hasSize) return;
        final target =
            renderObject.localToGlobal(Offset.zero) & renderObject.size;
        final overlay = Overlay.of(context, rootOverlay: true);
        late final OverlayEntry entry;
        void dismiss() {
          entry.remove();
          if (identical(_libraryGuideEntry, entry)) {
            _libraryGuideEntry = null;
          }
        }

        entry = OverlayEntry(
          builder: (overlayContext) => _EmptyLibraryGuide(
            target: target,
            title: ref.tr('library_management'),
            message: ref.tr('import_video_desc'),
            closeLabel: ref.tr('close'),
            onDismiss: dismiss,
            onOpenLibrary: () {
              dismiss();
              _openLibraryManagement();
            },
          ),
        );
        _libraryGuideEntry = entry;
        overlay.insert(entry);
        unawaited(preferences.setBool(_emptyLibraryGuideKey, true));
      });
    });
  }

  /// Open the manager as a child page of Library, keeping Settings separate.
  void _openLibraryManagement() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const LibraryManagementScreen()),
    );
  }

  void _toggleSelected(String id) {
    setState(() {
      _selectionMode = true;
      _selectionAnchor = toggleSelectionInRange(
        selected: _selectedIds,
        order: _selectionOrder,
        id: id,
        anchor: _selectionAnchor,
        shift: isShiftSelectionPressed,
      );
    });
  }

  void _toggleShelfSelection(String id, List<MediaItem> items) {
    _selectionOrder = [for (final item in items) item.id];
    _toggleSelected(id);
  }

  void _leaveSelection() {
    setState(() {
      _selectionMode = false;
      _selectedIds.clear();
      _selectionAnchor = null;
    });
  }

  void _addSelectedToSpace() {
    if (_selectedIds.isEmpty) return;
    final ids = _selectedIds.toList();
    final current = ref.read(temporarySpaceProvider);
    ref.read(temporarySpaceProvider.notifier).state = [...current, ...ids];
    _leaveSelection();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ref
              .tr('added_to_temporary_space_count')
              .replaceAll('{count}', '${ids.length}'),
        ),
      ),
    );
  }

  Future<void> _addSelectedToPlaylist() async {
    final ids = _selectedIds.toList();
    if (ids.isEmpty) return;
    final playlists = ref
        .read(libraryProvider)
        .playlists
        .where((playlist) => !playlist.isSmart)
        .toList();
    if (playlists.isEmpty) return;
    final playlistId = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final playlist in playlists)
              ListTile(
                title: Text(displayTitle(playlist.name)),
                subtitle: Text(ref.tracksCount(playlist.mediaIds.length)),
                onTap: () => Navigator.pop(sheetContext, playlist.id),
              ),
          ],
        ),
      ),
    );
    if (playlistId == null || !mounted) return;
    await ref
        .read(libraryProvider.notifier)
        .addMediaToPlaylist(playlistId, ids);
    if (!mounted) return;
    _leaveSelection();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ref
              .tr('added_to_playlist')
              .replaceAll(
                '{name}',
                playlists.firstWhere((p) => p.id == playlistId).name,
              ),
        ),
      ),
    );
  }

  void _playCollection(List<MediaItem> items, MediaItem selected) {
    final order = items.map((item) => item.id).toList();
    final index = order.indexOf(selected.id);
    if (index < 0) return;
    showPlayerView(ref);
    ref.read(queueProvider.notifier).start(order, shuffle: false);
    ref.read(queueProvider.notifier).jumpTo(index);
    ref.read(playbackControllerProvider).openCurrent();
  }

  void _openCollection({required bool favorites, required VideosSort sort}) {
    ref.read(favoritesOnlyProvider.notifier).state = favorites;
    ref.read(videosSortProvider.notifier).state = sort;
    ref.read(searchQueryProvider.notifier).state = '';
    ref.read(videoCreatorFilterProvider.notifier).state = null;
    widget.onOpenVideos?.call();
  }

  @override
  Widget build(BuildContext context) {
    final ref = this.ref;
    final lib = ref.watch(libraryProvider);
    final query = ref.watch(searchQueryProvider).trim().toLowerCase();
    if (!lib.loaded) return const Center(child: CircularProgressIndicator());
    if (_section != 0) {
      return SelectionShortcutRegion(
        onClear: _leaveSelection,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            PageHeader(title: ref.tr('library')),
            _sections(),
            Expanded(
              child: CollectionBrowser(
                kind: _section == 1
                    ? CollectionKind.albums
                    : CollectionKind.artists,
              ),
            ),
          ],
        ),
      );
    }
    final playlists = lib.playlists
        .where((p) => query.isEmpty || p.name.toLowerCase().contains(query))
        .toList();
    final matchingSongs = query.isEmpty
        ? <MediaItem>[]
        : lib.savedMedia.where((m) {
            final t = m.title.toLowerCase();
            final a = (m.artist ?? '').toLowerCase();
            return t.contains(query) ||
                a.contains(query) ||
                (m.album ?? '').toLowerCase().contains(query);
          }).toList();

    if (playlists.isEmpty && lib.savedMedia.isEmpty) {
      _maybeShowEmptyLibraryGuide();
      return Center(
        child: LayoutBuilder(
          builder: (context, constraints) => SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: constraints.maxHeight),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.video_library_outlined,
                    size: 56,
                    color: themeTextSub(context),
                  ),
                  SizedBox(height: 14),
                  Text(
                    ref.tr('empty_library'),
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                  ),
                  SizedBox(height: 8),
                  Text(
                    ref.tr('import_video_desc'),
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: themeTextSub(context),
                      fontSize: 13,
                    ),
                  ),
                  const SizedBox(height: 20),
                  FilledButton.icon(
                    key: _libraryActionKey,
                    onPressed: _openLibraryManagement,
                    icon: const Icon(Icons.video_library_outlined),
                    label: Text(ref.tr('library_management')),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }
    final recentlyPlayed =
        lib.savedMedia.where((item) => item.lastPlayedAt != null).toList()
          ..sort(compareRecentlyPlayed);
    final favorites = lib.savedMedia.where((item) => item.isFavorite).toList();
    final recentlyAdded = [...lib.savedMedia]
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    final listenAgainTop = _randomPastTopThree(lib.savedMedia, DateTime.now());

    // The middle scrolls: header + preview are fixed, so CJK line-height
    // variance (the classic 1px Column overflow) can never break this page.
    final headerTrailing = query.isNotEmpty
        ? '${ref.tracksCount(matchingSongs.length)} • ${ref.playlistsCount(playlists.length)}'
        : '${ref.tracksCount(lib.savedMedia.length)}${playlists.isEmpty ? '' : ' • ${ref.playlistsCount(playlists.length)}'}';

    return SelectionShortcutRegion(
      onClear: _leaveSelection,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          PageHeader(
            title: ref.tr('library'),
            trailing: headerTrailing,
            actions: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_selectionMode) ...[
                  Tooltip(
                    message: ref.tr('selection_shortcuts'),
                    child: Chip(
                      label: Text(
                        ref
                            .tr('selected_count')
                            .replaceAll('{count}', '${_selectedIds.length}'),
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: ref.tr('clear_selection'),
                    icon: const Icon(Icons.close_rounded),
                    onPressed: _leaveSelection,
                  ),
                ] else
                  IconButton(
                    tooltip: ref.tr('select_multiple'),
                    icon: const Icon(Icons.checklist_rounded),
                    onPressed: () => setState(() => _selectionMode = true),
                  ),
              ],
            ),
          ),
          if (_selectionMode)
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.tonalIcon(
                    onPressed: _selectedIds.isEmpty
                        ? null
                        : () => unawaited(_addSelectedToPlaylist()),
                    icon: const Icon(Icons.playlist_add_rounded, size: 18),
                    label: Text(ref.tr('add_playlist')),
                  ),
                  FilledButton.tonalIcon(
                    onPressed: _selectedIds.isEmpty
                        ? null
                        : _addSelectedToSpace,
                    icon: const Icon(Icons.space_dashboard_outlined, size: 18),
                    label: Text(ref.tr('add_to_temporary_space')),
                  ),
                ],
              ),
            ),
          _sections(),
          Expanded(
            child: Scrollbar(
              controller: _libraryScrollController,
              thumbVisibility: true,
              interactive: true,
              child: CustomScrollView(
                controller: _libraryScrollController,
                primary: false,
                physics: const AlwaysScrollableScrollPhysics(),
                slivers: [
                  if (query.isEmpty) ...[
                    if (recentlyPlayed.isNotEmpty)
                      SliverToBoxAdapter(
                        child: MediaShelf(
                          key: const ValueKey('home-recently-played'),
                          title: ref.tr('recently_played'),
                          items: recentlyPlayed,
                          enableTrackActions: true,
                          seeAllLabel: ref.tr('see_all'),
                          onPlay: (media) =>
                              _playCollection(recentlyPlayed, media),
                          selectionMode: _selectionMode,
                          selectedIds: _selectedIds,
                          onToggle: (id) =>
                              _toggleShelfSelection(id, recentlyPlayed),
                          onSeeAll: widget.onOpenVideos == null
                              ? null
                              : () => _openCollection(
                                  favorites: false,
                                  sort: VideosSort.recentlyPlayed,
                                ),
                        ),
                      ),
                    if (listenAgainTop.isNotEmpty)
                      SliverToBoxAdapter(
                        child: MediaShelf(
                          key: const ValueKey('home-listen-again'),
                          title: ref.tr('listen_again_recommendation'),
                          items: listenAgainTop,
                          seeAllLabel: ref.tr('see_all'),
                          onPlay: (media) =>
                              _playCollection(listenAgainTop, media),
                          selectionMode: _selectionMode,
                          selectedIds: _selectedIds,
                          onToggle: (id) =>
                              _toggleShelfSelection(id, listenAgainTop),
                        ),
                      ),
                    if (favorites.isNotEmpty)
                      SliverToBoxAdapter(
                        child: MediaShelf(
                          key: const ValueKey('home-favorites'),
                          title: ref.tr('favorites'),
                          items: favorites,
                          seeAllLabel: ref.tr('see_all'),
                          onPlay: (media) => _playCollection(favorites, media),
                          selectionMode: _selectionMode,
                          selectedIds: _selectedIds,
                          onToggle: (id) =>
                              _toggleShelfSelection(id, favorites),
                          onSeeAll: widget.onOpenVideos == null
                              ? null
                              : () => _openCollection(
                                  favorites: true,
                                  sort: VideosSort.manual,
                                ),
                        ),
                      ),
                    SliverToBoxAdapter(
                      child: MediaShelf(
                        key: const ValueKey('home-recently-added'),
                        title: ref.tr('home_recently_added'),
                        items: recentlyAdded,
                        seeAllLabel: ref.tr('see_all'),
                        onPlay: (media) =>
                            _playCollection(recentlyAdded, media),
                        selectionMode: _selectionMode,
                        selectedIds: _selectedIds,
                        onToggle: (id) =>
                            _toggleShelfSelection(id, recentlyAdded),
                        onSeeAll: widget.onOpenVideos == null
                            ? null
                            : () => _openCollection(
                                favorites: false,
                                sort: VideosSort.newestFirst,
                              ),
                      ),
                    ),
                  ],

                  // 1. Matching songs/videos section (shown when searching)
                  if (query.isNotEmpty) ...[
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(24, 12, 24, 8),
                        child: Row(
                          children: [
                            Icon(
                              Icons.music_note_rounded,
                              size: 18,
                              color: themeAccent(context),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              ref.tracksCount(matchingSongs.length),
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (matchingSongs.isEmpty)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: EdgeInsets.symmetric(
                            horizontal: 24,
                            vertical: 12,
                          ),
                          child: Text(
                            ref.tr('not_found'),
                            style: TextStyle(
                              color: themeTextSub(context),
                              fontSize: 13,
                            ),
                          ),
                        ),
                      )
                    else
                      SliverPadding(
                        padding: const EdgeInsets.fromLTRB(24, 4, 24, 16),
                        sliver: SliverList(
                          delegate: SliverChildBuilderDelegate((
                            context,
                            index,
                          ) {
                            final m = matchingSongs[index];
                            final artistText = formatCreatorNames(m.artist);
                            return Container(
                              margin: const EdgeInsets.only(bottom: 6),
                              decoration: BoxDecoration(
                                color: themeCard(context),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(color: themeBorder(context)),
                              ),
                              child: Material(
                                color: Colors.transparent,
                                child: ListTile(
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 2,
                                  ),
                                  leading: ThumbImage(
                                    seed: m.id,
                                    mediaId: m.id,
                                    localPath: m.localPath,
                                    imageContext: MediaImageContext.home,
                                    size: 44,
                                    radius: 8,
                                  ),
                                  title: Text(
                                    displayTitle(m.title),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w600,
                                      fontSize: 14,
                                    ),
                                  ),
                                  subtitle: Row(
                                    children: [
                                      Flexible(
                                        child: Text(
                                          artistText,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: themeTextSub(context),
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      Text(
                                        '• ',
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: themeTextSub(context),
                                        ),
                                      ),
                                      DurationText(
                                        mediaId: m.id,
                                        localPath: m.localPath,
                                        durationMs: m.durationMs,
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: themeTextSub(context),
                                        ),
                                      ),
                                    ],
                                  ),
                                  trailing: IconButton(
                                    tooltip: ref.tr('play'),
                                    icon: Icon(
                                      Icons.play_circle_fill_rounded,
                                      size: 30,
                                      color: themeAccent(context),
                                    ),
                                    onPressed: () {
                                      showPlayerView(ref);
                                      final order = [
                                        for (final s in matchingSongs) s.id,
                                      ];
                                      ref
                                          .read(queueProvider.notifier)
                                          .start(order, shuffle: false);
                                      ref
                                          .read(queueProvider.notifier)
                                          .jumpTo(index);
                                      ref
                                          .read(playbackControllerProvider)
                                          .openCurrent();
                                    },
                                  ),
                                  onTap: () {
                                    showPlayerView(ref);
                                    final order = [
                                      for (final s in matchingSongs) s.id,
                                    ];
                                    ref
                                        .read(queueProvider.notifier)
                                        .start(order, shuffle: false);
                                    ref
                                        .read(queueProvider.notifier)
                                        .jumpTo(index);
                                    ref
                                        .read(playbackControllerProvider)
                                        .openCurrent();
                                  },
                                ),
                              ),
                            );
                          }, childCount: matchingSongs.length),
                        ),
                      ),
                  ],

                  // Empty playlist guidance already lives in the sidebar.
                  if (playlists.isNotEmpty) ...[
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(24, 12, 24, 8),
                        child: Text(
                          query.isEmpty
                              ? ref.tr('playlists')
                              : ref.playlistsCount(playlists.length),
                          style: const TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(24, 4, 24, 24),
                      sliver: SliverGrid(
                        gridDelegate:
                            const SliverGridDelegateWithMaxCrossAxisExtent(
                              maxCrossAxisExtent: 230,
                              childAspectRatio: 1.05,
                              mainAxisSpacing: 14,
                              crossAxisSpacing: 14,
                            ),
                        delegate: SliverChildBuilderDelegate((c, i) {
                          final pl = playlists[i];
                          final first = pl.mediaIds.isEmpty
                              ? null
                              : lib.byId(pl.mediaIds.first);
                          return _PlaylistCard(
                            playlistId: pl.id,
                            name: pl.name,
                            count: pl.mediaIds.length,
                            mediaIds: pl.mediaIds,
                            thumbMediaId: first?.id,
                            thumbPath: first?.localPath,
                            onOpen: widget.onOpenPlaylist == null
                                ? null
                                : () => widget.onOpenPlaylist!(pl.id),
                          );
                        }, childCount: playlists.length),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

List<MediaItem> _randomPastTopThree(List<MediaItem> library, DateTime now) {
  final today = DateTime(now.year, now.month, now.day);
  final currentWeekStart = today.subtract(Duration(days: today.weekday - 1));
  final currentMonthStart = DateTime(today.year, today.month);
  final random = math.Random(today.millisecondsSinceEpoch);
  final eligible = library
      .where((item) {
        final lastPlayed = item.lastPlayedAt;
        return lastPlayed == null || now.difference(lastPlayed).inDays >= 30;
      })
      .toList(growable: false);
  if (eligible.isEmpty) return const [];

  // Sample past weekly or monthly windows without writing ranking snapshots.
  // The date seed keeps today's recommendations steady, then rotates tomorrow.
  for (var attempt = 0; attempt < 12; attempt++) {
    late final DateTime start;
    late final DateTime end;
    if (random.nextBool()) {
      final weeksAgo = 8 + random.nextInt(45);
      end = currentWeekStart.subtract(Duration(days: weeksAgo * 7));
      start = end.subtract(const Duration(days: 7));
    } else {
      final monthsAgo = 3 + random.nextInt(10);
      start = DateTime(
        currentMonthStart.year,
        currentMonthStart.month - monthsAgo,
      );
      end = DateTime(start.year, start.month + 1);
    }

    final ranked =
        [
          for (final item in eligible)
            (item: item, plays: item.playCountBetween(start, end)),
        ].where((entry) => entry.plays > 0).toList()..sort((a, b) {
          final byPlays = b.plays.compareTo(a.plays);
          if (byPlays != 0) return byPlays;
          return b.item.recommendationScore.compareTo(
            a.item.recommendationScore,
          );
        });
    if (ranked.isNotEmpty) {
      return ranked.take(3).map((entry) => entry.item).toList(growable: false);
    }
  }
  return const [];
}

class _PlaylistCard extends ConsumerStatefulWidget {
  final String playlistId;
  final String name;
  final int count;
  final List<String> mediaIds;
  final String? thumbMediaId;
  final String? thumbPath;
  final VoidCallback? onOpen;
  const _PlaylistCard({
    required this.playlistId,
    required this.name,
    required this.count,
    required this.mediaIds,
    this.thumbMediaId,
    this.thumbPath,
    this.onOpen,
  });

  @override
  ConsumerState<_PlaylistCard> createState() => _PlaylistCardState();
}

class _EmptyLibraryGuide extends StatelessWidget {
  const _EmptyLibraryGuide({
    required this.target,
    required this.title,
    required this.message,
    required this.closeLabel,
    required this.onDismiss,
    required this.onOpenLibrary,
  });

  final Rect target;
  final String title;
  final String message;
  final String closeLabel;
  final VoidCallback onDismiss;
  final VoidCallback onOpenLibrary;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final size = Size(constraints.maxWidth, constraints.maxHeight);
      final spotlight = target.inflate(8);
      final cardWidth = math.min(420.0, size.width - 32);
      final cardLeft = spotlight.left
          .clamp(16.0, size.width - cardWidth - 16)
          .toDouble();
      final placeBelow = size.height - spotlight.bottom > 150;
      final cardTop = placeBelow
          ? spotlight.bottom + 20
          : math.max(16.0, spotlight.top - 150);
      final color = Theme.of(context).colorScheme;

      return Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onDismiss,
              child: CustomPaint(
                painter: _SpotlightPainter(
                  target: spotlight,
                  color: Colors.black.withValues(alpha: 0.72),
                  borderColor: color.primary,
                ),
              ),
            ),
          ),
          Positioned(
            left: cardLeft,
            top: cardTop,
            width: cardWidth,
            child: Material(
              elevation: 12,
              color: color.surface,
              borderRadius: BorderRadius.circular(16),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 8, 14),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 1, right: 12),
                      child: Icon(
                        placeBelow
                            ? Icons.arrow_upward_rounded
                            : Icons.arrow_downward_rounded,
                        color: color.primary,
                        size: 24,
                      ),
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            title,
                            style: Theme.of(context).textTheme.titleMedium
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            message,
                            style: Theme.of(context).textTheme.bodyMedium,
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: closeLabel,
                      onPressed: onDismiss,
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
              ),
            ),
          ),
          Positioned.fromRect(
            rect: spotlight,
            child: Semantics(
              button: true,
              label: title,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onOpenLibrary,
                child: const SizedBox.expand(),
              ),
            ),
          ),
        ],
      );
    },
  );
}

class _SpotlightPainter extends CustomPainter {
  const _SpotlightPainter({
    required this.target,
    required this.color,
    required this.borderColor,
  });

  final Rect target;
  final Color color;
  final Color borderColor;

  @override
  void paint(Canvas canvas, Size size) {
    final roundedTarget = RRect.fromRectAndRadius(
      target,
      const Radius.circular(18),
    );
    final scrim = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size)
      ..addRRect(roundedTarget);
    canvas.drawPath(scrim, Paint()..color = color);
    canvas.drawRRect(
      roundedTarget,
      Paint()
        ..color = borderColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
  }

  @override
  bool shouldRepaint(_SpotlightPainter oldDelegate) =>
      target != oldDelegate.target ||
      color != oldDelegate.color ||
      borderColor != oldDelegate.borderColor;
}

class _PlaylistCardState extends ConsumerState<_PlaylistCard> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
        decoration: BoxDecoration(
          color: _hover
              ? (isDark ? themeCardHover(context) : const Color(0xFFEBEBEB))
              : (isDark ? themeCard(context) : Colors.white),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: _hover ? kGlassHighlight : themeBorder(context),
            width: 1,
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: _hover ? 0.20 : 0.08),
              blurRadius: _hover ? 16 : 8,
              offset: Offset(0, _hover ? 6 : 3),
            ),
          ],
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: widget.onOpen,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Container(
                      decoration: BoxDecoration(
                        gradient: thumbGradient(widget.playlistId),
                      ),
                      child: widget.thumbPath == null
                          ? const Icon(
                              Icons.playlist_play_rounded,
                              color: Colors.white70,
                              size: 44,
                            )
                          : ThumbImage(
                              seed: widget.playlistId,
                              mediaId: widget.thumbMediaId,
                              localPath: widget.thumbPath,
                              imageContext: MediaImageContext.playlist,
                              playlistId: widget.playlistId,
                              playlistCover: true,
                              radius: 0,
                              expand: true,
                            ),
                    ),
                    // Dark vignette on hover
                    AnimatedOpacity(
                      duration: const Duration(milliseconds: 180),
                      opacity: _hover ? 0.35 : 0.0,
                      child: Container(color: Colors.black),
                    ),
                    if (widget.mediaIds.isNotEmpty)
                      Positioned(
                        right: 10,
                        top: 10,
                        child: AnimatedOpacity(
                          duration: const Duration(milliseconds: 180),
                          opacity: _hover ? 1.0 : 0.0,
                          child: PlaylistActionsMenu(
                            playlistId: widget.playlistId,
                            mediaIds: widget.mediaIds,
                            backgroundColor: Colors.black.withValues(
                              alpha: 0.6,
                            ),
                            iconColor: Colors.white,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      displayTitle(widget.name),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                        color: themeTextPrimary(context),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      ref.tracksCount(widget.count),
                      style: TextStyle(
                        fontSize: 12,
                        color: themeTextSub(context),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
