import 'dart:async';

import 'package:ave_engine/ave_engine.dart';
import 'package:flutter/foundation.dart';

import 'audio/audio_backend.dart';
import 'net/control.dart';
import 'net/protocol.dart';

enum SessionState { connecting, connected, reconnecting, closed }

enum StreamStatus { off, starting, on, error }

class Endpoint {
  Endpoint(this.kind, this.isSource, this.handle, {this.port = 0, this.destHost, this.destPort});
  final StreamKind kind;
  final bool isSource;
  final int handle;

  /// Sink: local UDP port. Source: unused.
  final int port;

  /// Source: where packets go.
  String? destHost;
  int? destPort;
}

/// A connection with one peer and the streams flowing between us.
///
/// The protocol is symmetric: whichever side toggles a stream sends `open`,
/// and each side starts its own end (sender or receiver) based on its role.
/// The side that initiated the connection reconnects automatically and
/// restores its streams; the other side keeps its audio running for a grace
/// period so a short Wi-Fi drop causes no audible gap and no device re-open.
class Session extends ChangeNotifier {
  Session({
    required this.peerId,
    required this.peerName,
    required this.peerHost,
    required this.peerPort,
    required this.initiator,
    required this.myRole,
    required this.audio,
    required this.hello,
    this.resolveHost,
    this.grace = const Duration(seconds: 45),
  });

  final String peerId;
  String peerName;
  String peerHost;
  int peerPort;
  NodeRole? peerRole;
  String? peerPlatform;
  final bool initiator;
  final NodeRole myRole;
  final AudioBackend audio;
  final Map<String, Object?> Function() hello;

  /// Looks up the peer's current address in discovery (it may have changed).
  final (String, int)? Function(String peerId)? resolveHost;
  final Duration grace;

  SessionState state = SessionState.connecting;
  final endpoints = <StreamKind, Endpoint>{};
  final status = <StreamKind, StreamStatus>{for (final k in StreamKind.values) k: StreamStatus.off};
  final errors = <StreamKind, String?>{};
  final wanted = <StreamKind>{};
  String? lastError;
  int reconnects = 0;

  ControlConnection? _conn;
  StreamSubscription? _msgSub;
  Timer? _graceTimer;
  Timer? _watchdog;
  bool _userClosed = false;
  bool _helloReceived = false;
  final _lastReopen = <StreamKind, DateTime>{};

  /// Called when the session ends for good.
  VoidCallback? onClosed;

  bool get isConnected => state == SessionState.connected;

  // ------------------------------------------------------------ connection

  /// Initiator: connect (and keep reconnecting) to the peer.
  Future<void> start() async {
    _startWatchdog();
    await _connectLoop();
  }

  Future<void> _connectLoop() async {
    var delay = const Duration(milliseconds: 500);
    while (!_userClosed && _conn == null) {
      final r = resolveHost?.call(peerId);
      if (r != null) {
        peerHost = r.$1;
        peerPort = r.$2;
      }
      try {
        final c = await ControlConnection.connect(peerHost, peerPort);
        if (_userClosed) {
          c.close();
          return;
        }
        attach(c);
        c.send(hello());
        return;
      } catch (e) {
        lastError = 'Cannot reach $peerName ($peerHost:$peerPort)';
        notifyListeners();
      }
      await Future.delayed(delay);
      delay = delay * 2;
      if (delay > const Duration(seconds: 4)) delay = const Duration(seconds: 4);
    }
  }

  /// Attach a (new) control connection. For the accepting side this is
  /// called after the peer's hello was received.
  void attach(ControlConnection c, {Map<String, dynamic>? peerHello}) {
    _graceTimer?.cancel();
    _graceTimer = null;
    _msgSub?.cancel();
    _conn?.close();
    _conn = c;
    peerHost = c.remoteHost;
    _helloReceived = false;
    _msgSub = c.messages.listen(_onMessage);
    c.done.then((_) {
      if (identical(_conn, c)) _onDisconnected();
    });
    if (peerHello != null) _onMessage(peerHello);
    _startWatchdog();
    notifyListeners();
  }

  void _onDisconnected() {
    _conn = null;
    _msgSub?.cancel();
    _msgSub = null;
    if (_userClosed) return;
    state = SessionState.reconnecting;
    for (final k in StreamKind.values) {
      if (status[k] == StreamStatus.on) status[k] = StreamStatus.starting;
    }
    notifyListeners();
    if (initiator) {
      reconnects++;
      _connectLoop();
    } else {
      _graceTimer = Timer(grace, () => close(notifyPeer: false));
    }
  }

  void _send(Map<String, Object?> m) => _conn?.send(m);

  // ------------------------------------------------------------ user actions

  Future<void> open(StreamKind kind) async {
    wanted.add(kind);
    errors[kind] = null;
    status[kind] = StreamStatus.starting;
    notifyListeners();
    if (!isConnected) return; // restored once connected
    try {
      if (kind.isSourceFor(myRole)) {
        _send({'t': 'open', 'kind': kind.name});
      } else {
        final ep = await _ensureSink(kind);
        _send({'t': 'open', 'kind': kind.name, 'port': ep.port});
      }
      _lastReopen[kind] = DateTime.now();
    } catch (e) {
      _fail(kind, e.toString(), tellPeer: false);
    }
  }

  void closeStream(StreamKind kind) {
    wanted.remove(kind);
    _send({'t': 'close', 'kind': kind.name});
    _stopEndpoint(kind);
    status[kind] = StreamStatus.off;
    notifyListeners();
  }

  /// Ends the session. [quitting] tells the peer we are only shutting down
  /// the app, so an initiating peer keeps trying to reconnect.
  void close({bool notifyPeer = true, bool quitting = false}) {
    if (state == SessionState.closed) return;
    _userClosed = true;
    if (notifyPeer) {
      if (!quitting) {
        for (final k in StreamKind.values) {
          if (endpoints.containsKey(k)) _send({'t': 'close', 'kind': k.name});
        }
      }
      _send({'t': 'bye', 'reason': quitting ? 'quit' : 'disconnect'});
    }
    for (final k in StreamKind.values) {
      _stopEndpoint(k);
      status[k] = StreamStatus.off;
    }
    _graceTimer?.cancel();
    _watchdog?.cancel();
    _msgSub?.cancel();
    final c = _conn;
    _conn = null;
    // Give the bye a moment to flush.
    Future.delayed(const Duration(milliseconds: 200), () => c?.close());
    state = SessionState.closed;
    notifyListeners();
    onClosed?.call();
  }

  // ------------------------------------------------------------ messages

  Future<void> _onMessage(Map<String, dynamic> m) async {
    final t = m['t'];
    StreamKind? kind;
    if (m['kind'] is String) {
      kind = StreamKind.values.asNameMap()[m['kind']];
      if (kind == null) return;
    }
    switch (t) {
      case 'hello':
        peerName = m['name'] as String? ?? peerName;
        peerPlatform = m['platform'] as String?;
        peerRole = NodeRole.values.asNameMap()[m['role']];
        state = SessionState.connected;
        lastError = null;
        if (!initiator) {
          _send(hello());
        }
        _helloReceived = true;
        notifyListeners();
        // The initiator restores its streams after (re)connecting; the other
        // side's endpoints are still alive and get reused.
        if (initiator) {
          for (final k in wanted.toList()) {
            await open(k);
          }
        }
      case 'bye':
        if (m['reason'] == 'quit' && initiator) {
          // Peer app is shutting down: keep our streams and reconnect when it
          // comes back.
          _conn?.close();
        } else {
          close(notifyPeer: false);
        }
      case 'open':
        await _handleOpen(kind!, m['port'] as int?);
      case 'opened':
        await _handleOpened(kind!, m['port'] as int?);
      case 'close':
        wanted.remove(kind);
        _stopEndpoint(kind!);
        status[kind] = StreamStatus.off;
        notifyListeners();
      case 'error':
        if (kind != null) {
          _fail(kind, m['msg'] as String? ?? 'Peer error', tellPeer: false);
        } else {
          lastError = m['msg'] as String?;
          notifyListeners();
        }
    }
  }

  Future<void> _handleOpen(StreamKind kind, int? port) async {
    final iAmSource = kind.isSourceFor(myRole);
    try {
      if (port != null) {
        if (!iAmSource) throw StateError('This device cannot send ${kind.name}');
        await _ensureSource(kind, peerHost, port);
        _send({'t': 'opened', 'kind': kind.name});
      } else {
        if (iAmSource) throw StateError('This device cannot receive ${kind.name}');
        final ep = await _ensureSink(kind);
        _send({'t': 'opened', 'kind': kind.name, 'port': ep.port});
      }
      wanted.add(kind);
      errors[kind] = null;
      status[kind] = StreamStatus.on;
      _lastReopen[kind] = DateTime.now();
      notifyListeners();
    } catch (e) {
      _fail(kind, _msg(e), tellPeer: true);
    }
  }

  Future<void> _handleOpened(StreamKind kind, int? port) async {
    try {
      if (port != null) await _ensureSource(kind, peerHost, port);
      status[kind] = StreamStatus.on;
      errors[kind] = null;
      notifyListeners();
    } catch (e) {
      _fail(kind, _msg(e), tellPeer: true);
    }
  }

  void _fail(StreamKind kind, String msg, {required bool tellPeer}) {
    if (tellPeer) _send({'t': 'error', 'kind': kind.name, 'msg': msg});
    _stopEndpoint(kind);
    wanted.remove(kind);
    status[kind] = StreamStatus.error;
    errors[kind] = msg;
    notifyListeners();
  }

  static String _msg(Object e) => e is StateError ? e.message : e.toString();

  // ------------------------------------------------------------ endpoints

  Future<Endpoint> _ensureSink(StreamKind kind) async {
    final ep = endpoints[kind];
    if (ep != null && !ep.isSource) return ep;
    if (ep != null) _stopEndpoint(kind);
    final h = await audio.startSink(kind);
    final n = Endpoint(kind, false, h, port: audio.sinkPort(h));
    endpoints[kind] = n;
    return n;
  }

  Future<Endpoint> _ensureSource(StreamKind kind, String host, int port) async {
    final ep = endpoints[kind];
    if (ep != null && ep.isSource) {
      audio.setDest(ep.handle, host, port);
      ep
        ..destHost = host
        ..destPort = port;
      return ep;
    }
    if (ep != null) _stopEndpoint(kind);
    final h = await audio.startSource(kind, host, port);
    final n = Endpoint(kind, true, h, destHost: host, destPort: port);
    endpoints[kind] = n;
    return n;
  }

  void _stopEndpoint(StreamKind kind) {
    final ep = endpoints.remove(kind);
    if (ep != null) audio.stop(ep.handle);
  }

  /// Re-open our local end of [kind] (after the user picked another device).
  Future<void> restartLocal(StreamKind kind) async {
    final ep = endpoints[kind];
    if (ep == null) return;
    try {
      if (ep.isSource) {
        _stopEndpoint(kind);
        await _ensureSource(kind, ep.destHost!, ep.destPort!);
      } else {
        _stopEndpoint(kind);
        await _ensureSink(kind);
        await open(kind); // tells the peer our new port
      }
    } catch (e) {
      _fail(kind, _msg(e), tellPeer: true);
    }
  }

  StreamStats? stats(StreamKind kind) {
    final ep = endpoints[kind];
    return ep == null ? null : audio.stats(ep.handle);
  }

  /// Packets must never stop (senders send silence while idle). If a
  /// receiving end hears nothing for a few seconds while connected, ask the
  /// peer to (re)start its sender. Fixes stalls without user action.
  void _startWatchdog() {
    _watchdog ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (!isConnected || !_helloReceived) return;
      for (final ep in endpoints.values.toList()) {
        if (ep.isSource || status[ep.kind] != StreamStatus.on) continue;
        final s = audio.stats(ep.handle);
        final last = _lastReopen[ep.kind] ?? DateTime.fromMillisecondsSinceEpoch(0);
        final stalled = s.msSincePacket > 4000 ||
            (s.msSincePacket < 0 && DateTime.now().difference(last) > const Duration(seconds: 4));
        if (stalled && DateTime.now().difference(last) > const Duration(seconds: 5)) {
          _lastReopen[ep.kind] = DateTime.now();
          _send({'t': 'open', 'kind': ep.kind.name, 'port': ep.port});
        }
      }
    });
  }

  @override
  void dispose() {
    _watchdog?.cancel();
    _graceTimer?.cancel();
    super.dispose();
  }
}
