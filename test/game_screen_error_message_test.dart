import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:QuizzBuilder/l10n/app_localizations.dart';
import 'package:QuizzBuilder/l10n/app_localizations_en.dart';
import 'package:QuizzBuilder/l10n/app_localizations_fr.dart';
import 'package:QuizzBuilder/models/question.dart';
import 'package:QuizzBuilder/providers/auth_provider.dart';
import 'package:QuizzBuilder/providers/catalog_provider.dart';
import 'package:QuizzBuilder/providers/connectivity_provider.dart';
import 'package:QuizzBuilder/providers/quizz_builder_provider.dart';
import 'package:QuizzBuilder/services/api_exception.dart';
import 'package:QuizzBuilder/services/auth_service.dart';
import 'package:QuizzBuilder/ui/game_screen_multiplayer.dart';
import 'package:QuizzBuilder/ui/game_screen_solo.dart';

import 'support/duel_test_support.dart';
import 'support/error_text_support.dart';

/// Solo and multiplayer game screens: when nothing can be played, the screen
/// shows the translated message alone, with no "error loading themes" prefix.
final _en = AppLocalizationsEn();
final _fr = AppLocalizationsFr();

class _FailingCatalog extends CatalogProvider {
  _FailingCatalog(AuthService auth, this.failure) : super(authService: auth);

  final Object failure;

  @override
  Future<List<Question>> loadQuestionsByThemes(List<int> themeIds) async =>
      throw failure;
}

class _Builder extends QuizzBuilderProvider {
  _Builder(AuthService auth) : super(authService: auth);

  @override
  Set<int> get selectedThemeIds => {1};
}

const _solo = GameScreenSolo(questionCount: 2, difficulties: ['easy']);
const _daily = GameScreenSolo(
  questionCount: 2,
  difficulties: ['easy'],
  gameMode: 'daily',
);
const _multiplayer = GameScreenMultiplayer(
  playerCount: 2,
  questionCount: 2,
  difficulties: ['easy'],
);

typedef _Case = ({
  Widget screen,
  Object failure,
  bool online,
  String Function(AppLocalizations) message,
});

final _cases = <String, _Case>{
  'solo, a failure': (
    screen: _solo,
    failure: StateError('database'),
    online: true,
    message: (l) => l.errorGenericTryAgain,
  ),
  'solo, a rate limit': (
    screen: _solo,
    failure: const ApiException('refused', statusCode: 429),
    online: true,
    message: (l) => l.errorTooManyRequests,
  ),
  'solo, offline': (
    screen: _solo,
    failure: StateError('database'),
    online: false,
    message: (l) => l.offlineDownloadUnavailable,
  ),
  'daily challenge already played': (
    screen: _daily,
    failure: StateError('unused'),
    online: true,
    message: (l) => l.dailyAlreadyCompletedToday,
  ),
  'daily challenge offline': (
    screen: _daily,
    failure: StateError('unused'),
    online: false,
    message: (l) => l.dailyChallengeOfflineUnavailable,
  ),
  'multiplayer, a failure': (
    screen: _multiplayer,
    failure: StateError('database'),
    online: true,
    message: (l) => l.errorGenericTryAgain,
  ),
  'multiplayer, a rate limit': (
    screen: _multiplayer,
    failure: const ApiException('refused', statusCode: 429),
    online: true,
    message: (l) => l.errorTooManyRequests,
  ),
  'multiplayer, offline': (
    screen: _multiplayer,
    failure: StateError('database'),
    online: false,
    message: (l) => l.offlineDownloadUnavailable,
  ),
};

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      'access_token': 'access-1',
      'refresh_token': 'refresh-1',
    });
  });

  for (final entry in _cases.entries) {
    for (final l in <AppLocalizations>[_en, _fr]) {
      testWidgets('${entry.key}, ${l.localeName}: the message alone', (
        tester,
      ) async {
        tester.view.physicalSize = const Size(800, 2000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final auth = AuthService();
        await auth.initialize();
        final c = entry.value;
        await http.runWithClient(
          () async {
            await tester.pumpWidget(
              MultiProvider(
                providers: [
                  ChangeNotifierProvider<CatalogProvider>.value(
                    value: _FailingCatalog(auth, c.failure),
                  ),
                  ChangeNotifierProvider<QuizzBuilderProvider>.value(
                    value: _Builder(auth),
                  ),
                  ChangeNotifierProvider<ConnectivityProvider>.value(
                    value: FakeConnectivity(online: c.online),
                  ),
                  ChangeNotifierProvider<AuthProvider>.value(
                    value: AuthProvider(authService: auth),
                  ),
                ],
                child: localizedApp(c.screen, locale: l.localeName),
              ),
            );
            await pumpFor(tester, const Duration(seconds: 1));

            expect(find.text(c.message(l)), findsOneWidget);
            expect(find.textContaining(l.errorLoadingThemes), findsNothing);
            // The rest of the screen is as it was.
            expect(find.byIcon(Icons.error_outline), findsOneWidget);
            expect(
              find.widgetWithText(ElevatedButton, l.goBack),
              findsOneWidget,
            );
            expectNoRawError(tester);
            await tester.pumpWidget(const SizedBox());
          },
          () => MockClient((request) async {
            if (!c.online) throw http.ClientException('offline');
            return http.Response(jsonEncode({'can_play_today': false}), 200);
          }),
        );
      });
    }
  }
}
