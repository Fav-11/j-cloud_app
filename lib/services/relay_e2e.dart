import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart' as pc;

/// E2E tunnel cipher for the J-Cloud relay (relay security fix #1).
///
/// The relay terminates TLS on both legs, so without this layer the
/// relay operator could read (and modify) the tunneled HTTP traffic,
/// including the laptop session token. The phone and the laptop share
/// a per-session 32-byte traffic key from the online backend and every
/// mux DATA payload travels as:
///
///     u8   version   = 1
///     12B nonce      random per message
///     ct+tag         AES-256-GCM ciphertext, 16-byte tag appended
///
/// HALF_CLOSE / ABORT envelopes carry no payload and stay unencrypted.
/// The wire format is shared with the laptop's relay_client.py
/// (e2e_encrypt / e2e_decrypt) — identical input under the same
/// key+nonce must give byte-identical output (verified by
/// test/relay_e2e_cipher_test.dart against the Python golden vectors).
class RelayE2e {
  RelayE2e._();

  static const int version = 0x01;
  static const int nonceBytes = 12;
  static const int tagBytes = 16;
  static const int headerBytes = 1 + nonceBytes;
  static const int overheadBytes = headerBytes + tagBytes;

  /// Encrypt one mux DATA payload with a fresh random nonce.
  static Uint8List encrypt(Uint8List key, Uint8List plaintext) =>
      encryptWithNonce(key, plaintext, freshNonce());

  /// Same operation with a caller-chosen nonce. Used by the golden
  /// vector tests so both implementations can compare byte-for-byte.
  static Uint8List encryptWithNonce(
    Uint8List key,
    Uint8List plaintext,
    Uint8List nonce,
  ) =>
      RelayE2eCipher.forKey(key).encryptWithNonce(plaintext, nonce);

  /// Decrypt one mux DATA payload. Throws on any integrity failure
  /// (truncated, unknown version, tampered tag, wrong key).
  static Uint8List decrypt(Uint8List key, Uint8List payload) =>
      RelayE2eCipher.forKey(key).decrypt(payload);

  /// The token-mint response carries the key base64-encoded. Returns
  /// null when absent or malformed so the tunnel fails closed.
  static Uint8List? decodeKey(String? encoded) {
    if (encoded == null || encoded.isEmpty) {
      return null;
    }

    try {
      final key = base64.decode(encoded);

      if (key.length != 32) {
        return null;
      }

      return Uint8List.fromList(key);
    } on FormatException {
      return null;
    }
  }

  static Uint8List freshNonce() {
    final rng = Random.secure();
    final nonce = Uint8List(nonceBytes);

    for (var i = 0; i < nonceBytes; i++) {
      nonce[i] = rng.nextInt(256);
    }

    return nonce;
  }
}

/// Reusable per-session cipher. Owns one GCMBlockCipher and
/// reinitializes it per message (fresh nonce each time), so the hot
/// path does not allocate a fresh engine per envelope. Wire format is
/// identical to [RelayE2e]'s one-shot helpers.
class RelayE2eCipher {
  RelayE2eCipher._(this._key);

  factory RelayE2eCipher.forKey(Uint8List key) {
    if (key.length != 32) {
      throw ArgumentError('relay e2e key must be 32 bytes');
    }
    return RelayE2eCipher._(Uint8List.fromList(key));
  }

  final Uint8List _key;
  final pc.GCMBlockCipher _cipher = pc.GCMBlockCipher(pc.AESEngine());

  Uint8List encrypt(Uint8List plaintext) =>
      _seal(plaintext, RelayE2e.freshNonce());

  Uint8List encryptWithNonce(Uint8List plaintext, Uint8List nonce) =>
      _seal(plaintext, nonce);

  Uint8List decrypt(Uint8List payload) {
    if (payload.length < RelayE2e.overheadBytes) {
      throw const FormatException('relay e2e: payload too short');
    }

    if (payload[0] != RelayE2e.version) {
      throw const FormatException('relay e2e: unknown payload version');
    }

    final nonce = Uint8List.sublistView(payload, 1, RelayE2e.headerBytes);
    final ciphertextBlob =
        Uint8List.sublistView(payload, RelayE2e.headerBytes);

    return _process(false, nonce, ciphertextBlob);
  }

  Uint8List _seal(Uint8List plaintext, Uint8List nonce) {
    final ciphertext = _process(true, nonce, plaintext);

    final out = BytesBuilder();
    out.addByte(RelayE2e.version);
    out.add(nonce);
    out.add(ciphertext);

    return out.toBytes();
  }

  Uint8List _process(bool forEncryption, Uint8List nonce, Uint8List input) {
    _cipher.init(
      forEncryption,
      pc.AEADParameters(
        pc.KeyParameter(_key),
        RelayE2e.tagBytes * 8,
        nonce,
        Uint8List(0),
      ),
    );

    return Uint8List.fromList(_cipher.process(input));
  }
}
