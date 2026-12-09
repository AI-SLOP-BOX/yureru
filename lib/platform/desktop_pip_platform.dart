import 'dart:io';

/// True when PiP is shown in a separate Flutter window on desktop.
bool get supportsDetachedDesktopPip =>
    Platform.isMacOS || Platform.isWindows || Platform.isLinux;
