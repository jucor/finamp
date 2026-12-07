import 'dart:convert';
import 'dart:io';

import 'package:chopper/chopper.dart';
import 'package:finamp/components/PlayerScreen/progress_waveform.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/downloads_service_backend.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/waveform_provider.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:http/http.dart' as http;

const _trackId = BaseItemId('waveform-fixture-track');

final _waveform = [-70.0, -9.5, -21.25];

/// A server with or without the Waveform plugin, which records the
/// waveforms asked for.
class FixtureApi extends Fake implements JellyfinApiHelper {
  FixtureApi({this.hasPlugin = true});

  final bool hasPlugin;
  final requested = <BaseItemId>[];

  @override
  Future<bool> hasWaveformPlugin() async => hasPlugin;

  @override
  Future<List<double>> getWaveformLoudness({required BaseItemId itemId}) async {
    requested.add(itemId);
    return _waveform;
  }

  @override
  Future<PublicSystemInfoResult?> loadServerPublicInfo({Duration? timeout}) async => PublicSystemInfoResult();

  @override
  Future<PublicUsersResponse> loadPublicUsers() async => PublicUsersResponse(users: []);
}

Future<ProviderContainer> _container(FixtureApi api, {bool isOffline = false, List<double>? stored}) async {
  GetIt.instance.registerSingleton<JellyfinApiHelper>(api);
  GetIt.instance.registerSingleton<DownloadsService>(FixtureDownloads(stored));
  addTearDown(GetIt.instance.reset);
  final settings = FinampSettings(
    downloadLocations: [],
    downloadLocationsMap: {},
    tabSortBy: {},
    tabSortOrder: {},
    homeScreenConfiguration: const FinampHomeScreenConfiguration(actions: [], sections: []),
    gridImageSize: 160,
    homeScreenImageSize: 160,
    deviceId: 'waveform-test',
    isOffline: isOffline,
  );
  final container = ProviderContainer(
    overrides: [
      finampSettingsProvider.overrideWith((ref) => Stream.value(settings)),
      FinampUserHelper.finampCurrentUserProvider.overrideWithValue(
        FinampUser(
          id: 'waveform-fixture-user',
          publicAddress: 'https://waveform-fixture.server',
          localAddress: 'http://192.0.2.10:8096',
          preferLocalNetwork: false,
          isLocal: false,
          accessToken: 'waveform-fixture-token',
          serverId: 'waveform-fixture-server',
        ),
      ),
    ],
  );
  addTearDown(container.dispose);
  await container.read(finampSettingsProvider.future);
  return container;
}

/// The waveform [container] gives for [_trackId].
Future<List<double>?> _readWaveform(ProviderContainer container) =>
    container.listen(waveformProvider(_trackId).future, (_, _) {}).read();

/// Loudness measured with ffmpeg's ebur128 filter on pink noise, in LUFS.
final _fixtures = (jsonDecode(File('test/waveform_loudness_fixtures.json').readAsStringSync()) as Map<String, dynamic>)
    .map(
      (name, samples) => MapEntry(name, [for (final sample in samples as List<dynamic>) (sample as num).toDouble()]),
    );

/// The heights of a 300 px waveform of [samples] between [from] and [to] s,
/// away from the loudness window around each change of level.
List<double> _heightsBetween(List<double> samples, double from, double to) {
  final heights = waveformHeights(samples, (300 / ProgressWaveform.pointSpacing).floor() + 1);
  return [
    for (var i = 0; i < heights.length; i++)
      if (i * samples.length ~/ heights.length * 0.1 >= from + 0.5 &&
          (i + 1) * samples.length ~/ heights.length * 0.1 <= to - 0.5)
        heights[i],
  ];
}

/// Keeps [stored] as the waveform of [_trackId]'s download.
class FixtureDownloads extends Fake implements DownloadsService {
  FixtureDownloads(this.stored);

  final List<double>? stored;

  @override
  final syncBuffer = FixtureSyncBuffer();

  @override
  DownloadedLoudness? getWaveformDownload({required BaseItemId itemId}) =>
      itemId == _trackId && stored != null ? DownloadedLoudness(isarId: 0, samples: stored!) : null;
}

class FixtureSyncBuffer extends Fake implements DownloadsSyncService {
  @override
  void storeWaveform(int isarId, List<double> samples) {}
}

void main() {
  // A server without the plugin answers with an error status, which is an answer.
  for (final (int status, String body, bool? hasPlugin) in [
    (200, '{"SampleDuration": 0.1, "LoudnessWindowDuration": 0.4}', true),
    (200, '<!DOCTYPE html><html><body>Jellyfin</body></html>', false),
    (404, '', false),
    (502, '<html><body>Bad Gateway</body></html>', null),
  ]) {
    test('the plugin info answered $status $body tells $hasPlugin', () {
      final response = Response<dynamic>(http.Response(body, status), null);

      expect(JellyfinApiHelper.waveformPluginAnswer(response), hasPlugin);
    });
  }

  test('gives the waveform of a track from a server with the Waveform plugin', () async {
    final api = FixtureApi();

    expect(await _readWaveform(await _container(api)), _waveform);
    expect(api.requested, [_trackId]);
  });

  test('asks for no waveform from a server without the Waveform plugin', () async {
    final api = FixtureApi(hasPlugin: false);

    expect(await _readWaveform(await _container(api)), isNull);
    expect(api.requested, isEmpty);
  });

  test('a staircase 0, 3, 6, 10, 15, 20 and 30 dB below the reference falls by the bands', () {
    for (final (step, middle) in [(0, 1.0), (1, 0.75), (2, 0.575), (3, 0.375), (4, 0.2), (5, 0.075), (6, 0.0)]) {
      expect(
        _heightsBetween(_fixtures['staircase']!, step * 10, step * 10 + 10),
        everyElement(closeTo(middle, 0.05)),
        reason: 'step $step',
      );
    }
  });

  test('a quiet intro 20 dB below the rest stands out', () {
    final quietIntro = _fixtures['quietIntro']!;

    expect(_heightsBetween(quietIntro, 0, 15), everyElement(lessThanOrEqualTo(0.15)));
    expect(_heightsBetween(quietIntro, 15, 75), everyElement(greaterThanOrEqualTo(0.9)));
  });

  test('the same music 15 dB quieter draws the same', () {
    expect(
      _heightsBetween(_fixtures['staircase15dBQuieter']!, 0, 75),
      pairwiseCompare<double, double>(
        _heightsBetween(_fixtures['staircase']!, 0, 75),
        (expected, actual) => (expected - actual).abs() <= 0.05,
        'within 0.05 of',
      ),
    );
  });

  test('draws the silhouette played and grey, the line played, buffered and not', () {
    const played = Color(0xFFE0A030);
    const buffered = Color(0x99101820);
    const unplayed = Color(0x59101820);
    const silhouette = Color(0x38FFFFFF);
    final painter = WaveformPainter(
      samples: List.filled(200, -12.0),
      progress: 0.25,
      buffered: 0.5,
      playedColor: played,
      bufferedColor: buffered,
      unplayedColor: unplayed,
      silhouetteColor: silhouette,
    );

    expect(
      (Canvas canvas) => painter.paint(canvas, const Size(300, 40)),
      paints
        ..clipRect(rect: const Rect.fromLTRB(0, 0, 75, 40))
        ..path(color: played, includes: [const Offset(40, 0.5), const Offset(40, 39.5)])
        ..clipRect(rect: const Rect.fromLTRB(75, 0, 300, 40))
        ..path(color: silhouette, includes: [const Offset(200, 0.5), const Offset(200, 39.5)])
        ..line(p1: const Offset(0, 20), p2: const Offset(75, 20), color: played)
        ..line(p1: const Offset(75, 20), p2: const Offset(150, 20), color: buffered)
        ..line(p1: const Offset(150, 20), p2: const Offset(300, 20), color: unplayed),
    );
  });

  for (final isOffline in [false, true]) {
    test('gives the waveform stored with a downloaded track ${isOffline ? 'offline' : 'online'}', () async {
      final stored = [-16.5, -42.0, -8.25];
      final api = FixtureApi();

      expect(await _readWaveform(await _container(api, isOffline: isOffline, stored: stored)), stored);
      expect(api.requested, isEmpty);
    });
  }
}
