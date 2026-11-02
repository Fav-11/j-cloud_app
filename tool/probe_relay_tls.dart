// Throwaway diagnostic v5: capture certs from a successful handshake
// (callback returns true) for both fixtures, including the expired one.
import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';

Future<X509Certificate?> capture(String certFile, String keyFile) async {
  X509Certificate? seen;

  final ctx = SecurityContext()
    ..useCertificateChain('test/fixtures/$certFile')
    ..usePrivateKey('test/fixtures/$keyFile');

  final server = await SecureServerSocket.bind(
    InternetAddress.loopbackIPv4,
    0,
    ctx,
  );

  server.listen((socket) {
    socket.listen(
      (_) {},
      onError: (Object e) => print('   server socket error: ${e.runtimeType}'),
      cancelOnError: false,
    );
  });

  try {
    final s = await SecureSocket.connect(
      InternetAddress.loopbackIPv4,
      server.port,
      timeout: const Duration(seconds: 8),
      onBadCertificate: (cert) {
        seen = cert;
        return true;
      },
    );
    print('   connect OK (cert accepted by callback)');
    s.destroy();
  } catch (e) {
    print('   connect threw ${e.runtimeType}: $e');
  }

  await Future<void>.delayed(const Duration(milliseconds: 300));
  await server.close();
  return seen;
}

Future<void> main() async {
  for (final name in ['relay_cert_valid.pem', 'relay_cert_expired.pem']) {
    print('== $name');
    final cert = await capture(name, 'relay_key.pem');
    if (cert == null) {
      print('   no certificate captured');
      continue;
    }
    print('   subject=${cert.subject}');
    print('   start=${cert.startValidity} utc=${cert.startValidity.isUtc}');
    print('   end=${cert.endValidity} utc=${cert.endValidity.isUtc}');
    print('   now=${DateTime.now()} utc=${DateTime.now().isUtc}');
    print('   derLen=${cert.der.length}');
    print('   sha256=${sha256.convert(cert.der).toString()}');
  }
  exit(0);
}
