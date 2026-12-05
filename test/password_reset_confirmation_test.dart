import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:QuizzBuilder/l10n/app_localizations_en.dart';
import 'package:QuizzBuilder/providers/auth_provider.dart';
import 'package:QuizzBuilder/services/auth_service.dart';
import 'package:QuizzBuilder/ui/auth_screen.dart';
import 'package:QuizzBuilder/ui/splash_screen.dart';

import 'support/app_test_support.dart';
import 'support/error_text_support.dart';

/// "Forgot password" **through the real app router**, with a server that
/// answers after a delay as a real one does: the sign-in screen stays up and
/// the player reads the outcome.
final _en = AppLocalizationsEn();

const _serverDelay = Duration(seconds: 3);
const _typedEmail = 'player@example.test';

http.Response _json(int status, Object body) =>
    http.Response(jsonEncode(body), status);

http.Response _accepted() =>
    _json(200, {'detail': 'Password reset e-mail has been sent.'});

/// What the fake server saw, by endpoint.
class _Calls {
  int reset = 0;
  int login = 0;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  Future<void> inApp(
    WidgetTester tester,
    FutureOr<http.Response> Function() resetAnswer,
    Future<void> Function(_Calls calls, AuthProvider provider) body, {
    Duration resetDelay = _serverDelay,
    FutureOr<http.Response> Function()? loginAnswer,
  }) async {
    tester.view.physicalSize = const Size(1000, 2600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final calls = _Calls();
    final auth = AuthService();
    await auth.initialize();
    final provider = AuthProvider(authService: auth);
    await http.runWithClient(
      () async {
        await tester.pumpWidget(AppHarness(authProvider: provider).app);
        await pumpFor(tester, const Duration(seconds: 1));
        await body(calls, provider);
        // Lets any answer still on its way arrive before the app goes.
        await pumpFor(tester, resetDelay + const Duration(seconds: 1));
        await tester.pumpWidget(const SizedBox());
      },
      () => MockClient((request) async {
        if (request.url.path.endsWith('/password/reset/')) {
          calls.reset++;
          await Future<void>.delayed(resetDelay);
          return resetAnswer();
        }
        if (request.url.path.endsWith('/login/')) {
          calls.login++;
          await Future<void>.delayed(const Duration(milliseconds: 300));
          return loginAnswer!();
        }
        return _json(404, {});
      }),
    );
  }

  Finder emailField() => find.byType(TextFormField).at(0);
  Finder passwordField() => find.byType(TextFormField).at(1);
  Finder forgotLink() => find.widgetWithText(TextButton, _en.forgotPassword);
  bool linkEnabled(WidgetTester tester) =>
      tester.widget<TextButton>(forgotLink()).onPressed != null;
  String fieldText(WidgetTester tester, Finder field) => tester
      .widget<EditableText>(
        find.descendant(of: field, matching: find.byType(EditableText)),
      )
      .controller
      .text;

  /// Fills the sign-in form, opens the dialog and sends the request; returns
  /// while the server has not answered yet.
  Future<void> askForReset(WidgetTester tester) async {
    await tester.enterText(emailField(), _typedEmail);
    await tester.enterText(passwordField(), 'half-typed');
    await tester.tap(forgotLink());
    await pumpFor(tester, const Duration(milliseconds: 500));
    await tester.tap(find.widgetWithText(FilledButton, _en.sendResetLink));
    await pumpFor(tester, const Duration(milliseconds: 500));
  }

  Future<void> answerArrives(WidgetTester tester) =>
      pumpFor(tester, _serverDelay);

  Future<void> closeDialog(WidgetTester tester) async {
    await tester.tap(find.widgetWithText(TextButton, _en.ok));
    await pumpFor(tester, const Duration(milliseconds: 500));
  }

  testWidgets('accepted: the player reads the confirmation', (tester) async {
    await inApp(tester, _accepted, (calls, provider) async {
      await askForReset(tester);
      await answerArrives(tester);

      expect(calls.reset, 1);
      expect(find.text(_en.passwordResetEmailSent), findsOneWidget);
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(provider.error, isNull);
      expectNoRawError(tester);
    });
  });

  testWidgets('while the call runs: the sign-in screen stays, no splash', (
    tester,
  ) async {
    await inApp(tester, _accepted, (calls, provider) async {
      final screen = tester.state(find.byType(AuthScreen));
      await askForReset(tester);

      expect(find.byType(SplashScreen), findsNothing);
      expect(tester.state(find.byType(AuthScreen)), same(screen));
      expect(find.byType(AlertDialog), findsNothing);
      expect(provider.isLoading, isFalse);
    });
  });

  testWidgets('the link is off during the call and back on afterwards', (
    tester,
  ) async {
    await inApp(tester, _accepted, (calls, provider) async {
      expect(linkEnabled(tester), isTrue);
      await askForReset(tester);
      expect(linkEnabled(tester), isFalse);

      // A second tap neither opens the dialog nor sends anything.
      await tester.tap(forgotLink(), warnIfMissed: false);
      await pumpFor(tester, const Duration(milliseconds: 300));
      expect(find.text(_en.forgotPasswordTitle), findsNothing);

      await answerArrives(tester);
      await closeDialog(tester);
      expect(calls.reset, 1);
      expect(linkEnabled(tester), isTrue);

      // And it works again.
      await tester.tap(forgotLink());
      await pumpFor(tester, const Duration(milliseconds: 500));
      expect(find.text(_en.forgotPasswordTitle), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, _en.cancel));
      await pumpFor(tester, const Duration(milliseconds: 500));
      expect(calls.reset, 1);
    });
  });

  testWidgets('what was typed in the sign-in form stays', (tester) async {
    await inApp(tester, _accepted, (calls, provider) async {
      await askForReset(tester);
      expect(fieldText(tester, emailField()), _typedEmail);
      await answerArrives(tester);
      await closeDialog(tester);

      expect(fieldText(tester, emailField()), _typedEmail);
      expect(fieldText(tester, passwordField()), 'half-typed');
    });
  });

  final failures = <String, (FutureOr<http.Response> Function(), String)>{
    'no network': (() => throw const SocketException('down'), _en.errorNetwork),
    'a timeout': (() => throw TimeoutException('slow'), _en.errorNetwork),
    'a rate limit': (
      () => _json(429, {
        'error': {
          'code': 'throttled',
          'message':
              'Request was throttled. Expected available in 3600 seconds.',
        },
      }),
      _en.errorTooManyRequests,
    ),
    'a server error': (
      () => http.Response('<html></html>', 503),
      _en.errorServerUnavailable,
    ),
    'another refusal': (
      () => _json(400, {
        'error': {'code': 'invalid', 'message': 'server text'},
      }),
      _en.passwordResetError,
    ),
  };

  for (final entry in failures.entries) {
    testWidgets('failed, ${entry.key}: the translated error, link back on', (
      tester,
    ) async {
      await inApp(tester, entry.value.$1, (calls, provider) async {
        await askForReset(tester);
        await answerArrives(tester);

        // In the dialog, and in the red box behind it.
        expect(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text(entry.value.$2),
          ),
          findsOneWidget,
        );
        expect(find.text(entry.value.$2), findsNWidgets(2));
        expect(find.text(_en.passwordResetEmailSent), findsNothing);
        expectNoRawError(tester);

        await closeDialog(tester);
        expect(find.text(entry.value.$2), findsOneWidget);
        expect(linkEnabled(tester), isTrue);
        expect(fieldText(tester, emailField()), _typedEmail);
      });
    });
  }

  testWidgets('a new request clears the previous error at once', (
    tester,
  ) async {
    var attempt = 0;
    await inApp(
      tester,
      () => ++attempt == 1 ? http.Response('<html></html>', 503) : _accepted(),
      (calls, provider) async {
        await askForReset(tester);
        await answerArrives(tester);
        await closeDialog(tester);
        expect(find.text(_en.errorServerUnavailable), findsOneWidget);

        await askForReset(tester);
        expect(find.text(_en.errorServerUnavailable), findsNothing);
        await answerArrives(tester);
        expect(find.text(_en.passwordResetEmailSent), findsOneWidget);
      },
    );
  });

  // The sign-in button stays usable during the call: signing in replaces the
  // screen, and the late answer must then change nothing.
  final lateAnswers = <String, FutureOr<http.Response> Function()>{
    'accepted': _accepted,
    'failed': () => http.Response('<html></html>', 503),
  };

  for (final late in lateAnswers.entries) {
    testWidgets(
      'screen left by a refused sign-in, then ${late.key}: the sign-in error '
      'stays and nothing else appears',
      (tester) async {
        await inApp(
          tester,
          late.value,
          (calls, provider) async {
            await askForReset(tester);
            await tester.tap(find.widgetWithText(ElevatedButton, _en.login));
            await pumpFor(tester, const Duration(seconds: 1));
            expect(calls.login, 1);
            expect(find.text(_en.authInvalidCredentials), findsOneWidget);

            await answerArrives(tester);

            expect(tester.takeException(), isNull);
            expect(calls.reset, 1);
            expect(find.byType(AlertDialog), findsNothing);
            expect(find.text(_en.authInvalidCredentials), findsOneWidget);
            expect(find.text(_en.errorServerUnavailable), findsNothing);
          },
          loginAnswer: () => _json(401, {
            'error': {'code': 'no_active_account', 'message': 'No account'},
          }),
        );
      },
    );

    testWidgets('screen removed during the call, then ${late.key}: no error', (
      tester,
    ) async {
      await inApp(tester, late.value, (calls, provider) async {
        await askForReset(tester);
        await tester.pumpWidget(const SizedBox());
        await answerArrives(tester);

        expect(tester.takeException(), isNull);
        expect(calls.reset, 1);
      });
    });
  }
}
