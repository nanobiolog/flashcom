// Hand-written dart:ffi bindings for core/include/flashcom.h.
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

const int modManchester = 0;
const int modPpm4 = 1;
const int modMorse = 2;

const int flagEnc = 0x01;
const int flagFountain = 0x02;
const int flagCalib = 0x04;
const int flagAck = 0x08;

const int statusPlain = 0;
const int statusDecrypted = 1;
const int statusNoKey = 2;
const int statusAuthFail = 3;

const int rxModeTrack = 0;
const int rxModeWholeFrame = 1;

const int maxBody = 200;
const int cryptoOverhead = 10;

/// Reed–Solomon parity levels carried in the frame header.
const List<int> fecLevels = [12, 25, 50, 100];

/// Chip rates the receiver bank listens on. Transmit rates should be one of these.
const List<double> standardRates = [4, 5, 6, 8, 10, 12, 15, 20, 25, 30, 40, 50, 60];

final class FcTxParams extends Struct {
  @Uint8()
  external int modulation;
  @Uint8()
  external int senderId;
  @Uint8()
  external int seq;
  @Uint8()
  external int fecPercent;
  @Uint8()
  external int flags;
  @Array(3)
  external Array<Uint8> reserved;
  @Float()
  external double chipRate;
}

final class FcRxConfig extends Struct {
  @Int32()
  external int mode;
  @Int32()
  external int maxTracks;
  @Int32()
  external int minLevel;
  @Int32()
  external int minContrast;
  @Int32()
  external int maxBlobArea;
  @Int32()
  external int trackRadius;
  @Int32()
  external int sampleRadius;
  @Int32()
  external int lostMs;
  @Int32()
  external int roiPercent;
}

final class FcTrackInfo extends Struct {
  @Int32()
  external int id;
  @Float()
  external double x;
  @Float()
  external double y;
  @Float()
  external double level;
  @Float()
  external double contrast;
  @Int32()
  external int on;
  @Int32()
  external int framesOk;
  @Int32()
  external int syncs;
  @Float()
  external double chipRate;
  @Int32()
  external int modulation;
  @Int32()
  external int receiving;
  @Float()
  external double progress;
  @Uint8()
  external int sender;
  @Uint8()
  external int hasSender;
  @Array(2)
  external Array<Uint8> reserved;
  @Int64()
  external int lastOnNs;
  @Array(64)
  external Array<Uint8> morse;
}

final class FcMessage extends Struct {
  @Int32()
  external int trackId;
  @Uint8()
  external int sender;
  @Uint8()
  external int seq;
  @Uint8()
  external int flags;
  @Uint8()
  external int channel;
  @Uint8()
  external int modulation;
  @Uint8()
  external int status;
  @Uint16()
  external int corrected;
  @Float()
  external double chipRate;
  @Int32()
  external int frames;
  @Int32()
  external int len;
  @Int64()
  external int tsNs;
  @Array(4096)
  external Array<Uint8> data;
}

final class FcRx extends Opaque {}

class TrackInfo {
  TrackInfo.from(FcTrackInfo t)
      : id = t.id,
        x = t.x,
        y = t.y,
        level = t.level,
        contrast = t.contrast,
        on = t.on != 0,
        framesOk = t.framesOk,
        syncs = t.syncs,
        chipRate = t.chipRate,
        modulation = t.modulation,
        receiving = t.receiving != 0,
        progress = t.progress,
        sender = t.hasSender != 0 ? t.sender : null,
        morse = _cString(t.morse, 64);

  final int id;
  final double x, y, level, contrast, chipRate, progress;
  final bool on, receiving;
  final int framesOk, syncs, modulation;
  final int? sender;
  final String morse;
}

class RxMessage {
  RxMessage.from(FcMessage m)
      : trackId = m.trackId,
        sender = m.sender,
        seq = m.seq,
        flags = m.flags,
        channel = m.channel,
        modulation = m.modulation,
        status = m.status,
        corrected = m.corrected,
        chipRate = m.chipRate,
        frames = m.frames,
        data = Uint8List.fromList(List<int>.generate(m.len, (i) => m.data[i]));

  final int trackId, sender, seq, flags, channel, modulation, status, corrected, frames;
  final double chipRate;
  final Uint8List data;

  bool get isCalib => flags & flagCalib != 0;
}

String _cString(Array<Uint8> a, int max) {
  final b = <int>[];
  for (var i = 0; i < max; i++) {
    final c = a[i];
    if (c == 0) break;
    b.add(c);
  }
  return String.fromCharCodes(b);
}

DynamicLibrary _open() {
  if (Platform.isAndroid || Platform.isLinux) return DynamicLibrary.open('libflashcom.so');
  if (Platform.isMacOS || Platform.isIOS) return DynamicLibrary.process();
  return DynamicLibrary.open('flashcom.dll');
}

typedef _BuildMessageC = Int32 Function(Pointer<FcTxParams>, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>, Int32,
    Pointer<Int32>, Int32);
typedef _BuildMessage = int Function(
    Pointer<FcTxParams>, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>, int, Pointer<Int32>, int);
typedef _BuildFountainC = Int32 Function(Pointer<FcTxParams>, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>, Int32,
    Int32, Int32, Pointer<Int32>, Int32);
typedef _BuildFountain = int Function(
    Pointer<FcTxParams>, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>, int, int, int, Pointer<Int32>, int);

/// Thin wrapper over the native core. Create once.
class FlashCore {
  FlashCore._(DynamicLibrary lib)
      : _version = lib.lookupFunction<Int32 Function(), int Function()>('fc_version'),
        _buildMessage = lib.lookupFunction<_BuildMessageC, _BuildMessage>('fc_build_message'),
        _buildFountain = lib.lookupFunction<_BuildFountainC, _BuildFountain>('fc_build_fountain'),
        _buildMorse = lib.lookupFunction<Int32 Function(Pointer<Utf8>, Float, Pointer<Int32>, Int32),
            int Function(Pointer<Utf8>, double, Pointer<Int32>, int)>('fc_build_morse'),
        _buildCalib = lib.lookupFunction<
            Int32 Function(Pointer<Float>, Int32, Int32, Uint8, Uint8, Int32, Pointer<Int32>, Int32),
            int Function(Pointer<Float>, int, int, int, int, int, Pointer<Int32>, int)>('fc_build_calib'),
        _capacity = lib.lookupFunction<Int32 Function(Int32), int Function(int)>('fc_runs_capacity'),
        _channelTag = lib.lookupFunction<Uint8 Function(Pointer<Uint8>), int Function(Pointer<Uint8>)>('fc_channel_tag'),
        rxDefaultConfig =
            lib.lookupFunction<Void Function(Pointer<FcRxConfig>), void Function(Pointer<FcRxConfig>)>(
                'fc_rx_default_config'),
        rxCreate = lib.lookupFunction<Pointer<FcRx> Function(Pointer<FcRxConfig>),
            Pointer<FcRx> Function(Pointer<FcRxConfig>)>('fc_rx_create'),
        rxDestroy = lib.lookupFunction<Void Function(Pointer<FcRx>), void Function(Pointer<FcRx>)>('fc_rx_destroy'),
        rxReset = lib.lookupFunction<Void Function(Pointer<FcRx>), void Function(Pointer<FcRx>)>('fc_rx_reset'),
        rxSetKey = lib.lookupFunction<Void Function(Pointer<FcRx>, Pointer<Uint8>),
            void Function(Pointer<FcRx>, Pointer<Uint8>)>('fc_rx_set_key'),
        rxSetRates = lib.lookupFunction<Void Function(Pointer<FcRx>, Pointer<Float>, Int32),
            void Function(Pointer<FcRx>, Pointer<Float>, int)>('fc_rx_set_rates'),
        rxSetExtRates = lib.lookupFunction<Void Function(Pointer<FcRx>, Pointer<Float>, Int32),
            void Function(Pointer<FcRx>, Pointer<Float>, int)>('fc_rx_set_ext_rates'),
        rxPushRuns = lib.lookupFunction<Int32 Function(Pointer<FcRx>, Int32, Pointer<Int32>, Int32, Int64),
            int Function(Pointer<FcRx>, int, Pointer<Int32>, int, int)>('fc_rx_push_runs'),
        rxGetTracks = lib.lookupFunction<Int32 Function(Pointer<FcRx>, Pointer<FcTrackInfo>, Int32),
            int Function(Pointer<FcRx>, Pointer<FcTrackInfo>, int)>('fc_rx_get_tracks'),
        rxPoll = lib.lookupFunction<Int32 Function(Pointer<FcRx>, Pointer<FcMessage>),
            int Function(Pointer<FcRx>, Pointer<FcMessage>)>('fc_rx_poll_message'),
        rxFocus = lib.lookupFunction<Void Function(Pointer<FcRx>, Int32), void Function(Pointer<FcRx>, int)>(
            'fc_rx_focus'),
        rxFps = lib.lookupFunction<Float Function(Pointer<FcRx>), double Function(Pointer<FcRx>)>('fc_rx_fps');

  static FlashCore? _instance;
  static FlashCore get instance => _instance ??= FlashCore._(_open());

  /// Returns null when the native library is not available (e.g. widget tests on desktop).
  static FlashCore? tryInstance() {
    try {
      return instance;
    } catch (_) {
      return null;
    }
  }

  final int Function() _version;
  final _BuildMessage _buildMessage;
  final _BuildFountain _buildFountain;
  final int Function(Pointer<Utf8>, double, Pointer<Int32>, int) _buildMorse;
  final int Function(Pointer<Float>, int, int, int, int, int, Pointer<Int32>, int) _buildCalib;
  final int Function(int) _capacity;
  final int Function(Pointer<Uint8>) _channelTag;
  final void Function(Pointer<FcRxConfig>) rxDefaultConfig;
  final Pointer<FcRx> Function(Pointer<FcRxConfig>) rxCreate;
  final void Function(Pointer<FcRx>) rxDestroy;
  final void Function(Pointer<FcRx>) rxReset;
  final void Function(Pointer<FcRx>, Pointer<Uint8>) rxSetKey;
  final void Function(Pointer<FcRx>, Pointer<Float>, int) rxSetRates;
  final void Function(Pointer<FcRx>, Pointer<Float>, int) rxSetExtRates;
  final int Function(Pointer<FcRx>, int, Pointer<Int32>, int, int) rxPushRuns;
  final int Function(Pointer<FcRx>, Pointer<FcTrackInfo>, int) rxGetTracks;
  final int Function(Pointer<FcRx>, Pointer<FcMessage>) rxPoll;
  final void Function(Pointer<FcRx>, int) rxFocus;
  final double Function(Pointer<FcRx>) rxFps;

  int get version => _version();

  static final _rng = Random.secure();

  Int32List _finish(Pointer<Int32> out, int n) {
    if (n < 0) {
      throw FlashError(n == -3 ? 'Message too long for one frame' : 'Encoder error $n');
    }
    return Int32List.fromList(out.asTypedList(n));
  }

  /// One frame (or Morse). Throws [FlashError] when too long.
  Int32List buildMessage({
    required Uint8List msg,
    required int modulation,
    required double chipRate,
    required int senderId,
    required int seq,
    int fecPercent = 30,
    int flags = 0,
    Uint8List? key,
  }) {
    return using((a) {
      final p = a<FcTxParams>();
      p.ref
        ..modulation = modulation
        ..senderId = senderId
        ..seq = seq
        ..fecPercent = fecPercent
        ..flags = flags
        ..chipRate = chipRate;
      final cap = _capacity(msg.length) * 2 + 64;
      final out = a<Int32>(cap);
      final m = a<Uint8>(max(1, msg.length));
      m.asTypedList(msg.length).setAll(0, msg);
      final rnd = a<Uint8>(8);
      for (var i = 0; i < 8; i++) {
        rnd[i] = _rng.nextInt(256);
      }
      Pointer<Uint8> k = nullptr;
      if (key != null) {
        k = a<Uint8>(32);
        k.asTypedList(32).setAll(0, key);
      }
      return _finish(out, _buildMessage(p, k, rnd, m, msg.length, out, cap));
    });
  }

  /// Erasure-coded broadcast of a long message: any K of the generated frames rebuild it.
  Int32List buildFountain({
    required Uint8List msg,
    required int modulation,
    required double chipRate,
    required int senderId,
    required int seq,
    int fecPercent = 25,
    int packetSize = 24,
    double redundancy = 1.5,
    Uint8List? key,
  }) {
    final total = msg.length + 2 + (key != null ? cryptoOverhead : 0);
    final k = (total + packetSize - 1) ~/ packetSize;
    final n = min(255, max(k + 1, (k * redundancy).ceil()));
    return using((a) {
      final p = a<FcTxParams>();
      p.ref
        ..modulation = modulation
        ..senderId = senderId
        ..seq = seq
        ..fecPercent = fecPercent
        ..flags = 0
        ..chipRate = chipRate;
      final cap = n * (_capacity(packetSize + 2) + 64);
      final out = a<Int32>(cap);
      final m = a<Uint8>(max(1, msg.length));
      m.asTypedList(msg.length).setAll(0, msg);
      final rnd = a<Uint8>(8);
      for (var i = 0; i < 8; i++) {
        rnd[i] = _rng.nextInt(256);
      }
      Pointer<Uint8> kp = nullptr;
      if (key != null) {
        kp = a<Uint8>(32);
        kp.asTypedList(32).setAll(0, key);
      }
      return _finish(out, _buildFountain(p, kp, rnd, m, msg.length, packetSize, n, out, cap));
    });
  }

  Int32List buildMorse(String text, double chipRate) => using((a) {
        final cap = text.length * 24 + 64;
        final out = a<Int32>(cap);
        return _finish(out, _buildMorse(text.toNativeUtf8(allocator: a), chipRate, out, cap));
      });

  Int32List buildCalib(List<double> rates, {int repeats = 3, int modulation = modManchester, int senderId = 0, int cooldownMs = 400}) =>
      using((a) {
        final r = a<Float>(rates.length);
        for (var i = 0; i < rates.length; i++) {
          r[i] = rates[i];
        }
        final cap = rates.length * repeats * (_capacity(16) + 64) + 64;
        final out = a<Int32>(cap);
        return _finish(out, _buildCalib(r, rates.length, repeats, modulation, senderId, cooldownMs, out, cap));
      });

  int channelTag(Uint8List key) => using((a) {
        final k = a<Uint8>(32);
        k.asTypedList(32).setAll(0, key);
        return _channelTag(k);
      });

  /// Argon2id key derivation on a background isolate (takes ~0.3-1 s on phones).
  static Future<Uint8List> deriveKey(String passphrase) => Isolate.run(() {
        final lib = _open();
        final derive = lib.lookupFunction<Int32 Function(Pointer<Utf8>, Pointer<Uint8>),
            int Function(Pointer<Utf8>, Pointer<Uint8>)>('fc_derive_key');
        return using((a) {
          final out = a<Uint8>(32);
          derive(passphrase.toNativeUtf8(allocator: a), out);
          return Uint8List.fromList(out.asTypedList(32));
        });
      });

  /// Light-time of a schedule.
  static Duration duration(Int32List runs) {
    var us = 0;
    for (final r in runs) {
      us += r.abs();
    }
    return Duration(microseconds: us);
  }
}

class FlashError implements Exception {
  FlashError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// A receiver instance (lives for the app lifetime; the camera thread holds its address).
class Rx {
  Rx(this.core, {int mode = rxModeTrack, int maxTracks = 8, int minContrast = 10, int maxBlobArea = 0, int roiPercent = 30}) {
    using((a) {
      final c = a<FcRxConfig>();
      core.rxDefaultConfig(c);
      c.ref
        ..mode = mode
        ..maxTracks = maxTracks
        ..minContrast = minContrast
        ..maxBlobArea = maxBlobArea
        ..roiPercent = roiPercent;
      _ptr = core.rxCreate(c);
    });
  }

  final FlashCore core;
  late final Pointer<FcRx> _ptr;
  final Pointer<FcTrackInfo> _tracks = calloc<FcTrackInfo>(16);
  final Pointer<FcMessage> _msg = calloc<FcMessage>();

  int get address => _ptr.address;

  void reset() => core.rxReset(_ptr);
  void focus(int trackId) => core.rxFocus(_ptr, trackId);
  double get fps => core.rxFps(_ptr);

  void setKey(Uint8List? key) {
    if (key == null) {
      core.rxSetKey(_ptr, nullptr);
      return;
    }
    using((a) {
      final k = a<Uint8>(32);
      k.asTypedList(32).setAll(0, key);
      core.rxSetKey(_ptr, k);
    });
  }

  void setExtRates(List<double> rates) => using((a) {
        final r = a<Float>(rates.length);
        for (var i = 0; i < rates.length; i++) {
          r[i] = rates[i];
        }
        core.rxSetExtRates(_ptr, r, rates.length);
      });

  void pushRuns(int channel, List<int> runs) => using((a) {
        final p = a<Int32>(max(1, runs.length));
        p.asTypedList(runs.length).setAll(0, runs);
        core.rxPushRuns(_ptr, channel, p, runs.length, DateTime.now().microsecondsSinceEpoch * 1000);
      });

  List<TrackInfo> tracks() {
    final n = core.rxGetTracks(_ptr, _tracks, 16);
    return [for (var i = 0; i < n; i++) TrackInfo.from((_tracks + i).ref)];
  }

  List<RxMessage> poll() {
    final out = <RxMessage>[];
    while (core.rxPoll(_ptr, _msg) == 1) {
      out.add(RxMessage.from(_msg.ref));
    }
    return out;
  }
}
