import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'domain/models.dart';
import 'library/library_notifier.dart';
import 'ambient/ambient_settings.dart';
import 'ambient/ambient_frame_notifier.dart';
import 'platform/desktop_pip_platform.dart';
import 'data/store.dart';
import 'data/importer.dart';
import 'playback/playback_engine.dart';
import 'playback/media_kit_engine.dart';
import 'playback/ios_playback_engine.dart';
import 'playback/audio_settings.dart';
import 'playback/audio_effects.dart';
import 'playback/audio_effects_model.dart';
import 'extensions/extension_runtime.dart';

// Preserve existing imports while features can depend on their own modules.
export 'library/library_notifier.dart';
export 'ambient/ambient_settings.dart';
export 'ambient/ambient_frame_notifier.dart';

final repositoryProvider = Provider<LibraryRepository>(
  (_) => PrefsLibraryRepository(),
);
final importerProvider = Provider((_) => VideoImporter());
final engineProvider = Provider<PlaybackEngine>(
  (_) => Platform.isIOS ? IosPlaybackEngine() : MediaKitPlaybackEngine(),
);
final volumeProvider = StateProvider<double>(
  (ref) => ref.read(engineProvider).volume,
);
final audioSettingsProvider =
    StateNotifierProvider<AudioSettingsNotifier, AsyncValue<bool>>(
      (ref) => AudioSettingsNotifier(ref.watch(engineProvider)),
    );
final audioEffectsProvider =
    StateNotifierProvider<
      AudioEffectsNotifier,
      AsyncValue<AudioEffectsSettings>
    >((ref) => AudioEffectsNotifier(ref.watch(engineProvider)));

final libraryProvider = StateNotifierProvider<LibraryNotifier, LibraryState>((
  ref,
) {
  return LibraryNotifier(
    ref.watch(repositoryProvider),
    transformImports: (items) =>
        ref.read(extensionDispatcherProvider).transformImportedItems(items),
  );
});

// ---- Playback queue state (separate from playlist) ----
class QueueState {
  final List<String> queue;
  final int index;
  final String? sourcePlaylistId;
  final bool sourceTemporarySpace;
  final bool shuffle;
  final double speed;

  /// Source (unshuffled) order; used to restore order when shuffle toggles off.
  final List<String> original;

  /// 'all' (default, wraps) | 'one' (restart current) | 'off' (stop at end).
  final String repeat;
  const QueueState({
    this.queue = const [],
    this.index = 0,
    this.sourcePlaylistId,
    this.sourceTemporarySpace = false,
    this.shuffle = false,
    this.speed = 1.0,
    this.original = const [],
    this.repeat = 'all',
  });
  String? get currentId =>
      queue.isEmpty ? null : queue[index.clamp(0, queue.length - 1)];
  bool get hasCurrent => currentId != null;

  QueueState copyWith({
    List<String>? queue,
    int? index,
    String? sourcePlaylistId,
    bool clearSourcePlaylistId = false,
    bool? sourceTemporarySpace,
    bool? shuffle,
    double? speed,
    List<String>? original,
    String? repeat,
  }) => QueueState(
    queue: queue ?? this.queue,
    index: index ?? this.index,
    sourcePlaylistId: clearSourcePlaylistId
        ? null
        : (sourcePlaylistId ?? this.sourcePlaylistId),
    sourceTemporarySpace: sourceTemporarySpace ?? this.sourceTemporarySpace,
    shuffle: shuffle ?? this.shuffle,
    speed: speed ?? this.speed,
    original: original ?? this.original,
    repeat: repeat ?? this.repeat,
  );

  Map<String, dynamic> toJson() => {
    'queue': queue,
    'index': index,
    'sourcePlaylistId': sourcePlaylistId,
    'sourceTemporarySpace': sourceTemporarySpace,
    'shuffle': shuffle,
    'speed': speed,
    'original': original,
    'repeat': repeat,
  };

  factory QueueState.fromJson(Map<String, dynamic> j) {
    List<String> ids(dynamic v) =>
        v is List ? v.whereType<String>().toList() : <String>[];
    final repeat = j['repeat'] as String?;
    return QueueState(
      queue: ids(j['queue']),
      index: (j['index'] as num?)?.toInt() ?? 0,
      sourcePlaylistId: j['sourcePlaylistId'] as String?,
      sourceTemporarySpace: j['sourceTemporarySpace'] as bool? ?? false,
      shuffle: j['shuffle'] as bool? ?? false,
      speed: (j['speed'] as num?)?.toDouble() ?? 1.0,
      original: ids(j['original']),
      repeat: (repeat == 'one' || repeat == 'off') ? repeat! : 'all',
    );
  }
}

class QueueNotifier extends StateNotifier<QueueState> {
  QueueNotifier() : super(const QueueState());

  void start(
    List<String> mediaIds, {
    String? playlistId,
    required bool shuffle,
    bool temporarySpace = false,
  }) {
    if (mediaIds.isEmpty) return;
    final q = QueueBuilder.build(mediaIds, shuffle: shuffle);
    state = QueueState(
      queue: q,
      index: 0,
      sourcePlaylistId: playlistId,
      sourceTemporarySpace: temporarySpace,
      shuffle: shuffle,
      speed: state.speed,
      original: List.of(mediaIds),
      repeat: state.repeat,
    );
  }

  void next() {
    if (state.queue.isEmpty) return;
    state = state.copyWith(index: (state.index + 1) % state.queue.length);
  }

  void previous() {
    if (state.queue.isEmpty) return;
    state = state.copyWith(
      index: (state.index - 1 + state.queue.length) % state.queue.length,
    );
  }

  /// Jump to a queue position (UI then calls PlaybackController.openCurrent).
  void jumpTo(int i) {
    if (i < 0 || i >= state.queue.length) return;
    state = state.copyWith(index: i);
  }

  /// Drag-reorder inside the queue panel; keeps the playing item current.
  void move(int from, int to) {
    if (state.queue.isEmpty) return;
    if (from < 0 || from >= state.queue.length) return;
    if (to < 0 || to >= state.queue.length || from == to) return;
    var newIndex = state.index;
    final q = List<String>.of(state.queue);
    q.insert(to, q.removeAt(from));
    if (from == state.index) {
      newIndex = to;
    } else if (from < state.index && to >= state.index) {
      newIndex--;
    } else if (from > state.index && to <= state.index) {
      newIndex++;
    }
    // Keep source order in sync while unshuffled so toggling shuffle
    // off later restores the manual order instead of discarding it.
    final newOriginal = state.shuffle ? state.original : List<String>.of(q);
    state = state.copyWith(queue: q, index: newIndex, original: newOriginal);
  }

  /// Remove an item at specific index in the queue.
  void removeAt(int i) {
    if (i < 0 || i >= state.queue.length) return;
    final q = List<String>.of(state.queue);
    final removed = q.removeAt(i);
    final occurrence = state.queue.take(i).where((id) => id == removed).length;
    final orig = List<String>.of(state.original);
    var matchingOccurrence = 0;
    for (var index = 0; index < orig.length; index++) {
      if (orig[index] != removed) continue;
      if (matchingOccurrence == occurrence) {
        orig.removeAt(index);
        break;
      }
      matchingOccurrence++;
    }
    int idx = state.index;
    if (i < idx) {
      idx--;
    } else if (i == idx) {
      idx = idx.clamp(0, q.isEmpty ? 0 : q.length - 1);
    }
    final cleared = q.isEmpty;
    state = state.copyWith(
      queue: q,
      index: q.isEmpty ? 0 : idx,
      original: orig,
      sourceTemporarySpace: cleared ? false : state.sourceTemporarySpace,
      clearSourcePlaylistId: cleared,
    );
  }

  /// Drop a media id from the queue (e.g. after library deletion).
  /// Keeps the playing item stable when possible.
  void removeId(String id) {
    if (!state.queue.contains(id)) return;
    final cur = state.currentId;
    final q = state.queue.where((e) => e != id).toList();
    final orig = state.original.where((e) => e != id).toList();
    int idx = state.index;
    if (cur == null) {
      idx = 0;
    } else if (cur == id) {
      // Removed the playing item: stay at the same position (now next item).
      idx = idx.clamp(0, q.isEmpty ? 0 : q.length - 1);
    } else {
      final newCur = q.indexOf(cur);
      idx = newCur < 0 ? 0 : newCur;
    }
    final cleared = q.isEmpty;
    state = state.copyWith(
      queue: q,
      index: q.isEmpty ? 0 : idx,
      original: orig,
      sourceTemporarySpace: cleared ? false : state.sourceTemporarySpace,
      clearSourcePlaylistId: cleared,
    );
  }

  void setSpeed(double s) => state = state.copyWith(speed: s);

  void setRepeat(String repeat) {
    if (repeat != 'all' && repeat != 'one' && repeat != 'off') return;
    state = state.copyWith(repeat: repeat);
  }

  /// Insert [id] right after the playing item ("次に再生").
  /// Already queued: moved there instead of duplicating.
  void playNext(String id, {bool fromTemporarySpace = false}) {
    if (state.queue.isEmpty) {
      state = state.copyWith(
        queue: [id],
        index: 0,
        original: [id],
        sourceTemporarySpace: fromTemporarySpace,
        clearSourcePlaylistId: true,
      );
      return;
    }
    final q = List<String>.of(state.queue);
    final currentId = state.currentId;
    var currentIndex = state.index.clamp(0, q.length - 1);

    // A playlist can intentionally contain the same media more than once.
    // Move one queued occurrence only; filtering by id here used to erase all
    // copies and could even remove the currently playing queue row.
    var queuedOccurrence = -1;
    for (var i = 0; i < q.length; i++) {
      if (q[i] == id && i != currentIndex) {
        queuedOccurrence = i;
        break;
      }
    }
    if (queuedOccurrence >= 0) {
      q.removeAt(queuedOccurrence);
      if (queuedOccurrence < currentIndex) currentIndex--;
    } else if (id == currentId) {
      // The only matching occurrence is already playing; there is nothing to
      // move ahead of itself.
      return;
    }

    q.insert((currentIndex + 1).clamp(0, q.length), id);
    final orig = List<String>.of(state.original);
    if (state.shuffle) {
      if (queuedOccurrence < 0) orig.add(id);
    } else {
      orig
        ..clear()
        ..addAll(q);
    }
    state = state.copyWith(
      queue: q,
      index: currentIndex,
      original: orig,
      sourceTemporarySpace: fromTemporarySpace || state.sourceTemporarySpace,
    );
  }

  /// Append [id] to the end ("キューの最後に追加"). No duplicates.
  void append(String id) {
    if (state.queue.contains(id)) return;
    final wasEmpty = state.queue.isEmpty;
    final q = [...state.queue, id];
    final orig = state.shuffle ? state.original : [...state.original, id];
    state = state.copyWith(
      queue: q,
      original: orig,
      sourceTemporarySpace: wasEmpty ? false : state.sourceTemporarySpace,
    );
  }

  void cycleRepeat() {
    const order = ['all', 'one', 'off'];
    state = state.copyWith(
      repeat: order[(order.indexOf(state.repeat) + 1) % order.length],
    );
  }

  /// Toggle shuffle: ON keeps the current item first and shuffles the rest;
  /// OFF restores the original (playlist/library) order at the same item.
  void toggleShuffle() {
    if (state.queue.isEmpty) return;
    if (!state.shuffle) {
      final cur = state.currentId;
      final base = List<String>.of(
        state.original.isEmpty ? state.queue : state.original,
      );
      base.remove(cur);
      base.shuffle();
      state = state.copyWith(queue: [?cur, ...base], index: 0, shuffle: true);
    } else {
      final cur = state.currentId;
      final base = List<String>.of(
        state.original.isEmpty ? state.queue : state.original,
      );
      final idx = cur == null ? -1 : base.indexOf(cur);
      state = state.copyWith(
        queue: base,
        index: idx < 0 ? 0 : idx,
        shuffle: false,
      );
    }
  }

  void clear() => state = QueueState(speed: state.speed, repeat: state.repeat);

  /// Restore a persisted session, dropping ids no longer in the library.
  void restore(QueueState s, Set<String> validIds) {
    final q = s.queue.where(validIds.contains).toList();
    if (q.isEmpty) {
      state = QueueState(speed: s.speed, repeat: s.repeat);
      return;
    }
    final orig = s.original.where(validIds.contains).toList();
    state = QueueState(
      queue: q,
      index: s.index.clamp(0, q.length - 1),
      sourcePlaylistId: s.sourcePlaylistId,
      sourceTemporarySpace: s.sourceTemporarySpace,
      shuffle: s.shuffle,
      speed: s.speed,
      original: orig.isEmpty ? List.of(q) : orig,
      repeat: s.repeat,
    );
  }
}

final queueProvider = StateNotifierProvider<QueueNotifier, QueueState>(
  (_) => QueueNotifier(),
);

/// Session-only collection of media being gathered before starting a queue.
final temporarySpaceProvider = StateProvider<List<String>>((_) => const []);

/// Global search text typed in the top bar (filters playlists/videos lists).
final searchQueryProvider = StateProvider<String>((_) => '');

/// Playing-screen display mode. Switching never touches the engine:
/// position, play state, speed, volume, queue, shuffle and repeat are kept.
enum PlayerViewMode { media, image }

class PlayerViewModeNotifier extends StateNotifier<PlayerViewMode> {
  PlayerViewModeNotifier() : super(PlayerViewMode.media) {
    ready = _load();
  }

  static const _preferenceKey = 'preferred_player_view_mode';
  late final Future<void> ready;
  PlayerViewMode _preferred = PlayerViewMode.media;
  bool _changedByUser = false;

  PlayerViewMode get preferred => _preferred;

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_preferenceKey);
      final mode = PlayerViewMode.values.firstWhere(
        (value) => value.name == saved,
        orElse: () => PlayerViewMode.media,
      );
      if (_changedByUser) return;
      _preferred = mode;
      state = mode;
    } catch (_) {}
  }

  void select(PlayerViewMode mode) {
    _changedByUser = true;
    _preferred = mode;
    state = mode;
    SharedPreferences.getInstance().then(
      (prefs) => prefs.setString(_preferenceKey, mode.name),
    );
  }

  void setEffective(PlayerViewMode mode) => state = mode;
}

final playerViewModeProvider =
    StateNotifierProvider<PlayerViewModeNotifier, PlayerViewMode>(
      (_) => PlayerViewModeNotifier(),
    );

/// Videos list order.
enum VideosSort { newestFirst, oldestFirst, name, manual, recentlyPlayed }

final videosSortProvider = StateProvider<VideosSort>(
  (_) => VideosSort.newestFirst,
);

/// Playlist collection order. Manual preserves the saved library order.
enum PlaylistsSort { recentlyPlayed, newestFirst, oldestFirst, name, manual }

final playlistsSortProvider = StateProvider<PlaylistsSort>(
  (_) => PlaylistsSort.manual,
);

enum LyricsSettingsSort {
  libraryOrder,
  name,
  lyricsMissingFirst,
  lyricsSetFirst,
}

final lyricsSettingsSortProvider = StateProvider<LyricsSettingsSort>(
  (_) => LyricsSettingsSort.libraryOrder,
);

/// Track order shown inside an individual playlist.
enum PlaylistContentSort {
  playlistOrder,
  recentlyPlayed,
  newestFirst,
  oldestFirst,
  name,
  creator,
}

final playlistContentSortProvider = StateProvider<PlaylistContentSort>(
  (_) => PlaylistContentSort.playlistOrder,
);

/// Session-only view filter; favorite marks themselves are persisted on media.
final favoritesOnlyProvider = StateProvider<bool>((_) => false);

enum VideosQuickFilter { all, withLyrics, withoutLyrics, notPlayed }

final videosQuickFilterProvider = StateProvider<VideosQuickFilter>(
  (_) => VideosQuickFilter.all,
);

/// Optional exact creator filter for the all-videos view.
final videoCreatorFilterProvider = StateProvider<String?>((_) => null);

/// One-shot navigation request emitted by tappable creator labels.
final creatorVideosRequestProvider = StateProvider<String?>((_) => null);

/// One-shot request from global search to reveal a video in the videos list.
final videoOpenRequestProvider = StateProvider<String?>((_) => null);

/// Center pane mode: true = full-size player, false = browse pages.
/// Only explicit user actions (tap play, "再生中") set it to true;
/// auto-advance never yanks the user out of browsing.
final viewingPlayerProvider = StateProvider<bool>((_) => false);

/// Immersive cinema mode (video occupies whole window, hiding sidebars and bars)
final cinemaModeProvider = StateProvider<bool>((_) => false);

/// Music-focused view with artwork/video and synchronized lyrics.
final immersiveModeProvider = StateProvider<bool>((_) => false);

/// macOS floating picture-in-picture window state.
final pictureInPictureProvider = StateProvider<bool>((_) => false);
final nativeSystemPictureInPictureProvider = StateProvider<bool>((_) => false);

/// Extension commands are routed through the shared PiP button so desktop
/// requests use the same detached player and playback handoff as user taps.
final pictureInPictureStartRequestProvider = StateProvider<int>((_) => 0);
final pictureInPictureRestoreRequestProvider = StateProvider<int>((_) => 0);

/// Queue panel visibility. Hidden by default; auto-shown on the player
/// screen, auto-hidden when browsing. Manual toggle respected in between.
final queueVisibleProvider = StateProvider<bool>((_) => false);
final lyricsPanelProvider = StateProvider<bool>((_) => false);

enum QueueLyricsPreference { automatic, queue, lyrics }

/// Whether queue/lyrics selection follows each item's lyric availability or
/// reflects an explicit tab choice by the user.
final queueLyricsPreferenceProvider = StateProvider<QueueLyricsPreference>(
  (_) => QueueLyricsPreference.automatic,
);

final lyricsEditorRequestProvider = StateProvider<String?>((_) => null);

/// Sidebar collapsed to an icon rail.
final sidebarCollapsedProvider = StateProvider<bool>((_) => false);

/// Theme Mode (Dark by default, Light / White mode supported)
class ThemeModeNotifier extends StateNotifier<ThemeMode> {
  static const _kThemeKey = 'yureru_app_theme_mode_v1';
  ThemeModeNotifier() : super(ThemeMode.dark) {
    _load();
  }

  Future<void> _load() async {
    try {
      final p = await SharedPreferences.getInstance();
      final saved = p.getString(_kThemeKey);
      if (saved == 'light') {
        state = ThemeMode.light;
      } else if (saved == 'system') {
        state = ThemeMode.system;
      } else {
        state = ThemeMode.dark;
      }
    } catch (_) {}
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    state = mode;
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString(_kThemeKey, mode.name);
    } catch (_) {}
  }

  void toggle() {
    setThemeMode(state == ThemeMode.dark ? ThemeMode.light : ThemeMode.dark);
  }
}

final themeModeProvider = StateNotifierProvider<ThemeModeNotifier, ThemeMode>((
  _,
) {
  return ThemeModeNotifier();
});

class AppearanceColors {
  const AppearanceColors({
    this.accent = 0xFF9B533F,
    this.darkBackground = 0xFF181818,
    this.lightBackground = 0xFFF5F5F5,
    this.darkSurface,
    this.lightSurface,
    this.darkText,
    this.lightText,
    this.cornerRadius = 16,
    this.fontScale = 1,
  });

  final int accent;
  final int darkBackground;
  final int lightBackground;
  final int? darkSurface;
  final int? lightSurface;
  final int? darkText;
  final int? lightText;
  final double cornerRadius;
  final double fontScale;

  AppearanceColors copyWith({
    int? accent,
    int? darkBackground,
    int? lightBackground,
    int? darkSurface,
    int? lightSurface,
    int? darkText,
    int? lightText,
    double? cornerRadius,
    double? fontScale,
  }) => AppearanceColors(
    accent: accent ?? this.accent,
    darkBackground: darkBackground ?? this.darkBackground,
    lightBackground: lightBackground ?? this.lightBackground,
    darkSurface: darkSurface ?? this.darkSurface,
    lightSurface: lightSurface ?? this.lightSurface,
    darkText: darkText ?? this.darkText,
    lightText: lightText ?? this.lightText,
    cornerRadius: cornerRadius ?? this.cornerRadius,
    fontScale: fontScale ?? this.fontScale,
  );
}

class AppearanceColorsNotifier extends StateNotifier<AppearanceColors> {
  static const _key = 'yureru_appearance_colors_v1';

  AppearanceColorsNotifier() : super(const AppearanceColors()) {
    _load();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final parts = prefs.getStringList(_key);
      if (parts == null || parts.length < 3) return;
      state = AppearanceColors(
        accent: int.tryParse(parts[0]) ?? state.accent,
        darkBackground: int.tryParse(parts[1]) ?? state.darkBackground,
        lightBackground: int.tryParse(parts[2]) ?? state.lightBackground,
        darkSurface: parts.length > 3 ? int.tryParse(parts[3]) : null,
        lightSurface: parts.length > 4 ? int.tryParse(parts[4]) : null,
        darkText: parts.length > 5 ? int.tryParse(parts[5]) : null,
        lightText: parts.length > 6 ? int.tryParse(parts[6]) : null,
        cornerRadius: parts.length > 7
            ? double.tryParse(parts[7]) ?? state.cornerRadius
            : state.cornerRadius,
        fontScale: parts.length > 8
            ? double.tryParse(parts[8]) ?? state.fontScale
            : state.fontScale,
      );
    } catch (_) {}
  }

  Future<void> setAccent(int value) => _save(state.copyWith(accent: value));

  Future<void> setDarkBackground(int value) =>
      _save(state.copyWith(darkBackground: value));

  Future<void> setLightBackground(int value) =>
      _save(state.copyWith(lightBackground: value));

  Future<void> setAll({
    required int accent,
    required int darkBackground,
    required int lightBackground,
    int? darkSurface,
    int? lightSurface,
    int? darkText,
    int? lightText,
    double? cornerRadius,
    double? fontScale,
  }) => _save(
    AppearanceColors(
      accent: accent,
      darkBackground: darkBackground,
      lightBackground: lightBackground,
      darkSurface: darkSurface,
      lightSurface: lightSurface,
      darkText: darkText,
      lightText: lightText,
      cornerRadius: cornerRadius ?? 16,
      fontScale: fontScale ?? 1,
    ),
  );

  Future<void> reset() => _save(const AppearanceColors());

  Future<void> _save(AppearanceColors value) async {
    state = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_key, [
      value.accent.toString(),
      value.darkBackground.toString(),
      value.lightBackground.toString(),
      value.darkSurface?.toString() ?? '',
      value.lightSurface?.toString() ?? '',
      value.darkText?.toString() ?? '',
      value.lightText?.toString() ?? '',
      value.cornerRadius.toString(),
      value.fontScale.toString(),
    ]);
  }
}

final appearanceColorsProvider =
    StateNotifierProvider<AppearanceColorsNotifier, AppearanceColors>(
      (_) => AppearanceColorsNotifier(),
    );

enum MediaImageContext { home, playlist, album }

enum MediaImagePriority { artworkFirst, thumbnailFirst, followPlayer }

const defaultMediaImagePriorities = <MediaImageContext, MediaImagePriority>{
  MediaImageContext.home: MediaImagePriority.thumbnailFirst,
  MediaImageContext.playlist: MediaImagePriority.thumbnailFirst,
  MediaImageContext.album: MediaImagePriority.artworkFirst,
};

MediaImagePriority effectiveMediaImagePriority({
  required Map<MediaImageContext, MediaImagePriority> priorities,
  MediaImageContext? imageContext,
  String? playlistPriority,
  bool useArtwork = true,
}) {
  if (!useArtwork) return MediaImagePriority.thumbnailFirst;
  if (playlistPriority != null) {
    for (final priority in MediaImagePriority.values) {
      if (priority.name == playlistPriority) return priority;
    }
  }
  return priorities[imageContext ?? MediaImageContext.home] ??
      defaultMediaImagePriorities[MediaImageContext.home]!;
}

class MediaImagePriorityNotifier
    extends StateNotifier<Map<MediaImageContext, MediaImagePriority>> {
  static const _keyPrefix = 'yureru_media_image_priority_';

  MediaImagePriorityNotifier() : super(defaultMediaImagePriorities) {
    _load();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final next = Map<MediaImageContext, MediaImagePriority>.of(state);
      for (final context in MediaImageContext.values) {
        final saved = prefs.getString('$_keyPrefix${context.name}');
        for (final priority in MediaImagePriority.values) {
          if (priority.name == saved) next[context] = priority;
        }
      }
      state = next;
    } catch (_) {}
  }

  Future<void> setPriority(
    MediaImageContext context,
    MediaImagePriority priority,
  ) async {
    state = {...state, context: priority};
    try {
      await (await SharedPreferences.getInstance()).setString(
        '$_keyPrefix${context.name}',
        priority.name,
      );
    } catch (_) {}
  }
}

final mediaImagePriorityProvider =
    StateNotifierProvider<
      MediaImagePriorityNotifier,
      Map<MediaImageContext, MediaImagePriority>
    >((_) => MediaImagePriorityNotifier());

/// Video bounds in normalized window coordinates for aligning ambient color
/// continuation with the actual rendered player size and position.
final ambientVideoApertureProvider = StateProvider<Rect?>((_) => null);

/// Current player visual bounds normalized to the Flutter window. macOS uses
/// this to anchor the system PiP transition to the video/artwork surface.
final pictureInPictureSourceRectProvider = StateProvider<Rect?>((_) => null);

final ambientFrameProvider =
    StateNotifierProvider<AmbientFrameNotifier, ui.Image?>((ref) {
      bool ambientCaptureEnabled() =>
          ref.read(ambientLightProvider) &&
          !(supportsDetachedDesktopPip && ref.read(pictureInPictureProvider));

      final notifier = AmbientFrameNotifier(
        ref.read(engineProvider),
        enabled: ambientCaptureEnabled(),
        cinema: ref.read(cinemaModeProvider),
        framesPerSecond: ref.read(ambientFrameRateProvider),
        aperture: ref.read(ambientVideoApertureProvider),
        spread: ref.read(ambientGeometryProvider).spread,
        depth: ref.read(ambientGeometryProvider).depth,
        softness: ref.read(ambientGeometryProvider).softness,
      );
      ref.listen<bool>(
        ambientLightProvider,
        (_, _) => notifier.setEnabled(ambientCaptureEnabled()),
      );
      ref.listen<bool>(
        pictureInPictureProvider,
        (_, _) => notifier.setEnabled(ambientCaptureEnabled()),
      );
      ref.listen<bool>(
        cinemaModeProvider,
        (_, cinema) => notifier.setCinema(cinema),
      );
      ref.listen<int>(
        ambientFrameRateProvider,
        (_, fps) => notifier.setFramesPerSecond(fps),
      );
      ref.listen<Rect?>(
        ambientVideoApertureProvider,
        (_, aperture) => notifier.setAperture(aperture),
      );
      ref.listen<AmbientGeometrySettings>(
        ambientGeometryProvider,
        (_, settings) => notifier.setGeometry(
          spread: settings.spread,
          depth: settings.depth,
          softness: settings.softness,
        ),
      );
      return notifier;
    });

/// Switch the center pane to the full-size player (explicit user action).
/// Queue visibility is controlled by the shell for the current layout.
void showPlayerView(WidgetRef ref) {
  ref.read(viewingPlayerProvider.notifier).state = true;
}
