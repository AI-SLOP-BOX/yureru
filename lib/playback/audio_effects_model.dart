import 'package:flutter/foundation.dart';

/// Optional stereo processing. This is a headphone listening aid, not an HRTF
/// renderer or Dolby Atmos decoder.
///
/// `stereoWidth` changes the mid/side ratio and `headphoneCrossfeed` blends a
/// small amount of the opposite channel to reduce hard-panned headphone audio.
/// This is a headphone listening aid, not an HRTF renderer or Dolby Atmos.
@immutable
class AudioEffectsSettings {
  const AudioEffectsSettings({
    this.stereoWidth = 0,
    this.headphoneCrossfeed = 0,
    this.balance = 0,
  });

  final double stereoWidth;
  final double headphoneCrossfeed;
  final double balance;

  bool get isFlat =>
      stereoWidth.abs() < 0.005 &&
      headphoneCrossfeed.abs() < 0.005 &&
      balance.abs() < 0.005;

  AudioEffectsSettings copyWith({
    double? stereoWidth,
    double? headphoneCrossfeed,
    double? balance,
  }) => AudioEffectsSettings(
    stereoWidth: stereoWidth ?? this.stereoWidth,
    headphoneCrossfeed: headphoneCrossfeed ?? this.headphoneCrossfeed,
    balance: balance ?? this.balance,
  );

  Map<String, Object> toJson() => {
    'stereoWidth': stereoWidth,
    'headphoneCrossfeed': headphoneCrossfeed,
    'balance': balance,
  };

  factory AudioEffectsSettings.fromJson(Object? value) {
    if (value is! Map) return const AudioEffectsSettings();
    double read(String key, double fallback) {
      final raw = value[key];
      return raw is num ? raw.toDouble() : fallback;
    }

    return AudioEffectsSettings(
      stereoWidth: read('stereoWidth', 0).clamp(-0.5, 0.5).toDouble(),
      headphoneCrossfeed: read('headphoneCrossfeed', 0).clamp(0, 1).toDouble(),
      balance: read('balance', 0).clamp(-1, 1).toDouble(),
    );
  }
}
