import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yureru/app_state.dart';
import 'package:yureru/data/store.dart';
import 'package:yureru/domain/models.dart';
import 'package:yureru/playback/fake_engine.dart';
import 'package:yureru/presentation/i18n.dart';
import 'package:yureru/presentation/theme.dart';
import 'package:yureru/presentation/widgets/queue_panel.dart';

class _QueueTestLibrary extends LibraryNotifier {
  _QueueTestLibrary(super.repo, List<MediaItem> media) {
    state = LibraryState(media: media, loaded: true);
  }
}

class _QueueTestNotifier extends QueueNotifier {
  _QueueTestNotifier(List<String> ids) {
    start(ids, shuffle: false);
  }
}

void main() {
  testWidgets('phone queue handle enlarges and swipes an item upward', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final media = [
      MediaItem(id: 'first', title: '最初', localPath: '/tmp/first.mp4'),
      MediaItem(id: 'second', title: '二番目', localPath: '/tmp/second.mp4'),
      MediaItem(id: 'third', title: '三番目', localPath: '/tmp/third.mp4'),
    ];
    final repository = InMemoryLibraryRepository();
    final queue = _QueueTestNotifier(media.map((item) => item.id).toList());
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeLanguageCodeProvider.overrideWithValue('ja'),
          repositoryProvider.overrideWithValue(repository),
          libraryProvider.overrideWith(
            (_) => _QueueTestLibrary(repository, media),
          ),
          queueProvider.overrideWith((_) => queue),
          queueLyricsPreferenceProvider.overrideWith(
            (_) => QueueLyricsPreference.queue,
          ),
          engineProvider.overrideWithValue(FakePlaybackEngine()),
        ],
        child: MaterialApp(
          theme: yureruTheme(),
          home: const Scaffold(
            body: QueuePanel(width: 390, opaqueSurface: true),
          ),
        ),
      ),
    );
    await tester.pump();

    final secondHandle = find.byKey(const ValueKey('queue-reorder-handle-1'));
    expect(secondHandle, findsOneWidget);
    expect(tester.getSize(secondHandle), const Size(34, 34));
    expect(
      find.byKey(const ValueKey('queue-tabs-search-boundary')),
      findsOneWidget,
    );
    await tester.drag(secondHandle, const Offset(0, -52));
    await tester.pumpAndSettle();

    expect(queue.state.queue, ['second', 'first', 'third']);
    expect(queue.state.currentId, 'first');
    expect(tester.takeException(), isNull);
  });

  testWidgets('queue sheet swipe up returns from full to half stage', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final media = [
      MediaItem(id: 'first', title: '最初', localPath: '/tmp/first.mp4'),
    ];
    final repository = InMemoryLibraryRepository();
    final queue = _QueueTestNotifier(['first']);
    var expanded = true;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeLanguageCodeProvider.overrideWithValue('ja'),
          repositoryProvider.overrideWithValue(repository),
          libraryProvider.overrideWith(
            (_) => _QueueTestLibrary(repository, media),
          ),
          queueProvider.overrideWith((_) => queue),
          queueLyricsPreferenceProvider.overrideWith(
            (_) => QueueLyricsPreference.queue,
          ),
          engineProvider.overrideWithValue(FakePlaybackEngine()),
        ],
        child: MaterialApp(
          theme: yureruTheme(),
          home: Scaffold(
            body: QueuePanel(
              width: 390,
              opaqueSurface: true,
              showCompactPreview: true,
              onToggleExpanded: () => expanded = !expanded,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.drag(
      find.byKey(const ValueKey('queue-sheet-stage-handle')),
      const Offset(0, -52),
    );
    await tester.pump();

    expect(expanded, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('phone queue scrolls the current track to the top', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final media = List.generate(
      12,
      (index) => MediaItem(
        id: 'item-$index',
        title: '曲 $index',
        localPath: '/tmp/item-$index.mp4',
      ),
    );
    final repository = InMemoryLibraryRepository();
    final queue = _QueueTestNotifier(media.map((item) => item.id).toList());
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeLanguageCodeProvider.overrideWithValue('ja'),
          repositoryProvider.overrideWithValue(repository),
          libraryProvider.overrideWith(
            (_) => _QueueTestLibrary(repository, media),
          ),
          queueProvider.overrideWith((_) => queue),
          queueLyricsPreferenceProvider.overrideWith(
            (_) => QueueLyricsPreference.queue,
          ),
          engineProvider.overrideWithValue(FakePlaybackEngine()),
        ],
        child: MaterialApp(
          theme: yureruTheme(),
          home: const Scaffold(
            body: QueuePanel(width: 390, opaqueSurface: true),
          ),
        ),
      ),
    );
    await tester.pump();
    queue.jumpTo(8);
    await tester.pump();
    await tester.pump();

    final listTop = tester.getTopLeft(find.byKey(const ValueKey('queue-list')));
    final currentRowTop = tester.getTopLeft(
      find.byKey(const ValueKey('queue-dismiss-item-8-1')),
    );
    expect(currentRowTop.dy - listTop.dy, inInclusiveRange(0, 12));
    expect(tester.takeException(), isNull);
  });
}
