import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/trash_store.dart';
import '../../domain/models.dart';
import '../../app_state.dart';
import '../../playback/playback_controller.dart';
import '../i18n.dart';

class TrashScreen extends ConsumerStatefulWidget {
  const TrashScreen({super.key});

  /// Empty the trash from anywhere (e.g. Settings → Library management).
  /// Keeps the confirmation and safety checks identical to the trash tab.
  static Future<void> emptyAll(BuildContext context, WidgetRef ref) async {
    final entries = (await TrashStore().load())
        .where(
          (entry) =>
              DateTime.now().difference(entry.deletedAt) < TrashStore.retention,
        )
        .toList();
    if (entries.isEmpty) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(ref.tr('trash_empty'))));
      }
      return;
    }
    if (!context.mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(ref.tr('empty_trash')),
        content: Text(ref.tr('trash_empty_confirm')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(ref.tr('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(ref.tr('delete_permanently')),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final deleted = await TrashStore().permanentlyDelete(
      entries.map((entry) => entry.id),
      _activePaths(ref, trashEntries: entries),
    );
    if (context.mounted && !deleted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(ref.tr('trash_delete_failed'))));
    }
  }

  static Set<String> _activePaths(
    WidgetRef ref, {
    Iterable<TrashEntry> trashEntries = const [],
  }) {
    final library = ref.read(libraryProvider);
    final queue = ref.read(queueProvider);
    final loadedId = ref.read(playbackControllerProvider).loadedMediaId;
    final activeIds = <String>{
      ...queue.queue,
      ...ref.read(temporarySpaceProvider),
      ?loadedId,
    };
    return {
      for (final item in library.savedMedia)
        for (final path in [
          item.localPath,
          item.artworkPath,
          item.thumbnailPath,
          item.lyricsPath,
          item.translatedLyricsPath,
          item.videoLyricsPath,
          item.artworkLyricsPath,
          item.artworkAudioPath,
        ])
          ?path,
      // A removed track can still be decoded or queued while it is in Trash.
      // Keep its managed source and sidecars alive until playback releases it.
      for (final id in activeIds) ...[
        ?library.byId(id)?.localPath,
        ?library.byId(id)?.artworkPath,
        ?library.byId(id)?.thumbnailPath,
        ?library.byId(id)?.lyricsPath,
        ?library.byId(id)?.translatedLyricsPath,
        ?library.byId(id)?.videoLyricsPath,
        ?library.byId(id)?.artworkLyricsPath,
        ?library.byId(id)?.artworkAudioPath,
      ],
      // Deleted media no longer resolves through LibraryState. Read its
      // stored paths from TrashEntry so queued/playing files remain protected.
      for (final entry in trashEntries)
        if (entry.type == 'media' &&
            entry.id.startsWith('media:') &&
            activeIds.contains(entry.id.substring('media:'.length)))
          for (final key in const [
            'localPath',
            'artworkPath',
            'thumbnailPath',
            'lyricsPath',
            'translatedLyricsPath',
            'videoLyricsPath',
            'artworkLyricsPath',
            'artworkAudioPath',
          ])
            if (entry.data[key] case final String path) path,
      for (final playlist in library.playlists) ?playlist.artworkPath,
    };
  }

  @override
  ConsumerState<TrashScreen> createState() => _TrashScreenState();
}

class _TrashScreenState extends ConsumerState<TrashScreen> {
  late Future<List<TrashEntry>> _entries;

  @override
  void initState() {
    super.initState();
    _entries = TrashStore().load();
  }

  void _reload() => setState(() => _entries = TrashStore().load());

  Future<void> _restore(TrashEntry entry) async {
    await ref.read(libraryProvider.notifier).restoreTrashEntry(entry);
    if (mounted) _reload();
  }

  Future<bool> _confirm(String title, String message) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: Text(message),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(ref.tr('cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(ref.tr('delete_permanently')),
            ),
          ],
        ),
      ) ??
      false;

  Future<void> _deletePermanently(TrashEntry entry, String title) async {
    final confirmed = await _confirm(
      ref.tr('delete_permanently'),
      ref.tr('trash_delete_confirm').replaceAll('{title}', title),
    );
    if (!confirmed || !mounted) return;
    final deleted = await TrashStore().permanentlyDelete([
      entry.id,
    ], TrashScreen._activePaths(ref, trashEntries: [entry]));
    if (!mounted) return;
    _reload();
    if (!deleted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(ref.tr('trash_delete_failed'))));
    }
  }

  Future<void> _emptyTrash() async {
    await TrashScreen.emptyAll(context, ref);
    if (mounted) _reload();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(ref.tr('recently_deleted')),
      actions: [
        FutureBuilder<List<TrashEntry>>(
          future: _entries,
          builder: (context, snapshot) {
            final entries = (snapshot.data ?? const <TrashEntry>[])
                .where(
                  (entry) =>
                      DateTime.now().difference(entry.deletedAt) <
                      TrashStore.retention,
                )
                .toList();
            if (entries.isEmpty) return const SizedBox.shrink();
            return IconButton(
              tooltip: ref.tr('empty_trash'),
              onPressed: _emptyTrash,
              icon: const Icon(Icons.delete_sweep_outlined),
            );
          },
        ),
      ],
    ),
    body: FutureBuilder<List<TrashEntry>>(
      future: _entries,
      builder: (context, snapshot) {
        final entries = (snapshot.data ?? const <TrashEntry>[])
            .where(
              (entry) =>
                  DateTime.now().difference(entry.deletedAt) <
                  TrashStore.retention,
            )
            .toList();
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (entries.isEmpty) {
          return Center(child: Text(ref.tr('trash_empty')));
        }
        return ListView.builder(
          padding: const EdgeInsets.all(16),
          itemCount: entries.length,
          itemBuilder: (context, index) {
            final entry = entries[index];
            final title = entry.type == 'media'
                ? MediaItem.fromJson(entry.data).title
                : Playlist.fromJson(entry.data).name;
            final remaining =
                TrashStore.retention.inDays -
                DateTime.now().difference(entry.deletedAt).inDays;
            return Card(
              child: ListTile(
                leading: Icon(
                  entry.type == 'media'
                      ? Icons.movie_outlined
                      : Icons.queue_music_rounded,
                ),
                title: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  ref
                      .tr('trash_days_remaining')
                      .replaceAll(
                        '{count}',
                        '${remaining.clamp(0, TrashStore.retention.inDays)}',
                      ),
                ),
                trailing: Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 4,
                  children: [
                    IconButton(
                      tooltip: ref.tr('delete_permanently'),
                      onPressed: () => _deletePermanently(entry, title),
                      icon: const Icon(Icons.delete_forever_outlined),
                    ),
                    FilledButton.tonal(
                      onPressed: () => _restore(entry),
                      child: Text(ref.tr('restore')),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    ),
  );
}
