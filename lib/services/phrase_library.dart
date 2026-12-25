import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../features/challenges/challenge_models.dart';
import '../l10n/strings.dart';
import '../models/quote_credit.dart';
import 'quote_downloader.dart';

enum PhraseRefreshState { finished, recent, interrupted }

enum QuoteSelection { regular, mixed, banterOnly }

class PhraseRefresh {
  const PhraseRefresh(
    this.state, {
    this.added = 0,
    this.incomplete = const [],
    this.unreachable = const [],
  });

  final PhraseRefreshState state;
  final int added;
  final List<QuoteSource> incomplete;
  final List<QuoteSource> unreachable;
}

typedef _SourceCache = ({
  List<MirrorTextQuestion> quotes,
  DateTime? refreshAfter,
  bool throttled,
  int page,
});

/// Downloads happen only on demand in settings. Challenges read local text.
class PhraseLibrary extends ChangeNotifier {
  PhraseLibrary({this.browser = kIsWeb, DateTime Function()? now})
    : _now = now ?? DateTime.now;

  static final instance = PhraseLibrary();
  static const _cacheKey = 'phrases.quotes.v2';
  final bool browser;
  final DateTime Function() _now;
  bool get english => appStrings.localeName == 'en';
  bool get supportsBanter => !browser && !english;

  SharedPreferences? _prefs;
  Future<void>? _loading;
  bool _enabled = false, _ringing = false;
  QuoteSelection _selection = QuoteSelection.regular;
  bool _changingSetting = false;
  int _generation = 0;
  http.Client? _active;
  final Set<String> _seen = {};
  var _cache = <QuoteSource, _SourceCache>{};
  var _legacy = <MirrorTextQuestion>[];

  bool get ready => _prefs != null;
  bool get enabled => _enabled;
  QuoteSelection get selection => _selection;
  bool get _onlyBanter =>
      supportsBanter && selection == QuoteSelection.banterOnly;
  bool get alarmRinging => _ringing;
  bool get refreshing => _active != null;
  bool get changingSetting => _changingSetting;

  Iterable<QuoteSource> get _selectedSources => [
    if (english)
      QuoteSource.englishWikiquote
    else if (!_onlyBanter)
      QuoteSource.wikiquote,
    if (!english && !browser && !_onlyBanter) QuoteSource.citaty,
    if (supportsBanter && selection != QuoteSelection.regular)
      QuoteSource.banter,
  ];

  Map<QuoteSource, ({Duration remaining, bool throttled})> get pauses {
    final now = _now();
    final waiting = <QuoteSource, ({Duration remaining, bool throttled})>{};
    for (final source in _selectedSources) {
      final cached = _cache[source];
      final until = cached?.refreshAfter;
      if (cached == null || until == null || !until.isAfter(now)) continue;
      waiting[source] = (
        remaining: until.difference(now),
        throttled: cached.throttled,
      );
    }
    return waiting;
  }

  bool get canDownload =>
      ready &&
      enabled &&
      !_ringing &&
      !refreshing &&
      !changingSetting &&
      pauses.length < _selectedSources.length;

  Iterable<MirrorTextQuestion> get _downloaded sync* {
    for (final source in _selectedSources) {
      yield* _cache[source]?.quotes ?? const [];
    }
    if (!english && !_onlyBanter) yield* _legacy;
  }

  int get availableCount => _downloaded
      .map((q) => MirrorTextQuestion.answerKey(q.text))
      .toSet()
      .length;

  void setAlarmRinging(bool value) {
    if (_ringing == value) return;
    _ringing = value;
    if (value) _cancelRefresh();
    notifyListeners();
  }

  void _cancelRefresh() {
    _generation++;
    _active?.close();
  }

  Future<void> load() => ready
      ? Future.value()
      : _loading ??= _load().whenComplete(() => _loading = null);

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    _enabled = prefs.getBool('phrases.enabled') ?? false;
    _selection =
        QuoteSelection.values
            .where((mode) => mode.name == prefs.getString('phrases.selection'))
            .firstOrNull ??
        (prefs.getBool('phrases.banter') == true
            ? QuoteSelection.mixed
            : QuoteSelection.regular);
    _legacy = [
      for (final value in prefs.getStringList('phrases.cache') ?? [])
        if (MirrorTextQuestion.clean(value) case final text?)
          MirrorTextQuestion(text),
    ];
    _seen.addAll(
      (prefs.getStringList('phrases.seen') ?? [])
          .take(500)
          .toList()
          .reversed
          .map(MirrorTextQuestion.answerKey),
    );
    try {
      final raw = jsonDecode(prefs.getString(_cacheKey) ?? '{}');
      if (raw is Map) {
        for (final source in QuoteSource.values) {
          final stored = raw[source.name];
          if (stored is! Map || stored['quotes'] is! List) continue;
          final quotes = <MirrorTextQuestion>[];
          for (final entry in (stored['quotes'] as List).whereType<Map>()) {
            final value = entry['text'];
            final credit = QuoteCredit.fromJson(entry['credit']);
            final text = value is String
                ? MirrorTextQuestion.clean(
                    value,
                    english: source == QuoteSource.englishWikiquote,
                  )
                : null;
            if (credit?.source == source && text != null) {
              quotes.add(MirrorTextQuestion(text, credit: credit));
            }
          }
          final until = stored['refreshAfter'];
          _cache[source] = (
            quotes: quotes,
            page: stored['page'] as int? ?? 0,
            refreshAfter: until is String ? DateTime.tryParse(until) : null,
            throttled: stored['throttled'] == true,
          );
        }
      }
    } on FormatException {
      // A damaged download must not stop the built-in or previously saved tasks.
    }
    _prefs = prefs;
    notifyListeners();
  }

  Future<void> setEnabled(bool value) => _setPreference(
    () => _prefs!.setBool('phrases.enabled', value),
    () => _enabled = value,
  );

  Future<void> setSelection(QuoteSelection value) async {
    if (!supportsBanter) return;
    await _setPreference(
      () => _prefs!.setString('phrases.selection', value.name),
      () => _selection = value,
    );
  }

  Future<void> _setPreference(
    Future<bool> Function() write,
    VoidCallback apply,
  ) async {
    await load();
    if (_changingSetting) return;
    _changingSetting = true;
    _cancelRefresh();
    notifyListeners();
    try {
      if (!await write()) {
        throw StateError(appStrings.couldntSaveYourChoice);
      }
      apply();
    } finally {
      _changingSetting = false;
      notifyListeners();
    }
  }

  Future<PhraseRefresh> refresh({http.Client? client}) async {
    await load();
    const interrupted = PhraseRefresh(PhraseRefreshState.interrupted);
    if (!enabled || _ringing || refreshing || changingSetting) {
      return interrupted;
    }
    final now = _now();
    final waiting = pauses;
    final sources = _selectedSources
        .where((s) => !waiting.containsKey(s))
        .toList();
    if (sources.isEmpty) return const PhraseRefresh(PhraseRefreshState.recent);

    final generation = _generation;
    final downloadInEnglish = english;
    final transport = client ?? http.Client();
    _active = transport;
    bool allowed() =>
        enabled &&
        !_ringing &&
        generation == _generation &&
        english == downloadInEnglish;
    notifyListeners();
    try {
      final before = _downloaded
          .map((q) => MirrorTextQuestion.answerKey(q.text))
          .toSet();
      final download = QuoteDownloader(
        transport,
        browser: browser,
        allowed: allowed,
      );
      final batches = await Future.wait(
        sources.map(
          (source) =>
              download.fetch(source, now, page: _cache[source]?.page ?? 0),
        ),
      );
      if (!allowed()) return interrupted;
      final next = Map<QuoteSource, _SourceCache>.of(_cache);
      final incomplete = <QuoteSource>[];
      final unreachable = <QuoteSource>[];
      for (var i = 0; i < sources.length; i++) {
        final source = sources[i];
        final batch = batches[i];
        if (batch.incomplete) incomplete.add(source);
        if (batch.unreachable) unreachable.add(source);
        if (batch.quotes.isEmpty && batch.retryAfter == null) continue;
        final quotes = <String, MirrorTextQuestion>{};
        for (final quote in [...batch.quotes, ...?_cache[source]?.quotes]) {
          quotes.putIfAbsent(
            MirrorTextQuestion.answerKey(quote.text),
            () => quote,
          );
        }
        // A manual batch of four random quotes can be repeated immediately.
        // Keep the pause for large pages and honor provider limits in all modes.
        final delay =
            batch.retryAfter ??
            (batch.incomplete || source == QuoteSource.banter
                ? null
                : const Duration(minutes: 1));
        next[source] = (
          quotes: quotes.values.toList(),
          page: (_cache[source]?.page ?? 0) + (batch.quotes.isEmpty ? 0 : 1),
          refreshAfter: delay == null ? null : _now().toUtc().add(delay),
          throttled: batch.retryAfter != null,
        );
      }
      if (batches.any(
        (batch) => batch.quotes.isNotEmpty || batch.retryAfter != null,
      )) {
        final written = await _prefs!.setString(
          _cacheKey,
          jsonEncode({
            for (final entry in next.entries)
              entry.key.name: {
                'page': entry.value.page,
                'refreshAfter': entry.value.refreshAfter?.toIso8601String(),
                'throttled': entry.value.throttled,
                'quotes': [
                  for (final quote in entry.value.quotes)
                    {'text': quote.text, 'credit': quote.credit!.toJson()},
                ],
              },
          }),
        );
        if (!written) throw StateError(appStrings.couldntSaveQuotes);
        _cache = next;
      }
      if (!allowed()) return interrupted;
      final after = _downloaded
          .map((q) => MirrorTextQuestion.answerKey(q.text))
          .toSet();
      return PhraseRefresh(
        PhraseRefreshState.finished,
        added: after.difference(before).length,
        incomplete: incomplete,
        unreachable: unreachable,
      );
    } catch (_) {
      if (!allowed()) return interrupted;
      rethrow;
    } finally {
      if (client == null) transport.close();
      _active = null;
      notifyListeners();
    }
  }

  MirrorTextQuestion next(
    Random random,
    ChallengeDifficulty difficulty, {
    String? previous,
  }) {
    final maxLength = [24, 50, 90, 140][difficulty.index];
    final minLength = [12, 12, 30, 55][difficulty.index];
    final pool = <String, MirrorTextQuestion>{};
    if (enabled) {
      for (final quote in _downloaded) {
        if (quote.text.length >= minLength && quote.text.length <= maxLength) {
          pool.putIfAbsent(
            MirrorTextQuestion.answerKey(quote.text),
            () => quote,
          );
        }
      }
    }
    final excluded = MirrorTextQuestion.answerKey(previous ?? '');
    final downloadedKeys = pool.keys.toSet();
    if (enabled && _onlyBanter) {
      if (pool.isEmpty || (pool.length == 1 && pool.containsKey(excluded))) {
        // Short local streetwise sayings keep each difficulty playable before
        // the first download, including when its source has no suitable length.
        for (final text in _offlineBanter[difficulty.index]) {
          pool[MirrorTextQuestion.answerKey(text)] = MirrorTextQuestion(text);
        }
      }
    } else {
      for (var seed = 0; seed < 30; seed++) {
        final quote = generateMirrorTextQuestion(Random(seed), difficulty);
        pool.putIfAbsent(MirrorTextQuestion.answerKey(quote.text), () => quote);
      }
    }
    var choices = pool.keys
        .where((key) => key != excluded && !_seen.contains(key))
        .toList();
    if (choices.isEmpty) {
      _seen.removeAll(pool.keys);
      choices = pool.keys.where((key) => key != excluded).toList();
    }

    final downloaded = choices.where(downloadedKeys.contains).toList();
    if (downloaded.isNotEmpty) {
      final regular = downloaded
          .where((key) => pool[key]!.credit?.source != QuoteSource.banter)
          .toList();
      final banter = downloaded
          .where((key) => pool[key]!.credit?.source == QuoteSource.banter)
          .toList();
      choices = banter.isNotEmpty && (regular.isEmpty || random.nextInt(4) == 0)
          ? banter
          : regular;
    }
    final key = choices[random.nextInt(choices.length)];
    _seen.add(key);
    if (_seen.length > 500) _seen.remove(_seen.first);
    unawaited(_saveSeen());
    return pool[key]!;
  }

  Future<void> _saveSeen() async {
    try {
      await (await SharedPreferences.getInstance()).setStringList(
        'phrases.seen',
        _seen.toList().reversed.toList(),
      );
    } catch (_) {
      // A storage failure must not interrupt a challenge.
    }
  }
}

const _offlineBanter = [
  ['Волк встал первым', 'Брат, пора вставать', 'Держи слово, брат'],
  [
    'Волк будильник на потом не ставит',
    'Брат за брата, а подъём по расписанию',
    'Сказал встану — держи слово',
  ],
  [
    'У волка два правила: встать самому и разбудить стаю',
    'Брат, пока ты споришь с подушкой, чайник уже закипел',
    'Если дал слово встать пораньше, подушка поймёт',
  ],
  [
    'Волк обещал стае встретить рассвет и теперь тихо ищет второй носок',
    'Брат, настоящий хозяин своего утра сам решает, кому сегодня ставить чайник',
    'Слово крепче будильника, особенно когда вся стая уже ждёт тебя у подъезда',
  ],
];
