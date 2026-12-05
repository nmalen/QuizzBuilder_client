import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:QuizzBuilder/l10n/app_localizations.dart';
import 'package:QuizzBuilder/l10n/app_localizations_en.dart';
import 'package:QuizzBuilder/l10n/app_localizations_fr.dart';
import 'package:QuizzBuilder/providers/auth_provider.dart';
import 'package:QuizzBuilder/providers/connectivity_provider.dart';
import 'package:QuizzBuilder/services/auth_service.dart';
import 'package:QuizzBuilder/ui/credit_store_screen.dart';

import 'support/duel_test_support.dart';
import 'support/error_text_support.dart';

/// Starting a purchase on the real store screen, over a fake device store: a
/// launch that throws must give the buttons back and say so.
final _en = AppLocalizationsEn();
final _fr = AppLocalizationsFr();

class _DeviceStore extends Fake implements InAppPurchase {
  /// What the next launches do, in order; the last one is repeated.
  final List<Future<bool> Function()> launches = [];
  final List<String> asked = [];

  @override
  Stream<List<PurchaseDetails>> get purchaseStream => const Stream.empty();

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<ProductDetailsResponse> queryProductDetails(Set<String> ids) async =>
      ProductDetailsResponse(
        productDetails: [
          for (final id in ids)
            ProductDetails(
              id: id,
              title: id,
              description: id,
              price: '1.00 EUR',
              rawPrice: 1,
              currencyCode: 'EUR',
            ),
        ],
        notFoundIDs: const [],
      );

  @override
  Future<bool> buyConsumable({
    required PurchaseParam purchaseParam,
    bool autoConsume = true,
  }) {
    asked.add(purchaseParam.productDetails.id);
    return (launches.length > 1 ? launches.removeAt(0) : launches.single)();
  }
}

http.Response _json(Object body) => http.Response(jsonEncode(body), 200);

/// Two packs on sale and ten locked themes, so that both can be bought.
final _server = MockClient((request) async {
  final path = request.url.path;
  if (path.endsWith('/credit-packs/')) {
    return _json([
      for (final credits in [1, 5])
        {
          'id': credits,
          'name': 'pack $credits',
          'credits': credits,
          'store_product_id_ios': 'pack_$credits',
          'store_product_id_android': 'pack_$credits',
          'is_active': true,
        },
    ]);
  }
  if (path.endsWith('/user-credits/me/')) return _json({'balance': 0});
  if (path.endsWith('/statistics/')) {
    return _json({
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
  if (path.endsWith('/themes/')) {
    return _json([
      for (var id = 1; id <= 10; id++)
        {
          'id': id,
          'category': '1',
          'name_en': 'Theme $id',
          'name_fr': 'Theme $id',
          'is_free': false,
          'is_active': true,
          'questions_count': 10,
        },
    ]);
  }
  return http.Response('{}', 404);
});

Future<bool> _throws(Object error) async => throw error;

void main() {
  late _DeviceStore store;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({'access_token': 'access-1'});
    store = _DeviceStore();
  });

  void launchTest(
    String name,
    Future<void> Function(WidgetTester tester) body,
  ) {
    testWidgets(name, (tester) async {
      tester.view.physicalSize = const Size(900, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await http.runWithClient(() async {
        await body(tester);
        await tester.pumpWidget(const SizedBox());
      }, () => _server);
    });
  }

  Future<void> open(WidgetTester tester, {String locale = 'en'}) async {
    final auth = AuthService();
    await auth.initialize();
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

  /// The two buy buttons, whatever their label says.
  List<ElevatedButton> buttons(WidgetTester tester) => tester
      .widgetList<ElevatedButton>(
        find.byWidgetPredicate((w) => w is ElevatedButton),
      )
      .toList();

  Future<void> buy(WidgetTester tester, {int pack = 0}) async {
    await tester.tap(
      find.byWidgetPredicate((w) => w is ElevatedButton).at(pack),
    );
    await pumpFor(tester, const Duration(milliseconds: 500));
  }

  void expectIdle(WidgetTester tester, AppLocalizations l) {
    expect(find.text(l.storeProcessing), findsNothing);
    expect(find.text(l.storeBuy), findsNWidgets(2));
    expect(buttons(tester).every((b) => b.onPressed != null), isTrue);
  }

  void expectInProgress(WidgetTester tester, AppLocalizations l) {
    expect(find.text(l.storeProcessing), findsNWidgets(2));
    expect(buttons(tester).every((b) => b.onPressed == null), isTrue);
  }

  final errors = <String, Object>{
    'a transaction still pending on iOS': PlatformException(
      code: 'storekit_duplicate_product_object',
      message:
          'There is a pending transaction for the same product identifier.',
    ),
    'no billing client on Android': PlatformException(
      code: 'UNAVAILABLE',
      message: 'BillingClient is unset. Try reconnecting.',
    ),
    'any other error': StateError('launch broke'),
  };

  for (final entry in errors.entries) {
    for (final l in <AppLocalizations>[_en, _fr]) {
      launchTest('a launch that throws (${entry.key}), ${l.localeName}', (
        tester,
      ) async {
        store.launches.add(() => _throws(entry.value));
        await open(tester, locale: l.localeName);
        expectIdle(tester, l);

        await buy(tester);

        expect(tester.takeException(), isNull);
        expectIdle(tester, l);
        expect(find.text(l.storePurchaseFlowFailed), findsOneWidget);
        expect(find.textContaining('storekit'), findsNothing);
        expect(find.textContaining('BillingClient'), findsNothing);
        expect(find.textContaining('launch broke'), findsNothing);
        expectNoRawError(tester);
      });
    }
  }

  launchTest('a launch the store refuses (false): unchanged', (tester) async {
    store.launches.add(() async => false);
    await open(tester);
    await buy(tester);
    expectIdle(tester, _en);
    expect(find.text(_en.storePurchaseFlowFailed), findsOneWidget);
  });

  launchTest('a launch that starts: the buttons wait for the store', (
    tester,
  ) async {
    store.launches.add(() async => true);
    await open(tester);
    await buy(tester);
    expectInProgress(tester, _en);
    expect(find.text(_en.storePurchaseFlowFailed), findsNothing);
  });

  launchTest('another purchase can be started after a failure', (tester) async {
    final second = Completer<bool>();
    store.launches
      ..add(() => _throws(PlatformException(code: 'UNAVAILABLE')))
      ..add(() => second.future);
    await open(tester);
    await buy(tester);
    expectIdle(tester, _en);

    await buy(tester, pack: 1);

    expect(store.asked, ['pack_1', 'pack_5']);
    expectInProgress(tester, _en);
    expect(
      find.text(_en.storePurchaseFlowFailed),
      findsNothing,
      reason: 'the line of the previous attempt is cleared',
    );
    second.complete(true);
    await pumpFor(tester, const Duration(milliseconds: 300));
  });

  for (final entry in <String, void Function(Completer<bool>)>{
    'throws': (c) => c.completeError(PlatformException(code: 'UNAVAILABLE')),
    'answers false': (c) => c.complete(false),
  }.entries) {
    launchTest('a launch that ${entry.key} after the screen was left', (
      tester,
    ) async {
      final launch = Completer<bool>();
      store.launches.add(() => launch.future);
      await open(tester);
      await buy(tester);
      expectInProgress(tester, _en);
      await tester.pumpWidget(const SizedBox());

      entry.value(launch);
      await pumpFor(tester, const Duration(milliseconds: 300));

      expect(tester.takeException(), isNull);
    });
  }
}
