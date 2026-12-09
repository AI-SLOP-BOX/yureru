import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

const _brandWaveColors = [
  Color(0xFF38BDF8),
  Color(0xFF8B5CF6),
  Color(0xFFEC4899),
];

/// Gradient Y mark traced from the supplied Y logo artwork.
class YureruMark extends StatelessWidget {
  final double size;
  const YureruMark({super.key, this.size = 40});

  @override
  Widget build(BuildContext context) => SvgPicture.asset(
    'assets/brand/y.svg',
    width: size,
    height: size,
    semanticsLabel: 'Yureru',
  );
}

class YureruMarkButton extends StatelessWidget {
  final VoidCallback onPressed;
  final String tooltip;
  final bool revealed;
  final bool active;
  final Key? buttonKey;
  final double size;

  const YureruMarkButton({
    super.key,
    required this.onPressed,
    required this.tooltip,
    this.revealed = false,
    this.active = false,
    this.buttonKey,
    this.size = 24,
  });

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    final flipped = revealed || active;
    return Tooltip(
      message: tooltip,
      child: Material(
        key: buttonKey,
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: onPressed,
          child: SizedBox(
            width: size + 8,
            height: size + 8,
            child: Center(
              child: AnimatedRotation(
                turns: flipped ? 0.5 : 0,
                duration: const Duration(milliseconds: 260),
                curve: Curves.easeInOutCubic,
                child: active
                    ? ColorFiltered(
                        colorFilter: ColorFilter.mode(accent, BlendMode.srcIn),
                        child: YureruMark(size: size),
                      )
                    : YureruMark(size: size),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Crisp, vector-rendered animated wave logo blended with soundwave aesthetics.
class YureruWaveLogo extends StatefulWidget {
  final double size;
  final bool animate;
  final Color? tint;
  const YureruWaveLogo({
    super.key,
    this.size = 36,
    this.animate = false,
    this.tint,
  });

  @override
  State<YureruWaveLogo> createState() => _YureruWaveLogoState();
}

class _YureruWaveLogoState extends State<YureruWaveLogo>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 4),
    );
    if (widget.animate) _ctrl.repeat();
  }

  @override
  void didUpdateWidget(covariant YureruWaveLogo oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.animate != oldWidget.animate) {
      if (widget.animate) {
        _ctrl.repeat();
      } else {
        _ctrl.stop();
      }
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: AnimatedBuilder(
        animation: _ctrl,
        builder: (context, _) {
          return CustomPaint(
            painter: _WaveLogoPainter(
              phase: _ctrl.value * 2 * math.pi,
              tint: widget.tint,
            ),
          );
        },
      ),
    );
  }
}

class _BarData {
  final double xRatio;
  final double baseH;
  final double animAmp;
  final double speedMult;
  final Color color;
  const _BarData({
    required this.xRatio,
    required this.baseH,
    required this.animAmp,
    required this.speedMult,
    required this.color,
  });
}

class _WaveLogoPainter extends CustomPainter {
  final double phase;
  final Color? tint;
  _WaveLogoPainter({required this.phase, required this.tint});

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    final colors = tint == null ? _brandWaveColors : [tint!, tint!, tint!];
    final glowPaint = Paint()
      ..shader = RadialGradient(
        colors: [
          colors[1].withValues(alpha: 0.18),
          colors[0].withValues(alpha: 0.05),
          Colors.transparent,
        ],
      ).createShader(Rect.fromLTWH(0, 0, w, h));
    canvas.drawCircle(Offset(w / 2, h / 2), w * 0.48, glowPaint);

    // Three sleek fluid wave pills
    final bars = [
      _BarData(
        xRatio: 0.28,
        baseH: 0.45,
        animAmp: 0.12,
        speedMult: 1.0,
        color: colors[0],
      ),
      _BarData(
        xRatio: 0.50,
        baseH: 0.70,
        animAmp: 0.16,
        speedMult: 1.4,
        color: colors[1],
      ),
      _BarData(
        xRatio: 0.72,
        baseH: 0.48,
        animAmp: 0.10,
        speedMult: 1.2,
        color: colors[2],
      ),
    ];

    for (final bar in bars) {
      final barW = w * 0.14;
      final currentHeightRatio =
          (bar.baseH + math.sin(phase * bar.speedMult) * bar.animAmp).clamp(
            0.2,
            0.85,
          );
      final barH = h * currentHeightRatio;
      final x = w * bar.xRatio - barW / 2;
      final y = (h - barH) / 2;

      final rect = RRect.fromRectAndRadius(
        Rect.fromLTWH(x, y, barW, barH),
        Radius.circular(barW / 2),
      );

      canvas.drawRRect(
        rect,
        Paint()
          ..color = bar.color.withValues(alpha: 0.3)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4),
      );

      final barPaint = Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [bar.color, bar.color.withValues(alpha: 0.75)],
        ).createShader(Rect.fromLTWH(x, y, barW, barH));

      canvas.drawRRect(rect, barPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _WaveLogoPainter oldDelegate) {
    return oldDelegate.phase != phase || oldDelegate.tint != tint;
  }
}

class YureruBrandHeader extends StatelessWidget {
  final double iconSize;
  final bool animate;
  final Color? color;
  const YureruBrandHeader({
    super.key,
    this.iconSize = 32,
    this.animate = false,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    final textColor =
        color ??
        (Theme.of(context).brightness == Brightness.dark
            ? Colors.white
            : const Color(0xFF242424));
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        YureruWaveLogo(size: iconSize, animate: animate),
        const SizedBox(width: 10),
        Text(
          'Yureru',
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w800,
            letterSpacing: -0.5,
            color: textColor,
          ),
        ),
      ],
    );
  }
}
