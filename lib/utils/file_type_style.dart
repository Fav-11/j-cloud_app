// lib/utils/file_type_style.dart
//
// SINGLE SOURCE OF TRUTH for the icon and colour of a file.
//
// Before this file the same switch statement existed three times:
// `AppFile.icon` (details sheet), `getFileIcon()` in file_list_item.dart
// (list) and the grid cell in file_browser_screen.dart. They had already
// drifted: the details sheet knew about webp/mov/aac/flac/7z/tar/gz and
// doc files, while the list and grid did not, so the same PDF showed a
// different icon depending on where you looked.
//
// One helper now decides both the icon and its colour, so a file looks
// the same everywhere in the app.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/app_colors.dart';

/// The visual treatment for one kind of file.
class FileTypeStyle {
  const FileTypeStyle({required this.icon, required this.color});

  final IconData icon;
  final Color color;
}

/// Icons and colours for a file, by name and folder-ness.
///
/// [name] is the file name including its extension. [isFolder] wins over
/// the extension: a folder called "photo.jpg" is still a folder.
FileTypeStyle fileTypeStyle(String name, {required bool isFolder}) {
  if (isFolder) {
    return const FileTypeStyle(
      icon: LucideIcons.folder,
      color: AppColors.accent,
    );
  }

  final ext = _extensionOf(name);

  switch (ext) {
    case 'pdf':
      return const FileTypeStyle(
        icon: LucideIcons.fileType,
        color: AppColors.filePdf,
      );
    case 'png':
    case 'jpg':
    case 'jpeg':
    case 'gif':
    case 'webp':
    case 'bmp':
    case 'heic':
      return const FileTypeStyle(
        icon: LucideIcons.image,
        color: AppColors.fileImage,
      );
    case 'mp4':
    case 'mkv':
    case 'mov':
    case 'avi':
    case 'webm':
    case 'm4v':
      return const FileTypeStyle(
        icon: LucideIcons.fileVideo,
        color: AppColors.fileVideo,
      );
    case 'mp3':
    case 'wav':
    case 'aac':
    case 'flac':
    case 'ogg':
    case 'm4a':
      return const FileTypeStyle(
        icon: LucideIcons.fileAudio,
        color: AppColors.fileAudio,
      );
    case 'zip':
    case 'rar':
    case '7z':
    case 'tar':
    case 'gz':
    case 'bz2':
      return const FileTypeStyle(
        icon: LucideIcons.fileArchive,
        color: AppColors.fileArchive,
      );
    case 'doc':
    case 'docx':
    case 'odt':
    case 'rtf':
    case 'txt':
    case 'md':
      return const FileTypeStyle(
        icon: LucideIcons.fileText,
        color: AppColors.fileDocument,
      );
    case 'xls':
    case 'xlsx':
    case 'csv':
    case 'ods':
      return const FileTypeStyle(
        icon: LucideIcons.fileSpreadsheet,
        color: AppColors.fileSheet,
      );
    case 'ppt':
    case 'pptx':
    case 'odp':
      return const FileTypeStyle(
        icon: LucideIcons.presentation,
        color: AppColors.fileSlide,
      );
    case 'dart':
    case 'js':
    case 'ts':
    case 'json':
    case 'py':
    case 'html':
    case 'css':
    case 'java':
    case 'kt':
    case 'swift':
    case 'c':
    case 'cpp':
    case 'h':
    case 'rs':
    case 'go':
    case 'rb':
    case 'sh':
    case 'yml':
    case 'yaml':
    case 'xml':
      return const FileTypeStyle(
        icon: LucideIcons.fileCode,
        color: AppColors.fileCode,
      );
    default:
      return const FileTypeStyle(
        icon: LucideIcons.file,
        color: AppColors.fileGeneric,
      );
  }
}

/// The lower-case extension of [name], or an empty string when it has
/// none. A leading dot ("`.gitignore`") is not an extension.
String _extensionOf(String name) {
  final dot = name.lastIndexOf('.');
  if (dot <= 0 || dot == name.length - 1) return '';
  return name.substring(dot + 1).toLowerCase();
}
