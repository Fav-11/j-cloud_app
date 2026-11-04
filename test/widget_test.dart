import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:my_cloud_app/main.dart';
import 'package:my_cloud_app/screens/connection_screen.dart';
import 'package:my_cloud_app/screens/splash_screen.dart';

void main() {
  testWidgets('shows the J-Cloud logo while startup initialization runs',
      (WidgetTester tester) async {
    final initialization = Completer<void>();

    await tester.pumpWidget(
      MyCloudApp(initialization: () => initialization.future),
    );

    expect(find.byType(SplashScreen), findsOneWidget);
    // The splash shows only the jc logo, with no glowing wordmark.
    expect(find.byType(Image), findsOneWidget);
    expect(find.text('J-CLOUD'), findsNothing);
    expect(initialization.isCompleted, isFalse);
  });

  testWidgets('uses the existing connection flow after initialization',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      MyCloudApp(initialization: () async {}),
    );

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(ConnectionScreen), findsOneWidget);
  });

  testWidgets('reports a startup failure and allows retry',
      (WidgetTester tester) async {
    var attempts = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: SplashScreen(
          initialization: () async {
            attempts++;
            if (attempts == 1) {
              throw StateError('Initialization failed');
            }
          },
        ),
      ),
    );

    await tester.pump();
    expect(find.text('J-Cloud could not finish starting up.'), findsOneWidget);

    await tester.tap(find.text('Try Again'));
    await tester.pump();

    expect(attempts, 2);
    expect(find.text('J-Cloud could not finish starting up.'), findsNothing);
  });
}
