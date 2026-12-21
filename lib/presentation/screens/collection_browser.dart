import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../app_state.dart';
import '../../domain/models.dart';
import '../../library/media_collections.dart';
import '../../playback/playback_controller.dart';
import '../i18n.dart';
import '../selection_range.dart';
import '../theme.dart';
import 'media_metadata_editor.dart';
import 'batch_metadata_editor.dart';
import '../widgets/app_svg_icon.dart';
import '../widgets/thumb_image.dart';
import '../widgets/duration_text.dart';
import '../widgets/track_actions.dart';

final mediaCollectionsProvider =
    Provider.family<List<MediaCollection>, CollectionKind>((ref, kind) {
      return buildMediaCollections(ref.watch(libraryProvider).savedMedia, kind);
    });

class CollectionBrowser extends ConsumerStatefulWidget {
  const CollectionBrowser({super.key, required this.kind});
  final CollectionKind kind;
  @override
  ConsumerState<CollectionBrowser> createState() => _CollectionBrowserState();
}

class _CollectionBrowserState extends ConsumerState<CollectionBrowser> {
  static const _albumOrderPreference = 'yureru_album_collection_order_v1';
  String? _selectedId;
  List<String> _albumOrder = const [];
  bool _selectionMode = false;
  final Set<String> _selectedIds = <String>{};
  String? _selectionAnchor;
  List<String> _selectionOrder = const [];

  @override
  void initState() {
    super.initState();
    _loadAlbumOrder();
  }

  Future<void> _loadAlbumOrder() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final saved =
          preferences.getStringList(_albumOrderPreference) ?? const [];
      if (mounted) setState(() => _albumOrder = saved);
    } catch (_) {}
  }

  List<MediaCollection> _orderedCollections(List<MediaCollection> groups) {
    if (widget.kind != CollectionKind.albums || _albumOrder.isEmpty) {
      return groups;
    }
    final rank = {
      for (var i = 0; i < _albumOrder.length; i++) _albumOrder[i]: i,
    };
    final result = [...groups];
    result.sort((a, b) {
      final aRank = rank[a.id];
      final bRank = rank[b.id];
      if (aRank == null && bRank == null) {
        final name = (a.name ?? '').trim().toLowerCase().compareTo(
          (b.name ?? '').trim().toLowerCase(),
        );
        return name != 0 ? name : a.id.compareTo(b.id);
      }
      if (aRank == null) return 1;
      if (bRank == null) return -1;
      return aRank.compareTo(bRank);
    });
    return result;
  }

  Future<void> _moveAlbum(
    List<MediaCollection> groups,
    String id,
    int delta,
  ) async {
    final order = _orderedCollections(groups).map((group) => group.id).toList();
    final from = order.indexOf(id);
    final to = from + delta;
    if (from < 0 || to < 0 || to >= order.length) return;
    final moved = order.removeAt(from);
    order.insert(to, moved);
    setState(() => _albumOrder = order);
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setStringList(_albumOrderPreference, order);
    } catch (_) {}
  }

  Future<void> _editAlbum(MediaCollection collection) async {
    final nameController = TextEditingController(text: collection.name ?? '');
    final artistController = TextEditingController(
      text: collection.artist ?? '',
    );
    String? selectedArtworkPath;
    final result = await showDialog<(String, String, String?)>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text(ref.tr('album_settings')),
          content: SizedBox(
            width: 420,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    autofocus: true,
                    controller: nameController,
                    decoration: InputDecoration(
                      labelText: ref.tr('album'),
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: artistController,
                    decoration: InputDecoration(
                      labelText: ref.tr('album_artist'),
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  OutlinedButton.icon(
                    onPressed: () async {
                      final picked = await FilePicker.platform.pickFiles(
                        type: FileType.image,
                        allowMultiple: false,
                      );
                      final path = picked?.files.single.path;
                      if (path != null) {
                        setDialogState(() => selectedArtworkPath = path);
                      }
                    },
                    icon: const Icon(Icons.image_outlined),
                    label: Text(
                      selectedArtworkPath == null
                          ? ref.tr('choose_album_artwork')
                          : File(selectedArtworkPath!).uri.pathSegments.last,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Text(
                    ref
                        .tr('album_settings_applies_to_tracks')
                        .replaceAll('{count}', '${collection.items.length}'),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(ref.tr('cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, (
                nameController.text.trim(),
                artistController.text.trim(),
                selectedArtworkPath,
              )),
              child: Text(ref.tr('save')),
            ),
          ],
        ),
      ),
    );
    // Keep the controllers alive while the dialog's closing animation finishes.
    await Future<void>.delayed(kThemeAnimationDuration);
    nameController.dispose();
    artistController.dispose();
    if (result == null || !mounted) return;

    String? managedArtworkPath;
    try {
      if (result.$3 != null) {
        final support = await getApplicationSupportDirectory();
        final artworkDirectory = Directory('${support.path}/yureru_artwork');
        await artworkDirectory.create(recursive: true);
        final extension = result.$3!.split('.').last.toLowerCase();
        managedArtworkPath =
            '${artworkDirectory.path}/album_${DateTime.now().microsecondsSinceEpoch}.$extension';
        await File(result.$3!).copy(managedArtworkPath);
      }
      await ref
          .read(libraryProvider.notifier)
          .updateMediaAlbumBatch(
            collection.items.map((item) => item.id),
            album: result.$1,
            albumArtist: result.$2,
            artworkPath: managedArtworkPath,
          );
      final firstItemId = collection.items.firstOrNull?.id;
      if (firstItemId != null) {
        final updatedCollection =
            buildMediaCollections(
              ref.read(libraryProvider).savedMedia,
              CollectionKind.albums,
            ).where(
              (candidate) =>
                  candidate.items.any((item) => item.id == firstItemId),
            );
        final updatedId = updatedCollection.firstOrNull?.id;
        if (updatedId != null && updatedId != collection.id) {
          final order = [..._albumOrder];
          final oldIndex = order.indexOf(collection.id);
          order.remove(collection.id);
          if (oldIndex >= 0) {
            order.insert(oldIndex.clamp(0, order.length), updatedId);
          }
          setState(() => _albumOrder = order);
          final preferences = await SharedPreferences.getInstance();
          await preferences.setStringList(_albumOrderPreference, order);
        }
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            ref
                .tr('album_updated')
                .replaceAll('{count}', '${collection.items.length}'),
          ),
        ),
      );
    } catch (_) {
      if (managedArtworkPath != null) {
        try {
          await File(managedArtworkPath).delete();
        } catch (_) {}
      }
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(ref.tr('album_update_failed'))));
    }
  }

  void _clearSelection() {
    setState(() {
      _selectionMode = false;
      _selectedIds.clear();
      _selectionAnchor = null;
      _selectionOrder = const [];
    });
  }

  void _toggleSelected(String id, List<MediaItem> items) {
    setState(() {
      _selectionMode = true;
      _selectionOrder = [for (final item in items) item.id];
      _selectionAnchor = toggleSelectionInRange(
        selected: _selectedIds,
        order: _selectionOrder,
        id: id,
        anchor: _selectionAnchor,
        shift: isShiftSelectionPressed,
      );
    });
  }

  void _selectVisible(List<MediaItem> visible) {
    setState(() {
      _selectionMode = true;
      _selectionOrder = [for (final item in visible) item.id];
      _selectedIds.addAll(_selectionOrder);
      _selectionAnchor = _selectionOrder.isEmpty ? null : _selectionOrder.last;
    });
  }

  void _deselectVisible(List<MediaItem> visible) {
    setState(() {
      _selectedIds.removeAll(visible.map((item) => item.id));
      if (_selectedIds.isEmpty) {
        _selectionMode = false;
        _selectionAnchor = null;
      }
    });
  }

  Future<void> _addSelectedToSpace() async {
    if (_selectedIds.isEmpty) return;
    final ids = _selectedIds.toList();
    final current = ref.read(temporarySpaceProvider);
    ref.read(temporarySpaceProvider.notifier).state = [...current, ...ids];
    _clearSelection();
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
    if (_selectedIds.isEmpty) return;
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
        .addMediaToPlaylist(playlistId, _selectedIds.toList());
    if (!mounted) return;
    _clearSelection();
  }

  Future<void> _editSelected() async {
    final ids = _selectionOrder.where(_selectedIds.contains).toList();
    await showBatchMetadataEditor(context, ref, ids);
  }

  @override
  void didUpdateWidget(CollectionBrowser oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.kind != widget.kind) {
      _selectedId = null;
    }
  }

  void _play(
    List<MediaItem> items, {
    MediaItem? selected,
    bool shuffle = false,
  }) {
    if (items.isEmpty) return;
    ref
        .read(queueProvider.notifier)
        .start(items.map((m) => m.id).toList(), shuffle: shuffle);
    if (selected != null) {
      final index = ref.read(queueProvider).queue.indexOf(selected.id);
      if (index >= 0) ref.read(queueProvider.notifier).jumpTo(index);
    }
    showPlayerView(ref);
    ref.read(playbackControllerProvider).openCurrent();
  }

  String _label(MediaCollection group) =>
      group.name ??
      ref.tr(
        widget.kind == CollectionKind.albums
            ? 'unknown_album'
            : 'unknown_artist',
      );
  String _count(int count) =>
      ref.tr('collection_tracks').replaceAll('{count}', '$count');

  Widget _empty({required bool searching}) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          AppSvgIcon(
            widget.kind == CollectionKind.albums
                ? 'collection_album'
                : 'collection_artist',
            size: 36,
            color: themeTextSub(context),
          ),
          const SizedBox(height: 16),
          Text(
            ref.tr(searching ? 'browse_no_matches' : 'collection_empty'),
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 8),
          Text(
            ref.tr(searching ? 'browse_search_hint' : 'browse_empty_hint'),
            textAlign: TextAlign.center,
            style: TextStyle(color: themeTextSub(context)),
          ),
          if (searching) ...[
            const SizedBox(height: 16),
            OutlinedButton(
              onPressed: () =>
                  ref.read(searchQueryProvider.notifier).state = '',
              child: Text(ref.tr('browse_clear_search')),
            ),
          ],
        ],
      ),
    ),
  );

  Widget _hero(MediaCollection collection) {
    final cover = collection.items.first;
    return Container(
      margin: const EdgeInsets.only(bottom: 20),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: themeCard(context),
        border: Border.all(color: themeBorder(context)),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ThumbImage(
                seed: _label(collection),
                mediaId: cover.id,
                localPath: cover.localPath,
                imageContext: widget.kind == CollectionKind.albums
                    ? MediaImageContext.album
                    : MediaImageContext.home,
                size: 72,
                radius: 12,
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _label(collection),
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 23,
                        fontWeight: FontWeight.w700,
                        height: 1.2,
                      ),
                    ),
                    if (collection.artist != null) ...[
                      const SizedBox(height: 6),
                      Text(
                        collection.artist!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: themeTextSub(context)),
                      ),
                    ],
                    const SizedBox(height: 6),
                    Text(
                      _count(collection.items.length),
                      style: TextStyle(
                        color: themeTextSub(context),
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilledButton.icon(
                onPressed: () => _play(collection.items),
                icon: const AppSvgIcon('play', size: 18),
                label: Text(ref.tr('play')),
              ),
              OutlinedButton.icon(
                onPressed: () => _play(collection.items, shuffle: true),
                icon: const AppSvgIcon('collection_shuffle', size: 18),
                label: Text(ref.tr('shuffle')),
              ),
              if (!_selectionMode)
                OutlinedButton.icon(
                  onPressed: () {
                    _selectionOrder = [
                      for (final item in collection.items) item.id,
                    ];
                    setState(() => _selectionMode = true);
                  },
                  icon: const Icon(Icons.checklist_rounded, size: 18),
                  label: Text(ref.tr('select_tracks')),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _track(
    MediaItem media,
    MediaCollection collection,
    bool showDiscs,
    String? currentId,
    bool wide,
    List<MediaItem> items,
  ) {
    final isSelected = _selectedIds.contains(media.id);
    return TrackContextMenuRegion(
      ref: ref,
      media: media,
      child: ListTile(
        key: ValueKey('collection-track-${media.id}'),
        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        selectedTileColor: Theme.of(
          context,
        ).colorScheme.primary.withValues(alpha: 0.12),
        selected: isSelected || (!_selectionMode && currentId == media.id),
        leading: _selectionMode
            ? Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Checkbox(
                    value: isSelected,
                    onChanged: (_) => _toggleSelected(media.id, items),
                  ),
                  ThumbImage(
                    seed: media.title,
                    mediaId: media.id,
                    localPath: media.localPath,
                    imageContext: widget.kind == CollectionKind.albums
                        ? MediaImageContext.album
                        : MediaImageContext.home,
                    size: 42,
                  ),
                ],
              )
            : ThumbImage(
                seed: media.title,
                mediaId: media.id,
                localPath: media.localPath,
                imageContext: widget.kind == CollectionKind.albums
                    ? MediaImageContext.album
                    : MediaImageContext.home,
              ),
        title: Row(
          children: [
            Expanded(
              child: Text(
                '${media.trackNumber == null || widget.kind == CollectionKind.artists ? '' : '${media.trackNumber}. '}${media.title}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (media.isFavorite)
              Padding(
                padding: const EdgeInsetsDirectional.only(start: 8),
                child: AppSvgIcon(
                  'favorite_filled',
                  size: 14,
                  color: Theme.of(context).colorScheme.primary,
                ),
              ),
          ],
        ),
        subtitle: Text(
          '${showDiscs ? '${ref.tr('disc_label').replaceAll('{disc}', '${media.discNumber ?? 1}')} · ' : ''}${media.artist ?? ref.tr('unknown_artist')}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (wide && media.durationMs != null)
              DurationText(
                mediaId: media.id,
                localPath: media.localPath,
                durationMs: media.durationMs,
              ),
            if (!_selectionMode)
              PopupMenuButton<String>(
                tooltip: ref.tr('browse_track_actions'),
                icon: const AppSvgIcon('more_horizontal'),
                onSelected: (action) {
                  if (action == 'edit') {
                    showMediaMetadataEditor(context, ref, media);
                  } else {
                    runTrackAction(context, ref, media, action);
                  }
                },
                itemBuilder: (_) => [
                  ...trackActionItems(ref, media),
                  const PopupMenuDivider(),
                  PopupMenuItem(
                    value: 'edit',
                    child: Row(
                      children: [
                        const AppSvgIcon('collection_edit', size: 18),
                        const SizedBox(width: 12),
                        Flexible(child: Text(ref.tr('metadata_edit_title'))),
                      ],
                    ),
                  ),
                ],
              ),
          ],
        ),
        onTap: _selectionMode || isShiftSelectionPressed
            ? () => _toggleSelected(media.id, items)
            : () => _play(collection.items, selected: media),
      ),
    );
  }

  Widget _selectionToolbar(List<MediaItem> visible) {
    if (!_selectionMode) return const SizedBox.shrink();
    final visibleIds = visible.map((item) => item.id).toSet();
    final hiddenCount = _selectedIds
        .where((id) => !visibleIds.contains(id))
        .length;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Chip(
                label: Text(
                  ref
                      .tr('batch_count')
                      .replaceAll('{count}', '${_selectedIds.length}'),
                ),
              ),
              TextButton(
                onPressed: _clearSelection,
                child: Text(ref.tr('browse_finish_selection')),
              ),
            ],
          ),
          if (hiddenCount > 0)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                ref
                    .tr('browse_hidden_selection')
                    .replaceAll('{count}', '$hiddenCount'),
                style: TextStyle(color: themeTextSub(context), fontSize: 12),
              ),
            ),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              TextButton(
                onPressed: () => _selectVisible(visible),
                child: Text(ref.tr('browse_select_visible')),
              ),
              if (hiddenCount > 0)
                TextButton(
                  onPressed: () => _deselectVisible(visible),
                  child: Text(ref.tr('browse_deselect_visible')),
                ),
              FilledButton.tonalIcon(
                onPressed: _selectedIds.isEmpty ? null : _editSelected,
                icon: const Icon(Icons.edit_note_rounded, size: 18),
                label: Text(ref.tr('batch_metadata')),
              ),
              IconButton.filledTonal(
                tooltip: ref.tr('add_playlist'),
                onPressed: _selectedIds.isEmpty ? null : _addSelectedToPlaylist,
                icon: const Icon(Icons.playlist_add_rounded),
              ),
              IconButton.filledTonal(
                tooltip: ref.tr('add_to_temporary_space'),
                onPressed: _selectedIds.isEmpty ? null : _addSelectedToSpace,
                icon: const Icon(Icons.space_dashboard_outlined),
              ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!ref.watch(libraryProvider).loaded) {
      return const Center(child: CircularProgressIndicator());
    }
    final groups = _orderedCollections(
      ref.watch(mediaCollectionsProvider(widget.kind)),
    );
    final query = ref.watch(searchQueryProvider).trim().toLowerCase();
    final currentId = ref.watch(queueProvider.select((q) => q.currentId));
    final collection = groups.where((g) => g.id == _selectedId).firstOrNull;
    bool matches(MediaItem item) =>
        item.title.toLowerCase().contains(query) ||
        (item.artist ?? '').toLowerCase().contains(query);
    if (collection != null) {
      final showDiscs =
          widget.kind == CollectionKind.albums &&
          collection.items.any((m) => (m.discNumber ?? 1) > 1);
      final visible = collection.items
          .where(
            (m) =>
                query.isEmpty ||
                _label(collection).toLowerCase().contains(query) ||
                matches(m),
          )
          .toList();
      return SelectionShortcutRegion(
        onClear: _clearSelection,
        onSelectAll: () => _selectVisible(visible),
        child: LayoutBuilder(
          builder: (context, constraints) => Column(
            children: [
              _selectionToolbar(visible),
              Expanded(
                child: CustomScrollView(
                  key: ValueKey('collection-detail-${collection.id}'),
                  slivers: [
                    SliverPadding(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      sliver: SliverToBoxAdapter(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            TextButton.icon(
                              onPressed: () => setState(() {
                                _selectedId = null;
                              }),
                              icon: const AppSvgIcon('back', size: 18),
                              label: Text(ref.tr('back')),
                            ),
                            _hero(collection),
                          ],
                        ),
                      ),
                    ),
                    if (visible.isEmpty)
                      SliverFillRemaining(
                        hasScrollBody: false,
                        child: _empty(searching: query.isNotEmpty),
                      ),
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
                      sliver: SliverList.builder(
                        itemCount: visible.length,
                        itemBuilder: (_, index) => _track(
                          visible[index],
                          collection,
                          showDiscs,
                          currentId,
                          constraints.maxWidth >= 520,
                          collection.items,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }
    final visible = groups
        .where(
          (g) =>
              query.isEmpty ||
              _label(g).toLowerCase().contains(query) ||
              (g.artist ?? '').toLowerCase().contains(query) ||
              g.items.any(matches),
        )
        .toList();
    if (visible.isEmpty) return _empty(searching: query.isNotEmpty);
    return GridView.builder(
      key: ValueKey('collection-grid-${widget.kind.name}'),
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 220,
        mainAxisExtent: 246,
        crossAxisSpacing: 16,
        mainAxisSpacing: 16,
      ),
      itemCount: visible.length,
      itemBuilder: (_, index) {
        final group = visible[index];
        final cover = group.items.first;
        return Card(
          clipBehavior: Clip.antiAlias,
          elevation: 0,
          color: themeCard(context),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: themeBorder(context)),
          ),
          child: InkWell(
            onTap: () => setState(() => _selectedId = group.id),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: SizedBox(
                      width: double.infinity,
                      child: ThumbImage(
                        seed: _label(group),
                        mediaId: cover.id,
                        localPath: cover.localPath,
                        imageContext: widget.kind == CollectionKind.albums
                            ? MediaImageContext.album
                            : MediaImageContext.home,
                        expand: true,
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    _label(group),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  if (group.artist != null)
                    Text(
                      group.artist!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: themeTextSub(context),
                        fontSize: 12,
                      ),
                    ),
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          _count(group.items.length),
                          style: TextStyle(
                            color: themeTextSub(context),
                            fontSize: 12,
                          ),
                        ),
                      ),
                      if (widget.kind == CollectionKind.albums)
                        PopupMenuButton<String>(
                          tooltip: ref.tr('album_actions'),
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: 36,
                            minHeight: 36,
                          ),
                          iconSize: 20,
                          onSelected: (action) {
                            if (action == 'settings') {
                              _editAlbum(group);
                            } else if (action == 'up') {
                              _moveAlbum(groups, group.id, -1);
                            } else if (action == 'down') {
                              _moveAlbum(groups, group.id, 1);
                            }
                          },
                          itemBuilder: (context) {
                            final index = groups.indexWhere(
                              (candidate) => candidate.id == group.id,
                            );
                            return [
                              if (index > 0)
                                PopupMenuItem(
                                  value: 'up',
                                  child: Row(
                                    children: [
                                      const Icon(
                                        Icons.arrow_upward_rounded,
                                        size: 20,
                                      ),
                                      const SizedBox(width: 10),
                                      Text(ref.tr('collection_move_up')),
                                    ],
                                  ),
                                ),
                              if (index >= 0 && index < groups.length - 1)
                                PopupMenuItem(
                                  value: 'down',
                                  child: Row(
                                    children: [
                                      const Icon(
                                        Icons.arrow_downward_rounded,
                                        size: 20,
                                      ),
                                      const SizedBox(width: 10),
                                      Text(ref.tr('collection_move_down')),
                                    ],
                                  ),
                                ),
                              if (index > 0 ||
                                  (index >= 0 && index < groups.length - 1))
                                const PopupMenuDivider(),
                              PopupMenuItem(
                                value: 'settings',
                                child: Row(
                                  children: [
                                    const Icon(Icons.tune_rounded, size: 20),
                                    const SizedBox(width: 10),
                                    Text(ref.tr('album_settings')),
                                  ],
                                ),
                              ),
                            ];
                          },
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
