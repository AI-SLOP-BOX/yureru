import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

void traceDetachedPip(String message) {
  if (!kDebugMode) return;
  final line = '${DateTime.now().toIso8601String()} $message\n';
  debugPrint('[Yureru PiP] ${message.replaceAll('\n', ' ')}');
  unawaited(_appendDetachedPipTrace(line));
}

Future<void> _appendDetachedPipTrace(String line) async {
  try {
    // macOS sandboxed apps cannot write to /tmp. Keep diagnostics inside the
    // app's writable support directory so a real PiP run can be inspected.
    final directory = await getApplicationSupportDirectory();
    await File(
      '${directory.path}/yureru-pip-sync.log',
    ).writeAsString(line, mode: FileMode.append, flush: true);
  } catch (_) {
    // Diagnostics must never affect playback.
  }
}
