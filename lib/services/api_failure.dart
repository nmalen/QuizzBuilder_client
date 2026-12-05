import 'dart:convert';

import 'package:http/http.dart' as http;

import 'api_exception.dart';
import 'auth_service.dart';

/// The [ApiException] for a refused answer of an authenticated call, after the
/// token renewal was tried.
///
/// Besides the standard error envelope, it keeps the sentence of the flat
/// `{"error": "<message>"}` bodies (store routes). A 401 with no refresh token
/// left carries [ApiException.sessionExpiredCode]. Never throws on a
/// malformed body.
Future<ApiException> apiFailure(
  AuthService authService,
  http.Response response, {
  required String fallbackMessage,
}) async {
  final failure = ApiException.fromResponse(
    response.statusCode,
    response.body,
    fallbackMessage: fallbackMessage,
  );
  var code = failure.code;
  if (response.statusCode == 401 && !await _hasRefreshToken(authService)) {
    code = ApiException.sessionExpiredCode;
  }
  return ApiException(
    _flatError(response.body) ?? failure.message,
    statusCode: failure.statusCode,
    code: code,
    details: failure.details,
  );
}

Future<bool> _hasRefreshToken(AuthService authService) async {
  try {
    return await authService.getRefreshToken() != null;
  } catch (_) {
    // Unreadable storage: nothing says the session is over.
    return true;
  }
}

String? _flatError(String body) {
  try {
    final decoded = jsonDecode(body);
    final error = decoded is Map ? decoded['error'] : null;
    return error is String && error.isNotEmpty ? error : null;
  } on FormatException {
    return null;
  }
}
