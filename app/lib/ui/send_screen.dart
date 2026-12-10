import 'package:flutter/material.dart';

import '../core/ffi.dart';
import '../state/app_state.dart';
import 'settings_sheet.dart';
import 'widgets.dart';

class SendScreen extends StatefulWidget {
  const SendScreen({super.key});
  @override
  State<SendScreen> createState() => _SendScreenState();
}

class _SendScreenState extends State<SendScreen> {
  final _text = TextEditingController();
  static const _quick = ['SOS', 'OK', 'Need help', 'Coming to you', 'Stay there', 'Water needed'];

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final cs = Theme.of(context).colorScheme;
    final est = s.estimate(_text.text);
    final outgoing = s.chat.where((c) => c.outgoing).toList().reversed.take(4).toList();

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
      children: [
        _LinkCard(state: s),
        const SizedBox(height: 16),
        TextField(
          controller: _text,
          minLines: 2,
          maxLines: 5,
          maxLength: 600,
          textCapitalization: s.modulation == modMorse ? TextCapitalization.characters : TextCapitalization.sentences,
          onChanged: (_) => setState(() {}),
          decoration: InputDecoration(
            hintText: s.modulation == modMorse ? 'Morse text (A–Z, 0–9)…' : 'Message…',
            suffixIcon: _text.text.isEmpty
                ? null
                : IconButton(icon: const Icon(Icons.clear_rounded), onPressed: () => setState(_text.clear)),
          ),
        ),
        Row(children: [
          Icon(Icons.timer_outlined, size: 16, color: cs.onSurfaceVariant),
          const SizedBox(width: 4),
          Text(est == null ? 'Air time —' : 'Air time ${formatDuration(est)}',
              style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13)),
          const Spacer(),
          if (s.encrypt && s.key != null && s.modulation != modMorse)
            Text('encrypted', style: TextStyle(color: cs.primary, fontSize: 13)),
        ]),
        const SizedBox(height: 8),
        Wrap(spacing: 8, runSpacing: 8, children: [
          for (final q in _quick)
            ActionChip(
              label: Text(q),
              onPressed: () => setState(() => _text.text = q),
            ),
        ]),
        const SizedBox(height: 28),
        Center(
          child: TransmitButton(
            active: s.transmitting,
            progress: s.txProgress,
            label: s.transmitting ? (s.repeat ? 'Round ${s.txRounds + 1}' : 'Sending') : 'Transmit',
            onTap: () async {
              if (s.transmitting) {
                await s.stopTx();
              } else {
                FocusScope.of(context).unfocus();
                await s.send(_text.text.trim());
              }
            },
          ),
        ),
        if (s.txError != null)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Text(s.txError!, textAlign: TextAlign.center, style: TextStyle(color: cs.error)),
          ),
        const SizedBox(height: 20),
        if (s.source == LightSource.torch) const _MorseKey(),
        if (outgoing.isNotEmpty) ...[
          const SizedBox(height: 24),
          Text('Recently sent', style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 8),
          for (final c in outgoing) ChatBubble(entry: c),
        ],
      ],
    );
  }
}

class _LinkCard extends StatelessWidget {
  const _LinkCard({required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    final s = state;
    final cs = Theme.of(context).colorScheme;
    final bps = s.chipRate / 2; // Manchester: 1 bit / 2 chips, PPM-4: 2 bits / 4 chips
    final sourceLabel = switch (s.source) {
      LightSource.torch => 'Flashlight',
      LightSource.screen => 'Screen',
      LightSource.device => s.link != null ? 'External: ${s.link!.name}' : 'External (not connected)',
    };
    return Card(
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () => showSettingsSheet(context),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Icon(switch (s.source) {
                LightSource.torch => Icons.flashlight_on_rounded,
                LightSource.screen => Icons.smartphone_rounded,
                LightSource.device => Icons.settings_input_antenna_rounded,
              }, color: cs.primary),
              const SizedBox(width: 10),
              Expanded(child: Text(sourceLabel, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 16))),
              Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
            ]),
            const SizedBox(height: 12),
            Wrap(spacing: 8, runSpacing: 8, children: [
              InfoPill(icon: Icons.waves_rounded, text: modName(s.modulation)),
              InfoPill(
                  icon: Icons.speed_rounded,
                  text: s.modulation == modMorse
                      ? '${s.chipRate.toStringAsFixed(0)} Hz dot'
                      : '${s.chipRate.toStringAsFixed(0)} Hz · ${bps.toStringAsFixed(1)} bit/s'),
              if (s.modulation != modMorse) InfoPill(icon: Icons.healing_rounded, text: 'FEC ${s.fecPercent}%'),
              InfoPill(icon: Icons.badge_outlined, text: 'ID ${s.senderId}'),
              if (s.repeat) const InfoPill(icon: Icons.repeat_rounded, text: 'repeat'),
              if (s.calibratedRate == null) const InfoPill(icon: Icons.warning_amber_rounded, text: 'not calibrated'),
            ]),
          ]),
        ),
      ),
    );
  }
}

class _MorseKey extends StatefulWidget {
  const _MorseKey();
  @override
  State<_MorseKey> createState() => _MorseKeyState();
}

class _MorseKeyState extends State<_MorseKey> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final s = AppScope.read(context);
    final cs = Theme.of(context).colorScheme;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(children: [
          const Icon(Icons.touch_app_outlined),
          const SizedBox(width: 12),
          const Expanded(child: Text('Hold to light — manual Morse key / signal lamp')),
          Listener(
            onPointerDown: (_) {
              setState(() => _down = true);
              s.keyDown();
            },
            onPointerUp: (_) {
              setState(() => _down = false);
              s.keyUp();
            },
            onPointerCancel: (_) {
              setState(() => _down = false);
              s.keyUp();
            },
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 80),
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: _down ? cs.primary : cs.primary.withValues(alpha: 0.15),
                border: Border.all(color: cs.primary, width: 2),
              ),
              child: Icon(Icons.flash_on_rounded, color: _down ? cs.onPrimary : cs.primary),
            ),
          ),
        ]),
      ),
    );
  }
}
