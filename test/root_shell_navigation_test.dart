// root_shell_navigation_test.dart
//
// Root shell navigation contract: horizontal swiping, lazy tab
// construction, boundary behaviour, retained tab state and the
// page/navigation-bar sync that keeps the two navigation paths
// identical.
//
// The bar is now the floating capsule nav (icon-only buttons, no
// visible labels), so the navigation state is asserted through the
// capsule's stable keys and its semantics (tooltip label + selected
// state) instead of BottomNavigationBar and visible text.

import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/screens/allowed_folder_browser.dart';
import 'package:my_cloud_app/screens/home_tab.dart';
import 'package:my_cloud_app/screens/root_shell.dart';
import 'package:my_cloud_app/screens/settings_tab.dart';
import 'package:my_cloud_app/screens/transfers_screen.dart';
import 'support/fake_secure_storage.dart';
import 'support/production_fonts.dart';

Future<void> _pumpShell(WidgetTester tester) async {
  // No local `ensureSemantics()` handle: `testWidgets` already enables
  // semantics for the duration of the test body (semanticsEnabled defaults
  // to true) and disposes that handle before `_endOfTestVerifications`
  // runs. A second handle here would only be disposed in `addTearDown`,
  // which runs AFTER that invariant, so it leaked a live
  // `SemanticsHandle` at the end of every test.

  // A signed-out store, exactly like settings_tab_render_test.dart:
  // empty SharedPreferences plus a fake secure-storage platform. Without
  // it `OnlineService.getToken()` never answers - the platform channel
  // for flutter_secure_storage has no handler in a widget test - so
  // `_sendWithRefresh` never returns, SettingsTab._isLoading never
  // clears, and the stuck loading branch keeps a
  // `CircularProgressIndicator` mounted. That indicator repeats its
  // animation forever, so `pumpAndSettle` can never observe a quiet
  // tree and every swipe onto Settings timed out.
  SharedPreferences.setMockInitialValues(<String, Object>{});

  await tester.pumpWidget(const MaterialApp(home: RootShell()));
  await tester.pumpAndSettle();
}

int _pageIndex(WidgetTester tester) {
  final pageView = tester.widget<PageView>(find.byType(PageView));
  final page = pageView.controller?.page;
  if (page == null) return -1;
  return page.round();
}

/// The capsule bars expose each destination's order through its key.
const List<String> _kDestinations = <String>[
  'Home',
  'Files',
  'Transfers',
  'Settings',
];

Key _navKey(String label) => ValueKey('root_nav_$label');

/// Finder for the [Semantics] node that [RootShell] attaches to a
/// capsule destination.
///
/// The capsule item is a [StatelessWidget] whose outermost descendant
/// render object is [Tooltip]'s. `WidgetTester.getSemantics` only
/// walks *up* the render tree from that first object, so a bare
/// `find.byKey` lands on an ancestor node with an empty label and no
/// selection flag. Descending from the key to the item's own
/// [Semantics] annotation is what exposes `label`, `selected` and
/// `tooltip` together.
Finder _navSemantics(String label) => find.descendant(
      of: find.byKey(_navKey(label)),
      matching: find.byWidgetPredicate(
        (widget) => widget is Semantics && widget.properties.label == label,
      ),
    );

int _barIndex(WidgetTester tester) {
  final selected = <String>[];
  for (final label in _kDestinations) {
    final node = tester.getSemantics(_navSemantics(label));
    if (node.getSemanticsData().flagsCollection.isSelected == Tristate.isTrue) {
      selected.add(label);
    }
  }
  expect(
    selected,
    hasLength(1),
    reason: 'exactly one navigation destination must be selected',
  );
  return _kDestinations.indexOf(selected.single);
}

Future<void> _tapDestination(WidgetTester tester, String label) async {
  await tester.tap(find.byKey(_navKey(label)));
  await tester.pumpAndSettle();
}

Future<void> _swipe(WidgetTester tester, double dx) async {
  await tester.fling(find.byType(PageView), Offset(dx, 0), 1200);
  await tester.pumpAndSettle();
}

void main() {
  // Registers the in-memory flutter_secure_storage fake once, before
  // any test builds a tab that reads a token.
  setUpSecureStorageMock();

  // Real text metrics: without them the square test font inflates every
  // label and the 360-wide layout probe overflows for reasons the device
  // never sees.
  setUpAll(loadProductionFonts);

  testWidgets('lays out at 360x800 without overflow',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await _pumpShell(tester);

    expect(tester.takeException(), isNull);
  });

  testWidgets('starts on Home and builds only the opened tab',
      (WidgetTester tester) async {
    await _pumpShell(tester);

    expect(find.byType(HomeTab), findsOneWidget);
    expect(find.byType(AllowedFolderBrowser), findsNothing);
    expect(_barIndex(tester), 0);
    expect(_pageIndex(tester), 0);
  });

  testWidgets('swiping left moves to the next tab and syncs the bar',
      (WidgetTester tester) async {
    await _pumpShell(tester);

    await _swipe(tester, -400);

    expect(_pageIndex(tester), 1);
    expect(_barIndex(tester), 1);
    expect(find.byType(AllowedFolderBrowser), findsOneWidget);
  });

  testWidgets('swiping right moves to the previous tab and syncs the bar',
      (WidgetTester tester) async {
    await _pumpShell(tester);

    await _swipe(tester, -400);
    await _swipe(tester, 400);

    expect(_pageIndex(tester), 0);
    expect(_barIndex(tester), 0);
  });

  testWidgets('tapping a navigation icon moves the page',
      (WidgetTester tester) async {
    await _pumpShell(tester);

    await _tapDestination(tester, 'Files');

    expect(_pageIndex(tester), 1);
    expect(_barIndex(tester), 1);

    await _tapDestination(tester, 'Home');

    expect(_pageIndex(tester), 0);
    expect(_barIndex(tester), 0);
  });

  testWidgets('cannot swipe past the first tab', (WidgetTester tester) async {
    await _pumpShell(tester);

    await _swipe(tester, 400);

    expect(_pageIndex(tester), 0);
    expect(_barIndex(tester), 0);
  });

  testWidgets('cannot swipe past the last tab', (WidgetTester tester) async {
    await _pumpShell(tester);

    await _tapDestination(tester, 'Settings');

    expect(_pageIndex(tester), 3);
    expect(_barIndex(tester), 3);

    await _swipe(tester, -400);

    expect(_pageIndex(tester), 3);
    expect(_barIndex(tester), 3);
  });

  testWidgets('a tab keeps its state when swiped away and back',
      (WidgetTester tester) async {
    await _pumpShell(tester);

    await _swipe(tester, -400);
    final firstState =
        tester.state<AllowedFolderBrowserState>(find.byType(AllowedFolderBrowser));

    await _swipe(tester, 400);
    await _swipe(tester, -400);

    final secondState =
        tester.state<AllowedFolderBrowserState>(find.byType(AllowedFolderBrowser));

    expect(identical(firstState, secondState), isTrue);
  });

  testWidgets('vertical drags do not change the selected tab',
      (WidgetTester tester) async {
    await _pumpShell(tester);

    await tester.drag(find.byType(PageView), const Offset(0, -300));
    await tester.pumpAndSettle();

    expect(_pageIndex(tester), 0);
    expect(_barIndex(tester), 0);
  });

  testWidgets('the capsule exposes four labelled icon-only destinations',
      (WidgetTester tester) async {
    await _pumpShell(tester);

    // Labels must not be drawn.
    expect(find.text('Home'), findsNothing);
    expect(find.text('Files'), findsNothing);
    expect(find.text('Transfers'), findsNothing);
    expect(find.text('Settings'), findsNothing);

    // ... but each destination is reachable by name, and each one is
    // exactly one selected item.
    for (final label in _kDestinations) {
      expect(find.byKey(_navKey(label)), findsOneWidget);
      expect(find.bySemanticsLabel(label), findsWidgets,
          reason: '$label must carry a tooltip / semantics label');
    }

    expect(_barIndex(tester), 0, reason: 'Home starts selected');
  });

  testWidgets('a swipe moves the exposed selection with the page',
      (WidgetTester tester) async {
    await _pumpShell(tester);

    await _swipe(tester, -400);

    expect(_barIndex(tester), 1);
    expect(
      tester
          .getSemantics(_navSemantics('Files'))
          .getSemanticsData()
          .flagsCollection
          .isSelected,
      Tristate.isTrue,
    );
    expect(
      tester
          .getSemantics(_navSemantics('Home'))
          .getSemanticsData()
          .flagsCollection
          .isSelected,
      Tristate.isFalse,
    );

    await _swipe(tester, -400);
    expect(_barIndex(tester), 2);
    expect(find.byType(TransfersScreen), findsOneWidget,
        reason: 'Transfers builds when it becomes visible');

    await _swipe(tester, -400);
    expect(_barIndex(tester), 3);
    expect(find.byType(SettingsTab), findsOneWidget,
        reason: 'Settings builds when it becomes visible');
  });
}
