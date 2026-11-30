import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../app/theme.dart';
import '../../l10n/strings.dart';
import '../../services/phrase_library.dart';
import '../../widgets/emergency_stop.dart';
import 'challenge_models.dart';
import 'flag_task.dart';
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
    this.alarmAction,
    this.progressIdentity,
  });

  final ChallengeKind kind;
  final ChallengeDifficulty difficulty;
  final VoidCallback onComplete;
  final VoidCallback? onEmergencyExit;
  final bool practice;
  final List<ChallengeKind> order;
  final String qrValue;
  final Widget? alarmAction;
  final String? progressIdentity;

  @override
  State<ChallengeScreen> createState() => _ChallengeScreenState();
}

class _ChallengeScreenState extends State<ChallengeScreen> {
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
    final snapshot = jsonEncode({
      'identity': widget.progressIdentity,
      'session': _session.toJson(),
    });
    final pending = _progressQueue.then((_) async {
      final saved = await (await SharedPreferences.getInstance()).setString(
        'five_more.challenge.v1',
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
      final raw = (await SharedPreferences.getInstance()).getString(
        'five_more.challenge.v1',
      );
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
        });
      }
    }
  }

  late ChallengeKind _activeKind;
  MathQuestion? _math;
  MemoryPattern? _memory;
  StroopQuestion? _stroop;
  SequenceBoard? _sequence;
  MirrorTextQuestion? _mirror;
  CaptchaQuestion? _captcha;
  final _typedAnswer = TextEditingController();
  final _typedFocus = FocusNode();
  int _sequenceCompleted = 0;
  int _roundSerial = 0;
  String? _practiceQr;
  bool get _hard => widget.difficulty.index >= 2;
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

  @override
  void initState() {
    super.initState();
    _session = ChallengeSession(
      kind: widget.kind,
      difficulty: widget.difficulty,
      random: _random,
      order: widget.order,
    );
    _prepareRound();
    if (widget.progressIdentity != null) {
      _restoringProgress = true;
      unawaited(_restoreProgress());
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
        _mirror = PhraseLibrary.instance.next(_random, widget.difficulty);
      }
    }
    _language = language;
    final accessibleNavigation = MediaQuery.accessibleNavigationOf(context);
    if (_accessibleNavigation == accessibleNavigation) return;
    _accessibleNavigation = accessibleNavigation;
    if (_activeKind == ChallengeKind.memory && _showPattern) {
      _schedulePreviewEnd();
    }
  }

  @override
  void dispose() {
    _previewTimer?.cancel();
    _nextTimer?.cancel();
    _typedAnswer.dispose();
    _typedFocus.dispose();
    super.dispose();
  }

  void _prepareRound() {
    _roundSerial++;
    _previewTimer?.cancel();
    if (!_feedbackCorrect) _feedback = null;
    _transitioning = false;
    _selected.clear();
    _memoryMistake = false;
    _sequenceCompleted = 0;
    _typedAnswer.clear();
    _activeKind = _session.currentKind;
    switch (_activeKind) {
      case ChallengeKind.math:
        _math = generateMathQuestion(
          _random,
          widget.difficulty,
          round: _session.completedSteps,
        );
      case ChallengeKind.memory:
        _memory = generateMemoryPattern(_random, widget.difficulty);
        _startPreview();
      case ChallengeKind.stroop:
        _stroop = generateStroopQuestion(_random, widget.difficulty);
      case ChallengeKind.sequence:
        _sequence = generateSequenceBoard(_random, widget.difficulty);
      case ChallengeKind.mirror:
        _mirror = PhraseLibrary.instance.next(
          _random,
          widget.difficulty,
          previous: _mirror?.text,
        );
      case ChallengeKind.captcha:
        _captcha = generateCaptchaQuestion(
          _random,
          widget.difficulty,
          previous: _captcha?.code,
        );
      case ChallengeKind.qr:
      case ChallengeKind.shake:
      case ChallengeKind.maze:
      case ChallengeKind.flags:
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
    _schedulePreviewEnd();
  }

  void _schedulePreviewEnd() {
    _previewTimer?.cancel();
    _previewTimer = null;
    final generation = ++_previewGeneration;
    final round = _roundSerial;
    if (_accessibleNavigation) return;
    // Begin only after the complete preview has reached its first frame.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !_showPattern ||
          _accessibleNavigation ||
          generation != _previewGeneration ||
          round != _roundSerial) {
        return;
      }
      _previewTimer = Timer(
        Duration(
          milliseconds: [5000, 4000, 2500, 1800][widget.difficulty.index],
        ),
        () {
          if (mounted) setState(() => _showPattern = false);
        },
      );
    });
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
        _prepareRound();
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
    _finished = true;
    _typedFocus.unfocus();
    widget.onComplete();
  }

  void _tapSequence(SequenceBoard board, int number) {
    if (_finished ||
        _transitioning ||
        _session.isComplete ||
        !identical(board, _sequence) ||
        number <= _sequenceCompleted) {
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

  @override
  Widget build(BuildContext context) {
    final keyboardVisible = MediaQuery.viewInsetsOf(context).bottom > 0;
    final success = _feedbackCorrect && _feedback != null;
    final mistake = !_feedbackCorrect && _feedback != null;
    final greeting = widget.practice
        ? context.strings.testAlarmLabel
        : context.strings.goodMorning;
    final currentNumber = (_session.completedSteps + (_transitioning ? 0 : 1))
        .clamp(1, _session.totalSteps);
    return PopScope(
      canPop: widget.practice,
      child: Scaffold(
        backgroundColor: _background,
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: Column(
                children: [
                  if (!keyboardVisible ||
                      widget.practice ||
                      widget.alarmAction != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(24, 16, 16, 0),
                      child: Row(
                        children: [
                          if (!keyboardVisible) ...[
                            if (widget.alarmAction == null)
                              Icon(
                                success
                                    ? Icons.check_rounded
                                    : mistake
                                    ? Icons.replay_rounded
                                    : Icons.wb_twilight_rounded,
                                color: mistake
                                    ? Theme.of(context).colorScheme.error
                                    : _accent,
                              ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Semantics(
                                liveRegion: true,
                                excludeSemantics: true,
                                label: _feedback ?? greeting,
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
                                      style: TextStyle(
                                        color: _muted,
                                        fontSize: 15,
                                      ),
                                    ),
                                    Text(
                                      context.strings.correctAnswerShort,
                                      style: TextStyle(
                                        color: _accent,
                                        fontSize: 15,
                                      ),
                                    ),
                                    for (final label in [
                                      context.strings.firstStageShort,
                                      context.strings.backOneStageShort,
                                    ])
                                      Text(
                                        label,
                                        style: TextStyle(
                                          color: Theme.of(context)
                                              .colorScheme
                                              .error,
                                          fontSize: 15,
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          ] else
                            const Spacer(),
                          if (widget.alarmAction != null)
                            Flexible(child: widget.alarmAction!),
                          if (widget.practice)
                            IconButton(
                              tooltip: context.strings.leavePractice,
                              onPressed: () => Navigator.maybePop(context),
                              icon: Icon(Icons.close, color: _muted),
                            ),
                        ],
                      ),
                    ),
                  if (_restoringProgress) const LinearProgressIndicator(),
                  if (_progressError != null)
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: Text(_progressError!),
                    ),
                  Expanded(
                    child: IgnorePointer(
                      ignoring: _restoringProgress,
                      child:
                          _activeKind == ChallengeKind.memory &&
                              _showPattern &&
                              _hard
                          ? _memoryPreview()
                          : SingleChildScrollView(
                              padding: const EdgeInsets.fromLTRB(
                                24,
                                28,
                                24,
                                24,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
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
                                              MediaQuery.textScalerOf(context)
                                                      .scale(1) >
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
                  ),
                  if (!widget.practice && widget.onEmergencyExit != null)
                    Padding(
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
                    ),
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
    ChallengeKind.qr =>
      widget.qrValue.isEmpty && _practiceQr == null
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
    ChallengeKind.shake => ShakeTask(
      key: ValueKey('shake-$_roundSerial'),
      difficulty: widget.difficulty,
      onComplete: () => _answer(true),
    ),
    ChallengeKind.maze => MazeTask(
      key: ValueKey('maze-$_roundSerial'),
      difficulty: widget.difficulty,
      practice: widget.practice,
      onComplete: () => _answer(true),
      onMistake: () => _answer(false),
    ),
    ChallengeKind.flags => FlagTask(
      key: ValueKey('flags-$_roundSerial'),
      difficulty: widget.difficulty,
      onAnswer: _answer,
    ),
    ChallengeKind.mixed => const SizedBox.shrink(),
  };

  Widget _instruction(String title, String subtitle) => Column(
    children: [
      Text(
        title,
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: 22,
          fontWeight: FontWeight.w600,
          color: _text,
        ),
      ),
      const SizedBox(height: 8),
      Text(
        subtitle,
        textAlign: TextAlign.center,
        style: TextStyle(color: _muted, fontSize: 15, height: 1.5),
      ),
    ],
  );

  void _submitTextAnswer() {
    if (_finished || _transitioning || _session.isComplete) return;
    final correct = switch (_activeKind) {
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
            ? appStrings.readTheMirroredPhraseAndTypeItLabel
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
        textCapitalization: mirrored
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
          helperText: mirrored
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
      FilledButton(
        key: const ValueKey('typed-challenge-submit'),
        onPressed: _transitioning || _finished ? null : _submitTextAnswer,
        child: Semantics(
          liveRegion: true,
          child: Text(
            _transitioning
                ? appStrings.correctAnswerShort
                : appStrings.checkAnswer,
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
    child: Row(
      key: const ValueKey('captcha-glyphs'),
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: [
        for (var index = 0; index < question.code.length; index += 1)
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
            decoration: InputDecoration(labelText: appStrings.answer),
            textInputAction: TextInputAction.done,
            onSubmitted: (_) =>
                _answer(int.tryParse(_typedAnswer.text) == question.answer),
          ),
          const SizedBox(height: 12),
          _answerButton(
            label: appStrings.check,
            accent: true,
            onPressed: () =>
                _answer(int.tryParse(_typedAnswer.text) == question.answer),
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

  Widget _memoryPreview() {
    final pattern = _memory!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 12, 24, 16),
      child: Column(
        children: [
          Text(
            appStrings.rememberThePattern,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 22, fontWeight: FontWeight.w600),
          ),
          Text(
            appStrings.markedSquares(pattern.cells.length),
            style: TextStyle(color: context.palette.muted),
          ),
          const SizedBox(height: 12),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final size = min(constraints.maxWidth, constraints.maxHeight);
                return Center(
                  child: SizedBox.square(
                    key: const ValueKey('complete-memory-preview'),
                    dimension: size,
                    child: GridView.builder(
                      physics: const NeverScrollableScrollPhysics(),
                      padding: EdgeInsets.zero,
                      itemCount: pattern.cellCount,
                      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: pattern.side,
                        crossAxisSpacing: 4,
                        mainAxisSpacing: 4,
                      ),
                      itemBuilder: (context, index) => Semantics(
                        label: context.strings.rowColumn(
                          index ~/ pattern.side + 1,
                          index % pattern.side + 1,
                        ),
                        selected: pattern.cells.contains(index),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: pattern.cells.contains(index)
                                ? context.palette.morning
                                : context.palette.panel,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: pattern.cells.contains(index)
                              ? Icon(
                                  Icons.circle,
                                  color: context.palette.ink,
                                  size: 12,
                                )
                              : null,
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: () {
              _previewTimer?.cancel();
              setState(() => _showPattern = false);
            },
            child: Text(appStrings.imReady, textAlign: TextAlign.center),
          ),
        ],
      ),
    );
  }

  Widget _buildMemory() {
    final pattern = _memory!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_memoryMistake)
          Text(
            appStrings.someSquaresDontMatchCompareYourAnswer,
            textAlign: TextAlign.center,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        _instruction(
          _memoryMistake
              ? appStrings.reviewThePattern
              : _showPattern
              ? appStrings.rememberThePattern
              : appStrings.repeatThePattern,
          _memoryMistake
              ? appStrings.memoryFeedbackLegend
              : _showPattern
              ? appStrings.thereAreMarkedSquares(pattern.cells.length)
              : appStrings.ofSelected(_selected.length, pattern.cells.length),
        ),
        const SizedBox(height: 24),
        LayoutBuilder(
          builder: (context, constraints) => SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SizedBox(
              width: max(
                min(360.0, constraints.maxWidth),
                pattern.side * 48.0 + (pattern.side - 1) * 6.0,
              ),
              child: GridView.builder(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                itemCount: pattern.cellCount,
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: pattern.side,
                  mainAxisSpacing: 6,
                  crossAxisSpacing: 6,
                ),
                itemBuilder: (context, index) {
                  final marked = _showPattern
                      ? pattern.cells.contains(index)
                      : _selected.contains(index);
                  final missed =
                      _memoryMistake &&
                      pattern.cells.contains(index) &&
                      !_selected.contains(index);
                  final wrong =
                      _memoryMistake &&
                      _selected.contains(index) &&
                      !pattern.cells.contains(index);
                  return Semantics(
                    button: !_showPattern && !_memoryMistake,
                    selected: marked,
                    label: context.strings.memoryCellFeedback(
                      index ~/ pattern.side + 1,
                      index % pattern.side + 1,
                      missed
                          ? context.strings.missed
                          : wrong
                          ? context.strings.extraSquare
                          : '',
                    ),
                    child: Material(
                      color: wrong
                          ? Theme.of(context).colorScheme.error
                          : marked || missed
                          ? _accent
                          : _surface,
                      borderRadius: BorderRadius.circular(16),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(16),
                        onTap: _showPattern || _memoryMistake
                            ? null
                            : () => setState(() {
                                _feedback = null;
                                if (!_selected.remove(index) &&
                                    _selected.length < pattern.cells.length) {
                                  _selected.add(index);
                                }
                              }),
                        child: marked || missed
                            ? Icon(
                                wrong
                                    ? Icons.close
                                    : missed
                                    ? Icons.radio_button_unchecked
                                    : _showPattern
                                    ? Icons.circle
                                    : Icons.check_rounded,
                                color: _background,
                                size: _showPattern ? 16 : 30,
                              )
                            : const SizedBox.expand(),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
        const SizedBox(height: 20),
        _answerButton(
          label: _memoryMistake
              ? appStrings.tryAgain
              : _showPattern
              ? appStrings.imReady
              : appStrings.check,
          accent: true,
          onPressed: _memoryMistake
              ? () => setState(_prepareRound)
              : _showPattern
              ? () {
                  _previewTimer?.cancel();
                  setState(() => _showPattern = false);
                }
              : _selected.length == pattern.cells.length
              ? () {
                  if (widget.practice && !pattern.accepts(_selected)) {
                    setState(() {
                      _session.submitIncorrect();
                      _memoryMistake = true;
                      _feedback =
                          appStrings.someSquaresDontMatchCompareYourAnswer;
                      _feedbackCorrect = false;
                    });
                  } else {
                    _answer(pattern.accepts(_selected));
                  }
                }
              : null,
        ),
        if (!_showPattern && !_memoryMistake && (!_hard || widget.practice))
          TextButton(
            onPressed: () => setState(_startPreview),
            style: TextButton.styleFrom(
              foregroundColor: _muted,
              minimumSize: const Size(48, 48),
            ),
            child: Text(appStrings.showAgain),
          ),
      ],
    );
  }

  Widget _buildStroop() {
    final question = _stroop!;
    final readWord = question.target == StroopTarget.word;
    final compact = MediaQuery.sizeOf(context).height < 680;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_hard)
          IndexedStack(
            index: readWord ? 1 : 0,
            alignment: Alignment.center,
            children: [
              for (final prompt in [
                appStrings.whatColorIsTheText,
                appStrings.whatWordIsWritten,
              ])
                _instruction(prompt, appStrings.chooseByButtonLabel),
            ],
          )
        else
          _instruction(
            appStrings.whatColorIsTheText,
            appStrings.focusOnTheInkColor,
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
                      labelColor: _hard ? _inkColor(choice.ink) : null,
                      swatch: _hard ? null : _inkColor(choice.ink),
                      onPressed: () => _answer(question.accepts(choice.name)),
                    ),
                  ),
              ],
            );
          },
        ),
      ],
    );
  }

  Widget _buildSequence() {
    final board = _sequence!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _instruction(
          appStrings.tapInOrder,
          appStrings.from1ToFindTheNextNumber(board.cellCount),
        ),
        const SizedBox(height: 16),
        Semantics(
          liveRegion: true,
          child: Text(
            _sequenceCompleted == board.cellCount
                ? appStrings.allNumbersFound
                : appStrings.next(_sequenceCompleted + 1),
            key: const ValueKey('sequence-next'),
            textAlign: TextAlign.center,
            style: TextStyle(
              color: _accent,
              fontSize: 19,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        const SizedBox(height: 20),
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: GridView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              itemCount: board.cellCount,
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: board.columns,
                mainAxisSpacing: 10,
                crossAxisSpacing: 10,
              ),
              itemBuilder: (context, index) {
                final number = board.numbers[index];
                final completed = number <= _sequenceCompleted;
                final enabled = !completed && !_transitioning && !_finished;
                void tap() => _tapSequence(board, number);
                return Semantics(
                  key: ValueKey('sequence-number-$number'),
                  button: true,
                  selected: completed,
                  enabled: enabled,
                  label: context.strings.number(number),
                  value: completed
                      ? context.strings.selected
                      : context.strings.notSelected,
                  excludeSemantics: true,
                  onTap: enabled ? tap : null,
                  child: Material(
                    color: completed ? _accent : _surface,
                    borderRadius: BorderRadius.circular(16),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(16),
                      onTap: enabled ? tap : null,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          Text(
                            '$number',
                            style: TextStyle(
                              color: completed ? _background : _text,
                              fontSize: 26,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          if (completed)
                            Positioned(
                              top: 6,
                              right: 6,
                              child: Icon(
                                Icons.check_rounded,
                                color: _background,
                                size: 14,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ],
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
        Flexible(child: Text(label, textAlign: TextAlign.center)),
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
