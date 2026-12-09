import 'package:yureru/presentation/i18n.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yureru/app_state.dart';
import 'package:yureru/data/importer.dart';
import 'package:yureru/data/store.dart';
import 'package:yureru/domain/models.dart';
import 'package:yureru/presentation/screens/settings_library_screen.dart';

class _FakeImporter extends VideoImporter {
  _FakeImporter({this.fileResult, this.folderResult});
  final Future<List<MediaItem>> Function()? fileResult;
  final Future<List<MediaItem>?> Function()? folderResult;
  int calls = 0;
  int folderCalls = 0;
  Set<String> lastSkip = const {};
  @override
  Future<List<MediaItem>> pickAndImport({
    bool copyIntoApp = true,
    Set<String> skipSourcePaths = const {},
    Future<void> Function(List<String> paths)? onPathsSelected,
    void Function(int done, int total)? onProgress,
    Future<String?> Function()? requestArtistOverride,
  }) {
    calls++;
    lastSkip = skipSourcePaths;
    return fileResult!();
  }

  @override
  Future<List<MediaItem>?> pickAndImportFolder({
    bool copyIntoApp = true,
    Set<String> skipSourcePaths = const {},
    void Function(int done, int total)? onProgress,
    Future<String?> Function()? requestArtistOverride,
  }) {
    folderCalls++;
    lastSkip = skipSourcePaths;
    return folderResult!();
  }
}

class _TestLibraryNotifier extends LibraryNotifier {
  _TestLibraryNotifier(super.repo);

  @override
  Future<Map<String, String>> addMedia(List<MediaItem> items) async {
    final byPath = {for (final item in state.media) item.localPath: item};
    final accepted = <MediaItem>[];
    final mappings = <String, String>{};
    for (final item in items) {
      final existing = byPath[item.sourcePath ?? item.localPath];
      if (existing != null) {
        mappings[item.id] = existing.id;
      } else {
        accepted.add(item);
        mappings[item.id] = item.id;
      }
    }
    state = LibraryState(
      media: [...state.media, ...accepted],
      playlists: state.playlists,
      loaded: true,
    );
    return mappings;
  }
}

Future<void> _pump(WidgetTester tester, VideoImporter importer) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        activeLanguageCodeProvider.overrideWithValue('ja'),
        importerProvider.overrideWithValue(importer),
        repositoryProvider.overrideWithValue(InMemoryLibraryRepository()),
        libraryProvider.overrideWith(
          (ref) => _TestLibraryNotifier(ref.read(repositoryProvider)),
        ),
      ],
      child: const MaterialApp(home: LibraryManagementScreen()),
    ),
  );
}

Future<void> _chooseImport(WidgetTester tester, String label) async {
  await tester.tap(find.text('動画をインポート'));
  await tester.pumpAndSettle();
  await tester.tap(find.text(label));
  await tester.pumpAndSettle();
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    binding.platformDispatcher.localeTestValue = const Locale('ja', 'JP');
  });
  tearDown(() => binding.platformDispatcher.clearLocaleTestValue());
  testWidgets('「動画をインポート」タップでピッカーが呼ばれ、メディアが追加される', (tester) async {
    final fake = _FakeImporter(
      fileResult: () async => [
        MediaItem(title: 'demo', localPath: '/tmp/demo.mp4'),
      ],
    );
    await _pump(tester, fake);

    await _chooseImport(tester, '動画ファイルを選んでコピー');

    expect(fake.calls, 1);
    expect(find.text('1本をインポートしました'), findsOneWidget);
    expect(find.text('1本の動画'), findsOneWidget); // 一覧の件数も更新される
    expect(tester.takeException(), isNull);
  });

  testWidgets('ピッカーがキャンセルを返してもエラーにならない', (tester) async {
    final fake = _FakeImporter(fileResult: () async => const []);
    await _pump(tester, fake);

    await _chooseImport(tester, '動画ファイルを選んでコピー');

    expect(fake.calls, 1);
    expect(find.byType(SnackBar), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ピッカーが失敗した場合はエラーをスナックバーで示す', (tester) async {
    final fake = _FakeImporter(fileResult: () async => throw Exception('boom'));
    await _pump(tester, fake);

    await _chooseImport(tester, '動画ファイルを選んでコピー');

    expect(fake.calls, 1);
    expect(find.textContaining('インポートに失敗しました'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('「フォルダからインポート」タップでまとめて取り込まれる', (tester) async {
    final fake = _FakeImporter(
      folderResult: () async => [
        MediaItem(title: 'a', localPath: '/tmp/a.mp4', sourcePath: '/in/a.mp4'),
        MediaItem(title: 'b', localPath: '/tmp/b.mp4', sourcePath: '/in/b.mp4'),
      ],
    );
    await _pump(tester, fake);

    await _chooseImport(tester, 'フォルダからインポート');

    expect(fake.folderCalls, 1);
    expect(find.text('2本をインポートしました'), findsOneWidget);
    expect(find.text('2本の動画'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('フォルダ選択キャンセル(null)は何もしない', (tester) async {
    final fake = _FakeImporter(folderResult: () async => null);
    await _pump(tester, fake);

    await _chooseImport(tester, 'フォルダからインポート');

    expect(fake.folderCalls, 1);
    expect(find.byType(SnackBar), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('「フォルダを参照追加」タップでコピーなし(origin=referenced)で取り込まれる', (tester) async {
    final fake = _FakeImporter(
      folderResult: () async => [
        MediaItem(
          title: 'ref1',
          localPath: '/ext/ref1.mp4',
          origin: 'referenced',
          sourcePath: '/ext/ref1.mp4',
        ),
      ],
    );
    await _pump(tester, fake);

    await _chooseImport(tester, 'フォルダを参照追加');

    expect(fake.folderCalls, 1);
    expect(find.text('1本を参照追加しました（コピーなし）'), findsOneWidget);
    expect(find.text('1本の動画'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
