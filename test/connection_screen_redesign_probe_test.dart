// connection_screen_redesign_probe_test.dart
//
// Headless probes for the redesigned connection status page
// (lib/screens/connection_screen.dart).
//
// What this covers:
//   * all five states (checking, connected, connectionFailed,
//     pairingInvalidated, verificationFailed) pump at 360x800, 800x360 and
//     1280x900, plus 360x800 at 1.3x text scale, with no overflow and no
//     exception;
//   * the panel is capped at 430 on a wide surface;
//   * the screen still owns exactly one SingleChildScrollView (the scroll
//     contract landscape navigation depends on);
//   * the verificationFailed state never offers the pairing / offline
//     copy and never claims the saved pairing is gone;
//   * the footnote is confined to connectionFailed;
//   * connected actually completes its route replacement onto RootShell at
//     360x800 and the shell renders Home with no exception (end to end).
//
// No state is forced through a test-only seam: each pump drives the REAL
// decision chain in _connectAutomatically with a scripted http.Client, the
// same way test/connection_screen_state_test.dart does. That is the point -
// the redesign changed presentation only, so the test has to prove the
// production path still lands on the same five states.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/screens/connection_screen.dart';
import 'package:my_cloud_app/screens/home_tab.dart';
import 'package:my_cloud_app/screens/root_shell.dart';
import 'package:my_cloud_app/services/api_service.dart';
import 'package:my_cloud_app/services/connectivity_service.dart';
import 'package:my_cloud_app/services/laptop_trust.dart';
import 'package:my_cloud_app/theme/app_tokens.dart';

import 'support/fake_secure_storage.dart';
import 'support/production_fonts.dart';

const String _laptopBase = 'https://192.168.1.50:8443';
const String _onlineBase = 'http://online.test';

const String _statusPath = '/api/v1/subscriptions/status';
const String _healthPath = '/api/v1/health';
const String _systemInfoPath = '/api/v1/system/info';

/// 64 hex characters - the shape LaptopTrust stores.
final String _pin = List<String>.filled(32, 'ab').join();

const Map<String, String> _jsonHeaders = <String, String>{
  'content-type': 'application/json',
};

const Map<String, dynamic> _laptopHealth = <String, dynamic>{
  'service': 'j-cloud-laptop',
};

const Map<String, dynamic> _activeSubscription = <String, dynamic>{
  'plan': 'Premium',
  'status': 'active',
};

const String _footnote =
    'Your account and settings stay available while your laptop is away.';

/// Stable key on the animated logo transform inside `_ConnectionMark`.
const Key _markLogoKey = Key('connection-mark-logo');

/// The current scale applied to the app logo (1.0 when static).
double _logoScale(WidgetTester tester) {
  final transform = tester.widget<Transform>(find.byKey(_markLogoKey));
  return transform.transform.getMaxScaleOnAxis();
}

/// Decodes the logo asset before a golden capture.
///
/// Image decoding is real async work: under fake time it never completes,
/// so a golden would otherwise capture the ring with an empty centre.
Future<void> _precacheLogo(WidgetTester tester) async {
  await tester.runAsync(() async {
    await precacheImage(
      const AssetImage('assets/brand/jc_logo.png'),
      tester.element(find.byType(ConnectionScreen)),
    );
  });
  await tester.pump();
}

/// The five states under test, in the order the decision chain reaches them.
enum _Kind {
  checking,
  connected,
  connectionFailed,
  pairingInvalidated,
  verificationFailed,
}

/// A scripted response that only arrives after [after] of fake time. Used to
/// hold the screen on its first frame (`checking`) without leaving a
/// never-completed request behind.
class _DelayedResponse {
  const _DelayedResponse(this.after, this.response);

  final Duration after;
  final http.Response response;
}

/// Scripted http.Client. Responses are queued per path and reused once the
/// queue for that path runs out, so repeated probes are stable. A path that
/// was never scripted answers 404, so nothing can hang by accident.
class _ScriptedClient extends http.BaseClient {
  final List<http.Request> requests = <http.Request>[];

  final Map<String, List<Object>> _queues = <String, List<Object>>{};

  final Map<String, Object> _last = <String, Object>{};

  void ok(String path, [Map<String, dynamic>? body]) {
    _enqueue(
      path,
      http.Response(
        jsonEncode(body ?? <String, dynamic>{}),
        200,
        headers: _jsonHeaders,
      ),
    );
  }

  void delay(
    String path,
    Duration after, [
    Map<String, dynamic>? body,
  ]) {
    _enqueue(
      path,
      _DelayedResponse(
        after,
        http.Response(
          jsonEncode(body ?? <String, dynamic>{}),
          200,
          headers: _jsonHeaders,
        ),
      ),
    );
  }

  void fail(String path, Object error) => _enqueue(path, error);

  void _enqueue(String path, Object step) {
    (_queues[path] ??= <Object>[]).add(step);
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request as http.Request);

    final queue = _queues[request.url.path];

    Object? step;

    if (queue != null && queue.isNotEmpty) {
      step = queue.removeAt(0);
      _last[request.url.path] = step;
    } else {
      step = _last[request.url.path];
    }

    if (step is _DelayedResponse) {
      await Future<void>.delayed(step.after);
      step = step.response;
    }

    if (step is Exception) throw step;

    final response = (step as http.Response?) ??
        http.Response('{}', 404, headers: _jsonHeaders);

    return http.StreamedResponse(
      Stream<List<int>>.fromIterable(<List<int>>[response.bodyBytes]),
      response.statusCode,
      headers: response.headers,
      request: request,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _ScriptedClient client;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'saved_local_address': _laptopBase,
      'online_backend_address': _onlineBase,
    });

    setUpSecureStorageMock();

    client = _ScriptedClient();

    // A paired laptop: the pin gates LAN discovery and keeps the saved
    // https address through init().
    await LaptopTrust.savePin(_pin);

    // No usable local interface, so a failed health probe ends the address
    // resolution instead of starting a LAN sweep.
    ConnectivityService.instance.localInterfacesForTesting =
        () async => <LocalNetworkInterface>[];

    ApiService.resetRenewalStateForTesting();
    ApiService.setAuthStateForTesting();
    ApiService.setSecureStorageForTesting(
      read: (String key) async => null,
      write: (String key, String value) async {},
      delete: (String key) async {},
    );
  });

  tearDown(() {
    ConnectivityService.instance.localInterfacesForTesting = null;
    ApiService.setAuthStateForTesting();
    ApiService.resetRenewalStateForTesting();
  });

  /// Scripts the responses that make the production decision chain land in
  /// [kind], runs ApiService.init() with that client, and then seeds the
  /// signed-in state.
  ///
  /// The seeding has to come AFTER init(): init() restores tokens from the
  /// (empty) secure storage and would overwrite anything seeded earlier -
  /// the same ordering test/continue_offline_test.dart documents.
  Future<void> arrange(_Kind kind) async {
    // Fresh process state. Without this, a subscription fetched by an
    // earlier probe stays cached for ApiService.subscriptionStatusTtl
    // (90 s), so the checking state resolves without the scripted delay
    // and never renders its intended frame.
    ApiService.simulateColdStartForTesting();

    // Fresh in-memory auth state, so a second pump inside the same test
    // cannot inherit the previous state's tokens.
    ApiService.setAuthStateForTesting();

    switch (kind) {
      case _Kind.checking:
        // Signed in, but the account answer is held back for 1 s of fake
        // time, so the screen stays on the frame `checking` renders.
        // The queued health failure gives the "loop stops when checking
        // resolves" test a deterministic landing on connectionFailed
        // once that answer arrives.
        client
          ..delay(
            _statusPath,
            const Duration(seconds: 1),
            _activeSubscription,
          )
          ..fail(
            _healthPath,
            const SocketException('simulated laptop offline'),
          );
        break;

      case _Kind.connected:
        client
          ..ok(_statusPath, _activeSubscription)
          ..ok(_healthPath, _laptopHealth)
          ..ok(_systemInfoPath, _laptopHealth);
        break;

      case _Kind.connectionFailed:
        client
          ..ok(_statusPath, _activeSubscription)
          ..fail(
            _healthPath,
            const SocketException('simulated laptop offline'),
          );
        break;

      case _Kind.pairingInvalidated:
        client
          ..ok(_statusPath, _activeSubscription)
          ..ok(_healthPath, _laptopHealth);
        break;

      case _Kind.verificationFailed:
        client
          ..ok(_statusPath, _activeSubscription)
          ..ok(_healthPath, _laptopHealth)
          ..fail(_systemInfoPath, TimeoutException('simulated timeout'));
        break;
    }

    ApiService.setHttpClientForTesting(client);
    await ApiService.init();

    // Signed in everywhere; only `pairingInvalidated` has no local token.
    ApiService.setAuthStateForTesting(
      onlineToken: 'online-access-token',
      localToken: kind == _Kind.pairingInvalidated ? null : 'local-token-1',
    );
  }

  /// Pumps ConnectionScreen at [size] and [textScale] and lets the decision
  /// chain run. Explicit pumps only: while checking, the logo runs the
  /// breathing loop from AppMotion (an endless animation), so pumpAndSettle
  /// would never return before the state resolves. The manual pump cadence
  /// below must not change; it is what keeps every probe on its intended
  /// frame.
  Future<void> pumpScreen(
    WidgetTester tester,
    _Kind kind,
    Size size, {
    double textScale = 1.0,
    bool reduceMotion = false,
    int frames = 16,
    Duration step = const Duration(milliseconds: 50),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await arrange(kind);

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(textScale),
              disableAnimations: reduceMotion,
            ),
            child: const ConnectionScreen(),
          ),
        ),
      ),
    );

    // The account check, the health probe and the local-session check all
    // complete in microtasks plus a few short pumps; this matches the
    // cadence the existing connection tests rely on.
    for (int i = 0; i < frames; i++) {
      await tester.pump(step);
    }
  }

  /// Ends the run cleanly.
  ///
  /// `checking` is held by a delayed account answer; the extra fake time
  /// lets that answer arrive, which also cancels the request's 10 s timeout
  /// timer, so the test does not end with a pending timer. Dropping the tree
  /// afterwards disposes the breathing loop's timer and controller.
  Future<void> disposeTree(WidgetTester tester, _Kind kind) async {
    if (kind == _Kind.checking) {
      for (int i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 400));
      }
    }

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  }

  /// The one scroll view the screen owns. `connected` hands off to
  /// RootShell immediately, so this is scoped to the ConnectionScreen
  /// subtree rather than the whole tree.
  Finder screenScrollView() => find.descendant(
        of: find.byType(ConnectionScreen),
        matching: find.byType(SingleChildScrollView),
      );

  void expectPanelPresent() {
    expect(
      find.byKey(const Key('connection-panel')),
      findsOneWidget,
      reason: 'the redesigned page must keep its capped panel',
    );
  }

  const List<Size> viewports = <Size>[
    Size(360, 800),
    Size(800, 360),
    Size(1280, 900),
  ];

  /// Pumps one state and asserts the frame it renders.
  ///
  /// `connected` is the only state that hands itself off: as soon as it
  /// decides, it replaces the route with RootShell. Its frame is therefore
  /// probed with the short cadence the existing connection tests use, while
  /// ConnectionScreen is still the visible route.
  ///
  /// RootShell is not part of this per-state frame probe. The connected
  /// state's handoff onto it is asserted end to end by the dedicated
  /// handoff test below, which pumps the same 360x800 phone surface with
  /// real Roboto metrics loaded (see support/production_fonts.dart).
  /// Without those metrics the square test font inflates labels and makes
  /// RootShell overflow for reasons a device never sees.
  Future<void> probeFrame(
    WidgetTester tester,
    _Kind kind,
    Size size, {
    double textScale = 1.0,
    required String context,
  }) async {
    final bool handoff = kind == _Kind.connected;

    await pumpScreen(
      tester,
      kind,
      size,
      textScale: textScale,
      frames: handoff ? 6 : 16,
      step: Duration(milliseconds: handoff ? 10 : 50),
    );

    expect(tester.takeException(), isNull, reason: '$context overflowed');

    expectPanelPresent();
    expect(
      screenScrollView(),
      findsOneWidget,
      reason: 'the scroll contract needs exactly one scroll view',
    ); // Fixed geometry at every viewport and text scale, including 1.3x:
    // the mark keeps its 116 dp height and the logo its 64 dp box. The
    // mark fills the panel's content width (the screen Column stretches
    // it), and it stays horizontally centred in the viewport. Only paint
    // (the breathing transform) varies.
    //
    // `connected` is excluded: its route replacement is already running
    // at the probed frame, so the outgoing screen is mid-transition and
    // its geometry is expected to move.
    if (!handoff) {
      final panelRect =
          tester.getRect(find.byKey(const Key('connection-panel')));
      final markRect = tester.getRect(find.byKey(const Key('connection-mark')));
      expect(markRect.height, 116, reason: '$context mark height');
      expect(
        markRect.width,
        panelRect.width - AppSpacing.xxl * 2,
        reason: '$context mark fills the panel content width',
      );
      expect(
        markRect.center.dx,
        size.width / 2,
        reason: '$context mark centre',
      );
      expect(
        tester.getRect(find.byKey(_markLogoKey)).size,
        const Size(64, 64),
        reason: '$context logo layout box',
      );
    }

    await disposeTree(tester, kind);
  }

  for (final kind in _Kind.values) {
    for (final size in viewports) {
      testWidgets(
        '${kind.name} lays out at ${size.width.toInt()}x'
        '${size.height.toInt()}',
        (WidgetTester tester) => probeFrame(
          tester,
          kind,
          size,
          context: '${kind.name} at $size',
        ),
      );
    }

    testWidgets(
      '${kind.name} lays out at 360x800 with 1.3x text',
      (WidgetTester tester) => probeFrame(
        tester,
        kind,
        const Size(360, 800),
        textScale: 1.3,
        context: '${kind.name} at 1.3x text scale',
      ),
    );
  }

  testWidgets('the panel is capped at 430 on a wide surface',
      (WidgetTester tester) async {
    await pumpScreen(tester, _Kind.connectionFailed, const Size(1280, 900));

    final Size panel =
        tester.getSize(find.byKey(const Key('connection-panel')));

    expect(
      panel.width,
      lessThanOrEqualTo(430),
      reason: 'a wide screen must not stretch the status page',
    );

    await disposeTree(tester, _Kind.connectionFailed);
  });

  testWidgets('the screen keeps exactly one SingleChildScrollView',
      (WidgetTester tester) async {
    await pumpScreen(tester, _Kind.connectionFailed, const Size(800, 360));

    expect(find.byType(SingleChildScrollView), findsOneWidget);

    await disposeTree(tester, _Kind.connectionFailed);
  });

  testWidgets('the connected state hands off to RootShell at 360x800',
      (WidgetTester tester) async {
    // The chain reaches `connected` and immediately replaces the route, so
    // the first frame to inspect is the transition itself: ConnectionScreen
    // is still mounted and still must not throw.
    await pumpScreen(
      tester,
      _Kind.connected,
      const Size(360, 800),
      frames: 6,
      step: const Duration(milliseconds: 10),
    );

    expect(
      find.descendant(
        of: find.byType(ConnectionScreen),
        matching: find.text('Connected'),
      ),
      findsOneWidget,
      reason: 'the connected state renders its own headline before handing off',
    );
    expect(screenScrollView(), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Let the replacement finish and settle on RootShell. This is the part
    // that used to be skipped: at 360 wide the square test font made
    // RootShell overflow, so the assertion stopped at the transition frame.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.byType(ConnectionScreen), findsNothing);
    expect(
      find.byType(RootShell),
      findsOneWidget,
      reason: 'a successful connection must land on the app shell',
    );
    expect(
      find.byType(HomeTab),
      findsOneWidget,
      reason: 'the shell must open on Home',
    );
    expect(tester.takeException(), isNull);

    await disposeTree(tester, _Kind.connected);
  });

  testWidgets('the checking state breathes the logo instead of a spinner',
      (WidgetTester tester) async {
    // pumpScreen spends 800 ms of fake time, i.e. ~550 ms after the
    // 250 ms start delay: well into the first inhale.
    await pumpScreen(tester, _Kind.checking, const Size(360, 800));

    expect(
      _logoScale(tester),
      greaterThan(1.0),
      reason: 'the logo must be mid-breath while the check is running',
    );
    expect(
      find.byType(CircularProgressIndicator),
      findsNothing,
      reason: 'the breathing mark replaces the stock spinner here',
    );

    await disposeTree(tester, _Kind.checking);
  });

  testWidgets('reduced motion keeps the checking mark static',
      (WidgetTester tester) async {
    await pumpScreen(
      tester,
      _Kind.checking,
      const Size(360, 800),
      reduceMotion: true,
    );

    expect(
      _logoScale(tester),
      1.0,
      reason: 'with animations disabled the loop must never start',
    );

    await disposeTree(tester, _Kind.checking);
  });

  testWidgets('the breathing loop stops when checking resolves',
      (WidgetTester tester) async {
    await pumpScreen(tester, _Kind.checking, const Size(360, 800));

    expect(
      _logoScale(tester),
      greaterThan(1.0),
      reason: 'the loop must be running before the state resolves',
    );

    // Let the held-back account answer arrive; the scripted health
    // failure then resolves the screen to connectionFailed. If the
    // controller were still repeating, pumpAndSettle would never return.
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();

    expect(find.text('Your laptop server is offline'), findsOneWidget);
    expect(
      _logoScale(tester),
      1.0,
      reason: 'busy flipping false must stop and rewind the loop',
    );
    expect(tester.takeException(), isNull);

    await disposeTree(tester, _Kind.checking);
  });

  testWidgets('the breath moves no layout at 1.3x text scale',
      (WidgetTester tester) async {
    await pumpScreen(
      tester,
      _Kind.checking,
      const Size(360, 800),
      textScale: 1.3,
    );

    expect(_logoScale(tester), greaterThan(1.0));

    final markRect = tester.getRect(find.byKey(const Key('connection-mark')));
    final logoRect = tester.getRect(find.byKey(_markLogoKey));
    final panelRect = tester.getRect(find.byKey(const Key('connection-panel')));

    // A later frame of the same breath must not move or resize anything:
    // the loop animates only the logo's transform. Stay under the 1 s
    // delayed account answer so the state is still `checking`.
    await tester.pump(const Duration(milliseconds: 100));

    expect(tester.getRect(find.byKey(const Key('connection-mark'))), markRect);
    expect(tester.getRect(find.byKey(_markLogoKey)), logoRect);
    expect(
      tester.getRect(find.byKey(const Key('connection-panel'))),
      panelRect,
    );
    expect(tester.takeException(), isNull);

    await disposeTree(tester, _Kind.checking);
  });

  // Pins the mid-breath frame. The capture region is the mark's
  // RepaintBoundary (116 dp tall, panel content wide), so the image
  // contains no text or icon glyphs. Regenerate with
  // `flutter test --update-goldens` only after an intentional visual
  // change; the baseline is platform/engine specific.
  testWidgets('golden: the breathing mark at mid-breath, 360x800',
      (WidgetTester tester) async {
    await pumpScreen(tester, _Kind.checking, const Size(360, 800));

    expect(
      _logoScale(tester),
      greaterThan(1.0),
      reason: 'the golden must capture a mid-breath frame',
    );

    await _precacheLogo(tester);

    await expectLater(
      find.byKey(const Key('connection-mark')),
      matchesGoldenFile('goldens/connection_mark_breathing_360x800.png'),
    );

    await disposeTree(tester, _Kind.checking);
  });

  // Real text metrics for every probe: the layout assertions below measure
  // text, and the square test font measures it wrong.
  setUpAll(loadProductionFonts);

  testWidgets('connectionFailed offers each action exactly once',
      (WidgetTester tester) async {
    await pumpScreen(tester, _Kind.connectionFailed, const Size(360, 800));

    expect(find.text('Your laptop server is offline'), findsOneWidget);
    expect(find.text('Try Again'), findsOneWidget);
    expect(find.text('Continue Offline'), findsOneWidget);
    expect(find.text('Pair anyway'), findsOneWidget);

    await disposeTree(tester, _Kind.connectionFailed);
  });

  testWidgets('verificationFailed never claims the pairing is gone',
      (WidgetTester tester) async {
    await pumpScreen(tester, _Kind.verificationFailed, const Size(360, 800));

    expect(
      find.text('Could not verify your laptop'),
      findsOneWidget,
      reason: 'a temporary failure to verify keeps its own state',
    );
    expect(
      find.text('Pair your laptop'),
      findsNothing,
      reason: 'a timeout must never be shown as an unpaired phone',
    );
    expect(find.text('Pair now'), findsNothing);
    expect(
      find.text('Continue Offline'),
      findsNothing,
      reason: 'the laptop is reachable, so it is not an offline case',
    );
    expect(
      find.text('Offline'),
      findsNothing,
      reason: 'the device card must not claim the laptop is offline',
    );
    expect(
      find.text('Not paired'),
      findsNothing,
      reason: 'the device card must not claim the saved pairing is gone',
    );
    expect(
      find.text('Unverified'),
      findsOneWidget,
      reason: '"circled but unconfirmed" is the only honest status word',
    );

    await disposeTree(tester, _Kind.verificationFailed);
  });

  testWidgets('pairingInvalidated does not repeat its headline in the body',
      (WidgetTester tester) async {
    await pumpScreen(
      tester,
      _Kind.pairingInvalidated,
      const Size(360, 800),
    );

    expect(find.text('Pair your laptop'), findsOneWidget);
    expect(find.text('Pair now'), findsOneWidget);
    expect(find.text('Continue without pairing'), findsOneWidget);
    expect(find.text('This phone is not paired with a laptop yet.'),
        findsOneWidget);

    await disposeTree(tester, _Kind.pairingInvalidated);
  });

  testWidgets('the footnote appears only when the laptop is unreachable',
      (WidgetTester tester) async {
    await pumpScreen(tester, _Kind.connectionFailed, const Size(360, 800));

    expect(
      find.text(_footnote),
      findsOneWidget,
      reason: 'the reassurance belongs to the offline state',
    );

    await disposeTree(tester, _Kind.connectionFailed);

    // The pairing states must not carry the offline reassurance.
    for (final kind in <_Kind>[
      _Kind.pairingInvalidated,
      _Kind.verificationFailed,
    ]) {
      await pumpScreen(tester, kind, const Size(360, 800));

      expect(
        find.text(_footnote),
        findsNothing,
        reason: '${kind.name} must not show the offline footnote',
      );

      await disposeTree(tester, kind);
    }
  });
}
