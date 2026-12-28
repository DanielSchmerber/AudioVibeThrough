import 'dart:io';

import 'package:flutter/services.dart';

class AndroidAudioDevice {
  final int id;
  final String name;
  final String type;
  const AndroidAudioDevice(this.id, this.name, this.type);
}

/// Wraps the Kotlin side (MainActivity / AudioService).
class AndroidBridge {
  AndroidBridge._() {
    if (Platform.isAndroid) {
      _ch.setMethodCallHandler((call) async {
        if (call.method == 'devicesChanged') onDevicesChanged?.call();
      });
    }
  }
  static final instance = AndroidBridge._();
  static const _ch = MethodChannel('avt/android');

  void Function()? onDevicesChanged;

  Future<List<AndroidAudioDevice>> listDevices({required bool input}) async {
    final r = await _ch.invokeListMethod<Map>('listDevices', {'input': input}) ?? const [];
    return [
      for (final m in r) AndroidAudioDevice(m['id'] as int, m['name'] as String, m['type'] as String),
    ];
  }

  Future<bool> requestPermissions() async => await _ch.invokeMethod<bool>('requestPermissions') ?? false;

  Future<void> startService({required String text}) => _ch.invokeMethod('startService', {'text': text});
  Future<void> stopService() => _ch.invokeMethod('stopService');

  Future<void> acquireMulticast() => _ch.invokeMethod('acquireMulticast');
  Future<void> releaseMulticast() => _ch.invokeMethod('releaseMulticast');

  /// Routes Bluetooth headset mics (SCO) before capture starts.
  Future<void> prepareInput(int? deviceId) => _ch.invokeMethod('prepareInput', {'id': deviceId});
  Future<void> releaseInput() => _ch.invokeMethod('releaseInput');

  Future<bool> isIgnoringBatteryOptimizations() async =>
      await _ch.invokeMethod<bool>('isIgnoringBatteryOptimizations') ?? true;
  Future<void> requestIgnoreBatteryOptimizations() => _ch.invokeMethod('requestIgnoreBatteryOptimizations');

  Future<String> deviceName() async => await _ch.invokeMethod<String>('deviceName') ?? 'Android';
}
