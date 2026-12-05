/// What the player was doing when an authentication call failed.
enum AuthAction { start, signIn, signUp, passwordReset }

/// A failed authentication call, kept as data: the screen words it.
class AuthFailure {
  const AuthFailure(
    this.action,
    this.cause, {
    this.code,
    this.retryAfterSeconds,
  });

  final AuthAction action;

  /// An `ApiException` when the server answered, else what was thrown.
  final Object cause;

  /// The server's stable error code, when it gave one.
  final String? code;

  /// The wait announced by a sign-up rate limit.
  final int? retryAfterSeconds;
}
