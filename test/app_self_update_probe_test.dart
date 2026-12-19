import 'package:flutter_test/flutter_test.dart';
import 'package:my_cloud_app/services/app_update_service.dart';

// Phase 1 channel gate: the compiled flavor is the authority on whether a
// build may self-update, so a wrong --dart-define cannot offer a download
// the flavor then refuses to install.

void main() {
  group('resolveSelfUpdateSupport', () {
    test('the flavor answer replaces the compile-time default', () async {
      final service = AppUpdateService();
      addTearDown(service.dispose);
      expect(service.updatesSupported, isTrue);

      await service.resolveSelfUpdateSupport(probe: () async => false);

      expect(service.updatesSupported, isFalse);
    });

    test('an injected value is never overridden by the platform', () async {
      final service = AppUpdateService(updatesSupported: true);
      addTearDown(service.dispose);

      await service.resolveSelfUpdateSupport(probe: () async => false);

      expect(service.updatesSupported, isTrue);
    });

    test('a platform that cannot answer keeps the compile-time default',
        () async {
      final service = AppUpdateService();
      addTearDown(service.dispose);

      await service.resolveSelfUpdateSupport(probe: () async => null);

      expect(service.updatesSupported, isTrue);
    });

    test('the probe runs once and notifies only on change', () async {
      final service = AppUpdateService();
      addTearDown(service.dispose);
      var notifications = 0;
      service.addListener(() => notifications++);
      var probes = 0;

      Future<bool?> probe() async {
        probes++;
        return false;
      }

      await service.resolveSelfUpdateSupport(probe: probe);
      expect(probes, 1);
      expect(notifications, 1);

      // A reaffirmed answer is not a change and must not repaint the card.
      await service.resolveSelfUpdateSupport(probe: probe);
      expect(probes, 1);
      expect(notifications, 1);

      // The cached flavor answer also guards check(): a play build must
      // never fetch the manifest it will not act on.
      await service.check();
      expect(service.phase, AppUpdatePhase.idle);
    });
  });
}