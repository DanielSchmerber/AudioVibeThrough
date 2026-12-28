import 'dart:convert';

const appTag = 'avt';
const protocolVersion = 1;
const discoveryPort = 47800;
const defaultControlPort = 47801;

/// Stream kinds. `sound` flows host -> client (PC audio to tablet),
/// `mic` flows client -> host (tablet mic into the PC's virtual mic).
enum StreamKind { sound, mic }

/// What a node does in a session. Hosts share system sound and receive
/// microphones; clients play sound and send their microphone.
enum NodeRole { host, client }

extension StreamKindRole on StreamKind {
  /// Whether a node with [role] is the audio source (sender) for this kind.
  bool isSourceFor(NodeRole role) =>
      this == StreamKind.sound ? role == NodeRole.host : role == NodeRole.client;

  int get channels => this == StreamKind.sound ? 2 : 1;
}

/// UDP discovery beacon.
class Beacon {
  final String id;
  final String name;
  final String platform;
  final NodeRole role;
  final int controlPort;
  final int version;

  const Beacon({
    required this.id,
    required this.name,
    required this.platform,
    required this.role,
    required this.controlPort,
    this.version = protocolVersion,
  });

  List<int> encode() => utf8.encode(jsonEncode({
        'app': appTag,
        'v': version,
        'id': id,
        'name': name,
        'platform': platform,
        'role': role.name,
        'port': controlPort,
      }));

  static Beacon? decode(List<int> data) {
    try {
      final m = jsonDecode(utf8.decode(data));
      if (m is! Map || m['app'] != appTag) return null;
      return Beacon(
        id: m['id'] as String,
        name: m['name'] as String,
        platform: m['platform'] as String? ?? 'unknown',
        role: NodeRole.values.byName(m['role'] as String? ?? 'host'),
        controlPort: m['port'] as int,
        version: m['v'] as int? ?? 0,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Control messages are newline-delimited JSON objects with a `t` field:
///   hello  {id, name, platform, role, v}
///   ping / pong
///   open   {kind, port?}   ask the peer to start its end of a stream.
///                          `port` is set when the requester is the sink
///                          (it already listens there).
///   opened {kind, port?}   reply; `port` set when the replier is the sink.
///   close  {kind}          either side stops a stream.
///   error  {kind?, msg}
class Msg {
  static String encode(Map<String, Object?> m) => '${jsonEncode(m)}\n';

  static Map<String, dynamic>? decode(String line) {
    try {
      final m = jsonDecode(line);
      return m is Map<String, dynamic> && m['t'] is String ? m : null;
    } catch (_) {
      return null;
    }
  }
}
