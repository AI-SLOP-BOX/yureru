import 'dart:collection';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../domain/models.dart';

const _maxHashCacheEntries = 512;
final _hashCache = LinkedHashMap<String, Future<String?>>();

/// Returns a full-file SHA-256 for local media. The cache is invalidated when
/// the path, size, or modification time changes.
Future<String?> mediaContentHash(String path, {bool refresh = false}) async {
  if (path.startsWith('http://') || path.startsWith('https://')) return null;
  // A file can change while an import or fingerprint scan is reading it. Retry
  // briefly, then leave the fingerprint unset rather than recurse forever.
  for (var attempt = 0; attempt < 3; attempt++) {
    try {
      final file = File(path);
      final resolvedPath = await file.resolveSymbolicLinks();
      final resolved = File(resolvedPath);
      final before = await resolved.stat();
      if (before.type != FileSystemEntityType.file || before.size == 0) {
        return null;
      }
      final key =
          '$resolvedPath\u0000${before.size}\u0000${before.modified.microsecondsSinceEpoch}';
      final cached = _hashCache.remove(key);
      final pending = !refresh && cached != null
          ? cached
          : sha256
                .bind(resolved.openRead())
                .first
                .then<String?>((digest) => digest.toString())
                .catchError((Object _) => null);
      _hashCache[key] = pending;
      while (_hashCache.length > _maxHashCacheEntries) {
        _hashCache.remove(_hashCache.keys.first);
      }

      final hash = await pending;
      final after = await resolved.stat();
      if (after.size == before.size && after.modified == before.modified) {
        return hash;
      }
      _hashCache.remove(key);
      refresh = true;
    } on FileSystemException {
      return null;
    }
  }
  return null;
}

Future<String?> mediaItemContentHash(
  MediaItem item, {
  bool refresh = false,
}) async {
  final paths = item.origin == 'imported'
      ? [item.localPath, item.sourcePath]
      : [item.sourcePath, item.localPath];
  for (final path in paths) {
    if (path == null || path.isEmpty) continue;
    final hash = await mediaContentHash(path, refresh: refresh);
    if (hash != null) return hash;
  }
  return null;
}

Future<int?> mediaItemFileSize(MediaItem item) async {
  final paths = item.origin == 'imported'
      ? [item.localPath, item.sourcePath]
      : [item.sourcePath, item.localPath];
  for (final path in paths) {
    if (path == null || path.isEmpty) continue;
    final size = await mediaFileSize(path);
    if (size != null) return size;
  }
  return null;
}

Future<int?> mediaFileSize(String path) async {
  if (path.startsWith('http://') || path.startsWith('https://')) return null;
  try {
    final stat = await File(path).stat();
    if (stat.type == FileSystemEntityType.file) return stat.size;
  } on FileSystemException {
    // The selected path may have been removed between selection and import.
  }
  return null;
}
