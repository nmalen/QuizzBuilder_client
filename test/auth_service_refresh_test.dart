import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:QuizzBuilder/services/auth_service.dart';

const _userKey = 'user_data';

http.Response _json(int status, Object body) => http.Response(
  jsonEncode(body),
  status,
  headers: {'content-type': 'application/json'},
);

http.Response _pair(String access, String refresh) =>
    _json(200, {'access': access, 'refresh': refresh});

http.Response _signIn(String access, String refresh) => _json(200, {
  'access': access,
  'refresh': refresh,
  'user': {'id': 1, 'username': 'someone', 'email': 'someone@example.test'},
});

String _sentRefresh(http.Request r) =>
    (jsonDecode(r.body) as Map<String, dynamic>)['refresh'] as String;

/// Once [armed], the next read of the refresh token hands back the value read
/// before a whole sign-out ran.
class _SignOutAfterRead extends AuthService {
  bool armed = false;

  @override
  Future<String?> getRefreshToken() async {
    final value = await super.getRefreshToken();
    if (armed) {
      armed = false;
      await logout();
    }
    return value;
  }
}

void main() {
  late AuthService auth;

  setUp(() async {
    SharedPreferences.setMockInitialValues({_userKey: '{"id": 1}'});
    FlutterSecureStorage.setMockInitialValues({
      'access_token': 'access-1',
      'refresh_token': 'refresh-1',
    });
    auth = AuthService();
    await auth.initialize();
  });

  Future<T> serve<T>(
    Future<T> Function() body,
    FutureOr<http.Response> Function(http.Request) handler,
  ) => http.runWithClient(
    body,
    () => MockClient((request) async => handler(request)),
  );

  Future<bool> refresh(
    FutureOr<http.Response> Function(http.Request) handler,
  ) => serve(auth.refreshAccessToken, handler);

  Future<void> expectStored(String? access, String? refreshToken) async {
    expect(await auth.getAccessToken(), access, reason: 'access token');
    expect(await auth.getRefreshToken(), refreshToken, reason: 'refresh token');
  }

  Future<bool> hasStoredUser() async =>
      (await SharedPreferences.getInstance()).containsKey(_userKey);

  Future<void> expectSessionUntouched() async {
    await expectStored('access-1', 'refresh-1');
    expect(await hasStoredUser(), isTrue, reason: 'stored user');
  }

  group('accepted', () {
    test('a new refresh token replaces both tokens', () async {
      expect(await refresh((r) => _pair('access-2', 'refresh-2')), isTrue);
      await expectStored('access-2', 'refresh-2');
    });

    for (final entry in <String, Map<String, Object?>>{
      'no refresh token': {'access': 'access-2'},
      'a null refresh token': {'access': 'access-2', 'refresh': null},
      'an empty refresh token': {'access': 'access-2', 'refresh': ''},
    }.entries) {
      test('an answer with ${entry.key} keeps the stored one', () async {
        expect(await refresh((r) => _json(200, entry.value)), isTrue);
        await expectStored('access-2', 'refresh-1');
      });
    }

    test(
      'sign-in then two refreshes: the second sends the token the first received',
      () async {
        FlutterSecureStorage.setMockInitialValues({});
        final sent = <String>[];
        var issued = 1;
        await serve(
          () async {
            final login = await auth.login(
              identifier: 'someone',
              password: 'x',
            );
            expect(login['success'], isTrue);
            expect(await auth.refreshAccessToken(), isTrue);
            expect(await auth.refreshAccessToken(), isTrue);
          },
          (r) {
            if (r.url.path.endsWith('/auth/login/')) {
              return _signIn('access-1', 'refresh-1');
            }
            sent.add(_sentRefresh(r));
            issued++;
            return _pair('access-$issued', 'refresh-$issued');
          },
        );
        expect(sent, ['refresh-1', 'refresh-2']);
        await expectStored('access-3', 'refresh-3');
      },
    );
  });

  group('refused or unavailable', () {
    test('401 clears the session', () async {
      expect(await refresh((r) => _json(401, {})), isFalse);
      await expectStored(null, null);
      expect(await hasStoredUser(), isFalse);
    });

    for (final status in [400, 403, 404, 429, 500, 502, 503]) {
      test('$status leaves the session intact', () async {
        expect(
          await refresh((r) => http.Response('<html></html>', status)),
          isFalse,
        );
        await expectSessionUntouched();
      });
    }

    for (final error in <Object>[
      const SocketException('down'),
      TimeoutException('slow'),
      const HandshakeException('tls'),
      http.ClientException('closed'),
    ]) {
      test('${error.runtimeType} leaves the session intact', () async {
        expect(await refresh((r) => throw error), isFalse);
        await expectSessionUntouched();
      });
    }

    test('without a stored refresh token nothing is sent', () async {
      FlutterSecureStorage.setMockInitialValues({});
      var calls = 0;
      expect(
        await refresh((r) {
          calls++;
          return _pair('access-2', 'refresh-2');
        }),
        isFalse,
      );
      expect(calls, 0);
    });
  });

  group('session changed while the answer was on its way', () {
    /// Starts a refresh, runs [meanwhile] once the request has left, then
    /// delivers [answer].
    Future<bool> lateAnswer(
      http.Response answer,
      Future<void> Function() meanwhile,
    ) async {
      final left = Completer<void>();
      final release = Completer<void>();
      return serve(
        () async {
          final pending = auth.refreshAccessToken();
          await left.future;
          await meanwhile();
          release.complete();
          return pending;
        },
        (r) async {
          if (r.url.path.endsWith('/auth/login/')) {
            return _signIn('access-new', 'refresh-new');
          }
          left.complete();
          await release.future;
          return answer;
        },
      );
    }

    Future<void> signInAgain() async {
      await auth.logout();
      await auth.login(identifier: 'someone', password: 'x');
    }

    test('signed out: a late 200 brings nothing back', () async {
      expect(
        await lateAnswer(_pair('access-2', 'refresh-2'), auth.logout),
        isFalse,
      );
      await expectStored(null, null);
    });

    test(
      'sign-out starting as the answer arrives: nothing comes back',
      () async {
        Future<void>? signingOut;
        final accepted = await refresh((r) {
          signingOut = auth.logout();
          return _pair('access-2', 'refresh-2');
        });
        await signingOut;
        expect(accepted, isFalse);
        await expectStored(null, null);
      },
    );

    test(
      'sign-out while the stored token is being checked: nothing comes back',
      () async {
        final signingOut = _SignOutAfterRead();
        await signingOut.initialize();
        auth = signingOut;
        final accepted = await refresh((r) {
          signingOut.armed = true;
          return _pair('access-2', 'refresh-2');
        });
        expect(signingOut.armed, isFalse, reason: 'the sign-out did happen');
        expect(accepted, isFalse);
        await expectStored(null, null);
      },
    );

    test('signed in again: a late 200 keeps the new session', () async {
      expect(
        await lateAnswer(_pair('access-2', 'refresh-2'), signInAgain),
        isFalse,
      );
      await expectStored('access-new', 'refresh-new');
    });

    test('signed in again: a late 401 keeps the new session', () async {
      expect(await lateAnswer(_json(401, {}), signInAgain), isFalse);
      await expectStored('access-new', 'refresh-new');
      expect(await hasStoredUser(), isTrue);
    });

    /// Two refreshes sent with the same token; the first one is answered with
    /// a new pair before [second] reaches the second one.
    Future<List<bool>> twoAtOnce(http.Response second) {
      final secondLeft = Completer<void>();
      final release = Completer<void>();
      var calls = 0;
      return serve(
        () async {
          final first = auth.refreshAccessToken();
          final other = auth.refreshAccessToken();
          final firstResult = await first;
          release.complete();
          return [firstResult, await other];
        },
        (r) async {
          expect(_sentRefresh(r), 'refresh-1');
          if (++calls == 1) {
            await secondLeft.future;
            return _pair('access-2', 'refresh-2');
          }
          secondLeft.complete();
          await release.future;
          return second;
        },
      );
    }

    test(
      'concurrent refreshes: the late 200 does not overwrite, both succeed',
      () async {
        expect(await twoAtOnce(_pair('access-3', 'refresh-3')), [true, true]);
        await expectStored('access-2', 'refresh-2');
      },
    );

    test(
      'concurrent refreshes: a late 401 does not clear the renewed session',
      () async {
        expect(await twoAtOnce(_json(401, {})), [true, true]);
        await expectStored('access-2', 'refresh-2');
        expect(await hasStoredUser(), isTrue);
      },
    );
  });
}
