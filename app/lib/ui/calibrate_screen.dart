import 'package:flutter/material.dart';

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
  int _role = 0; // 0 sender, 1 receiver
  Duration? _ladderTime;

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final cs = Theme.of(context).colorScheme;
    final c = s.calib;
    final selfRunning = c != null && !c.done && c.title == 'Optical self-test';
    final listenRunning = c != null && !c.done && c.title != 'Optical self-test';
    _ladderTime ??= s.core == null ? null : s.ladderDuration(AppState.linkLadder);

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
                  [
                    s.deviceKey,
                    s.calibratedRate != null ? 'calibrated ${s.calibratedRate!.toStringAsFixed(0)} Hz' : 'not calibrated yet',
                    if (s.torchLeadUs > 0) 'torch lead ${(s.torchLeadUs / 1000).toStringAsFixed(0)} ms',
                  ].join(' · '),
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
            const Text('Measures how quickly the torch reports switching on and off. '
                'Most torches turn on slower than off. FlashCom then fires ON edges early to compensate.'),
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
                      await s.saveTorchTiming(r);
                      if (mounted) {
                        setState(() {
                          _latency = r;
                          _latencyBusy = false;
                        });
                      }
                    },
              icon: _latencyBusy ? const _Spinner() : const Icon(Icons.timer_outlined),
              label: Text(_latencyBusy ? 'Measuring…' : 'Run timing test'),
            ),
          ]),
        ),
      ),
      const SectionTitle('2 · Optical self-test (one phone)'),
      Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('In a dark room, hold the phone screen-up with the flash 0.3–1 m from a wall or ceiling. '
                'The flashlight blinks test patterns and the front camera watches the room light up. '
                'Fast rates are tried first, and the test stops at the first rate that decodes cleanly.'),
            const SizedBox(height: 12),
            if (c != null && c.title == 'Optical self-test') _ProgressPanel(progress: c),
            Row(children: [
              if (!selfRunning)
                FilledButton.icon(
                  onPressed: listenRunning ? null : s.runSelfTest,
                  icon: const Icon(Icons.play_arrow_rounded),
                  label: const Text('Start self-test'),
                )
              else
                OutlinedButton.icon(onPressed: s.cancelCalibration, icon: const Icon(Icons.stop_rounded), label: const Text('Stop')),
              const SizedBox(width: 8),
              if (c != null && c.done && c.title == 'Optical self-test' && c.result.recommended != null)
                FilledButton.tonal(
                  onPressed: () => s.saveCalibration(c.result.recommended!, 'self'),
                  child: Text('Use ${c.result.recommended!.toStringAsFixed(0)} Hz'),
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
            const Text('The real test, at the real distance. One phone sends a ladder from 20 Hz down to 5 Hz, '
                'and the other receives it. Then use the recommended rate on both phones.'),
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
              Text('One round takes ${_ladderTime == null ? '—' : formatDuration(_ladderTime!)}, and it repeats until you stop it. '
                  'Start the receiver first, then start sending.'),
              const SizedBox(height: 8),
              if (s.transmitting && s.txDuration.inSeconds > 0) ...[
                LinearProgressIndicator(value: s.txProgress, minHeight: 6, borderRadius: BorderRadius.circular(3)),
                const SizedBox(height: 6),
                Text('Round ${s.txRounds + 1} · ${formatDuration(s.txDuration * (1 - s.txProgress))} left in this round',
                    style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13)),
                const SizedBox(height: 8),
              ],
              FilledButton.icon(
                onPressed: () => s.transmitting ? s.stopTx() : s.play(s.buildCalib(AppState.linkLadder), loop: true, forceTorch: true),
                icon: Icon(s.transmitting ? Icons.stop_rounded : Icons.flash_on_rounded),
                label: Text(s.transmitting ? 'Stop ladder' : 'Send ladder'),
              ),
            ] else ...[
              if (c != null && c.title != 'Optical self-test') _ProgressPanel(progress: c),
              Row(children: [
                if (!listenRunning)
                  FilledButton.icon(
                    onPressed: selfRunning ? null : s.listenForLadder,
                    icon: const Icon(Icons.visibility_rounded),
                    label: const Text('Listen for ladder'),
                  )
                else
                  OutlinedButton.icon(onPressed: s.cancelCalibration, icon: const Icon(Icons.stop_rounded), label: const Text('Finish')),
                const SizedBox(width: 8),
                if (c != null && c.title != 'Optical self-test' && c.result.recommended != null)
                  FilledButton.tonal(
                    onPressed: () => s.saveCalibration(c.result.recommended!, 'link'),
                    child: Text('Use ${c.result.recommended!.toStringAsFixed(0)} Hz'),
                  ),
              ]),
              if (listenRunning)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text('Your Receive tab settings (lens, zoom, exposure) are used.',
                      style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13)),
                ),
            ],
          ]),
        ),
      ),
    ]);
  }
}

class _ProgressPanel extends StatelessWidget {
  const _ProgressPanel({required this.progress});
  final CalibProgress progress;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final p = progress;
    final rec = p.result.recommended;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (!p.done) ...[
        Row(children: [
          Expanded(child: Text(p.status.isEmpty ? p.title : p.status, style: const TextStyle(fontWeight: FontWeight.w600))),
          Text('${formatDuration(p.elapsed)} · ≤${formatDuration(p.remaining)} left',
              style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13)),
        ]),
        const SizedBox(height: 8),
        LinearProgressIndicator(value: p.fraction, minHeight: 8, borderRadius: BorderRadius.circular(4)),
        const SizedBox(height: 12),
      ],
      if (p.error != null) Padding(padding: const EdgeInsets.only(bottom: 8), child: Text(p.error!, style: TextStyle(color: cs.error))),
      for (final pt in p.result.points)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(children: [
            SizedBox(
              width: 56,
              child: Text('${pt.rate.toStringAsFixed(0)} Hz',
                  style: TextStyle(
                    fontWeight: pt.rate == rec || pt.rate == p.currentRate && !p.done ? FontWeight.bold : null,
                    color: pt.tested || pt.received > 0 ? null : cs.onSurfaceVariant,
                  )),
            ),
            Expanded(
              child: LinearProgressIndicator(
                value: pt.tested || pt.received > 0 ? pt.ratio : 0,
                minHeight: 8,
                borderRadius: BorderRadius.circular(4),
                color: pt.passed ? cs.primary : cs.error,
                backgroundColor: cs.surfaceContainerHighest,
              ),
            ),
            SizedBox(
              width: 92,
              child: Text(
                pt.tested || pt.received > 0
                    ? '${pt.received}/${pt.expected}${pt.received > 0 ? ' · fix ${pt.avgCorrected.toStringAsFixed(1)}' : ''}'
                    : '—',
                textAlign: TextAlign.right,
                style: const TextStyle(fontSize: 12.5),
              ),
            ),
          ]),
        ),
      const SizedBox(height: 6),
      Text(
        rec != null
            ? 'Recommended: ${rec.toStringAsFixed(0)} Hz (${(rec / 2).toStringAsFixed(1)} bit/s, includes a 15% safety margin)'
            : p.done
                ? 'No rate passed. Make the room darker, move closer, or check that the flash is not covered.'
                : 'No rate has passed yet',
        style: TextStyle(color: rec != null ? cs.primary : cs.onSurfaceVariant, fontWeight: FontWeight.w600),
      ),
      const SizedBox(height: 12),
    ]);
  }
}

class _Spinner extends StatelessWidget {
  const _Spinner();
  @override
  Widget build(BuildContext context) => const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2));
}
