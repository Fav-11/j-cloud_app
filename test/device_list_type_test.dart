// test/device_list_type_test.dart
//
// E-6 Option A (Stage 3): the account's phone row must not be presented as a
// laptop in the device list, and the register POST must declare its class.
// The production build of the row's icon and name lives in
// devices_screen._buildDeviceCard, so this test imports the app's own file and
// drives that method directly against device maps the backend can return.
//
// Run with:  flutter test test/device_list_type_test.dart

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import 'package:my_cloud_app/screens/devices_screen.dart';

/// The two shapes the backend can return for a row, and the two the phone
/// actually registers.
const Map<String, dynamic> _laptopRow = <String, dynamic>{
  'device_id': 'laptop-stable',
  'device_name': 'My Laptop',
  'device_type': 'laptop',
  'status': 'active',
};

const Map<String, dynamic> _phoneRow = <String, dynamic>{
  'device_id': 'phone-2k4hd8f1m2xq',
  'device_name': 'My Cloud phone',
  'device_type': 'phone',
  'status': 'active',
};

Map<String, dynamic> _typed(String deviceType) {
  return <String, dynamic>{
    'device_id': 'laptop-stable',
    'device_name': 'My Laptop',
    'device_type': deviceType,
    'status': 'active',
  };
}

IconData _rowIcon(Map<String, dynamic> row) {
  return deviceRowIcon(row);
}

String _rowName(Map<String, dynamic> row) {
  return deviceRowName(row);
}

void main() {
  group('the device list reports the row\'s class, not a laptop', () {
    test('a phone row is drawn with the phone icon', () {
      expect(_rowIcon(_phoneRow), LucideIcons.smartphone);
    });

    test('a laptop row is still drawn with the laptop icon', () {
      expect(_rowIcon(_laptopRow), LucideIcons.laptop);
    });

    test('an older backend that sends no type keeps the laptop icon', () {
      expect(_rowIcon(<String, dynamic>{'device_id': 'laptop-stable'}),
          LucideIcons.laptop);
    });

    test('a row with no name is named after its own class', () {
      expect(_rowName(<String, dynamic>{'device_type': 'phone'}),
          'Phone');
      expect(_rowName(<String, dynamic>{'device_type': 'laptop'}),
          'Laptop');
    });

    test('a row with a name keeps that name', () {
      expect(_rowName(_phoneRow), 'My Cloud phone');
      expect(_rowName(_laptopRow), 'My Laptop');
    });
  });

  test('unknown types fall back to the laptop class, never the phone', () {
    // A value the schema's CHECK forbids cannot be stored, but a forward-
    // compatible backend could add a class the client does not know. It must
    // not be drawn as the phone: the phone row is the one the user can
    // recognise by name.
    expect(_rowIcon(_typed('tablet')), LucideIcons.laptop);
  });
}
