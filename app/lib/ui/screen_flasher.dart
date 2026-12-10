import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../core/hw.dart';

/// Full screen white/black flasher: transmits a run schedule with the display.
/// Limited by the display refresh (60–120 Hz), good for short range and phones
/// whose flashlight switches slowly.
class ScreenFlasher extends StatefulWidget {
  const ScreenFlasher({super.key, required this.runs, this.loop = false});
  final Int32List runs;
  final bool loop;

  @override
  State<ScreenFlasher> createState() => _ScreenFlasherState();
}

class _ScreenFlasherState extends State<ScreenFlasher> with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  late final List<int> _ends; // cumulative end time (µs) of each run
  late final int _total;
  bool _on = false;
  static const _gapUs = 1500000;

  @override
  void initState() {
    super.initState();
    var t = 0;
    _ends = [
      for (final r in widget.runs) t += r.abs(),
    ];
    _total = t;
    Hw.instance.setBrightness(1);
    Hw.instance.keepScreenOn(true);
    _ticker = createTicker(_tick)..start();
  }

  void _tick(Duration elapsed) {
    var us = elapsed.inMicroseconds;
    if (widget.loop) {
      us %= _total + _gapUs;
    } else if (us >= _total) {
      _ticker.stop();
      Navigator.of(context).maybePop();
      return;
    }
    var on = false;
    if (us < _total) {
      // binary search the run containing `us`
      var lo = 0, hi = _ends.length - 1;
      while (lo < hi) {
        final mid = (lo + hi) >> 1;
        if (_ends[mid] > us) {
          hi = mid;
        } else {
          lo = mid + 1;
        }
      }
      on = widget.runs[lo] > 0;
    }
    if (on != _on) setState(() => _on = on);
  }

  @override
  void dispose() {
    _ticker.dispose();
    Hw.instance.setBrightness(-1);
    Hw.instance.keepScreenOn(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _on ? Colors.white : Colors.black,
      body: SafeArea(
        child: Align(
          alignment: Alignment.topRight,
          child: IconButton(
            icon: Icon(Icons.close_rounded, color: _on ? Colors.black26 : Colors.white24),
            onPressed: () => Navigator.of(context).pop(),
          ),
        ),
      ),
    );
  }
}
