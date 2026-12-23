import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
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
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() {
      tester.view.reset();
      debugDefaultTargetPlatformOverride = null;
    });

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
    expect(tester.getSize(secondHandle), const Size(44, 44));
    expect(
      find.ancestor(
        of: secondHandle,
        matching: find.byType(ReorderableDelayedDragStartListener),
      ),
      findsOneWidget,
    );
    final queueTabsBoundary = tester.widget<SizedBox>(
      find.byKey(const ValueKey('queue-tabs-boundary')),
    );
    expect(queueTabsBoundary.height, 44);
    expect(find.byKey(const ValueKey('queue-search-boundary')), findsOneWidget);
    final searchBoundary = tester.widget<Container>(
      find.byKey(const ValueKey('queue-search-boundary')),
    );
    final searchDecoration = searchBoundary.decoration! as BoxDecoration;
    expect(searchDecoration.borderRadius, BorderRadius.circular(22));
    expect(
      tester.getSize(find.byKey(const ValueKey('queue-search-boundary'))).width,
      greaterThan(72),
    );
    expect(
      tester
          .getSize(find.byKey(const ValueKey('queue-search-boundary')))
          .height,
      closeTo(
        tester
            .getSize(find.byKey(const ValueKey('queue-tabs-boundary')))
            .height,
        0.5,
      ),
    );
    expect(find.byKey(const ValueKey('queue-search-field')), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('queue-tabs-boundary')),
        matching: find.byKey(const ValueKey('queue-search-field')),
      ),
      findsNothing,
    );
    final gesture = await tester.startGesture(
      tester.getCenter(secondHandle),
      kind: PointerDeviceKind.touch,
    );
    await tester.pump(const Duration(milliseconds: 520));
    await gesture.moveBy(const Offset(0, -52));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();

    expect(queue.state.queue, ['second', 'first', 'third']);
    expect(queue.state.currentId, 'first');
    expect(tester.takeException(), isNull);
  });

  testWidgets('queue search scrolls filtered results back to the first match', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() {
      tester.view.reset();
      debugDefaultTargetPlatformOverride = null;
    });

    final media = List.generate(
      60,
      (index) => MediaItem(
        id: 'video-$index',
        title: '動画 $index',
        localPath: '/tmp/video-$index.mp4',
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

    final queueList = find.byKey(const ValueKey('queue-list'));
    await tester.drag(queueList, const Offset(0, -2200));
    await tester.pumpAndSettle();
    expect(find.text('動画 0').hitTestable(), findsNothing);

    await tester.enterText(
      find.byKey(const ValueKey('queue-search-field')),
      '動画 4',
    );
    await tester.pumpAndSettle();

    expect(
      find.descendant(of: queueList, matching: find.text('動画 4')).hitTestable(),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'phone queue keeps lyrics tab beside the minimal search control',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() {
        tester.view.reset();
        debugDefaultTargetPlatformOverride = null;
      });

      final media = MediaItem(
        id: 'with-lyrics',
        title: '歌詞あり',
        localPath: '/tmp/with-lyrics.mp4',
        lyricsPath: '/tmp/with-lyrics.lrc',
        lyricsButtonHidden: true,
      );
      final repository = InMemoryLibraryRepository();
      final queue = _QueueTestNotifier([media.id]);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            activeLanguageCodeProvider.overrideWithValue('ja'),
            repositoryProvider.overrideWithValue(repository),
            libraryProvider.overrideWith(
              (_) => _QueueTestLibrary(repository, [media]),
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

      expect(find.text('次のコンテンツ'), findsOneWidget);
      expect(find.text('歌詞'), findsOneWidget);
      expect(find.byKey(const ValueKey('queue-search-field')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('phone queue thumbnail long press starts a Space drag', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() {
      tester.view.reset();
      debugDefaultTargetPlatformOverride = null;
    });

    final media = [
      MediaItem(id: 'first', title: '最初', localPath: '/tmp/first.mp4'),
    ];
    final repository = InMemoryLibraryRepository();
    final queue = _QueueTestNotifier(['first']);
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

    final thumbnail = find.byKey(const ValueKey('queue-thumbnail-drag-0'));
    expect(thumbnail, findsOneWidget);
    expect(
      tester.widget<Draggable<List<String>>>(thumbnail),
      isA<LongPressDraggable<List<String>>>(),
    );
  });

  testWidgets('queue title menu omits play-next for an existing queue item', (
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

    await tester.longPress(find.text('最初'));
    await tester.pumpAndSettle();

    expect(find.text('次に再生'), findsNothing);
    expect(find.text('再生リストに追加'), findsOneWidget);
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

  testWidgets('half queue sheet swipe up expands to full stage', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() {
      tester.view.reset();
      debugDefaultTargetPlatformOverride = null;
    });

    final media = [
      MediaItem(id: 'first', title: '最初', localPath: '/tmp/first.mp4'),
    ];
    final repository = InMemoryLibraryRepository();
    final queue = _QueueTestNotifier(['first']);
    var expanded = false;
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
              onToggleExpanded: () => expanded = !expanded,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.drag(
      find.byKey(const ValueKey('queue-sheet-stage-handle')),
      const Offset(0, -72),
    );
    await tester.pump();

    expect(expanded, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('expanded queue sheet swipe down returns to half stage', (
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
    var closed = false;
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
              onClose: () => closed = true,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.drag(
      find.byKey(const ValueKey('queue-sheet-stage-handle')),
      const Offset(0, 52),
    );
    await tester.pump();

    expect(expanded, isFalse);
    expect(closed, isFalse);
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
