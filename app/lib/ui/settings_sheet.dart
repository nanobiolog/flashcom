import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../core/ffi.dart';
import '../state/app_state.dart';
import 'widgets.dart';

const _qrPrefix = 'flashcom:key:';

Future<void> showSettingsSheet(BuildContext context) => showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: const Color(0xFF121317),
      builder: (_) => const FractionallySizedBox(heightFactor: 0.9, child: SettingsSheet()),
    );

class SettingsSheet extends StatefulWidget {
  const SettingsSheet({super.key});
  @override
  State<SettingsSheet> createState() => _SettingsSheetState();
}

class _SettingsSheetState extends State<SettingsSheet> {
  final _pass = TextEditingController();
  bool _deriving = false;

  @override
  void dispose() {
    _pass.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final cs = Theme.of(context).colorScheme;
    final maxStrength = s.device?.torchMaxStrength ?? 1;
    return ListView(padding: const EdgeInsets.fromLTRB(20, 0, 20, 32), children: [
      Text('Link settings', style: Theme.of(context).textTheme.titleLarge),
      Text('Both phones must use the same modulation. The receiver detects the rate automatically.',
          style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13)),
      const SectionTitle('Light source'),
      SegmentedButton<LightSource>(
        segments: const [
          ButtonSegment(value: LightSource.torch, icon: Icon(Icons.flashlight_on_outlined), label: Text('Flashlight')),
          ButtonSegment(value: LightSource.screen, icon: Icon(Icons.smartphone_outlined), label: Text('Screen')),
          ButtonSegment(value: LightSource.device, icon: Icon(Icons.settings_input_antenna), label: Text('External')),
        ],
        selected: {s.source},
        onSelectionChanged: (v) => s.update((s) => s.source = v.first),
      ),
      if (s.source == LightSource.torch && maxStrength > 1) ...[
        const SizedBox(height: 8),
        Row(children: [
          const SizedBox(width: 90, child: Text('Brightness')),
          Expanded(
            child: Slider(
              value: (s.torchStrength == 0 ? maxStrength : s.torchStrength).toDouble(),
              min: 1,
              max: maxStrength.toDouble(),
              divisions: maxStrength - 1,
              onChanged: (v) => s.update((s) => s.torchStrength = v.round()),
            ),
          ),
        ]),
      ],
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Dark screen while transmitting'),
        subtitle: const Text('Dims the display so only the signal light is visible'),
        value: s.stealthScreen,
        onChanged: (v) => s.update((s) => s.stealthScreen = v),
      ),
      const SectionTitle('Modulation'),
      SegmentedButton<int>(
        segments: const [
          ButtonSegment(value: modManchester, label: Text('Manchester')),
          ButtonSegment(value: modPpm4, label: Text('PPM-4')),
          ButtonSegment(value: modMorse, label: Text('Morse')),
        ],
        selected: {s.modulation},
        onSelectionChanged: (v) => s.update((s) => s.modulation = v.first),
      ),
      Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Text(
          switch (s.modulation) {
            modPpm4 => 'Light is on only 25% of the time: less heat and battery, same speed.',
            modMorse => 'Readable by humans and any Morse app. No error correction or encryption.',
            _ => 'Robust default, self-clocking, works with any torch.',
          },
          style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13),
        ),
      ),
      const SectionTitle('Speed'),
      Wrap(spacing: 8, runSpacing: 8, children: [
        for (final r in standardRates)
          ChoiceChip(
            label: Text('${r.toStringAsFixed(0)} Hz'),
            selected: s.chipRate == r,
            avatar: s.calibratedRate == r ? const Icon(Icons.verified_rounded, size: 16) : null,
            onSelected: (_) => s.update((s) => s.chipRate = r),
          ),
      ]),
      Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Text('≈ ${(s.chipRate / 2).toStringAsFixed(1)} bit/s. Calibrate to find the fastest reliable rate. '
            'Slower is more robust at long range.', style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13)),
      ),
      if (s.modulation != modMorse) ...[
        const SectionTitle('Error correction'),
        Row(children: [
          Expanded(
            child: Slider(
              value: s.fecPercent.toDouble(),
              min: 10,
              max: 100,
              divisions: 9,
              label: '${s.fecPercent}%',
              onChanged: (v) => s.update((s) => s.fecPercent = v.round()),
            ),
          ),
          SizedBox(width: 50, child: Text('${s.fecPercent}%')),
        ]),
        Text('Reed–Solomon parity. More = survives more glitches, but longer air time.',
            style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13)),
      ],
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Repeat until stopped'),
        subtitle: const Text('Receivers can join any time; long messages use fountain coding'),
        value: s.repeat,
        onChanged: (v) => s.update((s) => s.repeat = v),
      ),
      const SectionTitle('Identity'),
      Row(children: [
        const Expanded(child: Text('Sender ID (0–255)')),
        SizedBox(
          width: 90,
          child: TextFormField(
            initialValue: '${s.senderId}',
            keyboardType: TextInputType.number,
            textAlign: TextAlign.center,
            onChanged: (v) {
              final n = int.tryParse(v);
              if (n != null && n >= 0 && n <= 255) s.update((s) => s.senderId = n);
            },
          ),
        ),
      ]),
      const SectionTitle('Private channel (encryption)'),
      if (s.key != null) ...[
        Row(children: [
          Icon(Icons.lock_rounded, color: cs.primary),
          const SizedBox(width: 8),
          Expanded(child: Text('Channel ${s.channelTag} — XChaCha20 + BLAKE2b MAC')),
          TextButton(onPressed: () => s.setPassphrase(null), child: const Text('Remove')),
        ]),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Encrypt outgoing messages'),
          value: s.encrypt,
          onChanged: (v) => s.update((s) => s.encrypt = v),
        ),
        Row(children: [
          OutlinedButton.icon(onPressed: () => _showQr(context, s.key!), icon: const Icon(Icons.qr_code_2_rounded), label: const Text('Show key QR')),
        ]),
      ] else ...[
        TextField(
          controller: _pass,
          obscureText: true,
          decoration: const InputDecoration(hintText: 'Shared passphrase (agree in person)'),
        ),
        const SizedBox(height: 8),
        Row(children: [
          FilledButton(
            onPressed: _deriving
                ? null
                : () async {
                    setState(() => _deriving = true);
                    await s.setPassphrase(_pass.text);
                    _pass.clear();
                    if (mounted) setState(() => _deriving = false);
                  },
            child: Text(_deriving ? 'Deriving key…' : 'Set passphrase'),
          ),
          const SizedBox(width: 8),
          OutlinedButton.icon(
            onPressed: () => _scanQr(context, s),
            icon: const Icon(Icons.qr_code_scanner_rounded),
            label: const Text('Scan key'),
          ),
        ]),
      ],
      Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Text(
          'Encryption hides the content. The light itself is still visible to anyone looking. '
          'Messages from other channels show as locked.',
          style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12),
        ),
      ),
    ]);
  }

  void _showQr(BuildContext context, Uint8List key) {
    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Channel key'),
        content: SizedBox(
          width: 260,
          height: 300,
          child: Column(children: [
            Container(
              color: Colors.white,
              padding: const EdgeInsets.all(8),
              child: QrImageView(data: '$_qrPrefix${base64.encode(key)}', size: 240),
            ),
            const SizedBox(height: 8),
            const Text('Scan on the other phone. Anyone with this code can read your messages.', style: TextStyle(fontSize: 12)),
          ]),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Done'))],
      ),
    );
  }

  Future<void> _scanQr(BuildContext context, AppState s) async {
    await s.stopCamera();
    if (!context.mounted) return;
    final code = await Navigator.of(context).push<String>(MaterialPageRoute(builder: (_) => const _QrScanPage()));
    if (code == null || !code.startsWith(_qrPrefix)) return;
    try {
      final k = base64.decode(code.substring(_qrPrefix.length));
      if (k.length == 32) await s.setRawKey(Uint8List.fromList(k));
    } catch (_) {}
  }
}

class _QrScanPage extends StatefulWidget {
  const _QrScanPage();
  @override
  State<_QrScanPage> createState() => _QrScanPageState();
}

class _QrScanPageState extends State<_QrScanPage> {
  bool _done = false;
  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Scan channel key')),
        body: MobileScanner(onDetect: (capture) {
          if (_done) return;
          for (final b in capture.barcodes) {
            final v = b.rawValue;
            if (v != null && v.startsWith(_qrPrefix)) {
              _done = true;
              Navigator.of(context).pop(v);
              return;
            }
          }
        }),
      );
}
