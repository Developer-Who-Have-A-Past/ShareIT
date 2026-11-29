import 'dart:io';

import 'package:flutter/services.dart';

typedef ShareHandler = Future<void> Function(List<String> paths, String? text);

/// Talks to the Android-only native code (share target + foreground service).
/// On every other platform all calls are no-ops.
class NativeBridge {
  static const MethodChannel _ch = MethodChannel('sharelan/native');
  static ShareHandler? _handler;
  static final List<Map<String, dynamic>> _pending = [];

  static Future<void> init() async {
    if (!Platform.isAndroid) return;
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'onShare') {
        final m = Map<String, dynamic>.from(call.arguments as Map);
        _pending.add(m);
        _flush();
      }
    });
    try {
      await _ch.invokeMethod('ready');
    } catch (_) {}
  }

  /// Called once the UI can show a "send to…" chooser.
  static void setShareHandler(ShareHandler h) {
    _handler = h;
    _flush();
  }

  static void _flush() {
    final h = _handler;
    if (h == null) return;
    while (_pending.isNotEmpty) {
      final m = _pending.removeAt(0);
      final paths = (m['paths'] as List?)?.cast<String>() ?? <String>[];
      h(paths, m['text'] as String?);
    }
  }

  static Future<void> startService(String text) async {
    if (!Platform.isAndroid) return;
    try {
      await _ch.invokeMethod('startService', {'text': text});
    } catch (_) {}
  }

  static Future<void> stopService() async {
    if (!Platform.isAndroid) return;
    try {
      await _ch.invokeMethod('stopService');
    } catch (_) {}
  }
}
