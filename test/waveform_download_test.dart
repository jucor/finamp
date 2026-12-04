import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:background_downloader/background_downloader.dart';
import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/downloads_service_backend.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/waveform_provider.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:isar/isar.dart';

final _waveform = WaveformLoudnessDto(sampleDuration: 0.25, windowDuration: 0.75, samples: [-70.0, -9.5, -21.3]);

/// Answers every waveform request with [answer], and records the requested ids.
class FixtureApi extends Fake implements JellyfinApiHelper {
  Future<WaveformLoudnessDto?> Function() answer = () async => _waveform;
  final requested = <String>[];

  @override
  Future<WaveformLoudnessDto?> getWaveformLoudness({required BaseItemId itemId}) {
    requested.add(itemId.raw);
    return answer();
  }
}

/// Logged in: runs the hooks waiting for a user at once.
class FixtureUserHelper extends Fake implements FinampUserHelper {
  @override
  final currentUser = FinampUser(
    id: 'waveform-download-test-user',
    publicAddress: 'https://waveform-download-test.server',
    localAddress: 'http://192.0.2.20:8096',
    preferLocalNetwork: false,
    isLocal: false,
    accessToken: 'waveform-download-test-token',
    serverId: 'waveform-download-test-server',
  );

  @override
  void runUserHook(void Function() func) => func();
}

class FixtureTaskQueue extends Fake implements IsarTaskQueue {
  @override
  Future<void> remove(DownloadItem item) async {}
}

class FixtureDownloads extends Fake implements DownloadsService {
  @override
  final downloadTaskQueue = FixtureTaskQueue();

  @override
  void updateItemState(DownloadItem item, DownloadItemState newState, {bool alwaysPut = false}) {
    item.state = newState;
    GetIt.instance<Isar>().downloadItems.putSync(item, saveLinks: false);
  }
}

/// The Isar library the app ships for each desktop platform, from the isar_flutter_libs package.
Map<Abi, String> _isarLibraries() {
  final config = File('.dart_tool/package_config.json').absolute;
  final packages = (jsonDecode(config.readAsStringSync()) as Map<String, dynamic>)['packages'] as List<dynamic>;
  final rootUri = packages.cast<Map<String, dynamic>>().firstWhere((p) => p['name'] == 'isar_flutter_libs')['rootUri'];
  final package = config.uri.resolve(rootUri.toString().endsWith('/') ? '$rootUri' : '$rootUri/');
  final macos = package.resolve('macos/libisar.dylib').toFilePath();
  return {
    Abi.linuxX64: package.resolve('linux/libisar.so').toFilePath(),
    Abi.macosArm64: macos,
    Abi.macosX64: macos,
    Abi.windowsX64: package.resolve('windows/isar.dll').toFilePath(),
  };
}

/// A downloaded track in [isar], in [state].
DownloadItem _track(Isar isar, String id, {DownloadItemState state = DownloadItemState.complete}) {
  final track = DownloadStub.fromItem(
    type: DownloadItemType.track,
    item: BaseItemDto(id: BaseItemId(id), name: id, type: 'Audio'),
  ).asItem(null)..state = state;
  isar.writeTxnSync(() => isar.downloadItems.putSync(track));
  return track;
}

/// Puts the app's settings, through which a track's file is located, online unless [isOffline].
Future<void> _putSettings({bool isOffline = false}) => Hive.box<FinampSettings>('FinampSettings').put(
  'FinampSettings',
  FinampSettings(
    downloadLocations: [],
    downloadLocationsMap: {},
    tabSortBy: {},
    tabSortOrder: {},
    homeScreenConfiguration: const FinampHomeScreenConfiguration(actions: [], sections: []),
    gridImageSize: 160,
    homeScreenImageSize: 160,
    deviceId: 'waveform-download-test',
    isOffline: isOffline,
  ),
);

List<double>? _storedSamples(Isar isar, DownloadStub track) =>
    isar.downloadedLoudness.getSync(track.isarId)?.loudnessDto?.samples;

void main() {
  final isarLibrary = _isarLibraries()[Abi.current()];
  if (isarLibrary == null) {
    test('waveforms of downloaded tracks', () {}, skip: 'Isar ships no library for ${Abi.current()}');
    return;
  }
  late Directory directory;
  late Isar isar;
  late FixtureApi api;
  late DownloadsSyncService sync;
  late DownloadsDeleteService delete;

  /// Whether the server has the Waveform plugin, as waveformPluginProvider answers: null when unknown.
  late Future<bool?> Function() pluginAnswer;

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('finamp-waveform-download-test-');
    await Isar.initializeIsarCore(libraries: {Abi.current(): isarLibrary});
    isar = await Isar.open(
      [DownloadItemSchema, IsarTaskDataSchema, FinampUserSchema, DownloadedLyricsSchema, DownloadedLoudnessSchema],
      directory: directory.path,
      name: 'waveform-download-test',
    );
    Hive.init(directory.path);
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
    await Hive.openBox<FinampSettings>('FinampSettings', bytes: Uint8List(0));
  });

  tearDownAll(() async {
    await isar.close(deleteFromDisk: true);
    await Hive.close();
    await directory.delete(recursive: true);
  });

  setUp(() async {
    await _putSettings();
    isar.writeTxnSync(isar.clearSync);
    api = FixtureApi();
    pluginAnswer = () async => true;
    final container = ProviderContainer(overrides: [waveformPluginProvider.overrideWith((ref) => pluginAnswer())]);
    addTearDown(container.dispose);
    GetIt.instance
      ..registerSingleton<Isar>(isar)
      ..registerSingleton<JellyfinApiHelper>(api)
      ..registerSingleton<FinampUserHelper>(FixtureUserHelper())
      ..registerSingleton<ProviderContainer>(container);
    final downloads = FixtureDownloads();
    sync = DownloadsSyncService(downloads);
    delete = DownloadsDeleteService(downloads);
  });

  tearDown(() => GetIt.instance.reset());

  group('downloading a track', () {
    test('stores the waveform the server has for it', () async {
      final track = _track(isar, 'track-with-waveform', state: DownloadItemState.enqueued);

      await sync.downloadWaveform(track);

      expect(api.requested, ['track-with-waveform']);
      expect(_storedSamples(isar, track), _waveform.samples);
    });

    test('asks for no waveform when the server has no Waveform plugin', () async {
      final track = _track(isar, 'track-on-server-without-plugin', state: DownloadItemState.enqueued);
      pluginAnswer = () async => false;

      await sync.downloadWaveform(track);

      expect(api.requested, isEmpty);
      expect(isar.downloadedLoudness.countSync(), 0);
    });

    test('remembers when the server had no loudness for it', () async {
      final track = _track(isar, 'track-without-waveform', state: DownloadItemState.enqueued);
      // What JellyfinApiHelper.getWaveformLoudness returns on a 404.
      api.answer = () async => null;
      final before = DateTime.now();

      await sync.downloadWaveform(track);

      final stored = isar.downloadedLoudness.getSync(track.isarId);
      expect(stored?.loudnessDto, isNull);
      expect(stored?.missingAt, isNotNull);
      expect(stored!.missingAt!.isBefore(before), isFalse);
      expect(stored.missingAt!.isAfter(DateTime.now()), isFalse);
    });

    test('keeps the loudness exactly, in two bytes a sample', () async {
      final track = _track(isar, 'four-minute-track', state: DownloadItemState.enqueued);
      // 4 minutes, one decimal as the server sends them, from silence to above 0 LUFS.
      final samples = [for (var i = 0; i < 2400; i++) (-700 + (i * 37) % 760) / 10];
      api.answer = () async => WaveformLoudnessDto(sampleDuration: 0.1, windowDuration: 0.4, samples: samples);

      await sync.downloadWaveform(track);

      expect(_storedSamples(isar, track), samples);
      expect(isar.downloadedLoudness.getSync(track.isarId)!.tenths, hasLength(2 * samples.length));
    });

    test('does not fail when the request fails', () async {
      final track = _track(isar, 'track-on-failing-server', state: DownloadItemState.enqueued);
      api.answer = () async => throw const SocketException('fixture: connection reset');

      await sync.downloadWaveform(track).then((_) {}, onError: (Object e) => fail('The download failed: $e'));
      expect(isar.downloadedLoudness.countSync(), 0);
    });

    testWidgets('gives up after WaveformFetch.timeout when the server does not answer', (tester) async {
      final track = _track(isar, 'track-on-silent-server', state: DownloadItemState.enqueued);
      api.answer = () => Completer<WaveformLoudnessDto?>().future;
      // Made in the test's fake time, like the timeout.
      final sync = DownloadsSyncService(FixtureDownloads());

      var done = false;
      unawaited(sync.downloadWaveform(track).then((_) => done = true));
      await tester.pump(WaveformFetch.timeout + const Duration(milliseconds: 1));

      expect(done, isTrue);
      expect(isar.downloadedLoudness.countSync(), 0);
    });

    test('stores nothing for a track deleted while its waveform was fetched', () async {
      final track = _track(isar, 'track-deleted-meanwhile', state: DownloadItemState.enqueued);
      api.answer = () async {
        await delete.deleteDownload(track);
        return _waveform;
      };

      await sync.downloadWaveform(track);

      expect(isar.downloadedLoudness.countSync(), 0);
    });

    test('fetches the waveforms of several tracks one after the other', () async {
      final first = _track(isar, 'first-track', state: DownloadItemState.enqueued);
      final second = _track(isar, 'second-track', state: DownloadItemState.enqueued);
      final firstAnswer = Completer<WaveformLoudnessDto?>();
      final answers = [firstAnswer.future, Future.value(_waveform)];
      api.answer = () => answers.removeAt(0);

      final fetches = [sync.downloadWaveform(first), sync.downloadWaveform(second)];
      await pumpEventQueue();
      expect(api.requested, ['first-track']);

      firstAnswer.complete(_waveform);
      await Future.wait(fetches);
      expect(api.requested, ['first-track', 'second-track']);
      expect(_storedSamples(isar, first), _waveform.samples);
      expect(_storedSamples(isar, second), _waveform.samples);
    });

    test('goes on with the next track when storing a waveform fails', () async {
      final broken = _track(isar, 'track-with-unstorable-waveform', state: DownloadItemState.enqueued);
      final next = _track(isar, 'next-track', state: DownloadItemState.enqueued);
      // NaN cannot be stored.
      final answers = [
        Future.value(WaveformLoudnessDto(sampleDuration: 0.2, windowDuration: 0.6, samples: [double.nan])),
        Future.value(_waveform),
      ];
      api.answer = () => answers.removeAt(0);

      await Future.wait([
        sync.downloadWaveform(broken),
        sync.downloadWaveform(next),
      ]).then((_) {}, onError: (Object e) => fail('Storing a waveform failed: $e'));

      expect(_storedSamples(isar, next), _waveform.samples);
    });

    test('asks the server once for a track asked for again while it waits', () async {
      final track = _track(isar, 'track-asked-twice', state: DownloadItemState.enqueued);

      await Future.wait([sync.downloadWaveform(track), sync.downloadWaveform(track)]);

      expect(api.requested, ['track-asked-twice']);
      expect(_storedSamples(isar, track), _waveform.samples);
    });

    test('fetches the waveform again for a track downloaded again', () async {
      final track = _track(isar, 'track-downloaded-twice', state: DownloadItemState.enqueued);
      await sync.downloadWaveform(track);
      await delete.deleteDownload(track);
      expect(isar.downloadedLoudness.countSync(), 0);
      isar.writeTxnSync(() => isar.downloadItems.putSync(track..state = DownloadItemState.enqueued));

      await sync.downloadWaveform(track);

      expect(api.requested, ['track-downloaded-twice', 'track-downloaded-twice']);
      expect(_storedSamples(isar, track), _waveform.samples);
    });

    test('does not ask the server for the waveforms still waiting once offline', () async {
      final first = _track(isar, 'track-fetched-online', state: DownloadItemState.enqueued);
      final waiting = _track(isar, 'track-waiting-when-offline', state: DownloadItemState.enqueued);
      final firstAnswer = Completer<WaveformLoudnessDto?>();
      api.answer = () => firstAnswer.future;

      final fetches = [sync.downloadWaveform(first), sync.downloadWaveform(waiting)];
      await pumpEventQueue();
      await _putSettings(isOffline: true);
      firstAnswer.complete(_waveform);
      await Future.wait(fetches);

      expect(api.requested, ['track-fetched-online']);
    });
  });

  test('deleting a downloaded track deletes its waveform', () async {
    final track = _track(isar, 'deleted-track');
    final kept = _track(isar, 'kept-track');
    isar.writeTxnSync(() {
      isar.downloadedLoudness.putSync(DownloadedLoudness.fromItem(item: _waveform, isarId: track.isarId));
      isar.downloadedLoudness.putSync(DownloadedLoudness.fromItem(item: _waveform, isarId: kept.isarId));
    });

    await delete.deleteDownload(track);

    expect(isar.downloadedLoudness.getSync(track.isarId), isNull);
    expect(_storedSamples(isar, kept), _waveform.samples);
  });

  test('fetching the missing waveforms fetches those of downloaded tracks, and only those', () async {
    final missing = _track(isar, 'downloaded-without-waveform');
    // Downloaded, and to be downloaded again with other settings.
    final redownloaded = _track(isar, 'downloaded-to-transcode', state: DownloadItemState.needsRedownloadComplete);
    final kept = _track(isar, 'downloaded-with-waveform');
    final keptWaveform = WaveformLoudnessDto(sampleDuration: 0.2, windowDuration: 0.6, samples: [-17.5, -11.0]);
    isar.writeTxnSync(
      () => isar.downloadedLoudness.putSync(DownloadedLoudness.fromItem(item: keptWaveform, isarId: kept.isarId)),
    );
    // A track still being downloaded gets its waveform from its download.
    _track(isar, 'enqueued-track', state: DownloadItemState.enqueued);
    _track(isar, 'not-downloaded-track', state: DownloadItemState.notDownloaded);
    // A downloaded album, which has no waveform.
    final album = DownloadStub.fromItem(
      type: DownloadItemType.collection,
      item: BaseItemDto(id: const BaseItemId('downloaded-album'), name: 'downloaded-album', type: 'MusicAlbum'),
    ).asItem(null)..state = DownloadItemState.complete;
    isar.writeTxnSync(() => isar.downloadItems.putSync(album));

    expect(await sync.downloadMissingWaveforms(), isTrue);

    expect(api.requested, unorderedEquals(['downloaded-without-waveform', 'downloaded-to-transcode']));
    expect(_storedSamples(isar, missing), _waveform.samples);
    expect(_storedSamples(isar, redownloaded), _waveform.samples);
    expect(_storedSamples(isar, kept), keptWaveform.samples);
  });

  test('fetching the missing waveforms asks again for a track the server had no loudness for a day later', () async {
    final now = DateTime.now();
    final checkedLately = _track(isar, 'checked-an-hour-ago');
    final checkedLong = _track(isar, 'checked-25-hours-ago');
    isar.writeTxnSync(() {
      isar.downloadedLoudness.putSync(
        DownloadedLoudness.missing(isarId: checkedLately.isarId, at: now.subtract(const Duration(hours: 1))),
      );
      isar.downloadedLoudness.putSync(
        DownloadedLoudness.missing(isarId: checkedLong.isarId, at: now.subtract(const Duration(hours: 25))),
      );
    });

    expect(await sync.downloadMissingWaveforms(), isTrue);

    expect(api.requested, ['checked-25-hours-ago']);
    expect(_storedSamples(isar, checkedLong), _waveform.samples);
    expect(isar.downloadedLoudness.getSync(checkedLately.isarId)?.loudnessDto, isNull);
  });

  test('fetching the missing waveforms does not remember a failed request', () async {
    final track = _track(isar, 'downloaded-on-failing-server');
    api.answer = () async => throw const SocketException('fixture: connection reset');

    expect(await sync.downloadMissingWaveforms(), isTrue);
    api.answer = () async => _waveform;
    expect(await sync.downloadMissingWaveforms(), isTrue);

    expect(api.requested, ['downloaded-on-failing-server', 'downloaded-on-failing-server']);
    expect(_storedSamples(isar, track), _waveform.samples);
  });

  test('fetching the missing waveforms asks for nothing from a server without the Waveform plugin', () async {
    _track(isar, 'downloaded-from-server-without-plugin');
    pluginAnswer = () async => false;

    // Done, as there is nothing to fetch.
    expect(await sync.downloadMissingWaveforms(), isTrue);
    expect(api.requested, isEmpty);
  });

  test('fetching the missing waveforms asks for nothing in offline mode', () async {
    _track(isar, 'downloaded-before-going-offline');
    await _putSettings(isOffline: true);

    // Not done: to try again online.
    expect(await sync.downloadMissingWaveforms(), isFalse);
    expect(api.requested, isEmpty);
  });

  test('fetching the missing waveforms does not fail when asking for the plugin fails', () async {
    _track(isar, 'downloaded-when-the-plugin-check-fails');
    pluginAnswer = () async => throw StateError('fixture: settings not loaded yet');

    final done = await sync.downloadMissingWaveforms().then(
      (done) => done,
      onError: (Object e) => fail('Fetching failed: $e'),
    );
    expect(done, isFalse);
    expect(api.requested, isEmpty);
  });

  test('fetching the missing waveforms is to be tried again when the server cannot tell about the plugin', () async {
    _track(isar, 'downloaded-when-the-plugin-answer-is-unknown');
    pluginAnswer = () async => null;

    expect(await sync.downloadMissingWaveforms(), isFalse);
    expect(api.requested, isEmpty);
  });

  // One test, as background_downloader gives its updates to a single listener, so only one DownloadsService can be
  // made, and the futures it keeps belong to the fake time of the test that made it.
  testWidgets('an automatic resync of the downloads fetches the waveforms missing for downloaded tracks', (
    tester,
  ) async {
    // The desktop downloader stands in for Android's, which needs the platform.
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    FileDownloader(persistentStorage: IsarPersistentStorage());
    debugDefaultTargetPlatformOverride = null;
    final downloads = DownloadsService();

    // Without a resync at startup, nothing is fetched.
    _track(isar, 'downloaded-with-resync-on-startup-off');
    FinampSetters.setResyncOnStartup(false);
    await downloads.startQueues();
    await tester.pump(const Duration(seconds: 11));
    expect(api.requested, isEmpty);

    // A resync at startup fetches them once the queues have run, which they do 10 s after the app starts.
    FinampSetters.setResyncOnStartup(true);
    await downloads.startQueues();
    await tester.pump(const Duration(seconds: 9));
    expect(api.requested, isEmpty);
    await tester.pump(const Duration(seconds: 2));
    expect(api.requested, ['downloaded-with-resync-on-startup-off']);
    expect(isar.downloadedLoudness.countSync(), 1);

    // A resync started offline fetches them once the queues restart online, which going online does.
    _track(isar, 'downloaded-before-starting-offline');
    await _putSettings(isOffline: true);
    await downloads.startQueues();
    await tester.pump(const Duration(seconds: 11));
    expect(api.requested, ['downloaded-with-resync-on-startup-off']);
    await _putSettings();
    await tester.pump(const Duration(seconds: 1));
    expect(api.requested, ['downloaded-with-resync-on-startup-off', 'downloaded-before-starting-offline']);

    // Restarting the queues, as returning to the app does, fetches nothing more until the next resync.
    _track(isar, 'downloaded-after-the-resync');
    downloads.restartDownloads();
    await tester.pump(const Duration(seconds: 1));
    expect(api.requested, ['downloaded-with-resync-on-startup-off', 'downloaded-before-starting-offline']);

    // If the server cannot tell then whether it has the plugin, they wait for the next restart of the queues.
    GetIt.instance<ProviderContainer>().invalidate(waveformPluginProvider);
    pluginAnswer = () async => null;
    await downloads.startQueues();
    await tester.pump(const Duration(seconds: 11));
    expect(api.requested, ['downloaded-with-resync-on-startup-off', 'downloaded-before-starting-offline']);
    GetIt.instance<ProviderContainer>().invalidate(waveformPluginProvider);
    pluginAnswer = () async => true;
    downloads.restartDownloads();
    await tester.pump(const Duration(seconds: 1));
    expect(api.requested, [
      'downloaded-with-resync-on-startup-off',
      'downloaded-before-starting-offline',
      'downloaded-after-the-resync',
    ]);
  });
}
