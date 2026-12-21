import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yureru/app_state.dart';
import 'package:yureru/domain/models.dart';
import 'package:yureru/presentation/i18n.dart';
import 'package:yureru/presentation/widgets/track_actions.dart';

void main() {
  testWidgets('queue title menu moves the selected item up and down', (
    tester,
  ) async {
    final first = MediaItem(title: '一番目', localPath: '/tmp/first.mp4');
    final second = MediaItem(title: '二番目', localPath: '/tmp/second.mp4');
    late ProviderContainer container;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [activeLanguageCodeProvider.overrideWithValue('ja')],
        child: Builder(
          builder: (context) {
            container = ProviderScope.containerOf(context);
            return MaterialApp(
              home: Scaffold(
                body: Consumer(
                  builder: (context, ref, _) {
                    final queue = ref.watch(queueProvider);
                    return Center(
                      child: TrackContextMenuRegion(
                        ref: ref,
                        media: second,
                        queueIndex: queue.queue.indexOf(second.id),
                        queueLength: queue.queue.length,
                        child: const SizedBox(
                          width: 240,
                          height: 80,
                          child: Text('二番目'),
                        ),
                      ),
                    );
                  },
                ),
              ),
            );
          },
        ),
      ),
    );

    container.read(queueProvider.notifier).start([
      first.id,
      second.id,
    ], shuffle: false);
    await tester.pump();
    await tester.longPress(find.text('二番目'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('ひとつ上へ'));
    await tester.pumpAndSettle();
    expect(container.read(queueProvider).queue, [second.id, first.id]);

    await tester.longPress(find.text('二番目'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('ひとつ下へ'));
    await tester.pumpAndSettle();
    expect(container.read(queueProvider).queue, [first.id, second.id]);
  });
}
