import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'protocol.dart';

/// One TCP control connection carrying newline-delimited JSON messages.
/// Both sides ping every [pingInterval]; a connection that stays silent for
/// [timeout] is considered dead and closed, which triggers reconnection.
class ControlConnection {
  ControlConnection(this.socket, {this.pingInterval = const Duration(seconds: 2), this.timeout = const Duration(seconds: 8)}) {
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}
    _lastRx = DateTime.now();
    _sub = socket.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter()).listen(
          _onLine,
          onError: (_) => close(),
          onDone: close,
          cancelOnError: true,
        );
    _ping = Timer.periodic(pingInterval, (_) {
      if (DateTime.now().difference(_lastRx) > timeout) {
        close();
      } else {
        send({'t': 'ping'});
      }
    });
  }

  final Socket socket;
  final Duration pingInterval;
  final Duration timeout;
  late final StreamSubscription<String> _sub;
  late final Timer _ping;
  late DateTime _lastRx;
  final _messages = StreamController<Map<String, dynamic>>.broadcast();
  final _done = Completer<void>();
  bool _closed = false;

  Stream<Map<String, dynamic>> get messages => _messages.stream;
  Future<void> get done => _done.future;
  bool get isClosed => _closed;
  String get remoteHost => socket.remoteAddress.address;

  static Future<ControlConnection> connect(String host, int port,
      {Duration timeout = const Duration(seconds: 4)}) async {
    final s = await Socket.connect(host, port, timeout: timeout);
    return ControlConnection(s);
  }

  void _onLine(String line) {
    _lastRx = DateTime.now();
    final m = Msg.decode(line);
    if (m == null) return;
    if (m['t'] == 'ping') {
      send({'t': 'pong'});
      return;
    }
    if (m['t'] == 'pong') return;
    _messages.add(m);
  }

  void send(Map<String, Object?> m) {
    if (_closed) return;
    try {
      socket.write(Msg.encode(m));
    } catch (_) {
      close();
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _ping.cancel();
    _sub.cancel();
    try {
      socket.destroy();
    } catch (_) {}
    _messages.close();
    _done.complete();
  }
}

/// Accepts control connections. Uses [defaultControlPort] if free, otherwise
/// any port (the beacon advertises the real one).
class ControlServer {
  ServerSocket? _server;
  final _incoming = StreamController<ControlConnection>.broadcast();

  Stream<ControlConnection> get incoming => _incoming.stream;
  int get port => _server?.port ?? 0;

  Future<void> start() async {
    if (_server != null) return;
    try {
      _server = await ServerSocket.bind(InternetAddress.anyIPv4, defaultControlPort);
    } on SocketException {
      _server = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
    }
    _server!.listen((s) => _incoming.add(ControlConnection(s)), onError: (_) {});
  }

  Future<void> stop() async {
    await _server?.close();
    _server = null;
  }
}
