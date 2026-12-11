import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app_state.dart';
import '../data/thumbnails.dart';
import '../domain/models.dart';
import '../playback/playback_controller.dart';
import 'system_media_session.dart';

final systemMediaSessionProvider = Provider<SystemMediaSession?>((ref) {
  if (!(Platform.isMacOS ||
      Platform.isWindows ||
      Platform.isLinux ||
      Platform.isAndroid ||
      Platform.isIOS)) {
    return null;
  }
  final engine = ref.watch(engineProvider);
  final controller = ref.read(playbackControllerProvider);
  final resolvedArtworkPaths = <String, String?>{};
  final artworkPathJobs = <String, Future<String?>>{};
  final artworkRetryAfter = <String, DateTime>{};
  var disposed = false;

  String artworkKey(MediaItem media) =>
      '${media.id}\u0000${media.localPath}\u0000${media.viewAvailability.name}'
      '\u0000${media.thumbnailPath ?? ''}\u0000${media.artworkPath ?? ''}';

  Future<String?> existingImage(String? path) async {
    if (path == null || path.isEmpty) return null;
    try {
      if (await ThumbnailService.isValidThumbnailPath(path)) return path;
    } catch (_) {}
    return null;
  }

  Future<String?> resolveArtwork(MediaItem media) async {
    if (media.viewAvailability == MediaViewAvailability.artworkOnly) {
      return await existingImage(media.preferredImagePath) ??
          await existingImage(media.thumbnailPath);
    }

    final selectedThumbnail = await existingImage(media.thumbnailPath);
    if (selectedThumbnail != null) return selectedThumbnail;

    final generated = await ThumbnailService.forMedia(
      mediaId: media.id,
      localPath: media.localPath,
    );
    final generatedPath = await existingImage(generated?.path);
    if (generatedPath != null) return generatedPath;

    return await existingImage(media.artworkPath);
  }

  late final SystemMediaSession session;
  void publish() {
    if (disposed) return;
    final queue = ref.read(queueProvider);
    final library = ref.read(libraryProvider);
    final media = library.byId(queue.currentId ?? '');
    var sessionMedia = media;
    if (media != null) {
      final key = artworkKey(media);
      final retryAt = artworkRetryAfter[key];
      final retryDue = retryAt == null || !retryAt.isAfter(DateTime.now());
      if (resolvedArtworkPaths.containsKey(key)) {
        final path = resolvedArtworkPaths[key];
        sessionMedia =
            media.viewAvailability == MediaViewAvailability.artworkOnly
            ? media.copyWith(artworkPath: path, thumbnailPath: null)
            : media.copyWith(thumbnailPath: path, artworkPath: null);
      } else {
        // Don't publish a stale or missing file path while checking it. The
        // validated image is published asynchronously when resolution ends.
        sessionMedia = media.copyWith(artworkPath: null, thumbnailPath: null);
        if (retryDue) {
          final job = artworkPathJobs.putIfAbsent(
            key,
            () => resolveArtwork(media),
          );
          unawaited(
            job
                .then((path) {
                  if (disposed) return;
                  if (path == null) {
                    // Temporary file races and decoder failures must not become
                    // permanent negative cache entries. Retry after a short
                    // cooldown on the next playback or library update.
                    artworkRetryAfter[key] = DateTime.now().add(
                      const Duration(seconds: 5),
                    );
                  } else {
                    resolvedArtworkPaths[key] = path;
                    artworkRetryAfter.remove(key);
                  }
                  final latestQueue = ref.read(queueProvider);
                  final latestMedia = ref
                      .read(libraryProvider)
                      .byId(latestQueue.currentId ?? '');
                  if (path != null &&
                      latestMedia != null &&
                      artworkKey(latestMedia) == key) {
                    publish();
                  }
                })
                .catchError((Object _) {
                  if (!disposed) {
                    artworkRetryAfter[key] = DateTime.now().add(
                      const Duration(seconds: 5),
                    );
                  }
                })
                .whenComplete(() {
                  artworkPathJobs.remove(key);
                }),
          );
        }
      }
    }
    session.update(
      media: sessionMedia,
      snapshot: engine.snapshot,
      rate: queue.speed,
      canNext:
          queue.queue.length > 1 &&
          (queue.repeat != 'off' || queue.index < queue.queue.length - 1),
      canPrevious:
          queue.queue.length > 1 && (queue.repeat != 'off' || queue.index > 0),
    );
  }

  void refreshArtwork() {
    final id = ref.read(queueProvider).currentId;
    final media = ref.read(libraryProvider).byId(id ?? '');
    if (media != null) {
      final key = artworkKey(media);
      resolvedArtworkPaths.remove(key);
      artworkRetryAfter.remove(key);
    }
    publish();
  }

  session = SystemMediaSession(
    channel: null,
    engine: engine,
    play: () async {
      if (!engine.snapshot.isPlaying) await controller.toggle();
    },
    pause: () async {
      if (engine.snapshot.isPlaying) await controller.toggle();
    },
    toggle: controller.toggle,
    next: controller.playNext,
    previous: controller.playPrev,
    seek: controller.seekTo,
    refresh: refreshArtwork,
  );
  ref.listen(queueProvider, (_, _) => publish());
  ref.listen(libraryProvider, (_, next) {
    final id = ref.read(queueProvider).currentId;
    final media = next.byId(id ?? '');
    if (media != null) {
      final key = artworkKey(media);
      resolvedArtworkPaths.remove(key);
      artworkRetryAfter.remove(key);
    }
    publish();
  });
  final subscription = engine.snapshots.listen(
    (_) => publish(),
    onError: (_) {},
  );
  ref.onDispose(() {
    disposed = true;
    unawaited(subscription.cancel());
    unawaited(session.dispose());
  });
  publish();
  return session;
});
