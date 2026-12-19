import 'package:flutter/material.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';

/// What the app actually knows about the laptop right now.
///
/// The old badge took a single `bool isOnline`, which forced four very
/// different situations into two pills: a laptop that has not been
/// probed yet, a laptop that cannot be reached, a laptop that answered
/// 401/403, and a laptop that is genuinely serving. Collapsing those is
/// D50, and it is the same mistake as D13 in home_tab.
enum ServerStatus {
  /// No answer yet. Nothing is known.
  checking,

  /// The laptop answered and is serving.
  online,

  /// The laptop could not be reached at all.
  unreachable,

  /// The laptop answered, but refused: the session expired, the device
  /// was revoked, or the plan does not cover the request. Reachable is
  /// not the same as usable, and the user needs to know which.
  blocked,

  /// The laptop answered and is reachable, but its My Cloud online sign-in
  /// is unavailable right now (internet down / token refresh inconclusive).
  /// This is a degraded state, not OFFLINE: the laptop is still serving on
  /// LAN and the wake button must not appear.
  cloudOffline,
}

class ServerStatusBadge extends StatelessWidget {
  /// Required on purpose. The old parameter defaulted to `true`, so any
  /// call site that forgot it rendered a reassuring green ONLINE pill
  /// for a server nobody had checked. Status displays must fail closed.
  final ServerStatus status;

  const ServerStatusBadge({
    super.key,
    required this.status,
  });

  Color get _color {
    switch (status) {
      case ServerStatus.online:
        return AppColors.success;
      case ServerStatus.unreachable:
        return AppColors.danger;
      case ServerStatus.blocked:
        return AppColors.warning;
      case ServerStatus.cloudOffline:
        return AppColors.warning;
      case ServerStatus.checking:
        return AppColors.textTertiary;
    }
  }

  String get _label {
    switch (status) {
      case ServerStatus.online:
        return 'ONLINE';
      case ServerStatus.unreachable:
        return 'OFFLINE';
      case ServerStatus.blocked:
        return 'BLOCKED';
      case ServerStatus.cloudOffline:
        return 'BAD NETWORK CONNECTION';
      case ServerStatus.checking:
        return 'CHECKING';
    }
  }

  @override
  Widget build(BuildContext context) {
    final color = _color;

    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.xs,
      ),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(AppRadius.full),
        border: Border.all(color: AppColors.divider),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: color,
            ),
          ),
          const SizedBox(width: AppSpacing.xs),
          Text(
            _label,
            style: TextStyle(
              color: color,
              fontSize: 10,
              fontWeight: FontWeight.bold,
            ),
          ),
        ],
      ),
    );
  }
}
