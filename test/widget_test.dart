import 'package:flutter_test/flutter_test.dart';

import 'package:my_cloud_app/main.dart';

void main() {
testWidgets('My Cloud app starts successfully', (WidgetTester tester) async {
await tester.pumpWidget(const MyCloudApp());

await tester.pumpAndSettle();

expect(find.byType(MyCloudApp), findsOneWidget);


});
}
