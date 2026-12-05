import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../config/api_config.dart';
import '../models/credit_pack.dart';
import '../models/user_credits.dart';
import 'api_failure.dart';
import 'auth_service.dart';

/// Thrown when the store reports a product the store screen does not know.
class UnknownStoreProductException implements Exception {
  const UnknownStoreProductException(this.productId);

  final String productId;

  @override
  String toString() => 'Unknown store product: $productId';
}

class CreditStoreService {
  final AuthService authService;
  final String baseUrl = ApiConfig.baseUrl;

  CreditStoreService({required this.authService});

  /// Support both legacy list responses and paginated payloads.
  List<dynamic> _decodeListPayload(String responseBody) {
    final decoded = jsonDecode(responseBody);

    if (decoded is List) {
      return decoded;
    }

    if (decoded is Map<String, dynamic>) {
      final results = decoded['results'];
      if (results is List) {
        return results;
      }
    }

    throw const FormatException('Unexpected API payload format');
  }

  /// [refreshEvenOnHold] renews the access token even while refresh calls are
  /// being spaced out: used by the purchase verification and restore.
  Future<http.Response> _authorizedGet(
    String url, {
    bool refreshEvenOnHold = false,
  }) async {
    final headers = await authService.getAuthHeaders();
    http.Response response = await http
        .get(Uri.parse(url), headers: headers)
        .timeout(
          ApiConfig.connectionTimeout,
          onTimeout: () => throw TimeoutException('Connection timeout'),
        );

    if (response.statusCode == 401) {
      final refreshed = await authService.refreshAccessToken(
        evenOnHold: refreshEvenOnHold,
      );
      if (refreshed) {
        final retryHeaders = await authService.getAuthHeaders();
        response = await http
            .get(Uri.parse(url), headers: retryHeaders)
            .timeout(
              ApiConfig.connectionTimeout,
              onTimeout: () => throw TimeoutException('Connection timeout'),
            );
      }
    }

    return response;
  }

  Future<http.Response> _authorizedPost(
    String url,
    Map<String, dynamic> body, {
    bool refreshEvenOnHold = false,
  }) async {
    final headers = await authService.getAuthHeaders();
    http.Response response = await http
        .post(Uri.parse(url), headers: headers, body: jsonEncode(body))
        .timeout(
          ApiConfig.connectionTimeout,
          onTimeout: () => throw TimeoutException('Connection timeout'),
        );

    if (response.statusCode == 401) {
      final refreshed = await authService.refreshAccessToken(
        evenOnHold: refreshEvenOnHold,
      );
      if (refreshed) {
        final retryHeaders = await authService.getAuthHeaders();
        response = await http
            .post(Uri.parse(url), headers: retryHeaders, body: jsonEncode(body))
            .timeout(
              ApiConfig.connectionTimeout,
              onTimeout: () => throw TimeoutException('Connection timeout'),
            );
      }
    }

    return response;
  }

  Future<List<CreditPack>> getCreditPacks() async {
    final response = await _authorizedGet(
      '$baseUrl${ApiConfig.creditPacksEndpoint}',
    );
    if (response.statusCode != 200) {
      throw await apiFailure(
        authService,
        response,
        fallbackMessage: 'Failed to load credit packs',
      );
    }

    final List<dynamic> data = _decodeListPayload(response.body);
    return data
        .map((item) => CreditPack.fromJson(item as Map<String, dynamic>))
        .where((pack) => pack.isActive)
        .toList(growable: false);
  }

  Future<UserCredits> getMyCredits({bool refreshEvenOnHold = false}) async {
    final response = await _authorizedGet(
      '$baseUrl${ApiConfig.userCreditsMeEndpoint}',
      refreshEvenOnHold: refreshEvenOnHold,
    );
    if (response.statusCode != 200) {
      throw await apiFailure(
        authService,
        response,
        fallbackMessage: 'Failed to load user credits',
      );
    }

    final Map<String, dynamic> data =
        jsonDecode(response.body) as Map<String, dynamic>;
    return UserCredits.fromJson(data);
  }

  Future<Set<int>> getUnlockedThemeIds() async {
    final response = await _authorizedGet(
      '$baseUrl${ApiConfig.entitlementsEndpoint}',
    );
    if (response.statusCode != 200) {
      throw await apiFailure(
        authService,
        response,
        fallbackMessage: 'Failed to load entitlements',
      );
    }

    final List<dynamic> data = _decodeListPayload(response.body);
    return data
        .map((item) => (item as Map<String, dynamic>)['theme'])
        .whereType<num>()
        .map((themeId) => themeId.toInt())
        .toSet();
  }

  Future<Map<String, dynamic>> verifyCreditPurchase({
    required String storeType,
    required String receipt,
    required int packId,
  }) async {
    final response = await _authorizedPost(
      '$baseUrl${ApiConfig.creditPurchasesVerifyEndpoint}',
      {'store_type': storeType, 'receipt': receipt, 'pack_id': packId},
      refreshEvenOnHold: true,
    );

    return _acceptedBody(response, 'Purchase verification failed');
  }

  Future<Map<String, dynamic>> restoreCreditPurchases({
    required String storeType,
    String? receiptData,
    List<Map<String, dynamic>>? purchasesData,
  }) async {
    final payload = <String, dynamic>{'store_type': storeType};
    if (receiptData != null && receiptData.isNotEmpty) {
      payload['receipt_data'] = receiptData;
    }
    if (purchasesData != null && purchasesData.isNotEmpty) {
      payload['purchases_data'] = purchasesData;
    }

    final response = await _authorizedPost(
      '$baseUrl${ApiConfig.creditPurchasesRestoreEndpoint}',
      payload,
      refreshEvenOnHold: true,
    );

    return _acceptedBody(response, 'Restore failed');
  }

  /// [origin] names the screen the unlock comes from (the server only knows
  /// `duel_challenge`). The key is left out when null: the server refuses any
  /// other value present, `null` included, before it debits anything.
  Future<Map<String, dynamic>> unlockThemeWithCredit(
    int themeId, {
    String? origin,
  }) async {
    final response = await _authorizedPost(
      '$baseUrl${ApiConfig.themesEndpoint}$themeId/unlock/',
      <String, dynamic>{if (origin != null) 'origin': origin},
    );

    return _acceptedBody(response, 'Theme unlock failed');
  }

  /// The body of a 2xx answer; any other status throws its `ApiException`.
  Future<Map<String, dynamic>> _acceptedBody(
    http.Response response,
    String fallbackMessage,
  ) async {
    if (response.statusCode >= 200 && response.statusCode < 300) {
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    throw await apiFailure(
      authService,
      response,
      fallbackMessage: fallbackMessage,
    );
  }
}
