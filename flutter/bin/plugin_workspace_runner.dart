import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';

import 'package:hivra_app/ffi/hivra_bindings.dart';
import 'package:hivra_app/models/plugin_contract_ids.dart';
import 'package:hivra_app/models/wasm_plugin_models.dart';
import 'package:hivra_app/models/plugin_host_api_models.dart';
import 'package:hivra_app/services/capsule_file_store.dart';
import 'package:hivra_app/services/atomic_file_write_service.dart';
import 'package:hivra_app/services/plugin_host_api_service.dart';
import 'package:hivra_app/services/plugin_workspace_runtime.dart';
import 'package:hivra_app/services/user_visible_data_directory_service.dart';
import 'package:hivra_app/services/wasm_plugin_registry_service.dart';
import 'package:hivra_app/services/wasm_plugin_runtime_service.dart';

// This is host composition, not a second strategy or trading lifecycle.
// SSH transports requests to the private socket; no public listener is opened.
Future<void> main(List<String> args) async {
  if (args.length != 2 ||
      !['serve', 'request', 'task', 'setup', 'check-setup'].contains(args[0])) {
    stderr.writeln(
      'Usage: hivra-workspace-runner <serve|request|task|setup|check-setup> <data-root>',
    );
    exitCode = 64;
    return;
  }
  var phase = 'configuration';
  try {
    final root = Directory(args[1]);
    if (!root.isAbsolute) throw const FormatException('Absolute root required');
    if (args[0] == 'task') {
      final result = await WorkspaceRunner.controlTask(
        root,
        await _readMessage(stdin),
        owner: Platform.environment['HIVRA_WORKSPACE_CONTROLLER_OWNER'],
        plugin: Platform.environment['HIVRA_WORKSPACE_CONTROLLER_PLUGIN'],
      );
      stdout.writeln(jsonEncode(result));
      if (result['ok'] == false) exitCode = 1;
      return;
    }
    if (args[0] == 'request') {
      final input = await _readMessage(stdin);
      _verifyTransportIdentity(input);
      final result = await WorkspaceRunner.request(root, input);
      stdout.writeln(jsonEncode(result));
      if (result['ok'] != true) exitCode = 1;
      return;
    }
    if (args[0] == 'setup' || args[0] == 'check-setup') {
      phase = 'setup_input';
      final input = await _readMessage(stdin);
      _verifyTransportIdentity(input);
      phase = 'setup_installation';
      final result = await WorkspaceRunner.setup(
        root,
        input,
        checkOnly: args[0] == 'check-setup',
      );
      stdout.writeln(jsonEncode(result));
      return;
    }
    final runner = WorkspaceRunner.installed(root);
    final shutdown = Completer<void>();
    final signals = [
      ProcessSignal.sigterm.watch().listen((_) {
        if (!shutdown.isCompleted) shutdown.complete();
      }),
      ProcessSignal.sigint.watch().listen((_) {
        if (!shutdown.isCompleted) shutdown.complete();
      }),
    ];
    try {
      try {
        await runner.start();
      } catch (_) {
        phase = runner.startupPhase;
        rethrow;
      }
      if (!shutdown.isCompleted) {
        phase = 'service_readiness';
        _notifyServiceReady();
        stdout.writeln('Workspace runner ready');
      }
      await shutdown.future;
    } finally {
      await runner.close();
      for (final signal in signals) {
        await signal.cancel();
      }
    }
  } catch (_) {
    // Provider messages, command payloads and credentials must not reach logs.
    stderr.writeln(
      'Workspace runner unavailable ($phase); no automatic replay',
    );
    exitCode = 1;
  }
}

void _notifyServiceReady() {
  if (!Platform.isLinux || Platform.environment['NOTIFY_SOCKET'] == null) {
    return;
  }
  final notify = DynamicLibrary.open('libsystemd.so.0').lookupFunction<
    Int32 Function(Int32, Pointer<Utf8>),
    int Function(int, Pointer<Utf8>)
  >('sd_notify');
  final sent = using(
    (arena) => notify(1, 'READY=1'.toNativeUtf8(allocator: arena)),
  );
  if (sent <= 0) throw StateError('Unable to declare workspace readiness');
}

typedef _GrantStamp = (Object?, Object?, Object?);

class WorkspaceRunner {
  static const _socketName = 'runner.sock';
  static const _executionControls = workspaceHandoffRevocationControls;
  static final Set<String> _ownedRoots = {};
  static String get processGeneration =>
      PluginWorkspaceRuntime.processGeneration;

  final Directory root;
  PluginWorkspaceRuntime? _runtime;
  PluginWorkspaceRuntime get runtime => _runtime!;
  late final WasmPluginRegistryService registry;
  late final Map<String, dynamic> binding;
  final int _startedAt = DateTime.now().millisecondsSinceEpoch;
  RandomAccessFile? _lease;
  ServerSocket? _server;
  final Set<Socket> _clients = {};
  final Set<Future<void>> _requests = {};
  (_GrantStamp, Future<Map<String, dynamic>>)? _statusObservation;
  Future<void>? _closeFuture;
  bool _closing = false;
  String? _ownedRoot;
  String? _sourceCommit;
  String startupPhase = 'private_directory';

  WorkspaceRunner({
    required this.root,
    required PluginWorkspaceRuntime runtime,
    required this.registry,
    required this.binding,
  }) : _runtime = runtime;

  WorkspaceRunner.installed(this.root);

  static PluginWorkspaceRuntime runtimeFor(
    Directory root,
    Map<String, dynamic> config,
    WasmPluginRegistryService registry, {
    bool scheduleTimers = true,
    String? runnerGeneration,
  }) {
    final dirs = UserVisibleDataDirectoryService(
      runtimeRootOverride: root.path,
    );
    final wasm = WasmPluginRuntimeService(
      invokeJson: HivraBindings.invokeInstalledWasmJson,
    );
    return PluginWorkspaceRuntime(
      registry: registry,
      pluginHostApi: PluginHostApiService(
        handlers: [],
        resolveRuntimeBinding: registry.resolveRuntimeBinding,
        resolveRuntimeInvoke:
            (request, binding) =>
                wasm.invoke(request: request, binding: binding),
      ),
      fileStore: CapsuleFileStore(dirs: dirs),
      readActiveCapsuleRootHex: () => config['owner'] as String,
      scheduleTimers: scheduleTimers,
      executionHost: 'vps',
      executionIdentity: config['executor_id'] as String,
      runnerGeneration: runnerGeneration,
      readCredentials: ({required owner, required pluginId}) async {
        final stored = await _readPrivateJson(
          File('${root.path}/credentials.json'),
        );
        if (stored['owner'] != owner ||
            stored['plugin_id'] != pluginId ||
            stored['credentials'] is! Map ||
            stored.length != 3) {
          throw StateError('Credentials do not belong to this workspace');
        }
        return jsonEncode(stored['credentials']);
      },

      // Credential provisioning is a separate host operation. A package
      // action cannot replace the server's host-only credential binding.
    );
  }

  /// Installation enters the existing Registry; transport cannot manufacture
  /// capabilities or write a competing package registry. An optional owner Start
  /// uses the same grant/adoption owner after ending the previous installation.
  static Future<Map<String, dynamic>> setup(
    Directory root,
    Map<String, dynamic> input, {
    bool checkOnly = false,
  }) async {
    if (!root.isAbsolute ||
        input.length !=
            6 +
                (input.containsKey('checkpoint') ? 1 : 0) +
                (input.containsKey('expected_assignment') ? 1 : 0) ||
        !input.keys.toSet().containsAll(const {
          'owner',
          'plugin_id',
          'package_digest',
          'executor_id',
          'package',
          'credentials',
        }) ||
        !['owner', 'package_digest', 'executor_id'].every(
          (key) =>
              input[key] is String &&
              RegExp(r'^[0-9a-f]{64}$').hasMatch(input[key]),
        ) ||
        input['plugin_id'] is! String ||
        !RegExp(r'^[a-z][a-z0-9.-]{0,127}$').hasMatch(input['plugin_id']) ||
        input['package'] is! String ||
        (input['package'] as String).length > 5592408 ||
        (input['credentials'] != null && input['credentials'] is! Map) ||
        (input.containsKey('checkpoint') && input['checkpoint'] is! Map) ||
        (input.containsKey('expected_assignment') &&
            (input['checkpoint'] == null ||
                !_validExpectedAssignment(input['expected_assignment']))) ||
        await FileSystemEntity.type(root.path, followLinks: false) !=
            FileSystemEntityType.directory ||
        (await root.stat()).mode & 0x3f != 0) {
      throw const FormatException('Invalid private installation');
    }
    final package = base64Decode(input['package'] as String);
    if (package.isEmpty ||
        package.length > 4 * 1024 * 1024 ||
        sha256.convert(package).toString() != input['package_digest']) {
      throw const FormatException('Package digest mismatch');
    }
    final credentials = input['credentials'];
    if (credentials != null &&
        (credentials['version'] != 3 ||
            credentials['connections'] is! Map ||
            utf8.encode(jsonEncode(credentials)).length > 8192)) {
      throw const FormatException('Invalid protected credential record');
    }
    final lock = checkOnly ? null : await _acquireRunnerLease(root);
    try {
      final pending = File('${root.path}/$workspacePendingSetupPath');
      final Directory stage;
      if (checkOnly) {
        if (await FileSystemEntity.type(pending.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          throw StateError('The previous Start is awaiting recovery');
        }
        stage = await Directory.systemTemp.createTemp('hivra-setup-');
      } else {
        await _recoverSetup(root);
        stage = await pending.parent.create();
      }
      var publishing = false;
      try {
        final before = await _setupFiles(root, input);
        for (final entry in before.entries) {
          if (entry.value != null) {
            await _writeSetupFile(stage, entry.key, entry.value);
          }
        }
        final binding = await _applySetup(stage, input, package);
        if (!checkOnly) {
          final after = await _setupFiles(
            stage,
            input,
            retain: before.keys.toSet(),
          );
          publishing = true;
          await _publishSetup(root, pending, before, after);
        }
        return binding;
      } finally {
        if (!publishing) await stage.delete(recursive: true);
      }
    } finally {
      if (lock != null) {
        await lock.$2.close();
        _ownedRoots.remove(lock.$1);
      }
    }
  }

  static const _setupWorkspaceLimits = {
    'workspace.v1.json': 1024 * 1024,
    'workspace-execution.v1.json': 8192,
    'external_effects.v1.json': 8 * 1024 * 1024,
  };

  static bool _validExpectedAssignment(Object? value) =>
      value == null ||
      value is Map &&
          value.length == 2 &&
          value['handoff_id'] is String &&
          RegExp(r'^[0-9a-f]{64}$').hasMatch(value['handoff_id'] as String) &&
          value['revision'] is int &&
          (value['revision'] as int) > 0;

  static int _setupFileLimit(String path) {
    if (path == 'runner.json' || path == 'credentials.json') return 8192;
    if (path == 'Plugins/registry.json') return 65536;
    if (RegExp(r'^Plugins/[A-Za-z0-9._-]+\.zip$').hasMatch(path)) {
      return 4 * 1024 * 1024;
    }
    final workspace = RegExp(
      r'^capsules/[a-f0-9]{64}/plugin_state/[a-z][a-z0-9._-]{0,127}/([^/]+)$',
    ).firstMatch(path);
    final limit = _setupWorkspaceLimits[workspace?.group(1)];
    if (limit == null) throw StateError('Unexpected setup file');
    return limit;
  }

  static Future<List<int>?> _readSetupFile(Directory root, String path) async {
    final limit = _setupFileLimit(path);
    var parent = root.path;
    final segments = path.split('/');
    for (final name in segments.take(segments.length - 1)) {
      parent = '$parent/$name';
      final kind = await FileSystemEntity.type(parent, followLinks: false);
      if (kind == FileSystemEntityType.notFound) return null;
      if (kind != FileSystemEntityType.directory) {
        throw StateError('Setup directory is not private state');
      }
    }
    final file = File('${root.path}/$path');
    final kind = await FileSystemEntity.type(file.path, followLinks: false);
    if (kind == FileSystemEntityType.notFound) return null;
    if (kind != FileSystemEntityType.file ||
        ((path == 'runner.json' || path == 'credentials.json') &&
            (await file.stat()).mode & 0x3f != 0) ||
        await file.length() > limit) {
      throw StateError('Invalid setup file');
    }
    final bytes = await file.readAsBytes();
    if (bytes.length > limit) throw StateError('Setup file exceeds bound');
    return bytes;
  }

  // Only files owned by this setup are staged. This is not a copy of the
  // Capsule, a second scheduler, or an archive of earlier assignments.
  static Future<Map<String, List<int>?>> _setupFiles(
    Directory root,
    Map<String, dynamic> input, {
    Set<String> retain = const {},
  }) async {
    final files = <String, List<int>?>{};
    Future<void> read(String path) async {
      files[path] = await _readSetupFile(root, path);
    }

    await read('runner.json');
    await read('credentials.json');
    await read('Plugins/registry.json');
    final priorBytes = files['runner.json'];
    final prior =
        priorBytes == null ? null : jsonDecode(utf8.decode(priorBytes));
    final registryBytes = files['Plugins/registry.json'];
    final records =
        registryBytes == null
            ? const []
            : jsonDecode(utf8.decode(registryBytes));
    if (records is! List || records.length > 1) {
      throw StateError('One workspace per installation');
    }
    for (final record in records) {
      final name = record['storedFileName'];
      if (name is! String ||
          !RegExp(r'^[A-Za-z0-9._-]+\.zip$').hasMatch(name)) {
        throw StateError('Invalid installed workspace package name');
      }
      await read('Plugins/$name');
    }
    final owners = <String>{
      '${input['owner']}/${input['plugin_id']}',
      if (prior != null) '${prior['owner']}/${prior['plugin_id']}',
    };
    for (final owner in owners) {
      if (!RegExp(r'^[a-f0-9]{64}/[a-z][a-z0-9._-]{0,127}$').hasMatch(owner)) {
        throw StateError('Invalid setup owner');
      }
      final parts = owner.split('/');
      final dir = 'capsules/${parts[0]}/plugin_state/${parts[1]}';
      for (final name in _setupWorkspaceLimits.keys) {
        await read('$dir/$name');
      }
    }
    // The superseded package or Capsule may no longer be under the staged
    // binding, but its final control and unresolved evidence still belong here.
    for (final path in retain.difference(files.keys.toSet())) {
      await read(path);
    }
    return files;
  }

  static Future<void> _writeSetupFile(
    Directory root,
    String path,
    List<int>? bytes,
  ) async {
    final file = File('${root.path}/$path');
    if (bytes == null) {
      if (await file.exists()) await file.delete();
    } else if (path == 'runner.json' || path == 'credentials.json') {
      await _writePrivateJson(
        file,
        Map<String, dynamic>.from(jsonDecode(utf8.decode(bytes)) as Map),
      );
    } else {
      await const AtomicFileWriteService().writeBytes(file, bytes);
    }
  }

  static Future<void> _publishSetup(
    Directory root,
    File pending,
    Map<String, List<int>?> before,
    Map<String, List<int>?> after,
  ) async {
    bool changed(String path) {
      final old = before[path];
      final next = after[path];
      return old == null || next == null
          ? old != next
          : sha256.convert(old) != sha256.convert(next);
    }

    final changes = {
      for (final path in after.keys.where(changed)) path: after[path]?.length,
    };
    if (changes.isEmpty) {
      await pending.parent.delete(recursive: true);
      return;
    }
    // The marker commits an already prepared candidate. Until it is durable,
    // no live file can change. Startup can replay the same bytes under the
    // runner lease, without invoking Start again or renewing its permission.
    await _syncSetup(root);
    await _writePrivateJson(pending, changes);
    await _recoverSetup(root);
  }

  static Future<void> _recoverSetup(Directory root) async {
    final pending = File('${root.path}/$workspacePendingSetupPath');
    final stage = pending.parent;
    final stageType = await FileSystemEntity.type(
      stage.path,
      followLinks: false,
    );
    if (stageType == FileSystemEntityType.notFound) return;
    if (stageType != FileSystemEntityType.directory) {
      throw StateError('Invalid setup staging directory');
    }
    if (await FileSystemEntity.type(pending.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      final changes = await _readPrivateJson(pending);
      await _syncSetup(root);
      for (final entry in changes.entries) {
        final bytes = await _readSetupFile(stage, entry.key);
        if (entry.value != bytes?.length) {
          throw StateError('Prepared setup file changed');
        }
        await _writeSetupFile(root, entry.key, bytes);
      }
      await _syncSetup(root);
      await pending.delete();
    }
    // Persist marker removal before removing the staged files the marker
    // references. An interruption here can leave only disposable staging.
    await _syncSetup(root);
    await stage.delete(recursive: true);
  }

  static Future<void> _syncSetup(Directory root) async {
    final result = await Process.run(
      'sync',
      Platform.isLinux ? ['-f', root.path] : [],
    );
    if (result.exitCode != 0) {
      throw StateError('Cannot persist workspace setup');
    }
  }

  static Future<Map<String, dynamic>> _applySetup(
    Directory root,
    Map<String, dynamic> input,
    List<int> package,
  ) async {
    final credentials = input['credentials'];
    final (ownedRoot, lease) = await _acquireRunnerLease(root);
    File? incoming;
    try {
      final registry = WasmPluginRegistryService(
        dataDirs: UserVisibleDataDirectoryService(
          runtimeRootOverride: root.path,
        ),
      );
      final checkpoint =
          input['checkpoint'] == null
              ? null
              : Map<String, dynamic>.from(input['checkpoint'] as Map);
      final expected = input['expected_assignment'] as Map?;
      final direct = input.containsKey('expected_assignment');
      if (direct &&
          (checkpoint?['workspace'] != null ||
              checkpoint?['effects'] != null ||
              checkpoint?['execution'] is! Map ||
              checkpoint!['execution']['enabled'] != true ||
              checkpoint['execution']['start_pending'] != null)) {
        throw const FormatException('Start must carry only the owner request');
      }
      final configFile = File('${root.path}/runner.json');
      Map<String, dynamic>? previous;
      var previousRevision = 0;
      bool replacing = false;
      if (await FileSystemEntity.type(configFile.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        previous = await _readPrivateJson(configFile);
        if (previous.length != 5 || previous['package_id'] is! String) {
          throw StateError('Invalid previous installation');
        }
        final priorRecords = await registry.loadPlugins();
        final priorRecord = priorRecords.singleWhere(
          (r) => r.id == previous!['package_id'],
        );
        final priorRuntime = runtimeFor(
          root,
          previous,
          registry,
          scheduleTimers: false,
        );
        final priorGrant = await priorRuntime.readWorkspaceExecution(
          priorRecord,
          enforceHost: false,
          allowRemoteRecoveryBinding: true,
        );
        previousRevision = priorGrant?['revision'] as int? ?? 0;
        replacing =
            previous['owner'] != input['owner'] ||
            previous['plugin_id'] != input['plugin_id'] ||
            previous['executor_id'] != input['executor_id'] ||
            previous['package_digest'] != input['package_digest'];
        if (checkpoint == null) {
          // An identical empty request only acknowledges the existing binding.
          // It cannot replace a binding, change secrets or end an assignment.
          if (!replacing && credentials == null) {
            return previous;
          }
          throw StateError(
            'An existing assignment can be replaced only by Start',
          );
        }
        if (priorGrant?['handoff_id'] ==
            checkpoint['execution']?['handoff_id']) {
          // Lost setup acknowledgement: validate the original frozen request,
          // never restore stale source state or execute Start twice.
          await priorRuntime.adoptWorkspaceFromLocal(
            record: priorRecord,
            checkpoint: checkpoint,
          );
          return previous;
        }
        // Check both when preparing and when committing, under the same
        // installation lease. A stale controller cannot displace a newer run.
        if (expected != null
            ? (priorGrant?['handoff_id'] != expected['handoff_id'] ||
                priorGrant?['revision'] != expected['revision'] ||
                previous['owner'] != input['owner'])
            : (priorGrant != null && workspaceExecutionIsActive(priorGrant))) {
          throw StateError('The current VPS assignment was not confirmed');
        }
        if (priorGrant != null) {
          // The system service is already stopped and drained by the installer.
          // End authority through its existing owner, preserving opaque evidence.
          await priorRuntime.returnWorkspaceToLocal(priorRecord);
        }
        if (replacing) {
          for (final r in priorRecords.where(
            (r) => r.pluginId != input['plugin_id'],
          )) {
            await registry.removePlugin(r.id);
          }
        }
      } else if (expected != null) {
        throw StateError('The confirmed VPS assignment no longer exists');
      }
      final records = await registry.loadPlugins();
      if (records.any((r) => r.pluginId != input['plugin_id'])) {
        throw StateError('One workspace per installation');
      }
      WasmPluginRecord? record;
      if (records.length == 1 &&
          (!replacing ||
              (await registry.resolveRuntimeBinding(
                    input['plugin_id'] as String,
                  )).packageDigestHex ==
                  input['package_digest'])) {
        final binding = await registry.resolveRuntimeBinding(
          input['plugin_id'] as String,
        );
        if (binding.packageDigestHex != input['package_digest']) {
          throw StateError('Installed package differs; no silent replacement');
        }
        record = records.single;
      } else {
        incoming = File('${root.path}/incoming-package.zip');
        await const AtomicFileWriteService().writeBytes(incoming, package);
        record = await registry.installPluginFromFile(
          incoming,
          validateRecord: (candidate) {
            if (candidate.pluginId != input['plugin_id'] ||
                candidate.contractKind != pluginWorkspaceContractKind ||
                !candidate.capabilities.contains('workspace.schedule')) {
              throw StateError('Package is not an executable workspace');
            }
          },
        );
      }
      final binding = {
        'owner': input['owner'],
        'plugin_id': input['plugin_id'],
        'package_id': record.id,
        'package_digest': input['package_digest'],
        'executor_id': input['executor_id'],
      };
      if (record.contractKind != pluginWorkspaceContractKind ||
          !record.capabilities.contains('workspace.schedule') ||
          (previous != null &&
              !replacing &&
              previous['package_id'] != record.id)) {
        throw StateError('Installed workspace binding changed');
      }
      if (credentials != null) {
        if (previous != null) {
          final files = CapsuleFileStore(
            dirs: UserVisibleDataDirectoryService(
              runtimeRootOverride: root.path,
            ),
          );
          final raw = await files.readPluginState(
            await files.capsuleDirForHex(input['owner'] as String),
            input['plugin_id'] as String,
            'workspace-execution.v1.json',
          );
          final control = raw == null ? null : jsonDecode(raw);
          if (control is Map &&
              control['executor'] == 'vps' &&
              workspaceExecutionIsActive(control)) {
            final saved = await _readPrivateJson(
              File('${root.path}/credentials.json'),
            );
            if (saved['credentials'] is! Map ||
                jsonEncode(saved['credentials']) != jsonEncode(credentials)) {
              throw StateError(
                'Return authority before changing exchange credentials',
              );
            }
          }
        }
        await _writePrivateJson(File('${root.path}/credentials.json'), {
          'owner': input['owner'],
          'plugin_id': input['plugin_id'],
          'credentials': credentials,
        });
      }
      if (replacing &&
          previous!['owner'] == input['owner'] &&
          previous['plugin_id'] == input['plugin_id']) {
        final files = CapsuleFileStore(
          dirs: UserVisibleDataDirectoryService(runtimeRootOverride: root.path),
        );
        final capsule = await files.capsuleDirForHex(input['owner'] as String);
        final raw = await files.readPluginState(
          capsule,
          input['plugin_id'] as String,
          'workspace-execution.v1.json',
        );
        if (raw != null) {
          final stopped = Map<String, dynamic>.from(jsonDecode(raw) as Map);
          await files.writePluginState(
            capsule,
            input['plugin_id'] as String,
            'workspace-execution.v1.json',
            jsonEncode({
              ...stopped,
              'package_id': record.id,
              'package_digest': input['package_digest'],
            }),
          );
        }
      }
      await _writePrivateJson(configFile, binding);
      if (checkpoint != null) {
        final runtime = runtimeFor(
          root,
          binding,
          registry,
          scheduleTimers: false,
        );
        await runtime.adoptWorkspaceFromLocal(
          record: record,
          checkpoint:
              direct
                  ? {
                    ...checkpoint,
                    'execution': {
                      ...checkpoint['execution'] as Map,
                      'revision': previousRevision + 1,
                    },
                  }
                  : checkpoint,
        );
      }
      return binding;
    } finally {
      try {
        if (incoming != null && await incoming.exists()) {
          await incoming.delete();
        }
      } finally {
        await lease.close();
        _ownedRoots.remove(ownedRoot);
      }
    }
  }

  Future<WasmPluginRecord> _record() async {
    if (runtime.activeCapsuleRootHex() != binding['owner']) {
      throw StateError('Runner Capsule changed');
    }
    if (runtime.executionHost != 'vps' ||
        runtime.executionIdentity != binding['executor_id']) {
      throw StateError('Runner host identity changed');
    }
    final records = await registry.loadPlugins();
    final matching = records.where(
      (record) =>
          record.id == binding['package_id'] &&
          record.pluginId == binding['plugin_id'] &&
          record.contractKind == pluginWorkspaceContractKind,
    );
    if (matching.length != 1) throw StateError('Runner package replaced');
    final resolved = await registry.resolveRuntimeBinding(
      binding['plugin_id'] as String,
    );
    if (resolved.packageDigestHex != binding['package_digest']) {
      throw StateError('Runner package bytes changed');
    }
    return matching.single;
  }

  static Future<(String, RandomAccessFile)> _acquireRunnerLease(
    Directory root,
  ) async {
    final ownedRoot = await root.resolveSymbolicLinks();
    if (!_ownedRoots.add(ownedRoot)) {
      throw StateError('Runner already owns this data directory');
    }
    RandomAccessFile? lease;
    try {
      final lockPath = '$ownedRoot/runner.lock';
      if (![
        FileSystemEntityType.file,
        FileSystemEntityType.notFound,
      ].contains(await FileSystemEntity.type(lockPath, followLinks: false))) {
        throw StateError('Regular runner lease required');
      }
      lease = await File(lockPath).open(mode: FileMode.append);
      await lease.lock(FileLock.exclusive);
      return (ownedRoot, lease);
    } catch (_) {
      await lease?.close();
      _ownedRoots.remove(ownedRoot);
      rethrow;
    }
  }

  Future<void> _openInstalledWorkspace() async {
    startupPhase = 'setup_recovery';
    await _recoverSetup(root);
    startupPhase = 'configuration';
    final config = await _readPrivateJson(File('${root.path}/runner.json'));
    final pluginId = config['plugin_id'];
    if (config.length != 5 ||
        pluginId is! String ||
        !RegExp(r'^[a-z][a-z0-9._-]{0,127}$').hasMatch(pluginId) ||
        config['package_id'] is! String ||
        !['owner', 'package_digest', 'executor_id'].every(
          (field) =>
              config[field] is String &&
              RegExp(r'^[0-9a-f]{64}$').hasMatch(config[field] as String),
        )) {
      throw const FormatException('Invalid runner binding');
    }
    binding = config;
    registry = WasmPluginRegistryService(
      dataDirs: UserVisibleDataDirectoryService(runtimeRootOverride: root.path),
    );
    startupPhase = 'native_runtime';
    _runtime = runtimeFor(
      root,
      binding,
      registry,
      runnerGeneration: processGeneration,
    );
    final metadata = File(
      '${File(Platform.resolvedExecutable).parent.parent.path}/BUILD-METADATA.txt',
    );
    try {
      if (await FileSystemEntity.type(metadata.path, followLinks: false) ==
              FileSystemEntityType.file &&
          await metadata.length() <= 8192) {
        _sourceCommit = RegExp(
              r'^source_commit=([0-9a-f]{40})$',
              multiLine: true,
            )
            .firstMatch(
              utf8.decode(await metadata.readAsBytes(), allowMalformed: true),
            )
            ?.group(1);
      }
    } on FileSystemException {
      // Build provenance is optional for deployments of the standalone binary.
    }
  }

  Future<void> start() async {
    if (_lease != null || _closing) throw StateError('Runner already started');
    if (await FileSystemEntity.type(root.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw StateError('Private runner directory required');
    }
    final stat = await root.stat();
    if (stat.mode & 0x3f != 0) {
      throw StateError('Runner directory must be private (0700)');
    }
    // Acquire before removing a stale socket. A second process must neither
    // execute cycles nor disconnect the existing owner.
    final (ownedRoot, lease) = await _acquireRunnerLease(root);
    _ownedRoot = ownedRoot;
    _lease = lease;
    try {
      if (_runtime == null) await _openInstalledWorkspace();
      startupPhase = 'package_binding';
      final record = await _record();
      // Restart never manufactures a new grant, plan or order identity, and
      // does not require the exchange to be reachable at process startup.
      startupPhase = 'workspace_restore';
      await runtime.resumeWorkspaceScheduling(record);
      startupPhase = 'control_socket';
      final socketPath = '${root.path}/$_socketName';
      final stale = File(socketPath);
      if (await FileSystemEntity.type(socketPath, followLinks: false) !=
          FileSystemEntityType.notFound) {
        await stale.delete();
      }
      _server = await ServerSocket.bind(
        InternetAddress(socketPath, type: InternetAddressType.unix),
        0,
      );
      _server!.listen((socket) {
        if (_closing || _clients.length >= 16) {
          socket.destroy();
          return;
        }
        _clients.add(socket);
        final request = _handle(socket);
        _requests.add(request);
        unawaited(request.whenComplete(() => _requests.remove(request)));
      });
    } catch (_) {
      await close();
      rethrow;
    }
  }

  Future<void> _handle(Socket socket) async {
    try {
      final request = await _readMessage(socket);
      final result = await dispatch(request);
      socket.writeln(jsonEncode({'ok': true, 'result': result}));
      await socket.flush();
    } catch (_) {
      try {
        socket.writeln(
          jsonEncode({
            'ok': false,
            'error': 'Workspace command failed; refresh before retrying',
          }),
        );
        await socket.flush();
      } catch (_) {}
    } finally {
      _clients.remove(socket);
      socket.destroy();
    }
  }

  static _GrantStamp _grantStamp(Map<String, dynamic>? execution) => (
    execution?['handoff_id'],
    execution?['revision'],
    execution?['active'],
  );

  Future<Map<String, dynamic>> _renderStatus(
    WasmPluginRecord record,
    _GrantStamp grant,
  ) async {
    if (_statusObservation case (final pendingGrant, final pendingView)) {
      if (pendingGrant != grant) {
        throw StateError('Workspace authorization changed during observation');
      }
      return pendingView;
    }
    // Concurrent viewers share one read of the package, outside the action
    // lease. The result is discarded as soon as the render completes.
    final view = runtime.runWorkspaceAction(
      record: record,
      action: 'open',
      readOnly: true,
    );
    _statusObservation = (grant, view);
    try {
      return await view;
    } finally {
      _statusObservation = null;
    }
  }

  Future<Map<String, dynamic>> dispatch(Map<String, dynamic> request) async {
    if (_closing) throw StateError('Workspace runner is closing');
    final command = request['command'];
    final byHandoff = command == 'status' && request.containsKey('handoff_id');
    final scopedRevoke =
        command == 'execution' && request.containsKey('handoff_id');
    final sameWorkspace =
        request['owner'] == binding['owner'] &&
        request['plugin_id'] == binding['plugin_id'] &&
        request['package_digest'] == binding['package_digest'] &&
        request['executor_id'] == binding['executor_id'];
    var current =
        sameWorkspace && request['package_id'] == binding['package_id'];
    WasmPluginRecord? matchedRecord;
    if ((command == 'status' || command == 'adopt') &&
        await _hasNoCapsuleData()) {
      _validateObservation(request);
      return _unobservedAssignment(request, 'not_started');
    }
    if (byHandoff ||
        (!current && (command == 'status' || command == 'adopt'))) {
      _validateObservation(request);
      current = false;
      if (byHandoff && sameWorkspace) {
        matchedRecord = await _record();
        final grant = await runtime.readWorkspaceExecution(matchedRecord);
        current = grant?['handoff_id'] == request['handoff_id'];
      }
      if (!current) return _unobservedAssignment(request, 'replaced');
    }
    if (!current && command != 'return' && !scopedRevoke) {
      throw StateError('Workspace request binding mismatch');
    }
    final recovery = !current && command == 'return';
    final record = matchedRecord ?? await _record();
    Map<String, dynamic>? view;
    Map<String, dynamic>? execution;
    String? observationError;
    switch (command) {
      case 'adopt':
        if (request.length != 7 || request['checkpoint'] is! Map) {
          throw const FormatException();
        }
        await runtime.adoptWorkspaceFromLocal(
          record: record,
          checkpoint: Map<String, dynamic>.from(request['checkpoint'] as Map),
          acknowledgementOnly: true,
        );
      case 'status':
        if (!byHandoff && request.length != 6) throw const FormatException();
        execution = await runtime.readWorkspaceExecutionStatus(record);
        if (byHandoff && execution?['handoff_id'] != request['handoff_id']) {
          return _unobservedAssignment(request, 'replaced');
        }
        final grant = _grantStamp(execution);
        try {
          // A fresh installation is not a second workspace. Until adoption,
          // health checks must not initialize package state and obstruct import.
          if (execution != null) {
            view = await _renderStatus(record, grant);
          }
        } catch (_) {
          observationError =
              'Exchange/workspace observation unavailable; '
              'runner is running, retained lifecycle is not verified';
        }
        // A permission change may have completed while the view was rendered.
        execution = await runtime.readWorkspaceExecutionStatus(record);
        if (byHandoff && execution?['handoff_id'] != request['handoff_id']) {
          return _unobservedAssignment(request, 'replaced');
        }
        if (grant != _grantStamp(execution)) {
          view = null;
          observationError =
              'Workspace authorization changed during observation';
        }
      case 'action':
        if (request.length != 8 ||
            request['action'] is! String ||
            request['settings'] is! Map) {
          throw const FormatException();
        }
        view = await runtime.runWorkspaceAction(
          record: record,
          action: request['action'] as String,
          settings: Map<String, dynamic>.from(request['settings'] as Map),
        );
      case 'return':
        if (request.length != (request.containsKey('handoff_id') ? 7 : 6) ||
            (request.containsKey('handoff_id') &&
                (request['handoff_id'] is! String ||
                    !RegExp(
                      r'^[0-9a-f]{64}$',
                    ).hasMatch(request['handoff_id'])))) {
          throw const FormatException();
        }
        // SSH binds the device key to executor_id. A replaced device may
        // retrieve only its matching sealed handoff, not control the new grant.
        if (recovery &&
            (!['owner', 'executor_id', 'package_digest', 'handoff_id'].every(
                  (key) =>
                      request[key] is String &&
                      RegExp(r'^[0-9a-f]{64}$').hasMatch(request[key]),
                ) ||
                request['package_id'] is! String ||
                request['plugin_id'] != record.pluginId)) {
          throw const FormatException('Invalid handoff return');
        }
        final returnedBinding =
            recovery
                ? (Map<String, dynamic>.from(request)
                  ..remove('command')
                  ..remove('handoff_id'))
                : binding;
        final returning =
            recovery
                ? runtimeFor(
                  root,
                  returnedBinding,
                  registry,
                  scheduleTimers: false,
                )
                : runtime;
        final checkpoint = await returning.returnWorkspaceToLocal(
          record,
          handoffId: request['handoff_id'] as String?,
          requireSealed: recovery,
        );
        return {
          'binding': returnedBinding,
          'runner': {
            'state': 'detached',
            'started_at_ms': _startedAt,
            'execution_controls': _executionControls,
          },
          'checkpoint': checkpoint,
        };
      case 'execution':
        _validateExecutionRequest(request);
        if (scopedRevoke && await _hasNoCapsuleData()) {
          return _acknowledgeAbsentHandoff(request);
        }
        if (!current) throw StateError('Workspace request binding mismatch');
        view = await runtime.setWorkspaceExecution(
          record: record,
          enabled: request['enabled'] as bool,
          expiresAtMs: request['expires_at_ms'] as int?,
          expectedRevision: request['expected_revision'] as int?,
          revoke: request['revoke'] == true,
          approvedScope:
              request['scope'] == null
                  ? null
                  : Map<String, dynamic>.from(request['scope'] as Map),
          settings: Map<String, dynamic>.from(request['settings'] as Map),
          expectedHandoffId: request['handoff_id'] as String?,
        );
        if (request['revoke'] == true) {
          execution = view['execution'] as Map<String, dynamic>;
        }
      case 'forget':
        if (request.length != 6) throw const FormatException();
        final control = await runtime.readWorkspaceExecution(
          record,
          enforceHost: false,
          allowRemoteRecoveryBinding: true,
        );
        if (control != null &&
            (control['executor'] != 'local' ||
                control['expires_at_ms'] != 0 ||
                workspaceExecutionEnabled(control))) {
          throw StateError('Return authority before uninstalling');
        }
        return {
          'binding': binding,
          'runner': {
            'state': 'detached',
            'execution_controls': _executionControls,
          },
        };
      default:
        throw const FormatException('Unsupported workspace command');
    }
    return {
      'binding': binding,
      if (byHandoff) 'handoff_id': request['handoff_id'],
      'runner': {
        'state': 'running',
        'started_at_ms': _startedAt,
        'execution_controls': _executionControls,
        if (_sourceCommit != null) 'source_commit': _sourceCommit,
      },
      'view': view,
      if (execution != null) 'execution': execution,
      if (observationError != null) 'observation_error': observationError,
    };
  }

  Future<void> close() => _closeFuture ??= _close();

  Future<void> _close() async {
    _closing = true;
    final activeRuntime = _runtime;
    activeRuntime?.stopWorkspaceScheduling(permanently: true);
    await _server?.close();
    for (final client in _clients.toList()) {
      client.destroy();
    }
    await Future.wait(_requests.toList());
    await activeRuntime?.drainWorkspaceActions(binding['plugin_id'] as String);
    // Do not unlink after releasing the lease: a new owner may already have
    // installed its socket. The stale socket is removed at the next startup.
    await _lease?.close();
    _lease = null;
    if (_ownedRoot != null) _ownedRoots.remove(_ownedRoot);
    _ownedRoot = null;
  }

  /// The forced SSH command supplies the controller's enrollment. It does
  /// not give the controller the executor's identity or provider credentials.
  static Future<Map<String, dynamic>> controlTask(
    Directory root,
    Map<String, dynamic> input, {
    required String? owner,
    required String? plugin,
  }) async {
    if (owner == null ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(owner) ||
        plugin == null ||
        !RegExp(r'^[a-z][a-z0-9.-]{0,127}$').hasMatch(plugin)) {
      throw StateError('This device is not enrolled for task control');
    }
    final command = input['command'];
    final readingBinding = command == 'binding' && input.length == 1;
    if (readingBinding && await _isVacantRoot(root)) return {};

    final current = await _readPrivateJson(File('${root.path}/runner.json'));
    if (current['owner'] != owner || current['plugin_id'] != plugin) {
      throw StateError('This device cannot manage the current VPS task');
    }
    if (readingBinding) return current;
    if (!_observationBinding.every((key) => input[key] == current[key])) {
      throw StateError('VPS assignment changed. Refresh before retrying.');
    }
    if (command == 'status') {
      _validateObservation(input);
    } else if (command == 'execution' &&
        input['enabled'] == false &&
        input['revoke'] == true &&
        input['expected_revision'] is int &&
        input['handoff_id'] is String) {
      _validateExecutionRequest(input);
    } else {
      throw StateError('This control channel can only observe or stop a task');
    }
    return request(root, input);
  }

  static Future<Map<String, dynamic>> request(
    Directory root,
    Map<String, dynamic> input,
  ) async {
    final scopedRevoke =
        input['command'] == 'execution' && input.containsKey('handoff_id');
    if (const {'status', 'adopt'}.contains(input['command']) &&
        await _isVacantRoot(root)) {
      _validateObservation(input);
      return {
        'ok': true,
        'result': _unobservedAssignment(input, 'not_started'),
      };
    }
    if (scopedRevoke && await _isVacantRoot(root)) {
      _validateExecutionRequest(input);
      final (ownedRoot, lease) = await _acquireRunnerLease(root);
      try {
        // Setup may have prepared an assignment while we acquired the lease.
        if (await _isVacantRoot(root)) {
          return {'ok': true, 'result': _acknowledgeAbsentHandoff(input)};
        }
      } finally {
        await lease.close();
        _ownedRoots.remove(ownedRoot);
      }
    }
    final socket = await Socket.connect(
      InternetAddress(
        '${root.path}/$_socketName',
        type: InternetAddressType.unix,
      ),
      0,
      timeout: const Duration(seconds: 10),
    );
    try {
      socket.writeln(jsonEncode(input));
      await socket.flush();
      return await _readMessage(socket);
    } finally {
      socket.destroy();
    }
  }

  static const _observationBinding = {
    'owner',
    'plugin_id',
    'package_id',
    'package_digest',
    'executor_id',
  };

  static Future<bool> _isVacantRoot(Directory root) async {
    if (await FileSystemEntity.type(root.path, followLinks: false) !=
            FileSystemEntityType.directory ||
        (await root.stat()).mode & 0x3f != 0) {
      return false;
    }
    final pending = File('${root.path}/$workspacePendingSetupPath');
    // Start can leave its private staging directory before it commits. Only
    // a journal or live files indicate an assignment that may need recovery.
    if (await FileSystemEntity.type(pending.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      return false;
    }
    return !await root
        .list(followLinks: false)
        .any(
          (entry) =>
              !(entry is File && entry.path == '${root.path}/runner.lock') &&
              !(entry is Directory && entry.path == pending.parent.path),
        );
  }

  Future<bool> _hasNoCapsuleData() async {
    final ownedRoot = _ownedRoot;
    if (_lease == null || ownedRoot == null) return false;
    final capsules =
        await UserVisibleDataDirectoryService(
          runtimeRootOverride: ownedRoot,
        ).capsulesDirectory();
    // A failed directory read cannot establish absence.
    final hasCapsules = await Directory(
      ownedRoot,
    ).list(followLinks: false).any((entry) => entry.path == capsules.path);
    return !_closing && !hasCapsules;
  }

  static void _validateObservation(Map<String, dynamic> request) {
    final byHandoff =
        request['command'] == 'status' && request.containsKey('handoff_id');
    final adopt = request['command'] == 'adopt';
    if (request.length != (adopt || byHandoff ? 7 : 6) ||
        (adopt && request['checkpoint'] is! Map) ||
        ![
          'owner',
          'executor_id',
          'package_digest',
          if (byHandoff) 'handoff_id',
        ].every(
          (key) =>
              request[key] is String &&
              RegExp(r'^[0-9a-f]{64}$').hasMatch(request[key]),
        ) ||
        request['package_id'] is! String ||
        (request['package_id'] as String).isEmpty ||
        request['plugin_id'] is! String ||
        !RegExp(r'^[a-z][a-z0-9.-]{0,127}$').hasMatch(request['plugin_id'])) {
      throw const FormatException('Invalid assignment observation');
    }
  }

  static void _validateExecutionRequest(Map<String, dynamic> request) {
    // Old clients retain their Stop command. Start and full revocation
    // require explicit terms.
    final scopedRevoke = request.containsKey('handoff_id');
    final legacyStop =
        !scopedRevoke &&
        request.length == 9 &&
        request['enabled'] == false &&
        request.keys.toSet().containsAll({'enabled', 'settings', 'scope'});
    if ((!legacyStop &&
            (request.length != (scopedRevoke ? 13 : 12) ||
                !request.containsKey('expires_at_ms') ||
                !request.containsKey('expected_revision') ||
                !request.containsKey('scope') ||
                (request['expires_at_ms'] != null &&
                    request['expires_at_ms'] is! int) ||
                (request['expected_revision'] != null &&
                    request['expected_revision'] is! int) ||
                request['revoke'] is! bool)) ||
        request['enabled'] is! bool ||
        request['settings'] is! Map ||
        (request['scope'] != null && request['scope'] is! Map)) {
      throw const FormatException();
    }
    if (scopedRevoke) {
      if (request['enabled'] != false || request['revoke'] != true) {
        throw const FormatException('A handoff requires full revocation');
      }
      _validateObservation({
        for (final key in _observationBinding) key: request[key],
        'command': 'status',
        'handoff_id': request['handoff_id'],
      });
    }
  }

  static Map<String, dynamic> _acknowledgeAbsentHandoff(
    Map<String, dynamic> request,
  ) => {
    ..._unobservedAssignment(request, 'not_started'),
    'handoff_id': request['handoff_id'],
  };

  static Map<String, dynamic> _unobservedAssignment(
    Map<String, dynamic> request,
    String state,
  ) => {
    'binding': {for (final key in _observationBinding) key: request[key]},
    'runner': {'state': state, 'execution_controls': _executionControls},
    'view': null,
  };
}

void _verifyTransportIdentity(Map<String, dynamic> input) {
  final expected = Platform.environment['HIVRA_WORKSPACE_EXECUTOR_ID'];
  final command = Platform.environment['HIVRA_WORKSPACE_COMMAND'];
  final owner = Platform.environment['HIVRA_WORKSPACE_CONTROLLER_OWNER'];
  final plugin = Platform.environment['HIVRA_WORKSPACE_CONTROLLER_PLUGIN'];
  if (command != null && input['command'] != command) {
    throw StateError('Transport command mismatch');
  }
  if (expected != null &&
      (!RegExp(r'^[0-9a-f]{64}$').hasMatch(expected) ||
          input['executor_id'] != expected)) {
    throw StateError('SSH identity does not own this executor');
  }
  if ((owner?.isNotEmpty == true || plugin?.isNotEmpty == true) &&
      (input['owner'] != owner || input['plugin_id'] != plugin)) {
    throw StateError('This device is not enrolled for this Capsule and plugin');
  }
}

Future<Map<String, dynamic>> _readMessage(Stream<List<int>> stream) async {
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in stream.timeout(const Duration(seconds: 90))) {
    final end = chunk.indexOf(10);
    final length = end < 0 ? chunk.length : end;
    if (bytes.length + length > 8 * 1024 * 1024) {
      throw const FormatException();
    }
    bytes.add(end < 0 ? chunk : chunk.sublist(0, end));
    if (end >= 0) break;
  }
  final decoded = jsonDecode(utf8.decode(bytes.takeBytes()));
  if (decoded is! Map) throw const FormatException();
  return Map<String, dynamic>.from(decoded);
}

Future<Map<String, dynamic>> _readPrivateJson(File file) async {
  if (await FileSystemEntity.type(file.path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw StateError('Private regular file required');
  }
  final stat = await file.stat();
  if (stat.mode & 0x3f != 0 || stat.size > 8192) {
    throw StateError('Private file must be bounded and mode 0600');
  }
  final decoded = jsonDecode(await file.readAsString());
  if (decoded is! Map) throw const FormatException();
  return Map<String, dynamic>.from(decoded);
}

Future<void> _writePrivateJson(File file, Map<String, dynamic> value) async {
  await const AtomicFileWriteService().writeString(file, jsonEncode(value));
  final result = await Process.run('chmod', ['600', file.path]);
  if (result.exitCode != 0) {
    throw StateError('Private file permissions unavailable');
  }
}
