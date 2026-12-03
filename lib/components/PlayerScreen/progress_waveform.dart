import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:get_it/get_it.dart';
import 'package:logging/logging.dart';

import '../../models/jellyfin_models.dart';
import '../../services/finamp_settings_helper.dart';
import '../../services/finamp_user_helper.dart';
import '../../services/jellyfin_api_helper.dart';
import '../../services/music_player_background_task.dart';
import '../../services/queue_service.dart';

/// Every tunable of the waveform seek bar, in one place.
abstract final class ProgressWaveform {
  /// How long to wait for the server's waveform before keeping the normal seek bar.
  static const fetchTimeout = Duration(seconds: 5);

  /// How long to wait before asking again whether the server has the Waveform plugin, when it could not answer.
  static const pluginRetryDelay = Duration(minutes: 1);

  /// Upcoming tracks whose waveform is fetched ahead while the player is open.
  static const prefetchedTracks = 1;
}

/// Whether the server has the Waveform plugin.  No waveform is requested until it says yes, so that servers without the
/// plugin get no waveform requests.  It is asked once per server and login, and nothing is asked in offline mode.
/// Null while the server cannot tell.
final waveformPluginProvider = FutureProvider<bool?>((ref) async {
  if (ref.watch(finampSettingsProvider.isOffline)) {
    return false;
  }
  final login = ref.watch(
    FinampUserHelper.finampCurrentUserProvider.select(
      (user) => user == null ? null : (user.serverId, user.id, user.accessToken),
    ),
  );
  return login == null ? false : await ref.watch(_waveformPluginOnServerProvider(login).future);
});

/// The answer of a server, for a login, kept until the app closes.  Null when the server could not tell (unreachable,
/// no answer in time, refused session or server error): it is then asked again [ProgressWaveform.pluginRetryDelay]
/// later, or when next needed after that.  Not an error, which the app would show.
final _waveformPluginOnServerProvider = FutureProvider.family<bool?, (String, String, String)>((ref, login) async {
  try {
    return await GetIt.instance<JellyfinApiHelper>().hasWaveformPlugin().timeout(ProgressWaveform.fetchTimeout);
  } catch (e) {
    _waveformLogger.fine("Could not ask the server whether it has the Waveform plugin: $e");
    final retry = Timer(ProgressWaveform.pluginRetryDelay, ref.invalidateSelf);
    ref.onDispose(retry.cancel);
    return null;
  }
});

/// The waveform of a track from the server's Waveform plugin, or null if there is none to show: offline, no
/// plugin, track not analysed yet, timeout or any other error. The seek bar then stays as it is without one.
final waveformProvider = FutureProvider.autoDispose.family<WaveformLoudnessDto?, BaseItemId>((ref, itemId) async {
  if (ref.watch(finampSettingsProvider.isOffline)) {
    return null;
  }
  try {
    if (await ref.watch(waveformPluginProvider.future) != true) {
      return null;
    }
    return await GetIt.instance<JellyfinApiHelper>()
        .getWaveformLoudness(itemId: itemId)
        .timeout(ProgressWaveform.fetchTimeout);
  } catch (e) {
    _waveformLogger.fine("No waveform for $itemId: $e");
    return null;
  }
});

final _waveformLogger = Logger("ProgressWaveform");

/// The waveform of the track playing now, or null while there is none to show.
final currentTrackWaveformProvider = Provider.autoDispose<WaveformLoudnessDto?>((ref) {
  final itemId = ref.watch(_currentItemIdProvider).valueOrNull;
  final waveform = itemId == null ? null : ref.watch(waveformProvider(itemId)).valueOrNull;
  // Drawing a waveform takes at least two samples.
  return (waveform?.samples.length ?? 0) >= 2 ? waveform : null;
});

final _currentItemIdProvider = StreamProvider.autoDispose<BaseItemId?>(
  (ref) => GetIt.instance<MusicPlayerBackgroundTask>().mediaItem.map((mediaItem) {
    final item = mediaItem?.extras?["itemJson"];
    final id = item is Map ? item["Id"] : null;
    return id is String ? BaseItemId(id) : null;
  }).distinct(),
);

/// Fetches the waveforms of the current and next tracks ahead, so that the seek bar does not change shape a moment
/// after a track starts. Watched by the player screen's layout.
final upcomingWaveformsProvider = Provider.autoDispose<void>((ref) {
  ref.watch(QueueService.queueProvider);
  final queueService = GetIt.instance<QueueService>();
  for (final track in queueService.peekQueue(next: ProgressWaveform.prefetchedTracks, current: true)) {
    ref.listen(waveformProvider(track.baseItemId), (_, _) {});
  }
});
