// test/paired_laptop_device_id_test.dart
//
// Regression tests for the account-scoped paired laptop device id.
//
// PairedLaptopDeviceId stores each account's selected laptop in its own
// SharedPreferences key (`paired_laptop_device_id_<account id>`), so
// account A's selected laptop is never visible to account B on the same
// phone. Normal sign-out leaves it untouched; only confirmed revocation
// or account deletion clears it for the affected account.

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/services/paired_laptop_device_id.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  // ---------------------------------------------------------------
  // 1. read() returns null when no laptop has been paired.
  // ---------------------------------------------------------------

  test('read returns null when nothing is paired', () async {
    expect(await PairedLaptopDeviceId.read('account-a'), isNull);
  });

  // ---------------------------------------------------------------
  // 2. save() persists the exact supplied device ID.
  // ---------------------------------------------------------------

  test('save persists the exact device id', () async {
    await PairedLaptopDeviceId.save('account-a', 'laptop-123');

    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getString(PairedLaptopDeviceId.keyFor('account-a')),
      'laptop-123',
    );
    expect(await PairedLaptopDeviceId.read('account-a'), 'laptop-123');
  });

  // ---------------------------------------------------------------
  // 3. read() returns the saved ID for the correct account.
  // ---------------------------------------------------------------

  test('read returns the saved id for the correct account', () async {
    await PairedLaptopDeviceId.save('account-a', 'laptop-aaa');
    await PairedLaptopDeviceId.save('account-b', 'laptop-bbb');

    expect(await PairedLaptopDeviceId.read('account-a'), 'laptop-aaa');
    expect(await PairedLaptopDeviceId.read('account-b'), 'laptop-bbb');
  });

  // ---------------------------------------------------------------
  // 4. Account A cannot read Account B's laptop ID.
  // ---------------------------------------------------------------

  test('account A cannot read account B laptop id', () async {
    await PairedLaptopDeviceId.save('account-a', 'laptop-aaa');
    await PairedLaptopDeviceId.save('account-b', 'laptop-bbb');

    expect(await PairedLaptopDeviceId.read('account-a'), isNot('laptop-bbb'));
    expect(await PairedLaptopDeviceId.read('account-b'), isNot('laptop-aaa'));
  });

  // ---------------------------------------------------------------
  // 5. Saving a new ID for the same account replaces the previous ID.
  // ---------------------------------------------------------------

  test('saving a new id replaces the previous id for the same account', () async {
    await PairedLaptopDeviceId.save('account-a', 'laptop-old');
    await PairedLaptopDeviceId.save('account-a', 'laptop-new');

    expect(await PairedLaptopDeviceId.read('account-a'), 'laptop-new');

    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getString(PairedLaptopDeviceId.keyFor('account-a')),
      'laptop-new',
    );
  });

  // ---------------------------------------------------------------
  // 6. clear() removes only the specified account's ID.
  // ---------------------------------------------------------------

  test('clear removes only the specified account id', () async {
    await PairedLaptopDeviceId.save('account-a', 'laptop-aaa');
    await PairedLaptopDeviceId.save('account-b', 'laptop-bbb');

    await PairedLaptopDeviceId.clear('account-a');

    expect(await PairedLaptopDeviceId.read('account-a'), isNull);
    expect(await PairedLaptopDeviceId.read('account-b'), 'laptop-bbb');
  });

  // ---------------------------------------------------------------
  // 7. Clearing Account A does not affect Account B.
  // ---------------------------------------------------------------

  test('clearing account a does not affect account b', () async {
    await PairedLaptopDeviceId.save('account-a', 'laptop-aaa');
    await PairedLaptopDeviceId.save('account-b', 'laptop-bbb');

    await PairedLaptopDeviceId.clear('account-a');

    expect(await PairedLaptopDeviceId.read('account-b'), 'laptop-bbb');
  });

  // ---------------------------------------------------------------
  // 8. Normal logout preserves the saved laptop identity.
  // ---------------------------------------------------------------
  //
  // PairedLaptopDeviceId has no logout method - clearSession() in
  // ApiService never calls clear(). This test documents that contract
  // at the PairedLaptopDeviceId level: nothing in this class clears
  // the id on its own.

  test('paired laptop id is never cleared by this class alone', () async {
    await PairedLaptopDeviceId.save('account-a', 'laptop-aaa');

    // No method on PairedLaptopDeviceId other than clear() removes an id.
    // Simulate "normal logout" by doing nothing to the pairing store.
    expect(await PairedLaptopDeviceId.read('account-a'), 'laptop-aaa');
  });
}
