import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app_state.dart';
import '../../playback/equalizer_settings.dart';
import '../../playback/audio_effects_model.dart';
import '../i18n.dart';
import '../theme.dart';
import '../widgets/semantics_safe_slider.dart';

/// Persistent five-band equalizer settings.
class EqualizerScreen extends ConsumerWidget {
  const EqualizerScreen({super.key});

  static const _presetKeys = {
    'flat': 'equalizer_flat',
    'bass': 'equalizer_bass',
    'vocal': 'equalizer_vocal',
    'treble': 'equalizer_treble',
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(equalizerProvider);
    final effectsState = ref.watch(audioEffectsProvider);
    final supports = ref.watch(engineProvider).supportsEqualizer;
    final supportsEffects = ref.watch(engineProvider).supportsAudioEffects;
    final settings = state.valueOrNull ?? const EqualizerSettings();
    final effects = effectsState.valueOrNull ?? const AudioEffectsSettings();

    Future<void> update(EqualizerSettings next) =>
        ref.read(equalizerProvider.notifier).update(next);

    return Scaffold(
      appBar: AppBar(title: Text(ref.tr('audio_settings_title'))),
      body: ListView(
        children: [
          SwitchListTile.adaptive(
            value: settings.enabled,
            title: Text(ref.tr('equalizer_enabled')),
            subtitle: Text(
              supports
                  ? ref.tr('equalizer_desc')
                  : ref.tr('equalizer_unsupported'),
            ),
            onChanged: supports
                ? (value) =>
                      unawaited(update(settings.copyWith(enabled: value)))
                : null,
          ),
          if (supports) ...[
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Text(
                ref.tr('equalizer_preset'),
                style: Theme.of(context).textTheme.titleSmall,
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Wrap(
                spacing: 8,
                children: [
                  for (final entry in EqualizerSettings.presets.entries)
                    ChoiceChip(
                      label: Text(ref.tr(_presetKeys[entry.key] ?? entry.key)),
                      selected: settings.preset == entry.key,
                      showCheckmark: false,
                      onSelected: (_) => unawaited(
                        update(
                          settings.copyWith(
                            gains: entry.value,
                            preset: entry.key,
                            enabled: true,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            for (final index in List<int>.generate(
              EqualizerSettings.frequencies.length,
              (i) => i,
            ))
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  children: [
                    SizedBox(
                      width: 56,
                      child: Text(
                        '${EqualizerSettings.frequencies[index]}Hz',
                        style: TextStyle(
                          fontSize: 12,
                          color: themeTextSub(context),
                        ),
                      ),
                    ),
                    Expanded(
                      child: semanticsSafeSlider(
                        Slider(
                          value: settings.gains[index].clamp(
                            EqualizerSettings.minGain,
                            EqualizerSettings.maxGain,
                          ),
                          min: EqualizerSettings.minGain,
                          max: EqualizerSettings.maxGain,
                          divisions: 24,
                          label:
                              '${settings.gains[index].toStringAsFixed(1)} dB',
                          onChanged: (value) => unawaited(
                            update(
                              settings.copyWith(
                                gains: [
                                  for (final i in List<int>.generate(
                                    EqualizerSettings.frequencies.length,
                                    (index) => index,
                                  ))
                                    i == index ? value : settings.gains[i],
                                ],
                                preset: 'custom',
                                enabled: true,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    SizedBox(
                      width: 56,
                      child: Text(
                        '${settings.gains[index].toStringAsFixed(1)}dB',
                        textAlign: TextAlign.end,
                        style: TextStyle(
                          fontSize: 12,
                          color: themeTextSub(context),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.all(16),
              child: Align(
                alignment: Alignment.centerLeft,
                child: FilledButton.tonalIcon(
                  onPressed: () => unawaited(
                    update(
                      settings.copyWith(
                        gains: EqualizerSettings.presets['flat']!,
                        preset: 'flat',
                      ),
                    ),
                  ),
                  icon: const Icon(Icons.restart_alt_rounded),
                  label: Text(ref.tr('equalizer_reset')),
                ),
              ),
            ),
          ],
          const Divider(height: 24),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Text(
              ref.tr('audio_space_title'),
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Text(
              ref.tr('audio_space_desc'),
              style: TextStyle(color: themeTextSub(context)),
            ),
          ),
          if (supportsEffects) ...[
            _AudioEffectSlider(
              title: ref.tr('audio_stereo_width'),
              value: effects.stereoWidth,
              min: -0.5,
              max: 0.5,
              divisions: 20,
              label: '${(effects.stereoWidth * 100).round()}%',
              onChanged: (value) => unawaited(
                ref
                    .read(audioEffectsProvider.notifier)
                    .update(effects.copyWith(stereoWidth: value)),
              ),
            ),
            _AudioEffectSlider(
              title: ref.tr('audio_headphone_crossfeed'),
              value: effects.headphoneCrossfeed,
              min: 0,
              max: 1,
              divisions: 20,
              label: '${(effects.headphoneCrossfeed * 100).round()}%',
              onChanged: (value) => unawaited(
                ref
                    .read(audioEffectsProvider.notifier)
                    .update(effects.copyWith(headphoneCrossfeed: value)),
              ),
            ),
            _AudioEffectSlider(
              title: ref.tr('audio_balance'),
              value: effects.balance,
              min: -1,
              max: 1,
              divisions: 40,
              label: effects.balance.abs() < 0.025
                  ? ref.tr('audio_center')
                  : '${effects.balance < 0 ? ref.tr('audio_left') : ref.tr('audio_right')} '
                        '${(effects.balance.abs() * 100).round()}%',
              onChanged: (value) => unawaited(
                ref
                    .read(audioEffectsProvider.notifier)
                    .update(effects.copyWith(balance: value)),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: effects.isFlat
                      ? null
                      : () => unawaited(
                          ref
                              .read(audioEffectsProvider.notifier)
                              .update(const AudioEffectsSettings()),
                        ),
                  icon: const Icon(Icons.restart_alt_rounded),
                  label: Text(ref.tr('audio_effects_reset')),
                ),
              ),
            ),
          ] else
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(ref.tr('equalizer_unsupported')),
            ),
        ],
      ),
    );
  }
}

class _AudioEffectSlider extends StatelessWidget {
  const _AudioEffectSlider({
    required this.title,
    required this.value,
    required this.min,
    required this.max,
    required this.divisions,
    required this.label,
    required this.onChanged,
  });

  final String title;
  final double value;
  final double min;
  final double max;
  final int divisions;
  final String label;
  final ValueChanged<double> onChanged;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: Text(title)),
            Text(label, style: TextStyle(color: themeTextSub(context))),
          ],
        ),
        semanticsSafeSlider(
          Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            divisions: divisions,
            onChanged: onChanged,
          ),
        ),
      ],
    ),
  );
}
