import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app_state.dart';
import '../../playback/playback_controller.dart';
import '../i18n.dart';
import 'app_svg_icon.dart';

/// More-actions menu shared by playlist cards and playlist rows.
class PlaylistActionsMenu extends ConsumerWidget {
  const PlaylistActionsMenu({
    super.key,
    required this.playlistId,
    required this.mediaIds,
    this.backgroundColor,
    this.iconColor,
    this.allowManualReorder = false,
  });

  final String playlistId;
  final List<String> mediaIds;
  final Color? backgroundColor;
  final Color? iconColor;
  final bool allowManualReorder;

  void _select(BuildContext context, WidgetRef ref, String action) {
    final queue = ref.read(queueProvider.notifier);
    switch (action) {
      case 'play':
        showPlayerView(ref);
        unawaited(
          ref
              .read(playbackControllerProvider)
              .startPlaylist(playlistId, shuffle: false),
        );
      case 'shuffle':
        showPlayerView(ref);
        unawaited(
          ref
              .read(playbackControllerProvider)
              .startPlaylist(playlistId, shuffle: true),
        );
      case 'play_next':
        for (final id in mediaIds.reversed) {
          queue.playNext(id);
        }
        _showAddedMessage(context, ref, 'playlist_added_next');
      case 'add_to_queue':
        for (final id in mediaIds) {
          queue.append(id);
        }
        _showAddedMessage(context, ref, 'playlist_added_queue');
      case 'move_up':
      case 'move_down':
        final playlists = ref.read(libraryProvider).playlists;
        final index = playlists.indexWhere((item) => item.id == playlistId);
        final target = index + (action == 'move_up' ? -1 : 1);
        if (index >= 0 && target >= 0 && target < playlists.length) {
          unawaited(
            ref.read(libraryProvider.notifier).reorderPlaylists(index, target),
          );
        }
    }
  }

  void _showAddedMessage(BuildContext context, WidgetRef ref, String key) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(ref.tr(key)),
          duration: const Duration(seconds: 2),
        ),
      );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) => PopupMenuButton<String>(
    enabled: mediaIds.isNotEmpty || allowManualReorder,
    tooltip: ref.tr('menu'),
    padding: EdgeInsets.zero,
    onSelected: (action) => _select(context, ref, action),
    itemBuilder: (context) => [
      PopupMenuItem(
        value: 'play',
        child: _item(Icons.play_arrow_rounded, ref.tr('play')),
      ),
      PopupMenuItem(
        value: 'play_next',
        child: _item(null, ref.tr('add_next'), svgAsset: 'play_next'),
      ),
      PopupMenuItem(
        value: 'add_to_queue',
        child: _item(null, ref.tr('add_queue'), svgAsset: 'queue_add'),
      ),
      PopupMenuItem(
        value: 'shuffle',
        child: _item(Icons.shuffle_rounded, ref.tr('shuffle')),
      ),
      if (allowManualReorder) ...[
        const PopupMenuDivider(),
        if (ref
                .read(libraryProvider)
                .playlists
                .indexWhere((item) => item.id == playlistId) >
            0)
          PopupMenuItem(
            value: 'move_up',
            child: _item(
              Icons.arrow_upward_rounded,
              ref.tr('move_playlist_up'),
            ),
          ),
        if (ref
                .read(libraryProvider)
                .playlists
                .indexWhere((item) => item.id == playlistId) <
            ref.read(libraryProvider).playlists.length - 1)
          PopupMenuItem(
            value: 'move_down',
            child: _item(
              Icons.arrow_downward_rounded,
              ref.tr('move_playlist_down'),
            ),
          ),
      ],
    ],
    child: Material(
      color: backgroundColor ?? Colors.transparent,
      shape: const CircleBorder(),
      child: SizedBox(
        width: 40,
        height: 40,
        child: Icon(
          Icons.more_vert_rounded,
          color: iconColor ?? Theme.of(context).iconTheme.color,
        ),
      ),
    ),
  );

  Widget _item(IconData? icon, String label, {String? svgAsset}) => Row(
    children: [
      if (svgAsset != null)
        AppSvgIcon(svgAsset, size: 20)
      else
        Icon(icon, size: 20),
      const SizedBox(width: 12),
      Text(label),
    ],
  );
}
