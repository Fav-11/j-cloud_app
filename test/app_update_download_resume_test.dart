import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_cloud_app/services/app_update_service.dart';

/// Phone half of the drop-resume gap recorded in APP_UPDATE_ROLLOUT.md
/// §4: a dropped 69 MB APK download must continue from the bytes
/// already on disk instead of restarting.
///
/// The rules are the ones ApiService.downloadFileStreamed proved for the
/// laptop path (RELAY_DOWNLOAD_STABILITY_FIX_DESIGN.md §4.3): bytes on
/// disk are the resume offset, a continuation must be a 206 that starts
/// exactly at that offset, and a 200 on a continuation means the Range
/// was ignored or the file changed, so the partial is truncated and the
/// transfer restarts from zero.
///
/// Runs the default downloader against a real local HttpServer; no
/// network, relay or GitHub call happens here.
void main() {
  late HttpServer server;
  late Directory tempDir;
  late List<int> payload;
  late List<HttpRequest> requests;
  late List<String?> seenRanges;

  /// Per-test behaviour, installed in each test body.
  late Future<void> Function(HttpRequest) handler;

  setUp(() async {
    payload = List<int>.generate(256 * 1024 + 517, (i) => i % 251);
    requests = [];
    seenRanges = [];
    tempDir = await Directory.systemTemp.createTemp('app_update_resume_test_');

    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);

    server.listen((request) async {
      requests.add(request);
      seenRanges.add(request.headers.value(HttpHeaders.rangeHeader));
      try {
        await handler(request);
      } catch (_) {
        // A truncated response (the simulated drop) makes dart:io throw
        // when the handler closes below the declared Content-Length;
        // that is the point of respondDrop.
      }
    });
  });

  tearDown(() async {
    await server.close(force: true);
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  // ------------------------------------------------------------ helpers

  int startOf(String range) =>
      int.parse(range.substring('bytes='.length).replaceAll('-', ''));

  /// 200 with the full Content-Length and a body that dies after
  /// [dropAfter]. The clean close leaves the body shorter than
  /// Content-Length, so the client's stream fails mid-body.
  Future<void> respondDrop(HttpRequest req, int dropAfter) async {
    final res = req.response;
    res.statusCode = 200;
    res.headers.set(HttpHeaders.contentLengthHeader, payload.length);
    res.headers.set(HttpHeaders.contentTypeHeader, 'application/octet-stream');
    res.add(payload.sublist(0, dropAfter));
    await res.close();
  }

  Future<void> respondFull(HttpRequest req) async {
    final res = req.response;
    res.statusCode = 200;
    res.headers.set(HttpHeaders.contentLengthHeader, payload.length);
    res.headers.set(HttpHeaders.contentTypeHeader, 'application/octet-stream');
    res.add(payload);
    await res.close();
  }

  /// 206 continuation starting at [start].
  Future<void> respond206(HttpRequest req, int start,
      {int? reportedStart}) async {
    final res = req.response;
    res.statusCode = 206;
    res.headers.set(
      HttpHeaders.contentRangeHeader,
      'bytes ${reportedStart ?? start}-${payload.length - 1}/${payload.length}',
    );
    res.headers.set(HttpHeaders.contentLengthHeader, payload.length - start);
    res.headers.set(HttpHeaders.contentTypeHeader, 'application/octet-stream');
    res.add(payload.sublist(start));
    await res.close();
  }

  /// 206 continuation whose body dies after [serveUntil] (truncated below
  /// the advertised Content-Length).
  Future<void> respond206Drop(HttpRequest req, int start, int serveUntil) async {
    final res = req.response;
    res.statusCode = 206;
    res.headers.set(
      HttpHeaders.contentRangeHeader,
      'bytes $start-${payload.length - 1}/${payload.length}',
    );
    res.headers.set(HttpHeaders.contentLengthHeader, payload.length - start);
    res.headers.set(HttpHeaders.contentTypeHeader, 'application/octet-stream');
    res.add(payload.sublist(start, serveUntil));
    await res.close();
  }

  Future<void> downloadTo(String destinationPath,
      {CancelToken? cancelToken}) async {
    await downloadUpdateFile(
      url: 'http://127.0.0.1:${server.port}/app-release.apk',
      destinationPath: destinationPath,
      onProgress: (_, __) {},
      cancelToken: cancelToken ?? CancelToken(),
    );
  }

  // -------------------------------------------------------------- tests

  test('mid-body drop continues with Range instead of restarting', () async {
    const dropAt = 60000;
    final progress = <int>[];

    handler = (req) async {
      final range = req.headers.value(HttpHeaders.rangeHeader);
      if (range == null) {
        await respondDrop(req, dropAt);
      } else {
        await respond206(req, startOf(range));
      }
    };

    final savePath = '${tempDir.path}${Platform.pathSeparator}jcloud-update-2.apk';
    await downloadUpdateFile(
      url: 'http://127.0.0.1:${server.port}/app-release.apk',
      destinationPath: savePath,
      onProgress: (received, total) {
        progress.add(received);
        expect(total, payload.length);
      },
      cancelToken: CancelToken(),
    );

    expect(await File(savePath).readAsBytes(), payload);
    expect(requests.length, 2);
    expect(seenRanges[0], isNull);
    expect(seenRanges[1], 'bytes=$dropAt-');
    // Progress resumed from the partial: it never went back to zero
    // after the first attempt, and ended on the manifest size.
    expect(progress.first, 0);
    expect(progress.last, payload.length);
    expect(progress.where((received) => received == dropAt).isNotEmpty, isTrue);
  });

  test('a partial left on disk is the resume offset before any request',
      () async {
    const dropAt = 60000;
    final partialPath =
        '${tempDir.path}${Platform.pathSeparator}jcloud-update-2.apk';
    await File(partialPath).writeAsBytes(payload.sublist(0, dropAt));

    handler = (req) async {
      final range = req.headers.value(HttpHeaders.rangeHeader);
      if (range == null) {
        await respondFull(req);
      } else {
        await respond206(req, startOf(range));
      }
    };

    await downloadTo(partialPath);

    expect(await File(partialPath).readAsBytes(), payload);
    expect(requests.length, 1);
    expect(seenRanges[0], 'bytes=$dropAt-');
  });

  test('a 200 on a continuation truncates the partial and restarts',
      () async {
    const dropAt = 60000;
    final partialPath =
        '${tempDir.path}${Platform.pathSeparator}jcloud-update-2.apk';
    await File(partialPath).writeAsBytes(payload.sublist(0, dropAt));

    handler = respondFull;

    await downloadTo(partialPath);

    expect(await File(partialPath).readAsBytes(), payload);
    expect(requests.length, 1);
    expect(seenRanges[0], 'bytes=$dropAt-');
  });

  test('a 206 that starts at the wrong offset restarts from zero', () async {
    const dropAt = 60000;
    final partialPath =
        '${tempDir.path}${Platform.pathSeparator}jcloud-update-2.apk';
    await File(partialPath).writeAsBytes(payload.sublist(0, dropAt));

    handler = (req) async {
      final range = req.headers.value(HttpHeaders.rangeHeader);
      if (range == null) {
        await respondFull(req);
      } else {
        // Lies about where the body starts.
        await respond206(req, startOf(range), reportedStart: 0);
      }
    };

    await downloadTo(partialPath);

    expect(await File(partialPath).readAsBytes(), payload);
    expect(requests.length, 2);
    expect(seenRanges[0], 'bytes=$dropAt-');
    expect(seenRanges[1], isNull, reason: 'the restart must drop the Range');
  });

  test('a dropped continuation keeps its partial for the next attempt',
      () async {
    const dropAt = 60000;
    const dropAgainAt = 90000;
    final partialPath =
        '${tempDir.path}${Platform.pathSeparator}jcloud-update-2.apk';

    handler = (req) async {
      final range = req.headers.value(HttpHeaders.rangeHeader);
      if (range == null) {
        await respondDrop(req, dropAt);
      } else if (requests.length == 2) {
        await respond206Drop(req, startOf(range), dropAgainAt);
      } else {
        await respond206(req, startOf(range));
      }
    };

    await downloadTo(partialPath);

    expect(await File(partialPath).readAsBytes(), payload);
    expect(requests.length, 3);
    expect(seenRanges[1], 'bytes=$dropAt-');
    expect(seenRanges[2], 'bytes=$dropAgainAt-');
  });

  test('never-progressing drops fail instead of looping forever', () async {
    const dropAt = 60000;
    final partialPath =
        '${tempDir.path}${Platform.pathSeparator}jcloud-update-2.apk';

    handler = (req) async {
      final range = req.headers.value(HttpHeaders.rangeHeader);
      if (range == null) {
        await respondDrop(req, dropAt);
      } else {
        await respond206Drop(req, startOf(range), startOf(range));
      }
    };

    Object? error;
    try {
      await downloadTo(partialPath);
    } catch (e) {
      error = e;
    }

    expect(error, isNotNull);
    expect(error.toString(), contains('could not be completed'));
    // The partial still on disk is the resume point for the next try.
    expect(await File(partialPath).length(), dropAt);
    expect(requests.length, greaterThan(1));
  });
}