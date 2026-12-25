import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/theme.dart';
import '../../l10n/strings.dart';
import '../../services/phrase_library.dart';

class PhraseSettings extends StatefulWidget {
  const PhraseSettings({super.key, this.library});

  final PhraseLibrary? library;

  @override
  State<PhraseSettings> createState() => _PhraseSettingsState();
}

class _PhraseSettingsState extends State<PhraseSettings> {
  PhraseLibrary get _library => widget.library ?? PhraseLibrary.instance;
  String? _status;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _library.load().catchError((Object _) {
      _show(appStrings.couldntReadQuoteSettingsReopenThisScreen, failed: true);
    });
  }

  void _show(String? status, {bool failed = false}) {
    if (!mounted) return;
    setState(() {
      _status = status;
      _failed = failed;
    });
  }

  Future<void> _update(Future<void> Function() save) async {
    _show(null);
    try {
      await save();
    } catch (_) {
      _show(appStrings.couldntSaveTheSettingTryAgain, failed: true);
    }
  }

  Future<void> _refresh() async {
    _show(null);
    try {
      final result = await _library.refresh();
      switch (result.state) {
        case PhraseRefreshState.interrupted:
          _show(appStrings.quoteDownloadStopped);
        case PhraseRefreshState.recent:
          _show(null);
        case PhraseRefreshState.finished:
          final pauses = _library.pauses;
          final failures = result.incomplete
              .where(
                (source) =>
                    pauses[source]?.throttled != true &&
                    !result.unreachable.contains(source),
              )
              .map((source) => source.label)
              .join(', ');
          final messages = [
            if (result.added > 0)
              appStrings.quotesAdded(result.added)
            else if (result.incomplete.isEmpty)
              appStrings.noNewQuotesYet,
            if (failures.isNotEmpty)
              appStrings.quoteDownloadIncomplete(failures),
            if (result.unreachable.isNotEmpty)
              appStrings.quoteConnectionFailed(
                result.unreachable.map((s) => s.label).join(', '),
              ),
          ];
          _show(
            messages.isEmpty ? null : messages.join(' '),
            failed: result.incomplete.isNotEmpty && result.added == 0,
          );
      }
    } catch (_) {
      _show(appStrings.couldntSaveTheNewQuotesTryAgain, failed: true);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _library,
    builder: (context, _) {
      final canChange = _library.ready && !_library.changingSetting;
      final enabled = _library.enabled;
      final count = _library.availableCount;
      return ExpansionTile(
        tilePadding: EdgeInsets.zero,
        childrenPadding: const EdgeInsets.only(bottom: 12),
        expandedCrossAxisAlignment: CrossAxisAlignment.start,
        title: Text(context.strings.mirrorTextPhrases),
        children: [
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: Text(context.strings.downloadQuotes),
            subtitle: Text(
              _library.english
                  ? context.strings.englishQuoteSource
                  : _library.supportsBanter
                  ? context.strings.quoteBatchHint
                  : context.strings.sayingsAndQuotesFromWikiquote,
            ),
            value: enabled,
            onChanged: canChange
                ? (value) => _update(() => _library.setEnabled(value))
                : null,
          ),
          if (_library.supportsBanter && enabled) ...[
            Text(
              context.strings.quoteSources,
              style: Theme.of(context).textTheme.titleSmall,
            ),
            RadioGroup<QuoteSelection>(
              groupValue: _library.selection,
              onChanged: (value) {
                if (value != null && canChange) {
                  _update(() => _library.setSelection(value));
                }
              },
              child: Column(
                children: [
                  for (final mode in QuoteSelection.values)
                    RadioListTile<QuoteSelection>(
                      contentPadding: EdgeInsets.zero,
                      value: mode,
                      enabled: canChange,
                      title: Text(switch (mode) {
                        QuoteSelection.regular => context.strings.regularQuotes,
                        QuoteSelection.mixed => context.strings.mixedQuotes,
                        QuoteSelection.banterOnly => context.strings.banterOnly,
                      }),
                    ),
                ],
              ),
            ),
            Text(
              context.strings.quotesToDigitalMayContainStrongLanguage,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
          if (enabled) ...[
            const SizedBox(height: 8),
            Text(
              count > 0
                  ? context.strings.offlineQuotes(count)
                  : context
                        .strings
                        .quotesWillBeAvailableOfflineAfterDownloading,
              style: TextStyle(color: context.palette.muted),
            ),
            _DownloadControl(library: _library, download: _refresh),
          ],
          if (_status != null)
            Semantics(
              liveRegion: true,
              child: Text(
                _status!,
                style: TextStyle(
                  color: _failed
                      ? Theme.of(context).colorScheme.error
                      : context.palette.muted,
                ),
              ),
            ),
        ],
      );
    },
  );
}

class _DownloadControl extends StatefulWidget {
  const _DownloadControl({required this.library, required this.download});
  final PhraseLibrary library;
  final VoidCallback download;

  @override
  State<_DownloadControl> createState() => _DownloadControlState();
}

class _DownloadControlState extends State<_DownloadControl> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _updateTimer();
  }

  @override
  void didUpdateWidget(_DownloadControl oldWidget) {
    super.didUpdateWidget(oldWidget);
    _updateTimer();
  }

  void _updateTimer() {
    _timer?.cancel();
    if (widget.library.pauses.isEmpty || widget.library.alarmRinging) return;
    _timer = Timer(const Duration(seconds: 1), () => setState(_updateTimer));
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  String _remaining(Duration duration) {
    final seconds = (duration.inMilliseconds / 1000).ceil().clamp(
      1,
      0x7fffffff,
    );
    final hours = seconds ~/ 3600;
    final minutes = hours > 0
        ? '$hours:${(seconds ~/ 60 % 60).toString().padLeft(2, '0')}'
        : '${seconds ~/ 60}';
    return '$minutes:${(seconds % 60).toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final library = widget.library;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextButton.icon(
          onPressed: library.canDownload ? widget.download : null,
          icon: const Icon(Icons.download_rounded),
          label: Text(
            library.refreshing
                ? context.strings.downloading
                : context.strings.downloadMore,
          ),
        ),
        for (final pause in library.pauses.entries)
          Text(
            pause.value.throttled
                ? context.strings.quoteSourceLimited(
                    pause.key.label,
                    _remaining(pause.value.remaining),
                  )
                : context.strings.quoteSourcePause(
                    pause.key.label,
                    _remaining(pause.value.remaining),
                  ),
            style: TextStyle(color: context.palette.muted),
          ),
      ],
    );
  }
}
