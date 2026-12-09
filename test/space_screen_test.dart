import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yureru/app_state.dart';
import 'package:yureru/data/store.dart';
import 'package:yureru/domain/models.dart';
import 'package:yureru/playback/fake_engine.dart';
import 'package:yureru/presentation/i18n.dart';
import 'package:yureru/presentation/screens/space_screen.dart';

class _TestLibraryNotifier extends LibraryNotifier {
  _TestLibraryNotifier(super.repo);

  void setMediaForUiTest(List<MediaItem> media) {
    state = LibraryState(media: media, loaded: true);
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<ProviderContainer> pumpScreen(
    WidgetTester tester, {
    ValueChanged<String>? onOpenPlaylist,
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          repositoryProvider.overrideWithValue(InMemoryLibraryRepository()),
          libraryProvider.overrideWith(
            (ref) => _TestLibraryNotifier(ref.read(repositoryProvider)),
          ),
          engineProvider.overrideWithValue(FakePlaybackEngine()),
          activeLanguageCodeProvider.overrideWithValue('ja'),
        ],
        child: MaterialApp(
          home: Scaffold(body: SpaceScreen(onOpenPlaylist: onOpenPlaylist)),
        ),
      ),
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(SpaceScreen)),
    );
    (container.read(libraryProvider.notifier) as _TestLibraryNotifier)
        .setMediaForUiTest([
          MediaItem(id: 'a', title: 'SPACE A', localPath: '/missing/a.mp4'),
          MediaItem(id: 'b', title: 'SPACE B', localPath: '/missing/b.mp4'),
        ]);
    container.read(temporarySpaceProvider.notifier).state = ['a', 'b'];
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    return container;
  }

  testWidgets('space rows can be removed immediately', (tester) async {
    final container = await pumpScreen(tester);
    expect(find.text('SPACE A'), findsOneWidget);
    expect(find.text('SPACE B'), findsOneWidget);

    await tester.tap(find.byTooltip('スペースから削除').first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(find.text('SPACE A'), findsNothing);
    expect(container.read(temporarySpaceProvider), ['b']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('space can be promoted into a playlist', (tester) async {
    String? opened;
    final container = await pumpScreen(
      tester,
      onOpenPlaylist: (id) => opened = id,
    );

    await tester.tap(find.text('再生リストへ昇格'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(find.text('スペースの2曲を新しい再生リストに移動します。スペースは空になります。'), findsOneWidget);

    await tester.tap(find.text('作成'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    final playlists = container.read(libraryProvider).playlists;
    expect(playlists, hasLength(1));
    expect(playlists.single.name, 'スペース');
    expect(playlists.single.mediaIds, ['a', 'b']);
    expect(container.read(temporarySpaceProvider), isEmpty);
    expect(opened, playlists.single.id);
    expect(tester.takeException(), isNull);
  });
}
