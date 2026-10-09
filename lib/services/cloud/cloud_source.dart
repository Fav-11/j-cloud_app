// lib/services/cloud/cloud_source.dart
//
// F10 Phase 2. What the folder picker needs from a cloud (OneDrive,
// Google Drive), so one picker serves both.

import '../../models/transfer.dart';

/// One cloud folder, as shown in the folder picker.
class CloudFolder {
  const CloudFolder({required this.id, required this.name});

  final String id;
  final String name;
}

/// A cloud sign-in or cloud request problem with a message that is safe
/// to show the user.
class CloudAccountException extends CloudSaveException {
  const CloudAccountException(
    super.message, {
    this.cancelled = false,
    this.needsSignIn = false,
  });

  /// The user closed the sign-in page. Say nothing.
  final bool cancelled;

  /// The cloud wants the user to sign in again.
  final bool needsSignIn;
}

/// A cloud the user can browse and pick a destination folder in.
abstract class CloudFolderSource {
  /// Shown in titles and menus, e.g. "OneDrive".
  String get displayName;

  /// Name of the top level the picker starts in, e.g. "My files".
  String get rootLabel;

  /// Signs in if needed. When already signed in, returns without
  /// showing anything.
  Future<void> ensureSignedIn();

  /// Removes the account and its tokens from this phone.
  Future<void> signOut();

  /// Folders inside [folderId], or inside the top level when null.
  Future<List<CloudFolder>> listFolders(String? folderId);

  /// Creates a folder inside [parentId] (top level when null).
  Future<CloudFolder> createFolder(String? parentId, String name);
}
