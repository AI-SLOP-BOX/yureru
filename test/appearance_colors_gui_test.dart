import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yureru/app_state.dart';
import 'package:yureru/presentation/i18n.dart';
import 'package:yureru/presentation/screens/appearance_colors_screen.dart';
import 'package:yureru/presentation/theme.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final size in [
    const Size(360, 600),
    const Size(740, 360),
    const Size(1280, 900),
  ]) {
    testWidgets('color palettes and custom picker work at $size', (
      tester,
    ) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [activeLanguageCodeProvider.overrideWithValue('ja')],
          child: MaterialApp(
            theme: yureruTheme(),
            home: const AppearanceColorsScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('色をカスタマイズ'), findsOneWidget);
      expect(find.text('アクセントカラー'), findsOneWidget);

      final container = ProviderScope.containerOf(
        tester.element(find.byType(AppearanceColorsScreen)),
      );
      await tester.tap(find.byTooltip('ブルー').first);
      await tester.pumpAndSettle();
      expect(container.read(appearanceColorsProvider).accent, 0xFF4767B1);

      await tester.tap(find.byTooltip('自由に選ぶ').first);
      await tester.pumpAndSettle();
      expect(find.text('色相'), findsOneWidget);
      expect(find.text('鮮やかさ'), findsOneWidget);
      expect(find.text('明るさ'), findsOneWidget);
      await tester.drag(find.byType(Slider).first, const Offset(96, 0));
      await tester.pumpAndSettle();
      await tester.tap(find.text('完了'));
      await tester.pumpAndSettle();
      expect(
        container.read(appearanceColorsProvider).accent,
        isNot(0xFF4767B1),
      );
      expect(tester.takeException(), isNull);
    });
  }
}
