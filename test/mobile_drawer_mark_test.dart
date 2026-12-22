import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yureru/app_state.dart';
import 'package:yureru/data/store.dart';
import 'package:yureru/playback/fake_engine.dart';
import 'package:yureru/presentation/i18n.dart';
import 'package:yureru/presentation/theme.dart';
import 'package:yureru/presentation/widgets/top_bar.dart';

class _DrawerTestLibrary extends LibraryNotifier {
  _DrawerTestLibrary(super.repo);
}

void main() {
  testWidgets('phone Y mark rotates while its drawer is open', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    var drawerOpen = false;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeLanguageCodeProvider.overrideWithValue('ja'),
          repositoryProvider.overrideWithValue(InMemoryLibraryRepository()),
          libraryProvider.overrideWith(
            (ref) => _DrawerTestLibrary(ref.read(repositoryProvider)),
          ),
          engineProvider.overrideWithValue(FakePlaybackEngine()),
        ],
        child: MaterialApp(
          theme: yureruTheme(),
          home: StatefulBuilder(
            builder: (context, setState) => Scaffold(
              drawer: const Drawer(child: SizedBox.expand()),
              onDrawerChanged: (open) => setState(() => drawerOpen = open),
              body: TopBar(
                onOpenSearch: () {},
                onSubmitSearch: (_) {},
                sidebarRevealed: drawerOpen,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final toggle = find.byKey(const ValueKey('mobile-drawer-toggle'));
    expect(toggle, findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();

    final rotation = tester.widget<AnimatedRotation>(
      find.descendant(of: toggle, matching: find.byType(AnimatedRotation)),
    );
    expect(drawerOpen, isTrue);
    expect(rotation.turns, 0.5);
    expect(tester.takeException(), isNull);
  });
}
