import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:yureru/data/importer.dart';
import 'package:yureru/data/thumbnails.dart';

void main() {
  group('ThumbnailService.forMedia', () {
    test('visual frame ratio follows artwork or thumbnail image', () async {
      final directory = await Directory.systemTemp.createTemp('yureru-ratio-');
      addTearDown(() => directory.delete(recursive: true));
      final artwork = File('${directory.path}/artwork.png');
      final thumbnail = File('${directory.path}/thumbnail.png');
      await artwork.writeAsBytes(
        img.encodePng(img.Image(width: 240, height: 120)),
      );
      await thumbnail.writeAsBytes(
        img.encodePng(img.Image(width: 320, height: 180)),
      );

      expect(
        await ThumbnailService.aspectRatioForMedia(
          mediaId: 'ratio-art',
          localPath: '/tmp/not-needed.mp4',
          artworkPath: artwork.path,
          thumbnailPath: thumbnail.path,
          preferArtwork: true,
        ),
        2.0,
      );
      expect(
        await ThumbnailService.aspectRatioForMedia(
          mediaId: 'ratio-thumb',
          localPath: '/tmp/not-needed.mp4',
          artworkPath: artwork.path,
          thumbnailPath: thumbnail.path,
          preferArtwork: false,
        ),
        320 / 180,
      );
    });

    test('network uri -> null without native call', () async {
      expect(
        await ThumbnailService.forMedia(
          mediaId: 'x',
          localPath: 'http://192.168.0.2:8080/media/x',
        ),
        isNull,
      );
    });
    test('audio files are excluded from thumbnail extraction', () async {
      expect(
        await ThumbnailService.forMedia(
          mediaId: 'audio-no-thumb',
          localPath: '/tmp/yureru-audio.wav',
        ),
        isNull,
      );
    });
    test('missing file -> null without throwing', () async {
      expect(
        await ThumbnailService.forMedia(
          mediaId: 'missing',
          localPath: '/tmp/yureru-no-such-file.mp4',
        ),
        isNull,
      );
    });

    test('persisted thumbnail validity requires a decodable image', () async {
      final directory = await Directory.systemTemp.createTemp(
        'yureru-thumb-validity-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final valid = File('${directory.path}/valid.jpg');
      final corrupt = File('${directory.path}/corrupt.jpg');
      await valid.writeAsBytes(img.encodeJpg(img.Image(width: 8, height: 8)));
      await corrupt.writeAsBytes([0xFF, 0xD8, 0xFF, 0xD9]);

      expect(await ThumbnailService.isValidThumbnailPath(valid.path), isTrue);
      expect(
        await ThumbnailService.isValidThumbnailPath(corrupt.path),
        isFalse,
      );
    });

    test(
      'WebM thumbnail avoids the crash-prone native screenshot command',
      () async {
        final binding = TestWidgetsFlutterBinding.ensureInitialized();
        final messenger = binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async =>
              call.method == 'getTemporaryDirectory' ||
                  call.method == 'getApplicationSupportDirectory'
              ? Directory.systemTemp.path
              : null,
        );
        var nativeCalls = 0;
        messenger.setMockMethodCallHandler(mediaPickerChannel, (call) async {
          nativeCalls++;
          return null;
        });
        addTearDown(() {
          messenger.setMockMethodCallHandler(mediaPickerChannel, null);
          messenger.setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            null,
          );
        });

        final source = File(
          '${Directory.systemTemp.path}/yureru-thumb-test.webm',
        );
        await source.writeAsBytes([0]);
        addTearDown(() async {
          if (await source.exists()) await source.delete();
        });

        expect(
          await ThumbnailService.forMedia(
            mediaId: 'webm-no-mpv-screenshot',
            localPath: source.path,
          ),
          isNull,
        );
        expect(nativeCalls, 0);
      },
    );

    test('mocked native bytes are cached; second call hits disk', () async {
      final binding = TestWidgetsFlutterBinding.ensureInitialized();
      final messenger = binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (call) async {
          if (call.method == 'getTemporaryDirectory' ||
              call.method == 'getApplicationSupportDirectory') {
            return Directory.systemTemp.path;
          }
          return null;
        },
      );
      var nativeCalls = 0;
      messenger.setMockMethodCallHandler(mediaPickerChannel, (call) async {
        if (call.method == 'makeThumbnail') {
          nativeCalls++;
          expect((call.arguments as Map)['path'], isA<String>());
          expect((call.arguments as Map)['maxWidth'], 320);
          expect((call.arguments as Map).containsKey('timeMs'), isFalse);
          return {
            'jpg': Uint8List.fromList(
              img.encodeJpg(img.Image(width: 4, height: 4)),
            ),
            'timeMs': 2000,
          };
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(mediaPickerChannel, null);
        messenger.setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
      });

      final src = File('${Directory.systemTemp.path}/yureru-thumb-src.mp4');
      await src.writeAsBytes([0]);
      addTearDown(() async {
        if (await src.exists()) await src.delete();
        final cached = await ThumbnailService.cacheFileFor('mock1');
        if (await cached.exists()) await cached.delete();
        final sidecar = File('${cached.path}.txt');
        if (await sidecar.exists()) await sidecar.delete();
        for (final legacy in await ThumbnailService.legacyCacheFilesFor(
          'mock1',
        )) {
          if (await legacy.exists()) await legacy.delete();
        }
      });

      final first = await ThumbnailService.forMedia(
        mediaId: 'mock1',
        localPath: src.path,
      );
      expect(first, isNotNull);
      expect(first!.path.endsWith('.v5.jpg'), isTrue);
      expect(img.decodeImage(await first.readAsBytes()), isNotNull);
      expect(await ThumbnailService.bestTimeMsFor('mock1'), 2000);
      final second = await ThumbnailService.forMedia(
        mediaId: 'mock1',
        localPath: src.path,
      );
      expect(second?.path, first.path);
      expect(nativeCalls, 1);
    });

    test('corrupt thumbnail cache is regenerated', () async {
      final binding = TestWidgetsFlutterBinding.ensureInitialized();
      final messenger = binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (call) async {
          if (call.method == 'getTemporaryDirectory' ||
              call.method == 'getApplicationSupportDirectory') {
            return Directory.systemTemp.path;
          }
          return null;
        },
      );
      messenger.setMockMethodCallHandler(mediaPickerChannel, (call) async {
        if (call.method != 'makeThumbnail') return null;
        return {
          'jpg': Uint8List.fromList(
            img.encodeJpg(img.Image(width: 4, height: 4)),
          ),
          'timeMs': 1000,
        };
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(mediaPickerChannel, null);
        messenger.setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
      });

      final source = File('${Directory.systemTemp.path}/yureru-bad-cache.mp4');
      await source.writeAsBytes([0]);
      final cache = await ThumbnailService.cacheFileFor('corrupt-cache');
      await cache.parent.create(recursive: true);
      await cache.writeAsBytes([0xFF, 0xD8, 0xFF, 0xD9]);
      final sidecar = File('${cache.path}.txt');
      await sidecar.writeAsString('1000');
      addTearDown(() async {
        if (await source.exists()) await source.delete();
        if (await cache.exists()) await cache.delete();
        if (await sidecar.exists()) await sidecar.delete();
      });

      final generated = await ThumbnailService.forMedia(
        mediaId: 'corrupt-cache',
        localPath: source.path,
      );
      expect(generated, isNotNull);
      expect(img.decodeImage(await generated!.readAsBytes()), isNotNull);
    });
  });

  group('DurationService.forMedia', () {
    test('missing file -> null without throwing', () async {
      expect(
        await DurationService.forMedia(
          mediaId: 'dur-missing',
          localPath: '/tmp/yureru-no-such-file.mp4',
        ),
        isNull,
      );
    });

    test('mocked native ms are cached in memory', () async {
      final binding = TestWidgetsFlutterBinding.ensureInitialized();
      final messenger = binding.defaultBinaryMessenger;
      var nativeCalls = 0;
      messenger.setMockMethodCallHandler(mediaPickerChannel, (call) async {
        if (call.method == 'probeDuration') {
          nativeCalls++;
          expect((call.arguments as Map)['path'], isA<String>());
          return 305000;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(mediaPickerChannel, null),
      );

      final src = File('${Directory.systemTemp.path}/yureru-dur-src.mp4');
      await src.writeAsBytes([0]);
      addTearDown(() async {
        if (await src.exists()) await src.delete();
      });

      expect(
        await DurationService.forMedia(mediaId: 'dur1', localPath: src.path),
        305000,
      );
      expect(
        await DurationService.forMedia(mediaId: 'dur1', localPath: src.path),
        305000,
      );
      expect(nativeCalls, 1);
    });
  });

  group('ThumbnailService throttling', () {
    test('concurrent generations complete without deadlock', () async {
      final binding = TestWidgetsFlutterBinding.ensureInitialized();
      final messenger = binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (call) async {
          if (call.method == 'getTemporaryDirectory' ||
              call.method == 'getApplicationSupportDirectory') {
            return Directory.systemTemp.path;
          }
          return null;
        },
      );
      var nativeCalls = 0;
      messenger.setMockMethodCallHandler(mediaPickerChannel, (call) async {
        if (call.method == 'makeThumbnail') {
          nativeCalls++;
          await Future.delayed(const Duration(milliseconds: 50));
          return {
            'jpg': Uint8List.fromList(
              img.encodeJpg(img.Image(width: 4, height: 4)),
            ),
            'timeMs': 1000,
          };
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(mediaPickerChannel, null);
        messenger.setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
      });

      final srcs = <File>[];
      for (var i = 0; i < 4; i++) {
        final f = File('${Directory.systemTemp.path}/yureru-thr-$i.mp4');
        await f.writeAsBytes([0]);
        srcs.add(f);
      }
      addTearDown(() async {
        for (final f in srcs) {
          if (await f.exists()) await f.delete();
        }
        for (var i = 0; i < 4; i++) {
          final cached = await ThumbnailService.cacheFileFor('thr$i');
          if (await cached.exists()) await cached.delete();
          final sidecar = File('${cached.path}.txt');
          if (await sidecar.exists()) await sidecar.delete();
        }
      });

      final results = await Future.wait([
        for (var i = 0; i < 4; i++)
          ThumbnailService.forMedia(mediaId: 'thr$i', localPath: srcs[i].path),
      ]);
      expect(results.every((f) => f != null), isTrue);
      expect(nativeCalls, 4);
    });
  });
}
