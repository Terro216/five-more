import 'dart:math';

import '../../l10n/strings.dart';

enum FlagCountry {
  france,
  italy,
  germany,
  netherlands,
  russia,
  ukraine,
  poland,
  indonesia,
  japan,
  bangladesh,
  belgium,
  ireland,
  ivoryCoast,
  romania,
  hungary,
  bulgaria,
  austria,
  lithuania,
  estonia,
  luxembourg,
  nigeria,
  guinea,
  mali,
  yemen,
}

class CountryFlag {
  const CountryFlag(this.id, this.colors, {this.vertical = false, this.disc});
  final FlagCountry id;
  String get country => _name(appStrings);
  String _name(AppLocalizations strings) => switch (id) {
    FlagCountry.france => strings.countryFrance,
    FlagCountry.italy => strings.countryItaly,
    FlagCountry.germany => strings.countryGermany,
    FlagCountry.netherlands => strings.countryNetherlands,
    FlagCountry.russia => strings.countryRussia,
    FlagCountry.ukraine => strings.countryUkraine,
    FlagCountry.poland => strings.countryPoland,
    FlagCountry.indonesia => strings.countryIndonesia,
    FlagCountry.japan => strings.countryJapan,
    FlagCountry.bangladesh => strings.countryBangladesh,
    FlagCountry.belgium => strings.countryBelgium,
    FlagCountry.ireland => strings.countryIreland,
    FlagCountry.ivoryCoast => strings.countryIvoryCoast,
    FlagCountry.romania => strings.countryRomania,
    FlagCountry.hungary => strings.countryHungary,
    FlagCountry.bulgaria => strings.countryBulgaria,
    FlagCountry.austria => strings.countryAustria,
    FlagCountry.lithuania => strings.countryLithuania,
    FlagCountry.estonia => strings.countryEstonia,
    FlagCountry.luxembourg => strings.countryLuxembourg,
    FlagCountry.nigeria => strings.countryNigeria,
    FlagCountry.guinea => strings.countryGuinea,
    FlagCountry.mali => strings.countryMali,
    FlagCountry.yemen => strings.countryYemen,
  };
  String get description => switch (id) {
    FlagCountry.france => appStrings.flagFrance,
    FlagCountry.italy => appStrings.flagItaly,
    FlagCountry.germany => appStrings.flagGermany,
    FlagCountry.netherlands => appStrings.flagNetherlands,
    FlagCountry.russia => appStrings.flagRussia,
    FlagCountry.ukraine => appStrings.flagUkraine,
    FlagCountry.poland => appStrings.flagPoland,
    FlagCountry.indonesia => appStrings.flagIndonesia,
    FlagCountry.japan => appStrings.flagJapan,
    FlagCountry.bangladesh => appStrings.flagBangladesh,
    FlagCountry.belgium => appStrings.flagBelgium,
    FlagCountry.ireland => appStrings.flagIreland,
    FlagCountry.ivoryCoast => appStrings.flagIvoryCoast,
    FlagCountry.romania => appStrings.flagRomania,
    FlagCountry.hungary => appStrings.flagHungary,
    FlagCountry.bulgaria => appStrings.flagBulgaria,
    FlagCountry.austria => appStrings.flagAustria,
    FlagCountry.lithuania => appStrings.flagLithuania,
    FlagCountry.estonia => appStrings.flagEstonia,
    FlagCountry.luxembourg => appStrings.flagLuxembourg,
    FlagCountry.nigeria => appStrings.flagNigeria,
    FlagCountry.guinea => appStrings.flagGuinea,
    FlagCountry.mali => appStrings.flagMali,
    FlagCountry.yemen => appStrings.flagYemen,
  };
  final List<int> colors;
  final bool vertical;
  final int? disc;

  static String _key(String text) => text
      .trim()
      .toLowerCase()
      .replaceAll('ё', 'е')
      .replaceAll('ô', 'o')
      .replaceAll(RegExp(r"[’‘ʼ'\s.‐‑–—-]"), '');

  bool accepts(String text) {
    final answer = _key(text);
    if (answer.isEmpty) return false;
    if (appTranslations.any((strings) => _key(_name(strings)) == answer)) {
      return true;
    }
    return switch (id) {
      FlagCountry.ivoryCoast => const {
        'cotedivoire',
        'theivorycoast',
        'берегслоновойкости',
      }.contains(answer),
      FlagCountry.netherlands => const {
        'thenetherlands',
        'holland',
        'голландия',
      }.contains(answer),
      FlagCountry.russia => const {
        'рф',
        'российскаяфедерация',
        'russianfederation',
        'therussianfederation',
      }.contains(answer),
      FlagCountry.germany => const {
        'фрг',
        'федеративнаяреспубликагермания',
        'federalrepublicofgermany',
      }.contains(answer),
      FlagCountry.ireland => const {
        'republicofireland',
        'республикаирландия',
      }.contains(answer),
      _ => false,
    };
  }
}

const countryFlags = [
  CountryFlag(FlagCountry.france, [
    0xFF002654,
    0xFFFFFFFF,
    0xFFED2939,
  ], vertical: true),
  CountryFlag(FlagCountry.italy, [
    0xFF009246,
    0xFFFFFFFF,
    0xFFCE2B37,
  ], vertical: true),
  CountryFlag(FlagCountry.germany, [0xFF000000, 0xFFDD0000, 0xFFFFCC00]),
  CountryFlag(FlagCountry.netherlands, [0xFFAE1C28, 0xFFFFFFFF, 0xFF21468B]),
  CountryFlag(FlagCountry.russia, [0xFFFFFFFF, 0xFF0039A6, 0xFFD52B1E]),
  CountryFlag(FlagCountry.ukraine, [0xFF0057B7, 0xFFFFD700]),
  CountryFlag(FlagCountry.poland, [0xFFFFFFFF, 0xFFDC143C]),
  CountryFlag(FlagCountry.indonesia, [0xFFFF0000, 0xFFFFFFFF]),
  CountryFlag(FlagCountry.japan, [0xFFFFFFFF], disc: 0xFFBC002D),
  CountryFlag(FlagCountry.bangladesh, [0xFF006A4E], disc: 0xFFF42A41),
  CountryFlag(FlagCountry.belgium, [
    0xFF000000,
    0xFFFAE042,
    0xFFED2939,
  ], vertical: true),
  CountryFlag(FlagCountry.ireland, [
    0xFF169B62,
    0xFFFFFFFF,
    0xFFFF883E,
  ], vertical: true),
  CountryFlag(FlagCountry.ivoryCoast, [
    0xFFF77F00,
    0xFFFFFFFF,
    0xFF009E60,
  ], vertical: true),
  CountryFlag(FlagCountry.romania, [
    0xFF002B7F,
    0xFFFCD116,
    0xFFCE1126,
  ], vertical: true),
  CountryFlag(FlagCountry.hungary, [0xFFCE2939, 0xFFFFFFFF, 0xFF477050]),
  CountryFlag(FlagCountry.bulgaria, [0xFFFFFFFF, 0xFF00966E, 0xFFD62612]),
  CountryFlag(FlagCountry.austria, [0xFFED2939, 0xFFFFFFFF, 0xFFED2939]),
  CountryFlag(FlagCountry.lithuania, [0xFFFDB913, 0xFF006A44, 0xFFC1272D]),
  CountryFlag(FlagCountry.estonia, [0xFF4891D9, 0xFF000000, 0xFFFFFFFF]),
  CountryFlag(FlagCountry.luxembourg, [0xFFED2939, 0xFFFFFFFF, 0xFF00A1DE]),
  CountryFlag(FlagCountry.nigeria, [
    0xFF008751,
    0xFFFFFFFF,
    0xFF008751,
  ], vertical: true),
  CountryFlag(FlagCountry.guinea, [
    0xFFCE1126,
    0xFFFCD116,
    0xFF009460,
  ], vertical: true),
  CountryFlag(FlagCountry.mali, [
    0xFF14B53A,
    0xFFFCD116,
    0xFFCE1126,
  ], vertical: true),
  CountryFlag(FlagCountry.yemen, [0xFFCE1126, 0xFFFFFFFF, 0xFF000000]),
];

typedef FlagQuestion = ({CountryFlag answer, List<CountryFlag> choices});

/// All stages in a session, including retries in a mix, share one pool.
/// Only the identifiers of previously shown countries go into the checkpoint.
class FlagDeck {
  FlagDeck({required this.advanced});

  final bool advanced;
  final _seen = <FlagCountry>{};
  List<String> get history => [for (final id in _seen) id.name];
  Iterable<CountryFlag> get _pool =>
      advanced ? countryFlags : countryFlags.take(10);

  void restore(Object? history) {
    if (history is! List || history.length > countryFlags.length) return;
    final byName = {for (final flag in _pool) flag.id.name: flag.id};
    _seen
      ..clear()
      ..addAll(history.map((id) => byName[id]).whereType<FlagCountry>());
  }

  FlagQuestion draw(Random random) {
    final pool = _pool.toList();
    final last = _seen.lastOrNull;
    if (_seen.length == pool.length) _seen.clear();
    final available = pool
        .where((f) => !_seen.contains(f.id) && f.id != last)
        .toList();
    final answer = available[random.nextInt(available.length)];
    _seen.add(answer.id);
    // Decoys still come from the full pool, even late in a series.
    pool.remove(answer);
    pool.shuffle(random);
    final choices = [answer, ...pool.take(advanced ? 5 : 3)]..shuffle(random);
    return (answer: answer, choices: List.unmodifiable(choices));
  }
}
