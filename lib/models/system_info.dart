// lib/models/system_info.dart

class CpuInfo {
  final String model;
  final double usagePercent;
  final int? coresPhysical;
  final int? coresLogical;

  CpuInfo({
    required this.model,
    required this.usagePercent,
    this.coresPhysical,
    this.coresLogical,
  });

  factory CpuInfo.fromJson(Map<String, dynamic> json) {
    return CpuInfo(
      model: json['model'] ?? 'Unknown',
      usagePercent: (json['usage_percent'] ?? 0).toDouble(),
      coresPhysical: json['cores_physical'] as int?,
      coresLogical: json['cores_logical'] as int?,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'model': model,
      'usage_percent': usagePercent,
      'cores_physical': coresPhysical,
      'cores_logical': coresLogical,
    };
  }

  String get coresDisplay {
    if (coresPhysical != null && coresLogical != null) {
      return '$coresPhysical cores / $coresLogical threads';
    } else if (coresLogical != null) {
      return '$coresLogical threads';
    }
    return 'Unknown';
  }

  String get usageDisplay => '${usagePercent.toStringAsFixed(1)}%';
}

class RamInfo {
  final int totalBytes;
  final int usedBytes;
  final int availableBytes;
  final double usagePercent;

  RamInfo({
    required this.totalBytes,
    required this.usedBytes,
    required this.availableBytes,
    required this.usagePercent,
  });

  factory RamInfo.fromJson(Map<String, dynamic> json) {
    return RamInfo(
      totalBytes: json['total_bytes'] ?? 0,
      usedBytes: json['used_bytes'] ?? 0,
      availableBytes: json['available_bytes'] ?? 0,
      usagePercent: (json['usage_percent'] ?? 0).toDouble(),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'total_bytes': totalBytes,
      'used_bytes': usedBytes,
      'available_bytes': availableBytes,
      'usage_percent': usagePercent,
    };
  }

  String get totalDisplay => _formatBytes(totalBytes);
  String get usedDisplay => _formatBytes(usedBytes);
  String get availableDisplay => _formatBytes(availableBytes);
  String get usageDisplay => '${usagePercent.toStringAsFixed(1)}%';

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
  }
}

class DiskInfo {
  final String device;
  final String mountpoint;
  final String fstype;
  final int totalBytes;
  final int usedBytes;
  final int freeBytes;
  final double usagePercent;

  DiskInfo({
    required this.device,
    required this.mountpoint,
    required this.fstype,
    required this.totalBytes,
    required this.usedBytes,
    required this.freeBytes,
    required this.usagePercent,
  });

  factory DiskInfo.fromJson(Map<String, dynamic> json) {
    return DiskInfo(
      device: json['device'] ?? '',
      mountpoint: json['mountpoint'] ?? '',
      fstype: json['fstype'] ?? '',
      totalBytes: json['total_bytes'] ?? 0,
      usedBytes: json['used_bytes'] ?? 0,
      freeBytes: json['free_bytes'] ?? 0,
      usagePercent: (json['usage_percent'] ?? 0).toDouble(),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'device': device,
      'mountpoint': mountpoint,
      'fstype': fstype,
      'total_bytes': totalBytes,
      'used_bytes': usedBytes,
      'free_bytes': freeBytes,
      'usage_percent': usagePercent,
    };
  }

  String get totalDisplay => _formatBytes(totalBytes);
  String get usedDisplay => _formatBytes(usedBytes);
  String get freeDisplay => _formatBytes(freeBytes);
  String get usageDisplay => '${usagePercent.toStringAsFixed(1)}%';
  String get label => mountpoint.isNotEmpty ? mountpoint : device;

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
  }
}

class WindowsInfo {
  final String version;
  final String build;
  final String edition;
  final String computerName;

  WindowsInfo({
    required this.version,
    required this.build,
    required this.edition,
    required this.computerName,
  });

  factory WindowsInfo.fromJson(Map<String, dynamic> json) {
    return WindowsInfo(
      version: json['version'] ?? 'Unknown',
      build: json['build'] ?? 'Unknown',
      edition: json['edition'] ?? 'Unknown',
      computerName: json['computer_name'] ?? 'Unknown',
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'version': version,
      'build': build,
      'edition': edition,
      'computer_name': computerName,
    };
  }
}

class SystemInfo {
  final String username;
  final String laptopName;
  final String os;
  final bool reactivationRequired;
  final String deviceId;
  /// `"ok"` when the laptop's online sign-in is reachable, `"unavailable"`
  /// when the laptop answered on LAN but its online sign-in cannot be
  /// verified right now (internet down / token refresh inconclusive).
  final String onlineSignin;
  final CpuInfo cpu;
  final RamInfo ram;
  final List<DiskInfo> disk;
  final WindowsInfo windows;

  SystemInfo({
    required this.username,
    required this.laptopName,
    required this.os,
    required this.reactivationRequired,
    required this.deviceId,
    required this.onlineSignin,
    required this.cpu,
    required this.ram,
    required this.disk,
    required this.windows,
  });

  factory SystemInfo.fromJson(Map<String, dynamic> json) {
    return SystemInfo(
      username: json['username'] ?? 'Unknown',
      laptopName: json['laptop_name'] ?? 'Unknown',
      os: json['os'] ?? 'Unknown',
      reactivationRequired: json['reactivation_required'] ?? false,
      deviceId: json['device_id'] ?? '',
      onlineSignin: json['online_signin'] ?? 'ok',
      cpu: CpuInfo.fromJson(json['cpu'] ?? {}),
      ram: RamInfo.fromJson(json['ram'] ?? {}),
      disk: (json['disk'] as List<dynamic>? ?? [])
          .map((e) => DiskInfo.fromJson(e as Map<String, dynamic>))
          .toList(),
      windows: WindowsInfo.fromJson(json['windows'] ?? {}),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'username': username,
      'laptop_name': laptopName,
      'os': os,
      'reactivation_required': reactivationRequired,
      'device_id': deviceId,
      'online_signin': onlineSignin,
      'cpu': cpu.toJson(),
      'ram': ram.toJson(),
      'disk': disk.map((e) => e.toJson()).toList(),
      'windows': windows.toJson(),
    };
  }
}
