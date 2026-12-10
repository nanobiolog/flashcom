// Links to external FlashCom hardware (ESP32 / Arduino) over Wi-Fi (WebSocket)
// or USB OTG serial. Both speak the same line protocol:
//
//   phone -> device:  PING | PLAY <loop 0/1> <gapMs> <d1,d2,...> | STOP | RX <0/1> | PIN <tx> <rx>
//   device -> phone:  PONG <name> <version> | OK | DONE | E <d1,d2,...> | ERR <text>
//
// Durations are signed microseconds (+ on, - off), the same format as the core.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'hw.dart';

enum LinkKind { wifi, usb }

abstract class DeviceLink {
  LinkKind get kind;
  String get name;
  bool get connected;
  Stream<String> get lines;

  Future<void> send(String line);
  Future<void> close();

  Future<void> play(Int32List runs, {bool loop = false, int gapMs = 0}) =>
      send('PLAY ${loop ? 1 : 0} $gapMs ${runs.join(',')}');
  Future<void> stop() => send('STOP');
  Future<void> setReceive(bool on) => send('RX ${on ? 1 : 0}');
  Future<void> ping() => send('PING');

  /// Parsed edge batches ("E ..." lines) from the device's photodiode receiver.
  Stream<List<int>> get edges => lines.where((l) => l.startsWith('E ')).map((l) =>
      l.substring(2).split(',').where((s) => s.isNotEmpty).map(int.parse).toList());
}

class WifiLink extends DeviceLink {
  WifiLink._(this._ws, this.name) {
    _ws.listen((d) {
      final s = d is String ? d : String.fromCharCodes(d as List<int>);
      for (final l in s.split('\n')) {
        if (l.trim().isNotEmpty) _lines.add(l.trim());
      }
    }, onDone: () {
      _connected = false;
      _lines.close();
    }, onError: (_) {
      _connected = false;
    });
  }

  static Future<WifiLink> connect(String host, {int port = 81}) async {
    final ws = await WebSocket.connect('ws://$host:$port/').timeout(const Duration(seconds: 5));
    return WifiLink._(ws, host);
  }

  final WebSocket _ws;
  final _lines = StreamController<String>.broadcast();
  bool _connected = true;

  @override
  final String name;
  @override
  LinkKind get kind => LinkKind.wifi;
  @override
  bool get connected => _connected;
  @override
  Stream<String> get lines => _lines.stream;
  @override
  Future<void> send(String line) async => _ws.add('$line\n');
  @override
  Future<void> close() async {
    _connected = false;
    await _ws.close();
  }
}

class UsbLink extends DeviceLink {
  UsbLink._(this.name) {
    _sub = Hw.instance.events.where((e) => e['type'] == 'usb').listen((e) {
      if (e['line'] != null) _lines.add(e['line'] as String);
      if (e['error'] != null) _connected = false;
    });
  }

  /// Returns null and shows the Android permission dialog if needed (call again after granting).
  static Future<UsbLink?> open(int index, String name, {int baud = 921600}) async {
    final r = await Hw.instance.usbOpen(index, baud: baud);
    if (r == 'permission') return null;
    if (r != 'ok') throw Exception(r);
    return UsbLink._(name);
  }

  late final StreamSubscription _sub;
  final _lines = StreamController<String>.broadcast();
  bool _connected = true;

  @override
  final String name;
  @override
  LinkKind get kind => LinkKind.usb;
  @override
  bool get connected => _connected;
  @override
  Stream<String> get lines => _lines.stream;
  @override
  Future<void> send(String line) => Hw.instance.usbWrite('$line\n');
  @override
  Future<void> close() async {
    _connected = false;
    await _sub.cancel();
    await Hw.instance.usbClose();
  }
}
