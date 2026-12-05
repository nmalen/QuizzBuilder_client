import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../l10n/app_localizations.dart';
import '../services/api_exception.dart';
import '../services/auth_failure.dart';
import '../services/credit_store_service.dart';
import '../utils/register_throttle_message.dart';

/// Every failure shown to the player goes through this file: the translated
/// text is chosen from what the error is, and the error's own text (exception,
/// server sentence) is never part of it.

/// The translated message for a failed call.
String userErrorMessage(AppLocalizations l, Object error) =>
    _knownErrorMessage(l, error) ?? l.errorGenericTryAgain;

/// The message of the categories every screen shares, or null.
String? _knownErrorMessage(AppLocalizations l, Object error) {
  if (error is TimeoutException ||
      error is SocketException ||
      error is HandshakeException ||
      error is http.ClientException) {
    return l.errorNetwork;
  }
  if (error is! ApiException) return null;
  if (error.isNetworkError) return l.errorNetwork;
  if (error.isSessionExpired) return l.errorSessionExpired;
  if (error.isRateLimited) return l.errorTooManyRequests;
  if ((error.statusCode ?? 0) >= 500) return l.errorServerUnavailable;
  return null;
}

/// The sentences of the store routes. Their refusals carry no code: they are
/// told apart by status and exact English text, and a sentence the server
/// rewords falls back to the generic message.
class _StoreRefusals {
  static const insufficientCredits =
      'Insufficient credits. Purchase credits to unlock this theme.';
  static const alreadyUnlocked = 'Theme already unlocked';
  static const themeNotFound = 'Theme not found or inactive';
  static const packTooLarge = 'Selected pack is larger than';
  static final remaining = RegExp(r'\((\d+) remaining\)');
}

/// The translated message for a failed purchase, restore or theme unlock.
/// [themeName] is needed to say that a theme is already unlocked.
String storeErrorMessage(
  AppLocalizations l,
  Object error, {
  String? themeName,
}) {
  if (error is UnknownStoreProductException) {
    return l.storeUnknownProductId(error.productId);
  }
  if (error is ApiException) {
    final status = error.statusCode;
    // Only the purchase verification answers 409: the transaction belongs to
    // another account.
    if (status == 409) return l.storeTransactionOtherAccount;
    if (status == 404 && error.message == _StoreRefusals.themeNotFound) {
      return l.unlockThemeUnavailable;
    }
    if (status == 400) {
      if (error.message == _StoreRefusals.insufficientCredits) {
        return l.unlockThemeNoCredits;
      }
      if (error.message == _StoreRefusals.alreadyUnlocked &&
          themeName != null) {
        return l.unlockThemeAlreadyUnlocked(themeName);
      }
      if (error.message.startsWith(_StoreRefusals.packTooLarge)) {
        final match = _StoreRefusals.remaining.firstMatch(error.message);
        final count = int.tryParse(match?.group(1) ?? '');
        if (count != null) {
          return l.storePackTooLargeForRemaining(
            l.storeQuestionPackCount(count),
          );
        }
      }
    }
  }
  return userErrorMessage(l, error);
}

/// The translated message for a failed start-up, sign-in, sign-up or password
/// reset request.
String authErrorMessage(AppLocalizations l, AuthFailure failure) {
  if (failure.code == 'account_pending_deletion') {
    return l.pendingDeletionLoginBlockedMessage;
  }
  final cause = failure.cause;
  switch (failure.action) {
    case AuthAction.start:
      return l.errorGenericTryAgain;
    case AuthAction.signIn:
      if (cause is ApiException && cause.statusCode == 401) {
        return l.authInvalidCredentials;
      }
      return userErrorMessage(l, cause);
    case AuthAction.signUp:
      if (cause is ApiException) {
        if (cause.isRateLimited) {
          return registerThrottledText(l, failure.retryAfterSeconds);
        }
        if (cause.statusCode == 400) {
          final refused = _refusedSignUpField(l, cause.details);
          if (refused != null) return refused;
        }
      }
      return _knownErrorMessage(l, cause) ?? l.authRegistrationFailed;
    case AuthAction.passwordReset:
      return _knownErrorMessage(l, cause) ?? l.passwordResetError;
  }
}

/// The message for the field a sign-up was refused on, read from the envelope's
/// `details`. Which rule refused it is told by the server's English sentence.
String? _refusedSignUpField(AppLocalizations l, Map<String, dynamic>? details) {
  if (details == null) return null;
  final email = _fieldText(details['email']);
  if (email != null) {
    return email.contains('already registered')
        ? l.emailAlreadyExists
        : l.passwordResetInvalidEmail;
  }
  final username = _fieldText(details['username']);
  if (username != null) {
    return username.contains('already exists')
        ? l.authUsernameTaken
        : l.authUsernameRejected;
  }
  const passwordFields = ['password1', 'password2', 'password'];
  final password = [
    for (final field in [...passwordFields, 'non_field_errors'])
      ?_fieldText(details[field]),
  ].join(' ');
  if (password.contains('too common')) return l.authPasswordTooCommon;
  if (password.contains('entirely numeric')) return l.authPasswordNumeric;
  if (password.contains('too similar')) return l.authPasswordTooSimilar;
  return passwordFields.any(details.containsKey)
      ? l.authPasswordRejected
      : null;
}

String? _fieldText(Object? value) {
  if (value is List) return value.join(' ').toLowerCase();
  if (value is String) return value.toLowerCase();
  return null;
}
