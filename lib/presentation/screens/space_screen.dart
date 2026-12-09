import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app_state.dart';
import '../../domain/models.dart';
import '../../playback/playback_controller.dart';
import '../i18n.dart';
import '../layout_metrics.dart';
import '../theme.dart';
import '../widgets/page_header.dart';
import '../widgets/thumb_image.dart';

/// Dedicated Space page. It mirrors a playlist's track list, except rows can
/// be removed immediately and the whole Space can be promoted to a playlist.
class SpaceScreen extends ConsumerWidget {
  const SpaceScreen({super.key, this.onBack, this.onOpenPlaylist});

  final VoidCallback? onBack;
  final ValueChanged<String>? onOpenPlaylist;

  Future<void> _play(
    BuildContext context,
    WidgetRef ref,
    List<MediaItem> items, [
    int startAt = 0,
  ]) async {
    if (items.isEmpty) return;
    final ids = [for (final item in items) item.id];
    ref
        .read(queueProvider.notifier)
        .start(ids, shuffle: false, temporarySpace: true);
    ref.read(queueProvider.notifier).jumpTo(startAt);
    showPlayerView(ref);
    await ref.read(playbackControllerProvider).openCurrent();
  }

  Future<void> _playNext(
    BuildContext context,
    WidgetRef ref,
    List<MediaItem> items,
  ) async {
    if (items.isEmpty) return;
    final queue = ref.read(queueProvider);
    final notifier = ref.read(queueProvider.notifier);
    if (!queue.hasCurrent) {
      await _play(context, ref, items);
      return;
    }
    for (final item in items.reversed) {
      notifier.playNext(item.id, fromTemporarySpace: true);
    }
    if (context.mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(ref.tr('add_next')),
            duration: const Duration(seconds: 2),
          ),
        );
    }
  }

  Future<void> _promote(
    BuildContext context,
    WidgetRef ref,
    List<MediaItem> items,
  ) async {
    if (items.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(ref.tr('promote_space_to_playlist')),
        content: Text(
          ref
              .tr('space_promote_confirm')
              .replaceAll('{count}', '${items.length}'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(ref.tr('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(ref.tr('create')),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final playlist = await ref
        .read(libraryProvider.notifier)
        .createPlaylist(ref.tr('temporary_space'));
    await ref.read(libraryProvider.notifier).addMediaToPlaylist(playlist.id, [
      for (final item in items) item.id,
    ]);
    ref.read(temporarySpaceProvider.notifier).state = const [];
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ref.tr('space_promoted').replaceAll('{name}', playlist.name),
        ),
      ),
    );
    onOpenPlaylist?.call(playlist.id);
  }

  void _remove(WidgetRef ref, List<String> ids, int sourceIndex) {
    final next = [...ids]..removeAt(sourceIndex);
    ref.read(temporarySpaceProvider.notifier).state = next;
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ids = ref.watch(temporarySpaceProvider);
    final library = ref.watch(libraryProvider);
    final entries = <({int sourceIndex, MediaItem media})>[];
    for (var index = 0; index < ids.length; index++) {
      final media = library.byId(ids[index]);
      if (media != null) entries.add((sourceIndex: index, media: media));
    }
    final items = entries.map((entry) => entry.media).toList();
    final inset = LayoutMetrics.horizontalInset(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        PageHeader(
          title: ref.tr('temporary_space'),
          trailing: '${items.length}',
          actions: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                tooltip: ref.tr('play_temporary_space'),
                icon: const Icon(Icons.play_arrow_rounded),
                onPressed: items.isEmpty
                    ? null
                    : () => unawaited(_play(context, ref, items)),
              ),
              IconButton(
                tooltip: ref.tr('add_next'),
                icon: const Icon(Icons.queue_play_next_rounded),
                onPressed: items.isEmpty
                    ? null
                    : () => unawaited(_playNext(context, ref, items)),
              ),
              FilledButton.tonalIcon(
                onPressed: items.isEmpty
                    ? null
                    : () => unawaited(_promote(context, ref, items)),
                icon: const Icon(Icons.north_east_rounded, size: 18),
                label: Text(ref.tr('promote_space_to_playlist')),
              ),
              IconButton(
                tooltip: ref.tr('clear_temporary_space'),
                icon: const Icon(Icons.delete_sweep_outlined),
                onPressed: ids.isEmpty
                    ? null
                    : () => ref.read(temporarySpaceProvider.notifier).state =
                          const [],
              ),
              if (onBack != null)
                IconButton(
                  tooltip: ref.tr('back'),
                  icon: const Icon(Icons.arrow_back_rounded),
                  onPressed: onBack,
                ),
            ],
          ),
        ),
        if (items.isEmpty)
          Expanded(
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.space_dashboard_outlined,
                    size: 48,
                    color: themeTextSub(context),
                  ),
                  const SizedBox(height: 12),
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: inset),
                    child: Text(
                      ref.tr('temporary_space_hint'),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: themeTextSub(context),
                        fontSize: 13,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          )
        else
          Expanded(
            child: ListView.builder(
              padding: EdgeInsets.fromLTRB(inset, 0, inset, 16),
              itemCount: items.length,
              itemBuilder: (context, index) {
                final entry = entries[index];
                final media = entry.media;
                return Card(
                  child: ListTile(
                    leading: ThumbImage(
                      seed: media.id,
                      mediaId: media.id,
                      localPath: media.localPath,
                      size: 40,
                      radius: 7,
                    ),
                    title: Text(
                      displayTitle(media.title),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: (media.artist ?? '').isEmpty
                        ? null
                        : Text(
                            media.artist!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                    onTap: () => unawaited(_play(context, ref, items, index)),
                    trailing: IconButton(
                      tooltip: ref.tr('remove_from_temporary_space'),
                      icon: const Icon(Icons.close_rounded),
                      onPressed: () => _remove(ref, ids, entry.sourceIndex),
                    ),
                  ),
                );
              },
            ),
          ),
      ],
    );
  }
}
