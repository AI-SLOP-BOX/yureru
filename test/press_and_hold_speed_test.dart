import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yureru/app_state.dart';
import 'package:yureru/playback/fake_engine.dart';
import 'package:yureru/presentation/widgets/press_and_hold_speed.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('holding the video applies the configured speed until release', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final engine = FakePlaybackEngine();
    var taps = 0;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [engineProvider.overrideWithValue(engine)],
        child: MaterialApp(
          home: Scaffold(
            body: GestureDetector(
              onTap: () => taps++,
              child: const PressAndHoldSpeedSurface(child: SizedBox.expand()),
            ),
          ),
        ),
      ),
    );

    final gesture = await tester.startGesture(const Offset(195, 420));
    await tester.pump(const Duration(milliseconds: 550));
    await tester.pump();
    expect(engine.rates, [2.0]);
    expect(find.text('2×'), findsOneWidget);

    await gesture.up();
    await tester.pump();
    await tester.pump();
    expect(engine.rates, [2.0, 1.0]);
    expect(find.text('2×'), findsNothing);
    expect(taps, 0);
  });

  testWidgets('a short tap leaves the playback speed unchanged', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final engine = FakePlaybackEngine();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [engineProvider.overrideWithValue(engine)],
        child: const MaterialApp(
          home: Scaffold(
            body: PressAndHoldSpeedSurface(child: SizedBox.expand()),
          ),
        ),
      ),
    );

    final gesture = await tester.startGesture(const Offset(195, 420));
    await tester.pump(const Duration(milliseconds: 150));
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 300));

    expect(engine.rates, isEmpty);
  });
}
