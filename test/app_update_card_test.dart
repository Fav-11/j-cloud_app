import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_cloud_app/services/app_update_service.dart';
import 'package:my_cloud_app/widgets/app_update_card.dart';

AppUpdateInfo _info() => AppUpdateInfo(
      versionCode: 2,
      versionName: '1.0.1',
      apkUrl:
          'https://github.com/Fav-11/j-cloud-releases/releases/download/v1.0.1/jcloud-1.0.1.apk',
      sha256: List.filled(64, 'a').join(),
      sizeBytes: 4,
      releaseNotes: 'Bug fixes.',
      publishedAt: '2026-12-16T10:00:00+00:00',
    );

/// Widget-test double: no network, plugin channel or file I/O. The real
/// service logic (manifest parsing, SHA-256 verification, installer
/// outcomes) is covered by app_update_service_test.dart.
class _FakeAppUpdateService extends AppUpdateService {
  _FakeAppUpdateService({
    this.release,
    this.installOutcome = AppInstallOutcome.started,
    bool updatesAllowed = true,
  }) : super(updatesSupported: updatesAllowed);

  final AppUpdateInfo? release;
  AppInstallOutcome installOutcome;
  int checks = 0;
  int downloads = 0;
  int installs = 0;

  @override
  Future<void> check() async {
    checks++;
    if (!updatesSupported) return;
    installedVersion = const AppVersion('1.0.0', 1);
    if (release == null ||
        release!.versionCode <= installedVersion!.versionCode) {
      availableUpdate = null;
      phase = AppUpdatePhase.upToDate;
    } else {
      availableUpdate = release;
      phase = AppUpdatePhase.available;
    }
    errorMessage = null;
    notifyListeners();
  }

  @override
  Future<void> download() async {
    downloads++;
    phase = AppUpdatePhase.readyToInstall;
    needsInstallPermission = false;
    errorMessage = null;
    notifyListeners();
  }

  @override
  Future<void> install() async {
    installs++;
    errorMessage = null;
    needsInstallPermission = installOutcome == AppInstallOutcome.needsPermission;
    notifyListeners();
  }
}

Widget _wrap(AppUpdateCard card) => MaterialApp(
      home: Scaffold(body: SingleChildScrollView(child: card)),
    );

void main() {
  testWidgets('shows the approved copy and installs after verification',
      (tester) async {
    final service = _FakeAppUpdateService(
      release: _info(),
      installOutcome: AppInstallOutcome.needsPermission,
    );
    await tester.pumpWidget(_wrap(AppUpdateCard(service: service)));
    await tester.pumpAndSettle();

    expect(find.text('Update available'), findsOneWidget);
    expect(find.text('Version 1.0.1'), findsOneWidget);
    expect(find.text('A new version of J-Cloud is available.'), findsOneWidget);
    expect(find.text('Update'), findsOneWidget);

    await tester.tap(find.text('Update'));
    await tester.pumpAndSettle();
    expect(service.downloads, 1);
    expect(find.text('Update downloaded and verified.'), findsOneWidget);
    expect(find.text('Install update'), findsOneWidget);

    await tester.tap(find.text('Install update'));
    await tester.pumpAndSettle();
    expect(service.installs, 1);
    expect(
      find.text(
        'Allow "Install unknown apps" for J-Cloud in Android settings, '
        'then tap Install update again.',
      ),
      findsOneWidget,
    );

    service.installOutcome = AppInstallOutcome.started;
    await tester.tap(find.text('Install update'));
    await tester.pumpAndSettle();
    expect(service.installs, 2);
    expect(find.textContaining('Allow "Install unknown apps"'), findsNothing);
  });

  testWidgets('up-to-date state offers a manual check', (tester) async {
    final service = _FakeAppUpdateService(release: null);
    await tester.pumpWidget(_wrap(AppUpdateCard(service: service)));
    await tester.pumpAndSettle();

    expect(find.text("You're on the latest version."), findsOneWidget);
    expect(find.text('Check for updates'), findsOneWidget);
    final before = service.checks;
    await tester.tap(find.text('Check for updates'));
    await tester.pumpAndSettle();
    expect(service.checks, before + 1);
  });

  testWidgets('opening the Settings tab again re-checks automatically',
      (tester) async {
    final tabs = ValueNotifier<int>(1);
    addTearDown(tabs.dispose);
    final service = _FakeAppUpdateService(release: _info());
    await tester.pumpWidget(
      _wrap(AppUpdateCard(service: service, activeTab: tabs)),
    );
    await tester.pumpAndSettle();
    expect(service.checks, 1);

    tabs.value = 2;
    await tester.pumpAndSettle();
    expect(service.checks, 1);

    tabs.value = 3;
    await tester.pumpAndSettle();
    expect(service.checks, 2);
  });

  testWidgets('non-supported build does not offer an APK download',
      (tester) async {
    final service = _FakeAppUpdateService(updatesAllowed: false);
    await tester.pumpWidget(_wrap(AppUpdateCard(service: service)));
    await tester.pumpAndSettle();

    expect(
      find.text('Updates for this build are managed by Google Play.'),
      findsOneWidget,
    );
    expect(find.text('Update'), findsNothing);
  });

  // Real service, real bootstrap: the flavor's answer decides what the
  // card offers, so a play build is caught before the bytes are fetched.
  testWidgets(
      'a build whose flavor says false shows the Play-managed copy '
      'and never fetches the release', (tester) async {
    var fetches = 0;
    final service = AppUpdateService(
      readInstalledVersion: () async => const AppVersion('1.0.0', 1),
      fetchRelease: () async {
        fetches++;
        return _info();
      },
      // Stands in for the play flavor's InstallBridge.supportsSelfUpdate.
      supportsSelfUpdate: () async => false,
    );
    addTearDown(service.dispose);

    await tester.pumpWidget(_wrap(AppUpdateCard(service: service)));
    await tester.pumpAndSettle();

    expect(service.updatesSupported, isFalse);
    expect(
      find.text('Updates for this build are managed by Google Play.'),
      findsOneWidget,
    );
    expect(find.text('Update'), findsNothing);
    expect(find.text('A new version of J-Cloud is available.'), findsNothing);
    expect(find.textContaining('Version 1.0'), findsNothing);

    // The gate held before the manifest was ever requested.
    expect(fetches, 0);
    expect(service.phase, AppUpdatePhase.idle);
  });

  testWidgets('a build whose flavor says true still offers the update',
      (tester) async {
    var fetches = 0;
    final service = AppUpdateService(
      readInstalledVersion: () async => const AppVersion('1.0.0', 1),
      fetchRelease: () async {
        fetches++;
        return _info();
      },
      supportsSelfUpdate: () async => true,
    );
    addTearDown(service.dispose);

    await tester.pumpWidget(_wrap(AppUpdateCard(service: service)));
    await tester.pumpAndSettle();

    expect(service.updatesSupported, isTrue);
    expect(fetches, 1);
    expect(
      find.text('Updates for this build are managed by Google Play.'),
      findsNothing,
    );
    expect(find.text('Update available'), findsOneWidget);
    expect(find.text('Update'), findsOneWidget);
  });
}
