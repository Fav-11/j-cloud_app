import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_cloud_app/screens/settings_tab.dart';
import 'package:my_cloud_app/services/transfer_history_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _seedHistory(String accountId, String fileName) async {
  final prefs = await SharedPreferences.getInstance();
  final timestamp = DateTime(2026, 11, 19).millisecondsSinceEpoch;

  await prefs.setString(
    'transfer_history_v1_${accountId}_2026_11',
    jsonEncode(<Map<String, dynamic>>[
      <String, dynamic>{
        'i': 'task:$fileName',
        'f': fileName,
        'st': 'completed',
        'ra': timestamp,
        'fa': timestamp,
      },
    ]),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await _seedHistory('deleted-account', 'delete.pdf');
    await _seedHistory('other-account', 'keep.pdf');
  });

  test('successful deletion clears the deleted account history', () async {
    String? accountId = 'deleted-account';

    final deleted = await deleteAccountAndClearTransferHistory(
      getAccountId: () async => accountId,
      deleteAccount: () async {
        accountId = null;
        return true;
      },
    );

    expect(deleted, isTrue);
    expect(
      await TransferHistoryStore.instance.load(accountId: 'deleted-account'),
      isEmpty,
    );
  });

  test('successful deletion leaves another account history untouched',
      () async {
    final deleted = await deleteAccountAndClearTransferHistory(
      getAccountId: () async => 'deleted-account',
      deleteAccount: () async => true,
    );

    expect(deleted, isTrue);
    final otherHistory = await TransferHistoryStore.instance.load(
      accountId: 'other-account',
    );
    expect(otherHistory, hasLength(1));
    expect(otherHistory.single.fileName, 'keep.pdf');
  });

  test('history cleanup failure still reports deletion success', () async {
    String? clearedAccountId;

    final deleted = await deleteAccountAndClearTransferHistory(
      getAccountId: () async => 'deleted-account',
      deleteAccount: () async => true,
      clearHistory: (accountId) async {
        clearedAccountId = accountId;
        throw StateError('storage unavailable');
      },
    );

    expect(deleted, isTrue);
    expect(clearedAccountId, 'deleted-account');
  });
}
