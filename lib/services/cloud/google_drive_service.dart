// lib/services/cloud/google_drive_service.dart
//
// F10 Phase 2. Google sign-in, plus the few Google Drive calls the
// phone needs:
//   - find or create the "J-Cloud" folder in the user's Drive;
//   - list and create folders inside it;
//   - create a resumable upload session, whose address is handed to
//     the laptop.
//
// The phone never uploads the file's bytes. The laptop sends the file
// straight to the upload-session address over its own connection.
//
// Permission: only drive.file. J-Cloud can see and change ONLY the
// files and folders it created itself; the rest of the user's Drive is
// invisible to it. That is why every save goes inside "J-Cloud".
//
// Security:
// - The Google access token stays on this phone. It is never sent to
//   the laptop or to the J-Cloud online server.
// - The upload-session address is itself a credential for that one
//   file. It goes to the laptop only (through the tunnel) and is never
//   logged.
// - Logs record only the error TYPE / code name.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:http/http.dart' as http;

import '../../utils/app_log.dart';
import 'cloud_source.dart';

/// A Google Drive / Google sign-in problem with a message that is safe
/// to show the user.
class GoogleDriveException extends CloudAccountException {
  const GoogleDriveException(
    super.message, {
    super.cancelled,
    super.needsSignIn,
  });
}

/// F7. The Google account picked for J-Cloud sign-in: a fresh ID token
/// for the J-Cloud online server, plus the account's email.
class GoogleIdentity {
  const GoogleIdentity({required this.idToken, required this.email});

  final String idToken;
  final String email;
}

class GoogleDriveService implements CloudFolderSource {
  GoogleDriveService._();

  static final GoogleDriveService instance = GoogleDriveService._();

  /// The project's "Web application" OAuth client ID. Google sign-in on
  /// Android needs it. It is public, not a secret. The Android OAuth
  /// clients (release + debug SHA-1) are matched by Google
  /// automatically.
  static const String _serverClientId =
      '190320561449-qmml9hl3q8s5r8aki1p3lk132o4b525f.apps.googleusercontent.com';

  static const List<String> _scopes = <String>[
    'https://www.googleapis.com/auth/drive.file',
  ];

  static const String _host = 'www.googleapis.com';
  static const String _folderMime = 'application/vnd.google-apps.folder';
  static const String _rootName = 'J-Cloud';
  static const Duration _timeout = Duration(seconds: 30);

  /// 10 pages x 200 = up to 2,000 folders in one folder.
  static const int _maxPages = 10;

  /// Drive ids are letters, digits, '-' and '_'. Anything else is
  /// refused before it is put into a search query.
  static final RegExp _safeId = RegExp(r'^[A-Za-z0-9_-]{1,200}$');

  static const String _signInEnded =
      'Your Google Drive sign-in has ended. Choose Save to Google Drive '
      'again to sign back in.';

  Future<void>? _starting;
  GoogleSignInAccount? _account;
  Future<String>? _rootLookup;

  @override
  String get displayName => 'Google Drive';

  @override
  String get rootLabel => _rootName;

  // ------------------------------------------------------------
  // SIGN-IN
  // ------------------------------------------------------------

  /// initialize() must run exactly once per app run.
  Future<void> _init() => _starting ??= _initialize();

  Future<void> _initialize() async {
    try {
      await GoogleSignIn.instance.initialize(serverClientId: _serverClientId);
    } catch (e) {
      // A failed start is not remembered, so the next tap tries again.
      _starting = null;
      _log('Google sign-in could not start', e);
      throw const GoogleDriveException(
        'Google sign-in could not start. Check the phone\'s internet '
        'connection and try again.',
      );
    }
  }

  /// The signed-in account, without showing anything. Null when nobody
  /// is signed in.
  Future<GoogleSignInAccount?> _quietAccount() async {
    await _init();
    final known = _account;
    if (known != null) return known;

    try {
      final attempt = GoogleSignIn.instance.attemptLightweightAuthentication();
      final account = attempt == null ? null : await attempt;
      _account = account;
      return account;
    } catch (e) {
      _log('Quiet sign-in failed', e);
      return null;
    }
  }

  /// A valid access token for drive.file. Tries silently first. Shows
  /// Google's sign-in / consent only when [interactive] is true.
  Future<String> _accessToken({required bool interactive}) async {
    final account = await _quietAccount();

    if (account != null) {
      try {
        final auth =
            await account.authorizationClient.authorizationForScopes(_scopes);
        if (auth != null) return auth.accessToken;
      } catch (e) {
        _log('Silent authorization failed', e);
      }
    }

    if (!interactive) {
      throw const GoogleDriveException(_signInEnded, needsSignIn: true);
    }

    try {
      final signedIn = account ??
          await GoogleSignIn.instance.authenticate(scopeHint: _scopes);
      _account = signedIn;
      final auth = await signedIn.authorizationClient.authorizeScopes(_scopes);
      return auth.accessToken;
    } on GoogleSignInException catch (e) {
      if (e.code == GoogleSignInExceptionCode.canceled) {
        throw const GoogleDriveException('Sign-in cancelled.', cancelled: true);
      }
      _log('Interactive sign-in failed', e);
      throw const GoogleDriveException(
        'Google sign-in did not complete. Try again.',
      );
    } catch (e) {
      _log('Interactive sign-in failed', e);
      throw const GoogleDriveException(
        'Google sign-in did not complete. Try again.',
      );
    }
  }

  @override
  Future<void> ensureSignedIn() async {
    await _accessToken(interactive: true);
  }

  /// True when a Google account is signed in on this phone.
  Future<bool> isSignedIn() async {
    try {
      return await _quietAccount() != null;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> signOut() async {
    try {
      await _init();
      await GoogleSignIn.instance.signOut();
    } catch (e) {
      // Nothing signed in is not an error worth showing.
      _log('Sign-out', e);
    } finally {
      _account = null;
    }
  }

  /// F10 Phase 3. The signed-in account's email, or null.
  Future<String?> accountEmail() async {
    try {
      return (await _quietAccount())?.email;
    } catch (_) {
      return null;
    }
  }

  /// Decode a JWT payload (base64url) without verification.
  /// Returns the parsed claims map, or null on failure.
  static Map<String, dynamic>? _decodeJwtPayload(String token) {
    try {
      final parts = token.split('.');
      if (parts.length != 3) return null;
      final payload = parts[1];
      final normalized = base64Url.normalize(payload);
      final bytes = base64Url.decode(normalized);
      final json = utf8.decode(bytes);
      final data = jsonDecode(json);
      if (data is Map<String, dynamic>) return data;
    } catch (_) {
      // ignore
    }
    return null;
  }

  /// F10 Phase 3. Asks Google to remove J-Cloud's access to the account,
  /// which also signs out on this phone. Returns false when Google could
  /// not be reached; the phone is then signed out locally anyway.
  Future<bool> disconnect() async {
    var revoked = false;
    try {
      await _init();
      await GoogleSignIn.instance.disconnect();
      revoked = true;
    } catch (e) {
      _log('Disconnect', e);
    }
    if (revoked) {
      _account = null;
    } else {
      await signOut();
    }
    return revoked;
  }

  // ------------------------------------------------------------
  // F7. SIGN IN TO J-CLOUD WITH GOOGLE
  // ------------------------------------------------------------

  /// Shows Google's account picker and returns a fresh ID token for the
  /// J-Cloud online server, which checks it with Google itself. No Drive
  /// permission is asked for here. The ID token is never logged or
  /// stored on the phone.
  ///
  /// The Google sign-in plugin holds one Google account per app, so the
  /// account picked here is also the one Google Drive saves then use.
  Future<GoogleIdentity> signInIdToken() async {
    await _init();

    try {
      final account = await GoogleSignIn.instance.authenticate();
      _account = account;

      final authCompletedAt = DateTime.now().millisecondsSinceEpoch;

      final idToken = account.authentication.idToken;
      if (idToken == null || idToken.isEmpty) {
        throw const GoogleDriveException(
          'Google did not confirm your account. Try again.',
        );
      }

      // Diagnostic: log authentication completion and token iat age (debug only)
      if (kDebugMode) {
        final claims = _decodeJwtPayload(idToken);
        int? iatAgeSeconds;
        if (claims != null && claims['iat'] is int) {
          final iat = claims['iat'] as int;
          final deviceNowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
          iatAgeSeconds = deviceNowSec - iat;
        }
        AppLog.d(
          'GoogleDrive',
          'google_auth_completed auth_completed_at_ms=$authCompletedAt '
              'iat_age_seconds=${iatAgeSeconds ?? 'unavailable'}',
        );
      }

      return GoogleIdentity(idToken: idToken, email: account.email);
    } on GoogleDriveException {
      rethrow;
    } on GoogleSignInException catch (e) {
      if (e.code == GoogleSignInExceptionCode.canceled) {
        throw const GoogleDriveException('Sign-in cancelled.', cancelled: true);
      }
      _log('Google account sign-in failed', e);
      throw const GoogleDriveException(
        'Google sign-in did not complete. Try again.',
      );
    } catch (e) {
      _log('Google account sign-in failed', e);
      throw const GoogleDriveException(
        'Google sign-in did not complete. Try again.',
      );
    }
  }

  // ------------------------------------------------------------
  // DRIVE CALLS
  // ------------------------------------------------------------

  Future<http.Response> _send(
    String method,
    Uri url, {
    Map<String, dynamic>? body,
    Map<String, String>? extraHeaders,
  }) async {
    final token = await _accessToken(interactive: false);

    final headers = <String, String>{
      'Authorization': 'Bearer $token',
      'Accept': 'application/json',
      ...?extraHeaders,
    };
    if (body != null) {
      headers['Content-Type'] = 'application/json; charset=UTF-8';
    }

    try {
      final Future<http.Response> call = method == 'POST'
          ? http.post(url, headers: headers, body: jsonEncode(body))
          : http.get(url, headers: headers);
      return await call.timeout(_timeout);
    } on TimeoutException {
      throw const GoogleDriveException(
        'Google Drive took too long to answer. Check the phone\'s '
        'connection and try again.',
      );
    } catch (e) {
      _log('Google Drive request failed', e);
      throw const GoogleDriveException(
        'Could not reach Google Drive. Check the phone\'s connection and '
        'try again.',
      );
    }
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

  /// Google's error reasons, e.g. "storageQuotaExceeded".
  Set<String> _reasons(http.Response res) {
    final reasons = <String>{};
    final error = _decode(res.body)['error'];
    if (error is Map) {
      final errors = error['errors'];
      if (errors is List) {
        for (final item in errors) {
          if (item is Map && item['reason'] is String) {
            reasons.add(item['reason'] as String);
          }
        }
      }
    }
    return reasons;
  }

  GoogleDriveException _failure(http.Response res, String action) {
    switch (res.statusCode) {
      case 401:
        return const GoogleDriveException(_signInEnded, needsSignIn: true);
      case 403:
        final reasons = _reasons(res);
        if (reasons.contains('storageQuotaExceeded')) {
          return const GoogleDriveException('Your Google Drive is full.');
        }
        if (reasons.contains('rateLimitExceeded') ||
            reasons.contains('userRateLimitExceeded')) {
          return const GoogleDriveException(
            'Google Drive is busy right now. Try again in a minute.',
          );
        }
        return const GoogleDriveException(
          'Google Drive refused access to that folder.',
        );
      case 404:
        return const GoogleDriveException(
          'That Google Drive folder no longer exists. Pick another one.',
        );
      case 429:
      case 500:
      case 502:
      case 503:
      case 504:
        return const GoogleDriveException(
          'Google Drive is busy right now. Try again in a minute.',
        );
    }
    return GoogleDriveException(
      'Google Drive could not $action (error ${res.statusCode}).',
    );
  }

  String _checkedId(String id) {
    if (!_safeId.hasMatch(id)) {
      throw const GoogleDriveException(
        'That Google Drive folder can\'t be used. Pick another one.',
      );
    }
    return id;
  }

  /// The id of the "J-Cloud" folder at the top of the user's Drive.
  /// Looked up every time (cheap), so a folder the user deleted or put in
  /// the bin is never used; a new one is created instead. Overlapping
  /// calls share one lookup, so two folders are never created at once.
  Future<String> _rootFolder() {
    return _rootLookup ??=
        _findOrCreateRoot().whenComplete(() => _rootLookup = null);
  }

  Future<String> _findOrCreateRoot() async {
    final res = await _send(
      'GET',
      Uri.https(_host, '/drive/v3/files', <String, String>{
        'q': "name = '$_rootName' and mimeType = '$_folderMime' "
            "and 'root' in parents and trashed = false",
        'fields': 'files(id)',
        'orderBy': 'createdTime',
        'pageSize': '10',
        'spaces': 'drive',
      }),
    );
    if (res.statusCode != 200) throw _failure(res, 'open the J-Cloud folder');

    final files = _decode(res.body)['files'];
    if (files is List) {
      for (final item in files) {
        if (item is Map && item['id'] is String) {
          return _checkedId(item['id'] as String);
        }
      }
    }

    final created = await _create('root', _rootName);
    return created.id;
  }

  Future<CloudFolder> _create(String parent, String name) async {
    final res = await _send(
      'POST',
      Uri.https(_host, '/drive/v3/files', <String, String>{
        'fields': 'id,name',
      }),
      body: <String, dynamic>{
        'name': name,
        'mimeType': _folderMime,
        'parents': <String>[parent],
      },
    );
    if (res.statusCode != 200) throw _failure(res, 'create the folder');

    final data = _decode(res.body);
    final id = data['id'];
    final created = data['name'];
    if (id is! String) {
      throw const GoogleDriveException(
        'Google Drive did not confirm the new folder. Go back and check.',
      );
    }
    return CloudFolder(
      id: _checkedId(id),
      name: created is String ? created : name,
    );
  }

  /// Folders inside [folderId], or inside "J-Cloud" when null.
  /// Files are left out: the user is choosing a destination.
  @override
  Future<List<CloudFolder>> listFolders(String? folderId) async {
    final parent = _checkedId(folderId ?? await _rootFolder());
    final folders = <CloudFolder>[];
    String? pageToken;
    var pages = 0;

    do {
      pages += 1;
      final params = <String, String>{
        'q': "'$parent' in parents and mimeType = '$_folderMime' "
            'and trashed = false',
        'fields': 'nextPageToken,files(id,name)',
        'pageSize': '200',
        'spaces': 'drive',
      };
      if (pageToken != null) params['pageToken'] = pageToken;

      final res =
          await _send('GET', Uri.https(_host, '/drive/v3/files', params));
      if (res.statusCode != 200) throw _failure(res, 'open that folder');

      final data = _decode(res.body);
      final files = data['files'];
      if (files is List) {
        for (final item in files) {
          if (item is Map) {
            final id = item['id'];
            final name = item['name'];
            if (id is String && name is String && _safeId.hasMatch(id)) {
              folders.add(CloudFolder(id: id, name: name));
            }
          }
        }
      }

      final next = data['nextPageToken'];
      pageToken = next is String && next.isNotEmpty ? next : null;
    } while (pageToken != null && pages < _maxPages);

    folders.sort(
      (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
    );
    return folders;
  }

  /// Creates a folder inside [parentId] (inside "J-Cloud" when null).
  /// Google Drive allows two folders with the same name; nothing is
  /// merged or overwritten.
  @override
  Future<CloudFolder> createFolder(String? parentId, String name) async {
    final clean = name.trim();
    if (clean.isEmpty) {
      throw const GoogleDriveException('Enter a folder name.');
    }
    final parent = _checkedId(parentId ?? await _rootFolder());
    return _create(parent, clean);
  }

  /// Asks Google Drive for a resumable upload address for [fileName]
  /// inside [folderId] (inside "J-Cloud" when null). An existing file
  /// with the same name is never overwritten: Drive keeps both.
  Future<String> createUploadSession({
    required String? folderId,
    required String fileName,
    required int totalBytes,
  }) async {
    final parent = _checkedId(folderId ?? await _rootFolder());

    final res = await _send(
      'POST',
      Uri.https(_host, '/upload/drive/v3/files', <String, String>{
        'uploadType': 'resumable',
        'fields': 'id,name,size',
      }),
      extraHeaders: <String, String>{
        'X-Upload-Content-Length': '$totalBytes',
      },
      body: <String, dynamic>{
        'name': fileName,
        'parents': <String>[parent],
      },
    );
    if (res.statusCode != 200) throw _failure(res, 'prepare the upload');

    // Same rules the laptop checks, so a bad address fails here first.
    final location = res.headers['location'];
    final uri = location == null ? null : Uri.tryParse(location);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host != _host ||
        !uri.path.startsWith('/upload/drive/') ||
        !uri.query.contains('upload_id=')) {
      throw const GoogleDriveException(
        'Google Drive did not return an upload address. Try again.',
      );
    }
    return location!;
  }

  void _log(String what, Object error) {
    final type = error is GoogleSignInException
        ? 'GoogleSignInException ${error.code.name}'
        : '${error.runtimeType}';
    AppLog.w('GoogleDrive', '$what ($type)');
  }
}
