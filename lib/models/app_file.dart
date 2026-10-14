// lib/models/app_file.dart
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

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
  // NOTE: `icon` is NOT dead. file_details_sheet.dart:31 uses it, and
  // typeLabel/sizeLabel are used at :48. An earlier audit note claiming
  // the getter was superseded by getFileIcon() in file_list_item.dart
  // was wrong; both are live, against different call sites. Left in
  // place deliberately.

  IconData get icon {
    if (isFolder) return LucideIcons.folder;
    final ext = name.split('.').last.toLowerCase();
    switch (ext) {
      case 'pdf':
        return LucideIcons.fileType;
      case 'png':
      case 'jpg':
      case 'jpeg':
      case 'gif':
      case 'webp':
        return LucideIcons.image;
      case 'mp4':
      case 'mkv':
      case 'mov':
      case 'avi':
        return LucideIcons.video;
      case 'mp3':
      case 'wav':
      case 'aac':
      case 'flac':
        return LucideIcons.fileAudio;
      case 'zip':
      case 'rar':
      case '7z':
      case 'tar':
      case 'gz':
        return LucideIcons.fileArchive;
      case 'doc':
      case 'docx':
      case 'txt':
        return LucideIcons.fileText;
      default:
        return LucideIcons.file;
    }
  }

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
