import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:async';
import '../app_state.dart';
import '../extensions/extension_runtime.dart';
import '../data/thumbnails.dart';
import '../data/importer.dart' show isVideoPath;
import '../data/session.dart';
import '../domain/models.dart';
import '../platform/system_media_provider.dart';
import '../platform/keyboard_shortcuts.dart';
import '../platform/window_utils.dart';
import '../platform/desktop_pip_window.dart';
import '../platform/desktop_pip_platform.dart';
import 'i18n.dart';
import '../playback/playback_controller.dart';
import 'nav.dart';
import 'layout_metrics.dart';
import 'theme.dart';

import 'screens/home_screen.dart';
import 'screens/immersive_player_screen.dart';
import 'screens/playlist_detail_screen.dart';
import 'screens/playlists_screen.dart';
import 'screens/settings_screen.dart';
import 'screens/space_screen.dart';
import 'screens/videos_screen.dart';
import 'widgets/mini_player.dart';
import 'widgets/ambient_backdrop.dart';
import 'widgets/player_card.dart';
import 'widgets/queue_panel.dart';
import 'widgets/search_overlay.dart';
import 'widgets/sidebar.dart';
import 'widgets/shell_chrome.dart';
import 'widgets/top_bar.dart';
import 'widgets/desktop_menu_bar.dart';
import 'widgets/transport_bar.dart';
import 'widgets/thumb_image.dart';
import 'widgets/temporary_space_drop_target.dart';
import 'widgets/yureru_logo.dart';
import 'widgets/extension_track_actions.dart';

/// 3-pane desktop shell (sidebar / center / queue) + bottom transport bar.
/// Wide (>=1000px): target design layout. Narrow: nav bar + mini player.
class AppShell extends ConsumerStatefulWidget {
  const AppShell({super.key});
  @override
  ConsumerState<AppShell> createState() => _AppShellState();
}

class _AppShellState extends ConsumerState<AppShell>
    with WidgetsBindingObserver {
  static const _appExitChannel = MethodChannel('yureru/app_exit');
  static const _pipChannel = MethodChannel('yureru/media_picker');
  static const _pipHandoffChannel = MethodChannel('yureru/pip_handoff');
  static const _nativeMenuChannel = MethodChannel('yureru/native_menu');
  static const _firstLaunchCompleteKey = 'yureru_first_launch_complete_v1';
  Nav nav = Nav.library;
  String? detailPlaylistId;
  bool spaceOpen = false;
  bool _compactDrawerOpen = false;
  Nav _detailFrom = Nav.library;

  /// Resizable side panels (drag the dividers). Center video flexes.
  double _sideW = 248;
  double _queueW = 336;
  bool? _wasWide;
  final ValueNotifier<bool> _desktopSidebarVisible = ValueNotifier(false);
  final ValueNotifier<bool> _desktopSidebarPinned = ValueNotifier(false);
  bool _desktopSidebarPointerInside = false;
  bool _desktopSidebarControlHovered = false;
  double _sidebarEdgeDragDelta = 0;
  double _sidebarContentDragDelta = 0;
  final ValueNotifier<bool> _desktopWindowHovered = ValueNotifier(false);
  bool _desktopQueuePinned = false;
  Timer? _desktopSidebarHideTimer;
  Timer? _desktopQueueHideTimer;
  Timer? _detachedPipSyncTimer;
  bool _syncingDetachedPip = false;
  PlaybackController? _playbackController;
  ProviderSubscription<LibraryState>? _thumbnailLibrarySubscription;
  ProviderSubscription<QueueState>? _extensionQueueSubscription;
  StreamSubscription<dynamic>? _extensionPlaybackSubscription;
  final Set<String> _activeExtensionEvents = <String>{};
  bool _lastExtensionPlayingState = false;
  final Map<String, String> _thumbnailGenerationAttempted = <String, String>{};
  final Map<String, (String, DateTime)> _thumbnailRetryAfter =
      <String, (String, DateTime)>{};
  final Map<String, (String, int)> _thumbnailRetryAttempts =
      <String, (String, int)>{};
  final Map<String, (int, DateTime, Future<bool>)> _thumbnailValidity =
      <String, (int, DateTime, Future<bool>)>{};
  List<MediaItem>? _pendingThumbnailScan;
  bool _thumbnailScanRunning = false;
  Timer? _thumbnailRetryTimer;

  @override
  void initState() {
    super.initState();
    _thumbnailLibrarySubscription = ref.listenManual<LibraryState>(
      libraryProvider,
      (_, next) {
        if (next.loaded) _scheduleMissingThumbnails(next.media);
      },
      fireImmediately: true,
    );
    _playbackController = ref.read(playbackControllerProvider);
    if (supportsDetachedDesktopPip) {
      _detachedPipSyncTimer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => unawaited(_syncDetachedPip()),
      );
    }
    _lastExtensionPlayingState = _playbackController!.engine.snapshot.isPlaying;
    _extensionQueueSubscription = ref.listenManual<QueueState>(queueProvider, (
      previous,
      next,
    ) {
      if (previous?.currentId == next.currentId) return;
      unawaited(
        _dispatchExtensionEvent('player.trackChanged', {
          'mediaId': next.currentId,
          'isPlaying': _playbackController?.engine.snapshot.isPlaying ?? false,
        }),
      );
    });
    _extensionPlaybackSubscription = _playbackController!.engine.snapshots
        .listen((snapshot) {
          if (snapshot.isPlaying == _lastExtensionPlayingState) return;
          _lastExtensionPlayingState = snapshot.isPlaying;
          unawaited(
            _dispatchExtensionEvent('player.playbackChanged', {
              'mediaId': ref.read(queueProvider).currentId,
              'isPlaying': snapshot.isPlaying,
            }),
          );
        });
    ref.read(systemMediaSessionProvider);
    HardwareKeyboard.instance.addHandler(_handleGlobalKeyboardEvent);
    WidgetsBinding.instance.addObserver(this);
    _appExitChannel.setMethodCallHandler((call) async {
      if (call.method == 'prepareForTermination') {
        await ref.read(playbackControllerProvider).prepareForAppExit();
        return null;
      }
      throw MissingPluginException(
        'Unknown app lifecycle method: ${call.method}',
      );
    });
    _pipChannel.setMethodCallHandler((call) async {
      if (call.method == 'onSystemPictureInPictureChanged') {
        final active = call.arguments == true;
        final usesSystemPipSurface =
            defaultTargetPlatform == TargetPlatform.macOS ||
            defaultTargetPlatform == TargetPlatform.android;
        ref.read(pictureInPictureProvider.notifier).state =
            active && !usesSystemPipSurface;
        ref.read(nativeSystemPictureInPictureProvider.notifier).state =
            active && usesSystemPipSurface;
        return null;
      }
      return null;
    });
    _pipHandoffChannel.setMethodCallHandler((call) async {
      if (call.method != 'enterCompactWindow' || !mounted) return false;
      final arguments = call.arguments is Map
          ? Map<String, dynamic>.from(call.arguments as Map)
          : const <String, dynamic>{};
      final aspectRatio = (arguments['aspectRatio'] as num?)?.toDouble();
      ref.read(pictureInPictureProvider.notifier).state = true;
      await WidgetsBinding.instance.endOfFrame;
      final started = await enterPictureInPictureWindow(
        engine: ref.read(engineProvider),
        aspectRatio: aspectRatio,
      );
      if (!started && mounted) {
        ref.read(pictureInPictureProvider.notifier).state = false;
      }
      return started;
    });
    _nativeMenuChannel.setMethodCallHandler((call) async {
      if (call.method == 'openSettings') {
        _setNav(Nav.settings);
        return null;
      }
      if (call.method == 'openSearch') {
        _openSearch();
        return null;
      }
      throw MissingPluginException(
        'Unknown native menu action: ${call.method}',
      );
    });
    Future.microtask(() async {
      if (!mounted) return;
      if (!ref.read(libraryProvider).loaded) {
        await ref.read(libraryProvider.notifier).load();
      }
      if (!mounted) return;
      final preferences = await SharedPreferences.getInstance();
      if (preferences.getBool(_firstLaunchCompleteKey) != true) {
        final hasImportedMedia = ref
            .read(libraryProvider)
            .savedMedia
            .isNotEmpty;
        await preferences.setBool(_firstLaunchCompleteKey, true);
        if (!hasImportedMedia && mounted) {
          setState(() => nav = Nav.settings);
          if (supportsDetachedDesktopPip) {
            // The first-run screen needs an obvious way into the library.
            // Keep the navigation panel open instead of relying on the hidden
            // edge-hover affordance to reveal it.
            _desktopSidebarPinned.value = true;
            _desktopSidebarVisible.value = true;
          }
        }
      }
      await ref.read(playbackControllerProvider).restoreSession();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      ref.read(playbackControllerProvider).saveCurrentPosition();
    } else if (state == AppLifecycleState.resumed) {
      final library = ref.read(libraryProvider);
      if (library.loaded) _scheduleMissingThumbnails(library.media);
    }
  }

  @override
  void dispose() {
    _thumbnailRetryTimer?.cancel();
    _thumbnailLibrarySubscription?.close();
    _extensionQueueSubscription?.close();
    _extensionPlaybackSubscription?.cancel();
    _desktopSidebarHideTimer?.cancel();
    _desktopQueueHideTimer?.cancel();
    _detachedPipSyncTimer?.cancel();
    _desktopWindowHovered.dispose();
    _desktopSidebarVisible.dispose();
    _desktopSidebarPinned.dispose();
    HardwareKeyboard.instance.removeHandler(_handleGlobalKeyboardEvent);
    WidgetsBinding.instance.removeObserver(this);
    _playbackController?.saveCurrentPosition();
    _appExitChannel.setMethodCallHandler(null);
    _pipChannel.setMethodCallHandler(null);
    _pipHandoffChannel.setMethodCallHandler(null);
    _nativeMenuChannel.setMethodCallHandler(null);
    super.dispose();
  }

  Future<void> _dispatchExtensionEvent(
    String event,
    Map<String, Object?> payload,
  ) async {
    if (!_activeExtensionEvents.add(event)) return;
    try {
      final outcomes = await ref
          .read(extensionDispatcherProvider)
          .dispatchEvent(event, payload);
      for (final outcome in outcomes) {
        if (!mounted) return;
        final result = outcome.result;
        final commands = <Map>[];
        if (result is Map && result['command'] is Map) {
          commands.add(result['command'] as Map);
        }
        if (result is Map && result['commands'] is List) {
          commands.addAll(
            (result['commands'] as List).whereType<Map>().take(50),
          );
        }
        final currentId = ref.read(queueProvider).currentId;
        final media = currentId == null
            ? null
            : ref.read(libraryProvider).byId(currentId);
        for (final command in commands) {
          await executeExtensionTrackCommand(
            ref,
            outcome.extension,
            media,
            command,
          );
        }
      }
    } finally {
      _activeExtensionEvents.remove(event);
    }
  }

  void _scheduleMissingThumbnails(List<MediaItem> media) {
    _pendingThumbnailScan = media;
    if (_thumbnailScanRunning) return;
    unawaited(_drainThumbnailScans());
  }

  Future<void> _drainThumbnailScans() async {
    if (_thumbnailScanRunning) return;
    _thumbnailScanRunning = true;
    try {
      while (mounted && _pendingThumbnailScan != null) {
        final media = _pendingThumbnailScan!;
        _pendingThumbnailScan = null;
        final missing = <MediaItem>[];
        for (final item in media) {
          final path = item.localPath;
          final eligibleSource =
              !item.isTemporary &&
              isVideoPath(path) &&
              !path.startsWith('http://') &&
              !path.startsWith('https://');
          if (!eligibleSource) continue;
          final thumbnailPath = item.thumbnailPath;
          final thumbnailMissing =
              thumbnailPath == null ||
              !await _isUsableThumbnailFile(thumbnailPath);
          if (!thumbnailMissing) {
            _thumbnailGenerationAttempted.remove(item.id);
            _thumbnailRetryAfter.remove(item.id);
            _thumbnailRetryAttempts.remove(item.id);
            continue;
          }
          final previousAttempts = _thumbnailRetryAttempts[item.id];
          if (previousAttempts != null && previousAttempts.$1 != path) {
            _thumbnailRetryAttempts.remove(item.id);
          }
          final pendingRetry = _thumbnailRetryAfter[item.id];
          if (pendingRetry != null && pendingRetry.$1 != path) {
            _thumbnailRetryAfter.remove(item.id);
          }
          if (_thumbnailGenerationAttempted[item.id] == path) {
            continue;
          }
          final retry = _thumbnailRetryAfter[item.id];
          if (retry != null && retry.$1 == path) {
            if (retry.$2.isAfter(DateTime.now())) continue;
            _thumbnailRetryAfter.remove(item.id);
          }
          _thumbnailGenerationAttempted[item.id] = path;
          missing.add(item);
        }
        if (missing.isNotEmpty) await _generateMissingThumbnails(missing);
        _scheduleThumbnailRetry();
      }
    } finally {
      _thumbnailScanRunning = false;
      _scheduleThumbnailRetry();
      if (mounted && _pendingThumbnailScan != null) {
        unawaited(_drainThumbnailScans());
      }
    }
  }

  Future<bool> _isUsableThumbnailFile(String path) async {
    try {
      final stat = await FileStat.stat(path);
      if (stat.type != FileSystemEntityType.file) {
        _thumbnailValidity.remove(path);
        return false;
      }
      final cached = _thumbnailValidity[path];
      if (cached != null &&
          cached.$1 == stat.size &&
          cached.$2 == stat.modified) {
        return await cached.$3;
      }
      final validity = ThumbnailService.isValidThumbnailPath(path);
      _thumbnailValidity[path] = (stat.size, stat.modified, validity);
      return await validity;
    } catch (_) {
      _thumbnailValidity.remove(path);
      return false;
    }
  }

  void _scheduleThumbnailRetry() {
    _thumbnailRetryTimer?.cancel();
    if (!mounted || _thumbnailRetryAfter.isEmpty) return;
    final nextRetry = _thumbnailRetryAfter.values
        .map((retry) => retry.$2)
        .reduce((a, b) => a.isBefore(b) ? a : b);
    final delay = nextRetry.difference(DateTime.now());
    _thumbnailRetryTimer = Timer(delay.isNegative ? Duration.zero : delay, () {
      _thumbnailRetryTimer = null;
      if (!mounted ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        return;
      }
      final library = ref.read(libraryProvider);
      if (library.loaded) _scheduleMissingThumbnails(library.media);
    });
  }

  void _recordThumbnailFailure(MediaItem item) {
    final previous = _thumbnailRetryAttempts[item.id];
    final attempts = previous != null && previous.$1 == item.localPath
        ? previous.$2 + 1
        : 1;
    _thumbnailRetryAttempts[item.id] = (item.localPath, attempts);
    final delay = switch (attempts) {
      1 => const Duration(seconds: 5),
      2 => const Duration(seconds: 30),
      _ => const Duration(minutes: 5),
    };
    _thumbnailRetryAfter[item.id] = (item.localPath, DateTime.now().add(delay));
    _scheduleThumbnailRetry();
  }

  Future<void> _generateMissingThumbnails(List<MediaItem> media) async {
    for (final item in media) {
      if (!mounted) return;
      try {
        final generated = await ThumbnailService.forMedia(
          mediaId: item.id,
          localPath: item.localPath,
        );
        if (!mounted) return;
        if (generated != null) {
          _thumbnailValidity.remove(generated.path);
          // Publish each finished thumbnail immediately. Deferring all
          // references until the entire library scan completes makes every
          // placeholder swap at once, which looks like the videos changed
          // together. Also avoid attaching a result if the source was edited
          // while its thumbnail was being generated.
          final current = ref.read(libraryProvider).byId(item.id);
          if (current != null && current.localPath == item.localPath) {
            if (current.thumbnailPath == null ||
                !await _isUsableThumbnailFile(current.thumbnailPath!)) {
              // Keep the attempt marked until the library reference is saved.
              // If persistence fails, the catch below schedules a retry; if
              // it succeeds, the next library scan observes the valid file.
              await ref
                  .read(libraryProvider.notifier)
                  .updateMediaThumbnail(item.id, generated.path);
            }
            _thumbnailRetryAfter.remove(item.id);
            _thumbnailRetryAttempts.remove(item.id);
            if (ref.read(queueProvider).currentId == item.id) {
              // A regenerated cache can reuse the same filename, so its
              // persisted MediaItem reference may not change. Refresh the OS
              // media notification explicitly so it reopens the new image.
              ref.read(systemMediaSessionProvider)?.refresh();
            }
          }
          if (_thumbnailGenerationAttempted[item.id] == item.localPath) {
            _thumbnailGenerationAttempted.remove(item.id);
          }
        } else if (_thumbnailGenerationAttempted[item.id] == item.localPath) {
          // Retry transient extractor failures even without another library
          // event. Backoff prevents unsupported files from spinning.
          _recordThumbnailFailure(item);
          _thumbnailGenerationAttempted.remove(item.id);
        }
      } catch (_) {
        // A missing, unsupported, or temporarily unavailable file keeps the
        // normal placeholder; one failure must not stop the rest of the scan.
        if (_thumbnailGenerationAttempted[item.id] == item.localPath) {
          _recordThumbnailFailure(item);
          _thumbnailGenerationAttempted.remove(item.id);
        }
      }
    }
  }

  bool _handleGlobalKeyboardEvent(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    if (ModalRoute.of(context)?.isCurrent == false) return false;

    final keyboard = HardwareKeyboard.instance;
    final bindings = ref.read(keyboardShortcutsProvider);
    bool matches(AppShortcutAction action) =>
        bindings[action]?.matches(event, keyboard) ?? false;
    if (matches(AppShortcutAction.globalSearch)) {
      _openSearch();
      return true;
    }

    final focusContext = FocusManager.instance.primaryFocus?.context;
    final isTyping =
        focusContext != null &&
        focusContext.mounted &&
        (focusContext.widget is EditableText ||
            focusContext.findAncestorWidgetOfExactType<EditableText>() != null);
    if (isTyping) return false;

    final playback = ref.read(playbackControllerProvider);
    if (matches(AppShortcutAction.togglePlayback)) {
      playback.toggle();
      return true;
    }
    if (matches(AppShortcutAction.exitExpandedView)) {
      if (ref.read(immersiveModeProvider)) {
        ref.read(immersiveModeProvider.notifier).state = false;
        return true;
      }
      if (ref.read(cinemaModeProvider)) {
        ref.read(cinemaModeProvider.notifier).state = false;
        return true;
      }
    }
    return false;
  }

  void _browse() {
    _desktopQueueHideTimer?.cancel();
    spaceOpen = false;
    ref.read(immersiveModeProvider.notifier).state = false;
    ref.read(viewingPlayerProvider.notifier).state = false;
    ref.read(cinemaModeProvider.notifier).state = false;
    // Automatically close queue panel when browsing library, playlists, videos, or settings
    ref.read(queueVisibleProvider.notifier).state = false;
  }

  void _openDetail(String id) {
    _browse();
    setState(() {
      _detailFrom = nav;
      spaceOpen = false;
      detailPlaylistId = id;
    });
  }

  void _closeDetail() {
    _browse();
    setState(() {
      detailPlaylistId = null;
      nav = _detailFrom;
    });
  }

  void _openSpace() {
    _browse();
    setState(() {
      _detailFrom = nav;
      detailPlaylistId = null;
      spaceOpen = true;
    });
  }

  void _closeSpace() {
    _browse();
    setState(() {
      spaceOpen = false;
      nav = _detailFrom;
    });
  }

  void _setNav(Nav n) {
    _browse();
    setState(() {
      nav = n;
      detailPlaylistId = null;
    });
  }

  void _goLibrary() => _setNav(Nav.library);

  void _openSearch() {
    if (!mounted) return;
    unawaited(SearchOverlay.show(context, _openDetail));
  }

  Future<void> _openMediaFile() async {
    try {
      final items = await ref.read(importerProvider).pickForPlayback();
      if (!mounted || items.isEmpty) return;
      ref.read(libraryProvider.notifier).addTemporaryMedia(items);
      showPlayerView(ref);
      ref.read(queueProvider.notifier).start([
        for (final item in items) item.id,
      ], shuffle: false);
      await ref.read(playbackControllerProvider).openCurrent();
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            ref.tr('file_open_failed').replaceAll('{error}', '$error'),
          ),
        ),
      );
    }
  }

  Future<void> _saveTemporaryCurrent() async {
    final id = ref.read(queueProvider).currentId;
    if (id == null || ref.read(libraryProvider).byId(id)?.isTemporary != true) {
      return;
    }
    try {
      await ref.read(libraryProvider.notifier).saveTemporaryMedia(id);
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(ref.tr('saved_to_library'))));
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              ref.tr('file_open_failed').replaceAll('{error}', '$error'),
            ),
          ),
        );
      }
    }
  }

  void _submitSearch(String query) {
    if (!mounted) return;
    ref.read(searchQueryProvider.notifier).state = query;
    // Keep playlist searches scoped to the playlist currently on screen.
    if (detailPlaylistId != null) return;
    ref.read(videoCreatorFilterProvider.notifier).state = null;
    _browse();
    setState(() {
      nav = Nav.videos;
      detailPlaylistId = null;
    });
  }

  Widget _centerPage() {
    if (detailPlaylistId != null) {
      return PlaylistDetailScreen(
        playlistId: detailPlaylistId!,
        onBack: _closeDetail,
      );
    }
    if (spaceOpen) {
      return SpaceScreen(onBack: _closeSpace, onOpenPlaylist: _openDetail);
    }
    switch (nav) {
      case Nav.library:
        return HomeScreen(
          onOpenPlaylist: _openDetail,
          onOpenVideos: () => _setNav(Nav.videos),
        );
      case Nav.playlists:
        return PlaylistsScreen(onOpenPlaylist: _openDetail);
      case Nav.videos:
        return const VideosScreen();
      case Nav.settings:
        return const SettingsScreen();
    }
  }

  Widget _center() {
    final q = ref.watch(queueProvider);
    final viewing = ref.watch(viewingPlayerProvider);
    // Player OR browse, never stacked: the list below the player is gone,
    // the video gets the whole center pane.
    if (q.hasCurrent && viewing) {
      final width = MediaQuery.sizeOf(context).width;
      final desktopOverlays = LayoutMetrics.isLargeDesktop(context);
      final queueInset = desktopOverlays && ref.watch(queueVisibleProvider)
          ? LayoutMetrics.desktopPane(_queueW, width, min: 280, max: 480) + 8
          : 0.0;
      return ValueListenableBuilder<bool>(
        valueListenable: _desktopSidebarVisible,
        builder: (context, sidebarVisible, _) {
          final sidebarCollapsed = ref.watch(sidebarCollapsedProvider);
          final sidebarInset = desktopOverlays && sidebarVisible
              ? (sidebarCollapsed
                    ? 76.0
                    : LayoutMetrics.desktopPane(
                        _sideW,
                        width,
                        min: 200,
                        max: 340,
                      ))
              : 0.0;
          return PlayerCard(
            leadingChromeInset: sidebarInset,
            trailingChromeInset: queueInset,
          );
        },
      );
    }
    return _centerPage();
  }

  Future<void> _syncDetachedPip() async {
    if (_syncingDetachedPip) return;
    _syncingDetachedPip = true;
    try {
      await _syncDetachedPipOnce();
    } finally {
      _syncingDetachedPip = false;
    }
  }

  Future<void> _syncDetachedPipOnce() async {
    final bridge = DesktopPipWindowBridge.instance;
    if (!bridge.isOpen || !mounted) {
      return;
    }
    final queue = ref.read(queueProvider);
    final controller = ref.read(playbackControllerProvider);
    // Queue state changes before the new source finishes loading. During that
    // gap the engine snapshot still belongs to the previous video; sending it
    // to PiP would start the next video at the previous video's final time.
    if (controller.loadedMediaId != queue.currentId) {
      return;
    }
    final media = queue.currentId == null
        ? null
        : ref.read(libraryProvider).byId(queue.currentId!);
    if (media == null) return;
    final artworkMode =
        ref.read(playerViewModeProvider) == PlayerViewMode.image;
    final engine = ref.read(engineProvider);
    final artworkSource =
        artworkMode && media.artworkAudioPath?.trim().isNotEmpty == true
        ? media.artworkAudioPath!
        : artworkMode && media.artworkAudioMediaId != null
        ? ref
                  .read(libraryProvider)
                  .byId(media.artworkAudioMediaId!)
                  ?.localPath ??
              media.localPath
        : media.localPath;
    final timelineOffsetMs = media.playbackAnchorMs(artwork: artworkMode);
    final trimEndMs = artworkMode && media.artworkAudioEndMs > 0
        ? media.artworkAudioEndMs
        : null;
    final videoSize = artworkMode ? null : engine.videoSize;
    final aspectRatio = artworkMode
        ? 1.0
        : engine.videoAspectRatio ??
              (videoSize == null ? null : videoSize.width / videoSize.height);
    final positionMs = engine.snapshot.position.inMilliseconds;
    await bridge.update({
      'mediaId': media.id,
      'title': media.title,
      'uri': artworkSource,
      'artworkMode': artworkMode,
      'artworkPath': media.artworkPath ?? media.thumbnailPath,
      'timelineOffsetMs': timelineOffsetMs,
      'trimEndMs': trimEndMs,
      'positionMs': positionMs,
      'durationMs': engine.snapshot.duration.inMilliseconds,
      // Detached PiP owns playback intent while open. Re-sending a stale host
      // snapshot here can undo a pause from the PiP controls on the next tick.
      'speed': queue.speed,
      'volume': ref.read(volumeProvider),
      if (aspectRatio != null) 'aspectRatio': aspectRatio,
      if (videoSize != null) 'videoWidth': videoSize.width,
      if (videoSize != null) 'videoHeight': videoSize.height,
    });
  }

  void _toggleQueue() {
    if (LayoutMetrics.isLargeDesktop(context) &&
        ref.read(viewingPlayerProvider)) {
      _showDesktopQueue();
      return;
    }
    ref.read(queueLyricsPreferenceProvider.notifier).state =
        QueueLyricsPreference.queue;
    ref.read(lyricsPanelProvider.notifier).state = false;
    ref.read(queueVisibleProvider.notifier).state = !ref.read(
      queueVisibleProvider,
    );
  }

  void _showDesktopSidebar() {
    _desktopSidebarHideTimer?.cancel();
    if (!_desktopSidebarVisible.value && mounted) {
      _desktopSidebarVisible.value = true;
    }
  }

  void _toggleDesktopSidebarPin() {
    _desktopSidebarHideTimer?.cancel();
    _desktopSidebarPinned.value = !_desktopSidebarPinned.value;
    // A click explicitly pins the revealed sidebar or releases and closes it.
    // Do not let the hover state of the button keep it stuck open.
    _desktopSidebarVisible.value = _desktopSidebarPinned.value;
  }

  void _onDesktopSidebarControlEnter() {
    _desktopSidebarControlHovered = true;
    _showDesktopSidebar();
  }

  void _onDesktopSidebarControlExit() {
    _desktopSidebarControlHovered = false;
    _scheduleDesktopSidebarHide();
  }

  void _scheduleDesktopSidebarHide() {
    if (_desktopSidebarPinned.value) return;
    _desktopSidebarHideTimer?.cancel();
    _desktopSidebarHideTimer = Timer(const Duration(milliseconds: 420), () {
      if (mounted &&
          !_desktopSidebarPointerInside &&
          !_desktopSidebarControlHovered) {
        _desktopSidebarVisible.value = false;
      }
    });
  }

  void _showDesktopQueue() {
    _desktopQueueHideTimer?.cancel();
    ref.read(queueVisibleProvider.notifier).state = true;
  }

  void _toggleDesktopQueuePin() {
    _desktopQueueHideTimer?.cancel();
    if (_desktopQueuePinned) {
      _desktopQueuePinned = false;
      _scheduleDesktopQueueHide();
    } else {
      _desktopQueuePinned = true;
      ref.read(queueVisibleProvider.notifier).state = true;
    }
    setState(() {});
  }

  void _scheduleDesktopQueueHide() {
    if (_desktopQueuePinned) return;
    _desktopQueueHideTimer?.cancel();
    _desktopQueueHideTimer = Timer(const Duration(milliseconds: 420), () {
      if (mounted) ref.read(queueVisibleProvider.notifier).state = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width >= 1000;
    // Desktop uses an edge-revealed queue overlay; compact layouts retain
    // their explicit queue-sheet behavior.
    if (_wasWide != null && _wasWide != wide) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _desktopSidebarPinned.value = false;
        _desktopSidebarVisible.value = false;
        _desktopSidebarPointerInside = false;
        _desktopSidebarControlHovered = false;
        setState(() => _desktopQueuePinned = false);
        _desktopQueueHideTimer?.cancel();
        ref.read(queueVisibleProvider.notifier).state = false;
      });
    }
    _wasWide = wide;
    // Fresh playback enters the player without covering it with the desktop
    // queue overlay. Auto-advance leaves the current view alone.
    ref.listen<String?>(queueProvider.select((q) => q.currentId), (prev, next) {
      if (next != null && prev == null && mounted) {
        ref.read(viewingPlayerProvider.notifier).state = true;
        _desktopQueuePinned = false;
        // The desktop queue is revealed from the right edge on demand.
        ref.read(queueVisibleProvider.notifier).state = false;
      }
    });
    // Restore an explicitly pinned queue when returning from a browse screen.
    ref.listen<bool>(viewingPlayerProvider, (prev, next) {
      if (next && mounted) {
        // Keep a deliberate queue pin across browse/player transitions. The
        // panel stays hidden while browsing and returns when the player does.
        ref.read(queueVisibleProvider.notifier).state = _desktopQueuePinned;
      }
    });
    // Persist the queue layout on every change for session restore.
    ref.listen<QueueState>(queueProvider, (_, next) {
      unawaited(ref.read(sessionStoreProvider).saveQueue(next));
    });
    ref.listen<String?>(creatorVideosRequestProvider, (_, creator) {
      if (creator == null || creator.trim().isEmpty || !mounted) return;
      ref.read(creatorVideosRequestProvider.notifier).state = null;
      ref.read(videoCreatorFilterProvider.notifier).state = creator.trim();
      ref.read(searchQueryProvider.notifier).state = '';
      ref.read(favoritesOnlyProvider.notifier).state = false;
      _browse();
      setState(() {
        nav = Nav.videos;
        detailPlaylistId = null;
      });
    });
    ref.listen<String?>(videoOpenRequestProvider, (_, mediaId) {
      if (mediaId == null || !mounted) return;
      ref.read(videoCreatorFilterProvider.notifier).state = null;
      ref.read(searchQueryProvider.notifier).state = '';
      ref.read(favoritesOnlyProvider.notifier).state = false;
      _browse();
      setState(() {
        nav = Nav.videos;
        detailPlaylistId = null;
      });
    });
    final isPictureInPicture = ref.watch(pictureInPictureProvider);
    final isNativeSystemPictureInPicture = ref.watch(
      nativeSystemPictureInPictureProvider,
    );
    final isAndroidSystemPictureInPicture =
        defaultTargetPlatform == TargetPlatform.android &&
        isNativeSystemPictureInPicture;
    final isDetachedDesktopPip =
        isPictureInPicture && supportsDetachedDesktopPip;
    final immersive = ref.watch(immersiveModeProvider);
    final hasMedia = ref.watch(queueProvider.select((q) => q.hasCurrent));
    return Focus(
      autofocus: true,
      child:
          (isPictureInPicture && !isDetachedDesktopPip) ||
              isAndroidSystemPictureInPicture
          ? const ShellPictureInPictureView()
          : immersive && hasMedia
          ? const ImmersivePlayerScreen()
          : wide
          ? _wide()
          : _narrow(),
    );
  }

  Widget _wide() {
    final viewportWidth = MediaQuery.sizeOf(context).width;
    final touchPlatform =
        defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS;
    final showSpaceQuickAccess =
        viewportWidth < 1200 ||
        defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS;
    const sidebarMarkSize = 40.0;
    final sideScale = viewportWidth / 1440;
    final sideWidth = LayoutMetrics.desktopPane(
      _sideW,
      viewportWidth,
      min: 200,
      max: 340,
    );
    // The collapsed rail is always 76px wide, regardless of the saved
    // expanded-sidebar width. Use its rendered width for every boundary and
    // inset so the reveal divider does not drift into the page.
    final sidebarCollapsed = ref.watch(sidebarCollapsedProvider);
    final sidebarPanelWidth = sidebarCollapsed ? 76.0 : sideWidth;
    final sidebarFrameWidth = sidebarPanelWidth + 8;
    // The sidebar spans the full window height so its bottom-anchored Space
    // panel does not rise when the transport bar appears while browsing.
    // On Windows/Linux the in-app menu bar sits above it.
    final sidebarTopInset =
        kIsWeb ||
            (defaultTargetPlatform != TargetPlatform.windows &&
                defaultTargetPlatform != TargetPlatform.linux)
        ? 0.0
        : 28.0;
    final queueWidth = LayoutMetrics.desktopPane(
      _queueW,
      viewportWidth,
      min: 280,
      max: 480,
    );
    final hasCurrent = ref.watch(queueProvider.select((q) => q.hasCurrent));
    final showQueue = ref.watch(queueVisibleProvider);
    final viewing = ref.watch(viewingPlayerProvider);
    final playerMode = ref.watch(playerViewModeProvider);
    final detachedPipActive =
        supportsDetachedDesktopPip && ref.watch(pictureInPictureProvider);
    final isCinema = hasCurrent && ref.watch(cinemaModeProvider);
    final ambientEnabled = ref.watch(ambientLightProvider);
    final theme = Theme.of(context);
    final showAmbient =
        viewing &&
        hasCurrent &&
        ambientEnabled &&
        !detachedPipActive &&
        !isCinema &&
        playerMode == PlayerViewMode.media;
    final edgeCueColor = themeBorder(context);
    return Scaffold(
      key: const ValueKey('wide-app-shell'),
      // The room-glow canvas is painted immediately behind this Scaffold.
      // Keep the wide player surface transparent while ambient mode is on;
      // an opaque scaffold background hides every sampled video color.
      backgroundColor: showAmbient
          ? Colors.transparent
          : theme.scaffoldBackgroundColor,
      body: MouseRegion(
        opaque: false,
        onEnter: (_) => _desktopWindowHovered.value = true,
        onHover: (_) {
          if (!_desktopWindowHovered.value) {
            _desktopWindowHovered.value = true;
          }
        },
        onExit: (_) => _desktopWindowHovered.value = false,
        child: Stack(
          children: [
            if (showAmbient)
              const Positioned.fill(child: AmbientRoomGlowCanvas()),
            ClipRect(
              child: TweenAnimationBuilder<double>(
                tween: Tween<double>(begin: 1, end: isCinema ? 0.9 : 1),
                duration: const Duration(milliseconds: 320),
                curve: Curves.easeInOutCubic,
                builder: (context, scale, child) => Transform.scale(
                  scale: scale,
                  alignment: Alignment.center,
                  child: child,
                ),
                child: Column(
                  children: [
                    Expanded(
                      child: Stack(
                        clipBehavior: Clip.hardEdge,
                        children: [
                          Column(
                            children: [
                              DesktopMenuBar(onFind: _openSearch),
                              ValueListenableBuilder<bool>(
                                valueListenable: _desktopSidebarVisible,
                                builder: (context, sidebarVisible, _) => TopBar(
                                  onOpenSearch: _openSearch,
                                  onSubmitSearch: _submitSearch,
                                  onOpenFile: hasCurrent
                                      ? null
                                      : _openMediaFile,
                                  onSaveTemporary: _saveTemporaryCurrent,
                                  onOpenSpace:
                                      showSpaceQuickAccess &&
                                          (nav == Nav.library ||
                                              nav == Nav.videos ||
                                              nav == Nav.playlists) &&
                                          !spaceOpen &&
                                          !viewing
                                      ? _openSpace
                                      : null,
                                  showMenuButton: false,
                                  leadingBrandSpace: 48,
                                  onToggleQueuePin: viewing && hasCurrent
                                      ? _toggleDesktopQueuePin
                                      : null,
                                  queuePinned: _desktopQueuePinned,
                                  ambient: showAmbient,
                                  leadingInset: sidebarVisible
                                      ? sidebarPanelWidth
                                      : 0,
                                ),
                              ),
                              Expanded(
                                child: ValueListenableBuilder<bool>(
                                  valueListenable: _desktopSidebarVisible,
                                  child: AnimatedSwitcher(
                                    duration: const Duration(milliseconds: 140),
                                    switchInCurve: Curves.easeOut,
                                    switchOutCurve: Curves.easeOut,
                                    child: KeyedSubtree(
                                      key: ValueKey(
                                        'center-${viewing
                                            ? 'player'
                                            : spaceOpen
                                            ? 'space'
                                            : nav.name}-${detailPlaylistId ?? ''}',
                                      ),
                                      child: _center(),
                                    ),
                                  ),
                                  builder: (context, sidebarVisible, child) =>
                                      AnimatedPadding(
                                        key: const ValueKey(
                                          'shell-center-sidebar-inset',
                                        ),
                                        duration: const Duration(
                                          milliseconds: 240,
                                        ),
                                        curve: Curves.easeOutCubic,
                                        padding: EdgeInsets.only(
                                          left:
                                              sidebarVisible &&
                                                  !(viewing && hasCurrent)
                                              ? sidebarPanelWidth
                                              : 0,
                                        ),
                                        child: child,
                                      ),
                                ),
                              ),
                            ],
                          ),
                          if (viewing && hasCurrent)
                            Positioned(
                              key: const ValueKey('desktop-queue-overlay'),
                              right: 0,
                              top: 68,
                              bottom: 0,
                              width: queueWidth + 8,
                              child: AnimatedSlide(
                                offset: showQueue
                                    ? Offset.zero
                                    : const Offset(1, 0),
                                duration: const Duration(milliseconds: 240),
                                curve: Curves.easeOutCubic,
                                child: MouseRegion(
                                  onEnter: (_) =>
                                      _desktopQueueHideTimer?.cancel(),
                                  onExit: (_) => _scheduleDesktopQueueHide(),
                                  child: Material(
                                    color: Colors.transparent,
                                    elevation: 18,
                                    shadowColor: Colors.black54,
                                    child: Row(
                                      children: [
                                        ShellHorizontalSplitter(
                                          tooltip: ref.tr('queue_width'),
                                          ambient: showAmbient,
                                          onDelta: (dx) => setState(
                                            () => _queueW =
                                                ((queueWidth - dx) / sideScale)
                                                    .clamp(280.0, 480.0),
                                          ),
                                        ),
                                        QueuePanel(
                                          width: queueWidth,
                                          ambient: showAmbient,
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    // Keep core playback controls available while browsing and
                    // while the full player is open; the immersive view has its
                    // own integrated transport controls.
                    if (hasCurrent &&
                        !(viewing && playerMode == PlayerViewMode.media))
                      ValueListenableBuilder<bool>(
                        valueListenable: _desktopSidebarVisible,
                        child: TransportBar(
                          queueVisible: showQueue,
                          onToggleQueue: _toggleQueue,
                          // Keep the full transport row in artwork player
                          // view too. Its controls stay centered while
                          // now-playing, volume and speed remain anchored.
                          transportOnly: false,
                          ambient: showAmbient,
                        ),
                        builder: (context, sidebarVisible, child) =>
                            AnimatedPadding(
                              duration: const Duration(milliseconds: 240),
                              curve: Curves.easeOutCubic,
                              padding: EdgeInsets.only(
                                left: sidebarVisible ? sidebarPanelWidth : 0,
                              ),
                              child: child,
                            ),
                      ),
                  ],
                ),
              ),
            ),
            ValueListenableBuilder<bool>(
              valueListenable: _desktopSidebarVisible,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  GestureDetector(
                    onHorizontalDragStart: touchPlatform
                        ? (_) => _sidebarContentDragDelta = 0
                        : null,
                    onHorizontalDragUpdate: touchPlatform
                        ? (details) =>
                              _sidebarContentDragDelta += details.delta.dx
                        : null,
                    onHorizontalDragEnd: touchPlatform
                        ? (_) {
                            if (_sidebarContentDragDelta < -56) {
                              _desktopSidebarHideTimer?.cancel();
                              _desktopSidebarPinned.value = false;
                              _desktopSidebarVisible.value = false;
                            }
                            _sidebarContentDragDelta = 0;
                          }
                        : null,
                    child: MouseRegion(
                      onEnter: (_) {
                        _desktopSidebarPointerInside = true;
                        _desktopSidebarHideTimer?.cancel();
                      },
                      onExit: (_) {
                        _desktopSidebarPointerInside = false;
                        _scheduleDesktopSidebarHide();
                      },
                      child: Material(
                        color: Colors.transparent,
                        elevation: 18,
                        shadowColor: Colors.black54,
                        child: Row(
                          children: [
                            Sidebar(
                              width: sidebarPanelWidth,
                              nav: nav,
                              detailPlaylistId: detailPlaylistId,
                              viewingPlayer: viewing,
                              ambient: showAmbient,
                              showBrandHeader: true,
                              onNav: _setNav,
                              onPlaylist: _openDetail,
                              onLogoHome: _goLibrary,
                              onOpenSpace: _openSpace,
                            ),
                            ShellHorizontalSplitter(
                              tooltip: ref.tr('sidebar_width'),
                              ambient: showAmbient,
                              drawDivider: false,
                              onDelta: (dx) => setState(
                                () => _sideW = ((sideWidth + dx) / sideScale)
                                    .clamp(200.0, 340.0),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              builder: (context, sidebarVisible, child) => AnimatedPositioned(
                duration: const Duration(milliseconds: 240),
                curve: Curves.easeOutCubic,
                left: sidebarVisible ? 0 : -sidebarFrameWidth,
                top: sidebarTopInset,
                bottom: 0,
                width: sidebarFrameWidth,
                child: child!,
              ),
            ),
            // Keep the sidebar reveal target on the outer window stack so the
            // hover line spans the menu, page, and transport bar. The center
            // stack starts below the menu and was too short to read as an edge.
            if (!isCinema)
              ValueListenableBuilder<bool>(
                valueListenable: _desktopSidebarVisible,
                builder: (context, sidebarVisible, _) => sidebarVisible
                    ? const SizedBox.shrink()
                    : Positioned(
                        left: 2,
                        top: 0,
                        bottom: 0,
                        width: touchPlatform ? 48 : 28,
                        child: MouseRegion(
                          // Opening a dialog over this edge and then closing it can
                          // synthesize an enter event under a stationary pointer.
                          // Reveal only after actual pointer motion so returning from
                          // media/artwork editors does not unexpectedly open it.
                          onHover: (_) {
                            _showDesktopSidebar();
                          },
                          onExit: (_) {
                            _scheduleDesktopSidebarHide();
                          },
                          cursor: SystemMouseCursors.click,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: _showDesktopSidebar,
                            onHorizontalDragStart: (_) =>
                                _sidebarEdgeDragDelta = 0,
                            onHorizontalDragUpdate: (details) {
                              _sidebarEdgeDragDelta += details.delta.dx;
                            },
                            onHorizontalDragEnd: (_) {
                              final delta = _sidebarEdgeDragDelta;
                              _sidebarEdgeDragDelta = 0;
                              if (delta > 36) {
                                _showDesktopSidebar();
                              } else if (delta < -36 &&
                                  !_desktopSidebarPinned.value) {
                                _desktopSidebarHideTimer?.cancel();
                                _desktopSidebarVisible.value = false;
                              }
                            },
                            child: Align(
                              alignment: Alignment.centerLeft,
                              child: ValueListenableBuilder<bool>(
                                valueListenable: _desktopWindowHovered,
                                builder: (context, hovered, _) => IgnorePointer(
                                  child: AnimatedOpacity(
                                    opacity: hovered ? 1 : 0,
                                    duration: const Duration(milliseconds: 140),
                                    child: Container(
                                      width: 3,
                                      height: double.infinity,
                                      color: edgeCueColor,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
              ),
            // Mirror the hover reveal cue on the queue side. Keep the full
            // height target active only while the player is visible.
            if (viewing && hasCurrent && !isCinema)
              Positioned(
                right: 2,
                top: 0,
                bottom: 0,
                width: 14,
                child: MouseRegion(
                  key: const ValueKey('desktop-queue-reveal'),
                  onEnter: (_) => _showDesktopQueue(),
                  onExit: (_) => _scheduleDesktopQueueHide(),
                  cursor: SystemMouseCursors.click,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _showDesktopQueue,
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: ValueListenableBuilder<bool>(
                        valueListenable: _desktopWindowHovered,
                        builder: (context, hovered, _) => IgnorePointer(
                          child: AnimatedOpacity(
                            opacity: hovered ? 1 : 0,
                            duration: const Duration(milliseconds: 140),
                            child: Container(
                              width: 3,
                              height: double.infinity,
                              color: edgeCueColor,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            // Move the Y control with the sidebar edge: it sits at the left
            // edge while closed and travels right as the panel is revealed.
            if (!isCinema)
              ValueListenableBuilder<bool>(
                valueListenable: _desktopSidebarVisible,
                builder: (context, sidebarVisible, _) {
                  return AnimatedPositioned(
                    duration: const Duration(milliseconds: 240),
                    curve: Curves.easeOutCubic,
                    left: sidebarVisible ? sidebarFrameWidth + 16 : 16,
                    top:
                        (defaultTargetPlatform == TargetPlatform.windows ||
                            defaultTargetPlatform == TargetPlatform.linux)
                        ? 40
                        : 12,
                    width: 48,
                    height: 48,
                    child: MouseRegion(
                      onHover: (_) => _onDesktopSidebarControlEnter(),
                      onExit: (_) => _onDesktopSidebarControlExit(),
                      child: ValueListenableBuilder<bool>(
                        valueListenable: _desktopSidebarPinned,
                        builder: (context, pinned, _) => YureruMarkButton(
                          buttonKey: const ValueKey('desktop-sidebar-toggle'),
                          onPressed: _toggleDesktopSidebarPin,
                          revealed: sidebarVisible,
                          active: pinned,
                          size: sidebarMarkSize,
                          tooltip: ref.tr(
                            pinned ? 'unpin_sidebar' : 'pin_sidebar',
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            // Complete full screen cinema mode: occupies the entire window,
            // hiding sidebar, top bar, queue and transport bar.
            if (isCinema) const Positioned.fill(child: ShellCinemaFadeIn()),
          ],
        ),
      ),
    );
  }

  /// Narrow fallback: pages + mini player + bottom navigation.
  Widget _narrow() {
    final library = ref.watch(libraryProvider);
    final playlists = library.playlists;
    final screenWidth = MediaQuery.sizeOf(context).width;
    final compactDrawer = MediaQuery.sizeOf(context).height < 620;
    final pages = [
      HomeScreen(
        onOpenPlaylist: _openDetail,
        onOpenVideos: () => _setNav(Nav.videos),
      ),
      PlaylistsScreen(onOpenPlaylist: _openDetail),
      const VideosScreen(),
      const SettingsScreen(),
    ];
    final index = nav.index;
    final detailId = detailPlaylistId;
    final q = ref.watch(queueProvider);
    final viewing = ref.watch(viewingPlayerProvider);
    final showQueue = ref.watch(queueVisibleProvider);
    final isPlayerMode = q.hasCurrent && viewing;
    final isCinema = q.hasCurrent && ref.watch(cinemaModeProvider);
    final topBarShowsSpace =
        !isCinema &&
        !isPlayerMode &&
        !spaceOpen &&
        (nav == Nav.library || nav == Nav.videos || nav == Nav.playlists);
    Widget body;
    if (isPlayerMode) {
      body = const PlayerCard();
    } else if (spaceOpen) {
      body = SpaceScreen(onBack: _closeSpace, onOpenPlaylist: _openDetail);
    } else if (detailId != null) {
      body = PlaylistDetailScreen(playlistId: detailId, onBack: _closeDetail);
    } else {
      body = IndexedStack(index: index.clamp(0, 3), children: pages);
    }

    // Drawer for navigation (shown via hamburger button in TopBar).
    // Visible at all times including when player is active.
    final drawer = Drawer(
      width: screenWidth < 600
          ? (screenWidth * 0.72).clamp(176.0, 224.0)
          : (screenWidth - 56).clamp(260.0, 288.0),
      backgroundColor: themePanelSolid(context),
      elevation: 0,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.horizontal(right: Radius.circular(22)),
        side: BorderSide(color: kGlassBorder),
      ),
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(
                22,
                compactDrawer ? 12 : 20,
                18,
                compactDrawer ? 14 : 24,
              ),
              child: Row(
                children: [
                  const YureruMark(size: 40),
                  const SizedBox(width: 12),
                  Text(
                    'Yureru',
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: EdgeInsets.fromLTRB(22, 0, 16, compactDrawer ? 5 : 10),
              child: Text(
                ref.tr('library'),
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: kTextMuted,
                  letterSpacing: 1.1,
                ),
              ),
            ),
            ShellCompactDrawerItem(
              icon: Icons.home_rounded,
              label: ref.tr('library'),
              selected: nav == Nav.library && detailId == null && !isPlayerMode,
              onTap: () {
                Navigator.pop(context);
                _setNav(Nav.library);
              },
              compact: compactDrawer,
            ),
            ShellCompactDrawerItem(
              icon: Icons.playlist_play_rounded,
              label: ref.tr('playlists'),
              selected:
                  nav == Nav.playlists && detailId == null && !isPlayerMode,
              onTap: () {
                Navigator.pop(context);
                _setNav(Nav.playlists);
              },
              compact: compactDrawer,
            ),
            ShellCompactDrawerItem(
              icon: Icons.library_music_rounded,
              label: ref.tr('all_videos'),
              selected: nav == Nav.videos && !isPlayerMode,
              onTap: () {
                Navigator.pop(context);
                _setNav(Nav.videos);
              },
              compact: compactDrawer,
            ),
            ShellCompactDrawerItem(
              icon: Icons.settings_rounded,
              label: ref.tr('settings'),
              selected: nav == Nav.settings && !isPlayerMode,
              onTap: () {
                Navigator.pop(context);
                _setNav(Nav.settings);
              },
              compact: compactDrawer,
            ),
            if (!topBarShowsSpace)
              TemporarySpaceDropTarget(
                child: ShellCompactDrawerItem(
                  icon: Icons.space_dashboard_outlined,
                  label: ref.tr('temporary_space'),
                  selected: spaceOpen && !isPlayerMode,
                  onTap: () {
                    Navigator.pop(context);
                    _openSpace();
                  },
                  compact: compactDrawer,
                ),
              ),
            Padding(
              padding: EdgeInsets.symmetric(
                horizontal: 22,
                vertical: compactDrawer ? 7 : 12,
              ),
              child: Divider(height: 1),
            ),
            Padding(
              padding: EdgeInsets.fromLTRB(22, 0, 16, compactDrawer ? 3 : 6),
              child: Text(
                ref.tr('playlists'),
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: kTextMuted,
                  letterSpacing: 1.1,
                ),
              ),
            ),
            Expanded(
              child: playlists.isEmpty
                  ? const SizedBox.shrink()
                  : ListView.builder(
                      padding: const EdgeInsets.only(bottom: 12),
                      itemCount: playlists.length,
                      itemBuilder: (context, index) {
                        final playlist = playlists[index];
                        final firstMedia = playlist.mediaIds.isEmpty
                            ? null
                            : library.byId(playlist.mediaIds.first);
                        return ShellCompactDrawerItem(
                          leading: ThumbImage(
                            seed: playlist.id,
                            mediaId: firstMedia?.id,
                            localPath: firstMedia?.localPath,
                            size: 28,
                            radius: 6,
                            imageContext: MediaImageContext.playlist,
                            playlistId: playlist.id,
                            playlistCover: true,
                          ),
                          label: playlist.name,
                          selected: detailId == playlist.id && !isPlayerMode,
                          compact: compactDrawer,
                          onTap: () {
                            Navigator.pop(context);
                            _openDetail(playlist.id);
                          },
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );

    final playerMode = ref.watch(playerViewModeProvider);
    final detachedPipActive =
        supportsDetachedDesktopPip && ref.watch(pictureInPictureProvider);
    final showAmbient =
        isPlayerMode &&
        ref.watch(ambientLightProvider) &&
        !detachedPipActive &&
        !isCinema &&
        playerMode == PlayerViewMode.media;

    return Stack(
      children: [
        if (showAmbient) const Positioned.fill(child: AmbientRoomGlowCanvas()),
        Positioned.fill(
          child: Scaffold(
            key: const ValueKey('compact-app-shell'),
            backgroundColor: showAmbient
                ? Colors.transparent
                : Theme.of(context).scaffoldBackgroundColor,
            // Keep the navigation drawer available from the left-edge swipe
            // while the player is open too. Cinema mode remains gesture-free.
            drawer: isCinema ? null : drawer,
            onDrawerChanged: (open) {
              if (_compactDrawerOpen == open) return;
              setState(() => _compactDrawerOpen = open);
            },
            drawerEnableOpenDragGesture: !isCinema,
            drawerEdgeDragWidth: screenWidth < 600 ? 52 : 68,
            body: Column(
              children: [
                if (!isCinema && !isPlayerMode)
                  DesktopMenuBar(onFind: _openSearch),
                if (!isCinema && !isPlayerMode)
                  SafeArea(
                    bottom: false,
                    child: TopBar(
                      onOpenSearch: _openSearch,
                      onSubmitSearch: _submitSearch,
                      onOpenFile: q.hasCurrent ? null : _openMediaFile,
                      onSaveTemporary: _saveTemporaryCurrent,
                      onOpenSpace:
                          (nav == Nav.library ||
                                  nav == Nav.videos ||
                                  nav == Nav.playlists) &&
                              !spaceOpen
                          ? _openSpace
                          : null,
                      sidebarRevealed: _compactDrawerOpen,
                    ),
                  ),
                Expanded(
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: AnimatedSwitcher(
                          duration: const Duration(milliseconds: 260),
                          switchInCurve: Curves.easeOutCubic,
                          switchOutCurve: Curves.easeInCubic,
                          transitionBuilder: (child, animation) {
                            final isOpeningPlayer =
                                child.key is ValueKey<String> &&
                                (child.key! as ValueKey<String>).value
                                    .startsWith('narrow-player');
                            if (!isOpeningPlayer) {
                              return FadeTransition(
                                opacity: animation,
                                child: child,
                              );
                            }
                            final easedAnimation = CurvedAnimation(
                              parent: animation,
                              curve: Curves.easeOutCubic,
                              reverseCurve: Curves.easeInCubic,
                            );
                            final slide = Tween<Offset>(
                              begin: const Offset(0, 0.045),
                              end: Offset.zero,
                            ).animate(easedAnimation);
                            return FadeTransition(
                              opacity: easedAnimation,
                              child: SlideTransition(
                                position: slide,
                                child: child,
                              ),
                            );
                          },
                          child: KeyedSubtree(
                            key: ValueKey(
                              'narrow-${isPlayerMode ? 'player' : nav.name}-${detailId ?? ''}',
                            ),
                            child: body,
                          ),
                        ),
                      ),
                      if (showQueue && !isPlayerMode)
                        Positioned.fill(
                          child: ColoredBox(
                            color: Colors.black45,
                            child: Align(
                              alignment: Alignment.centerRight,
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(
                                  maxWidth: 420,
                                ),
                                child: QueuePanel(
                                  width: double.infinity,
                                  ambient: showAmbient,
                                  margin: const EdgeInsets.fromLTRB(
                                    16,
                                    8,
                                    8,
                                    8,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
            // When playing in full player view, hide the bottom navigation bar and mini player entirely.
            // User can open drawer (hamburger menu in TopBar) to navigate away.
            bottomNavigationBar: isPlayerMode
                ? null
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      MiniPlayer(onExpand: () => showPlayerView(ref)),
                      ShellCompactNavigationBar(
                        selectedIndex: detailId != null ? 1 : index.clamp(0, 3),
                        labels: [
                          ref.tr('library'),
                          ref.tr('playlists'),
                          ref.tr('all_videos'),
                          ref.tr('settings'),
                        ],
                        onSelected: (i) => _setNav(Nav.values[i]),
                      ),
                    ],
                  ),
          ),
        ),
      ],
    );
  }
}
