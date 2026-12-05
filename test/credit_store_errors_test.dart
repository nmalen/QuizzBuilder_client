import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:QuizzBuilder/l10n/app_localizations_en.dart';
import 'package:QuizzBuilder/l10n/app_localizations_fr.dart';
import 'package:QuizzBuilder/providers/auth_provider.dart';
import 'package:QuizzBuilder/providers/connectivity_provider.dart';
import 'package:QuizzBuilder/services/auth_service.dart';
import 'package:QuizzBuilder/ui/credit_store_screen.dart';

import 'support/duel_test_support.dart';
import 'support/error_text_support.dart';

/// The real store screen over a fake device store and a fake server: every
/// failure it can show is read in the app language, never as raw text.
final _en = AppLocalizationsEn();
final _fr = AppLocalizationsFr();

class _DeviceStore extends Fake implements InAppPurchase {
  final updates = StreamController<List<PurchaseDetails>>.broadcast();
  bool available = true;
  Set<String> missing = {};
  Object? restoreError;
  int completed = 0;

  @override
  Stream<List<PurchaseDetails>> get purchaseStream => updates.stream;

  @override
  Future<bool> isAvailable() async => available;

  @override
  Future<ProductDetailsResponse> queryProductDetails(Set<String> ids) async =>
      ProductDetailsResponse(productDetails: [], notFoundIDs: missing.toList());

  @override
  Future<void> restorePurchases({String? applicationUserName}) async {
    final error = restoreError;
    if (error != null) throw error;
  }

  @override
  Future<void> completePurchase(PurchaseDetails purchase) async => completed++;
}

class _Server {
  http.Response Function() packs = () => _json(200, [
    {
      'id': 1,
      'name': 'one',
      'credits': 1,
      'store_product_id_ios': 'pack_1',
      'store_product_id_android': 'pack_1',
      'is_active': true,
    },
  ]);
  http.Response Function() credits = () => _json(200, {'balance': 0});
  http.Response Function() verify = () => _json(200, {'new_balance': 1});
  http.Response Function() refresh = () => http.Response('{}', 503);

  /// Refresh calls that reached the server.
  int refreshCalls = 0;

  static http.Response _json(int status, Object body) =>
      http.Response(jsonEncode(body), status);

  static http.Response flat(int status, String sentence) =>
      _json(status, {'error': sentence});

  static http.Response tokenRefused() => _json(401, {
    'error': {'code': 'token_not_valid', 'message': 'x', 'status_code': 401},
  });

  MockClient get client => MockClient((request) async {
    final path = request.url.path;
    if (path.endsWith('/auth/refresh/')) {
      refreshCalls++;
      return refresh();
    }
    if (path.endsWith('/credit-packs/')) return packs();
    if (path.endsWith('/user-credits/me/')) return credits();
    if (path.endsWith('/credit-purchases/verify/')) return verify();
    if (path.endsWith('/statistics/')) {
      return _json(200, {
        for (final key in [
          'total_questions',
          'total_themes',
          'total_categories',
          'total_questions_all',
          'total_themes_all',
          'total_categories_all',
          'total_questions_purchased',
          'total_themes_purchased',
          'total_categories_purchased',
        ])
          key: 0,
      });
    }
    if (path.endsWith('/themes/')) return _json(200, <Object>[]);
    return http.Response('{}', 404);
  });
}

PurchaseDetails _purchase({
  String product = 'pack_1',
  PurchaseStatus status = PurchaseStatus.purchased,
}) => PurchaseDetails(
  purchaseID: 'tx-1',
  productID: product,
  verificationData: PurchaseVerificationData(
    localVerificationData: '{"purchaseToken": "t"}',
    serverVerificationData: 't',
    source: 'google_play',
  ),
  transactionDate: '0',
  status: status,
);

void main() {
  late _DeviceStore store;
  late _Server server;
  late AuthService auth;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      'access_token': 'access-1',
      'refresh_token': 'refresh-1',
    });
    PackageInfo.setMockInitialValues(
      appName: 'app',
      packageName: 'pkg',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
    );
    store = _DeviceStore();
    server = _Server();
  });

  void storeTest(String name, Future<void> Function(WidgetTester tester) body) {
    testWidgets(name, (tester) async {
      tester.view.physicalSize = const Size(900, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      auth = AuthService();
      await auth.initialize();
      await http.runWithClient(() async {
        await body(tester);
        await tester.pumpWidget(const SizedBox());
      }, () => server.client);
    });
  }

  Future<void> open(WidgetTester tester, {String locale = 'en'}) async {
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<AuthProvider>.value(
            value: AuthProvider(authService: auth),
          ),
          ChangeNotifierProvider<ConnectivityProvider>.value(
            value: FakeConnectivity(),
          ),
        ],
        child: localizedApp(
          CreditStoreScreen(inAppPurchase: store),
          locale: locale,
        ),
      ),
    );
    await pumpFor(tester, const Duration(seconds: 1));
  }

  Finder inSnackBar(String text) =>
      find.descendant(of: find.byType(SnackBar), matching: find.text(text));

  Future<void> deliver(WidgetTester tester, PurchaseDetails purchase) async {
    store.updates.add([purchase]);
    await pumpFor(tester, const Duration(seconds: 1));
  }

  for (final entry in <String, (http.Response Function(), String)>{
    'a server error': (
      () => http.Response('<html></html>', 500),
      _en.errorServerUnavailable,
    ),
    'a rate limit': (() => http.Response('{}', 429), _en.errorTooManyRequests),
    'no network': (() => throw const SocketException('down'), _en.errorNetwork),
  }.entries) {
    storeTest('loading, ${entry.key}', (tester) async {
      server.packs = entry.value.$1;
      await open(tester);
      expect(find.text(entry.value.$2), findsOneWidget);
      expectNoRawError(tester);
    });
  }

  storeTest('loading, a refused session', (tester) async {
    server.packs = _Server.tokenRefused;
    server.refresh = () => http.Response('{}', 401);
    await open(tester);
    expect(find.text(_en.errorSessionExpired), findsOneWidget);
    expectNoRawError(tester);
  });

  storeTest('offers the store does not know', (tester) async {
    store.missing = {'pack_1'};
    await open(tester);
    expect(find.text(_en.storeOffersUnavailable), findsOneWidget);
    expect(find.textContaining('pack_1'), findsNothing);
    expectNoRawError(tester);
  });

  storeTest('a device without a store: the banner, no second line', (
    tester,
  ) async {
    store.available = false;
    await open(tester);
    expect(find.text(_en.storeUnavailableOnDevice), findsOneWidget);
    expect(find.textContaining('In-app purchase store'), findsNothing);
    expect(find.text(_en.storeOffersUnavailable), findsNothing);
  });

  storeTest('the purchase stream fails', (tester) async {
    await open(tester);
    store.updates.addError(StateError('stream broke'));
    await pumpFor(tester, const Duration(milliseconds: 300));
    expect(find.text(_en.errorGenericTryAgain), findsOneWidget);
    expect(find.textContaining('stream broke'), findsNothing);
    expectNoRawError(tester);
  });

  storeTest('the store refuses the purchase', (tester) async {
    await open(tester);
    await deliver(
      tester,
      _purchase(status: PurchaseStatus.error)
        ..error = IAPError(
          source: 'google_play',
          code: 'purchase_error',
          message: 'BillingResponse.error',
        ),
    );
    expect(inSnackBar(_en.storePurchaseFailed), findsOneWidget);
    expect(find.textContaining('BillingResponse'), findsNothing);
  });

  for (final entry in <String, (http.Response Function(), String)>{
    'a rejected receipt': (
      () => _Server.flat(400, 'Receipt verification failed'),
      _en.errorGenericTryAgain,
    ),
    'a purchase of another account': (
      () =>
          _Server.flat(409, 'Transaction already associated with another user'),
      _en.storeTransactionOtherAccount,
    ),
    'a pack too large': (
      () => _Server.flat(
        400,
        'Selected pack is larger than remaining premium themes to unlock (2 remaining).',
      ),
      _en.storePackTooLargeForRemaining(_en.storeQuestionPackCount(2)),
    ),
    'a server error': (
      () => http.Response('<html></html>', 502),
      _en.errorServerUnavailable,
    ),
  }.entries) {
    storeTest('verification, ${entry.key}', (tester) async {
      server.verify = entry.value.$1;
      await open(tester);
      await deliver(tester, _purchase());
      final message = entry.value.$2;
      expect(find.text(message), findsOneWidget, reason: 'red line');
      expect(inSnackBar(_en.storeVerificationFailed(message)), findsOneWidget);
      expectNoRawError(tester);
    });
  }

  storeTest('verification of a product the screen does not know, in French', (
    tester,
  ) async {
    await open(tester, locale: 'fr');
    await deliver(tester, _purchase(product: 'pack_9'));
    final message = _fr.storeUnknownProductId('pack_9');
    expect(find.text(message), findsOneWidget);
    expect(inSnackBar(_fr.storeVerificationFailed(message)), findsOneWidget);
    expectNoRawError(tester);
  });

  Future<void> restore(WidgetTester tester) async {
    await tester.tap(find.text(_en.storeRestorePurchases));
    await pumpFor(tester, const Duration(seconds: 4));
  }

  storeTest('restore, the store fails', (tester) async {
    store.restoreError = StateError('no store account');
    await open(tester);
    await restore(tester);
    expect(find.text(_en.errorGenericTryAgain), findsOneWidget);
    expect(
      inSnackBar(_en.storeRestoreFailed(_en.errorGenericTryAgain)),
      findsOneWidget,
    );
    expect(find.textContaining('store account'), findsNothing);
  });

  storeTest('restore, the balance cannot be read', (tester) async {
    await open(tester);
    server.credits = () => http.Response('{}', 429);
    await restore(tester);
    expect(
      inSnackBar(_en.storeRestoreFailed(_en.errorTooManyRequests)),
      findsOneWidget,
    );
    expectNoRawError(tester);
  });

  group('while refresh calls are being spaced out', () {
    /// Leaves a wait running, then brings the server back.
    Future<void> armWait(WidgetTester tester) async {
      expect(await auth.refreshAccessToken(), isFalse);
      expect(await auth.refreshAccessToken(), isFalse);
      expect(server.refreshCalls, 1, reason: 'the second one was held');
      server.refresh = () => http.Response(
        jsonEncode({'access': 'access-2', 'refresh': 'refresh-2'}),
        200,
      );
    }

    /// 401 until the token has been renewed.
    http.Response Function() onceRenewed(http.Response ok) {
      var renewed = false;
      return () {
        if (renewed) return ok;
        renewed = true;
        return _Server.tokenRefused();
      };
    }

    storeTest('the purchase verification asks for a token anyway', (
      tester,
    ) async {
      await open(tester);
      await armWait(tester);
      server.verify = onceRenewed(
        http.Response('{"new_balance": 1, "credits_granted": 1}', 200),
      );
      await deliver(tester, _purchase());
      expect(server.refreshCalls, 2);
      expect(
        inSnackBar(
          _en.storePurchaseSuccess(
            _en.storeQuestionPackCount(1),
            _en.storeQuestionPackCount(1),
          ),
        ),
        findsOneWidget,
      );
    });

    storeTest('the restore asks for a token anyway', (tester) async {
      await open(tester);
      await armWait(tester);
      server.credits = onceRenewed(http.Response('{"balance": 3}', 200));
      await restore(tester);
      expect(server.refreshCalls, 2);
      expect(
        inSnackBar(_en.storeRestoreSuccess(_en.storeQuestionPackCount(3))),
        findsOneWidget,
      );
    });

    storeTest('loading the screen respects the wait', (tester) async {
      await armWait(tester);
      server.packs = _Server.tokenRefused;
      await open(tester);
      expect(server.refreshCalls, 1);
      expect(find.text(_en.errorGenericTryAgain), findsOneWidget);
    });
  });
}
