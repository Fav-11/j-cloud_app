// settings_tab_render_test.dart
//
// Regression probe for the "Settings tab shows a blank screen" report.
// A signed-out store (empty SharedPreferences) makes every load path
// resolve WITHOUT network (OnlineService returns a typed 'signed out'
// failure from _sendWithRefresh), so the tab must end up rendering its
// full section list: profile card, account row, and every ListTile.
//
// If any widget in the Settings subtree throws during build, the pump
// surfaces the exception with its real stack trace instead of the
// grey/blank subtree a device shows in profile mode.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/screens/settings_tab.dart';
import 'support/fake_secure_storage.dart';

Future<void> _pumpSettings(WidgetTester tester) async {
  SharedPreferences.setMockInitialValues(<String, Object>{});

  await tester.pumpWidget(
    const MaterialApp(
      home: Scaffold(body: SettingsTab()),
    ),
  );

  // Let initState microtasks (profile / reactivation / download
  // location) run and the no-flash spinner elapse its quiet phase.
  await tester.pump(const Duration(milliseconds: 1100));
  await tester.pump(const Duration(milliseconds: 1100));
  // Extra pump to process the setState rebuild after async loads complete
  await tester.pump();
}

// Helper to check if a ListTile with the given title exists in the widget tree.
// find.* matchers don't see bare ListTiles (without Material wrapper), so we
// use tester.allWidgets which sees the full widget tree.
bool _hasListTileWithTitle(WidgetTester tester, String title) {
  return tester.allWidgets.whereType<ListTile>().any((tile) {
    if (tile.title is Text) {
      return (tile.title as Text).data == title;
    }
    return false;
  });
}

void main() {
  setUpSecureStorageMock();

  testWidgets('Settings renders its sections when signed out',
      (WidgetTester tester) async {
    await _pumpSettings(tester);

    // The loading state must not last: signed-out profile resolves
    // immediately, so the section list replaces the spinner.
    expect(
      find.text('Local Server Connection'),
      findsOneWidget,
      reason: 'The account section must be visible after load',
    );
    expect(find.text('Notifications'), findsOneWidget);
    expect(find.text('Allowed Folders'), findsOneWidget);
    expect(_hasListTileWithTitle(tester, 'Devices'), isTrue);
    expect(_hasListTileWithTitle(tester, 'Connected accounts'), isTrue);
    expect(find.text('Manage Plan'), findsOneWidget);

    // Download location row can be rendered while its future is
    // pending, but the row itself must exist once the list is shown.
    expect(_hasListTileWithTitle(tester, 'Download location'), isTrue);
  });

  testWidgets('Settings first frame shows the app bar (no crash on build)',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: SettingsTab()),
      ),
    );

    // First frame only: even while profile data is still loading, the
    // AppBar must be there - a build-time exception would have removed
    // the entire subtree and failed this pump with a stack trace.
    expect(find.text('Settings'), findsOneWidget);
  });
}