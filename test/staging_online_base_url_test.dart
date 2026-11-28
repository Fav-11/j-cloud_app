// Runtime check of the Package D D2 build-time staging override.
//
// String.fromEnvironment is replaced at compile time, so this file only
// proves the contract when it is run once per dart-define. Run all three:
//
//   flutter test test/staging_online_base_url_test.dart
//   flutter test test/staging_online_base_url_test.dart \
//     --dart-define=JCLOUD_ONLINE_BASE_URL=http://127.0.0.1:9123/
//   flutter test test/staging_online_base_url_test.dart \
//     --dart-define=JCLOUD_ONLINE_BASE_URL=https://u:p@staging.test?q=1
//
// Not covered here: the release-mode guard. kReleaseMode is always false
// under flutter test, so "a define cannot redirect a release build" stays
// a source-level assertion until a release build is exercised.
import 'package:flutter_test/flutter_test.dart';
import 'package:my_cloud_app/services/api_service.dart';

const _define = String.fromEnvironment('JCLOUD_ONLINE_BASE_URL');
const _production = ApiService.productionOnlineBaseUrl;

/// The contract the endpoint must satisfy in every configuration.
bool _isPlainHttpUrl(String value) {
  final uri = Uri.tryParse(value);
  if (uri == null) return false;
  return (uri.scheme == 'https' || uri.scheme == 'http') &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty &&
      !uri.hasQuery &&
      !uri.hasFragment;
}

void main() {
  setUp(() {
    // Make it obvious which configuration this run used.
    // ignore: avoid_print
    print('define: ${_define.isEmpty ? '<none>' : _define}');
  });

  test('the resolved endpoint is always a plain http(s) URL with no credentials',
      () {
    final url = Uri.parse(ApiService.defaultOnlineBaseUrl);
    expect(['http', 'https'], contains(url.scheme));
    expect(url.host, isNotEmpty);
    expect(url.userInfo, isEmpty);
    expect(url.hasQuery, isFalse);
    expect(url.hasFragment, isFalse);
    expect(ApiService.defaultOnlineBaseUrl.endsWith('/'), isFalse);
  });

  test('an unusable define falls back to the production endpoint', () {
    if (_define.isNotEmpty && _isPlainHttpUrl(_define)) {
      // ignore: avoid_print
      print('skipped: a usable define is set');
      return;
    }
    expect(ApiService.defaultOnlineBaseUrl, _production);
  });

  test('a usable define is honoured, with trailing slashes removed', () {
    if (!_isPlainHttpUrl(_define)) {
      // ignore: avoid_print
      print('skipped: no usable define is set');
      return;
    }
    expect(
      ApiService.defaultOnlineBaseUrl,
      _define.replaceFirst(RegExp(r'/+$'), ''),
    );
  });

  test('the production endpoint has not been rewritten by a staging define', () {
    expect(ApiService.productionOnlineBaseUrl,
        'https://j-cloud-online.fastapicloud.dev');
  });
}