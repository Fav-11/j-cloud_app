import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('NetworkInterface.list timing', () async {
    final sw = Stopwatch()..start();
    final ifs = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
    );
    sw.stop();
    print('NET_TIMING: ${sw.elapsedMilliseconds}ms, ${ifs.length} interfaces');
    for (final i in ifs) print('  ${i.name}: ${i.addresses.map((a)=>a.address).join(",")}');
  });
}
