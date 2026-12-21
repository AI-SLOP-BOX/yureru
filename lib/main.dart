import 'dart:io';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:window_manager/window_manager.dart';
import 'app_state.dart';
import 'presentation/i18n.dart';
import 'presentation/shell.dart';
import 'presentation/theme.dart';
import 'platform/desktop_pip_window.dart';
import 'platform/desktop_pip_trace.dart';

Future<void> main(List<String> args) async {
  traceDetachedPip('engine main entered args=${args.length}');
  WidgetsFlutterBinding.ensureInitialized();
  Map<String, Object?>? childWindowArguments;
  if (Platform.isMacOS || Platform.isWindows || Platform.isLinux) {
    traceDetachedPip('engine initializing window manager');
    await windowManager.ensureInitialized();
    traceDetachedPip('engine reading window arguments');
    final controller = await WindowController.fromCurrentEngine();
    childWindowArguments = detachedPipArguments(controller.arguments);
    traceDetachedPip(
      'engine window args read child=${childWindowArguments != null}',
    );
  }
  traceDetachedPip('engine initializing media kit');
  MediaKit.ensureInitialized();
  traceDetachedPip('engine media kit initialized');
  if (Platform.isAndroid) {
    await SystemChrome.setPreferredOrientations(const [
      DeviceOrientation.portraitUp,
    ]);
  }
  if (childWindowArguments != null) {
    traceDetachedPip('engine starting detached PiP window');
    await runDetachedPipWindow(childWindowArguments);
    return;
  }
  runApp(const ProviderScope(child: YureruApp()));
}

class YureruApp extends ConsumerWidget {
  const YureruApp({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (Platform.isAndroid) {
      ref.listen<bool>(immersiveModeProvider, (_, _) => _syncOrientation(ref));
      ref.listen<bool>(cinemaModeProvider, (_, _) => _syncOrientation(ref));
    }
    final activeLocale = ref.watch(activeLocaleProvider);
    final isRtl = ref.watch(isRtlProvider);
    final currentThemeMode = ref.watch(themeModeProvider);
    final appearance = ref.watch(appearanceColorsProvider);

    return MaterialApp(
      title: 'Yureru',
      debugShowCheckedModeBanner: false,
      scrollBehavior: const MaterialScrollBehavior().copyWith(
        dragDevices: PointerDeviceKind.values.toSet(),
      ),
      locale: activeLocale,
      theme: yureruLightTheme(
        accentColor: Color(appearance.accent),
        backgroundColor: Color(appearance.lightBackground),
        surfaceColor: appearance.lightSurface == null
            ? null
            : Color(appearance.lightSurface!),
        textColor: appearance.lightText == null
            ? null
            : Color(appearance.lightText!),
        cornerRadius: appearance.cornerRadius,
        fontScale: appearance.fontScale,
      ),
      darkTheme: yureruDarkTheme(
        accentColor: Color(appearance.accent),
        backgroundColor: Color(appearance.darkBackground),
        surfaceColor: appearance.darkSurface == null
            ? null
            : Color(appearance.darkSurface!),
        textColor: appearance.darkText == null
            ? null
            : Color(appearance.darkText!),
        cornerRadius: appearance.cornerRadius,
        fontScale: appearance.fontScale,
      ),
      themeMode: currentThemeMode,
      themeAnimationDuration: Duration.zero,
      builder: (context, child) {
        return Directionality(
          textDirection: isRtl ? TextDirection.rtl : TextDirection.ltr,
          child: child ?? const SizedBox.shrink(),
        );
      },
      home: const AppShell(),
    );
  }

  void _syncOrientation(WidgetRef ref) {
    final videoExpanded =
        ref.read(immersiveModeProvider) || ref.read(cinemaModeProvider);
    SystemChrome.setPreferredOrientations(
      videoExpanded
          ? const [
              DeviceOrientation.portraitUp,
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ]
          : const [DeviceOrientation.portraitUp],
    );
  }
}
