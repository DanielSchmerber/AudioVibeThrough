import 'package:ave_engine/ave_engine.dart';

import '../net/protocol.dart';

/// What a session needs from the audio side. The real implementation picks
/// devices from the user's settings; tests use a fake.
abstract class AudioBackend {
  /// Start capturing for [kind] and send to [host]:[port]. Returns a handle.
  Future<int> startSource(StreamKind kind, String host, int port);

  /// Start a receiver for [kind] on any free port. Returns a handle.
  Future<int> startSink(StreamKind kind);

  int sinkPort(int handle);
  void setDest(int handle, String host, int port);
  void stop(int handle);
  StreamStats stats(int handle);
}
