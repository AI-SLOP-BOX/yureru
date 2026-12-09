import 'dart:io';

import 'package:flutter/material.dart';

import '../../app_state.dart';
import '../../data/lyrics.dart';
import '../../domain/models.dart';
import '../../playback/playback_engine.dart';

/// A visual preview for choosing two timestamps that represent the same
/// musical moment in a video's picture and its artwork audio source.
class SyncPositionEditor extends StatefulWidget {
  const SyncPositionEditor({
    super.key,
    required this.engine,
    required this.media,
    required this.videoPosition,
    required this.artworkPosition,
    required this.artworkAudioPath,
    required this.onPreview,
    required this.tr,
  });

  final PlaybackEngine engine;
  final MediaItem media;
  final TextEditingController videoPosition;
  final TextEditingController artworkPosition;
  final String artworkAudioPath;
  final Future<void> Function(PlayerViewMode mode, bool autoplay) onPreview;
  final String Function(String key) tr;

  @override
  State<SyncPositionEditor> createState() => _SyncPositionEditorState();
}

class _SyncPositionEditorState extends State<SyncPositionEditor> {
  var _mode = PlayerViewMode.media;
  var _loading = true;
  late Future<List<LyricLine>> _lyricsFuture;

  TextEditingController get _position => _mode == PlayerViewMode.media
      ? widget.videoPosition
      : widget.artworkPosition;

  @override
  void initState() {
    super.initState();
    _lyricsFuture = _loadLyrics();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _loadPreview();
    });
  }

  @override
  void didUpdateWidget(covariant SyncPositionEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.media.id != widget.media.id) {
      _lyricsFuture = _loadLyrics();
    }
  }

  Future<void> _loadPreview() async {
    setState(() => _loading = true);
    try {
      await widget.onPreview(_mode, false);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _switchMode(PlayerViewMode mode) async {
    if (mode == _mode) return;
    final wasPlaying = widget.engine.snapshot.isPlaying;
    setState(() {
      _mode = mode;
      _loading = true;
      _lyricsFuture = _loadLyrics();
    });
    try {
      await widget.onPreview(mode, wasPlaying);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _seekBy(int deltaMs) async {
    final snapshot = widget.engine.snapshot;
    final max = snapshot.duration.inMilliseconds;
    final target = (snapshot.position.inMilliseconds + deltaMs)
        .clamp(0, max > 0 ? max : 1 << 62)
        .toInt();
    await widget.engine.seekTo(Duration(milliseconds: target));
  }

  Future<void> _seekToEnteredPosition() async {
    final target = _parsePosition(_position.text);
    if (target == null) return;
    await widget.engine.seekTo(Duration(milliseconds: target));
  }

  void _useCurrentPosition() {
    _position.text = _formatPosition(
      widget.engine.snapshot.position.inMilliseconds,
    );
    setState(() {});
  }

  String _formatPosition(int milliseconds) {
    final seconds = (milliseconds / 1000).floor();
    final tenths = (milliseconds % 1000) ~/ 100;
    final base =
        '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
    return tenths == 0 ? base : '$base.$tenths';
  }

  int? _parsePosition(String input) {
    final pieces = input.trim().split(':');
    if (pieces.length == 1) {
      final seconds = double.tryParse(pieces.single);
      if (seconds == null || !seconds.isFinite || seconds < 0) return null;
      return (seconds * 1000).round();
    }
    if (pieces.length != 2) return null;
    final minutes = int.tryParse(pieces[0]);
    final seconds = double.tryParse(pieces[1]);
    if (minutes == null || seconds == null || minutes < 0 || seconds < 0) {
      return null;
    }
    return ((minutes * 60 + seconds) * 1000).round();
  }

  String _sourceName(String path) {
    final name = path.split(Platform.pathSeparator).last;
    return name.isEmpty ? path : name;
  }

  Future<List<LyricLine>> _loadLyrics() async {
    final artwork = _mode == PlayerViewMode.image;
    var path = widget.media.lyricsPathForView(artwork: artwork);
    if (path?.isEmpty == true) return const [];
    if (path != null && !await File(path).exists()) path = null;
    if (path == null) {
      final sibling = widget.media.localPath.replaceFirst(
        RegExp(r'\.[^./\\]+$'),
        '.lrc',
      );
      if (await File(sibling).exists()) path = sibling;
    }
    if (path != null) {
      final text = await File(path).readAsString();
      final timed = parseLrc(
        text,
      ).where((line) => line.text.trim().isNotEmpty).toList();
      if (timed.isNotEmpty) return timed;
      return text
          .split(RegExp(r'\r?\n'))
          .map((line) => line.trim())
          .where((line) => line.isNotEmpty)
          .map((line) => LyricLine(time: Duration.zero, text: line))
          .toList();
    }
    final embedded = await widget.engine.readEmbeddedLyrics();
    return parseLrc(
      embedded ?? '',
    ).where((line) => line.text.trim().isNotEmpty).toList();
  }

  Widget _lyricsPreview(PlaybackSnapshot playback) {
    final offset = Duration(
      milliseconds: widget.media.lyricsOffsetForView(
        artwork: _mode == PlayerViewMode.image,
      ),
    );
    return FutureBuilder<List<LyricLine>>(
      future: _lyricsFuture,
      builder: (context, lyricsSnapshot) {
        if (lyricsSnapshot.connectionState == ConnectionState.waiting) {
          return const Center(
            child: SizedBox.square(
              dimension: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          );
        }
        final lines = lyricsSnapshot.data ?? const <LyricLine>[];
        if (lines.isEmpty) {
          return Center(child: Text(widget.tr('lyrics_not_found')));
        }
        final active = activeLyricIndex(
          lines,
          playback.position,
          offset: offset,
        );
        final previous = active > 0 ? lines[active - 1].text : '';
        final current = active >= 0 && active < lines.length
            ? lines[active].text
            : '';
        final next = active + 1 >= 0 && active + 1 < lines.length
            ? lines[active + 1].text
            : (active < 0 ? lines.first.text : '');
        return Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (previous.isNotEmpty)
              Text(
                previous,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text(
                current.isEmpty ? next : current,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(
                  context,
                ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            if (current.isNotEmpty && active + 1 < lines.length)
              Text(
                lines[active + 1].text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
          ],
        );
      },
    );
  }

  String? get _artworkPath =>
      widget.media.artworkPath ?? widget.media.thumbnailPath;

  Widget _picture() {
    if (_mode == PlayerViewMode.media) {
      return ColoredBox(
        color: Colors.black,
        child: AspectRatio(
          aspectRatio: 16 / 9,
          child: widget.engine.buildVideoView(fit: BoxFit.contain),
        ),
      );
    }
    final path = _artworkPath;
    return ColoredBox(
      color: Colors.black,
      child: AspectRatio(
        aspectRatio: 16 / 9,
        child: path == null || !File(path).existsSync()
            ? const Center(
                child: Icon(
                  Icons.album_rounded,
                  color: Colors.white54,
                  size: 54,
                ),
              )
            : Image.file(File(path), fit: BoxFit.contain),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tr = widget.tr;
    final screenWidth = MediaQuery.sizeOf(context).width;
    final dialogWidth = (screenWidth - 64).clamp(240.0, screenWidth);
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 16),
      title: Text(tr('sync_position_editor_title')),
      content: SizedBox(
        width: dialogWidth,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.72,
          ),
          child: SingleChildScrollView(
            child: StreamBuilder<PlaybackSnapshot>(
              stream: widget.engine.snapshots,
              initialData: widget.engine.snapshot,
              builder: (context, snapshot) {
                final playback = snapshot.data ?? const PlaybackSnapshot();
                final durationMs = playback.duration.inMilliseconds;
                final positionMs = playback.position.inMilliseconds;
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: _sourceButton(
                            mode: PlayerViewMode.media,
                            icon: Icons.videocam_rounded,
                            title: tr('sync_preview_video'),
                            subtitle: _sourceName(widget.media.localPath),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _sourceButton(
                            mode: PlayerViewMode.image,
                            icon: Icons.music_note_rounded,
                            title: tr('sync_preview_artwork'),
                            subtitle: _sourceName(widget.artworkAudioPath),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 760),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(12),
                          child: Stack(
                            alignment: Alignment.center,
                            children: [
                              _picture(),
                              if (_loading) const CircularProgressIndicator(),
                            ],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        IconButton.filledTonal(
                          tooltip: tr('sync_back_five_seconds'),
                          onPressed: _loading ? null : () => _seekBy(-5000),
                          icon: const Icon(Icons.replay_5_rounded),
                        ),
                        IconButton(
                          tooltip: playback.isPlaying
                              ? tr('pause')
                              : tr('play'),
                          onPressed: _loading
                              ? null
                              : () => playback.isPlaying
                                    ? widget.engine.pause()
                                    : widget.engine.play(),
                          icon: Icon(
                            playback.isPlaying
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                          ),
                        ),
                        IconButton.filledTonal(
                          tooltip: tr('sync_forward_five_seconds'),
                          onPressed: _loading ? null : () => _seekBy(5000),
                          icon: const Icon(Icons.forward_5_rounded),
                        ),
                        Text(_formatPosition(positionMs)),
                        Expanded(
                          child: Slider(
                            min: 0,
                            max: durationMs > 0 ? durationMs.toDouble() : 1,
                            value: positionMs
                                .clamp(0, durationMs > 0 ? durationMs : 1)
                                .toDouble(),
                            onChanged: (value) {
                              widget.engine.seekTo(
                                Duration(milliseconds: value.round()),
                              );
                            },
                            onChangeEnd: (value) {
                              widget.engine.seekTo(
                                Duration(milliseconds: value.round()),
                              );
                            },
                          ),
                        ),
                        Text(_formatPosition(durationMs)),
                      ],
                    ),
                    const Divider(height: 16),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        tr('sync_preview_current_lyric'),
                        style: Theme.of(context).textTheme.labelLarge,
                      ),
                    ),
                    SizedBox(height: 112, child: _lyricsPreview(playback)),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _position,
                            keyboardType: const TextInputType.numberWithOptions(
                              decimal: true,
                            ),
                            decoration: InputDecoration(
                              labelText: tr(
                                _mode == PlayerViewMode.media
                                    ? 'video_sync_position'
                                    : 'artwork_sync_position',
                              ),
                              hintText: '0:00',
                              border: const OutlineInputBorder(),
                              isDense: true,
                            ),
                            onChanged: (_) => setState(() {}),
                          ),
                        ),
                        const SizedBox(width: 10),
                        OutlinedButton.icon(
                          onPressed: _loading ? null : _useCurrentPosition,
                          icon: const Icon(Icons.my_location_rounded),
                          label: Text(tr('sync_use_current_position')),
                        ),
                      ],
                    ),
                    Builder(
                      builder: (context) {
                        final videoMs = _parsePosition(
                          widget.videoPosition.text,
                        );
                        final artworkMs = _parsePosition(
                          widget.artworkPosition.text,
                        );
                        if (videoMs == null || artworkMs == null) {
                          return const SizedBox.shrink();
                        }
                        final difference = (videoMs - artworkMs) / 1000;
                        final signed = difference > 0
                            ? '+${difference.toStringAsFixed(2)}'
                            : difference.toStringAsFixed(2);
                        return Padding(
                          padding: const EdgeInsets.only(top: 8, bottom: 2),
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: Text(
                              difference == 0
                                  ? tr('sync_sources_aligned')
                                  : tr(
                                      'sync_video_delay_summary',
                                    ).replaceAll('{seconds}', signed),
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                          ),
                        );
                      },
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        onPressed: _loading ? null : _seekToEnteredPosition,
                        icon: const Icon(Icons.near_me_rounded),
                        label: Text(tr('sync_seek_to_entered_position')),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      tr('sync_preview_source_hint'),
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    if (_mode == PlayerViewMode.image)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          widget.artworkAudioPath
                              .split(Platform.pathSeparator)
                              .last,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.labelSmall,
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(tr('done')),
        ),
      ],
    );
  }

  Widget _sourceButton({
    required PlayerViewMode mode,
    required IconData icon,
    required String title,
    required String subtitle,
  }) {
    final selected = _mode == mode;
    final colors = Theme.of(context).colorScheme;
    return OutlinedButton(
      onPressed: _loading ? null : () => _switchMode(mode),
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        backgroundColor: selected ? colors.primaryContainer : null,
        foregroundColor: selected ? colors.onPrimaryContainer : null,
        side: BorderSide(
          color: selected ? colors.primary : colors.outlineVariant,
          width: selected ? 2 : 1,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
      child: Row(
        children: [
          Icon(icon),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelSmall,
                ),
              ],
            ),
          ),
          if (selected) const Icon(Icons.check_circle_rounded, size: 18),
        ],
      ),
    );
  }
}
