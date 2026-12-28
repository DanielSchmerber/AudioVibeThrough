import 'dart:io';
import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

import 'net/protocol.dart';

/// Persistent settings. Set the AVT_PROFILE environment variable to run a
/// second instance with separate settings on the same PC (for testing).
class Settings {
  Settings._(this._p, this._prefix);

  final SharedPreferences _p;
  final String _prefix;

  static Future<Settings> load() async {
    final p = await SharedPreferences.getInstance();
    final profile = Platform.environment['AVT_PROFILE'] ?? '';
    final s = Settings._(p, profile.isEmpty ? 'avt.' : 'avt.$profile.');
    if (s._str('nodeId') == null) {
      final r = Random.secure();
      await s._set('nodeId', List.generate(16, (_) => r.nextInt(16).toRadixString(16)).join());
    }
    return s;
  }

  String? _str(String k) => _p.getString('$_prefix$k');
  Future<void> _set(String k, Object? v) async {
    final key = '$_prefix$k';
    if (v == null) {
      await _p.remove(key);
    } else if (v is String) {
      await _p.setString(key, v);
    } else if (v is bool) {
      await _p.setBool(key, v);
    } else if (v is int) {
      await _p.setInt(key, v);
    } else if (v is double) {
      await _p.setDouble(key, v);
    }
  }

  String get nodeId => _str('nodeId')!;

  String? get deviceName => _str('deviceName');
  set deviceName(String? v) => _set('deviceName', v);

  NodeRole get role {
    if (Platform.isAndroid) return NodeRole.client;
    final r = _str('role');
    return r == null ? NodeRole.host : NodeRole.values.byName(r);
  }

  set role(NodeRole v) => _set('role', v.name);

  // Host: which output to capture, which output feeds the virtual mic.
  String get soundSourceId => _str('soundSourceId') ?? '';
  set soundSourceId(String v) => _set('soundSourceId', v);
  String? get micSinkId => _str('micSinkId');
  set micSinkId(String? v) => _set('micSinkId', v);

  // Client: where PC sound plays, which mic is sent.
  String get outputId => _str('outputId') ?? '';
  set outputId(String v) => _set('outputId', v);
  String get inputId => _str('inputId') ?? '';
  set inputId(String v) => _set('inputId', v);

  /// Android input preset index (see InputPreset).
  int get micPreset => _p.getInt('${_prefix}micPreset') ?? 1;
  set micPreset(int v) => _set('micPreset', v);

  /// Play received sound as "voice call" audio (needed for some BT headsets).
  bool get voiceUsage => _p.getBool('${_prefix}voiceUsage') ?? false;
  set voiceUsage(bool v) => _set('voiceUsage', v);

  int get bufferMs => _p.getInt('${_prefix}bufferMs') ?? 40;
  set bufferMs(int v) => _set('bufferMs', v);

  double get soundVolume => _p.getDouble('${_prefix}soundVolume') ?? 1.0;
  set soundVolume(double v) => _set('soundVolume', v);
  double get micVolume => _p.getDouble('${_prefix}micVolume') ?? 1.0;
  set micVolume(double v) => _set('micVolume', v);

  bool get autoReconnect => _p.getBool('${_prefix}autoReconnect') ?? true;
  set autoReconnect(bool v) => _set('autoReconnect', v);

  bool get startMinimized => _p.getBool('${_prefix}startMinimized') ?? false;
  set startMinimized(bool v) => _set('startMinimized', v);
  bool get closeToTray => _p.getBool('${_prefix}closeToTray') ?? true;
  set closeToTray(bool v) => _set('closeToTray', v);

  // Last session, for auto-reconnect.
  String? get lastPeerId => _str('lastPeerId');
  String? get lastPeerName => _str('lastPeerName');
  String? get lastPeerHost => _str('lastPeerHost');
  int? get lastPeerPort => _p.getInt('${_prefix}lastPeerPort');
  Set<StreamKind> get lastWanted => {
        for (final n in (_p.getStringList('${_prefix}lastWanted') ?? const <String>[]))
          if (StreamKind.values.asNameMap()[n] case final k?) k,
      };

  Future<void> rememberPeer(String id, String name, String host, int port, Set<StreamKind> wanted) async {
    await _set('lastPeerId', id);
    await _set('lastPeerName', name);
    await _set('lastPeerHost', host);
    await _set('lastPeerPort', port);
    await _p.setStringList('${_prefix}lastWanted', [for (final k in wanted) k.name]);
  }

  Future<void> forgetPeer() async {
    await _set('lastPeerId', null);
    await _set('lastPeerName', null);
    await _set('lastPeerHost', null);
    await _set('lastPeerPort', null);
  }
}
