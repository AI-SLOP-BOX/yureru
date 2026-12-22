import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app_state.dart';
import 'playback_engine.dart';

/// Five-band equalizer, centered on the usual music bands (Hz).
@immutable
class EqualizerSettings {
  static const frequencies = <int>[60, 230, 900, 3600, 14000];
  static const minGain = -12.0;
  static const maxGain = 12.0;

  const EqualizerSettings({
    this.enabled = false,
    this.gains = const [0, 0, 0, 0, 0],
    this.preset = 'flat',
  });

  final bool enabled;
  final List<double> gains;
  final String preset;

  bool get isFlat => gains.every((gain) => gain.abs() < 0.05);

  EqualizerSettings copyWith({
    bool? enabled,
    List<double>? gains,
    String? preset,
  }) => EqualizerSettings(
    enabled: enabled ?? this.enabled,
    gains: gains ?? this.gains,
    preset: preset ?? this.preset,
  );

  Map<String, Object?> toJson() => {
    'enabled': enabled,
    'gains': gains,
    'preset': preset,
  };

  factory EqualizerSettings.fromJson(Object? value) {
    if (value is! Map) return const EqualizerSettings();
    final rawGains = value['gains'];
    final gains = <double>[];
    if (rawGains is List) {
      for (final gain in rawGains.take(frequencies.length)) {
        if (gain is num) {
          gains.add(gain.toDouble().clamp(minGain, maxGain));
        }
      }
    }
    return EqualizerSettings(
      enabled: value['enabled'] == true,
      gains: [
        ...gains,
        ...List<double>.filled(frequencies.length - gains.length, 0),
      ],
      preset: value['preset'] is String ? value['preset']! as String : 'custom',
    );
  }

  static const presets = <String, List<double>>{
    'flat': [0, 0, 0, 0, 0],
    'bass': [6, 4, 0, 1, 2],
    'vocal': [-1, 1, 4, 3, 0],
    'treble': [-1, 0, 1, 4, 6],
  };
}

final equalizerProvider =
    StateNotifierProvider<EqualizerNotifier, AsyncValue<EqualizerSettings>>(
      (ref) => EqualizerNotifier(ref.watch(engineProvider)),
    );

/// Persists the user's equalizer curve and applies it to the active player.
class EqualizerNotifier extends StateNotifier<AsyncValue<EqualizerSettings>> {
  EqualizerNotifier(this.engine) : super(const AsyncLoading()) {
    ready = _load();
  }

  static const preferenceKey = 'yureru_equalizer_v1';
  final PlaybackEngine engine;
  late final Future<void> ready;
  Future<void> _updateQueue = Future<void>.value();
  int _updateRevision = 0;

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final settings = EqualizerSettings.fromJson(
        prefs.getString(preferenceKey) == null
            ? null
            : jsonDecode(prefs.getString(preferenceKey)!),
      );
      await _apply(settings);
      if (mounted) state = AsyncData(settings);
    } catch (error, stack) {
      if (mounted) {
        state = AsyncError<EqualizerSettings>(
          error,
          stack,
        ).copyWithPrevious(const AsyncData(EqualizerSettings()));
      }
    }
  }

  Future<void> _apply(EqualizerSettings settings) {
    if (!engine.supportsEqualizer) return Future.value();
    return engine.setEqualizerGains(
      settings.enabled ? settings.gains : const [0, 0, 0, 0, 0],
    );
  }

  Future<void> update(EqualizerSettings settings) async {
    await ready;
    final revision = ++_updateRevision;
    state = AsyncData(settings);
    final write = _updateQueue.then((_) async {
      // Slider drags can generate many updates per second. Skip queued values
      // that have already been superseded instead of replaying every old EQ
      // curve through the native filter chain.
      if (revision != _updateRevision) return;
      final prefs = await SharedPreferences.getInstance();
      if (revision != _updateRevision) return;
      if (!await prefs.setString(
        preferenceKey,
        jsonEncode(settings.toJson()),
      )) {
        throw StateError('Could not save equalizer preference');
      }
      if (revision != _updateRevision) return;
      await _apply(settings);
    });
    _updateQueue = write.catchError((Object _) {});
    try {
      await write;
    } catch (error, stack) {
      if (mounted && revision == _updateRevision) {
        state = AsyncError<EqualizerSettings>(
          error,
          stack,
        ).copyWithPrevious(AsyncData(settings));
      }
    }
  }
}
