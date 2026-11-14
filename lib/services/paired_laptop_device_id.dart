// lib/services/paired_laptop_device_id.dart
//
// The laptop the phone is paired with, ACCOUNT-BOUND.
//
// After successful secure pairing, the phone receives the laptop's
// authoritative device id from the laptop itself (the value the
// laptop persists in its own `.device_id` file and registers online).
// The phone saves it here so that relay setup always targets the
// correct laptop - never the first non-phone device in the online
// device list, and never a revoked or stale registration.
//
// The id is scoped per account so that account A's selected laptop
// is never exposed when account B signs in on the same phone.
//
// STORAGE
//
// `paired_laptop_device_id_<account id>`. SharedPreferences is used
// because this is a phone-side selection, not a credential; the
// backend re-verifies ownership and active status on every relay
// session request, so a stale local value can never authorize access.
//
// LIFECYCLE
//
// - successful pairing: save(accountId, deviceId) - replaces any
//   previous selection for this account;
// - normal sign-out: untouched (clearSession never calls clear());
// - account switch: untouched (the other account uses its own key);
// - confirmed revocation of the selected laptop: clear(accountId);
// - selected laptop missing from the device list: clear(accountId)
//   and return a clear recoverable error to the user.
import 'package:shared_preferences/shared_preferences.dart';

class PairedLaptopDeviceId {
  PairedLaptopDeviceId._();

  /// Prefs key holding [accountId]'s selected paired laptop device id.
  static String keyFor(String accountId) =>
      'paired_laptop_device_id_$accountId';

  /// The paired laptop device id for [accountId], or null when this
  /// account has never paired a laptop on this phone, or the pairing
  /// was cleared.
  static Future<String?> read(String accountId) async {
    final prefs = await SharedPreferences.getInstance();

    final value = prefs.getString(keyFor(accountId));

    return (value == null || value.isEmpty) ? null : value;
  }

  /// Remembers [deviceId] as [accountId]'s paired laptop device id.
  ///
  /// Called only after successful authentication (secure pairing
  /// completed and the laptop returned its local session token).
  static Future<void> save(String accountId, String deviceId) async {
    final prefs = await SharedPreferences.getInstance();

    await prefs.setString(keyFor(accountId), deviceId);
  }

  /// Forgets [accountId]'s paired laptop device id.
  ///
  /// Called when the selected laptop is confirmed revoked or missing
  /// so the user must pair again rather than silently connecting to
  /// another registered laptop.
  static Future<void> clear(String accountId) async {
    final prefs = await SharedPreferences.getInstance();

    await prefs.remove(keyFor(accountId));
  }
}