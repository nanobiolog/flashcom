import 'dart:math';

import 'package:flutter/material.dart';

import '../core/ffi.dart';
import '../state/app_state.dart';

String formatDuration(Duration d) {
  if (d.inSeconds < 60) return '${(d.inMilliseconds / 1000).toStringAsFixed(1)} s';
  final m = d.inMinutes;
  final s = d.inSeconds % 60;
  return '${m}m ${s.toString().padLeft(2, '0')}s';
}

class InfoPill extends StatelessWidget {
  const InfoPill({super.key, required this.icon, required this.text});
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(color: cs.surfaceContainerHighest.withValues(alpha: 0.6), borderRadius: BorderRadius.circular(10)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 14, color: cs.onSurfaceVariant),
        const SizedBox(width: 6),
        Text(text, style: const TextStyle(fontSize: 12.5)),
      ]),
    );
  }
}

class TransmitButton extends StatelessWidget {
  const TransmitButton({super.key, required this.active, required this.progress, required this.label, required this.onTap});
  final bool active;
  final double progress;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return GestureDetector(
      onTap: onTap,
      child: SizedBox(
        width: 168,
        height: 168,
        child: CustomPaint(
          painter: _RingPainter(progress: active ? progress : 0, color: cs.primary, track: cs.primary.withValues(alpha: 0.12)),
          child: Center(
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 250),
              width: 132,
              height: 132,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: active ? cs.primary : cs.primary.withValues(alpha: 0.14),
                boxShadow: active ? [BoxShadow(color: cs.primary.withValues(alpha: 0.45), blurRadius: 36, spreadRadius: 4)] : null,
              ),
              child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                Icon(active ? Icons.stop_rounded : Icons.flash_on_rounded, size: 40, color: active ? cs.onPrimary : cs.primary),
                const SizedBox(height: 4),
                Text(label, style: TextStyle(fontWeight: FontWeight.w600, color: active ? cs.onPrimary : cs.primary)),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  _RingPainter({required this.progress, required this.color, required this.track});
  final double progress;
  final Color color, track;

  @override
  void paint(Canvas canvas, Size size) {
    final r = Rect.fromLTWH(4, 4, size.width - 8, size.height - 8);
    final p = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 6
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(r, 0, 2 * pi, false, p..color = track);
    if (progress > 0) canvas.drawArc(r, -pi / 2, 2 * pi * progress, false, p..color = color);
  }

  @override
  bool shouldRepaint(_RingPainter old) => old.progress != progress || old.color != color;
}

class ChatBubble extends StatelessWidget {
  const ChatBubble({super.key, required this.entry});
  final ChatEntry entry;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final e = entry;
    final t = TimeOfDay.fromDateTime(e.time).format(context);
    final meta = <String>[
      e.outgoing ? 'you · ID ${e.sender}' : (e.sender < 0 ? 'light #${e.trackId}' : 'ID ${e.sender}'),
      t,
      if (e.modulation == modMorse) 'Morse' else if (e.chipRate > 0) '${e.chipRate.toStringAsFixed(1)} Hz ${modName(e.modulation)}',
      if (e.corrected > 0) 'fixed ${e.corrected}',
      if (e.fountain) '${e.frames} pkts',
    ];
    return Align(
      alignment: e.outgoing ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 4),
        constraints: const BoxConstraints(maxWidth: 320),
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
        decoration: BoxDecoration(
          color: e.outgoing ? cs.primary.withValues(alpha: 0.16) : const Color(0xFF1C1F24),
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(18),
            topRight: const Radius.circular(18),
            bottomLeft: Radius.circular(e.outgoing ? 18 : 4),
            bottomRight: Radius.circular(e.outgoing ? 4 : 18),
          ),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(mainAxisSize: MainAxisSize.min, children: [
            if (e.status == statusDecrypted) Icon(Icons.lock_rounded, size: 14, color: cs.primary),
            if (e.status == statusDecrypted) const SizedBox(width: 6),
            Flexible(child: SelectableText(e.text, style: const TextStyle(fontSize: 15.5))),
          ]),
          const SizedBox(height: 4),
          Text(meta.join(' · '), style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
        ]),
      ),
    );
  }
}

class SectionTitle extends StatelessWidget {
  const SectionTitle(this.text, {super.key});
  final String text;
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 20, 4, 8),
        child: Text(text.toUpperCase(),
            style: TextStyle(fontSize: 12, letterSpacing: 1.2, color: Theme.of(context).colorScheme.onSurfaceVariant)),
      );
}
