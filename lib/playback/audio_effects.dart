import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'audio_effects_model.dart';
import 'playback_engine.dart';

class AudioEffectsNotifier
    extends StateNotifier<AsyncValue<AudioEffectsSettings>> {
  AudioEffectsNotifier(this.engine) : super(const AsyncLoading()) {
    ready = _load();
  }

  static const preferenceKey = 'yureru_audio_effects_v1';
  final PlaybackEngine engine;
  late final Future<void> ready;
  Future<void> _writes = Future<void>.value();
  int _revision = 0;

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final stored = prefs.getString(preferenceKey);
      final settings = AudioEffectsSettings.fromJson(
        stored == null ? null : jsonDecode(stored),
      );
      await engine.setAudioEffects(settings);
      if (mounted) state = AsyncData(settings);
    } catch (error, stack) {
      if (mounted) {
        state = AsyncError<AudioEffectsSettings>(
          error,
          stack,
        ).copyWithPrevious(const AsyncData(AudioEffectsSettings()));
      }
    }
  }

  Future<void> update(AudioEffectsSettings settings) async {
    await ready;
    if (!mounted) return;
    final previous = state.valueOrNull ?? const AudioEffectsSettings();
    final revision = ++_revision;
    state = AsyncData(settings);
    final write = _writes.then((_) async {
      // Coalesce queued drag updates so obsolete filter graphs are never
      // rebuilt after a newer value has reached the controls.
      if (revision != _revision) return;
      await engine.setAudioEffects(settings);
      if (revision != _revision) return;
      final prefs = await SharedPreferences.getInstance();
      if (revision != _revision) return;
      if (!await prefs.setString(
        preferenceKey,
        jsonEncode(settings.toJson()),
      )) {
        throw StateError('Could not save audio effect preferences');
      }
    });
    _writes = write.catchError((Object _) {});
    try {
      await write;
    } catch (error, stack) {
      if (mounted && revision == _revision) {
        state = AsyncError<AudioEffectsSettings>(
          error,
          stack,
        ).copyWithPrevious(AsyncData(previous));
      }
    }
  }
}
