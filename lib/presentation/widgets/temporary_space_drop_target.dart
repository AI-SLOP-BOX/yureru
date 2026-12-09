import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app_state.dart';
import '../theme.dart';

/// Adds dragged library media to the existing temporary Space.
///
/// This wraps only an existing Space control; it does not add or keep a Space
/// panel visible. Tapping the wrapped control keeps its original behavior.
class TemporarySpaceDropTarget extends ConsumerWidget {
  const TemporarySpaceDropTarget({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final library = ref.watch(libraryProvider);
    return DragTarget<List<String>>(
      onWillAcceptWithDetails: (details) =>
          details.data.any((id) => library.byId(id) != null),
      onAcceptWithDetails: (details) {
        final next = [...ref.read(temporarySpaceProvider)];
        for (final id in details.data) {
          if (ref.read(libraryProvider).byId(id) != null) next.add(id);
        }
        ref.read(temporarySpaceProvider.notifier).state = next;
      },
      builder: (context, candidates, rejected) {
        final accepting = candidates.isNotEmpty;
        return AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          decoration: BoxDecoration(
            color: accepting
                ? themeAccent(context).withValues(alpha: 0.18)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(12),
            border: accepting
                ? Border.all(color: themeAccent(context), width: 1.5)
                : null,
          ),
          child: child,
        );
      },
    );
  }
}
