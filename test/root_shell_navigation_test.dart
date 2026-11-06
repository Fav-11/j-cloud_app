import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:my_cloud_app/screens/allowed_folder_browser.dart';
import 'package:my_cloud_app/screens/home_tab.dart';
import 'package:my_cloud_app/screens/root_shell.dart';

Future<void> _pumpShell(WidgetTester tester) async {
  await tester.pumpWidget(const MaterialApp(home: RootShell()));
  await tester.pump();
}

int _pageIndex(WidgetTester tester) {
  final pageView = tester.widget<PageView>(find.byType(PageView));
  final page = pageView.controller?.page;
  if (page == null) return -1;
  return page.round();
}

int _barIndex(WidgetTester tester) {
  final bar =
      tester.widget<BottomNavigationBar>(find.byType(BottomNavigationBar));
  return bar.currentIndex;
}

Future<void> _swipe(WidgetTester tester, double dx) async {
  await tester.fling(find.byType(PageView), Offset(dx, 0), 1200);
  await tester.pumpAndSettle();
}

void main() {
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

    await tester.tap(find.text('Files'));
    await tester.pumpAndSettle();

    expect(_pageIndex(tester), 1);
    expect(_barIndex(tester), 1);

    await tester.tap(find.text('Home'));
    await tester.pumpAndSettle();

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

    // The Settings tab keeps a small looping animation, so settle by
    // pumping fixed frames instead of waiting for a quiet tree.
    await tester.tap(find.text('Settings'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(_pageIndex(tester), 3);
    expect(_barIndex(tester), 3);

    await tester.fling(find.byType(PageView), const Offset(-400, 0), 1200);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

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
}
