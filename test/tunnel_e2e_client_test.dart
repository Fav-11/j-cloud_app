import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_cloud_app/services/api_service.dart';
import 'package:my_cloud_app/services/relay_e2e.dart';

/// Tunnel E2E client tests (Cloudflare Quick Tunnel).
///
/// The client is the only place the phone decides whether a body is
/// encrypted. These tests pin the four properties that matter:
///
///   1. a scoped request on the tunnel host goes out as ciphertext in
///      the relay wire format and the encrypted response is decrypted;
///   2. the online backend is never encrypted, even when the path looks
///      scoped — `/api/v1/devices` exists on both authorities;
///   3. upload stays plaintext (multipart, deliberately out of scope);
///   4. a 2xx plaintext answer on a scoped path is refused (downgrade
///      protection), while plaintext error responses pass through.
void main() {
  final key = Uint8List.fromList(List<int>.generate(32, (i) => i));
  final keyB64 = base64.encode(key);
  const host = 'unit-test.trycloudflare.com';
  const base = 'https://$host';
  const onlineBase = 'https://online.example.test';

  setUp(() {
    ApiService.setTunnelE2eKeyForTesting(keyB64);
    ApiService.setTunnelE2eHostForTesting(host);
  });

  tearDown(() {
    ApiService.setTunnelE2eKeyForTesting(null);
  });

  test('encrypts a scoped request and decrypts the response', () async {
    final requestBody = jsonEncode({'old_path': 'C:/a.txt', 'new_name': 'b.txt'});
    final plaintext = Uint8List.fromList(utf8.encode(requestBody));

    late Uint8List wireBody;
    late String marker;

    final inner = MockClient((request) async {
      marker = request.headers['X-JCloud-E2E'] ?? '';
      wireBody = request.bodyBytes;

      // The laptop must be able to restore exactly the original JSON.
      final decrypted = RelayE2e.decrypt(key, request.bodyBytes);
      expect(jsonDecode(utf8.decode(decrypted)), jsonDecode(requestBody));

      final payload = Uint8List.fromList(
        utf8.encode(jsonEncode({'ok': true, 'echo': jsonDecode(utf8.decode(decrypted))})),
      );

      return http.Response.bytes(
        RelayE2e.encrypt(key, payload),
        200,
        headers: {
          'content-type': 'application/json',
          'x-jcloud-e2e': 'v1',
        },
      );
    });

    final client = ApiService.tunnelE2eClientForTesting(inner);

    final response = await client.post(
      Uri.parse('$base/api/v1/files/rename'),
      headers: {'Content-Type': 'application/json'},
      body: requestBody,
    );

    expect(marker, 'v1');
    expect(wireBody, isNot(equals(plaintext)));
    expect(wireBody[0], 0x01);
    expect(wireBody.length, greaterThan(plaintext.length));

    expect(response.statusCode, 200);
    expect(jsonDecode(response.body)['echo'], jsonDecode(requestBody));
    expect(response.headers.containsKey('x-jcloud-e2e'), isFalse);
  });

  test('never encrypts requests to another authority', () async {
    late String? marker;
    late Uint8List wireBody;

    final inner = MockClient((request) async {
      marker = request.headers['X-JCloud-E2E'];
      wireBody = request.bodyBytes;

      return http.Response('{"devices":[]}', 200,
          headers: {'content-type': 'application/json'});
    });

    final client = ApiService.tunnelE2eClientForTesting(inner);

    // Same scoped path, different host: this is the key-fetch shape.
    final response = await client.post(
      Uri.parse('$onlineBase/api/v1/files/browse'),
      body: jsonEncode({'directory_path': 'C:/'}),
    );

    expect(marker, isNull);
    expect(utf8.decode(wireBody), jsonEncode({'directory_path': 'C:/'}));
    expect(response.body, '{"devices":[]}');
  });

  test('leaves the multipart upload path untouched', () async {
    late String? marker;
    late Uint8List wireBody;

    final inner = MockClient((request) async {
      marker = request.headers['X-JCloud-E2E'];
      wireBody = request.bodyBytes;

      return http.Response('{"message":"uploaded"}', 200,
          headers: {'content-type': 'application/json'});
    });

    final client = ApiService.tunnelE2eClientForTesting(inner);

    final request = http.MultipartRequest(
      'POST',
      Uri.parse('$base/api/v1/files/upload'),
    )..fields['destination_directory'] = 'C:/data';

    request.files.add(http.MultipartFile.fromBytes(
      'file',
      [1, 2, 3, 4],
      filename: 'a.bin',
    ));

    final streamed = await client.send(request);
    final response = await http.Response.fromStream(streamed);

    expect(marker, isNull);
    expect(response.statusCode, 200);
    expect(wireBody, isNotEmpty);
  });

  test('refuses a plaintext 2xx on a scoped path', () async {
    final inner = MockClient((request) async => http.Response(
          '{"items":[]}',
          200,
          headers: {'content-type': 'application/json'},
        ));

    final client = ApiService.tunnelE2eClientForTesting(inner);

    await expectLater(
      client.get(Uri.parse('$base/api/v1/storage')),
      throwsA(isA<TunnelE2eException>()),
    );
  });

  test('passes plaintext error responses through', () async {
    final inner = MockClient((request) async => http.Response(
          '{"detail":"Premium subscription is required."}',
          403,
          headers: {'content-type': 'application/json'},
        ));

    final client = ApiService.tunnelE2eClientForTesting(inner);

    final response = await client.get(Uri.parse('$base/api/v1/storage'));

    expect(response.statusCode, 403);
    expect(response.body, contains('Premium'));
  });
}
