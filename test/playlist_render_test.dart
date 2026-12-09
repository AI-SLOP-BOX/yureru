import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yureru/app_state.dart';
import 'package:yureru/data/store.dart';
import 'package:yureru/playback/fake_engine.dart';
import 'package:yureru/presentation/i18n.dart';
import 'package:yureru/presentation/screens/playlists_screen.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  testWidgets('playlist row renders', (tester) async {
    tester.view.physicalSize = const Size(900, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          engineProvider.overrideWithValue(FakePlaybackEngine()),
          repositoryProvider.overrideWithValue(InMemoryLibraryRepository()),
          activeLanguageCodeProvider.overrideWithValue('ja'),
        ],
        child: const MaterialApp(home: Scaffold(body: PlaylistsScreen())),
      ),
    );
    final c = ProviderScope.containerOf(tester.element(find.byType(Scaffold)));
    await c.read(libraryProvider.notifier).createPlaylist('Zeta');
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    expect(find.text('Zeta'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
