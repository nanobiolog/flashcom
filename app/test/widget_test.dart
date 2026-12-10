import 'package:flashcom/state/app_state.dart';
import 'package:flashcom/ui/widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('calibration recommends the fastest consistently passing rate with margin', () {
    final r = CalibResult([
      CalibPoint(5, 3)..received = 3,
      CalibPoint(10, 3)..received = 3,
      CalibPoint(15, 3)..received = 3,
      CalibPoint(20, 3)..received = 2,
      CalibPoint(30, 3)..received = 0,
      CalibPoint(40, 3)..received = 3, // isolated pass above a failure is ignored
    ]);
    // best passing chain ends at 20 Hz; 15% margin -> 17 Hz -> snaps down to 15 Hz
    expect(r.recommended, 15);
  });

  test('no rate passes', () {
    final r = CalibResult([CalibPoint(5, 3)..received = 1]);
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
