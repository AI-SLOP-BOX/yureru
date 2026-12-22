import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yureru/app_state.dart';
import 'package:yureru/data/store.dart';
import 'package:yureru/domain/models.dart';
import 'package:yureru/playback/fake_engine.dart';
import 'package:yureru/presentation/i18n.dart';
import 'package:yureru/presentation/screens/playlists_screen.dart';
import 'package:yureru/presentation/screens/playlist_detail_screen.dart';
import 'package:yureru/presentation/theme.dart';

class _SeededLibraryNotifier extends LibraryNotifier {
  _SeededLibraryNotifier(super.repo, LibraryState seed) {
    state = seed;
  }
}

class _SeededQueueNotifier extends QueueNotifier {
  _SeededQueueNotifier() {
    start(['current', 'existing'], shuffle: false);
  }
}

void main() {
  testWidgets(
    'touch tablet playlist reorder handles use deliberate long press',
    (tester) async {
      tester.view.physicalSize = const Size(740, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final first = MediaItem(id: 'first', title: 'First', localPath: '/first');
      final second = MediaItem(
        id: 'second',
        title: 'Second',
        localPath: '/second',
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            activeLanguageCodeProvider.overrideWithValue('ja'),
            repositoryProvider.overrideWithValue(InMemoryLibraryRepository()),
            libraryProvider.overrideWith(
              (ref) => _SeededLibraryNotifier(
                ref.read(repositoryProvider),
                LibraryState(
                  media: [first, second],
                  playlists: [
                    Playlist(
                      id: 'playlist',
                      name: 'Test playlist',
                      mediaIds: ['first', 'second'],
                    ),
                  ],
                  loaded: true,
                ),
              ),
            ),
            queueProvider.overrideWith((ref) => _SeededQueueNotifier()),
            engineProvider.overrideWithValue(FakePlaybackEngine()),
          ],
          child: MaterialApp(
            theme: yureruTheme(isDark: false),
            home: const Scaffold(
              body: PlaylistDetailScreen(playlistId: 'playlist'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byType(ReorderableDelayedDragStartListener),
        findsNWidgets(2),
      );
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('playlist contents can switch to name order', (tester) async {
    final zulu = MediaItem(
      id: 'zulu',
      title: 'Zulu',
      localPath: '/zulu.mp4',
      createdAt: DateTime.utc(2025),
    );
    final alpha = MediaItem(
      id: 'alpha',
      title: 'Alpha',
      localPath: '/alpha.mp4',
      createdAt: DateTime.utc(2026),
    );
    final queue = _SeededQueueNotifier();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeLanguageCodeProvider.overrideWithValue('ja'),
          repositoryProvider.overrideWithValue(InMemoryLibraryRepository()),
          libraryProvider.overrideWith(
            (ref) => _SeededLibraryNotifier(
              ref.read(repositoryProvider),
              LibraryState(
                media: [zulu, alpha],
                playlists: [
                  Playlist(
                    id: 'playlist',
                    name: 'Test playlist',
                    mediaIds: ['zulu', 'alpha'],
                  ),
                ],
                loaded: true,
              ),
            ),
          ),
          queueProvider.overrideWith((ref) => queue),
          engineProvider.overrideWithValue(FakePlaybackEngine()),
        ],
        child: MaterialApp(
          theme: yureruTheme(isDark: false),
          home: const Scaffold(
            body: PlaylistDetailScreen(playlistId: 'playlist'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('playlist-sort-selector')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('名前順').last);
    await tester.tap(find.text('名前順').last, warnIfMissed: false);
    await tester.pumpAndSettle();

    expect(
      tester.getTopLeft(find.text('Alpha')).dy,
      lessThan(tester.getTopLeft(find.text('Zulu')).dy),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('playlist order menu moves a playlist without a drag grip', (
    tester,
  ) async {
    final first = Playlist(id: 'first', name: 'First playlist', mediaIds: []);
    final second = Playlist(
      id: 'second',
      name: 'Second playlist',
      mediaIds: [],
    );
    final repository = InMemoryLibraryRepository();
    final queue = _SeededQueueNotifier();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeLanguageCodeProvider.overrideWithValue('ja'),
          repositoryProvider.overrideWithValue(repository),
          libraryProvider.overrideWith(
            (ref) => _SeededLibraryNotifier(
              ref.read(repositoryProvider),
              LibraryState(playlists: [first, second], loaded: true),
            ),
          ),
          queueProvider.overrideWith((ref) => queue),
          engineProvider.overrideWithValue(FakePlaybackEngine()),
        ],
        child: MaterialApp(
          theme: yureruTheme(isDark: false),
          home: const Scaffold(body: PlaylistsScreen()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byTooltip('≡をドラッグして順番変更'), findsNothing);
    await tester.tap(find.byTooltip('メニュー').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('再生リストを上へ'));
    await tester.pumpAndSettle();

    expect(
      ProviderScope.containerOf(
        tester.element(find.byType(PlaylistsScreen)),
      ).read(libraryProvider).playlists.map((playlist) => playlist.id),
      ['second', 'first'],
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('playlist next action queues item without starting it', (
    tester,
  ) async {
    final current = MediaItem(
      id: 'current',
      title: 'Current',
      localPath: '/current.mp4',
    );
    final later = MediaItem(
      id: 'later',
      title: 'Later',
      localPath: '/later.mp4',
    );
    final playlist = Playlist(
      id: 'playlist',
      name: 'Test playlist',
      mediaIds: ['current', 'later'],
    );
    final queue = _SeededQueueNotifier();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeLanguageCodeProvider.overrideWithValue('ja'),
          repositoryProvider.overrideWithValue(InMemoryLibraryRepository()),
          libraryProvider.overrideWith(
            (ref) => _SeededLibraryNotifier(
              ref.read(repositoryProvider),
              LibraryState(
                media: [current, later],
                playlists: [playlist],
                loaded: true,
              ),
            ),
          ),
          queueProvider.overrideWith((ref) => queue),
          engineProvider.overrideWithValue(FakePlaybackEngine()),
        ],
        child: MaterialApp(
          theme: yureruTheme(isDark: false),
          home: const Scaffold(
            body: PlaylistDetailScreen(playlistId: 'playlist'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('メニュー').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('次に再生').last);
    await tester.pumpAndSettle();

    expect(queue.state.currentId, 'current');
    expect(queue.state.queue, ['current', 'later', 'existing']);
    expect(find.text('Later — 次に再生'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
