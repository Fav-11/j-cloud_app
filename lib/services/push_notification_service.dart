// B1: Android, data-only, owner/session-validated manual push tests.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' show DartPluginRegistrant;
import 'package:crypto/crypto.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../models/push_notification_policy.dart';
import 'api_service.dart';
import 'notification_service.dart';
import 'online_service.dart';
import 'reset_phone_proof.dart';

// One source of truth for where the registration lives: the password-
// reset proof (STAGE6 Option A′) reads the very same key.
const _pushKey = pushRegistrationStorageKey;
const _pushOptIn = 'jcloud_push_enabled_v1';
const _pushBarrier = 'jcloud_push_local_barrier_v1';
const _pushNoticeId = 50001;
const _eventNoticeId = 50002; // B2b account events (payments)
const _cloudSaveNoticeId = 50003; // B2c cloud-save outcomes
const _laptopNoticeId = 50004; // B2d laptop offline / back online
const _store = FlutterSecureStorage();
String _randomOpaque() => base64Url.encode(List<int>.generate(
    32, (_) => Random.secure().nextInt(256))).replaceAll('=', '');
String _tokenHash(String value) => sha256.convert(utf8.encode(value)).toString();
String _base(String value) => value.replaceFirst(RegExp(r'/+$'), '');
bool _https(String base) {
  final u = Uri.tryParse(base);
  return u != null && u.scheme == 'https' && u.host.isNotEmpty &&
      u.userInfo.isEmpty && !u.hasQuery && !u.hasFragment;
}
Future<Map<String, dynamic>?> _registration() async {
  final text = await _store.read(key: _pushKey);
  if (text == null) return null;
  final value = jsonDecode(text);
  return value is Map<String, dynamic> ? value : null;
}
Future<bool> _optedIn() async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload(); // Background isolates must not rely on cached values.
  return prefs.getBool('notifications_enabled_v1') == true &&
      prefs.getBool(_pushOptIn) == true;
}
Future<bool> _stillCurrent(Map<String, dynamic> reg) async {
  if (!await _optedIn()) return false;
  final live = await _registration();
  if (live == null || live['confirmed'] != true ||
      live['id'] != reg['id'] || live['guard'] != reg['guard']) {
    return false;
  }
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  // A background isolate may run before ApiService.init(), but the
  // build-time default comes from constants, so a staging define still wins.
  final authority = _base(prefs.getString('online_backend_address') ??
      ApiService.defaultOnlineBaseUrl);
  if (!PushNotificationPolicy.opaque(reg['barrier']) ||
      prefs.getString(_pushBarrier) != reg['barrier']) {
    return false;
  }
  final token = await _store.read(key: 'online_auth_token');
  return authority == reg['base'] && _https(authority) &&
      reg['owner'] is int && PushNotificationPolicy.tokenOwner(token) == reg['owner'];
}

@pragma('vm:entry-point')
Future<void> jcloudPushBackground(RemoteMessage message) async {
  if (!Platform.isAndroid) return;
  try {
    DartPluginRegistrant.ensureInitialized();
    await Firebase.initializeApp().timeout(const Duration(seconds: 8));
    await _receiveTest(message);
  } catch (_) {
    // Storage, TLS, auth or initialization failure: never show an alert.
  }
}

Future<void> _receiveTest(RemoteMessage message, {int? foregroundEpoch}) async {
  final plugin = FlutterLocalNotificationsPlugin();
  bool currentEpoch() => foregroundEpoch == null ||
      foregroundEpoch == ApiService.notificationSessionChanges.value;
  try {
    if (message.notification != null) return;
    final reg = await _registration();
    if (!currentEpoch() || reg == null || !await _stillCurrent(reg)) return;
    final isTest = PushNotificationPolicy.accepts(message.data, reg);
    final isEvent = !isTest && PushNotificationPolicy.acceptsEvent(message.data, reg);
    if (!isTest && !isEvent) return;
    final access = await _store.read(key: 'online_auth_token');
    final refresh = await _store.read(key: 'phone_refresh_token');
    if (access == null || refresh == null) return;
    // Do NOT rotate credentials in a background isolate. Expired auth drops
    // the test; reopening the app restores its normal refresh lifecycle.
    final client = http.Client();
    bool permitted = false;
    String? eventText;
    String? eventKind;
    try {
      final request = http.Request('POST', Uri.parse(
          '${reg['base']}/api/v1/notifications/b1/claim'))
        ..followRedirects = false
        ..headers.addAll({'Authorization': 'Bearer $access',
          'Content-Type': 'application/json'})
        ..body = jsonEncode({'registration_id': reg['id'],
          'guard': reg['guard'], 'refresh_token': refresh,
          'event_id': message.data['event_id']});
      final stream = await client.send(request).timeout(const Duration(seconds: 8));
      final response = await http.Response.fromStream(stream)
          .timeout(const Duration(seconds: 8));
      if (response.statusCode == 200) {
        final body = jsonDecode(response.body);
        permitted = body is Map && body['display'] == true;
        if (permitted && isEvent) {
          // Text comes only from the server-validated claim, never the payload.
          final event = body['event'];
          eventText = event is String ? PushNotificationPolicy.eventText[event] : null;
          eventKind = event is String ? event : null;
          permitted = eventText != null;
        } else if (permitted && body.containsKey('event')) {
          permitted = false; // a test push must never display event text
        }
      }
    } finally {
      client.close();
    }
    if (!permitted || !currentEpoch() || !await _stillCurrent(reg)) return;
    final cloudSave = isEvent && PushNotificationPolicy.isCloudSaveEvent(eventKind);
    if (cloudSave) {
      // App open: the local Stage A alert covers this save. The claim is
      // already consumed, so this push never shows later either.
      if (foregroundEpoch != null) return;
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if (prefs.getBool('notifications_transfers_v1') == false) return;
    }
    final laptop = isEvent && PushNotificationPolicy.isLaptopEvent(eventKind);
    if (laptop) {
      // App open: the in-app laptop connection alert covers this.
      if (foregroundEpoch != null) return;
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if (prefs.getBool('notifications_connections_v1') == false) return;
    }
    final initialized = await plugin.initialize(const InitializationSettings(
      android: AndroidInitializationSettings('ic_jcloud_notification')));
    final android = plugin.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    if (initialized != true || await android?.areNotificationsEnabled() != true) {
      return;
    }
    if (cloudSave) {
      await android?.createNotificationChannel(const AndroidNotificationChannel(
        'jcloud_cloud_saves_v1', 'Cloud saves',
        description: 'Cloud saves that finished or stopped while the app was closed',
        importance: Importance.high));
      if (!currentEpoch() || !await _stillCurrent(reg)) return;
      await plugin.show(_cloudSaveNoticeId, 'My Cloud', eventText,
        const NotificationDetails(android: AndroidNotificationDetails(
          'jcloud_cloud_saves_v1', 'Cloud saves',
          icon: 'ic_jcloud_notification', importance: Importance.high,
          priority: Priority.high, visibility: NotificationVisibility.private)));
      if (!currentEpoch() || !await _stillCurrent(reg)) {
        await plugin.cancel(_cloudSaveNoticeId);
      }
      return;
    }
    if (laptop) {
      await android?.createNotificationChannel(const AndroidNotificationChannel(
        'jcloud_connection_v1', 'Laptop connection',
        description: 'Confirmed changes in usable laptop access',
        importance: Importance.defaultImportance));
      if (!currentEpoch() || !await _stillCurrent(reg)) return;
      // One id for both kinds: "back online" replaces the "offline" notice.
      await plugin.show(_laptopNoticeId, 'My Cloud', eventText,
        const NotificationDetails(android: AndroidNotificationDetails(
          'jcloud_connection_v1', 'Laptop connection',
          icon: 'ic_jcloud_notification', importance: Importance.defaultImportance,
          priority: Priority.defaultPriority, visibility: NotificationVisibility.private)));
      if (!currentEpoch() || !await _stillCurrent(reg)) {
        await plugin.cancel(_laptopNoticeId);
      }
      return;
    }
    if (isEvent) {
      await android?.createNotificationChannel(const AndroidNotificationChannel(
        'jcloud_account_v1', 'Account and payments',
        description: 'Owner-validated payment confirmations', importance: Importance.high));
      if (!currentEpoch() || !await _stillCurrent(reg)) return;
      await plugin.show(_eventNoticeId, 'My Cloud', eventText,
        const NotificationDetails(android: AndroidNotificationDetails(
          'jcloud_account_v1', 'Account and payments',
          icon: 'ic_jcloud_notification', importance: Importance.high,
          priority: Priority.high, visibility: NotificationVisibility.private)));
      if (!currentEpoch() || !await _stillCurrent(reg)) {
        await plugin.cancel(_eventNoticeId);
      }
      return;
    }
    await android?.createNotificationChannel(const AndroidNotificationChannel(
      'jcloud_push_test_v1', 'Private push tests',
      description: 'Owner-validated online push tests', importance: Importance.high));
    if (!currentEpoch() || !await _stillCurrent(reg)) return;
    await plugin.show(_pushNoticeId, 'My Cloud',
      'Your private online push test was received.',
      const NotificationDetails(android: AndroidNotificationDetails(
        'jcloud_push_test_v1', 'Private push tests',
        icon: 'ic_jcloud_notification', importance: Importance.high,
        priority: Priority.high, visibility: NotificationVisibility.private)));
    // Best-effort cancellation if logout overlaps the platform show call.
    if (!currentEpoch() || !await _stillCurrent(reg)) {
      await plugin.cancel(_pushNoticeId);
    }
  } catch (_) {
    // No raw token, payload, provider response or storage error logging.
  }
}

class PushNotificationService extends ChangeNotifier {
  PushNotificationService._();
  static final instance = PushNotificationService._();
  bool _started = false;
  bool _busy = false;
  bool _tokenChangedWhileBusy = false;
  String? _pendingId;
  Completer<String?>? _challenge;
  String _message = 'Phone push is not registered.';
  bool get busy => _busy;
  String get message => _message;
  void _status(String text) { _message = text; notifyListeners(); }

  Future<void> start() async {
    if (_started || !Platform.isAndroid) return;
    _started = true;
    ApiService.beforeNotificationSessionClear = invalidateLocal;
    try {
      FirebaseMessaging.onBackgroundMessage(jcloudPushBackground);
      FirebaseMessaging.onMessage.listen((m) {
        if (m.data['kind'] == 'jcloud_b1_challenge' &&
            m.data['registration_id'] == _pendingId &&
            PushNotificationPolicy.opaque(m.data['challenge'])) {
          if (_challenge != null && !_challenge!.isCompleted) {
            _challenge!.complete(m.data['challenge']);
          }
        } else {
          unawaited(_receiveTest(m,
              foregroundEpoch: ApiService.notificationSessionChanges.value));
        }
      }, onError: (Object _) {});
      FirebaseMessaging.instance.onTokenRefresh.listen((_) {
        unawaited(_tokenChanged());
      }, onError: (Object _) {});
      final reg = await _registration();
      final active = reg != null && await _stillCurrent(reg);
      await FirebaseMessaging.instance.setAutoInitEnabled(active);
      if (active) {
        _status('Phone registered. Online push is best-effort.');
        final token = await FirebaseMessaging.instance.getToken();
        if (token != null && await _stillCurrent(reg) &&
            _tokenHash(token) != reg['token_hash']) {
          unawaited(enroll());
        }
      }
    } catch (_) {
      _status('Phone push initialization unavailable. Local alerts can still work.');
    }
  }

  Future<void> _tokenChanged() async {
    if (_busy) { _tokenChangedWhileBusy = true; return; }
    try {
      final reg = await _registration();
      if (reg != null && await _stillCurrent(reg)) await enroll();
    } catch (_) { /* fail closed */ }
  }

  Future<void> invalidateLocal() async {
    _pendingId = null;
    if (_challenge != null && !_challenge!.isCompleted) _challenge!.complete(null);
    _status('Phone push is not registered.');
    // Persist suppression before clearing credentials; separate from SDK token
    // deletion, which could race another account's enrollment.
    final prefs = await SharedPreferences.getInstance();
    // Independent persisted barrier cannot be restored by a late enrollment
    // or a late credential write from the previous local session.
    if (!await prefs.setString(_pushBarrier, _randomOpaque())) {
      throw StateError('Could not persist push invalidation barrier');
    }
    if (!await prefs.setBool(_pushOptIn, false)) {
      throw StateError('Could not persist push suppression');
    }
    await _store.delete(key: _pushKey);
    try { await FlutterLocalNotificationsPlugin().cancel(_pushNoticeId); } catch (_) {}
    try { await FlutterLocalNotificationsPlugin().cancel(_eventNoticeId); } catch (_) {}
    try { await FlutterLocalNotificationsPlugin().cancel(_cloudSaveNoticeId); } catch (_) {}
    try { await FlutterLocalNotificationsPlugin().cancel(_laptopNoticeId); } catch (_) {}
    try {
      await FirebaseMessaging.instance.setAutoInitEnabled(false)
          .timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  Future<void> disable() async {
    Map<String, dynamic>? reg;
    try { reg = await _registration(); } catch (_) {}
    await invalidateLocal();
    if (reg != null && reg['confirmed'] == true) {
      // Local suppression must not depend on network availability.
      await OnlineService.pushB1('disable',
          {'registration_id': reg['id'], 'guard': reg['guard']},
          expectedOwner: reg['owner'] as int?);
    }
  }

  Future<void> enroll() async {
    if (_busy || !Platform.isAndroid) return;
    if (!NotificationService.instance.enabled ||
        !NotificationService.instance.allowedByAndroid ||
        !NotificationService.instance.firebaseReady) {
      _status('Enable Android notifications before registering phone push.');
      return;
    }
    _busy = true; _tokenChangedWhileBusy = false; notifyListeners();
    final epoch = ApiService.notificationSessionChanges.value;
    bool current() => epoch == ApiService.notificationSessionChanges.value &&
        NotificationService.instance.enabled;
    try {
      await invalidateLocal();
      final owner = PushNotificationPolicy.tokenOwner(await OnlineService.getToken());
      if (owner == null) throw StateError('Sign in required');
      final base = _base(ApiService.onlineBaseUrl);
      if (!_https(base)) throw StateError('HTTPS required');
      await FirebaseMessaging.instance.setAutoInitEnabled(true);
      final token = await FirebaseMessaging.instance.getToken()
          .timeout(const Duration(seconds: 10));
      if (token == null || !current()) throw StateError('No token/session');
      final enrollmentPrefs = await SharedPreferences.getInstance();
      await enrollmentPrefs.reload();
      final barrier = enrollmentPrefs.getString(_pushBarrier);
      if (!PushNotificationPolicy.opaque(barrier)) throw StateError('No barrier');
      final id = _randomOpaque(); final guard = _randomOpaque();
      _pendingId = id; _challenge = Completer<String?>();
      final issued = await OnlineService.pushB1('enroll',
          {'registration_id': id, 'guard': guard, 'fcm_token': token}, expectedOwner: owner);
      if (issued?['status'] != 'challenge_scheduled' || !current()) {
        throw StateError('Challenge not accepted');
      }
      final challenge = await _challenge!.future.timeout(
          const Duration(seconds: 35), onTimeout: () => null);
      if (challenge == null || !current() || _pendingId != id) {
        final state = await OnlineService.pushB1('status',
            {'registration_id': id, 'guard': guard}, expectedOwner: owner);
        if (current()) {
          await invalidateLocal();
          _status(state?['challenge_status'] == 'fcm_rejected'
              ? 'Google rejected the push. Check FCM API enablement and sender permission.'
              : state?['challenge_status'] == 'fcm_accepted'
                  ? 'Google accepted the challenge, but the app did not receive it. Stay in the foreground and retry.'
                  : 'Challenge delivery was unavailable or its outcome is unknown. Check backend setup and retry.');
        }
        return;
      }
      final confirmed = await OnlineService.pushB1('confirm',
          {'registration_id': id, 'guard': guard, 'challenge': challenge}, expectedOwner: owner);
      if (confirmed?['status'] != 'confirmed' || !current() ||
          base != _base(ApiService.onlineBaseUrl) ||
          PushNotificationPolicy.tokenOwner(await OnlineService.getToken()) != owner) {
        throw StateError('Not confirmed');
      }
      await _store.write(key: _pushKey, value: jsonEncode({
        'id': id, 'guard': guard, 'confirmed': true, 'base': base, 'owner': owner,
        'token_hash': _tokenHash(token), 'barrier': barrier}));
      if (!current() || PushNotificationPolicy.tokenOwner(
          await OnlineService.getToken()) != owner) {
        throw StateError('Session changed');
      }
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.setBool(_pushOptIn, true) || !current() ||
          PushNotificationPolicy.tokenOwner(await OnlineService.getToken()) != owner) {
        throw StateError('Could not persist opt-in');
      }
      _status('Phone registered and FCM-token possession verified.');
    } catch (_) {
      try { await invalidateLocal(); } catch (_) {}
      _status('Phone registration did not complete. Stay in the app, check '
          'your connection and B1 deployment, then try again.');
    } finally {
      _pendingId = null; _challenge = null; _busy = false; notifyListeners();
      if (_tokenChangedWhileBusy && current()) {
        unawaited(_tokenChanged());
      }
    }
  }

  Future<void> checkStatus() async {
    if (_busy) return;
    _busy = true; notifyListeners();
    final epoch = ApiService.notificationSessionChanges.value;
    try {
      final reg = await _registration();
      if (reg == null || !await _stillCurrent(reg)) {
        _status('Register this signed-in phone first.'); return;
      }
      final data = await OnlineService.pushB1('status',
          {'registration_id': reg['id'], 'guard': reg['guard']},
          expectedOwner: reg['owner'] as int?);
      if (epoch != ApiService.notificationSessionChanges.value) return;
      if (data?['test_received_and_validated'] == true) {
        _status('The phone received and validated the latest test. Confirm its Android alert yourself.');
      } else {
        const messages = {'not_requested': 'No online test has been requested.',
          'reserved': 'Test queued; delivery is not confirmed. A restart can lose a manual test.',
          'fcm_accepted': 'Google accepted the test; phone receipt is not confirmed.',
          'fcm_rejected': 'Google rejected the test. Check FCM API enablement and sender permission.',
          'sender_unavailable': 'The online sender could not authorize or load its configuration.',
          'send_outcome_unknown': 'Send outcome is unknown. Do not assume delivery.'};
        _status(messages[data?['test_status']] ?? 'Could not check this phone test.');
      }
    } catch (_) { _status('Could not check this phone test.'); }
    finally { _busy = false; notifyListeners(); }
  }

  Future<void> test({bool delayed = false}) async {
    if (_busy) return;
    _busy = true; notifyListeners();
    final epoch = ApiService.notificationSessionChanges.value;
    try {
      final reg = await _registration();
      if (reg == null || !await _stillCurrent(reg)) {
        _status('Register this signed-in phone for push first.'); return;
      }
      final result = await OnlineService.pushB1('test', {
        'registration_id': reg['id'], 'guard': reg['guard'],
        'event_id': _randomOpaque(), 'delayed': delayed},
          expectedOwner: reg['owner'] as int?);
      if (epoch != ApiService.notificationSessionChanges.value) return;
      _status(result?['status'] == 'scheduled'
          ? (delayed ? 'Test scheduled in 15 seconds. Press Home now. Delivery is not yet confirmed.'
              : 'Test scheduled. Delivery is not yet confirmed.')
          : 'Could not schedule the test. Check phone registration and backend setup.');
    } catch (_) {
      _status('Could not schedule the private push test.');
    } finally { _busy = false; notifyListeners(); }
  }
}
