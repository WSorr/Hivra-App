import 'package:bech32/bech32.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'dart:async';
import '../services/app_runtime_service.dart';
import '../services/capsule_history_projection_service.dart';
import '../services/capsule_passive_receive_coordinator.dart';
import '../services/capsule_state_manager.dart';
import '../services/invitation_intent_handler.dart';
import '../services/main_screen_module_service.dart';
import '../services/transport_health_policy_service.dart';
import '../services/ui_feedback_service.dart';
import '../services/ui_event_log_service.dart';
import '../services/plugin_runtime_module_service.dart';
import '../services/wasm_plugin_runtime_service.dart';
import '../models/invitation.dart';
import '../models/plugin_contract_ids.dart';
import '../models/wasm_plugin_models.dart';
import 'starters_screen.dart';
import 'capsule_history_screen.dart';
import 'capsule_chat_screen.dart';
import 'invitations_screen.dart';
import 'relationships_screen.dart';
import 'settings_screen.dart';
import 'wasm_plugins_screen.dart';
import 'plugin_workspace_screen.dart';

@visibleForTesting
String? installedPluginWorkspaceContractKind(WasmPluginRecord record) {
  if (record.packageKind.trim().toLowerCase() != 'zip' ||
      record.runtimeAbi?.trim() !=
          WasmPluginRuntimeService.requiredRuntimeAbi ||
      record.runtimeEntryExport?.trim() !=
          WasmPluginRuntimeService.requiredEntryExport ||
      (record.runtimeModulePath?.trim().isEmpty ?? true)) {
    return null;
  }

  final pluginId = canonicalPluginId(record.pluginId);
  if (pluginId == capsuleChatPluginId) return null;
  final contractKind = record.contractKind?.trim();
  final requiredCapabilities = requiredCapabilitiesForPlugin(
    pluginId: pluginId,
    contractKind: contractKind,
  );
  if (pluginId != null &&
      pluginId.isNotEmpty &&
      requiredCapabilities != null &&
      pluginCapabilitiesSatisfyContract(
        pluginId: pluginId,
        contractKind: contractKind,
        capabilities: record.capabilities,
      )) {
    return contractKind;
  }
  return null;
}

@visibleForTesting
Widget chatUnreadNavigationIcon(int unreadCount) {
  const icon = Icon(Icons.chat_bubble_outline);
  if (unreadCount <= 0) return icon;
  return Badge.count(
    key: const ValueKey<String>('chat-unread-badge'),
    count: unreadCount,
    child: icon,
  );
}

@visibleForTesting
bool showGlobalHeaderRefreshForTab(int selectedIndex) => selectedIndex != 2;

@visibleForTesting
bool shouldPausePassiveReceive(AppLifecycleState state) =>
    state == AppLifecycleState.paused || state == AppLifecycleState.detached;

class MainScreen extends StatefulWidget {
  const MainScreen({super.key});

  @override
  State<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends State<MainScreen> with WidgetsBindingObserver {
  int _selectedIndex = 0;
  final AppRuntimeService _runtime = AppRuntimeService();
  final UiEventLogService _uiLog = const UiEventLogService();
  late final MainScreenModule _module;
  PluginRuntimeModule? _pluginRuntimeModule;
  late final CapsuleStateManager _stateManager;
  late final InvitationIntentHandler _invitationIntents;
  late final CapsulePassiveReceiveCoordinator _passiveReceive;

  bool _bootstrapping = true;
  Stopwatch? _launchStopwatch;
  StreamSubscription<dynamic>? _connectivitySubscription;

  String _publicKeyText = '';
  int _starterCount = 0;
  int _relationshipCount = 0;
  int _pendingInvitations = 0;
  int _invitationsProjectionRefreshRevision = 0;
  int _chatUnreadCount = 0;
  bool _isNeste = true;
  String _ledgerHashHex = '0';
  int _ledgerVersion = 0;
  bool _hasLedgerHistory = false;
  String _activeCapsuleHex = '';
  TransportHealthSnapshot _transportHealth = TransportHealthSnapshot.healthy;

  String get _shortPublicKey {
    if (_publicKeyText.isEmpty) return 'No key';
    if (_publicKeyText.length <= 18) return _publicKeyText;
    return '${_publicKeyText.substring(0, 10)}...${_publicKeyText.substring(_publicKeyText.length - 6)}';
  }

  String get _shortLedgerHash {
    if (_ledgerHashHex.isEmpty) return '0';
    if (_ledgerHashHex.length <= 14) return _ledgerHashHex;
    return '${_ledgerHashHex.substring(0, 8)}...${_ledgerHashHex.substring(_ledgerHashHex.length - 4)}';
  }

  final List<String> _titles = const [
    'Starters',
    'Invitations',
    'Relationships',
    'Plugins',
    'Settings',
  ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _module = MainScreenModuleService(runtime: _runtime).build();
    _stateManager = _runtime.stateManager;
    _invitationIntents = _runtime.invitationIntents;
    _passiveReceive = _module.passiveReceive;
    _passiveReceive.addResultListener(_handlePassiveReceiveResult);
    _listenConnectivityChanges();
    Future.microtask(_bootstrapActiveRuntime);
  }

  PluginRuntimeModule get _pluginRuntime =>
      _pluginRuntimeModule ??=
          PluginRuntimeModuleService(runtime: _runtime).build();

  @override
  void dispose() {
    _connectivitySubscription?.cancel();
    _passiveReceive.removeResultListener(_handlePassiveReceiveResult);
    _passiveReceive.pauseForeground();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _listenConnectivityChanges() {
    _connectivitySubscription?.cancel();
    _connectivitySubscription = Connectivity().onConnectivityChanged.listen((
      dynamic result,
    ) {
      final hasTransport = _hasUsableTransport(result);
      if (!hasTransport) return;
      if (!mounted || _bootstrapping) return;
      unawaited(_receiveOnNetworkChange());
    });
  }

  bool _hasUsableTransport(dynamic result) {
    if (result is ConnectivityResult) {
      return result != ConnectivityResult.none;
    }
    if (result is Iterable) {
      for (final entry in result) {
        if (entry is ConnectivityResult && entry != ConnectivityResult.none) {
          return true;
        }
      }
      return false;
    }
    return true;
  }

  Future<void> _receiveOnNetworkChange() async {
    if (_activeCapsuleHex.isEmpty) return;
    final operationCapsuleHex = _activeCapsuleHex;
    debugPrint(
      '[StartupTiming] network_change_sync_start capsule=$operationCapsuleHex',
    );
    await _passiveReceive.notifyConnectivityRestored(
      capsuleHex: operationCapsuleHex,
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (_activeCapsuleHex.isNotEmpty) {
        unawaited(
          _passiveReceive.activateForeground(
            capsuleHex: _activeCapsuleHex,
            reason: CapsulePassiveReceiveReason.resume,
            followUpDelay: const Duration(seconds: 7),
          ),
        );
      }
      _loadCapsuleData();
      return;
    }

    // macOS reports an unfocused but still visible window as inactive. Keep
    // receiving there; only pause when the application is actually paused or
    // detached.
    if (shouldPausePassiveReceive(state)) {
      _passiveReceive.pauseForeground();
      _snapshotLedger();
    }
  }

  Future<void> _snapshotLedger() async {
    await _runtime.persistLedgerSnapshot();
  }

  Future<bool> _receiveTransportOnLaunch() async {
    final operationCapsuleHex = _activeCapsuleHex;
    final startedAtMs = _launchStopwatch?.elapsedMilliseconds;

    try {
      // Launch-time receive must stay lightweight so UI projection from ledger
      // remains responsive; full sync is still available via manual refresh.
      final result = await _passiveReceive.activateForeground(
        capsuleHex: operationCapsuleHex,
        reason: CapsulePassiveReceiveReason.launch,
        followUpDelay: const Duration(seconds: 7),
      );
      final staleAfterReceive = _isStaleCapsuleSyncRequest(operationCapsuleHex);
      if (result.ingress.code < 0) {
        debugPrint(
          '[StartupTiming] launch_receive_failed_code=${result.ingress.code}',
        );
      }
      debugPrint(
        '[StartupTiming] launch_receive_done_ms='
        '${_launchStopwatch?.elapsedMilliseconds ?? -1} '
        'started_ms=${startedAtMs ?? -1}',
      );
      if (staleAfterReceive) {
        debugPrint(
          '[StartupTiming] launch_receive_stale_result '
          'opCapsule=$operationCapsuleHex activeCapsule=$_activeCapsuleHex',
        );
        return false;
      }
      // Activation has one user-visible transport diagnostic. Background polls
      // remain silent; otherwise a capsule with no traffic spams the user.
      if (mounted) {
        UiFeedbackService.showSnackBar(
          context,
          result.ingress.message,
          source: 'transport.launch',
          enableCopy: false,
        );
      }
      return true;
    } catch (_) {
      // Launch-time receive is best-effort only.
      debugPrint(
        '[StartupTiming] launch_receive_failed_ms='
        '${_launchStopwatch?.elapsedMilliseconds ?? -1} '
        'started_ms=${startedAtMs ?? -1}',
      );
      return !_isStaleCapsuleSyncRequest(operationCapsuleHex);
    }
  }

  bool _isStaleCapsuleSyncRequest(String? capsuleHex) {
    final opCapsule = capsuleHex?.trim();
    if (opCapsule == null || opCapsule.isEmpty) {
      return false;
    }
    if (_activeCapsuleHex.isEmpty) {
      return false;
    }
    return opCapsule != _activeCapsuleHex;
  }

  Future<void> _handlePassiveReceiveResult(
    CapsulePassiveReceiveResult result,
  ) async {
    final appliesAutomatically = switch (result.reason) {
      CapsulePassiveReceiveReason.launch ||
      CapsulePassiveReceiveReason.resume ||
      CapsulePassiveReceiveReason.connectivity ||
      CapsulePassiveReceiveReason.periodic ||
      CapsulePassiveReceiveReason.followUp => true,
      CapsulePassiveReceiveReason.screenActivation ||
      CapsulePassiveReceiveReason.postSend ||
      CapsulePassiveReceiveReason.manual => false,
    };
    if (appliesAutomatically) {
      await _applyPassiveReceiveResult(result);
    } else if (result.chat.newMessageCount > 0) {
      await _refreshChatUnreadCount(capsuleHex: result.capsuleHex);
    }
    final count = result.chat.newMessageCount;
    if (count == 0 ||
        !mounted ||
        result.capsuleHex != _activeCapsuleHex ||
        result.capsuleHex != _runtime.activeCapsuleRootHex() ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    UiFeedbackService.showSnackBar(
      context,
      count == 1 ? 'New chat message' : 'New chat messages',
      source: 'chat.receive',
      duration: const Duration(seconds: 5),
      enableCopy: false,
      action: SnackBarAction(
        label: 'Open Chat',
        onPressed: () {
          if (mounted &&
              result.capsuleHex == _activeCapsuleHex &&
              ModalRoute.of(context)?.isCurrent == true) {
            _openChat();
          }
        },
      ),
    );
  }

  Future<void> _applyPassiveReceiveResult(
    CapsulePassiveReceiveResult result,
  ) async {
    if (!mounted || _isStaleCapsuleSyncRequest(result.capsuleHex)) return;
    if (result.ingress.code >= 0 ||
        result.attestations.storedCount > 0 ||
        result.chat.messages.isNotEmpty) {
      _loadCapsuleData();
      await _refreshChatUnreadCount(capsuleHex: result.capsuleHex);
    }
  }

  Future<void> _refreshChatUnreadCount({String? capsuleHex}) async {
    final expectedCapsule =
        (capsuleHex ?? _activeCapsuleHex).trim().toLowerCase();
    if (expectedCapsule.isEmpty ||
        expectedCapsule != _runtime.activeCapsuleRootHex()) {
      return;
    }
    final count = await _module.chatDelivery.unreadCachedMessageCount();
    if (!mounted ||
        expectedCapsule != _activeCapsuleHex ||
        expectedCapsule != _runtime.activeCapsuleRootHex()) {
      return;
    }
    setState(() {
      _chatUnreadCount = count;
    });
  }

  void _scheduleLaunchReceive() {
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      debugPrint(
        '[StartupTiming] first_frame_ms='
        '${_launchStopwatch?.elapsedMilliseconds ?? -1}',
      );
      final canRefreshAfterReceive = await _receiveTransportOnLaunch();
      if (!mounted) return;
      if (!canRefreshAfterReceive) return;
      debugPrint(
        '[StartupTiming] post_receive_refresh_ms='
        '${_launchStopwatch?.elapsedMilliseconds ?? -1}',
      );
    });
  }

  void _loadCapsuleData({bool refreshInvitationsProjection = false}) {
    _stateManager.refresh();
    final state = _stateManager.state;
    final runtimeRootKey = _runtime.capsuleRootPublicKey();
    final runtimeRootHex =
        runtimeRootKey == null
            ? null
            : _bytesToHex(runtimeRootKey).toLowerCase();
    if (!capsuleStateMatchesSelection(
      state: state,
      selectedCapsuleHex: _activeCapsuleHex,
      runtimeRootHex: runtimeRootHex,
    )) {
      debugPrint(
        '[CapsuleSelection] projection_stale_skip '
        'selected=$_activeCapsuleHex runtimeOwner=${_bytesToHex(state.publicKey)} '
        'runtimeRoot=${runtimeRootHex ?? 'none'}',
      );
      return;
    }
    final displayKey = runtimeRootKey ?? state.publicKey;
    final activeCapsuleHex =
        _activeCapsuleHex.isNotEmpty
            ? _activeCapsuleHex
            : (runtimeRootHex ?? _bytesToHex(state.publicKey));
    var pendingInvitations = state.pendingInvitations;

    // Keep header pending counter aligned with Invitations projection while
    // user is on Invitations screen (same source of truth as visible list).
    if (_selectedIndex == 1) {
      pendingInvitations =
          _invitationIntents
              .loadInvitations(capsuleHex: activeCapsuleHex)
              .where(
                (invitation) => invitation.status == InvitationStatus.pending,
              )
              .length;
    }

    setState(() {
      if (refreshInvitationsProjection) {
        _invitationsProjectionRefreshRevision++;
      }
      _starterCount = state.starterCount;
      _relationshipCount = state.relationshipCount;
      _pendingInvitations = pendingInvitations;
      _isNeste = state.isNeste;
      _ledgerHashHex = state.ledgerHashHex;
      _ledgerVersion = state.version;
      _hasLedgerHistory = state.hasLedgerHistory;
      if (_activeCapsuleHex != activeCapsuleHex) _chatUnreadCount = 0;
      _activeCapsuleHex = activeCapsuleHex;
      _publicKeyText =
          displayKey.isEmpty ? '' : _encodeCapsulePublicKey(displayKey);
      _transportHealth = _invitationIntents.transportHealthSnapshot(
        capsuleHex: activeCapsuleHex,
      );
    });
    unawaited(_refreshChatUnreadCount(capsuleHex: activeCapsuleHex));
  }

  String _bytesToHex(Uint8List bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  String _encodeCapsulePublicKey(Uint8List bytes) {
    final words = _convertBits(bytes, 8, 5, true);
    return bech32.encode(Bech32('h', words));
  }

  List<int> _convertBits(List<int> data, int from, int to, bool pad) {
    var acc = 0;
    var bits = 0;
    final result = <int>[];
    final maxValue = (1 << to) - 1;

    for (final value in data) {
      if (value < 0 || (value >> from) != 0) {
        throw ArgumentError('Invalid key byte for bech32 conversion');
      }
      acc = (acc << from) | value;
      bits += from;
      while (bits >= to) {
        bits -= to;
        result.add((acc >> bits) & maxValue);
      }
    }

    if (pad) {
      if (bits > 0) {
        result.add((acc << (to - bits)) & maxValue);
      }
    } else if (bits >= from || ((acc << (to - bits)) & maxValue) != 0) {
      throw ArgumentError('Invalid bech32 padding');
    }

    return result;
  }

  Future<void> _handleLedgerChanged() async {
    if (!mounted) return;
    _loadCapsuleData();
  }

  Future<void> _syncRelationshipsTransport() async {
    final operationCapsuleHex = _activeCapsuleHex;
    await _passiveReceive.trigger(
      capsuleHex: operationCapsuleHex,
      reason: CapsulePassiveReceiveReason.manual,
      quick: false,
      manualRetry: true,
    );
    if (!mounted) return;
    _loadCapsuleData();
  }

  Future<void> _refreshFromTopBar() async {
    if (_selectedIndex == 1) {
      final result = await _passiveReceive.trigger(
        capsuleHex: _activeCapsuleHex,
        reason: CapsulePassiveReceiveReason.manual,
        quick: false,
        manualRetry: true,
      );
      if (!mounted) return;
      _loadCapsuleData(refreshInvitationsProjection: true);
      showInvitationUserMessage(context, result.ingress.message);
      return;
    }
    _loadCapsuleData();
  }

  Future<void> _bootstrapActiveRuntime() async {
    _launchStopwatch = Stopwatch()..start();
    await _uiLog.log('startup.bootstrap', 'start');

    var ok = false;
    Object? failure;
    try {
      ok = await _runtime.bootstrapActiveCapsuleRuntime();
    } catch (error) {
      failure = error;
      await _uiLog.log('startup.bootstrap', 'error $error');
    }
    if (!mounted) return;

    if (!ok) {
      setState(() {
        _bootstrapping = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            failure == null
                ? 'Failed to bootstrap active capsule'
                : 'Failed to bootstrap active capsule: $failure',
          ),
        ),
      );
      return;
    }

    await _uiLog.log(
      'startup.bootstrap',
      'done elapsedMs=${_launchStopwatch?.elapsedMilliseconds ?? -1}',
    );
    debugPrint(
      '[StartupTiming] bootstrap_done_ms='
      '${_launchStopwatch?.elapsedMilliseconds ?? -1}',
    );
    _loadCapsuleData();
    setState(() {
      _bootstrapping = false;
    });
    _scheduleLaunchReceive();
  }

  Widget _buildCurrentScreen() {
    if (!_hasLedgerHistory && _selectedIndex != 4) {
      return _buildAwaitingHistoryState();
    }

    switch (_selectedIndex) {
      case 0:
        return StartersScreen(
          key: ValueKey('starters-$_activeCapsuleHex-$_ledgerVersion'),
          runtime: _runtime,
          activeCapsuleHex: _activeCapsuleHex,
          onLedgerChanged: _handleLedgerChanged,
          onOpenHistory: _openCapsuleHistory,
        );
      case 1:
        return InvitationsScreen(
          key: ValueKey('invitations-$_activeCapsuleHex'),
          runtime: _runtime,
          activeCapsuleHex: _activeCapsuleHex,
          ledgerVersion: _ledgerVersion,
          projectionRefreshRevision: _invitationsProjectionRefreshRevision,
          onLedgerChanged: _handleLedgerChanged,
          onOpenHistory: _openCapsuleHistory,
        );
      case 2:
        return RelationshipsScreen(
          key: ValueKey('relationships-$_activeCapsuleHex'),
          service: _module.relationshipService(
            activeCapsuleHex: _activeCapsuleHex,
          ),
          onLedgerChanged: _handleLedgerChanged,
          onSyncTransport: _syncRelationshipsTransport,
          onOpenHistory: _openCapsuleHistory,
          onMessage: _openChatForPeer,
          loadContactLabels: _module.loadContactLabels,
        );
      case 3:
        return WasmPluginsScreen(
          key: ValueKey('plugins-$_activeCapsuleHex-$_ledgerVersion'),
          embedded: true,
          module: _pluginRuntime,
          onOpenWorkspacePressed: _installedPluginWorkspaceAction,
        );
      case 4:
        return SettingsScreen(
          service: _module.settingsService(),
          onLedgerChanged: _handleLedgerChanged,
        );
      default:
        return StartersScreen(
          key: ValueKey('starters-$_activeCapsuleHex-$_ledgerVersion'),
          runtime: _runtime,
          activeCapsuleHex: _activeCapsuleHex,
          onLedgerChanged: _handleLedgerChanged,
          onOpenHistory: _openCapsuleHistory,
        );
    }
  }

  VoidCallback? _installedPluginWorkspaceAction(WasmPluginRecord record) {
    final workspaceOwner = _pluginRuntime.activeCapsuleRootHex();
    switch (installedPluginWorkspaceContractKind(record)) {
      case pluginWorkspaceContractKind:
        return () => Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder:
                (_) => PluginWorkspaceScreen(
                  capabilities: record.capabilities,
                  connectVps:
                      ({
                        required host,
                        required port,
                        required password,
                        required trustPeer,
                        bool reinstall = false,
                      }) => _pluginRuntime.connectWorkspaceVps(
                        record: record,
                        host: host,
                        port: port,
                        password: password,
                        trustPeer: trustPeer,
                        reinstall: reinstall,
                      ),
                  useOnline: () => _pluginRuntime.useWorkspaceOnline(record),
                  manageVps: (password, operation, observed) {
                    if (_pluginRuntime.activeCapsuleRootHex() !=
                        workspaceOwner) {
                      throw StateError('Capsule changed; reopen the plugin');
                    }
                    return _pluginRuntime.manageWorkspaceVps(
                      record: record,
                      password: password,
                      operation: operation,
                      observed: observed,
                    );
                  },
                  configureExecution: ({
                    required enabled,
                    required expiresAtMs,
                    expectedRevision,
                    observedAssignment,
                    revoke = false,
                    approvedScope,
                    credentialBindings,
                    ownerPassword,
                    settings = const {},
                  }) {
                    if (_pluginRuntime.activeCapsuleRootHex() !=
                        workspaceOwner) {
                      throw StateError(
                        'Capsule changed; reopen the plugin permissions',
                      );
                    }
                    return _pluginRuntime.setWorkspaceExecution(
                      record: record,
                      enabled: enabled,
                      expiresAtMs: expiresAtMs,
                      expectedRevision: expectedRevision,
                      observedAssignment: observedAssignment,
                      revoke: revoke,
                      approvedScope: approvedScope,
                      credentialBindings: credentialBindings,
                      ownerPassword: ownerPassword,
                      settings: settings,
                    );
                  },
                  listSecrets:
                      () =>
                          _pluginRuntime.listWorkspaceSecretReferences(record),
                  saveSecrets:
                      (secrets) => _pluginRuntime.saveWorkspaceSecretReferences(
                        record,
                        secrets,
                      ),
                  runWorkspaceAction:
                      (action, settings) => _pluginRuntime.runWorkspaceAction(
                        record: record,
                        action: action,
                        settings: settings,
                      ),
                  readWorkspaceStatus: () {
                    if (_pluginRuntime.activeCapsuleRootHex() !=
                        workspaceOwner) {
                      throw StateError('Capsule changed; reopen the plugin');
                    }
                    return _pluginRuntime.runWorkspaceAction(
                      record: record,
                      action: 'open',
                      readOnly: true,
                    );
                  },
                  loadLocalChoices: (action, access, approved) {
                    if (_pluginRuntime.activeCapsuleRootHex() !=
                        workspaceOwner) {
                      throw StateError('Capsule changed; reopen the plugin');
                    }
                    return _pluginRuntime.runWorkspaceAction(
                      record: record,
                      action: action,
                      choiceAccess: access,
                      choiceAccessApproved: approved,
                    );
                  },
                ),
          ),
        );
      default:
        return null;
    }
  }

  void _openChatForPeer(String rootKey) {
    final peer = _module.decodeCapsuleRootKey(rootKey);
    if (peer != null) _openChat(peerHex: _bytesToHex(peer));
  }

  void _openChat({String? peerHex}) {
    if (!_hasLedgerHistory ||
        _activeCapsuleHex != _runtime.activeCapsuleRootHex()) {
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder:
            (_) => CapsuleChatScreen(
              runtime: _runtime,
              initialPeerHex: peerHex,
              onUnreadChanged: _refreshChatUnreadCount,
              onOpenInvitations: () => setState(() => _selectedIndex = 1),
            ),
      ),
    );
  }

  Future<void> _openCapsuleHistory(CapsuleHistorySubject subject) {
    return Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder:
            (_) => CapsuleHistoryScreen(
              subject: subject,
              history: _module.capsuleHistory,
              aiAdvisor: _module.capsuleHistoryAi,
            ),
      ),
    );
  }

  Widget _buildAwaitingHistoryState() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              Icons.auto_stories_outlined,
              size: 64,
              color: Colors.grey.shade500,
            ),
            const SizedBox(height: 16),
            const Text(
              'Awaiting ledger history',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 10),
            Text(
              'This capsule is loaded, but its local ledger has no events yet. '
              'Import a ledger, restore a backup, or receive transport events to activate the capsule view.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.grey.shade400, height: 1.4),
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 12,
              runSpacing: 12,
              alignment: WrapAlignment.center,
              children: [
                OutlinedButton.icon(
                  onPressed: () {
                    setState(() => _selectedIndex = 4);
                  },
                  icon: const Icon(Icons.settings),
                  label: const Text('Open Settings'),
                ),
                FilledButton.icon(
                  onPressed: _loadCapsuleData,
                  icon: const Icon(Icons.refresh),
                  label: const Text('Refresh from ledger'),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Text(
              'Settings stays available for import and recovery.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.grey.shade500, fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }

  AppBar _capsuleAppBar() => AppBar(
        automaticallyImplyLeading: false,
        title: Text(_titles[_selectedIndex]),
        bottom: PreferredSize(
          preferredSize: Size.fromHeight(
            _transportHealth.isDegraded ? 128 : 110,
          ),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            color: Colors.grey.shade900,
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color:
                                  _isNeste
                                      ? Colors.green.shade900
                                      : Colors.orange.shade900,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              _isNeste ? 'NESTE' : 'HOOD',
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                                color:
                                    _isNeste
                                        ? Colors.green.shade300
                                        : Colors.orange.shade300,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Tooltip(
                              message:
                                  _publicKeyText.isEmpty
                                      ? 'No capsule key'
                                      : _publicKeyText,
                              waitDuration: const Duration(milliseconds: 200),
                              showDuration: const Duration(seconds: 12),
                              preferBelow: false,
                              verticalOffset: 18,
                              padding: const EdgeInsets.all(12),
                              constraints: const BoxConstraints(maxWidth: 520),
                              decoration: BoxDecoration(
                                color: const Color(0xFF11161D),
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: const Color(0xFF2C3642),
                                ),
                              ),
                              textStyle: const TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                                fontFamily: 'monospace',
                                height: 1.35,
                              ),
                              child: Text(
                                _shortPublicKey,
                                style: const TextStyle(
                                  fontSize: 12,
                                  fontFamily: 'monospace',
                                ),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ),
                          IconButton(
                            icon: const Icon(
                              Icons.copy,
                              size: 16,
                              semanticLabel: 'Copy capsule key',
                            ),
                            splashRadius: 16,
                            tooltip: 'Copy capsule key',
                            onPressed:
                                _publicKeyText.isEmpty
                                    ? null
                                    : () async {
                                      await Clipboard.setData(
                                        ClipboardData(text: _publicKeyText),
                                      );
                                      if (!mounted) return;
                                      ScaffoldMessenger.of(
                                        context,
                                      ).showSnackBar(
                                        const SnackBar(
                                          content: Text('Capsule key copied'),
                                        ),
                                      );
                                    },
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          _buildStatItem(
                            icon: Icons.grid_3x3,
                            value: _starterCount.toString(),
                            label: 'Starters',
                            color: Colors.blue,
                          ),
                          const SizedBox(width: 16),
                          _buildStatItem(
                            icon: Icons.people,
                            value: _relationshipCount.toString(),
                            label: 'Relationships',
                            color: Colors.green,
                          ),
                          const SizedBox(width: 16),
                          if (MediaQuery.sizeOf(context).width < 360)
                            IconButton(
                              key: const ValueKey('open-capsule-chat'),
                              tooltip: _chatButtonLabel,
                              onPressed: _hasLedgerHistory ? _openChat : null,
                              icon: chatUnreadNavigationIcon(_chatUnreadCount),
                            )
                          else
                            Tooltip(
                              message: _chatButtonLabel,
                              child: TextButton.icon(
                                key: const ValueKey('open-capsule-chat'),
                                onPressed: _hasLedgerHistory ? _openChat : null,
                                icon: chatUnreadNavigationIcon(
                                  _chatUnreadCount,
                                ),
                                label: const Text('Chat'),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        _hasLedgerHistory
                            ? 'Ledger v$_ledgerVersion · hash $_shortLedgerHash'
                            : 'Ledger empty · awaiting history',
                        style: const TextStyle(
                          fontSize: 10,
                          color: Colors.grey,
                          fontFamily: 'monospace',
                        ),
                      ),
                      if (_transportHealth.isDegraded) ...[
                        const SizedBox(height: 4),
                        Text(
                          'Transport degraded · retry now or wait ${_transportHealth.cooldownRemaining.inSeconds}s',
                          style: TextStyle(
                            fontSize: 10,
                            color: Colors.orange.shade300,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (showGlobalHeaderRefreshForTab(_selectedIndex))
                  IconButton(
                    icon: const Icon(
                      Icons.refresh,
                      semanticLabel: 'Refresh current view',
                    ),
                    onPressed: _refreshFromTopBar,
                    tooltip: 'Refresh',
                  ),
              ],
            ),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    if (_bootstrapping) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    final screen = _buildCurrentScreen();
    return Scaffold(
      appBar: screen is WasmPluginsScreen ? null : _capsuleAppBar(),
      body: screen,
      bottomNavigationBar: BottomNavigationBar(
        type: BottomNavigationBarType.fixed,
        currentIndex: _selectedIndex,
        onTap: (index) {
          setState(() {
            _selectedIndex = index;
          });
        },
        items: [
          const BottomNavigationBarItem(
            icon: Icon(Icons.grid_3x3),
            label: 'Starters',
          ),
          BottomNavigationBarItem(
            icon:
                _pendingInvitations > 0
                    ? Badge.count(
                      key: const ValueKey('pending-invitations-badge'),
                      count: _pendingInvitations,
                      child: const Icon(Icons.mail),
                    )
                    : const Icon(Icons.mail),
            label: 'Invitations',
          ),
          const BottomNavigationBarItem(
            icon: Icon(Icons.people),
            label: 'Relationships',
          ),
          const BottomNavigationBarItem(
            icon: Icon(Icons.extension),
            label: 'Plugins',
          ),
          const BottomNavigationBarItem(
            icon: Icon(Icons.settings),
            label: 'Settings',
          ),
        ],
      ),
    );
  }

  String get _chatButtonLabel =>
      _chatUnreadCount == 0
          ? 'Open Chat'
          : 'Open Chat, $_chatUnreadCount unread';

  Widget _buildStatItem({
    required IconData icon,
    required String value,
    required String label,
    required Color color,
  }) {
    return Expanded(
      child: Row(
        children: [
          Icon(icon, size: 16, color: color),
          const SizedBox(width: 4),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  value,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.bold,
                    color: color,
                  ),
                ),
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 10, color: Colors.grey),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
