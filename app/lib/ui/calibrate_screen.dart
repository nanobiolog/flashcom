import 'package:flutter/material.dart';

import '../core/ffi.dart';
import '../core/hw.dart';
import '../state/app_state.dart';
import 'widgets.dart';

class CalibrateScreen extends StatefulWidget {
  const CalibrateScreen({super.key});
  @override
  State<CalibrateScreen> createState() => _CalibrateScreenState();
}

class _CalibrateScreenState extends State<CalibrateScreen> {
  Map? _latency;
  bool _latencyBusy = false;
  CalibResult? _self;
  bool _selfBusy = false;
  String? _selfError;
  int _role = 0; // 0 sender, 1 receiver
  CalibResult? _link;
  bool _linkBusy = false;

  List<double> get _ladder => standardRates.where((r) => r >= 5).toList();
  Duration? _ladderTime;
  Duration _ladderDuration(AppState s) => _ladderTime ??= FlashCore.duration(s.buildCalib(_ladder));

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final cs = Theme.of(context).colorScheme;
    return ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 24), children: [
      Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(children: [
            Icon(Icons.speed_rounded, color: cs.primary, size: 32),
            const SizedBox(width: 14),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('${s.chipRate.toStringAsFixed(0)} Hz chip rate', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
                Text(
                  s.calibratedRate != null
                      ? '${s.deviceKey} · calibrated ${s.calibratedRate!.toStringAsFixed(0)} Hz'
                      : '${s.deviceKey} · not calibrated yet',
                  style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13),
                ),
              ]),
            ),
          ]),
        ),
      ),
      const SectionTitle('1 · Torch timing (software)'),
      Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Measures how fast the system reports the flashlight switching. Quick upper bound, no camera needed.'),
            const SizedBox(height: 12),
            if (_latency != null) ...[
              if (_latency!['error'] != null)
                Text('${_latency!['error']}', style: TextStyle(color: cs.error))
              else
                Wrap(spacing: 8, runSpacing: 8, children: [
                  InfoPill(icon: Icons.flash_on, text: 'on ${(_latency!['onMs'] as num?)?.toStringAsFixed(1) ?? '-'} ms'),
                  InfoPill(icon: Icons.flash_off, text: 'off ${(_latency!['offMs'] as num?)?.toStringAsFixed(1) ?? '-'} ms'),
                  InfoPill(icon: Icons.speed, text: '≤ ${(_latency!['maxHz'] as num?)?.toStringAsFixed(0) ?? '-'} Hz'),
                ]),
              const SizedBox(height: 12),
            ],
            FilledButton.tonalIcon(
              onPressed: _latencyBusy
                  ? null
                  : () async {
                      setState(() => _latencyBusy = true);
                      final r = await Hw.instance.torchLatency(cycles: 12);
                      if (mounted) {
                        setState(() {
                          _latency = r;
                          _latencyBusy = false;
                        });
                      }
                    },
              icon: _latencyBusy ? const _Spinner() : const Icon(Icons.timer_outlined),
              label: const Text('Run timing test'),
            ),
          ]),
        ),
      ),
      const SectionTitle('2 · Optical self-test (one phone)'),
      Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('In a dim room hold the back of the phone 20–40 cm from a white wall. '
                'The phone flashes a rate ladder and its own camera checks which rates are decoded.'),
            const SizedBox(height: 12),
            if (_self != null) _ResultTable(result: _self!),
            if (_selfError != null) Text(_selfError!, style: TextStyle(color: cs.error)),
            const SizedBox(height: 8),
            Row(children: [
              FilledButton.icon(
                onPressed: _selfBusy
                    ? null
                    : () async {
                        setState(() {
                          _selfBusy = true;
                          _selfError = null;
                          _self = null;
                        });
                        try {
                          final r = await s.runSelfTest(onUpdate: (r) => mounted ? setState(() => _self = r) : null);
                          if (mounted) setState(() => _self = r);
                        } catch (e) {
                          if (mounted) setState(() => _selfError = '$e');
                        }
                        if (mounted) setState(() => _selfBusy = false);
                      },
                icon: _selfBusy ? const _Spinner() : const Icon(Icons.play_arrow_rounded),
                label: Text(_selfBusy ? 'Testing…' : 'Start self-test'),
              ),
              const SizedBox(width: 8),
              if (_self?.recommended != null)
                OutlinedButton(
                  onPressed: () => s.saveCalibration(_self!.recommended!, 'self'),
                  child: Text('Use ${_self!.recommended!.toStringAsFixed(0)} Hz'),
                ),
            ]),
          ]),
        ),
      ),
      const SectionTitle('3 · Two-phone link test'),
      Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('The real test: one phone sends a rate ladder, the other receives at the actual distance. '
                'Use the recommended rate on both phones.'),
            const SizedBox(height: 12),
            SegmentedButton<int>(
              segments: const [
                ButtonSegment(value: 0, icon: Icon(Icons.flashlight_on_outlined), label: Text('Sender')),
                ButtonSegment(value: 1, icon: Icon(Icons.visibility_outlined), label: Text('Receiver')),
              ],
              selected: {_role},
              onSelectionChanged: (v) => setState(() => _role = v.first),
            ),
            const SizedBox(height: 12),
            if (_role == 0) ...[
              Text('Ladder ${_ladder.first.toStringAsFixed(0)}–${_ladder.last.toStringAsFixed(0)} Hz, '
                  '${formatDuration(_ladderDuration(s))} per round, repeats until stopped.'),
              const SizedBox(height: 8),
              FilledButton.icon(
                onPressed: () => s.transmitting ? s.stopTx() : s.play(s.buildCalib(_ladder), loop: true),
                icon: Icon(s.transmitting ? Icons.stop_rounded : Icons.flash_on_rounded),
                label: Text(s.transmitting ? 'Stop ladder' : 'Send ladder'),
              ),
            ] else ...[
              if (_link != null) _ResultTable(result: _link!),
              const SizedBox(height: 8),
              Row(children: [
                FilledButton.icon(
                  onPressed: _linkBusy
                      ? null
                      : () async {
                          setState(() {
                            _linkBusy = true;
                            _link = null;
                          });
                          await s.startCamera();
                          final d = _ladderDuration(s) + const Duration(seconds: 4);
                          final r = await s.collectCalib(_ladder, d,
                              onUpdate: (r) => mounted ? setState(() => _link = r) : null);
                          await s.stopCamera();
                          if (mounted) {
                            setState(() {
                              _link = r;
                              _linkBusy = false;
                            });
                          }
                        },
                  icon: _linkBusy ? const _Spinner() : const Icon(Icons.visibility_rounded),
                  label: Text(_linkBusy ? 'Listening…' : 'Listen for ladder'),
                ),
                const SizedBox(width: 8),
                if (_link?.recommended != null)
                  OutlinedButton(
                    onPressed: () => s.saveCalibration(_link!.recommended!, 'link'),
                    child: Text('Use ${_link!.recommended!.toStringAsFixed(0)} Hz'),
                  ),
              ]),
              if (_linkBusy)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text('Aim at the sender (Receive tab settings apply: zoom, exposure).',
                      style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13)),
                ),
            ],
          ]),
        ),
      ),
    ]);
  }
}

class _ResultTable extends StatelessWidget {
  const _ResultTable({required this.result});
  final CalibResult result;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final rec = result.recommended;
    return Column(children: [
      for (final p in result.points)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(children: [
            SizedBox(width: 56, child: Text('${p.rate.toStringAsFixed(0)} Hz', style: TextStyle(fontWeight: p.rate == rec ? FontWeight.bold : null))),
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: p.ratio,
                  minHeight: 8,
                  color: p.ratio >= 0.66 ? cs.primary : cs.error,
                  backgroundColor: cs.surfaceContainerHighest,
                ),
              ),
            ),
            SizedBox(width: 56, child: Text('${p.received}/${p.expected}', textAlign: TextAlign.right)),
          ]),
        ),
      const SizedBox(height: 6),
      Text(rec != null ? 'Recommended: ${rec.toStringAsFixed(0)} Hz (${(rec / 2).toStringAsFixed(1)} bit/s)' : 'No rate passed yet',
          style: TextStyle(color: rec != null ? cs.primary : cs.onSurfaceVariant, fontWeight: FontWeight.w600)),
      const SizedBox(height: 8),
    ]);
  }
}

class _Spinner extends StatelessWidget {
  const _Spinner();
  @override
  Widget build(BuildContext context) => const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2));
}
