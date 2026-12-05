import 'dart:convert';
import 'dart:io';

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
import 'package:QuizzBuilder/providers/duel_provider.dart';
import 'package:QuizzBuilder/providers/quizz_builder_provider.dart';
import 'package:QuizzBuilder/services/auth_service.dart';
import 'package:QuizzBuilder/ui/game_screen_multiplayer.dart';
import 'package:QuizzBuilder/ui/game_screen_solo.dart';
import 'package:QuizzBuilder/ui/premium_theme_unlock_screen.dart';

import 'support/duel_test_support.dart';
import 'support/error_text_support.dart';
import 'support/theme_unlock_support.dart';

/// Question report and theme unlock screens: a failure is read in the app
/// language, never as raw text.
final _en = AppLocalizationsEn();
final _fr = AppLocalizationsFr();

class _Catalog extends CatalogProvider {
  _Catalog(AuthService auth) : super(authService: auth);

  @override
  Future<List<Question>> loadQuestionsByThemes(List<int> themeIds) async => [
    for (var i = 0; i < 4; i++)
      Question(
        id: i + 1,
        theme: 1,
        questionEn: 'Question',
        questionFr: 'Question',
        answer1En: 'first',
        answer1Fr: 'first',
        answer2En: 'second',
        answer2Fr: 'second',
        answer3En: 'third',
        answer3Fr: 'third',
        answer4En: 'fourth',
        answer4Fr: 'fourth',
        correctAnswer: 1,
        difficulty: 'easy',
        verificationReason: null,
        sourceUrl: null,
      ),
  ];
}

class _Builder extends QuizzBuilderProvider {
  _Builder(AuthService auth) : super(authService: auth);

  @override
  Set<int> get selectedThemeIds => {1};
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      'access_token': 'access-1',
      'refresh_token': 'refresh-1',
    });
  });

  final screens = <String, Widget>{
    'solo': const GameScreenSolo(questionCount: 2, difficulties: ['easy']),
    'multiplayer': const GameScreenMultiplayer(
      playerCount: 2,
      questionCount: 2,
      difficulties: ['easy'],
    ),
  };

  final failures =
      <
        String,
        (http.Response Function(), int, String Function(AppLocalizations))
      >{
        'a question the server does not know': (
          () => http.Response(
            jsonEncode({'error': 'Question not found or inactive'}),
            404,
          ),
          503,
          (l) => l.errorGenericTryAgain,
        ),
        'a refused session': (
          () => http.Response(
            '{"error": {"code": "token_not_valid", "message": "x"}}',
            401,
          ),
          401,
          (l) => l.errorSessionExpired,
        ),
        'a rate limit': (
          () => http.Response('{}', 429),
          503,
          (l) => l.errorTooManyRequests,
        ),
        'no network': (
          () => throw const SocketException('down'),
          503,
          (l) => l.errorNetwork,
        ),
      };

  for (final screen in screens.entries) {
    for (final failure in failures.entries) {
      for (final l in <AppLocalizations>[_en, _fr]) {
        testWidgets('${screen.key} report, ${failure.key}, ${l.localeName}', (
          tester,
        ) async {
          tester.view.physicalSize = const Size(800, 2000);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          final auth = AuthService();
          await auth.initialize();
          final (flag, refreshStatus, message) = failure.value;
          await http.runWithClient(
            () async {
              await tester.pumpWidget(
                MultiProvider(
                  providers: [
                    ChangeNotifierProvider<CatalogProvider>.value(
                      value: _Catalog(auth),
                    ),
                    ChangeNotifierProvider<QuizzBuilderProvider>.value(
                      value: _Builder(auth),
                    ),
                    ChangeNotifierProvider<ConnectivityProvider>.value(
                      value: FakeConnectivity(),
                    ),
                    ChangeNotifierProvider<AuthProvider>.value(
                      value: AuthProvider(authService: auth),
                    ),
                  ],
                  child: localizedApp(screen.value, locale: l.localeName),
                ),
              );
              await pumpFor(tester, const Duration(seconds: 1));
              await tester.tap(find.text('first'));
              await pumpFor(tester, const Duration(milliseconds: 300));
              await tester.ensureVisible(find.text(l.reportError));
              await tester.tap(find.text(l.reportError));
              await pumpFor(tester, const Duration(seconds: 1));
              expect(
                find.descendant(
                  of: find.byType(SnackBar),
                  matching: find.text(l.failedToReportError(message(l))),
                ),
                findsOneWidget,
              );
              expectNoRawError(tester);
              await tester.pumpWidget(const SizedBox());
            },
            () => MockClient((request) async {
              if (request.url.path.endsWith('/auth/refresh/')) {
                return http.Response('{}', refreshStatus);
              }
              return flag();
            }),
          );
        });
      }
    }
  }

  for (final entry in <String, (http.Response Function(), String)>{
    'a server error': (
      () => http.Response('<html></html>', 500),
      _en.errorServerUnavailable,
    ),
    'a rate limit': (() => http.Response('{}', 429), _en.errorTooManyRequests),
    'no network': (() => throw const SocketException('down'), _en.errorNetwork),
  }.entries) {
    testWidgets('unlock screen loading, ${entry.key}', (tester) async {
      final builder = FakeCreditBuilder(FakeCreditStore());
      await http.runWithClient(() async {
        await tester.pumpWidget(
          creditStoreShell(
            builder: builder,
            catalog: FakeCreditCatalog(),
            child: duelApp(
              duel: DuelProvider(
                service: FakeDuelServer((_) => jsonResponse(404, null)).service,
              ),
              home: const PremiumThemeUnlockScreen(),
            ),
          ),
        );
        await pumpFor(tester, const Duration(seconds: 1));
        expect(find.text(entry.value.$2), findsOneWidget);
        expect(find.text(_en.retry), findsOneWidget);
        expectNoRawError(tester);
        await tester.pumpWidget(const SizedBox());
      }, () => MockClient((request) async => entry.value.$1()));
    });
  }
}
