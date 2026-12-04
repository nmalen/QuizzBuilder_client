import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../config/api_config.dart';
import '../models/user.dart';

class AuthService {
  final String baseUrl = ApiConfig.baseUrl;
  final FlutterSecureStorage _secureStorage = const FlutterSecureStorage();
  late SharedPreferences _prefs;

  static const String _accessTokenKey = 'access_token';
  static const String _refreshTokenKey = 'refresh_token';
  static const String _userKey = 'user_data';

  Future<void> initialize() async {
    _prefs = await SharedPreferences.getInstance();
  }

  /// Check if user is already logged in
  Future<bool> isLoggedIn() async {
    final token = await getAccessToken();
    return token != null && token.isNotEmpty;
  }

  /// Get stored access token
  Future<String?> getAccessToken() async {
    return await _secureStorage.read(key: _accessTokenKey);
  }

  /// Get stored refresh token
  Future<String?> getRefreshToken() async {
    return await _secureStorage.read(key: _refreshTokenKey);
  }

  /// Get stored user data
  Future<User?> getStoredUser() async {
    final userData = _prefs.getString(_userKey);
    if (userData != null) {
      return User.fromJson(jsonDecode(userData));
    }
    return null;
  }

  /// Register new user
  Future<Map<String, dynamic>> register({
    required String email,
    required String username,
    required String password1,
    required String password2,
    String? invitationCode,
    bool newsEmailsOptIn = false,
  }) async {
    try {
      // Never log the request body: it carries the password.
      debugPrint('[REGISTER] Request: ${ApiConfig.authRegisterEndpoint}');

      final response = await http
          .post(
            Uri.parse('$baseUrl${ApiConfig.authRegisterEndpoint}'),
            headers: ApiConfig.defaultHeaders,
            body: jsonEncode({
              'email': email,
              'username': username,
              'password1': password1,
              'password2': password2,
              // Optional invitation code (duel): sent only when filled in.
              if (invitationCode != null && invitationCode.isNotEmpty)
                'invitation_code': invitationCode,
              // Explicit consent to news e-mails: always sent, false when the
              // box was left unticked.
              'news_emails_opt_in': newsEmailsOptIn,
            }),
          )
          .timeout(
            ApiConfig.connectionTimeout,
            onTimeout: () => throw Exception('Connection timeout'),
          );

      debugPrint('[REGISTER] Response status: ${response.statusCode}');

      if (response.statusCode == 201) {
        final responseData = jsonDecode(response.body);
        debugPrint('[REGISTER] Registration success');
        // Use backend message if available
        String backendMsg = '';
        if (responseData is Map && responseData.containsKey('detail')) {
          backendMsg = responseData['detail'].toString();
        }
        return {
          'success': true,
          'message': backendMsg.isNotEmpty
              ? backendMsg
              : 'Registration successful. Please verify your email.',
        };
      } else {
        final errorData = jsonDecode(response.body);
        debugPrint('[REGISTER] Registration failed: $errorData');
        String message = 'Registration failed';
        // Try to extract a specific error message for email already used
        if (errorData is Map && errorData.containsKey('error')) {
          final err = errorData['error'];
          if (err is Map && err.containsKey('details')) {
            final details = err['details'];
            if (details is Map && details.containsKey('email')) {
              final emailErrors = details['email'];
              if (emailErrors is List &&
                  emailErrors.any(
                    (e) => e.toString().toLowerCase().contains(
                      'already registered',
                    ),
                  )) {
                message = 'An account with this email already exists.';
              } else {
                message = emailErrors.join(' ');
              }
            } else if (details is Map && details.containsKey('username')) {
              final usernameErrors = details['username'];
              if (usernameErrors is List &&
                  usernameErrors.any(
                    (e) =>
                        e.toString().toLowerCase().contains('already exists'),
                  )) {
                message = 'This username is already taken.';
              } else {
                message = usernameErrors.join(' ');
              }
            } else if (err.containsKey('message')) {
              message = err['message'].toString();
            }
          } else if (err.containsKey('message')) {
            message = err['message'].toString();
          }
        } else if (errorData.containsKey('detail')) {
          message = errorData['detail'].toString();
        }
        return {
          'success': false,
          'message': message,
          'errors': errorData,
          // Lets the screen tell a rate limit (429) from other refusals and
          // say when to retry, without reading the server's English text.
          'status_code': response.statusCode,
          if (response.statusCode == 429)
            'retry_after_seconds': _retryAfterSeconds(errorData),
        };
      }
    } catch (e) {
      debugPrint('[REGISTER] Exception: $e');
      return {'success': false, 'message': 'Error: ${e.toString()}'};
    }
  }

  /// The wait the API announces in a 429: `error.details.retry_after_seconds`.
  /// Null when the field is missing or is not a whole number. The range is
  /// judged by whoever shows it. The English message text is never read.
  static int? _retryAfterSeconds(Object? errorData) {
    if (errorData is! Map) return null;
    final error = errorData['error'];
    if (error is! Map) return null;
    final details = error['details'];
    if (details is! Map) return null;
    final value = details['retry_after_seconds'];
    return value is int ? value : null;
  }

  /// Login user and store tokens
  Future<Map<String, dynamic>> login({
    required String identifier,
    required String password,
  }) async {
    try {
      debugPrint(
        '[LOGIN] Attempting login to: $baseUrl${ApiConfig.authLoginEndpoint}',
      );

      final response = await http
          .post(
            Uri.parse('$baseUrl${ApiConfig.authLoginEndpoint}'),
            headers: ApiConfig.defaultHeaders,
            // Send both keys so the backend can match either email or username
            body: jsonEncode({
              'email': identifier,
              'username': identifier,
              'password': password,
            }),
          )
          .timeout(
            ApiConfig.connectionTimeout,
            onTimeout: () {
              debugPrint(
                '[LOGIN] Connection timeout after ${ApiConfig.connectionTimeout.inSeconds}s',
              );
              throw TimeoutException(
                'Connection timeout - server not responding',
              );
            },
          );

      debugPrint('[LOGIN] Response status: ${response.statusCode}');
      // The success body carries the access and refresh tokens: never log it.

      if (response.statusCode == 200) {
        final responseData = jsonDecode(response.body);
        final accessToken = responseData['access'];
        final refreshToken = responseData['refresh'];
        final userData = responseData['user'];

        // Store tokens securely
        await _secureStorage.write(key: _accessTokenKey, value: accessToken);
        await _secureStorage.write(key: _refreshTokenKey, value: refreshToken);

        User? user;
        if (userData is Map<String, dynamic>) {
          user = User.fromJson(userData);
          await _prefs.setString(_userKey, jsonEncode(userData));
        }

        debugPrint('[LOGIN] Login successful');
        return {
          'success': true,
          'message': 'Login successful',
          'user': user,
          'access_token': accessToken,
        };
      } else if (response.statusCode == 401) {
        debugPrint('[LOGIN] Authentication failed - invalid credentials');
        return {'success': false, 'message': 'Invalid email or password'};
      } else {
        debugPrint('[LOGIN] Login failed with status ${response.statusCode}');
        final errorData = jsonDecode(response.body);
        final backendError = errorData is Map<String, dynamic>
            ? errorData['error'] as Map<String, dynamic>?
            : null;
        return {
          'success': false,
          'message':
              backendError?['message']?.toString() ??
              errorData['detail']?.toString() ??
              errorData.toString(),
          'error_code':
              backendError?['code']?.toString() ??
              errorData['code']?.toString(),
          'raw': errorData,
        };
      }
    } on TimeoutException catch (e) {
      debugPrint('[LOGIN] Timeout error: $e');
      return {
        'success': false,
        'message':
            'Connection timeout. Please check your internet connection and try again.',
      };
    } on SocketException catch (e) {
      debugPrint('[LOGIN] Network error: $e');
      return {
        'success': false,
        'message':
            'Cannot reach server. Please check your internet connection.',
      };
    } on HandshakeException catch (e) {
      debugPrint('[LOGIN] SSL/TLS error: $e');
      return {
        'success': false,
        'message': 'Security certificate error. Please check your connection.',
      };
    } on FormatException catch (e) {
      debugPrint('[LOGIN] JSON parsing error: $e');
      return {'success': false, 'message': 'Invalid response from server.'};
    } catch (e) {
      debugPrint('[LOGIN] Unexpected error: $e');
      return {'success': false, 'message': 'Error: ${e.toString()}'};
    }
  }

  /// Request a password reset email for the provided account email.
  Future<Map<String, dynamic>> requestPasswordReset({
    required String email,
  }) async {
    try {
      final response = await http
          .post(
            Uri.parse('$baseUrl${ApiConfig.authPasswordResetEndpoint}'),
            headers: ApiConfig.defaultHeaders,
            body: jsonEncode({'email': email}),
          )
          .timeout(
            ApiConfig.connectionTimeout,
            onTimeout: () => throw TimeoutException('Connection timeout'),
          );

      final responseData = response.body.isNotEmpty
          ? jsonDecode(response.body)
          : <String, dynamic>{};

      if (response.statusCode == 200) {
        return {
          'success': true,
          'message': responseData['detail']?.toString() ??
              'If an account exists for this email, a reset link has been sent.',
        };
      }

      final backendError = responseData is Map<String, dynamic>
          ? responseData['error'] as Map<String, dynamic>?
          : null;

      return {
        'success': false,
        'message':
            backendError?['message']?.toString() ??
            responseData['detail']?.toString() ??
            'Unable to process password reset right now.',
      };
    } on TimeoutException {
      return {
        'success': false,
        'message': 'Connection timeout. Please try again.',
      };
    } on SocketException {
      return {
        'success': false,
        'message': 'Cannot reach server. Please check your internet connection.',
      };
    } on FormatException {
      return {
        'success': false,
        'message': 'Invalid response from server.',
      };
    } catch (e) {
      return {
        'success': false,
        'message': 'Error: ${e.toString()}',
      };
    }
  }

  /// Refresh access token using refresh token.
  ///
  /// The server rotates refresh tokens: the new one it returns replaces the
  /// stored one, so the session does not end when the sign-in token expires.
  /// When none is returned, the stored one is kept.
  ///
  /// Only a 401 (refresh token refused) clears the stored session. Any other
  /// answer, or no answer at all (offline, timeout, TLS issue), must not log
  /// the user out, so the cached session and locally downloaded quizzes remain
  /// usable offline.
  ///
  /// An answer that arrives after the session changed (sign-out, new sign-in,
  /// token already renewed by a concurrent call) neither writes nor clears
  /// anything.
  Future<bool> refreshAccessToken() async {
    final logoutCountAtStart = _logoutCount;
    final refreshToken = await getRefreshToken();
    if (refreshToken == null) return false;

    http.Response response;
    try {
      response = await http
          .post(
            Uri.parse('$baseUrl${ApiConfig.authRefreshEndpoint}'),
            headers: ApiConfig.defaultHeaders,
            body: jsonEncode({'refresh': refreshToken}),
          )
          .timeout(
            ApiConfig.connectionTimeout,
            onTimeout: () => throw TimeoutException('Connection timeout'),
          );
    } on TimeoutException {
      return false;
    } on SocketException {
      return false;
    } on HandshakeException {
      return false;
    } catch (e) {
      return false;
    }

    if (response.statusCode != 200 && response.statusCode != 401) return false;

    final storedRefreshToken = await getRefreshToken();
    // No await between these checks and the writes (or the logout) below: a
    // sign-out starting from here on deletes after them.
    if (logoutCountAtStart != _logoutCount) return false;
    if (storedRefreshToken != refreshToken) {
      // Renewed meanwhile: the caller can retry with the stored session.
      return storedRefreshToken != null;
    }

    if (response.statusCode == 401) {
      // Server explicitly rejected the refresh token: it's expired/invalid.
      await logout();
      return false;
    }

    final responseData = jsonDecode(response.body);
    final newAccessToken = responseData['access'];
    final newRefreshToken = responseData['refresh'];

    // Both writes are issued together, so that nothing can slip in between.
    await Future.wait([
      _secureStorage.write(key: _accessTokenKey, value: newAccessToken),
      if (newRefreshToken is String && newRefreshToken.isNotEmpty)
        _secureStorage.write(key: _refreshTokenKey, value: newRefreshToken),
    ]);

    return true;
  }

  /// Number of logouts so far: tells a pending refresh that one happened.
  int _logoutCount = 0;

  /// Logout user and clear tokens
  Future<void> logout() async {
    _logoutCount++;
    await _secureStorage.delete(key: _accessTokenKey);
    await _secureStorage.delete(key: _refreshTokenKey);
    await _prefs.remove(_userKey);
  }

  /// Reads the news e-mails choice (`news_emails_enabled`) of the signed-in
  /// user. Returns `{'success': true, 'enabled': bool}`, or
  /// `{'success': false}` when the answer is missing, refused or malformed.
  Future<Map<String, dynamic>> fetchNewsEmailsEnabled() =>
      _newsEmailsRequest('GET');

  /// Saves the news e-mails choice. Sends **only** `news_emails_enabled`:
  /// the same endpoint also changes `username` and `email`, which this call
  /// must never carry. Same result shape as [fetchNewsEmailsEnabled].
  Future<Map<String, dynamic>> setNewsEmailsEnabled(bool enabled) =>
      _newsEmailsRequest('PATCH', body: {'news_emails_enabled': enabled});

  Future<Map<String, dynamic>> _newsEmailsRequest(
    String method, {
    Map<String, Object?>? body,
    bool retryAfterRefresh = true,
  }) async {
    try {
      final headers = await getAuthHeaders();
      final uri = Uri.parse('$baseUrl${ApiConfig.authUserEndpoint}');
      final response =
          await (method == 'PATCH'
                  ? http.patch(uri, headers: headers, body: jsonEncode(body))
                  : http.get(uri, headers: headers))
              .timeout(
                ApiConfig.connectionTimeout,
                onTimeout: () => throw TimeoutException('Connection timeout'),
              );

      if (response.statusCode == 401 && retryAfterRefresh) {
        if (await refreshAccessToken()) {
          return await _newsEmailsRequest(
            method,
            body: body,
            retryAfterRefresh: false,
          );
        }
      }

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        final enabled = data is Map ? data['news_emails_enabled'] : null;
        if (enabled is bool) {
          return {'success': true, 'enabled': enabled};
        }
      }
      return {'success': false, 'status_code': response.statusCode};
    } catch (e) {
      debugPrint('[NEWS_EMAILS] $method failed: ${e.runtimeType}');
      return {'success': false};
    }
  }

  /// Request account deletion for the authenticated user.
  Future<Map<String, dynamic>> requestAccountDeletion() async {
    try {
      final headers = await getAuthHeaders();
      final response = await http
          .post(
            Uri.parse('$baseUrl${ApiConfig.authAccountDeletionEndpoint}'),
            headers: headers,
          )
          .timeout(
            ApiConfig.connectionTimeout,
            onTimeout: () => throw TimeoutException('Connection timeout'),
          );

      if (response.statusCode == 401) {
        final refreshed = await refreshAccessToken();
        if (refreshed) {
          return requestAccountDeletion();
        }
      }

      final responseData = response.body.isEmpty
          ? <String, dynamic>{}
          : jsonDecode(response.body) as Map<String, dynamic>;

      if (response.statusCode == 200) {
        return {
          'success': true,
          'message': responseData['message']?.toString(),
          'deletion_requested_at': responseData['deletion_requested_at']
              ?.toString(),
          'scheduled_deletion_date': responseData['scheduled_deletion_date']
              ?.toString(),
          'already_requested':
              responseData['message'] ==
              'Account deletion has already been requested.',
        };
      }

      return {
        'success': false,
        'message':
            responseData['detail']?.toString() ??
            responseData['message']?.toString() ??
            'Request failed',
      };
    } on TimeoutException {
      return {
        'success': false,
        'message': 'Connection timeout. Please try again.',
      };
    } on SocketException {
      return {
        'success': false,
        'message':
            'Cannot reach server. Please check your internet connection.',
      };
    } on FormatException {
      return {'success': false, 'message': 'Invalid response from server.'};
    } catch (e) {
      return {'success': false, 'message': 'Error: ${e.toString()}'};
    }
  }

  /// Header telling the server the language chosen in the app (not the
  /// phone's). Exact lowercase `fr` or `en`: the server ignores anything else.
  static const String appLanguageHeader = 'X-App-Language';
  static const Set<String> _appLanguages = {'fr', 'en'};

  /// Gives the interface language code at the time of each call, so a change
  /// in the settings is sent with the very next request. Set once in `main()`
  /// (the language provider is created after this service); without it, no
  /// language header is sent.
  String Function()? appLanguageSource;

  /// Get authorization header. The language header goes only with a token:
  /// the single place where every authenticated call gets it.
  Future<Map<String, String>> getAuthHeaders() async {
    final token = await getAccessToken();
    final language = appLanguageSource?.call();
    return {
      ...ApiConfig.defaultHeaders,
      if (token != null) 'Authorization': 'Bearer $token',
      if (token != null && _appLanguages.contains(language))
        appLanguageHeader: language!,
    };
  }
}
