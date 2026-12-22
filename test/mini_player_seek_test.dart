import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yureru/app_state.dart';
import 'package:yureru/data/store.dart';
import 'package:yureru/domain/models.dart';
import 'package:yureru/playback/fake_engine.dart';
import 'package:yureru/playback/playback_engine.dart';
import 'package:yureru/presentation/widgets/mini_player.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('phone mini-player keeps the compact strip free of a seek bar', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final engine = FakePlaybackEngine()
      ..snap = const PlaybackSnapshot(
        duration: Duration(seconds: 100),
        initialized: false,
      );
    final repository = InMemoryLibraryRepository();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          engineProvider.overrideWithValue(engine),
          repositoryProvider.overrideWithValue(repository),
        ],
        child: const MaterialApp(home: Scaffold(body: MiniPlayer())),
      ),
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(MiniPlayer)),
    );
    final media = MediaItem(title: 'Seek on phone', localPath: '/phone.mp4');
    await repository.saveMedia([media]);
    await container.read(libraryProvider.notifier).load();
    container.read(queueProvider.notifier).start([media.id], shuffle: false);
    await tester.pump();

    expect(find.byType(Slider), findsNothing);
    expect(engine.seeks, isEmpty);
    expect(tester.takeException(), isNull);
  });
}
