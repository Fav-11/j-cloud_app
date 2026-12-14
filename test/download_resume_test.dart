import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_cloud_app/models/api_result.dart';
import 'package:my_cloud_app/services/api_service.dart';

/// Phone half of B2 (RELAY_DOWNLOAD_STABILITY_FIX_DESIGN.md §4.3):
/// downloadFileStreamed must track the received offset and the resume
/// token, retry with `Range: bytes=<received>-` plus
/// `X-JCloud-Download-Token` after a mid-body drop, and honour a 403
/// download_session_invalid by restarting from zero.
///
/// Runs against a real local HttpServer; ApiService's base URL and
/// resolution step are pinned through the visibleForTesting seams, so
/// no real discovery/relay/network happens.
void main() {
  late HttpServer server;
  late Directory tempDir;
  late List<int> payload;
  late List<HttpRequest> requests;
  late List<String?> seenRanges;
  late List<String?> seenTokens;

  /// Per-test behaviour, installed in each test body.
  late Future<void> Function(HttpRequest) handler;

  setUp(() async {
    payload = List<int>.generate(64 * 1024 + 517, (i) => i % 251);
    requests = [];
    seenRanges = [];
    seenTokens = [];
    tempDir = await Directory.systemTemp.createTemp('download_resume_test_');

    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    ApiService.setBaseUrlForTesting('http://127.0.0.1:${server.port}');
    ApiService.resolveActiveUrlForTesting = () async => true;

    server.listen((request) async {
      requests.add(request);
      seenRanges.add(request.headers.value(HttpHeaders.rangeHeader));
      seenTokens.add(request.headers.value('x-jcloud-download-token'));
      try {
        await handler(request);
      } catch (_) {
        // A truncated response (the simulated drop) makes dart:io throw
        // when the handler closes below Content-Length; that is expected.
      }
    });
  });

  tearDown(() async {
    ApiService.resolveActiveUrlForTesting = null;
    ApiService.setBaseUrlForTesting(null);
    ApiService.downloadStallTimeout = const Duration(seconds: 45);
    await server.close(force: true);
    await tempDir.delete(recursive: true);
  });

  // ------------------------------------------------------------ helpers

  /// 200 with the full Content-Length, the resume token, and a body that
  /// dies after [dropAfter] bytes. The clean close still leaves the body
  /// shorter than Content-Length, so the client's stream errors mid-body.
  Future<void> respondDrop(HttpRequest req, int dropAfter,
      {String token = 'tok-1'}) async {
    final res = req.response;
    res.statusCode = 200;
    res.headers.set(HttpHeaders.contentLengthHeader, payload.length);
    res.headers.set(HttpHeaders.contentTypeHeader, 'application/octet-stream');
    res.headers.set('x-jcloud-download-token', token);
    res.add(payload.sublist(0, dropAfter));
    await res.close();
  }

  /// Full 200 body, clean close.
  Future<void> respondFull(HttpRequest req, {String token = 'tok-2'}) async {
    final res = req.response;
    res.statusCode = 200;
    res.headers.set(HttpHeaders.contentLengthHeader, payload.length);
    res.headers.set(HttpHeaders.contentTypeHeader, 'application/octet-stream');
    res.headers.set('x-jcloud-download-token', token);
    res.add(payload);
    await res.close();
  }

  /// 206 continuation starting at [start], with a rotated token.
  Future<void> respond206(HttpRequest req, int start,
      {String token = 'tok-2', int? rangeStartOverride}) async {
    final res = req.response;
    final reportedStart = rangeStartOverride ?? start;
    res.statusCode = 206;
    res.headers.set(HttpHeaders.contentRangeHeader,
        'bytes $reportedStart-${payload.length - 1}/${payload.length}');
    res.headers.set(
        HttpHeaders.contentLengthHeader, payload.length - start);
    res.headers.set(HttpHeaders.contentTypeHeader, 'application/octet-stream');
    res.headers.set('x-jcloud-download-token', token);
    res.add(payload.sublist(start));
    await res.close();
  }

  /// 206 continuation starting at [start] whose body dies after
  /// [serveUntil] (truncated below the advertised Content-Length).
  Future<void> respond206Drop(HttpRequest req, int start, int serveUntil,
      {required String token}) async {
    final res = req.response;
    res.statusCode = 206;
    res.headers.set(HttpHeaders.contentRangeHeader,
        'bytes $start-${payload.length - 1}/${payload.length}');
    res.headers.set(HttpHeaders.contentLengthHeader, payload.length - start);
    res.headers.set(HttpHeaders.contentTypeHeader, 'application/octet-stream');
    res.headers.set('x-jcloud-download-token', token);
    res.add(payload.sublist(start, serveUntil));
    await res.close();
  }

  Future<void> respond403Invalid(HttpRequest req) async {
    final res = req.response;
    final body = utf8.encode(jsonEncode({
      'code': 'download_session_invalid',
      'detail': 'This download cannot be resumed. Start it again.',
    }));
    res.statusCode = 403;
    res.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
    res.headers.set(HttpHeaders.contentLengthHeader, body.length);
    res.add(body);
    await res.close();
  }

  Future<void> respond404(HttpRequest req) async {
    final res = req.response;
    final body = utf8.encode(jsonEncode({'detail': 'File not found.'}));
    res.statusCode = 404;
    res.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
    res.headers.set(HttpHeaders.contentLengthHeader, body.length);
    res.add(body);
    await res.close();
  }

  int startOf(String range) =>
      int.parse(range.substring('bytes='.length).replaceAll('-', ''));

  // -------------------------------------------------------------- tests

  test('mid-body drop: retries with Range + token and appends to the file',
      () async {
    const dropAt = 20000;

    handler = (req) async {
      final range = req.headers.value(HttpHeaders.rangeHeader);
      if (range == null) {
        await respondDrop(req, dropAt, token: 'tok-1');
      } else {
        await respond206(req, startOf(range), token: 'tok-2');
      }
    };

    final savePath = '${tempDir.path}/file.bin';
    final file = await ApiService.downloadFileStreamed(
      filePath: '/laptop/file.bin',
      savePath: savePath,
    );

    expect(file, isNotNull);
    expect(await file!.readAsBytes(), payload);
    expect(requests.length, 2);
    expect(seenRanges[0], isNull);
    expect(seenRanges[1], 'bytes=$dropAt-');
    expect(seenTokens[1], 'tok-1');
  });

  test('403 download_session_invalid: restarts from zero exactly once',
      () async {
    const dropAt = 20000;

    handler = (req) async {
      final range = req.headers.value(HttpHeaders.rangeHeader);
      if (range == null) {
        if (requests.length == 1) {
          await respondDrop(req, dropAt, token: 'tok-1');
        } else {
          await respondFull(req, token: 'tok-2');
        }
      } else {
        await respond403Invalid(req);
      }
    };

    final savePath = '${tempDir.path}/file.bin';
    final file = await ApiService.downloadFileStreamed(
      filePath: '/laptop/file.bin',
      savePath: savePath,
    );

    expect(file, isNotNull);
    expect(await file!.readAsBytes(), payload);
    expect(requests.length, 3);
    expect(seenRanges[1], 'bytes=$dropAt-');
    expect(seenRanges[2], isNull, reason: 'restart must drop the Range');
    expect(seenTokens[2], isNull, reason: 'restart must drop the token');
  });

  test('206 with a Content-Range that does not match the offset: restarts from zero',
      () async {
    const dropAt = 20000;

    handler = (req) async {
      final range = req.headers.value(HttpHeaders.rangeHeader);
      if (range == null) {
        if (requests.length == 1) {
          await respondDrop(req, dropAt, token: 'tok-1');
        } else {
          await respondFull(req, token: 'tok-3');
        }
      } else {
        // Lies about where the body starts.
        await respond206(req, startOf(range),
            rangeStartOverride: 0, token: 'tok-2');
      }
    };

    final savePath = '${tempDir.path}/file.bin';
    final file = await ApiService.downloadFileStreamed(
      filePath: '/laptop/file.bin',
      savePath: savePath,
    );

    expect(file, isNotNull);
    expect(await file!.readAsBytes(), payload);
    expect(requests.length, 3);
    expect(seenRanges[2], isNull);
  });

  test('two consecutive drops: each continuation sends the token rotated by the previous 206',
      () async {
    const firstDrop = 20000;
    const secondDrop = 40000;

    handler = (req) async {
      final range = req.headers.value(HttpHeaders.rangeHeader);
      if (range == null) {
        await respondDrop(req, firstDrop, token: 'tok-1');
      } else {
        final start = startOf(range);
        if (start == firstDrop) {
          await respond206Drop(req, start, secondDrop, token: 'tok-2');
        } else {
          await respond206(req, start, token: 'tok-3');
        }
      }
    };

    final savePath = '${tempDir.path}/file.bin';
    final file = await ApiService.downloadFileStreamed(
      filePath: '/laptop/file.bin',
      savePath: savePath,
    );

    expect(file, isNotNull);
    expect(await file!.readAsBytes(), payload);
    expect(requests.length, 3);
    expect(seenRanges[1], 'bytes=$firstDrop-');
    expect(seenTokens[1], 'tok-1');
    expect(seenRanges[2], 'bytes=$secondDrop-');
    expect(seenTokens[2], 'tok-2', reason: 'must send the rotated token');
  });

  test('progress resets the budget: repeated mid-body drops still finish',
      () async {
    // 20 KB per attempt over a 200 KB body needs 11 sessions. The old
    // flat cap of 5 attempts could never finish a file this size.
    payload = List<int>.generate(200 * 1024 + 517, (i) => i % 251);
    const step = 20000;

    handler = (req) async {
      final range = req.headers.value(HttpHeaders.rangeHeader);
      if (range == null) {
        await respondDrop(req, step, token: 'tok-1');
      } else {
        final start = startOf(range);
        final serveUntil =
            start + step > payload.length ? payload.length : start + step;
        await respond206Drop(req, start, serveUntil, token: 'tok-2');
      }
    };

    final savePath = '${tempDir.path}/file.bin';
    final file = await ApiService.downloadFileStreamed(
      filePath: '/laptop/file.bin',
      savePath: savePath,
    );

    expect(file, isNotNull);
    expect(await file!.readAsBytes(), payload);
    expect(requests.length, greaterThan(5),
        reason: 'an attempt that advanced the offset must not be charged');
    expect(seenRanges.sublist(1), everyElement(startsWith('bytes=')));
  });

  test('no-progress cap: a server that never advances the offset stops after 5 attempts',
      () async {
    ApiFailure? failure;

    // Every response is a 200 that ignores Range and dies before any
    // byte reaches the client, so no attempt advances the offset and
    // five consecutive attempts exhaust the budget.
    handler = (req) async {
      await respondDrop(req, 1, token: 'tok-1');
    };

    final savePath = '${tempDir.path}/file.bin';
    final file = await ApiService.downloadFileStreamed(
      filePath: '/laptop/file.bin',
      savePath: savePath,
      onFailure: (f) => failure = f,
    );

    expect(file, isNull);
    expect(failure, isNotNull);
    expect(requests.length, 5,
        reason: 'five consecutive attempts with no progress exhaust it');
  });

  test('a stalled body is abandoned and resumed instead of hanging', () async {
    ApiService.downloadStallTimeout = const Duration(milliseconds: 250);
    const dropAt = 20000;

    handler = (req) async {
      final range = req.headers.value(HttpHeaders.rangeHeader);
      if (range == null) {
        final res = req.response;
        res.statusCode = 200;
        res.headers.set(HttpHeaders.contentLengthHeader, payload.length);
        res.headers.set('x-jcloud-download-token', 'tok-1');
        res.add(payload.sublist(0, dropAt));
        await res.flush();
        // Never close and never send the rest: a half-open relay leg.
        await Future<void>.delayed(const Duration(seconds: 5));
      } else {
        await respond206(req, startOf(range), token: 'tok-2');
      }
    };

    final savePath = '${tempDir.path}/file.bin';
    final file = await ApiService.downloadFileStreamed(
      filePath: '/laptop/file.bin',
      savePath: savePath,
    );

    expect(file, isNotNull);
    expect(await file!.readAsBytes(), payload);
    expect(requests.length, 2);
    expect(seenRanges[1], 'bytes=$dropAt-');
  });

  test('a plain refusal (404) fails once without any retry', () async {
    ApiFailure? failure;

    handler = respond404;

    final savePath = '${tempDir.path}/file.bin';
    final file = await ApiService.downloadFileStreamed(
      filePath: '/laptop/missing.bin',
      savePath: savePath,
      onFailure: (f) => failure = f,
    );

    expect(file, isNull);
    expect(failure, isNotNull);
    expect(failure!.statusCode, 404);
    expect(requests.length, 1);
  });
}
