import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import 'managed_paths.dart';
import '../domain/models.dart';

class TrashEntry {
  const TrashEntry({
    required this.id,
    required this.type,
    required this.deletedAt,
    required this.data,
    this.playlistPositions = const {},
  });

  final String id;
  final String type;
  final DateTime deletedAt;
  final Map<String, dynamic> data;
  final Map<String, List<int>> playlistPositions;

  Map<String, Object?> toJson() => {
    'id': id,
    'type': type,
    'deletedAt': deletedAt.toIso8601String(),
    'data': data,
    'playlistPositions': playlistPositions,
  };

  factory TrashEntry.fromJson(Map<String, dynamic> json) => TrashEntry(
    id: json['id'] as String,
    type: json['type'] as String,
    deletedAt: DateTime.parse(json['deletedAt'] as String),
    data: Map<String, dynamic>.from(json['data'] as Map),
    playlistPositions: (json['playlistPositions'] as Map? ?? const {}).map((
      key,
      value,
    ) {
      final positions = value is List
          ? value.whereType<num>().map((position) => position.toInt()).toList()
          : value is num
          // Read trash entries written before duplicate playlist items were
          // supported; the old format stored a single position per playlist.
          ? [value.toInt()]
          : const <int>[];
      return MapEntry(key.toString(), positions);
    }),
  );
}

class TrashStore {
  static const _key = 'yureru.trash.v1';
  static const retention = Duration(days: 30);
  static Future<void> _mutationQueue = Future<void>.value();

  Future<T> _serializeMutation<T>(Future<T> Function() action) {
    final operation = _mutationQueue.then((_) => action());
    _mutationQueue = operation.then<void>((_) {}, onError: (_, _) {});
    return operation;
  }

  Future<List<TrashEntry>> load() async {
    final prefs = await SharedPreferences.getInstance();
    try {
      final raw = prefs.getString(_key);
      if (raw == null) return [];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      final entries = <TrashEntry>[];
      for (final item in decoded) {
        if (item is! Map) continue;
        try {
          entries.add(TrashEntry.fromJson(Map<String, dynamic>.from(item)));
        } catch (_) {}
      }
      return entries;
    } catch (_) {
      return [];
    }
  }

  Future<void> saveMedia(
    MediaItem media,
    Map<String, List<int>> playlistPositions,
  ) => _append(
    TrashEntry(
      id: 'media:${media.id}',
      type: 'media',
      deletedAt: DateTime.now(),
      data: media.toJson(),
      playlistPositions: playlistPositions,
    ),
  );

  Future<void> savePlaylist(Playlist playlist) => _append(
    TrashEntry(
      id: 'playlist:${playlist.id}',
      type: 'playlist',
      deletedAt: DateTime.now(),
      data: playlist.toJson(),
    ),
  );

  Future<void> remove(String id) => _serializeMutation(() async {
    final entries = await load();
    entries.removeWhere((entry) => entry.id == id);
    await _write(entries);
  });

  /// Whether any recoverable Trash entry still depends on [path].
  Future<bool> referencesPath(String path) async {
    if (path.isEmpty) return false;
    return (await load()).any((entry) => _filePaths(entry).contains(path));
  }

  /// Permanently removes trash records and deletes their app-managed files
  /// only when no active library item or remaining trash record references them.
  /// Original files outside Yureru's managed folders are never deleted.
  Future<bool> permanentlyDelete(
    Iterable<String> ids,
    Set<String> activePaths,
  ) => _serializeMutation(() async {
    final entries = await load();
    final idsToDelete = ids.toSet();
    final removed = entries.where((entry) => idsToDelete.contains(entry.id));
    if (removed.isEmpty) return true;
    // A record that is not being deleted may still reference the same file.
    final pathsKeptByTrash = <String>{
      for (final entry in entries.where(
        (entry) => !idsToDelete.contains(entry.id),
      ))
        ..._filePaths(entry),
    };
    // One locked file must not prevent the rest of the trash from emptying.
    // Keep only records whose own managed files could not be removed.
    final failedIds = <String>{};
    for (final entry in removed) {
      final entryPaths = _filePaths(entry);
      // Preserve the whole entry while its decoded/queued media is in use.
      // Otherwise its managed files would become orphaned after playback ends.
      if (entryPaths.any(activePaths.contains)) {
        failedIds.add(entry.id);
        continue;
      }
      for (final path in entryPaths) {
        if (pathsKeptByTrash.contains(path) ||
            !await isYureruManagedPath(path, _managedFolders)) {
          continue;
        }
        try {
          final file = File(path);
          if (await file.exists()) await file.delete();
        } catch (_) {
          failedIds.add(entry.id);
        }
      }
    }
    await _write(
      entries
          .where(
            (entry) =>
                !idsToDelete.contains(entry.id) || failedIds.contains(entry.id),
          )
          .toList(),
    );
    return failedIds.isEmpty;
  });

  Future<void> purgeExpired(
    Set<String> activePaths,
  ) => _serializeMutation(() async {
    final entries = await load();
    final cutoff = DateTime.now().subtract(retention);
    final expired = entries.where((entry) => entry.deletedAt.isBefore(cutoff));
    // Do not drop an expired record while its media is still in use. Otherwise
    // playback can keep the file alive after its last recovery record is gone.
    final retainedIds = <String>{
      for (final entry in expired)
        if (_filePaths(entry).any(activePaths.contains)) entry.id,
    };
    // A path can be shared by multiple trash records. Preserve files referenced
    // by unexpired records or by expired records retained for active playback.
    final pathsKeptByTrash = <String>{
      for (final entry in entries.where(
        (entry) =>
            !entry.deletedAt.isBefore(cutoff) || retainedIds.contains(entry.id),
      ))
        ..._filePaths(entry),
    };
    for (final entry in expired.where(
      (entry) => !retainedIds.contains(entry.id),
    )) {
      for (final path in _filePaths(entry)) {
        if (pathsKeptByTrash.contains(path) ||
            !await isYureruManagedPath(path, _managedFolders)) {
          continue;
        }
        try {
          final file = File(path);
          if (await file.exists()) await file.delete();
        } catch (_) {
          // Keep the recovery record if cleanup fails; a later startup can
          // retry after a locked file is released.
          retainedIds.add(entry.id);
          pathsKeptByTrash.addAll(_filePaths(entry));
          break;
        }
      }
    }
    entries.removeWhere(
      (entry) =>
          entry.deletedAt.isBefore(cutoff) && !retainedIds.contains(entry.id),
    );
    await _write(entries);
  });

  Set<String> _filePaths(TrashEntry entry) {
    final values = entry.type == 'media'
        ? [
            entry.data['localPath'],
            entry.data['artworkPath'],
            entry.data['thumbnailPath'],
            entry.data['lyricsPath'],
            entry.data['translatedLyricsPath'],
            entry.data['videoLyricsPath'],
            entry.data['artworkLyricsPath'],
            entry.data['artworkAudioPath'],
          ]
        : entry.type == 'playlist'
        ? [entry.data['artworkPath']]
        : const <Object?>[];
    return values.whereType<String>().where((path) => path.isNotEmpty).toSet();
  }

  Future<void> _append(TrashEntry entry) => _serializeMutation(() async {
    final entries = await load()
      ..removeWhere((old) => old.id == entry.id);
    entries.insert(0, entry);
    await _write(entries);
  });

  Future<void> _write(List<TrashEntry> entries) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _key,
      jsonEncode(entries.map((entry) => entry.toJson()).toList()),
    );
  }

  static const _managedFolders = {
    'yureru_media',
    'yureru_artwork',
    'yureru_thumbnails',
    'yureru_thumbs',
    'yureru_lyrics',
    'yureru_audio_sources',
    'yureru_playlist_artwork',
  };
}
