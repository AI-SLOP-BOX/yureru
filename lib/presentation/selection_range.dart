import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Adds standard desktop selection keys to a list with local selection state.
/// Text fields keep their native select-all behavior.
class SelectionShortcutRegion extends StatelessWidget {
  const SelectionShortcutRegion({
    super.key,
    required this.child,
    required this.onClear,
    this.onSelectAll,
  });

  final Widget child;
  final VoidCallback onClear;
  final VoidCallback? onSelectAll;

  bool get _textEntryHasFocus {
    final focusedContext = FocusManager.instance.primaryFocus?.context;
    return focusedContext?.widget is EditableText;
  }

  @override
  Widget build(BuildContext context) {
    final bindings = <ShortcutActivator, VoidCallback>{
      const SingleActivator(LogicalKeyboardKey.escape): () {
        if (!_textEntryHasFocus) onClear();
      },
    };
    if (onSelectAll != null) {
      bindings[const SingleActivator(
        LogicalKeyboardKey.keyA,
        meta: true,
      )] = () {
        if (!_textEntryHasFocus) onSelectAll!();
      };
      bindings[const SingleActivator(
        LogicalKeyboardKey.keyA,
        control: true,
      )] = () {
        if (!_textEntryHasFocus) onSelectAll!();
      };
    }
    return Focus(
      autofocus: true,
      child: CallbackShortcuts(bindings: bindings, child: child),
    );
  }
}

// ignore: deprecated_member_use
/// Shift-click extends the selection from the last clicked row, like a file
/// manager. Plain click toggles one row and resets the anchor.
String? toggleSelectionInRange({
  required Set<String> selected,
  required List<String> order,
  required String id,
  required String? anchor,
  bool shift = false,
}) {
  if (shift && anchor != null && order.contains(anchor) && order.contains(id)) {
    final start = order.indexOf(anchor);
    final end = order.indexOf(id);
    for (var i = math.min(start, end); i <= math.max(start, end); i++) {
      selected.add(order[i]);
    }
  } else if (!selected.remove(id)) {
    selected.add(id);
  }
  return id;
}

bool get isShiftSelectionPressed =>
    HardwareKeyboard.instance.isShiftPressed ||
    // ignore: deprecated_member_use
    RawKeyboard.instance.keysPressed.any(
      (key) =>
          key == LogicalKeyboardKey.shift ||
          key == LogicalKeyboardKey.shiftLeft ||
          key == LogicalKeyboardKey.shiftRight,
    );
