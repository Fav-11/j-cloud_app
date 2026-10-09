// lib/services/cloud/cloud_save_records.dart
//
// F10 Phase 3. What this phone remembers about the cloud saves it
// started, so they can be shown again after the app is closed:
//   - where each save was going (the laptop does not keep that);
//   - whether the user has already seen how it finished.
//
// Nothing secret is kept here: no tokens and no upload addresses. Only
// the laptop's job id, the cloud's name and the destination label.

import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

class CloudSaveRecord {
  CloudSaveRecord({
    required this.provider,
    required this.label,
    this.seenFinished = false,
  });

  /// 'onedrive' or 'google_drive'.
  final String provider;

  /// e.g. "OneDrive › My files". May be empty.
  final String label;

  /// True once this phone has shown the save's final result.
  bool seenFinished;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'p': provider,
        'l': label,
        's': seenFinished,
      };

  static CloudSaveRecord? fromJson(Object? value) {
    if (value is! Map) return null;
    final provider = value['p'];
    final label = value['l'];
    if (provider is! String || label is! String) return null;
    return CloudSaveRecord(
      provider: provider,
      label: label,
      seenFinished: value['s'] == true,
    );
  }
}

class CloudSaveRecords {
  CloudSaveRecords._();

  static const String _key = 'cloud_save_records';

  /// The laptop lists at most 50 saves; twice that is plenty.
  static const int _max = 100;

  /// Changes run one after another so two writes never overwrite each
  /// other.
  static Future<void> _queue = Future<void>.value();

  /// Every remembered save, oldest first.
  static Future<Map<String, CloudSaveRecord>> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      if (raw == null || raw.isEmpty) return <String, CloudSaveRecord>{};

      final data = jsonDecode(raw);
      if (data is! Map) return <String, CloudSaveRecord>{};

      final out = <String, CloudSaveRecord>{};
      data.forEach((key, value) {
        final record = CloudSaveRecord.fromJson(value);
        if (key is String && record != null) out[key] = record;
      });
      return out;
    } catch (_) {
      return <String, CloudSaveRecord>{};
    }
  }

  static Future<void> _change(
    void Function(Map<String, CloudSaveRecord> records) edit,
  ) {
    final next = _queue.then((_) async {
      try {
        final records = await load();
        edit(records);

        // Keep the newest entries only.
        while (records.length > _max) {
          records.remove(records.keys.first);
        }

        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          _key,
          jsonEncode(
            records.map((key, value) => MapEntry(key, value.toJson())),
          ),
        );
      } catch (_) {
        // Losing a label only means a restored save shows the cloud's
        // name instead of the folder.
      }
    });
    _queue = next;
    return next;
  }

  /// Called once the laptop has accepted a save.
  static Future<void> remember(String jobId, String provider, String label) {
    return _change((records) {
      records.remove(jobId);
      records[jobId] = CloudSaveRecord(provider: provider, label: label);
    });
  }

  /// Called once the laptop has confirmed how a save finished.
  static Future<void> markSeen(String jobId) {
    return _change((records) {
      records[jobId]?.seenFinished = true;
    });
  }

  /// Called when the user disconnects a cloud.
  static Future<void> forgetProvider(String provider) {
    return _change((records) {
      records.removeWhere((_, value) => value.provider == provider);
    });
  }
}
