import 'package:chopper/chopper.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/jellyfin_api.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('parses the loudness served by the server plugin', () {
    final waveform = WaveformLoudnessDto.fromJson({
      'SampleDuration': 0.25,
      'WindowDuration': 0.75,
      'Samples': [-70, -23.5, -9, -14.25],
    });

    expect(waveform.sampleDuration, 0.25);
    expect(waveform.windowDuration, 0.75);
    expect(waveform.samples, [-70.0, -23.5, -9.0, -14.25]);
  });

  // A track the plugin has not measured answers 404, which is an answer; any other failure tells nothing about it.
  for (final (int status, String body, String outcome) in [
    (200, '{"SampleDuration": 0.25, "WindowDuration": 0.75, "Samples": [-31.5, -12.2]}', 'its loudness'),
    // Not measured yet, or not a track the user may see.
    (404, '', 'that it has none'),
    // A refused session, a failing server or proxy, or the page that a reverse proxy can give.
    (401, '', 'nothing'),
    (500, '', 'nothing'),
    (200, '<!DOCTYPE html><html><body>Jellyfin</body></html>', 'nothing'),
  ]) {
    test(
      'the loudness request answered $status ${body.isEmpty ? '' : '$body '}tells $outcome about the track',
      () async {
        final requested = <Uri>[];
        final client = ChopperClient(
          baseUrl: Uri.parse('https://waveform-fixture.server'),
          client: MockClient((request) async {
            requested.add(request.url);
            return http.Response(
              body,
              status,
              headers: {'content-type': body.startsWith('{') ? 'application/json; charset=utf-8' : 'text/html'},
            );
          }),
          services: [JellyfinApi.create(inForeground: true, verboseLogging: false, followRedirects: false)],
        );

        final response = await client.getService<JellyfinApi>().getWaveformLoudness(
          itemId: const BaseItemId('waveform-fixture-loudness-track'),
        );
        Object? answer;
        try {
          answer = JellyfinApiHelper.waveformLoudnessAnswer(response);
        } catch (e) {
          answer = e;
        }

        expect(requested.single.path, '/Waveform/waveform-fixture-loudness-track/Loudness');
        expect(answer, switch (outcome) {
          'its loudness' => isA<WaveformLoudnessDto>().having((waveform) => waveform.samples, 'samples', [
            -31.5,
            -12.2,
          ]),
          'that it has none' => isNull,
          _ => isNot(anyOf(isNull, isA<WaveformLoudnessDto>())),
        });
      },
    );
  }

  // A server without the plugin answers its info request with an error status, which is an answer, not a failure.
  for (final (int status, String body, bool? hasPlugin) in [
    (200, '{"SampleDuration": 0.1, "LoudnessWindowDuration": 0.4}', true),
    // A version of the plugin without the loudness.
    (200, '{"SampleDuration": 0.1}', false),
    // What a reverse proxy can answer for a path it does not know.
    (200, '<!DOCTYPE html><html><body>Jellyfin</body></html>', false),
    (200, '{"SampleDuration": "0.1", "LoudnessWindowDuration": "0.4"}', false),
    (200, '{}', false),
    (404, '', false),
    (400, '', false),
    // A refused session, a timeout or rate limit, or a failing server or proxy: nothing about the plugin.
    (401, '', null),
    (403, '', null),
    (408, '', null),
    (429, '', null),
    (500, '', null),
    (502, '<html><body>Bad Gateway</body></html>', null),
  ]) {
    test(
      'the plugin info request answered $status $body tells ${switch (hasPlugin) {
        true => 'that the plugin is there',
        false => 'that the plugin is not there',
        null => 'nothing about the plugin',
      }}',
      () async {
        final requested = <Uri>[];
        final client = ChopperClient(
          baseUrl: Uri.parse('https://waveform-fixture.server'),
          client: MockClient((request) async {
            requested.add(request.url);
            return http.Response(body, status);
          }),
          services: [JellyfinApi.create(inForeground: true, verboseLogging: false, followRedirects: false)],
        );

        final answer = await client.getService<JellyfinApi>().getWaveformInfo().then<Object?>(
          (response) => response,
          onError: (Object error) => error,
        );

        expect(requested.single.path, '/Waveform/Info');
        expect(answer, isA<Response<dynamic>>().having((response) => response.statusCode, 'statusCode', status));
        expect(JellyfinApiHelper.waveformPluginAnswer(answer! as Response<dynamic>), hasPlugin);
      },
    );
  }
}
