import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:get_it/get_it.dart';
import 'package:logging/logging.dart';

import '../components/global_snackbar.dart';

final serverInfoProviderLogger = Logger("ServerInfoProvider");

/// How long to wait for the Waveform plugin's answer, so that the server info never waits longer for it.
const _waveformPluginTimeout = Duration(seconds: 5);

enum ServerFeature { lyrics, waveform }

abstract class PluginInterface {
  String get name;
  String get version;
}

class ServerInfo {
  final PublicSystemInfoResult publicServerInfo;
  final List<UserDto> users;
  final Set<ServerFeature> supportedFeatures;
  final Set<PluginInterface> availablePlugins;

  ServerInfo({
    required this.publicServerInfo,
    this.users = const [],
    this.supportedFeatures = const {},
    this.availablePlugins = const {},
  });

  String get version => publicServerInfo.version ?? GlobalSnackbar.requireL10n.unknownVersion;

  @override
  String toString() {
    return "ServerInfo(publicServerInfo: $publicServerInfo, users: $users, features: $supportedFeatures, plugins: ${availablePlugins.map((p) => p.toString()).join(", ")})";
  }
}

final AutoDisposeFutureProviderFamily<ServerInfo?, Uri> serverInfoProvider = FutureProvider.autoDispose
    .family<ServerInfo?, Uri>((ref, serverAddress) async {
      final jellyfinApiHelper = GetIt.instance<JellyfinApiHelper>();

      // Not again when the network automation only switches between the server's local and public addresses.
      final currentLogin = ref.watch(
        FinampUserHelper.finampCurrentUserProvider.select(
          (user) => (id: user?.id, publicAddress: user?.publicAddress, localAddress: user?.localAddress),
        ),
      );
      final bool isCurrentServer = [
        currentLogin.publicAddress,
        currentLogin.localAddress,
      ].contains(serverAddress.toString());
      ServerInfo serverInfo;
      serverInfoProviderLogger.finer("Fetching server info for '$serverAddress'");

      //!!! return last-known value if offline, instead of making a network request
      if (ref.watch(finampSettingsProvider.isOffline)) {
        return ref.state.value;
      }

      PublicSystemInfoResult? publicInfo;
      try {
        if (isCurrentServer) {
          publicInfo = await jellyfinApiHelper.loadServerPublicInfo();
        } else {
          publicInfo = await jellyfinApiHelper.loadCustomServerPublicInfo(serverAddress);
        }
        if (publicInfo == null) {
          throw Exception("Received null public server info");
        }
      } catch (e) {
        serverInfoProviderLogger.severe("Failed to fetch public server info for '$serverAddress':", e);
        // The last known info stands, as offline.
        return ref.state.value;
      }
      serverInfoProviderLogger.finest("Fetched public server info for '$serverAddress': publicInfo");

      List<UserDto> users = [];
      try {
        final publicUsers = await jellyfinApiHelper.loadPublicUsers();
        users = publicUsers.users;
      } catch (e) {
        serverInfoProviderLogger.severe("Failed to fetch users for '$serverAddress':", e);
      }
      serverInfoProviderLogger.finest("Fetched users for '$serverAddress': $users");

      //TODO implement feature and plugin detection
      final supportedFeatures = <ServerFeature>{};
      try {
        // Under the server's public address only, which the waveforms ask about whichever address is in use.
        if (serverAddress == Uri.tryParse(currentLogin.publicAddress ?? '') &&
            await jellyfinApiHelper.hasWaveformPlugin().timeout(_waveformPluginTimeout)) {
          supportedFeatures.add(ServerFeature.waveform);
        }
      } catch (e) {
        serverInfoProviderLogger.warning("Failed to ask '$serverAddress' whether it has the Waveform plugin:", e);
        // The last answer stands.
        supportedFeatures.addAll(ref.state.value?.supportedFeatures ?? {});
      }

      serverInfo = ServerInfo(publicServerInfo: publicInfo, users: users, supportedFeatures: supportedFeatures);
      serverInfoProviderLogger.fine("Server info for '$serverAddress': $serverInfo");

      return serverInfo;
    });

/// Provider for info about the currently connected server
final currentServerInfoProvider = Provider<AsyncValue<ServerInfo?>>((ref) {
  final currentServer = ref.watch(FinampUserHelper.finampCurrentUserProvider)?.baseURL;
  if (currentServer != null) {
    return ref.watch(serverInfoProvider(Uri.parse(currentServer)));
  }
  return const AsyncValue.data(null);
});
