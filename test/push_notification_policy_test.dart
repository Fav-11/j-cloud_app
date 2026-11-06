import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_cloud_app/models/push_notification_policy.dart';

void main() {
  final id = List.filled(43, 'A').join();
  final guard = List.filled(43, 'G').join();
  final event = List.filled(43, 'E').join();
  final reg = <String, dynamic>{'id': id, 'guard': guard, 'confirmed': true};
  final data = <String, dynamic>{'kind': 'jcloud_b1_test',
    'registration_id': id, 'event_id': event};
  test('confirmed matching registration and opaque event accepted', () {
    expect(PushNotificationPolicy.accepts(data, reg), isTrue);
  });
  test('unconfirmed registration rejected', () {
    expect(PushNotificationPolicy.accepts(data, {...reg, 'confirmed': false}), isFalse);
  });
  test('other registration rejected', () {
    expect(PushNotificationPolicy.accepts({...data, 'registration_id': guard}, reg), isFalse);
  });
  test('challenge never treated as displayable test', () {
    expect(PushNotificationPolicy.accepts({...data, 'kind': 'jcloud_b1_challenge'}, reg), isFalse);
  });
  test('extra private content and missing event rejected', () {
    expect(PushNotificationPolicy.accepts({...data, 'filename': 'private'}, reg), isFalse);
    final missing = {...data}..remove('event_id');
    expect(PushNotificationPolicy.accepts(missing, reg), isFalse);
  });
  test('malformed opaque identifiers rejected', () {
    for (final value in [null, '', '${id}x', '$id\n', '$id!', 13]) {
      expect(PushNotificationPolicy.opaque(value), isFalse);
    }
  });
  test('token owner parser is rejection helper, not JWT authentication', () {
    final payload = base64Url.encode(utf8.encode('{"user_id":13}')).replaceAll('=', '');
    expect(PushNotificationPolicy.tokenOwner('header.$payload.signature'), 13);
    expect(PushNotificationPolicy.tokenOwner('malformed'), isNull);
  });
  test('server restart is a generic laptop event, never a raw payload', () {
    expect(
      PushNotificationPolicy.eventText['server_restarted'],
      'Your laptop server restarted and is back online.',
    );
    expect(PushNotificationPolicy.isLaptopEvent('server_restarted'), isTrue);
    expect(PushNotificationPolicy.isCloudSaveEvent('server_restarted'), isFalse);
  });

  test('non-integer and invalid owner claims rejected', () {
    for (final owner in [null, -1, 0, true, '13']) {
      final payload = base64Url.encode(utf8.encode(jsonEncode({'user_id': owner})));
      expect(PushNotificationPolicy.tokenOwner('header.$payload.signature'), isNull);
    }
  });
}
