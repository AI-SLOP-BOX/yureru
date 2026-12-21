import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yureru/presentation/widgets/video_scrub_preview.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'native scrub preview coalesces drag updates to the latest time',
    (tester) async {
      const channel = MethodChannel('yureru/scrub_preview');
      final requestedPositions = <int>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            final args = Map<String, Object?>.from(call.arguments as Map);
            final positionMs = (args['positionMs'] as num).toInt();
            requestedPositions.add(positionMs);
            return {
              'image': Uint8List.fromList([0, 0, 0, 255]),
              'positionMs': positionMs,
            };
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final preview = VideoScrubPreviewController();
      addTearDown(preview.dispose);
      await preview.begin('/tmp/scrub-preview.mp4', Duration.zero);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1));

      preview.update(const Duration(seconds: 1));
      preview.update(const Duration(seconds: 8));
      await tester.pump(const Duration(milliseconds: 151));
      await tester.pump();

      expect(requestedPositions, contains(8000));
      expect(requestedPositions, isNot(contains(1000)));
      expect(preview.frameReady, isTrue);

      preview.finish();
      await tester.pump(const Duration(milliseconds: 181));
      expect(preview.active, isFalse);
    },
    skip: !Platform.isMacOS,
  );
}
