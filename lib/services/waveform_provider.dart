import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:get_it/get_it.dart';
import 'package:logging/logging.dart';

import '../models/jellyfin_models.dart';
import 'current_track_metadata_provider.dart';
import 'downloads_service.dart';
import 'finamp_settings_helper.dart';
import 'finamp_user_helper.dart';
import 'jellyfin_api_helper.dart';
import 'queue_service.dart';

/// Every tunable of fetching the waveforms. Those of their drawing are in ProgressWaveform.
abstract final class WaveformFetch {
  /// How long to wait for the server's waveform before keeping the normal seek bar, or a downloaded track without one.
  static const timeout = Duration(seconds: 5);

  /// How long to wait before asking again whether the server has the Waveform plugin, when it could not answer.
  static const pluginRetryDelay = Duration(minutes: 1);

  /// Upcoming tracks whose waveform is fetched ahead.
  static const prefetchedTracks = 1;
}

final _waveformLogger = Logger("Waveform");

/// Whether the server has the Waveform plugin, asked once per login, or null while it cannot tell.
final waveformPluginProvider = FutureProvider<bool?>((ref) async {
  if (ref.watch(FinampUserHelper.finampCurrentUserProvider.select((user) => user?.id)) == null) {
    return false;
  }
  try {
    return await GetIt.instance<JellyfinApiHelper>().hasWaveformPlugin().timeout(WaveformFetch.timeout);
  } catch (e) {
    _waveformLogger.fine("Could not ask the server whether it has the Waveform plugin: $e");
    // Asked again once, not at this retry.
    if (!ref.state.isRefreshing) ref.onDispose(Timer(WaveformFetch.pluginRetryDelay, ref.invalidateSelf).cancel);
    return null;
  }
});

/// The waveform of a track, stored with its download or from the server's Waveform plugin, or null if there is none.
final waveformProvider = FutureProvider.autoDispose.family<List<double>?, BaseItemId>((ref, itemId) async {
  try {
    // A downloaded track's waveform is stored with it, which also saves a request when online.
    final downloaded = GetIt.instance<DownloadsService>().getWaveformDownload(itemId: itemId)?.samples;
    if ((downloaded?.length ?? 0) > 1 ||
        ref.watch(finampSettingsProvider.isOffline) ||
        await ref.watch(waveformPluginProvider.future) != true) {
      return downloaded;
    }
    return await GetIt.instance<JellyfinApiHelper>().getWaveformLoudness(itemId: itemId).timeout(WaveformFetch.timeout);
  } catch (e) {
    _waveformLogger.fine("No waveform for $itemId: $e");
    return null;
  }
});

/// The waveform of the track playing now, or null while there is none to draw.
final currentTrackWaveformProvider = Provider.autoDispose<List<double>?>((ref) {
  final itemId = ref.watch(currentTrackProvider).valueOrNull?.baseItemId;
  final waveform = itemId == null ? null : ref.watch(waveformProvider(itemId)).valueOrNull;
  // Drawing a waveform takes at least two samples.
  return (waveform?.length ?? 0) >= 2 ? waveform : null;
});

/// Fetches the waveforms of the current and next tracks ahead, and keeps them with the one the seek bar shows.
final upcomingWaveformsProvider = Provider.autoDispose<void>((ref) {
  ref.watch(QueueService.queueProvider);
  for (final track in GetIt.instance<QueueService>().peekQueue(next: WaveformFetch.prefetchedTracks, current: true)) {
    ref.listen(waveformProvider(track.baseItemId), (_, _) {});
  }
  ref.listen(currentTrackWaveformProvider, (_, _) {});
});
