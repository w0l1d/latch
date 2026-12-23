import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latch/core/output_plan.dart';
import 'package:latch/features/decrypt/decrypt_success_screen.dart';
import 'package:latch/features/encrypt/encrypt_options_screen.dart';
import 'package:latch/features/encrypt/encrypt_success_screen.dart';
import 'package:latch/features/onboarding/how_it_works_screen.dart';
import 'package:latch/features/onboarding/loss_moment_screen.dart';
import 'package:latch/features/onboarding/ready_screen.dart';
import 'package:latch/features/onboarding/welcome_screen.dart';
import 'package:latch/features/settings/add_recipient_screen.dart';
import 'package:latch/features/settings/change_passphrase_screen.dart';
import 'package:latch/features/settings/secure_delete_screen.dart';
import 'package:latch/shared/widgets/latch_scroll_body.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Full-height screens built around a `Column` with `Spacer`s must not throw
/// a `RenderFlex` overflow when the phone is rotated to landscape.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  final screens = <(String, Widget)>[
    ('welcome', const WelcomeScreen()),
    ('how it works', const HowItWorksScreen()),
    ('loss moment', const LossMomentScreen()),
    ('ready', const ReadyScreen()),
    (
      'encrypt options',
      const EncryptOptionsScreen(
        files: ['/tmp/a.txt'],
        passphrase: 'pw',
        platformIsAndroid: true,
      ),
    ),
    ('change passphrase', const ChangePassphraseScreen()),
    ('secure delete', const SecureDeleteScreen()),
    ('add recipient', const AddRecipientScreen()),
    (
      'encrypt success',
      const EncryptSuccessScreen(outputs: [RelocatedOutput('/tmp/a.latch')]),
    ),
    (
      'decrypt success',
      const DecryptSuccessScreen(outputs: [RelocatedOutput('/tmp/a.txt')]),
    ),
  ];

  for (final (name, screen) in screens) {
    testWidgets('$name screen does not overflow in landscape', (tester) async {
      tester.view.physicalSize = const Size(2340, 1080);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(MaterialApp(home: screen));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(LatchScrollBody), findsOneWidget);
    });
  }
}
