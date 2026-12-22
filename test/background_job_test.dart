import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latch/core/background_job.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('start, update and stop reach the Android bridge', () async {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('latch/background'), (
          call,
        ) async {
          calls.add(call);
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('latch/background'),
            null,
          ),
    );

    await BackgroundJob.start(title: 'Locking files', text: 'Preparing…');
    await BackgroundJob.update(
      title: 'Locking files',
      text: '3 of 10',
      percent: 30,
    );
    await BackgroundJob.stop(
      finishedTitle: 'Locking finished',
      finishedText: '10 files locked',
    );

    expect(calls.map((c) => c.method), ['start', 'update', 'stop']);
    expect(calls[0].arguments, {
      'title': 'Locking files',
      'text': 'Preparing…',
      'progress': -1,
    });
    expect(calls[1].arguments, {
      'title': 'Locking files',
      'text': '3 of 10',
      'progress': 30,
    });
    expect(calls[2].arguments, {
      'finishedTitle': 'Locking finished',
      'finishedText': '10 files locked',
    });
  });

  test('a missing bridge or a platform error is swallowed', () async {
    await BackgroundJob.update(title: 'Locking files', text: '1 of 2');

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('latch/background'), (
          call,
        ) async {
          throw PlatformException(code: 'background_error');
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('latch/background'),
            null,
          ),
    );

    await BackgroundJob.stop();
  });
}
