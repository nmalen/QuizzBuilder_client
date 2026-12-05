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
import 'package:QuizzBuilder/utils/register_throttle_message.dart';

import 'support/app_test_support.dart';
import 'support/error_text_support.dart';

/// Sign-in, sign-up, password reset and start-up failures **through the real
/// app router**: while a call runs the splash replaces the sign-in screen, so
/// what the player reads afterwards is the red box of the new one. The server
/// answers after a delay, as a real one does.
final _en = AppLocalizationsEn();

http.Response _json(int status, Object body) =>
    http.Response(jsonEncode(body), status);

/// The shapes the backend sends (its error handler puts the Python text of the
/// field errors in `message`).
http.Response _refusedFields(Map<String, List<String>> details) => _json(400, {
  'error': {
    'code': 'invalid',
    'message': "{'x': [ErrorDetail(string='y', code='z')]}",
    'status_code': 400,
    'details': details,
  },
});

class _BrokenStorage extends AuthService {
  @override
  Future<bool> isLoggedIn() async => throw StateError('keystore unreadable');
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  Future<void> inApp(
    WidgetTester tester,
    FutureOr<http.Response> Function() answer,
    Future<void> Function() body, {
    AuthService? service,
  }) async {
    tester.view.physicalSize = const Size(1000, 2600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final auth = service ?? AuthService();
    await auth.initialize();
    await http.runWithClient(
      () async {
        await tester.pumpWidget(
          AppHarness(authProvider: AuthProvider(authService: auth)).app,
        );
        await pumpFor(tester, const Duration(seconds: 1));
        await body();
        await tester.pumpWidget(const SizedBox());
      },
      () => MockClient((request) async {
        await Future<void>.delayed(const Duration(milliseconds: 600));
        return answer();
      }),
    );
  }

  Future<void> signIn(WidgetTester tester) async {
    await tester.enterText(find.byType(TextFormField).at(0), 'a@b.co');
    await tester.enterText(find.byType(TextFormField).at(1), '12345678');
    await tester.tap(find.widgetWithText(ElevatedButton, _en.login));
    await pumpFor(tester, const Duration(seconds: 2));
  }

  Future<void> signUp(WidgetTester tester) async {
    await tester.tap(find.text(_en.register));
    await pumpFor(tester, const Duration(milliseconds: 500));
    Future<void> fill(String label, String value) =>
        tester.enterText(find.widgetWithText(TextFormField, label), value);
    await fill(_en.email, 'a@b.co');
    await fill(_en.username, 'abcd');
    await fill(_en.password, '12345678');
    await fill(_en.confirmPassword, '12345678');
    await tester.tap(find.widgetWithText(ElevatedButton, _en.register));
    await pumpFor(tester, const Duration(seconds: 2));
  }

  final signInCases = <String, (FutureOr<http.Response> Function(), String)>{
    'wrong credentials': (
      () => _json(401, {
        'error': {'code': 'no_active_account', 'message': 'No active account'},
      }),
      _en.authInvalidCredentials,
    ),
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
    'an HTML error page': (
      () => http.Response('<html></html>', 503),
      _en.errorServerUnavailable,
    ),
    'no network': (() => throw const SocketException('down'), _en.errorNetwork),
    'an unreadable success': (
      () => http.Response('<html></html>', 200),
      _en.errorGenericTryAgain,
    ),
    'a pending deletion': (
      () => _json(400, {
        'error': {
          'code': 'account_pending_deletion',
          'message': 'A pending account deletion request is active.',
        },
      }),
      _en.pendingDeletionLoginBlockedMessage,
    ),
  };

  for (final entry in signInCases.entries) {
    testWidgets('sign-in, ${entry.key}', (tester) async {
      await inApp(tester, entry.value.$1, () async {
        await signIn(tester);
        expect(find.text(entry.value.$2), findsOneWidget);
        expectNoRawError(tester);
      });
    });
  }

  final signUpCases = <String, (FutureOr<http.Response> Function(), String)>{
    'a common password': (
      () => _refusedFields({
        'password1': ['This password is too common.'],
      }),
      _en.authPasswordTooCommon,
    ),
    'a password like the email': (
      () => _refusedFields({
        'non_field_errors': [
          'The password is too similar to the email address.',
        ],
      }),
      _en.authPasswordTooSimilar,
    ),
    'a taken username': (
      () => _refusedFields({
        'username': ['A user with that username already exists.'],
      }),
      _en.authUsernameTaken,
    ),
    'an invalid email': (
      () => _refusedFields({
        'email': ['Enter a valid email address.'],
      }),
      _en.passwordResetInvalidEmail,
    ),
    'a rate limit': (
      () => _json(429, {
        'error': {
          'code': 'throttled',
          'message':
              'Request was throttled. Expected available in 3500 seconds.',
          'details': {'retry_after_seconds': 3500},
        },
      }),
      registerThrottledText(_en, 3500),
    ),
    'a timeout': (() => throw TimeoutException('slow'), _en.errorNetwork),
    'an HTML error page': (
      () => http.Response('<html></html>', 500),
      _en.errorServerUnavailable,
    ),
  };

  for (final entry in signUpCases.entries) {
    testWidgets('sign-up, ${entry.key}', (tester) async {
      await inApp(tester, entry.value.$1, () async {
        await signUp(tester);
        expect(find.text(entry.value.$2), findsOneWidget);
        expectNoRawError(tester);
      });
    });
  }

  testWidgets(
    'sign-up accepted: the translated confirmation, not the server text',
    (tester) async {
      await inApp(
        tester,
        () => _json(201, {'detail': 'Verification e-mail sent.'}),
        () async {
          await signUp(tester);
          expect(find.text(_en.registrationSuccessful), findsOneWidget);
          expect(find.textContaining('Verification e-mail'), findsNothing);
        },
      );
    },
  );

  testWidgets('password reset refused', (tester) async {
    await inApp(
      tester,
      () => _json(400, {
        'error': {'code': 'invalid', 'message': 'server text'},
      }),
      () async {
        await tester.tap(find.text(_en.forgotPassword));
        await pumpFor(tester, const Duration(milliseconds: 500));
        await tester.enterText(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(TextFormField),
          ),
          'a@b.co',
        );
        await tester.tap(find.widgetWithText(FilledButton, _en.sendResetLink));
        await pumpFor(tester, const Duration(seconds: 2));
        // In the dialog, and in the red box behind it.
        expect(find.text(_en.passwordResetError), findsNWidgets(2));
        expect(find.textContaining('server text'), findsNothing);
      },
    );
  });

  testWidgets('a start-up that fails', (tester) async {
    await inApp(tester, () => _json(200, {}), () async {
      expect(find.text(_en.errorGenericTryAgain), findsOneWidget);
      expect(find.textContaining('keystore'), findsNothing);
      expectNoRawError(tester);
    }, service: _BrokenStorage());
  });
}
