import 'package:flashcom/state/app_state.dart';
import 'package:flashcom/ui/widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  CalibPoint pt(double rate, int received, {int corrected = 0}) =>
      CalibPoint(rate, 2)
        ..tested = true
        ..received = received
        ..corrected = corrected;

  test('calibration: fastest clean rate with a 15% margin, snapped to a standard rate', () {
    final r = CalibResult([pt(20, 0), pt(15, 2), pt(12, 2), pt(10, 2)]);
    expect(r.recommended, 12); // 15 * 0.85 = 12.75 -> 12
  });

  test('calibration: a rate that needs heavy error correction does not pass', () {
    final r = CalibResult([pt(15, 2, corrected: 12), pt(12, 2), pt(10, 2)]);
    expect(r.recommended, 10);
  });

  test('calibration: early-stopped self test (untested slow rates) still recommends', () {
    final r = CalibResult([pt(15, 0), pt(12, 2), CalibPoint(10, 2), CalibPoint(8, 2)]);
    expect(r.recommended, 10);
  });

  test('calibration: nothing passed', () {
    final r = CalibResult([pt(10, 0), pt(5, 1)]);
    expect(r.recommended, isNull);
  });

  test('duration formatting', () {
    expect(formatDuration(const Duration(milliseconds: 4200)), '4.2 s');
    expect(formatDuration(const Duration(seconds: 125)), '2m 05s');
  });

  testWidgets('transmit button renders and taps', (tester) async {
    var taps = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: TransmitButton(active: false, progress: 0, label: 'Transmit', onTap: () => taps++)),
    ));
    expect(find.text('Transmit'), findsOneWidget);
    await tester.tap(find.text('Transmit'));
    expect(taps, 1);
  });
}
