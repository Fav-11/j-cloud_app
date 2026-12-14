// root_shell_navigation_test.dart
//
// Root shell navigation contract: horizontal swiping, lazy tab
// construction, boundary behaviour, retained tab state and the
// page/navigation-bar sync that keeps the two navigation paths
// identical.
//
// The bar is now the floating capsule nav (a line icon above a visible
// label per destination), so the navigation state is asserted through
// the capsule's stable keys, its rendered labels and its semantics
// (label + selected state) instead of BottomNavigationBar.

import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/screens/allowed_folder_browser.dart';
import 'package:my_cloud_app/screens/home_tab.dart';
import 'package:my_cloud_app/screens/root_shell.dart';
import 'package:my_cloud_app/screens/settings_tab.dart';
import 'package:my_cloud_app/screens/transfers_screen.dart';
import 'package:my_cloud_app/theme/app_colors.dart';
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
/// Each item wraps its content in one [Semantics] node (descendant
/// semantics are excluded), so this finder resolves to the single node
/// that carries `label`, `selected` and `button` together.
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

    // Equal-width items, each one a comfortable tap target.
    for (final label in _kDestinations) {
      final Size itemSize = tester.getSize(find.byKey(_navKey(label)));
      expect(itemSize.height, greaterThanOrEqualTo(56),
          reason: '$label must stay at least 56 dp tall');
      expect(itemSize.width, greaterThanOrEqualTo(56),
          reason: '$label must stay at least 56 dp wide');
    }
  });

  testWidgets('the capsule stays a centred pill on a wide window',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await _pumpShell(tester);
    expect(tester.takeException(), isNull);

    double itemsWidth = 0;
    for (final label in _kDestinations) {
      itemsWidth += tester.getSize(find.byKey(_navKey(label))).width;
    }

    // Four equal items plus the capsule's 6 dp padding and 1 dp border
    // on both sides. Capped, it must stay a floating pill instead of
    // stretching edge to edge.
    final double capsuleWidth = itemsWidth + 14;
    expect(capsuleWidth, lessThanOrEqualTo(560),
        reason: 'the capsule must cap its width on wide windows');
    expect(capsuleWidth, lessThan(1400 / 2));

    final double left = tester.getTopLeft(find.byKey(_navKey('Home'))).dx;
    final double right =
        tester.getTopRight(find.byKey(_navKey('Settings'))).dx;
    expect((left + right) / 2, closeTo(700, 1),
        reason: 'the floating capsule stays centred');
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

  testWidgets('the capsule shows a visible label under every icon',
      (WidgetTester tester) async {
    await _pumpShell(tester);

    // Every destination keeps its key, draws its label and exposes the
    // same name to screen readers.
    for (final label in _kDestinations) {
      expect(find.byKey(_navKey(label)), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(_navKey(label)),
          matching: find.text(label),
        ),
        findsOneWidget,
        reason: '$label must be drawn under its icon',
      );
      expect(find.bySemanticsLabel(label), findsWidgets,
          reason: '$label must still be announced by screen readers');
    }

    // Selection is carried by the filled pill and by weight, not colour
    // alone.
    Text navLabel(String label) => tester.widget<Text>(
          find.descendant(
            of: find.byKey(_navKey(label)),
            matching: find.text(label),
          ),
        );
    expect(navLabel('Home').style!.fontWeight, FontWeight.w700);
    expect(navLabel('Files').style!.fontWeight, FontWeight.w500);

    expect(_barIndex(tester), 0, reason: 'Home starts selected');
  });

  testWidgets('a focused destination shows a ring and activates on Enter',
      (WidgetTester tester) async {
    await _pumpShell(tester);

    final Focus focus = tester.widget<Focus>(
      find
          .descendant(
            of: find.byKey(_navKey('Files')),
            matching: find.byType(Focus),
          )
          .first,
    );

    focus.focusNode!.requestFocus();
    await tester.pumpAndSettle();

    final AnimatedContainer ring = tester.widget<AnimatedContainer>(
      find
          .descendant(
            of: find.byKey(_navKey('Files')),
            matching: find.byType(AnimatedContainer),
          )
          .first,
    );
    final BoxDecoration decoration = ring.decoration! as BoxDecoration;
    expect(
      (decoration.border! as Border).top.color,
      AppColors.accent,
      reason: 'the focused item draws a visible focus ring',
    );
    expect((decoration.border! as Border).top.width, 2.0);

    // WidgetsApp maps Enter and Space to ActivateIntent; the focused
    // capsule item must handle it like a tap.
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    expect(_pageIndex(tester), 1);
    expect(_barIndex(tester), 1);

    // Tab moves to the next destination in visual order.
    final Focus homeFocus = tester.widget<Focus>(
      find
          .descendant(
            of: find.byKey(_navKey('Home')),
            matching: find.byType(Focus),
          )
          .first,
    );
    homeFocus.focusNode!.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();

    expect(FocusManager.instance.primaryFocus?.debugLabel, 'root_nav_Files');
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

  testWidgets('reduced motion keeps the capsule usable',
      (WidgetTester tester) async {
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);

    await _pumpShell(tester);
    await _tapDestination(tester, 'Files');

    expect(_pageIndex(tester), 1);
    expect(_barIndex(tester), 1);
    expect(tester.takeException(), isNull);
  });

  test('capsule colour pairs meet WCAG AA', () {
    double contrast(Color a, Color b) {
      final double la = a.computeLuminance();
      final double lb = b.computeLuminance();
      final double lighter = la > lb ? la : lb;
      final double darker = la > lb ? lb : la;
      return (lighter + 0.05) / (darker + 0.05);
    }

    // Selected pill: icon and label on the accent fill.
    expect(contrast(AppColors.onAccent, AppColors.accent),
        greaterThanOrEqualTo(4.5));
    // Unselected: icon and label on the capsule surface.
    expect(contrast(AppColors.textSecondary, AppColors.surface),
        greaterThanOrEqualTo(4.5));
    // Focus ring: a non-text indicator, so the 3:1 UI-component floor.
    expect(contrast(AppColors.accent, AppColors.surface),
        greaterThanOrEqualTo(3.0));
  });
}
