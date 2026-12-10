// Platform channel wrapper for the Kotlin hardware plugin (FlashHw.kt).
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';

class CameraInfo {
  CameraInfo(Map m)
      : id = m['id'] as String,
        facing = m['facing'] as String? ?? 'back',
        focalMm = (m['focalMm'] as num?)?.toDouble(),
        hasFlash = m['hasFlash'] as bool? ?? false,
        manual = m['manual'] as bool? ?? false,
        maxFps = (m['maxFps'] as num?)?.toDouble(),
        zoomMax = (m['zoomMax'] as num?)?.toDouble(),
        isoRange = (m['isoRange'] as List?)?.cast<int>(),
        exposureRange = (m['exposureRange'] as List?)?.map((e) => (e as num).toInt()).toList();

  final String id, facing;
  final double? focalMm, maxFps, zoomMax;
  final bool hasFlash, manual;
  final List<int>? isoRange, exposureRange;

  String get label {
    final f = focalMm != null ? ' ${focalMm!.toStringAsFixed(1)}mm' : '';
    final fps = maxFps != null ? ' · ${maxFps!.round()}fps' : '';
    return '${facing[0].toUpperCase()}${facing.substring(1)} #$id$f$fps';
  }
}

class DeviceInfo {
  DeviceInfo(Map m)
      : manufacturer = m['manufacturer'] as String? ?? '',
        model = m['model'] as String? ?? '',
        sdk = m['sdk'] as int? ?? 0,
        torchMaxStrength = m['torchMaxStrength'] as int? ?? 1,
        cameras = [for (final c in (m['cameras'] as List? ?? const [])) CameraInfo(c as Map)];

  final String manufacturer, model;
  final int sdk, torchMaxStrength;
  final List<CameraInfo> cameras;

  String get key => '$manufacturer $model'.trim();
}

class CameraSession {
  CameraSession(Map m)
      : textureId = m['textureId'] as int,
        cameraId = m['cameraId'] as String,
        width = m['width'] as int,
        height = m['height'] as int,
        maxFps = (m['maxFps'] as num?)?.toDouble() ?? 30,
        sensorOrientation = m['sensorOrientation'] as int? ?? 90;

  final int textureId, width, height, sensorOrientation;
  final String cameraId;
  final double maxFps;
}

class Hw {
  Hw._();
  static final Hw instance = Hw._();

  static const _ch = MethodChannel('flashcom/hw');
  static const _ev = EventChannel('flashcom/events');

  late final Stream<Map> events = _ev.receiveBroadcastStream().map((e) => e as Map).asBroadcastStream();

  Future<bool> requestCamera() async => await _ch.invokeMethod('requestCamera') as bool? ?? false;

  Future<DeviceInfo> deviceInfo() async => DeviceInfo(await _ch.invokeMethod('deviceInfo') as Map);

  Future<void> torchPlay(Int32List runs,
          {bool loop = false, int loopGapMs = 0, int strength = 0, bool viaSession = false, int onLeadUs = 0}) =>
      _ch.invokeMethod('torchPlay', {
        'onLeadUs': onLeadUs,
        'runs': runs,
        'loop': loop,
        'loopGapMs': loopGapMs,
        'strength': strength,
        'viaSession': viaSession,
      });

  Future<void> torchStop() => _ch.invokeMethod('torchStop');

  Future<Map> torchLatency({int cycles = 10}) async =>
      await _ch.invokeMethod('torchLatency', {'cycles': cycles}) as Map;

  Future<CameraSession> cameraStart({
    String? cameraId,
    required int rxPtr,
    int width = 1280,
    int height = 720,
    bool manual = true,
    int exposureNs = 2000000,
    int iso = 800,
    double zoom = 1,
    bool focusInfinity = true,
  }) async =>
      CameraSession(await _ch.invokeMethod('cameraStart', {
        'cameraId': cameraId,
        'rxPtr': rxPtr,
        'width': width,
        'height': height,
        'manual': manual,
        'exposureNs': exposureNs,
        'iso': iso,
        'zoom': zoom,
        'focusInfinity': focusInfinity,
      }) as Map);

  Future<void> cameraUpdate({bool? manual, int? exposureNs, int? iso, double? zoom, bool? focusInfinity}) =>
      _ch.invokeMethod('cameraUpdate', {
        'manual': manual,
        'exposureNs': exposureNs,
        'iso': iso,
        'zoom': zoom,
        'focusInfinity': focusInfinity,
      });

  Future<void> cameraSetRx(int rxPtr) => _ch.invokeMethod('cameraSetRx', {'rxPtr': rxPtr});
  Future<void> cameraStop() => _ch.invokeMethod('cameraStop');

  Future<List<Map>> usbList() async => ((await _ch.invokeMethod('usbList')) as List).cast<Map>();
  Future<String> usbOpen(int index, {int baud = 921600}) async =>
      await _ch.invokeMethod('usbOpen', {'index': index, 'baud': baud}) as String;
  Future<void> usbWrite(String text) => _ch.invokeMethod('usbWrite', {'text': text});
  Future<void> usbClose() => _ch.invokeMethod('usbClose');

  Future<void> keepScreenOn(bool on) => _ch.invokeMethod('keepScreenOn', {'on': on});
  Future<void> setBrightness(double value) => _ch.invokeMethod('setBrightness', {'value': value});
}
