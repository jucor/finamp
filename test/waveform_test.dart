import 'package:chopper/chopper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

void main() {
  // A server without the plugin answers 404; a captive portal, a proxy or a
  // failing server tells nothing.
  for (final (int status, String body, bool? hasPlugin) in [
    (200, '{"SampleDuration": 0.1, "LoudnessWindowDuration": 0.4}', true),
    (404, '', false),
    (200, '<!DOCTYPE html><html><body>Sign in to the Wi-Fi</body></html>', null),
    (302, '', null),
    (407, '', null),
    (502, '<html><body>Bad Gateway</body></html>', null),
  ]) {
    test('the plugin info answered $status $body tells $hasPlugin', () {
      final response = Response<dynamic>(http.Response(body, status), null);

      expect(JellyfinApiHelper.waveformPluginAnswer(response), hasPlugin);
    });
  }
}
