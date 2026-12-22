import 'package:flutter/services.dart';

/// Android foreground-job bridge: keeps a batch running (and reachable) when
/// the app is backgrounded or swiped away, with an ongoing notification that
/// returns to the progress screen. Everywhere else this is a quiet no-op.
class BackgroundJob {
  static const _channel = MethodChannel('latch/background');

  static Future<void> start({
    required String title,
    required String text,
    int? percent,
  }) =>
      _send('start', {'title': title, 'text': text, 'progress': percent ?? -1});

  static Future<void> update({
    required String title,
    required String text,
    int? percent,
  }) => _send('update', {
    'title': title,
    'text': text,
    'progress': percent ?? -1,
  });

  static Future<void> stop({String? finishedTitle, String? finishedText}) =>
      _send('stop', {
        'finishedTitle': finishedTitle,
        'finishedText': finishedText,
      });

  static Future<void> _send(String method, Map<String, Object?> args) async {
    try {
      await _channel.invokeMethod<void>(method, args);
    } on MissingPluginException {
      // Not Android, or a test without the bridge.
    } on PlatformException {
      // A notification failure must never take the batch down with it.
    }
  }
}
