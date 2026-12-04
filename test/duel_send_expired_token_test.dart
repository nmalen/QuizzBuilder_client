import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:QuizzBuilder/l10n/app_localizations_en.dart';
import 'package:QuizzBuilder/providers/duel_provider.dart';
import 'package:QuizzBuilder/services/auth_service.dart';
import 'package:QuizzBuilder/services/duel_service.dart';
import 'package:QuizzBuilder/ui/duel/duel_live_screen.dart';

import 'support/duel_game_support.dart';
import 'support/duel_live_support.dart';
import 'support/duel_scenario.dart';
import 'support/duel_test_support.dart';

final _l = AppLocalizationsEn();

/// A game during which the access token expires just as the answers are sent:
/// the duel routes answer 401 until the client holds a renewed token. The
/// refresh route answers whatever [refresh] says. The session, the services,
/// the provider and the screen are the real ones.
class _ExpiringGame {
  final Game g = Game();
  final AuthService auth = AuthService();
  late http.Response Function() refresh;
  bool expired = false;
  int sendAttempts = 0;
  int accepted = 0;
  int refreshCalls = 0;
  final List<DateTime> sendTimes = [];

  /// Seconds from the first sending to each one, on the phone clock.
  List<double> get sendOffsets => [
    for (final t in sendTimes)
      t.difference(sendTimes.first).inMilliseconds / 1000,
  ];

  static http.Response renewed() =>
      jsonResponse(200, {'access': 'access-2', 'refresh': 'refresh-2'});

  MockClient get duelClient => MockClient((request) async {
    final isSend = request.url.path.endsWith('/answers/');
    if (isSend) {
      expired = true;
      sendAttempts++;
      sendTimes.add(g.clock.now());
    }
    if (expired && request.headers['Authorization'] != 'Bearer access-2') {
      return errorResponse(401, 'token_not_valid');
    }
    if (isSend) accepted++;
    final forwarded = http.Request(request.method, request.url)
      ..body = request.body;
    return http.Response.fromStream(await g.s.server.client.send(forwarded));
  });

  MockClient get refreshClient => MockClient((request) async {
    refreshCalls++;
    return refresh();
  });

  /// Opens the game, answers question 1 and lets the three questions run out.
  Future<void> playToTheEnd(WidgetTester tester) async {
    await pumpLive(
      tester,
      duel: DuelProvider(
        service: DuelService(authService: auth, client: duelClient),
      ),
      home: DuelLiveScreen(
        duelId: 1,
        now: g.clock.now,
        retryEvery: const Duration(seconds: 2),
      ),
    );
    await _settle(tester);
    await elapse(tester, g.clock, const Duration(seconds: 10));
    await tester.tap(find.byKey(const ValueKey('duel-answer-3')));
    await tester.pump();
    await elapse(tester, g.clock, const Duration(seconds: 59));
    await _settle(tester);
  }
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await tester.pump(const Duration(milliseconds: 1));
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      'access_token': 'access-1',
      'refresh_token': 'refresh-1',
    });
  });

  void duelTest(
    String name,
    Future<void> Function(WidgetTester tester, _ExpiringGame game) body,
  ) {
    testWidgets(name, (tester) async {
      final game = _ExpiringGame();
      await game.auth.initialize();
      await http.runWithClient(() async {
        await body(tester, game);
        await tester.pumpWidget(const SizedBox());
      }, () => game.refreshClient);
    });
  }

  final transient = <String, http.Response Function()>{
    '429': () => http.Response('{}', 429),
    '503': () => http.Response('<html></html>', 503),
    'network error': Scenario.network,
  };

  for (final entry in transient.entries) {
    duelTest(
      'refresh unavailable (${entry.key}): the answers are sent again until accepted',
      (tester, game) async {
        var down = true;
        game.refresh = () => down ? entry.value() : _ExpiringGame.renewed();

        await game.playToTheEnd(tester);
        expect(game.accepted, 0);
        expect(find.text(_l.duelSendRetry), findsOneWidget);
        expect(find.text(_l.duelAnswersSent), findsNothing);

        down = false;
        await elapse(tester, game.g.clock, const Duration(seconds: 5));
        await _settle(tester);
        expect(game.accepted, 1);
        expect(find.text(_l.duelSendRetry), findsNothing);
        expect(find.text(_l.duelAnswersSent), findsOneWidget);
        expect(await game.auth.getRefreshToken(), 'refresh-2');
      },
    );
  }

  /// Each offset within half a second of the expected one.
  Matcher offsets(List<num> seconds) =>
      equals([for (final n in seconds) closeTo(n, 0.5)]);

  duelTest(
    'refresh unavailable until the deadline: spaced attempts that stop there',
    (tester, game) async {
      game.refresh = () => http.Response('{}', 503);

      await game.playToTheEnd(tester);
      // The sending starts with 20 s left: 2, 4, 8, then what remains.
      await elapse(tester, game.g.clock, const Duration(seconds: 40));
      await _settle(tester);
      expect(game.sendOffsets, offsets([0, 2, 6, 14, 20]));
      expect(find.text(_l.duelSendRetry), findsNothing);

      await elapse(tester, game.g.clock, const Duration(seconds: 40));
      expect(game.sendAttempts, 5, reason: 'no retry after the deadline');
      expect(game.accepted, 0);
      expect(await game.auth.getRefreshToken(), 'refresh-1');
    },
  );

  /// Sends answers with [window] left, outside any screen.
  Future<DuelSubmission> sendWithWindow(
    WidgetTester tester,
    _ExpiringGame game,
    Duration window,
  ) async {
    final provider = DuelProvider(
      service: DuelService(authService: game.auth, client: game.duelClient),
    );
    final submission = provider.submitAnswers(
      duelId: 1,
      answers: const [1, null, null],
      giveUpAt: game.g.clock.now().add(window),
      now: game.g.clock.now,
    );
    await _settle(tester);
    return submission;
  }

  duelTest('a long window: the waits are 2, 4, 8, 16 then 32 s', (
    tester,
    game,
  ) async {
    game.refresh = () => http.Response('{}', 429);

    final submission = await sendWithWindow(
      tester,
      game,
      const Duration(seconds: 130),
    );
    await elapse(tester, game.g.clock, const Duration(seconds: 200));
    await _settle(tester);
    expect(game.sendOffsets, offsets([0, 2, 6, 14, 30, 62, 94, 126, 130]));
    expect(game.refreshCalls, game.sendAttempts, reason: 'one per attempt');
    expect(submission.isDone, isTrue);
  });

  duelTest('signing out while the sending waits ends it', (tester, game) async {
    game.refresh = () => http.Response('{}', 503);

    final submission = await sendWithWindow(
      tester,
      game,
      const Duration(seconds: 130),
    );
    await game.auth.logout();
    await elapse(tester, game.g.clock, const Duration(seconds: 40));
    await _settle(tester);
    expect(game.sendAttempts, 2, reason: 'the one waiting, then no more');
    expect(submission.isDone, isTrue);
  });

  duelTest('refresh refused (401): the session is gone, nothing is retried', (
    tester,
    game,
  ) async {
    game.refresh = () => http.Response('{}', 401);

    await game.playToTheEnd(tester);
    await elapse(tester, game.g.clock, const Duration(seconds: 10));
    expect(game.sendAttempts, 1);
    expect(game.refreshCalls, 1);
    expect(find.text(_l.duelSendRetry), findsNothing);
    expect(await game.auth.getRefreshToken(), isNull);
  });
}
