import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:five_more/features/challenges/challenge_models.dart';
import 'package:five_more/features/challenges/phrase_settings.dart';
import 'package:five_more/models/quote_credit.dart';
import 'package:five_more/services/phrase_library.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _wikiText = 'Это был сюрприз!';
const _bookText = 'Книга, которую хочется открыть ещё раз.';
const _filmText = 'Карета подана, но кучер ушёл обедать.';
const _banterText = '— Волк! Сбрось настройки по умолчанию.';

http.Response _response(String body) => http.Response(
  body,
  200,
  headers: {'content-type': 'text/plain; charset=utf-8'},
);

http.Response _wikiResponse() => _response(
  jsonEncode({
    'parse': {
      'revid': 128,
      'text': '''
<h2>Цитаты</h2>
<table><tr class="q-text"><td>•</td><td><em>Это был</em><br>сюрприз! — <span class="q-comment">примечание</span></td></tr>
<tr class="q-author"><td></td><td>Чужая подпись</td></tr></table>
<h2>О фильме</h2>
<table><tr class="q-text"><td></td><td>Этот отзыв не цитата.</td></tr></table>
''',
    },
  }),
);

http.Response _citatyResponse({required bool book}) => _response('''
<article id="node-${book ? 42 : 43}" class="node-quote-${book ? 'book' : 'film'}">
  <div class="field-name-body"><p>${book ? _bookText : _filmText}</p></div>
  <a data-source="${book ? 'Записки кота' : 'Приключения кареты'}">Скопировать</a>
</article>
''');

class _TestPhraseLibrary extends PhraseLibrary {
  _TestPhraseLibrary(this.transport, {super.now});

  final http.Client transport;

  @override
  Future<PhraseRefresh> refresh({http.Client? client}) =>
      super.refresh(client: client ?? transport);
}

void main() {
  testWidgets(
    'quote settings show partial success and only request banter when selected',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 640);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final hosts = <String>[];
      final transport = MockClient((request) async {
        hosts.add(request.url.host);
        if (request.url.host == QuoteSource.wikiquote.host) {
          return _wikiResponse();
        }
        if (request.url.host == QuoteSource.banter.host) {
          return _response(jsonEncode({'id': 4040, 'quote': _banterText}));
        }
        return http.Response('', 503, headers: {'retry-after': '60'});
      });
      final library = _TestPhraseLibrary(transport);
      addTearDown(library.dispose);
      addTearDown(transport.close);
      await library.load();
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(1.5)),
            child: child!,
          ),
          home: Scaffold(
            body: ListView(
              padding: const EdgeInsets.all(16),
              children: [PhraseSettings(library: library)],
            ),
          ),
        ),
      );
      Future<void> tap(String text) async {
        final target = find.text(text);
        await tester.ensureVisible(target);
        await tester.pumpAndSettle();
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      await tap('Фразы для зеркального текста');
      expect(find.text('Только пацанские'), findsNothing);
      await tap('Скачивать цитаты');
      expect(hosts, isEmpty);
      await tap('Пополнить запас');
      expect(find.text('Цитат офлайн — 1'), findsOneWidget);
      expect(
        find.textContaining('Citaty.info временно ограничил загрузку.'),
        findsOneWidget,
      );
      expect(hosts, isNot(contains(QuoteSource.banter.host)));
      hosts.clear();
      await tap('Только пацанские');
      expect(hosts, isEmpty);
      await tap('Пополнить запас');
      expect(hosts, List.filled(4, QuoteSource.banter.host));
      expect(find.text('Цитат офлайн — 1'), findsOneWidget);
      expect(
        find.textContaining('Citaty.info временно ограничил'),
        findsNothing,
      );
      await tap('Пополнить запас');
      expect(hosts, List.filled(8, QuoteSource.banter.host));
      expect(find.text('Новых подходящих цитат пока нет.'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test('valid but unsuitable streetwise quotes do not cause a network error or a pause', () async {
    final library = PhraseLibrary();
    addTearDown(library.dispose);
    await library.setEnabled(true);
    await library.setSelection(QuoteSelection.banterOnly);
    final client = MockClient(
      (_) async =>
          _response(jsonEncode({'id': 42, 'quote': 'Слишком длинно ' * 20})),
    );
    addTearDown(client.close);
    final result = await library.refresh(client: client);
    expect(result.added, 0);
    expect(result.incomplete, isEmpty);
    expect(library.canDownload, isTrue);
    expect(library.availableCount, 0);
  });

  testWidgets(
    'a real limit expires without a countdown or automatic download',
    (tester) async {
      var now = DateTime.utc(2026, 12, 12, 9);
      var requests = 0;
      final client = MockClient((_) async {
        requests++;
        if (requests == 1) {
          return http.Response(
            '',
            429,
            headers: {
              'date': 'Sat, 12 Dec 2026 10:00:00 GMT',
              'retry-after': 'Sat, 12 Dec 2026 10:00:03 GMT',
            },
          );
        }
        throw http.ClientException('offline');
      });
      final library = _TestPhraseLibrary(client, now: () => now);
      addTearDown(library.dispose);
      addTearDown(client.close);
      await library.setEnabled(true);
      await library.setSelection(QuoteSelection.banterOnly);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListView(children: [PhraseSettings(library: library)]),
          ),
        ),
      );
      await tester.tap(find.text('Фразы для зеркального текста'));
      await tester.pumpAndSettle();
      final download = find.text('Пополнить запас');
      await tester.ensureVisible(download);
      await tester.tap(download);
      await tester.pumpAndSettle();
      expect(
        find.text('quotes.to.digital временно ограничил загрузку.'),
        findsOneWidget,
      );
      expect(library.canDownload, isFalse);
      final reopened = PhraseLibrary(now: () => now);
      addTearDown(reopened.dispose);
      await reopened.load();
      expect(reopened.pauses[QuoteSource.banter]?.throttled, isTrue);
      expect(
        (await reopened.refresh(client: client)).state,
        PhraseRefreshState.recent,
      );
      now = now.add(const Duration(seconds: 2));
      await tester.pump(const Duration(seconds: 2));
      expect(find.textContaining('0:01'), findsNothing);
      expect(find.textContaining('ограничил загрузку'), findsOneWidget);
      now = now.add(const Duration(seconds: 1));
      await tester.pumpAndSettle(const Duration(seconds: 1));
      expect(find.textContaining('ограничил загрузку'), findsNothing);
      expect(requests, 1);
      expect(library.canDownload, isTrue);
      await tester.tap(download);
      await tester.pumpAndSettle();
      expect(requests, 2);
      expect(
        find.textContaining('Нет ответа от quotes.to.digital'),
        findsOneWidget,
      );
      expect(library.canDownload, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test(
    'failing part of a batch keeps other quotes and credits on disk',
    () async {
      final requests = <Uri>[];
      final client = MockClient((request) async {
        final url = request.url;
        expect(url.scheme, 'https');
        expect(request.method, 'GET');
        requests.add(url);
        if (url.host == QuoteSource.wikiquote.host) {
          return requests.where((uri) => uri.host == url.host).length == 2
              ? _response('["not a Wikiquote page"]')
              : _wikiResponse();
        }
        expect(url.host, QuoteSource.citaty.host);
        expect(url.path, anyOf('/book', '/movie'));
        return url.path == '/book'
            ? _citatyResponse(book: true)
            : http.Response('', 503);
      });
      final library = PhraseLibrary();
      addTearDown(library.dispose);
      addTearDown(client.close);

      expect(
        (await library.refresh(client: client)).state,
        PhraseRefreshState.interrupted,
      );
      expect(requests, isEmpty);
      await library.setEnabled(true);
      final result = await library.refresh(client: client);
      expect(result.added, 2);
      expect(result.incomplete, [QuoteSource.wikiquote, QuoteSource.citaty]);
      expect(requests.length, 5);

      final reopened = PhraseLibrary();
      addTearDown(reopened.dispose);
      await reopened.load();
      final short = reopened.next(Random(1), ChallengeDifficulty.easy);
      expect(short.text, _wikiText);
      expect(
        short.credit!.link.toString(),
        'https://ru.wikiquote.org/w/index.php?oldid=128',
      );
      final book = reopened.next(
        Random(1),
        ChallengeDifficulty.medium,
        previous: _wikiText,
      );
      expect(book.text, _bookText);
      expect(book.credit!.title, 'Записки кота');
      expect(book.credit!.link.toString(), 'https://citaty.info/quote/42');
      expect(book.accepts('книга которую хочется открыть еще раз'), isTrue);
      expect(book.accepts('книга которую хочется открыть вновь'), isFalse);
    },
  );

  test('a separate opt-in adds banter and switching it off excludes its saved quotes', () async {
    final requests = <String>[];
    final client = MockClient((request) async {
      final host = request.url.host;
      requests.add(host);
      if (host == QuoteSource.wikiquote.host) return _wikiResponse();
      if (host == QuoteSource.citaty.host) {
        return _citatyResponse(book: request.url.path == '/book');
      }
      expect(host, QuoteSource.banter.host);
      return _response(jsonEncode({'id': 4040, 'quote': _banterText}));
    });
    addTearDown(client.close);
    final library = PhraseLibrary();
    addTearDown(library.dispose);
    await library.setEnabled(true);
    expect(library.selection, QuoteSelection.regular);
    expect((await library.refresh(client: client)).added, 3);
    expect(requests, isNot(contains(QuoteSource.banter.host)));

    await library.setSelection(QuoteSelection.mixed);
    requests.clear();
    final more = await library.refresh(client: client);
    expect(more.added, 1);
    expect(
      requests.where((host) => host == QuoteSource.banter.host),
      hasLength(4),
    );
    expect(
      requests,
      containsAll([QuoteSource.wikiquote.host, QuoteSource.citaty.host]),
    );
    expect(library.pauses, isEmpty);
    expect(library.availableCount, 4);

    final reopened = PhraseLibrary();
    addTearDown(reopened.dispose);
    await reopened.load();
    expect(reopened.selection, QuoteSelection.mixed);
    expect(reopened.availableCount, 4);
    expect(
      (await reopened.refresh(client: client)).state,
      PhraseRefreshState.finished,
    );
    expect(
      requests.where((host) => host == QuoteSource.banter.host),
      hasLength(8),
    );
    final picked = [
      for (var seed = 0; seed < 10; seed++)
        reopened.next(Random(seed), ChallengeDifficulty.medium),
    ];
    final banter = picked.firstWhere((q) => q.text == _banterText);
    expect(banter.credit!.link.toString(), 'https://quotes.to.digital/4040');

    await reopened.setSelection(QuoteSelection.regular);
    expect(reopened.availableCount, 3);
    for (var seed = 0; seed < 10; seed++) {
      expect(
        reopened.next(Random(seed), ChallengeDifficulty.medium).text,
        isNot(_banterText),
      );
    }
    await reopened.setSelection(QuoteSelection.mixed);
    expect(reopened.availableCount, 4);
  });

  test(
    'old downloaded phrases still work offline and web calls only Wikiquote',
    () async {
      SharedPreferences.setMockInitialValues({
        'phrases.enabled': true,
        'phrases.cache': [_filmText],
        'phrases.banter': true,
        'phrases.refreshed': DateTime.now().toIso8601String(),
      });
      final library = PhraseLibrary(browser: true);
      addTearDown(library.dispose);
      await library.load();
      expect(library.availableCount, 1);
      expect(library.next(Random(2), ChallengeDifficulty.hard).text, _filmText);
      var requests = 0;
      final client = MockClient((request) async {
        requests++;
        expect(request.url.host, QuoteSource.wikiquote.host);
        expect(request.url.queryParameters['origin'], '*');
        expect(request.headers['Api-User-Agent'], contains('FiveMore'));
        return _wikiResponse();
      });
      addTearDown(client.close);
      final result = await library.refresh(client: client);
      expect(result.added, 1);
      expect(requests, 3);
    },
  );

  test('streetwise-only rotates offline, excludes legacy sources and keeps a growing collection', () async {
    final source = QuoteSource.banter;
    final credit = QuoteCredit(
      source: source,
      title: 'Пацанская цитата',
      link: Uri.https(source.host, '/1'),
    );
    SharedPreferences.setMockInitialValues({
      'phrases.enabled': true,
      'phrases.banter': true,
      'phrases.cache': [_bookText],
      'phrases.quotes.v2': jsonEncode({
        source.name: {
          'quotes': [
            for (var n = 0; n < 190; n++)
              {'text': 'Брат держит слово номер $n', 'credit': credit.toJson()},
          ],
        },
      }),
    });
    final initial = PhraseLibrary();
    await initial.load();
    expect(initial.selection, QuoteSelection.mixed);
    await initial.setSelection(QuoteSelection.banterOnly);
    final library = PhraseLibrary();
    await library.load();
    expect(library.availableCount, 190);
    final transport = MockClient((request) async {
      expect(request.url.host, source.host);
      return _response(jsonEncode({'quote': _banterText, 'id': 4040}));
    });
    addTearDown(transport.close);
    expect((await library.refresh(client: transport)).added, 1);
    var previous = '';
    for (var i = 0; i < 250; i++) {
      final question = library.next(
        Random(i),
        ChallengeDifficulty.medium,
        previous: previous,
      );
      expect(question.credit?.source, source);
      expect(question.text, isNot(previous));
      previous = question.text;
    }
    final extreme = library.next(Random(2), ChallengeDifficulty.extreme);
    expect(extreme.text.length, greaterThanOrEqualTo(55));
    expect(extreme.credit, isNull);
    await library.setSelection(QuoteSelection.regular);
    expect(library.availableCount, 1);
  });

  for (final ring in [false, true]) {
    test(
      ring ? 'ringing stops the batch' : 'revoking consent stops the batch',
      () async {
        final library = PhraseLibrary(browser: true);
        addTearDown(library.dispose);
        await library.setEnabled(true);
        final started = Completer<void>();
        final reply = Completer<http.Response>();
        var requests = 0;
        final client = MockClient((_) {
          requests++;
          if (!started.isCompleted) started.complete();
          return reply.future;
        });
        addTearDown(client.close);
        final download = library.refresh(client: client);
        await started.future;
        if (ring) {
          library.setAlarmRinging(true);
        } else {
          await library.setEnabled(false);
        }
        reply.complete(_wikiResponse());
        expect((await download).state, PhraseRefreshState.interrupted);
        expect(requests, 1);
        expect(library.availableCount, 0);
      },
    );
  }

  test('provider backoff stops further requests and leaves the offline task usable', () async {
    final library = PhraseLibrary(browser: true);
    addTearDown(library.dispose);
    await library.setEnabled(true);
    var count = 0;
    final client = MockClient((_) async {
      count++;
      return http.Response('', 429, headers: {'retry-after': '60'});
    });
    addTearDown(client.close);
    expect((await library.refresh(client: client)).incomplete, [
      QuoteSource.wikiquote,
    ]);
    expect(
      (await library.refresh(client: client)).state,
      PhraseRefreshState.recent,
    );
    expect(count, 1);
    final fallback = library.next(Random(1), ChallengeDifficulty.extreme);
    expect(fallback.credit, isNull);
    expect(fallback.accepts(fallback.text), isTrue);
    expect(MirrorTextQuestion.clean('<script>тест тест</script>'), isNull);
    expect(MirrorTextQuestion.clean('а' * 141), isNull);
  });
}
