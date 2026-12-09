import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../app_state.dart';
import '../../domain/models.dart';
import '../../playback/playback_controller.dart';
import '../i18n.dart';
import '../nav.dart';
import '../theme.dart';
import 'thumb_image.dart';
import 'temporary_space_drop_target.dart';
import 'yureru_logo.dart';

/// Left sidebar: logo, navigation, and playlist list with a small "+" button
/// (playlist creation only — media import lives exclusively in Settings).
class Sidebar extends ConsumerWidget {
  /// The transport bar is shown while browsing and hidden in the full player,
  /// which changes the sidebar's available height. Keep the Space panel at a
  /// fixed height so only its bottom edge follows the sidebar.
  static const double _spacePanelHeight = 140;

  final double width;
  final Nav nav;
  final String? detailPlaylistId;
  final bool viewingPlayer;
  final bool ambient;
  final bool showBrandHeader;
  final double brandHeaderLeadingInset;
  final ValueChanged<Nav> onNav;
  final ValueChanged<String> onPlaylist;
  final VoidCallback? onLogoHome;
  final VoidCallback? onOpenSpace;
  const Sidebar({
    super.key,
    this.width = 248,
    required this.nav,
    required this.detailPlaylistId,
    this.viewingPlayer = false,
    this.ambient = false,
    this.showBrandHeader = true,
    this.brandHeaderLeadingInset = 0,
    required this.onNav,
    required this.onPlaylist,
    this.onLogoHome,
    this.onOpenSpace,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final lib = ref.watch(libraryProvider);
    final collapsed = ref.watch(sidebarCollapsedProvider);
    final playlists = lib.playlists;
    final panelColor = themePanel(context);
    if (collapsed) {
      return _rail(context, ref, panelColor: panelColor, ambient: ambient);
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        // Keep this panel a constant size across player/browse transitions;
        // only guard against a sidebar too short to fit half of it.
        final spaceHeight = _spacePanelHeight
            .clamp(0.0, constraints.maxHeight * 0.5)
            .toDouble();
        return Container(
          width: width,
          // The shell draws the sidebar divider above this panel so it cannot
          // be hidden by the panel surface or its shadow.
          decoration: BoxDecoration(
            color: ambient ? panelColor.withValues(alpha: 0.20) : panelColor,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (showBrandHeader) ...[
                const SizedBox(height: 20),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Row(
                    children: [
                      Expanded(
                        child: InkWell(
                          borderRadius: BorderRadius.circular(10),
                          onTap: onLogoHome,
                          child: const YureruBrandHeader(iconSize: 32),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 24),
              ] else ...[
                // Keep clear space for the shell's foreground Yureru wordmark.
                const SizedBox(height: 64),
              ],
              _NavItem(
                icon: Icons.home_rounded,
                label: ref.tr('library'),
                selected:
                    nav == Nav.library &&
                    detailPlaylistId == null &&
                    !viewingPlayer,
                onTap: () => onNav(Nav.library),
              ),
              _NavItem(
                icon: Icons.playlist_play_rounded,
                label: ref.tr('playlists'),
                selected:
                    nav == Nav.playlists &&
                    detailPlaylistId == null &&
                    !viewingPlayer,
                onTap: () => onNav(Nav.playlists),
              ),
              _NavItem(
                icon: Icons.video_library_rounded,
                label: ref.tr('all_videos'),
                selected: nav == Nav.videos && !viewingPlayer,
                onTap: () => onNav(Nav.videos),
              ),
              _NavItem(
                icon: Icons.settings_rounded,
                label: ref.tr('settings'),
                selected: nav == Nav.settings && !viewingPlayer,
                onTap: () => onNav(Nav.settings),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                child: Divider(
                  height: 1,
                  color: ambient ? Colors.transparent : null,
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Row(
                  children: [
                    SizedBox(width: brandHeaderLeadingInset),
                    Expanded(
                      child: Text(
                        ref.tr('playlists'),
                        style: TextStyle(
                          color: themeTextSub(context),
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.add, size: 20),
                      tooltip: ref.tr('new_playlist'),
                      visualDensity: VisualDensity.compact,
                      onPressed: () => _newPlaylist(context, ref),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: playlists.isEmpty
                    ? Padding(
                        padding: EdgeInsets.symmetric(horizontal: 16),
                        child: Text(
                          ref.tr('empty_playlist'),
                          style: TextStyle(
                            color: themeTextSub(context),
                            fontSize: 12,
                          ),
                        ),
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        itemCount: playlists.length,
                        itemBuilder: (c, i) {
                          final pl = playlists[i];
                          final first = pl.mediaIds.isEmpty
                              ? null
                              : lib.byId(pl.mediaIds.first);
                          return _PlaylistItem(
                            title: pl.name,
                            maxTitleWidth: (width - 102).clamp(96.0, width),
                            count: pl.mediaIds.length,
                            countLabel: ref.tracksCount(pl.mediaIds.length),
                            seed: pl.id,
                            thumbMediaId: first?.id,
                            thumbPath: first?.localPath,
                            playlistId: pl.id,
                            selected:
                                detailPlaylistId == pl.id && !viewingPlayer,
                            onTap: () => onPlaylist(pl.id),
                          );
                        },
                      ),
              ),
              _TemporarySpacePanel(height: spaceHeight, onOpen: onOpenSpace),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }

  /// Collapsed icon rail (labels + playlist list hidden).
  Widget _rail(
    BuildContext context,
    WidgetRef ref, {
    required Color panelColor,
    required bool ambient,
  }) {
    bool sel(bool v) => v && !viewingPlayer;
    final library = ref.watch(libraryProvider);
    final temporarySpaceCount = ref
        .watch(temporarySpaceProvider)
        .where((id) => library.byId(id) != null)
        .length;
    final panel = Container(
      width: 76,
      color: ambient ? panelColor.withValues(alpha: 0.20) : panelColor,
      child: Column(
        children: [
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              _LogoButton(onTap: onLogoHome, tooltip: ref.tr('library')),
            ],
          ),
          const SizedBox(height: 20),
          _RailButton(
            icon: Icons.home_rounded,
            tooltip: ref.tr('library'),
            selected: sel(nav == Nav.library && detailPlaylistId == null),
            onTap: () => onNav(Nav.library),
          ),
          _RailButton(
            icon: Icons.playlist_play_rounded,
            tooltip: ref.tr('playlists'),
            selected: sel(nav == Nav.playlists && detailPlaylistId == null),
            onTap: () => onNav(Nav.playlists),
          ),
          _RailButton(
            icon: Icons.video_library_rounded,
            tooltip: ref.tr('all_videos'),
            selected: sel(nav == Nav.videos),
            onTap: () => onNav(Nav.videos),
          ),
          _RailButton(
            icon: Icons.settings_rounded,
            tooltip: ref.tr('settings'),
            selected: sel(nav == Nav.settings),
            onTap: () => onNav(Nav.settings),
          ),
          const SizedBox(height: 8),
          IconButton(
            icon: const Icon(Icons.add, size: 20),
            tooltip: ref.tr('new_playlist'),
            visualDensity: VisualDensity.compact,
            onPressed: () => _newPlaylist(ref.context, ref),
          ),
          const Spacer(),
          TemporarySpaceDropTarget(
            child: _RailButton(
              icon: Icons.space_dashboard_outlined,
              tooltip: '${ref.tr('temporary_space')} · $temporarySpaceCount',
              selected: false,
              onTap: () =>
                  ref.read(sidebarCollapsedProvider.notifier).state = false,
            ),
          ),
          const SizedBox(height: 10),
        ],
      ),
    );
    return panel;
  }

  Future<void> _newPlaylist(BuildContext context, WidgetRef ref) async {
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (_) => AlertDialog(
        title: Text(ref.tr('create_playlist')),
        content: TextField(
          controller: ctrl,
          decoration: InputDecoration(hintText: ref.tr('playlist_name')),
          autofocus: true,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(ref.tr('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, ctrl.text),
            child: Text(ref.tr('create')),
          ),
        ],
      ),
    );
    if (name != null && name.trim().isNotEmpty) {
      await ref.read(libraryProvider.notifier).createPlaylist(name.trim());
    }
  }
}

class _TemporarySpacePanel extends ConsumerWidget {
  const _TemporarySpacePanel({required this.height, this.onOpen});

  final double height;
  final VoidCallback? onOpen;

  Future<void> _play(WidgetRef ref, List<String> ids, [int startAt = 0]) async {
    if (ids.isEmpty) return;
    final queue = ref.read(queueProvider.notifier);
    queue.start(ids, shuffle: false, temporarySpace: true);
    queue.jumpTo(startAt);
    showPlayerView(ref);
    await ref.read(playbackControllerProvider).openCurrent();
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
    final dark = Theme.of(context).brightness == Brightness.dark;
    return DragTarget<List<String>>(
      onWillAcceptWithDetails: (details) => details.data.isNotEmpty,
      onAcceptWithDetails: (details) {
        final next = [...ids];
        for (final id in details.data) {
          if (library.byId(id) != null) next.add(id);
        }
        ref.read(temporarySpaceProvider.notifier).state = next;
      },
      builder: (context, candidates, rejected) {
        final accepting = candidates.isNotEmpty;
        return Container(
          height: height,
          margin: const EdgeInsets.fromLTRB(10, 4, 10, 4),
          padding: const EdgeInsets.fromLTRB(10, 7, 8, 8),
          decoration: BoxDecoration(
            color: accepting
                ? themeAccent(context).withValues(alpha: 0.16)
                : dark
                ? Colors.white.withValues(alpha: 0.045)
                : Colors.black.withValues(alpha: 0.035),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: accepting ? themeAccent(context) : themeBorder(context),
              width: accepting ? 1.5 : 1,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: InkWell(
                      onTap: onOpen,
                      borderRadius: BorderRadius.circular(8),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 3),
                        child: Row(
                          children: [
                            Icon(
                              Icons.space_dashboard_outlined,
                              size: 17,
                              color: themeTextSub(context),
                            ),
                            const SizedBox(width: 7),
                            Expanded(
                              child: Text(
                                '${ref.tr('temporary_space')} · ${items.length}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: themeTextPrimary(context),
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: ref.tr('clear_temporary_space'),
                    visualDensity: VisualDensity.compact,
                    iconSize: 17,
                    onPressed: ids.isEmpty
                        ? null
                        : () =>
                              ref.read(temporarySpaceProvider.notifier).state =
                                  const [],
                    icon: const Icon(Icons.delete_sweep_outlined),
                  ),
                ],
              ),
              const Divider(height: 5),
              Expanded(
                child: items.isEmpty
                    ? Center(
                        child: InkWell(
                          onTap: onOpen,
                          child: Padding(
                            padding: const EdgeInsets.all(4),
                            child: Text(
                              ref.tr('temporary_space_hint'),
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: themeTextSub(context),
                                fontSize: 11,
                                height: 1.25,
                              ),
                            ),
                          ),
                        ),
                      )
                    : ListView.builder(
                        padding: EdgeInsets.zero,
                        itemCount: items.length,
                        itemBuilder: (context, index) {
                          final entry = entries[index];
                          final media = entry.media;
                          return SizedBox(
                            height: 38,
                            child: Row(
                              children: [
                                Expanded(
                                  child: InkWell(
                                    onTap: () => unawaited(
                                      _play(
                                        ref,
                                        items.map((item) => item.id).toList(),
                                        index,
                                      ),
                                    ),
                                    borderRadius: BorderRadius.circular(6),
                                    child: Row(
                                      children: [
                                        ThumbImage(
                                          seed: media.id,
                                          mediaId: media.id,
                                          localPath: media.localPath,
                                          size: 30,
                                          radius: 5,
                                        ),
                                        const SizedBox(width: 7),
                                        Expanded(
                                          child: Text(
                                            displayTitle(media.title),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: themeTextPrimary(context),
                                              fontSize: 11,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                                const Spacer(),
                                IconButton(
                                  tooltip: ref.tr(
                                    'remove_from_temporary_space',
                                  ),
                                  visualDensity: VisualDensity.compact,
                                  iconSize: 15,
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints.tightFor(
                                    width: 24,
                                    height: 30,
                                  ),
                                  onPressed: () {
                                    final next = [...ids]
                                      ..removeAt(entry.sourceIndex);
                                    ref
                                            .read(
                                              temporarySpaceProvider.notifier,
                                            )
                                            .state =
                                        next;
                                  },
                                  icon: const Icon(Icons.close_rounded),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
              ),
              const SizedBox(height: 5),
              FilledButton.tonalIcon(
                onPressed: items.isEmpty
                    ? null
                    : () => unawaited(
                        _play(ref, items.map((item) => item.id).toList()),
                      ),
                icon: const Icon(Icons.play_arrow_rounded, size: 17),
                label: Text(ref.tr('play_temporary_space')),
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(30),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  textStyle: const TextStyle(fontSize: 11),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _LogoButton extends StatelessWidget {
  final VoidCallback? onTap;
  final String tooltip;
  const _LogoButton({this.onTap, required this.tooltip});

  @override
  Widget build(BuildContext context) {
    // Use the theme-neutral vector mark in the app chrome. The raster app icon
    // has a baked-in black square, which looks like a stray dark tile in light
    // mode and an overly heavy block in the compact rail.
    const logo = YureruMark(size: 40);
    if (onTap == null) return logo;
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Tooltip(message: tooltip, child: logo),
    );
  }
}

class _RailButton extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final bool selected;
  final VoidCallback onTap;
  const _RailButton({
    required this.icon,
    required this.tooltip,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Material(
        color: selected
            ? (isDark ? themeCardHover(context) : const Color(0xFFE1E2E6))
            : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(10),
          child: Tooltip(
            message: tooltip,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Icon(
                icon,
                size: 22,
                color: selected
                    ? (isDark ? themeAccentHighlight(context) : Colors.black87)
                    : (isDark ? kTextSub : Colors.black54),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _NavItem extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;
  const _NavItem({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        decoration: BoxDecoration(
          color: selected
              ? (isDark ? themeCardHover(context) : const Color(0xFFE1E2E6))
              : Colors.transparent,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(12),
            hoverColor: isDark
                ? Colors.white.withValues(alpha: 0.06)
                : Colors.black.withValues(alpha: 0.04),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                children: [
                  // Active Pill Indicator Bar
                  AnimatedContainer(
                    duration: const Duration(milliseconds: 160),
                    width: 3.5,
                    height: selected ? 18 : 0,
                    decoration: BoxDecoration(
                      color: theme.colorScheme.primary,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                  SizedBox(width: selected ? 10 : 13.5),
                  Icon(
                    icon,
                    size: 22,
                    color: selected
                        ? theme.colorScheme.onSurface
                        : theme.colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      label,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: selected
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: selected
                            ? theme.colorScheme.onSurface
                            : theme.colorScheme.onSurfaceVariant,
                        letterSpacing: -0.2,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PlaylistItem extends StatelessWidget {
  final String title;
  final double maxTitleWidth;
  final int count;
  final String countLabel;
  final String seed;
  final String? thumbMediaId;
  final String? thumbPath;
  final String playlistId;
  final bool selected;
  final VoidCallback onTap;
  const _PlaylistItem({
    required this.title,
    required this.maxTitleWidth,
    required this.count,
    required this.countLabel,
    required this.seed,
    this.thumbMediaId,
    this.thumbPath,
    required this.playlistId,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        decoration: BoxDecoration(
          color: selected
              ? (isDark
                    ? Colors.white.withValues(alpha: 0.1)
                    : Colors.black.withValues(alpha: 0.06))
              : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(10),
            hoverColor: isDark
                ? Colors.white.withValues(alpha: 0.05)
                : Colors.black.withValues(alpha: 0.04),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(6),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.3),
                          blurRadius: 4,
                          offset: const Offset(0, 2),
                        ),
                      ],
                    ),
                    child: ThumbImage(
                      seed: seed,
                      mediaId: thumbMediaId,
                      localPath: thumbPath,
                      imageContext: MediaImageContext.playlist,
                      playlistId: playlistId,
                      playlistCover: true,
                      size: 38,
                      radius: 6,
                    ),
                  ),
                  const SizedBox(width: 12),
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: maxTitleWidth),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          displayTitle(title),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: selected
                                ? FontWeight.w700
                                : FontWeight.w500,
                            color: selected
                                ? (isDark ? Colors.white : Colors.black)
                                : (isDark ? kTextPrimary : Colors.black87),
                          ),
                        ),
                        const SizedBox(height: 1),
                        Text(
                          countLabel,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: isDark ? kTextMuted : Colors.black45,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
