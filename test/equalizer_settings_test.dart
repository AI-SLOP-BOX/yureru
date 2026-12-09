import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yureru/app_state.dart';
import 'package:yureru/playback/equalizer_settings.dart';
import 'package:yureru/playback/fake_engine.dart';
import 'package:yureru/presentation/i18n.dart';
import 'package:yureru/presentation/screens/equalizer_screen.dart';

class _EqualizerEngine extends FakePlaybackEngine {
  List<double>? applied;

  @override
  bool get supportsEqualizer => true;

  @override
  Future<void> setEqualizerGains(List<double> gains) async {
    applied = gains;
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('equalizer curve is saved and applied to the engine', (
    tester,
  ) async {
    final engine = _EqualizerEngine();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          engineProvider.overrideWithValue(engine),
          activeLanguageCodeProvider.overrideWithValue('ja'),
        ],
        child: const MaterialApp(home: EqualizerScreen()),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();

    await tester.tap(find.text('低音強め'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();

    final prefs = await SharedPreferences.getInstance();
    final saved =
        jsonDecode(prefs.getString(EqualizerNotifier.preferenceKey)!)
            as Map<String, dynamic>;
    expect(saved['gains'], [6, 4, 0, 1, 2]);
    expect(saved['enabled'], isTrue);
    expect(engine.applied, [6, 4, 0, 1, 2]);
    expect(tester.takeException(), isNull);
  });
}
