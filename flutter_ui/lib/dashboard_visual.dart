import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import 'ui_motion.dart';

enum DashboardVisualStyle { particle, classic, smiley }

/// The slow decorative layer sits behind the status-card controls.
class DashboardCardAmbient extends StatefulWidget {
  const DashboardCardAmbient({super.key, required this.tone, required this.running});

  final Color tone;
  final bool running;

  @override
  State<DashboardCardAmbient> createState() => _DashboardCardAmbientState();
}

class _DashboardCardAmbientState extends State<DashboardCardAmbient>
    with SingleTickerProviderStateMixin {
  late final _phase = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 24),
    animationBehavior: AnimationBehavior.preserve,
  );
  bool _allowsLoop = false;

  void _syncLoop() {
    if (widget.running && _allowsLoop) {
      if (!_phase.isAnimating) _phase.repeat();
    } else if (_phase.isAnimating) {
      _phase.stop();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _allowsLoop = PreviewMotion.loops(context);
    _syncLoop();
  }

  @override
  void didUpdateWidget(covariant DashboardCardAmbient oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.running != widget.running) _syncLoop();
  }

  @override
  void dispose() {
    _phase.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: CustomPaint(
      painter: _DashboardAmbientPainter(
        widget.tone,
        widget.running && !PreviewMotion.reduced(context)
            ? _phase : const AlwaysStoppedAnimation(0.0),
      ),
    ),
  );
}

class _DashboardAmbientPainter extends CustomPainter {
  _DashboardAmbientPainter(this.tone, this.phase) : super(repaint: phase);

  final Color tone;
  final Animation<double> phase;

  @override
  void paint(Canvas canvas, Size size) {
    final wave = 1 - (2 * phase.value - 1).abs();
    const bounds = Rect.fromLTWH(-110, -110, 220, 220);
    canvas.save();
    canvas.translate(size.width - 90, 98);
    canvas.rotate(math.pi * wave);
    final scale = 0.95 + 0.08 * wave;
    canvas.scale(scale);
    canvas.drawRRect(
      RRect.fromRectAndCorners(
        bounds,
        topLeft: const Radius.elliptical(84, 99),
        topRight: const Radius.elliptical(136, 84),
        bottomRight: const Radius.elliptical(125, 136),
        bottomLeft: const Radius.elliptical(95, 121),
      ),
      Paint()..color = tone.withValues(alpha: 0.05),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _DashboardAmbientPainter oldDelegate) =>
      tone != oldDelegate.tone || phase != oldDelegate.phase;
}

/// Paints the complete hero, including its center mark, in a square viewport.
/// A repeating 0–1 [progress] drives the animation while running or switching.
/// Pass a fixed animation when reduced motion is requested.
class DashboardVisualPainter extends CustomPainter {
  DashboardVisualPainter(
    this.progress,
    this.tone,
    this.style, {
    required this.running,
    required this.busy,
  }) : super(repaint: running || busy ? progress : null);

  final Animation<double> progress;
  final Color tone;
  final DashboardVisualStyle style;
  final bool running;
  final bool busy;

  static const _turn = 2 * math.pi;
  static const _pointsPerBand = 160;
  static const _bandCount = 4;
  static final _sphere = _sampleSphere();

  // Shared unit sphere. Only the projected coordinates are updated per frame.
  static Float32List _sampleSphere() {
    const count = _pointsPerBand * _bandCount;
    final points = Float32List(count * 3);
    final random = math.Random(2022);
    const goldenAngle = math.pi * 0.7639320225;
    for (var i = 0; i < count; i++) {
      final y = 1 - 2 * (i + random.nextDouble()) / count;
      final azimuth = i * goldenAngle + (random.nextDouble() - 0.5) * 0.2;
      final radius = math.sqrt(1 - y * y) * (0.96 + random.nextDouble() * 0.04);
      final index = (i % _bandCount * _pointsPerBand + i ~/ _bandCount) * 3;
      points[index] = math.cos(azimuth) * radius;
      points[index + 1] = y;
      points[index + 2] = math.sin(azimuth) * radius;
    }
    return points;
  }

  late final _projection = List.generate(
    _bandCount,
    (_) => Float32List(_pointsPerBand * 2),
    growable: false,
  );
  late final _dotColors = [
    tone.withValues(alpha: 0.42),
    tone.withValues(alpha: 0.76),
    Color.lerp(tone, const Color(0xFF9AF8E8), 0.25)!,
    Color.lerp(tone, const Color(0xFFD8FFF6), 0.65)!.withValues(alpha: 0.92),
  ];
  late final _glow = ui.Gradient.radial(Offset.zero, 55, [
    tone.withValues(alpha: busy ? 0.28 : (running ? 0.20 : 0.11)),
    tone.withValues(alpha: 0),
  ]);
  late final _core = ui.Gradient.radial(const Offset(-6, -8), 32, [
    Color.lerp(tone, const Color(0xFFFFFFFF), 0.23)!,
    Color.lerp(tone, const Color(0xFF101C1C), 0.65)!,
    const Color(0xFF101C1C),
  ], const [0, 0.51, 1]);

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final phase = running || busy ? progress.value : 0.0;
    final pulse = (1 - math.cos(phase * _turn * 2)) / 2;
    canvas.save();
    canvas.translate(size.width / 2, size.height / 2);
    canvas.scale(size.shortestSide / 110);
    final paint = Paint()..shader = _glow;
    canvas.drawCircle(Offset.zero, 55, paint);
    paint.shader = null;

    switch (style) {
      case DashboardVisualStyle.particle:
        _paintParticles(canvas, paint, phase, pulse);
      case DashboardVisualStyle.classic:
        _paintOrbit(canvas, paint, phase, pulse);
      case DashboardVisualStyle.smiley:
        _paintFace(canvas, paint, phase, pulse);
    }
    canvas.restore();
  }

  void _paintParticles(Canvas canvas, Paint paint, double phase, double pulse) {
    final turn = phase * _turn * (busy ? 2 : 1) + 0.4;
    final sine = math.sin(turn);
    final cosine = math.cos(turn);
    final tilt = 0.18 + 0.10 * math.sin(phase * _turn);
    final tiltSine = math.sin(tilt);
    final tiltCosine = math.cos(tilt);
    final radius = busy ? 47 + pulse * 4 : 48.0;

    paint.strokeCap = StrokeCap.round;
    for (var band = 0; band < _bandCount; band++) {
      final positions = _projection[band];
      var point = band * _pointsPerBand * 3;
      for (var i = 0; i < positions.length; i += 2) {
        final x = _sphere[point++];
        final y = _sphere[point++];
        final z = _sphere[point++];
        final horizontal = x * cosine + z * sine;
        final depth = z * cosine - x * sine;
        final perspective =
            radius * (1 + (y * tiltSine + depth * tiltCosine) * 0.17);
        positions[i] = horizontal * perspective;
        positions[i + 1] = (y * tiltCosine - depth * tiltSine) * perspective;
      }
      paint
        ..color = _dotColors[band]
        ..strokeWidth = 0.95 + 0.26 * band;
      canvas.drawRawPoints(ui.PointMode.points, positions, paint);
    }
    _paintCenterMark(canvas, paint, phase, _particleDiamond, 7);
  }

  static final _outerOrbit = _buildOuterOrbit();

  static Path _buildOuterOrbit() {
    const bounds = Rect.fromLTRB(-51, -51, 51, 51);
    final path = Path();
    for (var i = 0; i < 32; i++) {
      path.addArc(bounds, i * _turn / 32, 0.10);
    }
    return path;
  }

  void _paintOrbit(Canvas canvas, Paint paint, double phase, double pulse) {
    final orbit = phase * _turn * (busy ? 3 : 1);
    final inner = busy ? 39 + pulse * 3 : 40.0;
    paint
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = tone.withValues(alpha: 0.32);
    canvas.drawCircle(Offset.zero, inner, paint);
    paint.color = Color.lerp(tone, const Color(0xFF6597DB), 0.52)!
        .withValues(alpha: 0.42);
    canvas.save();
    canvas.rotate(orbit);
    canvas.drawPath(_outerOrbit, paint);
    canvas.restore();

    paint
      ..style = PaintingStyle.fill
      ..shader = _core;
    canvas.drawCircle(Offset.zero, 24, paint);
    paint
      ..shader = null
      ..style = PaintingStyle.stroke
      ..color = tone.withValues(alpha: 0.48);
    canvas.drawCircle(Offset.zero, 24, paint);

    final satellite = Offset(math.sin(orbit), -math.cos(orbit)) * 44;
    paint
      ..style = PaintingStyle.fill
      ..color = tone.withValues(alpha: 0.24);
    canvas.drawCircle(satellite, 5, paint);
    canvas.drawCircle(
      satellite,
      2.5,
      paint..color = Color.lerp(tone, const Color(0xFF8CEAFF), 0.55)!,
    );
    _paintCenterMark(canvas, paint, phase, _classicDiamond, 8);
  }

  static Path _diamond(double radius) => Path()
    ..moveTo(0, -radius)
    ..lineTo(radius, 0)
    ..lineTo(0, radius)
    ..lineTo(-radius, 0)
    ..close();

  static final _particleDiamond = _diamond(7);
  static final _classicDiamond = _diamond(8);
  static final _diamondCenter = _diamond(3.3);

  void _paintCenterMark(
    Canvas canvas,
    Paint paint,
    double phase,
    Path diamond,
    double radius,
  ) {
    paint
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 1.35
      ..color = const Color(0xFFEEF1FF);
    if (busy) {
      canvas.drawCircle(
        Offset.zero,
        radius,
        paint..color = const Color(0x55EEF1FF),
      );
      canvas.drawArc(
        Rect.fromCircle(center: Offset.zero, radius: radius),
        phase * _turn * 3,
        _turn * 0.28,
        false,
        paint..color = const Color(0xFFEEF1FF),
      );
      return;
    }
    canvas.drawPath(diamond, paint);
    canvas.drawPath(_diamondCenter, paint..style = PaintingStyle.fill);
  }

  // FaceMark's rounded scanner corners and hooked nose, in its 24-unit space.
  static final _faceFrame = Path()
    ..moveTo(3.5, 7.5)
    ..lineTo(3.5, 5.5)
    ..quadraticBezierTo(3.5, 3.5, 5.5, 3.5)
    ..lineTo(7.5, 3.5)
    ..moveTo(16.5, 3.5)
    ..lineTo(18.5, 3.5)
    ..quadraticBezierTo(20.5, 3.5, 20.5, 5.5)
    ..lineTo(20.5, 7.5)
    ..moveTo(20.5, 16.5)
    ..lineTo(20.5, 18.5)
    ..quadraticBezierTo(20.5, 20.5, 18.5, 20.5)
    ..lineTo(16.5, 20.5)
    ..moveTo(7.5, 20.5)
    ..lineTo(5.5, 20.5)
    ..quadraticBezierTo(3.5, 20.5, 3.5, 18.5)
    ..lineTo(3.5, 16.5)
    ..moveTo(12.5, 8.5)
    ..lineTo(12.5, 12.5)
    ..quadraticBezierTo(12.5, 13.5, 11.5, 13.5);

  void _paintFace(Canvas canvas, Paint paint, double phase, double pulse) {
    final breath = (1 - math.cos(phase * _turn)) / 2;
    final scale = 4.1 * (1 + (busy ? 0.045 * pulse : 0.018 * breath));
    final blink = running && !busy
        ? 1 - 0.92 * math.max(0.0, 1 - (phase - 0.73).abs() / 0.035)
        : 1.0;
    final mouthDepth = busy
        ? 3.1 + pulse * 0.65
        : (running ? 3.6 - 0.5 * breath : -3.0);

    canvas.save();
    canvas.scale(scale);
    canvas.translate(-12, -12);
    paint
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 1
      ..color = busy
          ? const Color(0xFF0A84FF)
          : (running ? const Color(0xFF30D158) : tone);
    canvas.drawPath(_faceFrame, paint);
    for (final x in const [8.5, 16.5]) {
      canvas.drawLine(Offset(x, 9 - blink / 2), Offset(x, 9 + blink / 2), paint);
    }
    final mouth = Path()
      ..moveTo(8.5, 15.5)
      ..quadraticBezierTo(12, 15.5 + mouthDepth, 15.5, 15.5);
    canvas.drawPath(mouth, paint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant DashboardVisualPainter oldDelegate) =>
      oldDelegate.tone != tone ||
      oldDelegate.style != style ||
      oldDelegate.running != running ||
      oldDelegate.busy != busy ||
      ((running || busy) && oldDelegate.progress != progress);
}
