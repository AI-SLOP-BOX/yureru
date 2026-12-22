import 'package:flutter_test/flutter_test.dart';
import 'package:yureru/playback/audio_effects_model.dart';

void main() {
  group('AudioEffectsSettings', () {
    test('round trips spatial and balance preferences', () {
      const settings = AudioEffectsSettings(
        stereoWidth: 0.25,
        headphoneCrossfeed: 0.4,
        balance: -0.2,
      );

      final restored = AudioEffectsSettings.fromJson(settings.toJson());
      expect(restored.stereoWidth, settings.stereoWidth);
      expect(restored.headphoneCrossfeed, settings.headphoneCrossfeed);
      expect(restored.balance, settings.balance);
    });

    test('clamps malformed values to supported ranges', () {
      final settings = AudioEffectsSettings.fromJson({
        'stereoWidth': 4,
        'headphoneCrossfeed': -1,
        'balance': -3,
      });

      expect(settings.stereoWidth, 0.5);
      expect(settings.headphoneCrossfeed, 0);
      expect(settings.balance, -1);
    });

    test('defaults to bit-perfect flat processing', () {
      expect(const AudioEffectsSettings().isFlat, isTrue);
      expect(AudioEffectsSettings.fromJson(null).isFlat, isTrue);
    });
  });
}
