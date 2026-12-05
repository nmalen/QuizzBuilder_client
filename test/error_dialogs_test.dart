import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:QuizzBuilder/l10n/app_localizations_en.dart';
import 'package:QuizzBuilder/l10n/app_localizations_fr.dart';
import 'package:QuizzBuilder/models/category.dart';
import 'package:QuizzBuilder/models/theme.dart' as theme_model;
import 'package:QuizzBuilder/providers/auth_provider.dart';
import 'package:QuizzBuilder/providers/catalog_provider.dart';
import 'package:QuizzBuilder/providers/connectivity_provider.dart';
import 'package:QuizzBuilder/providers/invitation_link_provider.dart';
import 'package:QuizzBuilder/providers/language_provider.dart';
import 'package:QuizzBuilder/providers/quizz_builder_provider.dart';
import 'package:QuizzBuilder/services/api_exception.dart';
import 'package:QuizzBuilder/services/auth_service.dart';
import 'package:QuizzBuilder/ui/auth_screen.dart';
import 'package:QuizzBuilder/ui/game_mode_screen.dart';
import 'package:QuizzBuilder/ui/selected_themes_screen.dart';

import 'support/duel_test_support.dart';
import 'support/error_text_support.dart';

/// Failures told in dialogs and snack bars: the unlock from the theme
/// selection, a refused session, and the sign-in screen when it stays mounted
/// (it was pushed, so no router replaces it).
final _en = AppLocalizationsEn();
final _fr = AppLocalizationsFr();

class _Catalog extends CatalogProvider {
  _Catalog(AuthService auth, this.list) : super(authService: auth);

  final List<theme_model.Theme> list;
  List<theme_model.Theme> _shown = [];

  @override
  List<theme_model.Theme> get themes => _shown;

  @override
  Future<void> loadThemesByCategories(List<int> categoryIds) async {
    _shown = list;
    notifyListeners();
  }

  @override
  Future<void> loadCategories() async {}
}

class _LockedBuilder extends QuizzBuilderProvider {
  _LockedBuilder(AuthService auth, this.refusal) : super(authService: auth);

  final Object refusal;

  @override
  int get creditBalance => 2;

  @override
  Future<void> refreshThemeAccess() async {}

  @override
  void syncThemesWithSelectedCategories(List<theme_model.Theme> allThemes) {}

  @override
  bool isThemeEntitled(theme_model.Theme theme) => false;

  @override
  Future<int> unlockThemeWithCredit(
    theme_model.Theme theme, {
    String? origin,
  }) async => throw refusal;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      'access_token': 'access-1',
      'refresh_token': 'refresh-1',
    });
  });

  for (final entry in <String, (Object, String)>{
    'already unlocked': (
      const ApiException('Theme already unlocked', statusCode: 400),
      _en.unlockThemeAlreadyUnlocked('Locked'),
    ),
    'a server error': (
      const ApiException('<html></html>', statusCode: 500),
      _en.errorServerUnavailable,
    ),
  }.entries) {
    testWidgets('unlock from the theme selection, ${entry.key}', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(900, 2600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final auth = AuthService();
      await auth.initialize();
      final theme = theme_model.Theme(
        id: 1,
        category: '1',
        nameEn: 'Locked',
        nameFr: 'Locked',
        descriptionEn: null,
        descriptionFr: null,
        isFree: false,
        isActive: true,
        questionsCount: 10,
        easyQuestionsCount: 10,
        mediumQuestionsCount: 0,
        hardQuestionsCount: 0,
        sourceUrl: null,
      );
      final builder = _LockedBuilder(auth, entry.value.$1);
      builder.toggleCategory(
        Category(
          id: 1,
          nameEn: 'Cat',
          nameFr: 'Cat',
          isActive: true,
          themesCount: 1,
        ),
      );
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<CatalogProvider>.value(
              value: _Catalog(auth, [theme]),
            ),
            ChangeNotifierProvider<QuizzBuilderProvider>.value(value: builder),
            ChangeNotifierProvider<ConnectivityProvider>.value(
              value: FakeConnectivity(),
            ),
            ChangeNotifierProvider<AuthProvider>.value(
              value: AuthProvider(authService: auth),
            ),
          ],
          child: localizedApp(const SelectedThemesScreen(gameMode: 'solo')),
        ),
      );
      await pumpFor(tester, const Duration(seconds: 1));
      await tester.tap(find.byType(Checkbox).last);
      await pumpFor(tester, const Duration(milliseconds: 500));
      await tester.tap(
        find.widgetWithText(FilledButton, _en.unlockThemeAction),
      );
      await pumpFor(tester, const Duration(seconds: 1));
      expect(
        find.descendant(
          of: find.byType(SnackBar),
          matching: find.text(entry.value.$2),
        ),
        findsOneWidget,
      );
      expectNoRawError(tester);
      await tester.pumpWidget(const SizedBox());
    });
  }

  Widget authShell(AuthProvider auth, Widget home, String locale) =>
      MultiProvider(
        providers: [
          ChangeNotifierProvider<AuthProvider>.value(value: auth),
          ChangeNotifierProvider<InvitationLinkProvider>.value(
            value: InvitationLinkProvider(),
          ),
          ChangeNotifierProvider<LanguageProvider>.value(
            value: LanguageProvider(),
          ),
        ],
        child: localizedApp(home, locale: locale),
      );

  Finder inDialog(String text) =>
      find.descendant(of: find.byType(AlertDialog), matching: find.text(text));

  for (final l in [_en, _fr]) {
    testWidgets(
      'a refused session leads to the sign-in screen, ${l.localeName}',
      (tester) async {
        tester.view.physicalSize = const Size(1000, 2600);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        SharedPreferences.setMockInitialValues({
          'user_data': '{"id": 1, "username": "u", "email": "u@example.test"}',
        });
        final service = AuthService();
        await service.initialize();
        final auth = AuthProvider(authService: service);
        var status = 503;
        await http.runWithClient(() async {
          await auth.initialize();
          expect(auth.isLoggedIn, isTrue);
          status = 401;
          service.resetRefreshWait();
          await tester.pumpWidget(
            authShell(auth, const GameModeScreen(), l.localeName),
          );
          await pumpFor(tester, const Duration(seconds: 1));
          expect(find.byType(AuthScreen), findsOneWidget);
          expect(inDialog(l.errorSessionExpired), findsOneWidget);
          await tester.pumpWidget(const SizedBox());
        }, () => MockClient((_) async => http.Response('{}', status)));
      },
    );
  }

  testWidgets(
    'the sign-in screen left mounted: the reset confirmation is the translated one',
    (tester) async {
      tester.view.physicalSize = const Size(1000, 2600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      FlutterSecureStorage.setMockInitialValues({});
      final service = AuthService();
      await service.initialize();
      await http.runWithClient(
        () async {
          await tester.pumpWidget(
            authShell(
              AuthProvider(authService: service),
              const AuthScreen(),
              'fr',
            ),
          );
          await pumpFor(tester, const Duration(milliseconds: 500));
          await tester.tap(find.text(_fr.forgotPassword));
          await pumpFor(tester, const Duration(milliseconds: 500));
          await tester.enterText(
            find.descendant(
              of: find.byType(AlertDialog),
              matching: find.byType(TextFormField),
            ),
            'a@b.co',
          );
          await tester.tap(
            find.widgetWithText(FilledButton, _fr.sendResetLink),
          );
          await pumpFor(tester, const Duration(seconds: 1));
          expect(inDialog(_fr.passwordResetEmailSent), findsOneWidget);
          expect(find.textContaining('Password reset e-mail'), findsNothing);
          await tester.pumpWidget(const SizedBox());
        },
        () => MockClient(
          (_) async => http.Response(
            jsonEncode({'detail': 'Password reset e-mail has been sent.'}),
            200,
          ),
        ),
      );
    },
  );
}
