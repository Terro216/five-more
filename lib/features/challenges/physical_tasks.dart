import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:sensors_plus/sensors_plus.dart';

import '../../app/theme.dart';
import '../../l10n/strings.dart';
import 'challenge_models.dart';

String qrFingerprint(String value) =>
    'fm:sha256:${sha256.convert(utf8.encode(value))}';

String? matchQrCode(Iterable<String> codes, String? expected) {
  final values = codes.where((v) => v.isNotEmpty && v.length <= 2048).toSet();
  if (expected == null) return values.length == 1 ? values.single : null;
  final hashed = RegExp(r'^fm:sha256:[0-9a-f]{64}$').hasMatch(expected);
  return values
      .where((v) => (hashed ? qrFingerprint(v) : v) == expected)
      .firstOrNull;
}

class QrTask extends StatefulWidget {
  const QrTask({
    super.key,
    this.expected,
    required this.onMatched,
    this.onMistake,
  });
  final String? expected;
  final ValueChanged<String> onMatched;
  final VoidCallback? onMistake;
  @override
  State<QrTask> createState() => _QrTaskState();
}

class _QrTaskState extends State<QrTask> with WidgetsBindingObserver {
  final _camera = MobileScannerController(
    formats: [BarcodeFormat.qrCode],
    autoStart: false,
  );
  bool _started = false, _done = false, _visible = true, _foreground = true;
  String? _error;
  Future<void> _cameraQueue = Future<void>.value();
  bool get _canScan => mounted && _started && !_done && _visible && _foreground;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _foreground =
        (WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed) ==
        AppLifecycleState.resumed;
  }

  Future<void> _start() async {
    setState(() {
      _started = true;
      _error = null;
    });
    await WidgetsBinding.instance.endOfFrame;
    if (_canScan) await _resume();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _visible = TickerMode.valuesOf(context).enabled;
    if (!_visible && _started && !_done) {
      _started = false;
      unawaited(_stop());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final wasActive = _foreground;
    _foreground = state == AppLifecycleState.resumed;
    if (!_visible || !_started || _done || wasActive == _foreground) return;
    unawaited(_foreground ? _resume() : _stop());
  }

  Future<void> _closeCamera() async {
    try {
      await _camera.stop();
    } catch (_) {
      // The OS may already have released it.
    }
  }

  Future<void> _stop() =>
      _cameraQueue = _cameraQueue.then((_) => _closeCamera());

  Future<void> _resume() => _cameraQueue = _cameraQueue.then((_) async {
    if (!_canScan) return;
    try {
      await _camera.start();
      if (!_canScan) {
        await _closeCamera();
      } else if (_error != null) {
        setState(() => _error = null);
      }
    } catch (_) {
      if (_canScan) setState(() => _error = appStrings.cameraPermissionHint);
    }
  });

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _done = true;
    unawaited(_stop().then((_) => _camera.dispose()).catchError((Object _) {}));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text(
        widget.expected == null
            ? context.strings.chooseAQrCodeSomewhereYoullNeed
            : context.strings.walkToYourQrCodeAndPoint,
        style: TextStyle(color: context.palette.muted, height: 1.5),
      ),
      const SizedBox(height: 16),
      if (kIsWeb)
        Text(context.strings.qrMobileOnly)
      else if (!_started)
        FilledButton.icon(
          onPressed: _start,
          icon: const Icon(Icons.qr_code_scanner_rounded),
          label: Text(context.strings.openCamera),
        )
      else
        SizedBox(
          height: 280,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(16),
            child: MobileScanner(
              controller: _camera,
              errorBuilder: (context, error) => Center(
                child: Text(
                  context.strings.cameraUnavailableCheckCameraPermission(
                    error.errorCode.name,
                  ),
                  textAlign: TextAlign.center,
                ),
              ),
              onDetect: (capture) {
                if (!_canScan) return;
                final codes = capture.barcodes
                    .map((b) => b.rawValue)
                    .whereType<String>()
                    .where((v) => v.isNotEmpty && v.length <= 2048)
                    .toSet();
                if (codes.isEmpty) return;
                final value = matchQrCode(codes, widget.expected);
                if (value == null && widget.expected == null) {
                  setState(() => _error = context.strings.qrOneOnly);
                  return;
                }
                if (value != null) {
                  _done = true;
                  unawaited(_stop());
                  widget.onMatched(value);
                } else {
                  if (widget.onMistake != null) {
                    _done = true;
                    unawaited(_stop());
                    widget.onMistake!();
                    return;
                  }
                  setState(() => _error = context.strings.qrMismatch);
                }
              },
            ),
          ),
        ),
      if (_error != null)
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Text(
            _error!,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ),
      if (_started && !_done)
        TextButton(
          onPressed: _resume,
          child: Text(context.strings.retryCamera),
        ),
    ],
  );
}

Future<String?> registerQr(BuildContext context) => Navigator.push<String>(
  context,
  MaterialPageRoute(
    builder: (context) => Scaffold(
      appBar: AppBar(title: Text(context.strings.registerQrCode)),
      body: Padding(
        padding:
            MediaQuery.paddingOf(context).copyWith(top: 0) +
            const EdgeInsets.all(24),
        child: SingleChildScrollView(
          child: QrTask(
            onMatched: (code) => Navigator.pop(context, qrFingerprint(code)),
          ),
        ),
      ),
    ),
  ),
);

class ShakeCounter {
  ShakeCounter(this.target, {this.minimumDuration = Duration.zero});
  factory ShakeCounter.forDifficulty(ChallengeDifficulty difficulty) =>
      ShakeCounter(
        [12, 28, 60, 100][difficulty.index],
        minimumDuration: Duration(seconds: [0, 8, 20, 40][difficulty.index]),
      );
  final int target;
  final Duration minimumDuration;
  Duration? _started;
  int count = 0;
  int _direction = 0;
  Duration? _last;
  bool add(double x, double y, double z, Duration elapsed) {
    if (count >= target) return true;
    if (![x, y, z].every((axis) => axis.isFinite)) return false;
    final axes = [x, y, z]..sort((a, b) => b.abs().compareTo(a.abs()));
    final peak = axes.first;
    if (!peak.isFinite || peak.abs() < 9) return false;
    if (_last != null && elapsed - _last! < const Duration(milliseconds: 160)) {
      return false;
    }
    final direction = peak >= 0 ? 1 : -1;
    if (direction == _direction) return false;
    if (_last != null && elapsed - _last! > const Duration(seconds: 2)) {
      count = max(0, count - 3);
      _started = elapsed;
    }
    _started ??= elapsed;
    // Duration and repetitions both matter. More force never earns extra credit.
    _last = elapsed;
    _direction = direction;
    if (count == target - 1 && elapsed - _started! < minimumDuration) {
      return false;
    }
    count++;
    return count >= target;
  }
}

class ShakeTask extends StatefulWidget {
  const ShakeTask({
    super.key,
    required this.difficulty,
    required this.onComplete,
  });
  final ChallengeDifficulty difficulty;
  final VoidCallback onComplete;
  @override
  State<ShakeTask> createState() => _ShakeTaskState();
}

class _ShakeTaskState extends State<ShakeTask> with WidgetsBindingObserver {
  late final _counter = ShakeCounter.forDifficulty(widget.difficulty);
  final _clock = Stopwatch();
  StreamSubscription<UserAccelerometerEvent>? _subscription;
  String? _error;
  bool _complete = false;
  bool _visible = true, _foreground = true;
  int _epoch = 0;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _foreground =
        (WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed) ==
        AppLifecycleState.resumed;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _visible = TickerMode.valuesOf(context).enabled;
    _updateSensor();
  }

  void _updateSensor() {
    if (!_foreground || !_visible || _complete) {
      _epoch++;
      _clock.stop();
      unawaited(_subscription?.cancel());
      _subscription = null;
      return;
    }
    if (_subscription != null) return;
    final epoch = ++_epoch;
    if (kIsWeb) {
      _error = appStrings.shakeIsAvailableOnPhonesTheBrowser;
      return;
    }
    _clock.start();
    _subscription =
        userAccelerometerEventStream(
          samplingPeriod: SensorInterval.gameInterval,
        ).listen(
          (event) {
            if (!mounted || _complete || epoch != _epoch) return;
            final before = _counter.count;
            final done = _counter.add(
              event.x,
              event.y,
              event.z,
              _clock.elapsed,
            );
            if (before != _counter.count || _error != null) {
              setState(() => _error = null);
            }
            if (done) {
              _complete = true;
              unawaited(_subscription?.cancel());
              widget.onComplete();
            }
          },
          onError: (_) {
            if (mounted && epoch == _epoch) {
              setState(
                () => _error =
                    appStrings.motionSensorUnavailableYouCanUseEmergency,
              );
            }
          },
        );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _updateSensor();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_subscription?.cancel());
    _clock.stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      Icon(Icons.vibration_rounded, size: 64, color: context.palette.morning),
      const SizedBox(height: 24),
      Text(
        context.strings.wakeUpYourPhone,
        style: TextStyle(fontSize: 24, fontWeight: FontWeight.w600),
      ),
      const SizedBox(height: 12),
      Text(
        context.strings.shakeInstructions,
        style: TextStyle(color: context.palette.muted),
        textAlign: TextAlign.center,
      ),
      const SizedBox(height: 12),
      Text(
        context.strings.shakeCount(
          _counter.count,
          _counter.target,
          _counter.minimumDuration == Duration.zero
              ? ''
              : context.strings.atLeastS(_counter.minimumDuration.inSeconds),
        ),
        textAlign: TextAlign.center,
      ),
      const SizedBox(height: 24),
      Text(
        '${(_counter.count / _counter.target * 100).round()}%',
        key: const ValueKey('shake-progress'),
        style: TextStyle(fontSize: 32, color: context.palette.morning),
      ),
      const SizedBox(height: 12),
      LinearProgressIndicator(
        value: _counter.count / _counter.target,
        semanticsLabel: context.strings.shakeProgress,
        semanticsValue: '${(_counter.count / _counter.target * 100).round()}%',
      ),
      if (_error != null)
        Padding(
          padding: const EdgeInsets.only(top: 16),
          child: Text(_error!, textAlign: TextAlign.center),
        ),
    ],
  );
}

/// Deterministic, bounded physics; walls are swept in small substeps.
class TiltMaze {
  TiltMaze(ChallengeDifficulty difficulty) : level = difficulty.index;
  final int level;
  Offset ball = const Offset(.1, .1), velocity = Offset.zero;
  final start = const Offset(.1, .1), goal = const Offset(.9, .9);
  double get radius => .025;
  List<Rect> get walls => [
    const Rect.fromLTWH(.24, 0, .035, .72),
    const Rect.fromLTWH(.49, .28, .035, .72),
    const Rect.fromLTWH(.74, 0, .035, .72),
  ];
  List<Offset> get holes => [
    const Offset(.38, .72),
    const Offset(.64, .28),
    if (level >= 1) const Offset(.86, .58),
    if (level >= 2) const Offset(.12, .53),
    if (level >= 3) ...[const Offset(.37, .4), const Offset(.62, .6)],
  ];
  void reset() {
    ball = start;
    velocity = Offset.zero;
  }

  bool _blocked(Offset point) =>
      point.dx < radius ||
      point.dy < radius ||
      point.dx > 1 - radius ||
      point.dy > 1 - radius ||
      walls.any((wall) => wall.inflate(radius).contains(point));

  /// -1: fell into a hole, 1: goal, 0: keep going.
  int step(Offset tilt, double seconds) {
    if (!tilt.dx.isFinite || !tilt.dy.isFinite) return 0;
    final dt = seconds.clamp(0.0, .05) / 5;
    for (var i = 0; i < 5; i++) {
      velocity = (velocity + tilt * dt * .8) * .97;
      if (velocity.distance > .65) {
        velocity = velocity / velocity.distance * .65;
      }
      final dx = ball + Offset(velocity.dx * dt, 0);
      if (!_blocked(dx)) {
        ball = dx;
      } else {
        velocity = Offset(-velocity.dx * .15, velocity.dy);
      }
      final dy = ball + Offset(0, velocity.dy * dt);
      if (!_blocked(dy)) {
        ball = dy;
      } else {
        velocity = Offset(velocity.dx, -velocity.dy * .15);
      }
      if (holes.any((hole) => (ball - hole).distance < .032 + level * .003)) {
        reset();
        return -1;
      }
      if ((ball - goal).distance < .045) return 1;
    }
    return 0;
  }
}

class MazeTask extends StatefulWidget {
  const MazeTask({
    super.key,
    required this.difficulty,
    required this.onComplete,
    required this.onMistake,
    this.practice = false,
  });
  final ChallengeDifficulty difficulty;
  final VoidCallback onComplete, onMistake;
  final bool practice;
  @override
  State<MazeTask> createState() => _MazeTaskState();
}

class _MazeTaskState extends State<MazeTask> with WidgetsBindingObserver {
  late final _maze = TiltMaze(widget.difficulty);
  Offset _tilt = Offset.zero, _neutral = Offset.zero;
  StreamSubscription<AccelerometerEvent>? _sensor;
  Timer? _timer;
  bool _active = true, _done = false, _received = false, _visible = true;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _visible = TickerMode.valuesOf(context).enabled;
    _updateMotion();
  }

  String? _error;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _active =
        (WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed) ==
        AppLifecycleState.resumed;
  }

  void _updateMotion() {
    if (!_visible || !_active || _done) {
      _tilt = Offset.zero;
      _maze.velocity = Offset.zero;
      _timer?.cancel();
      _timer = null;
      unawaited(_sensor?.cancel());
      _sensor = null;
      return;
    }
    if (_timer != null) return;
    if (!kIsWeb) {
      _sensor =
          accelerometerEventStream(
            samplingPeriod: SensorInterval.gameInterval,
          ).listen(
            (e) {
              if (!_active || !_visible) return;
              final value = Offset(-e.x, e.y);
              if (!_received) {
                _neutral = value;
                _received = true;
              }
              _tilt = (value - _neutral) / 4;
            },
            onError: (_) {
              if (mounted) {
                setState(
                  () => _error = appStrings.tiltSensorUnavailableYouCanStillUse,
                );
              }
            },
          );
    }
    _timer = Timer.periodic(const Duration(milliseconds: 20), (_) {
      if (!mounted || !_active || !_visible || _done) return;
      if (_tilt.distanceSquared < .0001 &&
          _maze.velocity.distanceSquared < .0001) {
        return;
      }
      final result = _maze.step(_tilt, .02);
      setState(() {});
      if (result == 1) {
        _done = true;
        widget.onComplete();
      }
      if (result == -1) widget.onMistake();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _active = state == AppLifecycleState.resumed;
    _updateMotion();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_sensor?.cancel());
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      Text(
        context.strings.guideTheBallToTheFinish,
        style: TextStyle(fontSize: 22, fontWeight: FontWeight.w600),
      ),
      const SizedBox(height: 8),
      Text(
        kIsWeb
            ? context.strings.inThisPreviewDragOnTheBoard
            : context.strings.tiltYourPhoneFallingIntoAHole,
        style: TextStyle(color: context.palette.muted),
        textAlign: TextAlign.center,
      ),
      const SizedBox(height: 16),
      AspectRatio(
        aspectRatio: 1,
        child: LayoutBuilder(
          builder: (context, constraints) => GestureDetector(
            onPanUpdate: kIsWeb && widget.practice
                ? (e) {
                    _tilt =
                        (e.localPosition / constraints.maxWidth -
                            const Offset(.5, .5)) *
                        3;
                  }
                : null,
            onPanEnd: (_) => _tilt = Offset.zero,
            child: CustomPaint(painter: _MazePainter(_maze, context.palette)),
          ),
        ),
      ),
      if (_error != null) Text(_error!),
      const SizedBox(height: 16),
      OutlinedButton.icon(
        key: const ValueKey('calibrate-tilt'),
        onPressed: () {
          _neutral += _tilt * 4;
          _tilt = Offset.zero;
          _maze.velocity = Offset.zero;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(context.strings.tiltCalibrated),
              duration: Duration(seconds: 2),
            ),
          );
        },
        icon: const Icon(Icons.screen_rotation_rounded),
        label: Text(context.strings.calibrateTilt, textAlign: TextAlign.center),
      ),
      const SizedBox(height: 8),
      Text(
        context.strings.tiltCalibrationHint,
        style: TextStyle(color: context.palette.muted, fontSize: 12),
        textAlign: TextAlign.center,
      ),
    ],
  );
}

class _MazePainter extends CustomPainter {
  _MazePainter(this.maze, this.palette);
  final AppPalette palette;
  final TiltMaze maze;
  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRRect(
      RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(12)),
      Paint()..color = palette.panel,
    );
    for (final wall in maze.walls) {
      canvas.drawRect(
        Rect.fromLTRB(
          wall.left * size.width,
          wall.top * size.height,
          wall.right * size.width,
          wall.bottom * size.height,
        ),
        Paint()..color = palette.muted,
      );
    }
    for (final hole in maze.holes) {
      canvas.drawCircle(
        Offset(hole.dx * size.width, hole.dy * size.height),
        (.032 + maze.level * .003) * size.width,
        Paint()..color = Colors.black,
      );
    }
    canvas.drawCircle(
      Offset(maze.goal.dx * size.width, maze.goal.dy * size.height),
      .05 * size.width,
      Paint()..color = palette.green,
    );
    canvas.drawCircle(
      Offset(maze.ball.dx * size.width, maze.ball.dy * size.height),
      maze.radius * size.width,
      Paint()..color = palette.morning,
    );
  }

  @override
  bool shouldRepaint(_MazePainter old) => true;
}
