// lib/services/pairing_recovery.dart
//
// Phone-side Resumable Pairing Recovery storage and the read-only
// pinned laptop locator (Recovery Step 5, Option A).
//
// The draft is account-bound and lives in secure storage:
//   pairing_recovery_secret_<account>      32 CSPRNG bytes (hex)
//   pairing_recovery_phone_id_<account>    opaque id the account uses
//   pairing_recovery_pending_pin_<account> certificate pin of the
//                                          interrupted pairing
//   pairing_recovery_address_<account>     last address that answered
//   pairing_recovery_created_at_<account>  draft age
//
// The pending pin is NOT the confirmed LaptopTrust pin: hasPin and
// acceptPinned never see it. It is promoted only by a successful
// pairing/Resume through LaptopTrust.savePin.
//
// The locator is read-only. It calls GET /api/v1/health only, through a
// client pinned to the pending certificate. It never calls /pair/start,
// /pair/reveal, /pair, or /pair/resume. A health reply is accepted only
// when the pinned TLS handshake already succeeded.

import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/io_client.dart';

import '../models/recovery_models.dart';
import '../utils/app_log.dart';
import 'laptop_trust.dart';
import 'network_prefix_service.dart';

class PairingRecovery {
  PairingRecovery._();

  static const FlutterSecureStorage _storage = FlutterSecureStorage();

  /// The approved roughly-one-day window.
  static const Duration draftWindow = Duration(hours: 24);

  static const int maxPerInterface = 1024;
  static const int maxTotalProbes = 2048;
  static const int maxConcurrentProbes = 32;
  static const Duration probeTimeout = Duration(milliseconds: 1500);
  static const Duration scanDeadline = Duration(seconds: 60);

  static String _key(String accountId, String suffix) =>
      'pairing_recovery_${suffix}_$accountId';

  /// TESTING SEAM: replaces the real locator. Production leaves it null.
  static Future<RecoveryLocation> Function(String pin, String? savedAddress)?
      locateForTesting;

  static String _randomHex(int bytes) =>
      LaptopTrust.bytesToHex(LaptopTrust.randomBytes(bytes));

  static Future<void> _deleteKeys(String accountId) async {
    for (final suffix in const [
      'secret',
      'phone_id',
      'pending_pin',
      'address',
      'created_at',
    ]) {
      try {
        await _storage.delete(key: _key(accountId, suffix));
      } catch (_) {
        // Best effort: a failed cleanup leaves an unusable draft, never
        // an authorization to resume.
      }
    }
  }

  /// The current draft, or null when absent/expired/incomplete.
  ///
  /// An expired or incomplete draft is deleted: it must not be reused.
  static Future<PairingRecoveryDraft?> readDraft(String accountId) async {
    try {
      final secret = await _storage.read(key: _key(accountId, 'secret'));
      final phoneId = await _storage.read(key: _key(accountId, 'phone_id'));
      final created = await _storage.read(key: _key(accountId, 'created_at'));

      if (secret == null ||
          secret.length != 64 ||
          phoneId == null ||
          phoneId.isEmpty ||
          created == null) {
        return null;
      }

      final createdAt = DateTime.tryParse(created);

      if (createdAt == null ||
          DateTime.now().difference(createdAt) > draftWindow) {
        await _deleteKeys(accountId);
        return null;
      }

      final pin = await _storage.read(key: _key(accountId, 'pending_pin'));
      final address = await _storage.read(key: _key(accountId, 'address'));

      return PairingRecoveryDraft(
        accountId: accountId,
        secret: secret,
        phoneId: phoneId,
        createdAt: createdAt,
        pendingPin: pin != null && LaptopTrust.isHex(pin, 32)
            ? pin.toLowerCase()
            : null,
        pendingAddress: address,
      );
    } catch (e) {
      AppLog.e('PairingRecovery', 'Could not read recovery draft', error: e);

      return null;
    }
  }

  /// Reuses one draft per account, creating the secret and phone id
  /// before any pairing request. Null means secure storage failed and
  /// pairing must not start.
  static Future<PairingRecoveryDraft?> ensureDraft(String accountId) async {
    final existing = await readDraft(accountId);

    if (existing != null) return existing;

    final secret = _randomHex(32);
    final phoneId = _randomHex(16);
    final createdAt = DateTime.now();

    try {
      await _storage.write(key: _key(accountId, 'secret'), value: secret);
      await _storage.write(key: _key(accountId, 'phone_id'), value: phoneId);
      await _storage.write(
        key: _key(accountId, 'created_at'),
        value: createdAt.toIso8601String(),
      );
    } catch (e) {
      AppLog.e('PairingRecovery', 'Could not save recovery draft', error: e);
      await _deleteKeys(accountId);

      return null;
    }

    return PairingRecoveryDraft(
      accountId: accountId,
      secret: secret,
      phoneId: phoneId,
      createdAt: createdAt,
    );
  }

  /// Saves the pending pin and the address that answered, after the
  /// commitment check and typed-code match but BEFORE `/pair`.
  static Future<bool> savePendingPin(
    String accountId,
    String fingerprint,
    String address,
  ) async {
    final value = fingerprint.toLowerCase();

    if (!LaptopTrust.isHex(value, 32)) return false;

    final draft = await readDraft(accountId);

    if (draft == null) return false;

    try {
      await _storage.write(
        key: _key(accountId, 'pending_pin'),
        value: value,
      );
      await _storage.write(
        key: _key(accountId, 'address'),
        value: address,
      );

      return true;
    } catch (e) {
      AppLog.e('PairingRecovery', 'Could not save pending pin', error: e);

      try {
        await _storage.delete(key: _key(accountId, 'pending_pin'));
      } catch (_) {}

      return false;
    }
  }

  /// A successful pairing/Resume (or a deliberate abandonment) clears
  /// the draft and pending pin.
  static Future<void> clear(String accountId) => _deleteKeys(accountId);

  /// Read-only, pinned discovery. Never changes any state.
  static Future<RecoveryLocation> locateLaptop({
    required String pin,
    String? savedAddress,
  }) async {
    if (locateForTesting != null) {
      return locateForTesting!(pin, savedAddress);
    }

    if (!LaptopTrust.isHex(pin, 32)) {
      return const RecoveryLocation();
    }

    final saved = savedAddress;

    if (saved != null && _isLaptopBase(saved)) {
      final client = IOClient(LaptopTrust.clientPinnedTo(pin));

      try {
        if (await _probeBase(client, saved)) {
          return RecoveryLocation(base: saved);
        }
      } finally {
        client.close();
      }
    }

    final interfaces = await NetworkPrefixService.ipv4Interfaces();

    if (interfaces.isEmpty) {
      return const RecoveryLocation(noInterfaces: true);
    }

    final plan = NetworkPrefixService.planFor(
      interfaces,
      maxPerInterface: maxPerInterface,
      maxTotal: maxTotalProbes,
    );

    if (plan.targets.isEmpty) {
      return RecoveryLocation(tooLarge: plan.tooLarge);
    }

    final deadline = DateTime.now().add(scanDeadline);

    for (var start = 0; start < plan.targets.length; start += maxConcurrentProbes) {
      if (DateTime.now().isAfter(deadline)) break;

      final end = (start + maxConcurrentProbes).clamp(0, plan.targets.length);
      final chunk = plan.targets.sublist(start, end);

      final found = await _probeChunk(chunk, pin);

      if (found != null) return RecoveryLocation(base: found);
    }

    return const RecoveryLocation();
  }

  static bool _isLaptopBase(String base) {
    final uri = Uri.tryParse(base);

    return uri != null &&
        uri.scheme == 'https' &&
        uri.host.isNotEmpty &&
        uri.port == LaptopTrust.lanPort &&
        !uri.hasQuery &&
        !uri.hasFragment;
  }

  static Future<String?> _probeChunk(List<String> addresses, String pin) async {
    final client = IOClient(LaptopTrust.clientPinnedTo(pin));

    try {
      Future<String?> probeOne(String address) async {
        final base = 'https://$address:${LaptopTrust.lanPort}';

        return await _probeBase(client, base) ? base : null;
      }

      final futures = <Future<String?>>[];

      for (final address in addresses) {
        futures.add(probeOne(address));
      }

      final results = await Future.wait(futures);

      for (final result in results) {
        if (result != null) return result;
      }

      return null;
    } finally {
      client.close();
    }
  }

  static Future<bool> _probeBase(IOClient client, String base) async {
    if (!_isLaptopBase(base)) return false;

    try {
      final res = await client
          .get(Uri.parse('$base/api/v1/health'))
          .timeout(probeTimeout);

      if (res.statusCode != 200) return false;

      final body = jsonDecode(res.body);

      if (body is! Map || body['service'] != 'j-cloud-laptop') return false;

      final features = body['features'];

      return features is List && features.contains('lan_tls');
    } catch (_) {
      // Wrong certificate, no answer, or not a J-Cloud laptop.
      return false;
    }
  }
}
