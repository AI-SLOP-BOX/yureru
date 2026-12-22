import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yureru/app_state.dart';
import 'package:yureru/playback/audio_effects.dart';
import 'package:yureru/playback/audio_effects_model.dart';
import 'package:yureru/playback/fake_engine.dart';

class _DelayedEffectsEngine extends FakePlaybackEngine {
  final applied = <AudioEffectsSettings>[];
  Completer<void>? nextGate;
  Completer<void>? nextStarted;

  @override
  bool get supportsAudioEffects => true;

  @override
  Future<void> setAudioEffects(AudioEffectsSettings settings) async {
    applied.add(settings);
    final gate = nextGate;
    if (gate != null) {
      nextGate = null;
      nextStarted?.complete();
      await gate.future;
    }
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'queued drag updates skip stale effects and persist the latest value',
    () async {
      final engine = _DelayedEffectsEngine();
      final container = ProviderContainer(
        overrides: [engineProvider.overrideWithValue(engine)],
      );
      addTearDown(container.dispose);
      final notifier = container.read(audioEffectsProvider.notifier);
      await notifier.ready;

      final gate = Completer<void>();
      final started = Completer<void>();
      engine.nextGate = gate;
      engine.nextStarted = started;
      final first = notifier.update(
        const AudioEffectsSettings(stereoWidth: 0.1),
      );
      await started.future;
      final stale = notifier.update(
        const AudioEffectsSettings(stereoWidth: 0.2),
      );
      final latest = notifier.update(
        const AudioEffectsSettings(stereoWidth: 0.3),
      );

      gate.complete();
      await Future.wait([first, stale, latest]);

      expect(engine.applied.map((value) => value.stereoWidth), [0, 0.1, 0.3]);
      final prefs = await SharedPreferences.getInstance();
      final saved = AudioEffectsSettings.fromJson(
        jsonDecode(prefs.getString(AudioEffectsNotifier.preferenceKey)!),
      );
      expect(saved.stereoWidth, 0.3);
    },
  );
}
