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
import 'package:finamp/services/network_manager.dart';
import 'package:finamp/services/waveform_provider.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:isar/isar.dart';

final _waveform = [-70.0, -9.5, -21.25];

/// Answers every waveform request with [answer], and records the requested ids.
class FixtureApi extends Fake implements JellyfinApiHelper {
  Future<List<double>> Function() answer = () async => _waveform;
  final requested = <String>[];

  @override
  Future<List<double>> getWaveformLoudness({required BaseItemId itemId}) {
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

/// The downloads service, whose resyncs fail while [failing] is set, as one does on an Isar failure.
class FailingResyncs extends DownloadsService {
  bool failing = false;

  @override
  Future<void> resync(DownloadStub stub, BaseItemId? viewId, {bool keepSlow = false, bool forceSync = false}) async {
    if (failing) {
      throw StateError('fixture: the resync failed');
    }
    return super.resync(stub, viewId, keepSlow: keepSlow, forceSync: forceSync);
  }
}

class FixtureDownloads extends Fake implements DownloadsService {
  @override
  final downloadTaskQueue = FixtureTaskQueue();

  @override
  late final DownloadsSyncService syncBuffer;

  @override
  DownloadedLoudness? getWaveformDownload({required BaseItemId itemId}) =>
      GetIt.instance<Isar>().downloadedLoudness.getSync(DownloadStub.getHash(itemId.raw, DownloadItemType.track));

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

List<double>? _storedSamples(Isar isar, DownloadStub track) => isar.downloadedLoudness.getSync(track.isarId)?.samples;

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
  Future<void> download(DownloadStub track) => sync.downloadWaveform(track.isarId, BaseItemId(track.id));
  late DownloadsDeleteService delete;

  /// Whether the server has the Waveform plugin, as waveformPluginProvider answers.
  late Future<bool> Function() pluginAnswer;

  late ProviderContainer container;

  /// The network the device is on, as networkConnectivityProvider tells once it has settled.
  late Future<FinampConnectivityState> Function() connectivity;

  /// Moves the device to [network], on which the app then settles, or not yet if null.
  Future<void> moveTo(FinampConnectivityState? network) async {
    connectivity = () => network == null ? Completer<FinampConnectivityState>().future : Future.value(network);
    container.invalidate(networkConnectivityProvider);
    if (network != null) {
      await container.read(networkConnectivityProvider.future);
    }
  }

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
    connectivity = () async => FinampConnectivityState.localNetwork;
    container = ProviderContainer(
      overrides: [
        waveformPluginProvider.overrideWith((ref) => pluginAnswer()),
        networkConnectivityProvider.overrideWith((ref) => connectivity()),
      ],
    );
    addTearDown(container.dispose);
    // Kept, as the app's network automation does.
    container.listen(networkConnectivityProvider, (_, _) {});
    await container.read(networkConnectivityProvider.future);
    GetIt.instance
      ..registerSingleton<Isar>(isar)
      ..registerSingleton<JellyfinApiHelper>(api)
      ..registerSingleton<FinampUserHelper>(FixtureUserHelper())
      ..registerSingleton<ProviderContainer>(container);
    final downloads = FixtureDownloads();
    sync = DownloadsSyncService(downloads);
    downloads.syncBuffer = sync;
    GetIt.instance.registerSingleton<DownloadsService>(downloads);
    delete = DownloadsDeleteService(downloads);
  });

  tearDown(() => GetIt.instance.reset());

  test('a track downloaded without its waveform keeps the one it gets online, for offline', () async {
    final track = _track(isar, 'downloaded-before-the-plugin');
    final waveform = container.listen(waveformProvider(BaseItemId(track.id)).future, (_, _) {});

    expect(await waveform.read(), _waveform);
    expect(_storedSamples(isar, track), _waveform);

    await _putSettings(isOffline: true);
    container.invalidate(waveformProvider(BaseItemId(track.id)));

    expect(await waveform.read(), _waveform);
    expect(api.requested, ['downloaded-before-the-plugin']);
  });

  group('downloading a track', () {
    test('asks for no waveform when the server has no Waveform plugin', () async {
      final track = _track(isar, 'track-on-server-without-plugin', state: DownloadItemState.enqueued);
      pluginAnswer = () async => false;

      await download(track);

      expect(api.requested, isEmpty);
      expect(isar.downloadedLoudness.countSync(), 0);
    });

    // As on a phone, where the app offers "Require Wi-Fi for downloads": flutter_test runs as on Android.
    for (final (String situation, Future<void> Function() arrange) in [
      ('on mobile data when downloads require Wi-Fi', () => moveTo(FinampConnectivityState.cellular)),
      ('while the network settles after a change', () => moveTo(null)),
      ('before the app has set up its providers', () async => GetIt.instance.unregister<ProviderContainer>()),
    ]) {
      test('asks for no waveform $situation', () async {
        final track = _track(isar, 'track-downloaded-$situation', state: DownloadItemState.enqueued);
        await arrange();

        await download(track);

        expect(api.requested, isEmpty);
      });
    }

    for (final (String situation, void Function() arrange) in [
      ('when downloads do not require Wi-Fi', () => FinampSetters.setRequireWifiForDownloads(false)),
      (
        'on a computer, where the app does not offer the setting',
        () {
          debugDefaultTargetPlatformOverride = TargetPlatform.linux;
          addTearDown(() => debugDefaultTargetPlatformOverride = null);
        },
      ),
    ]) {
      test('fetches the waveform on mobile data $situation', () async {
        final track = _track(isar, 'track-downloaded-on-mobile-data', state: DownloadItemState.enqueued);
        await moveTo(FinampConnectivityState.cellular);
        arrange();

        await download(track);

        expect(api.requested, ['track-downloaded-on-mobile-data']);
      });
    }

    for (final (String question, void Function() silence, bool fetchedLater) in [
      ('for the waveform', () => api.answer = () => Completer<List<double>>().future, false),
      // Fetched with the other missing waveforms once the server tells.
      ('whether it has the Waveform plugin', () => pluginAnswer = () => Completer<bool>().future, true),
    ]) {
      testWidgets('gives up after WaveformFetch.timeout when the server does not answer $question', (tester) async {
        final track = _track(isar, 'track-on-silent-server', state: DownloadItemState.enqueued);
        silence();
        // Made in the test's fake time, like the timeout.
        final sync = DownloadsSyncService(FixtureDownloads());

        var done = false;
        unawaited(sync.downloadWaveform(track.isarId, BaseItemId(track.id)).then((_) => done = true));
        await tester.pump(WaveformFetch.timeout + const Duration(milliseconds: 1));

        expect(done, isTrue);
        expect(isar.downloadedLoudness.countSync(), 0);
        expect(sync.missingWaveformsDue, fetchedLater);
      });
    }

    test('stores nothing for a track deleted while its waveform was fetched', () async {
      final track = _track(isar, 'track-deleted-meanwhile', state: DownloadItemState.enqueued);
      api.answer = () async {
        await delete.deleteDownload(track);
        return _waveform;
      };

      await download(track);

      expect(isar.downloadedLoudness.countSync(), 0);
    });

    test('fetches the waveforms of several tracks one after the other', () async {
      final first = _track(isar, 'first-track', state: DownloadItemState.enqueued);
      final second = _track(isar, 'second-track', state: DownloadItemState.enqueued);
      final firstAnswer = Completer<List<double>>();
      final answers = [firstAnswer.future, Future.value(_waveform)];
      api.answer = () => answers.removeAt(0);

      final fetches = [download(first), download(second)];
      await pumpEventQueue();
      expect(api.requested, ['first-track']);

      firstAnswer.complete(_waveform);
      await Future.wait(fetches);
      expect(api.requested, ['first-track', 'second-track']);
      expect(_storedSamples(isar, first), _waveform);
      expect(_storedSamples(isar, second), _waveform);
    });

    test('goes on with the next track when the request for one fails', () async {
      final broken = _track(isar, 'track-on-failing-server', state: DownloadItemState.enqueued);
      final next = _track(isar, 'next-track', state: DownloadItemState.enqueued);
      final answers = [() async => throw const SocketException('fixture: connection reset'), () async => _waveform];
      api.answer = () => answers.removeAt(0)();

      await Future.wait([
        download(broken),
        download(next),
      ]).then((_) {}, onError: (Object e) => fail('Fetching a waveform failed: $e'));

      expect(_storedSamples(isar, broken), isNull);
      expect(_storedSamples(isar, next), _waveform);
    });

    test('asks the server once for a track asked for again while it waits', () async {
      final track = _track(isar, 'track-asked-twice', state: DownloadItemState.enqueued);

      await Future.wait([download(track), download(track)]);

      expect(api.requested, ['track-asked-twice']);
      expect(_storedSamples(isar, track), _waveform);
    });

    test('fetches the waveform again for a track downloaded again', () async {
      final track = _track(isar, 'track-downloaded-twice', state: DownloadItemState.enqueued);
      await download(track);
      await delete.deleteDownload(track);
      expect(isar.downloadedLoudness.countSync(), 0);
      isar.writeTxnSync(() => isar.downloadItems.putSync(track..state = DownloadItemState.enqueued));

      await download(track);

      expect(api.requested, ['track-downloaded-twice', 'track-downloaded-twice']);
      expect(_storedSamples(isar, track), _waveform);
    });

    test('does not ask the server for the waveforms still waiting once offline', () async {
      final first = _track(isar, 'track-fetched-online', state: DownloadItemState.enqueued);
      final waiting = _track(isar, 'track-waiting-when-offline', state: DownloadItemState.enqueued);
      final firstAnswer = Completer<List<double>>();
      api.answer = () => firstAnswer.future;

      final fetches = [download(first), download(waiting)];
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
      isar.downloadedLoudness.putSync(DownloadedLoudness(isarId: track.isarId, samples: _waveform));
      isar.downloadedLoudness.putSync(DownloadedLoudness(isarId: kept.isarId, samples: _waveform));
    });

    await delete.deleteDownload(track);

    expect(isar.downloadedLoudness.getSync(track.isarId), isNull);
    expect(_storedSamples(isar, kept), _waveform);
  });

  test('fetching the missing waveforms fetches those of tracks downloaded or downloading, and only those', () async {
    final missing = _track(isar, 'downloaded-without-waveform');
    // Downloaded, and to be downloaded again with other settings.
    final redownloaded = _track(isar, 'downloaded-to-transcode', state: DownloadItemState.needsRedownloadComplete);
    // Being downloaded, its waveform not fetched with its download.
    final enqueued = _track(isar, 'enqueued-track', state: DownloadItemState.enqueued);
    final kept = _track(isar, 'downloaded-with-waveform');
    final keptWaveform = [-17.5, -11.0];
    isar.writeTxnSync(
      () => isar.downloadedLoudness.putSync(DownloadedLoudness(isarId: kept.isarId, samples: keptWaveform)),
    );
    _track(isar, 'not-downloaded-track', state: DownloadItemState.notDownloaded);
    // A downloaded album, which has no waveform.
    final album = DownloadStub.fromItem(
      type: DownloadItemType.collection,
      item: BaseItemDto(id: const BaseItemId('downloaded-album'), name: 'downloaded-album', type: 'MusicAlbum'),
    ).asItem(null)..state = DownloadItemState.complete;
    isar.writeTxnSync(() => isar.downloadItems.putSync(album));
    sync.missingWaveformsDue = true;

    await sync.downloadMissingWaveforms();

    expect(
      api.requested,
      unorderedEquals(['downloaded-without-waveform', 'downloaded-to-transcode', 'enqueued-track']),
    );
    expect(_storedSamples(isar, missing), _waveform);
    expect(_storedSamples(isar, redownloaded), _waveform);
    expect(_storedSamples(isar, enqueued), _waveform);
    expect(_storedSamples(isar, kept), keptWaveform);
    expect(sync.missingWaveformsDue, isFalse);
  });

  test('fetching the missing waveforms asks for nothing from a server without the Waveform plugin', () async {
    _track(isar, 'downloaded-from-server-without-plugin');
    pluginAnswer = () async => false;
    sync.missingWaveformsDue = true;

    await sync.downloadMissingWaveforms();
    expect(api.requested, isEmpty);
    // In case the server could not tell.
    expect(sync.missingWaveformsDue, isTrue);
  });

  testWidgets('fetching the missing waveforms gives up after WaveformFetch.timeout without a plugin answer', (
    tester,
  ) async {
    _track(isar, 'downloaded-from-server-not-telling');
    pluginAnswer = () => Completer<bool>().future;
    // Made in the test's fake time, like the timeout.
    final sync = DownloadsSyncService(FixtureDownloads())..missingWaveformsDue = true;

    var done = false;
    unawaited(sync.downloadMissingWaveforms().then((_) => done = true));
    await tester.pump(WaveformFetch.timeout + const Duration(milliseconds: 1));

    expect(done, isTrue);
    expect(api.requested, isEmpty);
    // For the next time.
    expect(sync.missingWaveformsDue, isTrue);
  });

  for (final (String situation, Future<void> Function() leave, Future<void> Function() back) in [
    ('in offline mode', () => _putSettings(isOffline: true), () => _putSettings()),
    (
      'on mobile data when downloads require Wi-Fi',
      () => moveTo(FinampConnectivityState.cellular),
      () => moveTo(FinampConnectivityState.localNetwork),
    ),
    // As a repair run at startup can be.
    (
      'before the app has set up its providers',
      () async => GetIt.instance.unregister<ProviderContainer>(),
      () async => GetIt.instance.registerSingleton<ProviderContainer>(container),
    ),
  ]) {
    test('fetching the missing waveforms waits $situation, and fetches them the next time', () async {
      final track = _track(isar, 'downloaded-$situation');
      sync.missingWaveformsDue = true;
      await leave();

      await sync.downloadMissingWaveforms().then((_) {}, onError: (Object e) => fail('Fetching them failed: $e'));
      expect(api.requested, isEmpty);

      await back();
      await sync.downloadMissingWaveforms();
      expect(_storedSamples(isar, track), _waveform);
    });
  }

  for (final (String situation, Future<void> Function() leave, Future<void> Function() back) in [
    (
      'on mobile data',
      () => moveTo(FinampConnectivityState.cellular),
      () => moveTo(FinampConnectivityState.localNetwork),
    ),
    (
      'while the server could not tell whether it has the plugin',
      () async => pluginAnswer = () async => false,
      () async {
        pluginAnswer = () async => true;
        container.invalidate(waveformPluginProvider);
      },
    ),
  ]) {
    test('a waveform not fetched with its download $situation is fetched later with the missing ones', () async {
      final track = _track(isar, 'track-downloaded-$situation', state: DownloadItemState.enqueued);
      await leave();
      await download(track);
      expect(sync.missingWaveformsDue, isTrue);

      await back();
      await sync.downloadMissingWaveforms();
      expect(_storedSamples(isar, track), _waveform);
    });
  }

  // One test, as background_downloader gives its updates to a single listener, so only one DownloadsService can be
  // made, and the futures it keeps belong to the fake time of the test that made it.
  testWidgets('a resync of the downloads, automatic or from the Sync button, fetches the waveforms missing', (
    tester,
  ) async {
    // The desktop downloader stands in for Android's, which needs the platform.
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    FileDownloader(persistentStorage: IsarPersistentStorage());
    debugDefaultTargetPlatformOverride = null;
    final downloads = FailingResyncs();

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

    // A resync of every download, as the downloads screen's Sync button starts, fetches them too.
    unawaited(downloads.resyncAll());
    await tester.pump(const Duration(seconds: 1));
    expect(api.requested, [
      'downloaded-with-resync-on-startup-off',
      'downloaded-before-starting-offline',
      'downloaded-after-the-resync',
    ]);

    // One that fails leaves them due, fetched when the queues next restart.
    _track(isar, 'downloaded-before-a-failed-resync');
    downloads.failing = true;
    await expectLater(downloads.resyncAll(), throwsStateError);
    downloads.failing = false;
    downloads.restartDownloads();
    await tester.pump(const Duration(seconds: 1));
    expect(api.requested, [
      'downloaded-with-resync-on-startup-off',
      'downloaded-before-starting-offline',
      'downloaded-after-the-resync',
      'downloaded-before-a-failed-resync',
    ]);
  });
}
