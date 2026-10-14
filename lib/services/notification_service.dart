// Item 3A: Android local alerts and Firebase initialization only.
// No FCM registration/sends, background worker or replacement auth system.
import 'dart:async';
import 'dart:io';

import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/api_result.dart';
import '../models/notification_policy.dart';
import '../utils/app_log.dart';
import 'api_service.dart';
import 'connectivity_service.dart';
import 'transfer_manager.dart';

class NotificationService extends ChangeNotifier with WidgetsBindingObserver {
  NotificationService._();
  static final NotificationService instance = NotificationService._();

  static const _enabledKey = 'notifications_enabled_v1';
  static const _transferKey = 'notifications_transfers_v1';
  static const _connectionKey = 'notifications_connections_v1';
  static const _stabilityWindow = Duration(seconds: 10);

  final _plugin = FlutterLocalNotificationsPlugin();
  final _completions = CompletionTracker();
  final _connections = ConnectionTracker();
  final Map<String, int> _owners = <String, int>{};
  SharedPreferences? _prefs;
  bool _started = false;
  bool _ready = false;
  bool _enabled = false;
  bool _transfers = true;
  bool _connectionAlerts = true;
  bool _allowedByAndroid = false;
  bool _firebaseReady = false;
  bool _foreground = true;
  bool _probing = false;
  bool _probeAgain = false;
  int _probeGeneration = 0;
  int _nextId = 100;
  String? _error;
  Timer? _probeTimer;
  Timer? _stabilityTimer;
  NotificationConnection _candidate = NotificationConnection.unknown;
  Future<void> _delivery = Future<void>.value();

  bool get supported => Platform.isAndroid;
  bool get ready => _ready;
  bool get enabled => _enabled;
  bool get transfers => _transfers;
  bool get connectionAlerts => _connectionAlerts;
  bool get allowedByAndroid => _allowedByAndroid;
  bool get firebaseReady => _firebaseReady;
  String? get error => _error;

  AndroidFlutterLocalNotificationsPlugin? get _android =>
      _plugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();

  Future<void> start() async {
    if (_started || !supported) return;
    _started = true;
    try {
      _prefs = await SharedPreferences.getInstance();
      _enabled = _prefs!.getBool(_enabledKey) ?? false;
      _transfers = _prefs!.getBool(_transferKey) ?? true;
      _connectionAlerts = _prefs!.getBool(_connectionKey) ?? true;
      final initialized = await _plugin.initialize(
        const InitializationSettings(
          android: AndroidInitializationSettings('ic_jcloud_notification'),
        ),
      );
      _ready = initialized == true;
      if (!_ready) throw StateError('Notification initialization failed');
      await _android?.createNotificationChannel(
        const AndroidNotificationChannel(
          'jcloud_transfers_v1', 'Transfer completion',
          description: 'Confirmed upload, download and new cloud-save completion',
          importance: Importance.high,
        ),
      );
      await _android?.createNotificationChannel(
        const AndroidNotificationChannel(
          'jcloud_connection_v1', 'Laptop connection',
          description: 'Confirmed changes in usable laptop access',
          importance: Importance.defaultImportance,
        ),
      );
      await refreshPermission();
    } catch (_) {
      _ready = false;
      _error = 'Could not initialize notifications. File access still works.';
      AppLog.w('Notifications', 'Local initialization failed');
    }
    // Client configuration is supplied by the Android Google Services plugin.
    // No Firebase Authentication or account/token migration is performed.
    try {
      await Firebase.initializeApp().timeout(const Duration(seconds: 10));
      _firebaseReady = true;
    } catch (_) {
      AppLog.w('Notifications', 'Firebase initialization unavailable');
    }
    _observeTransfers(); // Seed history; never replay existing success entries.
    TransferManager.instance.tasks.addListener(_observeTransfers);
    ApiService.notificationConnectionChecks.addListener(_scheduleProbe);
    ApiService.notificationSessionChanges.addListener(_sessionChanged);
    WidgetsBinding.instance.addObserver(this);
    notifyListeners();
    _scheduleProbe();
  }

  Future<void> refreshPermission() async {
    try {
      _allowedByAndroid = await _android?.areNotificationsEnabled() ?? false;
    } catch (_) {
      _allowedByAndroid = false;
    }
    notifyListeners();
  }

  Future<bool> setEnabled(bool value) async {
    if (!_ready || _prefs == null) return false;
    _error = null;
    if (value) {
      try {
        await _android?.requestNotificationsPermission();
        await refreshPermission();
      } catch (_) {
        _error = 'Could not request notification permission.';
        notifyListeners();
        return false;
      }
      if (!_allowedByAndroid) {
        _error = 'Notifications are blocked. Allow My Cloud notifications in '
            'Android Settings > Apps > My Cloud > Notifications.';
        notifyListeners();
        return false;
      }
    }
    final saved = await _prefs!.setBool(_enabledKey, value);
    if (!saved) return false;
    _enabled = value;
    _resetConnection();
    if (!value) {
      _queueCancel();
    } else {
      _scheduleProbe();
    }
    notifyListeners();
    return true;
  }

  Future<void> setTransfers(bool value) async {
    final saved = await _prefs?.setBool(_transferKey, value) ?? false;
    if (saved) _transfers = value;
    notifyListeners();
  }

  Future<void> setConnectionAlerts(bool value) async {
    final saved = await _prefs?.setBool(_connectionKey, value) ?? false;
    if (saved) _connectionAlerts = value;
    _resetConnection();
    if (value) _scheduleProbe();
    notifyListeners();
  }

  /// One snapshot per task id. Account logout invalidates old active tasks,
  /// even if the unchanged transfer engine finishes after another login.
  void _observeTransfers() {
    final epoch = ApiService.notificationSessionChanges.value;
    final observations = <CompletionObservation>[];
    final tasks = TransferManager.instance.tasks.value;
    final ids = <String>{};
    for (final task in tasks) {
      ids.add(task.id);
      final owner = _owners.putIfAbsent(
        task.id, () => ApiService.hasOnlineToken ? epoch : -1,
      );
      observations.add(CompletionObservation(
        id: task.id, status: task.status, epoch: owner,
        eligible: task.notifyCompletion,
      ));
    }
    _owners.removeWhere((id, _) => !ids.contains(id));
    final completions = _completions.observe(observations, epoch);
    // Consume transitions even with permission disabled: never replay history
    // when permission is subsequently granted or settings are changed.
    if (!_enabled || !_transfers || !ApiService.hasOnlineToken) return;
    for (final id in completions) {
      final task = TransferManager.instance.taskById(id);
      if (task == null) continue;
      final title = task.isCloudSave
          ? 'Cloud save complete'
          : (task.direction == TransferDirection.upload
              ? 'Upload complete' : 'Download complete');
      _queueShow(title, 'Your file transfer completed successfully.',
          transfer: true, epoch: epoch);
    }
  }

  void _sessionChanged() {
    // Keep task ownership epochs. Dropping them would assign another
    // account's still-running task to the next account.
    _observeTransfers();
    _resetConnection();
    _queueCancel();
    _scheduleProbe();
  }

  void _resetConnection() {
    _probeGeneration++;
    _probeTimer?.cancel();
    _stabilityTimer?.cancel();
    _candidate = NotificationConnection.unknown;
    _connections.reset();
  }

  void _scheduleProbe() {
    _probeGeneration++;
    _probeTimer?.cancel();
    _stabilityTimer?.cancel();
    if (!_foreground || !_enabled || !_connectionAlerts) return;
    _probeTimer = Timer(const Duration(milliseconds: 350), () {
      _probeTimer = null;
      unawaited(_probeConnection());
    });
  }

  Future<void> _probeConnection() async {
    if (_probing) {
      _probeAgain = true;
      return;
    }
    if (!_foreground || !_enabled || !_connectionAlerts) return;
    if (!ApiService.hasOnlineToken || !ApiService.hasLaptopToken) {
      _resetConnection();
      return;
    }
    _probing = true;
    final generation = _probeGeneration;
    final epoch = ApiService.notificationSessionChanges.value;
    NotificationConnection state;
    try {
      if (!ConnectivityService.instance.phoneNetworkAvailable) {
        state = NotificationConnection.unavailable;
      } else if (!ApiService.isConnected) {
        // No usable carrier was resolved. This does NOT prove the laptop
        // is offline (e.g. Basic cannot use remote). The alert is explicitly
        // about usable access, never the laptop's physical/power state.
        state = ApiService.onlineUnreachable.value
            ? NotificationConnection.unknown
            : NotificationConnection.unavailable;
      } else {
        final result = await ApiService.fetchNotificationConnectionResult();
        if (result.isSuccess) {
          state = NotificationConnection.connected;
        } else if (result.failure?.kind == FailureKind.unreachable) {
          state = NotificationConnection.unavailable;
        } else {
          state = NotificationConnection.blocked;
        }
      }
      if (generation != _probeGeneration ||
          epoch != ApiService.notificationSessionChanges.value ||
          !ApiService.hasOnlineToken || !_foreground) {
        return;
      }
      _considerConnection(state, epoch);
    } catch (_) {
      // TLS/pinning and unexpected failures are not proof of laptop offline.
      _resetConnection();
      AppLog.w('Notifications', 'Connection observation unavailable');
    } finally {
      _probing = false;
      if (_probeAgain) {
        _probeAgain = false;
        _scheduleProbe();
      }
    }
  }

  void _considerConnection(NotificationConnection state, int epoch) {
    if (state == NotificationConnection.unknown ||
        state == NotificationConnection.blocked) {
      _stabilityTimer?.cancel();
      _candidate = state;
      _connections.accept(state);
      return;
    }
    if (_candidate == state && _stabilityTimer?.isActive == true) return;
    _candidate = state;
    _stabilityTimer?.cancel();
    _stabilityTimer = Timer(_stabilityWindow, () {
      if (!_foreground || !_enabled || !_connectionAlerts ||
          !ApiService.hasOnlineToken ||
          epoch != ApiService.notificationSessionChanges.value ||
          _candidate != state) {
        return;
      }
      final transition = _connections.accept(state);
      if (transition == null) return;
      final connected = transition == NotificationConnection.connected;
      _queueShow(connected ? 'Connection established' : 'Connection unavailable',
          connected ? 'My Cloud can access your laptop.'
              : 'My Cloud cannot currently access your laptop.',
          transfer: false, epoch: epoch);
    });
  }

  void _queueShow(String title, String body, {
    required bool transfer, required int epoch, bool test = false,
  }) {
    _delivery = _delivery.then((_) async {
      if (!_ready || !_enabled || !ApiService.hasOnlineToken ||
          epoch != ApiService.notificationSessionChanges.value ||
          (!test && (transfer ? !_transfers : !_connectionAlerts))) {
        return;
      }
      await refreshPermission();
      if (!_allowedByAndroid || !_enabled || !ApiService.hasOnlineToken ||
          epoch != ApiService.notificationSessionChanges.value) {
        return;
      }
      // Bounded tray history; no filename/path/token payload or deep-link.
      final id = test ? 1 : (transfer ? _nextId++ : 2);
      if (_nextId > 119) _nextId = 100;
      await _plugin.show(id, title, body, NotificationDetails(
        android: AndroidNotificationDetails(
          transfer ? 'jcloud_transfers_v1' : 'jcloud_connection_v1',
          transfer ? 'Transfer completion' : 'Laptop connection',
          icon: 'ic_jcloud_notification',
          importance: transfer ? Importance.high : Importance.defaultImportance,
          priority: transfer ? Priority.high : Priority.defaultPriority,
          color: const Color(0xFFFFD60A),
          visibility: NotificationVisibility.private,
          autoCancel: true,
        ),
      ));
    }).catchError((Object error) {
      _error = 'Could not display a notification. Check Android notification settings.';
      AppLog.w('Notifications', 'Notification display failed');
      notifyListeners();
    });
  }

  Future<void> testNotification() async {
    _queueShow('My Cloud notifications', 'Notification test successful.',
        transfer: true, epoch: ApiService.notificationSessionChanges.value,
        test: true);
    await _delivery;
  }

  void _queueCancel() {
    _delivery = _delivery.then((_) async {
      if (_ready) await _plugin.cancelAll();
    }).catchError((Object error) {
      AppLog.w('Notifications', 'Notification cleanup unavailable');
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _foreground = true;
      unawaited(refreshPermission());
      _scheduleProbe();
    } else {
      _foreground = false;
      _probeGeneration++;
      _probeTimer?.cancel();
      _stabilityTimer?.cancel();
      // Keep the last confirmed baseline, but never infer what happened
      // while the app was paused. Recheck on resume.
    }
  }
}
