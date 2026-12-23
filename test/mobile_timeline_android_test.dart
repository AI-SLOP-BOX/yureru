import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yureru/app_state.dart';
import 'package:yureru/playback/fake_engine.dart';
import 'package:yureru/playback/playback_controller.dart';
import 'package:yureru/presentation/widgets/player_controls.dart';
import 'package:yureru/presentation/widgets/video_scrub_preview.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'Android timeline previews video during drag and seeks on release',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      const previewChannel = MethodChannel('yureru/scrub_preview');
      final previewPositions = <int>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(previewChannel, (call) async {
            final args = Map<String, Object?>.from(call.arguments as Map);
            final positionMs = (args['positionMs'] as num).toInt();
            previewPositions.add(positionMs);
            return {
              'image': Uint8List.fromList([0, 0, 0, 255]),
              'positionMs': positionMs,
            };
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(previewChannel, null);
      });

      final engine = FakePlaybackEngine();
      await engine.play();
      final preview = VideoScrubPreviewController(
        forceAndroidFramePreview: true,
      );
      addTearDown(preview.dispose);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [engineProvider.overrideWithValue(engine)],
          child: MaterialApp(
            home: Consumer(
              builder: (context, ref, _) => Scaffold(
                body: MobileTimeline(
                  engine: engine,
                  ctl: ref.read(playbackControllerProvider),
                  preview: preview,
                  previewSource: '/tmp/android-preview.mp4',
                ),
              ),
            ),
          ),
        ),
      );

      final slider = find.byType(Slider);
      final bounds = tester.getRect(slider);
      final start = Offset(bounds.left + 30, bounds.center.dy);
      final gesture = await tester.startGesture(start);
      await gesture.moveTo(
        Offset(bounds.left + bounds.width * 0.65, bounds.center.dy),
      );
      await tester.pump(const Duration(milliseconds: 60));
      await tester.pump();

      expect(previewPositions, isNotEmpty);
      expect(preview.frameReady, isTrue);
      expect(engine.seeks, isEmpty);
      expect(engine.snapshot.isPlaying, isTrue);
      expect(engine.pauseCalls, 0);

      await gesture.up();
      await tester.pump();
      expect(engine.seeks, hasLength(1));
      expect(engine.seeks.single.inSeconds, greaterThan(50));
      expect(engine.snapshot.isPlaying, isTrue);
      expect(engine.pauseCalls, 0);
    },
  );
}
