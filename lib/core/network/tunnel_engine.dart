import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'socket_channel_pipe.dart';
import 'socks5_proxy_server.dart';

/// Upper bound for dialing the local target of a remote (`-R`) forward. A
/// dead local target would otherwise hang the connection attempt until the
/// OS's own TCP connect timeout, holding the remote channel open the whole
/// time.
const _kLocalForwardConnectTimeout = Duration(seconds: 10);

class ActiveTunnel {
  final String ruleId;
  final String hostId;
  final String type; // 'local', 'remote', 'dynamic'
  final int localPort;
  final String? remoteHost;
  final int? remotePort;
  final bool isActive;
  final int bytesTransferred;
  final int speedBytesPerSec;
  final String? error;

  const ActiveTunnel({
    required this.ruleId,
    required this.hostId,
    required this.type,
    required this.localPort,
    this.remoteHost,
    this.remotePort,
    this.isActive = true,
    this.bytesTransferred = 0,
    this.speedBytesPerSec = 0,
    this.error,
  });

  String get formattedType {
    switch (type) {
      case 'local':
        return 'Local (-L)';
      case 'remote':
        return 'Remote (-R)';
      case 'dynamic':
        return 'Dynamic SOCKS5 (-D)';
      default:
        return type.toUpperCase();
    }
  }

  String get formattedSpeed {
    if (speedBytesPerSec <= 0) return '0 B/s';
    if (speedBytesPerSec < 1024) return '$speedBytesPerSec B/s';
    if (speedBytesPerSec < 1024 * 1024) {
      return '${(speedBytesPerSec / 1024).toStringAsFixed(1)} KB/s';
    }
    return '${(speedBytesPerSec / (1024 * 1024)).toStringAsFixed(1)} MB/s';
  }

  String get formattedBytes {
    if (bytesTransferred < 1024) return '$bytesTransferred B';
    if (bytesTransferred < 1024 * 1024) {
      return '${(bytesTransferred / 1024).toStringAsFixed(1)} KB';
    }
    if (bytesTransferred < 1024 * 1024 * 1024) {
      return '${(bytesTransferred / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytesTransferred / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  /// This tunnel as it stands after [error] stopped it.
  ActiveTunnel failed(Object error) =>
      copyWith(isActive: false, error: error.toString());

  ActiveTunnel copyWith({
    String? ruleId,
    String? hostId,
    String? type,
    int? localPort,
    String? remoteHost,
    int? remotePort,
    bool? isActive,
    int? bytesTransferred,
    int? speedBytesPerSec,
    String? error,
  }) {
    return ActiveTunnel(
      ruleId: ruleId ?? this.ruleId,
      hostId: hostId ?? this.hostId,
      type: type ?? this.type,
      localPort: localPort ?? this.localPort,
      remoteHost: remoteHost ?? this.remoteHost,
      remotePort: remotePort ?? this.remotePort,
      isActive: isActive ?? this.isActive,
      bytesTransferred: bytesTransferred ?? this.bytesTransferred,
      speedBytesPerSec: speedBytesPerSec ?? this.speedBytesPerSec,
      error: error ?? this.error,
    );
  }
}

/// Tunnel Engine managing Local (-L), Remote (-R), and Dynamic SOCKS5 (-D) port forwarding servers.
class TunnelEngine {
  final Map<String, ActiveTunnel> _activeTunnels = {};
  final Map<String, ServerSocket> _localServers = {};
  final Map<String, Socks5ProxyServer> _socksServers = {};
  final Map<String, SSHRemoteForward?> _remoteListeners = {};

  /// The remote forward's connection listener; the other kinds have none.
  final Map<String, StreamSubscription> _remoteSubscriptions = {};
  final Map<String, Set<Socket>> _activeSockets = {};
  final Map<String, Set<SSHForwardChannel>> _activeChannels = {};

  /// The client each running forward rides on; see [_watchClient].
  final Map<String, SSHClient> _clients = {};

  final StreamController<List<ActiveTunnel>> _tunnelsController =
      StreamController<List<ActiveTunnel>>.broadcast();

  Timer? _statsTimer;
  final Map<String, int> _lastBytesSample = {};
  final Map<String, int> _lastSampleTime = {};

  TunnelEngine() {
    _startStatsTimer();
  }

  /// A snapshot-then-live view of active tunnels.
  ///
  /// Subscribes to the source stream and pushes the current snapshot in the
  /// same synchronous `onListen` callback, so no update from [_notify] can
  /// land in the gap between "read the snapshot" and "start listening" — the
  /// two used to be separate `async*` steps with an event-loop turn between
  /// them, wide enough to lose an update that fired in that window.
  Stream<List<ActiveTunnel>> watchActiveTunnels() {
    late final StreamController<List<ActiveTunnel>> controller;
    StreamSubscription<List<ActiveTunnel>>? sub;
    controller = StreamController<List<ActiveTunnel>>.broadcast(
      onListen: () {
        sub = _tunnelsController.stream.listen(controller.add);
        controller.add(activeTunnelsList);
      },
      onCancel: () async {
        await sub?.cancel();
        sub = null;
        await controller.close();
      },
    );
    return controller.stream;
  }

  List<ActiveTunnel> get activeTunnelsList => _activeTunnels.values.toList();

  bool isTunnelActive(String ruleId) =>
      _activeTunnels[ruleId]?.isActive ?? false;

  /// Start Local Port Forwarding (-L)
  Future<void> startLocalForward({
    required String ruleId,
    required String hostId,
    required SSHClient sshClient,
    required int localPort,
    required String remoteHost,
    required int remotePort,
  }) async {
    await stopTunnel(ruleId);

    final tunnel = ActiveTunnel(
      ruleId: ruleId,
      hostId: hostId,
      type: 'local',
      localPort: localPort,
      remoteHost: remoteHost,
      remotePort: remotePort,
    );
    try {
      final serverSocket = await ServerSocket.bind('127.0.0.1', localPort);
      _localServers[ruleId] = serverSocket;
      _activeSockets[ruleId] = {};
      _activeChannels[ruleId] = {};
      _publish(tunnel);
      _watchClient(ruleId, sshClient);

      serverSocket.listen((clientSocket) async {
        _activeSockets[ruleId]?.add(clientSocket);
        SSHForwardChannel? sshChannel;
        try {
          sshChannel = await openForwardChannel(
            sshClient.forwardLocal(remoteHost, remotePort),
          );
          if (!isTunnelActive(ruleId)) {
            clientSocket.destroy();
            sshChannel.close();
            return;
          }
          _activeChannels[ruleId]?.add(sshChannel);

          final channel = sshChannel;
          SocketChannelPipe(
            socket: clientSocket,
            channel: channel,
            onBytes: (bytes) => _addBytes(ruleId, bytes),
            onClosed: () {
              _activeSockets[ruleId]?.remove(clientSocket);
              _activeChannels[ruleId]?.remove(channel);
            },
          ).start();
        } catch (_) {
          _activeSockets[ruleId]?.remove(clientSocket);
          clientSocket.destroy();
          sshChannel?.close();
        }
      });
    } catch (e) {
      await stopTunnel(ruleId);
      _publish(tunnel.failed(e));
      rethrow;
    }
  }

  /// Start Remote Port Forwarding (-R)
  Future<void> startRemoteForward({
    required String ruleId,
    required String hostId,
    required SSHClient sshClient,
    required int remotePort,
    required String localHost,
    required int localPort,
  }) async {
    await stopTunnel(ruleId);

    final tunnel = ActiveTunnel(
      ruleId: ruleId,
      hostId: hostId,
      type: 'remote',
      localPort: localPort,
      remoteHost: localHost,
      remotePort: remotePort,
    );
    try {
      // Bound to the server's loopback, as `ssh -R port:…` does. Left empty,
      // dartssh2 asks for every interface, and a server with
      // `GatewayPorts clientspecified` would expose the port to the network.
      final listener = await sshClient.forwardRemote(
        host: 'localhost',
        port: remotePort,
      );
      if (listener == null) {
        // dartssh2 reports a refused -R request by returning null. Throw so
        // the catch below publishes it as a failed tunnel and the caller
        // releases its pool claim, instead of a phantom "active".
        throw StateError(
          'Remote forward (port $remotePort) was refused by the server',
        );
      }
      _remoteListeners[ruleId] = listener;
      _activeSockets[ruleId] = {};
      _activeChannels[ruleId] = {};
      _publish(tunnel);
      _watchClient(ruleId, sshClient);

      _remoteSubscriptions[ruleId] = listener.connections.listen((
        connection,
      ) async {
        _activeChannels[ruleId]?.add(connection);
        Socket? localSocket;
        try {
          localSocket = await Socket.connect(
            localHost,
            localPort,
          ).timeout(_kLocalForwardConnectTimeout);
          if (!isTunnelActive(ruleId)) {
            localSocket.destroy();
            connection.close();
            return;
          }
          _activeSockets[ruleId]?.add(localSocket);

          final socket = localSocket;
          SocketChannelPipe(
            socket: socket,
            channel: connection,
            onBytes: (bytes) => _addBytes(ruleId, bytes),
            onClosed: () {
              _activeSockets[ruleId]?.remove(socket);
              _activeChannels[ruleId]?.remove(connection);
            },
          ).start();
        } catch (_) {
          _activeChannels[ruleId]?.remove(connection);
          if (localSocket != null) {
            _activeSockets[ruleId]?.remove(localSocket);
            localSocket.destroy();
          }
          connection.close();
        }
      });
    } catch (e) {
      await stopTunnel(ruleId);
      _publish(tunnel.failed(e));
      rethrow;
    }
  }

  /// Start Dynamic SOCKS5 Proxy (-D)
  Future<void> startDynamicForward({
    required String ruleId,
    required String hostId,
    required SSHClient sshClient,
    required int localPort,
  }) async {
    await stopTunnel(ruleId);

    final tunnel = ActiveTunnel(
      ruleId: ruleId,
      hostId: hostId,
      type: 'dynamic',
      localPort: localPort,
    );
    try {
      final socksServer = Socks5ProxyServer(
        localPort: localPort,
        sshClient: sshClient,
        onBytesTransferred: (bytes) => _addBytes(ruleId, bytes),
      );

      await socksServer.start();
      _socksServers[ruleId] = socksServer;
      _publish(tunnel);
      _watchClient(ruleId, sshClient);
    } catch (e) {
      _publish(tunnel.failed(e));
      rethrow;
    }
  }

  /// The forward is only as alive as the client it rides on.
  void _watchClient(String ruleId, SSHClient client) {
    _clients[ruleId] = client;
    unawaited(
      client.done.then(
        (_) => _onClientGone(ruleId, client),
        onError: (Object _) => _onClientGone(ruleId, client),
      ),
    );
  }

  Future<void> _onClientGone(String ruleId, SSHClient client) async {
    // Restarted or stopped since. Not the tunnel's identity: byte and speed
    // updates replace that object.
    if (!identical(_clients[ruleId], client)) return;
    final tunnel = _activeTunnels[ruleId];
    await stopTunnel(ruleId);
    if (tunnel != null) {
      _publish(tunnel.failed(StateError('SSH connection closed')));
    }
  }

  void _publish(ActiveTunnel tunnel) {
    _activeTunnels[tunnel.ruleId] = tunnel;
    _notify();
  }

  /// Stop a specific tunnel by ruleId
  Future<void> stopTunnel(String ruleId) async {
    _clients.remove(ruleId);
    await _remoteSubscriptions.remove(ruleId)?.cancel();

    if (_localServers.containsKey(ruleId)) {
      await _localServers[ruleId]?.close();
      _localServers.remove(ruleId);
    }

    if (_socksServers.containsKey(ruleId)) {
      await _socksServers[ruleId]?.stop();
      _socksServers.remove(ruleId);
    }

    if (_remoteListeners.containsKey(ruleId)) {
      final listener = _remoteListeners.remove(ruleId);
      listener?.close();
    }

    if (_activeSockets.containsKey(ruleId)) {
      final sockets = List<Socket>.from(_activeSockets[ruleId]!);
      _activeSockets.remove(ruleId);
      for (final socket in sockets) {
        socket.destroy();
      }
    }

    if (_activeChannels.containsKey(ruleId)) {
      final channels = List<SSHForwardChannel>.from(_activeChannels[ruleId]!);
      _activeChannels.remove(ruleId);
      for (final channel in channels) {
        channel.close();
      }
    }

    _lastBytesSample.remove(ruleId);
    _lastSampleTime.remove(ruleId);

    if (_activeTunnels.containsKey(ruleId)) {
      _activeTunnels.remove(ruleId);
      _notify();
    }
  }

  /// Stop all active tunnels
  Future<void> stopAllTunnels() async {
    final keys = {
      ..._activeTunnels.keys,
      ..._localServers.keys,
      ..._socksServers.keys,
      ..._remoteListeners.keys,
      ..._remoteSubscriptions.keys,
      ..._activeSockets.keys,
      ..._activeChannels.keys,
    }.toList();
    for (final ruleId in keys) {
      await stopTunnel(ruleId);
    }
  }

  void _addBytes(String ruleId, int count) {
    if (_activeTunnels.containsKey(ruleId)) {
      final curr = _activeTunnels[ruleId]!;
      _activeTunnels[ruleId] = curr.copyWith(
        bytesTransferred: curr.bytesTransferred + count,
      );
    }
  }

  void _startStatsTimer() {
    _statsTimer?.cancel();
    _statsTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_activeTunnels.isEmpty) return;
      final now = DateTime.now().millisecondsSinceEpoch;
      bool updated = false;

      for (final ruleId in _activeTunnels.keys) {
        final tunnel = _activeTunnels[ruleId]!;
        final lastBytes = _lastBytesSample[ruleId] ?? 0;
        final lastTime = _lastSampleTime[ruleId] ?? (now - 1000);

        final deltaBytes = tunnel.bytesTransferred - lastBytes;
        final deltaTime = now - lastTime;

        int speed = 0;
        if (deltaTime > 0) {
          speed = ((deltaBytes * 1000) / deltaTime).round();
        }

        _lastBytesSample[ruleId] = tunnel.bytesTransferred;
        _lastSampleTime[ruleId] = now;

        if (tunnel.speedBytesPerSec != speed) {
          _activeTunnels[ruleId] = tunnel.copyWith(speedBytesPerSec: speed);
          updated = true;
        }
      }

      if (updated) {
        _notify();
      }
    });
  }

  void _notify() {
    if (!_tunnelsController.isClosed) {
      _tunnelsController.add(activeTunnelsList);
    }
  }

  Future<void> dispose() async {
    _statsTimer?.cancel();
    _statsTimer = null;
    await stopAllTunnels();
    await _tunnelsController.close();
  }
}
