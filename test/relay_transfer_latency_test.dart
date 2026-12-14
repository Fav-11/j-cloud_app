// test/relay_transfer_latency_test.dart
//
// RELAY_TRANSFER_UI_LATENCY_FINDINGS.md - regression tests.
//
// Field failure, in the order the UI hits it:
//   A. The progress bar shows 0 B / unknown size for a relay transfer,
//      because the laptop's Content-Length never reached the caller.
//   B. Bytes go missing where a mux frame boundary lands inside the
//      laptop's response head or body, so downloads come back short or
//      unparseable.
//   C. A response that never sends its head locks the transfer's HTTP
//      request forever.
//
// The seams are @visibleForTesting only; the buffers under test are the
// production ones. There is no socket: the test is the laptop, sealing
// envelopes with RelayE2eCipher and pushing JCR1 frames into RelayService
// in deliberately awkward chunk sizes so frame boundaries straddle the
// head terminator and the body.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_cloud_app/services/api_service.dart';
import 'package:my_cloud_app/services/relay_e2e.dart';
import 'package:my_cloud_app/services/relay_service.dart';

RelayService? _relay;
RelayService get _svc => _relay ??= RelayService.instance;

/// 12-byte JCR1 header: magic 'JCR1', version 1, type, reserved(2),
/// payload length (u32 big-endian). Mirrors RelayService._jcrFrame, so the
/// harness cannot drift from the implementation.
Uint8List _frame(int type, Uint8List payload) {
  final out = BytesBuilder(copy: false);
  out.add(utf8.encode('JCR1'));
  out.addByte(0x01); // version
  out.addByte(type);
  out.addByte(0x00); // reserved
  out.addByte(0x00);
  out.add(Uint8List(4)
    ..[0] = (payload.length >> 24) & 0xff
    ..[1] = (payload.length >> 16) & 0xff
    ..[2] = (payload.length >> 8) & 0xff
    ..[3] = payload.length & 0xff);
  out.add(payload);
  return out.toBytes();
}

/// Frame type the laptop's payloads travel in (RelayService._msgTransport).
const _msgTransport = 0x02;

/// mux envelope types (RelayService._muxData / _muxHalfClose / _muxAbort).
const _muxData = 0x00;
const _muxHalfClose = 0x01;


/// mux envelope: type(1) stream_id(4, big endian) length(2, big endian).
/// This is the layout RelayService._muxSend writes, so the harness here
/// cannot drift from the implementation.
Uint8List _envelope(int type, int streamId, Uint8List payload) {
  final out = BytesBuilder(copy: false);
  out.addByte(type);
  out.add(Uint8List(4)
    ..[0] = (streamId >> 24) & 0xff
    ..[1] = (streamId >> 16) & 0xff
    ..[2] = (streamId >> 8) & 0xff
    ..[3] = streamId & 0xff);
  out.add(Uint8List(2)
    ..[0] = (payload.length >> 8) & 0xff
    ..[1] = payload.length & 0xff);
  out.add(payload);
  return out.toBytes();
}

/// Bytes as the laptop would put them on the wire. Chunk sizes and frame
/// assembly are the harness's choice, never the implementation's, which
/// is what makes the straddle cases reachable.
class _Wire {
  _Wire(this._cipher);

  final RelayE2eCipher _cipher;
  final _frames = BytesBuilder(copy: false);

  void data(Uint8List plaintext, {required int streamId, int? frameCap}) {
    var at = 0;
    while (at < plaintext.length) {
      final end = (frameCap != null && at + frameCap < plaintext.length)
          ? at + frameCap
          : plaintext.length;
      _frames.add(_frame(
          _msgTransport,
          _envelope(
              _muxData, streamId, _cipher.encrypt(plaintext.sublist(at, end)))));
      at = end;
    }
  }

  void halfClose({required int streamId}) {
    _frames.add(_frame(
        _msgTransport, _envelope(_muxHalfClose, streamId, Uint8List(0))));
  }

  Uint8List get bytes => _frames.toBytes();
}

Uint8List _bytes(String s) => Uint8List.fromList(utf8.encode(s));

/// Header lookup the way dart:io does it: the laptop's casing is kept
/// verbatim in the parsed head, so a test must not assume lower case.
List<String>? _header(Map<String, List<String>> head, String name) {
  for (final entry in head.entries) {
    if (entry.key.toLowerCase() == name) return entry.value;
  }
  return null;
}

Future<Uint8List> _collect(Stream<Uint8List> stream) async {
  final got = BytesBuilder(copy: false);
  await for (final chunk in stream) {
    got.add(chunk);
  }
  return got.toBytes();
}

void main() {
  setUp(() => _relay = null);

  group('A - the laptop size survives the hop', () {
    test('content-length is not re-emitted, but its value is carried', () {
      // dart:io refuses a hand-added Content-Length header, so the header
      // is dropped on the hop and the length is delivered separately.
      expect(RelayService.isHoppedResponseHeaderForTesting('Content-Length'),
          isTrue);
      // Still hop-by-hop only: a body framing header the phone would
      // otherwise mis-frame is not the laptop's size.
      expect(RelayService.isHoppedResponseHeaderForTesting('transfer-encoding'),
          isTrue);
      expect(RelayService.isHoppedResponseHeaderForTesting('content-type'),
          isFalse);
      expect(RelayService.isHoppedResponseHeaderForTesting('accept-ranges'),
          isFalse);
    });

    test('a head carrying Content-Length yields that length', () {
      expect(
          RelayService.contentLengthFromResponseHeadForTesting(
              {'content-length': ['42']}),
          42);
      expect(
          RelayService.contentLengthFromResponseHeadForTesting(
              {'Content-Length': ['7']}),
          7);
    });

    test('absent, malformed or duplicated lengths stay unknown', () {
      expect(RelayService.contentLengthFromResponseHeadForTesting({}), isNull);
      expect(
          RelayService.contentLengthFromResponseHeadForTesting(
              {'content-length': ['soon']}),
          isNull);
      expect(
          RelayService.contentLengthFromResponseHeadForTesting(
              {'content-length': ['-1']}),
          isNull);
      expect(
          RelayService.contentLengthFromResponseHeadForTesting(
              {'content-length': ['1', '2']}),
          isNull);
    });

    test('the size travels with the body through the real buffers', () async {
      final key = Uint8List.fromList(List.generate(32, (i) => i + 1));
      final cipher = RelayE2eCipher.forKey(key);

      final bodyText = 'relay-transfer-body-0123456789' * 900;
      final body = _bytes(bodyText);

      final head = 'HTTP/1.1 200 OK\r\n'
          'Content-Type: text/plain\r\n'
          'Content-Length: ${body.length}\r\n'
          'Accept-Ranges: bytes\r\n'
          '\r\n';

      final wire = _Wire(cipher)
        ..data(_bytes(head), streamId: 4)
        ..data(body, streamId: 4, frameCap: 4081)
        ..halfClose(streamId: 4);

      _svc.installStreamForTest(4, e2eKey: key);
      // Neither 4081 nor 4115 divides these chunk sizes, so a frame
      // boundary lands inside both the head terminator and the body.
      for (final slice in wire.bytes.chunks([137, 311, 29, 4096])) {
        _svc.receiveForTest(slice);
      }

      expect(await _svc.headSettledForTest(4).timeout(
            const Duration(seconds: 5),
            onTimeout: () => false,
          ), isTrue);

      final headers = _svc.headForTest(4)!;
      expect(_header(headers, 'content-length'), ['${body.length}']);
      expect(_header(headers, 'content-type'), ['text/plain']);
      expect(_header(headers, 'transfer-encoding'), isNull);

      // What the progress bar and the truncation check read.
      expect(RelayService.contentLengthFromResponseHeadForTesting(headers),
          body.length);

      expect(await _collect(_svc.bodyForTest(4)!), body);
    });
  });

  group('B - frames do not eat or duplicate bytes', () {
    test('many envelopes with tight frame caps stay byte-identical', () async {
      final key = Uint8List.fromList(List.generate(32, (i) => (i * 7) & 0xff));
      final cipher = RelayE2eCipher.forKey(key);

      final data = Uint8List.fromList(
          List.generate(64 * 1024 + 37, (i) => (i * 31) & 0xff));

      // The laptop always sends a head first; the body is everything
      // after the blank line, and that is what must survive intact.
      final head = _bytes('HTTP/1.1 200 OK\r\n'
          'Content-Length: ${data.length}\r\n'
          '\r\n');

      final wire = _Wire(cipher)
        ..data(head, streamId: 9)
        ..data(data, streamId: 9, frameCap: 1000)
        ..halfClose(streamId: 9);

      _svc.installStreamForTest(9, e2eKey: key);
      for (final slice in wire.bytes.chunks([999, 3, 10000, 1, 777])) {
        _svc.receiveForTest(slice);
      }

      expect(_svc.headersParsedForTest(9), isTrue);
      expect(await _collect(_svc.bodyForTest(9)!), data);
    });
  });

  group('C - a response that never sends its head does not hang forever', () {
    test('a body without a head leaves the head unsettled, then fails', () async {
      final key = Uint8List.fromList(List.generate(32, (i) => 200 - i));
      final cipher = RelayE2eCipher.forKey(key);

      _svc.installStreamForTest(12, e2eKey: key);
      final wire = _Wire(cipher)..data(_bytes('never-a-head'), streamId: 12);
      for (final slice in wire.bytes.chunks([4, 4, 4])) {
        _svc.receiveForTest(slice);
      }

      // No blank line yet: the head is still pending, so a head must not
      // be invented from the body.
      expect(_svc.headForTest(12), isNull);
      expect(await _svc.headSettledForTest(12).timeout(
            const Duration(milliseconds: 1),
            onTimeout: () => false,
          ), isFalse);

      // What a FIN or a torn-down transfer does next: the request must
      // fail rather than wait for the session timeout.
      final settled = _svc.headSettledForTest(12);
      _svc.closeStreamForTest(12);
      expect(await settled, isFalse);
      expect(_svc.bodyForTest(12), isNull);
    });

    test('data requests are bounded by a request timeout, not the session', () {
      // 45 s behind a live transfer (measured worst-case relay delivery
      // for a small request was ~37 s), 15 s on an idle link: a dead
      // laptop still fails inside the idle budget, and a queued read is
      // never called unreachable while bytes are moving.
      expect(ApiService.dataRequestTimeout, const Duration(seconds: 15));

      ApiService.beginLaptopTransfer();
      addTearDown(ApiService.endLaptopTransfer);
      expect(ApiService.dataRequestTimeout, const Duration(seconds: 45));
    });
  });
}

extension _Chunks on Uint8List {
  /// Splits this buffer into the given chunk sizes (the last chunk takes
  /// whatever is left).
  List<Uint8List> chunks(List<int> sizes) {
    final out = <Uint8List>[];
    var at = 0;
    for (final size in sizes) {
      if (at >= length) return out;
      out.add(Uint8List.sublistView(
          this, at, at + size > length ? length : at + size));
      at += size;
    }
    if (at < length) out.add(Uint8List.sublistView(this, at));
    return out;
  }
}