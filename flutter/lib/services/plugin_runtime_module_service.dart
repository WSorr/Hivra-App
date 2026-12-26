import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../models/plugin_contract_ids.dart';
import '../models/plugin_host_api_models.dart';
import '../models/wasm_plugin_models.dart';
import 'ai_doctor_credential_store.dart';
import 'app_runtime_service.dart';
import 'capsule_ai_runtime_service.dart';
import 'capsule_file_store.dart';
import 'capsule_scoped_secret_vault.dart';
import 'plugin_workspace_runtime.dart';
import 'plugin_workspace_remote_service.dart';
import 'wasm_plugin_package_preflight_service.dart';
import 'ui_event_log_service.dart';
import 'wasm_plugin_registry_service.dart';
import 'wasm_plugin_source_catalog_service.dart';

class PluginRuntimeModule extends PluginWorkspaceRuntime {
  static final _startingVpsWorkspaces = <(String, String)>{};
  static const _vpsAssignmentFields = [
    'executor',
    'executor_id',
    'package_id',
    'package_digest',
    'handoff_id',
    'revision',
  ];
  final _vpsStatusReads = <(String, String), _VpsStatusRead>{};
  final WasmPluginSourceCatalogService sourceCatalog;
  final UiEventLogService uiLog;
  final CapsuleFileStore _fileStore;
  final CapsuleScopedSecretVault _secretVault;
  final PluginWorkspaceRemoteService? _providedRemote;
  late final PluginWorkspaceRemoteService _remote =
      _providedRemote ??
      PluginWorkspaceRemoteService(
        files: _fileStore,
        vault: _secretVault,
        registry: registry,
      );

  PluginRuntimeModule({
    required super.registry,
    required this.sourceCatalog,
    required super.pluginHostApi,
    required this.uiLog,
    required super.fileStore,
    required CapsuleScopedSecretVault secretVault,
    required super.readActiveCapsuleRootHex,
    super.capabilities,
    super.infer,
    PluginWorkspaceRemoteService? workspaceRemote,
  }) : _fileStore = fileStore,
       _providedRemote = workspaceRemote,
       _secretVault = secretVault,
       super(
         runnerGeneration: PluginWorkspaceRuntime.processGeneration,
         resolveCredentialReferences: secretVault.resolveReferences,
       );

  Future<void> removePlugin(
    WasmPluginRecord record, {
    bool deleteSavedData = false,
  }) async {
    return _removePlugin(record, deleteSavedData: deleteSavedData);
  }

  Future<void> _removePlugin(
    WasmPluginRecord record, {
    required bool deleteSavedData,
  }) async {
    final current = (await registry.loadPlugins()).where(
      (r) => r.id == record.id,
    );
    if (current.isEmpty) return;
    if (!current.single.removalPending) {
      await _returnAssignmentsForRemoval(record.pluginId);
    }
    // Stop admission first, then let in-flight continuations fail before
    // deleting state; otherwise a late write can recreate an uninstalled plugin.
    await registry.removePlugin(
      record.id,
      cleanup: () async {
        final pluginId = record.pluginId?.trim();
        if (pluginId != null && pluginId.isNotEmpty) {
          stopWorkspaceScheduling(pluginId: pluginId);
          await drainWorkspaceActions(pluginId);
          await _fileStore.deletePluginStateFromAllCapsules(
            pluginId,
            beforeDelete:
                (owners) =>
                    _secretVault.deletePlugin(pluginId, capsuleHexes: owners),
            preserveFileNames: {
              'external_effects.v1.json',
              'workspace-execution.v1.json',
              if (record.contractKind == pluginWorkspaceContractKind &&
                  !deleteSavedData)
                'workspace.v1.json',
            },
            preserveFilePrefixes:
                record.contractKind == pluginWorkspaceContractKind &&
                        !deleteSavedData
                    ? const {'data-'}
                    : const {},
          );
        }
      },
    );
  }

  Future<WasmPluginRecord> installPluginFromFile(File file) async {
    final inspected = await const WasmPluginPackagePreflightService().inspect(
      file,
    );
    if (inspected.pluginId == capsuleChatPluginId) {
      throw const FormatException(
        'Chat is built into Capsule. Open it from the top bar.',
      );
    }
    return _finishInstallation(
      registry.installPluginFromFile(
        file,
        validateRecord: (record) {
          if (record.pluginId != inspected.pluginId) {
            throw StateError('Installation input changed');
          }
        },
      ),
    );
  }

  Future<WasmPluginRecord> installPluginFromSource(
    WasmPluginSourceCatalogEntry entry,
  ) async {
    if (canonicalPluginId(entry.pluginId) == capsuleChatPluginId) {
      throw const FormatException(
        'Chat is built into Capsule. Open it from the top bar.',
      );
    }
    return _finishInstallation(sourceCatalog.installFromSourceEntry(entry));
  }

  Future<WasmPluginRecord> _finishInstallation(
    Future<WasmPluginRecord> installation,
  ) async {
    final record = await installation;
    if (record.contractKind == pluginWorkspaceContractKind &&
        record.pluginId != null) {
      stopWorkspaceScheduling(pluginId: record.pluginId);
    }
    return record;
  }

  Future<void> _returnAssignmentsForRemoval(String? pluginId) async {
    final records = (await registry.loadPlugins()).where(
      (r) =>
          r.pluginId == pluginId &&
          r.contractKind == pluginWorkspaceContractKind,
    );
    if (records.isEmpty) return;
    final record = records.single;
    final root = await _fileStore.capsulesRoot();
    if (!await root.exists()) return;
    await for (final entity in root.list(followLinks: false)) {
      final owner = entity.path.split(Platform.pathSeparator).last;
      if (entity is! Directory || !RegExp(r'^[0-9a-f]{64}$').hasMatch(owner)) {
        continue;
      }
      final grant = await super.readWorkspaceExecution(
        record,
        enforceHost: false,
        ownerCapsuleHex: owner,
        allowRemoteRecoveryBinding: true,
      );
      var connection = await _remote.connection(owner, record.pluginId!);
      if (grant?['executor'] == 'vps') {
        final assigned = connection;
        if (assigned == null ||
            assigned['executor_id'] != grant!['executor_id']) {
          throw StateError(
            'Reconnect the assigned VPS before removing this package',
          );
        }
        final result = await _remote.request(assigned, 'return', {
          'handoff_id': grant['handoff_id'],
        });
        await restoreWorkspaceFromVps(
          record: record,
          executorId: assigned['executor_id'] as String,
          checkpoint: Map<String, dynamic>.from(result['checkpoint'] as Map),
          ownerCapsuleHex: owner,
          beforeRestore: () => _remote.rememberRemoval(assigned),
        );
        connection = await _remote.connection(owner, record.pluginId!);
      }
      final removing = connection;
      if (removing != null && removing['removal'] != null) {
        await withWorkspaceAuthority(
          owner,
          record,
          () => _remote.uninstall(removing),
        );
      }
    }
    stopWorkspaceScheduling(pluginId: record.pluginId);
  }

  Future<void> connectWorkspaceVps({
    required WasmPluginRecord record,
    required String host,
    required int port,
    required String password,
    required Future<bool> Function(String) trustPeer,
    String? runningCommit,
    bool reinstall = false,
  }) async {
    final owner = activeCapsuleRootHex();
    if (owner == null) throw StateError('Open a Capsule first');
    final grant = await super.readWorkspaceExecution(
      record,
      enforceHost: false,
      allowRemoteRecoveryBinding: true,
    );
    final binding = await registry.resolveRuntimeBinding(record.pluginId!);
    if (binding.packageId != record.id) throw StateError('Package changed');
    await _remote.connect(
      owner: owner,
      record: record,
      host: host,
      port: port,
      password: password,
      trustPeer: trustPeer,
      runningCommit: runningCommit,
      reinstall: reinstall,
      assignedExecutorId:
          grant?['executor'] == 'vps' ? grant!['executor_id'] as String : null,
      stillOwned: () => activeCapsuleRootHex() == owner,
      saveAuthorized:
          (save) => withWorkspaceAuthority(owner, record, () async {
            final installed = await registry.resolveRuntimeBinding(
              record.pluginId!,
            );
            final current = await super.readWorkspaceExecution(
              record,
              ownerCapsuleHex: owner,
              enforceHost: false,
              allowRemoteRecoveryBinding: true,
            );
            if (activeCapsuleRootHex() != owner ||
                installed.packageId != binding.packageId ||
                installed.packageDigestHex != binding.packageDigestHex ||
                current?['revision'] != grant?['revision']) {
              throw StateError('Workspace changed while connecting to the VPS');
            }
            await save();
          }),
    );
  }

  Future<Map<String, dynamic>> manageWorkspaceVps({
    required WasmPluginRecord record,
    required String password,
    required VpsRunOperation operation,
    required Map<String, dynamic>? observed,
  }) async {
    final owner = activeCapsuleRootHex();
    final plugin = record.pluginId;
    if (owner == null ||
        plugin == null ||
        !record.capabilities.contains('workspace.schedule')) {
      throw StateError('Open an installed workspace first');
    }
    final connection = await _remote.connection(owner, plugin);
    final installed = await registry.resolveRuntimeBinding(plugin);
    if (connection == null || installed.packageId != record.id) {
      throw StateError('Connect the VPS for this workspace first');
    }
    final result = await _remote.manageCurrentRun(
      connection,
      password: password,
      operation: operation,
      observed: observed,
      stillOwned: () => activeCapsuleRootHex() == owner,
    );
    if (operation == VpsRunOperation.stop) {
      final workspace = (owner, plugin);
      final read = _vpsStatusReads[workspace];
      if (read != null &&
          read.binding['executor'] == null &&
          mapEquals(
            read.lastConfirmed?.view['token'] as Map?,
            observed?['token'] as Map?,
          )) {
        _vpsStatusReads[workspace] = _VpsStatusRead(read.binding, (
          receivedAtMs: DateTime.now().millisecondsSinceEpoch,
          view: result,
        ));
      }
    }
    return result;
  }

  Future<void> useWorkspaceOnline(WasmPluginRecord record) async {
    final owner = activeCapsuleRootHex();
    if (owner == null) throw StateError('Open a Capsule first');
    final grant = await super.readWorkspaceExecution(
      record,
      enforceHost: false,
      allowRemoteRecoveryBinding: true,
    );
    if (grant?['executor'] == 'vps') {
      final c = await _remote.connection(owner, record.pluginId!);
      if (c == null || c['executor_id'] != grant!['executor_id']) {
        throw StateError('Assigned VPS connection is unavailable');
      }
      final result = await _remote.request(c, 'return', {
        'handoff_id': grant['handoff_id'],
      });
      await restoreWorkspaceFromVps(
        record: record,
        executorId: c['executor_id'] as String,
        checkpoint: Map<String, dynamic>.from(result['checkpoint'] as Map),
      );
    }
    await withWorkspaceAuthority(owner, record, () async {
      if (activeCapsuleRootHex() != owner) throw StateError('Capsule changed');
      await _remote.selectOnline(owner, record.pluginId!);
    });
  }

  Future<List<Map<String, String>>> listWorkspaceSecretReferences(
    WasmPluginRecord record,
  ) => _workspaceSecretReferences(
    record,
    (owner, _) =>
        _secretVault.listReferences(owner, pluginId: record.pluginId!),
  );

  Future<List<Map<String, String>>> saveWorkspaceSecretReferences(
    WasmPluginRecord record,
    List<Map<String, String>> secrets,
  ) => _workspaceSecretReferences(
    record,
    (owner, authorize) => _secretVault.addReferences(
      capsuleHex: owner,
      pluginId: record.pluginId!,
      secrets: secrets,
      authorize: authorize,
    ),
  );

  Future<List<Map<String, String>>> _workspaceSecretReferences(
    WasmPluginRecord record,
    Future<List<Map<String, String>>> Function(
      String owner,
      Future<void> Function() authorize,
    )
    operation,
  ) async {
    final owner = activeCapsuleRootHex();
    if (owner == null) throw StateError('Open a Capsule first');
    final binding = await registry.resolveRuntimeBinding(record.pluginId!);
    if (binding.packageId != record.id) throw StateError('Package changed');
    Future<void> authorize() async {
      final current = await registry.resolveRuntimeBinding(record.pluginId!);
      if (activeCapsuleRootHex() != owner ||
          current.packageId != binding.packageId ||
          current.packageDigestHex != binding.packageDigestHex) {
        throw StateError('Capsule or package changed');
      }
    }

    final references = await operation(owner, authorize);
    await authorize();
    return references;
  }

  // Package installation does not change the existing VPS grant.
  bool _isPreviousPackageAssignment(
    WasmPluginRecord record,
    Map<String, dynamic>? grant,
  ) => grant?['executor'] == 'vps' && grant?['package_id'] != record.id;

  static const _updatedPackageStart =
      'Confirm a new Start on the assigned VPS to use the updated package';

  // Prefill only the replacement's editable form. Opening it does not give
  // the new package the previous grant, its credentials or any authority.
  static Map _replacementField(Map field, Map ownerSettings) {
    final value = ownerSettings[field['id']];
    return switch ((field['type'], value)) {
      ('text' || 'choice', String()) ||
      ('integer', int()) ||
      ('number', num()) => {...field, 'value': value},
      _ => field,
    };
  }

  Future<List<Map<String, dynamic>>> _confirmedFields(
    WasmPluginRecord record,
    Map settings, {
    List? localFields,
  }) async {
    if (localFields == null) {
      try {
        final local = await super.runWorkspaceAction(
          record: record,
          action: 'open',
          readOnly: true,
        );
        localFields = local['fields'] as List;
      } on Exception {
        // The confirmed assignment remains readable without a local form.
      } on StateError {
        // An unavailable local presentation is not an unavailable VPS.
      }
    }
    // The grant supplies the values. The package only supplies their labels.
    final labels = <String, String>{
      for (final field in localFields ?? const [])
        field['id'] as String: field['label'] as String,
    };
    final result = <Map<String, dynamic>>[];
    for (final id in {...labels.keys, ...settings.keys}) {
      if (!settings.containsKey(id)) continue;
      final label = (labels[id] ?? id.toString().replaceAll('_', ' '))
          .replaceFirst(RegExp(r'^Draft\s+', caseSensitive: false), '');
      result.add({
        'id': id,
        'label':
            label.isEmpty
                ? id
                : '${label[0].toUpperCase()}${label.substring(1)}',
        'value': settings[id],
      });
    }
    return result;
  }

  _VpsStatusRead _beginVpsStatusRead(
    (String, String) workspace,
    Map<String, dynamic> grant,
    Map<String, dynamic> connection,
  ) {
    final binding = {
      for (final key in _vpsAssignmentFields) key: grant[key],
      for (final key in const ['host', 'port', 'fingerprint'])
        key: connection[key],
    };
    final previous = _vpsStatusReads[workspace];
    final read = _VpsStatusRead(
      binding,
      mapEquals(previous?.binding, binding) ? previous?.lastConfirmed : null,
    );
    _vpsStatusReads[workspace] = read;
    return read;
  }

  Future<Map<String, dynamic>> _readSelectedVpsRun(
    WasmPluginRecord record,
    String owner,
    Map<String, dynamic> connection,
  ) async {
    final plugin = record.pluginId!;
    final workspace = (owner, plugin);
    final read = _beginVpsStatusRead(workspace, {
      'package_id': record.id,
      'executor_id': connection['executor_id'],
    }, connection);
    Map<String, dynamic>? observed;
    try {
      observed = await manageWorkspaceVps(
        record: record,
        password: '',
        operation: VpsRunOperation.view,
        observed: null,
      );
    } catch (_) {
      // The selected device key cannot confirm the run during an outage.
    }
    final selected = await _remote.connection(owner, plugin);
    if (!identical(_vpsStatusReads[workspace], read) ||
        activeCapsuleRootHex() != owner ||
        !mapEquals(connection, selected)) {
      throw StateError('VPS selection changed during observation');
    }
    if (observed == null) {
      return {
        'state': 'unavailable',
        ...?read.lastConfirmed?.view,
        'stale': true,
        'can_stop': false,
      };
    }
    read.lastConfirmed = (
      receivedAtMs: DateTime.now().millisecondsSinceEpoch,
      view: observed,
    );
    return observed;
  }

  @override
  Future<Map<String, dynamic>> runWorkspaceAction({
    required WasmPluginRecord record,
    required String action,
    Map<String, dynamic> settings = const {},
    bool readOnly = false,
    Map<String, dynamic>? choiceAccess,
    bool choiceAccessApproved = false,
  }) async {
    if (choiceAccess != null) {
      return super.runWorkspaceAction(
        record: record,
        action: action,
        choiceAccess: choiceAccess,
        choiceAccessApproved: choiceAccessApproved,
      );
    }
    final owner = activeCapsuleRootHex();
    if (owner == null) throw StateError('Open a Capsule first');
    final grant = await super.readWorkspaceExecution(
      record,
      enforceHost: false,
      allowRemoteRecoveryBinding: true,
    );
    final c = await _remote.connection(owner, record.pluginId!);
    final workspace = (owner, record.pluginId!);
    Future<Map<String, dynamic>> controllerView(
      Map<String, dynamic> selected,
      Map<String, dynamic> run,
    ) async {
      final token = run['token'] as Map?;
      final verified =
          run['stale'] != true &&
          token?['owner'] == owner &&
          token?['plugin_id'] == record.pluginId &&
          token?['handoff_id'] is String &&
          token?['revision'] is int;
      // Only the installed package supplies the form and permission request.
      // An enrolled controller never imports the other device's grant.
      final draft =
          verified
              ? await super.runWorkspaceAction(
                record: record,
                action: 'open',
                readOnly: true,
              )
              : const <String, dynamic>{};
      return {
        'title': record.displayName,
        ...draft,
        'fields': draft['fields'] ?? const [],
        'actions': [
          for (final a in draft['actions'] as List? ?? const [])
            if (a['host'] == 'workspace.start') a,
        ],
        'execution': null,
        'current_vps_run': run,
        'host_connection': {
          'target': 'vps',
          'host': selected['host'],
          'port': selected['port'],
          'saved': true,
          if (verified)
            'assignment': {
              'handoff_id': token!['handoff_id'],
              'revision': token['revision'],
              'fingerprint': selected['fingerprint'],
            },
          'health': run['stale'] == true ? 'unavailable' : 'running',
        },
      };
    }

    if (grant?['executor'] == 'vps') {
      final previousPackage = _isPreviousPackageAssignment(record, grant);
      final opening = action == 'open';
      var connection = c?['executor_id'] == grant!['executor_id'] ? c : null;
      if (previousPackage && !opening) {
        throw StateError(_updatedPackageStart);
      }
      if (connection == null && !previousPackage) {
        throw StateError('Assigned VPS is unavailable; no local fallback');
      }
      final statusRead =
          opening && !previousPackage && connection != null
              ? _beginVpsStatusRead(workspace, grant, connection)
              : null;
      if (opening && statusRead == null) _vpsStatusReads.remove(workspace);
      Map<String, dynamic>? result;
      String? unavailable;
      if (connection == null) {
        unavailable = 'unavailable';
      } else {
        final target = connection;
        try {
          if (opening) {
            result = await _readAssignedStatus(grant, target);
            if (!previousPackage && result['runner']?['state'] == 'running') {
              final binding = Map<String, dynamic>.from(
                result['binding'] as Map,
              );
              if (grant['start_pending'] == true ||
                  target['package_id'] != binding['package_id'] ||
                  target['package_digest'] != binding['package_digest']) {
                // Recover a lost setup acknowledgement using the verified
                // handoff in the status reply. This only saves transport metadata.
                connection = await confirmWorkspaceHandoff(
                  record,
                  grant,
                  () => _remote.rememberBinding(
                    target,
                    binding,
                    digest: grant['package_digest'] as String,
                  ),
                );
              }
            }
          } else {
            result = await _runAssignedWorkspace(
              record,
              grant,
              target,
              action,
              settings,
            );
          }
          final state = result['runner']?['state'];
          if (state == 'replaced' || state == 'not_started') {
            if (!opening) {
              throw StateError(
                'The VPS no longer runs this assignment; use Start',
              );
            }
            unavailable = state as String;
          } else if (result['view'] is! Map ||
              (opening && result['observation_error'] != null) ||
              (previousPackage && result['view']['execution'] is! Map)) {
            throw StateError(
              'VPS observation unavailable; its lifecycle is not verified',
            );
          }
        } catch (_) {
          if (!opening) rethrow;
          unavailable = 'unavailable';
        }
      }
      final Map<String, dynamic> view;
      if (unavailable != null || previousPackage) {
        // This is this Capsule's own retained view, not the other executor's
        // controls. The common read-only path cannot dispatch or schedule.
        view = await super.runWorkspaceAction(
          record: record,
          action: 'open',
          readOnly: true,
        );
      } else {
        view = Map<String, dynamic>.from(result!['view'] as Map);
      }
      final disconnected = unavailable == 'unavailable' && !previousPackage;
      final confirmedFields =
          opening &&
                  !previousPackage &&
                  (disconnected ||
                      unavailable == null &&
                          result?['runner']?['state'] == 'running' &&
                          result?['view']?['execution'] is Map &&
                          (view['fields'] as List?)?.isEmpty == true) &&
                  grant['scope']?['action'] != null &&
                  grant['settings'] is Map &&
                  (grant['settings'] as Map).isNotEmpty
              ? await _confirmedFields(
                record,
                grant['settings'] as Map,
                localFields: disconnected ? view['fields'] as List : null,
              )
              : const [];
      Map? observation;
      if (opening) {
        final current = await super.readWorkspaceExecution(
          record,
          ownerCapsuleHex: owner,
          enforceHost: false,
          allowRemoteRecoveryBinding: true,
        );
        if (!_vpsAssignmentFields.every((key) => current?[key] == grant[key]) ||
            !mapEquals(
              previousPackage ? c : connection,
              await _remote.connection(owner, record.pluginId!),
            )) {
          throw StateError('VPS assignment changed during observation');
        }
        if (previousPackage && unavailable == null) {
          observation = result!['view'] as Map;
        }
      }
      if (opening &&
          unavailable == 'replaced' &&
          connection?['selected'] == true &&
          grant['start_pending'] != true) {
        final run = await _readSelectedVpsRun(record, owner, connection!);
        if (run['token']?['owner'] == owner && run['stale'] != true) {
          return controllerView(connection, run);
        }
      }
      if (activeCapsuleRootHex() != owner ||
          (await registry.resolveRuntimeBinding(record.pluginId!)).packageId !=
              record.id) {
        throw StateError('Capsule or package changed');
      }
      final health = unavailable ?? result!['runner']['state'];
      ({int receivedAtMs, Map<String, dynamic> view})? retainedStatus;
      // An older reply cannot overwrite or invalidate a newer observation.
      if (statusRead != null &&
          identical(_vpsStatusReads[workspace], statusRead)) {
        switch (health) {
          case 'running':
            statusRead.lastConfirmed = (
              receivedAtMs: DateTime.now().millisecondsSinceEpoch,
              view: {
                for (final key in const [
                  'summary',
                  'columns',
                  'rows',
                  'details',
                  'details_title',
                ])
                  key: view[key],
              },
            );
          case 'unavailable':
            retainedStatus = statusRead.lastConfirmed;
          default:
            _vpsStatusReads.remove(workspace);
        }
      }
      final remoteView = result?['view'];
      final remoteExecution =
          remoteView is Map ? remoteView['execution'] : null;
      final assigned = result?['execution'];
      final revocationUnconfirmed =
          grant['revoked'] == true &&
          unavailable != 'replaced' &&
          (remoteExecution is! Map || remoteExecution['revoked'] != true);
      return {
        ...view,
        if (disconnected) 'summary': '',
        ...?retainedStatus?.view,
        if (previousPackage) ...{
          if (grant['settings'] is Map &&
              (view['actions'] as List).any(
                (a) => a['host'] == 'workspace.start',
              ))
            'fields': [
              for (final field in view['fields'] as List)
                _replacementField(field as Map, grant['settings'] as Map),
            ],
          if (observation != null)
            for (final key in [
              'summary',
              'message',
              'columns',
              'rows',
              'details',
            ])
              if (observation.containsKey(key)) key: observation[key],
          'actions': [
            if (connection?['selected'] == true)
              for (final action in view['actions'] as List)
                if (action['host'] == 'workspace.start') action,
          ],
          'execution': {
            // The previous assignment is evidence only. Its access, secret
            // references and controls cannot authorize the installed package.
            if (observation?['execution'] case final Map execution)
              for (final key in [
                'active',
                'enabled',
                'running',
                'revoked',
                'expires_at_ms',
                'last_checked_at_ms',
                'last_result',
                'last_error',
              ])
                key: execution[key],
          },
        },
        'host_connection': {
          'target': 'vps',
          // The Capsule guards its saved permission. Only the verified runner
          // supplies the handoff and revision for commands on this assignment.
          if (unavailable == null &&
              assigned is Map &&
              assigned['handoff_id'] is String &&
              assigned['revision'] is int)
            'assignment': {
              'handoff_id': assigned['handoff_id'],
              'revision': assigned['revision'],
              'fingerprint': connection?['fingerprint'],
            },
          'host': connection?['host'],
          'port': connection?['port'],
          'saved': connection != null,
          'health': health,
          if (confirmedFields.isNotEmpty) 'confirmed_fields': confirmedFields,
          if (retainedStatus != null)
            'last_observed_at_ms': retainedStatus.receivedAtMs,
          if (previousPackage) 'package_updated': true,
          if (grant['start_pending'] == true &&
              (unavailable != null || result?['runner']?['state'] != 'running'))
            'start_pending': true,
          if (revocationUnconfirmed) 'revocation_unconfirmed': true,
          'observation_error': result?['observation_error'],
        },
      };
    }

    Map<String, dynamic>? currentRun;
    if (action == 'open') {
      if (c != null &&
          c['selected'] == true &&
          c['removal'] == null &&
          record.capabilities.contains('workspace.schedule') &&
          (grant == null || !workspaceExecutionIsActive(grant))) {
        currentRun = await _readSelectedVpsRun(record, owner, c);
        if (currentRun['state'] == 'running' ||
            currentRun['token']?['handoff_id'] is String) {
          return controllerView(c, currentRun);
        }
      } else {
        _vpsStatusReads.remove(workspace);
      }
    }
    final view = await super.runWorkspaceAction(
      record: record,
      action: action,
      settings: settings,
      readOnly: readOnly,
    );
    return {
      ...view,
      if (currentRun != null) 'current_vps_run': currentRun,
      'host_connection': {
        'target': 'local',
        'selected': c?['selected'] == true,
        'host': c?['host'],
        'port': c?['port'],
        'saved': c != null,
        'health':
            c?['package_id'] == null ? 'setup_unconfirmed' : 'not_started',
      },
    };
  }

  Future<Map<String, dynamic>> _runAssignedWorkspace(
    WasmPluginRecord record,
    Map<String, dynamic> grant,
    Map<String, dynamic> connection,
    String action,
    Map<String, dynamic> settings,
  ) async {
    final status = await _requireExecutionControls(connection);
    if (status['runner']?['state'] == 'not_started') return status;
    if (activeCapsuleRootHex() != grant['owner']) {
      throw StateError('Capsule changed');
    }
    if (grant['revoked'] == true) {
      throw StateError('Stop is pending or complete. Refresh the VPS run.');
    }
    final observed = await _readAssignedStatus(grant, connection);
    if (observed['runner']?['state'] != 'running') return observed;
    return _remote.request(connection, 'action', {
      'action': action,
      'settings': settings,
    });
  }

  Future<Map<String, dynamic>> _readAssignedStatus(
    Map<String, dynamic> grant,
    Map<String, dynamic> connection,
  ) {
    final digest = grant['package_digest'];
    final handoff = grant['handoff_id'];
    final packageId =
        connection['package_digest'] == digest
            ? connection['package_id']
            : null;
    if (packageId == null && handoff == null) {
      throw StateError('The VPS assignment is unconfirmed');
    }
    return _remote.request(
      {
        ...connection,
        'package_id': packageId ?? grant['package_id'],
        'package_digest': digest,
      },
      'status',
      {if (handoff != null) 'handoff_id': handoff},
    );
  }

  Future<Map<String, dynamic>> _startWorkspaceOnVps({
    required WasmPluginRecord record,
    required Map<String, dynamic> selected,
    required String? ownerPassword,
    required int? expiresAtMs,
    required Map<String, dynamic>? observedAssignment,
    required Map<String, dynamic> approvedScope,
    required Map<String, Map<String, String>>? credentialBindings,
    required Map<String, dynamic> settings,
  }) async {
    final owner = selected['owner'] as String;
    final key = (owner, record.pluginId!);
    // Keep an unresolved Start from becoming the rollback point for another
    // Start. Stop still takes the grant lease independently of the SSH call.
    if (!_startingVpsWorkspaces.add(key)) {
      throw StateError('A Start is already in progress for this workspace');
    }
    try {
      final grant = await super.readWorkspaceExecution(
        record,
        ownerCapsuleHex: owner,
        enforceHost: false,
        allowRemoteRecoveryBinding: true,
      );
      if (activeCapsuleRootHex() != owner) throw StateError('Capsule changed');
      final replacingPackage = _isPreviousPackageAssignment(record, grant);
      if (ownerPassword != null &&
          (ownerPassword.isEmpty || credentialBindings == null)) {
        throw StateError('Confirm the runner replacement with owner access.');
      }
      if (replacingPackage &&
          (selected['executor_id'] != grant?['executor_id'] ||
              credentialBindings == null)) {
        throw StateError(_updatedPackageStart);
      }
      Map<String, dynamic>? expectedAssignment;
      final onVps = grant != null && grant['executor'] == 'vps';
      if (onVps && grant['executor_id'] != selected['executor_id']) {
        throw StateError('Reconnect or stop the assignment on its current VPS');
      }
      if (observedAssignment != null &&
          observedAssignment['fingerprint'] != selected['fingerprint']) {
        throw StateError('The selected VPS changed. Refresh before Start.');
      }
      // A fresh device approval replaces a verified run using the same
      // compare-and-set as the initiating device. No remote secrets are reused.
      if (ownerPassword == null &&
          observedAssignment != null &&
          (!onVps || observedAssignment['handoff_id'] != grant['handoff_id'])) {
        if (credentialBindings == null ||
            grant?['start_pending'] == true ||
            observedAssignment['handoff_id'] is! String ||
            observedAssignment['revision'] is! int) {
          throw StateError('Refresh and approve the current VPS assignment.');
        }
        expectedAssignment = {
          'handoff_id': observedAssignment['handoff_id'],
          'revision': observedAssignment['revision'],
        };
      } else if (onVps && ownerPassword == null) {
        final status = await _readAssignedStatus(grant, selected);
        final state = status['runner']?['state'];
        if (state == 'running') {
          final execution = status['execution'];
          if (execution is! Map ||
              execution['handoff_id'] != grant['handoff_id'] ||
              execution['revision'] is! int) {
            throw StateError(
              'The current VPS assignment could not be confirmed',
            );
          }
          if (grant['revoked'] == true && execution['revoked'] != true) {
            throw StateError('Confirm Stop on the existing assignment first');
          }
          if (grant['start_pending'] == true) {
            await confirmWorkspaceHandoff(
              record,
              grant,
              () => _remote.rememberBinding(
                selected,
                Map<String, dynamic>.from(status['binding'] as Map),
                digest: grant['package_digest'] as String,
              ),
            );
            return await runWorkspaceAction(record: record, action: 'open');
          }
          expectedAssignment = {
            'handoff_id': execution['handoff_id'],
            'revision': execution['revision'],
          };
          if (observedAssignment != null &&
              (observedAssignment['handoff_id'] != execution['handoff_id'] ||
                  observedAssignment['revision'] != execution['revision'])) {
            throw StateError(
              'The VPS assignment changed. Refresh before Start.',
            );
          }
          // Only the assigned key can apply a signed in-place update. The
          // runner still checks the displayed assignment after the restart.
          if (status['runner']['source_commit'] case final String commit) {
            await connectWorkspaceVps(
              record: record,
              host: selected['host'] as String,
              port: selected['port'] as int,
              password: '',
              trustPeer: (_) async => false,
              reinstall: true,
              runningCommit: commit,
            );
          }
        } else if (state != 'not_started' || observedAssignment != null) {
          throw StateError('Open the current VPS run before replacing it');
        }
      }

      Future<void> confirmDestination() async {
        if (!mapEquals(
          selected,
          await _remote.connection(owner, record.pluginId!),
        )) {
          throw StateError('VPS selection changed during Start');
        }
      }

      final request = await super.setWorkspaceExecution(
        record: record,
        enabled: true,
        expiresAtMs: expiresAtMs,
        expectedRevision: grant?['revision'] as int?,
        approvedScope: approvedScope,
        credentialBindings:
            credentialBindings ??
            (grant?['credentials'] as Map?)?.map(
              (k, v) =>
                  MapEntry(k as String, Map<String, String>.from(v as Map)),
            ),
        settings: settings,
        releaseToExecutorId: selected['executor_id'] as String,
        expectedHandoffId: grant?['handoff_id'] as String?,
        authorizeRelease: confirmDestination,
      );
      final candidate = Map<String, dynamic>.from(request['execution'] as Map);
      var unapplied = false;
      try {
        final acknowledged = await _remote.ensurePackage(
          selected,
          record,
          credentialBindings: credentialBindings,
          checkpoint: request,
          ownerPassword: ownerPassword,
          expectedAssignment: expectedAssignment,
          authorize: () async {
            await confirmDestination();
            final current = await super.readWorkspaceExecution(
              record,
              ownerCapsuleHex: owner,
              enforceHost: false,
            );
            final installed = await registry.resolveRuntimeBinding(
              record.pluginId!,
            );
            if (activeCapsuleRootHex() != owner ||
                current?['revision'] != candidate['revision'] ||
                current?['handoff_id'] != candidate['handoff_id'] ||
                current?['start_pending'] != true ||
                current?['revoked'] == true ||
                installed.packageId != record.id ||
                installed.packageDigestHex != request['package_digest']) {
              throw StateError(
                'Start authority changed before server replacement',
              );
            }
          },
          onUnapplied: () async {
            unapplied = true;
            await restoreUnappliedWorkspaceStart(
              record,
              candidate: candidate,
              previous: grant,
            );
          },
        );
        final connection = await confirmWorkspaceHandoff(
          record,
          candidate,
          () => _remote.rememberBinding(
            selected,
            acknowledged,
            digest: request['package_digest'] as String,
          ),
        );
        await _requireExecutionControls(connection, requireReplacement: true);
        return await runWorkspaceAction(record: record, action: 'open');
      } catch (error) {
        if (unapplied) rethrow;
        // A missing reply cannot revoke the candidate or authorize a retry.
        throw VpsStartUnconfirmed(error);
      }
    } finally {
      _startingVpsWorkspaces.remove(key);
    }
  }

  @override
  Future<Map<String, dynamic>> setWorkspaceExecution({
    required WasmPluginRecord record,
    required bool enabled,
    required int? expiresAtMs,
    int? expectedRevision,
    bool revoke = false,
    Map<String, dynamic>? approvedScope,
    Map<String, Map<String, String>>? credentialBindings,
    Map<String, dynamic> settings = const {},
    String? ownerPassword,
    Map<String, dynamic>? observedAssignment,
    String? releaseToExecutorId,
    String? expectedHandoffId,
    Future<void> Function()? authorizeRelease,
  }) async {
    if (enabled && revoke) throw StateError('Start cannot revoke authority');
    final owner = activeCapsuleRootHex();
    if (owner == null) throw StateError('Open a Capsule first');
    var c = await _remote.connection(owner, record.pluginId!);
    if (activeCapsuleRootHex() != owner) throw StateError('Capsule changed');
    if (enabled &&
        approvedScope?['start_action'] is String &&
        c?['selected'] == true) {
      return _startWorkspaceOnVps(
        record: record,
        selected: c!,
        ownerPassword: ownerPassword,
        expiresAtMs: expiresAtMs,
        observedAssignment: observedAssignment,
        approvedScope: approvedScope!,
        credentialBindings: credentialBindings,
        settings: settings,
      );
    }
    final grant = await super.readWorkspaceExecution(
      record,
      ownerCapsuleHex: owner,
      enforceHost: false,
      allowRemoteRecoveryBinding: true,
    );
    if (activeCapsuleRootHex() != owner) throw StateError('Capsule changed');
    if (enabled && _isPreviousPackageAssignment(record, grant)) {
      throw StateError(_updatedPackageStart);
    }
    if (grant?['executor'] == 'vps') {
      if (observedAssignment != null &&
          (observedAssignment['handoff_id'] != grant?['handoff_id'] ||
              observedAssignment['fingerprint'] != c?['fingerprint'])) {
        throw StateError(
          'The VPS assignment changed. Refresh before continuing.',
        );
      }
      if (credentialBindings != null) {
        throw StateError(
          'Start a new assignment to use different connections on the VPS, or return execution to this Capsule first',
        );
      }
      final stoppedRevision =
          enabled
              ? null
              : await setReleasedWorkspaceEntries(
                record,
                executorId: grant!['executor_id'] as String,
                enabled: false,
                revoke: revoke,
                expectedRevision: grant['revision'] as int,
              );
      var detached = false;
      try {
        if (c == null || c['executor_id'] != grant!['executor_id']) {
          throw StateError(
            'Reconnect the assigned VPS; remote stop is unconfirmed',
          );
        }
        final handoff =
            !enabled && revoke ? grant['handoff_id'] as String? : null;
        if (handoff != null &&
            (c['package_id'] == null ||
                c['package_digest'] != grant['package_digest'])) {
          c = {
            ...c,
            'package_id': grant['package_id'],
            'package_digest': grant['package_digest'],
          };
        }
        String? scopedHandoff;
        if (enabled ||
            revoke ||
            grant['revoked'] == true ||
            grant['expires_at_ms'] == null) {
          final status = await _requireExecutionControls(c);
          final controls = status['runner']['execution_controls'] as int;
          if (controls >= workspaceHandoffRevocationControls) {
            scopedHandoff = handoff;
          }
        }
        if (activeCapsuleRootHex() != owner ||
            (await registry.resolveRuntimeBinding(
                  record.pluginId!,
                )).packageId !=
                record.id) {
          throw StateError('Capsule or package changed during authorization');
        }
        final response = await _remote.request(c, 'execution', {
          'enabled': enabled,
          'settings': settings,
          'scope': approvedScope,
          if (enabled || revoke) ...{
            'expires_at_ms': expiresAtMs,
            'expected_revision':
                observedAssignment?['revision'] ?? expectedRevision,
            'revoke': revoke,
          },
          if (scopedHandoff != null) 'handoff_id': scopedHandoff,
        });
        if (scopedHandoff != null &&
            response['runner']?['state'] == 'not_started') {
          // A Start whose reply never arrived can still be in transit. An
          // empty executor is not a receipt for ending that request.
          if (grant['start_pending'] == true) {
            throw StateError('The submitted Start has not been resolved');
          }
          final controls = response['runner']?['execution_controls'];
          if (response['handoff_id'] != scopedHandoff ||
              controls is! int ||
              controls < workspaceHandoffRevocationControls) {
            throw StateError(
              'The VPS did not acknowledge this revoked handoff',
            );
          }
          await setReleasedWorkspaceEntries(
            record,
            executorId: grant['executor_id'] as String,
            enabled: false,
            revoke: true,
            expectedRevision: stoppedRevision,
            absentHandoffId: scopedHandoff,
          );
          detached = true;
        }
      } catch (_) {
        if (!enabled && revoke) {
          throw StateError(
            'Permissions revoked on this device. Remote stop is unconfirmed; '
            'restore VPS access or update its runtime before retrying. '
            'Already accepted external actions are not undone.',
          );
        }
        rethrow;
      }
      if (enabled) {
        await setReleasedWorkspaceEntries(
          record,
          executorId: c['executor_id'] as String,
          enabled: true,
          expectedRevision: grant['revision'] as int,
        );
      }
      return runWorkspaceAction(
        record: record,
        action: 'open',
        readOnly: detached,
      );
    }
    return super.setWorkspaceExecution(
      record: record,
      enabled: enabled,
      expiresAtMs: expiresAtMs,
      expectedRevision: expectedRevision,
      revoke: revoke,
      approvedScope: approvedScope,
      credentialBindings: credentialBindings,
      settings: settings,
      releaseToExecutorId: releaseToExecutorId,
      expectedHandoffId: expectedHandoffId,
      authorizeRelease: authorizeRelease,
    );
  }

  Future<Map<String, dynamic>> _requireExecutionControls(
    Map<String, dynamic> connection, {
    bool requireReplacement = false,
  }) async {
    final status = await _remote.request(connection, 'status');
    final controls = status['runner']?['execution_controls'];
    if (controls is! int || controls < (requireReplacement ? 4 : 3)) {
      throw StateError(
        'Update the VPS runtime before changing permission terms',
      );
    }
    return status;
  }
}

class _VpsStatusRead {
  final Map<String, dynamic> binding;
  ({int receivedAtMs, Map<String, dynamic> view})? lastConfirmed;

  _VpsStatusRead(this.binding, this.lastConfirmed);
}

class PluginRuntimeModuleService {
  final AppRuntimeService runtime;
  final CapsuleFileStore fileStore;

  const PluginRuntimeModuleService({
    required this.runtime,
    this.fileStore = const CapsuleFileStore(),
  });

  PluginRuntimeModule build() {
    final activeCapsuleRootHex = runtime.activeCapsuleRootHex;
    final secretVault = CapsuleScopedSecretVault();
    final aiRuntime = CapsuleAiRuntimeService(
      credentialStore: AiDoctorCredentialStore.shared,
      readActiveCapsuleRootHex: activeCapsuleRootHex,
    );
    final uiLog = const UiEventLogService();
    final pluginHostApi = runtime.buildPluginHostApiService();
    return PluginRuntimeModule(
      infer: (request, authorize) async {
        final maxOutput = request['max_output_bytes'] ?? 16 * 1024;
        if (maxOutput is! int || maxOutput < 1 || maxOutput > 16 * 1024) {
          throw const FormatException('Invalid inference output bound');
        }
        final result = await aiRuntime.inferAuthorized(
          CapsuleInferenceRequestV1.create(
            capsuleRootHex: activeCapsuleRootHex()!,
            capabilityId: 'plugin:${request['plugin_id']}',
            disclosureSchemaVersion: 1,
            disclosedSectionIds: const ['package_input'],
            proposalSchemaId: 'plugin.inference.text',
            proposalSchemaVersion: 1,
            cancellationScope: 'workspace:${request['plugin_id']}',
            instructions: request['instructions'] as String,
            input: request['input'] as Object,
            maxInputBytes: 24 * 1024,
            maxOutputBytes: maxOutput,
          ),
          authorize: authorize,
        );
        return {
          'outcome': 'response',
          'text': result.proposalText,
          'provider_id': result.providerId,
          'provider_label': result.providerLabel,
          'model': result.model,
        };
      },
      registry: const WasmPluginRegistryService(),
      sourceCatalog: const WasmPluginSourceCatalogService(),
      pluginHostApi: pluginHostApi,
      uiLog: uiLog,
      secretVault: secretVault,
      fileStore: fileStore,
      readActiveCapsuleRootHex: activeCapsuleRootHex,
    );
  }
}
