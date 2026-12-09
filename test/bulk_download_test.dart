// bulk_download_test.dart
//
// Pure contract for the F8 bulk download: the one-line summary the
// user sees after a batch, and the save-path disambiguation that stops
// two selected files with the same name from overwriting each other.
import 'package:flutter_test/flutter_test.dart';

import 'package:my_cloud_app/services/transfer_manager.dart';

BulkDownloadItem _item(String name) {
  return BulkDownloadItem(
    filePath: '/source/$name',
    fileName: name,
    savePath: '/tmp/$name',
  );
}

BulkDownloadSummary _summary({
  required int requested,
  required int completed,
  int cancelled = 0,
  List<BulkDownloadItem> failedItems = const <BulkDownloadItem>[],
}) {
  return BulkDownloadSummary(
    requested: requested,
    completed: completed,
    cancelled: cancelled,
    failedItems: failedItems,
  );
}

void main() {
  group('BulkDownloadSummary.message', () {
    test('all files completed', () {
      expect(
        _summary(requested: 3, completed: 3).message,
        'Downloaded 3 files.',
      );
    });

    test('one file completed uses the singular', () {
      expect(
        _summary(requested: 1, completed: 1).message,
        'Downloaded 1 file.',
      );
    });

    test('a partial batch names up to three failures', () {
      expect(
        _summary(
          requested: 5,
          completed: 3,
          failedItems: [_item('a.pdf'), _item('b.pdf')],
        ).message,
        'Downloaded 3 of 5. Failed: a.pdf, b.pdf.',
      );
    });

    test('more than three failures are counted, not listed', () {
      expect(
        _summary(
          requested: 6,
          completed: 1,
          failedItems: [
            _item('a'),
            _item('b'),
            _item('c'),
            _item('d'),
            _item('e'),
          ],
        ).message,
        'Downloaded 1 of 6. Failed: a, b, c and 2 more.',
      );
    });

    test('cancellation is reported separately from failure', () {
      expect(
        _summary(requested: 5, completed: 4, cancelled: 1).message,
        'Downloaded 4 of 5 (1 cancelled).',
      );
    });

    test('an empty batch says so', () {
      expect(
        _summary(requested: 0, completed: 0).message,
        'Nothing to download.',
      );
    });

    test('failed items stay whole for the Retry failed action', () {
      final summary = _summary(
        requested: 4,
        completed: 2,
        failedItems: [_item('a.pdf'), _item('b.pdf')],
      );

      expect(summary.failed, 2);
      expect(summary.failedNames, ['a.pdf', 'b.pdf']);
      // Retry needs the source path and destination, not just a name.
      expect(summary.failedItems.first.filePath, '/source/a.pdf');
      expect(summary.failedItems.first.savePath, '/tmp/a.pdf');
    });
  });

  group('buildBulkDownloadPaths', () {
    test('duplicate names get a numeric suffix before the extension', () {
      expect(
        buildBulkDownloadPaths(
          '/tmp',
          ['report.pdf', 'report.pdf', 'report.pdf'],
        ),
        [
          '/tmp/report.pdf',
          '/tmp/report (2).pdf',
          '/tmp/report (3).pdf',
        ],
      );
    });

    test('a name without an extension keeps the suffix at the end', () {
      expect(
        buildBulkDownloadPaths('/tmp', ['notes', 'notes']),
        ['/tmp/notes', '/tmp/notes (2)'],
      );
    });

    test('distinct names are untouched', () {
      expect(
        buildBulkDownloadPaths('/tmp', ['a.txt', 'b.txt']),
        ['/tmp/a.txt', '/tmp/b.txt'],
      );
    });
  });
}
