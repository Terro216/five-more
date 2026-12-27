import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../app/theme.dart';
import '../../l10n/strings.dart';
import '../../services/phrase_library.dart';
import '../../widgets/emergency_stop.dart';
import 'challenge_models.dart';
import 'flag_models.dart';
import 'flag_task.dart';
import 'nfc_task.dart';
import 'physical_tasks.dart';

/// An offline challenge flow. The host owns alarm playback and dismissal.
class ChallengeScreen extends StatefulWidget {
  const ChallengeScreen({
    super.key,
    required this.kind,
    required this.difficulty,
    required this.onComplete,
    this.onEmergencyExit,
    this.practice = false,
    this.order = const [],
    this.qrValue = '',
    this.nfcDigest = '',
    this.alarmAction,
    this.waitingAlarms = 0,
    this.progressIdentity,
  });

  final ChallengeKind kind;
  final ChallengeDifficulty difficulty;

  /// Called after the last stage of a ring, or on Done in practice results.
  final VoidCallback onComplete;
  final VoidCallback? onEmergencyExit;
  final bool practice;
  final List<ChallengeKind> order;
  final String qrValue;
  final String nfcDigest;
  final Widget? alarmAction;
  final int waitingAlarms;
  final String? progressIdentity;

  static Future<void> clearProgress(String identity) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = 'five_more.challenge.v2.$identity';
      if (prefs.containsKey(key)) await prefs.remove(key);
      final previous = prefs.getString('five_more.challenge.v1');
      if (previous != null && jsonDecode(previous)['identity'] == identity) {
        await prefs.remove('five_more.challenge.v1');
      }
    } catch (_) {
      // Cleanup must never prevent an already confirmed dismissal.
    }
  }

  @override
  State<ChallengeScreen> createState() => _ChallengeScreenState();
}

class _ChallengeScreenState extends State<ChallengeScreen>
    with WidgetsBindingObserver {
  Color get _background => context.palette.ink;
  Color get _surface => context.palette.panel;
  Color get _accent => context.palette.morning;
  Color get _text => context.palette.foreground;
  Color get _muted => context.palette.muted;

  final _random = Random();
  late ChallengeSession _session;
  bool _restoringProgress = false;
  String? _progressError;
  Future<void> _progressQueue = Future.value();
  Future<void> _persistProgress() {
    if (widget.progressIdentity == null) return Future.value();
    final identity = widget.progressIdentity!;
    final snapshot = jsonEncode({
      'identity': widget.progressIdentity,
      'session': _session.toJson(),
    });
    final pending = _progressQueue.then((_) async {
      final saved = await (await SharedPreferences.getInstance()).setString(
        'five_more.challenge.v2.$identity',
        snapshot,
      );
      if (!saved) throw StateError('Challenge progress not saved');
    });
    _progressQueue = pending.catchError((Object _) {});
    return pending;
  }

  Future<void> _restoreProgress() async {
    try {
      await _progressQueue;
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      final raw =
          prefs.getString(
            'five_more.challenge.v2.${widget.progressIdentity}',
          ) ??
          prefs.getString('five_more.challenge.v1');
      if (!mounted) return;
      if (raw != null) {
        final saved = jsonDecode(raw) as Map<String, dynamic>;
        if (saved['identity'] == widget.progressIdentity &&
            saved['session'] is Map) {
          final restored = ChallengeSession.restore(
            Map<String, dynamic>.from(saved['session'] as Map),
            widget.kind,
            widget.difficulty,
          );
          if (restored != null) _session = restored;
        }
      }
      setState(() {
        _restoringProgress = false;
        _prepareRound();
      });
      if (_session.isComplete) {
        _completionReady = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _deliverCompletion();
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _restoringProgress = false;
          _progressError = appStrings.challengeProgressRestoreError;
          _prepareRound();
        });
      }
    }
  }

  late ChallengeKind _activeKind;
  MathQuestion? _math;
  MemoryPattern? _memory;
  late FlagQuestion _flag;
  bool _reviewFlag = false;
  StroopQuestion? _stroop;
  final _stroopPrompt = GlobalKey();
  int _wording = -1;
  late final _stroopRounds = extremeStroopRounds(_random);
  SequenceBoard? _sequence;
  MirrorTextQuestion? _mirror;
  CaptchaQuestion? _captcha;
  final _typedAnswer = TextEditingController();
  final _typedFocus = FocusNode();
  int _sequenceCompleted = 0;
  int _roundSerial = 0;
  String? _practiceQr;
  bool get _hard => _session.difficulty.index >= 2;
  final _selected = <int>{};
  bool _showPattern = false;
  bool _memoryMistake = false;
  bool _accessibleNavigation = false;
  String? _language;
  bool _transitioning = false;
  bool _finished = false;
  bool _completionReady = false;
  bool _emergencyDialogOpen = false;
  String? _feedback;
  bool _feedbackCorrect = false;
  Timer? _previewTimer;
  Timer? _nextTimer;
  int _previewGeneration = 0;
  final _previewTime = clock.stopwatch();
  final _practiceTime = clock.stopwatch();
  bool _onStage = false;
  bool _foreground = true;
  bool _leaving = false;
  bool get _visible => _onStage && _foreground;
  bool get _training => widget.practice && widget.progressIdentity == null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    _session = ChallengeSession(
      kind: widget.kind,
      difficulty: widget.difficulty,
      random: _random,
      order: widget.order,
    );
    if (widget.progressIdentity != null) {
      _activeKind = _session.currentKind;
      _restoringProgress = true;
      unawaited(_restoreProgress());
    } else {
      _prepareRound();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final language = context.strings.localeName;
    if (_language != null && _language != language) {
      _feedback = null;
      if (_activeKind == ChallengeKind.mirror &&
          !_transitioning &&
          !_session.isComplete) {
        _typedAnswer.clear();
        _mirror = PhraseLibrary.instance.next(_random, _session.difficulty);
      }
    }
    _language = language;
    final accessibleNavigation = MediaQuery.accessibleNavigationOf(context);
    // Both pop-up menus and the emergency dialog cover the current route.
    // A real ring also covers the entire practice Navigator via TickerMode.
    final onStage =
        (ModalRoute.isCurrentOf(context) ?? true) &&
        TickerMode.valuesOf(context).enabled;
    if (_accessibleNavigation == accessibleNavigation && _onStage == onStage) {
      return;
    }
    if (_accessibleNavigation != accessibleNavigation) _previewTime.reset();
    _accessibleNavigation = accessibleNavigation;
    _onStage = onStage;
    _updateClocks();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final foreground = state == AppLifecycleState.resumed;
    if (foreground == _foreground) return;
    setState(() => _foreground = foreground);
    _updateClocks();
  }

  void _updateClocks() {
    if (_training && _visible && !_transitioning && !_finished) {
      _practiceTime.start();
    } else {
      _practiceTime.stop();
    }
    if (_activeKind == ChallengeKind.memory && _showPattern) {
      _schedulePreviewEnd();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _previewTimer?.cancel();
    _nextTimer?.cancel();
    _typedAnswer.dispose();
    _typedFocus.dispose();
    super.dispose();
  }

  void _prepareRound() {
    _roundSerial++;
    _previewTimer?.cancel();
    _showPattern = false;
    if (!_feedbackCorrect) _feedback = null;
    _transitioning = false;
    if (_training && _visible) _practiceTime.start();
    _selected.clear();
    _memoryMistake = false;
    _reviewFlag = false;
    _sequenceCompleted = 0;
    _typedAnswer.clear();
    _activeKind = _session.currentKind;
    switch (_activeKind) {
      case ChallengeKind.math:
        _math = generateMathQuestion(
          _random,
          _session.difficulty,
          round: _session.completedSteps,
        );
      case ChallengeKind.memory:
        _memory = generateMemoryPattern(_random, _session.difficulty);
        _startPreview();
      case ChallengeKind.stroop:
        _wording = _wording < 0
            ? _random.nextInt(5)
            : (_wording + 1 + _random.nextInt(4)) % 5;
        _stroop = generateStroopQuestion(
          _random,
          _session.difficulty,
          extremeButtons:
              widget.kind == ChallengeKind.stroop &&
                  _session.difficulty == ChallengeDifficulty.extreme
              ? _stroopRounds[_session.completedSteps % _stroopRounds.length]
              : null,
        );
        if (_roundSerial > 1) {
          // On a single-column layout the last few buttons are a screen
          // away from the rule. Reveal it only when the next question opens.
          final round = _roundSerial;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            final prompt = _stroopPrompt.currentContext;
            if (!mounted || prompt == null || round != _roundSerial) return;
            Scrollable.ensureVisible(
              prompt,
              alignment: 0,
              duration: MediaQuery.disableAnimationsOf(context)
                  ? Duration.zero
                  : const Duration(milliseconds: 180),
              curve: Curves.easeOut,
            );
          });
        }
      case ChallengeKind.sequence:
        final round = _session.rounds
            .take(_session.completedSteps)
            .where((kind) => kind == ChallengeKind.sequence)
            .length;
        _sequence = generateSequenceBoard(
          _random,
          _session.difficulty,
          round: round,
        );
      case ChallengeKind.flags:
        _flag = _session.flags.draw(_random);
      case ChallengeKind.mirror:
        _mirror = PhraseLibrary.instance.next(
          _random,
          _session.difficulty,
          previous: _mirror?.text,
        );
      case ChallengeKind.captcha:
        _captcha = generateCaptchaQuestion(
          _random,
          _session.difficulty,
          previous: _captcha?.code,
        );
      case ChallengeKind.nfc:
      case ChallengeKind.qr:
      case ChallengeKind.shake:
      case ChallengeKind.maze:
        break;
      case ChallengeKind.mixed:
        throw StateError('A mixed session contains concrete task types');
    }
    if (_activeKind != ChallengeKind.mirror &&
        _activeKind != ChallengeKind.captcha) {
      _typedFocus.unfocus();
    }
  }

  void _startPreview() {
    _showPattern = true;
    _selected.clear();
    _previewTime.reset();
    _schedulePreviewEnd();
  }

  void _schedulePreviewEnd() {
    _previewTimer?.cancel();
    _previewTimer = null;
    _previewTime.stop();
    final generation = ++_previewGeneration;
    final round = _roundSerial;
    if (_accessibleNavigation || !_visible) return;
    // Begin only after the complete preview has reached its first frame.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !_visible ||
          !_showPattern ||
          _accessibleNavigation ||
          generation != _previewGeneration ||
          round != _roundSerial) {
        return;
      }
      final remaining = _memory!.previewDuration - _previewTime.elapsed;
      _previewTime.start();
      _previewTimer = Timer(remaining, _endPreview);
    });
  }

  void _endPreview() {
    _previewTimer?.cancel();
    _previewTime.stop();
    if (mounted) setState(() => _showPattern = false);
  }

  Future<void> _answer(bool correct) async {
    if (_restoringProgress ||
        _finished ||
        _transitioning ||
        _session.isComplete) {
      return;
    }
    if (!correct) {
      setState(() {
        _session.submitIncorrect();
        if (widget.practice && _activeKind == ChallengeKind.memory) {
          _memoryMistake = true;
        } else if (widget.practice && _activeKind == ChallengeKind.flags) {
          _reviewFlag = true;
        } else {
          _prepareRound();
        }
        _feedback = _session.completedSteps == 0
            ? appStrings.incorrectStartAgainAtTheFirstStage
            : appStrings.incorrectGoBackOneStage;
        _feedbackCorrect = false;
      });
      try {
        await _persistProgress();
      } catch (_) {
        if (mounted) {
          setState(
            () => _progressError = appStrings.challengeProgressSaveError,
          );
        }
      }
      return;
    }
    final complete = _session.submitCorrect();
    // The automatic transition and result screen aren't solving time.
    _practiceTime.stop();
    setState(() {
      _transitioning = true;
      _feedbackCorrect = true;
      _feedback = complete
          ? appStrings.challengeComplete
          : appStrings.correctKeepGoing;
    });
    try {
      await _persistProgress();
    } catch (_) {
      if (mounted) {
        setState(() => _progressError = appStrings.challengeProgressSaveError);
      }
    }
    if (!mounted) return;
    _nextTimer = Timer(const Duration(milliseconds: 500), () {
      if (!mounted || _finished) return;
      if (complete) {
        _completionReady = true;
        _deliverCompletion();
      } else {
        setState(_prepareRound);
      }
    });
  }

  void _deliverCompletion() {
    if (!_completionReady || _finished || _emergencyDialogOpen) return;
    _typedFocus.unfocus();
    if (_training) {
      setState(() => _finished = true);
      return;
    }
    _finished = true;
    widget.onComplete();
  }

  void _tapSequence(SequenceBoard board, int number) {
    if (_finished ||
        _transitioning ||
        _session.isComplete ||
        !identical(board, _sequence) ||
        board.solved(number, _sequenceCompleted)) {
      return;
    }
    if (!board.accepts(number, completedCount: _sequenceCompleted)) {
      _answer(false);
      return;
    }
    setState(() {
      _sequenceCompleted += 1;
      if (_hard && _sequenceCompleted < board.cellCount) {
        _sequence = board.reshuffleRemaining(_random, _sequenceCompleted);
      }
      _feedback = null;
      _feedbackCorrect = false;
    });
    if (_sequenceCompleted == board.cellCount) _answer(true);
  }

  Future<void> _confirmEmergencyExit() async {
    if (widget.onEmergencyExit == null || _finished || _emergencyDialogOpen) {
      return;
    }
    _emergencyDialogOpen = true;
    _typedFocus.unfocus();
    final confirmed = await confirmEmergencyStop(context);
    _emergencyDialogOpen = false;
    if (!mounted || _finished) return;
    if (confirmed == true) {
      _finished = true;
      _previewTimer?.cancel();
      _nextTimer?.cancel();
      widget.onEmergencyExit?.call();
    } else {
      _deliverCompletion();
    }
  }

  bool get _canChangeDifficulty =>
      _training &&
      _session.rounds.any(
        (kind) => kind != ChallengeKind.qr && kind != ChallengeKind.nfc,
      );

  void _switchDifficulty(ChallengeDifficulty level) {
    if (!_canChangeDifficulty ||
        _finished ||
        _transitioning ||
        level == _session.difficulty) {
      return;
    }
    // In a mixed practice keep the task being compared at the front.
    final rounds = _session.rounds;
    final start = rounds.indexOf(_activeKind);
    _restartPractice(
      level,
      order: widget.kind == ChallengeKind.mixed
          ? [...rounds.skip(start), ...rounds.take(start)]
          : widget.order,
    );
  }

  void _restartPractice(
    ChallengeDifficulty level, {
    List<ChallengeKind>? order,
  }) {
    if (!_training || _leaving) return;
    _nextTimer?.cancel();
    _typedFocus.unfocus();
    setState(() {
      _completionReady = _finished = false;
      _practiceTime.reset();
      _practiceQr = null;
      _session = ChallengeSession(
        kind: widget.kind,
        difficulty: level,
        random: _random,
        order: order ?? widget.order,
      );
      _feedbackCorrect = false;
      _prepareRound();
    });
  }

  Widget _practiceLevel() => PopupMenuButton<ChallengeDifficulty>(
    key: const ValueKey('practice-difficulty'),
    tooltip: context.strings.difficulty(_session.difficulty.label),
    enabled: !_transitioning && !_finished,
    position: PopupMenuPosition.under,
    onSelected: _switchDifficulty,
    itemBuilder: (_) => [
      for (final level in ChallengeDifficulty.values)
        CheckedPopupMenuItem(
          value: level,
          checked: level == _session.difficulty,
          child: Text(level.label),
        ),
    ],
    child: ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 48),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(
              _session.difficulty.label,
              style: TextStyle(color: _accent, fontWeight: FontWeight.w600),
            ),
          ),
          Icon(Icons.expand_more_rounded, color: _accent),
        ],
      ),
    ),
  );

  Widget _challengeHeader() {
    final keyboardVisible = MediaQuery.viewInsetsOf(context).bottom > 0;
    final waiting = widget.waitingAlarms > 0;
    final success =
        _feedbackCorrect && _feedback != null && (!waiting || _transitioning);
    final mistake = !_feedbackCorrect && _feedback != null;
    final greeting = widget.practice
        ? context.strings.testAlarmLabel
        : waiting
        ? context.strings.alarmsWaiting(widget.waitingAlarms)
        : context.strings.goodMorning;

    if (!waiting &&
        keyboardVisible &&
        !widget.practice &&
        widget.alarmAction == null) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 16, 16, 0),
      child: Row(
        children: [
          if (_canChangeDifficulty) ...[
            Expanded(
              child: Align(
                alignment: Alignment.centerLeft,
                child: _practiceLevel(),
              ),
            ),
            if ((mistake || success) && !keyboardVisible)
              Flexible(
                child: Semantics(
                  liveRegion: true,
                  excludeSemantics: true,
                  label: _feedback,
                  child: Text(
                    success
                        ? context.strings.correctAnswerShort
                        : _session.completedSteps == 0
                        ? context.strings.firstStageShort
                        : context.strings.backOneStageShort,
                    style: TextStyle(
                      color: mistake
                          ? Theme.of(context).colorScheme.error
                          : _accent,
                    ),
                  ),
                ),
              ),
          ] else if (!keyboardVisible || waiting) ...[
            if (widget.alarmAction == null)
              Icon(
                success
                    ? Icons.check_rounded
                    : mistake
                    ? Icons.replay_rounded
                    : Icons.wb_twilight_rounded,
                color: mistake ? Theme.of(context).colorScheme.error : _accent,
              ),
            const SizedBox(width: 10),
            Expanded(
              child: Semantics(
                liveRegion: true,
                excludeSemantics: true,
                label: (success || mistake) ? _feedback : greeting,
                child: IndexedStack(
                  index: success
                      ? 1
                      : mistake
                      ? (_session.completedSteps == 0 ? 2 : 3)
                      : 0,
                  alignment: AlignmentDirectional.centerStart,
                  children: [
                    Text(
                      greeting,
                      style: TextStyle(color: _muted, fontSize: 15),
                    ),
                    Text(
                      context.strings.correctAnswerShort,
                      style: TextStyle(color: _accent, fontSize: 15),
                    ),
                    for (final label in [
                      context.strings.firstStageShort,
                      context.strings.backOneStageShort,
                    ])
                      Text(
                        label,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                          fontSize: 15,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ] else
            const Spacer(),
          if (widget.alarmAction != null) Flexible(child: widget.alarmAction!),
          if (widget.practice)
            IconButton(
              tooltip: context.strings.leavePractice,
              onPressed: () => Navigator.maybePop(context),
              icon: Icon(Icons.close, color: _muted),
            ),
        ],
      ),
    );
  }

  Widget _emergencyBar() {
    if (widget.practice || widget.onEmergencyExit == null) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: TextButton.icon(
        onPressed: _confirmEmergencyExit,
        style: TextButton.styleFrom(
          foregroundColor: _muted,
          minimumSize: const Size(48, 48),
        ),
        icon: const Icon(Icons.volume_off_outlined, size: 18),
        label: Text(context.strings.troubleWithTheChallenge),
      ),
    );
  }

  bool get _wideGrid {
    if (_restoringProgress ||
        _progressError != null ||
        (_activeKind != ChallengeKind.memory &&
            _activeKind != ChallengeKind.sequence)) {
      return false;
    }
    final size = MediaQuery.sizeOf(context);
    return size.width >= 600 && size.height < 550;
  }

  void _leaveResults() {
    if (!_training ||
        !_finished ||
        _leaving ||
        !_visible ||
        ModalRoute.of(context)?.isCurrent == false) {
      return;
    }
    _leaving = true;
    widget.onComplete();
  }

  Widget _practiceResult() {
    final s = context.strings;
    final level = _session.difficulty;
    final harder = _canChangeDifficulty && level != ChallengeDifficulty.extreme;
    final elapsed = _practiceTime.elapsed;
    final seconds = elapsed.inSeconds.remainder(60).toString().padLeft(2, '0');
    final theme = Theme.of(context).textTheme;
    void play(ChallengeDifficulty difficulty) {
      if (_finished && _visible) _restartPractice(difficulty);
    }

    return Scaffold(
      key: const ValueKey('practice-result'),
      backgroundColor: _background,
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Icon(
                    Icons.check_circle_outline_rounded,
                    size: 52,
                    color: _accent,
                  ),
                  const SizedBox(height: 16),
                  Semantics(
                    header: true,
                    liveRegion: true,
                    child: Text(
                      s.practiceComplete,
                      textAlign: TextAlign.center,
                      style: theme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    [
                      widget.kind.label,
                      if (_canChangeDifficulty) level.label,
                    ].join(' · '),
                    textAlign: TextAlign.center,
                    style: theme.titleMedium?.copyWith(color: _muted),
                  ),
                  const SizedBox(height: 24),
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 24,
                    runSpacing: 8,
                    children: [
                      Text(
                        s.practiceElapsed('${elapsed.inMinutes}:$seconds'),
                        style: theme.titleMedium,
                      ),
                      Text(
                        s.practiceErrors(_session.mistakes),
                        style: theme.titleMedium,
                      ),
                    ],
                  ),
                  const SizedBox(height: 32),
                  if (harder) ...[
                    FilledButton(
                      key: const ValueKey('practice-harder'),
                      onPressed: () =>
                          play(ChallengeDifficulty.values[level.index + 1]),
                      child: Text(
                        s.practiceHarder,
                        textAlign: TextAlign.center,
                      ),
                    ),
                    const SizedBox(height: 12),
                    OutlinedButton(
                      onPressed: () => play(level),
                      child: Text(s.tryAgain, textAlign: TextAlign.center),
                    ),
                  ] else
                    FilledButton(
                      onPressed: () => play(level),
                      child: Text(s.tryAgain, textAlign: TextAlign.center),
                    ),
                  const SizedBox(height: 8),
                  TextButton(
                    key: const ValueKey('practice-done'),
                    onPressed: _leaveResults,
                    child: Text(s.done),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_training && _finished) return _practiceResult();
    final currentNumber = _currentNumber;
    return PopScope(
      canPop: widget.practice,
      child: Scaffold(
        backgroundColor: _background,
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: _wideGrid ? 880 : 520),
              child: _wideGrid
                  ? _buildTask()
                  : Column(
                      children: [
                        _challengeHeader(),
                        if (_restoringProgress) const LinearProgressIndicator(),
                        if (_progressError != null)
                          Padding(
                            padding: const EdgeInsets.all(12),
                            child: Text(_progressError!),
                          ),
                        Expanded(
                          child: _restoringProgress
                              ? const SizedBox.shrink()
                              : _activeKind == ChallengeKind.memory ||
                                    _activeKind == ChallengeKind.sequence ||
                                    _activeKind == ChallengeKind.flags
                              ? IgnorePointer(
                                  ignoring: _transitioning,
                                  child: _buildTask(),
                                )
                              : SingleChildScrollView(
                                  padding: const EdgeInsets.fromLTRB(
                                    24,
                                    28,
                                    24,
                                    24,
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      Wrap(
                                        alignment: WrapAlignment.spaceBetween,
                                        crossAxisAlignment:
                                            WrapCrossAlignment.center,
                                        spacing: 12,
                                        runSpacing: 8,
                                        children: [
                                          Text(
                                            widget.kind.label,
                                            style: TextStyle(
                                              color: _text,
                                              fontSize:
                                                  MediaQuery.textScalerOf(
                                                        context,
                                                      ).scale(1) >
                                                      1.3
                                                  ? 26
                                                  : 34,
                                              height: 1.1,
                                              fontWeight: FontWeight.w700,
                                            ),
                                          ),
                                          Text(
                                            '$currentNumber / ${_session.totalSteps}',
                                            style: TextStyle(
                                              color: _accent,
                                              fontSize: 18,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 18),
                                      ClipRRect(
                                        borderRadius: BorderRadius.circular(8),
                                        child: LinearProgressIndicator(
                                          value: _session.progress,
                                          minHeight: 5,
                                          color: _accent,
                                          backgroundColor: _surface,
                                          semanticsLabel: context.strings
                                              .challengeProgress(
                                                _session.completedSteps,
                                                _session.totalSteps,
                                              ),
                                        ),
                                      ),
                                      const SizedBox(height: 30),
                                      IgnorePointer(
                                        ignoring: _transitioning,
                                        child: _buildTask(),
                                      ),
                                    ],
                                  ),
                                ),
                        ),
                        _emergencyBar(),
                      ],
                    ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTask() => switch (_activeKind) {
    ChallengeKind.math => _buildMath(),
    ChallengeKind.memory => _buildMemory(),
    ChallengeKind.stroop => _buildStroop(),
    ChallengeKind.sequence => _buildSequence(),
    ChallengeKind.mirror => _buildTextTask(mirrored: true),
    ChallengeKind.captcha => _buildTextTask(mirrored: false),
    ChallengeKind.nfc =>
      widget.nfcDigest.isEmpty && !widget.practice
          ? Text(context.strings.nfcNeeded)
          : NfcTask(
              key: ValueKey('nfc-$_roundSerial'),
              expected: widget.nfcDigest.isEmpty ? null : widget.nfcDigest,
              onMatched: (_) => _answer(true),
              onMistake: () => _answer(false),
            ),
    ChallengeKind.qr =>
      widget.qrValue.isEmpty && !widget.practice
          ? Text(context.strings.registerAQrCodeFirst)
          : widget.qrValue.isEmpty && _practiceQr == null
          ? QrTask(
              key: ValueKey('qr-register-$_roundSerial'),
              onMatched: (code) => setState(() => _practiceQr = code),
            )
          : QrTask(
              key: ValueKey('qr-check-$_roundSerial'),
              expected: widget.qrValue.isEmpty ? _practiceQr : widget.qrValue,
              onMatched: (_) => _answer(true),
              onMistake: () => _answer(false),
            ),
    ChallengeKind.shake => TickerMode(
      enabled: !_training || _visible,
      child: ShakeTask(
        key: ValueKey('shake-$_roundSerial'),
        difficulty: _session.difficulty,
        onComplete: () => _answer(true),
      ),
    ),
    ChallengeKind.maze => TickerMode(
      enabled: !_training || _visible,
      child: MazeTask(
        key: ValueKey('maze-$_roundSerial'),
        difficulty: _session.difficulty,
        practice: widget.practice,
        onComplete: () => _answer(true),
        onMistake: () => _answer(false),
      ),
    ),
    ChallengeKind.flags => FlagTask(
      key: ValueKey('flags-$_roundSerial'),
      question: _flag,
      progress: _stageProgress(),
      difficulty: _session.difficulty,
      onAnswer: _answer,
      onReviewDone: _reviewFlag ? () => setState(_prepareRound) : null,
    ),
    ChallengeKind.mixed => const SizedBox.shrink(),
  };

  bool get _canSubmit {
    if (_finished || _transitioning || _session.isComplete) return false;
    return switch (_activeKind) {
      ChallengeKind.math => int.tryParse(_typedAnswer.text) != null,
      ChallengeKind.mirror => MirrorTextQuestion.answerKey(
        _typedAnswer.text,
      ).isNotEmpty,
      ChallengeKind.captcha => _typedAnswer.text.trim().isNotEmpty,
      _ => false,
    };
  }

  void _submitTextAnswer() {
    if (!_canSubmit) return;
    final correct = switch (_activeKind) {
      ChallengeKind.math => int.parse(_typedAnswer.text) == _math!.answer,
      ChallengeKind.mirror => _mirror!.accepts(_typedAnswer.text),
      ChallengeKind.captcha => _captcha!.accepts(_typedAnswer.text),
      _ => false,
    };
    _answer(correct);
  }

  Widget _buildTextTask({required bool mirrored}) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text(
        mirrored
            ? _mirror!.strict
                  ? appStrings.matchCaseAndPunctuation
                  : appStrings.readTheMirroredPhraseAndTypeItLabel
            : _captcha!.caseSensitive
            ? appStrings.matchLetterCase
            : appStrings.captchaInstructions,
        textAlign: TextAlign.center,
        style: TextStyle(color: _muted, fontSize: 15, height: 1.5),
      ),
      const SizedBox(height: 20),
      Semantics(
        label: mirrored
            ? appStrings.mirroredPhraseForVisualReading
            : appStrings.imageOfACodeForVisualReading,
        image: true,
        child: ExcludeSemantics(
          child: Container(
            key: ValueKey(mirrored ? 'mirror-prompt' : 'captcha-prompt'),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
            decoration: BoxDecoration(
              color: _surface,
              borderRadius: BorderRadius.circular(16),
            ),
            child: mirrored
                ? Transform.flip(
                    key: const ValueKey('mirror-reflection'),
                    flipX: true,
                    child: Text(
                      _mirror!.text,
                      key: const ValueKey('mirror-phrase'),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: _text,
                        fontSize: 26,
                        height: 1.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  )
                : _captchaImage(_captcha!),
          ),
        ),
      ),
      const SizedBox(height: 20),
      TextField(
        key: const ValueKey('typed-challenge-answer'),
        controller: _typedAnswer,
        focusNode: _typedFocus,
        readOnly: _transitioning || _finished,
        autocorrect: false,
        enableSuggestions: false,
        enableIMEPersonalizedLearning: false,
        autofillHints: const [],
        smartDashesType: SmartDashesType.disabled,
        smartQuotesType: SmartQuotesType.disabled,
        keyboardType: mirrored
            ? TextInputType.text
            : TextInputType.visiblePassword,
        textCapitalization: mirrored || _captcha!.caseSensitive
            ? TextCapitalization.none
            : TextCapitalization.characters,
        textInputAction: TextInputAction.done,
        maxLength: mirrored ? 160 : 12,
        inputFormatters: mirrored
            ? null
            : [FilteringTextInputFormatter.allow(RegExp('[a-zA-Z0-9]'))],
        decoration: InputDecoration(
          labelText: mirrored ? appStrings.answer : appStrings.code,
          floatingLabelBehavior: FloatingLabelBehavior.never,
          helperText: _session.difficulty == ChallengeDifficulty.extreme
              ? null
              : mirrored
              ? appStrings.punctuationIsOptional
              : appStrings.caseDoesntMatter,
          errorText: _feedback != null && !_feedbackCorrect
              ? appStrings.incorrectAnswer
              : null,
          errorMaxLines: 3,
          counterText: '',
        ),
        onSubmitted: (_) => _submitTextAnswer(),
      ),
      const SizedBox(height: 14),
      ValueListenableBuilder(
        valueListenable: _typedAnswer,
        builder: (_, _, _) => FilledButton(
          key: const ValueKey('typed-challenge-submit'),
          onPressed: _canSubmit ? _submitTextAnswer : null,
          child: Semantics(
            liveRegion: true,
            child: Text(
              _transitioning
                  ? appStrings.correctAnswerShort
                  : appStrings.checkAnswer,
            ),
          ),
        ),
      ),
      if ((mirrored ? _mirror?.credit : null) case final credit?)
        ExpansionTile(
          key: ValueKey(credit.link),
          tilePadding: EdgeInsets.zero,
          expandedCrossAxisAlignment: CrossAxisAlignment.start,
          title: Text(
            credit.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(credit.source.label),
          children: [
            SelectableText(credit.link.toString()),
            if (credit.source.isWikiquote) ...[
              const SizedBox(height: 8),
              Text(appStrings.wikiquoteAttribution),
              const SelectableText(
                'https://creativecommons.org/licenses/by-sa/4.0/',
              ),
            ],
          ],
        ),
      if (_accessibleNavigation) ...[
        const SizedBox(height: 16),
        Text(
          appStrings.visualChallengeAccessibilityHint,
          style: TextStyle(color: _muted, height: 1.5),
        ),
      ],
    ],
  );

  Widget _captchaImage(CaptchaQuestion question) => CustomPaint(
    foregroundPainter: _CaptchaLines(
      seed: question.decorationSeed,
      palette: context.palette,
    ),
    child: LayoutBuilder(
      builder: (context, bounds) {
        final length = question.code.length;
        final split =
            question.caseSensitive &&
            bounds.maxWidth < MediaQuery.textScalerOf(context).scale(280);
        final columns = split ? length ~/ 2 : length;
        return Column(
          key: const ValueKey('captcha-glyphs'),
          children: [
            for (var start = 0; start < length; start += columns)
              Row(
                children: [
                  for (var index = start; index < start + columns; index += 1)
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Transform.rotate(
                          angle: question.rotations[index],
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              question.code[index],
                              key: ValueKey('captcha-glyph-$index'),
                              style: TextStyle(
                                color: _text,
                                fontSize: 34,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
          ],
        );
      },
    ),
  );

  Widget _buildMath() {
    final question = _math!;
    if (_hard) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            appStrings.enterYourAnswer,
            textAlign: TextAlign.center,
            style: TextStyle(color: context.palette.muted),
          ),
          const SizedBox(height: 20),
          Text(
            question.expression,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 32, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 24),
          TextField(
            key: const ValueKey('math-answer-input'),
            controller: _typedAnswer,
            focusNode: _typedFocus,
            keyboardType: const TextInputType.numberWithOptions(signed: true),
            autocorrect: false,
            enableSuggestions: false,
            inputFormatters: [
              FilteringTextInputFormatter.allow(RegExp(r'[-0-9]')),
              LengthLimitingTextInputFormatter(8),
            ],
            decoration: InputDecoration(
              labelText: appStrings.answer,
              suffixIcon: _session.difficulty != ChallengeDifficulty.extreme
                  ? null
                  : IconButton(
                      tooltip: appStrings.flipSign,
                      icon: const Text('±', style: TextStyle(fontSize: 24)),
                      onPressed: () {
                        final old = _typedAnswer.text;
                        final changed = old.startsWith('-')
                            ? old.substring(1)
                            : '-$old';
                        _typedAnswer.value = TextEditingValue(
                          text: changed,
                          selection: TextSelection.collapsed(
                            offset: changed.length,
                          ),
                        );
                      },
                    ),
            ),
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _submitTextAnswer(),
          ),
          const SizedBox(height: 12),
          ValueListenableBuilder(
            valueListenable: _typedAnswer,
            builder: (_, _, _) => _answerButton(
              label: appStrings.check,
              accent: true,
              onPressed: _canSubmit ? _submitTextAnswer : null,
            ),
          ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          appStrings.chooseTheCorrectAnswer,
          textAlign: TextAlign.center,
          style: TextStyle(color: _muted, fontSize: 15, height: 1.5),
        ),
        const SizedBox(height: 16),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
          decoration: BoxDecoration(
            color: _surface,
            borderRadius: BorderRadius.circular(16),
          ),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              question.expression,
              style: TextStyle(
                color: _text,
                fontSize: 42,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
        const SizedBox(height: 20),
        LayoutBuilder(
          builder: (context, constraints) {
            final cellWidth = (constraints.maxWidth - 12) / 2;
            var cellHeight = max(62.0, cellWidth / 1.9);
            for (final choice in question.choices) {
              final painter = TextPainter(
                text: TextSpan(text: '$choice', style: _answerTextStyle),
                textDirection: Directionality.of(context),
                textScaler: MediaQuery.textScalerOf(context),
                textAlign: TextAlign.center,
              )..layout(maxWidth: max(1.0, cellWidth - 40));
              cellHeight = max(cellHeight, painter.height + 32);
              painter.dispose();
            }
            return GridView(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2,
                mainAxisSpacing: 12,
                crossAxisSpacing: 12,
                mainAxisExtent: cellHeight,
              ),
              children: question.choices
                  .map(
                    (choice) => _answerButton(
                      label: '$choice',
                      onPressed: () => _answer(question.accepts(choice)),
                    ),
                  )
                  .toList(),
            );
          },
        ),
      ],
    );
  }

  int get _currentNumber => (_session.completedSteps + (_transitioning ? 0 : 1))
      .clamp(1, _session.totalSteps);

  Widget _stageProgress() => Row(
    children: [
      Expanded(
        child: LinearProgressIndicator(
          value: _session.progress,
          backgroundColor: _surface,
          color: _accent,
          borderRadius: BorderRadius.circular(4),
          semanticsLabel: context.strings.challengeProgress(
            _session.completedSteps,
            _session.totalSteps,
          ),
        ),
      ),
      const SizedBox(width: 12),
      _stepLabel(),
    ],
  );

  Widget _stepLabel() => Text(
    '$_currentNumber / ${_session.totalSteps}',
    style: TextStyle(color: _accent, fontWeight: FontWeight.w600),
  );

  // The prompt stays visible while the board scrolls. A timed preview must
  // fit entirely, while interactive cells always keep a 48 dp hit target.
  Widget _gridPanel({
    required String title,
    required String hint,
    required int columns,
    required int rows,
    required IndexedWidgetBuilder cell,
    Widget? actions,
    bool preview = false,
  }) {
    final memory = _activeKind == ChallengeKind.memory;
    final scaler = MediaQuery.textScalerOf(context);
    final titleLine = SizedBox(
      height: scaler.scale(20) * 1.25,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(title, style: Theme.of(context).textTheme.titleLarge),
      ),
    );
    final status = Semantics(
      liveRegion: true,
      child: _memoryMistake
          ? Text(hint, textAlign: TextAlign.center)
          : SizedBox(
              height: memory ? scaler.scale(14) * 1.5 : scaler.scale(20) * 1.25,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  hint,
                  key: ValueKey(memory ? 'memory-status' : 'sequence-next'),
                  textAlign: TextAlign.center,
                  style: memory
                      ? TextStyle(color: _muted)
                      : Theme.of(context).textTheme.titleLarge
                            ?.copyWith(color: _accent),
                ),
              ),
            ),
    );
    final controls = actions == null
        ? null
        : Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            child: actions,
          );
    return LayoutBuilder(
      builder: (context, bounds) {
        final landscape = _wideGrid;
        final compact = memory && bounds.maxHeight < 540;
        final heading = Padding(
          padding: compact
              ? const EdgeInsets.fromLTRB(12, 2, 12, 6)
              : const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (compact)
                Row(
                  children: [
                    Expanded(child: titleLine),
                    const SizedBox(width: 8),
                    _stepLabel(),
                  ],
                )
              else ...[
                _stageProgress(),
                const SizedBox(height: 10),
                if (!memory && _sequence!.order == SequenceOrder.oddThenEven)
                  Text(
                    title,
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.titleLarge,
                  )
                else
                  titleLine,
                const SizedBox(height: 4),
              ],
              status,
            ],
          ),
        );
        final gap = memory ? 4.0 : 8.0;
        final minimum = columns * 48.0 + (columns - 1) * gap;
        final board = LayoutBuilder(
          builder: (context, space) {
            final natural = min(360.0, max(minimum, space.maxWidth - 48));
            final available = min(
              natural,
              min(space.maxHeight, space.maxWidth),
            );
            final size = preview ? available : max(minimum, available);
            final grid = SizedBox(
              key: ValueKey(
                preview
                    ? 'complete-memory-preview'
                    : memory
                    ? 'memory-board'
                    : 'sequence-board',
              ),
              width: size,
              child: GridView.builder(
                padding: EdgeInsets.zero,
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                itemCount: columns * rows,
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: columns,
                  mainAxisSpacing: gap,
                  crossAxisSpacing: gap,
                ),
                itemBuilder: cell,
              ),
            );
            return SingleChildScrollView(
              key: ValueKey((_roundSerial, preview, _memoryMistake)),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: size > space.maxWidth
                        ? SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: grid,
                          )
                        : grid,
                  ),
                  if (!landscape && controls != null) controls,
                ],
              ),
            );
          },
        );
        if (landscape) {
          return Row(
            children: [
              Expanded(
                child: Column(
                  children: [
                    _challengeHeader(),
                    Expanded(
                      child: Center(
                        child: SingleChildScrollView(
                          child: IgnorePointer(
                            ignoring: _transitioning,
                            child: Column(children: [heading, ?controls]),
                          ),
                        ),
                      ),
                    ),
                    _emergencyBar(),
                  ],
                ),
              ),
              SizedBox(
                width: min(
                  bounds.maxWidth * .54,
                  max(minimum, min(bounds.maxHeight, 360)),
                ),
                child: Center(
                  child: IgnorePointer(ignoring: _transitioning, child: board),
                ),
              ),
              const SizedBox(width: 8),
            ],
          );
        }
        return Column(
          children: [
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: bounds.maxHeight * .42),
              child: SingleChildScrollView(reverse: true, child: heading),
            ),
            Expanded(child: board),
          ],
        );
      },
    );
  }

  bool get _canReplayPattern =>
      !_hard ||
      (widget.practice &&
          (_session.difficulty != ChallengeDifficulty.extreme ||
              _accessibleNavigation));

  Widget _buildMemory() {
    final pattern = _memory!;
    final s = context.strings;
    return _gridPanel(
      columns: pattern.side,
      rows: pattern.side,
      preview: _showPattern,
      title: _memoryMistake
          ? s.reviewThePattern
          : _showPattern
          ? s.rememberThePattern
          : s.repeatThePattern,
      hint: _memoryMistake
          ? s.someSquaresDontMatchCompareYourAnswer
          : _showPattern
          ? [
              s.markedSquares(pattern.cells.length),
              if (_session.difficulty == ChallengeDifficulty.extreme &&
                  !_accessibleNavigation)
                '${pattern.previewDuration.inSeconds} ${s.s}',
            ].join(' · ')
          : s.ofSelected(_selected.length, pattern.cells.length),
      cell: (context, index) {
        final target = pattern.cells.contains(index);
        final selected = _selected.contains(index);
        // A paused preview must not remain legible under a translucent menu.
        final marked = _showPattern ? (_visible && target) : selected;
        final missed = _memoryMistake && target && !selected;
        final wrong = _memoryMistake && selected && !target;
        final color = wrong
            ? Theme.of(context).colorScheme.error
            : marked || missed
            ? _accent
            : _surface;
        final radius = BorderRadius.circular(12);
        void toggle() => setState(() {
          _feedback = null;
          if (!_selected.remove(index) &&
              _selected.length < pattern.cells.length) {
            _selected.add(index);
          }
        });
        final enabled = !_showPattern && !_memoryMistake;
        final icon = marked || missed
            ? FittedBox(
                fit: BoxFit.scaleDown,
                child: Icon(
                  wrong
                      ? Icons.close
                      : missed
                      ? Icons.radio_button_unchecked
                      : _showPattern
                      ? Icons.circle
                      : Icons.check_rounded,
                  color: wrong
                      ? Theme.of(context).colorScheme.onError
                      : _background,
                  size: _showPattern ? 14 : 28,
                ),
              )
            : null;
        return Semantics(
          key: ValueKey('memory-cell-$index'),
          button: enabled,
          selected: marked,
          label: s.memoryCellFeedback(
            index ~/ pattern.side + 1,
            index % pattern.side + 1,
            missed
                ? s.missed
                : wrong
                ? s.extraSquare
                : '',
          ),
          child: _showPattern
              ? DecoratedBox(
                  decoration: BoxDecoration(color: color, borderRadius: radius),
                  child: Center(child: icon),
                )
              : Material(
                  color: color,
                  borderRadius: radius,
                  child: InkWell(
                    borderRadius: radius,
                    onTap: enabled ? toggle : null,
                    child: Center(child: icon),
                  ),
                ),
        );
      },
      actions: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_memoryMistake) ...[
            Text(
              s.memoryFeedbackLegend,
              textAlign: TextAlign.center,
              style: TextStyle(color: _muted),
            ),
            const SizedBox(height: 12),
          ],
          FilledButton(
            style: FilledButton.styleFrom(
              minimumSize: const Size(48, 50),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            ),
            onPressed: _memoryMistake
                ? () => setState(_prepareRound)
                : _showPattern
                ? _endPreview
                : _selected.length == pattern.cells.length
                ? () {
                    if (identical(pattern, _memory) &&
                        !_memoryMistake &&
                        !_showPattern) {
                      _answer(pattern.accepts(_selected));
                    }
                  }
                : null,
            child: Text(
              _memoryMistake
                  ? s.tryAgain
                  : _showPattern
                  ? s.imReady
                  : s.check,
              textAlign: TextAlign.center,
            ),
          ),
          if (!_showPattern && !_memoryMistake && _canReplayPattern)
            TextButton(
              onPressed: () => setState(_startPreview),
              style: TextButton.styleFrom(
                foregroundColor: _muted,
                minimumSize: const Size(48, 48),
              ),
              child: Text(s.showAgain),
            ),
        ],
      ),
    );
  }

  Widget _buildStroop() {
    final question = _stroop!;
    final readWord = question.target == StroopTarget.word;
    final compact = MediaQuery.sizeOf(context).height < 680;
    final s = context.strings;
    final prompts = [
      s.whatColorIsTheText,
      s.nameTheInk,
      s.ignoreTheWord,
      s.whichPaint,
      s.lookAtTheInk,
      if (_hard) ...[
        s.whatWordIsWritten,
        s.readTheWord,
        s.whichColorIsNamed,
        question.byInk ? s.ignoreTheInk : s.matchTheText,
        s.readTheLetters,
        question.byInk ? s.matchTheText : s.ignoreTheInk,
      ],
    ];
    final prompt = (readWord ? 5 : 0) + _wording;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Reserve the largest localized prompt and cue across rounds so
        // that neither the card nor the answers move when the rule changes.
        Column(
          key: _stroopPrompt,
          children: [
            IndexedStack(
              index: prompt,
              alignment: Alignment.center,
              children: [
                for (final title in prompts)
                  Text(
                    title,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: compact ? 17 : 22,
                      height: 1.18,
                      fontWeight: FontWeight.w600,
                      color: _text,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            IndexedStack(
              index: question.byInk ? 1 : 0,
              alignment: Alignment.center,
              children: [
                for (final cue in [
                  _hard ? s.chooseByButtonLabel : s.focusOnTheInkColor,
                  if (_session.difficulty == ChallengeDifficulty.extreme)
                    s.chooseByButtonInk,
                ])
                  Text(
                    cue,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: _muted, fontSize: 15, height: 1.5),
                  ),
              ],
            ),
          ],
        ),
        SizedBox(height: compact ? 12 : 24),
        Container(
          key: const ValueKey('stroop-card'),
          padding: EdgeInsets.symmetric(
            horizontal: 12,
            vertical: compact ? 12 : 38,
          ),
          decoration: BoxDecoration(
            color: _surface,
            borderRadius: BorderRadius.circular(28),
          ),
          child: Semantics(
            label: appStrings.theWordIsTheInkIsChoose(
              question.word.label,
              question.ink.label,
            ),
            excludeSemantics: true,
            child: SizedBox(
              height: MediaQuery.textScalerOf(context).scale(38) * 1.25,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  question.word.label.toUpperCase(),
                  style: TextStyle(
                    color: _inkColor(question.ink),
                    fontSize: 38,
                    height: 1.25,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 1,
                  ),
                ),
              ),
            ),
          ),
        ),
        SizedBox(height: compact ? 12 : 20),
        LayoutBuilder(
          builder: (context, bounds) {
            // Size every round for the longest localized answer, including
            // colors that did not appear in this draw.
            final leading = _hard ? 0.0 : 30.0;
            final painter = TextPainter(
              textDirection: Directionality.of(context),
              textScaler: MediaQuery.textScalerOf(context),
              locale: Localizations.localeOf(context),
            );
            var labelWidth = 0.0, labelHeight = 0.0;
            for (final color in ChallengeInk.values) {
              painter.text = TextSpan(
                text: color.label,
                style: _answerTextStyle,
              );
              painter.layout(
                maxWidth: max(
                  1.0,
                  bounds.maxWidth - _answerPadding.horizontal - leading,
                ),
              );
              labelWidth = max(labelWidth, painter.maxIntrinsicWidth);
              labelHeight = max(labelHeight, painter.height);
            }
            painter.dispose();
            final twoColumns =
                _hard &&
                (bounds.maxWidth - 8) / 2 >=
                    labelWidth.ceil() + _answerPadding.horizontal;
            final width = twoColumns
                ? (bounds.maxWidth - 8) / 2
                : bounds.maxWidth;
            return Wrap(
              spacing: 8,
              runSpacing: 10,
              children: [
                for (final choice in question.choices)
                  SizedBox(
                    width: width,
                    height: max(
                      62.0,
                      labelHeight.ceilToDouble() + _answerPadding.vertical,
                    ),
                    child: _answerButton(
                      label: choice.name.label,
                      semanticsLabel: question.byInk
                          ? appStrings.theWordIsTheInkIsChoose(
                              choice.name.label,
                              choice.ink.label,
                            )
                          : null,
                      labelColor: _hard ? _inkColor(choice.ink) : null,
                      swatch: _hard ? null : _inkColor(choice.ink),
                      onPressed: () => _answer(question.accepts(choice)),
                    ),
                  ),
              ],
            );
          },
        ),
        const SizedBox(height: 10),
        OutlinedButton(
          key: const ValueKey('stroop-none'),
          style: OutlinedButton.styleFrom(minimumSize: const Size(48, 52)),
          onPressed: () => _answer(question.acceptsNone),
          child: Text(s.noCorrectAnswer, textAlign: TextAlign.center),
        ),
      ],
    );
  }

  Widget _buildSequence() {
    final board = _sequence!;
    final s = context.strings;
    return _gridPanel(
      columns: board.columns,
      rows: board.cellCount ~/ board.columns,
      title: switch (board.order) {
        SequenceOrder.ascending => s.sequenceUp(board.cellCount),
        SequenceOrder.descending => s.sequenceDown(board.cellCount),
        SequenceOrder.oddThenEven => s.sequenceOddFirst,
      },
      hint: _sequenceCompleted == board.cellCount
          ? s.allNumbersFound
          : s.next(board.targets[_sequenceCompleted]),
      cell: (context, index) {
        final number = board.numbers[index];
        final completed = board.solved(number, _sequenceCompleted);
        final enabled = !completed && !_transitioning && !_finished;
        void tap() => _tapSequence(board, number);
        return Semantics(
          key: ValueKey('sequence-number-$number'),
          button: true,
          selected: completed,
          enabled: enabled,
          label: s.number(number),
          value: completed ? s.selected : s.notSelected,
          excludeSemantics: true,
          onTap: enabled ? tap : null,
          child: Material(
            color: completed ? _accent.withValues(alpha: .14) : _surface,
            borderRadius: BorderRadius.circular(12),
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: enabled ? tap : null,
              child: Center(
                child: completed
                    ? Icon(Icons.check_rounded, color: _accent)
                    : Padding(
                        padding: const EdgeInsets.all(4),
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            '$number',
                            style: TextStyle(
                              color: _text,
                              fontSize: 26,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
              ),
            ),
          ),
        );
      },
    );
  }

  TextStyle get _answerTextStyle =>
      Theme.of(context).textTheme.labelLarge!
          .copyWith(fontSize: 19, fontWeight: FontWeight.w600);

  static const _answerPadding = EdgeInsets.symmetric(
    horizontal: 20,
    vertical: 16,
  );

  Widget _answerButton({
    required String label,
    String? semanticsLabel,
    required VoidCallback? onPressed,
    Color? swatch,
    Color? labelColor,
    bool accent = false,
  }) => FilledButton(
    onPressed: onPressed,
    style: FilledButton.styleFrom(
      backgroundColor: accent ? _accent : _surface,
      foregroundColor: labelColor ?? (accent ? _background : _text),
      disabledBackgroundColor: _surface,
      disabledForegroundColor: _muted.withValues(alpha: 0.5),
      minimumSize: const Size(64, 62),
      padding: _answerPadding,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      textStyle: _answerTextStyle,
    ),
    child: Row(
      mainAxisAlignment: MainAxisAlignment.center,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (swatch != null) ...[
          Container(
            width: 18,
            height: 18,
            decoration: BoxDecoration(color: swatch, shape: BoxShape.circle),
          ),
          const SizedBox(width: 12),
        ],
        Flexible(
          child: Text(
            label,
            semanticsLabel: semanticsLabel,
            textAlign: TextAlign.center,
          ),
        ),
      ],
    ),
  );

  Color _inkColor(ChallengeInk ink) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return switch (ink) {
      ChallengeInk.red => dark ? const Color(0xFFFF7468) : context.palette.red,
      ChallengeInk.blue =>
        dark ? const Color(0xFF7392FF) : const Color(0xFF294CAC),
      ChallengeInk.yellow =>
        dark ? const Color(0xFFEEE563) : const Color(0xFF786800),
      ChallengeInk.green => context.palette.green,
      ChallengeInk.purple =>
        dark ? const Color(0xFFD5ABFF) : const Color(0xFF763A91),
      ChallengeInk.skyBlue =>
        dark ? const Color(0xFF83D8FF) : const Color(0xFF146F94),
      ChallengeInk.orange =>
        dark ? const Color(0xFFFFAA53) : const Color(0xFFA44D00),
      ChallengeInk.teal =>
        dark ? const Color(0xFF4CD2B8) : const Color(0xFF00746B),
      ChallengeInk.pink =>
        dark ? const Color(0xFFFF9ECD) : const Color(0xFFB53878),
    };
  }
}

class _CaptchaLines extends CustomPainter {
  const _CaptchaLines({required this.seed, required this.palette});

  final int seed;
  final AppPalette palette;

  @override
  void paint(Canvas canvas, Size size) {
    final random = Random(seed);
    final paint = Paint()
      ..color = palette.muted.withValues(alpha: .35)
      ..strokeWidth = 1.2
      ..style = PaintingStyle.stroke;
    for (var line = 0; line < 3; line += 1) {
      final startY = size.height * (.2 + random.nextDouble() * .6);
      final endY = size.height * (.2 + random.nextDouble() * .6);
      final path = Path()
        ..moveTo(0, startY)
        ..quadraticBezierTo(
          size.width / 2,
          size.height * random.nextDouble(),
          size.width,
          endY,
        );
      canvas.drawPath(path, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _CaptchaLines oldDelegate) =>
      seed != oldDelegate.seed || palette != oldDelegate.palette;
}
