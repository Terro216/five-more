import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/strings.dart';

const _channel = MethodChannel('five_more/nfc');

Future<String?> pairNfcTag(BuildContext context) => Navigator.push<String>(
  context,
  MaterialPageRoute(
    builder: (context) => Scaffold(
      appBar: AppBar(title: Text(context.strings.nfcRegister)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            NfcTask(onMatched: (digest) => Navigator.pop(context, digest)),
          ],
        ),
      ),
    ),
  ),
);

/// Pairing and unconfigured practice require two deliberate, matching reads.
/// A real wake-up must always have a pre-registered fingerprint.
class NfcTask extends StatefulWidget {
  const NfcTask({
    super.key,
    this.expected,
    required this.onMatched,
    this.onMistake,
  });
  final String? expected;
  final ValueChanged<String> onMatched;
  final VoidCallback? onMistake;

  @override
  State<NfcTask> createState() => _NfcTaskState();
}

class _NfcTaskState extends State<NfcTask> {
  static int _next = 0;
  final _owner = 'reader-${++_next}';
  String? _first, _error;
  bool _scanning = false, _done = false, _active = true;
  int _request = 0;

  void _stop() {
    if (!_scanning) return;
    _request++;
    _scanning = false;
    unawaited(
      _channel.invokeMethod<void>('stop', _owner).catchError((Object _) {}),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _active = TickerMode.valuesOf(context).enabled;
    if (!_active) _stop();
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  Future<void> _scan() async {
    if (!_active || _done || _scanning) return;
    final id = ++_request;
    setState(() {
      _error = null;
      _scanning = true;
    });
    String? value;
    try {
      value = await _channel.invokeMethod<String>('scan', _owner);
    } on PlatformException catch (error) {
      if (mounted && id == _request) _error = error.code;
    } catch (_) {
      if (mounted && id == _request) _error = 'failed';
    }
    if (!mounted || id != _request || !_active) return;
    setState(() => _scanning = false);
    if (value == null) return;
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(value)) {
      setState(() => _error = 'empty');
      return;
    }
    final expected = widget.expected ?? _first;
    if (expected == null) {
      setState(() => _first = value);
    } else if (expected == value) {
      _done = true;
      widget.onMatched(value);
    } else if (widget.expected != null && widget.onMistake != null) {
      _done = true;
      widget.onMistake!();
    } else {
      setState(() {
        _first = null;
        _error = widget.expected == null ? 'different' : 'wrong';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = context.strings;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Icon(
          Icons.nfc_rounded,
          size: 64,
          color: Theme.of(context).colorScheme.primary,
        ),
        const SizedBox(height: 16),
        Semantics(
          liveRegion: true,
          child: Text(
            _first != null
                ? s.nfcRescan
                : widget.expected == null
                ? s.nfcExplain
                : s.nfcTap,
            textAlign: TextAlign.center,
          ),
        ),
        const SizedBox(height: 16),
        if (_error != null)
          Semantics(
            liveRegion: true,
            child: Text(switch (_error) {
              'disabled' => s.nfcDisabled,
              'unavailable' => s.nfcUnsupported,
              'empty' => s.nfcInvalid,
              'different' => s.nfcMismatched,
              'wrong' => s.nfcWrong,
              _ => s.nfcReadFailed,
            }, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ),
        if (_error == 'disabled')
          TextButton(
            onPressed: () async {
              try {
                if (await _channel.invokeMethod<bool>('settings') != true &&
                    mounted) {
                  setState(() => _error = 'failed');
                }
              } catch (_) {
                if (mounted) setState(() => _error = 'failed');
              }
            },
            child: Text(s.nfcSettings),
          ),
        const SizedBox(height: 12),
        FilledButton.icon(
          key: const ValueKey('nfc-scan'),
          onPressed: _scanning || _done ? null : _scan,
          icon: const Icon(Icons.contactless_outlined),
          label: Text(
            _scanning
                ? s.nfcReady
                : _error != null
                ? s.nfcRetry
                : s.nfcRead,
            textAlign: TextAlign.center,
          ),
        ),
      ],
    );
  }
}
