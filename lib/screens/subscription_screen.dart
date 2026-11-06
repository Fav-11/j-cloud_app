
// lib/screens/subscription_screen.dart

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/api_service.dart';
import '../services/cloud/google_drive_service.dart';
import '../services/online_service.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';
import '../utils/app_log.dart';
import '../widgets/app_snack_bar.dart';
import '../widgets/entrance_item.dart';
import '../widgets/pressable_scale.dart';
import '../widgets/delayed_spinner.dart';

class SubscriptionScreen extends StatefulWidget {
  const SubscriptionScreen({super.key});

  @override
  State<SubscriptionScreen> createState() =>
      _SubscriptionScreenState();
}

class _SubscriptionScreenState
    extends State<SubscriptionScreen>
    with WidgetsBindingObserver {
  bool _isLoading = true;
  bool _isPaymentLoading = false;

  Map<String, dynamic>? _userProfile;
  List<dynamic> _devices = [];

  // D06 (Batch 4b): true when the laptop list could not be loaded,
  // so a failure is not shown as "no laptops".
  bool _devicesLoadFailed = false;

  /// Why the account or plan could not be refreshed (null when both
  /// loaded). The saved plan is still shown.
  String? _accountLoadError;

  // D28. The plan shown is part of this screen's loaded state: seeded
  // from the saved values when the screen opens, refreshed at the end
  // of every _loadData (open, pull-to-refresh, confirmed payment).
  String _plan = ApiService.subscriptionPlan;
  String _status = ApiService.subscriptionStatus;

  // Trial is a display state derived from the backend payload. The
  // access tier remains Premium while the trial is active.
  bool _isTrial = ApiService.subscriptionIsTrial;
  int? _trialDaysRemaining = ApiService.subscriptionTrialDaysRemaining;
  String? _trialExpiresAt = ApiService.subscriptionTrialExpiresAt;

  // Backend marker (migration 0011). Only an eligible account sees the
  // trial offer; the backend re-checks everything on activation.
  bool _trialEligible = ApiService.subscriptionTrialEligible;
  bool _isActivatingTrial = false;

  // Shared with the Settings tile's proof of email ownership.
  bool _isVerifyingEmail = false;

  // Set when a confirmed payment was preserved because the account was
  // unverified. The card then offers verification + reconciliation
  // instead of pretending the payment failed.
  bool _pendingPaymentNeedsVerification = false;

  /// From /auth/me. Null when the profile has not loaded, in which case
  /// the backend remains the only authority.
  bool get _emailVerified =>
      _userProfile?['user']?['email_verified'] == true;

  // F8 / D26. Prices and limits come from the online service. Null
  // while loading or after a failure; the buy buttons stay disabled
  // until real prices have arrived (owner decision A: no saved or
  // built-in fallback price).
  Map<String, PlanInfo>? _plans;
  bool _plansLoading = true;

  // ------------------------------------------------------------
  // POST-PAYMENT VERIFICATION
  // ------------------------------------------------------------
  //
  // Returning from launchUrl does NOT mean payment succeeded. The
  // Online Backend is the sole source of truth: it queries Paystack
  // directly, validates the payment and applies the entitlement.
  //
  // The reference is RETAINED before Paystack is launched, and
  // verified against the backend:
  //   * once when the app resumes, if a reference is pending, and
  //   * on demand via the "Check payment status" action.
  //
  // The reference is cleared only after the backend confirms, so the
  // user can always retry without re-paying.

  String? _pendingPaymentReference;
  bool _isVerifyingPayment = false;
  bool _isResumingVerification = false;

  // Set true when the backend confirms a payment, so a durable
  // success card is shown rather than only a transient snackbar.
  bool _paymentJustConfirmed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadData();
    _restorePendingPayment();
  }

  /// Restores a payment reference saved before an app restart, so a
  /// payment the user made but whose verification was interrupted can
  /// still be confirmed via the "Check payment status" action.
  Future<void> _restorePendingPayment() async {
    final saved = await ApiService.getPendingPaymentReference();

    if (!mounted || saved == null || saved.isEmpty) return;

    setState(() {
      _pendingPaymentReference = saved;
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // Fallback for platforms where the browser return is not
  // observable: when the app comes back to the foreground and a
  // payment reference is still pending, verify it once with the
  // backend. Guarded so a verify already in flight is never doubled.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        _pendingPaymentReference != null &&
        !_isVerifyingPayment) {
      _isResumingVerification = true;

      _verifyPendingPayment();
    }
  }

  /// The SINGLE post-payment confirmation path.
  ///
  /// Asks the Online Backend to verify the pending Paystack reference.
  /// The backend owns all validation and entitlement; this method only
  /// reflects its answer. On success the reference is cleared and the
  /// screen reloads; on failure the reference is KEPT so the user can
  /// retry without paying again.
  Future<void> _verifyPendingPayment() async {
    final reference = _pendingPaymentReference;

    if (reference == null || reference.isEmpty) {
      return;
    }

    if (_isVerifyingPayment) {
      return;
    }

    if (mounted) {
      setState(() {
        _isVerifyingPayment = true;
      });
    }

    final result = await OnlineService.verifyPayment(reference);

    if (!mounted) {
      return;
    }

    if (result.verified) {
      // Confirmed by the backend: reload authoritative state first,
      // then clear the reference so the manual action disappears.
      await _loadData();

      if (!mounted) {
        return;
      }

      setState(() {
        _isVerifyingPayment = false;
        _isResumingVerification = false;
        _pendingPaymentReference = null;
        _paymentJustConfirmed = true;
      });

      // The reference is now settled: clear it from secure storage so
      // it cannot be re-verified after a restart.
      await ApiService.clearPendingPaymentReference();

      if (!mounted) {
        return;
      }

      AppSnackBar.show(ScaffoldMessenger.of(context), result.message);

      return;
    }

    // A CONFIRMED payment withheld only because the email is
    // unverified. Keep the reference (the payment is preserved by the
    // backend), keep the plan as-is, and switch the pending card to
    // the verification + apply action. Nothing failed and nothing is
    // lost.
    if (result.emailVerificationRequired) {
      final wasResuming = _isResumingVerification;

      setState(() {
        _isVerifyingPayment = false;
        _isResumingVerification = false;
        _pendingPaymentNeedsVerification = true;
      });

      if (!wasResuming) {
        AppSnackBar.error(ScaffoldMessenger.of(context), result.message);
      }

      return;
    }

    // Not confirmed. Keep the reference so the user can retry.
    //
    // D25: read the flag BEFORE clearing it. It used to be cleared
    // first, so the check below was always false and a resume-
    // triggered check always showed the snackbar.
    final wasResuming = _isResumingVerification;

    setState(() {
      _isVerifyingPayment = false;
      _isResumingVerification = false;
    });

    // A resume-triggered check stays silent unless it succeeded, so
    // returning to the app does not nag the user with a snackbar.
    if (wasResuming) {
      return;
    }

    AppSnackBar.show(ScaffoldMessenger.of(context), result.message);
  }

  Future<void> _loadPlans() async {
    if (mounted) {
      setState(() {
        _plansLoading = true;
      });
    }

    final result = await ApiService.fetchPlansResult();

    if (!mounted) {
      return;
    }

    setState(() {
      _plansLoading = false;
      _plans = result.isSuccess ? result.data : null;
    });
  }

  Future<void> _loadData() async {
     AppLog.d('Subscription', '_loadData started');
    if (mounted) {
      setState(() {
        _isLoading = true;
      });
    }
    // Runs alongside the profile, devices and plan requests below.
    final plansLoad = _loadPlans();
    AppLog.d('Subscription', 'Fetching profile…');

    final profileResult = await OnlineService.fetchProfileResult();
    final profile = profileResult.data;
     AppLog.d('Subscription', 'Profile result -> $profile');

     AppLog.d('Subscription', 'Fetching devices…');
    final devicesResult = await OnlineService.fetchDevicesResult();
    final devices = devicesResult.orElse(<dynamic>[]);
     AppLog.d('Subscription', 'Devices result -> $devices');

     AppLog.d('Subscription', 'Fetching subscription…');
    final planResult = await ApiService.fetchSubscriptionStatusResult();
    AppLog.d('Subscription', 'Subscription fetch completed');
    await plansLoad;
    

    if (!mounted) {
      return;
    }

    setState(() {
      _userProfile = profile;
      _devices = devices;
      _devicesLoadFailed = devicesResult.isFailure;
      _accountLoadError =
          planResult.failure?.message ?? profileResult.failure?.message;
      _plan = ApiService.subscriptionPlan;
      _status = ApiService.subscriptionStatus;
      _isTrial = ApiService.subscriptionIsTrial;
      _trialDaysRemaining = ApiService.subscriptionTrialDaysRemaining;
      _trialExpiresAt = ApiService.subscriptionTrialExpiresAt;
      _trialEligible = ApiService.subscriptionTrialEligible;
      _isLoading = false;
    });
      AppLog.d('Subscription', '_loadData completed');
  }

  Future<void> _startPayment(
    String plan, {
    bool afterVerification = false,
  }) async {
    if (_isPaymentLoading) {
      return;
    }

    setState(() {
      _isPaymentLoading = true;
    });

    final planDisplayName =
        plan == 'basic' ? 'Basic' : 'Premium';

    AppSnackBar.show(
      ScaffoldMessenger.of(context),
      'Initializing $planDisplayName payment...',
    );

    // D06 (Batch 4b): the typed version says why the payment
    // could not start.
    final initResult =
        await OnlineService.initializePaymentResult(plan);
    final init = initResult.data;

    if (!mounted) {
      return;
    }

    setState(() {
      _isPaymentLoading = false;
    });

    if (init != null && init.authorizationUrl.isNotEmpty) {
      // Retain the reference BEFORE launching Paystack. Without it
      // the payment can never be verified against the backend.
      setState(() {
        _pendingPaymentReference = init.reference;
      });

      // Persist it so an app restart cannot lose the reference
      // before the payment has been verified.
      await ApiService.savePendingPaymentReference(init.reference);

      final uri = Uri.parse(init.authorizationUrl);

      if (await canLaunchUrl(uri)) {
        await launchUrl(
          uri,
          mode: LaunchMode.externalApplication,
        );

        // The browser has been opened, not the payment completed.
        // Verification happens on app resume or via the manual action.
      } else {
        if (!mounted) {
          return;
        }

        AppSnackBar.error(
          ScaffoldMessenger.of(context),
          'Could not open payment link.',
        );
      }
    } else {
      final failure = initResult.failure;

      // Server-enforced: a NEW purchase needs a verified email. Offer
      // the existing verification flow and then continue the SAME
      // purchase. Paystack is never opened before the backend agrees.
      if (failure?.code == 'email_verification_required') {
        await _promptVerifyForPurchase(
          plan,
          afterVerification: afterVerification,
        );
        return;
      }

      AppSnackBar.error(
        ScaffoldMessenger.of(context),
        failure?.message ??
            'Payment initialization failed. Please try again.',
      );
    }
  }

  // ------------------------------------------------------------
  // EMAIL VERIFICATION (shared by trial, purchase and pending pay)
  // ------------------------------------------------------------
  //
  // Uses the SAME proof the Settings tile uses: a fresh Google
  // sign-in whose ID token is sent once to the backend. Nothing is
  // stored locally, and verification never grants access by itself.

  Future<bool> _verifyEmailFlow() async {
    if (_isVerifyingEmail) {
      return false;
    }

    final messenger = ScaffoldMessenger.of(context);

    setState(() => _isVerifyingEmail = true);

    var ok = false;
    String message;

    try {
      final google = await GoogleDriveService.instance.signInIdToken();
      final result = await ApiService.verifyEmailResult(google.idToken);
      ok = result.isSuccess;
      message = ok
          ? 'Email verified.'
          : (result.failure?.message ??
              'Could not verify the email. Try again.');
    } on GoogleDriveException catch (e) {
      message =
          e.cancelled ? 'Cancelled. Your email was not verified.' : e.message;
    }

    if (!mounted) {
      return false;
    }

    setState(() => _isVerifyingEmail = false);

    if (!ok) {
      AppSnackBar.error(messenger, message);
      return false;
    }

    AppSnackBar.success(messenger, message);

    // Reload from the backend, never from a local guess: /auth/me,
    // subscription status and trial eligibility all come back fresh.
    await OnlineService.fetchProfileResult();
    await ApiService.fetchSubscriptionStatusResult();
    await _loadData();

    return true;
  }

  Future<void> _promptVerifyForPurchase(
    String plan, {
    bool afterVerification = false,
  }) async {
    // The user just verified and the backend still refused: show the
    // reason instead of asking for the same proof in a loop.
    if (afterVerification) {
      AppSnackBar.error(
        ScaffoldMessenger.of(context),
        'Your email is verified, but the purchase could not be started. '
        'Please try again.',
      );
      return;
    }

    final planName = plan == 'basic' ? 'Basic' : 'Premium';

    final proceed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Verify your email'),
        content: Text(
          'Verify your email address before purchasing the $planName '
          'plan. Your payment is protected and nothing is charged '
          'until verification is complete.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Not now'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Verify email'),
          ),
        ],
      ),
    );

    if (proceed != true || !mounted) {
      return;
    }

    final verified = await _verifyEmailFlow();

    if (!verified || !mounted) {
      return;
    }

    // Continue the purchase the user originally intended.
    await _startPayment(plan, afterVerification: true);
  }

  Future<void> _verifyEmailForPendingPayment() async {
    final reference = _pendingPaymentReference;

    if (reference == null || reference.isEmpty) {
      return;
    }

    final verified = await _verifyEmailFlow();

    if (!verified || !mounted) {
      return;
    }

    setState(() => _pendingPaymentNeedsVerification = false);

    await _reconcilePendingPayment(reference);
  }

  /// Applies a preserved payment through the backend's idempotent
  /// reconciliation path. The backend re-checks Paystack, requires the
  /// CURRENT verification state, and applies at most once; this method
  /// only mirrors its answer.
  Future<void> _reconcilePendingPayment(String reference) async {
    if (_isVerifyingPayment) {
      return;
    }

    setState(() => _isVerifyingPayment = true);

    final result = await OnlineService.reconcilePayment(reference);

    if (!mounted) {
      return;
    }

    setState(() => _isVerifyingPayment = false);

    if (result.verified) {
      await _loadData();

      if (!mounted) {
        return;
      }

      setState(() {
        _pendingPaymentReference = null;
        _pendingPaymentNeedsVerification = false;
        _paymentJustConfirmed = true;
      });

      await ApiService.clearPendingPaymentReference();

      if (!mounted) {
        return;
      }

      AppSnackBar.success(ScaffoldMessenger.of(context), result.message);

      return;
    }

    if (result.emailVerificationRequired) {
      setState(() => _pendingPaymentNeedsVerification = true);
    }

    AppSnackBar.error(ScaffoldMessenger.of(context), result.message);
  }

  Future<void> _activateTrial({bool afterVerification = false}) async {
    if (_isActivatingTrial || _isVerifyingEmail) {
      return;
    }

    setState(() => _isActivatingTrial = true);

    final result = await OnlineService.activateTrial();

    if (!mounted) {
      return;
    }

    setState(() => _isActivatingTrial = false);

    if (result.isSuccess) {
      final days = result.data?['trial_days_remaining'];
      final message = days is int && days > 0
          ? 'Your 7-day Premium trial is active. $days days remaining.'
          : 'Your 7-day Premium trial is active.';

      await _loadData();

      if (!mounted) {
        return;
      }

      AppSnackBar.success(ScaffoldMessenger.of(context), message);

      return;
    }

    final failure = result.failure;

    // The backend is the authority on eligibility. If it says the email
    // is unverified, prove ownership and retry ONCE; any other refusal
    // (already used, active paid Premium) is shown as the real answer.
    if (failure?.code == 'email_verification_required' &&
        !afterVerification) {
      AppSnackBar.error(
        ScaffoldMessenger.of(context),
        failure!.message,
      );

      final verified = await _verifyEmailFlow();

      if (!verified || !mounted) {
        return;
      }

      await _activateTrial(afterVerification: true);

      return;
    }

    AppSnackBar.error(
      ScaffoldMessenger.of(context),
      failure?.message ??
          'Could not activate the free trial. Please try again.',
    );

    // Reflect the backend's decision (already used, paid Premium, ...).
    await _loadData();
  }

  Widget _buildPlanBadge(
    String text,
    bool highlighted,
  ) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: 10,
        vertical: 5,
      ),
      decoration: BoxDecoration(
        color: highlighted
            ? AppColors.accent
            : AppColors.divider,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        text.toUpperCase(),
        style: TextStyle(
          color: highlighted
              ? Colors.black
              : AppColors.textPrimary,
          fontWeight: FontWeight.bold,
          fontSize: 12,
        ),
      ),
    );
  }

  Widget _buildFeature(
    String text, {
    bool enabled = true,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 9),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            enabled
                ? LucideIcons.circleCheck
                : LucideIcons.circleX,
            size: 18,
            color: enabled
                ? AppColors.accent
                : AppColors.textSecondary,
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                color: enabled
                    ? AppColors.textPrimary
                    : AppColors.textSecondary,
                fontSize: 13,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildActionButton({
    required String text,
    required VoidCallback? onPressed,
  }) {
    // Primary payment action: press compress in the app motion
    // language. PressableScale is a raw Listener, so the button keeps
    // full tap ownership and the disabled state never double-fires.
    return PressableScale(
      child: SizedBox(
        width: double.infinity,
        child: ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: AppColors.accent,
            foregroundColor: Colors.black,
            padding: const EdgeInsets.symmetric(
              vertical: 14,
            ),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(
                AppRadius.md,
              ),
            ),
          ),
          onPressed:
              (_isPaymentLoading || onPressed == null) ? null : onPressed,
          child: _isPaymentLoading
              ? const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.black,
                  ),
                )
              : Text(
                  text,
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 15,
                  ),
                ),
        ),
      ),
    );
  }

  // F8 / D26 helpers. Everything a card says about price or limits
  // comes from _plans.

  Widget _buildPrice(String planId) {
    final plan = _plans?[planId];

    if (plan == null && _plansLoading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 6),
        child: SizedBox(
          width: 24,
          height: 24,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            color: AppColors.accent,
          ),
        ),
      );
    }

    return Text(
      plan?.priceLabel ?? 'Price unavailable',
      style: TextStyle(
        color: plan == null ? AppColors.textSecondary : AppColors.accent,
        fontSize: plan == null ? 18 : 28,
        fontWeight: FontWeight.bold,
      ),
    );
  }

  String _billingLabel(String planId) {
    final plan = _plans?[planId];
    if (plan == null) return '';
    return plan.isMonthly ? 'per month' : 'One-time purchase';
  }

  String _limitLabel(int? limit, String noun) {
    if (limit == null) return 'Unlimited $noun';
    return '$limit $noun per day';
  }

  String _laptopLabel(int? limit) {
    if (limit == null) return 'Multiple paired laptops';
    return limit == 1 ? '1 paired laptop' : '$limit paired laptops';
  }

  // Shown instead of the buy button when prices could not load.
  Widget _buildPricesUnavailable() {
    return Row(
      children: [
        const Expanded(
          child: Text(
            'Prices unavailable. Check your connection.',
            style: TextStyle(
              color: AppColors.textSecondary,
              fontSize: 13,
            ),
          ),
        ),
        TextButton(
          onPressed: _plansLoading ? null : _loadPlans,
          child: const Text(
            'Try again',
            style: TextStyle(color: AppColors.accent),
          ),
        ),
      ],
    );
  }

  Widget _buildBuyButton({
    required String planId,
    required String label,
  }) {
    final plan = _plans?[planId];

    if (plan == null && !_plansLoading) {
      return _buildPricesUnavailable();
    }

    return _buildActionButton(
      text: plan == null
          ? 'Loading prices…'
          : '$label — ${plan.priceLabel}${plan.isMonthly ? '/month' : ''}',
      onPressed: plan == null
          ? null
          : () {
              _startPayment(planId);
            },
    );
  }

  Widget _buildBasicCard({
    required bool currentPlan,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppSpacing.xl),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(
          AppRadius.xl,
        ),
        border: Border.all(
          color: currentPlan
              ? AppColors.accent
              : AppColors.divider,
          width: currentPlan ? 2 : 1,
        ),
      ),
      child: Column(
        crossAxisAlignment:
            CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment:
                MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'BASIC',
                style: TextStyle(
                  color: AppColors.textPrimary,
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
              if (currentPlan)
                _buildPlanBadge(
                  'Current',
                  true,
                ),
            ],
          ),

          const SizedBox(height: 8),

          _buildPrice('basic'),

          Text(
            _billingLabel('basic'),
            style: const TextStyle(
              color: AppColors.textSecondary,
              fontSize: 12,
            ),
          ),

          const SizedBox(height: AppSpacing.lg),

          if (_plans?['basic'] != null)
            _buildFeature(
              _laptopLabel(_plans!['basic']!.laptopLimit),
            ),
          _buildFeature(
            'Local access',
          ),
          if (_plans?['basic'] != null) ...[
            _buildFeature(
              _limitLabel(_plans!['basic']!.uploadLimitPerDay, 'uploads'),
            ),
            _buildFeature(
              _limitLabel(_plans!['basic']!.downloadLimitPerDay, 'downloads'),
            ),
          ],
          _buildFeature(
            'Basic file management',
          ),
          _buildFeature(
            'No remote access',
            enabled: false,
          ),
          _buildFeature(
            'No folder creation',
            enabled: false,
          ),

          if (!currentPlan) ...[
            const SizedBox(height: AppSpacing.md),
            _buildBuyButton(
              planId: 'basic',
              label: 'Unlock Basic',
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildPremiumCard({
    required bool currentPlan,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppSpacing.xl),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [
            AppColors.accent.withAlpha(50),
            AppColors.surface,
          ],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(
          AppRadius.xl,
        ),
        border: Border.all(
          color: AppColors.accent,
          width: 2,
        ),
      ),
      child: Column(
        crossAxisAlignment:
            CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment:
                MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'PREMIUM',
                style: TextStyle(
                  color: AppColors.textPrimary,
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
              _buildPlanBadge(
                currentPlan ? 'Current' : 'Upgrade',
                true,
              ),
            ],
          ),

          const SizedBox(height: 8),

          _buildPrice('premium'),

          Text(
            _billingLabel('premium'),
            style: const TextStyle(
              color: AppColors.textSecondary,
              fontSize: 12,
            ),
          ),

          const SizedBox(height: AppSpacing.lg),

          if (_plans?['premium'] != null)
            _buildFeature(
              _laptopLabel(_plans!['premium']!.laptopLimit),
            ),
          _buildFeature(
            'Remote access',
          ),
          if (_plans?['premium'] != null) ...[
            _buildFeature(
              _limitLabel(_plans!['premium']!.uploadLimitPerDay, 'uploads'),
            ),
            _buildFeature(
              _limitLabel(_plans!['premium']!.downloadLimitPerDay, 'downloads'),
            ),
          ],
          _buildFeature(
            'Create folders',
          ),
          _buildFeature(
            'Full My Cloud experience',
          ),

          if (!currentPlan) ...[
            const SizedBox(height: AppSpacing.md),
            _buildBuyButton(
              planId: 'premium',
              label: 'Upgrade to Premium',
            ),
          ],
        ],
      ),
    );
  }

  /// "6 Nov 2026" from the backend's naive-UTC timestamp.
  ///
  /// The backend stores naive UTC like every other timestamp in this
  /// schema, so a value without an offset is treated as UTC. The date
  /// is presentation only; expiry is decided by the backend.
  String? _formatTrialEnd(String? raw) {
    if (raw == null || raw.isEmpty) {
      return null;
    }

    var value = raw;

    final hasZone = value.endsWith('Z') ||
        RegExp(r'[+-]\d{2}:?\d{2}$').hasMatch(value);

    if (!hasZone) {
      value = '${value}Z';
    }

    final parsed = DateTime.tryParse(value);

    if (parsed == null) {
      return null;
    }

    final local = parsed.toLocal();

    const months = [
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];

    return '${local.day} ${months[local.month - 1]} ${local.year}';
  }

  /// Offer shown to an eligible account that has not started its trial.
  /// Unverified accounts get the verification action first; verified
  /// accounts start the trial directly. Both paths ask the backend.
  Widget _buildTrialOfferCard() {
    final busy = _isActivatingTrial || _isVerifyingEmail;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppSpacing.xl),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(AppRadius.xl),
        border: Border.all(color: AppColors.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'FREE TRIAL',
                style: TextStyle(
                  color: AppColors.textPrimary,
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
              _buildPlanBadge('Available', false),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          Text(
            _emailVerified
                ? 'Start your 7-day Premium trial. '
                    'Every Premium feature is included.'
                : 'Verify your email to activate your 7-day Premium trial.',
            style: const TextStyle(
              color: AppColors.textPrimary,
              fontSize: 15,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            _emailVerified
                ? 'One trial per account. No payment is required.'
                : 'Verifying proves you own this account\'s email. It does '
                    'not start the trial by itself, and no payment is '
                    'required.',
            style: const TextStyle(
              color: AppColors.textSecondary,
              fontSize: 13,
              height: 1.4,
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          PressableScale(
            child: SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.accent,
                  foregroundColor: Colors.black,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(AppRadius.md),
                  ),
                ),
                onPressed: busy ? null : () => _activateTrial(),
                child: busy
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.black,
                        ),
                      )
                    : Text(
                        _emailVerified
                            ? 'Activate 7-day trial'
                            : 'Verify email to activate trial',
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 14,
                        ),
                      ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTrialCard() {
    final days = _trialDaysRemaining;
    final ends = _formatTrialEnd(_trialExpiresAt);

    final remainingText = days == null
        ? 'Your free trial is active.'
        : days <= 1
            ? 'Your free trial ends today.'
            : '$days days left in your free trial.';

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppSpacing.xl),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(
          AppRadius.xl,
        ),
        border: Border.all(
          color: AppColors.accent,
          width: 2,
        ),
      ),
      child: Column(
        crossAxisAlignment:
            CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment:
                MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'FREE TRIAL',
                style: TextStyle(
                  color: AppColors.textPrimary,
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
              _buildPlanBadge(
                'Active',
                false,
              ),
            ],
          ),

          const SizedBox(height: AppSpacing.md),

          Text(
            remainingText,
            style: const TextStyle(
              color: AppColors.textPrimary,
              fontSize: 15,
              fontWeight: FontWeight.w600,
            ),
          ),

          if (ends != null) ...[
            const SizedBox(height: 8),
            Text(
              'Ends $ends',
              style: const TextStyle(
                color: AppColors.textSecondary,
                fontSize: 13,
              ),
            ),
          ],

          const SizedBox(height: 8),

          const Text(
            'Your trial includes every Premium feature. '
            'When it ends, choose Basic or Premium to keep access.',
            style: TextStyle(
              color: AppColors.textSecondary,
              fontSize: 13,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLockedCard() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppSpacing.xl),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(
          AppRadius.xl,
        ),
        border: Border.all(
          color: AppColors.divider,
        ),
      ),
      child: Column(
        crossAxisAlignment:
            CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment:
                MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'LOCKED',
                style: TextStyle(
                  color: AppColors.textPrimary,
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
              _buildPlanBadge(
                'Inactive',
                false,
              ),
            ],
          ),

          const SizedBox(height: AppSpacing.md),

          const Text(
            'Your My Cloud account is currently locked.',
            style: TextStyle(
              color: AppColors.textPrimary,
              fontSize: 15,
              fontWeight: FontWeight.w600,
            ),
          ),

          const SizedBox(height: 8),

          const Text(
            'Choose Basic for local laptop access or '
            'Premium for full remote access.',
            style: TextStyle(
              color: AppColors.textSecondary,
              fontSize: 13,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }

  /// Manual post-payment action. Shown only while a payment
  /// reference is pending, so the user is never left wondering after
  /// returning from Paystack. Disabled with a spinner while verifying.
  Widget _buildPendingPaymentAction() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(AppSpacing.md),
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: BorderRadius.circular(AppRadius.lg),
            border: Border.all(color: AppColors.divider),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _emailVerified
                    ? 'Payment pending confirmation'
                    : 'Payment received — email verification needed',
                style: const TextStyle(
                  color: AppColors.textPrimary,
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                _emailVerified
                    ? 'If you have just paid, check the status below. '
                        'Your plan activates as soon as the payment is confirmed.'
                    : 'Your payment was received, but it cannot be applied '
                        'until your email is verified. Verify your email to '
                        'apply it — you will not be charged again.',
                style: const TextStyle(
                  color: AppColors.textSecondary,
                  fontSize: 12,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              PressableScale(
                child: SizedBox(
                  width: double.infinity,
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.accent,
                      foregroundColor: Colors.black,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(AppRadius.md),
                      ),
                    ),
                    onPressed: (_isVerifyingPayment || _isVerifyingEmail)
                        ? null
                        : !_emailVerified
                            ? _verifyEmailForPendingPayment
                            : _pendingPaymentNeedsVerification
                                ? () => _reconcilePendingPayment(
                                      _pendingPaymentReference!,
                                    )
                                : _verifyPendingPayment,
                    child: (_isVerifyingPayment || _isVerifyingEmail)
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.black,
                            ),
                          )
                        : Text(
                            !_emailVerified
                                ? 'Verify email to apply payment'
                                : _pendingPaymentNeedsVerification
                                    ? 'Apply payment'
                                    : 'Check payment status',
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 14,
                            ),
                          ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  // D27. Same rule as devices_screen.dart, so the two screens agree.
  // This is the device's registration status, NOT whether it is
  // online right now -- the app has no way to know that.
  String _deviceStatusLabel(dynamic status) {
    final s = status?.toString().toLowerCase() ?? '';
    if (s == 'active') return 'Active';
    if (s == 'revoked') return 'Revoked';
    return 'Unknown';
  }

  Color _deviceStatusColor(dynamic status) {
    final s = status?.toString().toLowerCase() ?? '';
    if (s == 'active') return AppColors.success;
    if (s == 'revoked') return AppColors.danger;
    return AppColors.textTertiary;
  }

  Widget _buildDevicesSection() {
    return Column(
      crossAxisAlignment:
          CrossAxisAlignment.start,
      children: [
        const Text(
          'Paired Devices',
          style: TextStyle(
            color: AppColors.textPrimary,
            fontSize: 16,
            fontWeight: FontWeight.bold,
          ),
        ),

        const SizedBox(height: AppSpacing.md),

        if (_devicesLoadFailed)
          const Text(
            'Could not load your laptops. Pull down to try again.',
            style: TextStyle(
              color: AppColors.textSecondary,
            ),
          )
        else if (_devices.isEmpty)
          const Text(
            'No laptops registered with your account yet.',
            style: TextStyle(
              color: AppColors.textSecondary,
            ),
          )
        else
          ListView.separated(
            shrinkWrap: true,
            physics:
                const NeverScrollableScrollPhysics(),
            itemCount: _devices.length,
            separatorBuilder: (_, __) =>
                const SizedBox(
              height: AppSpacing.sm,
            ),
            itemBuilder: (context, i) {
              final dev = _devices[i];

              return Container(
                padding: const EdgeInsets.all(
                  AppSpacing.md,
                ),
                decoration: BoxDecoration(
                  color: AppColors.surface,
                  borderRadius:
                      BorderRadius.circular(
                    AppRadius.lg,
                  ),
                  border: Border.all(
                    color: AppColors.divider,
                  ),
                ),
                child: Row(
                  children: [
                    const Icon(
                      LucideIcons.laptop,
                      color: AppColors.accent,
                    ),
                    const SizedBox(
                      width: AppSpacing.md,
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment:
                            CrossAxisAlignment.start,
                        children: [
                          Text(
                            dev['device_name']
                                    ?.toString() ??
                                'Laptop',
                            style:
                                const TextStyle(
                              color:
                                  AppColors.textPrimary,
                              fontWeight:
                                  FontWeight.bold,
                            ),
                          ),
                          Text(
                            'IP: ${dev['local_ip'] ?? 'Unknown'}',
                            style:
                                const TextStyle(
                              color:
                                  AppColors.textSecondary,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 10,
                          height: 10,
                          decoration: BoxDecoration(
                            color: _deviceStatusColor(dev['status']),
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: AppSpacing.xs),
                        Text(
                          _deviceStatusLabel(dev['status']),
                          style: TextStyle(
                            color: _deviceStatusColor(dev['status']),
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              );
            },
          ),
      ],
    );
  }

  /// Durable success card shown after the backend confirms a payment.
  /// Unlike a snackbar, it persists until the user dismisses it.
  /// Arrives with the app's one-shot entrance (zero stagger) — success
  /// should be noticed; the card itself stays still afterwards.
  Widget _buildPaymentConfirmedCard() {
    return EntranceItem(
      index: 0,
      child: Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: AppSpacing.lg),
      padding: const EdgeInsets.all(AppSpacing.lg),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(AppRadius.lg),
        border: Border.all(color: AppColors.accent, width: 2),
      ),
      child: Row(
        children: [
          const Icon(LucideIcons.circleCheck, color: AppColors.accent),
          const SizedBox(width: AppSpacing.sm),
          const Expanded(
            child: Text(
              'Payment confirmed. Your plan is active.',
              style: TextStyle(
                color: AppColors.textPrimary,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          IconButton(
            icon: const Icon(
              LucideIcons.x,
              color: AppColors.textSecondary,
              size: 18,
            ),
            onPressed: () => setState(() => _paymentJustConfirmed = false),
          ),
        ],
      ),
    ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final plan = _plan;

    final status = _status;

    final isLocked =
        plan.toLowerCase() == 'locked';

    final isBasic =
        plan.toLowerCase() == 'basic';

    final isPremium =
        plan.toLowerCase() == 'premium';

    // During a trial the backend reports the Premium access tier with
    // is_trial = true. Trial is checked first: it is a fourth display
    // state, not a paid plan.
    final isTrial = _isTrial;

    // A paid Premium account never sees the trial offer; the backend
    // would refuse activation anyway. An eligible account keeps seeing
    // it until the trial is used (the marker is cleared then).
    final isPaidPremium = isPremium && !isTrial;
    final showTrialOffer =
        _trialEligible && !isTrial && !isPaidPremium;

    return Scaffold(
      backgroundColor: AppColors.background,

      appBar: AppBar(
        backgroundColor: AppColors.background,
        elevation: 0,
        title: const Text(
          'Account & Subscription',
        ),
      ),

      body: _isLoading
          // Same no-flash spinner contract as the other screens.
          ? const Center(child: DelayedSpinner())
          : RefreshIndicator(
              onRefresh: _loadData,
              color: AppColors.accent,
              child: SingleChildScrollView(
                physics:
                    const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.all(
                  AppSpacing.xl,
                ),
                child: Column(
                  crossAxisAlignment:
                      CrossAxisAlignment.start,
                  children: [
                    // Durable success card, shown after the backend
                    // confirms a payment (survives until dismissed).
                    if (_paymentJustConfirmed)
                      _buildPaymentConfirmedCard(),

                    // Why the account or plan could not be refreshed (D06)
                    if (_accountLoadError != null)
                      Padding(
                        padding: const EdgeInsets.only(
                          bottom: AppSpacing.md,
                        ),
                        child: Text(
                          '${_accountLoadError!} Pull down to try again.',
                          style: const TextStyle(
                            color: AppColors.textSecondary,
                          ),
                        ),
                      ),

                    // USER INFORMATION
                    Container(
                      width: double.infinity,
                      padding:
                          const EdgeInsets.all(
                        AppSpacing.lg,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.surface,
                        borderRadius:
                            BorderRadius.circular(
                          AppRadius.lg,
                        ),
                        border: Border.all(
                          color: AppColors.divider,
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment:
                            CrossAxisAlignment.start,
                        children: [
                          Text(
                            _userProfile?['user']
                                        ?['username']
                                    ?.toString()
                                    .toUpperCase() ??
                                'MY CLOUD USER',
                            style:
                                const TextStyle(
                              color:
                                  AppColors.textPrimary,
                              fontSize: 18,
                              fontWeight:
                                  FontWeight.bold,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            _userProfile?['user']
                                        ?['email']
                                    ?.toString() ??
                                'No email logged in',
                            style:
                                const TextStyle(
                              color:
                                  AppColors.textSecondary,
                              fontSize: 14,
                            ),
                          ),
                        ],
                      ),
                    ),

                    const SizedBox(
                      height: AppSpacing.xxl,
                    ),

                    // CURRENT PLAN
                    Row(
                      mainAxisAlignment:
                          MainAxisAlignment.spaceBetween,
                      children: [
                        const Text(
                          'Current Plan',
                          style: TextStyle(
                            color:
                                AppColors.textPrimary,
                            fontSize: 20,
                            fontWeight:
                                FontWeight.bold,
                          ),
                        ),
                        _buildPlanBadge(
                          isTrial ? 'Trial' : plan,
                          isPremium || isTrial,
                        ),
                      ],
                    ),

                    const SizedBox(
                      height: AppSpacing.md,
                    ),

                    Text(
                      isTrial
                          ? 'Your free trial is active.'
                          : status == 'active'
                              ? 'Your subscription is active.'
                              : 'No active subscription.',
                      style: const TextStyle(
                        color:
                            AppColors.textSecondary,
                        fontSize: 13,
                      ),
                    ),

                    const SizedBox(
                      height: AppSpacing.lg,
                    ),

                    // TRIAL OFFER — eligible but not activated yet.
                    if (showTrialOffer) ...[
                      _buildTrialOfferCard(),

                      const SizedBox(
                        height: AppSpacing.lg,
                      ),
                    ],

                    // PENDING PAYMENT — only when a reference waits
                    if (_pendingPaymentReference != null) ...[
                      _buildPendingPaymentAction(),

                      const SizedBox(
                        height: AppSpacing.lg,
                      ),
                    ],

                    // TRIAL — before Premium because the backend
                    // reports the Premium access tier while active.
                    if (isTrial) ...[
                      _buildTrialCard(),

                      const SizedBox(
                        height: AppSpacing.xl,
                      ),

                      _buildBasicCard(
                        currentPlan: false,
                      ),

                      const SizedBox(
                        height: AppSpacing.xl,
                      ),

                      _buildPremiumCard(
                        currentPlan: false,
                      ),
                    ],

                    // LOCKED
                    if (isLocked) ...[
                      _buildLockedCard(),

                      const SizedBox(
                        height: AppSpacing.xl,
                      ),

                      _buildBasicCard(
                        currentPlan: false,
                      ),

                      const SizedBox(
                        height: AppSpacing.xl,
                      ),

                      _buildPremiumCard(
                        currentPlan: false,
                      ),
                    ],

                    // BASIC
                    if (isBasic) ...[
                      _buildBasicCard(
                        currentPlan: true,
                      ),

                      const SizedBox(
                        height: AppSpacing.xl,
                      ),

                      _buildPremiumCard(
                        currentPlan: false,
                      ),
                    ],

                    // PREMIUM (paid)
                    if (isPremium && !isTrial) ...[
                      _buildPremiumCard(
                        currentPlan: true,
                      ),

                      const SizedBox(
                        height: AppSpacing.md,
                      ),

                      const Text(
                        'Premium includes remote access, '
                        'unlimited transfers and folder creation.',
                        style: TextStyle(
                          color:
                              AppColors.textSecondary,
                          fontSize: 13,
                        ),
                      ),
                    ],

                    const SizedBox(
                      height: AppSpacing.xxl,
                    ),

                    // DEVICES
                    _buildDevicesSection(),
                  ],
                ),
              ),
            ),
    );
  }
}

