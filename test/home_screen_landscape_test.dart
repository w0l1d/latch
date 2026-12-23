import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latch/features/home/home_screen.dart';
import 'package:latch/shared/widgets/latch_button.dart';

/// The home screen's column cannot shed height on its own: a phone rotated to
/// landscape gives it about 360 logical pixels and it overflowed by 62 px.
/// The body must scroll instead while retaining the portrait layout.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('home screen does not overflow in landscape', (tester) async {
    tester.view.physicalSize = const Size(2340, 1080);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byType(Scrollable), findsWidgets);

    // The primary actions are not merely present in the tree while clipped
    // off-screen: scrolling must bring both into the viewport.
    await tester.ensureVisible(find.text('Decrypt a file'));
    await tester.pumpAndSettle();
    expect(find.text('Decrypt a file').hitTestable(), findsOneWidget);
    expect(find.text('Encrypt files').hitTestable(), findsOneWidget);
  });

  testWidgets('home screen keeps the button pinned in portrait', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    final button = tester.getRect(find.byType(LatchSecondaryButton));
    final bottomGap = tester.view.physicalSize.height / 3.0 - button.bottom;
    expect(bottomGap, lessThan(60));
  });
}
