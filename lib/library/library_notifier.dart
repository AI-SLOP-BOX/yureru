import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../data/store.dart';
import '../data/trash_store.dart';
import '../data/managed_paths.dart';
import '../data/media_fingerprint.dart';
import '../domain/models.dart';
import 'media_metadata_patch.dart';

String _normalizedDuplicateField(String? value) =>
    (value ?? '').trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

bool _sameImportedMediaMetadata(MediaItem existing, MediaItem incoming) {
  final title = _normalizedDuplicateField(existing.title);
  if (title.isEmpty || title != _normalizedDuplicateField(incoming.title)) {
    return false;
  }
  if (_normalizedDuplicateField(existing.artist) !=
      _normalizedDuplicateField(incoming.artist)) {
    return false;
  }
  final oldDuration = existing.durationMs;
  final newDuration = incoming.durationMs;
  if (oldDuration == null ||
      newDuration == null ||
      (oldDuration - newDuration).abs() > 1000) {
    return false;
  }
  final oldSize = existing.contentSize;
  final newSize = incoming.contentSize;
  return oldSize == null || newSize == null || oldSize == newSize;
}

class LibraryState {
  final List<MediaItem> media;
  final List<Playlist> playlists;
  final bool loaded;
  const LibraryState({
    this.media = const [],
    this.playlists = const [],
    this.loaded = false,
  });
  List<MediaItem> get savedMedia => media.where((m) => !m.isTemporary).toList();
  MediaItem? byId(String id) {
    for (final m in media) {
      if (m.id == id) return m;
    }
    return null;
  }

  Playlist? playlistById(String id) {
    for (final p in playlists) {
      if (p.id == id) return p;
    }
    return null;
  }
}

class LibraryNotifier extends StateNotifier<LibraryState> {
  final LibraryRepository repo;
  final Future<List<MediaItem>> Function(List<MediaItem>)? transformImports;
  Future<void> _mediaSaveQueue = Future<void>.value();
  Future<void> _playlistSaveQueue = Future<void>.value();
  LibraryNotifier(this.repo, {this.transformImports})
    : super(const LibraryState());

  /// Serialize whole-library writes and read the latest state only when each
  /// write reaches the front of the queue. Otherwise a slower earlier save
  /// can finish after a title edit and restore an older library snapshot.
  Future<void> _persistCurrentMedia() {
    final write = _mediaSaveQueue.then((_) => repo.saveMedia(state.savedMedia));
    _mediaSaveQueue = write.catchError((Object _) {});
    return write;
  }

  Future<void> _persistCurrentPlaylists() {
    final write = _playlistSaveQueue.then(
      (_) => repo.savePlaylists(state.playlists),
    );
    _playlistSaveQueue = write.catchError((Object _) {});
    return write;
  }

  Future<void> load() async {
    final m = await repo.loadMedia();
    final savedPlaylists = await repo.loadPlaylists();
    final p = _refreshSmartPlaylists(savedPlaylists, m);
    state = LibraryState(media: m, playlists: p, loaded: true);
    if (_playlistContentsChanged(savedPlaylists, p)) {
      await _persistCurrentPlaylists();
    }
    try {
      await TrashStore().purgeExpired({
        for (final item in m)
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
        for (final playlist in p) ?playlist.artworkPath,
      });
    } catch (_) {
      // Trash cleanup is maintenance only; it must never block library load.
    }
  }

  Future<Map<String, String>> addMedia(List<MediaItem> items) async {
    if (items.isEmpty) return const {};

    final existingById = <String, MediaItem>{};
    final existingByPath = <String, MediaItem>{};
    final existingByHash = <String, MediaItem>{};
    final normalizedExisting = <MediaItem>[];
    var storedNewHashes = false;
    final incomingSizes = <int>{};
    for (final item in items) {
      final size = item.contentSize ?? await mediaItemFileSize(item);
      if (size != null) incomingSizes.add(size);
    }
    for (final item in state.media) {
      existingById[item.id] = item;
      if (!item.isTemporary) {
        for (final path in [item.sourcePath, item.localPath]) {
          if (path != null && path.isNotEmpty) {
            existingByPath.putIfAbsent(path, () => item);
          }
        }
      }
      var hash = item.contentHash;
      var contentSize = item.contentSize;
      if (!item.isTemporary) {
        final size = await mediaItemFileSize(item);
        if (size != null && incomingSizes.contains(size)) {
          final actualHash = await mediaItemContentHash(item, refresh: true);
          // If the file is readable for stat but hashing fails, discard the
          // old fingerprint too. Keeping it could suppress a different file
          // after the bytes changed in place.
          hash = actualHash;
          contentSize = actualHash == null ? null : size;
        } else if (size != null && contentSize != size) {
          // The previous fingerprint no longer describes this file.
          hash = null;
          contentSize = null;
        }
      }
      if (hash != item.contentHash || contentSize != item.contentSize) {
        storedNewHashes = true;
      }
      final normalized =
          hash != item.contentHash || contentSize != item.contentSize
          ? item.copyWith(contentHash: hash, contentSize: contentSize)
          : item;
      normalizedExisting.add(normalized);
      if (!item.isTemporary && hash != null) {
        existingByHash.putIfAbsent(hash, () => normalized);
      }
    }

    final accepted = <MediaItem>[];
    final idMappings = <String, String>{};
    final knownHashes = Map<String, MediaItem>.of(existingByHash);
    final knownPaths = Map<String, MediaItem>.of(existingByPath);
    for (final item in items) {
      final sameId = existingById[item.id];
      if (sameId != null && !sameId.isTemporary) {
        idMappings[item.id] = sameId.id;
        continue;
      }
      final incomingPath = item.sourcePath ?? item.localPath;
      final pathMatch = knownPaths[incomingPath];
      if (pathMatch != null) {
        idMappings[item.id] = pathMatch.id;
        await _discardRedundantImportedCopy(item);
        continue;
      }

      final hash = item.contentHash ?? await mediaItemContentHash(item);
      final size = item.contentSize ?? await mediaItemFileSize(item);
      final hashMatch = hash == null ? null : knownHashes[hash];
      if (hashMatch != null) {
        idMappings[item.id] = hashMatch.id;
        await _discardRedundantImportedCopy(item);
        continue;
      }

      // Older folder references may not have a readable scoped bookmark, so
      // their content hash cannot always be refreshed during this import.
      // Fall back only when title, creator, near-exact duration and (when
      // known) file size identify exactly one saved item. If both hashes are
      // available and differ, keep both versions.
      final metadataMatches = <MediaItem>[];
      final normalizedIncoming = item.copyWith(
        contentHash: hash,
        contentSize: size,
      );
      for (final existing in normalizedExisting.where(
        (candidate) => !candidate.isTemporary,
      )) {
        if (!_sameImportedMediaMetadata(existing, normalizedIncoming)) continue;
        final existingHash = existing.contentHash;
        if (hash != null && existingHash != null && hash != existingHash) {
          continue;
        }
        metadataMatches.add(existing);
      }
      if (metadataMatches.length == 1) {
        final metadataMatch = metadataMatches.single;
        idMappings[item.id] = metadataMatch.id;
        await _discardRedundantImportedCopy(item);
        continue;
      }

      final normalized = item.copyWith(contentHash: hash, contentSize: size);
      accepted.add(normalized);
      idMappings[item.id] = item.id;
      if (hash != null) knownHashes[hash] = normalized;
      for (final path in [normalized.sourcePath, normalized.localPath]) {
        if (path != null && path.isNotEmpty) knownPaths[path] = normalized;
      }
    }

    if (accepted.isNotEmpty) {
      final transformed = transformImports == null
          ? accepted
          : await transformImports!(accepted);
      final mergedCurrent = _mergeInspectedMedia(normalizedExisting);
      final savedCurrent = mergedCurrent.where((item) => !item.isTemporary);
      final knownIds = savedCurrent.map((item) => item.id).toSet();
      final knownPaths = <String, MediaItem>{};
      final knownHashes = <String, MediaItem>{};
      for (final item in savedCurrent) {
        for (final path in [item.sourcePath, item.localPath]) {
          if (path != null && path.isNotEmpty) knownPaths[path] = item;
        }
        final hash = item.contentHash;
        if (hash != null) knownHashes.putIfAbsent(hash, () => item);
      }
      final additions = <MediaItem>[];
      final redundantCopies = <MediaItem>[];
      for (final item in transformed) {
        final duplicate = knownIds.contains(item.id)
            ? savedCurrent.firstWhere((current) => current.id == item.id)
            : knownPaths[item.sourcePath ?? item.localPath] ??
                  (item.contentHash == null
                      ? null
                      : knownHashes[item.contentHash]);
        if (duplicate != null) {
          idMappings[item.id] = duplicate.id;
          redundantCopies.add(item);
          continue;
        }
        additions.add(item);
        knownIds.add(item.id);
        for (final path in [item.sourcePath, item.localPath]) {
          if (path != null && path.isNotEmpty) knownPaths[path] = item;
        }
        if (item.contentHash != null) {
          knownHashes[item.contentHash!] = item;
        }
      }
      final promotedIds = additions.map((item) => item.id).toSet();
      await _setMedia([
        ...mergedCurrent.where(
          (item) => !item.isTemporary || !promotedIds.contains(item.id),
        ),
        ...additions,
      ]);
      for (final item in redundantCopies) {
        await _discardRedundantImportedCopy(item);
      }
    } else if (storedNewHashes) {
      await _setMedia(_mergeInspectedMedia(normalizedExisting));
    }
    return idMappings;
  }

  /// Apply slow fingerprint results to the latest in-memory library instead
  /// of writing the stale snapshot that existed before hashing/import hooks.
  /// This preserves concurrent edits, removals, and newly added media.
  List<MediaItem> _mergeInspectedMedia(List<MediaItem> inspected) {
    final inspectedById = {for (final item in inspected) item.id: item};
    return [
      for (final current in state.media)
        if (inspectedById[current.id] case final fingerprint?)
          current.copyWith(
            contentHash: fingerprint.contentHash,
            contentSize: fingerprint.contentSize,
          )
        else
          current,
    ];
  }

  Future<void> _discardRedundantImportedCopy(MediaItem item) async {
    if (item.origin != 'imported' ||
        item.sourcePath == null ||
        item.localPath == item.sourcePath) {
      return;
    }
    try {
      final documents = await getApplicationDocumentsDirectory();
      final managed = Directory('${documents.path}/yureru_media');
      if (!await managed.exists()) return;
      final managedPath = await managed.resolveSymbolicLinks();
      final copiedPath = await File(item.localPath).resolveSymbolicLinks();
      if (copiedPath.startsWith('$managedPath${Platform.pathSeparator}')) {
        await File(item.localPath).delete();
      }
    } catch (_) {
      // Duplicate suppression is more important than best-effort copy cleanup.
    }
  }

  /// Repoints a missing library entry while preserving its metadata and IDs.
  /// Imported files are copied back into Yureru-managed storage; referenced
  /// items keep using the selected path directly.
  Future<void> relinkMediaFile(String id, String replacementPath) async {
    final current = state.byId(id);
    if (current == null || current.isTemporary) return;
    var localPath = replacementPath;
    var origin = current.origin;
    if (current.origin == 'imported') {
      final docs = await getApplicationDocumentsDirectory();
      final dir = Directory('${docs.path}/yureru_media');
      await dir.create(recursive: true);
      final name = replacementPath.split(RegExp(r'[/\\]')).last;
      localPath = '${dir.path}/${DateTime.now().microsecondsSinceEpoch}_$name';
      await File(replacementPath).copy(localPath);
      origin = 'imported';
    } else {
      origin = 'referenced';
    }
    final contentHash = await mediaContentHash(replacementPath, refresh: true);
    final contentSize = await mediaFileSize(replacementPath);
    await _updateMedia(
      id,
      (item) => item.copyWith(
        localPath: localPath,
        sourcePath: replacementPath,
        origin: origin,
        contentHash: contentHash,
        contentSize: contentSize,
      ),
    );
  }

  /// Merges a restored backup by stable media/playlist IDs, updating matching
  /// entries and retaining items that are already present in the library.
  Future<void> mergeBackup({
    required List<MediaItem> media,
    required List<Playlist> playlists,
  }) async {
    // A library may be restored into a Yureru that already imported the same
    // files independently. Resolve stable IDs first, then use the normal
    // fingerprint duplicate check for items whose IDs differ across devices.
    final mediaIdMap = <String, String>{};
    final replacements = <String, MediaItem>{};
    final additions = <MediaItem>[];
    for (final item in media) {
      final current = state.byId(item.id);
      if (current != null && !current.isTemporary) {
        replacements[item.id] = item;
      } else {
        additions.add(item);
      }
    }
    if (replacements.isNotEmpty) {
      await _setMedia([
        for (final current in state.media) replacements[current.id] ?? current,
      ]);
    }
    final importedMappings = await addMedia(additions);
    mediaIdMap.addAll(importedMappings);
    for (final item in replacements.values) {
      mediaIdMap[item.id] = item.id;
    }

    // The same video can arrive under a different ID but with useful details
    // missing on this device. Keep local edits and fill only empty fields from
    // the migration source, so deduplication does not discard lyrics/images.
    final enrichedDuplicates = <String, MediaItem>{};
    for (final incoming in additions) {
      final targetId = importedMappings[incoming.id];
      if (targetId == null || targetId == incoming.id) continue;
      final current = enrichedDuplicates[targetId] ?? state.byId(targetId);
      if (current == null) continue;
      final needsLyricsTiming =
          current.lyricsPath == null && incoming.lyricsPath != null;
      final needsVideoLyricsTiming =
          current.videoLyricsPath == null && incoming.videoLyricsPath != null;
      final needsArtworkLyricsTiming =
          current.artworkLyricsPath == null &&
          incoming.artworkLyricsPath != null;
      enrichedDuplicates[targetId] = current.copyWith(
        artist: current.artist?.trim().isNotEmpty == true
            ? current.artist
            : incoming.artist,
        album: current.album?.trim().isNotEmpty == true
            ? current.album
            : incoming.album,
        albumArtist: current.albumArtist?.trim().isNotEmpty == true
            ? current.albumArtist
            : incoming.albumArtist,
        artworkPath: current.artworkPath ?? incoming.artworkPath,
        thumbnailPath: current.thumbnailPath ?? incoming.thumbnailPath,
        lyricsPath: current.lyricsPath ?? incoming.lyricsPath,
        translatedLyricsPath:
            current.translatedLyricsPath ?? incoming.translatedLyricsPath,
        lyricsOffsetMs: needsLyricsTiming
            ? incoming.lyricsOffsetMs
            : current.lyricsOffsetMs,
        lyricsEditingFinalized: needsLyricsTiming
            ? incoming.lyricsEditingFinalized
            : current.lyricsEditingFinalized,
        videoLyricsPath: current.videoLyricsPath ?? incoming.videoLyricsPath,
        videoLyricsOffsetMs: needsVideoLyricsTiming
            ? incoming.videoLyricsOffsetMs
            : current.videoLyricsOffsetMs,
        artworkLyricsPath:
            current.artworkLyricsPath ?? incoming.artworkLyricsPath,
        artworkLyricsOffsetMs: needsArtworkLyricsTiming
            ? incoming.artworkLyricsOffsetMs
            : current.artworkLyricsOffsetMs,
        artworkLyricsOffsetFollowsVideo: needsArtworkLyricsTiming
            ? incoming.artworkLyricsOffsetFollowsVideo
            : current.artworkLyricsOffsetFollowsVideo,
        artworkAudioPath: current.artworkAudioPath ?? incoming.artworkAudioPath,
      );
    }
    if (enrichedDuplicates.isNotEmpty) {
      await _setMedia([
        for (final current in state.media)
          enrichedDuplicates[current.id] ?? current,
      ]);
    }

    final playlistById = {for (final item in state.playlists) item.id: item};
    for (final item in playlists) {
      final remapped = item.copyWith(
        mediaIds: [for (final id in item.mediaIds) mediaIdMap[id] ?? id],
      );
      playlistById[item.id] = remapped;
    }
    final mergedPlaylists = _refreshSmartPlaylists(
      playlistById.values.toList(),
      state.media,
    );
    state = LibraryState(
      media: state.media,
      playlists: mergedPlaylists,
      loaded: true,
    );
    await _persistCurrentPlaylists();
  }

  /// Attach thumbnails restored from a standalone thumbnail-cache archive.
  /// Existing media records and files stay in place; only missing thumbnail
  /// references are filled in, then the library is persisted once.
  Future<int> mergeThumbnailCache(Map<String, String> thumbnailPaths) async {
    if (thumbnailPaths.isEmpty) return 0;
    var restored = 0;
    final media = <MediaItem>[];
    for (final item in state.media) {
      final path = thumbnailPaths[item.id];
      if (path != null && item.thumbnailPath == null) {
        media.add(item.copyWith(thumbnailPath: path));
        restored++;
      } else {
        media.add(item);
      }
    }
    if (restored > 0) await _setMedia(media);
    return restored;
  }

  /// Adds a playable session-only item without writing it to the repository.
  void addTemporaryMedia(List<MediaItem> items) {
    if (items.isEmpty) return;
    final ids = state.media.map((m) => m.id).toSet();
    final fresh = <MediaItem>[];
    for (final item in items) {
      if (ids.add(item.id)) fresh.add(item);
    }
    if (fresh.isEmpty) return;
    state = LibraryState(
      media: [...state.media, ...fresh],
      playlists: state.playlists,
      loaded: true,
    );
  }

  /// Copies a session-only item into app storage and makes it a normal library item.
  Future<void> saveTemporaryMedia(String id) async {
    final current = state.byId(id);
    if (current == null || !current.isTemporary) return;
    final contentHash = await mediaItemContentHash(current, refresh: true);
    final size = await mediaItemFileSize(current);
    if (contentHash != null) {
      for (final existing in state.savedMedia) {
        var existingHash = existing.contentHash;
        if (size != null && await mediaItemFileSize(existing) == size) {
          existingHash =
              await mediaItemContentHash(existing, refresh: true) ??
              existingHash;
        }
        if (existingHash == contentHash) return;
      }
    }
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/yureru_media');
    await dir.create(recursive: true);
    final name = current.localPath.split(RegExp(r'[/\\]')).last;
    final destination =
        '${dir.path}/${DateTime.now().microsecondsSinceEpoch}_$name';
    await File(current.localPath).copy(destination);
    await _updateMedia(
      id,
      (item) => item.copyWith(
        localPath: destination,
        origin: 'imported',
        sourcePath: current.localPath,
        contentHash: contentHash,
        contentSize: size,
      ),
    );
  }

  /// One update path keeps persistence rules consistent for every media field.
  Future<void> _setMedia(List<MediaItem> media) async {
    final previousPlaylists = state.playlists;
    final playlists = _refreshSmartPlaylists(previousPlaylists, media);
    state = LibraryState(media: media, playlists: playlists, loaded: true);
    await _persistCurrentMedia();
    if (_playlistContentsChanged(previousPlaylists, playlists)) {
      await _persistCurrentPlaylists();
    }
  }

  List<Playlist> _refreshSmartPlaylists(
    List<Playlist> playlists,
    List<MediaItem> media,
  ) => [
    for (final playlist in playlists)
      if (!playlist.isSmart)
        playlist
      else
        playlist.copyWith(
          mediaIds: _smartPlaylistIds(playlist.smartRule!, media),
        ),
  ];

  List<String> _smartPlaylistIds(String rule, List<MediaItem> media) {
    final items = media.where((item) => !item.isTemporary).toList();
    switch (rule) {
      case 'recently_played':
        items.removeWhere((item) => item.lastPlayedAt == null);
        items.sort((a, b) => b.lastPlayedAt!.compareTo(a.lastPlayedAt!));
        break;
      case 'most_played':
        items.removeWhere((item) => item.playCount <= 0);
        items.sort(
          (a, b) => b.recommendationScore.compareTo(a.recommendationScore),
        );
        break;
      case 'never_played':
        items.removeWhere((item) => item.playCount > 0);
        items.sort((a, b) => b.createdAt.compareTo(a.createdAt));
        break;
      case 'recently_added':
        items.sort((a, b) => b.createdAt.compareTo(a.createdAt));
        break;
      case 'without_lyrics':
        items.removeWhere(
          (item) => [
            item.lyricsPath,
            item.videoLyricsPath,
            item.artworkLyricsPath,
          ].any((path) => path != null && path.isNotEmpty),
        );
        items.sort((a, b) => b.createdAt.compareTo(a.createdAt));
        break;
      default:
        return const [];
    }
    return items.map((item) => item.id).toList(growable: false);
  }

  bool _playlistContentsChanged(List<Playlist> before, List<Playlist> after) {
    if (before.length != after.length) return true;
    for (var i = 0; i < before.length; i++) {
      if (before[i].id != after[i].id ||
          before[i].smartRule != after[i].smartRule ||
          before[i].mediaIds.length != after[i].mediaIds.length) {
        return true;
      }
      for (var j = 0; j < before[i].mediaIds.length; j++) {
        if (before[i].mediaIds[j] != after[i].mediaIds[j]) return true;
      }
    }
    return false;
  }

  Future<void> _updateMedia(
    String id,
    MediaItem Function(MediaItem) update,
  ) async {
    if (state.byId(id) == null) return;
    await _setMedia([
      for (final item in state.media) item.id == id ? update(item) : item,
    ]);
  }

  Future<void> recordPlayback(
    String id, {
    DateTime? at,
    bool countAsPlay = true,
  }) async {
    final item = state.byId(id);
    if (item == null || item.isTemporary) return;
    final playedAt = at ?? DateTime.now();
    final dayKey =
        '${playedAt.year.toString().padLeft(4, '0')}-'
        '${playedAt.month.toString().padLeft(2, '0')}-'
        '${playedAt.day.toString().padLeft(2, '0')}';
    final daily = Map<String, int>.from(item.playCountsByDay);
    if (countAsPlay) {
      daily.update(dayKey, (count) => count + 1, ifAbsent: () => 1);
    }
    await _updateMedia(
      id,
      (current) => current.copyWith(
        lastPlayedAt: playedAt,
        playCount: current.playCount + (countAsPlay ? 1 : 0),
        playCountsByDay: daily,
      ),
    );
  }

  Future<void> clearPlaybackHistory() async {
    if (!state.media.any(
      (item) =>
          item.lastPlayedAt != null ||
          item.playCount > 0 ||
          item.playCountsByDay.isNotEmpty,
    )) {
      return;
    }
    await _setMedia([
      for (final item in state.media)
        item.lastPlayedAt == null &&
                item.playCount == 0 &&
                item.playCountsByDay.isEmpty
            ? item
            : item.copyWith(
                lastPlayedAt: null,
                playCount: 0,
                playCountsByDay: const {},
              ),
    ]);
  }

  Future<void> toggleFavorite(String id) async {
    final current = state.byId(id);
    if (current == null || current.isTemporary) return;
    await _updateMedia(
      id,
      (item) => item.copyWith(isFavorite: !item.isFavorite),
    );
  }

  Future<void> updateMediaMetadata(
    String id, {
    required String title,
    required String? artist,
  }) => _updateMedia(id, (item) => item.copyWith(title: title, artist: artist));

  /// Saves the full media details form in one state/persistence update so
  /// playback progress or another metadata change cannot interleave between
  /// separate title, album and artwork writes.
  Future<void> updateMediaDetails(
    String id, {
    required String title,
    required String? artist,
    required String? album,
    required String? albumArtist,
    required int? trackNumber,
    required int? discNumber,
    required String? artworkPath,
    MediaViewAvailability? viewAvailability,
    required String? thumbnailPath,
    required int lyricsOffsetMs,
    bool? separateLyricsByView,
    int? videoLyricsOffsetMs,
    int? artworkLyricsOffsetMs,
    bool artworkLyricsOffsetFollowsVideo = true,
    String? artworkAudioMediaId,
    String? artworkAudioPath,
    int artworkAudioOffsetMs = 0,
    int artworkAudioEndMs = 0,
    bool? viewSyncEnabled,
    int? videoSyncPositionMs,
    int? artworkSyncPositionMs,
  }) async {
    final current = state.byId(id);
    if (current == null) return;
    await _updateMedia(
      id,
      (item) => item.copyWith(
        title: title,
        artist: artist,
        album: album,
        albumArtist: albumArtist,
        trackNumber: trackNumber,
        discNumber: discNumber,
        artworkPath: artworkPath,
        viewAvailability: viewAvailability,
        thumbnailPath: thumbnailPath,
        lyricsOffsetMs: lyricsOffsetMs,
        separateLyricsByView: separateLyricsByView,
        videoLyricsOffsetMs: videoLyricsOffsetMs,
        artworkLyricsOffsetMs: artworkLyricsOffsetMs,
        artworkLyricsOffsetFollowsVideo: artworkLyricsOffsetFollowsVideo,
        artworkAudioMediaId: artworkAudioMediaId,
        artworkAudioPath: artworkAudioPath,
        artworkAudioOffsetMs: artworkAudioOffsetMs,
        artworkAudioEndMs: artworkAudioEndMs,
        viewSyncEnabled: viewSyncEnabled,
        videoSyncPositionMs: videoSyncPositionMs,
        artworkSyncPositionMs: artworkSyncPositionMs,
      ),
    );
    await _deleteManagedImageIfReplaced(current.artworkPath, artworkPath);
    await _deleteManagedImageIfReplaced(current.thumbnailPath, thumbnailPath);
    await _deleteManagedAudioIfReplaced(
      current.artworkAudioPath,
      artworkAudioPath,
    );
  }

  Future<void> _deleteManagedAudioIfReplaced(
    String? oldPath,
    String? newPath,
  ) async {
    if (oldPath == null ||
        oldPath == newPath ||
        !await isYureruManagedPath(oldPath, const {'yureru_audio_sources'})) {
      return;
    }
    if (state.savedMedia.any((item) => item.artworkAudioPath == oldPath)) {
      return;
    }
    if (await TrashStore().referencesPath(oldPath)) return;
    try {
      final file = File(oldPath);
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  Future<void> _deleteManagedImageIfReplaced(
    String? oldPath,
    String? newPath,
  ) async {
    if (oldPath == null || oldPath == newPath) return;
    if (!await isYureruManagedPath(oldPath, const {
      'yureru_artwork',
      'yureru_thumbnails',
    })) {
      return;
    }
    if (state.savedMedia.any(
      (item) => item.artworkPath == oldPath || item.thumbnailPath == oldPath,
    )) {
      return;
    }
    if (await TrashStore().referencesPath(oldPath)) return;
    try {
      await File(oldPath).delete();
    } catch (_) {}
  }

  /// One save for the complete selection. Session-only media is never edited.
  Future<void> updateMediaMetadataBatch(
    Iterable<String> ids,
    MediaMetadataPatch patch,
  ) async {
    patch.validate();
    if (patch.isEmpty) return;
    final available = state.savedMedia.map((m) => m.id).toSet();
    final ordered = ids.toSet().where(available.contains).toList();
    final indices = {for (var i = 0; i < ordered.length; i++) ordered[i]: i};
    final selected = ordered.toSet();
    if (!state.media.any(
      (item) => !item.isTemporary && selected.contains(item.id),
    )) {
      return;
    }
    final before = state;
    final updated = [
      for (final item in state.media)
        if (!item.isTemporary && selected.contains(item.id))
          patch.apply(item, index: indices[item.id]!)
        else
          item,
    ];
    try {
      await _setMedia(updated);
    } catch (_) {
      // Do not undo another edit that completed while this save was pending.
      if (identical(state.media, updated)) {
        state = LibraryState(
          media: before.media,
          playlists: state.playlists,
          loaded: state.loaded,
        );
      }
      rethrow;
    }
  }

  Future<void> updateMediaAlbum(
    String id, {
    required String? album,
    required String? albumArtist,
    required int? trackNumber,
    required int? discNumber,
  }) => _updateMedia(
    id,
    (item) => item.copyWith(
      album: album,
      albumArtist: albumArtist,
      trackNumber: trackNumber,
      discNumber: discNumber,
    ),
  );

  /// Applies one album identity and optional shared cover to selected media.
  Future<void> updateMediaAlbumBatch(
    Iterable<String> ids, {
    required String album,
    required String albumArtist,
    String? artworkPath,
  }) async {
    final selected = ids.toSet();
    if (selected.isEmpty) return;
    final oldArtworkPaths = state.media
        .where((item) => selected.contains(item.id))
        .map((item) => item.artworkPath)
        .whereType<String>()
        .toSet();
    await _setMedia([
      for (final item in state.media)
        if (!item.isTemporary && selected.contains(item.id))
          artworkPath == null
              ? item.copyWith(album: album, albumArtist: albumArtist)
              : item.copyWith(
                  album: album,
                  albumArtist: albumArtist,
                  artworkPath: artworkPath,
                )
        else
          item,
    ]);
    if (artworkPath != null) {
      for (final oldPath in oldArtworkPaths) {
        await _deleteManagedImageIfReplaced(oldPath, artworkPath);
      }
    }
  }

  Future<void> updateMediaArtists(List<String> ids, String? artist) async {
    final selectedIds = ids.toSet();
    if (selectedIds.isEmpty) return;
    await _setMedia([
      for (final item in state.media)
        selectedIds.contains(item.id) ? item.copyWith(artist: artist) : item,
    ]);
  }

  Future<void> updateMediaArtwork(String id, String? path) async {
    final current = state.byId(id);
    if (current == null || current.artworkPath == path) return;
    await _updateMedia(id, (item) => item.copyWith(artworkPath: path));
    await _deleteManagedImageIfReplaced(current.artworkPath, path);
  }

  Future<void> updateMediaThumbnail(String id, String? path) async {
    final current = state.byId(id);
    if (current == null || current.thumbnailPath == path) return;
    await _updateMedia(id, (item) => item.copyWith(thumbnailPath: path));
    await _deleteManagedImageIfReplaced(current.thumbnailPath, path);
  }

  Future<void> updateMediaLyrics(String id, String? path) async {
    final current = state.byId(id);
    if (current == null ||
        (current.lyricsPath == path &&
            (path == null || !current.lyricsButtonHidden))) {
      return;
    }
    await _updateMedia(
      id,
      (item) => item.copyWith(
        lyricsPath: path,
        lyricsButtonHidden: path == null ? item.lyricsButtonHidden : false,
      ),
    );
    await _deleteManagedLyricsIfReplaced(current.lyricsPath, path);
  }

  Future<void> _deleteManagedLyricsIfReplaced(
    String? oldPath,
    String? newPath,
  ) async {
    if (oldPath == null ||
        oldPath == newPath ||
        !await isYureruManagedPath(oldPath, const {'yureru_lyrics'})) {
      return;
    }
    bool referencesPath(Iterable<Object?> paths) =>
        paths.any((path) => path == oldPath);
    if (state.savedMedia.any(
      (item) => referencesPath([
        item.lyricsPath,
        item.translatedLyricsPath,
        item.videoLyricsPath,
        item.artworkLyricsPath,
      ]),
    )) {
      return;
    }
    // Deleted media remains recoverable from Trash for 30 days, so keep any
    // managed file still referenced by a trash entry as well.
    if (await TrashStore().referencesPath(oldPath)) return;
    try {
      final file = File(oldPath);
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  Future<void> updateTranslatedLyrics(String id, String? path) async {
    final current = state.byId(id);
    if (current == null || current.translatedLyricsPath == path) return;
    await _updateMedia(id, (item) => item.copyWith(translatedLyricsPath: path));
  }

  Future<void> setLyricsEditingFinalized(String id, bool finalized) async {
    final current = state.byId(id);
    if (current == null || current.lyricsEditingFinalized == finalized) return;
    await _updateMedia(
      id,
      (item) => item.copyWith(lyricsEditingFinalized: finalized),
    );
  }

  Future<void> setLyricsButtonHidden(String id, bool hidden) async {
    final current = state.byId(id);
    if (current == null || current.lyricsButtonHidden == hidden) return;
    await _updateMedia(id, (item) => item.copyWith(lyricsButtonHidden: hidden));
  }

  Future<void> updateMediaLyricsOffset(String id, int offsetMs) async {
    final current = state.byId(id);
    if (current == null || current.lyricsOffsetMs == offsetMs) return;
    await _updateMedia(id, (item) => item.copyWith(lyricsOffsetMs: offsetMs));
  }

  Future<void> setSeparateLyricsByView(String id, bool separate) async {
    final current = state.byId(id);
    if (current == null || current.separateLyricsByView == separate) return;
    await _updateMedia(
      id,
      (item) => item.copyWith(
        separateLyricsByView: separate,
        // Start both views at the existing shared timing. The user can then
        // adjust artwork and video independently without separate LRC files.
        videoLyricsOffsetMs: separate
            ? item.lyricsOffsetMs
            : item.videoLyricsOffsetMs,
        artworkLyricsOffsetMs: separate
            ? item.lyricsOffsetMs
            : item.artworkLyricsOffsetMs,
        // Both views start at the shared offset, then remain independent.
        // Keeping this linked made editing video lyrics silently shift the
        // artwork lyrics again, even after separate timing was enabled.
        artworkLyricsOffsetFollowsVideo: false,
      ),
    );
  }

  Future<void> updateMediaLyricsForView(
    String id, {
    required bool artwork,
    required String? path,
  }) async {
    final current = state.byId(id);
    if (current == null) return;
    if (!current.separateLyricsByView) {
      await updateMediaLyrics(id, path);
      return;
    }
    await _updateMedia(
      id,
      (item) => artwork
          ? item.copyWith(
              artworkLyricsPath: path,
              lyricsButtonHidden: path == null
                  ? item.lyricsButtonHidden
                  : false,
            )
          : item.copyWith(
              videoLyricsPath: path,
              lyricsButtonHidden: path == null
                  ? item.lyricsButtonHidden
                  : false,
            ),
    );
    await _deleteManagedLyricsIfReplaced(
      artwork ? current.artworkLyricsPath : current.videoLyricsPath,
      path,
    );
  }

  Future<void> updateMediaLyricsOffsetForView(
    String id, {
    required bool artwork,
    required int offsetMs,
  }) async {
    final current = state.byId(id);
    if (current == null) return;
    if (!current.separateLyricsByView &&
        current.artworkAudioMediaId == null &&
        current.artworkAudioPath == null &&
        current.artworkLyricsOffsetFollowsVideo) {
      await updateMediaLyricsOffset(id, offsetMs);
      return;
    }
    await _updateMedia(
      id,
      (item) => artwork
          ? item.copyWith(
              artworkLyricsOffsetMs: offsetMs,
              artworkLyricsOffsetFollowsVideo: false,
            )
          : item.copyWith(videoLyricsOffsetMs: offsetMs),
    );
  }

  Future<void> setArtworkLyricsOffsetFollowsVideo(
    String id,
    bool followsVideo,
  ) async {
    final current = state.byId(id);
    if (current == null ||
        current.artworkLyricsOffsetFollowsVideo == followsVideo) {
      return;
    }
    await _updateMedia(
      id,
      (item) => item.copyWith(
        artworkLyricsOffsetFollowsVideo: followsVideo,
        artworkLyricsOffsetMs: followsVideo
            ? item.lyricsOffsetForView(artwork: false)
            : item.artworkLyricsOffsetMs,
      ),
    );
  }

  Future<void> updateRelativeLyricsTiming(
    String id, {
    required int artworkOffsetMs,
    required int videoOffsetFromArtworkMs,
  }) async {
    final current = state.byId(id);
    if (current == null) return;
    await _updateMedia(
      id,
      (item) => item.copyWith(
        separateLyricsByView: true,
        artworkLyricsOffsetMs: artworkOffsetMs,
        videoLyricsOffsetMs: artworkOffsetMs + videoOffsetFromArtworkMs,
        artworkLyricsOffsetFollowsVideo: false,
      ),
    );
  }

  Future<void> removeMedia(String id) async {
    final removed = state.media.where((e) => e.id == id).toList();
    if (removed.isEmpty || removed.first.isTemporary) return;
    final playlistPositions = <String, List<int>>{};
    for (final playlist in state.playlists) {
      if (!playlist.isSmart) {
        final positions = <int>[];
        for (var index = 0; index < playlist.mediaIds.length; index++) {
          if (playlist.mediaIds[index] == id) positions.add(index);
        }
        if (positions.isNotEmpty) playlistPositions[playlist.id] = positions;
      }
    }
    await TrashStore().saveMedia(removed.first, playlistPositions);
    final m = state.media.where((e) => e.id != id).toList();
    final p = state.playlists
        .map(
          (pl) =>
              pl.copyWith(mediaIds: pl.mediaIds.where((x) => x != id).toList()),
        )
        .toList();
    final updatedPlaylists = _refreshSmartPlaylists(p, m);
    state = LibraryState(media: m, playlists: updatedPlaylists, loaded: true);
    await _persistCurrentMedia();
    await _persistCurrentPlaylists();
  }

  Future<Playlist> createPlaylist(String name) async {
    final pl = Playlist(
      name: name.trim().isEmpty ? 'New Playlist' : name.trim(),
    );
    final p = [...state.playlists, pl];
    state = LibraryState(media: state.media, playlists: p, loaded: true);
    await _persistCurrentPlaylists();
    return pl;
  }

  Future<Playlist> createSmartPlaylist(String name, String rule) async {
    const supportedRules = {
      'recently_played',
      'most_played',
      'never_played',
      'recently_added',
      'without_lyrics',
    };
    if (!supportedRules.contains(rule)) {
      throw ArgumentError.value(rule, 'rule', 'Unknown smart playlist rule');
    }
    final playlist = Playlist(
      name: name.trim().isEmpty ? 'Smart Playlist' : name.trim(),
      smartRule: rule,
      mediaIds: _smartPlaylistIds(rule, state.savedMedia),
    );
    final playlists = [...state.playlists, playlist];
    state = LibraryState(
      media: state.media,
      playlists: playlists,
      loaded: true,
    );
    await _persistCurrentPlaylists();
    return playlist;
  }

  Future<void> renamePlaylist(String id, String name) async {
    final clean = name.trim().isEmpty ? 'New Playlist' : name.trim();
    final p = state.playlists
        .map((pl) => pl.id == id ? pl.copyWith(name: clean) : pl)
        .toList();
    state = LibraryState(media: state.media, playlists: p, loaded: true);
    await _persistCurrentPlaylists();
  }

  Future<void> setPlaylistImagePriority(String id, String? priority) async {
    final current = state.playlistById(id);
    if (current == null || current.imagePriority == priority) return;
    final playlists = state.playlists
        .map(
          (playlist) => playlist.id == id
              ? playlist.copyWith(imagePriority: priority)
              : playlist,
        )
        .toList();
    state = LibraryState(
      media: state.media,
      playlists: playlists,
      loaded: true,
    );
    await _persistCurrentPlaylists();
  }

  Future<void> setPlaylistArtworkPath(String id, String? path) async {
    final current = state.playlistById(id);
    if (current == null || current.artworkPath == path) return;
    final playlists = state.playlists
        .map(
          (playlist) => playlist.id == id
              ? playlist.copyWith(artworkPath: path)
              : playlist,
        )
        .toList();
    state = LibraryState(
      media: state.media,
      playlists: playlists,
      loaded: true,
    );
    await _persistCurrentPlaylists();
    final oldPath = current.artworkPath;
    if (oldPath == null ||
        oldPath == path ||
        !await isYureruManagedPath(oldPath, const {
          'yureru_playlist_artwork',
        })) {
      return;
    }
    if (state.playlists.any(
      (playlist) => playlist.id != id && playlist.artworkPath == oldPath,
    )) {
      return;
    }
    if (await TrashStore().referencesPath(oldPath)) return;
    try {
      final file = File(oldPath);
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  /// Persist a probed duration so lists show it instantly next launch.
  /// No-op when unknown or unchanged (avoids prefs churn).
  Future<void> setDurationMs(String id, int ms) async {
    if (ms <= 0) return;
    final cur = state.byId(id);
    if (cur == null || cur.durationMs == ms) return;
    await _updateMedia(id, (item) => item.copyWith(durationMs: ms));
  }

  Future<void> deletePlaylist(String id) async {
    final removed = state.playlistById(id);
    if (removed != null) await TrashStore().savePlaylist(removed);
    final p = state.playlists.where((e) => e.id != id).toList();
    state = LibraryState(media: state.media, playlists: p, loaded: true);
    await _persistCurrentPlaylists();
  }

  Future<void> restoreTrashEntry(TrashEntry entry) async {
    if (entry.type == 'media') {
      final media = MediaItem.fromJson(entry.data);
      if (state.byId(media.id) != null) {
        // Keep the recoverable copy when an import or restore created an ID
        // collision. Dropping it here would silently destroy the only backup.
        return;
      }
      await _setMedia([...state.media, media]);
      final playlists = [
        for (final playlist in state.playlists)
          if (entry.playlistPositions.containsKey(playlist.id) &&
              !playlist.isSmart)
            playlist.copyWith(
              mediaIds: entry.playlistPositions[playlist.id]!
                  .fold<List<String>>(
                    playlist.mediaIds,
                    (mediaIds, position) =>
                        _insertAt(mediaIds, media.id, position),
                  ),
            )
          else
            playlist,
      ];
      state = LibraryState(
        media: state.media,
        playlists: playlists,
        loaded: true,
      );
      await _persistCurrentPlaylists();
    } else if (entry.type == 'playlist') {
      final playlist = Playlist.fromJson(entry.data);
      if (state.playlistById(playlist.id) != null) {
        // As with media, leave the trash entry available for manual recovery.
        return;
      } else {
        final playlists = _refreshSmartPlaylists([
          ...state.playlists,
          playlist,
        ], state.media);
        state = LibraryState(
          media: state.media,
          playlists: playlists,
          loaded: true,
        );
        await _persistCurrentPlaylists();
      }
    }
    await TrashStore().remove(entry.id);
  }

  List<String> _insertAt(List<String> source, String value, int index) {
    final result = [...source];
    result.insert(index.clamp(0, result.length), value);
    return result;
  }

  Future<void> addToPlaylist(String playlistId, String mediaId) async {
    await addMediaToPlaylist(playlistId, [mediaId]);
  }

  Future<int> addMediaToPlaylist(
    String playlistId,
    List<String> mediaIds,
  ) async {
    final playlist = state.playlistById(playlistId);
    if (playlist == null || playlist.isSmart) return 0;
    // Playlist order is a sequence, so repeated IDs are valid entries. Keep
    // the caller's order and multiplicity (including repeated Space items).
    final additions = mediaIds.toList(growable: false);
    if (additions.isEmpty) return 0;
    final p = state.playlists.map((pl) {
      if (pl.id != playlistId) return pl;
      return pl.copyWith(mediaIds: [...pl.mediaIds, ...additions]);
    }).toList();
    state = LibraryState(media: state.media, playlists: p, loaded: true);
    await _persistCurrentPlaylists();
    return additions.length;
  }

  Future<void> removeFromPlaylist(String playlistId, String mediaId) async {
    final playlist = state.playlistById(playlistId);
    if (playlist == null || playlist.isSmart) return;
    final index = playlist.mediaIds.indexOf(mediaId);
    if (index < 0) return;
    await removePlaylistEntryAt(playlistId, index);
  }

  Future<void> removePlaylistEntryAt(String playlistId, int index) async {
    await removePlaylistEntriesAt(playlistId, [index]);
  }

  Future<void> removePlaylistEntriesAt(
    String playlistId,
    Iterable<int> indices,
  ) async {
    final playlist = state.playlistById(playlistId);
    if (playlist == null || playlist.isSmart) return;
    final validIndices = indices
        .where((index) => index >= 0 && index < playlist.mediaIds.length)
        .toSet();
    if (validIndices.isEmpty) return;
    final ids = [
      for (var index = 0; index < playlist.mediaIds.length; index++)
        if (!validIndices.contains(index)) playlist.mediaIds[index],
    ];
    final playlists = state.playlists
        .map(
          (item) => item.id == playlistId ? item.copyWith(mediaIds: ids) : item,
        )
        .toList();
    state = LibraryState(
      media: state.media,
      playlists: playlists,
      loaded: true,
    );
    await _persistCurrentPlaylists();
  }

  Future<void> removeMediaFromPlaylist(
    String playlistId,
    Iterable<String> mediaIds,
  ) async {
    if (state.playlistById(playlistId)?.isSmart ?? true) return;
    final toRemove = mediaIds.toSet();
    final p = state.playlists
        .map(
          (pl) => pl.id != playlistId
              ? pl
              : pl.copyWith(
                  mediaIds: pl.mediaIds
                      .where((x) => !toRemove.contains(x))
                      .toList(),
                ),
        )
        .toList();
    state = LibraryState(media: state.media, playlists: p, loaded: true);
    await _persistCurrentPlaylists();
  }

  /// Reorders the playlist collection itself in the saved manual order.
  Future<void> reorderPlaylists(int from, int to) async {
    final playlists = [...state.playlists];
    if (from < 0 ||
        from >= playlists.length ||
        to < 0 ||
        to >= playlists.length) {
      return;
    }
    if (from == to) return;
    playlists.insert(to, playlists.removeAt(from));
    state = LibraryState(
      media: state.media,
      playlists: playlists,
      loaded: true,
    );
    await _persistCurrentPlaylists();
  }

  Future<void> reorderPlaylist(String playlistId, int from, int to) async {
    final playlist = state.playlistById(playlistId);
    if (playlist == null ||
        playlist.isSmart ||
        from < 0 ||
        from >= playlist.mediaIds.length) {
      return;
    }
    final ids = [...playlist.mediaIds];
    if (to < 0 || to >= ids.length || from == to) return;
    ids.insert(to, ids.removeAt(from));
    final playlists = state.playlists
        .map(
          (item) => item.id == playlistId ? item.copyWith(mediaIds: ids) : item,
        )
        .toList();
    state = LibraryState(
      media: state.media,
      playlists: playlists,
      loaded: true,
    );
    await _persistCurrentPlaylists();
  }

  Future<void> reorderMedia(int from, int to) async {
    if (from < 0 || from >= state.media.length) return;
    final media = [...state.media];
    if (to < 0 || to >= media.length || from == to) return;
    media.insert(to, media.removeAt(from));
    await _setMedia(media);
  }
}
