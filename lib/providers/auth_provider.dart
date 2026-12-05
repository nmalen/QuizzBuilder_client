import 'package:flutter/material.dart';
import '../models/user.dart';
import '../services/auth_failure.dart';
import '../services/auth_service.dart';

class AuthProvider extends ChangeNotifier {
  final AuthService _authService;
  User? _user;
  bool _isLoggedIn = false;
  bool _isLoading = false;
  bool _isInitialized = false;
  AuthFailure? _error;
  String? _errorCode;
  bool _registrationPending = false;
  bool _registerThrottled = false;
  int? _registerRetryAfterSeconds;

  AuthProvider({required AuthService authService}) : _authService = authService;

  /// Runs at sign-out **before** the auth token is erased (the server still
  /// has to know who is asking): removes this phone from the account's push
  /// notifications. A failure or a delay never prevents signing out.
  Future<void> Function()? beforeLogout;

  // Getters
  User? get user => _user;
  bool get isLoggedIn => _isLoggedIn;
  bool get isLoading => _isLoading;

  /// True once [initialize] has finished (stored session read, token
  /// refresh attempted). Deep links wait for it before deciding what to do.
  bool get isInitialized => _isInitialized;
  AuthFailure? get error => _error;
  String? get errorCode => _errorCode;

  /// A sign-up succeeded and the sign-in screen has not said so yet.
  bool get registrationPending => _registrationPending;

  /// The last registration was refused by the rate limit (HTTP 429).
  bool get registerThrottled => _registerThrottled;

  /// Seconds the API says to wait after that 429, or null if it did not say.
  int? get registerRetryAfterSeconds => _registerRetryAfterSeconds;
  AuthService get authService => _authService;

  void clearRegistrationPending() {
    _registrationPending = false;
    notifyListeners();
  }

  /// Initialize auth state from stored data
  Future<void> initialize() async {
    _isLoading = true;
    _error = null;
    _errorCode = null;
    notifyListeners();

    try {
      await _authService.initialize();

      if (await _authService.isLoggedIn()) {
        _user = await _authService.getStoredUser();
        // Trust the cached session immediately so an offline user keeps
        // access to their already-downloaded quizzes without re-logging in.
        _isLoggedIn = true;

        // Refresh the access token in the background to avoid stale tokens.
        // refreshAccessToken() only clears the session when the server
        // explicitly rejects the refresh token; a network failure leaves
        // the cached session untouched.
        final refreshed = await _authService.refreshAccessToken();
        if (!refreshed) {
          final stillHasSession = await _authService.isLoggedIn();
          _isLoggedIn = stillHasSession;
          if (!stillHasSession) {
            _user = null;
          }
        }
      }
    } catch (e) {
      debugPrint('[AUTH] Initialization failed: $e');
      _error = AuthFailure(AuthAction.start, e);
    }

    _isLoading = false;
    _isInitialized = true;
    notifyListeners();
  }

  /// Register new user
  Future<bool> register({
    required String email,
    required String username,
    required String password1,
    required String password2,
    String? invitationCode,
    bool newsEmailsOptIn = false,
  }) async {
    _isLoading = true;
    _error = null;
    _errorCode = null;
    notifyListeners();

    final result = await _authService.register(
      email: email,
      username: username,
      password1: password1,
      password2: password2,
      invitationCode: invitationCode,
      newsEmailsOptIn: newsEmailsOptIn,
    );

    _isLoading = false;

    if (result['success']) {
      _error = null;
      _registrationPending = true;
      _registerThrottled = false;
      _registerRetryAfterSeconds = null;
    } else {
      _registrationPending = false;
      _registerThrottled = result['status_code'] == 429;
      _registerRetryAfterSeconds = _registerThrottled
          ? result['retry_after_seconds'] as int?
          : null;
      _error = AuthFailure(
        AuthAction.signUp,
        result['cause'] as Object,
        retryAfterSeconds: _registerRetryAfterSeconds,
      );
    }

    notifyListeners();
    return result['success'];
  }

  /// Login user
  Future<bool> login({required String identifier, required String password}) async {
    _isLoading = true;
    _error = null;
    _errorCode = null;
    notifyListeners();

    final result = await _authService.login(identifier: identifier, password: password);

    _isLoading = false;

    if (result['success']) {
      _user = result['user'];
      _isLoggedIn = true;
      _error = null;
      _errorCode = null;
    } else {
      _errorCode = result['error_code']?.toString();
      _error = AuthFailure(
        AuthAction.signIn,
        result['cause'] as Object,
        code: _errorCode,
      );
      _isLoggedIn = false;
    }

    notifyListeners();
    return result['success'];
  }

  /// Request a password reset email.
  ///
  /// Leaves [isLoading] alone: the sign-in screen stays up and announces the
  /// outcome itself. That screen stays usable meanwhile, so an answer arriving
  /// after a sign-in, sign-up or sign-out has started leaves [error] to it.
  Future<bool> requestPasswordReset({required String email}) async {
    _error = null;
    _errorCode = null;
    notifyListeners();

    // Each of those actions raises [isLoading] and tells the listeners.
    var overtaken = false;
    void watchOtherActions() => overtaken = overtaken || _isLoading;
    addListener(watchOtherActions);
    final result = await _authService.requestPasswordReset(email: email);
    removeListener(watchOtherActions);

    if (!overtaken) {
      _error = result['success']
          ? null
          : AuthFailure(AuthAction.passwordReset, result['cause'] as Object);
      notifyListeners();
    }
    return result['success'];
  }

  /// Logout user
  Future<void> logout() async {
    _isLoading = true;
    notifyListeners();

    try {
      await beforeLogout?.call();
    } catch (_) {
      // Signing out comes first.
    }
    await _authService.logout();
    _user = null;
    _isLoggedIn = false;
    _error = null;
    _errorCode = null;

    _isLoading = false;
    notifyListeners();
  }

  /// Refresh access token.
  ///
  /// Returns false both when the refresh failed due to a network issue
  /// (session kept intact) and when the server explicitly invalidated the
  /// session (session cleared). Callers that redirect to the login screen
  /// on failure should check [isLoggedIn] afterwards to tell the two apart.
  Future<bool> refreshToken() async {
    final success = await _authService.refreshAccessToken();
    if (!success) {
      final stillHasSession = await _authService.isLoggedIn();
      if (!stillHasSession) {
        _isLoggedIn = false;
        _user = null;
      }
    }
    notifyListeners();
    return success;
  }
}
