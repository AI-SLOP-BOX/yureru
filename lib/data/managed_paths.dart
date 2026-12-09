import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// Returns true only for files inside Yureru-owned storage directories.
/// Folder names alone are not sufficient: a user's original media can live in
/// a directory that happens to have the same name.
Future<bool> isYureruManagedPath(String path, Set<String> folders) async {
  if (path.isEmpty || folders.isEmpty) return false;
  final target = await _resolvedPath(path);
  final roots = <String>[];
  try {
    final documents = await getApplicationDocumentsDirectory();
    final support = await getApplicationSupportDirectory();
    final temporary = await getTemporaryDirectory();
    for (final base in [documents, support, temporary]) {
      for (final folder in folders) {
        roots.add(await _resolvedPath('${base.path}/$folder'));
      }
    }
  } catch (_) {
    return false;
  }
  final separator = Platform.pathSeparator;
  final comparableTarget = Platform.isWindows ? target.toLowerCase() : target;
  for (final root in roots) {
    final comparableRoot = Platform.isWindows ? root.toLowerCase() : root;
    if (comparableTarget.startsWith('$comparableRoot$separator')) return true;
  }
  return false;
}

Future<String> _resolvedPath(String path) async {
  final file = File(path);
  try {
    return await file.resolveSymbolicLinks();
  } on FileSystemException {
    // Files may already be missing. Resolve lexical `..` segments before
    // checking the containing app-managed directory.
    return file.absolute.uri.normalizePath().toFilePath();
  }
}
