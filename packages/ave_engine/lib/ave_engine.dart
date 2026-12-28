/// Dart bindings for the AudioVibeThrough native audio engine.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

final class _Stats extends Struct {
  @Int64()
  external int packets;
  @Int64()
  external int lost;
  @Int64()
  external int late;
  @Int64()
  external int underruns;
  @Int64()
  external int bytes;
  @Float()
  external double level;
  @Int32()
  external int running;
  @Int32()
  external int deviceOk;
  @Int32()
  external int bufferedMs;
  @Int32()
  external int targetMs;
  @Int32()
  external int silent;
  @Int32()
  external int port;
  @Int32()
  external int msSincePacket;
  @Int32()
  external int usingFallback;
}

class StreamStats {
  final int packets, lost, late, underruns, bytes;
  final double level;
  final bool running, deviceOk, silent, usingFallback;
  final int bufferedMs, targetMs, port, msSincePacket;

  const StreamStats({
    this.packets = 0,
    this.lost = 0,
    this.late = 0,
    this.underruns = 0,
    this.bytes = 0,
    this.level = 0,
    this.running = false,
    this.deviceOk = false,
    this.silent = true,
    this.bufferedMs = 0,
    this.targetMs = 0,
    this.port = 0,
    this.msSincePacket = -1,
    this.usingFallback = false,
  });
}

class AudioDevice {
  final String id;
  final String name;
  final bool isDefault;
  const AudioDevice(this.id, this.name, {this.isDefault = false});

  @override
  bool operator ==(Object other) => other is AudioDevice && other.id == id;
  @override
  int get hashCode => id.hashCode;
}

class AveException implements Exception {
  final int code;
  final String message;
  AveException(this.code, this.message);
  @override
  String toString() => message.isEmpty ? 'Audio engine error $code' : message;
}

/// Android input presets (ignored elsewhere).
enum InputPreset { systemDefault, voiceCommunication, unprocessed, voiceRecognition, generic }

class AveEngine {
  AveEngine._();
  static final AveEngine instance = AveEngine._();

  late final DynamicLibrary _lib = DynamicLibrary.open(
    Platform.isWindows
        ? 'ave_engine.dll'
        : Platform.isMacOS
            ? 'ave_engine.framework/ave_engine'
            : 'libave_engine.so',
  );

  late final _init = _lib.lookupFunction<Int32 Function(), int Function()>('ave_init');
  late final _list = _lib.lookupFunction<Pointer<Utf8> Function(Int32), Pointer<Utf8> Function(int)>(
      'ave_list_devices');
  late final _free =
      _lib.lookupFunction<Void Function(Pointer<Utf8>), void Function(Pointer<Utf8>)>('ave_free_string');
  late final _lastError =
      _lib.lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>('ave_last_error');
  late final _startSender = _lib.lookupFunction<
      Int32 Function(Pointer<Utf8>, Int32, Int32, Pointer<Utf8>, Int32, Int32),
      int Function(Pointer<Utf8>, int, int, Pointer<Utf8>, int, int)>('ave_start_sender');
  late final _startReceiver = _lib.lookupFunction<
      Int32 Function(Pointer<Utf8>, Int32, Int32, Int32, Int32),
      int Function(Pointer<Utf8>, int, int, int, int)>('ave_start_receiver');
  late final _setDest = _lib.lookupFunction<Int32 Function(Int32, Pointer<Utf8>, Int32),
      int Function(int, Pointer<Utf8>, int)>('ave_set_dest');
  late final _setVolume =
      _lib.lookupFunction<Void Function(Int32, Float), void Function(int, double)>('ave_set_volume');
  late final _getStats = _lib.lookupFunction<Int32 Function(Int32, Pointer<_Stats>),
      int Function(int, Pointer<_Stats>)>('ave_get_stats');
  late final _stop = _lib.lookupFunction<Void Function(Int32), void Function(int)>('ave_stop');
  late final _stopAll = _lib.lookupFunction<Void Function(), void Function()>('ave_stop_all');

  bool _inited = false;
  final Pointer<_Stats> _stats = calloc<_Stats>();

  void init() {
    if (_inited) return;
    final r = _init();
    if (r != 0) throw AveException(r, lastError);
    _inited = true;
  }

  String get lastError => _lastError().toDartString();

  /// Lists devices known to the native backend (WASAPI on Windows, Core Audio on macOS).
  List<AudioDevice> listDevices({required bool playback}) {
    init();
    final p = _list(playback ? 1 : 0);
    if (p == nullptr) return const [];
    try {
      final list = jsonDecode(p.toDartString()) as List;
      return [
        for (final d in list.cast<Map<String, dynamic>>())
          AudioDevice(d['id'] as String, d['name'] as String, isDefault: d['default'] == true),
      ];
    } finally {
      _free(p);
    }
  }

  /// Capture [deviceId] and stream to [destIp]:[destPort]. Returns a stream
  /// handle. With [loopback] the system sound is captured: on Windows
  /// [deviceId] is a playback device, on macOS the input side of a virtual
  /// audio device such as BlackHole (required there).
  int startSender({
    String deviceId = '',
    bool loopback = false,
    int channels = 2,
    required String destIp,
    required int destPort,
    InputPreset preset = InputPreset.systemDefault,
  }) {
    init();
    final dev = deviceId.toNativeUtf8();
    final ip = destIp.toNativeUtf8();
    try {
      final h = _startSender(dev, loopback ? 1 : 0, channels, ip, destPort, preset.index);
      if (h < 0) throw AveException(h, lastError);
      return h;
    } finally {
      calloc.free(dev);
      calloc.free(ip);
    }
  }

  /// Listen on UDP [port] (0 = any) and play to [deviceId]. Returns a handle;
  /// the bound port is available via [stats].
  int startReceiver({
    String deviceId = '',
    int port = 0,
    int channels = 2,
    int targetMs = 40,
    bool voiceUsage = false,
  }) {
    init();
    final dev = deviceId.toNativeUtf8();
    try {
      final h = _startReceiver(dev, port, channels, targetMs, voiceUsage ? 1 : 0);
      if (h < 0) throw AveException(h, lastError);
      return h;
    } finally {
      calloc.free(dev);
    }
  }

  void setDest(int handle, String ip, int port) {
    final p = ip.toNativeUtf8();
    try {
      _setDest(handle, p, port);
    } finally {
      calloc.free(p);
    }
  }

  void setVolume(int handle, double v) => _setVolume(handle, v);

  StreamStats stats(int handle) {
    if (_getStats(handle, _stats) != 0) return const StreamStats();
    final s = _stats.ref;
    return StreamStats(
      packets: s.packets,
      lost: s.lost,
      late: s.late,
      underruns: s.underruns,
      bytes: s.bytes,
      level: s.level,
      running: s.running != 0,
      deviceOk: s.deviceOk != 0,
      silent: s.silent != 0,
      bufferedMs: s.bufferedMs,
      targetMs: s.targetMs,
      port: s.port,
      msSincePacket: s.msSincePacket,
      usingFallback: s.usingFallback != 0,
    );
  }

  void stop(int handle) => _stop(handle);
  void stopAll() => _stopAll();
}
