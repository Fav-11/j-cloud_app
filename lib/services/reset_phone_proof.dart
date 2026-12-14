// lib/services/reset_phone_proof.dart
//
// The phone half of STAGE6 Option A′ (see
// STAGE6_RESET_IN_APP_PROOF_PHONE_HALF_FIX_DESIGN.md): the stored proof a
// password-reset request can attach so the online backend can answer with
// the code in this app instead of leaving it to the mailbox.
//
// This is a deliberate leaf module. api_service.dart imports it, and
// push_notification_service.dart imports the single storage-key constant
// so the reset proof and the push service can never drift apart on where
// the registration lives. Nothing here touches Firebase or a platform
// channel, so neither service's import graph grows a plugin dependency
// just to parse a saved map.

import 'dart:convert';

import '../models/push_notification_policy.dart';

/// Keystore key for the stored B1 push registration.
///
/// The same value PushNotificationService writes on enrollment and reads
/// (and deletes) on invalidation. Declared here so there is one source
/// of truth; that service re-points its private copy at this constant.
const String pushRegistrationStorageKey = 'jcloud_push_registration_v1';

/// The registration halves the reset proof needs.
class ResetRegistration {
  const ResetRegistration({required this.id, required this.guard});

  final String id;
  final String guard;
}

/// Reads the proof halves out of the stored registration JSON.
///
/// Takes the registration as it is handed in: either the stored JSON
/// text or an already-decoded map. Returns null for anything that is
/// not a confirmed registration with an opaque id and guard - the same
/// discipline PushNotificationPolicy.enforces for the B1 routes. A
/// phone that never completed enrollment therefore sends a plain
/// unauthenticated reset request instead of half a proof.
ResetRegistration? resetRegistrationFrom(Object? raw) {
  // The keystore holds text, so the stored form is decoded here rather
  // than by every caller. Malformed JSON is not an error: it reads as
  // "no registration", which is exactly the signed-out answer.
  Object? value = raw;

  if (value is String) {
    try {
      value = jsonDecode(value);
    } catch (_) {
      return null;
    }
  }

  if (value is! Map) return null;

  final registration = value.cast<String, dynamic>();
  final id = registration['id'];
  final guard = registration['guard'];

  if (registration['confirmed'] != true ||
      !PushNotificationPolicy.opaque(id) ||
      !PushNotificationPolicy.opaque(guard)) {
    return null;
  }

  return ResetRegistration(
    id: id! as String,
    guard: guard! as String,
  );
}

/// The four halves of a proved reset request, as the online backend
/// reads them (Option A′):
///
/// * the phone's live access token, sent as the bearer the endpoint's
///   `get_optional_current_user` already resolves to an account;
/// * the phone refresh token, registration id and guard, in the body,
///   which the server checks against that same account's live session,
///   family and active registration.
///
/// Every half is already in the keystore for a signed-in phone; nothing
/// is minted, persisted or sent anywhere but this one request.
class ResetPhoneProof {
  const ResetPhoneProof({
    required this.accessToken,
    required this.refreshToken,
    required this.registrationId,
    required this.guard,
  });

  final String accessToken;
  final String refreshToken;
  final String registrationId;
  final String guard;

  /// The body fields the endpoint accepts. Sending none of them is
  /// always valid: the server answers its single generic 202.
  Map<String, String> toBodyFields() => <String, String>{
        'phone_refresh_token': refreshToken,
        'registration_id': registrationId,
        'guard': guard,
      };

  Map<String, String> toHeaders() => <String, String>{
        'Authorization': 'Bearer $accessToken',
      };
}

/// Builds the proof from what the keystore holds, or null when any half
/// is missing or malformed.
///
/// Allowing a partial proof to be sent would be pointless: the server
/// requires the complete set before it will return a code, and a
/// request that carries half of it is simply the unauthenticated one.
ResetPhoneProof? buildResetPhoneProof({
  required Object? registrationJson,
  required String? accessToken,
  required String? refreshToken,
}) {
  final registration = resetRegistrationFrom(registrationJson);
  final token = _usable(accessToken);
  final refresh = _usable(refreshToken);

  if (registration == null || token == null || refresh == null) {
    return null;
  }

  return ResetPhoneProof(
    accessToken: token,
    refreshToken: refresh,
    registrationId: registration.id,
    guard: registration.guard,
  );
}

/// A stored token is usable only when it carries something other than
/// surrounding whitespace; a blank value reads as "signed out".
String? _usable(String? raw) {
  final value = raw?.trim();

  return (value == null || value.isEmpty) ? null : value;
}