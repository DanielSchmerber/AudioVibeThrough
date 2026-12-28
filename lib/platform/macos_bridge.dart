import 'package:flutter/services.dart';

/// Wraps the Swift side (MainFlutterWindow).
class MacosBridge {
  static const _ch = MethodChannel('avt/macos');

  /// Asks for microphone access the first time, then returns the user's choice.
  static Future<bool> requestMicrophone() async => await _ch.invokeMethod<bool>('requestMicrophone') ?? false;
}
