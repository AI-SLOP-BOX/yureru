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
    expect(tester.getSize(secondHandle), const Size(48, 48));
    await tester.drag(secondHandle, const Offset(0, -28));
    await tester.pump();

    expect(queue.state.queue, ['second', 'first', 'third']);
    expect(queue.state.currentId, 'first');
    expect(tester.takeException(), isNull);
  });
}
