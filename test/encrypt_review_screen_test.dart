import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latch/features/encrypt/encrypt_review_screen.dart';
import 'package:latch/shared/theme/app_theme.dart';

void main() {
  testWidgets('a very large selection keeps the Lock button on screen', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final files = [
      for (var i = 0; i < 1300; i++) '/cache/file_picker/123/photo_$i.jpg',
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: EncryptReviewScreen(
          files: files,
          passphrase: 'a strong passphrase',
          deleteOriginals: false,
        ),
      ),
    );

    expect(find.textContaining('1300 ·'), findsOneWidget);
    expect(find.textContaining('and 1297 more'), findsOneWidget);
    final lock = find.text('Lock 1300 files');
    expect(lock, findsOneWidget);
    final rect = tester.getRect(lock);
    expect(rect.top, greaterThanOrEqualTo(0));
    expect(rect.bottom, lessThanOrEqualTo(640));
  });

  testWidgets('a short selection still lists the file names', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: const EncryptReviewScreen(
          files: ['/tmp/a.txt', '/tmp/b.txt'],
          passphrase: 'a strong passphrase',
          deleteOriginals: false,
        ),
      ),
    );

    expect(find.text('2 · a.txt, b.txt'), findsOneWidget);
  });
}
