import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:QuizzBuilder/l10n/app_localizations.dart';
import 'package:QuizzBuilder/l10n/app_localizations_en.dart';
import 'package:QuizzBuilder/l10n/app_localizations_fr.dart';
import 'package:QuizzBuilder/providers/auth_provider.dart';
import 'package:QuizzBuilder/providers/connectivity_provider.dart';
import 'package:QuizzBuilder/providers/language_provider.dart';
import 'package:QuizzBuilder/ui/settings_screen.dart';

import 'support/duel_test_support.dart';
import 'support/error_text_support.dart';

/// Settings: a link that cannot be opened is said in the app language.
final _en = AppLocalizationsEn();
final _fr = AppLocalizationsFr();

const _websiteFailed = {
  'en': 'Unable to open website on this device.',
  'fr': "Impossible d'ouvrir le site sur cet appareil.",
};
const _emailFailed = {
  'en': 'No email app is available on this device.',
  'fr': "Aucune application de messagerie n'est disponible sur cet appareil.",
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.flutter.io/url_launcher');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  var attempts = <String>[];

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    attempts = [];
  });

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('the validated texts', () {
    for (final l in <AppLocalizations>[_en, _fr]) {
      expect(l.linkOpenWebsiteFailed, _websiteFailed[l.localeName]);
      expect(l.linkOpenEmailFailed, _emailFailed[l.localeName]);
    }
  });

  // The two ways an opening fails: the platform says no, or throws.
  final refusals = <String, Object? Function()>{
    'refused': () => false,
    'throwing': () => throw PlatformException(code: 'no_handler'),
  };

  final links =
      <
        String,
        (String Function(AppLocalizations), Map<String, String>, String)
      >{
        'website': (
          (l) => l.localeName == 'en'
              ? 'www.quizzbuilder.fr/en'
              : 'www.quizzbuilder.fr',
          _websiteFailed,
          'https://www.quizzbuilder.fr',
        ),
        'privacy policy': (
          (l) => l.privacyPolicy,
          _websiteFailed,
          'https://www.quizzbuilder.fr',
        ),
        'e-mail': (
          (l) => 'admin@ndsh-software.fr',
          _emailFailed,
          'mailto:admin@ndsh-software.fr',
        ),
      };

  for (final link in links.entries) {
    for (final refusal in refusals.entries) {
      for (final l in <AppLocalizations>[_en, _fr]) {
        testWidgets('${link.key}, ${refusal.key}, ${l.localeName}', (
          tester,
        ) async {
          messenger.setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'launch') {
              attempts.add((call.arguments as Map)['url'] as String);
            }
            return refusal.value();
          });
          // Wide enough for the test font, which is wider than a real one.
          tester.view.physicalSize = const Size(1000, 2000);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          final (label, expected, urlStart) = link.value;

          await http.runWithClient(() async {
            await tester.pumpWidget(
              MultiProvider(
                providers: [
                  ChangeNotifierProvider<AuthProvider>.value(
                    value: FakeAuthProvider(),
                  ),
                  ChangeNotifierProvider<ConnectivityProvider>.value(
                    value: FakeConnectivity(),
                  ),
                  ChangeNotifierProvider<LanguageProvider>.value(
                    value: LanguageProvider(),
                  ),
                ],
                child: localizedApp(
                  const SettingsScreen(),
                  locale: l.localeName,
                ),
              ),
            );
            await pumpFor(tester, const Duration(seconds: 1));
            await tester.ensureVisible(find.text(label(l)));
            await tester.tap(find.text(label(l)));
            await pumpFor(tester, const Duration(seconds: 1));

            expect(attempts, isNotEmpty);
            expect(attempts.first, startsWith(urlStart));
            expect(
              find.descendant(
                of: find.byType(SnackBar),
                matching: find.text(expected[l.localeName]!),
              ),
              findsOneWidget,
            );
            if (l.localeName == 'fr') {
              expect(find.text(_websiteFailed['en']!), findsNothing);
              expect(find.text(_emailFailed['en']!), findsNothing);
            }
            await tester.pumpWidget(const SizedBox());
          }, () => MockClient((request) async => http.Response('{}', 503)));
        });
      }
    }
  }
}
