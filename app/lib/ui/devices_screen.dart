import 'package:flutter/material.dart';

import '../core/hw.dart';
import '../state/app_state.dart';
import 'widgets.dart';

class DevicesScreen extends StatefulWidget {
  const DevicesScreen({super.key});
  @override
  State<DevicesScreen> createState() => _DevicesScreenState();
}

class _DevicesScreenState extends State<DevicesScreen> {
  final _host = TextEditingController(text: '192.168.4.1');
  List<Map> _usb = const [];
  String? _usbMsg;

  @override
  void dispose() {
    _host.dispose();
    super.dispose();
  }

  Future<void> _scanUsb() async {
    try {
      final l = await Hw.instance.usbList();
      setState(() {
        _usb = l;
        _usbMsg = l.isEmpty ? 'No USB serial device found (OTG cable connected?)' : null;
      });
    } catch (e) {
      setState(() => _usbMsg = '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final cs = Theme.of(context).colorScheme;
    final d = s.device;
    return ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 24), children: [
      const SectionTitle('This phone'),
      Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: d == null
              ? Text(s.initError ?? 'Reading device…')
              : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(d.key, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
                  Text('Android API ${d.sdk} · torch strength levels: ${d.torchMaxStrength}',
                      style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13)),
                  const SizedBox(height: 10),
                  for (final c in d.cameras)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      leading: Icon(c.facing == 'external' ? Icons.usb_rounded : Icons.camera_alt_outlined),
                      title: Text(c.label),
                      subtitle: Text([
                        if (c.hasFlash) 'flash',
                        if (c.manual) 'manual exposure',
                        if (c.zoomMax != null) 'zoom ≤${c.zoomMax!.toStringAsFixed(0)}×',
                      ].join(' · ')),
                      trailing: Icon(s.cameraId == c.id ? Icons.radio_button_checked : Icons.radio_button_off,
                          color: s.cameraId == c.id ? cs.primary : cs.onSurfaceVariant),
                      onTap: () => s.update((s) => s.cameraId = c.id),
                    ),
                  Text('Pick the receiving camera. USB UVC cameras appear as "External" on phones that support them (Android 14+ on many devices).',
                      style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12)),
                ]),
        ),
      ),
      const SectionTitle('External light hardware'),
      Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Icon(s.link?.connected == true ? Icons.link_rounded : Icons.link_off_rounded,
                  color: s.link?.connected == true ? cs.primary : cs.onSurfaceVariant),
              const SizedBox(width: 10),
              Expanded(child: Text(s.linkStatus ?? 'Not connected')),
              if (s.link != null) TextButton(onPressed: s.disconnectLink, child: const Text('Disconnect')),
            ]),
            const SizedBox(height: 8),
            Text('ESP32 / Arduino running the FlashCom firmware drives a laser diode or high power LED at kHz rates, '
                'and/or reads a photodiode receiver. Connect over its Wi‑Fi access point or a USB OTG cable.',
                style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13)),
            const SizedBox(height: 14),
            Row(children: [
              Expanded(
                child: TextField(
                  controller: _host,
                  decoration: const InputDecoration(labelText: 'ESP32 Wi‑Fi address', isDense: true),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.tonal(onPressed: () => s.connectWifi(_host.text.trim()), child: const Text('Wi‑Fi')),
            ]),
            const SizedBox(height: 12),
            Row(children: [
              FilledButton.tonalIcon(onPressed: _scanUsb, icon: const Icon(Icons.usb_rounded), label: const Text('Scan USB')),
              const SizedBox(width: 12),
              if (_usbMsg != null) Expanded(child: Text(_usbMsg!, style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12))),
            ]),
            for (final u in _usb)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('${u['name']}'),
                subtitle: Text('${u['driver']} · ${(u['vendorId'] as int).toRadixString(16)}:${(u['productId'] as int).toRadixString(16)}'),
                trailing: FilledButton(
                  onPressed: () async {
                    final err = await s.connectUsb(u['index'] as int, '${u['name']}');
                    if (mounted) setState(() => _usbMsg = err);
                  },
                  child: const Text('Connect'),
                ),
              ),
            if (s.link != null) ...[
              const Divider(height: 28),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Transmit through this device'),
                subtitle: const Text('Send tab uses the laser / LED instead of the flashlight'),
                value: s.source == LightSource.device,
                onChanged: (v) => s.update((s) => s.source = v ? LightSource.device : LightSource.torch),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Receive with its photodiode'),
                subtitle: const Text('Decoded messages appear in the Receive tab'),
                value: s.linkReceive,
                onChanged: s.setLinkReceive,
              ),
              Row(children: [
                OutlinedButton(onPressed: () => s.link?.ping(), child: const Text('Ping')),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: () => s.link?.play(s.core!.buildMorse('VVV', 5)),
                  child: const Text('Test blink'),
                ),
              ]),
            ],
          ]),
        ),
      ),
      const SectionTitle('Laser safety'),
      Card(
        color: cs.errorContainer.withValues(alpha: 0.25),
        child: const Padding(
          padding: EdgeInsets.all(16),
          child: Text(
            '• Never aim a laser at people, animals, vehicles or aircraft — it is illegal in most countries.\n'
            '• Use Class 1/2 (< 1 mW) lasers, or widen the beam with a diffuser; stronger lasers cause eye injury.\n'
            '• Aim at the receiver\'s photodiode / a diffusing target, not at a person holding a phone.\n'
            '• Check local regulations before using lasers outdoors.',
          ),
        ),
      ),
    ]);
  }
}
