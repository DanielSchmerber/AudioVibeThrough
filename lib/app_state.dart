import 'dart:async';
import 'dart:io';

import 'package:ave_engine/ave_engine.dart';
import 'package:flutter/foundation.dart';

import 'audio/audio_backend.dart';
import 'net/control.dart';
import 'net/discovery.dart';
import 'net/protocol.dart';
import 'platform/android_bridge.dart';
import 'platform/macos_bridge.dart';
import 'session.dart';
import 'settings.dart';

const appVersion = '1.1.0';
const vbCableUrl = 'https://vb-audio.com/Cable/';
const blackHoleUrl = 'https://existential.audio/blackhole/';

/// Everything the UI needs: discovery, sessions, devices, settings.
class AppState extends ChangeNotifier implements AudioBackend {
  AppState(this.settings);

  final Settings settings;
  final engine = AveEngine.instance;
  final server = ControlServer();
  late final Discovery discovery;
  final android = AndroidBridge.instance;

  List<Peer> peers = const [];
  final sessions = <String, Session>{};
  List<AudioDevice> outputs = const [];
  List<AudioDevice> inputs = const [];
  String deviceName = Platform.localHostname;
  String? engineError;
  bool micPermission = true;
  bool batteryOptimized = false;
  StreamSubscription? _peerSub;
  bool _serviceRunning = false;

  NodeRole get role => settings.role;
  bool get isHost => role == NodeRole.host;

  // ------------------------------------------------------------ startup

  Future<void> init() async {
    try {
      engine.init();
    } catch (e) {
      engineError = e.toString();
    }

    if (Platform.isAndroid) {
      deviceName = settings.deviceName ?? await android.deviceName();
      android.onDevicesChanged = refreshDevices;
      await android.acquireMulticast();
      micPermission = await android.requestPermissions();
      batteryOptimized = !await android.isIgnoringBatteryOptimizations();
    } else {
      deviceName = settings.deviceName ?? Platform.localHostname;
    }
    await refreshDevices();

    await server.start();
    server.incoming.listen(_onIncoming);
    discovery = Discovery(self: _beacon);
    _peerSub = discovery.peers.listen((p) {
      peers = p;
      notifyListeners();
    });
    try {
      await discovery.start();
    } catch (e) {
      engineError = 'Discovery unavailable: $e';
    }

    _startDiagnostics();

    if (settings.autoReconnect && settings.lastPeerId != null && settings.lastPeerHost != null) {
      _startSession(
        id: settings.lastPeerId!,
        name: settings.lastPeerName ?? settings.lastPeerHost!,
        host: settings.lastPeerHost!,
        port: settings.lastPeerPort ?? defaultControlPort,
        wanted: settings.lastWanted,
      );
    }
    notifyListeners();
  }

  /// Where the event log lives (AVT_DEBUG_LOG overrides it).
  static String get eventLogPath {
    final env = Platform.environment['AVT_DEBUG_LOG'];
    if (env != null && env.isNotEmpty) return env;
    final profile = Platform.environment['AVT_PROFILE'];
    final name = profile == null || profile.isEmpty ? 'events.log' : 'events-$profile.log';
    if (Platform.isWindows) {
      final base = Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path;
      return '$base\\AudioVibeThrough\\$name';
    }
    final home = Platform.environment['HOME'];
    if (Platform.isMacOS && home != null) return '$home/Library/Logs/AudioVibeThrough/$name';
    return '${Directory.systemTemp.path}/$name';
  }

  /// Always-on event log: one line whenever a session/stream changes state
  /// (connected, receiving, silent, device lost, ...) plus a heartbeat every
  /// 5 minutes, so dropouts can be diagnosed after the fact.
  void _startEventLog() {
    final f = File(eventLogPath);
    try {
      f.parent.createSync(recursive: true);
      if (f.existsSync() && f.lengthSync() > 2 * 1024 * 1024) {
        f.renameSync('${f.path}.old');
      }
    } catch (_) {}
    void write(String line) {
      try {
        f.writeAsStringSync('${DateTime.now().toIso8601String()} $line\n', mode: FileMode.append);
      } catch (_) {}
    }

    write('start v$appVersion role=${role.name} port=${server.port} os=${Platform.operatingSystem}');
    final last = <String, String>{};
    var ticks = 0;
    Timer.periodic(const Duration(seconds: 2), (_) {
      ticks++;
      final seen = <String>{};
      for (final s in sessions.values) {
        final key = s.peerName;
        seen.add(key);
        final b = StringBuffer('${s.state.name}${s.lastError != null ? ' err="${s.lastError}"' : ''}');
        for (final k in StreamKind.values) {
          final st = s.stats(k);
          b.write(' | ${k.name}=${s.status[k]!.name}');
          if (s.errors[k] != null) b.write(' "${s.errors[k]}"');
          if (st != null) {
            final ep = s.endpoints[k];
            if (!st.deviceOk) b.write(' DEVICE-LOST');
            if (st.usingFallback) b.write(' fallback');
            if (ep != null && !ep.isSource) {
              b.write(st.msSincePacket < 0 || st.msSincePacket > 2000 ? ' NO-PACKETS' : ' receiving');
            }
            if (k == StreamKind.sound) b.write(st.silent ? ' silent' : ' audio');
          }
        }
        final sig = b.toString();
        if (last[key] != sig || ticks % 150 == 0) {
          last[key] = sig;
          write('$key: $sig');
        }
      }
      last.removeWhere((k, _) {
        if (seen.contains(k)) return false;
        write('$k: gone');
        return true;
      });
    });
  }

  /// Set the AVT_DEBUG_LOG environment variable to a file path to also log full stats every 2 seconds.
  void _startDiagnostics() {
    _startEventLog();
    final path = Platform.environment['AVT_DEBUG_LOG'];
    if (path == null || path.isEmpty) return;
    final f = File('$path.stats');
    Timer.periodic(const Duration(seconds: 2), (_) {
      final b = StringBuffer('${DateTime.now().toIso8601String()} role=${role.name} '
          'port=${server.port} peers=${peers.map((p) => '${p.name}@${p.host}:${p.port}').join(',')}\n');
      for (final s in activeSessions) {
        b.write('  session ${s.peerName} ${s.state.name} init=${s.initiator} err=${s.lastError}\n');
        for (final k in StreamKind.values) {
          final st = s.stats(k);
          b.write('    ${k.name}: ${s.status[k]!.name} ${s.errors[k] ?? ''}');
          if (st != null) {
            b.write(' pkts=${st.packets} lvl=${st.level.toStringAsFixed(2)} silent=${st.silent} '
                'buf=${st.bufferedMs}/${st.targetMs} lost=${st.lost} under=${st.underruns} '
                'dev=${st.deviceOk} since=${st.msSincePacket}');
          }
          b.write('\n');
        }
      }
      f.writeAsStringSync(b.toString(), mode: FileMode.append);
    });
  }

  Beacon _beacon() => Beacon(
        id: settings.nodeId,
        name: deviceName,
        platform: Platform.operatingSystem,
        role: role,
        controlPort: server.port,
      );

  Map<String, Object?> _hello() => {
        't': 'hello',
        'id': settings.nodeId,
        'name': deviceName,
        'platform': Platform.operatingSystem,
        'role': role.name,
        'v': protocolVersion,
        'app': appVersion,
      };

  Future<void> refreshDevices() async {
    try {
      if (Platform.isAndroid) {
        final ins = await android.listDevices(input: true);
        final outs = await android.listDevices(input: false);
        inputs = [for (final d in ins) AudioDevice('${d.id}', d.name)];
        outputs = [for (final d in outs) AudioDevice('${d.id}', d.name)];
      } else {
        outputs = engine.listDevices(playback: true);
        inputs = engine.listDevices(playback: false);
      }
    } catch (e) {
      engineError = 'Could not list audio devices: $e';
    }
    if (Platform.isMacOS) {
      if (isHost) _pickMacDevices();
    } else if (isHost && settings.micSinkId == null && vbCable != null) {
      // Auto-pick VB-CABLE as the virtual microphone.
      settings.micSinkId = vbCable!.id;
    }
    notifyListeners();
  }

  static bool _isMacVirtual(AudioDevice d) {
    final n = d.name.toLowerCase();
    return n.contains('blackhole') || n.contains('vb-cable');
  }

  /// macOS cannot capture an output, so the shared sound comes from a virtual
  /// device and the microphone needs a second one. A virtual device has the
  /// same id as input and output.
  void _pickMacDevices() {
    if (settings.soundSourceId.isEmpty) {
      for (final d in inputs) {
        if (!_isMacVirtual(d) || d.id == settings.micSinkId) continue;
        settings.soundSourceId = d.id;
        break;
      }
    }
    if (settings.micSinkId == null) {
      for (final d in outputs) {
        if (!_isMacVirtual(d) || d.id == settings.soundSourceId) continue;
        settings.micSinkId = d.id;
        break;
      }
    }
  }

  /// The VB-CABLE playback endpoint ("CABLE Input"), if installed.
  AudioDevice? get vbCable {
    for (final d in outputs) {
      if (d.name.toLowerCase().contains('cable input')) return d;
    }
    return null;
  }

  /// True when the shared sound would be captured from the virtual mic cable
  /// (sound would leak into the mic).
  bool get soundCapturesVirtualMic {
    if (Platform.isMacOS) {
      return settings.soundSourceId.isNotEmpty && settings.soundSourceId == settings.micSinkId;
    }
    final cable = vbCable;
    if (cable == null) return false;
    final src = settings.soundSourceId;
    if (src.isEmpty) return cable.isDefault;
    return src == cable.id;
  }

  // ------------------------------------------------------------ sessions

  List<Session> get activeSessions => sessions.values.where((s) => s.state != SessionState.closed).toList();

  void connectToPeer(Peer p) => _startSession(
        id: p.id,
        name: p.name,
        host: p.host,
        port: p.port,
        wanted: {
          // By default the client wants both directions.
          if (!isHost) ...StreamKind.values,
        },
      );

  void connectManual(String host, int port) =>
      _startSession(id: 'manual:$host:$port', name: host, host: host, port: port, wanted: {
        if (!isHost) ...StreamKind.values,
      });

  void _startSession({
    required String id,
    required String name,
    required String host,
    required int port,
    required Set<StreamKind> wanted,
  }) {
    final existing = sessions[id];
    if (existing != null && existing.state != SessionState.closed) return;
    final s = Session(
      peerId: id,
      peerName: name,
      peerHost: host,
      peerPort: port,
      initiator: true,
      myRole: role,
      audio: this,
      hello: _hello,
      resolveHost: _resolve,
    );
    s.wanted.addAll(wanted);
    for (final k in wanted) {
      s.status[k] = StreamStatus.starting;
    }
    _register(s);
    s.start();
  }

  (String, int)? _resolve(String peerId) {
    for (final p in discovery.current) {
      if (p.id == peerId) return (p.host, p.port);
    }
    return null;
  }

  void _register(Session s) {
    sessions[s.peerId] = s;
    s.addListener(() => _onSessionChanged(s));
    s.onClosed = () {
      if (s.initiator) settings.forgetPeer();
      _updateService();
      notifyListeners();
    };
    _updateService();
    notifyListeners();
  }

  void _onSessionChanged(Session s) {
    // An accepted manual connection learns the real peer id via hello.
    if (s.initiator && s.state == SessionState.connected && settings.autoReconnect) {
      settings.rememberPeer(s.peerId, s.peerName, s.peerHost, s.peerPort, s.wanted);
    }
    _updateService();
    notifyListeners();
  }

  Future<void> _onIncoming(ControlConnection c) async {
    Map<String, dynamic> hello;
    try {
      hello = await c.messages.first.timeout(const Duration(seconds: 5));
    } catch (_) {
      c.close();
      return;
    }
    if (hello['t'] != 'hello' || hello['id'] is! String) {
      c.close();
      return;
    }
    final id = hello['id'] as String;
    final existing = sessions[id];
    if (existing != null && existing.state != SessionState.closed) {
      if (existing.initiator) {
        // We are already connecting to this peer ourselves.
        c.close();
        return;
      }
      existing.attach(c, peerHello: hello);
      return;
    }
    final s = Session(
      peerId: id,
      peerName: hello['name'] as String? ?? c.remoteHost,
      peerHost: c.remoteHost,
      peerPort: defaultControlPort,
      initiator: false,
      myRole: role,
      audio: this,
      hello: _hello,
    );
    _register(s);
    s.attach(c, peerHello: hello);
  }

  void disconnect(Session s) {
    s.close();
    sessions.remove(s.peerId);
    if (s.initiator) settings.forgetPeer();
    _updateService();
    notifyListeners();
  }

  Future<void> _updateService() async {
    if (!Platform.isAndroid) return;
    final active = activeSessions;
    if (active.isNotEmpty && !_serviceRunning) {
      _serviceRunning = true;
      await android.startService(text: 'Connected to ${active.first.peerName}');
    } else if (active.isEmpty && _serviceRunning) {
      _serviceRunning = false;
      await android.stopService();
    }
  }

  // ------------------------------------------------------------ settings changes

  /// Changing a device while streaming re-opens just that stream.
  Future<void> selectDevice(StreamKind kind, String id) async {
    if (isHost) {
      if (kind == StreamKind.sound) {
        settings.soundSourceId = id;
      } else {
        settings.micSinkId = id;
      }
    } else {
      if (kind == StreamKind.sound) {
        settings.outputId = id;
      } else {
        settings.inputId = id;
      }
    }
    notifyListeners();
    for (final s in activeSessions) {
      await s.restartLocal(kind);
    }
  }

  String selectedDevice(StreamKind kind) {
    if (isHost) return kind == StreamKind.sound ? settings.soundSourceId : (settings.micSinkId ?? '');
    return kind == StreamKind.sound ? settings.outputId : settings.inputId;
  }

  /// Which device list applies to [kind] on this node.
  List<AudioDevice> devicesFor(StreamKind kind) {
    final localIsSource = kind.isSourceFor(role);
    if (localIsSource) {
      // Host loopback-captures an output (on macOS: a virtual input); client
      // captures an input.
      return isHost && !Platform.isMacOS ? outputs : inputs;
    }
    return outputs;
  }

  double volume(StreamKind kind) => kind == StreamKind.sound ? settings.soundVolume : settings.micVolume;

  void setVolume(StreamKind kind, double v) {
    if (kind == StreamKind.sound) {
      settings.soundVolume = v;
    } else {
      settings.micVolume = v;
    }
    for (final s in activeSessions) {
      final ep = s.endpoints[kind];
      if (ep != null) engine.setVolume(ep.handle, v);
    }
    notifyListeners();
  }

  Future<void> setRole(NodeRole r) async {
    for (final s in activeSessions.toList()) {
      disconnect(s);
    }
    settings.role = r;
    discovery.announce();
    notifyListeners();
  }

  void setDeviceName(String name) {
    deviceName = name.trim().isEmpty ? Platform.localHostname : name.trim();
    settings.deviceName = name.trim().isEmpty ? null : name.trim();
    discovery.announce();
    notifyListeners();
  }

  void update(void Function(Settings s) f) {
    f(settings);
    notifyListeners();
  }

  Future<void> requestBatteryExemption() async {
    await android.requestIgnoreBatteryOptimizations();
    await Future.delayed(const Duration(seconds: 1));
    batteryOptimized = !await android.isIgnoringBatteryOptimizations();
    notifyListeners();
  }

  // ------------------------------------------------------------ AudioBackend

  @override
  Future<int> startSource(StreamKind kind, String host, int port) async {
    if (Platform.isMacOS) {
      if (kind == StreamKind.sound && settings.soundSourceId.isEmpty) {
        throw StateError('No sound source on the Mac. Install BlackHole and pick it under "Share sound from".');
      }
      // macOS asks for this for every input device, virtual ones included.
      micPermission = await MacosBridge.requestMicrophone();
      notifyListeners();
      if (!micPermission) throw StateError('Microphone permission denied');
    }
    final int h;
    if (kind == StreamKind.sound) {
      // Host: capture what an output device is playing.
      h = engine.startSender(
        deviceId: settings.soundSourceId,
        loopback: !Platform.isAndroid,
        channels: 2,
        destIp: host,
        destPort: port,
      );
    } else {
      if (Platform.isAndroid) {
        if (!micPermission) {
          micPermission = await android.requestPermissions();
          if (!micPermission) throw StateError('Microphone permission denied');
        }
        await android.prepareInput(int.tryParse(settings.inputId));
      }
      h = engine.startSender(
        deviceId: settings.inputId,
        channels: 1,
        destIp: host,
        destPort: port,
        preset: InputPreset.values[settings.micPreset.clamp(0, InputPreset.values.length - 1)],
      );
    }
    engine.setVolume(h, volume(kind));
    return h;
  }

  @override
  Future<int> startSink(StreamKind kind) async {
    final int h;
    if (kind == StreamKind.sound) {
      h = engine.startReceiver(
        deviceId: settings.outputId,
        channels: 2,
        targetMs: settings.bufferMs,
        voiceUsage: settings.voiceUsage,
      );
    } else {
      final sink = settings.micSinkId ?? '';
      if (sink.isEmpty) {
        throw StateError('No virtual microphone. Install ${Platform.isMacOS ? 'a second virtual device' : 'VB-CABLE'} or pick a "Mic goes to" device.');
      }
      h = engine.startReceiver(deviceId: sink, channels: 1, targetMs: 40);
    }
    engine.setVolume(h, volume(kind));
    return h;
  }

  @override
  int sinkPort(int handle) => engine.stats(handle).port;

  @override
  void setDest(int handle, String host, int port) => engine.setDest(handle, host, port);

  @override
  void stop(int handle) {
    engine.stop(handle);
    if (Platform.isAndroid && !activeSessions.any((s) => s.endpoints.containsKey(StreamKind.mic))) {
      android.releaseInput();
    }
  }

  @override
  StreamStats stats(int handle) => engine.stats(handle);

  Future<void> shutdown() async {
    for (final s in activeSessions) {
      s.onClosed = null; // keep the last peer for auto-reconnect next start
      s.close(quitting: true);
    }
    await Future.delayed(const Duration(milliseconds: 250));
    engine.stopAll();
    await discovery.stop();
    await server.stop();
    await _peerSub?.cancel();
    if (Platform.isAndroid) {
      await android.stopService();
      await android.releaseMulticast();
    }
  }
}
