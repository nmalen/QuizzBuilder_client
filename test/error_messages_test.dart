import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:QuizzBuilder/l10n/app_localizations.dart';
import 'package:QuizzBuilder/l10n/app_localizations_en.dart';
import 'package:QuizzBuilder/l10n/app_localizations_fr.dart';
import 'package:QuizzBuilder/services/api_exception.dart';
import 'package:QuizzBuilder/services/auth_failure.dart';
import 'package:QuizzBuilder/services/auth_service.dart';
import 'package:QuizzBuilder/services/catalog_service.dart';
import 'package:QuizzBuilder/services/credit_store_service.dart';
import 'package:QuizzBuilder/ui/error_messages.dart';
import 'package:QuizzBuilder/utils/register_throttle_message.dart';

final _en = AppLocalizationsEn();
final _fr = AppLocalizationsFr();

ApiException _status(int status, [String message = 'server text']) =>
    ApiException(message, statusCode: status);

void main() {
  group('the validated texts', () {
    final texts = <String, (String Function(AppLocalizations), String, String)>{
      'network': (
        (l) => l.errorNetwork,
        'Connexion impossible. Vérifiez votre connexion internet puis réessayez.',
        'Unable to connect. Check your internet connection and try again.',
      ),
      'session expired': (
        (l) => l.errorSessionExpired,
        'Session expirée. Veuillez vous reconnecter.',
        'Session expired. Please sign in again.',
      ),
      'server unavailable': (
        (l) => l.errorServerUnavailable,
        'Le serveur est indisponible pour le moment. Veuillez réessayer plus tard.',
        'The server is unavailable right now. Please try again later.',
      ),
      'store offers': (
        (l) => l.storeOffersUnavailable,
        "Certaines offres de la boutique n'ont pas pu être chargées pour le moment.",
        "Some store offers couldn't be loaded right now.",
      ),
      'purchase failed': (
        (l) => l.storePurchaseFailed,
        "L'achat n'a pas abouti. Merci de réessayer.",
        "The purchase didn't go through. Please try again.",
      ),
      'other account': (
        (l) => l.storeTransactionOtherAccount,
        'Cet achat est déjà associé à un autre compte.',
        'This purchase is already linked to another account.',
      ),
      'credentials': (
        (l) => l.authInvalidCredentials,
        'Email ou mot de passe incorrect.',
        'Invalid email or password.',
      ),
      'username taken': (
        (l) => l.authUsernameTaken,
        "Ce nom d'utilisateur est déjà pris.",
        'This username is already taken.',
      ),
      'username rejected': (
        (l) => l.authUsernameRejected,
        "Ce nom d'utilisateur n'est pas accepté. Choisissez-en un autre.",
        "This username isn't accepted. Please choose another one.",
      ),
      'password common': (
        (l) => l.authPasswordTooCommon,
        'Ce mot de passe est trop courant. Choisissez-en un autre.',
        'This password is too common. Please choose another one.',
      ),
      'password numeric': (
        (l) => l.authPasswordNumeric,
        'Le mot de passe ne peut pas contenir uniquement des chiffres.',
        "The password can't be made of digits only.",
      ),
      'password similar': (
        (l) => l.authPasswordTooSimilar,
        "Ce mot de passe ressemble trop à votre nom d'utilisateur ou à votre email. Choisissez-en un autre.",
        'This password is too close to your username or email. Please choose another one.',
      ),
      'password rejected': (
        (l) => l.authPasswordRejected,
        "Ce mot de passe n'est pas accepté. Choisissez-en un autre.",
        "This password isn't accepted. Please choose another one.",
      ),
      'registration failed': (
        (l) => l.authRegistrationFailed,
        'Échec de l’inscription. Veuillez réessayer.',
        'Registration failed. Please try again.',
      ),
      'login failed': (
        (l) => l.authLoginFailed,
        'Échec de la connexion. Veuillez réessayer.',
        'Login failed. Please try again.',
      ),
      'daily already done': (
        (l) => l.dailyAlreadyCompletedToday,
        "Défi quotidien déjà terminé aujourd'hui.",
        'Daily challenge already completed today.',
      ),
      'daily not synced': (
        (l) => l.dailyResultNotSynced,
        'Résultat quotidien non synchronisé.',
        'Daily result could not be synced.',
      ),
    };
    for (final entry in texts.entries) {
      test(entry.key, () {
        final (read, fr, en) = entry.value;
        expect(read(_fr), fr);
        expect(read(_en), en);
      });
    }
  });

  for (final l in [_en, _fr]) {
    group('${l.localeName}: shared categories', () {
      final cases = <String, (Object, String)>{
        'a timeout': (TimeoutException('slow'), l.errorNetwork),
        'a socket error': (const SocketException('down'), l.errorNetwork),
        'a TLS error': (const HandshakeException('tls'), l.errorNetwork),
        'an http client error': (
          http.ClientException('closed'),
          l.errorNetwork,
        ),
        'a network ApiException': (
          const ApiException.network(),
          l.errorNetwork,
        ),
        'a refused session': (
          const ApiException(
            'x',
            statusCode: 401,
            code: ApiException.sessionExpiredCode,
          ),
          l.errorSessionExpired,
        ),
        'a 401 with the session kept': (_status(401), l.errorGenericTryAgain),
        'a 429': (_status(429), l.errorTooManyRequests),
        'a 500': (_status(500), l.errorServerUnavailable),
        'a 503': (_status(503), l.errorServerUnavailable),
        'a 400': (_status(400), l.errorGenericTryAgain),
        'a plain exception': (Exception('boom'), l.errorGenericTryAgain),
        'a bad payload': (const FormatException('x'), l.errorGenericTryAgain),
        'a string': ('boom', l.errorGenericTryAgain),
      };
      for (final entry in cases.entries) {
        test(entry.key, () {
          expect(userErrorMessage(l, entry.value.$1), entry.value.$2);
          expect(storeErrorMessage(l, entry.value.$1), entry.value.$2);
        });
      }
    });

    group('${l.localeName}: store refusals', () {
      final cases = <String, (Object, String)>{
        'no credit': (
          _status(
            400,
            'Insufficient credits. Purchase credits to unlock this theme.',
          ),
          l.unlockThemeNoCredits,
        ),
        'already unlocked': (
          _status(400, 'Theme already unlocked'),
          l.unlockThemeAlreadyUnlocked('History'),
        ),
        'theme gone': (
          _status(404, 'Theme not found or inactive'),
          l.unlockThemeUnavailable,
        ),
        'pack too large': (
          _status(
            400,
            'Selected pack is larger than remaining premium themes to unlock (3 remaining).',
          ),
          l.storePackTooLargeForRemaining(l.storeQuestionPackCount(3)),
        ),
        'pack too large, no number': (
          _status(400, 'Selected pack is larger than expected'),
          l.errorGenericTryAgain,
        ),
        'other account': (_status(409), l.storeTransactionOtherAccount),
        'unknown product': (
          const UnknownStoreProductException('pack_9'),
          l.storeUnknownProductId('pack_9'),
        ),
        'a reworded sentence': (
          _status(400, 'Not enough credits'),
          l.errorGenericTryAgain,
        ),
        'a rejected receipt': (
          _status(400, 'Receipt verification failed'),
          l.errorGenericTryAgain,
        ),
        'the sentence on another status': (
          _status(500, 'Theme already unlocked'),
          l.errorServerUnavailable,
        ),
      };
      for (final entry in cases.entries) {
        test(entry.key, () {
          expect(
            storeErrorMessage(l, entry.value.$1, themeName: 'History'),
            entry.value.$2,
          );
        });
      }
    });

    group('${l.localeName}: authentication', () {
      String say(AuthAction action, Object cause, {String? code, int? wait}) =>
          authErrorMessage(
            l,
            AuthFailure(action, cause, code: code, retryAfterSeconds: wait),
          );
      ApiException field(Map<String, dynamic> details) =>
          ApiException('{raw}', statusCode: 400, details: details);

      test('start-up', () {
        expect(
          say(AuthAction.start, Exception('keystore')),
          l.errorGenericTryAgain,
        );
      });

      test('sign-in', () {
        expect(say(AuthAction.signIn, _status(401)), l.authInvalidCredentials);
        expect(say(AuthAction.signIn, _status(429)), l.errorTooManyRequests);
        expect(say(AuthAction.signIn, _status(502)), l.errorServerUnavailable);
        expect(say(AuthAction.signIn, _status(400)), l.errorGenericTryAgain);
        expect(say(AuthAction.signIn, TimeoutException('x')), l.errorNetwork);
        expect(
          say(
            AuthAction.signIn,
            _status(400),
            code: 'account_pending_deletion',
          ),
          l.pendingDeletionLoginBlockedMessage,
        );
      });

      test('sign-up', () {
        final refusals = <(Map<String, dynamic>, String)>[
          (
            {
              'email': [
                'A user is already registered with this e-mail address.',
              ],
            },
            l.emailAlreadyExists,
          ),
          (
            {
              'email': ['Enter a valid email address.'],
            },
            l.passwordResetInvalidEmail,
          ),
          (
            {
              'username': ['A user with that username already exists.'],
            },
            l.authUsernameTaken,
          ),
          (
            {
              'username': ['Enter a valid username.'],
            },
            l.authUsernameRejected,
          ),
          (
            {
              'password1': ['This password is too common.'],
            },
            l.authPasswordTooCommon,
          ),
          (
            {
              'password1': ['This password is entirely numeric.'],
            },
            l.authPasswordNumeric,
          ),
          (
            {
              'non_field_errors': [
                'The password is too similar to the email address.',
              ],
            },
            l.authPasswordTooSimilar,
          ),
          (
            {
              'password1': ['This password is too short.'],
            },
            l.authPasswordRejected,
          ),
          (
            {
              'non_field_errors': ['Something else.'],
            },
            l.authRegistrationFailed,
          ),
        ];
        for (final (details, expected) in refusals) {
          expect(
            say(AuthAction.signUp, field(details)),
            expected,
            reason: '$details',
          );
        }
        expect(
          say(AuthAction.signUp, _status(429), wait: 600),
          registerThrottledText(l, 600),
        );
        expect(say(AuthAction.signUp, _status(503)), l.errorServerUnavailable);
        expect(
          say(AuthAction.signUp, const SocketException('x')),
          l.errorNetwork,
        );
        expect(
          say(AuthAction.signUp, const FormatException('x')),
          l.authRegistrationFailed,
        );
      });

      test('password reset', () {
        expect(
          say(AuthAction.passwordReset, _status(429)),
          l.errorTooManyRequests,
        );
        expect(
          say(AuthAction.passwordReset, _status(500)),
          l.errorServerUnavailable,
        );
        expect(
          say(AuthAction.passwordReset, TimeoutException('x')),
          l.errorNetwork,
        );
        expect(
          say(AuthAction.passwordReset, _status(400)),
          l.passwordResetError,
        );
      });
    });
  }

  group('from the server answer to the message, through the real services', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({
        'access_token': 'access-1',
        'refresh_token': 'refresh-1',
      });
    });

    Future<AuthService> service() async {
      final auth = AuthService();
      await auth.initialize();
      return auth;
    }

    /// What [call] throws when the API answers [status] with [body], the
    /// refresh route answering [refresh].
    Future<Object> thrown(
      Future<void> Function(AuthService) call,
      int status,
      String body, {
      int refresh = 503,
    }) async {
      final auth = await service();
      try {
        await http.runWithClient(
          () => call(auth),
          () => MockClient(
            (request) async => request.url.path.endsWith('/auth/refresh/')
                ? http.Response('{}', refresh)
                : http.Response(body, status),
          ),
        );
      } catch (e) {
        return e;
      }
      fail('nothing was thrown');
    }

    String flat(String sentence) => jsonEncode({'error': sentence});

    test(
      'a flat refusal of the unlock keeps its sentence and status',
      () async {
        final e = await thrown(
          (a) => CreditStoreService(authService: a).unlockThemeWithCredit(7),
          400,
          flat('Insufficient credits. Purchase credits to unlock this theme.'),
        );
        expect(storeErrorMessage(_en, e), _en.unlockThemeNoCredits);
      },
    );

    test('a verification refused for another account', () async {
      final e = await thrown(
        (a) => CreditStoreService(
          authService: a,
        ).verifyCreditPurchase(storeType: 'google', receipt: 'r', packId: 1),
        409,
        flat('Transaction already associated with another user'),
      );
      expect(storeErrorMessage(_en, e), _en.storeTransactionOtherAccount);
    });

    test('an HTML error page: the server is unavailable', () async {
      final e = await thrown(
        (a) => CreditStoreService(
          authService: a,
        ).restoreCreditPurchases(storeType: 'google'),
        502,
        '<html></html>',
      );
      expect(storeErrorMessage(_en, e), _en.errorServerUnavailable);
    });

    const refusedToken =
        '{"error": {"code": "token_not_valid", "message": "x", "status_code": 401}}';

    test('a 401 whose renewal is refused: the session has expired', () async {
      final e = await thrown(
        (a) => CatalogService(authService: a).reportQuestionError(1),
        401,
        refusedToken,
        refresh: 401,
      );
      expect(userErrorMessage(_en, e), _en.errorSessionExpired);
    });

    test('a 401 whose renewal fails for now: not an expired session', () async {
      final e = await thrown(
        (a) => CatalogService(authService: a).reportQuestionError(1),
        401,
        refusedToken,
      );
      expect(userErrorMessage(_en, e), _en.errorGenericTryAgain);
    });

    test('the catalog and the statistics keep the status', () async {
      for (final call in <Future<void> Function(AuthService)>[
        (a) => CatalogService(authService: a).getAllThemes(),
        (a) => CatalogService(authService: a).getStatistics(),
        (a) => CreditStoreService(authService: a).getCreditPacks(),
        (a) => CreditStoreService(authService: a).getMyCredits(),
      ]) {
        final e = await thrown(call, 429, '{}');
        expect(userErrorMessage(_en, e), _en.errorTooManyRequests);
      }
    });
  });
}
