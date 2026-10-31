import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_cloud_app/services/relay_e2e.dart';

/// E2E tunnel cipher tests (relay security fix #1).
///
/// The laptop uses relay_client.py: e2e_encrypt / e2e_decrypt. Both
/// implementations must speak an identical wire format, so the vectors
/// below were fixed-nonce AES-256-GCM generated on the Python side and
/// are consumed by test_relay_e2e_cipher.py as well.
void main() {
  final key = Uint8List.fromList(List.generate(32, (i) => i));
  final nonce = Uint8List.fromList(List.filled(12, 0x22));

  // Python: AESGCM(key).encrypt(nonce, pt1, None)
  final pt1 = utf8.encode('J-Cloud relay e2e cross-language vector hello');

  Uint8List wireFrom(Uint8List nonce, Uint8List ct) {
    final out = BytesBuilder();
    out.addByte(0x01);
    out.add(nonce);
    out.add(ct);
    return out.toBytes();
  }

  test('encrypt matches the Python golden vector byte-for-byte', () {
    final ct1 = base64.decode(
      'Nzl9qgGF/jr1+OPL9tmHT6NGBH9096aaypNKzf3I1g7tqn1FaBTQcdVX+u1BCDL'
      'bSt2TJnI17zAXdJnlUA==',
    );

    final wire = RelayE2e.encryptWithNonce(key, Uint8List.fromList(pt1), nonce);

    expect(wire, equals(wireFrom(nonce, ct1)));
  });

  test('decrypts a Python-produced wire payload', () {
    final ct1 = base64.decode(
      'Nzl9qgGF/jr1+OPL9tmHT6NGBH9096aaypNKzf3I1g7tqn1FaBTQcdVX+u1BCDL'
      'bSt2TJnI17zAXdJnlUA==',
    );

    final plaintext = RelayE2e.decrypt(key, wireFrom(nonce, ct1));

    expect(plaintext, equals(pt1));
  });

  test('random-nonce roundtrip at the max mux chunk size', () {
    // 60000-byte chunk + 29 bytes of E2E overhead must still fit the
    // u16 mux envelope length field.
    final plaintext = Uint8List.fromList(
      List.generate(60000, (i) => (i * 7 + 13) & 0xFF),
    );

    final wire = RelayE2e.encrypt(key, plaintext);

    expect(wire.length, lessThanOrEqualTo(60000 + RelayE2e.overheadBytes));
    expect(RelayE2e.decrypt(key, wire), equals(plaintext));
  });

  test('rejects an unknown payload version', () {
    final wire = RelayE2e.encrypt(key, Uint8List.fromList(pt1));
    wire[0] = 0x02;

    expect(() => RelayE2e.decrypt(key, wire), throwsFormatException);
  });

  test('rejects a truncated payload', () {
    expect(
      () => RelayE2e.decrypt(key, Uint8List.fromList([0x01, 1, 2, 3])),
      throwsFormatException,
    );
  });

  test('rejects a tampered tag', () {
    final wire = RelayE2e.encrypt(key, Uint8List.fromList(pt1));
    wire[wire.length - 1] ^= 0x80;

    var threw = false;
    try {
      RelayE2e.decrypt(key, wire);
    } catch (_) {
      threw = true;
    }

    expect(threw, isTrue);
  });

  test('rejects a wrong key', () {
    final wire = RelayE2e.encrypt(key, Uint8List.fromList(pt1));
    final otherKey = Uint8List.fromList(
      key.map((b) => (b + 1) & 0xFF).toList(),
    );

    var threw = false;
    try {
      RelayE2e.decrypt(otherKey, wire);
    } catch (_) {
      threw = true;
    }

    expect(threw, isTrue);
  });

  test('a max-sized DATA envelope fits the u16 mux length field', () {
    // The phone chunks plaintext at 60000 bytes (mirroring
    // relay_client.py). Header(7) + version(1) + nonce(12) +
    // 60000 data + tag(16) must stay inside the u16 envelope length
    // field AND the 65535-byte MSG_TRANSPORT frame limit — otherwise
    // large uploads wrap the length and hang (mux chunk fix).
    const chunkSize = 60000;
    const muxHeader = 7;

    final plaintext = Uint8List.fromList(
      List.generate(chunkSize, (i) => i & 0xFF),
    );
    final encrypted = RelayE2e.encrypt(key, plaintext);

    expect(muxHeader + encrypted.length, lessThanOrEqualTo(65535));
    expect(RelayE2e.decrypt(key, encrypted), equals(plaintext));
  });

  test('decodeKey accepts 32-byte base64 and rejects the rest', () {
    final good = base64.encode(key);

    expect(RelayE2e.decodeKey(good), equals(key));
    expect(RelayE2e.decodeKey(null), isNull);
    expect(RelayE2e.decodeKey(''), isNull);
    expect(RelayE2e.decodeKey(base64.encode(key.sublist(0, 16))), isNull);
    expect(RelayE2e.decodeKey('!!!not base64!!!'), isNull);
  });
}
