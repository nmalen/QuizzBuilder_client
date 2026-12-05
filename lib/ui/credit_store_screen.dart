import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_storekit/in_app_purchase_storekit.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/app_localizations.dart';
import '../models/credit_pack.dart';
import '../models/theme.dart' as app_theme;
import '../providers/auth_provider.dart';
import '../providers/connectivity_provider.dart';
import '../services/catalog_service.dart';
import '../services/credit_store_service.dart';
import '../widgets/offline_banner.dart';
import 'error_messages.dart';
import 'premium_theme_unlock_screen.dart';

class CreditStoreScreen extends StatefulWidget {
  /// Replaces the device store (tests).
  final InAppPurchase? inAppPurchase;

  const CreditStoreScreen({super.key, this.inAppPurchase});

  @override
  State<CreditStoreScreen> createState() => _CreditStoreScreenState();
}

class _CreditStoreScreenState extends State<CreditStoreScreen> {
  static const Map<int, String> _fallbackPrices = {
    1: '0.99 EUR',
    5: '3.00 EUR',
    10: '5.00 EUR',
  };

  // Android-only: the server now consumes the purchase after granting
  // credits (see backend), so the client no longer auto-consumes. A purchase
  // whose server verification never succeeds must not retry forever though -
  // see _recordFailedGoogleVerificationAttempt for the 3-attempts-or-72h rule.
  static const String _pendingGoogleRetriesPrefsKey =
      'credit_store_pending_google_purchase_retries_v1';
  static const int _maxGoogleVerificationAttempts = 3;
  static const Duration _maxGoogleVerificationAge = Duration(hours: 72);

  // Guards the silent restorePurchases() call (used to re-surface a pending
  // Android purchase) to at most once per app process run, regardless of how
  // many times this screen is opened/closed - restore hits a server endpoint
  // throttled per user (10/hour on /credit-purchases/verify/).
  static bool _hasAttemptedSessionGoogleRestore = false;

  late final InAppPurchase _inAppPurchase =
      widget.inAppPurchase ?? InAppPurchase.instance;

  late final CreditStoreService _service;
  late final CatalogService _catalogService;
  StreamSubscription<List<PurchaseDetails>>? _purchaseSub;

  bool _loading = true;
  bool _storeAvailable = false;
  bool _purchaseInProgress = false;
  bool _isRestoring = false;

  int _creditBalance = 0;
  int _lockedPaidThemesCount = 0;
  String? _error;

  List<CreditPack> _packs = const [];
  List<ProductDetails> _products = const [];
  final Set<String> _processingPurchaseIds = <String>{};

  @override
  void initState() {
    super.initState();
    final authProvider = Provider.of<AuthProvider>(context, listen: false);
    _service = CreditStoreService(authService: authProvider.authService);
    _catalogService = CatalogService(authService: authProvider.authService);
    _purchaseSub = _inAppPurchase.purchaseStream.listen(
      _onPurchaseUpdates,
      onError: (Object error) {
        debugPrint('[credit_store] purchase stream error: $error');
        if (!mounted) return;
        final l10n = AppLocalizations.of(context)!;
        setState(() {
          _purchaseInProgress = false;
          _error = _storeAvailable ? l10n.errorGenericTryAgain : null;
        });
      },
    );
    _initializeStore();
  }

  @override
  void dispose() {
    _purchaseSub?.cancel();
    super.dispose();
  }

  Future<void> _initializeStore() async {
    setState(() {
      _loading = true;
      _error = null;
    });

    try {
      final available = await _inAppPurchase.isAvailable();
      final results = await Future.wait<Object>([
        _service.getCreditPacks(),
        _service.getMyCredits(),
        _catalogService.getStatistics(),
        _catalogService.getAllThemes(),
      ]);

      final packs = results[0] as List<CreditPack>;
      final credits = results[1] as dynamic;
      final stats = results[2] as dynamic;
      final allThemes = results[3] as List<app_theme.Theme>;

      final filteredPacks =
          packs
              .where((pack) => const <int>{1, 5, 10}.contains(pack.credits))
              .toList(growable: false)
            ..sort((a, b) => a.credits.compareTo(b.credits));

      final totalPaidThemes = allThemes
          .where((theme) => theme.isActive && !theme.isFree)
          .length;
      final lockedPaidThemesCount =
          (totalPaidThemes - stats.totalThemesPurchased)
              .clamp(0, totalPaidThemes)
              .toInt();

      List<ProductDetails> products = const [];
      // Why offers are missing is only logged. A device without a store is not
      // such a case: it has its own banner.
      var offersMissing = false;
      if (available && filteredPacks.isNotEmpty) {
        final ids = filteredPacks
            .map(_productIdForPack)
            .where((id) => id.isNotEmpty)
            .toSet();

        if (ids.isNotEmpty) {
          final response = await _inAppPurchase.queryProductDetails(ids);
          products = response.productDetails;
          offersMissing =
              response.error != null ||
              response.notFoundIDs.isNotEmpty ||
              products.isEmpty;
          if (offersMissing) {
            debugPrint(
              '[credit_store] store offers: query error ${response.error}, '
              'not found ${response.notFoundIDs}, ${products.length} returned',
            );
          }
        } else {
          offersMissing = true;
          debugPrint('[credit_store] no product id for the active packs');
        }
      }

      if (!mounted) return;
      final storeError = offersMissing
          ? AppLocalizations.of(context)!.storeOffersUnavailable
          : null;
      setState(() {
        _storeAvailable = available;
        _packs = filteredPacks;
        _products = products;
        _creditBalance = credits.balance;
        _lockedPaidThemesCount = lockedPaidThemesCount;
        _error = storeError;
        _loading = false;
      });
    } catch (e) {
      debugPrint('[credit_store] loading failed: $e');
      if (!mounted) return;
      final message = userErrorMessage(AppLocalizations.of(context)!, e);
      setState(() {
        _loading = false;
        _error = message;
      });
    }

    if (Platform.isAndroid) {
      unawaited(_maybeSilentlyRestorePendingGooglePurchases());
    }
  }

  String _productIdForPack(CreditPack pack) {
    return Platform.isIOS ? pack.storeProductIdIos : pack.storeProductIdAndroid;
  }

  ProductDetails? _productForPack(CreditPack pack) {
    final productId = _productIdForPack(pack);
    for (final product in _products) {
      if (product.id == productId) {
        return product;
      }
    }
    return null;
  }

  int get _remainingUnlockCapacity {
    return (_lockedPaidThemesCount - _creditBalance)
        .clamp(0, _lockedPaidThemesCount)
        .toInt();
  }

  Future<void> _openPremiumThemesToUnlock() async {
    await Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => const PremiumThemeUnlockScreen()));
    if (!mounted) return;
    await _initializeStore();
  }

  Future<void> _buyPack(CreditPack pack) async {
    if (_purchaseInProgress) return;

    if (!context.read<ConnectivityProvider>().isOnline) {
      final l10n = AppLocalizations.of(context)!;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.offlinePurchaseUnavailable),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    final product = _productForPack(pack);
    if (product == null) {
      final l10n = AppLocalizations.of(context)!;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.storeProductUnavailable),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    final purchaseParam = PurchaseParam(productDetails: product);

    setState(() {
      _purchaseInProgress = true;
      _error = null;
    });

    var started = false;
    try {
      started = await _inAppPurchase.buyConsumable(
        purchaseParam: purchaseParam,
        // Android: the server now consumes the purchase after granting credits
        // (see backend), so the client must not auto-consume - that would
        // finalize the token with Google before we know the purchase was ever
        // credited. iOS has no equivalent server-side consumption and its
        // plugin asserts autoConsume must stay true (StoreKit consumables are
        // only "consumed" locally via completePurchase/finishTransaction), so
        // this must never be false there.
        autoConsume: Platform.isAndroid ? false : true,
      );
    } catch (e) {
      // A launch that throws did not start: same outcome as a refused one.
      debugPrint('[credit_store] purchase launch failed: $e');
    }
    if (!started && mounted) {
      final l10n = AppLocalizations.of(context)!;
      setState(() {
        _purchaseInProgress = false;
        _error = l10n.storePurchaseFlowFailed;
      });
    }
  }

  Future<void> _onPurchaseUpdates(List<PurchaseDetails> purchases) async {
    for (final purchase in purchases) {
      switch (purchase.status) {
        case PurchaseStatus.pending:
          if (mounted) {
            setState(() {
              _purchaseInProgress = true;
            });
          }
          break;
        case PurchaseStatus.error:
          debugPrint('[credit_store] purchase refused: ${purchase.error}');
          if (mounted) {
            setState(() {
              _purchaseInProgress = false;
            });
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(AppLocalizations.of(context)!.storePurchaseFailed),
                backgroundColor: Colors.red,
              ),
            );
          }
          break;
        case PurchaseStatus.purchased:
        case PurchaseStatus.restored:
          await _verifyAndGrantCredits(purchase);
          break;
        case PurchaseStatus.canceled:
          if (mounted) {
            setState(() {
              _purchaseInProgress = false;
            });
          }
          break;
      }

      // On Android, purchased/restored purchases are completed from within
      // _verifyAndGrantCredits once the server outcome is known (success, or
      // the retry budget is exhausted) - not unconditionally here. Every
      // other status (and iOS in all cases) keeps completing immediately.
      final completesElsewhere =
          Platform.isAndroid &&
          (purchase.status == PurchaseStatus.purchased ||
              purchase.status == PurchaseStatus.restored);

      if (!completesElsewhere && purchase.pendingCompletePurchase) {
        if (Platform.isAndroid) {
          await _completeAndroidPurchaseSafely(purchase);
        } else {
          await _inAppPurchase.completePurchase(purchase);
        }
      }
    }
  }

  Future<void> _verifyAndGrantCredits(PurchaseDetails purchase) async {
    final purchaseKey = purchase.purchaseID ?? purchase.productID;
    if (_processingPurchaseIds.contains(purchaseKey)) return;
    _processingPurchaseIds.add(purchaseKey);

    final isAndroid = Platform.isAndroid;
    final l10n = AppLocalizations.of(context)!;
    try {
      final matches = _packs
          .where((p) => _productIdForPack(p) == purchase.productID)
          .toList();
      if (matches.isEmpty) {
        throw UnknownStoreProductException(purchase.productID);
      }
      final pack = matches.first;
      final packageInfo = await PackageInfo.fromPlatform();

      final storeType = Platform.isIOS ? 'apple' : 'google';
      final receipt = Platform.isIOS
          ? await _resolveAppleReceiptData(purchase)
          : jsonEncode(
              _buildGoogleReceiptPayload(
                purchase: purchase,
                packageName: packageInfo.packageName,
              ),
            );

      final result = await _service.verifyCreditPurchase(
        storeType: storeType,
        receipt: receipt,
        packId: pack.id,
      );

      if (isAndroid && purchase.purchaseID != null) {
        await _clearGoogleRetryState(purchase.purchaseID!);
      }

      if (!mounted) return;
      setState(() {
        _creditBalance =
            (result['new_balance'] as num?)?.toInt() ?? _creditBalance;
        _purchaseInProgress = false;
      });

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            l10n.storePurchaseSuccess(
              l10n.storeQuestionPackCount(
                (result['credits_granted'] as num?)?.toInt() ?? 0,
              ),
              l10n.storeQuestionPackCount(
                (result['new_balance'] as num?)?.toInt() ?? 0,
              ),
            ),
          ),
          backgroundColor: Colors.green,
        ),
      );

      // The server already consumed the token remotely once credits were
      // granted (see backend); completing locally just stops this purchase
      // from being redelivered again. Never let a failure here undo the
      // credits granted above - see _completeAndroidPurchaseSafely.
      if (isAndroid) {
        await _completeAndroidPurchaseSafely(purchase);
      }
    } catch (e) {
      debugPrint('[credit_store] purchase verification failed: $e');
      if (!mounted) return;
      final message = storeErrorMessage(AppLocalizations.of(context)!, e);
      setState(() {
        _purchaseInProgress = false;
        _error = message;
      });

      if (isAndroid) {
        await _handleAndroidVerificationFailure(purchase, e);
      } else {
        _showVerificationFailedSnackBar(e);
      }
    } finally {
      _processingPurchaseIds.remove(purchaseKey);
    }
  }

  void _showVerificationFailedSnackBar(Object error) {
    if (!mounted) return;
    final l10n = AppLocalizations.of(context)!;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          l10n.storeVerificationFailed(storeErrorMessage(l10n, error)),
        ),
        backgroundColor: Colors.red,
      ),
    );
  }

  /// Completes an Android purchase (acknowledge) without ever surfacing a
  /// failure to the user. By the time this is called the server has already
  /// consumed/acknowledged the purchase remotely via the Play Developer API,
  /// so a local acknowledge failure (e.g. already acknowledged, transient
  /// network error) changes nothing about whether the user was credited.
  Future<void> _completeAndroidPurchaseSafely(PurchaseDetails purchase) async {
    try {
      await _inAppPurchase.completePurchase(purchase);
    } catch (e) {
      debugPrint(
        '[credit_store] Android completePurchase failed (non-fatal): $e',
      );
    }
  }

  /// Handles a failed server verification for an Android purchase.
  ///
  /// Without a stable [PurchaseDetails.purchaseID], there is nothing to key a
  /// retry counter on, so the failure is treated as purely transient: report
  /// it and leave the purchase pending forever (never force-finalize it).
  ///
  /// With a stable id, each failure is recorded; once 3 attempts or 72 hours
  /// since the first attempt have elapsed (whichever comes first), the
  /// purchase is force-completed locally and an incident is surfaced with a
  /// copyable transaction reference, instead of the usual error SnackBar.
  Future<void> _handleAndroidVerificationFailure(
    PurchaseDetails purchase,
    Object error,
  ) async {
    final purchaseId = purchase.purchaseID;
    if (purchaseId == null || purchaseId.isEmpty) {
      _showVerificationFailedSnackBar(error);
      return;
    }

    final shouldForceFinalize = await _recordFailedGoogleVerificationAttempt(
      purchaseId,
    );

    if (shouldForceFinalize) {
      await _completeAndroidPurchaseSafely(purchase);
      await _showPurchaseIncidentDialog(purchaseId);
      return;
    }

    _showVerificationFailedSnackBar(error);
  }

  Future<void> _showPurchaseIncidentDialog(String purchaseId) async {
    if (!mounted) return;
    final l10n = AppLocalizations.of(context)!;
    final messenger = ScaffoldMessenger.of(context);

    await showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (dialogContext) {
        return AlertDialog(
          title: Text(l10n.storePurchaseIncidentTitle),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l10n.storePurchaseIncidentBody),
              const SizedBox(height: 12),
              Text(
                l10n.storePurchaseIncidentReferenceLabel,
                style: Theme.of(dialogContext).textTheme.labelMedium,
              ),
              const SizedBox(height: 4),
              SelectableText(
                purchaseId,
                style: Theme.of(dialogContext).textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          actions: [
            TextButton.icon(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: purchaseId));
                messenger.showSnackBar(
                  SnackBar(
                    content: Text(l10n.storePurchaseIncidentReferenceCopied),
                  ),
                );
              },
              icon: const Icon(Icons.copy),
              label: Text(l10n.storePurchaseIncidentCopyReference),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text(l10n.ok),
            ),
          ],
        );
      },
    );
  }

  Future<Map<String, dynamic>> _readPendingGoogleRetries() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_pendingGoogleRetriesPrefsKey);
    if (raw == null || raw.isEmpty) return <String, dynamic>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {
      // Corrupt/unexpected content - treat as no pending state.
    }
    return <String, dynamic>{};
  }

  Future<void> _writePendingGoogleRetries(Map<String, dynamic> state) async {
    final prefs = await SharedPreferences.getInstance();
    if (state.isEmpty) {
      await prefs.remove(_pendingGoogleRetriesPrefsKey);
    } else {
      await prefs.setString(_pendingGoogleRetriesPrefsKey, jsonEncode(state));
    }
  }

  /// Records a failed Google verification attempt for [purchaseId].
  ///
  /// Returns whether the retry budget - 3 attempts OR 72h since the first
  /// attempt, whichever comes first - has now been exceeded, meaning the
  /// purchase must be force-finalized instead of left pending for another
  /// retry.
  Future<bool> _recordFailedGoogleVerificationAttempt(
    String purchaseId,
  ) async {
    final state = await _readPendingGoogleRetries();
    final existing = state[purchaseId] as Map<String, dynamic>?;
    final now = DateTime.now().toUtc();

    final firstAttemptAt = existing != null
        ? DateTime.tryParse(existing['firstAttemptAt'] as String? ?? '') ??
              now
        : now;
    final attempts = (existing?['attempts'] as num?)?.toInt() ?? 0;
    final newAttempts = attempts + 1;

    final age = now.difference(firstAttemptAt);
    final exceeded =
        newAttempts >= _maxGoogleVerificationAttempts ||
        age >= _maxGoogleVerificationAge;

    if (exceeded) {
      state.remove(purchaseId);
    } else {
      state[purchaseId] = {
        'attempts': newAttempts,
        'firstAttemptAt': firstAttemptAt.toIso8601String(),
      };
    }
    await _writePendingGoogleRetries(state);
    return exceeded;
  }

  Future<void> _clearGoogleRetryState(String purchaseId) async {
    final state = await _readPendingGoogleRetries();
    if (state.remove(purchaseId) != null) {
      await _writePendingGoogleRetries(state);
    }
  }

  Future<bool> _hasAnyPendingGoogleRetryState() async {
    final state = await _readPendingGoogleRetries();
    return state.isNotEmpty;
  }

  /// Re-surfaces a pending Android purchase via the purchase stream, at most
  /// once per app process run, and only if a previous verification failure
  /// actually left something pending. Unconditionally restoring on every
  /// screen open would hit /credit-purchases/verify/'s per-user throttle
  /// (10/hour) for users who never had a stuck purchase in the first place.
  Future<void> _maybeSilentlyRestorePendingGooglePurchases() async {
    if (_hasAttemptedSessionGoogleRestore) return;
    _hasAttemptedSessionGoogleRestore = true;

    try {
      final hasPending = await _hasAnyPendingGoogleRetryState();
      if (!hasPending) return;
      await _inAppPurchase.restorePurchases();
    } catch (e) {
      debugPrint(
        '[credit_store] silent pending-purchase restore failed: $e',
      );
    }
  }

  Future<String> _resolveAppleReceiptData(PurchaseDetails purchase) async {
    final fallbackReceipt = purchase.verificationData.serverVerificationData
        .trim();

    final addition = _inAppPurchase
        .getPlatformAddition<InAppPurchaseStoreKitPlatformAddition>();
    final refreshed = await addition.refreshPurchaseVerificationData();
    final refreshedReceipt = refreshed?.serverVerificationData.trim() ?? '';

    // Some TestFlight flows can return a StoreKit2 token in purchase updates.
    // Backend verifyReceipt expects the app receipt, so prefer refreshed receipt data.
    if (refreshedReceipt.isNotEmpty) {
      return refreshedReceipt;
    }
    return fallbackReceipt;
  }

  Map<String, dynamic> _buildGoogleReceiptPayload({
    required PurchaseDetails purchase,
    required String packageName,
  }) {
    final localVerificationData =
        purchase.verificationData.localVerificationData;
    final serverVerificationData =
        purchase.verificationData.serverVerificationData;
    final localMap = _tryDecodeJsonMap(localVerificationData);

    // Android requires the purchase token for backend verification.
    final purchaseToken = _extractGooglePurchaseToken(
      localVerificationData: localVerificationData,
      serverVerificationData: serverVerificationData,
      localMap: localMap,
    );

    return {
      'packageName': packageName,
      'productId': purchase.productID,
      'purchaseToken': purchaseToken,
      if (purchase.purchaseID != null && purchase.purchaseID!.isNotEmpty)
        'orderId': purchase.purchaseID,
      if (localMap['purchaseTime'] != null)
        'purchaseTime': localMap['purchaseTime'],
      if (localMap['purchaseState'] != null)
        'purchaseState': localMap['purchaseState'],
    };
  }

  String _extractGooglePurchaseToken({
    required String localVerificationData,
    required String serverVerificationData,
    required Map<String, dynamic> localMap,
  }) {
    final tokenFromLocal = _tokenFromMap(localMap);
    if (tokenFromLocal != null && tokenFromLocal.isNotEmpty) {
      return tokenFromLocal;
    }

    final serverMap = _tryDecodeJsonMap(serverVerificationData);
    final tokenFromServerMap = _tokenFromMap(serverMap);
    if (tokenFromServerMap != null && tokenFromServerMap.isNotEmpty) {
      return tokenFromServerMap;
    }

    // Fallback keeps compatibility with older plugin behavior.
    return serverVerificationData;
  }

  String? _tokenFromMap(Map<String, dynamic> data) {
    final token =
        data['purchaseToken'] ?? data['token'] ?? data['purchase_token'];
    if (token is String) {
      final trimmed = token.trim();
      if (trimmed.isNotEmpty) {
        return trimmed;
      }
    }
    return null;
  }

  Map<String, dynamic> _tryDecodeJsonMap(String raw) {
    if (raw.trim().isEmpty) {
      return <String, dynamic>{};
    }

    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
    } catch (_) {
      // Ignore invalid JSON and return empty map.
    }

    return <String, dynamic>{};
  }

  Future<void> _restorePurchases() async {
    if (_isRestoring) return;

    if (!context.read<ConnectivityProvider>().isOnline) {
      final l10n = AppLocalizations.of(context)!;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.offlinePurchaseUnavailable),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    setState(() {
      _isRestoring = true;
      _error = null;
    });

    final l10n = AppLocalizations.of(context)!;
    try {
      await _inAppPurchase.restorePurchases();

      await Future<void>.delayed(const Duration(seconds: 2));
      final credits = await _service.getMyCredits(refreshEvenOnHold: true);

      if (!mounted) return;
      setState(() {
        _creditBalance = credits.balance;
      });

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            l10n.storeRestoreSuccess(
              l10n.storeQuestionPackCount(credits.balance),
            ),
          ),
          backgroundColor: Colors.green,
        ),
      );
    } catch (e) {
      debugPrint('[credit_store] restore failed: $e');
      if (!mounted) return;
      final message = storeErrorMessage(l10n, e);
      setState(() {
        _error = message;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.storeRestoreFailed(message)),
          backgroundColor: Colors.red,
        ),
      );
    } finally {
      if (mounted) {
        setState(() {
          _isRestoring = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isOnline = context.select<ConnectivityProvider, bool>(
      (provider) => provider.isOnline,
    );

    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.storePacksTitle),
        actions: [
          IconButton(
            onPressed: _loading ? null : _initializeStore,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              colorScheme.primary.withValues(alpha: 0.05),
              colorScheme.surface,
            ],
          ),
        ),
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : Column(
                children: [
                  if (!isOnline) const OfflineBanner(),
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                    padding: const EdgeInsets.all(18),
                    decoration: BoxDecoration(
                      color: colorScheme.primaryContainer,
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(
                        color: colorScheme.primary.withValues(alpha: 0.14),
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: colorScheme.primary.withValues(alpha: 0.08),
                          blurRadius: 18,
                          offset: const Offset(0, 8),
                        ),
                      ],
                    ),
                    child: Row(
                      children: [
                        Container(
                          width: 44,
                          height: 44,
                          decoration: BoxDecoration(
                            color: colorScheme.primary.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Icon(
                            Icons.account_balance_wallet,
                            color: colorScheme.primary,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            l10n.storeCurrentBalance(
                              l10n.storeQuestionPackCount(_creditBalance),
                            ),
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w700,
                              color: colorScheme.onPrimaryContainer,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  InkWell(
                    onTap: _openPremiumThemesToUnlock,
                    borderRadius: BorderRadius.circular(18),
                    child: Container(
                      width: double.infinity,
                      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: colorScheme.surface,
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(color: colorScheme.outlineVariant),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            l10n.storeUnlockExplanation,
                            style: theme.textTheme.bodyMedium,
                          ),
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  l10n.storeLockedPaidThemesCount(
                                    _lockedPaidThemesCount,
                                  ),
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    fontWeight: FontWeight.w600,
                                    color: colorScheme.primary,
                                  ),
                                ),
                              ),
                              Icon(
                                Icons.chevron_right,
                                color: colorScheme.primary,
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 4,
                    ),
                    child: SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        onPressed: (_isRestoring || _loading || !isOnline)
                            ? null
                            : _restorePurchases,
                        icon: _isRestoring
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.restore),
                        label: Text(
                          _isRestoring
                              ? l10n.storeRestoring
                              : l10n.storeRestorePurchases,
                        ),
                      ),
                    ),
                  ),
                  if (!_storeAvailable)
                    Container(
                      width: double.infinity,
                      margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFFF4E5),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: const Color(0xFFFFD59E)),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Padding(
                            padding: EdgeInsets.only(top: 2),
                            child: Icon(
                              Icons.info_outline,
                              color: Color(0xFF9A5B00),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              l10n.storeUnavailableOnDevice,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                color: const Color(0xFF7A4B00),
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 8,
                      ),
                      child: Text(
                        _error!,
                        style: const TextStyle(color: Colors.red),
                      ),
                    ),
                  Expanded(
                    child: ListView.builder(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                      itemCount: _packs.length,
                      itemBuilder: (context, index) {
                        final pack = _packs[index];
                        final product = _productForPack(pack);
                        final isPackTooLarge =
                            pack.credits > _remainingUnlockCapacity;
                        final canBuyThisPack =
                            !_purchaseInProgress &&
                            _storeAvailable &&
                            !isPackTooLarge &&
                            product != null &&
                            isOnline;
                        final displayPrice =
                            product?.price ??
                            _fallbackPrices[pack.credits] ??
                            '${pack.price} ${pack.currency}';

                        return Card(
                          margin: const EdgeInsets.only(bottom: 12),
                          elevation: 0,
                          color: colorScheme.surface,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(20),
                            side: BorderSide(color: colorScheme.outlineVariant),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Expanded(
                                      child: Row(
                                        children: [
                                          Container(
                                            width: 40,
                                            height: 40,
                                            decoration: BoxDecoration(
                                              color: colorScheme
                                                  .secondaryContainer,
                                              borderRadius:
                                                  BorderRadius.circular(14),
                                            ),
                                            child: Icon(
                                              Icons.auto_awesome,
                                              color: colorScheme
                                                  .onSecondaryContainer,
                                            ),
                                          ),
                                          const SizedBox(width: 12),
                                          Expanded(
                                            child: Text(
                                              l10n.storeCreditCount(
                                                pack.credits,
                                              ),
                                              style: theme.textTheme.titleLarge
                                                  ?.copyWith(
                                                    fontWeight: FontWeight.bold,
                                                  ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 12),
                                    Chip(
                                      label: Text(displayPrice),
                                      backgroundColor:
                                          colorScheme.primaryContainer,
                                      side: BorderSide(
                                        color: colorScheme.primary.withValues(
                                          alpha: 0.12,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  l10n.storeCreditPackDescription(pack.credits),
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    color: colorScheme.onSurfaceVariant,
                                  ),
                                ),
                                const SizedBox(height: 12),
                                SizedBox(
                                  width: double.infinity,
                                  child: ElevatedButton.icon(
                                    onPressed: canBuyThisPack
                                        ? () => _buyPack(pack)
                                        : null,
                                    style: ElevatedButton.styleFrom(
                                      padding: const EdgeInsets.symmetric(
                                        vertical: 14,
                                      ),
                                      shape: RoundedRectangleBorder(
                                        borderRadius: BorderRadius.circular(14),
                                      ),
                                    ),
                                    icon: _purchaseInProgress
                                        ? const SizedBox(
                                            width: 16,
                                            height: 16,
                                            child: CircularProgressIndicator(
                                              strokeWidth: 2,
                                            ),
                                          )
                                        : const Icon(
                                            Icons.shopping_cart_checkout,
                                          ),
                                    label: Text(
                                      _purchaseInProgress
                                          ? l10n.storeProcessing
                                          : l10n.storeBuy,
                                    ),
                                  ),
                                ),
                                if (isPackTooLarge)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 8),
                                    child: Text(
                                      l10n.storePackTooLargeForRemaining(
                                        l10n.storeQuestionPackCount(
                                          _remainingUnlockCapacity,
                                        ),
                                      ),
                                      style: theme.textTheme.bodySmall
                                          ?.copyWith(
                                            color: colorScheme.error,
                                            fontWeight: FontWeight.w500,
                                          ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}
