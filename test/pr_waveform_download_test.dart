import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:background_downloader/background_downloader.dart';
import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/downloads_service_backend.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/network_manager.dart';
import 'package:finamp/services/waveform_provider.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:isar/isar.dart';

import 'pr_waveform_test.dart' show FixtureApi, fixtureSettings, fixtureWaveform;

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

/// The downloads service, whose resyncs fail while [failing] is set.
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

class FixtureTaskQueue extends Fake implements IsarTaskQueue {
  @override
  Future<void> remove(DownloadItem item) async {}
}

class FixtureDownloads extends Fake implements DownloadsService {
  @override
  final downloadTaskQueue = FixtureTaskQueue();
  @override
  void updateItemState(DownloadItem item, DownloadItemState newState, {bool alwaysPut = false}) =>
      GetIt.instance<Isar>().downloadItems.putSync(item..state = newState);
  @override
  late final DownloadsSyncService syncBuffer;
  @override
  DownloadedLoudness? getWaveformDownload({required BaseItemId itemId}) =>
      GetIt.instance<Isar>().downloadedLoudness.getSync(DownloadStub.getHash(itemId.raw, DownloadItemType.track));
}

/// The Isar library the app ships for this desktop, if any: Finamp has no
/// other Isar test, and Isar's own way downloads one from GitHub at test time.
String? _isarLibrary() {
  final config = File('.dart_tool/package_config.json').absolute;
  final packages = (jsonDecode(config.readAsStringSync()) as Map<String, dynamic>)['packages'] as List<dynamic>;
  final root = packages.cast<Map<String, dynamic>>().firstWhere((p) => p['name'] == 'isar_flutter_libs')['rootUri'];
  final library = switch (Abi.current()) {
    Abi.linuxX64 => 'linux/libisar.so',
    Abi.macosArm64 || Abi.macosX64 => 'macos/libisar.dylib',
    Abi.windowsX64 => 'windows/isar.dll',
    _ => null,
  };
  return library == null ? null : config.uri.resolve('$root/').resolve(library).toFilePath();
}

void main() {
  final library = _isarLibrary();
  if (library == null) {
    test('waveforms of downloaded tracks', () {}, skip: 'Isar ships no library for ${Abi.current()}');
    return;
  }
  late Isar isar;
  late FixtureApi api;
  late FixtureDownloads downloads;
  late DownloadsSyncService sync;
  late ProviderContainer container;
  late Directory directory;
  var network = FinampConnectivityState.localNetwork;
  var hasPlugin = true;
  late bool pluginRead;

  /// A track in Isar, being downloaded.
  DownloadItem track(String id) {
    final track = DownloadStub.fromItem(
      type: DownloadItemType.track,
      item: BaseItemDto(id: BaseItemId(id), name: id, type: 'Audio'),
    ).asItem(null)..state = DownloadItemState.enqueued;
    isar.writeTxnSync(() => isar.downloadItems.putSync(track));
    return track;
  }

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('finamp-waveform-download-test-');
    await Isar.initializeIsarCore(libraries: {Abi.current(): library});
    isar = await Isar.open(
      [DownloadItemSchema, IsarTaskDataSchema, FinampUserSchema, DownloadedLyricsSchema, DownloadedLoudnessSchema],
      directory: directory.path,
      name: 'waveform-download-test',
    );
    Hive
      ..registerAdapters()
      ..registerAdapter(ThemeModeAdapter());
    await Hive.openBox<FinampSettings>('FinampSettings', bytes: Uint8List(0));
  });

  setUp(() async {
    // As on a phone, where "Require Wi-Fi for downloads" is on by default.
    await Hive.box<FinampSettings>('FinampSettings').put('FinampSettings', fixtureSettings());
    isar.writeTxnSync(isar.clearSync);
    api = FixtureApi();
    network = FinampConnectivityState.localNetwork;
    hasPlugin = true;
    pluginRead = false;
    container = ProviderContainer(
      overrides: [
        waveformPluginProvider.overrideWith((ref) async {
          pluginRead = true;
          return hasPlugin;
        }),
        networkConnectivityProvider.overrideWith((ref) async => network),
      ],
    );
    addTearDown(container.dispose);
    container.listen(networkConnectivityProvider, (_, _) {});
    await container.read(networkConnectivityProvider.future);
    GetIt.instance
      ..registerSingleton<Isar>(isar)
      ..registerSingleton<JellyfinApiHelper>(api)
      ..registerSingleton<FinampUserHelper>(FixtureUserHelper())
      ..registerSingleton<ProviderContainer>(container);
    downloads = FixtureDownloads();
    sync = DownloadsSyncService(downloads);
    downloads.syncBuffer = sync;
    GetIt.instance.registerSingleton<DownloadsService>(downloads);
  });

  tearDown(GetIt.instance.reset);

  tearDownAll(() async {
    await isar.close(deleteFromDisk: true);
    await directory.delete(recursive: true);
  });

  test('stores the waveform with a download on Wi-Fi only, and deletes it with the track', () async {
    final onWifi = track('downloaded-on-wifi');
    await sync.downloadWaveform(onWifi.isarId, BaseItemId(onWifi.id));
    network = FinampConnectivityState.cellular;
    container.invalidate(networkConnectivityProvider);
    await container.read(networkConnectivityProvider.future);
    final onMobileData = track('downloaded-on-mobile-data');
    await sync.downloadWaveform(onMobileData.isarId, BaseItemId(onMobileData.id));
    expect(api.requested, [onWifi.id]);
    expect(isar.downloadedLoudness.getSync(onWifi.isarId)?.samples, fixtureWaveform);
    await DownloadsDeleteService(downloads).deleteDownload(onWifi);
    expect(isar.downloadedLoudness.getSync(onWifi.isarId), isNull);
  });

  test('asks for no waveform from a server without the Waveform plugin', () async {
    hasPlugin = false;
    final downloaded = track('downloaded-without-the-plugin');
    await sync.downloadWaveform(downloaded.isarId, BaseItemId(downloaded.id));
    expect(api.requested, isEmpty);
  });

  test('an old download keeps the waveform it streams, for offline; a track not downloaded keeps none', () async {
    final downloaded = track('downloaded-before-the-plugin');
    for (final id in [downloaded.id, 'streamed-track']) {
      expect(await container.listen(waveformProvider(BaseItemId(id)).future, (_, _) {}).read(), fixtureWaveform);
    }
    expect(isar.downloadedLoudness.where().isarIdProperty().findAllSync(), [downloaded.isarId]);
    FinampSetters.setIsOffline(true);
    container.invalidate(waveformProvider(BaseItemId(downloaded.id)));
    expect(
      await container.listen(waveformProvider(BaseItemId(downloaded.id)).future, (_, _) {}).read(),
      fixtureWaveform,
    );
    expect(api.requested, [downloaded.id, 'streamed-track']);
  });

  /// A track in [state], downloaded or not.
  DownloadItem trackIn(String id, DownloadItemState state) {
    final item = track(id)..state = state;
    isar.writeTxnSync(() => isar.downloadItems.putSync(item));
    return item;
  }

  test('fetching the missing waveforms fetches those of downloaded tracks, and only those', () async {
    final missing = trackIn('downloaded-without-waveform', DownloadItemState.complete);
    final enqueued = track('enqueued-track');
    final kept = trackIn('downloaded-with-waveform', DownloadItemState.complete);
    isar.writeTxnSync(
      () => isar.downloadedLoudness.putSync(DownloadedLoudness(isarId: kept.isarId, samples: [-17.5, -11.0])),
    );
    trackIn('not-downloaded-track', DownloadItemState.notDownloaded);
    sync.missingWaveformsDue = true;

    await sync.downloadMissingWaveforms();

    expect(api.requested, unorderedEquals(['downloaded-without-waveform', 'enqueued-track']));
    expect(isar.downloadedLoudness.getSync(missing.isarId)?.samples, fixtureWaveform);
    expect(isar.downloadedLoudness.getSync(enqueued.isarId)?.samples, fixtureWaveform);
    expect(isar.downloadedLoudness.getSync(kept.isarId)?.samples, [-17.5, -11.0]);
    expect(sync.missingWaveformsDue, isFalse);
  });

  test('fetching the missing waveforms asks nothing when none is missing', () async {
    sync.missingWaveformsDue = true;

    await sync.downloadMissingWaveforms();

    expect(pluginRead, isFalse);
    expect(sync.missingWaveformsDue, isFalse);
  });

  for (final (String situation, Future<void> Function() leave) in [
    ('offline', () async => FinampSetters.setIsOffline(true)),
    ('on mobile data when downloads require Wi-Fi', () async => network = FinampConnectivityState.cellular),
    ('from a server that does not say it has the plugin', () async => hasPlugin = false),
  ]) {
    test('a waveform not asked for with its download $situation comes with the missing ones', () async {
      final downloaded = track('downloaded-track');
      await leave();
      container.invalidate(networkConnectivityProvider);
      await container.read(networkConnectivityProvider.future);

      await sync.downloadWaveform(downloaded.isarId, BaseItemId(downloaded.id));
      await sync.downloadMissingWaveforms();
      expect(api.requested, isEmpty);
      expect(sync.missingWaveformsDue, isTrue);

      FinampSetters.setIsOffline(false);
      network = FinampConnectivityState.localNetwork;
      hasPlugin = true;
      container
        ..invalidate(networkConnectivityProvider)
        ..invalidate(waveformPluginProvider);
      await container.read(networkConnectivityProvider.future);
      await sync.downloadMissingWaveforms();
      expect(isar.downloadedLoudness.getSync(downloaded.isarId)?.samples, fixtureWaveform);
    });
  }

  // One test, as background_downloader allows a single DownloadsService.
  testWidgets('a resync of the downloads, automatic or by hand, fetches the waveforms missing', (tester) async {
    // The desktop downloader stands in for Android's, which needs the platform.
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    FileDownloader(persistentStorage: IsarPersistentStorage());
    debugDefaultTargetPlatformOverride = null;
    final downloads = FailingResyncs();

    // Without a resync at startup, nothing is fetched.
    track('downloaded-with-resync-on-startup-off');
    FinampSetters.setResyncOnStartup(false);
    await downloads.startQueues();
    await tester.pump(const Duration(seconds: 11));
    expect(api.requested, isEmpty);

    // A resync at startup fetches them once the queues have run, 10 s in.
    FinampSetters.setResyncOnStartup(true);
    await downloads.startQueues();
    await tester.pump(const Duration(seconds: 11));
    expect(api.requested, ['downloaded-with-resync-on-startup-off']);

    // One started offline fetches them once going online restarts the queues.
    track('downloaded-before-starting-offline');
    FinampSetters.setIsOffline(true);
    await downloads.startQueues();
    await tester.pump(const Duration(seconds: 11));
    FinampSetters.setIsOffline(false);
    await tester.pump(const Duration(seconds: 1));
    expect(api.requested.last, 'downloaded-before-starting-offline');

    // The Sync button's resync fetches them too.
    track('downloaded-after-the-resync');
    unawaited(downloads.resyncAll());
    await tester.pump(const Duration(seconds: 1));
    expect(api.requested.last, 'downloaded-after-the-resync');

    // One that fails leaves them due, fetched when the queues next restart.
    track('downloaded-before-a-failed-resync');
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
