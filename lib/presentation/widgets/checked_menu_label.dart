import 'package:flutter/material.dart';

/// A selected menu label with a consistent checkmark column.
class CheckedMenuLabel extends StatelessWidget {
  const CheckedMenuLabel({
    super.key,
    required this.checked,
    required this.child,
  });

  final bool checked;
  final Widget child;

  @override
  Widget build(BuildContext context) => Semantics(
    checked: checked,
    child: Row(
      children: [
        SizedBox(
          width: 24,
          child: checked ? const Icon(Icons.check_rounded, size: 18) : null,
        ),
        const SizedBox(width: 6),
        Expanded(child: child),
      ],
    ),
  );
}
