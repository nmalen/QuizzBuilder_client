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
  late final AuthService auth = AuthService(now: g.clock.now);
  late http.Response Function() refresh;
  bool expired = false;
  int sendAttempts = 0;
  int accepted = 0;
  final List<DateTime> refreshTimes = [];
  final List<DateTime> sendTimes = [];

  int get refreshCalls => refreshTimes.length;

  /// Seconds from the first sending to each one, on the phone clock.
  List<double> get sendOffsets => _sinceFirstSend(sendTimes);

  /// Seconds from the first sending to each call of the refresh route.
  List<double> get refreshOffsets => _sinceFirstSend(refreshTimes);

  List<double> _sinceFirstSend(List<DateTime> times) => [
    for (final t in times) t.difference(sendTimes.first).inMilliseconds / 1000,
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
    refreshTimes.add(g.clock.now());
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
      // The last attempt falls inside the 16 s wait opened at 14 s. The call at
      // 30 s comes from the result polling that follows.
      expect(game.refreshOffsets, offsets([0, 2, 6, 14, 30]));
      expect(find.text(_l.duelSendRetry), findsNothing);

      await elapse(tester, game.g.clock, const Duration(seconds: 40));
      expect(game.sendAttempts, 5, reason: 'no retry after the deadline');
      // 60 s of result polling: one refresh call per wait.
      expect(game.refreshOffsets, offsets([0, 2, 6, 14, 30, 62]));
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
    // The attempts at 94 and 130 s fall inside a 60 s wait: no refresh call.
    expect(game.refreshOffsets, offsets([0, 2, 6, 14, 30, 62, 126]));
    expect(submission.isDone, isTrue);
  });

  /// Five refresh calls in a row fail, which leaves a 32 s wait running.
  Future<void> failFiveRefreshes(
    WidgetTester tester,
    _ExpiringGame game,
  ) async {
    for (final wait in [2, 4, 8, 16, 32]) {
      expect(await game.auth.refreshAccessToken(), isFalse);
      if (wait != 32) game.g.clock.advance(Duration(seconds: wait));
    }
    expect(game.refreshCalls, 5);
  }

  duelTest(
    'a wait already running: the first attempt asks for a token anyway',
    (tester, game) async {
      game.refresh = () => http.Response('{}', 503);
      await failFiveRefreshes(tester, game);

      game.refresh = _ExpiringGame.renewed;
      final submission = await sendWithWindow(
        tester,
        game,
        const Duration(seconds: 20),
      );
      expect(game.refreshCalls, 6);
      expect(game.accepted, 1);
      expect(submission.isDone, isTrue);
    },
  );

  duelTest(
    'a wait already running and the server still down: only the first attempt asks',
    (tester, game) async {
      game.refresh = () => http.Response('{}', 503);
      await failFiveRefreshes(tester, game);

      final submission = await sendWithWindow(
        tester,
        game,
        const Duration(seconds: 130),
      );
      // That failed call opened a 60 s wait, which the next attempts respect.
      await elapse(tester, game.g.clock, const Duration(seconds: 40));
      await _settle(tester);
      expect(game.sendOffsets.take(5), offsets([0, 2, 6, 14, 30]));
      expect(game.refreshCalls, 6, reason: 'nothing during the wait');

      game.refresh = _ExpiringGame.renewed;
      await elapse(tester, game.g.clock, const Duration(seconds: 30));
      await _settle(tester);
      expect(game.refreshCalls, 7);
      expect(game.accepted, 1);
      expect(submission.isDone, isTrue);
    },
  );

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
