import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../app_state.dart';
import '../../data/importer.dart' show isVideoPath;
import '../../data/lyrics.dart';
import '../../domain/models.dart';
import '../i18n.dart';
import '../theme.dart';
import '../widgets/lyrics_editor_dialog.dart';
import '../widgets/thumb_image.dart';
import '../widgets/checked_menu_label.dart';
import '../../playback/playback_controller.dart';

class _LyricsSettingsSortMenu extends ConsumerWidget {
  const _LyricsSettingsSortMenu({required this.sort});

  final LyricsSettingsSort sort;

  String _label(WidgetRef ref, LyricsSettingsSort value) =>
      ref.tr(switch (value) {
        LyricsSettingsSort.libraryOrder => 'manual_order',
        LyricsSettingsSort.name => 'name_order',
        LyricsSettingsSort.lyricsMissingFirst => 'lyrics_missing_first',
        LyricsSettingsSort.lyricsSetFirst => 'lyrics_set_first',
      });

  @override
  Widget build(BuildContext context, WidgetRef ref) =>
      PopupMenuButton<LyricsSettingsSort>(
        tooltip: ref.tr('sort'),
        initialValue: sort,
        onSelected: (value) =>
            ref.read(lyricsSettingsSortProvider.notifier).state = value,
        itemBuilder: (_) => [
          for (final value in LyricsSettingsSort.values)
            PopupMenuItem(
              value: value,
              child: CheckedMenuLabel(
                checked: value == sort,
                child: Text(_label(ref, value)),
              ),
            ),
        ],
        child: const Padding(
          padding: EdgeInsets.all(12),
          child: Icon(Icons.sort_rounded),
        ),
      );
}

class LyricsSettingsScreen extends ConsumerStatefulWidget {
  const LyricsSettingsScreen({super.key});

  @override
  ConsumerState<LyricsSettingsScreen> createState() =>
      _LyricsSettingsScreenState();
}

class _LyricsSettingsScreenState extends ConsumerState<LyricsSettingsScreen> {
  final _searchController = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final media = ref.watch(libraryProvider).savedMedia;
    final sort = ref.watch(lyricsSettingsSortProvider);
    final query = _query.trim().toLowerCase();
    final filtered = media.where((item) {
      if (query.isEmpty) return true;
      return item.title.toLowerCase().contains(query) ||
          (item.artist?.toLowerCase().contains(query) ?? false);
    }).toList();
    bool hasLyrics(MediaItem item) => [
      item.lyricsPath,
      item.videoLyricsPath,
      item.artworkLyricsPath,
    ].any((path) => path?.trim().isNotEmpty == true);
    if (sort != LyricsSettingsSort.libraryOrder) {
      filtered.sort((a, b) {
        if (sort == LyricsSettingsSort.name) {
          return a.title.toLowerCase().compareTo(b.title.toLowerCase());
        }
        final aHasLyrics = hasLyrics(a);
        final bHasLyrics = hasLyrics(b);
        final statusOrder = aHasLyrics == bHasLyrics
            ? 0
            : (sort == LyricsSettingsSort.lyricsMissingFirst
                  ? (aHasLyrics ? 1 : -1)
                  : (aHasLyrics ? -1 : 1));
        return statusOrder != 0
            ? statusOrder
            : a.title.toLowerCase().compareTo(b.title.toLowerCase());
      });
    }

    return Scaffold(
      appBar: AppBar(title: Text(ref.tr('lyrics_settings'))),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _searchController,
                    onChanged: (value) => setState(() => _query = value),
                    decoration: InputDecoration(
                      hintText: ref.tr('search_media'),
                      prefixIcon: const Icon(Icons.search_rounded),
                      suffixIcon: _query.isEmpty
                          ? null
                          : IconButton(
                              tooltip: ref.tr('clear'),
                              onPressed: () {
                                _searchController.clear();
                                setState(() => _query = '');
                              },
                              icon: const Icon(Icons.close_rounded),
                            ),
                    ),
                  ),
                ),
                _LyricsSettingsSortMenu(sort: sort),
              ],
            ),
          ),
          Expanded(
            child: filtered.isEmpty
                ? Center(child: Text(ref.tr('no_media')))
                : ListView.builder(
                    itemCount: filtered.length,
                    itemBuilder: (context, index) {
                      final item = filtered[index];
                      final hasSeparate = item.separateLyricsByView;
                      return ListTile(
                        leading: ThumbImage(
                          seed: item.id,
                          mediaId: item.id,
                          localPath: item.localPath,
                          imageContext: MediaImageContext.home,
                          size: 44,
                          radius: 8,
                        ),
                        title: Text(displayTitle(item.title)),
                        subtitle: Wrap(
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 5,
                          children: [
                            Icon(
                              isVideoPath(item.localPath)
                                  ? Icons.movie_outlined
                                  : Icons.graphic_eq_rounded,
                              size: 15,
                              color: themeTextSub(context),
                            ),
                            Text(
                              ref.tr(
                                isVideoPath(item.localPath)
                                    ? 'media_kind_mv'
                                    : 'media_kind_audio',
                              ),
                            ),
                            const Text('·'),
                            Text(
                              item.lyricsButtonHidden
                                  ? ref.tr('lyrics_button_hidden')
                                  : hasSeparate
                                  ? ref.tr('lyrics_separate_enabled')
                                  : item.lyricsPath == null ||
                                        item.lyricsPath!.isEmpty
                                  ? ref.tr('lyrics_not_configured')
                                  : ref.tr('lyrics_shared_enabled'),
                            ),
                          ],
                        ),
                        trailing: const Icon(Icons.chevron_right_rounded),
                        onTap: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) =>
                                LyricsMediaSettingsScreen(mediaId: item.id),
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class LyricsMediaSettingsScreen extends ConsumerStatefulWidget {
  const LyricsMediaSettingsScreen({super.key, required this.mediaId});

  final String mediaId;

  @override
  ConsumerState<LyricsMediaSettingsScreen> createState() =>
      _LyricsMediaSettingsScreenState();
}

class _LyricsMediaSettingsScreenState
    extends ConsumerState<LyricsMediaSettingsScreen> {
  final _offsetController = TextEditingController();
  final _globalShiftController = TextEditingController(text: '0.00');
  final _artworkTimingController = TextEditingController();
  final _videoTimingFromArtworkController = TextEditingController();
  PlayerViewMode _viewMode = PlayerViewMode.media;
  int? _editingOffsetFor;
  String? _pairInitializedFor;
  bool _videoTimingRelativeToArtwork = false;

  @override
  void dispose() {
    _offsetController.dispose();
    _globalShiftController.dispose();
    _artworkTimingController.dispose();
    _videoTimingFromArtworkController.dispose();
    super.dispose();
  }

  bool get _artwork => _viewMode == PlayerViewMode.image;

  void _initializeRelativeTiming(MediaItem media) {
    if (_pairInitializedFor == media.id) return;
    _pairInitializedFor = media.id;
    _videoTimingRelativeToArtwork =
        media.separateLyricsByView && !media.artworkLyricsOffsetFollowsVideo;
    final artworkOffset = media.lyricsOffsetForView(artwork: true);
    final videoOffset = media.lyricsOffsetForView(artwork: false);
    _artworkTimingController.text = (artworkOffset / 1000).toStringAsFixed(2);
    // Both fields are direct per-view lyric timing adjustments. The
    // difference is derived for alignment, rather than asking users to enter
    // a confusing relative value for only one view.
    _videoTimingFromArtworkController.text = (videoOffset / 1000)
        .toStringAsFixed(2);
  }

  Future<void> _saveRelativeTiming(MediaItem media) async {
    final artworkOffset = _parseOffset(_artworkTimingController.text);
    final videoOffset = _parseOffset(_videoTimingFromArtworkController.text);
    if (artworkOffset == null || videoOffset == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(ref.tr('invalid_lyrics_timing'))));
      return;
    }
    await ref
        .read(libraryProvider.notifier)
        .updateRelativeLyricsTiming(
          media.id,
          artworkOffsetMs: artworkOffset,
          videoOffsetFromArtworkMs: videoOffset - artworkOffset,
        );
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(ref.tr('save'))));
  }

  Future<void> _playForLyricsSync(MediaItem media) async {
    final queue = ref.read(queueProvider);
    final remaining = queue.queue.where((id) => id != media.id).toList();
    ref.read(lyricsEditorRequestProvider.notifier).state = media.id;
    ref.read(playerViewModeProvider.notifier).setEffective(_viewMode);
    await ref
        .read(libraryProvider.notifier)
        .setLyricsButtonHidden(media.id, false);
    ref.read(queueProvider.notifier).start([
      media.id,
      ...remaining,
    ], shuffle: false);
    await ref.read(engineProvider).setVideoTrackEnabled(!_artwork);
    await ref
        .read(playbackControllerProvider)
        .openCurrent(usePreferredViewMode: false);
    if (!mounted) return;
    if (!ref.read(engineProvider).snapshot.isPlaying) {
      await ref.read(engineProvider).play();
    }
    ref.read(lyricsPanelProvider.notifier).state = true;
    ref.read(queueLyricsPreferenceProvider.notifier).state =
        QueueLyricsPreference.lyrics;
    ref.read(queueVisibleProvider.notifier).state = true;
    showPlayerView(ref);
  }

  Future<void> _chooseLyrics(MediaItem media) async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['lrc', 'txt'],
      allowMultiple: false,
      withData: false,
    );
    final source = result?.files.single.path;
    if (source == null) return;
    try {
      final support = await getApplicationSupportDirectory();
      final directory = Directory('${support.path}/yureru_lyrics');
      await directory.create(recursive: true);
      final extension = source.toLowerCase().endsWith('.lrc') ? 'lrc' : 'txt';
      final path =
          '${directory.path}/${media.id}_${_artwork ? 'art' : 'video'}_${DateTime.now().microsecondsSinceEpoch}.$extension';
      await File(source).copy(path);
      await ref
          .read(libraryProvider.notifier)
          .updateMediaLyricsForView(media.id, artwork: _artwork, path: path);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${ref.tr('lyrics_load_error')}: $error')),
      );
    }
  }

  Future<String> _initialText(MediaItem media, String? path) async {
    if (path != null) {
      if (path.isEmpty) return '';
      try {
        return await File(path).readAsString();
      } catch (_) {}
    }
    if (media.separateLyricsByView) {
      // A new variant starts from the shared text, which can then be adapted.
      if (media.lyricsPath != null) {
        if (media.lyricsPath!.isEmpty) return '';
        try {
          return await File(media.lyricsPath!).readAsString();
        } catch (_) {}
      }
    }
    // The lyrics panel also discovers sidecar files next to the media. Make
    // those available to the editor so existing .lrc files can be edited.
    for (final extension in const ['lrc', 'txt']) {
      final sidecar = media.localPath.replaceFirst(
        RegExp(r'\.[^./\\]+$'),
        '.$extension',
      );
      try {
        if (await File(sidecar).exists()) {
          return await File(sidecar).readAsString();
        }
      } catch (_) {}
    }
    if (ref.read(queueProvider).currentId == media.id) {
      return await ref.read(engineProvider).readEmbeddedLyrics() ?? '';
    }
    return '';
  }

  Future<void> _editLyrics(MediaItem media, String? path) async {
    final engine = ref.read(engineProvider);
    final playbackController = ref.read(playbackControllerProvider);
    final queueNotifier = ref.read(queueProvider.notifier);
    final viewModeNotifier = ref.read(playerViewModeProvider.notifier);
    final libraryIds = ref
        .read(libraryProvider)
        .media
        .map((item) => item.id)
        .toSet();
    // Always audition the selected item from zero while syncing lyrics,
    // including audio-only files; restore the previous item on close.
    const shouldPreview = true;
    final activeQueue = ref.read(queueProvider);
    final previousQueue = activeQueue.copyWith(
      queue: List.of(activeQueue.queue),
      original: List.of(activeQueue.original),
    );
    final previousViewMode = ref.read(playerViewModeProvider);
    final previousPlayback = engine.snapshot;
    final previousMediaId = previousQueue.currentId;

    try {
      // Preview the selected MV from its beginning while editing. Keep the
      // current queue and playback snapshot so closing the editor can put the
      // user back exactly where they were listening.
      if (shouldPreview) {
        viewModeNotifier.setEffective(_viewMode);
        // Keep preview playback isolated. If it reaches the end while the
        // user is editing timestamps, it must never continue into an
        // unrelated library item.
        queueNotifier.start([media.id], shuffle: false);
        queueNotifier.setRepeat('off');
        await engine.setVideoTrackEnabled(!_artwork);
        await playbackController.openCurrent(usePreferredViewMode: false);
        await playbackController.syncCurrentViewSource();
        await engine.pause();
        await engine.seekTo(Duration.zero);
        await engine.play();
      }
      if (!mounted) return;

      final text = await _initialText(media, path);
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (_) => Dialog.fullscreen(
          child: LyricsEditorDialog(
            media: media,
            engine: engine,
            initialText: text,
            viewMode: _viewMode,
            initialSynchronized:
                path?.toLowerCase().endsWith('.lrc') == true ||
                parseLrc(text).isNotEmpty,
            onSaved: (newPath) => ref
                .read(libraryProvider.notifier)
                .updateMediaLyricsForView(
                  media.id,
                  artwork: _artwork,
                  path: newPath,
                ),
            advancedLrcTools: true,
            fullScreen: true,
            onDraftSaved: (newPath) => ref
                .read(libraryProvider.notifier)
                .updateMediaLyricsForView(
                  media.id,
                  artwork: _artwork,
                  path: newPath,
                ),
            onFinalized: () => ref
                .read(libraryProvider.notifier)
                .setLyricsEditingFinalized(media.id, true),
          ),
        ),
      );
    } finally {
      if (shouldPreview) {
        try {
          await engine.pause();
          queueNotifier.restore(previousQueue, libraryIds);
          viewModeNotifier.setEffective(previousViewMode);
          await engine.setVideoTrackEnabled(
            previousViewMode == PlayerViewMode.media,
          );
          if (previousMediaId != null) {
            await playbackController.openCurrent();
            if (previousPlayback.initialized) {
              await engine.seekTo(previousPlayback.position);
              if (previousPlayback.isPlaying) {
                await engine.play();
              } else {
                await engine.pause();
              }
            }
          }
        } catch (_) {
          // Closing the editor should remain safe even if the previous media
          // was removed or its file became unavailable during editing.
        }
      }
    }
  }

  Future<void> _chooseTranslationLyrics(MediaItem media) async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['txt'],
      allowMultiple: false,
      withData: false,
    );
    final source = result?.files.single.path;
    if (source == null) return;
    try {
      final support = await getApplicationSupportDirectory();
      final directory = Directory('${support.path}/yureru_lyrics');
      await directory.create(recursive: true);
      final path =
          '${directory.path}/${media.id}_translation_${DateTime.now().microsecondsSinceEpoch}.txt';
      await File(source).copy(path);
      await ref
          .read(libraryProvider.notifier)
          .updateTranslatedLyrics(media.id, path);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${ref.tr('lyrics_load_error')}: $error')),
      );
    }
  }

  Future<void> _editTranslationLyrics(MediaItem media) async {
    final path = media.translatedLyricsPath;
    var initialText = '';
    if (path != null) {
      try {
        initialText = await File(path).readAsString();
      } catch (_) {}
    }
    if (!mounted) return;
    Future<void> saveTranslation(String? newPath) => ref
        .read(libraryProvider.notifier)
        .updateTranslatedLyrics(media.id, newPath);
    await showDialog<void>(
      context: context,
      builder: (_) => LyricsEditorDialog(
        media: media,
        engine: ref.read(engineProvider),
        initialText: initialText,
        initialSynchronized: false,
        viewMode: _viewMode,
        onSaved: saveTranslation,
        onDraftSaved: saveTranslation,
      ),
    );
  }

  Future<void> _copyLyricsFromOtherView(
    MediaItem media,
    String? sourcePath,
  ) async {
    if (sourcePath == null) return;
    try {
      final support = await getApplicationSupportDirectory();
      final directory = Directory('${support.path}/yureru_lyrics');
      await directory.create(recursive: true);
      final extension = sourcePath.toLowerCase().endsWith('.lrc')
          ? 'lrc'
          : 'txt';
      final targetPath =
          '${directory.path}/${media.id}_${_artwork ? 'art' : 'video'}_copy_${DateTime.now().microsecondsSinceEpoch}.$extension';
      await File(sourcePath).copy(targetPath);
      await ref
          .read(libraryProvider.notifier)
          .updateMediaLyricsForView(
            media.id,
            artwork: _artwork,
            path: targetPath,
          );
      await ref
          .read(libraryProvider.notifier)
          .updateMediaLyricsOffsetForView(
            media.id,
            artwork: _artwork,
            offsetMs: media.lyricsOffsetForView(artwork: !_artwork),
          );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${ref.tr('lyrics_load_error')}: $error')),
      );
    }
  }

  Future<void> _saveOffset(MediaItem media) async {
    final offset = _parseOffset(_offsetController.text);
    if (offset == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(ref.tr('invalid_lyrics_timing'))));
      return;
    }
    await ref
        .read(libraryProvider.notifier)
        .updateMediaLyricsOffsetForView(
          media.id,
          artwork: _artwork,
          offsetMs: offset,
        );
    if (!mounted) return;
    setState(() => _editingOffsetFor = null);
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(ref.tr('save'))));
  }

  Future<void> _applyGlobalShift(MediaItem media, String? path) async {
    final seconds = double.tryParse(_globalShiftController.text.trim());
    if (seconds == null || !seconds.isFinite || path == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(ref.tr('lyrics_editor_invalid_shift'))),
      );
      return;
    }
    try {
      final source = await File(path).readAsString();
      final timestampPattern = RegExp(
        r'\[(?:(\d+):)?(\d{1,2}):(\d{2})(?:[.:](\d{1,3}))?\]',
      );
      if (!timestampPattern.hasMatch(source)) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(ref.tr('lyrics_no_timestamps_to_shift'))),
        );
        return;
      }
      final shifted = shiftLrcTimestamps(source, (seconds * 1000).round());
      final support = await getApplicationSupportDirectory();
      final directory = Directory('${support.path}/yureru_lyrics');
      await directory.create(recursive: true);
      final destination =
          '${directory.path}/${media.id}_${_artwork ? 'art' : 'video'}_shifted_${DateTime.now().microsecondsSinceEpoch}.lrc';
      await File(destination).writeAsString(shifted);
      await ref
          .read(libraryProvider.notifier)
          .updateMediaLyricsForView(
            media.id,
            artwork: _artwork,
            path: destination,
          );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(ref.tr('lyrics_global_shift_applied'))),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${ref.tr('lyrics_load_error')}: $error')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final media = ref.watch(libraryProvider).byId(widget.mediaId);
    if (media == null) {
      return Scaffold(
        appBar: AppBar(),
        body: Center(child: Text(ref.tr('not_found'))),
      );
    }
    _initializeRelativeTiming(media);
    final path = media.lyricsPathForView(artwork: _artwork);
    final offsetMs = media.lyricsOffsetForView(artwork: _artwork);
    if (_editingOffsetFor != offsetMs) {
      _editingOffsetFor = offsetMs;
      _offsetController.text = (offsetMs / 1000).toStringAsFixed(2);
    }
    final hasSeparate = media.separateLyricsByView;
    final hasOwnLyrics =
        !hasSeparate ||
        (_artwork ? media.artworkLyricsPath : media.videoLyricsPath) != null;
    final otherViewLyricsPath = media.lyricsPathForView(artwork: !_artwork);
    return Scaffold(
      appBar: AppBar(title: Text(displayTitle(media.title))),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Row(
                children: [
                  ThumbImage(
                    seed: media.id,
                    mediaId: media.id,
                    localPath: media.localPath,
                    imageContext: MediaImageContext.home,
                    size: 64,
                    radius: 10,
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          displayTitle(media.title),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            _MediaKindChip(
                              isVideo: isVideoPath(media.localPath),
                            ),
                            Chip(
                              visualDensity: VisualDensity.compact,
                              avatar: const Icon(
                                Icons.lyrics_outlined,
                                size: 16,
                              ),
                              label: Text(ref.tr('lyrics_edit')),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (media.lyricsButtonHidden)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.lyrics_outlined),
              title: Text(ref.tr('lyrics_button_hidden')),
              trailing: TextButton(
                onPressed: () => ref
                    .read(libraryProvider.notifier)
                    .setLyricsButtonHidden(media.id, false),
                child: Text(ref.tr('show_lyrics_button')),
              ),
            ),
          if (media.lyricsEditingFinalized)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.done_all_rounded),
              title: Text(ref.tr('lyrics_finalized')),
              trailing: TextButton(
                onPressed: () => ref
                    .read(libraryProvider.notifier)
                    .setLyricsEditingFinalized(media.id, false),
                child: Text(ref.tr('restore_lyrics_edit_mark')),
              ),
            ),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: Text(ref.tr('lyrics_separate_by_view')),
            subtitle: Text(ref.tr('lyrics_separate_by_view_hint')),
            value: hasSeparate,
            onChanged: (value) => ref
                .read(libraryProvider.notifier)
                .setSeparateLyricsByView(media.id, value),
          ),
          if (hasSeparate) ...[
            const SizedBox(height: 12),
            SegmentedButton<PlayerViewMode>(
              showSelectedIcon: false,
              segments: [
                ButtonSegment(
                  value: PlayerViewMode.media,
                  label: Text(ref.tr('lyrics_for_video')),
                  icon: const Icon(Icons.smart_display_outlined),
                ),
                ButtonSegment(
                  value: PlayerViewMode.image,
                  label: Text(ref.tr('lyrics_for_artwork')),
                  icon: const Icon(Icons.album_outlined),
                ),
              ],
              selected: {_viewMode},
              onSelectionChanged: (selection) => setState(() {
                _viewMode = selection.single;
                _editingOffsetFor = null;
              }),
            ),
            const SizedBox(height: 12),
            if (!hasOwnLyrics && media.lyricsPath?.isNotEmpty == true)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text(ref.tr('lyrics_uses_shared_fallback')),
              ),
          ],
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    ref.tr('translated_lyrics'),
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    media.translatedLyricsPath == null
                        ? ref.tr('translated_lyrics_optional_hint')
                        : media.translatedLyricsPath!
                              .split(Platform.pathSeparator)
                              .last,
                    style: TextStyle(color: themeTextSub(context)),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        onPressed: () => _chooseTranslationLyrics(media),
                        icon: const Icon(Icons.file_open_rounded),
                        label: Text(ref.tr('choose_translation_lyrics')),
                      ),
                      if (media.translatedLyricsPath != null) ...[
                        OutlinedButton.icon(
                          onPressed: () => _editTranslationLyrics(media),
                          icon: const Icon(Icons.edit_note_rounded),
                          label: Text(ref.tr('edit_translation_lyrics')),
                        ),
                        TextButton.icon(
                          onPressed: () => ref
                              .read(libraryProvider.notifier)
                              .updateTranslatedLyrics(media.id, null),
                          icon: const Icon(Icons.delete_outline_rounded),
                          label: Text(ref.tr('remove_translation_lyrics')),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    hasSeparate
                        ? ref.tr(
                            _artwork
                                ? 'lyrics_for_artwork'
                                : 'lyrics_for_video',
                          )
                        : ref.tr('lyrics_shared'),
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    path == null || path.isEmpty
                        ? ref.tr('lyrics_not_configured')
                        : path.split(Platform.pathSeparator).last,
                    style: TextStyle(color: themeTextSub(context)),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (hasSeparate &&
                      otherViewLyricsPath != null &&
                      otherViewLyricsPath.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    OutlinedButton.icon(
                      onPressed: () =>
                          _copyLyricsFromOtherView(media, otherViewLyricsPath),
                      icon: const Icon(Icons.copy_all_rounded),
                      label: Text(
                        ref.tr(
                          _artwork
                              ? 'copy_video_lyrics_to_artwork'
                              : 'copy_artwork_lyrics_to_video',
                        ),
                      ),
                    ),
                  ],
                  if (path?.toLowerCase().endsWith('.lrc') == true) ...[
                    const SizedBox(height: 18),
                    Text(
                      ref.tr('lyrics_global_shift'),
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      ref.tr('lyrics_global_shift_hint'),
                      style: TextStyle(
                        color: themeTextSub(context),
                        fontSize: 12,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _globalShiftController,
                            keyboardType: const TextInputType.numberWithOptions(
                              decimal: true,
                              signed: true,
                            ),
                            decoration: InputDecoration(
                              labelText: ref.tr('lyrics_editor_global_shift'),
                              suffixText: ref.tr('seconds_short'),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton(
                          onPressed: () => _applyGlobalShift(media, path),
                          child: Text(ref.tr('lyrics_editor_apply_shift')),
                        ),
                      ],
                    ),
                  ],
                  if (isVideoPath(media.localPath)) ...[
                    const SizedBox(height: 16),
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: Text(ref.tr('video_timing_relative_to_artwork')),
                      value: _videoTimingRelativeToArtwork,
                      onChanged: (value) async {
                        setState(() => _videoTimingRelativeToArtwork = value);
                        if (!value) {
                          await ref
                              .read(libraryProvider.notifier)
                              .setArtworkLyricsOffsetFollowsVideo(
                                media.id,
                                true,
                              );
                        }
                      },
                    ),
                  ],
                  if (_videoTimingRelativeToArtwork &&
                      isVideoPath(media.localPath)) ...[
                    TextField(
                      controller: _artworkTimingController,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                        signed: true,
                      ),
                      decoration: InputDecoration(
                        labelText: ref.tr('lyrics_timing_for_artwork'),
                        suffixText: ref.tr('seconds_short'),
                      ),
                      onChanged: (_) => setState(() {}),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _videoTimingFromArtworkController,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                        signed: true,
                      ),
                      decoration: InputDecoration(
                        labelText: ref.tr('lyrics_timing_for_video'),
                        suffixText: ref.tr('seconds_short'),
                      ),
                      onChanged: (_) => setState(() {}),
                    ),
                    const SizedBox(height: 5),
                    Text(
                      ref.tr('video_timing_from_artwork_hint'),
                      style: TextStyle(
                        color: themeTextSub(context),
                        fontSize: 12,
                      ),
                    ),
                    Builder(
                      builder: (context) {
                        final artworkMs = _parseOffset(
                          _artworkTimingController.text,
                        );
                        final videoMs = _parseOffset(
                          _videoTimingFromArtworkController.text,
                        );
                        if (artworkMs == null || videoMs == null) {
                          return const SizedBox.shrink();
                        }
                        final difference = (videoMs - artworkMs) / 1000;
                        final sign = difference > 0 ? '+' : '';
                        return Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            '${ref.tr('lyrics_timing_difference')}: $sign${difference.toStringAsFixed(2)} ${ref.tr('seconds_short')}',
                            style: Theme.of(context).textTheme.labelLarge,
                          ),
                        );
                      },
                    ),
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerRight,
                      child: FilledButton.icon(
                        onPressed: () => _saveRelativeTiming(media),
                        icon: const Icon(Icons.check_rounded),
                        label: Text(ref.tr('save')),
                      ),
                    ),
                  ] else ...[
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _offsetController,
                            keyboardType: const TextInputType.numberWithOptions(
                              decimal: true,
                              signed: true,
                            ),
                            decoration: InputDecoration(
                              labelText: ref.tr('lyrics_timing'),
                              hintText: '0.00',
                            ),
                            onSubmitted: (_) => _saveOffset(media),
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton.filledTonal(
                          tooltip: ref.tr('save'),
                          onPressed: () => _saveOffset(media),
                          icon: const Icon(Icons.check_rounded),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      ref.tr('lyrics_timing_hint'),
                      style: TextStyle(
                        color: themeTextSub(context),
                        fontSize: 12,
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.tonalIcon(
                        onPressed: () => _playForLyricsSync(media),
                        icon: const Icon(Icons.play_circle_outline_rounded),
                        label: Text(ref.tr('lyrics_sync_while_playing')),
                      ),
                      FilledButton.icon(
                        onPressed: () => _editLyrics(media, path),
                        icon: const Icon(Icons.edit_note_rounded),
                        label: Text(ref.tr('lyrics_editor_title')),
                      ),
                      OutlinedButton.icon(
                        onPressed: () => _chooseLyrics(media),
                        icon: const Icon(Icons.file_open_rounded),
                        label: Text(ref.tr('choose_lrc')),
                      ),
                      if (path != null)
                        TextButton.icon(
                          onPressed: () => ref
                              .read(libraryProvider.notifier)
                              .updateMediaLyricsForView(
                                media.id,
                                artwork: _artwork,
                                path: null,
                              ),
                          icon: const Icon(Icons.delete_outline_rounded),
                          label: Text(ref.tr('remove_lyrics')),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          if (hasSeparate) ...[
            const SizedBox(height: 12),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.library_music_outlined),
              title: Text(ref.tr('lyrics_shared')),
              subtitle: Text(
                media.lyricsPath == null || media.lyricsPath!.isEmpty
                    ? ref.tr('lyrics_not_configured')
                    : media.lyricsPath!.split(Platform.pathSeparator).last,
              ),
              trailing: Text(ref.tr('lyrics_fallback')),
              onTap: () => setState(() {
                ref
                    .read(libraryProvider.notifier)
                    .setSeparateLyricsByView(media.id, false);
                _viewMode = PlayerViewMode.media;
                _editingOffsetFor = null;
              }),
            ),
          ],
        ],
      ),
    );
  }
}

class _MediaKindChip extends ConsumerWidget {
  const _MediaKindChip({required this.isVideo});

  final bool isVideo;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Chip(
    visualDensity: VisualDensity.compact,
    avatar: Icon(
      isVideo ? Icons.movie_outlined : Icons.graphic_eq_rounded,
      size: 16,
    ),
    label: Text(ref.tr(isVideo ? 'media_kind_mv' : 'media_kind_audio')),
  );
}

int? _parseOffset(String input) {
  final value = input.trim();
  if (value.contains(':')) {
    final parts = value.split(':');
    if (parts.length != 2) return null;
    final minutes = int.tryParse(parts[0]);
    final seconds = double.tryParse(parts[1]);
    if (minutes == null || seconds == null || seconds < 0 || seconds >= 60) {
      return null;
    }
    return ((minutes * 60 + seconds) * 1000).round();
  }
  final seconds = double.tryParse(value);
  if (seconds == null || !seconds.isFinite) return null;
  return (seconds * 1000).round();
}
