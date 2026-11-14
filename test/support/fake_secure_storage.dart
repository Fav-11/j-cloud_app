// test/support/fake_secure_storage.dart
//
// Test helper that registers a fake in-memory implementation of
// flutter_secure_storage's platform interface so widget tests don't
// hang on the native platform channel.
//
// Usage: call `setUpSecureStorageMock()` once in a test group's
// `setUpAll`, or in `setUp` before any test that exercises code paths
// using FlutterSecureStorage (OnlineService.getToken(),
// LaptopTrust.savePin(), ApiService's own fallback storage).
//
// It lives outside the *_test.dart name pattern on purpose: the Flutter
// test runner collects every test/*_test.dart as a suite, and this file
// is a helper with no main().

import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';

class _FakeSecureStorage extends FlutterSecureStoragePlatform {
  _FakeSecureStorage() : super();

  final Map<String, String> _store = <String, String>{};

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) async {
    return _store[key];
  }

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) async {
    _store[key] = value;
  }

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) async {
    _store.remove(key);
  }

  @override
  Future<void> deleteAll({
    required Map<String, String> options,
  }) async {
    _store.clear();
  }

  @override
  Future<Map<String, String>> readAll({
    required Map<String, String> options,
  }) async {
    return Map.unmodifiable(_store);
  }

  @override
  Future<bool> containsKey({
    required String key,
    required Map<String, String> options,
  }) async {
    return _store.containsKey(key);
  }
}

/// Registers the fake implementation so all `FlutterSecureStorage`
/// instances in the test use in-memory storage instead of the native
/// platform channel.
void setUpSecureStorageMock() {
  FlutterSecureStoragePlatform.instance = _FakeSecureStorage();
}