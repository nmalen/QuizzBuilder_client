import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:QuizzBuilder/providers/auth_provider.dart';
import 'package:QuizzBuilder/services/auth_service.dart';

import 'support/app_test_support.dart';
import 'support/error_text_support.dart';

/// A wait between refresh calls ends when the app comes back to the foreground
/// and when the network comes back: proved on the real app, with a clock that
/// stands still, so that nothing but those two can end it.
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      'access_token': 'access-1',
      'refresh_token': 'refresh-1',
    });
  });

  void appTest(
    String name,
    Future<void> Function(
      WidgetTester tester,
      AppHarness app,
      AuthService auth,
      int Function() calls,
    )
    body, {
    bool signedIn = true,
  }) {
    testWidgets(name, (tester) async {
      if (!signedIn) {
        FlutterSecureStorage.setMockInitialValues({
          'refresh_token': 'refresh-1',
        });
      }
      var calls = 0;
      final still = DateTime(2026, 12, 5, 12);
      final auth = AuthService(now: () => still);
      await auth.initialize();
      final app = AppHarness(authProvider: AuthProvider(authService: auth));
      await http.runWithClient(
        () async {
          await tester.pumpWidget(app.app);
          await pumpFor(tester, const Duration(seconds: 1));
          await body(tester, app, auth, () => calls);
          await tester.pumpWidget(const SizedBox());
        },
        () => MockClient((request) async {
          if (request.url.path.endsWith('/auth/refresh/')) calls++;
          return http.Response('{}', 503);
        }),
      );
    });
  }

  Future<void> leaveAndComeBack(WidgetTester tester) async {
    for (final state in const [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await pumpFor(tester, const Duration(milliseconds: 500));
  }

  appTest('back to the foreground: the renewal is tried again at once', (
    tester,
    app,
    auth,
    calls,
  ) async {
    expect(calls(), 1, reason: 'the start-up renewal, which failed');
    expect(await auth.refreshAccessToken(), isFalse);
    expect(calls(), 1, reason: 'held');

    await leaveAndComeBack(tester);
    expect(calls(), 2);
    await auth.refreshAccessToken();
    expect(calls(), 2, reason: 'and held again after that failure');
  });

  appTest('the network back: the wait ends', (tester, app, auth, calls) async {
    expect(calls(), 1);
    app.connectivity.setOnline(false);
    await pumpFor(tester, const Duration(milliseconds: 200));
    await auth.refreshAccessToken();
    expect(calls(), 1, reason: 'going offline ends nothing');

    app.connectivity.setOnline(true);
    await pumpFor(tester, const Duration(milliseconds: 200));
    await auth.refreshAccessToken();
    expect(calls(), 2);
    await auth.refreshAccessToken();
    expect(calls(), 2, reason: 'held again');
  });

  appTest(
    'signed out, back to the foreground: nothing is sent, the wait ends',
    (tester, app, auth, calls) async {
      expect(calls(), 0);
      await auth.refreshAccessToken();
      await auth.refreshAccessToken();
      expect(calls(), 1);

      await leaveAndComeBack(tester);
      expect(calls(), 1);
      await auth.refreshAccessToken();
      expect(calls(), 2);
    },
    signedIn: false,
  );

  appTest('without either, time standing still, the wait holds', (
    tester,
    app,
    auth,
    calls,
  ) async {
    for (var i = 0; i < 20; i++) {
      await auth.refreshAccessToken();
      await pumpFor(tester, const Duration(seconds: 1));
    }
    expect(calls(), 1);
  });
}
