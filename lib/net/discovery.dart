import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'protocol.dart';

class Peer {
  final Beacon beacon;
  final InternetAddress address;
  final DateTime lastSeen;
  Peer(this.beacon, this.address, this.lastSeen);

  String get id => beacon.id;
  String get name => beacon.name;
  String get host => address.address;
  int get port => beacon.controlPort;
}

/// Announces this node with a UDP broadcast every second and collects the
/// beacons of other nodes. Peers expire after [expiry] without a beacon.
class Discovery {
  Discovery({
    required this.self,
    this.interval = const Duration(seconds: 1),
    this.expiry = const Duration(seconds: 5),
    this.port = discoveryPort,
  });

  Beacon Function() self;
  final Duration interval;
  final Duration expiry;
  final int port;

  final _peers = <String, Peer>{};
  final _controller = StreamController<List<Peer>>.broadcast();
  RawDatagramSocket? _socket;
  Timer? _timer;
  List<InternetAddress> _targets = [InternetAddress('255.255.255.255')];
  DateTime _targetsRefreshed = DateTime.fromMillisecondsSinceEpoch(0);

  Stream<List<Peer>> get peers => _controller.stream;
  List<Peer> get current => _sorted();

  Future<void> start() async {
    if (_socket != null) return;
    _socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, port,
        reuseAddress: true, reusePort: !Platform.isWindows && !Platform.isAndroid);
    _socket!.broadcastEnabled = true;
    _socket!.listen(_onEvent, onError: (_) {});
    _timer = Timer.periodic(interval, (_) => _tick());
    _tick();
  }

  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    _socket?.close();
    _socket = null;
  }

  /// Send our beacon right now (e.g. after changing the name).
  void announce() => _tick(expire: false);

  void _onEvent(RawSocketEvent e) {
    if (e != RawSocketEvent.read) return;
    Datagram? d;
    while ((d = _socket?.receive()) != null) {
      final b = Beacon.decode(d!.data);
      if (b == null || b.id == self().id) continue;
      final isNew = !_peers.containsKey(b.id);
      final prev = _peers[b.id];
      _peers[b.id] = Peer(b, d.address, DateTime.now());
      if (isNew) {
        // Answer directly so the other side finds us immediately, even if our
        // broadcasts don't reach it.
        _send(d.address);
      }
      if (isNew || prev!.name != b.name || prev.host != d.address.address) _emit();
    }
  }

  Future<void> _tick({bool expire = true}) async {
    if (DateTime.now().difference(_targetsRefreshed) > const Duration(seconds: 15)) {
      _targetsRefreshed = DateTime.now();
      _targets = await _broadcastTargets();
    }
    for (final t in _targets) {
      _send(t);
    }
    if (expire) {
      final now = DateTime.now();
      final before = _peers.length;
      _peers.removeWhere((_, p) => now.difference(p.lastSeen) > expiry);
      if (_peers.length != before) _emit();
    }
  }

  void _send(InternetAddress to) {
    try {
      _socket?.send(self().encode(), to, port);
    } catch (_) {
      // Network unreachable etc. - try again next tick.
    }
  }

  void _emit() => _controller.add(_sorted());

  List<Peer> _sorted() => _peers.values.toList()..sort((a, b) => a.name.compareTo(b.name));

  /// 255.255.255.255 only leaves through one adapter on Windows (often a
  /// virtual one), so also target every interface's /24 broadcast address.
  static Future<List<InternetAddress>> _broadcastTargets() async {
    final out = <InternetAddress>[InternetAddress('255.255.255.255')];
    try {
      final ifs = await NetworkInterface.list(type: InternetAddressType.IPv4);
      for (final i in ifs) {
        for (final a in i.addresses) {
          if (a.isLoopback || a.isLinkLocal) continue;
          final raw = Uint8List.fromList(a.rawAddress);
          raw[3] = 255;
          out.add(InternetAddress.fromRawAddress(raw));
        }
      }
    } catch (_) {}
    out.add(InternetAddress.loopbackIPv4); // other instances on this machine
    return out;
  }
}
