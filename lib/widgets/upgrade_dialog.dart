// lib/widgets/upgrade_dialog.dart
//
// One place where a plan limit is explained to the user.
//
// WHY THIS EXISTS
// ---------------
// Before this, a plan limit surfaced as a bare error message. The
// user saw "Premium subscription is required to create folders" and
// had no idea what to do about it. Worse, the same 403 status is
// returned for sandbox refusals and auth failures, so a plan limit
// was indistinguishable from a bug.
//
// This dialog turns a plan limit into a decision: here is what you
// tried, here is why it needs a different plan, here is the button.
//
// VERIFIED AGAINST LIVE SOURCE
// ----------------------------
//   AppColors.surface / accent / textPrimary / textSecondary / danger
//   AppSpacing.sm / md / lg / xl / xxl
//   SubscriptionScreen  -> ../screens/subscription_screen.dart
//
// Imports only what it uses. If any theme token name differs in
// your build, the analyzer will name it and it is a one-word fix.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../screens/subscription_screen.dart';
import '../services/api_service.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';
import 'pressable_scale.dart';

/// Which plan the user needs.
enum UpgradeTarget {
  /// Basic is needed — the account is currently Locked.
  basic,

  /// Premium is needed — the account is currently Basic.
  premium,
}

class UpgradeDialog {
  UpgradeDialog._();

  /// Show the upgrade prompt for a blocked action.
  ///
  /// [feature] names what the user tried to do, in their own words —
  /// "view videos", "create folders", "access files remotely". It
  /// MUST be filled in by the caller; a generic "this feature" reads
  /// as a paywall.
  ///
  /// [reason] is one sentence explaining WHY that plan is needed.
  ///
  /// Returns true when the user chose to upgrade.
  static Future<bool> show(
    BuildContext context, {
    required UpgradeTarget target,
    required String feature,
    required String reason,
  }) async {
    final isPremium = target == UpgradeTarget.premium;

    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          backgroundColor: AppColors.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          title: Row(
            children: [
              Icon(
                isPremium
                    ? LucideIcons.badgeCheck
                    : LucideIcons.lockOpen,
                color: AppColors.accent,
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  isPremium ? 'Premium required' : 'Basic required',
                  style: const TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                // Names the action the user actually attempted, so
                // the dialog never reads as a generic paywall.
                'You tried to $feature.',
                style: const TextStyle(
                  color: AppColors.textPrimary,
                  fontSize: 14,
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              Text(
                reason,
                style: const TextStyle(
                  color: AppColors.textSecondary,
                  fontSize: 13,
                  height: 1.4,
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text(
                'Not now',
                style: TextStyle(color: AppColors.textSecondary),
              ),
            ),
            // Press compress on the action the user is about to take.
            PressableScale(
              child: ElevatedButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.accent,
                  foregroundColor: Colors.black,
                ),
                child: Text(
                  isPremium ? 'Upgrade to Premium' : 'Upgrade to Basic',
                ),
              ),
            ),
          ],
        );
      },
    );

    if (result != true) return false;

    // Route to the purchase. This dialog never sells anything
    // itself — SubscriptionScreen stays the only place that owns
    // payment, so pricing and Paystack logic live in exactly one
    // place.
    if (context.mounted) {
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => const SubscriptionScreen(),
        ),
      );
    }

    return true;
  }

  // ------------------------------------------------------------
  // CONVENIENCE WRAPPERS
  // ------------------------------------------------------------
  //
  // These exist so call sites read as intent rather than as
  // configuration. Each one is a plan limit the app actually has.

  /// Viewing a video on a non-Premium plan.
  static Future<bool> forVideoPlayback(BuildContext context) {
    return show(
      context,
      target: UpgradeTarget.premium,
      feature: 'view a video',
      reason:
          'Video playback streams large files, so it is part of '
          'Premium. Basic includes viewing images and local access '
          'to your laptop.',
    );
  }

  /// Creating a folder on a non-Premium plan.
  static Future<bool> forFolderCreation(BuildContext context) {
    return show(
      context,
      target: UpgradeTarget.premium,
      feature: 'create a folder',
      reason:
          'Folder creation is part of Premium. Basic includes '
          'viewing and downloading files.',
    );
  }

  /// Remote access on a non-Premium plan.
  static Future<bool> forRemoteAccess(BuildContext context) {
    return show(
      context,
      target: UpgradeTarget.premium,
      feature: 'access your laptop remotely',
      reason:
          'Remote access is part of Premium. Basic includes local '
          'access when your phone is on the same network.',
    );
  }

  /// Any file operation while the account is Locked.
  static Future<bool> forLockedAccount(BuildContext context) {
    return show(
      context,
      target: UpgradeTarget.basic,
      feature: 'use My Cloud',
      reason:
          'Basic is a one-time purchase and includes local access, '
          'image viewing, and daily upload and download allowances.',
    );
  }

  /// F4: a user-requested prompt for a failed upload, download or
  /// cloud-save start. No pop-ups are opened automatically by the queue.
  static Future<bool> forTransferFailure(
    BuildContext context, {
    required int? statusCode,
    required String message,
    required String feature,
    String? code,
  }) async {
    if (!ApiService.isTransferUpgradeResponse(
      statusCode,
      message,
      code: code,
    )) {
      return false;
    }

    if (ApiService.isDailyTransferLimitResponse(statusCode, message)) {
      await show(
        context,
        target: UpgradeTarget.premium,
        feature: feature,
        reason: '$message You can wait for your daily allowance to renew, '
            'or view the Premium plan for unlimited uploads and downloads.',
      );
    } else if (code == 'export_premium_required') {
      await show(
        context,
        target: UpgradeTarget.premium,
        feature: feature,
        reason: message,
      );
    } else {
      await showIfPlanLimit(
        context,
        statusCode: statusCode,
        message: message,
      );
    }
    return true;
  }

  // ------------------------------------------------------------
  // FROM A REFUSED REQUEST (F4)
  // ------------------------------------------------------------

  /// Opens the right upgrade prompt when a refused request was a
  /// plan limit, and returns true. Returns false and shows nothing
  /// when it was not, so the caller shows its usual error.
  ///
  /// The laptop's message picks the prompt: folder creation, remote
  /// access and video have their own; anything else that names
  /// Premium gets a Premium prompt; the rest means the account has
  /// no active plan.
  static Future<bool> showIfPlanLimit(
    BuildContext context, {
    required int? statusCode,
    required String message,
  }) async {
    if (statusCode == null ||
        !ApiService.isPlanLimitResponse(statusCode, message)) {
      return false;
    }

    final lower = message.toLowerCase();

    if (lower.contains('create folders')) {
      await forFolderCreation(context);
    } else if (lower.contains('remote access')) {
      await forRemoteAccess(context);
    } else if (lower.contains('video')) {
      await forVideoPlayback(context);
    } else if (lower.contains('premium') && !lower.contains('basic or premium')) {
      await show(
        context,
        target: UpgradeTarget.premium,
        feature: 'do that',
        reason: message,
      );
    } else {
      await forLockedAccount(context);
    }

    return true;
  }
}
