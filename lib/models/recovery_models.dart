// lib/models/recovery_models.dart
//
// Small, dependency-free value types shared by the phone recovery
// service and ApiService. None of them is an authorization source: the
// account decides whether an attempt exists and whether Resume may run.

/// The phone's account-bound recovery draft.
///
/// Kept in secure storage. [secret] and [pendingPin] are credentials-like
/// material; never log or display them.
class PairingRecoveryDraft {
  final String accountId;
  final String secret;
  final String phoneId;
  final String? pendingPin;
  final String? pendingAddress;
  final DateTime createdAt;

  const PairingRecoveryDraft({
    required this.accountId,
    required this.secret,
    required this.phoneId,
    required this.createdAt,
    this.pendingPin,
    this.pendingAddress,
  });

  bool get canResume =>
      secret.isNotEmpty && phoneId.isNotEmpty && pendingPin != null;

  @override
  String toString() =>
      'PairingRecoveryDraft(account=$accountId, hasSecret=${secret.isNotEmpty}, '
      'hasPin=${pendingPin != null})';
}

/// Minimal account-side existence answer. No progress is exposed.
class RecoveryAccountStatus {
  final String? attemptId;
  final DateTime? expiresAt;

  const RecoveryAccountStatus({this.attemptId, this.expiresAt});

  bool get pending => attemptId != null;
}

/// A one-time Resume ticket. Treated as a credential: it is sent only
/// over the pinned LAN connection and never stored.
class RecoveryTicket {
  final String ticket;
  final DateTime? expiresAt;

  const RecoveryTicket(this.ticket, this.expiresAt);
}

/// Result of the read-only pinned laptop locator.
class RecoveryLocation {
  final String? base;
  final bool tooLarge;
  final bool noInterfaces;

  const RecoveryLocation({this.base, this.tooLarge = false, this.noInterfaces = false});

  bool get found => base != null;
}
