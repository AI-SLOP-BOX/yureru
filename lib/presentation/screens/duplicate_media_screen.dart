import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app_state.dart';
import '../../data/media_fingerprint.dart';
import '../../domain/models.dart';
import '../i18n.dart';

/// Candidate groups use matching title, artist and (when both are known)
/// duration. They are suggestions only; every removal is explicit.
List<List<MediaItem>> findPossibleDuplicates(Iterable<MediaItem> source) {
  final groups = <String, List<MediaItem>>{};
  for (final item in source.where((item) => !item.isTemporary)) {
    final title = item.title.trim().toLowerCase().replaceAll(
      RegExp(r'\s+'),
      ' ',
    );
    if (title.isEmpty) continue;
    final artist = (item.artist ?? '').trim().toLowerCase().replaceAll(
      RegExp(r'\s+'),
      ' ',
    );
    groups.putIfAbsent('$title\u0000$artist', () => []).add(item);
  }
  final result = <List<MediaItem>>[];
  for (final candidates in groups.values.where((group) => group.length > 1)) {
    final remaining = [...candidates];
    while (remaining.isNotEmpty) {
      final first = remaining.removeAt(0);
      final group = <MediaItem>[first];
      for (final candidate in [...remaining]) {
        final a = first.durationMs;
        final b = candidate.durationMs;
        if (a == null || b == null || (a - b).abs() <= 3000) {
          group.add(candidate);
          remaining.remove(candidate);
        }
      }
      if (group.length > 1) result.add(group);
    }
  }
  return result;
}

Future<List<List<MediaItem>>> findPossibleDuplicatesAsync(
  Iterable<MediaItem> source,
) async {
  final items = source.where((item) => !item.isTemporary).toList();
  final parent = List<int>.generate(items.length, (index) => index);
  int root(int index) {
    if (parent[index] != index) parent[index] = root(parent[index]);
    return parent[index];
  }

  void join(int a, int b) {
    final rootA = root(a);
    final rootB = root(b);
    if (rootA != rootB) parent[rootB] = rootA;
  }

  final bySize = <int, List<int>>{};
  final missingSize = <int>[];
  for (var index = 0; index < items.length; index++) {
    final size = await mediaItemFileSize(items[index]);
    if (size == null) {
      missingSize.add(index);
    } else {
      bySize.putIfAbsent(size, () => []).add(index);
    }
  }
  final firstByHash = <String, int>{};
  // A missing file can still be compared using the fingerprint saved when it
  // was in the library. Seed these first so a present copy is matched even
  // when it is the only reachable file of that size.
  for (final index in missingSize) {
    final hash = items[index].contentHash;
    if (hash == null) continue;
    final first = firstByHash.putIfAbsent(hash, () => index);
    join(first, index);
  }
  for (final bucket in bySize.values.where((indices) => indices.length > 1)) {
    for (final index in bucket) {
      final hash = await mediaItemContentHash(items[index]);
      if (hash == null) continue;
      final first = firstByHash.putIfAbsent(hash, () => index);
      join(first, index);
    }
  }
  final indexById = {for (var i = 0; i < items.length; i++) items[i].id: i};
  for (final group in findPossibleDuplicates(items)) {
    final indices = group
        .map((item) => indexById[item.id])
        .whereType<int>()
        .toList();
    if (indices.length < 2) continue;
    for (final index in indices.skip(1)) {
      join(indices.first, index);
    }
  }

  final groups = <int, List<MediaItem>>{};
  for (var index = 0; index < items.length; index++) {
    groups.putIfAbsent(root(index), () => []).add(items[index]);
  }
  final result = groups.values.where((group) => group.length > 1).toList();
  result.sort((a, b) => a.first.title.compareTo(b.first.title));
  return result;
}

class DuplicateMediaScreen extends ConsumerStatefulWidget {
  const DuplicateMediaScreen({super.key});

  @override
  ConsumerState<DuplicateMediaScreen> createState() =>
      _DuplicateMediaScreenState();
}

class _DuplicateMediaScreenState extends ConsumerState<DuplicateMediaScreen> {
  bool _removing = false;
  String? _groupsSignature;
  Future<List<List<MediaItem>>>? _groupsFuture;

  Future<List<List<MediaItem>>> _groupsFor(List<MediaItem> media) {
    final signature = jsonEncode([
      for (final item in media)
        [
          item.id,
          item.title,
          item.artist,
          item.durationMs,
          item.localPath,
          item.sourcePath,
          item.contentHash,
          item.contentSize,
        ],
    ]);
    if (_groupsFuture == null || signature != _groupsSignature) {
      _groupsSignature = signature;
      _groupsFuture = findPossibleDuplicatesAsync(media);
    }
    return _groupsFuture!;
  }

  Future<void> _remove(
    BuildContext context,
    MediaItem item,
    List<String> duplicateIds,
  ) async {
    if (_removing) return;
    setState(() => _removing = true);
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(ref.tr('remove_duplicate')),
          content: Text(
            '${ref.tr('remove_media_confirm').replaceAll('{title}', item.title)}\n\n'
            '${item.localPath}\n\n'
            '${_duplicateProperties(ref, item)}\n\n'
            '${ref.tr('duplicate_keep_one')}',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(ref.tr('cancel')),
            ),
            FilledButton.tonal(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(ref.tr('remove_from_library')),
            ),
          ],
        ),
      );
      if (confirmed == true && context.mounted) {
        final liveIds = ref
            .read(libraryProvider)
            .savedMedia
            .where((media) => duplicateIds.contains(media.id))
            .map((media) => media.id)
            .toSet();
        // Re-check the current group before removal. A stale card or a second
        // queued tap can never remove the final surviving item.
        if (liveIds.length > 1 && liveIds.contains(item.id)) {
          await ref.read(libraryProvider.notifier).removeMedia(item.id);
        }
      }
    } finally {
      if (mounted) setState(() => _removing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final media = ref.watch(libraryProvider).savedMedia;
    return Scaffold(
      appBar: AppBar(title: Text(ref.tr('possible_duplicates'))),
      body: FutureBuilder<List<List<MediaItem>>>(
        future: _groupsFor(media),
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          final groups = snapshot.data ?? const <List<MediaItem>>[];
          if (groups.isEmpty) {
            return Center(child: Text(ref.tr('no_possible_duplicates')));
          }
          return ListView.builder(
            padding: const EdgeInsets.all(16),
            itemCount: groups.length,
            itemBuilder: (context, index) {
              final group = groups[index];
              return Card(
                margin: const EdgeInsets.only(bottom: 12),
                child: Column(
                  children: [
                    ListTile(
                      leading: const Icon(Icons.copy_all_rounded),
                      title: Text(group.first.title),
                      subtitle: Text(
                        '${group.first.artist?.trim().isNotEmpty == true ? group.first.artist : ref.tr('unknown_artist')} · ${ref.tracksCount(group.length)}',
                      ),
                    ),
                    for (final item in group)
                      _DuplicateMediaEntry(
                        item: item,
                        removing: _removing,
                        onRemove: () => _remove(
                          context,
                          item,
                          group.map((candidate) => candidate.id).toList(),
                        ),
                      ),
                  ],
                ),
              );
            },
          );
        },
      ),
    );
  }
}

class _DuplicateMediaEntry extends ConsumerWidget {
  const _DuplicateMediaEntry({
    required this.item,
    required this.removing,
    required this.onRemove,
  });

  final MediaItem item;
  final bool removing;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border.all(color: Theme.of(context).dividerColor),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      item.localPath.split(RegExp(r'[/\\]')).last,
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                  ),
                  IconButton(
                    tooltip: ref.tr('remove_duplicate'),
                    onPressed: removing ? null : onRemove,
                    icon: const Icon(Icons.delete_outline_rounded),
                  ),
                ],
              ),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  _DuplicateFlag(
                    label: ref.tr('duplicate_lyrics'),
                    present: item.lyricsPath?.isNotEmpty == true,
                  ),
                  _DuplicateFlag(
                    label: ref.tr('duplicate_translation'),
                    present: item.translatedLyricsPath != null,
                  ),
                  _DuplicateFlag(
                    label: ref.tr('duplicate_video_lyrics'),
                    present: item.videoLyricsPath?.isNotEmpty == true,
                  ),
                  _DuplicateFlag(
                    label: ref.tr('duplicate_artwork_lyrics'),
                    present: item.artworkLyricsPath?.isNotEmpty == true,
                  ),
                  _DuplicateFlag(
                    label: ref.tr('duplicate_thumbnail'),
                    present: item.thumbnailPath != null,
                  ),
                  _DuplicateFlag(
                    label: ref.tr('duplicate_artwork'),
                    present: item.artworkPath != null,
                  ),
                  _DuplicateFlag(
                    label: ref.tr('duplicate_favorite'),
                    present: item.isFavorite,
                  ),
                  if (item.artworkAudioMediaId != null ||
                      item.artworkAudioPath != null)
                    _DuplicateFlag(
                      label: ref.tr('duplicate_audio_source'),
                      present: true,
                    ),
                  _DuplicateFlag(
                    label: item.origin == 'referenced'
                        ? ref.tr('referenced_video')
                        : ref.tr('duplicate_copied'),
                    present: true,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                _duplicateProperties(ref, item),
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 4),
              SelectableText(
                item.localPath,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
              SelectableText(
                '${ref.tr('duplicate_id')}: ${item.id}',
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DuplicateFlag extends StatelessWidget {
  const _DuplicateFlag({required this.label, required this.present});

  final String label;
  final bool present;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Chip(
      avatar: Icon(
        present ? Icons.check_circle_outline : Icons.remove_circle_outline,
        size: 16,
        color: present ? colors.primary : colors.onSurfaceVariant,
      ),
      label: Text(label),
      visualDensity: VisualDensity.compact,
      padding: EdgeInsets.zero,
    );
  }
}

String _duplicateProperties(WidgetRef ref, MediaItem item) {
  final duration = item.durationMs == null
      ? ref.tr('duplicate_unknown_duration')
      : '${item.durationMs! ~/ 60000}:${((item.durationMs! ~/ 1000) % 60).toString().padLeft(2, '0')}';
  final lastPlayed = item.lastPlayedAt == null
      ? ref.tr('duplicate_never_played')
      : '${item.lastPlayedAt!.year}-${item.lastPlayedAt!.month.toString().padLeft(2, '0')}-${item.lastPlayedAt!.day.toString().padLeft(2, '0')}';
  final size = item.contentSize == null
      ? ref.tr('duplicate_unknown_size')
      : _formatDuplicateSize(item.contentSize!);
  return '${ref.tr('duplicate_duration')}: $duration  ·  '
      '${ref.tr('duplicate_plays')}: ${item.playCount}  ·  '
      '${ref.tr('duplicate_size')}: $size  ·  '
      '${ref.tr('duplicate_last_played')}: $lastPlayed  ·  '
      '${ref.tr('duplicate_created')}: ${item.createdAt.year}-${item.createdAt.month.toString().padLeft(2, '0')}-${item.createdAt.day.toString().padLeft(2, '0')}';
}

String _formatDuplicateSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}
