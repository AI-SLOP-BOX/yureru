import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';

import '../../app_state.dart';
import '../../data/importer.dart';
import '../../domain/models.dart';
import '../../domain/creator_names.dart';
import '../../playback/playback_engine.dart';
import '../../playback/playback_controller.dart';
import '../i18n.dart';
import '../theme.dart';
import '../widgets/lyrics_editor_dialog.dart';
import '../widgets/metadata_fields.dart';
import '../widgets/sync_position_editor.dart';

Future<void> showMediaMetadataEditor(
  BuildContext context,
  WidgetRef ref,
  MediaItem media, {
  bool focusCreator = false,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  final languageCode = ref.read(activeLanguageCodeProvider);
  String tr(String key) => translate(key, languageCode);
  final titleController = TextEditingController(text: media.title);
  final artistController = TextEditingController(text: media.artist ?? '');
  final albumController = TextEditingController(text: media.album ?? '');
  final albumArtistController = TextEditingController(
    text: media.albumArtist ?? '',
  );
  final discController = TextEditingController(
    text: media.discNumber?.toString() ?? '',
  );
  final trackController = TextEditingController(
    text: media.trackNumber?.toString() ?? '',
  );
  final lyricsOffsetController = TextEditingController(
    text: _formatLyricsOffset(media.lyricsOffsetMs),
  );
  final videoLyricsOffsetController = TextEditingController(
    text: _formatLyricsOffset(media.lyricsOffsetForView(artwork: false)),
  );
  final artworkLyricsOffsetController = TextEditingController(
    text: _formatLyricsOffset(media.lyricsOffsetForView(artwork: true)),
  );
  final artworkAudioOffsetController = TextEditingController(
    text: _formatLyricsOffset(media.artworkAudioOffsetMs),
  );
  final artworkAudioEndController = TextEditingController(
    text: media.artworkAudioEndMs > 0
        ? _formatLyricsOffset(media.artworkAudioEndMs)
        : '',
  );
  final videoSyncPositionController = TextEditingController(
    text: _formatSyncPosition(media.videoSyncPositionMs),
  );
  final artworkSyncPositionController = TextEditingController(
    text: _formatSyncPosition(media.artworkSyncPositionMs),
  );
  final videoSyncDelayController = TextEditingController(
    text: _formatLyricsOffset(
      media.videoSyncPositionMs - media.artworkSyncPositionMs,
    ),
  );
  final videoLyricsOffsetFromArtworkController = TextEditingController(
    text: _formatLyricsOffset(
      media.lyricsOffsetForView(artwork: false) -
          media.lyricsOffsetForView(artwork: true),
    ),
  );
  var separateLyricsByView = media.separateLyricsByView;
  var viewAvailability = media.viewAvailability;
  var viewSyncEnabled = media.viewSyncEnabled;
  var artworkLyricsOffsetFollowsVideo = media.artworkLyricsOffsetFollowsVideo;
  var videoLyricsTimingRelativeToArtwork =
      media.separateLyricsByView && !media.artworkLyricsOffsetFollowsVideo;
  String? artworkAudioMediaId = media.artworkAudioMediaId;
  String? artworkAudioPath = media.artworkAudioPath;
  String? selectedArtworkAudioPath;
  var clearArtworkAudio = false;
  if (!ref
      .read(libraryProvider)
      .savedMedia
      .any((item) => item.id == artworkAudioMediaId)) {
    artworkAudioMediaId = null;
  }
  String? selectedArtworkPath;
  var clearArtwork = false;
  String? selectedThumbnailPath;
  var clearThumbnail = false;
  String? pendingArtworkPath;
  var pendingClearArtwork = false;
  String? pendingThumbnailPath;
  var pendingClearThumbnail = false;
  var timingPreviewActive = false;
  QueueState? queueBeforeTimingPreview;
  PlayerViewMode? viewBeforeTimingPreview;
  PlaybackSnapshot? playbackBeforeTimingPreview;
  var editLyricsAfterClose = false;
  var creatorWasEdited = false;
  final creatorFieldKey = GlobalKey<CreatorNamesFieldState>();
  final creatorSuggestions = uniqueCreatorNames(
    ref.read(libraryProvider).savedMedia.map((item) => item.artist),
  );
  var deleteMediaAfterClose = false;
  DialogRoute<bool>? dialogRoute;
  final allowDialogPop = ValueNotifier(false);
  Future<void> Function()? saveAndCloseDialog;

  bool hasUnsavedChanges() =>
      titleController.text != media.title ||
      artistController.text != (media.artist ?? '') ||
      creatorFieldKey.currentState?.hasPendingInput == true ||
      albumController.text != (media.album ?? '') ||
      albumArtistController.text != (media.albumArtist ?? '') ||
      discController.text != (media.discNumber?.toString() ?? '') ||
      trackController.text != (media.trackNumber?.toString() ?? '') ||
      lyricsOffsetController.text !=
          _formatLyricsOffset(media.lyricsOffsetMs) ||
      videoLyricsOffsetController.text !=
          _formatLyricsOffset(media.lyricsOffsetForView(artwork: false)) ||
      artworkLyricsOffsetController.text !=
          _formatLyricsOffset(media.lyricsOffsetForView(artwork: true)) ||
      artworkAudioOffsetController.text !=
          _formatLyricsOffset(media.artworkAudioOffsetMs) ||
      artworkAudioEndController.text !=
          (media.artworkAudioEndMs > 0
              ? _formatLyricsOffset(media.artworkAudioEndMs)
              : '') ||
      videoSyncPositionController.text !=
          _formatSyncPosition(media.videoSyncPositionMs) ||
      artworkSyncPositionController.text !=
          _formatSyncPosition(media.artworkSyncPositionMs) ||
      videoSyncDelayController.text !=
          _formatLyricsOffset(
            media.videoSyncPositionMs - media.artworkSyncPositionMs,
          ) ||
      viewSyncEnabled != media.viewSyncEnabled ||
      videoLyricsOffsetFromArtworkController.text !=
          _formatLyricsOffset(
            media.lyricsOffsetForView(artwork: false) -
                media.lyricsOffsetForView(artwork: true),
          ) ||
      separateLyricsByView != media.separateLyricsByView ||
      viewAvailability != media.viewAvailability ||
      artworkLyricsOffsetFollowsVideo !=
          media.artworkLyricsOffsetFollowsVideo ||
      videoLyricsTimingRelativeToArtwork !=
          (media.separateLyricsByView &&
              !media.artworkLyricsOffsetFollowsVideo) ||
      artworkAudioMediaId != media.artworkAudioMediaId ||
      artworkAudioPath != media.artworkAudioPath ||
      selectedArtworkAudioPath != null ||
      clearArtworkAudio ||
      selectedArtworkPath != null ||
      clearArtwork ||
      pendingArtworkPath != null ||
      pendingClearArtwork ||
      selectedThumbnailPath != null ||
      clearThumbnail ||
      pendingThumbnailPath != null ||
      pendingClearThumbnail;

  Future<void> closeDialogRoute(
    BuildContext dialogContext, {
    required bool result,
  }) async {
    allowDialogPop.value = true;
    await WidgetsBinding.instance.endOfFrame;
    if (dialogContext.mounted && dialogRoute?.isActive == true) {
      Navigator.of(dialogContext, rootNavigator: true).pop(result);
    }
  }

  Future<void> requestDialogClose(
    BuildContext dialogContext, {
    bool openLyrics = false,
    bool autoSave = false,
  }) async {
    if (autoSave) {
      await saveAndCloseDialog?.call();
      return;
    }
    if (hasUnsavedChanges()) {
      final discard = await showDialog<bool>(
        context: dialogContext,
        barrierDismissible: false,
        builder: (confirmContext) => AlertDialog(
          title: Text(tr('unsaved_changes_title')),
          content: Text(tr('unsaved_changes_message')),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(confirmContext, false),
              child: Text(tr('keep_editing')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(confirmContext, true),
              child: Text(tr('discard_changes')),
            ),
          ],
        ),
      );
      if (discard != true || !dialogContext.mounted) return;
    }
    if (openLyrics) editLyricsAfterClose = true;
    await closeDialogRoute(dialogContext, result: false);
  }

  void applyVideoSyncDelayToAnchors() {
    final delayMs = _parseLyricsOffset(videoSyncDelayController.text);
    if (delayMs == null) return;
    final currentVideo =
        _parseSyncPosition(videoSyncPositionController.text) ??
        media.videoSyncPositionMs;
    final currentArtwork =
        _parseSyncPosition(artworkSyncPositionController.text) ??
        media.artworkSyncPositionMs;
    final sharedMoment = currentVideo < currentArtwork
        ? currentVideo
        : currentArtwork;
    final positiveDelay = delayMs > 0 ? delayMs : 0;
    final negativeDelay = delayMs < 0 ? -delayMs : 0;
    videoSyncPositionController.text = _formatSyncPosition(
      sharedMoment + positiveDelay,
    );
    artworkSyncPositionController.text = _formatSyncPosition(
      sharedMoment + negativeDelay,
    );
  }

  String timingPreviewSourcePath() {
    if (selectedArtworkAudioPath != null) return selectedArtworkAudioPath!;
    if (clearArtworkAudio) return media.localPath;
    if (artworkAudioPath != null) return artworkAudioPath!;
    if (artworkAudioMediaId != null) {
      return ref.read(libraryProvider).byId(artworkAudioMediaId!)?.localPath ??
          media.localPath;
    }
    return media.localPath;
  }

  Future<void> startTimingPreview({
    required bool autoplay,
    String? sourcePath,
    int? sourceStartMs,
    bool showVideo = false,
    String? previewId,
  }) async {
    // Preview setup can be requested by a timing editor during its first
    // frame. QueueNotifier.start/setRepeat notify Riverpod listeners, so wait
    // until the current widget build has fully completed before changing the
    // queue state.
    await WidgetsBinding.instance.endOfFrame;
    final engine = ref.read(engineProvider);
    final queueNotifier = ref.read(queueProvider.notifier);
    queueBeforeTimingPreview ??= ref
        .read(queueProvider)
        .copyWith(
          queue: List.of(ref.read(queueProvider).queue),
          original: List.of(ref.read(queueProvider).original),
        );
    viewBeforeTimingPreview ??= ref.read(playerViewModeProvider);
    playbackBeforeTimingPreview ??= engine.snapshot;
    timingPreviewActive = true;
    // The timing preview may use a separate audio file. Isolate it in a
    // one-item, stop-at-end queue so finishing that file cannot start another
    // video while the user is adjusting its timing.
    queueNotifier.start([media.id], shuffle: false);
    queueNotifier.setRepeat('off');
    await engine.setVideoTrackEnabled(showVideo);
    final startMs =
        (sourceStartMs ??
                _parseLyricsOffset(artworkAudioOffsetController.text) ??
                0)
            .clamp(0, 1 << 62);
    final endMs = _parseLyricsOffset(artworkAudioEndController.text) ?? 0;
    await engine.load(
      PlaybackSource(
        mediaId: previewId ?? '${media.id}_timing_preview',
        uri: sourcePath ?? timingPreviewSourcePath(),
        start: Duration(milliseconds: startMs),
        end: sourcePath == null && endMs > 0
            ? Duration(milliseconds: endMs)
            : null,
        pipArtworkPath: showVideo
            ? null
            : media.artworkPath ?? media.thumbnailPath,
      ),
      autoplay: autoplay,
    );
  }

  Future<void> restoreTimingPreview() async {
    if (!timingPreviewActive) return;
    final engine = ref.read(engineProvider);
    final oldQueue = queueBeforeTimingPreview;
    final oldView = viewBeforeTimingPreview;
    final oldPlayback = playbackBeforeTimingPreview;
    try {
      await engine.pause();
      final validIds = ref
          .read(libraryProvider)
          .media
          .map((item) => item.id)
          .toSet();
      if (oldQueue != null) {
        ref.read(queueProvider.notifier).restore(oldQueue, validIds);
      }
      if (oldView != null) {
        ref.read(playerViewModeProvider.notifier).setEffective(oldView);
      }
      final oldMedia = oldQueue?.currentId == null
          ? null
          : ref.read(libraryProvider).byId(oldQueue!.currentId!);
      if (oldMedia != null && oldPlayback != null && oldPlayback.initialized) {
        var sourcePath = oldMedia.localPath;
        var timelineOffsetMs = 0;
        if (oldView == PlayerViewMode.image || oldMedia.viewSyncEnabled) {
          timelineOffsetMs = oldMedia.playbackAnchorMs(
            artwork: oldView == PlayerViewMode.image,
          );
        }
        if (oldView == PlayerViewMode.image) {
          if (oldMedia.artworkAudioMediaId != null) {
            sourcePath =
                ref
                    .read(libraryProvider)
                    .byId(oldMedia.artworkAudioMediaId!)
                    ?.localPath ??
                sourcePath;
          } else {
            sourcePath = oldMedia.artworkAudioPath ?? sourcePath;
          }
        }
        await engine.setPlaybackRate(oldQueue!.speed);
        await engine.setVideoTrackEnabled(oldView == PlayerViewMode.media);
        final timelineOffset = Duration(milliseconds: timelineOffsetMs);
        await engine.load(
          PlaybackSource(
            mediaId: oldMedia.id,
            uri: sourcePath,
            start: oldPlayback.position + timelineOffset,
            timelineOffset: timelineOffset,
            end:
                oldView == PlayerViewMode.image &&
                    oldMedia.artworkAudioEndMs > 0
                ? Duration(milliseconds: oldMedia.artworkAudioEndMs)
                : null,
          ),
          autoplay: oldPlayback.isPlaying,
        );
      } else {
        await engine.setVideoTrackEnabled(oldView == PlayerViewMode.media);
      }
    } catch (_) {
      // Keep the editor usable even if the previous playback source vanished.
    } finally {
      timingPreviewActive = false;
      queueBeforeTimingPreview = null;
      viewBeforeTimingPreview = null;
      playbackBeforeTimingPreview = null;
    }
  }

  try {
    dialogRoute = DialogRoute<bool>(
      context: context,
      barrierDismissible: true,
      builder: (dialogContext) {
        saveAndCloseDialog = () async {
          FocusManager.instance.primaryFocus?.unfocus();
          final discText = discController.text.trim();
          final disc = int.tryParse(discText);
          if (discText.isNotEmpty && (disc == null || disc < 1)) {
            messenger.showSnackBar(
              SnackBar(content: Text(tr('invalid_disc_number'))),
            );
            return;
          }
          final trackText = trackController.text.trim();
          final number = int.tryParse(trackText);
          if (trackText.isNotEmpty && (number == null || number < 1)) {
            messenger.showSnackBar(
              SnackBar(content: Text(tr('invalid_track_number'))),
            );
            return;
          }
          final audioStartMs = _parseLyricsOffset(
            artworkAudioOffsetController.text,
          );
          final audioEndText = artworkAudioEndController.text.trim();
          final audioEndMs = audioEndText.isEmpty
              ? null
              : _parseLyricsOffset(audioEndText);
          if (audioStartMs == null ||
              (audioEndText.isNotEmpty &&
                  (audioEndMs == null || audioEndMs < 0))) {
            messenger.showSnackBar(
              SnackBar(content: Text(tr('invalid_lyrics_timing'))),
            );
            return;
          }
          if (audioEndMs != null &&
              audioEndMs > 0 &&
              audioEndMs <= audioStartMs.clamp(0, 1 << 62)) {
            messenger.showSnackBar(
              SnackBar(content: Text(tr('trim_end_after_start'))),
            );
            return;
          }
          creatorFieldKey.currentState?.commitPendingInput();
          await closeDialogRoute(dialogContext, result: true);
        };
        final isDark = Theme.of(dialogContext).brightness == Brightness.dark;
        final textColor = themeTextPrimary(dialogContext);
        final subtle = themeTextSub(dialogContext);
        final border = themeBorder(dialogContext);
        return ValueListenableBuilder<bool>(
          valueListenable: allowDialogPop,
          builder: (context, canPop, _) => PopScope<bool>(
            canPop: canPop,
            onPopInvokedWithResult: (didPop, _) {
              if (!didPop) {
                unawaited(requestDialogClose(dialogContext, autoSave: true));
              }
            },
            child: Dialog(
              backgroundColor: Colors.transparent,
              insetPadding: const EdgeInsets.symmetric(horizontal: 24),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: 440,
                  maxHeight: MediaQuery.sizeOf(dialogContext).height * 0.88,
                ),
                child: SizedBox(
                  height: (MediaQuery.sizeOf(dialogContext).height * 0.88)
                      .clamp(0.0, 760.0)
                      .toDouble(),
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(24, 22, 24, 18),
                    decoration: BoxDecoration(
                      color: themeCard(dialogContext),
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(color: border),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(
                            alpha: isDark ? 0.35 : 0.12,
                          ),
                          blurRadius: 28,
                          offset: const Offset(0, 12),
                        ),
                      ],
                    ),
                    child: Material(
                      color: Colors.transparent,
                      child: Column(
                        children: [
                          Expanded(
                            child: SingleChildScrollView(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    tr('metadata_edit_title'),
                                    style: TextStyle(
                                      color: textColor,
                                      fontSize: 20,
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: -0.3,
                                    ),
                                  ),
                                  const SizedBox(height: 22),
                                  MetadataField(
                                    label: tr('metadata_title'),
                                    controller: titleController,
                                    autofocus: !focusCreator,
                                    textColor: textColor,
                                    labelColor: subtle,
                                    borderColor: border,
                                    isDark: isDark,
                                  ),
                                  const SizedBox(height: 16),
                                  CreatorNamesField(
                                    key: creatorFieldKey,
                                    initialValue: media.artist,
                                    textColor: textColor,
                                    labelColor: subtle,
                                    borderColor: border,
                                    isDark: isDark,
                                    strings: tr,
                                    suggestions: creatorSuggestions,
                                    autofocusEntry: focusCreator,
                                    onChanged: (names) {
                                      creatorWasEdited = true;
                                      artistController.text = names.join('・');
                                    },
                                  ),
                                  const SizedBox(height: 16),
                                  for (final field in [
                                    (tr('album'), albumController),
                                    (tr('album_artist'), albumArtistController),
                                    (tr('disc_number'), discController),
                                    (tr('track_number'), trackController),
                                  ]) ...[
                                    MetadataField(
                                      label: field.$1,
                                      controller: field.$2,
                                      textColor: textColor,
                                      labelColor: subtle,
                                      borderColor: border,
                                      isDark: isDark,
                                      keyboardType:
                                          field.$2 == trackController ||
                                              field.$2 == discController
                                          ? TextInputType.number
                                          : null,
                                    ),
                                    const SizedBox(height: 16),
                                  ],
                                  StatefulBuilder(
                                    builder: (context, setViewState) =>
                                        DropdownButtonFormField<
                                          MediaViewAvailability
                                        >(
                                          initialValue: viewAvailability,
                                          decoration: InputDecoration(
                                            labelText: tr(
                                              'player_view_availability',
                                            ),
                                            border: OutlineInputBorder(
                                              borderRadius:
                                                  BorderRadius.circular(8),
                                            ),
                                          ),
                                          items: [
                                            DropdownMenuItem(
                                              value: MediaViewAvailability.both,
                                              child: Text(tr('view_both')),
                                            ),
                                            DropdownMenuItem(
                                              value: MediaViewAvailability
                                                  .mediaOnly,
                                              child: Text(
                                                tr('view_video_only'),
                                              ),
                                            ),
                                            DropdownMenuItem(
                                              value: MediaViewAvailability
                                                  .artworkOnly,
                                              child: Text(
                                                tr('view_artwork_only'),
                                              ),
                                            ),
                                          ],
                                          onChanged: (value) {
                                            if (value == null) return;
                                            setViewState(
                                              () => viewAvailability = value,
                                            );
                                          },
                                        ),
                                  ),
                                  const SizedBox(height: 16),
                                  StatefulBuilder(
                                    builder: (context, setAudioState) {
                                      final library = ref.read(libraryProvider);
                                      final linkedAudio =
                                          artworkAudioMediaId == null
                                          ? null
                                          : library.byId(artworkAudioMediaId!);
                                      final sourceLabel =
                                          selectedArtworkAudioPath != null
                                          ? selectedArtworkAudioPath!
                                                .split(RegExp(r'[/\\]'))
                                                .last
                                          : clearArtworkAudio
                                          ? tr('audio_source_same_as_video')
                                          : linkedAudio?.title ??
                                                (artworkAudioPath == null
                                                    ? tr(
                                                        'audio_source_same_as_video',
                                                      )
                                                    : artworkAudioPath!
                                                          .split(
                                                            RegExp(r'[/\\]'),
                                                          )
                                                          .last);
                                      return Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            tr('artwork_audio_source'),
                                            style: TextStyle(
                                              color: subtle,
                                              fontSize: 12,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                          const SizedBox(height: 6),
                                          Text(
                                            sourceLabel,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: Theme.of(
                                              context,
                                            ).textTheme.bodyMedium,
                                          ),
                                          const SizedBox(height: 8),
                                          Wrap(
                                            spacing: 8,
                                            runSpacing: 8,
                                            children: [
                                              OutlinedButton.icon(
                                                icon: const Icon(
                                                  Icons.library_music_outlined,
                                                ),
                                                label: Text(
                                                  tr(
                                                    'choose_audio_from_library',
                                                  ),
                                                ),
                                                onPressed: () async {
                                                  final candidates = library
                                                      .savedMedia
                                                      .where(
                                                        (candidate) =>
                                                            candidate.id !=
                                                                media.id &&
                                                            !candidate
                                                                .isTemporary,
                                                      )
                                                      .toList(growable: false);
                                                  if (candidates.isEmpty) {
                                                    messenger.showSnackBar(
                                                      SnackBar(
                                                        content: Text(
                                                          tr('no_media'),
                                                        ),
                                                      ),
                                                    );
                                                    return;
                                                  }
                                                  final selected = await showDialog<MediaItem>(
                                                    context: context,
                                                    builder: (pickerContext) => AlertDialog(
                                                      title: Text(
                                                        tr(
                                                          'choose_audio_from_library',
                                                        ),
                                                      ),
                                                      content: SizedBox(
                                                        width: 420,
                                                        height: 420,
                                                        child: ListView.separated(
                                                          itemCount:
                                                              candidates.length,
                                                          separatorBuilder:
                                                              (_, _) =>
                                                                  const Divider(
                                                                    height: 1,
                                                                  ),
                                                          itemBuilder: (_, index) {
                                                            final candidate =
                                                                candidates[index];
                                                            return ListTile(
                                                              title: Text(
                                                                candidate.title,
                                                                maxLines: 1,
                                                                overflow:
                                                                    TextOverflow
                                                                        .ellipsis,
                                                              ),
                                                              subtitle:
                                                                  candidate
                                                                          .artist ==
                                                                      null
                                                                  ? null
                                                                  : Text(
                                                                      candidate
                                                                          .artist!,
                                                                      maxLines:
                                                                          1,
                                                                      overflow:
                                                                          TextOverflow
                                                                              .ellipsis,
                                                                    ),
                                                              onTap: () =>
                                                                  Navigator.pop(
                                                                    pickerContext,
                                                                    candidate,
                                                                  ),
                                                            );
                                                          },
                                                        ),
                                                      ),
                                                      actions: [
                                                        TextButton(
                                                          onPressed: () =>
                                                              Navigator.pop(
                                                                pickerContext,
                                                              ),
                                                          child: Text(
                                                            tr('cancel'),
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  );
                                                  if (selected == null) return;
                                                  setAudioState(() {
                                                    artworkAudioMediaId =
                                                        selected.id;
                                                    artworkAudioPath = null;
                                                    selectedArtworkAudioPath =
                                                        null;
                                                    clearArtworkAudio = false;
                                                  });
                                                },
                                              ),
                                              OutlinedButton.icon(
                                                icon: const Icon(
                                                  Icons.audio_file_outlined,
                                                ),
                                                label: Text(
                                                  tr('choose_audio_file'),
                                                ),
                                                onPressed: () async {
                                                  final path =
                                                      await VideoImporter()
                                                          .pickSingleAudioFile();
                                                  if (path == null) return;
                                                  setAudioState(() {
                                                    selectedArtworkAudioPath =
                                                        path;
                                                    artworkAudioMediaId = null;
                                                    artworkAudioPath = null;
                                                    clearArtworkAudio = false;
                                                  });
                                                },
                                              ),
                                              if (artworkAudioMediaId != null ||
                                                  artworkAudioPath != null ||
                                                  selectedArtworkAudioPath !=
                                                      null)
                                                TextButton.icon(
                                                  icon: const Icon(
                                                    Icons.clear_rounded,
                                                  ),
                                                  label: Text(
                                                    tr(
                                                      'audio_source_same_as_video',
                                                    ),
                                                  ),
                                                  onPressed: () => setAudioState(
                                                    () {
                                                      artworkAudioMediaId =
                                                          null;
                                                      artworkAudioPath = null;
                                                      selectedArtworkAudioPath =
                                                          null;
                                                      clearArtworkAudio = true;
                                                    },
                                                  ),
                                                ),
                                            ],
                                          ),
                                        ],
                                      );
                                    },
                                  ),
                                  const SizedBox(height: 16),
                                  StatefulBuilder(
                                    builder: (context, setSyncState) => Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        SwitchListTile.adaptive(
                                          contentPadding: EdgeInsets.zero,
                                          title: Text(
                                            tr('view_sync_positions'),
                                          ),
                                          subtitle: Text(
                                            tr('view_sync_positions_hint'),
                                          ),
                                          value: viewSyncEnabled,
                                          onChanged: (value) => setSyncState(
                                            () => viewSyncEnabled = value,
                                          ),
                                        ),
                                        if (viewSyncEnabled) ...[
                                          Container(
                                            width: double.infinity,
                                            margin: const EdgeInsets.only(
                                              bottom: 12,
                                            ),
                                            padding: const EdgeInsets.all(12),
                                            decoration: BoxDecoration(
                                              color: Theme.of(context)
                                                  .colorScheme
                                                  .surfaceContainerHighest
                                                  .withValues(alpha: 0.45),
                                              borderRadius:
                                                  BorderRadius.circular(10),
                                            ),
                                            child: Row(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                const Icon(
                                                  Icons.sync_alt_rounded,
                                                  size: 20,
                                                ),
                                                const SizedBox(width: 8),
                                                Expanded(
                                                  child: Text(
                                                    tr(
                                                      'view_sync_positions_steps',
                                                    ),
                                                    style: Theme.of(
                                                      context,
                                                    ).textTheme.bodySmall,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                          TextField(
                                            controller:
                                                videoSyncDelayController,
                                            keyboardType:
                                                const TextInputType.numberWithOptions(
                                                  decimal: true,
                                                  signed: true,
                                                ),
                                            decoration: InputDecoration(
                                              labelText: tr('video_sync_delay'),
                                              hintText: '+6.00',
                                              suffixText: tr('seconds_short'),
                                              helperText: tr(
                                                'video_sync_delay_hint',
                                              ),
                                              border:
                                                  const OutlineInputBorder(),
                                            ),
                                          ),
                                          const SizedBox(height: 12),
                                          SizedBox(
                                            width: double.infinity,
                                            child: FilledButton.tonalIcon(
                                              onPressed: () async {
                                                applyVideoSyncDelayToAnchors();
                                                await showDialog<void>(
                                                  context: dialogContext,
                                                  builder: (_) => SyncPositionEditor(
                                                    engine: ref.read(
                                                      engineProvider,
                                                    ),
                                                    media: media,
                                                    videoPosition:
                                                        videoSyncPositionController,
                                                    artworkPosition:
                                                        artworkSyncPositionController,
                                                    artworkAudioPath:
                                                        timingPreviewSourcePath(),
                                                    onPreview: (mode, autoplay) async {
                                                      final controller =
                                                          mode ==
                                                              PlayerViewMode
                                                                  .media
                                                          ? videoSyncPositionController
                                                          : artworkSyncPositionController;
                                                      final position =
                                                          _parseSyncPosition(
                                                            controller.text,
                                                          ) ??
                                                          0;
                                                      final path =
                                                          mode ==
                                                              PlayerViewMode
                                                                  .media
                                                          ? media.localPath
                                                          : timingPreviewSourcePath();
                                                      await startTimingPreview(
                                                        autoplay: autoplay,
                                                        sourcePath: path,
                                                        sourceStartMs: position,
                                                        showVideo:
                                                            mode ==
                                                            PlayerViewMode
                                                                .media,
                                                        previewId:
                                                            '${media.id}_sync_preview',
                                                      );
                                                    },
                                                    tr: tr,
                                                  ),
                                                );
                                                await restoreTimingPreview();
                                                final videoAnchor =
                                                    _parseSyncPosition(
                                                      videoSyncPositionController
                                                          .text,
                                                    ) ??
                                                    0;
                                                final artworkAnchor =
                                                    _parseSyncPosition(
                                                      artworkSyncPositionController
                                                          .text,
                                                    ) ??
                                                    0;
                                                setSyncState(() {
                                                  videoSyncDelayController
                                                          .text =
                                                      _formatLyricsOffset(
                                                        videoAnchor -
                                                            artworkAnchor,
                                                      );
                                                });
                                              },
                                              icon: const Icon(
                                                Icons.tune_rounded,
                                              ),
                                              label: Text(
                                                tr('open_sync_position_editor'),
                                              ),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                  const SizedBox(height: 18),
                                  StatefulBuilder(
                                    builder: (context, setDialogState) {
                                      Widget imageSelector({
                                        required String label,
                                        required String? existingPath,
                                        required String? selectedPath,
                                        required bool cleared,
                                        required String? pendingPath,
                                        required bool pendingClear,
                                        required IconData icon,
                                        required ValueChanged<String> onChoose,
                                        required VoidCallback onClear,
                                        required VoidCallback onConfirm,
                                      }) {
                                        final currentPath = cleared
                                            ? null
                                            : (selectedPath ?? existingPath);
                                        final previewPath = pendingClear
                                            ? null
                                            : (pendingPath ?? currentPath);
                                        final hasPendingChoice =
                                            pendingClear || pendingPath != null;
                                        return Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              label,
                                              style: TextStyle(
                                                color: subtle,
                                                fontSize: 12,
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                            const SizedBox(height: 8),
                                            Row(
                                              children: [
                                                ClipRRect(
                                                  borderRadius:
                                                      BorderRadius.circular(8),
                                                  child: SizedBox(
                                                    width: 56,
                                                    height: 56,
                                                    child: previewPath == null
                                                        ? ColoredBox(
                                                            color: const Color(
                                                              0x22000000,
                                                            ),
                                                            child: Icon(icon),
                                                          )
                                                        : Image.file(
                                                            File(previewPath),
                                                            fit: BoxFit.cover,
                                                            errorBuilder:
                                                                (
                                                                  _,
                                                                  _,
                                                                  _,
                                                                ) => const Icon(
                                                                  Icons
                                                                      .broken_image_outlined,
                                                                ),
                                                          ),
                                                  ),
                                                ),
                                                const SizedBox(width: 12),
                                                OutlinedButton.icon(
                                                  icon: Icon(icon),
                                                  label: Text(
                                                    tr('choose_artwork'),
                                                  ),
                                                  onPressed: () async {
                                                    final result =
                                                        await FilePicker
                                                            .platform
                                                            .pickFiles(
                                                              type: FileType
                                                                  .image,
                                                              allowMultiple:
                                                                  false,
                                                              withData: false,
                                                            );
                                                    final path = result
                                                        ?.files
                                                        .single
                                                        .path;
                                                    if (path != null) {
                                                      setDialogState(
                                                        () => onChoose(path),
                                                      );
                                                    }
                                                  },
                                                ),
                                                if (previewPath != null)
                                                  IconButton(
                                                    tooltip: tr(
                                                      'clear_artwork',
                                                    ),
                                                    icon: const Icon(
                                                      Icons
                                                          .delete_outline_rounded,
                                                    ),
                                                    onPressed: () =>
                                                        setDialogState(() {
                                                          onClear();
                                                        }),
                                                  ),
                                              ],
                                            ),
                                            if (hasPendingChoice) ...[
                                              const SizedBox(height: 8),
                                              FilledButton.icon(
                                                icon: const Icon(
                                                  Icons.check_rounded,
                                                ),
                                                label: Text(
                                                  tr('confirm_image_choice'),
                                                ),
                                                onPressed: () =>
                                                    setDialogState(() {
                                                      onConfirm();
                                                    }),
                                              ),
                                            ],
                                          ],
                                        );
                                      }

                                      return Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          imageSelector(
                                            label: tr('artwork'),
                                            existingPath: media.artworkPath,
                                            selectedPath: selectedArtworkPath,
                                            cleared: clearArtwork,
                                            pendingPath: pendingArtworkPath,
                                            pendingClear: pendingClearArtwork,
                                            icon: Icons.album_outlined,
                                            onChoose: (path) {
                                              pendingArtworkPath = path;
                                              pendingClearArtwork = false;
                                            },
                                            onClear: () {
                                              pendingArtworkPath = null;
                                              pendingClearArtwork = true;
                                            },
                                            onConfirm: () {
                                              selectedArtworkPath =
                                                  pendingArtworkPath;
                                              clearArtwork =
                                                  pendingClearArtwork;
                                              pendingArtworkPath = null;
                                              pendingClearArtwork = false;
                                            },
                                          ),
                                          const SizedBox(height: 16),
                                          imageSelector(
                                            label: tr('thumbnail_label'),
                                            existingPath: media.thumbnailPath,
                                            selectedPath: selectedThumbnailPath,
                                            cleared: clearThumbnail,
                                            pendingPath: pendingThumbnailPath,
                                            pendingClear: pendingClearThumbnail,
                                            icon: Icons.image_outlined,
                                            onChoose: (path) {
                                              pendingThumbnailPath = path;
                                              pendingClearThumbnail = false;
                                            },
                                            onClear: () {
                                              pendingThumbnailPath = null;
                                              pendingClearThumbnail = true;
                                            },
                                            onConfirm: () {
                                              selectedThumbnailPath =
                                                  pendingThumbnailPath;
                                              clearThumbnail =
                                                  pendingClearThumbnail;
                                              pendingThumbnailPath = null;
                                              pendingClearThumbnail = false;
                                            },
                                          ),
                                        ],
                                      );
                                    },
                                  ),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(height: 8),
                          OverflowBar(
                            alignment: MainAxisAlignment.spaceBetween,
                            overflowAlignment: OverflowBarAlignment.end,
                            spacing: 8,
                            overflowSpacing: 4,
                            children: [
                              TextButton.icon(
                                style: TextButton.styleFrom(
                                  foregroundColor: Colors.redAccent,
                                ),
                                icon: const Icon(Icons.delete_outline_rounded),
                                label: Text(tr('delete_from_library_short')),
                                onPressed: () async {
                                  final confirmed = await showDialog<bool>(
                                    context: dialogContext,
                                    builder: (confirmContext) => AlertDialog(
                                      title: Text(tr('delete_from_library')),
                                      content: Text(
                                        tr(
                                          'remove_media_confirm',
                                        ).replaceAll('{title}', media.title),
                                      ),
                                      actions: [
                                        TextButton(
                                          onPressed: () => Navigator.pop(
                                            confirmContext,
                                            false,
                                          ),
                                          child: Text(tr('cancel')),
                                        ),
                                        FilledButton(
                                          style: FilledButton.styleFrom(
                                            backgroundColor: Colors.redAccent,
                                          ),
                                          onPressed: () => Navigator.pop(
                                            confirmContext,
                                            true,
                                          ),
                                          child: Text(tr('delete')),
                                        ),
                                      ],
                                    ),
                                  );
                                  if (confirmed == true) {
                                    deleteMediaAfterClose = true;
                                    if (dialogContext.mounted) {
                                      await closeDialogRoute(
                                        dialogContext,
                                        result: false,
                                      );
                                    }
                                  }
                                },
                              ),
                              TextButton(
                                style: TextButton.styleFrom(
                                  foregroundColor: subtle,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                  ),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                ),
                                onPressed: () =>
                                    requestDialogClose(dialogContext),
                                child: Text(tr('cancel')),
                              ),
                              FilledButton(
                                style: FilledButton.styleFrom(
                                  backgroundColor: textColor,
                                  foregroundColor: themeCard(dialogContext),
                                  elevation: 0,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 20,
                                    vertical: 12,
                                  ),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                ),
                                onPressed: () => saveAndCloseDialog?.call(),
                                child: Text(tr('save')),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
    final save = await Navigator.of(
      context,
      rootNavigator: true,
    ).push(dialogRoute);
    if (deleteMediaAfterClose) {
      await dialogRoute.completed;
      if (!context.mounted) return;
      await ref.read(playbackControllerProvider).handleMediaRemoved(media.id);
      await ref.read(libraryProvider.notifier).removeMedia(media.id);
      return;
    }
    if (editLyricsAfterClose) {
      await dialogRoute.completed;
      if (context.mounted) await _showLyricsEditor(context, ref, media);
      return;
    }
    if (save != true || !context.mounted) return;
    final artworkAudioOffsetMs = _parseLyricsOffset(
      artworkAudioOffsetController.text,
    );
    if (artworkAudioOffsetMs == null) {
      messenger.showSnackBar(
        SnackBar(content: Text(tr('invalid_lyrics_timing'))),
      );
      return;
    }
    final artworkAudioEndMs = _parseLyricsOffset(
      artworkAudioEndController.text,
    );
    if (artworkAudioEndController.text.trim().isNotEmpty &&
        (artworkAudioEndMs == null || artworkAudioEndMs < 0)) {
      messenger.showSnackBar(
        SnackBar(content: Text(tr('invalid_lyrics_timing'))),
      );
      return;
    }
    if (artworkAudioEndMs != null &&
        artworkAudioEndMs > 0 &&
        artworkAudioEndMs <= artworkAudioOffsetMs.clamp(0, 1 << 62)) {
      messenger.showSnackBar(
        SnackBar(content: Text(tr('trim_end_after_start'))),
      );
      return;
    }
    if (viewSyncEnabled) applyVideoSyncDelayToAnchors();
    final videoSyncPositionMs = _parseSyncPosition(
      videoSyncPositionController.text,
    );
    final artworkSyncPositionMs = _parseSyncPosition(
      artworkSyncPositionController.text,
    );
    if (viewSyncEnabled &&
        (videoSyncPositionMs == null || artworkSyncPositionMs == null)) {
      messenger.showSnackBar(
        SnackBar(content: Text(tr('invalid_sync_position'))),
      );
      return;
    }

    final numberText = trackController.text.trim();
    final number = int.tryParse(numberText);
    if (numberText.isNotEmpty && (number == null || number < 1)) {
      messenger.showSnackBar(
        SnackBar(content: Text(tr('invalid_track_number'))),
      );
      return;
    }
    String? nullableText(TextEditingController controller) =>
        controller.text.trim().isEmpty ? null : controller.text.trim();
    // Clearing all creator chips and saving intentionally stores a whitespace
    // marker: it hides the creator and disables the blank-area edit shortcut.
    // The media settings editor can still reopen and restore the field.
    final artistValue = creatorWasEdited
        ? (artistController.text.trim().isEmpty
              ? ' '
              : artistController.text.trim())
        : media.artist;

    String? artworkPath = media.artworkPath;
    if (selectedArtworkPath != null) {
      try {
        final dir = await getApplicationSupportDirectory();
        final artworkDir = Directory('${dir.path}/yureru_artwork');
        await artworkDir.create(recursive: true);
        final ext = selectedArtworkPath!.split('.').last.toLowerCase();
        final destination =
            '${artworkDir.path}/${media.id}_${DateTime.now().microsecondsSinceEpoch}.$ext';
        await File(selectedArtworkPath!).copy(destination);
        artworkPath = destination;
      } catch (error) {
        if (context.mounted) {
          messenger.showSnackBar(
            SnackBar(
              content: Text(
                tr('artwork_save_error').replaceAll('{error}', '$error'),
              ),
            ),
          );
        }
      }
    } else if (clearArtwork) {
      artworkPath = null;
    }
    String? thumbnailPath = media.thumbnailPath;
    if (selectedThumbnailPath != null) {
      try {
        final dir = await getApplicationSupportDirectory();
        final thumbnailDir = Directory('${dir.path}/yureru_thumbnails');
        await thumbnailDir.create(recursive: true);
        final ext = selectedThumbnailPath!.split('.').last.toLowerCase();
        final destination =
            '${thumbnailDir.path}/${media.id}_${DateTime.now().microsecondsSinceEpoch}.$ext';
        await File(selectedThumbnailPath!).copy(destination);
        thumbnailPath = destination;
      } catch (error) {
        if (context.mounted) {
          messenger.showSnackBar(
            SnackBar(
              content: Text(
                tr('thumbnail_change_failed').replaceAll('{error}', '$error'),
              ),
            ),
          );
        }
      }
    } else if (clearThumbnail) {
      thumbnailPath = null;
    }
    String? artworkAudioPathValue = artworkAudioPath;
    if (selectedArtworkAudioPath != null) {
      try {
        final support = await getApplicationSupportDirectory();
        final audioDir = Directory(
          '${support.path}/yureru_audio_sources/${media.id}',
        );
        await audioDir.create(recursive: true);
        final sourcePath = selectedArtworkAudioPath!;
        final sourceName = sourcePath.split(Platform.pathSeparator).last;
        final destination = '${audioDir.path}/$sourceName';
        if (sourcePath != destination) {
          await File(sourcePath).copy(destination);
        }
        artworkAudioPathValue = destination;
      } catch (error) {
        if (context.mounted) {
          messenger.showSnackBar(SnackBar(content: Text('$error')));
        }
        return;
      }
    } else if (clearArtworkAudio) {
      artworkAudioPathValue = null;
    }
    try {
      await ref
          .read(libraryProvider.notifier)
          .updateMediaDetails(
            media.id,
            title: titleController.text.trim(),
            artist: artistValue,
            album: nullableText(albumController),
            albumArtist: nullableText(albumArtistController),
            trackNumber: number,
            discNumber: int.tryParse(discController.text.trim()),
            artworkPath: artworkPath,
            viewAvailability: viewAvailability,
            thumbnailPath: thumbnailPath,
            lyricsOffsetMs: media.lyricsOffsetMs,
            separateLyricsByView: media.separateLyricsByView,
            videoLyricsOffsetMs: media.videoLyricsOffsetMs,
            artworkLyricsOffsetMs: media.artworkLyricsOffsetMs,
            artworkLyricsOffsetFollowsVideo:
                media.artworkLyricsOffsetFollowsVideo,
            artworkAudioMediaId: artworkAudioMediaId,
            artworkAudioPath: artworkAudioPathValue,
            artworkAudioOffsetMs: artworkAudioOffsetMs,
            artworkAudioEndMs: artworkAudioEndMs ?? 0,
            viewSyncEnabled: viewSyncEnabled,
            videoSyncPositionMs: videoSyncPositionMs ?? 0,
            artworkSyncPositionMs: artworkSyncPositionMs ?? 0,
          );
      final savedAudio = ref.read(libraryProvider).byId(media.id);
      if (savedAudio == null ||
          savedAudio.artworkAudioMediaId != artworkAudioMediaId ||
          savedAudio.artworkAudioPath != artworkAudioPathValue) {
        throw StateError('The selected audio source was not saved.');
      }
    } catch (error) {
      if (context.mounted) {
        messenger.showSnackBar(
          SnackBar(
            content: Text(
              tr('media_details_save_error').replaceAll('{error}', '$error'),
            ),
          ),
        );
      }
      return;
    }
    final queue = ref.read(queueProvider);
    // Metadata edits should not restart the current video. Only refresh the
    // playback source when editing the currently displayed jacket/audio view.
    if (queue.currentId == media.id) {
      try {
        await ref.read(playbackControllerProvider).syncCurrentViewSource();
      } catch (_) {
        // The metadata has already been persisted; a playback refresh failure
        // must not make the save appear to have failed.
      }
    }
    if (context.mounted) {
      messenger.showSnackBar(
        SnackBar(content: Text(tr('media_details_saved'))),
      );
    }
  } finally {
    // The route remains mounted while its closing animation runs.
    if (dialogRoute != null) await dialogRoute.completed;
    await restoreTimingPreview();
    titleController.dispose();
    artistController.dispose();
    albumController.dispose();
    albumArtistController.dispose();
    trackController.dispose();
    discController.dispose();
    lyricsOffsetController.dispose();
    videoLyricsOffsetController.dispose();
    artworkLyricsOffsetController.dispose();
    artworkAudioOffsetController.dispose();
    artworkAudioEndController.dispose();
    videoSyncPositionController.dispose();
    artworkSyncPositionController.dispose();
    videoSyncDelayController.dispose();
    videoLyricsOffsetFromArtworkController.dispose();
    allowDialogPop.dispose();
  }
}

Future<void> _showLyricsEditor(
  BuildContext context,
  WidgetRef ref,
  MediaItem media,
) async {
  final path = media.lyricsPath;
  if (path == null) return;
  String initialText = '';
  try {
    initialText = await File(path).readAsString();
  } catch (_) {
    // Keep the editor available so the user can replace a missing lyrics file.
  }
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (_) => LyricsEditorDialog(
      media: media,
      engine: ref.read(engineProvider),
      initialText: initialText,
      initialSynchronized: path.toLowerCase().endsWith('.lrc'),
      onSaved: (newPath) => ref
          .read(libraryProvider.notifier)
          .updateMediaLyrics(media.id, newPath),
      onDraftSaved: (newPath) => ref
          .read(libraryProvider.notifier)
          .updateMediaLyrics(media.id, newPath),
      onFinalized: () => ref
          .read(libraryProvider.notifier)
          .setLyricsEditingFinalized(media.id, true),
    ),
  );
}

String _formatLyricsOffset(int milliseconds) =>
    (milliseconds / 1000).toStringAsFixed(2);

String _formatSyncPosition(int milliseconds) {
  final centiseconds = (milliseconds / 10).round();
  final totalSeconds = centiseconds ~/ 100;
  final seconds = totalSeconds % 60;
  final minutes = totalSeconds ~/ 60;
  final fraction = centiseconds % 100;
  final time = '$minutes:${seconds.toString().padLeft(2, '0')}';
  return fraction == 0 ? time : '$time.${fraction.toString().padLeft(2, '0')}';
}

int? _parseSyncPosition(String input) {
  final value = input.trim();
  if (value.isEmpty) return null;
  final parts = value.split(':');
  if (parts.length == 1) {
    final seconds = double.tryParse(parts.single);
    if (seconds == null || !seconds.isFinite || seconds < 0) return null;
    return (seconds * 1000).round();
  }
  if (parts.length == 2) {
    final minutes = int.tryParse(parts[0]);
    final seconds = double.tryParse(parts[1]);
    if (minutes == null ||
        seconds == null ||
        minutes < 0 ||
        seconds < 0 ||
        seconds >= 60) {
      return null;
    }
    return ((minutes * 60 + seconds) * 1000).round();
  }
  if (parts.length == 3) {
    final hours = int.tryParse(parts[0]);
    final minutes = int.tryParse(parts[1]);
    final seconds = double.tryParse(parts[2]);
    if (hours == null ||
        minutes == null ||
        seconds == null ||
        hours < 0 ||
        minutes < 0 ||
        minutes >= 60 ||
        seconds < 0 ||
        seconds >= 60) {
      return null;
    }
    return ((hours * 3600 + minutes * 60 + seconds) * 1000).round();
  }
  return null;
}

int? _parseLyricsOffset(String input) {
  final value = input.trim();
  if (value.contains(':')) {
    final parts = value.split(':');
    if (parts.length != 2) return null;
    final minutes = int.tryParse(parts[0]);
    final seconds = double.tryParse(parts[1]);
    if (minutes == null || seconds == null || seconds < 0 || seconds >= 60) {
      return null;
    }
    return ((minutes * 60 + seconds) * 1000).round().clamp(-600000, 600000);
  }
  final seconds = double.tryParse(value);
  if (seconds == null || !seconds.isFinite) return null;
  return (seconds * 1000).round().clamp(-600000, 600000);
}
