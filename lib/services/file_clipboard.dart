// lib/services/file_clipboard.dart
import 'package:flutter/foundation.dart';
import '../models/app_file.dart';

/// Operation type for clipboard items
enum ClipboardOperation {
  copy,
  cut,
}

/// Represents an item in the clipboard
class ClipboardItem {
  final AppFile file;
  final ClipboardOperation operation;

  ClipboardItem({
    required this.file,
    required this.operation,
  });

  /// The original path of the file/folder
  String get path => file.path;

  /// Whether this item is a folder
  bool get isDirectory => file.isFolder;

  /// The name of the file/folder
  String get name => file.name;
}

/// A service to manage the file clipboard (copy/cut/paste operations)
class FileClipboard extends ChangeNotifier {
  static final FileClipboard _instance = FileClipboard._internal();

  factory FileClipboard() => _instance;

  FileClipboard._internal();

  List<ClipboardItem> _items = [];
  ClipboardOperation? _currentOperation;

  /// The items currently in the clipboard
  List<ClipboardItem> get items => List.unmodifiable(_items);

  /// The current operation type (copy or cut)
  ClipboardOperation? get currentOperation => _currentOperation;

  /// Whether the clipboard has items
  bool get hasItems => _items.isNotEmpty;

  /// Whether the current operation is cut
  bool get isCutOperation => _currentOperation == ClipboardOperation.cut;

  /// Whether the current operation is copy
  bool get isCopyOperation => _currentOperation == ClipboardOperation.copy;

  /// Number of items in the clipboard
  int get count => _items.length;

  /// Add files to the clipboard (copy operation)
  void copy(List<AppFile> files) {
    _items = files.map((f) => ClipboardItem(file: f, operation: ClipboardOperation.copy)).toList();
    _currentOperation = ClipboardOperation.copy;
    notifyListeners();
  }

  /// Add files to the clipboard (cut operation)
  void cut(List<AppFile> files) {
    _items = files.map((f) => ClipboardItem(file: f, operation: ClipboardOperation.cut)).toList();
    _currentOperation = ClipboardOperation.cut;
    notifyListeners();
  }

  /// Clear the clipboard
  void clear() {
    _items = [];
    _currentOperation = null;
    notifyListeners();
  }

  /// Clear the clipboard after a successful paste (only for cut operations)
  void clearAfterPaste() {
    if (_currentOperation == ClipboardOperation.cut) {
      clear();
    }
  }

  /// Get a description of the clipboard contents for UI display
  String get description {
    if (_items.isEmpty) return 'Clipboard is empty';
    
    final operationText = _currentOperation == ClipboardOperation.cut ? 'Cut' : 'Copied';
    final count = _items.length;
    final itemText = count == 1 ? 'item' : 'items';
    
    if (count == 1) {
      return '$operationText: ${_items.first.name}';
    }
    
    return '$operationText: $count $itemText';
  }

  /// The current operation (copy or cut) - for UI display
  ClipboardOperation? get operation => _currentOperation;

  /// Get the source paths for the clipboard items
  List<String> get sourcePaths => _items.map((item) => item.path).toList();

  /// Check if a specific file is in the clipboard
  bool contains(AppFile file) {
    return _items.any((item) => item.path == file.path);
  }

  /// Check if clipboard has items from a specific directory
  bool hasItemsFromDirectory(String directoryPath) {
    return _items.any((item) => item.path.startsWith(directoryPath));
  }
}