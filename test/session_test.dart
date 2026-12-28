import 'dart:async';

import 'package:audiovibethrough/audio/audio_backend.dart';
import 'package:audiovibethrough/net/control.dart';
import 'package:audiovibethrough/net/protocol.dart';
import 'package:audiovibethrough/session.dart';
import 'package:ave_engine/ave_engine.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeAudio implements AudioBackend {
  FakeAudio(this.name);
  final String name;
  int _next = 0;
  final sources = <int, (StreamKind, String, int)>{};
  final sinks = <int, (StreamKind, int)>{};
  final stopped = <int>[];
  int sourceStarts = 0, sinkStarts = 0, setDests = 0;

  @override
  Future<int> startSource(StreamKind kind, String host, int port) async {
    sourceStarts++;
    final h = _next++;
    sources[h] = (kind, host, port);
    return h;
  }

  @override
  Future<int> startSink(StreamKind kind) async {
    sinkStarts++;
    final h = _next++;
    sinks[h] = (kind, 40000 + h + (name == 'host' ? 100 : 0));
    return h;
  }

  @override
  int sinkPort(int handle) => sinks[handle]!.$2;

  @override
  void setDest(int handle, String host, int port) {
    setDests++;
    final s = sources[handle]!;
    sources[handle] = (s.$1, host, port);
  }

  @override
  void stop(int handle) {
    stopped.add(handle);
    sources.remove(handle);
    sinks.remove(handle);
  }

  @override
  StreamStats stats(int handle) => const StreamStats(msSincePacket: 5);
}

Map<String, Object?> hello(String id, NodeRole role) =>
    {'t': 'hello', 'id': id, 'name': id, 'platform': 'test', 'role': role.name, 'v': protocolVersion};

Future<void> until(bool Function() cond, {Duration timeout = const Duration(seconds: 5)}) async {
  final end = DateTime.now().add(timeout);
  while (!cond()) {
    if (DateTime.now().isAfter(end)) throw TimeoutException('condition not met');
    await Future.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  group('protocol', () {
    test('beacon roundtrip', () {
      const b = Beacon(id: 'abc', name: 'PC', platform: 'windows', role: NodeRole.host, controlPort: 47801);
      final d = Beacon.decode(b.encode())!;
      expect(d.id, 'abc');
      expect(d.role, NodeRole.host);
      expect(d.controlPort, 47801);
    });

    test('foreign packets are ignored', () {
      expect(Beacon.decode('hello'.codeUnits), isNull);
      expect(Beacon.decode('{"app":"other"}'.codeUnits), isNull);
      expect(Msg.decode('not json'), isNull);
      expect(Msg.decode('{"t":"ping"}'), {'t': 'ping'});
    });

    test('roles decide stream direction', () {
      expect(StreamKind.sound.isSourceFor(NodeRole.host), isTrue);
      expect(StreamKind.sound.isSourceFor(NodeRole.client), isFalse);
      expect(StreamKind.mic.isSourceFor(NodeRole.client), isTrue);
      expect(StreamKind.mic.isSourceFor(NodeRole.host), isFalse);
    });
  });

  group('session', () {
    late ControlServer server;
    late FakeAudio hostAudio, clientAudio;
    Session? hostSession;
    late Session client;
    late StreamSubscription sub;
    final hostConns = <ControlConnection>[];

    setUp(() async {
      server = ControlServer();
      await server.start();
      hostAudio = FakeAudio('host');
      clientAudio = FakeAudio('client');
      hostSession = null;
      hostConns.clear();
      // Minimal version of AppState._onIncoming.
      sub = server.incoming.listen((c) async {
        hostConns.add(c);
        final h = await c.messages.first;
        hostSession ??= Session(
          peerId: h['id'] as String,
          peerName: h['name'] as String,
          peerHost: c.remoteHost,
          peerPort: 0,
          initiator: false,
          myRole: NodeRole.host,
          audio: hostAudio,
          hello: () => hello('host', NodeRole.host),
        );
        hostSession!.attach(c, peerHello: h);
      });
      client = Session(
        peerId: 'host',
        peerName: 'host',
        peerHost: '127.0.0.1',
        peerPort: server.port,
        initiator: true,
        myRole: NodeRole.client,
        audio: clientAudio,
        hello: () => hello('client', NodeRole.client),
      );
    });

    tearDown(() async {
      client.close();
      hostSession?.close(notifyPeer: false);
      await sub.cancel();
      await server.stop();
    });

    test('client opens sound and mic, endpoints are wired up', () async {
      client.wanted.addAll(StreamKind.values);
      await client.start();
      await until(() =>
          client.status[StreamKind.sound] == StreamStatus.on && client.status[StreamKind.mic] == StreamStatus.on);

      // Host captures sound and sends it to the client's sink port.
      final hostSrc = hostAudio.sources.values.single;
      final clientSink = clientAudio.sinks.values.single;
      expect(hostSrc.$1, StreamKind.sound);
      expect(hostSrc.$3, clientSink.$2);

      // Client sends its mic to the host's sink port.
      await until(() => clientAudio.sources.isNotEmpty);
      final clientSrc = clientAudio.sources.values.single;
      final hostSink = hostAudio.sinks.values.single;
      expect(clientSrc.$1, StreamKind.mic);
      expect(clientSrc.$3, hostSink.$2);
      expect(hostSession!.status[StreamKind.mic], StreamStatus.on);
    });

    test('closing a stream stops both ends', () async {
      client.wanted.add(StreamKind.sound);
      await client.start();
      await until(() => client.status[StreamKind.sound] == StreamStatus.on && hostAudio.sources.isNotEmpty);
      client.closeStream(StreamKind.sound);
      await until(() => hostAudio.sources.isEmpty);
      expect(clientAudio.sinks, isEmpty);
      expect(hostSession!.status[StreamKind.sound], StreamStatus.off);
    });

    test('host can start a stream too', () async {
      await client.start();
      await until(() => hostSession?.isConnected == true && client.isConnected);
      await hostSession!.open(StreamKind.sound);
      await until(() => hostAudio.sources.isNotEmpty);
      expect(hostAudio.sources.values.single.$3, clientAudio.sinks.values.single.$2);
      expect(client.wanted, contains(StreamKind.sound));
    });

    test('reconnect after network drop reuses running audio', () async {
      client.wanted.addAll(StreamKind.values);
      await client.start();
      await until(() =>
          client.status[StreamKind.sound] == StreamStatus.on &&
          client.status[StreamKind.mic] == StreamStatus.on &&
          clientAudio.sources.isNotEmpty);
      final hostStarts = hostAudio.sourceStarts + hostAudio.sinkStarts;
      final clientStarts = clientAudio.sourceStarts + clientAudio.sinkStarts;

      // Simulate a dropped connection.
      hostConns.last.close();
      await until(() => client.state == SessionState.reconnecting || hostConns.length > 1);
      await until(() => hostConns.length > 1 && client.isConnected);
      await until(() =>
          client.status[StreamKind.sound] == StreamStatus.on && client.status[StreamKind.mic] == StreamStatus.on);

      expect(client.reconnects, 1);
      // No audio device was re-opened on either side.
      expect(hostAudio.sourceStarts + hostAudio.sinkStarts, hostStarts);
      expect(clientAudio.sourceStarts + clientAudio.sinkStarts, clientStarts);
      expect(hostAudio.stopped, isEmpty);
      expect(clientAudio.stopped, isEmpty);
      expect(hostAudio.setDests, greaterThan(0));
    });

    test('peer quitting keeps the client reconnecting', () async {
      client.wanted.add(StreamKind.sound);
      await client.start();
      await until(() => client.status[StreamKind.sound] == StreamStatus.on);
      hostSession!.close(quitting: true);
      await until(() => client.state == SessionState.reconnecting || client.reconnects > 0);
      expect(client.state, isNot(SessionState.closed));
      expect(clientAudio.sinks, isNotEmpty, reason: 'local receiver keeps running for a fast resume');
    });

    test('incompatible request is reported, not crashing', () async {
      // A peer asking the host to receive "sound" (wrong direction).
      final raw = await ControlConnection.connect('127.0.0.1', server.port);
      raw.send(hello('weird', NodeRole.host));
      await Future.delayed(const Duration(milliseconds: 100));
      raw.send({'t': 'open', 'kind': 'sound'}); // host cannot be a sound sink
      final reply = await raw.messages.firstWhere((m) => m['t'] == 'error');
      expect(reply['kind'], 'sound');
      raw.close();
    });
  });
}
