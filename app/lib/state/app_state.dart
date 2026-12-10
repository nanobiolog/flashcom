import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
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
    this.trackId = -1,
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
  final int trackId;

  bool get encrypted => status == statusDecrypted || status == statusNoKey || status == statusAuthFail;
}

class CalibPoint {
  CalibPoint(this.rate, this.expected);
  final double rate;
  final int expected;
  int received = 0;
  int corrected = 0;
  bool tested = false;

  double get ratio => expected == 0 ? 0 : min(1, received / expected);
  double get avgCorrected => received == 0 ? 0 : corrected / received;

  /// Decoded at least 3 of 4 frames, and needed little error correction (clean margin).
  bool get passed => ratio >= 0.75 && avgCorrected <= 3;
}

class CalibResult {
  CalibResult(this.points);
  final List<CalibPoint> points;

  /// Fastest passing rate with no tested failure below it, minus a 15% safety margin
  /// (snapped down to a standard rate).
  double? get recommended {
    final byRate = [...points]..sort((a, b) => a.rate.compareTo(b.rate));
    double? best;
    for (final p in byRate) {
      if (!p.tested && p.received == 0) continue;
      if (p.passed) {
        best = p.rate;
      } else if (best != null || p.tested) {
        break;
      }
    }
    if (best == null) return null;
    final target = best * 0.85;
    final candidates = standardRates.where((r) => r <= target).toList();
    return candidates.isEmpty ? best : candidates.last;
  }
}

/// Progress of a running calibration, for countdown / progress bars.
class CalibProgress {
  CalibProgress(this.result, this.total, this.title);
  final CalibResult result;
  final Duration total; // worst case
  final String title;
  final DateTime start = DateTime.now();
  double? currentRate;
  String status = '';
  bool done = false;
  String? error;

  Duration get elapsed => DateTime.now().difference(start);
  Duration get remaining {
    final r = total - elapsed;
    return r.isNegative ? Duration.zero : r;
  }

  double get fraction => done ? 1 : min(0.99, elapsed.inMilliseconds / max(1, total.inMilliseconds));
}

/// Modulation names for the UI.
String modName(int m) => switch (m) { modPpm4 => 'PPM-4', modMorse => 'Morse', _ => 'Manchester' };

class AppState extends ChangeNotifier with WidgetsBindingObserver {
  AppState();

  static const _calibRepeats = 2;
  /// Two-phone ladder: fast to slow, so the useful answer comes early.
  static const linkLadder = <double>[20, 15, 12, 10, 8, 6, 5];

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
  int fecPercent = 25;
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
      rxWhole = Rx(core!, mode: rxModeWholeFrame, minContrast: 3, roiPercent: 90);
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
    fecPercent = p.getInt('fecPercent') ?? 25;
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

  /// How much earlier to switch the torch ON to cancel its slower turn-on (from the timing test).
  int get torchLeadUs => ((calibProfiles[deviceKey] as Map?)?['onLeadUs'] as num?)?.toInt() ?? 0;

  Future<void> saveTorchTiming(Map r) async {
    final on = (r['onMs'] as num?)?.toDouble(), off = (r['offMs'] as num?)?.toDouble();
    if (on == null || off == null) return;
    final prof = Map<String, dynamic>.from((calibProfiles[deviceKey] as Map?) ?? {});
    prof['onLeadUs'] = ((on - off).clamp(0, 60) * 1000).round();
    prof['torchOnMs'] = on;
    prof['torchOffMs'] = off;
    calibProfiles[deviceKey] = prof;
    await _prefs.setString('calib', jsonEncode(calibProfiles));
    notifyListeners();
  }

  Future<void> saveCalibration(double rate, String method) async {
    final prof = Map<String, dynamic>.from((calibProfiles[deviceKey] as Map?) ?? {});
    prof.addAll({'rate': rate, 'method': method, 'at': DateTime.now().toIso8601String()});
    calibProfiles[deviceKey] = prof;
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

  Future<void> play(Int32List runs, {bool loop = false, bool viaSession = false, bool forceTorch = false}) async {
    await stopTx();
    _activeSource = forceTorch ? LightSource.torch : source;
    txStart = DateTime.now();
    txDuration = FlashCore.duration(runs);
    txRounds = 0;
    transmitting = true;
    notifyListeners();
    try {
      switch (_activeSource) {
        case LightSource.torch:
          await Hw.instance.torchPlay(runs,
              loop: loop, loopGapMs: 1500, strength: torchStrength, viaSession: viaSession, onLeadUs: torchLeadUs);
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
      if (stealthScreen && _activeSource != LightSource.screen) Hw.instance.setBrightness(0.01);
    } catch (e) {
      txError = '$e';
      transmitting = false;
      notifyListeners();
    }
  }

  LightSource _activeSource = LightSource.torch;

  Future<void> stopTx() async {
    if (!transmitting) return;
    switch (_activeSource) {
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
        if (e['state'] == 'done' && _activeSource == LightSource.torch) _txDone();
        notifyListeners();
      case 'camera':
        if (e['frames'] != null) cameraFrames = e['frames'] as int;
        if (e['error'] != null) cameraError = e['error'] as String?;
    }
  }

  // ---------------- receive ----------------
  Future<bool> ensureCameraPermission() => Hw.instance.requestCamera();

  Future<void> startCamera({bool wholeFrame = false, String? cameraOverride, bool? manualOverride, int? exposureOverride, int? isoOverride}) async {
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
        cameraId: cameraOverride ?? cameraId,
        rxPtr: r.address,
        manual: manualOverride ?? manualExposure,
        exposureNs: exposureOverride ?? exposureNs,
        iso: isoOverride ?? iso,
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
    if (transmitting || (calib != null && !calib!.done)) changed = true;
    if (changed) notifyListeners();
  }

  void _onMessage(RxMessage m) {
    if (m.isCalib) {
      _calibCtrl.add(m);
      return;
    }
    if (m.modulation == modMorse) {
      chat.add(ChatEntry(
        outgoing: false,
        text: utf8.decode(m.data, allowMalformed: true),
        sender: -1,
        time: DateTime.now(),
        chipRate: m.chipRate,
        modulation: modMorse,
        via: m.trackId >= 1000 ? 'external' : 'camera',
        trackId: m.trackId,
      ));
      if (!receiveVisible) unread++;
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
      trackId: m.trackId,
    ));
    if (!receiveVisible) unread++;
  }

  void clearChat() {
    chat.clear();
    notifyListeners();
  }

  // ---------------- calibration ----------------
  CalibProgress? calib;
  Completer<void>? _calibCancel;

  Int32List buildCalib(List<double> rates, {int repeats = _calibRepeats}) => core!.buildCalib(rates,
      repeats: repeats, senderId: senderId, modulation: modulation == modPpm4 ? modPpm4 : modManchester, cooldownMs: 600);

  Duration ladderDuration(List<double> rates) => FlashCore.duration(buildCalib(rates));

  void cancelCalibration() {
    if (_calibCancel != null && !_calibCancel!.isCompleted) _calibCancel!.complete();
  }

  Future<void> _waitOrCancel(Duration d) async {
    await Future.any([Future.delayed(d), _calibCancel!.future]);
  }

  bool get _calibCancelled => _calibCancel?.isCompleted ?? true;

  StreamSubscription<RxMessage> _countCalib(CalibResult res, {int? fromSender}) => calibMessages.listen((m) {
        if (fromSender != null && m.sender != fromSender) return;
        if (m.data.length < 2) return;
        final rate = ((m.data[0] << 8) | m.data[1]) / 10.0;
        for (final p in res.points) {
          if ((p.rate - rate).abs() < 0.05) {
            p.received = min(p.expected, p.received + 1);
            p.corrected += m.corrected;
          }
        }
        notifyListeners();
      });

  /// Receiver side of the two-phone test: listens for one full ladder cycle (or until cancelled).
  Future<CalibResult> listenForLadder() async {
    const rates = linkLadder;
    final res = CalibResult([for (final r in rates) CalibPoint(r, _calibRepeats)..tested = true]);
    final total = ladderDuration(rates) + const Duration(seconds: 4);
    calib = CalibProgress(res, total, 'Listening for the ladder');
    _calibCancel = Completer();
    notifyListeners();
    final sub = _countCalib(res);
    try {
      await startCamera();
      if (camera == null) throw Exception(cameraError ?? 'Camera unavailable');
      calib!.status = 'Aim at the sender';
      await _waitOrCancel(total);
    } catch (e) {
      calib!.error = '$e';
    } finally {
      await sub.cancel();
      await stopCamera();
      calib!.done = true;
      notifyListeners();
    }
    return res;
  }

  /// Single phone: the front camera watches the room brighten while the real torch
  /// blinks (falls back to the back camera + flash through the session). Rates are
  /// tried fast-to-slow and the test stops at the first rate that decodes cleanly.
  Future<CalibResult> runSelfTest() async {
    final cams = device?.cameras ?? const <CameraInfo>[];
    final front = cams.where((c) => c.facing == 'front').firstOrNull;
    final camInfo = front ?? cams.where((c) => c.facing == 'back').firstOrNull;
    final maxFps = camInfo?.maxFps ?? 30;
    final rates = standardRates.where((r) => r >= 5 && r <= 20 && r <= maxFps / 1.6).toList().reversed.toList();
    final res = CalibResult([for (final r in rates) CalibPoint(r, _calibRepeats)]);
    final steps = [for (final r in rates) FlashCore.duration(buildCalib([r])) + const Duration(milliseconds: 1500)];
    final total = steps.fold(Duration.zero, (a, b) => a + b) + const Duration(seconds: 2);
    calib = CalibProgress(res, total, 'Optical self-test');
    _calibCancel = Completer();
    notifyListeners();
    final sub = _countCalib(res);
    try {
      await startCamera(
        wholeFrame: true,
        cameraOverride: camInfo?.id,
        manualOverride: camInfo?.manual ?? false,
        exposureOverride: 8000000,
        isoOverride: 1600,
      );
      if (camera == null) throw Exception(cameraError ?? 'Camera unavailable');
      calib!.status = 'Letting the camera settle…';
      await _waitOrCancel(const Duration(milliseconds: 1500));
      for (var i = 0; i < rates.length && !_calibCancelled; i++) {
        final p = res.points[i];
        calib!.currentRate = p.rate;
        calib!.status = 'Testing ${p.rate.toStringAsFixed(0)} Hz';
        notifyListeners();
        // front camera: drive the real torch; same camera as the flash: through the session
        await play(buildCalib([p.rate]), viaSession: front == null, forceTorch: true);
        await _waitOrCancel(steps[i]);
        await stopTx();
        p.tested = true;
        if (p.received >= p.expected && p.avgCorrected <= 3) break; // fastest clean rate found
      }
    } catch (e) {
      calib!.error = '$e';
    } finally {
      await sub.cancel();
      await stopTx();
      await stopCamera();
      calib!.done = true;
      notifyListeners();
    }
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
      } else if (line == 'DONE' && _activeSource == LightSource.device && transmitting) {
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
