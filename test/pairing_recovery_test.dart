// test/pairing_recovery_test.dart
//
// Local tests for Recovery Step 5's phone-side arithmetic and draft.
//
// They prove prefix handling (/22, /24, /31, /32, shorter than /22),
// deduplication, the total probe bound, and the secure-storage draft
// lifecycle. They do NOT prove native enumeration, TLS pinning, a real
// LAN scan, or a real account. Those remain device/staging checks.

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:my_cloud_app/services/network_prefix_service.dart';
import 'package:my_cloud_app/services/pairing_recovery.dart';

import 'support/fake_secure_storage.dart';

LocalIpv4Interface _iface(String name, String address, int prefix) =>
    LocalIpv4Interface(name, address, prefix);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('real IPv4 prefix scan planning', () {
    test('/24 uses the real range and never the phone itself', () {
      final plan = NetworkPrefixService.planFor([
        _iface('wlan0', '192.168.1.50', 24),
      ]);

      expect(plan.targets.length, 253);
      expect(plan.targets, contains('192.168.1.1'));
      expect(plan.targets, contains('192.168.1.254'));
      expect(plan.targets, isNot(contains('192.168.1.50')));
      expect(plan.targets, isNot(contains('192.168.1.0')));
      expect(plan.targets, isNot(contains('192.168.1.255')));
      expect(plan.oversizedNetworks, 0);
    });

    test('/22 is scanned only within its real range', () {
      final plan = NetworkPrefixService.planFor([
        _iface('wlan0', '10.1.2.10', 22),
      ]);

      expect(plan.targets.length, 1021); // 1022 usable minus the phone
      expect(plan.targets, contains('10.1.0.1'));
      expect(plan.targets, contains('10.1.3.254'));
      expect(plan.targets, isNot(contains('10.1.2.10')));
      expect(plan.targets, isNot(contains('10.1.4.1')));
    });

    test('/31 probes only the other endpoint', () {
      final plan = NetworkPrefixService.planFor([
        _iface('wlan0', '10.0.0.2', 31),
      ]);

      expect(plan.targets, ['10.0.0.3']);
    });

    test('/32 performs no subnet scan', () {
      final plan = NetworkPrefixService.planFor([
        _iface('wlan0', '192.0.2.7', 32),
      ]);

      expect(plan.targets, isEmpty);
      expect(plan.singleHostNetworks, 1);
    });

    test('a prefix shorter than /22 is skipped, never replaced with /24', () {
      final plan = NetworkPrefixService.planFor([
        _iface('wlan0', '10.10.10.10', 16),
      ]);

      expect(plan.targets, isEmpty);
      expect(plan.oversizedNetworks, 1);
      expect(plan.tooLarge, isTrue);
    });

    test('overlapping interfaces are deduplicated and every phone address '
        'is excluded', () {
      final plan = NetworkPrefixService.planFor([
        _iface('wlan0', '192.168.1.50', 24),
        _iface('ap0', '192.168.1.60', 24),
      ]);

      // 254 usable hosts in the /24, minus both of the phone's own
      // interface addresses, with the overlap counted only once.
      expect(plan.targets.length, 252);
      expect(plan.targets.toSet().length, plan.targets.length);
      expect(plan.targets, isNot(contains('192.168.1.50')));
      expect(plan.targets, isNot(contains('192.168.1.60')));
    });

    test('the total bound is enforced across interfaces', () {
      final plan = NetworkPrefixService.planFor([
        _iface('wlan0', '10.1.2.10', 22),
        _iface('ap0', '10.2.2.10', 22),
        _iface('eth0', '10.3.2.10', 22),
      ]);

      expect(plan.targets.length, lessThanOrEqualTo(2048));
      expect(plan.targets.toSet().length, plan.targets.length);
    });

    test('cellular and VPN interfaces are not scanned', () {
      final plan = NetworkPrefixService.planFor([
        _iface('rmnet0', '10.20.30.40', 24),
        _iface('tun0', '10.8.0.2', 24),
        _iface('wlan0', '192.168.0.20', 24),
      ]);

      expect(plan.targets.every((t) => t.startsWith('192.168.0.')), isTrue);
      expect(plan.targets, isNot(contains('10.20.30.1')));
      expect(plan.targets, isNot(contains('10.8.0.1')));
    });

    test('IPv4 conversion is unsigned and round-trips', () {
      final value = NetworkPrefixService.ipv4ToInt('192.168.1.254');

      expect(value, 3232236030);
      expect(NetworkPrefixService.intToIpv4(value!), '192.168.1.254');
      expect(NetworkPrefixService.ipv4ToInt('999.1.1.1'), isNull);
    });
  });

  group('account-bound recovery draft', () {
    setUp(() {
      setUpSecureStorageMock();
    });

    test('one draft is reused and carries a 32-byte secret', () async {
      final first = await PairingRecovery.ensureDraft('account-1');
      final second = await PairingRecovery.ensureDraft('account-1');

      expect(first, isNotNull);
      expect(first!.secret.length, 64);
      expect(first.phoneId.length, 32);
      expect(second!.secret, first.secret);
      expect(second.phoneId, first.phoneId);
    });

    test('drafts are account-scoped', () async {
      final one = await PairingRecovery.ensureDraft('account-1');
      final two = await PairingRecovery.ensureDraft('account-2');

      expect(one!.secret, isNot(two!.secret));
    });

    test('the pending pin is separate and required for Resume', () async {
      await PairingRecovery.ensureDraft('account-1');

      expect((await PairingRecovery.readDraft('account-1'))!.canResume,
          isFalse);

      expect(
        await PairingRecovery.savePendingPin(
          'account-1',
          'a' * 64,
          'https://192.168.1.20:8443',
        ),
        isTrue,
      );

      final draft = await PairingRecovery.readDraft('account-1');

      expect(draft!.canResume, isTrue);
      expect(draft.pendingPin, 'a' * 64);
      expect(draft.pendingAddress, 'https://192.168.1.20:8443');
    });

    test('an invalid pin is refused', () async {
      await PairingRecovery.ensureDraft('account-1');

      expect(
        await PairingRecovery.savePendingPin(
          'account-1',
          'not-a-pin',
          'https://192.168.1.20:8443',
        ),
        isFalse,
      );
      expect((await PairingRecovery.readDraft('account-1'))!.pendingPin,
          isNull);
    });

    test('clear removes the secret and pending pin', () async {
      await PairingRecovery.ensureDraft('account-1');
      await PairingRecovery.savePendingPin(
        'account-1',
        'b' * 64,
        'https://192.168.1.20:8443',
      );

      await PairingRecovery.clear('account-1');

      expect(await PairingRecovery.readDraft('account-1'), isNull);
    });

    test('a draft older than one day is deleted, not reused', () async {
      await PairingRecovery.ensureDraft('account-1');

      await const FlutterSecureStorage().write(
        key: 'pairing_recovery_created_at_account-1',
        value: DateTime.now()
            .subtract(const Duration(hours: 25))
            .toIso8601String(),
      );

      expect(await PairingRecovery.readDraft('account-1'), isNull);
      expect(await PairingRecovery.readDraft('account-1'), isNull);
    });
  });
}
