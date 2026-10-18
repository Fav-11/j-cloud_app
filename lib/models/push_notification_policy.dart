import 'dart:convert';

// Extra local rejection checks only. JWT parsing here is NOT authentication;
// the backend remains responsible for signature, expiry, revocation and ownership.
class PushNotificationPolicy {
  static bool opaque(Object? value) => value is String && value.length == 43 &&
      RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(value);

  static int? tokenOwner(String? token) {
    try {
      final parts = token?.split('.');
      if (parts == null || parts.length != 3) return null;
      final payload = jsonDecode(utf8.decode(
          base64Url.decode(base64Url.normalize(parts[1]))));
      final id = payload is Map ? payload['user_id'] : null;
      return id is int && id > 0 ? id : null;
    } catch (_) { return null; }
  }

  static bool accepts(Map<String, dynamic> data, Map<String, dynamic> reg) =>
      reg['confirmed'] == true && opaque(reg['id']) && opaque(reg['guard']) &&
      data.length == 3 && data['kind'] == 'jcloud_b1_test' &&
      data['registration_id'] == reg['id'] && opaque(data['event_id']);

  // B2b: generic account event. The payload never names the event; the app
  // learns it only from the authenticated claim response.
  static bool acceptsEvent(Map<String, dynamic> data, Map<String, dynamic> reg) =>
      reg['confirmed'] == true && opaque(reg['id']) && opaque(reg['guard']) &&
      data.length == 3 && data['kind'] == 'jcloud_event' &&
      data['registration_id'] == reg['id'] && opaque(data['event_id']);

  // Generic, amount-free text per claimed event. Unknown events are not shown.
  static const eventText = {
    'payment_success': 'Your payment was confirmed. Open My Cloud to see your plan.',
    'cloud_save_done': 'Your cloud save finished. Open My Cloud to see it.',
    'cloud_save_failed': "A cloud save didn't finish. Open My Cloud to check.",
  };

  // B2c: cloud-save events follow the transfer-alert setting and are skipped
  // while the app is open, because the local Stage A alert already shows them.
  static bool isCloudSaveEvent(Object? event) =>
      event == 'cloud_save_done' || event == 'cloud_save_failed';
}
