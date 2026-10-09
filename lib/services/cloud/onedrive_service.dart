// lib/services/cloud/onedrive_service.dart
//
// F10 Phase 1b. Microsoft sign-in, plus the few OneDrive (Microsoft
// Graph) calls the phone needs:
//   - list folders, so the user can pick where the file goes;
//   - create a folder;
//   - create an upload session, whose address is handed to the laptop.
//
// The phone never uploads the file's bytes. The laptop sends the file
// straight to the upload-session address over its own connection.
//
// Security:
// - The Microsoft access token stays on this phone. It is never sent to
//   the laptop or to the J-Cloud online server.
// - The upload-session address is itself a credential for that one
//   file. It goes to the laptop only (through the tunnel) and is never
//   logged.
// - Logs record only the error TYPE, because MSAL messages can contain
//   account details.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:msal_auth/msal_auth.dart';

import '../../utils/app_log.dart';
import 'cloud_source.dart';

/// A OneDrive / Microsoft sign-in problem with a message that is safe
/// to show the user.
/// (F10 Phase 2: cancelled / needsSignIn now come from
/// CloudAccountException, shared with Google Drive.)
class OneDriveException extends CloudAccountException {
  const OneDriveException(
    super.message, {
    super.cancelled,
    super.needsSignIn,
  });
}

class OneDriveService implements CloudFolderSource {
  OneDriveService._();

  static final OneDriveService instance = OneDriveService._();

  @override
  String get displayName => 'OneDrive';

  @override
  String get rootLabel => 'My files';

  /// Entra app registration (public client; not a secret).
  static const String _clientId = 'a995f6a8-0cf0-4e53-a169-52f0c5e3abf3';

  /// Release builds are signed with the release keystore, debug builds
  /// with the debug keystore. Both redirects are registered in Entra and
  /// both are listed in AndroidManifest.xml.
  static const String _releaseRedirect =
      'msauth://com.jcloud.mycloud/aFwIlDtgd9S3uAqirodoImi3yyQ%3D';
  static const String _debugRedirect =
      'msauth://com.jcloud.mycloud/WS83uVwuUAYXzKG%2BIsJexjduPFE%3D';

  /// Only what the feature needs. MSAL adds openid / profile /
  /// offline_access itself, so they are deliberately not listed.
  static const List<String> _scopes = <String>['Files.ReadWrite'];

  static const String _graph = 'https://graph.microsoft.com/v1.0';
  static const Duration _timeout = Duration(seconds: 30);

  /// 10 pages x 200 = up to 2,000 entries in one folder.
  static const int _maxPages = 10;

  static const String _signInEnded =
      'Your OneDrive sign-in has ended. Choose Save to OneDrive again to '
      'sign back in.';

  SingleAccountPca? _pca;
  Future<SingleAccountPca>? _creating;

  // ------------------------------------------------------------
  // SIGN-IN
  // ------------------------------------------------------------

  Future<SingleAccountPca> _app() {
    final ready = _pca;
    if (ready != null) return Future<SingleAccountPca>.value(ready);
    return _creating ??= _create();
  }

  Future<SingleAccountPca> _create() async {
    try {
      final app = await SingleAccountPca.create(
        clientId: _clientId,
        androidConfig: AndroidConfig(
          configFilePath: 'assets/msal_config.json',
          redirectUri: kReleaseMode ? _releaseRedirect : _debugRedirect,
        ),
      );
      _pca = app;
      return app;
    } catch (e) {
      _log('Microsoft sign-in could not start', e);
      throw const OneDriveException(
        'Microsoft sign-in could not start. Check the phone\'s internet '
        'connection and try again.',
      );
    } finally {
      // A failed start is not remembered, so the next tap tries again.
      _creating = null;
    }
  }

  /// A valid access token. Tries the cached sign-in first. Shows the
  /// Microsoft sign-in page only when [interactive] is true.
  Future<String> _accessToken({required bool interactive}) async {
    final app = await _app();

    try {
      final result = await app.acquireTokenSilent(scopes: _scopes);
      return result.accessToken;
    } catch (e) {
      // No account yet, or Microsoft wants a fresh sign-in.
      if (!interactive) {
        _log('Silent sign-in failed', e);
        throw const OneDriveException(_signInEnded, needsSignIn: true);
      }
    }

    try {
      final result = await app.acquireToken(scopes: _scopes);
      return result.accessToken;
    } on MsalUserCancelException {
      throw const OneDriveException('Sign-in cancelled.', cancelled: true);
    } catch (e) {
      _log('Interactive sign-in failed', e);
      throw const OneDriveException(
        'Microsoft sign-in did not complete. Try again.',
      );
    }
  }

  /// Signs in if needed. When already signed in, returns without
  /// showing anything.
  @override
  Future<void> ensureSignedIn() async {
    await _accessToken(interactive: true);
  }

  /// True when a Microsoft account is signed in on this phone.
  Future<bool> isSignedIn() async {
    try {
      final app = await _app();
      await app.currentAccount;
      return true;
    } catch (_) {
      return false;
    }
  }

  /// F10 Phase 3. The signed-in account's email (Microsoft's
  /// preferred_username), or null.
  Future<String?> accountEmail() async {
    try {
      final app = await _app();
      final account = await app.currentAccount;
      final name = account.username;
      return (name == null || name.isEmpty) ? null : name;
    } catch (_) {
      return null;
    }
  }

  /// Removes the Microsoft account and its tokens from this phone.
  @override
  Future<void> signOut() async {
    try {
      final app = await _app();
      await app.signOut();
    } catch (e) {
      // Nothing signed in is not an error worth showing.
      _log('Sign-out', e);
    }
  }

  // ------------------------------------------------------------
  // GRAPH CALLS
  // ------------------------------------------------------------

  Future<http.Response> _send(
    String method,
    Uri url, {
    Map<String, dynamic>? body,
  }) async {
    final token = await _accessToken(interactive: false);

    final headers = <String, String>{
      'Authorization': 'Bearer $token',
      'Accept': 'application/json',
    };
    if (body != null) headers['Content-Type'] = 'application/json';

    try {
      final Future<http.Response> call = method == 'POST'
          ? http.post(url, headers: headers, body: jsonEncode(body))
          : http.get(url, headers: headers);
      return await call.timeout(_timeout);
    } on TimeoutException {
      throw const OneDriveException(
        'OneDrive took too long to answer. Check the phone\'s connection '
        'and try again.',
      );
    } catch (e) {
      _log('OneDrive request failed', e);
      throw const OneDriveException(
        'Could not reach OneDrive. Check the phone\'s connection and try '
        'again.',
      );
    }
  }

  OneDriveException _failure(http.Response res, String action) {
    switch (res.statusCode) {
      case 401:
        return const OneDriveException(_signInEnded, needsSignIn: true);
      case 403:
        return const OneDriveException(
            'OneDrive refused access to that folder.');
      case 404:
        return const OneDriveException(
          'That OneDrive folder no longer exists. Pick another one.',
        );
      case 429:
      case 503:
        return const OneDriveException(
          'OneDrive is busy right now. Try again in a minute.',
        );
      case 507:
        return const OneDriveException('Your OneDrive is full.');
    }
    return OneDriveException(
      'OneDrive could not $action (error ${res.statusCode}).',
    );
  }

  Map<String, dynamic> _decode(String body) {
    try {
      final data = jsonDecode(body);
      if (data is Map<String, dynamic>) return data;
    } catch (_) {
      // fall through
    }
    return <String, dynamic>{};
  }

  String _childrenBase(String? folderId) => folderId == null
      ? '$_graph/me/drive/root/children'
      : '$_graph/me/drive/items/${Uri.encodeComponent(folderId)}/children';

  /// Folders inside [folderId], or inside the top level when null.
  /// Files are left out: the user is choosing a destination.
  @override
  Future<List<CloudFolder>> listFolders(String? folderId) async {
    final folders = <CloudFolder>[];
    Uri? next = Uri.parse(
      '${_childrenBase(folderId)}?\$select=id,name,folder&\$top=200',
    );
    var pages = 0;

    while (next != null && pages < _maxPages) {
      pages += 1;

      final res = await _send('GET', next);
      if (res.statusCode != 200) throw _failure(res, 'open that folder');

      final data = _decode(res.body);
      final value = data['value'];
      if (value is List) {
        for (final item in value) {
          if (item is Map && item['folder'] != null) {
            final id = item['id'];
            final name = item['name'];
            if (id is String && name is String) {
              folders.add(CloudFolder(id: id, name: name));
            }
          }
        }
      }

      // Follow paging only to Graph itself.
      final link = data['@odata.nextLink'];
      next = link is String && link.startsWith('https://graph.microsoft.com/')
          ? Uri.parse(link)
          : null;
    }

    folders.sort(
      (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
    );
    return folders;
  }

  /// Creates a folder. If the name is taken, OneDrive picks a new name
  /// ("Name 1") instead of failing or merging.
  @override
  Future<CloudFolder> createFolder(String? parentId, String name) async {
    final clean = name.trim();
    if (clean.isEmpty) {
      throw const OneDriveException('Enter a folder name.');
    }

    final res = await _send(
      'POST',
      Uri.parse(_childrenBase(parentId)),
      body: <String, dynamic>{
        'name': clean,
        'folder': <String, dynamic>{},
        '@microsoft.graph.conflictBehavior': 'rename',
      },
    );
    if (res.statusCode != 200 && res.statusCode != 201) {
      throw _failure(res, 'create the folder');
    }

    final data = _decode(res.body);
    final id = data['id'];
    final created = data['name'];
    if (id is! String) {
      throw const OneDriveException(
        'OneDrive did not confirm the new folder. Go back and check.',
      );
    }
    return CloudFolder(id: id, name: created is String ? created : clean);
  }

  /// Asks OneDrive for an upload address for [fileName] inside
  /// [folderId] (top level when null). An existing file with the same
  /// name is never overwritten: OneDrive saves the new one as
  /// "name 1.ext".
  Future<String> createUploadSession({
    required String? folderId,
    required String fileName,
  }) async {
    final name = Uri.encodeComponent(fileName);
    final url = folderId == null
        ? '$_graph/me/drive/root:/$name:/createUploadSession'
        : '$_graph/me/drive/items/${Uri.encodeComponent(folderId)}:/$name:'
            '/createUploadSession';

    final res = await _send(
      'POST',
      Uri.parse(url),
      body: <String, dynamic>{
        'item': <String, dynamic>{
          '@microsoft.graph.conflictBehavior': 'rename',
        },
      },
    );
    if (res.statusCode != 200) throw _failure(res, 'prepare the upload');

    final uploadUrl = _decode(res.body)['uploadUrl'];
    if (uploadUrl is! String || !uploadUrl.startsWith('https://')) {
      throw const OneDriveException(
        'OneDrive did not return an upload address. Try again.',
      );
    }
    return uploadUrl;
  }

  void _log(String what, Object error) {
    AppLog.w('OneDrive', '$what (${error.runtimeType})');
  }
}
