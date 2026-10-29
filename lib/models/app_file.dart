// lib/models/app_file.dart
import 'package:flutter/material.dart';

import '../utils/file_type_style.dart';

class AppFile {
  final String name;
  final String path;
  final bool isFolder;
  final int size; // in bytes
  final DateTime modified;

  AppFile({
    required this.name,
    required this.path,
    required this.isFolder,
    required this.size,
    required this.modified,
  });

  /// Parses the laptop server's FileItem shape:
  /// {name, path, is_directory, size_bytes, modified_time}
  factory AppFile.fromJson(Map<String, dynamic> json) {
    return AppFile(
      name: json['name'] ?? '',
      path: json['path'] ?? '',
      isFolder: json['is_directory'] ?? false,
      // Accept the server's key first; tolerate a value written by an
      // older toJson() so previously cached data still parses.
      size: json['size_bytes'] ?? json['size'] ?? 0,
      modified: _parseModified(json),
    );
  }

  static DateTime _parseModified(Map<String, dynamic> json) {
    final raw = json['modified_time'] ?? json['modified'];
    if (raw is String && raw.isNotEmpty) {
      return DateTime.tryParse(raw) ?? DateTime.now();
    }
    return DateTime.now();
  }

  /// D19: emits the SAME keys fromJson reads, so a value can survive a
  /// toJson -> fromJson round trip.
  ///
  /// Previously this wrote 'size' and 'modified' while fromJson read
  /// 'size_bytes' and 'modified_time', so any cached or persisted
  /// AppFile came back as a 0-byte file modified right now. Nothing in
  /// the app persists AppFile today, which is the only reason this was
  /// never visible -- it was a trap set for the first caller.
  Map<String, dynamic> toJson() {
    return {
      'name': name,
      'path': path,
      'is_directory': isFolder,
      'size_bytes': size,
      'modified_time': modified.toIso8601String(),
    };
  }

  // --- Getters required by UI ---
  //
  // `icon` and `iconColor` both come from the shared fileTypeStyle
  // helper, so the details sheet, the list row and the grid cell all
  // draw the same file the same way. Previously each had its own
  // switch statement and they had already drifted apart.

  IconData get icon => fileTypeStyle(name, isFolder: isFolder).icon;

  Color get iconColor => fileTypeStyle(name, isFolder: isFolder).color;

  String get formattedSize => _humanSize(size);

  String get typeLabel {
    if (isFolder) return 'Folder';
    final ext = name.contains('.') ? name.split('.').last.toUpperCase() : '';
    return ext.isEmpty ? 'File' : '$ext File';
  }

  String get sizeLabel {
    if (isFolder) return 'Folder';
    if (size <= 0) return '0 B';
    return _humanSize(size);
  }

  /// formattedSize and sizeLabel were two copies of the same ladder that
  /// had already drifted apart (one returned '0 B' for a negative size,
  /// the other '-1 B'). One implementation now.
  static String _humanSize(int bytes) {
    if (bytes < 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
  }
}
