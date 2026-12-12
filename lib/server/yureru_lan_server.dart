import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../domain/models.dart';
import '../library/library_notifier.dart';

/// Small LAN API hosted by Yureru itself. Clients remain regular Yureru apps;
/// media is streamed directly from the host with byte-range seeking support.
class YureruLanServer {
  static const discoveryPort = 47822;
  static const _serviceName = 'yureru-v1';
  final LibraryState Function() _library;
  final Map<String, Object?> Function(Uri requestUri)? _remoteState;
  final Future<void> Function(Map<String, dynamic> command)? _remoteCommand;
  HttpServer? _server;
  RawDatagramSocket? _discoverySocket;
  String? _pairingCode;
  final Map<String, List<DateTime>> _failedAuthorizations = {};

  YureruLanServer(
    this._library, {
    Map<String, Object?> Function(Uri requestUri)? remoteState,
    Future<void> Function(Map<String, dynamic> command)? remoteCommand,
  }) : _remoteState = remoteState,
       _remoteCommand = remoteCommand;

  bool get isRunning => _server != null;
  int? get port => _server?.port;

  Future<void> start({
    required int port,
    required String accessKey,
    required String pairingCode,
  }) async {
    if (_server != null) return;
    if (accessKey.length < 24) {
      throw ArgumentError('The Yureru access key is too short.');
    }
    final server = await HttpServer.bind(InternetAddress.anyIPv4, port);
    _server = server;
    server.listen((request) => unawaited(_handle(request, accessKey)));
    _pairingCode = pairingCode;
    try {
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        discoveryPort,
        reuseAddress: true,
      );
      _discoverySocket = socket;
      socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final datagram = socket.receive();
        if (datagram == null || !_isPrivateLanAddress(datagram.address)) return;
        try {
          final message = jsonDecode(utf8.decode(datagram.data));
          if (message is! Map || message['discover'] != _serviceName) return;
          final reply = utf8.encode(
            jsonEncode({
              'service': _serviceName,
              'name': 'Yureru — ${Platform.localHostname}',
              'port': server.port,
            }),
          );
          socket.send(reply, datagram.address, datagram.port);
        } catch (_) {}
      });
    } catch (_) {
      // Manual address entry remains available if UDP discovery is blocked.
    }
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    _discoverySocket?.close();
    _discoverySocket = null;
    _pairingCode = null;
    _failedAuthorizations.clear();
    await server?.close(force: true);
  }

  Future<void> _handle(HttpRequest request, String accessKey) async {
    try {
      if (!_isPrivateLanAddress(request.connectionInfo?.remoteAddress)) {
        request.response.statusCode = HttpStatus.forbidden;
        await request.response.close();
        return;
      }
      final remoteAddress = request.connectionInfo?.remoteAddress.address;
      if (remoteAddress != null && _isRateLimited(remoteAddress)) {
        request.response.statusCode = HttpStatus.tooManyRequests;
        request.response.headers.set(HttpHeaders.retryAfterHeader, '60');
        await request.response.close();
        return;
      }
      final path = request.uri.pathSegments;
      if (request.method == 'GET' &&
          path.length == 1 &&
          path.single == 'remote') {
        if (!_authorized(request, accessKey, _pairingCode)) {
          if (remoteAddress != null) _recordFailedAuthorization(remoteAddress);
          request.response.statusCode = HttpStatus.unauthorized;
          request.response.headers.set(
            HttpHeaders.cacheControlHeader,
            'no-store',
          );
          await request.response.close();
          return;
        }
        request.response.headers
          ..contentType = ContentType.html
          ..set(HttpHeaders.cacheControlHeader, 'no-store')
          ..set('X-Content-Type-Options', 'nosniff')
          ..set(
            'Content-Security-Policy',
            "default-src 'self'; img-src 'self' data:; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'",
          );
        request.response.write(_remoteHtml);
        await request.response.close();
        return;
      }
      final isRemoteCommand =
          request.method == 'POST' &&
          path.length == 4 &&
          path[0] == 'api' &&
          path[1] == 'v1' &&
          path[2] == 'remote' &&
          path[3] == 'command';
      if ((request.method != 'GET' && !isRemoteCommand) ||
          path.length < 3 ||
          path[0] != 'api' ||
          path[1] != 'v1') {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      if (!_authorized(request, accessKey, _pairingCode)) {
        if (remoteAddress != null) _recordFailedAuthorization(remoteAddress);
        request.response.statusCode = HttpStatus.unauthorized;
        request.response.headers.set(
          HttpHeaders.cacheControlHeader,
          'no-store',
        );
        await request.response.close();
        return;
      }

      if (path[2] == 'info' && path.length == 3) {
        await _json(request, {'name': 'Yureru', 'apiVersion': 1});
        return;
      }
      if (path[2] == 'remote' &&
          path.length == 4 &&
          path[3] == 'state' &&
          request.method == 'GET') {
        final state = _remoteState;
        if (state == null) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
          return;
        }
        await _json(request, state(request.uri));
        return;
      }
      if (path[2] == 'remote' &&
          path.length == 4 &&
          path[3] == 'library' &&
          request.method == 'GET') {
        final query =
            request.uri.queryParameters['q']?.trim().toLowerCase() ?? '';
        final playlistId = request.uri.queryParameters['playlistId'];
        final library = _library();
        Playlist? playlist;
        if (playlistId != null) {
          for (final entry in library.playlists) {
            if (entry.id == playlistId) {
              playlist = entry;
              break;
            }
          }
        }
        final source = playlist == null
            ? library.savedMedia
            : playlist.mediaIds.map(library.byId).whereType<MediaItem>();
        final media = source.where((item) {
          if (query.isEmpty) return true;
          return '${item.title} ${item.artist ?? ''} ${item.album ?? ''}'
              .toLowerCase()
              .contains(query);
        });
        await _json(request, {
          if (playlist != null)
            'mediaIds': [
              ...playlist.mediaIds
                  .where((id) => library.byId(id)?.isTemporary == false)
                  .take(500),
            ],
          'media': [
            ...await Future.wait(
              media.take(200).map((item) => _mediaJson(item, request.uri)),
            ),
          ],
        });
        return;
      }
      if (path[2] == 'remote' &&
          path.length == 4 &&
          path[3] == 'command' &&
          request.method == 'POST') {
        final execute = _remoteCommand;
        if (execute == null) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
          return;
        }
        try {
          final command = await _readCommand(request);
          await execute(command);
          await _json(request, {'ok': true});
        } on FormatException {
          request.response.statusCode = HttpStatus.badRequest;
          await request.response.close();
        }
        return;
      }
      if (path[2] == 'library' && path.length == 3) {
        final library = _library();
        await _json(request, {
          'media': [
            ...await Future.wait(
              library.savedMedia.map((item) => _mediaJson(item, request.uri)),
            ),
          ],
          'playlists': [
            for (final playlist in library.playlists)
              {
                'id': playlist.id,
                'name': playlist.name,
                'mediaIds': playlist.mediaIds,
              },
          ],
        });
        return;
      }
      if (path[2] == 'media' && path.length >= 4) {
        final item = _library().byId(path[3]);
        if (item == null || item.isTemporary) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
          return;
        }
        if (path.length == 4) {
          await _streamFile(request, item.localPath);
          return;
        }
        if (path.length == 5 && path[4] == 'image') {
          final type = request.uri.queryParameters['type'];
          final imagePath = type == 'artwork'
              ? item.artworkPath ?? item.thumbnailPath
              : item.thumbnailPath ?? item.artworkPath;
          if (imagePath == null) {
            request.response.statusCode = HttpStatus.notFound;
            await request.response.close();
            return;
          }
          await _streamFile(request, imagePath);
          return;
        }
        if (path.length == 5 && path[4] == 'resource') {
          final type = request.uri.queryParameters['type'];
          final linkedAudio = item.artworkAudioMediaId == null
              ? null
              : _library().byId(item.artworkAudioMediaId!);
          final resourcePath = switch (type) {
            'artwork' => item.artworkPath,
            'thumbnail' => item.thumbnailPath,
            'lyrics' => item.lyricsPath,
            'translatedLyrics' => item.translatedLyricsPath,
            'videoLyrics' => item.videoLyricsPath,
            'artworkLyrics' => item.artworkLyricsPath,
            'artworkAudio' => item.artworkAudioPath ?? linkedAudio?.localPath,
            'subtitle' => _adjacentSubtitlePath(
              item.localPath,
              request.uri.queryParameters['name'],
            ),
            _ => null,
          };
          if (resourcePath == null) {
            request.response.statusCode = HttpStatus.notFound;
            await request.response.close();
            return;
          }
          await _streamFile(request, resourcePath);
          return;
        }
      }
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
    } catch (_) {
      try {
        request.response.statusCode = HttpStatus.internalServerError;
        await request.response.close();
      } catch (_) {}
    }
  }

  Future<Map<String, Object?>> _mediaJson(
    MediaItem item,
    Uri requestUri,
  ) async {
    var contentSize = item.contentSize;
    if (contentSize == null &&
        !item.localPath.startsWith('http://') &&
        !item.localPath.startsWith('https://')) {
      try {
        contentSize = await File(item.localPath).length();
      } catch (_) {}
    }
    final base = Uri(
      scheme: requestUri.scheme,
      host: requestUri.host,
      port: requestUri.hasPort ? requestUri.port : null,
    );
    final authParameter = requestUri.queryParameters.containsKey('code')
        ? 'code'
        : 'key';
    final authValue = requestUri.queryParameters[authParameter]!;
    Uri endpoint(String path, [Map<String, String>? query]) => base.replace(
      path: path,
      queryParameters: {authParameter: authValue, ...?query},
    );
    final linkedAudio = item.artworkAudioMediaId == null
        ? null
        : _library().byId(item.artworkAudioMediaId!);
    final subtitlePaths = _adjacentSubtitlePaths(item.localPath);
    final resources = <String, String>{};
    final resourceNames = <String, String>{};
    final paths = <String, String?>{
      'artwork': item.artworkPath,
      'thumbnail': item.thumbnailPath,
      'lyrics': item.lyricsPath,
      'translatedLyrics': item.translatedLyricsPath,
      'videoLyrics': item.videoLyricsPath,
      'artworkLyrics': item.artworkLyricsPath,
      'artworkAudio': item.artworkAudioPath ?? linkedAudio?.localPath,
    };
    for (final entry in paths.entries) {
      final path = entry.value;
      if (path == null || path.isEmpty) continue;
      resources[entry.key] = endpoint(
        '/api/v1/media/${Uri.encodeComponent(item.id)}/resource',
        {'type': entry.key},
      ).toString();
      resourceNames[entry.key] = path.split(RegExp(r'[/\\]')).last;
    }
    for (var index = 0; index < subtitlePaths.length; index++) {
      final path = subtitlePaths[index];
      final name = path.split(RegExp(r'[/\\]')).last;
      final key = 'subtitle_$index';
      resources[key] = endpoint(
        '/api/v1/media/${Uri.encodeComponent(item.id)}/resource',
        {'type': 'subtitle', 'name': name},
      ).toString();
      resourceNames[key] = name;
    }
    return {
      'id': item.id,
      'title': item.title,
      'fileName': item.localPath.split(RegExp(r'[/\\]')).last,
      'artist': item.artist,
      'album': item.album,
      'albumArtist': item.albumArtist,
      'trackNumber': item.trackNumber,
      'discNumber': item.discNumber,
      'durationMs': item.durationMs,
      'contentHash': item.contentHash,
      'contentSize': contentSize,
      'viewAvailability': item.viewAvailability.name,
      'lyricsEditingFinalized': item.lyricsEditingFinalized,
      'lyricsOffsetMs': item.lyricsOffsetMs,
      'separateLyricsByView': item.separateLyricsByView,
      'videoLyricsOffsetMs': item.videoLyricsOffsetMs,
      'artworkLyricsOffsetMs': item.artworkLyricsOffsetMs,
      'artworkLyricsOffsetFollowsVideo': item.artworkLyricsOffsetFollowsVideo,
      'artworkAudioOffsetMs': item.artworkAudioOffsetMs,
      'artworkAudioEndMs': item.artworkAudioEndMs,
      'viewSyncEnabled': item.viewSyncEnabled,
      'videoSyncPositionMs': item.videoSyncPositionMs,
      'artworkSyncPositionMs': item.artworkSyncPositionMs,
      'lyricsButtonHidden': item.lyricsButtonHidden,
      'resources': resources,
      'resourceNames': resourceNames,
      'streamUrl': endpoint(
        '/api/v1/media/${Uri.encodeComponent(item.id)}',
      ).toString(),
      'artworkUrl': item.artworkPath == null && item.thumbnailPath == null
          ? null
          : endpoint('/api/v1/media/${Uri.encodeComponent(item.id)}/image', {
              'type': 'artwork',
            }).toString(),
      'thumbnailUrl': item.thumbnailPath == null && item.artworkPath == null
          ? null
          : endpoint('/api/v1/media/${Uri.encodeComponent(item.id)}/image', {
              'type': 'thumbnail',
            }).toString(),
    };
  }

  bool _authorized(HttpRequest request, String key, String? pairingCode) {
    final supplied =
        request.uri.queryParameters['code'] ??
        request.uri.queryParameters['key'] ??
        request.headers
            .value(HttpHeaders.authorizationHeader)
            ?.replaceFirst(RegExp(r'^Bearer\s+', caseSensitive: false), '');
    if (supplied == null) return false;
    if (pairingCode != null && _constantTimeEquals(supplied, pairingCode)) {
      return true;
    }
    return _constantTimeEquals(supplied, key);
  }

  bool _constantTimeEquals(String supplied, String expected) {
    if (supplied.length != expected.length) return false;
    var mismatch = 0;
    for (var i = 0; i < expected.length; i++) {
      mismatch |= supplied.codeUnitAt(i) ^ expected.codeUnitAt(i);
    }
    return mismatch == 0;
  }

  bool _isRateLimited(String address) {
    final attempts = _failedAuthorizations[address];
    if (attempts == null) return false;
    final cutoff = DateTime.now().subtract(const Duration(minutes: 1));
    attempts.removeWhere((attempt) => attempt.isBefore(cutoff));
    if (attempts.isEmpty) _failedAuthorizations.remove(address);
    return attempts.length >= 10;
  }

  void _recordFailedAuthorization(String address) {
    final cutoff = DateTime.now().subtract(const Duration(minutes: 1));
    final attempts = _failedAuthorizations.putIfAbsent(address, () => []);
    attempts.removeWhere((attempt) => attempt.isBefore(cutoff));
    attempts.add(DateTime.now());
  }

  bool _isPrivateLanAddress(InternetAddress? address) {
    if (address == null || address.type != InternetAddressType.IPv4) {
      return false;
    }
    final octets = address.rawAddress;
    return address.isLoopback ||
        octets[0] == 10 ||
        (octets[0] == 172 && octets[1] >= 16 && octets[1] <= 31) ||
        (octets[0] == 192 && octets[1] == 168) ||
        (octets[0] == 169 && octets[1] == 254) ||
        (octets[0] == 100 && octets[1] >= 64 && octets[1] <= 127);
  }

  Future<void> _json(HttpRequest request, Object value) async {
    request.response.headers.contentType = ContentType.json;
    request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    request.response.write(jsonEncode(value));
    await request.response.close();
  }

  Future<Map<String, dynamic>> _readCommand(HttpRequest request) async {
    if (request.contentLength > 64 * 1024) {
      throw const FormatException('Command is too large.');
    }
    final body = await utf8.decoder.bind(request).join();
    if (body.length > 64 * 1024) {
      throw const FormatException('Command is too large.');
    }
    final decoded = jsonDecode(body);
    if (decoded is! Map || decoded['type'] is! String) {
      throw const FormatException('Invalid command.');
    }
    return Map<String, dynamic>.from(decoded);
  }

  static const _remoteHtml = r'''<!doctype html>
<html lang="ja"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no"><meta name="theme-color" content="#101114"><title>Yureru Remote</title>
<style>
*{box-sizing:border-box}body{margin:0;background:#101114;color:#f3f3f4;font:16px system-ui,-apple-system,sans-serif}main{max-width:680px;margin:auto;padding:20px 18px 48px}.brand{font-size:14px;color:#a8a8b0;letter-spacing:.08em;margin:8px 2px 18px}.now{background:#1b1c21;border:1px solid #303139;border-radius:24px;padding:20px;display:grid;grid-template-columns:112px 1fr;gap:16px;align-items:center}.cover{width:112px;height:112px;object-fit:cover;border-radius:14px;background:#292a31}.title{font-weight:700;font-size:19px;line-height:1.3;overflow-wrap:anywhere}.artist{color:#a8a8b0;margin-top:7px}.transport{display:flex;align-items:center;justify-content:center;gap:24px;margin:19px 0}.transport button{border:0;background:none;color:#eee;font-size:28px;padding:10px}.transport .main{background:#f4f0ed;color:#171719;border-radius:50%;width:62px;height:62px;font-size:27px}.range{width:100%;accent-color:#e99679}.times{display:flex;justify-content:space-between;color:#aaa;font-size:13px;margin-top:2px}.tools{display:flex;gap:14px;align-items:center;margin:14px 0 22px}.tools input{flex:1;accent-color:#e99679}.tools button,select{background:#25262c;color:#eee;border:1px solid #3a3b43;border-radius:12px;padding:10px 12px;font:inherit}.section{margin-top:18px}.section h2{font-size:14px;color:#aaa;font-weight:600}.search{width:100%;padding:13px 15px;border-radius:14px;border:1px solid #383941;background:#1c1d22;color:#fff;font:inherit}.item{display:flex;gap:12px;align-items:center;padding:11px 2px;border-bottom:1px solid #28292f}.item img{width:48px;height:48px;object-fit:cover;border-radius:9px;background:#292a31}.item .meta{min-width:0;flex:1}.item .name{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.item .sub{font-size:13px;color:#aaa;margin-top:3px}.item button{border:0;border-radius:12px;background:#292a31;color:#fff;font-size:20px;padding:9px 13px}.status{font-size:12px;color:#999;text-align:center;min-height:18px;margin-top:12px}@media(max-width:420px){main{padding:14px 12px 36px}.now{grid-template-columns:82px 1fr;padding:14px;gap:12px}.cover{width:82px;height:82px}.title{font-size:17px}.transport{gap:16px}}
</style></head><body><main><div class="brand">YURERU CONNECT · REMOTE</div>
<section class="now"><img class="cover" id="cover" alt=""><div><div class="title" id="title">接続中…</div><div class="artist" id="artist"></div></div></section>
<div class="transport"><button aria-label="前の動画" onclick="command({type:'player.previous'})">⏮</button><button class="main" id="toggle" aria-label="再生/一時停止" onclick="command({type:'player.toggle'})">▶</button><button aria-label="次の動画" onclick="command({type:'player.next'})">⏭</button></div>
<input class="range" id="seek" type="range" min="0" max="1000" value="0"><div class="times"><span id="position">0:00</span><span id="duration">0:00</span></div>
<div class="tools"><span>音量</span><input id="volume" type="range" min="0" max="1" step="0.01" value="0.7"><button id="shuffle" onclick="command({type:'player.shuffle',enabled:!shuffle})">シャッフル</button></div>
<section class="section"><h2>ライブラリから再生</h2><select id="playlist"><option value="">すべての動画</option></select><input class="search" id="search" placeholder="タイトル・作成者を検索" autocomplete="off"><div id="results"></div></section><div class="status" id="status"></div></main>
<script>
const code=new URLSearchParams(location.search).get('code')||'';const headers={'Authorization':'Bearer '+code,'Content-Type':'application/json'};let duration=0,shuffle=false,dragging=false,searchTimer=null;
function fmt(ms){let s=Math.floor((ms||0)/1000);return Math.floor(s/60)+':'+String(s%60).padStart(2,'0')}
async function api(path,options={}){let u=new URL(path,location.origin);u.searchParams.set('code',code);let r=await fetch(u.pathname+u.search,{...options,headers:{...headers,...(options.headers||{})},cache:'no-store'});if(!r.ok)throw Error('HTTP '+r.status);return r.json()}
async function command(c){try{await api('/api/v1/remote/command',{method:'POST',body:JSON.stringify(c)});document.getElementById('status').textContent='操作しました';setTimeout(()=>document.getElementById('status').textContent='',1200)}catch(e){document.getElementById('status').textContent='接続が切れました'}}
async function refresh(){try{let s=await api('/api/v1/remote/state');let t=s.current||{};document.getElementById('title').textContent=t.title||'再生していません';document.getElementById('artist').textContent=t.artist||'';let cover=document.getElementById('cover');if(cover.src!== (t.artworkUrl||''))cover.src=t.artworkUrl||'';document.getElementById('toggle').textContent=s.playing?'Ⅱ':'▶';duration=s.durationMs||0;document.getElementById('duration').textContent=fmt(duration);document.getElementById('position').textContent=fmt(s.positionMs);if(!dragging)document.getElementById('seek').value=duration?Math.round((s.positionMs/duration)*1000):0;let volume=document.getElementById('volume');if(document.activeElement!==volume)volume.value=s.volume??0.7;shuffle=!!s.shuffle;document.getElementById('shuffle').style.opacity=shuffle?'1':'.55';document.getElementById('status').textContent='接続中'}catch(e){document.getElementById('status').textContent='接続できません。ホスト側のサーバー状態を確認してください'}}
async function loadMedia(){let p=document.getElementById('playlist').value,q=document.getElementById('search').value.trim();let url='/api/v1/remote/library?q='+encodeURIComponent(q);if(p)url+='&playlistId='+encodeURIComponent(p);try{let data=await api(url),root=document.getElementById('results');root.replaceChildren();for(let item of data.media||[]){let row=document.createElement('div');row.className='item';let img=document.createElement('img');img.src=item.thumbnailUrl||item.artworkUrl||'';img.alt='';let meta=document.createElement('div');meta.className='meta';let name=document.createElement('div');name.className='name';name.textContent=item.title||'';let sub=document.createElement('div');sub.className='sub';sub.textContent=item.artist||'';meta.append(name,sub);let play=document.createElement('button');play.textContent='▶';play.onclick=()=>{let ids=data.mediaIds||[item.id];command({type:'queue.start',mediaIds:ids,startIndex:ids.indexOf(item.id)})};row.append(img,meta,play);root.append(row)}}catch(e){}}
document.getElementById('seek').addEventListener('input',e=>{dragging=true;document.getElementById('position').textContent=fmt(duration*(Number(e.target.value)/1000))});document.getElementById('seek').addEventListener('change',e=>{command({type:'player.seek',positionMs:Math.round(duration*(Number(e.target.value)/1000))});dragging=false});document.getElementById('volume').addEventListener('change',e=>command({type:'player.volume',value:Number(e.target.value)}));document.getElementById('search').addEventListener('input',()=>{clearTimeout(searchTimer);searchTimer=setTimeout(loadMedia,220)});document.getElementById('playlist').addEventListener('change',loadMedia);
api('/api/v1/remote/state').then(s=>{for(let p of s.playlists||[]){let o=document.createElement('option');o.value=p.id;o.textContent=p.name;document.getElementById('playlist').append(o)}loadMedia()}).catch(()=>{});refresh();setInterval(refresh,1000);
</script></body></html>''';

  Future<void> _streamFile(HttpRequest request, String path) async {
    if (path.startsWith('http://') || path.startsWith('https://')) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }
    final file = File(path);
    if (!await file.exists()) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }
    final length = await file.length();
    final range = request.headers.value(HttpHeaders.rangeHeader);
    var start = 0;
    var end = length - 1;
    if (range != null) {
      final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(range);
      if (match == null || (match[1]!.isEmpty && match[2]!.isEmpty)) {
        request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        request.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes */$length',
        );
        await request.response.close();
        return;
      }
      if (match[1]!.isEmpty) {
        final suffixLength = int.tryParse(match[2]!) ?? 0;
        start = (length - suffixLength).clamp(0, length);
      } else {
        start = int.tryParse(match[1]!) ?? 0;
        if (match[2]!.isNotEmpty) end = int.tryParse(match[2]!) ?? end;
      }
      if (start >= length || end < start) {
        request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        request.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes */$length',
        );
        await request.response.close();
        return;
      }
      end = end.clamp(start, length - 1);
      request.response.statusCode = HttpStatus.partialContent;
      request.response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$length',
      );
    }
    request.response.headers
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..set(HttpHeaders.contentLengthHeader, end - start + 1)
      ..set(HttpHeaders.cacheControlHeader, 'private, no-store')
      ..contentType = _contentType(path);
    await request.response.addStream(file.openRead(start, end + 1));
    await request.response.close();
  }

  ContentType _contentType(String path) {
    final extension = path.toLowerCase().split('.').last;
    return switch (extension) {
      'mp4' || 'm4v' => ContentType('video', 'mp4'),
      'mov' => ContentType('video', 'quicktime'),
      'webm' => ContentType('video', 'webm'),
      'mkv' => ContentType('video', 'x-matroska'),
      'mp3' => ContentType('audio', 'mpeg'),
      'm4a' || 'aac' => ContentType('audio', 'mp4'),
      'flac' => ContentType('audio', 'flac'),
      'ogg' || 'opus' => ContentType('audio', 'ogg'),
      'wav' => ContentType('audio', 'wav'),
      'png' => ContentType('image', 'png'),
      'jpg' || 'jpeg' => ContentType('image', 'jpeg'),
      'webp' => ContentType('image', 'webp'),
      _ => ContentType.binary,
    };
  }

  List<String> _adjacentSubtitlePaths(String mediaPath) {
    try {
      final source = File(mediaPath);
      if (!source.existsSync()) return const [];
      final basename = source.uri.pathSegments.last;
      final dot = basename.lastIndexOf('.');
      final base = dot > 0 ? basename.substring(0, dot) : basename;
      return source.parent
          .listSync(followLinks: false)
          .whereType<File>()
          .map((file) => file.path)
          .where((path) {
            final name = path.split(RegExp(r'[/\\]')).last;
            final lower = name.toLowerCase();
            if (!lower.endsWith('.srt') &&
                !lower.endsWith('.ass') &&
                !lower.endsWith('.ssa')) {
              return false;
            }
            final subtitleBase = name.substring(0, name.lastIndexOf('.'));
            return subtitleBase.toLowerCase() == base.toLowerCase() ||
                subtitleBase.toLowerCase().startsWith('${base.toLowerCase()}.');
          })
          .take(12)
          .toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  String? _adjacentSubtitlePath(String mediaPath, String? requestedName) {
    if (requestedName == null || requestedName.isEmpty) return null;
    final safeName = requestedName.split(RegExp(r'[/\\]')).last;
    for (final path in _adjacentSubtitlePaths(mediaPath)) {
      if (path.split(RegExp(r'[/\\]')).last == safeName) return path;
    }
    return null;
  }
}

class YureruDiscoveredServer {
  final String name;
  final String host;
  final int port;

  const YureruDiscoveredServer({
    required this.name,
    required this.host,
    required this.port,
  });

  String get address => 'http://$host:$port';
}

Future<List<YureruDiscoveredServer>> discoverYureruServers({
  Duration timeout = const Duration(seconds: 3),
}) async {
  final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
  final found = <String, YureruDiscoveredServer>{};
  try {
    socket.broadcastEnabled = true;
    socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      final datagram = socket.receive();
      if (datagram == null) return;
      try {
        final decoded = jsonDecode(utf8.decode(datagram.data));
        if (decoded is! Map || decoded['service'] != 'yureru-v1') return;
        final port = decoded['port'];
        if (port is! num || port.toInt() < 1 || port.toInt() > 65535) return;
        final server = YureruDiscoveredServer(
          name: decoded['name'] as String? ?? 'Yureru',
          host: datagram.address.address,
          port: port.toInt(),
        );
        found[server.address] = server;
      } catch (_) {}
    });
    final query = utf8.encode(jsonEncode({'discover': 'yureru-v1'}));
    final destinations = <InternetAddress>{
      InternetAddress('255.255.255.255'),
      for (final interface in await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.IPv4,
      ))
        for (final address in interface.addresses)
          if (!address.isLoopback)
            InternetAddress(
              '${address.address.split('.').take(3).join('.')}.255',
            ),
    };
    for (final destination in destinations) {
      socket.send(query, destination, YureruLanServer.discoveryPort);
    }
    await Future<void>.delayed(timeout);
  } finally {
    socket.close();
  }
  return found.values.toList()..sort((a, b) => a.name.compareTo(b.name));
}

Future<List<String>> yureruLanAddresses() async {
  final addresses = <String>{};
  for (final interface in await NetworkInterface.list(
    includeLoopback: false,
    type: InternetAddressType.IPv4,
  )) {
    for (final address in interface.addresses) {
      if (!address.isLoopback && address.type == InternetAddressType.IPv4) {
        addresses.add(address.address);
      }
    }
  }
  return addresses.toList()..sort();
}
