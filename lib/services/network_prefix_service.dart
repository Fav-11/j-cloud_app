// lib/services/network_prefix_service.dart
//
// REAL IPv4 prefix lengths for Resume discovery.
//
// Dart's NetworkInterface.list returns an address but not its netmask,
// so the app cannot infer that a network is a /24. MainActivity exposes
// each usable IPv4 interface's address and REAL prefix length through a
// MethodChannel (android.net / java.net.NetworkInterface). No runtime
// permission is needed.
//
// Everything below except [NetworkPrefixService.ipv4Interfaces] is pure
// arithmetic, so the bounded scan plan can be tested without a device.
//
// Security rules:
//   * the actual prefix is used for every subnet; there is no /24 guess;
//   * the phone's own address is never a scan target;
//   * /31 has two usable endpoints, so only the other endpoint is probed;
//   * /32 has no other host, so no subnet scan happens;
//   * a subnet shorter than /22 is too large to scan and is skipped
//     entirely rather than partially scanned as a /24.

import 'package:flutter/services.dart';

/// One IPv4 interface as reported by the native side.
class LocalIpv4Interface {
  final String name;
  final String address;
  final int prefixLength;

  const LocalIpv4Interface(this.name, this.address, this.prefixLength);

  @override
  String toString() => '$name $address/$prefixLength';
}

/// A bounded set of probe addresses derived from real prefixes.
class Ipv4ScanPlan {
  /// Addresses to probe, at most [maxTotal].
  final List<String> targets;

  /// Interfaces whose real prefix is shorter than /22 and therefore
  /// cannot be scanned within the approved bound.
  final int oversizedNetworks;

  /// Interfaces with no other host (/32).
  final int singleHostNetworks;

  /// Interfaces with no usable prefix (invalid prefix or address).
  final int unusableInterfaces;

  const Ipv4ScanPlan({
    required this.targets,
    required this.oversizedNetworks,
    required this.singleHostNetworks,
    required this.unusableInterfaces,
  });

  bool get tooLarge => targets.isEmpty && oversizedNetworks > 0;
}

class NetworkPrefixService {
  NetworkPrefixService._();

  static const MethodChannel _channel =
      MethodChannel('com.jcloud.mycloud/network_prefix');

  /// TESTING SEAM: production reads the native channel. Tests supply
  /// deterministic interfaces.
  static Future<List<LocalIpv4Interface>> Function()? interfacesForTesting;

  static Future<List<LocalIpv4Interface>> ipv4Interfaces() async {
    if (interfacesForTesting != null) {
      return interfacesForTesting!();
    }

    try {
      final raw = await _channel.invokeMethod<List<dynamic>>('ipv4Interfaces');

      if (raw == null) return const <LocalIpv4Interface>[];

      final out = <LocalIpv4Interface>[];

      for (final item in raw) {
        if (item is! Map) continue;

        final name = item['name'];
        final address = item['address'];
        final prefix = item['prefixLength'];

        if (name is! String || address is! String || prefix is! int) {
          continue;
        }

        out.add(LocalIpv4Interface(name, address, prefix));
      }

      return out;
    } catch (_) {
      // An OEM build may hide an interface. Resume waits; it never
      // guesses a subnet.
      return const <LocalIpv4Interface>[];
    }
  }

  /// Interfaces that can carry Option A's local-network Resume.
  ///
  /// Cellular and VPN/tunnel interfaces are excluded: the saved laptop
  /// is on a local network, not behind the mobile carrier or a VPN.
  static bool isUsableLocalName(String name) {
    final lower = name.toLowerCase();

    return lower.startsWith('wlan') ||
        lower.startsWith('ap') ||
        lower.startsWith('swlan') ||
        lower.startsWith('eth') ||
        lower.startsWith('rndis') ||
        lower.startsWith('usb');
  }

  /// Unsigned 32-bit value of a dotted-quad IPv4 address, or null.
  static int? ipv4ToInt(String address) {
    final parts = address.split('.');

    if (parts.length != 4) return null;

    var value = 0;

    for (final part in parts) {
      if (part.isEmpty || part.length > 3) return null;

      final octet = int.tryParse(part);

      if (octet == null || octet < 0 || octet > 255) return null;

      value = (value << 8) | octet;
    }

    return value & 0xFFFFFFFF;
  }

  static String intToIpv4(int value) {
    final v = value & 0xFFFFFFFF;

    return '${(v >> 24) & 0xFF}.${(v >> 16) & 0xFF}.${(v >> 8) & 0xFF}.${v & 0xFF}';
  }

  static int _maskForPrefix(int prefixLength) {
    if (prefixLength <= 0) return 0;
    if (prefixLength >= 32) return 0xFFFFFFFF;

    return (0xFFFFFFFF << (32 - prefixLength)) & 0xFFFFFFFF;
  }

  /// Build the bounded probe plan.
  ///
  /// * actual prefix for every subnet;
  /// * `/31`: both addresses are endpoints, probe only the peer;
  /// * `/32`: no other host, no probes;
  /// * `/22`–`/30`: usable range excluding network, broadcast, and self;
  /// * shorter than `/22`: skipped, never replaced with a `/24`.
  static Ipv4ScanPlan planFor(
    List<LocalIpv4Interface> interfaces, {
    int maxPerInterface = 1024,
    int maxTotal = 2048,
  }) {
    final targets = <String>[];
    final seen = <String>{};

    // With Wi-Fi and a hotspot at once, every interface address is still
    // the phone. Never probe any of them, on any subnet.
    final ownAddresses = <int>{};

    for (final interface in interfaces) {
      final own = ipv4ToInt(interface.address);

      if (own != null) ownAddresses.add(own);
    }

    var oversized = 0;
    var singleHost = 0;
    var unusable = 0;

    for (final interface in interfaces) {
      if (!isUsableLocalName(interface.name)) continue;

      final own = ipv4ToInt(interface.address);
      final prefix = interface.prefixLength;

      if (own == null || prefix < 0 || prefix > 32) {
        unusable++;
        continue;
      }

      if (prefix == 32) {
        singleHost++;
        continue;
      }

      if (prefix < 22) {
        oversized++;
        continue;
      }

      final mask = _maskForPrefix(prefix);
      final network = own & mask;
      final size = 1 << (32 - prefix);
      final broadcast = (network + size - 1) & 0xFFFFFFFF;

      final first = prefix == 31 ? network : network + 1;
      final last = prefix == 31 ? broadcast : broadcast - 1;

      if (first > last) {
        singleHost++;
        continue;
      }

      var addedHere = 0;

      for (var value = first; value <= last; value++) {
        if (addedHere >= maxPerInterface || targets.length >= maxTotal) {
          break;
        }

        final address = intToIpv4(value);

        if (ownAddresses.contains(value) || !seen.add(address)) continue;

        targets.add(address);
        addedHere++;
      }
    }

    return Ipv4ScanPlan(
      targets: targets,
      oversizedNetworks: oversized,
      singleHostNetworks: singleHost,
      unusableInterfaces: unusable,
    );
  }
}
