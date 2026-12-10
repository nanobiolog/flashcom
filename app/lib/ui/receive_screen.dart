import 'dart:math';

import 'package:flutter/material.dart';

import '../core/ffi.dart';
import '../core/hw.dart';
import '../state/app_state.dart';
import 'widgets.dart';

class ReceiveScreen extends StatefulWidget {
  const ReceiveScreen({super.key});
  @override
  State<ReceiveScreen> createState() => _ReceiveScreenState();
}

class _ReceiveScreenState extends State<ReceiveScreen> {
  bool _showControls = false;

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final cs = Theme.of(context).colorScheme;
    final incoming = s.chat.where((c) => !c.outgoing).toList().reversed.toList();
    final morseTrack = s.tracks.where((t) => t.morse.trim().isNotEmpty).toList()
      ..sort((a, b) => (a.id == s.focusTrack ? 0 : 1).compareTo(b.id == s.focusTrack ? 0 : 1));

    return Column(children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
        child: _Viewfinder(state: s, compact: _showControls),
      ),
      Expanded(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          children: [
            Row(children: [
              Expanded(
                child: Text(
                  s.camera == null
                      ? (s.cameraError ?? (s.cameraBusy ? 'Starting camera…' : 'Camera off'))
                      : '${s.tracks.length} light${s.tracks.length == 1 ? '' : 's'} · ${s.rx?.fps.toStringAsFixed(0) ?? '-'} fps · rate & modulation auto',
                  style: TextStyle(color: s.cameraError != null ? cs.error : cs.onSurfaceVariant, fontSize: 13),
                ),
              ),
              IconButton(
                tooltip: 'Camera controls',
                icon: Icon(_showControls ? Icons.expand_less_rounded : Icons.tune_rounded),
                onPressed: () => setState(() => _showControls = !_showControls),
              ),
              IconButton(
                tooltip: s.camera == null ? 'Start' : 'Stop',
                icon: Icon(s.camera == null ? Icons.play_arrow_rounded : Icons.stop_rounded),
                onPressed: () => s.camera == null ? s.startCamera() : s.stopCamera(),
              ),
            ]),
            if (_showControls) _CameraControls(state: s),
            if (s.tracks.isNotEmpty)
              SizedBox(
                height: 60,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  children: [for (final t in s.tracks) _TrackChip(track: t, focused: t.id == s.focusTrack, onTap: () => s.setFocus(t.id))],
                ),
              ),
            if (morseTrack.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4, bottom: 4),
                child: Row(children: [
                  Icon(Icons.more_horiz_rounded, size: 18, color: cs.onSurfaceVariant),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text('Morse #${morseTrack.first.id}: ${morseTrack.first.morse}',
                        maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontFamily: 'monospace')),
                  ),
                ]),
              ),
            if (incoming.isEmpty)
              Padding(
                padding: const EdgeInsets.all(28),
                child: Text(
                  'Point the camera at the sender\'s light. Rate and modulation (Manchester, PPM or Morse) are detected automatically.\n'
                  'At night, use zoom or the tele lens and keep the phone steady.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: cs.onSurfaceVariant),
                ),
              )
            else ...[
              Row(children: [
                Text('Messages', style: Theme.of(context).textTheme.titleSmall),
                const Spacer(),
                TextButton(onPressed: s.clearChat, child: const Text('Clear')),
              ]),
              for (final c in incoming) ChatBubble(entry: c),
            ],
          ],
        ),
      ),
    ]);
  }
}

/// Maps a point in sensor-buffer coordinates to normalised display coordinates.
/// The preview texture already shows the image rotated by the sensor orientation.
Offset _toView(double x, double y, CameraSession c) {
  final w = c.width.toDouble(), h = c.height.toDouble();
  switch (c.sensorOrientation % 360) {
    case 90:
      return Offset((h - y) / h, x / w);
    case 180:
      return Offset((w - x) / w, (h - y) / h);
    case 270:
      return Offset(y / h, (w - x) / w);
    default:
      return Offset(x / w, y / h);
  }
}

bool _portrait(CameraSession c) => c.sensorOrientation % 180 == 90;

class _Viewfinder extends StatelessWidget {
  const _Viewfinder({required this.state, required this.compact});
  final AppState state;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final cam = state.camera;
    final h = MediaQuery.sizeOf(context).height * (compact ? 0.28 : 0.4);
    return ClipRRect(
      borderRadius: BorderRadius.circular(20),
      child: Container(
        height: h,
        width: double.infinity,
        color: Colors.black,
        child: cam == null
            ? Center(
                child: state.cameraBusy
                    ? const CircularProgressIndicator()
                    : Icon(Icons.videocam_off_outlined, size: 48, color: Colors.white.withValues(alpha: 0.3)))
            : Center(
                child: AspectRatio(
                  aspectRatio: _portrait(cam) ? cam.height / cam.width : cam.width / cam.height,
                  child: LayoutBuilder(builder: (context, box) {
                    return GestureDetector(
                      onTapUp: (d) => _tap(d.localPosition, box.biggest, cam),
                      child: Stack(fit: StackFit.expand, children: [
                        Texture(textureId: cam.textureId),
                        CustomPaint(painter: _TrackPainter(state.tracks, cam, state.focusTrack, Theme.of(context).colorScheme.primary)),
                      ]),
                    );
                  }),
                ),
              ),
      ),
    );
  }

  void _tap(Offset p, Size size, CameraSession cam) {
    TrackInfo? best;
    var bd = double.infinity;
    for (final t in state.tracks) {
      final v = _toView(t.x, t.y, cam);
      final d = (Offset(v.dx * size.width, v.dy * size.height) - p).distance;
      if (d < bd) {
        bd = d;
        best = t;
      }
    }
    if (best != null && bd < 48) state.setFocus(best.id);
  }
}

class _TrackPainter extends CustomPainter {
  _TrackPainter(this.tracks, this.cam, this.focus, this.color);
  final List<TrackInfo> tracks;
  final CameraSession cam;
  final int focus;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    for (final t in tracks) {
      final v = _toView(t.x, t.y, cam);
      final c = Offset(v.dx * size.width, v.dy * size.height);
      final locked = t.framesOk > 0;
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = t.id == focus ? 3 : 1.5
        ..color = locked ? color : (t.receiving ? Colors.lightBlueAccent : Colors.white70);
      const r = 16.0;
      canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromCenter(center: c, width: r * 2, height: r * 2), const Radius.circular(6)), paint);
      if (t.on) canvas.drawCircle(c, 3, Paint()..color = color);
      if (t.receiving) {
        canvas.drawArc(Rect.fromCenter(center: c, width: r * 2.8, height: r * 2.8), -pi / 2, 2 * pi * t.progress, false,
            Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = 3
              ..color = Colors.lightBlueAccent);
      }
      final tp = TextPainter(
        text: TextSpan(
          text: t.sender != null ? 'ID ${t.sender}' : '#${t.id}',
          style: TextStyle(color: paint.color, fontSize: 11, fontWeight: FontWeight.w600),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, c + Offset(-tp.width / 2, r + 4));
    }
  }

  @override
  bool shouldRepaint(_TrackPainter old) => true;
}

class _TrackChip extends StatelessWidget {
  const _TrackChip({required this.track, required this.focused, required this.onTap});
  final TrackInfo track;
  final bool focused;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = track;
    return Padding(
      padding: const EdgeInsets.only(right: 8, top: 6, bottom: 6),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            color: focused ? cs.primary.withValues(alpha: 0.2) : const Color(0xFF16181C),
            border: Border.all(color: focused ? cs.primary : Colors.transparent),
          ),
          child: Row(children: [
            Container(
                width: 10,
                height: 10,
                decoration: BoxDecoration(shape: BoxShape.circle, color: t.on ? cs.primary : Colors.white24)),
            const SizedBox(width: 8),
            Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(t.sender != null ? 'ID ${t.sender}' : 'Light #${t.id}', style: const TextStyle(fontWeight: FontWeight.w600)),
              Text(
                t.receiving
                    ? 'receiving ${(t.progress * 100).round()}%'
                    : t.chipRate > 0
                        ? '${t.chipRate.toStringAsFixed(1)} Hz ${t.modulation == modPpm4 ? 'PPM' : 'MAN'} · ${t.framesOk} ok'
                        : 'contrast ${t.contrast.round()}',
                style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
              ),
            ]),
          ]),
        ),
      ),
    );
  }
}

class _CameraControls extends StatelessWidget {
  const _CameraControls({required this.state});
  final AppState state;

  static const _exposures = [125000, 250000, 500000, 1000000, 2000000, 4000000, 8000000, 16000000, 33000000];

  @override
  Widget build(BuildContext context) {
    final s = state;
    final cams = s.device?.cameras ?? const <CameraInfo>[];
    final cam = cams.where((c) => c.id == s.camera?.cameraId).firstOrNull;
    final zoomMax = max(1.0, cam?.zoomMax ?? 10);
    final isoR = cam?.isoRange ?? const [100, 3200];
    final expIdx = _exposures.indexWhere((e) => e >= s.exposureNs).clamp(0, _exposures.length - 1);
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        child: Column(children: [
          if (cams.isNotEmpty)
            Row(children: [
              const Text('Lens'),
              const SizedBox(width: 12),
              Expanded(
                child: DropdownButton<String>(
                  isExpanded: true,
                  value: s.camera?.cameraId,
                  items: [for (final c in cams) DropdownMenuItem(value: c.id, child: Text(c.label, overflow: TextOverflow.ellipsis))],
                  onChanged: (id) async {
                    s.update((s) => s.cameraId = id);
                    await s.startCamera();
                  },
                ),
              ),
            ]),
          _slider('Zoom', '${s.zoom.toStringAsFixed(1)}×', s.zoom.clamp(1, zoomMax), 1, zoomMax,
              (v) => s.updateCamera(zoomValue: v)),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: const Text('Manual exposure (recommended at night)'),
            value: s.manualExposure,
            onChanged: (v) => s.updateCamera(manual: v),
          ),
          if (s.manualExposure) ...[
            _slider('Shutter', '1/${(1e9 / _exposures[expIdx]).round()}', expIdx.toDouble(), 0, _exposures.length - 1.0,
                (v) => s.updateCamera(exposure: _exposures[v.round()]),
                divisions: _exposures.length - 1),
            _slider('ISO', '${s.iso}', s.iso.toDouble().clamp(isoR[0].toDouble(), isoR[1].toDouble()), isoR[0].toDouble(),
                isoR[1].toDouble(), (v) => s.updateCamera(isoValue: v.round())),
          ],
        ]),
      ),
    );
  }

  Widget _slider(String label, String value, double v, double lo, double hi, ValueChanged<double> onChanged, {int? divisions}) {
    return Row(children: [
      SizedBox(width: 64, child: Text(label)),
      Expanded(child: Slider(value: v.clamp(lo, hi), min: lo, max: hi, divisions: divisions, onChanged: onChanged)),
      SizedBox(width: 64, child: Text(value, textAlign: TextAlign.right)),
    ]);
  }
}
