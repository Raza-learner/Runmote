import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/agent_capabilities.dart';
import '../models/agent_info.dart';
import '../models/connection_state.dart';
import '../env.dart';
import 'database_provider.dart';
import 'session_list_provider.dart';

String _sanitizeRelayUrl(String url) {
  var u = url.trim();
  while (u.endsWith('/')) u = u.substring(0, u.length - 1);
  if (u.startsWith('https://')) u = 'wss://${u.substring(8)}';
  if (u.startsWith('http://')) u = 'ws://${u.substring(7)}';
  return u;
}

/// Outcome of an auth/token reconnect attempt, so callers can tell a
/// transient network/relay problem (retry) apart from a token the relay
/// no longer recognizes (requires re-pairing).
enum ConnectWithTokenResult {
  /// The saved token was accepted — connected.
  success,

  /// The relay explicitly rejected the token (it is no longer valid).
  rejected,

  /// The relay could not be reached or did not answer in time. The token
  /// may still be valid — retry instead of forcing the user to re-pair.
  unreachable,
}

const _authTimeout = Duration(seconds: 20);

class AcpAgent {
  final String id;
  final String name;
  final String version;
  final bool online;

  const AcpAgent({
    required this.id,
    required this.name,
    this.version = '',
    this.online = false,
  });

  factory AcpAgent.fromJson(Map<String, dynamic> json) {
    return AcpAgent(
      id: json['id'] as String,
      name: (json['name'] as String?) ?? json['id'] as String,
      version: json['version'] as String? ?? '',
      online: json['online'] as bool? ?? true,
    );
  }

  AgentInfo toAgentInfo() => AgentInfo(name: name, version: version);
}

class AcpConnection {
  final WebSocketChannel? channel;
  final AcpConnectionState state;
  final String? pairingCode;
  final String? token;
  final String? relayUrl;
  final String? daemonId;
  final String? daemonName;
  final List<AcpAgent> agents;
  final String? selectedAgentId;
  final AgentInfo? agentInfo;
  final AgentCapabilities? capabilities;
  final bool paired;
  final String? error;
  final bool daemonConnected;

  const AcpConnection({
    this.channel,
    this.state = const AcpConnectionState.disconnected(),
    this.pairingCode,
    this.token,
    this.relayUrl,
    this.daemonId,
    this.daemonName,
    this.agents = const [],
    this.selectedAgentId,
    this.agentInfo,
    this.capabilities,
    this.paired = false,
    this.error,
    this.daemonConnected = false,
  });

  AcpAgent? get selectedAgent {
    for (final agent in agents) {
      if (agent.id == selectedAgentId) return agent;
    }
    return agents.isNotEmpty ? agents.first : null;
  }

  AcpConnection copyWith({
    WebSocketChannel? channel,
    AcpConnectionState? state,
    String? pairingCode,
    String? token,
    String? relayUrl,
    String? daemonId,
    String? daemonName,
    List<AcpAgent>? agents,
    String? selectedAgentId,
    AgentInfo? agentInfo,
    AgentCapabilities? capabilities,
    bool? paired,
    String? error,
    bool? daemonConnected,
    bool clearChannel = false,
    bool clearSelectedAgent = false,
    bool clearAgentInfo = false,
    bool clearCapabilities = false,
    bool clearDaemonConnected = false,
  }) {
    return AcpConnection(
      channel: clearChannel ? null : channel ?? this.channel,
      state: state ?? this.state,
      pairingCode: pairingCode ?? this.pairingCode,
      token: token ?? this.token,
      relayUrl: relayUrl ?? this.relayUrl,
      daemonId: daemonId ?? this.daemonId,
      daemonName: daemonName ?? this.daemonName,
      agents: agents ?? this.agents,
      selectedAgentId: clearSelectedAgent
          ? null
          : selectedAgentId ?? this.selectedAgentId,
      agentInfo: clearAgentInfo ? null : agentInfo ?? this.agentInfo,
      capabilities: clearCapabilities
          ? null
          : capabilities ?? this.capabilities,
      paired: paired ?? this.paired,
      error: error ?? this.error,
      daemonConnected:
          clearDaemonConnected ? false : daemonConnected ?? this.daemonConnected,
    );
  }
}

class ConnectionNotifier extends StateNotifier<AcpConnection> {
  StreamSubscription? _sub;
  Timer? _reconnectTimer;
  int _reconnectAttempts = 0;
  final Ref _ref;

  /// Set to true when a `daemon/disconnected` message is received, so that
  /// the subsequent WebSocket `onDone`/`onError` (Path B) skips duplicate
  /// work and avoids scheduling a reconnect — the daemon is offline, not the
  /// relay connection.
  bool _daemonDisconnected = false;

  final _messageController = StreamController<Map<String, dynamic>>.broadcast();
  Stream<Map<String, dynamic>> get messages => _messageController.stream;

  int _msgId = 0;

  // Per-agent capabilities/info, keyed by agent ID.
  // Preserved across agent switches so selecting an agent uses its own data.
  final _agentCapabilities = <String, AgentCapabilities>{};
  final _agentInfos = <String, AgentInfo>{};
  bool _isConnectingToken = false;
  // Invalidates callbacks from sockets that have been replaced or closed.
  int _socketGeneration = 0;

  ConnectionNotifier(this._ref) : super(const AcpConnection());

  int get _nextId => ++_msgId;

  // ── Heartbeat (ping/pong) ────────────────────────────────────────
  Timer? _pingTimer;
  bool _pongReceived = true;
  int _missedPongs = 0;

  static const _pingInterval = Duration(seconds: 25);
  static const _maxMissedPongs = 2;

  void _startPing() {
    _stopPing();
    _pongReceived = true;
    _missedPongs = 0;
    _pingTimer = Timer.periodic(_pingInterval, (_) {
      if (!_pongReceived) {
        _missedPongs++;
        debugPrint('[RUNMOTE] missed pong $_missedPongs/$_maxMissedPongs');
        if (_missedPongs >= _maxMissedPongs) {
          debugPrint('[RUNMOTE] ping timeout — no pong for ${_pingInterval * _maxMissedPongs}');
          _onDisconnected('Ping timeout');
          return;
        }
        // transient miss — send another ping without disconnecting
      } else {
        _missedPongs = 0;
      }
      _pongReceived = false;
      try {
        sendRaw({
          'jsonrpc': '2.0',
          'method': r'$/ping',
        });
      } catch (_) {
        // sendRaw will call _onDisconnected on failure
      }
    });
  }

  void _stopPing() {
    _pingTimer?.cancel();
    _pingTimer = null;
  }

  void _handlePong() {
    _pongReceived = true;
    _missedPongs = 0;
  }

  void pauseHeartbeat() {
    debugPrint('[RUNMOTE] heartbeat paused (app backgrounded)');
    _stopPing();
  }

  void resumeHeartbeat() {
    if (state.state is Connected) {
      debugPrint('[RUNMOTE] heartbeat resumed');
      _startPing();
      // also refresh quickly in case we missed a disconnect while paused
      _pongReceived = true;
    }
  }

  /// Called when app resumes from background. Ensures the WebSocket is still
  /// alive – the OS may have killed the socket while the app was paused
  /// without delivering onDone. If we think we are Connected but the channel
  /// is dead, force a reconnect instead of waiting for the next ping timeout
  /// (~50s) which causes the "connecting to relay" stuck state.
  Future<void> onAppResumed() async {
    final isConnected = state.state is Connected;
    final hasChannel = state.channel != null;
    final token = state.token;
    final relayUrl = state.relayUrl;
    debugPrint('[RUNMOTE] onAppResumed: state=${state.state.runtimeType}, hasChannel=$hasChannel, token=${token != null ? "present(${token.length}c)" : "null"}, relayUrl=$relayUrl, daemonConnected=${state.daemonConnected}');
    if (isConnected && hasChannel) {
      debugPrint('[RUNMOTE] onAppResumed: was Connected, validating socket');
      _startPing();
      // Send an immediate ping to validate the socket. If the sink is closed
      // sendRaw will call _onDisconnected and we will reconnect.
      _pongReceived = false;
      try {
        sendRaw({'jsonrpc': '2.0', 'method': r'$/ping'});
        debugPrint('[RUNMOTE] onAppResumed: ping sent, waiting for pong');
      } catch (e) {
        debugPrint('[RUNMOTE] onAppResumed: ping send failed: $e');
        // sendRaw already handles disconnect
      }
      // If no pong comes back quickly (relay/OS killed socket silently),
      // force a reconnect after a short grace period.
      Future.delayed(const Duration(seconds: 4), () {
        if (!_pongReceived && state.state is Connected) {
          debugPrint('[RUNMOTE] onAppResumed: no pong after 4s, forcing reconnect');
          _onDisconnected('Resume validation timeout');
        } else {
          debugPrint('[RUNMOTE] onAppResumed: pong received within 4s, socket alive');
        }
      });
      return;
    }
    // Not connected – try to reconnect with saved token if any.
    debugPrint('[RUNMOTE] onAppResumed: not connected (${state.state.runtimeType}), retrying via retryNow()');
    await retryNow();
    debugPrint('[RUNMOTE] onAppResumed: retryNow completed, new state=${state.state.runtimeType}');
  }

  Future<void> connect(String code, {String? relayUrl}) async {
    if (state.state case AcpConnectionState()
        when state.state is Connected || state.state is Connecting) {
      return;
    }

    final url = _sanitizeRelayUrl(relayUrl ?? state.relayUrl ?? defaultRelayUrl);
    debugPrint('[RUNMOTE] connect: url=$url');

    state = state.copyWith(
      state: const AcpConnectionState.connecting(),
      pairingCode: code,
      relayUrl: url,
      paired: false,
      error: null,
    );

    try {
      final uri = Uri.parse('$url/app');
      debugPrint('[RUNMOTE] connect: ws uri=$uri');
      final channel = WebSocketChannel.connect(uri);

      await channel.ready;

      state = state.copyWith(channel: channel);
      final socketGeneration = ++_socketGeneration;
      _reconnectAttempts = 0;
      _daemonDisconnected = false;

      // Send auth/pair with the pairing code
      final pairCompleter = Completer<void>();
      final pairId = _nextId;
      sendRaw({
        'jsonrpc': '2.0',
        'id': pairId,
        'method': 'auth/pair',
        'params': {'code': code},
      });

      _sub = channel.stream.listen(
        (data) => _handleMessage(data, pairId, pairCompleter),
        onError: (e) => _onSocketDisconnected(socketGeneration, 'Connection error: $e'),
        onDone: () => _onSocketDisconnected(socketGeneration, 'Connection closed'),
        cancelOnError: false,
      );

      // Wait for auth response (5s timeout)
      await pairCompleter.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => throw Exception('Pairing timed out'),
      );

      state = state.copyWith(
        state: const AcpConnectionState.connected(),
        paired: true,
      );
      _startPing();

      // Save pairing code
      final p = await _ref.read(preferencesServiceProvider.future);
      await p.setPairingCode(code);

      // Save token for reconnection
      if (state.token != null) {
        await p.setAuthToken(state.token!);
        await p.setRelayUrl(url);
      }

      sendRaw({
        'jsonrpc': '2.0',
        'id': _nextId,
        'method': 'agent/list',
        'params': {},
      });
    } catch (e) {
      debugPrint('[RUNMOTE] connect error: $e');
      final msg = '$e';
      // Don't auto-reconnect on auth errors — the pairing code is stale.
      final isAuthError = msg.contains('Pairing') || msg.contains('code');
      state = state.copyWith(
        state: AcpConnectionState.failed('$e'),
        error: '$e',
        paired: isAuthError ? false : state.paired,
      );
      if (!isAuthError) _scheduleReconnect();
    }
  }

  Future<ConnectWithTokenResult> connectWithToken(
      String token, String relayUrl) async {
    debugPrint('[RUNMOTE] connectWithToken: entry state=${state.state.runtimeType}, _isConnectingToken=$_isConnectingToken, url=$relayUrl, token=${token.substring(0, token.length > 8 ? 8 : token.length)}...');
    if (state.state case AcpConnectionState() when state.state is Connected) {
      debugPrint('[RUNMOTE] connectWithToken: already Connected, return success');
      return ConnectWithTokenResult.success;
    }
    if (_isConnectingToken) {
      // Another attempt is already in flight (e.g. a background
      // `_scheduleReconnect`). Don't claim success — that would make callers
      // (like `_autoConnectWithToken`) navigate away before the connection is
      // actually established. Report as unreachable so they keep retrying and
      // eventually observe the real result.
      debugPrint('[RUNMOTE] connectWithToken: _isConnectingToken true, return unreachable');
      return ConnectWithTokenResult.unreachable;
    }
    _isConnectingToken = true;
    final url = _sanitizeRelayUrl(relayUrl);
    debugPrint('[RUNMOTE] connectWithToken: sanitized url=$url');
    final wasReconnecting = state.state is Reconnecting;
    state = state.copyWith(
      state: wasReconnecting ? const AcpConnectionState.reconnecting() : const AcpConnectionState.connecting(),
      relayUrl: url,
      error: null,
    );

    try {
      final uri = Uri.parse('$url/app');
      debugPrint('[RUNMOTE] connectWithToken: ws uri=$uri');
      final channel = WebSocketChannel.connect(uri);
      // A cloud relay (e.g. free-tier Render) can take a while to boot back
      // up after idling. Treat a slow/unreachable relay separately from an
      // invalid token so callers can keep retrying instead of re-pairing.
      await channel.ready.timeout(
        _authTimeout,
        onTimeout: () => throw Exception('relay unreachable'),
      );

      state = state.copyWith(channel: channel, token: token);
      final socketGeneration = ++_socketGeneration;
      _reconnectAttempts = 0;
      _daemonDisconnected = false;

      final authCompleter = Completer<ConnectWithTokenResult>();
      final authId = _nextId;
      sendRaw({
        'jsonrpc': '2.0',
        'id': authId,
        'method': 'auth/token',
        'params': {'token': token},
      });

      _sub = channel.stream.listen(
        (data) => _handleTokenAuth(data, authId, authCompleter),
        onError: (e) => _onSocketDisconnected(socketGeneration, 'Connection error: $e'),
        onDone: () => _onSocketDisconnected(socketGeneration, 'Connection closed'),
        cancelOnError: false,
      );

      final result = await authCompleter.future.timeout(
        _authTimeout,
        onTimeout: () {
          debugPrint('[RUNMOTE] connectWithToken: auth timeout after ${_authTimeout.inSeconds}s, unreachable');
          return ConnectWithTokenResult.unreachable;
        },
      );
      debugPrint('[RUNMOTE] connectWithToken: auth result=$result');

      if (result == ConnectWithTokenResult.success) {
        final p = await _ref.read(preferencesServiceProvider.future);
        final savedPairingCode = p.getPairingCode();
        state = state.copyWith(
          state: const AcpConnectionState.connected(),
          paired: true,
          pairingCode: savedPairingCode ?? state.pairingCode,
        );
        _startPing();
        if (state.token != null) {
          await p.setAuthToken(state.token!);
          await p.setRelayUrl(url);
        }
        sendRaw({
          'jsonrpc': '2.0',
          'id': _nextId,
          'method': 'agent/list',
          'params': {},
        });
        _isConnectingToken = false;
        return result;
      } else {
        _sub?.cancel();
        _sub = null;
        channel.sink.close();
        state = state.copyWith(
          state: const AcpConnectionState.disconnected(),
          clearChannel: true,
        );
        _isConnectingToken = false;
        return result;
      }
    } catch (e, st) {
      debugPrint('[RUNMOTE] connectWithToken error: $e\n$st');
      _sub?.cancel();
      _sub = null;
      state = state.copyWith(
        state: AcpConnectionState.failed('$e'),
        error: '$e',
        clearChannel: true,
      );
      _isConnectingToken = false;
      return ConnectWithTokenResult.unreachable;
    }
  }

  void _handleTokenAuth(
      dynamic data, int authId, Completer<ConnectWithTokenResult> completer) {
    try {
      final json = jsonDecode(data as String) as Map<String, dynamic>;
      final method = json['method'] as String?;

      if (method == r'$/pong') {
        _handlePong();
        return;
      }

      // Handle auth/token response
      if (json['id'] == authId && !completer.isCompleted) {
        final result = json['result'] as Map<String, dynamic>?;
        if (result != null && result['authenticated'] == true) {
          final daemonId = result['daemonId'] as String?;
          final daemonName = result['daemonName'] as String?;
          final daemonConnected = result['daemonConnected'] as bool? ?? daemonId != null;
          debugPrint('[RUNMOTE] auth/token success: daemonId=$daemonId, name=$daemonName, daemonConnected=$daemonConnected');
          state = state.copyWith(
            daemonId: daemonId,
            daemonName: daemonName,
            daemonConnected: daemonConnected,
          );
          completer.complete(ConnectWithTokenResult.success);
          return;
        }
        debugPrint('[RUNMOTE] auth/token rejected');
        completer.complete(ConnectWithTokenResult.rejected);
        return;
      }

      // After auth, handle regular messages the same way as _handleMessage
      if (method == 'daemon/identified') {
        final params = json['params'] as Map<String, dynamic>?;
        final di = params?['daemonId'] as String?;
        final dn = params?['name'] as String?;
        if (di != null) {
          state = state.copyWith(
            daemonId: di,
            daemonName: dn,
            daemonConnected: true,
          );
        } else {
          state = state.copyWith(daemonConnected: true);
        }
        return;
      }

      if (method == 'daemon/disconnected') {
        debugPrint('[RUNMOTE] daemon/disconnected');
        _daemonDisconnected = true;
        _reconnectTimer?.cancel();
        _agentCapabilities.clear();
        _agentInfos.clear();
        _ref.read(activeSessionsProvider.notifier).clear();
        state = state.copyWith(
          daemonId: null,
          agents: const [],
          clearSelectedAgent: true,
          clearAgentInfo: true,
          clearCapabilities: true,
          daemonConnected: false,
        );
        return;
      }

      if (method == 'agent/list') {
        final params = json['params'] as Map<String, dynamic>?;
        if (params != null) {
          _handleAgentList(params);
          return;
        }
      }

      final result = json['result'] as Map<String, dynamic>?;
      if (result != null && result['agents'] is List<dynamic>) {
        _handleAgentList(result);
        return;
      }

      if (result != null && result['agentCapabilities'] is Map<String, dynamic>) {
        _handleInitialize(result);
        return;
      }

      // Route other messages to chat/session providers
      _messageController.add(json);
    } catch (e) {
      debugPrint('[RUNMOTE] _handleTokenAuth error: $e');
    }
  }

  void _handleMessage(dynamic data, int pairId, Completer<void> pairCompleter) {
    try {
      final json = jsonDecode(data as String) as Map<String, dynamic>;
      final method = json['method'] as String?;

      // Handle pong
      if (method == r'$/pong') {
        _handlePong();
        return;
      }

      // Handle auth/pair response
      if (json['id'] == pairId && !pairCompleter.isCompleted) {
        final result = json['result'] as Map<String, dynamic>?;
        if (result != null && result['paired'] == true) {
          final daemonId = result['daemonId'] as String?;
          final daemonName = result['daemonName'] as String?;
          final token = result['token'] as String?;
          state = state.copyWith(
            daemonId: daemonId,
            daemonName: daemonName,
            token: token,
            daemonConnected: daemonId != null,
          );
          pairCompleter.complete();
          return;
        }
        final error = json['error'] as Map<String, dynamic>?;
        final msg = error?['message'] as String? ?? 'Pairing rejected';
        debugPrint('[RUNMOTE] auth/pair failed: $msg');
        pairCompleter.completeError(Exception(msg));
        return;
      }

      // Handle daemon/identified (relay sends this when daemon is online)
      if (method == 'daemon/identified') {
        final params = json['params'] as Map<String, dynamic>?;
        final di = params?['daemonId'] as String?;
        final dn = params?['name'] as String?;
        if (di != null) {
          state = state.copyWith(
            daemonId: di,
            daemonName: dn,
            daemonConnected: true,
          );
        } else {
          state = state.copyWith(daemonConnected: true);
        }
        return;
      }

      // Handle daemon/disconnected
      if (method == 'daemon/disconnected') {
        debugPrint('[RUNMOTE] daemon/disconnected');
        _daemonDisconnected = true;
        _reconnectTimer?.cancel();
        _agentCapabilities.clear();
        _agentInfos.clear();
        _ref.read(activeSessionsProvider.notifier).clear();
        state = state.copyWith(
          daemonId: null,
          agents: const [],
          clearSelectedAgent: true,
          clearAgentInfo: true,
          clearCapabilities: true,
          daemonConnected: false,
        );
        return;
      }

      if (method == 'agent/list') {
        final params = json['params'] as Map<String, dynamic>?;
        if (params != null) {
          _handleAgentList(params);
          return;
        }
      }

      final result = json['result'] as Map<String, dynamic>?;
      if (result != null && result['agents'] is List<dynamic>) {
        _handleAgentList(result);
        return;
      }

      // Handle initialize response (forwarded from agent via daemon)
      // Daemon sends agent/initialize for each agent; result contains agentCapabilities
      if (result != null && result['agentCapabilities'] is Map<String, dynamic>) {
        _handleInitialize(result);
        return;
      }

      // Route other messages to chat/session providers
      _messageController.add(json);
    } catch (e) {
      debugPrint('[RUNMOTE] _handleMessage error: $e');
    }
  }

  void _handleAgentList(Map<String, dynamic> data) {
    final agents =
        (data['agents'] as List<dynamic>?)
            ?.whereType<Map<String, dynamic>>()
            .map(AcpAgent.fromJson)
            .toList() ??
        [];
    final selectedId = state.selectedAgentId;
    final selectedStillExists = agents.any((a) => a.id == selectedId);
    final agentId = selectedStillExists
        ? selectedId
        : _firstAgentWhereOrNull(agents, (agent) => agent.online)?.id;
    state = state.copyWith(
      agents: agents,
      selectedAgentId: agentId,
      agentInfo: agentId != null
          ? (_agentInfos[agentId] ??
              _firstAgentWhereOrNull(agents, (a) => a.id == agentId)?.toAgentInfo())
          : null,
      capabilities: agentId != null ? _agentCapabilities[agentId] : null,
    );
  }

  void _handleInitialize(Map<String, dynamic> result) {
    final agentId = result['agentId'] as String?;
    if (agentId == null) return;

    final agentInfoData = result['agentInfo'] as Map<String, dynamic>?;
    final capabilitiesData =
        result['agentCapabilities'] as Map<String, dynamic>?;

    if (agentInfoData != null) {
      _agentInfos[agentId] = AgentInfo.fromJson(agentInfoData);
    }
    if (capabilitiesData != null) {
      _agentCapabilities[agentId] =
          AgentCapabilities.fromJson(capabilitiesData);
    }

    // Only update the connection state if this response is for the selected agent.
    if (agentId == state.selectedAgentId) {
      state = state.copyWith(
        agentInfo: _agentInfos[agentId],
        capabilities: _agentCapabilities[agentId],
      );
    }
  }

  void sendRaw(Map<String, dynamic> message) {
    final channel = state.channel;
    if (channel == null) return;
    try {
      channel.sink.add(jsonEncode(message));
    } catch (e) {
      _onDisconnected('Send error: $e');
    }
  }

  int sendSessionMessage(String sessionId, String text,
      {List<Map<String, dynamic>>? extra}) {
    final id = _nextId;
    final prompt = <Map<String, dynamic>>[
      {'type': 'text', 'text': text},
    ];
    if (extra != null) prompt.addAll(extra);
    sendRaw({
      'jsonrpc': '2.0',
      'id': id,
      'method': 'session/prompt',
      'params': {
        if (state.selectedAgentId != null) 'agentId': state.selectedAgentId,
        'sessionId': sessionId,
        'prompt': prompt,
      },
    });
    return id;
  }

  Future<int> loadSession(String sessionId, String cwd) async {
    final id = _nextId;
    final prefs = await _ref.read(preferencesServiceProvider.future);
    final mcps = prefs.getMcpServers().map((s) => s.toJson()).toList();
    sendRaw({
      'jsonrpc': '2.0',
      'id': id,
      'method': 'session/load',
      'params': {
        if (state.selectedAgentId != null) 'agentId': state.selectedAgentId,
        'sessionId': sessionId,
        'cwd': cwd,
        'mcpServers': mcps,
      },
    });
    return id;
  }

  void closeSession(String sessionId) {
    sendRaw({
      'jsonrpc': '2.0',
      'id': _nextId,
      'method': 'session/close',
      'params': {
        if (state.selectedAgentId != null) 'agentId': state.selectedAgentId,
        'sessionId': sessionId,
      },
    });
  }

  Future<int> resumeSession(String sessionId, String cwd) async {
    final id = _nextId;
    final prefs = await _ref.read(preferencesServiceProvider.future);
    final mcps = prefs.getMcpServers().map((s) => s.toJson()).toList();
    sendRaw({
      'jsonrpc': '2.0',
      'id': id,
      'method': 'session/resume',
      'params': {
        if (state.selectedAgentId != null) 'agentId': state.selectedAgentId,
        'sessionId': sessionId,
        'cwd': cwd,
        'mcpServers': mcps,
      },
    });
    return id;
  }

  void loadAgents() {
    sendRaw({
      'jsonrpc': '2.0',
      'id': _nextId,
      'method': 'agent/list',
      'params': {},
    });
  }

  int getHome() {
    final id = _nextId;
    sendRaw({
      'jsonrpc': '2.0',
      'id': id,
      'method': 'filesystem/get_home',
      'params': {},
    });
    return id;
  }

  int listDirectory(String path, {bool showHidden = false}) {
    final id = _nextId;
    sendRaw({
      'jsonrpc': '2.0',
      'id': id,
      'method': 'filesystem/list_directory',
      'params': {'path': path, 'showHidden': showHidden},
    });
    return id;
  }

  int listDrives() {
    final id = _nextId;
    sendRaw({
      'jsonrpc': '2.0',
      'id': id,
      'method': 'filesystem/list_drives',
      'params': {},
    });
    return id;
  }

  int readTextFile(String path, {int? line, int? limit}) {
    final id = _nextId;
    final params = <String, dynamic>{'path': path};
    if (line != null) params['line'] = line;
    if (limit != null) params['limit'] = limit;
    sendRaw({
      'jsonrpc': '2.0',
      'id': id,
      'method': 'fs/read_text_file',
      'params': params,
    });
    return id;
  }

  int writeTextFile(String path, String content) {
    final id = _nextId;
    sendRaw({
      'jsonrpc': '2.0',
      'id': id,
      'method': 'fs/write_text_file',
      'params': {'path': path, 'content': content},
    });
    return id;
  }

  void selectAgent(String agentId) {
    final selectedAgent = _firstAgentWhereOrNull(
      state.agents,
      (agent) => agent.id == agentId,
    );
    if (selectedAgent == null) {
      debugPrint('[connection] selectAgent: agent $agentId not found');
      return;
    }
    debugPrint('[connection] selectAgent: $agentId (was ${state.selectedAgentId})');
    state = state.copyWith(
      selectedAgentId: agentId,
      agentInfo: _agentInfos[agentId] ?? selectedAgent.toAgentInfo(),
      capabilities: _agentCapabilities[agentId],
    );
  }

  void _onSocketDisconnected(int generation, String reason) {
    if (generation != _socketGeneration) {
      debugPrint('[RUNMOTE] ignoring disconnect from stale socket generation=$generation');
      return;
    }
    _onDisconnected(reason);
  }

  void _onDisconnected(String reason) {
    debugPrint('[RUNMOTE] _onDisconnected: reason="$reason", prevState=${state.state.runtimeType}, _daemonDisconnected=$_daemonDisconnected');
    // Make any remaining callbacks from this socket inert before cancelling it.
    _socketGeneration++;
    _stopPing();
    _sub?.cancel();
    _sub = null;
    // If Path A (daemon/disconnected message) already handled cleanup,
    // skip the expensive re-clear and don't schedule reconnect — the
    // daemon is offline, not the relay connection.
    if (_daemonDisconnected) {
      _daemonDisconnected = false;
      state = state.copyWith(
        clearChannel: true,
        state: const AcpConnectionState.disconnected(),
        error: reason,
      );
      debugPrint('[RUNMOTE] _onDisconnected: daemon path, new state=${state.state.runtimeType} (no reconnect)');
      return;
    }
    _agentCapabilities.clear();
    _agentInfos.clear();
    _ref.read(activeSessionsProvider.notifier).clear();
    // Keep `paired` and the saved token/relayUrl so the app can
    // auto-reconnect on resume or after a transient relay restart.
    // Only an explicit `disconnect()` or a permanent auth rejection
    // should clear pairing.
    state = state.copyWith(
      clearChannel: true,
      state: const AcpConnectionState.disconnected(),
      error: reason,
      daemonConnected: false,
    );
    debugPrint('[RUNMOTE] _onDisconnected: new state=${state.state.runtimeType}, scheduling reconnect, token=${state.token != null ? "present" : "null"}');
    _scheduleReconnect();
  }

  void _scheduleReconnect() {
    final token = state.token;
    final relayUrl = state.relayUrl;
    if (token == null || relayUrl == null) {
      debugPrint('[RUNMOTE] _scheduleReconnect: no token/relayUrl (token=${token != null}, url=$relayUrl), abort');
      return;
    }

    _reconnectTimer?.cancel();
    final delay = Duration(
      seconds: min(pow(2, _reconnectAttempts).toInt(), 60),
    );
    debugPrint('[RUNMOTE] _scheduleReconnect: attempt=$_reconnectAttempts, delay=${delay.inSeconds}s, token present, url=$relayUrl');
    _reconnectAttempts++;
    _reconnectTimer = Timer(delay, () async {
      debugPrint('[RUNMOTE] _scheduleReconnect: timer fired, trying connectWithToken');
      state = state.copyWith(state: const AcpConnectionState.reconnecting());
      final result = await connectWithToken(token, relayUrl);
      debugPrint('[RUNMOTE] _scheduleReconnect: connectWithToken result=$result');
      if (result == ConnectWithTokenResult.success) {
        _reconnectAttempts = 0;
      } else if (result == ConnectWithTokenResult.rejected) {
        // `rejected` right after a relay restart is often transient: the
        // free-tier DB is wiped, so the relay can only verify the
        // deterministic token while the daemon is online. Keep retrying.
        _scheduleReconnect();
      } else if (result == ConnectWithTokenResult.unreachable) {
        // Relay just wasn't reachable — keep backing off and retrying.
        _scheduleReconnect();
      }
    });
  }

  /// Cancel any pending reconnect and immediately try to reconnect with
  /// the saved token/URL. Called when the app resumes from background.
  Future<void> retryNow() async {
    final token = state.token;
    final relayUrl = state.relayUrl;
    debugPrint('[RUNMOTE] retryNow: entry state=${state.state.runtimeType}, token=${token != null ? "present" : "null"}, relayUrl=$relayUrl');
    if (token == null || relayUrl == null) {
      // Cold start: state has no token yet. Try to load from prefs.
      debugPrint('[RUNMOTE] retryNow: token or url null in state, loading from prefs');
      try {
        final p = await _ref.read(preferencesServiceProvider.future);
        final savedToken = p.getAuthToken();
        final savedUrl = p.getRelayUrl();
        debugPrint('[RUNMOTE] retryNow: prefs load token=${savedToken != null ? "present" : "null"}, url=$savedUrl');
        if (savedToken != null && savedUrl != null) {
          final savedPairingCode = p.getPairingCode();
          state = state.copyWith(token: savedToken, relayUrl: savedUrl, pairingCode: savedPairingCode ?? state.pairingCode);
          debugPrint('[RUNMOTE] retryNow: prefs has token, pairingCode=${savedPairingCode ?? "null"}, calling connectWithToken');
          final res = await connectWithToken(savedToken, savedUrl);
          debugPrint('[RUNMOTE] retryNow: connectWithToken result=$res');
          if (res != ConnectWithTokenResult.success) _scheduleReconnect();
          return;
        } else {
          debugPrint('[RUNMOTE] retryNow: prefs has no token/url, abort');
        }
      } catch (e) {
        debugPrint('[RUNMOTE] retryNow: prefs load error: $e');
      }
      return;
    }
    _reconnectTimer?.cancel();
    debugPrint('[RUNMOTE] retryNow: cancelled timer, current state=${state.state.runtimeType}');
    if (state.state is Connected || state.state is Connecting) {
      debugPrint('[RUNMOTE] retryNow: already Connected/Connecting, abort');
      return;
    }
    state = state.copyWith(state: const AcpConnectionState.reconnecting());
    debugPrint('[RUNMOTE] retryNow: set Reconnecting, calling connectWithToken url=$relayUrl');
    final result = await connectWithToken(token, relayUrl);
    debugPrint('[RUNMOTE] retryNow: connectWithToken result=$result, new state=${state.state.runtimeType}');
    if (result == ConnectWithTokenResult.success) {
      _reconnectAttempts = 0;
    } else if (result == ConnectWithTokenResult.rejected) {
      _scheduleReconnect();
    } else if (result == ConnectWithTokenResult.unreachable) {
      _scheduleReconnect();
    }
  }

  Future<void> disconnect() async {
    _socketGeneration++;
    _stopPing();
    _reconnectTimer?.cancel();
    _sub?.cancel();
    _sub = null;
    _agentCapabilities.clear();
    _agentInfos.clear();
    state.channel?.sink.close();
    state = const AcpConnection();
  }

  @override
  void dispose() {
    _socketGeneration++;
    _stopPing();
    _sub?.cancel();
    _reconnectTimer?.cancel();
    _messageController.close();
    state.channel?.sink.close();
    _agentCapabilities.clear();
    _agentInfos.clear();
    super.dispose();
  }
}

AcpAgent? _firstAgentWhereOrNull(
  Iterable<AcpAgent> agents,
  bool Function(AcpAgent agent) test,
) {
  for (final agent in agents) {
    if (test(agent)) return agent;
  }
  return null;
}

final connectionProvider =
    StateNotifierProvider<ConnectionNotifier, AcpConnection>((ref) {
      return ConnectionNotifier(ref);
    });
