import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Window-to-window symbol used by the detached PiP action.
/// The arrow reverses when PiP is active to show the return action.
class PipWindowIcon extends StatelessWidget {
  const PipWindowIcon({
    super.key,
    required this.size,
    this.isPipActive = false,
    this.color = Colors.white,
  });

  final double size;
  final bool isPipActive;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final targetAngle = (isPipActive ? 212.0 : 39.0) * math.pi / 180;
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(end: targetAngle),
      duration: const Duration(milliseconds: 280),
      curve: Curves.easeInOutCubic,
      builder: (context, angle, _) => CustomPaint(
        size: Size.square(size),
        painter: _PipWindowIconPainter(arrowAngle: angle, color: color),
      ),
    );
  }
}

class _PipWindowIconPainter extends CustomPainter {
  const _PipWindowIconPainter({required this.arrowAngle, required this.color});

  final double arrowAngle;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final scale = math.min(size.width / 40, size.height / 32);
    final offset = Offset(
      (size.width - 40 * scale) / 2,
      (size.height - 32 * scale) / 2,
    );
    canvas.save();
    canvas.translate(offset.dx, offset.dy);
    canvas.scale(scale);

    final rear = RRect.fromRectAndRadius(
      const Rect.fromLTWH(3, 3, 21, 15),
      const Radius.circular(2.5),
    );
    canvas.drawRRect(
      rear,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.8,
    );

    final front = RRect.fromRectAndRadius(
      const Rect.fromLTWH(12, 10, 21, 14),
      const Radius.circular(2.5),
    );
    canvas.drawRRect(front, Paint()..color = color);

    canvas.save();
    canvas.translate(8.2, 9.1);
    canvas.rotate(arrowAngle);
    canvas.translate(-8.2, -9.1);
    final arrow = Path()
      ..moveTo(2.8, 7.8)
      ..lineTo(8.3, 7.8)
      ..lineTo(8.3, 5.6)
      ..lineTo(13.8, 9.1)
      ..lineTo(8.3, 12.6)
      ..lineTo(8.3, 10.4)
      ..lineTo(2.8, 10.4)
      ..close();
    canvas.drawPath(arrow, Paint()..color = color);
    canvas.restore();
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _PipWindowIconPainter oldDelegate) =>
      oldDelegate.arrowAngle != arrowAngle || oldDelegate.color != color;
}
