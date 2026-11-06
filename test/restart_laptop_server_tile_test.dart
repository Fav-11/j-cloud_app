import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:my_cloud_app/widgets/restart_laptop_server_tile.dart';

Future<void> _pumpTile(WidgetTester tester) async {
  await tester.pumpWidget(
    const MaterialApp(
      home: Scaffold(body: RestartLaptopServerTile()),
    ),
  );
}

void main() {
  testWidgets('asks for confirmation before restarting',
      (WidgetTester tester) async {
    await _pumpTile(tester);

    await tester.tap(find.text('Restart laptop server'));
    await tester.pumpAndSettle();

    expect(find.text('Restart laptop server?'), findsOneWidget);
    expect(find.text('Restart'), findsOneWidget);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(find.text('Restart laptop server?'), findsNothing);
    expect(
      find.text('Stop and start the J-Cloud server on your laptop.'),
      findsOneWidget,
    );
  });

  testWidgets('confirming while disconnected explains what is missing',
      (WidgetTester tester) async {
    await _pumpTile(tester);

    await tester.tap(find.text('Restart laptop server'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Restart'));
    await tester.pumpAndSettle();

    expect(
      find.text('Connect to your laptop before restarting it.'),
      findsOneWidget,
    );
    expect(find.textContaining('Restarting...'), findsNothing);
  });
}
