import 'package:chopper/chopper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

void main() {
  // 404 is no plugin; a failing server or proxy tells nothing.
  for (final (int status, String body, bool? hasPlugin) in [
    (200, '{"SampleDuration": 0.1, "LoudnessWindowDuration": 0.4}', true),
    (404, '', false),
    (502, '', null),
  ]) {
    test('the plugin info answered $status tells $hasPlugin', () {
      expect(JellyfinApiHelper.waveformPluginAnswer(Response<dynamic>(http.Response(body, status), null)), hasPlugin);
    });
  }
}
