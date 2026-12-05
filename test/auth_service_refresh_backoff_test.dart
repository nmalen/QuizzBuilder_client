import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:QuizzBuilder/services/api_exception.dart';
import 'package:QuizzBuilder/services/auth_service.dart';
import 'package:QuizzBuilder/services/duel_service.dart';

http.Response _json(int status, Object body) => http.Response(
  jsonEncode(body),
  status,
  headers: {'content-type': 'application/json'},
);

http.Response _renewed() =>
    _json(200, {'access': 'access-2', 'refresh': 'refresh-2'});

http.Response _unavailable() => http.Response('<html></html>', 503);

http.Response _tooMany([String? retryAfter]) =>
    http.Response('{}', 429, headers: {'retry-after': ?retryAfter});

void main() {
  late AuthService auth;
  late DateTime start;
  late DateTime now;
  late FutureOr<http.Response> Function() answer;

  /// Seconds from [start] to each call that reached the refresh route.
  late List<double> calls;

  setUp(() async {
    SharedPreferences.setMockInitialValues({'user_data': '{"id": 1}'});
    FlutterSecureStorage.setMockInitialValues({
      'access_token': 'access-1',
      'refresh_token': 'refresh-1',
    });
    start = DateTime(2026, 12, 5, 12);
    now = start;
    calls = [];
    answer = _unavailable;
    auth = AuthService(now: () => now);
    await auth.initialize();
  });

  Future<http.Response> handle(http.Request request) async {
    if (request.url.path.endsWith('/auth/login/')) {
      return _json(200, {'access': 'access-new', 'refresh': 'refresh-new'});
    }
    if (request.url.path.endsWith('/auth/refresh/')) {
      calls.add(now.difference(start).inMilliseconds / 1000);
      return answer();
    }
    return _json(401, {
      'error': {'code': 'token_not_valid', 'message': 'x'},
    });
  }

  Future<T> serve<T>(Future<T> Function() body) =>
      http.runWithClient(body, () => MockClient(handle));

  Future<bool> refresh() => serve(auth.refreshAccessToken);

  void at(num seconds) =>
      now = start.add(Duration(milliseconds: (seconds * 1000).round()));

  /// Refreshes at [seconds] and tells whether the server was called.
  Future<bool> reaches(num seconds) async {
    at(seconds);
    final before = calls.length;
    await refresh();
    return calls.length > before;
  }

  /// Fails often enough for the next wait to be [AuthService.refreshRetryDelays]
  /// at index [count] - 1; returns the time of the last failure.
  Future<num> failInARow(int count) async {
    var time = 0;
    for (var i = 0; i < count; i++) {
      if (i > 0) time += AuthService.refreshRetryDelays[i - 1].inSeconds;
      expect(await reaches(time), isTrue, reason: 'failure ${i + 1}');
    }
    return time;
  }

  group('a burst of duel polls during an outage', () {
    /// Polls the real duel service every [every] for [total], each poll
    /// answered 401 while the refresh route fails.
    Future<void> poll(Duration every, Duration total) async {
      final service = DuelService(
        authService: auth,
        client: MockClient(handle),
      );
      await serve(() async {
        for (var t = Duration.zero; t <= total; t += every) {
          now = start.add(t);
          await expectLater(service.getDuel(1), throwsA(isA<ApiException>()));
        }
      });
    }

    for (final every in [1, 2]) {
      for (final entry in <int, List<double>>{
        20: [0, 2, 6, 14],
        60: [0, 2, 6, 14, 30],
        300: [0, 2, 6, 14, 30, 62, 122, 182, 242],
      }.entries) {
        test(
          'every $every s for ${entry.key} s: ${entry.value.length} refresh calls',
          () async {
            await poll(Duration(seconds: every), Duration(seconds: entry.key));
            expect(calls, entry.value);
            expect(await auth.getRefreshToken(), 'refresh-1');
          },
        );
      }
    }
  });

  group('what opens a wait', () {
    for (final entry in <String, FutureOr<http.Response> Function()>{
      '400': () => http.Response('{}', 400),
      '429': _tooMany,
      '500': () => http.Response('{}', 500),
      '503': _unavailable,
      'a socket error': () => throw const SocketException('down'),
      'a timeout': () => throw TimeoutException('slow'),
      'a TLS error': () => throw const HandshakeException('tls'),
      'a client error': () => throw http.ClientException('closed'),
    }.entries) {
      test('${entry.key}: nothing is sent for 2 s', () async {
        answer = entry.value;
        expect(await reaches(0), isTrue);
        expect(await reaches(0), isFalse);
        expect(await reaches(1.999), isFalse);
        expect(await reaches(2), isTrue);
        expect(await auth.getRefreshToken(), 'refresh-1');
      });
    }

    test('the waits are 2, 4, 8, 16, 32 then 60 s at most', () async {
      var time = 0;
      for (final wait in [2, 4, 8, 16, 32, 60, 60, 60]) {
        expect(await reaches(time), isTrue, reason: 'call at $time s');
        expect(await reaches(time + wait - 0.001), isFalse, reason: '$wait s');
        time += wait;
      }
    });

    test(
      'while waiting, false is returned even if the server is back',
      () async {
        expect(await reaches(0), isTrue);
        answer = _renewed;
        at(1);
        expect(await refresh(), isFalse);
        expect(calls, [0]);
        expect(await auth.getAccessToken(), 'access-1');
      },
    );

    test('a phone clock set back does not stretch the wait', () async {
      await failInARow(6);
      expect(await reaches(-3600), isTrue);
    });
  });

  group('Retry-After on a 429', () {
    for (final entry in <String, ({String? header, int wait})>{
      'longer than the wait': (header: '90', wait: 90),
      'shorter than the wait': (header: '1', wait: 2),
      'missing': (header: null, wait: 2),
      'not a number': (header: 'soon', wait: 2),
      'negative': (header: '-5', wait: 2),
    }.entries) {
      test('${entry.key}: ${entry.value.wait} s', () async {
        answer = () => _tooMany(entry.value.header);
        expect(await reaches(0), isTrue);
        expect(await reaches(entry.value.wait - 0.001), isFalse);
        expect(await reaches(entry.value.wait), isTrue);
      });
    }

    test('shorter than a later step of the sequence: the step wins', () async {
      final last = await failInARow(4);
      answer = () => _tooMany('5');
      expect(await reaches(last + 16), isTrue);
      expect(await reaches(last + 16 + 31.999), isFalse);
      expect(await reaches(last + 16 + 32), isTrue);
    });

    test('ignored on another status', () async {
      answer = () => http.Response('{}', 503, headers: {'retry-after': '90'});
      expect(await reaches(0), isTrue);
      expect(await reaches(2), isTrue);
    });
  });

  group('what restarts the sequence', () {
    Future<void> expectFreshSequence(num from) async {
      answer = _unavailable;
      expect(await reaches(from), isTrue, reason: 'sent at once');
      expect(await reaches(from + 1.999), isFalse);
      expect(await reaches(from + 2), isTrue, reason: 'back to 2 s');
    }

    test('a 200', () async {
      final last = await failInARow(5);
      answer = _renewed;
      expect(await reaches(last + 32), isTrue);
      await expectFreshSequence(last + 32);
    });

    test('a 401, which clears the session', () async {
      final last = await failInARow(5);
      answer = () => _json(401, {});
      expect(await reaches(last + 32), isTrue);
      expect(await auth.getRefreshToken(), isNull);
      await serve(() => auth.login(identifier: 'someone', password: 'x'));
      await expectFreshSequence(last + 32);
    });

    test('a sign-out', () async {
      final last = await failInARow(6);
      await auth.logout();
      await serve(() => auth.login(identifier: 'someone', password: 'x'));
      await expectFreshSequence(last);
    });
  });

  group('calls in flight together', () {
    /// Sends two refreshes before either is answered, then delivers [first]
    /// and [second] in that order, running [between] in the middle.
    Future<List<bool>> twoAtOnce(
      http.Response first,
      http.Response second, {
      Future<void> Function()? between,
    }) {
      final releaseFirst = Completer<http.Response>();
      final releaseSecond = Completer<http.Response>();
      final bothLeft = Completer<void>();
      var sent = 0;
      answer = () {
        sent++;
        if (sent == 1) return releaseFirst.future;
        bothLeft.complete();
        return releaseSecond.future;
      };
      return serve(() async {
        final a = auth.refreshAccessToken();
        final b = auth.refreshAccessToken();
        await bothLeft.future;
        releaseFirst.complete(first);
        final firstResult = await a;
        await between?.call();
        releaseSecond.complete(second);
        return [firstResult, await b];
      });
    }

    test('two failures count as one', () async {
      expect(await twoAtOnce(_unavailable(), _unavailable()), [false, false]);
      answer = _unavailable;
      expect(await reaches(2), isTrue);
      expect(await reaches(6), isTrue, reason: 'second step, not third');
    });

    test('a later failure does not shorten a longer Retry-After', () async {
      await twoAtOnce(_tooMany('90'), _unavailable());
      expect(await reaches(89.999), isFalse);
      expect(await reaches(90), isTrue);
    });

    test('a failure arriving after a success opens no wait', () async {
      expect(await twoAtOnce(_renewed(), _unavailable()), [true, false]);
      answer = _unavailable;
      expect(await reaches(0), isTrue);
    });

    test('a failure arriving after a new sign-in opens no wait', () async {
      final left = Completer<void>();
      final release = Completer<http.Response>();
      answer = () {
        left.complete();
        return release.future;
      };
      await serve(() async {
        final pending = auth.refreshAccessToken();
        await left.future;
        await auth.logout();
        await auth.login(identifier: 'someone', password: 'x');
        release.complete(_unavailable());
        expect(await pending, isFalse);
      });
      answer = _unavailable;
      expect(await reaches(0), isTrue);
    });
  });
}
