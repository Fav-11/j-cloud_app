// lib/services/phone_device_identity.dart
//
// The phone's own device identity in the Online Backend.
//
// WHAT THIS VALUE IS
//
// POST /api/v1/devices/register creates a device row under the token's
// account, and relay sessions validate the phone's device id together
// with the laptop's inside that same account. The id is therefore
// ACCOUNT-BOUND - not an installation id, and not a pairing id:
//
//   * one phone signed into two accounts needs one identity per account;
//   * presenting account A's identity with account B's token is a
//     foreign-device request (the backend answers 403/404), which must
//     never be mistaken for a revocation of B's device.
//
// STORAGE
//
// `phone_device_id_<account id>`. An older build stored a single unscoped
// `phone_device_id`; that value cannot be attributed to an account, so it
// is never read. The next relay setup registers a fresh identity for the
// account that is signed in. Losing one registration is safe; sending
// another account's device id is not.
//
// LIFECYCLE
//
// - normal sign-out: untouched (clearSession never calls clear());
// - account switch: untouched (the other account uses its own key);
// - confirmed revocation / confirmed account deletion: clear(accountId);
// - temporary failures: untouched.
import 'package:shared_preferences/shared_preferences.dart';

class PhoneDeviceIdentity {
  PhoneDeviceIdentity._();

  /// Pre-v2 global value. Never read; removed when an identity is saved.
  static const String legacyKey = 'phone_device_id';

  /// Prefs key holding [accountId]'s registered phone device id.
  static String keyFor(String accountId) => 'phone_device_id_$accountId';

  /// The identity registered for [accountId], or null when this account
  /// has never registered one on this phone.
  static Future<String?> read(String accountId) async {
    final prefs = await SharedPreferences.getInstance();

    final value = prefs.getString(keyFor(accountId));

    return (value == null || value.isEmpty) ? null : value;
  }

  /// Remembers [deviceId] as the identity registered for [accountId].
  static Future<void> save(String accountId, String deviceId) async {
    final prefs = await SharedPreferences.getInstance();

    await prefs.setString(keyFor(accountId), deviceId);

    // The unscoped value can belong to any account; it must not survive
    // as a fallback that some later code path could pick up.
    await prefs.remove(legacyKey);
  }

  /// Forgets [accountId]'s identity. Only a confirmed revocation or a
  /// confirmed account deletion may call this.
  static Future<void> clear(String accountId) async {
    final prefs = await SharedPreferences.getInstance();

    await prefs.remove(keyFor(accountId));
    await prefs.remove(legacyKey);
  }

  /// Drops the unattributable legacy value, when an account id is not
  /// available to scope the cleanup.
  static Future<void> clearLegacy() async {
    final prefs = await SharedPreferences.getInstance();

    await prefs.remove(legacyKey);
  }
}
