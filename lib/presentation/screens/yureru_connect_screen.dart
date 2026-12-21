import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path_provider/path_provider.dart';

import '../../app_state.dart';
import '../../data/importer.dart';
import '../../domain/models.dart';
import '../../playback/playback_controller.dart';
import '../../server/yureru_lan_server.dart';
import '../i18n.dart';
import '../widgets/thumb_image.dart';

enum _RemoteTransferOutcome { complete, partial, failed }

final yureruLanServerProvider = Provider<YureruLanServer>((ref) {
  final server = YureruLanServer(
    () => ref.read(libraryProvider),
    remoteState: (requestUri) {
      final library = ref.read(libraryProvider);
      final queue = ref.read(queueProvider);
      final snapshot = ref.read(engineProvider).snapshot;
      final current = queue.currentId == null
          ? null
          : library.byId(queue.currentId!);
      final code = requestUri.queryParameters['code'] ?? '';
      Uri? imageUrl(MediaItem? item) {
        if (item == null ||
            (item.artworkPath == null && item.thumbnailPath == null)) {
          return null;
        }
        return requestUri.replace(
          path: '/api/v1/media/${Uri.encodeComponent(item.id)}/image',
          queryParameters: {'code': code, 'type': 'artwork'},
        );
      }

      return {
        'current': current == null
            ? null
            : {
                'id': current.id,
                'title': current.title,
                'artist': current.artist,
                'artworkUrl': imageUrl(current)?.toString(),
              },
        'positionMs': snapshot.position.inMilliseconds,
        'durationMs': snapshot.duration.inMilliseconds,
        'playing': snapshot.isPlaying,
        'volume': ref.read(volumeProvider),
        'shuffle': queue.shuffle,
        'repeat': queue.repeat,
        'playlists': [
          for (final playlist in library.playlists)
            {'id': playlist.id, 'name': playlist.name},
        ],
      };
    },
    remoteCommand: (command) async {
      final controller = ref.read(playbackControllerProvider);
      final queue = ref.read(queueProvider.notifier);
      final type = command['type'];
      if (type == 'player.toggle') {
        await controller.toggle();
      } else if (type == 'player.play') {
        if (!controller.engine.snapshot.isPlaying) await controller.toggle();
      } else if (type == 'player.pause') {
        if (controller.engine.snapshot.isPlaying) await controller.toggle();
      } else if (type == 'player.next') {
        await controller.playNext();
      } else if (type == 'player.previous') {
        queue.previous();
        await controller.openCurrent();
      } else if (type == 'player.seek') {
        final ms = command['positionMs'];
        if (ms is num && ms.isFinite && ms >= 0) {
          final duration = controller.engine.snapshot.duration;
          var position = Duration(milliseconds: ms.round());
          if (duration > Duration.zero && position > duration) {
            position = duration;
          }
          await controller.seekTo(position);
        }
      } else if (type == 'player.volume') {
        final value = command['value'];
        if (value is num && value.isFinite) {
          await controller.setVolume(value.toDouble());
        }
      } else if (type == 'player.shuffle') {
        final enabled = command['enabled'];
        if (enabled is bool && enabled != ref.read(queueProvider).shuffle) {
          queue.toggleShuffle();
        }
      } else if (type == 'player.repeat') {
        final mode = command['mode'];
        if (mode is String && {'all', 'one', 'off'}.contains(mode)) {
          queue.setRepeat(mode);
        }
      } else if (type == 'queue.start') {
        final rawIds = command['mediaIds'];
        if (rawIds is! List) return;
        final library = ref.read(libraryProvider);
        final ids = rawIds
            .whereType<String>()
            .where((id) {
              final item = library.byId(id);
              return item != null && !item.isTemporary;
            })
            .take(500)
            .toList(growable: false);
        if (ids.isEmpty) return;
        queue.start(ids, shuffle: false);
        final startIndex = command['startIndex'];
        if (startIndex is num && startIndex.isFinite) {
          queue.jumpTo(startIndex.toInt());
        }
        await controller.openCurrent();
      }
    },
  );
  ref.onDispose(() => unawaited(server.stop()));
  return server;
});

class YureruConnectScreen extends ConsumerStatefulWidget {
  const YureruConnectScreen({super.key});

  @override
  ConsumerState<YureruConnectScreen> createState() =>
      _YureruConnectScreenState();
}

class _YureruConnectScreenState extends ConsumerState<YureruConnectScreen> {
  static const _accessKeyPreference = 'yureru.server.access_key.v1';
  static const _pairingCodePreference = 'yureru.server.pairing_code.v1';
  static const _lastAddressPreference = 'yureru.client.last_address.v1';
  static const _lastCodePreference = 'yureru.client.last_code.v1';
  final _hostController = TextEditingController(text: '47821');
  final _addressController = TextEditingController();
  final _keyController = TextEditingController();
  final _httpClient = HttpClient()
    ..connectionTimeout = const Duration(seconds: 8);
  List<MediaItem> _remoteMedia = const [];
  final Map<String, String> _remoteFileNames = {};
  final Map<String, Map<String, dynamic>> _remoteMetadata = {};
  List<Map<String, dynamic>> _remotePlaylists = const [];
  final Map<String, String> _transferredMediaIdByRemoteId = {};
  final Set<String> _restoredRemotePlaylistKeys = {};
  List<YureruDiscoveredServer> _discoveredServers = const [];
  String? _accessKey;
  String? _pairingCode;
  String? _error;
  bool _connecting = false;
  bool _starting = false;
  bool _discovering = false;
  bool _hasDiscovered = false;
  bool _serverRunning = false;
  String? _transferringMediaId;
  double? _transferProgress;
  bool _transferringAll = false;
  int _bulkTransferDone = 0;
  int _bulkTransferTotal = 0;
  int _bulkTransferFailed = 0;
  int _bulkTransferPartial = 0;

  @override
  void initState() {
    super.initState();
    _serverRunning = ref.read(yureruLanServerProvider).isRunning;
    unawaited(_cleanupAbandonedTransfers());
    unawaited(_loadAccessKey());
    unawaited(_loadLastConnection());
    unawaited(_discoverServers());
  }

  Future<void> _cleanupAbandonedTransfers() async {
    try {
      final tempDir = await getTemporaryDirectory();
      final cutoff = DateTime.now().subtract(const Duration(hours: 24));
      await for (final entity in tempDir.list(followLinks: false)) {
        if (entity is! File ||
            !entity.uri.pathSegments.last.startsWith('yureru-transfer-')) {
          continue;
        }
        try {
          if ((await entity.lastModified()).isBefore(cutoff)) {
            await entity.delete();
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _hostController.dispose();
    _addressController.dispose();
    _keyController.dispose();
    _httpClient.close(force: true);
    super.dispose();
  }

  Future<void> _loadAccessKey() async {
    final preferences = await SharedPreferences.getInstance();
    final random = Random.secure();
    var key = preferences.getString(_accessKeyPreference);
    if (key == null || key.length < 24) {
      key = List.generate(
        32,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      await preferences.setString(_accessKeyPreference, key);
    }
    var code = preferences.getString(_pairingCodePreference);
    if (code == null || !RegExp(r'^\d{6}$').hasMatch(code)) {
      code = List.generate(6, (_) => random.nextInt(10)).join();
      await preferences.setString(_pairingCodePreference, code);
    }
    if (!mounted) return;
    setState(() {
      _accessKey = key;
      _pairingCode = code;
    });
  }

  Future<void> _loadLastConnection() async {
    final preferences = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _addressController.text =
          preferences.getString(_lastAddressPreference) ?? '';
      _keyController.text = preferences.getString(_lastCodePreference) ?? '';
    });
  }

  Future<void> _discoverServers() async {
    if (_discovering) return;
    setState(() => _discovering = true);
    try {
      final servers = await discoverYureruServers();
      if (!mounted) return;
      setState(() {
        _discoveredServers = servers;
        _hasDiscovered = true;
        if (_addressController.text.trim().isEmpty && servers.length == 1) {
          _addressController.text = servers.single.address;
        }
      });
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _discovering = false);
    }
  }

  Future<void> _copyText(String value) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(ref.tr('connect_copied'))));
  }

  Future<void> _toggleServer() async {
    final server = ref.read(yureruLanServerProvider);
    if (server.isRunning) {
      await server.stop();
      if (mounted) setState(() => _serverRunning = false);
      return;
    }
    final port = int.tryParse(_hostController.text.trim());
    final key = _accessKey;
    final code = _pairingCode;
    if (port == null ||
        port < 1024 ||
        port > 65535 ||
        key == null ||
        code == null) {
      setState(() => _error = ref.tr('connect_invalid_port'));
      return;
    }
    setState(() {
      _starting = true;
      _error = null;
    });
    try {
      await server.start(port: port, accessKey: key, pairingCode: code);
      if (mounted) setState(() => _serverRunning = true);
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<bool> _connect() async {
    final rawAddress = _addressController.text.trim();
    final code = _keyController.text.trim();
    var address = rawAddress;
    if (address.isNotEmpty && !address.contains('://')) {
      address = 'http://$address';
    }
    final base = Uri.tryParse(address);
    if (base == null ||
        !{'http', 'https'}.contains(base.scheme) ||
        base.host.isEmpty ||
        !RegExp(r'^\d{6}$').hasMatch(code)) {
      setState(() => _error = ref.tr('connect_invalid_address'));
      return false;
    }
    setState(() {
      _connecting = true;
      _error = null;
    });
    try {
      final uri = base.replace(
        path: '/api/v1/library',
        queryParameters: {'code': code},
      );
      final request = await _httpClient.getUrl(uri);
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final response = await request.close().timeout(
        const Duration(seconds: 12),
      );
      if (response.statusCode != HttpStatus.ok) {
        throw StateError(
          response.statusCode == HttpStatus.unauthorized
              ? ref.tr('connect_auth_failed')
              : response.statusCode == HttpStatus.tooManyRequests
              ? ref.tr('connect_rate_limited')
              : ref.tr('connect_server_error'),
        );
      }
      final decoded = jsonDecode(await response.transform(utf8.decoder).join());
      if (decoded is! Map || decoded['media'] is! List) {
        throw const FormatException('Invalid Yureru server response.');
      }
      final playlists = <Map<String, dynamic>>[
        if (decoded['playlists'] is List)
          for (final entry in decoded['playlists'] as List)
            if (entry is Map &&
                entry['id'] is String &&
                entry['name'] is String)
              Map<String, dynamic>.from(entry),
      ];
      final media = <MediaItem>[];
      for (final entry in decoded['media'] as List) {
        if (entry is! Map) continue;
        final id = entry['id'];
        final streamUrl = entry['streamUrl'];
        if (id is! String || streamUrl is! String) continue;
        final fileName = entry['fileName'];
        if (fileName is String && fileName.trim().isNotEmpty) {
          _remoteFileNames['remote:${base.host}:$id'] = fileName;
        }
        _remoteMetadata['remote:${base.host}:$id'] = Map<String, dynamic>.from(
          entry,
        );
        media.add(
          MediaItem(
            id: 'remote:${base.host}:$id',
            title: entry['title'] as String? ?? '(unknown)',
            artist: entry['artist'] as String?,
            album: entry['album'] as String?,
            localPath: streamUrl,
            durationMs: (entry['durationMs'] as num?)?.toInt(),
            artworkPath: entry['artworkUrl'] as String?,
            thumbnailPath: entry['thumbnailUrl'] as String?,
            origin: 'temporary',
          ),
        );
      }
      if (media.isEmpty) throw StateError(ref.tr('connect_empty_library'));
      ref.read(libraryProvider.notifier).addTemporaryMedia(media);
      if (mounted) {
        setState(() {
          _remoteMedia = media;
          _remotePlaylists = playlists;
          _addressController.text = base.toString().replaceFirst(
            RegExp(r'/$'),
            '',
          );
          _keyController.text = code;
        });
        final preferences = await SharedPreferences.getInstance();
        await preferences.setString(
          _lastAddressPreference,
          _addressController.text,
        );
        await preferences.setString(_lastCodePreference, code);
      }
      return true;
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
      return false;
    } finally {
      if (mounted) setState(() => _connecting = false);
    }
  }

  Future<void> _connectAndMigrate() async {
    final connected = await _connect();
    if (!connected || !mounted) return;
    final media = _remoteMedia
        .where((item) => isSupportedMediaPath(_remoteFileNames[item.id] ?? ''))
        .toList();
    if (media.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(ref.tr('connect_no_media_to_transfer'))),
      );
      return;
    }
    await _confirmTransferAllMedia(media);
  }

  void _playRemote(MediaItem item) {
    ref
        .read(queueProvider.notifier)
        .start(_remoteMedia.map((media) => media.id).toList(), shuffle: false);
    final index = _remoteMedia.indexWhere((media) => media.id == item.id);
    if (index >= 0) ref.read(queueProvider.notifier).jumpTo(index);
    showPlayerView(ref);
    unawaited(ref.read(playbackControllerProvider).openCurrent());
  }

  Future<void> _transferAllRemoteMedia(List<MediaItem> items) async {
    if (_transferringAll || _transferringMediaId != null || items.isEmpty) {
      return;
    }
    setState(() {
      _transferringAll = true;
      _bulkTransferDone = 0;
      _bulkTransferTotal = items.length;
      _bulkTransferFailed = 0;
      _bulkTransferPartial = 0;
      _error = null;
    });
    try {
      for (final item in items) {
        if (!mounted) return;
        final outcome = await _transferRemoteMedia(
          item,
          showResult: false,
          partOfBulk: true,
        ).catchError((Object _) => _RemoteTransferOutcome.failed);
        if (mounted) {
          setState(() {
            _bulkTransferDone++;
            if (outcome == _RemoteTransferOutcome.failed) {
              _bulkTransferFailed++;
            } else if (outcome == _RemoteTransferOutcome.partial) {
              _bulkTransferPartial++;
            }
          });
        }
      }
      if (mounted) {
        final failed = _bulkTransferFailed;
        final restoredPlaylists = await _restoreRemotePlaylists();
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              failed == 0 && _bulkTransferPartial == 0
                  ? ref
                        .tr('connect_transfer_all_complete')
                        .replaceAll('{count}', '$_bulkTransferTotal')
                        .replaceAll('{playlists}', '$restoredPlaylists')
                  : ref
                        .tr(
                          failed > 0 && _bulkTransferPartial > 0
                              ? 'connect_transfer_all_partial_and_failed'
                              : failed > 0
                              ? 'connect_transfer_all_partial'
                              : 'connect_transfer_all_missing_resources',
                        )
                        .replaceAll('{count}', '${_bulkTransferTotal - failed}')
                        .replaceAll('{failed}', '$failed')
                        .replaceAll('{partial}', '$_bulkTransferPartial')
                        .replaceAll('{playlists}', '$restoredPlaylists'),
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _transferringAll = false);
    }
  }

  Future<void> _confirmTransferAllMedia(List<MediaItem> items) async {
    if (items.isEmpty || !mounted) return;
    final knownSizes = items
        .map((item) => _remoteMetadata[item.id]?['contentSize'])
        .whereType<num>()
        .where((size) => size.isFinite && size > 0)
        .map((size) => size.toInt())
        .toList();
    final estimatedBytes = knownSizes.fold<int>(0, (sum, size) => sum + size);
    final estimatedSize = knownSizes.isEmpty
        ? ref.tr('connect_transfer_size_unknown')
        : '${knownSizes.length == items.length ? '' : '≥ '}${ref.tr('connect_transfer_size_about')}${(estimatedBytes / 1000000000).toStringAsFixed(1)} GB';
    final shouldTransfer = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(ref.tr('connect_transfer_all')),
        content: Text(
          ref
              .tr('connect_transfer_all_confirm')
              .replaceAll('{count}', '${items.length}')
              .replaceAll('{size}', estimatedSize),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(ref.tr('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(ref.tr('connect_transfer_start')),
          ),
        ],
      ),
    );
    if (shouldTransfer == true && mounted) {
      await _transferAllRemoteMedia(items);
    }
  }

  Future<int> _restoreRemotePlaylists() async {
    if (_remotePlaylists.isEmpty || _remoteMedia.isEmpty) return 0;
    final sampleId = _remoteMedia.first.id;
    final separator = sampleId.lastIndexOf(':');
    if (separator < 0) return 0;
    final remotePrefix = sampleId.substring(0, separator);
    final library = ref.read(libraryProvider.notifier);
    var restored = 0;
    for (final remotePlaylist in _remotePlaylists) {
      final sourceId = remotePlaylist['id'];
      final name = remotePlaylist['name'];
      if (sourceId is! String || name is! String) continue;
      final key = '$remotePrefix:$sourceId';
      if (_restoredRemotePlaylistKeys.contains(key)) continue;
      final localIds = <String>[];
      final rawIds = remotePlaylist['mediaIds'];
      if (rawIds is List) {
        for (final rawId in rawIds) {
          if (rawId is! String) continue;
          final localId = _transferredMediaIdByRemoteId['$remotePrefix:$rawId'];
          if (localId != null) localIds.add(localId);
        }
      }
      final existingPlaylist = ref
          .read(libraryProvider)
          .playlists
          .where(
            (playlist) =>
                playlist.name == name &&
                playlist.mediaIds.length == localIds.length &&
                playlist.mediaIds.indexed.every(
                  (entry) => entry.$2 == localIds[entry.$1],
                ),
          )
          .firstOrNull;
      if (existingPlaylist != null) {
        _restoredRemotePlaylistKeys.add(key);
        restored++;
        continue;
      }
      final playlist = await library.createPlaylist(name);
      if (localIds.isNotEmpty) {
        await library.addMediaToPlaylist(playlist.id, localIds);
      }
      _restoredRemotePlaylistKeys.add(key);
      restored++;
    }
    return restored;
  }

  Future<_RemoteTransferOutcome> _transferRemoteMedia(
    MediaItem item, {
    bool showResult = true,
    bool partOfBulk = false,
  }) async {
    if ((_transferringAll && !partOfBulk) || _transferringMediaId != null) {
      return _RemoteTransferOutcome.failed;
    }
    final preferences = await SharedPreferences.getInstance();
    final transferMapKey = 'connect.transfer.remote_media.v1.${item.id}';
    final sourceMetadata = _remoteMetadata[item.id];
    final sourceHash = sourceMetadata?['contentHash'];
    final sourceSize = sourceMetadata?['contentSize'];
    final savedLocalId = preferences.getString(transferMapKey);
    if (savedLocalId != null) {
      final savedMedia = ref.read(libraryProvider).byId(savedLocalId);
      if (savedMedia != null) {
        final matchesSource = sourceHash is String && sourceHash.isNotEmpty
            ? savedMedia.contentHash == sourceHash
            : sourceSize is num && sourceSize.isFinite && sourceSize > 0
            ? savedMedia.contentSize == sourceSize.toInt()
            : true;
        try {
          final savedFile = File(savedMedia.localPath);
          if (matchesSource &&
              await savedFile.exists() &&
              await savedFile.length() > 0) {
            _transferredMediaIdByRemoteId[item.id] = savedMedia.id;
            return _RemoteTransferOutcome.complete;
          }
        } catch (_) {}
      }
      await preferences.remove(transferMapKey);
    }
    if (sourceHash is String && sourceHash.isNotEmpty) {
      final existing = ref
          .read(libraryProvider)
          .savedMedia
          .where((media) => media.contentHash == sourceHash)
          .firstOrNull;
      if (existing != null) {
        _transferredMediaIdByRemoteId[item.id] = existing.id;
        await preferences.setString(transferMapKey, existing.id);
        if (mounted && showResult) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                ref
                    .tr('connect_transfer_duplicate')
                    .replaceAll('{title}', item.title),
              ),
            ),
          );
        }
        return _RemoteTransferOutcome.complete;
      }
    }
    final uri = Uri.tryParse(item.localPath);
    if (uri == null || !uri.hasAuthority) {
      return _RemoteTransferOutcome.failed;
    }
    final fileName = _remoteFileNames[item.id] ?? '${item.title}.mp4';
    final safeName = fileName.split(RegExp(r'[/\\]')).last;
    final tempDir = await getTemporaryDirectory();
    final tempFile = File(
      '${tempDir.path}/yureru-transfer-${DateTime.now().microsecondsSinceEpoch}-$safeName',
    );
    String? importedFilePath;
    final downloadedResources = <String, String>{};
    final failedResources = <String>[];
    var registrationHandled = false;
    if (mounted) {
      setState(() {
        _transferringMediaId = item.id;
        _transferProgress = 0;
        _error = null;
      });
    }
    try {
      final request = await _httpClient
          .getUrl(uri)
          .timeout(const Duration(seconds: 15));
      final response = await request.close().timeout(
        const Duration(seconds: 30),
      );
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException('HTTP ${response.statusCode}');
      }
      final totalBytes = response.contentLength;
      var receivedBytes = 0;
      final sink = tempFile.openWrite();
      try {
        await for (final chunk in response) {
          sink.add(chunk);
          receivedBytes += chunk.length;
          if (mounted && totalBytes > 0) {
            setState(() {
              _transferProgress = (receivedBytes / totalBytes).clamp(0, 1);
            });
          }
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      final imported = await VideoImporter().importDownloadedFile(
        tempFile.path,
      );
      if (imported == null) {
        throw const FormatException('Unsupported video file.');
      }
      importedFilePath = imported.localPath;
      final metadata = _remoteMetadata[item.id] ?? const <String, dynamic>{};
      final resourceUrls = metadata['resources'];
      final resourceNames = metadata['resourceNames'];
      if (resourceUrls is Map && resourceNames is Map) {
        final support = await getApplicationSupportDirectory();
        for (final entry in resourceUrls.entries) {
          final kind = entry.key;
          final rawUrl = entry.value;
          if (kind is! String || rawUrl is! String || rawUrl.isEmpty) continue;
          final rawName = resourceNames[kind];
          final originalName = rawName is String ? rawName : '$kind.bin';
          final resourceName = originalName.split(RegExp(r'[/\\]')).last;
          final isSubtitle = kind.startsWith('subtitle_');
          final directoryName = switch (kind) {
            'artwork' => 'yureru_artwork',
            'thumbnail' => 'yureru_thumbnails',
            'lyrics' ||
            'translatedLyrics' ||
            'videoLyrics' ||
            'artworkLyrics' => 'yureru_lyrics',
            'artworkAudio' => 'yureru_audio_sources/${imported.id}',
            _ => null,
          };
          if (!isSubtitle && directoryName == null) continue;
          final directory = isSubtitle
              ? File(imported.localPath).parent
              : Directory('${support.path}/$directoryName');
          await directory.create(recursive: true);
          final subtitleIndex = isSubtitle
              ? int.tryParse(kind.substring('subtitle_'.length)) ?? 0
              : null;
          final mediaName = File(imported.localPath).uri.pathSegments.last;
          final extensionIndex = mediaName.lastIndexOf('.');
          final mediaBaseName = extensionIndex > 0
              ? mediaName.substring(0, extensionIndex)
              : mediaName;
          final extension = resourceName.contains('.')
              ? resourceName.substring(resourceName.lastIndexOf('.'))
              : '.srt';
          final originalMediaName = metadata['fileName'] is String
              ? (metadata['fileName'] as String).split(RegExp(r'[/\\]')).last
              : safeName;
          final originalDot = originalMediaName.lastIndexOf('.');
          final originalMediaBase = originalDot > 0
              ? originalMediaName.substring(0, originalDot)
              : originalMediaName;
          final resourceDot = resourceName.lastIndexOf('.');
          final subtitleBase = resourceDot > 0
              ? resourceName.substring(0, resourceDot)
              : resourceName;
          final languageSuffix =
              isSubtitle &&
                  subtitleBase.toLowerCase().startsWith(
                    '${originalMediaBase.toLowerCase()}.',
                  )
              ? subtitleBase.substring(originalMediaBase.length)
              : '';
          final outputName = subtitleIndex == null
              ? '${imported.id}_${kind}_$resourceName'
              : '$mediaBaseName$languageSuffix${languageSuffix.isEmpty && subtitleIndex > 0 ? '.$subtitleIndex' : ''}$extension';
          final destination = File('${directory.path}/$outputName');
          try {
            final resourceRequest = await _httpClient.getUrl(Uri.parse(rawUrl));
            final resourceResponse = await resourceRequest.close().timeout(
              const Duration(seconds: 30),
            );
            if (resourceResponse.statusCode != HttpStatus.ok) {
              throw HttpException(
                'Could not transfer $kind (HTTP ${resourceResponse.statusCode}).',
              );
            }
            final resourceSink = destination.openWrite();
            try {
              await for (final chunk in resourceResponse) {
                resourceSink.add(chunk);
              }
              await resourceSink.flush();
            } finally {
              await resourceSink.close();
            }
            downloadedResources[kind] = destination.path;
          } catch (_) {
            failedResources.add(kind);
            try {
              if (await destination.exists()) await destination.delete();
            } catch (_) {}
          }
        }
      }
      var viewAvailability = MediaViewAvailability.both;
      final rawAvailability = metadata['viewAvailability'];
      if (rawAvailability is String) {
        viewAvailability = MediaViewAvailability.values.firstWhere(
          (value) => value.name == rawAvailability,
          orElse: () => MediaViewAvailability.both,
        );
      }
      final receivedMedia = imported.copyWith(
        title: metadata['title'] is String
            ? metadata['title'] as String
            : imported.title,
        artist: metadata['artist'] as String?,
        album: metadata['album'] as String?,
        albumArtist: metadata['albumArtist'] as String?,
        trackNumber: (metadata['trackNumber'] as num?)?.toInt(),
        discNumber: (metadata['discNumber'] as num?)?.toInt(),
        durationMs:
            (metadata['durationMs'] as num?)?.toInt() ?? imported.durationMs,
        artworkPath: downloadedResources['artwork'] ?? imported.artworkPath,
        thumbnailPath:
            downloadedResources['thumbnail'] ?? imported.thumbnailPath,
        lyricsPath: downloadedResources['lyrics'],
        translatedLyricsPath: downloadedResources['translatedLyrics'],
        lyricsEditingFinalized:
            metadata['lyricsEditingFinalized'] as bool? ?? false,
        lyricsOffsetMs: (metadata['lyricsOffsetMs'] as num?)?.toInt() ?? 0,
        separateLyricsByView:
            metadata['separateLyricsByView'] as bool? ?? false,
        videoLyricsPath: downloadedResources['videoLyrics'],
        videoLyricsOffsetMs:
            (metadata['videoLyricsOffsetMs'] as num?)?.toInt() ?? 0,
        artworkLyricsPath: downloadedResources['artworkLyrics'],
        artworkLyricsOffsetMs:
            (metadata['artworkLyricsOffsetMs'] as num?)?.toInt() ?? 0,
        artworkLyricsOffsetFollowsVideo:
            metadata['artworkLyricsOffsetFollowsVideo'] as bool? ?? true,
        artworkAudioMediaId: null,
        artworkAudioPath: downloadedResources['artworkAudio'],
        artworkAudioOffsetMs:
            (metadata['artworkAudioOffsetMs'] as num?)?.toInt() ?? 0,
        artworkAudioEndMs:
            (metadata['artworkAudioEndMs'] as num?)?.toInt() ?? 0,
        viewAvailability: viewAvailability,
        viewSyncEnabled: metadata['viewSyncEnabled'] as bool? ?? false,
        videoSyncPositionMs:
            (metadata['videoSyncPositionMs'] as num?)?.toInt() ?? 0,
        artworkSyncPositionMs:
            (metadata['artworkSyncPositionMs'] as num?)?.toInt() ?? 0,
        lyricsButtonHidden: metadata['lyricsButtonHidden'] as bool? ?? false,
      );
      final mapping = await ref.read(libraryProvider.notifier).addMedia([
        receivedMedia,
      ]);
      registrationHandled = true;
      final duplicate = mapping[receivedMedia.id] != receivedMedia.id;
      _transferredMediaIdByRemoteId[item.id] =
          mapping[receivedMedia.id] ?? receivedMedia.id;
      await preferences.setString(
        transferMapKey,
        _transferredMediaIdByRemoteId[item.id]!,
      );
      if (mapping[receivedMedia.id] != receivedMedia.id) {
        for (final path in [importedFilePath, ...downloadedResources.values]) {
          if (await File(path).exists()) {
            await File(path).delete();
          }
        }
      }
      if (mounted && showResult) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              failedResources.isNotEmpty && !duplicate
                  ? ref
                        .tr('connect_transfer_partial')
                        .replaceAll('{title}', item.title)
                        .replaceAll('{count}', '${failedResources.length}')
                  : ref
                        .tr(
                          duplicate
                              ? 'connect_transfer_duplicate'
                              : 'connect_transfer_complete',
                        )
                        .replaceAll('{title}', item.title),
            ),
          ),
        );
      }
    } catch (error) {
      if (mounted && showResult) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$error')));
      }
    } finally {
      if (!registrationHandled) {
        for (final path in [importedFilePath, ...downloadedResources.values]) {
          if (path != null && await File(path).exists()) {
            try {
              await File(path).delete();
            } catch (_) {}
          }
        }
      }
      try {
        if (await tempFile.exists()) await tempFile.delete();
      } catch (_) {}
      if (mounted) {
        setState(() {
          _transferringMediaId = null;
          _transferProgress = null;
        });
      }
    }
    if (!registrationHandled) return _RemoteTransferOutcome.failed;
    return failedResources.isEmpty
        ? _RemoteTransferOutcome.complete
        : _RemoteTransferOutcome.partial;
  }

  @override
  Widget build(BuildContext context) {
    final server = ref.watch(yureruLanServerProvider);
    final addresses = _serverRunning
        ? yureruLanAddresses()
        : Future.value(const <String>[]);
    return Scaffold(
      appBar: AppBar(title: Text(ref.tr('yureru_connect'))),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          Text(
            ref.tr('connect_host_title'),
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const SizedBox(height: 6),
          Text(ref.tr('connect_host_desc')),
          const SizedBox(height: 14),
          Row(
            children: [
              SizedBox(
                width: 140,
                child: TextField(
                  controller: _hostController,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: ref.tr('connect_port'),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              FilledButton.icon(
                onPressed: _starting || _accessKey == null
                    ? null
                    : _toggleServer,
                icon: Icon(
                  _serverRunning ? Icons.stop_rounded : Icons.dns_rounded,
                ),
                label: Text(
                  _starting
                      ? ref.tr('loading')
                      : _serverRunning
                      ? ref.tr('connect_stop_host')
                      : ref.tr('connect_start_host'),
                ),
              ),
            ],
          ),
          if (_serverRunning) ...[
            const SizedBox(height: 12),
            FutureBuilder<List<String>>(
              future: addresses,
              builder: (context, snapshot) {
                final found = snapshot.data ?? const <String>[];
                final urls = found
                    .map(
                      (address) =>
                          'http://$address:${server.port}/remote?code=${_pairingCode ?? ''}',
                    )
                    .toList(growable: false);
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('スマホ用リモコンURL'),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        Expanded(
                          child: SelectableText(
                            urls.isEmpty
                                ? ref.tr('connect_no_address')
                                : urls.join('\n'),
                          ),
                        ),
                        IconButton(
                          tooltip: 'リモコンURLをコピー',
                          onPressed: urls.isEmpty
                              ? null
                              : () => _copyText(urls.join('\n')),
                          icon: const Icon(Icons.copy_rounded),
                        ),
                      ],
                    ),
                  ],
                );
              },
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: SelectableText(
                    '${ref.tr('connect_pairing_code')}: ${_pairingCode ?? ''}',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                IconButton(
                  tooltip: ref.tr('connect_pairing_code'),
                  onPressed: _pairingCode == null
                      ? null
                      : () => _copyText(_pairingCode!),
                  icon: const Icon(Icons.copy_rounded),
                ),
              ],
            ),
            Text(ref.tr('connect_same_network_hint')),
          ],
          const Divider(height: 36),
          Text(
            ref.tr('connect_client_title'),
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const SizedBox(height: 6),
          Text(ref.tr('connect_client_desc')),
          const SizedBox(height: 6),
          Text(
            ref.tr('connect_ownership_hint'),
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 8),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: OutlinedButton.icon(
              onPressed: _discovering ? null : _discoverServers,
              icon: const Icon(Icons.wifi_find_rounded),
              label: Text(
                _discovering
                    ? ref.tr('connect_searching')
                    : ref.tr('connect_find_servers'),
              ),
            ),
          ),
          if (_discoveredServers.isNotEmpty)
            for (final discovered in _discoveredServers)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.dns_outlined),
                title: Text(discovered.name),
                subtitle: Text(discovered.address),
                trailing: const Icon(Icons.arrow_forward_rounded),
                onTap: () {
                  _addressController.text = discovered.address;
                  if (RegExp(r'^\d{6}$').hasMatch(_keyController.text.trim())) {
                    unawaited(_connect());
                  }
                },
              ),
          if (_hasDiscovered && !_discovering && _discoveredServers.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                ref.tr('connect_no_servers_found'),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          if (_discoveredServers.isNotEmpty &&
              !RegExp(r'^\d{6}$').hasMatch(_keyController.text.trim()))
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                ref.tr('connect_code_needed'),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          const SizedBox(height: 12),
          TextField(
            controller: _addressController,
            onChanged: (_) => setState(() {}),
            keyboardType: TextInputType.url,
            decoration: InputDecoration(
              labelText: ref.tr('connect_server_address'),
              hintText: 'http://192.168.1.20:47821',
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _keyController,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              labelText: ref.tr('connect_pairing_code'),
              hintText: '123456',
            ),
            keyboardType: TextInputType.number,
            maxLength: 6,
          ),
          const SizedBox(height: 12),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: FilledButton.icon(
              onPressed: _connecting ? null : () => _connect(),
              icon: const Icon(Icons.link_rounded),
              label: Text(
                _connecting ? ref.tr('loading') : ref.tr('connect_action'),
              ),
            ),
          ),
          if (_addressController.text.trim().isNotEmpty &&
              RegExp(r'^\d{6}$').hasMatch(_keyController.text.trim())) ...[
            const SizedBox(height: 8),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: FilledButton.tonalIcon(
                onPressed:
                    _connecting ||
                        _transferringAll ||
                        _transferringMediaId != null
                    ? null
                    : _connectAndMigrate,
                icon: const Icon(Icons.drive_file_move_rounded),
                label: Text(ref.tr('connect_migrate_action')),
              ),
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
          if (_remoteMedia.isNotEmpty) ...[
            const Divider(height: 36),
            Text(
              ref.tr('connect_remote_media'),
              style: Theme.of(context).textTheme.titleLarge,
            ),
            if (_remoteMedia.any(
              (item) => isSupportedMediaPath(_remoteFileNames[item.id] ?? ''),
            )) ...[
              const SizedBox(height: 8),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: FilledButton.tonalIcon(
                  onPressed: _transferringAll || _transferringMediaId != null
                      ? null
                      : () => _confirmTransferAllMedia(
                          _remoteMedia
                              .where(
                                (item) => isSupportedMediaPath(
                                  _remoteFileNames[item.id] ?? '',
                                ),
                              )
                              .toList(),
                        ),
                  icon: _transferringAll
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.download_for_offline_outlined),
                  label: Text(
                    _transferringAll
                        ? ref
                              .tr('connect_transfer_progress')
                              .replaceAll('{done}', '$_bulkTransferDone')
                              .replaceAll('{total}', '$_bulkTransferTotal')
                        : ref.tr('connect_transfer_all'),
                  ),
                ),
              ),
              if (_transferringAll) ...[
                const SizedBox(height: 6),
                LinearProgressIndicator(
                  value: _bulkTransferTotal == 0
                      ? null
                      : _bulkTransferDone / _bulkTransferTotal,
                ),
              ],
            ],
            for (final item in _remoteMedia)
              ListTile(
                leading: ThumbImage(
                  seed: item.title,
                  mediaId: item.id,
                  localPath: item.localPath,
                  size: 52,
                ),
                title: Text(
                  item.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: item.artist == null ? null : Text(item.artist!),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (isSupportedMediaPath(_remoteFileNames[item.id] ?? ''))
                      IconButton(
                        tooltip: ref.tr('connect_transfer_to_device'),
                        onPressed:
                            _transferringAll || _transferringMediaId != null
                            ? null
                            : () => _transferRemoteMedia(item),
                        icon: _transferringMediaId == item.id
                            ? SizedBox.square(
                                dimension: 22,
                                child: CircularProgressIndicator(
                                  value: _transferProgress,
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.download_for_offline_outlined),
                      ),
                    IconButton(
                      tooltip: ref.tr('play'),
                      onPressed: () => _playRemote(item),
                      icon: const Icon(Icons.play_arrow_rounded),
                    ),
                  ],
                ),
                onTap: () => _playRemote(item),
              ),
          ],
        ],
      ),
    );
  }
}
