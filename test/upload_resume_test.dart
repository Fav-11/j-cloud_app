import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_cloud_app/services/api_service.dart';

/// Phone half of U1-plain (RELAY_UPLOAD_RESUME_REPORT.md): uploads at or
/// above the resumable threshold must use the session flow — open a
/// session, stream raw bytes with the token, and after a dropped PUT ask
/// the laptop how many bytes it durably holds before continuing from that
/// offset. A 403 upload_session_invalid restarts from zero once, and a
/// small file keeps the one-shot multipart request.
///
/// Runs against a real local HttpServer; ApiService's base URL and
/// resolution step are pinned through the visibleForTesting seams, so no
/// real discovery/relay/network happens.
void main() {
  late HttpServer server;
  late Directory tempDir;
  late List<int> payload;
  late List<String> methods;
  late List<String> paths;
  late List<String?> tokens;
  late Future<void> Function(HttpRequest) handler;

  setUp(() async {
    // Above ApiService._resumableUploadThresholdBytes (8 MB).
    payload = List<int>.generate(8 * 1024 * 1024 + 517, (i) => i % 251);
    methods = [];
    paths = [];
    tokens = [];
    tempDir = await Directory.systemTemp.createTemp('upload_resume_test_');

    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    ApiService.setBaseUrlForTesting('http://127.0.0.1:${server.port}');
    ApiService.resolveActiveUrlForTesting = () async => true;

    server.listen((request) async {
      methods.add(request.method);
      paths.add(request.uri.path);
      tokens.add(request.headers.value('x-jcloud-upload-token'));
      try {
        await handler(request);
      } catch (_) {
        // A destroyed socket (the simulated drop) makes dart:io throw
        // here; that is expected.
      }
    });
  });

  tearDown(() async {
    ApiService.resolveActiveUrlForTesting = null;
    ApiService.setBaseUrlForTesting(null);
    await server.close(force: true);
    await tempDir.delete(recursive: true);
  });

  // ------------------------------------------------------------ helpers

  void json(HttpRequest req, Object body, {int status = 200}) {
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(body));
    req.response.close();
  }

  Future<void> drain(HttpRequest req) async {
    await for (final _ in req) {}
  }

  Future<File> writeFile(String name, List<int> bytes) async {
    final file = File('${tempDir.path}/$name');
    await file.writeAsBytes(bytes);
    return file;
  }

  // ------------------------------------------------------------- tests

  test('a large upload resumes from the durable offset after a dropped PUT',
      () async {
    final file = await writeFile('big.bin', payload);

    var putCount = 0;
    var durableBytes = 0;
    var probeCount = 0;
    String currentToken = 'tok-1';

    handler = (req) async {
      final path = req.uri.path;

      if (req.method == 'POST' && path == '/api/v1/files/upload/session') {
        await drain(req);
        json(req, {'token': 'tok-1', 'offset': 0, 'size': payload.length});
        return;
      }

      if (req.method == 'GET' && path == '/api/v1/files/upload/session') {
        probeCount++;
        currentToken = 'tok-${probeCount + 1}';
        json(req, {
          'token': currentToken,
          'offset': durableBytes,
          'size': payload.length,
        });
        return;
      }

      if (req.method == 'PUT' && path == '/api/v1/files/upload/session') {
        putCount++;
        await for (final chunk in req) {
          durableBytes += chunk.length;
          if (putCount == 1 && durableBytes >= 24 * 1024) {
            // First PUT: kill the socket mid-body, like a relay session
            // close would.
            final socket = await req.response.detachSocket(
              writeHeaders: false,
            );
            socket.destroy();
            return;
          }
        }
        // Second PUT: the laptop now holds every byte and commits.
        expect(durableBytes, payload.length);
        json(req, {
          'status': 'success',
          'message': 'File uploaded successfully.',
        });
        return;
      }

      req.response.statusCode = 404;
      req.response.close();
    };

    var lastProgress = 0.0;
    final result = await ApiService.uploadFileTyped(
      file: file,
      onProgress: (value) => lastProgress = value,
    );

    expect(result.success, isTrue, reason: result.message);
    expect(putCount, 2);
    expect(probeCount, 1);
    expect(lastProgress, 1.0);

    // Session, first PUT with tok-1, probe with tok-1, second PUT with
    // the rotated tok-2 — resume never restarts from zero.
    expect(paths, [
      '/api/v1/files/upload/session',
      '/api/v1/files/upload/session',
      '/api/v1/files/upload/session',
      '/api/v1/files/upload/session',
    ]);
    expect(methods, ['POST', 'PUT', 'GET', 'PUT']);
    expect(tokens, [null, 'tok-1', 'tok-1', 'tok-2']);
  });

  test('a large upload survives more than five relay drops', () async {
    final file = await writeFile('many.bin', payload);

    var durableBytes = 0;
    var puts = 0;

    handler = (req) async {
      final path = req.uri.path;

      if (req.method == 'POST' && path == '/api/v1/files/upload/session') {
        await drain(req);
        json(req, {'token': 'tok-1', 'offset': 0, 'size': payload.length});
        return;
      }

      if (req.method == 'GET' && path == '/api/v1/files/upload/session') {
        json(req, {
          'token': 'tok-1',
          'offset': durableBytes,
          'size': payload.length,
        });
        return;
      }

      if (req.method == 'PUT' && path == '/api/v1/files/upload/session') {
        puts++;
        var receivedThisPut = 0;
        await for (final chunk in req) {
          durableBytes += chunk.length;
          receivedThisPut += chunk.length;
          // Drop every 1 MiB, like a relay session closing mid-body.
          if (receivedThisPut >= 1024 * 1024 && durableBytes < payload.length) {
            final socket = await req.response.detachSocket(
              writeHeaders: false,
            );
            socket.destroy();
            return;
          }
        }
        json(req, {
          'status': 'success',
          'message': 'File uploaded successfully.',
        });
        return;
      }

      req.response.statusCode = 404;
      req.response.close();
    };

    final result = await ApiService.uploadFileTyped(file: file);

    expect(result.success, isTrue, reason: result.message);
    expect(puts, greaterThan(5),
        reason: 'the old flat cap of 5 attempts could not finish this');
  });

  test('an invalid session token restarts from zero exactly once', () async {
    final file = await writeFile('restart.bin', payload);

    var creates = 0;
    var puts = 0;

    handler = (req) async {
      final path = req.uri.path;

      if (req.method == 'POST' && path == '/api/v1/files/upload/session') {
        creates++;
        await drain(req);
        json(req, {
          'token': 'session-$creates',
          'offset': 0,
          'size': payload.length,
        });
        return;
      }

      if (req.method == 'PUT' && path == '/api/v1/files/upload/session') {
        puts++;
        await drain(req);
        if (puts == 1) {
          json(req, {'code': 'upload_session_invalid'}, status: 403);
          return;
        }
        json(req, {
          'status': 'success',
          'message': 'File uploaded successfully.',
        });
        return;
      }

      req.response.statusCode = 404;
      req.response.close();
    };

    final result = await ApiService.uploadFileTyped(file: file);

    expect(result.success, isTrue, reason: result.message);
    expect(creates, 2, reason: 'one restart from zero, no more');
    expect(puts, 2);
  });

  test('a small file still uses the one-shot multipart upload', () async {
    final file = await writeFile('small.bin', List<int>.generate(1024, (i) => i));

    handler = (req) async {
      if (req.method == 'POST' && req.uri.path == '/api/v1/files/upload') {
        await drain(req);
        json(req, {
          'status': 'success',
          'message': 'File uploaded successfully.',
        });
        return;
      }

      req.response.statusCode = 404;
      req.response.close();
    };

    final result = await ApiService.uploadFileTyped(file: file);

    expect(result.success, isTrue, reason: result.message);
    expect(methods, ['POST']);
    expect(paths, ['/api/v1/files/upload']);
  });
}
