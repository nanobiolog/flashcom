import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/ffi.dart';
import '../core/hw.dart';
import '../core/links.dart';

enum LightSource { torch, screen, device }

class ChatEntry {
  ChatEntry({
    required this.outgoing,
    required this.text,
    required this.sender,
    required this.time,
    this.status = statusPlain,
    this.chipRate = 0,
    this.modulation = modManchester,
    this.corrected = 0,
    this.frames = 1,
    this.fountain = false,
    this.via = '',
  });

  final bool outgoing;
  final String text;
  final int sender;
  final DateTime time;
  final int status;
  final double chipRate;
  final int modulation;
  final int corrected;
  final int frames;
  final bool fountain;
  final String via;

  bool get encrypted => status == statusDecrypted || status == statusNoKey || status == statusAuthFail;
}

class CalibPoint {
  CalibPoint(this.rate, this.expected);
  final double rate;
  final int expected;
  int received = 0;
  int corrected = 0;
  double get ratio => expected == 0 ? 0 : min(1, received / expected);
}

class CalibResult {
  CalibResult(this.points);
  final List<CalibPoint> points;

  /// Highest rate where it and every slower rate decoded >= 2/3 of frames, minus a 15% margin.
  double? get recommended {
    double? best;
    for (final p in points) {
      if (p.ratio >= 0.66) {
        best = p.rate;
      } else {
        break;
      }
    }
    if (best == null) return null;
    final target = best * 0.85;
    final passed = points.where((p) => p.rate <= best!).map((p) => p.rate).toList();
    return passed.lastWhere((r) => r <= target, orElse: () => passed.first);
  }
}

/// Modulation names for the UI.
String modName(int m) => switch (m) { modPpm4 => 'PPM-4', modMorse => 'Morse', _ => 'Manchester' };

class AppState extends ChangeNotifier with WidgetsBindingObserver {
  AppState();

  static const _calibRepeats = 3;

  late SharedPreferences _prefs;
  FlashCore? core;
  Rx? rx; // tracking receiver (camera + external channels)
  Rx? rxWhole; // whole-frame receiver for the optical self test
  DeviceInfo? device;
  String? initError;
  bool ready = false;

  // ---- settings ----
  int senderId = 1;
  int modulation = modManchester;
  double chipRate = 10;
  int fecPercent = 30;
  bool encrypt = false;
  bool repeat = true;
  int torchStrength = 0; // 0 = default torch, >1 = Android 13 strength level
  bool nightMode = false;
  bool stealthScreen = false; // black screen while transmitting
  LightSource source = LightSource.torch;
  String? cameraId;
  bool manualExposure = true;
  int exposureNs = 2000000;
  int iso = 800;
  double zoom = 1;
  Uint8List? key;
  int? channelTag;
  int _seq = 0;
  Map<String, dynamic> calibProfiles = {};

  // ---- runtime ----
  final List<ChatEntry> chat = [];
  final _calibCtrl = StreamController<RxMessage>.broadcast();
  Stream<RxMessage> get calibMessages => _calibCtrl.stream;
  final _screenTxCtrl = StreamController<Int32List>.broadcast();
  /// Emits schedules to be played on the screen (UI pushes the flasher route).
  Stream<Int32List> get screenTx => _screenTxCtrl.stream;

  bool transmitting = false;
  DateTime? txStart;
  Duration txDuration = Duration.zero;
  int txRounds = 0;
  String? txError;

  CameraSession? camera;
  bool cameraBusy = false;
  String? cameraError;
  List<TrackInfo> tracks = const [];
  int focusTrack = -1;
  Timer? _poll;
  int cameraFrames = 0;
  int unread = 0;
  bool receiveVisible = false;

  DeviceLink? link;
  bool linkReceive = false;
  String? linkStatus;
  StreamSubscription? _linkSub;
  StreamSubscription? _hwSub;

  Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
    _load();
    core = FlashCore.tryInstance();
    if (core == null) {
      initError = 'Native core not available on this platform';
    } else {
      rx = Rx(core!);
      rxWhole = Rx(core!, mode: rxModeWholeFrame, minContrast: 4);
      if (key != null) {
        rx!.setKey(key);
        rxWhole!.setKey(key);
      }
      try {
        device = await Hw.instance.deviceInfo();
      } catch (e) {
        initError = 'Hardware plugin unavailable: $e';
      }
      _hwSub = Hw.instance.events.listen(_onHwEvent, onError: (_) {});
      _poll = Timer.periodic(const Duration(milliseconds: 100), (_) => _tick());
    }
    WidgetsBinding.instance.addObserver(this);
    ready = true;
    notifyListeners();
  }

  // ---------------- persistence ----------------
  void _load() {
    final p = _prefs;
    senderId = p.getInt('senderId') ?? (Random.secure().nextInt(254) + 1);
    if (!p.containsKey('senderId')) p.setInt('senderId', senderId);
    modulation = p.getInt('modulation') ?? modManchester;
    chipRate = p.getDouble('chipRate') ?? 10;
    fecPercent = p.getInt('fecPercent') ?? 30;
    encrypt = p.getBool('encrypt') ?? false;
    repeat = p.getBool('repeat') ?? true;
    torchStrength = p.getInt('torchStrength') ?? 0;
    nightMode = p.getBool('nightMode') ?? false;
    stealthScreen = p.getBool('stealthScreen') ?? false;
    source = LightSource.values[p.getInt('source') ?? 0];
    cameraId = p.getString('cameraId');
    manualExposure = p.getBool('manualExposure') ?? true;
    exposureNs = p.getInt('exposureNs') ?? 2000000;
    iso = p.getInt('iso') ?? 800;
    zoom = p.getDouble('zoom') ?? 1;
    _seq = p.getInt('seq') ?? Random().nextInt(256);
    final k = p.getString('key');
    if (k != null) {
      key = base64.decode(k);
      channelTag = p.getInt('channelTag');
    }
    calibProfiles = jsonDecode(p.getString('calib') ?? '{}') as Map<String, dynamic>;
  }

  void update(void Function(AppState s) f) {
    f(this);
    final p = _prefs;
    p.setInt('senderId', senderId);
    p.setInt('modulation', modulation);
    p.setDouble('chipRate', chipRate);
    p.setInt('fecPercent', fecPercent);
    p.setBool('encrypt', encrypt);
    p.setBool('repeat', repeat);
    p.setInt('torchStrength', torchStrength);
    p.setBool('nightMode', nightMode);
    p.setBool('stealthScreen', stealthScreen);
    p.setInt('source', source.index);
    if (cameraId != null) p.setString('cameraId', cameraId!);
    p.setBool('manualExposure', manualExposure);
    p.setInt('exposureNs', exposureNs);
    p.setInt('iso', iso);
    p.setDouble('zoom', zoom);
    notifyListeners();
  }

  Future<void> setPassphrase(String? pass) async {
    if (pass == null || pass.isEmpty) {
      key = null;
      channelTag = null;
      encrypt = false;
      await _prefs.remove('key');
      await _prefs.remove('channelTag');
    } else {
      key = await FlashCore.deriveKey(pass);
      channelTag = core?.channelTag(key!);
      encrypt = true;
      await _prefs.setString('key', base64.encode(key!));
      if (channelTag != null) await _prefs.setInt('channelTag', channelTag!);
    }
    rx?.setKey(key);
    rxWhole?.setKey(key);
    update((_) {});
  }

  /// Key shared by QR code (base64 of the raw 32 byte key).
  Future<void> setRawKey(Uint8List k) async {
    key = k;
    channelTag = core?.channelTag(k);
    encrypt = true;
    await _prefs.setString('key', base64.encode(k));
    if (channelTag != null) await _prefs.setInt('channelTag', channelTag!);
    rx?.setKey(key);
    rxWhole?.setKey(key);
    update((_) {});
  }

  String get deviceKey => device?.key ?? 'unknown';
  double? get calibratedRate => (calibProfiles[deviceKey] as Map?)?['rate'] as double?;

  Future<void> saveCalibration(double rate, String method) async {
    calibProfiles[deviceKey] = {'rate': rate, 'method': method, 'at': DateTime.now().toIso8601String()};
    await _prefs.setString('calib', jsonEncode(calibProfiles));
    update((s) => s.chipRate = rate);
  }

  // ---------------- transmit ----------------
  /// Estimated air time of a text with the current settings.
  Duration? estimate(String text) {
    if (core == null || text.isEmpty) return null;
    try {
      return FlashCore.duration(_build(text, dryRun: true));
    } catch (_) {
      return null;
    }
  }

  Int32List _build(String text, {bool dryRun = false}) {
    final c = core!;
    if (modulation == modMorse) return c.buildMorse(text.toUpperCase(), chipRate);
    final bytes = Uint8List.fromList(utf8.encode(text));
    final k = encrypt ? key : null;
    final seq = dryRun ? 0 : _nextSeq();
    if (bytes.length + (k != null ? cryptoOverhead : 0) <= 64) {
      return c.buildMessage(
          msg: bytes, modulation: modulation, chipRate: chipRate, senderId: senderId, seq: seq, fecPercent: fecPercent, key: k);
    }
    return c.buildFountain(
        msg: bytes, modulation: modulation, chipRate: chipRate, senderId: senderId, seq: seq, fecPercent: fecPercent, key: k);
  }

  int _nextSeq() {
    _seq = (_seq + 1) & 0xff;
    _prefs.setInt('seq', _seq);
    return _seq;
  }

  Future<void> send(String text) async {
    if (core == null || text.trim().isEmpty) return;
    txError = null;
    final Int32List runs;
    try {
      runs = _build(text);
    } on FlashError catch (e) {
      txError = e.message;
      notifyListeners();
      return;
    }
    chat.add(ChatEntry(
      outgoing: true,
      text: text,
      sender: senderId,
      time: DateTime.now(),
      status: encrypt && key != null && modulation != modMorse ? statusDecrypted : statusPlain,
      chipRate: chipRate,
      modulation: modulation,
      via: source.name,
    ));
    await play(runs, loop: repeat);
  }

  Future<void> play(Int32List runs, {bool loop = false, bool viaSession = false}) async {
    await stopTx();
    txStart = DateTime.now();
    txDuration = FlashCore.duration(runs);
    txRounds = 0;
    transmitting = true;
    notifyListeners();
    try {
      switch (source) {
        case LightSource.torch:
          await Hw.instance.torchPlay(runs, loop: loop, loopGapMs: 1500, strength: torchStrength, viaSession: viaSession);
        case LightSource.screen:
          _screenTxCtrl.add(runs);
        case LightSource.device:
          final l = link;
          if (l == null || !l.connected) throw Exception('No external device connected');
          await l.play(runs, loop: loop, gapMs: 1500);
          if (!loop) {
            Future.delayed(txDuration + const Duration(milliseconds: 300), () {
              if (transmitting && txStart != null) _txDone();
            });
          }
      }
      if (stealthScreen && source != LightSource.screen) Hw.instance.setBrightness(0.01);
    } catch (e) {
      txError = '$e';
      transmitting = false;
      notifyListeners();
    }
  }

  /// Torch through the camera session (camera must be open) — used by the self test.
  Future<void> playViaSession(Int32List runs) async {
    final prev = source;
    source = LightSource.torch;
    await play(runs, viaSession: true);
    source = prev;
  }

  Future<void> stopTx() async {
    if (!transmitting) return;
    switch (source) {
      case LightSource.torch:
        await Hw.instance.torchStop();
      case LightSource.screen:
        break; // the flasher route stops itself when popped
      case LightSource.device:
        await link?.stop();
    }
    _txDone();
  }

  void screenTxFinished() => _txDone();

  void _txDone() {
    transmitting = false;
    txStart = null;
    if (stealthScreen) Hw.instance.setBrightness(-1);
    notifyListeners();
  }

  /// Manual Morse key: light on while pressed.
  Future<void> keyDown() => Hw.instance.torchPlay(Int32List.fromList([60000000]), strength: torchStrength);
  Future<void> keyUp() => Hw.instance.torchStop();

  double get txProgress {
    if (!transmitting || txStart == null || txDuration.inMicroseconds == 0) return 0;
    final el = DateTime.now().difference(txStart!).inMicroseconds % (txDuration.inMicroseconds + 1500000);
    return min(1, el / txDuration.inMicroseconds);
  }

  void _onHwEvent(Map e) {
    switch (e['type']) {
      case 'tx':
        if (e['state'] == 'round') txRounds = e['round'] as int? ?? 0;
        if (e['state'] == 'error') txError = e['message'] as String?;
        if (e['state'] == 'done' && source != LightSource.screen) _txDone();
        notifyListeners();
      case 'camera':
        if (e['frames'] != null) cameraFrames = e['frames'] as int;
        if (e['error'] != null) cameraError = e['error'] as String?;
    }
  }

  // ---------------- receive ----------------
  Future<bool> ensureCameraPermission() async {
    final s = await Permission.camera.request();
    return s.isGranted;
  }

  Future<void> startCamera({bool wholeFrame = false}) async {
    if (core == null || cameraBusy) return;
    cameraBusy = true;
    cameraError = null;
    notifyListeners();
    try {
      if (!await ensureCameraPermission()) throw Exception('Camera permission denied');
      await Hw.instance.cameraStop();
      final r = wholeFrame ? rxWhole! : rx!;
      r.reset();
      camera = await Hw.instance.cameraStart(
        cameraId: cameraId,
        rxPtr: r.address,
        manual: manualExposure,
        exposureNs: exposureNs,
        iso: iso,
        zoom: zoom,
        focusInfinity: !wholeFrame,
      );
    } catch (e) {
      cameraError = '$e';
      camera = null;
    } finally {
      cameraBusy = false;
      notifyListeners();
    }
  }

  Future<void> stopCamera() async {
    camera = null;
    tracks = const [];
    await Hw.instance.cameraStop();
    notifyListeners();
  }

  Future<void> updateCamera({bool? manual, int? exposure, int? isoValue, double? zoomValue}) async {
    update((s) {
      if (manual != null) s.manualExposure = manual;
      if (exposure != null) s.exposureNs = exposure;
      if (isoValue != null) s.iso = isoValue;
      if (zoomValue != null) s.zoom = zoomValue;
    });
    if (camera != null) {
      await Hw.instance.cameraUpdate(manual: manual, exposureNs: exposure, iso: isoValue, zoom: zoomValue);
    }
  }

  void setFocus(int trackId) {
    focusTrack = focusTrack == trackId ? -1 : trackId;
    rx?.focus(focusTrack);
    notifyListeners();
  }

  void _tick() {
    var changed = false;
    for (final r in [rx, rxWhole]) {
      if (r == null) continue;
      for (final m in r.poll()) {
        _onMessage(m);
        changed = true;
      }
    }
    if (camera != null && rx != null) {
      tracks = rx!.tracks().where((t) => t.id < 1000).toList();
      changed = true;
    }
    if (transmitting) changed = true;
    if (changed) notifyListeners();
  }

  void _onMessage(RxMessage m) {
    if (m.isCalib) {
      _calibCtrl.add(m);
      return;
    }
    final String text;
    switch (m.status) {
      case statusNoKey:
        text = '🔒 Encrypted message (channel ${m.channel}) — set the shared passphrase to read it';
      case statusAuthFail:
        text = '⚠ Could not authenticate (wrong passphrase or tampered message)';
      default:
        text = utf8.decode(m.data, allowMalformed: true);
    }
    chat.add(ChatEntry(
      outgoing: false,
      text: text,
      sender: m.sender,
      time: DateTime.now(),
      status: m.status,
      chipRate: m.chipRate,
      modulation: m.modulation,
      corrected: m.corrected,
      frames: m.frames,
      fountain: m.flags & flagFountain != 0,
      via: m.trackId >= 1000 ? 'external' : 'camera',
    ));
    if (!receiveVisible) unread++;
  }

  void clearChat() {
    chat.clear();
    notifyListeners();
  }

  // ---------------- calibration ----------------
  List<double> calibRates({double? maxFps}) =>
      standardRates.where((r) => r >= 5 && (maxFps == null || r <= maxFps / 1.6)).toList();

  Int32List buildCalib(List<double> rates) =>
      core!.buildCalib(rates, repeats: _calibRepeats, senderId: senderId, modulation: modulation == modPpm4 ? modPpm4 : modManchester);

  /// Collects CALIB frames for [duration]; returns per-rate success (optionally only from [fromSender]).
  Future<CalibResult> collectCalib(List<double> rates, Duration duration, {int? fromSender, void Function(CalibResult)? onUpdate}) async {
    final res = CalibResult([for (final r in rates) CalibPoint(r, _calibRepeats)]);
    final sub = calibMessages.listen((m) {
      if (fromSender != null && m.sender != fromSender) return;
      if (m.data.length < 3) return;
      final rate = ((m.data[1] << 8) | m.data[2]) / 10.0;
      for (final p in res.points) {
        if ((p.rate - rate).abs() < 0.05) {
          p.received++;
          p.corrected += m.corrected;
        }
      }
      onUpdate?.call(res);
    });
    await Future.delayed(duration);
    await sub.cancel();
    return res;
  }

  /// Single phone: flash through the open camera session, watch the reflection.
  Future<CalibResult> runSelfTest({void Function(CalibResult)? onUpdate}) async {
    await startCamera(wholeFrame: true);
    if (camera == null) throw Exception(cameraError ?? 'Camera unavailable');
    final rates = calibRates(maxFps: camera!.maxFps);
    final runs = buildCalib(rates);
    await Future.delayed(const Duration(milliseconds: 800));
    final collector = collectCalib(rates, FlashCore.duration(runs) + const Duration(seconds: 2), onUpdate: onUpdate);
    await playViaSession(runs);
    final res = await collector;
    await stopTx();
    await stopCamera();
    return res;
  }

  // ---------------- external devices ----------------
  Future<void> connectWifi(String host) async {
    await disconnectLink();
    try {
      linkStatus = 'Connecting…';
      notifyListeners();
      link = await WifiLink.connect(host);
      _attachLink();
    } catch (e) {
      linkStatus = 'Failed: $e';
      link = null;
    }
    notifyListeners();
  }

  Future<String?> connectUsb(int index, String name) async {
    await disconnectLink();
    try {
      final l = await UsbLink.open(index, name);
      if (l == null) return 'Grant USB permission, then tap Connect again';
      link = l;
      _attachLink();
      notifyListeners();
      return null;
    } catch (e) {
      linkStatus = 'Failed: $e';
      notifyListeners();
      return '$e';
    }
  }

  void _attachLink() {
    final l = link!;
    linkStatus = 'Connected (${l.kind.name})';
    rx?.setExtRates(const [50, 100, 200, 500, 1000, 2000, 4000]);
    _linkSub = l.lines.listen((line) {
      if (line.startsWith('E ')) {
        try {
          final runs = line.substring(2).split(',').where((s) => s.isNotEmpty).map(int.parse).toList();
          rx?.pushRuns(0, runs);
        } catch (_) {}
      } else if (line.startsWith('PONG')) {
        linkStatus = 'Connected: ${line.substring(4).trim()}';
        notifyListeners();
      } else if (line == 'DONE' && source == LightSource.device && transmitting) {
        _txDone();
      }
    });
    l.ping();
    if (linkReceive) l.setReceive(true);
  }

  Future<void> setLinkReceive(bool on) async {
    linkReceive = on;
    await link?.setReceive(on);
    notifyListeners();
  }

  Future<void> disconnectLink() async {
    await _linkSub?.cancel();
    _linkSub = null;
    await link?.close();
    link = null;
    linkStatus = null;
    notifyListeners();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused && camera != null) {
      stopCamera();
    }
  }

  @override
  void dispose() {
    _poll?.cancel();
    _hwSub?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
}

/// Provides [AppState] to the widget tree.
class AppScope extends InheritedNotifier<AppState> {
  const AppScope({super.key, required AppState state, required super.child}) : super(notifier: state);

  static AppState of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<AppScope>()!.notifier!;
  static AppState read(BuildContext context) => context.getInheritedWidgetOfExactType<AppScope>()!.notifier!;
}
