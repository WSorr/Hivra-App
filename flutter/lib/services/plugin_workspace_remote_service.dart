import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart' as cryptography;
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../models/plugin_host_api_models.dart';
import '../models/wasm_plugin_models.dart';
import 'capsule_file_store.dart';
import 'capsule_scoped_secret_vault.dart';
import 'wasm_plugin_registry_service.dart';

enum VpsRunOperation { view, stop, revokeDevice }

class VpsStartUnconfirmed extends StateError {
  VpsStartUnconfirmed(Object cause)
    : super(
        cause is StateError ? cause.message : 'VPS confirmation unavailable',
      );
}

class VpsStartRejected extends StateError {
  VpsStartRejected([
    super.message =
        'The new assignment was not accepted. The existing VPS run was not replaced.',
  ]);
}

/// Only authenticated transport and installation. Private workspace state and
/// provider effects remain opaque and enter the existing workspace executor.
class PluginWorkspaceRemoteService {
  static const connectionFile = 'workspace-remote.v1.json';
  static const _archive = 'hivra-workspace-runner-linux-x64.tar.gz';
  static const _runnerAssets = 'assets/workspace_runner';
  static const _runnerSigners = '$_runnerAssets/RUNNER-SIGNERS';
  static const _runnerSignature = '$_runnerAssets/$_archive.sig';
  final CapsuleFileStore files;
  final CapsuleScopedSecretVault vault;
  final WasmPluginRegistryService registry;
  final Future<String> Function(Map<String, dynamic>, String, List<int>)?
  _requestTransport;

  PluginWorkspaceRemoteService({
    required this.files,
    required this.vault,
    required this.registry,
    Future<String> Function(Map<String, dynamic>, String, List<int>)?
    requestTransport,
  }) : _requestTransport = requestTransport;

  Future<String> _exchange(
    Map<String, dynamic> c,
    String command,
    List<int> input, {
    Future<void> Function()? authorizeDispatch,
    Duration timeout = const Duration(seconds: 120),
  }) {
    validateConnection(c, c['owner'] as String, c['plugin_id'] as String);
    Future<String> dispatch(Future<String> Function() send) async {
      if (authorizeDispatch != null) await authorizeDispatch();
      return send();
    }

    final transport = _requestTransport;
    return transport == null
        ? _withClient(
          c,
          (client) => dispatch(
            () => _execute(client, command, input, timeout: timeout),
          ),
        )
        : dispatch(() => transport(c, command, input));
  }

  Future<Map<String, dynamic>?> connection(
    String owner,
    String pluginId,
  ) async {
    final directory = await files.capsuleDirForHex(owner);
    final raw = await files.readPluginState(
      directory,
      pluginId,
      connectionFile,
    );
    if (raw == null) return null;
    if (utf8.encode(raw).length > 4096) {
      throw StateError('Invalid VPS connection');
    }
    final value = jsonDecode(raw);
    validateConnection(value, owner, pluginId);
    return Map<String, dynamic>.from(value as Map);
  }

  static void validateConnection(dynamic c, String owner, String pluginId) {
    if (c is! Map ||
        c.length != (c.containsKey('removal') ? 10 : 9) ||
        (c.containsKey('removal') &&
            !const {'pending', 'acknowledged'}.contains(c['removal'])) ||
        c['selected'] is! bool ||
        c['owner'] != owner ||
        c['plugin_id'] != pluginId ||
        c['host'] is! String ||
        !RegExp(r'^[a-zA-Z0-9.:-]{1,253}$').hasMatch(c['host']) ||
        c['port'] is! int ||
        c['port'] < 1 ||
        c['port'] > 65535 ||
        c['fingerprint'] is! String ||
        !RegExp(r'^SHA256:[A-Za-z0-9+/]{43}=?$').hasMatch(c['fingerprint']) ||
        c['executor_id'] is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(c['executor_id']) ||
        (c['package_id'] != null &&
            (c['package_id'] is! String ||
                (c['package_id'] as String).isEmpty)) ||
        (c['package_digest'] != null &&
            (c['package_digest'] is! String ||
                !RegExp(r'^[0-9a-f]{64}$').hasMatch(c['package_digest'])))) {
      throw StateError('Invalid VPS connection; no remote action admitted');
    }
  }

  Future<void> _save(Map<String, dynamic> c) async {
    validateConnection(c, c['owner'] as String, c['plugin_id'] as String);
    final directory = await files.capsuleDirForHex(
      c['owner'] as String,
      create: true,
    );
    await files.writePluginState(
      directory,
      c['plugin_id'] as String,
      connectionFile,
      jsonEncode(c),
    );
  }

  Future<String?> _key(Map<String, dynamic> c) => vault.loadSecret(
    capsuleHex: c['owner'] as String,
    pluginId: c['plugin_id'] as String,
    providerId: 'workspace-vps',
    accountId: 'primary',
    secretName: 'ssh_key',
  );

  Future<void> connect({
    required String owner,
    required WasmPluginRecord record,
    required String host,
    required int port,
    required String password,
    required Future<bool> Function(String fingerprint) trustPeer,
    required bool Function() stillOwned,
    required Future<void> Function(Future<void> Function() save) saveAuthorized,
    String? assignedExecutorId,
    String? runningCommit,
    bool reinstall = false,
  }) async {
    final pluginId = record.pluginId!;
    final previous = await connection(owner, pluginId);
    final addressChanged =
        previous != null &&
        (previous['host'] != host || previous['port'] != port);
    if (assignedExecutorId != null &&
        assignedExecutorId != previous?['executor_id']) {
      throw StateError('Saved access does not match the assigned VPS');
    }
    if (addressChanged && (reinstall || password.isEmpty)) {
      throw StateError('Use Restore VPS access to change its address');
    }
    Future<void> saveConnection(Map<String, dynamic> c, {String? newKey}) =>
        saveAuthorized(() async {
          if (!mapEquals(previous, await connection(owner, pluginId)) ||
              !stillOwned()) {
            throw StateError('Saved VPS connection changed');
          }
          if (newKey != null) {
            await vault.saveSecret(
              capsuleHex: owner,
              pluginId: pluginId,
              providerId: 'workspace-vps',
              accountId: 'primary',
              secretName: 'ssh_key',
              secretValue: newKey,
            );
          }
          if (!stillOwned()) throw StateError('Capsule changed');
          await _save(c);
        });
    if (password.isEmpty && !reinstall) {
      if (previous == null) {
        throw StateError('Connect this VPS with its owner credentials first');
      }
      // Selecting a saved server does not inspect or control its old runner.
      // The owner's later Start performs the one authoritative replacement.
      await saveConnection({...previous, 'selected': true});
      return;
    }
    final (archive, distribution, assets) = await _runtimeBundle();
    if (password.isEmpty) {
      if (previous == null || !stillOwned()) {
        throw StateError('Connect the VPS for this workspace first');
      }
      if (runningCommit == distribution.commit) return;
      if (!assets.contains(_runnerSignature)) {
        throw StateError('This build has no signed VPS runtime update');
      }
      final signature =
          (await rootBundle.load(_runnerSignature)).buffer.asUint8List();
      if (signature.isEmpty || signature.length > 2048) {
        throw StateError('Invalid VPS runtime update signature');
      }
      final result = _json(
        await _exchange(
          previous,
          'update-runtime',
          utf8.encode('${base64Encode(signature)}\n${base64Encode(archive)}\n'),
          timeout: const Duration(minutes: 5),
          authorizeDispatch:
              () => saveAuthorized(() async {
                if (!stillOwned() ||
                    !mapEquals(previous, await connection(owner, pluginId))) {
                  throw StateError('Saved VPS connection changed');
                }
              }),
        ),
      );
      if (result['runtime_sha256'] != distribution.digest) {
        throw StateError(switch (result['error']) {
          'not_provisioned' => 'The VPS has no trusted runtime publisher',
          'different_executor' =>
            'Update from the Capsule that owns this VPS run',
          'invalid_signature' =>
            'The VPS could not verify the runtime release signature',
          'service_changed' =>
            'This release needs a new VPS service configuration',
          _ => 'The VPS did not confirm the runtime update',
        });
      }
      return;
    }
    // Initial owner access may install the runtime and enroll its publisher.
    // Regular replacement uses the previously enrolled signer and saved key.
    final updateSigner =
        assets.contains(_runnerSigners)
            ? (await rootBundle.loadString(_runnerSigners)).trim()
            : null;
    final previousKey = previous == null ? null : await _key(previous);
    final String pem;
    if (previousKey != null) {
      pem = previousKey;
    } else {
      final seed = await cryptography.Ed25519().newKeyPair();
      final data = await seed.extract();
      pem =
          OpenSSHEd25519KeyPair(
            Uint8List.fromList(data.publicKey.bytes),
            Uint8List.fromList([...data.bytes, ...data.publicKey.bytes]),
            'hivra-workspace',
          ).toPem();
    }
    final identity = SSHKeyPair.fromPem(pem).single;
    var peer = previous?['fingerprint'] as String?;
    final socket = await SSHSocket.connect(
      host,
      port,
      timeout: const Duration(seconds: 20),
    );
    final client = SSHClient(
      socket,
      username: 'root',
      onPasswordRequest: () => password,
      onVerifyHostKey: (_, fingerprint) async {
        final actual = utf8.decode(fingerprint);
        if (!stillOwned()) return false;
        if (peer == actual) return true;
        // A pending removal must stay pinned to the original VPS.
        if (previous?['removal'] != null ||
            (addressChanged && assignedExecutorId != null)) {
          return false;
        }
        // Explicit root recovery may confirm a changed server identity.
        // Saved-key access below remains pinned and never offers this choice.
        if (!await trustPeer(actual) || !stillOwned()) return false;
        peer = actual;
        return true;
      },
    );
    try {
      await client.authenticated.timeout(const Duration(seconds: 90));
      if (!stillOwned() || peer == null) {
        throw StateError('Connection cancelled or Capsule changed');
      }
      final c =
          previous != null
              ? {
                ...previous,
                'host': host,
                'port': port,
                'fingerprint': peer,
                'selected': true,
                if (addressChanged && peer != previous['fingerprint']) ...{
                  'package_id': null,
                  'package_digest': null,
                },
              }
              : <String, dynamic>{
                'owner': owner,
                'plugin_id': record.pluginId,
                'host': host,
                'port': port,
                'fingerprint': peer,
                'executor_id':
                    sha256.convert(identity.toPublicKey().encode()).toString(),
                'package_id': null,
                'package_digest': null,
                'selected': true,
              };
      validateConnection(c, owner, record.pluginId!);
      final existing = await _execute(
        client,
        'if [ -f /var/lib/hivra-workspace/runner.json ]; then cat /var/lib/hivra-workspace/runner.json; else printf "{}"; fi',
        const [],
      );
      if (_json(existing).isNotEmpty &&
          _json(existing)['package_digest'] is! String) {
        throw StateError('Invalid VPS installation binding');
      }
      if (!stillOwned()) throw StateError('Capsule changed');
      final newKey = previousKey == null ? pem : null;
      // Keep the previous address available until the new endpoint acknowledges
      // access. At the same endpoint, retain the key for an installer retry.
      if (!addressChanged) await saveConnection(c, newKey: newKey);
      final public =
          'ssh-ed25519 ${base64Encode(identity.toPublicKey().encode())} hivra-workspace-${c['executor_id']}';
      Future<Map<String, dynamic>> install({List<int>? upload}) async {
        if (!stillOwned()) throw StateError('Capsule changed');
        final script = _installationScript(
          distribution.digest,
          distribution.files,
          public,
          c['executor_id'] as String,
          owner: owner,
          pluginId: pluginId,
          payload: upload,
          reinstall: reinstall,
          updateSigner: updateSigner,
        );
        return _json(
          await _execute(
            client,
            'sh -s',
            utf8.encode(script),
            timeout: const Duration(minutes: 3),
          ),
        );
      }

      var result = await install();
      if (result['archive_required'] == true) {
        result = await install(upload: archive);
      }
      if (result['connected'] != true) {
        throw StateError('VPS connection was not acknowledged');
      }
      if (addressChanged) await saveConnection(c, newKey: newKey);
      if (!stillOwned()) {
        throw StateError(
          'Capsule changed; VPS access prepared without a new assignment',
        );
      }
    } catch (_) {
      throw StateError(
        'VPS connection was not completed. Check the address, root login and server fingerprint. Connect does not replace the current assignment; Start is separate.',
      );
    } finally {
      client.close();
    }
  }

  Future<Map<String, dynamic>> _setupInput(
    Map<String, dynamic> c,
    WasmPluginRecord record, {
    Map<String, Map<String, String>>? credentialBindings,
  }) async {
    final binding = await registry.resolveRuntimeBinding(record.pluginId!);
    if (binding.packageId != record.id ||
        binding.packageFilePath == null ||
        !binding.capabilities.contains('workspace.schedule')) {
      throw StateError('Installed workspace changed');
    }
    final bytes = await File(binding.packageFilePath!).readAsBytes();
    if (bytes.length > 4 * 1024 * 1024 ||
        sha256.convert(bytes).toString() != binding.packageDigestHex) {
      throw StateError('Package bytes changed');
    }
    final owner = c['owner'] as String;
    final directory = await files.capsuleDirForHex(owner, create: false);
    final saved = await files.readPluginState(
      directory,
      record.pluginId!,
      'workspace-execution.v1.json',
    );
    final grant = saved == null ? null : _json(saved);
    final references =
        credentialBindings ??
        (grant?['credentials'] as Map? ?? const {}).map(
          (k, v) => MapEntry(k as String, Map<String, String>.from(v as Map)),
        );
    final connections = <String, Map<String, String>>{};
    for (final entry in references.entries) {
      connections[entry.key] = await vault.resolveReferences(
        owner,
        entry.value,
      );
    }
    return {
      'owner': c['owner'],
      'plugin_id': record.pluginId,
      'executor_id': c['executor_id'],
      'package_digest': binding.packageDigestHex,
      'package': base64Encode(bytes),
      'credentials':
          connections.isEmpty
              ? null
              : {'version': 3, 'connections': connections},
    };
  }

  Future<Map<String, dynamic>> ensurePackage(
    Map<String, dynamic> c,
    WasmPluginRecord record, {
    Map<String, Map<String, String>>? credentialBindings,
    Map<String, dynamic>? checkpoint,
    Map<String, dynamic>? expectedAssignment,
    String? ownerPassword,
    required Future<void> Function() authorize,
    required Future<void> Function() onUnapplied,
  }) async {
    var dispatching = false;
    try {
      if (c['removal'] != null) {
        throw VpsStartRejected(
          'Finish removing the VPS assignment before Start.',
        );
      }
      final input = await _setupInput(
        c,
        record,
        credentialBindings: credentialBindings,
      );
      if (checkpoint != null) {
        input['checkpoint'] = checkpoint;
        input['expected_assignment'] = expectedAssignment;
      }
      final request = utf8.encode('${jsonEncode(input)}\n');
      if (request.length > 8388608) {
        throw VpsStartRejected('Start input is too large');
      }
      Future<void> beforeDispatch() async {
        await authorize();
        dispatching = true;
      }

      if (ownerPassword != null) {
        if (ownerPassword.isEmpty ||
            checkpoint == null ||
            checkpoint['execution']?['enabled'] != true ||
            checkpoint['execution']?['scope']?['start_action'] == null ||
            checkpoint['workspace'] != null ||
            checkpoint['effects'] != null ||
            expectedAssignment != null ||
            credentialBindings == null) {
          throw VpsStartRejected('Owner replacement requires a fresh Start');
        }
        return await _ownerStart(c, ownerPassword, request, beforeDispatch);
      }
      final result = _json(
        await _exchange(
          c,
          'setup-checked',
          request,
          authorizeDispatch: beforeDispatch,
        ),
      );
      if (result.length == 1 && result['error'] == 'start_rejected') {
        throw VpsStartRejected();
      }
      return result;
    } catch (error) {
      // Once the command could reach the VPS, a lost response leaves the
      // frozen handoff available for recovery.
      if (!dispatching || error is VpsStartRejected) await onUnapplied();
      rethrow;
    }
  }

  /// Follow the current assignment over an enrolled controller key.
  /// Server-owner authentication remains available for access recovery.
  Future<Map<String, dynamic>> manageCurrentRun(
    Map<String, dynamic> c, {
    required String password,
    required VpsRunOperation operation,
    required Map<String, dynamic>? observed,
    required bool Function() stillOwned,
  }) async {
    validateConnection(c, c['owner'] as String, c['plugin_id'] as String);
    if (!stillOwned()) {
      throw StateError('Confirm access to the saved VPS');
    }
    if (password.isEmpty) {
      return currentRunFromOwnerChannel(
        c,
        operation: operation,
        observed: observed,
        deviceAccess: true,
        execute:
            (command, input) => _exchange(
              c,
              command,
              input,
              authorizeDispatch: () async {
                if (!stillOwned()) throw StateError('Capsule changed');
              },
            ),
      );
    }
    final socket = await SSHSocket.connect(
      c['host'] as String,
      c['port'] as int,
      timeout: const Duration(seconds: 20),
    );
    final client = SSHClient(
      socket,
      username: 'root',
      onPasswordRequest: () => stillOwned() ? password : null,
      onVerifyHostKey:
          (_, bytes) => stillOwned() && utf8.decode(bytes) == c['fingerprint'],
    );
    try {
      await client.authenticated.timeout(const Duration(seconds: 30));
      return await currentRunFromOwnerChannel(
        c,
        operation: operation,
        observed: observed,
        execute: (command, input) {
          if (!stillOwned()) throw StateError('Capsule changed');
          return _execute(client, command, input);
        },
      );
    } finally {
      client.close();
    }
  }

  @visibleForTesting
  static Future<Map<String, dynamic>> currentRunFromOwnerChannel(
    Map<String, dynamic> c, {
    required VpsRunOperation operation,
    required Map<String, dynamic>? observed,
    required Future<String> Function(String, List<int>) execute,
    bool deviceAccess = false,
  }) async {
    if (deviceAccess && operation == VpsRunOperation.revokeDevice) {
      throw StateError('Restore VPS access to revoke a device key');
    }
    const root = '/var/lib/hivra-workspace';
    const binary = '/opt/hivra-workspace/current/bin/hivra-workspace-runner';
    final binding = _json(
      await execute(
        deviceAccess
            ? 'task'
            : 'if [ -f $root/runner.json ] && [ ! -L $root/runner.json ]; '
                'then cat $root/runner.json; else printf "{}"; fi',
        deviceAccess ? utf8.encode('{"command":"binding"}\n') : const [],
      ),
    );
    if (binding.isEmpty && operation == VpsRunOperation.view) {
      return {'state': 'not_started'};
    }
    if (binding.length != 5 ||
        binding['plugin_id'] != c['plugin_id'] ||
        !['owner', 'executor_id', 'package_digest'].every(
          (field) =>
              binding[field] is String &&
              RegExp(r'^[0-9a-f]{64}$').hasMatch(binding[field] as String),
        ) ||
        binding['package_id'] is! String ||
        (binding['package_id'] as String).isEmpty) {
      throw StateError('This VPS is not running the selected plugin');
    }
    Future<Map<String, dynamic>> run(Map<String, dynamic> action) async {
      final response = _json(
        await execute(
          deviceAccess ? 'task' : '$binary request $root',
          utf8.encode('${jsonEncode({...binding, ...action})}\n'),
        ),
      );
      final result = response['result'];
      if (response['ok'] != true ||
          result is! Map ||
          result['binding'] is! Map ||
          !mapEquals(binding, result['binding'] as Map) ||
          result['runner']?['state'] != 'running' ||
          (result['observation_error'] != null &&
              result['execution'] is! Map)) {
        throw StateError(
          'VPS run could not be verified. Refresh before retrying.',
        );
      }
      return Map<String, dynamic>.from(result);
    }

    Map<String, dynamic> present(Map<String, dynamic> result) {
      final view = result['view'] as Map?;
      final observedExecution = view?['execution'] as Map?;
      final e = (result['execution'] as Map?) ?? observedExecution;
      return {
        'state': e?['running'] == true ? 'running' : 'idle',
        'token': {
          ...binding,
          'started_at_ms': result['runner']['started_at_ms'],
          'revision': e?['revision'],
          'handoff_id': e?['handoff_id'],
        },
        'can_revoke_device':
            !deviceAccess && binding['executor_id'] != c['executor_id'],
        'can_stop':
            e?['running'] == true &&
            e?['revision'] is int &&
            e?['handoff_id'] is String,
        'summary': view?['summary'],
        'message': view?['message'],
        'details': view?['details'],
        'fields': view?['fields'],
        'rows': view?['rows'],
        'expires_at_ms': e?['expires_at_ms'],
        'last_checked_at_ms': observedExecution?['last_checked_at_ms'],
        'observation_error': result['observation_error'],
      };
    }

    final status = present(await run({'command': 'status'}));
    if (operation == VpsRunOperation.view) return status;
    final token = status['token'] as Map;
    if (!mapEquals(token, observed?['token'] as Map?)) {
      throw StateError(
        'The VPS run changed. Refresh before applying this action.',
      );
    }
    if (operation == VpsRunOperation.revokeDevice) {
      if (status['can_revoke_device'] != true) {
        throw StateError('This key belongs to the current Capsule');
      }
      final id = binding['executor_id'] as String;
      final command = '''
set -eu
umask 077
exec 9>/opt/hivra-workspace/install.lock
flock -n 9
$_revokeWorkspaceKey
revoke_workspace_key '$id'
''';
      await execute(command, const []);
      return {...status, 'can_revoke_device': false, 'device_revoked': true};
    }
    if (status['can_stop'] != true) {
      throw StateError(
        'This VPS does not expose a verified assignment to stop',
      );
    }
    final stopped = present(
      await run({
        'command': 'execution',
        'enabled': false,
        'revoke': true,
        'expires_at_ms': null,
        'expected_revision': token['revision'],
        'handoff_id': token['handoff_id'],
        'scope': null,
        'settings': <String, dynamic>{},
      }),
    );
    if (stopped['state'] == 'running' || stopped['token']['revision'] == null) {
      throw StateError(
        'The VPS did not confirm Stop. Refresh before retrying.',
      );
    }
    return stopped;
  }

  Future<Map<String, dynamic>> rememberBinding(
    Map<String, dynamic> c,
    Map<String, dynamic> binding, {
    required String digest,
  }) async {
    _checkBinding(c, binding, digest: digest);
    final current = await connection(
      c['owner'] as String,
      c['plugin_id'] as String,
    );
    if (current == null ||
        ![
          'executor_id',
          'host',
          'port',
          'fingerprint',
        ].every((key) => current[key] == c[key])) {
      throw StateError('VPS connection changed before acknowledgement');
    }
    final updated = {
      ...current,
      'package_id': binding['package_id'],
      'package_digest': binding['package_digest'],
    };
    await _save(updated);
    return updated;
  }

  Future<void> selectOnline(String owner, String pluginId) async {
    final c = await connection(owner, pluginId);
    if (c != null) await _save({...c, 'selected': false});
  }

  Future<Map<String, dynamic>> request(
    Map<String, dynamic> c,
    String command, [
    Map<String, dynamic> arguments = const {},
  ]) async {
    validateConnection(c, c['owner'] as String, c['plugin_id'] as String);
    if (c['package_id'] == null || c['package_digest'] == null) {
      throw StateError('VPS setup has not been acknowledged');
    }
    if (arguments.keys.any(
      (k) => {
        'owner',
        'plugin_id',
        'executor_id',
        'package_id',
        'package_digest',
        'command',
      }.contains(k),
    )) {
      throw StateError('Transport binding cannot be overridden');
    }
    final message = {
      'owner': c['owner'],
      'plugin_id': c['plugin_id'],
      'executor_id': c['executor_id'],
      'package_id': c['package_id'],
      'package_digest': c['package_digest'],
      'command': command,
      ...arguments,
    };
    final response = _json(
      await _exchange(c, 'request', utf8.encode('${jsonEncode(message)}\n')),
    );
    if (response['ok'] != true || response['result'] is! Map) {
      throw StateError(
        'VPS command was not acknowledged. Refresh before retrying; there is no local fallback.',
      );
    }
    final result = Map<String, dynamic>.from(response['result'] as Map);
    if (result['binding'] is! Map) throw StateError('Missing VPS binding');
    _checkBinding(
      c,
      Map<String, dynamic>.from(result['binding'] as Map),
      digest: c['package_digest'] as String,
    );
    final handoff = command == 'status' ? arguments['handoff_id'] : null;
    if (handoff != null && result['runner']?['state'] == 'running') {
      if (result['handoff_id'] != handoff) {
        throw StateError('VPS acknowledged a different assignment');
      }
    } else if (result['binding']['package_id'] != c['package_id']) {
      throw StateError('VPS package changed');
    }
    return result;
  }

  Future<void> rememberRemoval(Map<String, dynamic> c) async {
    final saved = await connection(
      c['owner'] as String,
      c['plugin_id'] as String,
    );
    if (!mapEquals(c, saved)) throw StateError('Saved VPS connection changed');
    if (c['removal'] == null) await _save({...c, 'removal': 'pending'});
  }

  Future<void> uninstall(Map<String, dynamic> c) async {
    final owner = c['owner'] as String;
    final plugin = c['plugin_id'] as String;
    if (c['removal'] == null ||
        !mapEquals(c, await connection(owner, plugin))) {
      throw StateError('Saved VPS removal changed');
    }
    if (c['removal'] == 'pending') {
      final request = {
        for (final name in [
          'owner',
          'plugin_id',
          'executor_id',
          'package_id',
          'package_digest',
        ])
          name: c[name],
        'command': 'forget',
      };
      final response = _json(
        await _exchange(
          c,
          'uninstall',
          utf8.encode('${jsonEncode(request)}\n'),
        ),
      );
      final result = response['result'];
      if (response['ok'] != true ||
          result is! Map ||
          result['binding'] is! Map) {
        throw StateError('Remote uninstall was not acknowledged');
      }
      _checkBinding(
        c,
        Map<String, dynamic>.from(result['binding'] as Map),
        digest: c['package_digest'] as String,
      );
      c = {...c, 'removal': 'acknowledged'};
      await _save(c);
    }
    try {
      final result = _json(await _exchange(c, 'finish-uninstall', const []));
      if (result['key_revoked'] != true) {
        throw StateError(
          'The VPS did not confirm removal of the Hivra SSH key',
        );
      }
    } on SSHAuthFailError {
      // An acknowledged removal can be followed by a lost final reply. The
      // same pinned server now refuses this key. Other failures remain pending.
    }
    final directory = await files.capsuleDirForHex(owner);
    await files.deletePluginState(directory, plugin, connectionFile);
  }

  static void _checkBinding(
    Map<String, dynamic> c,
    Map<String, dynamic> b, {
    required String digest,
  }) {
    if (b.length != 5 ||
        b['owner'] != c['owner'] ||
        b['plugin_id'] != c['plugin_id'] ||
        b['executor_id'] != c['executor_id'] ||
        b['package_digest'] != digest ||
        b['package_id'] is! String) {
      throw StateError('VPS installation binding mismatch');
    }
  }

  static Future<
    (
      Uint8List,
      ({String digest, String commit, Map<String, String> files}),
      List<String>,
    )
  >
  _runtimeBundle() async {
    final archive =
        (await rootBundle.load(
          '$_runnerAssets/$_archive',
        )).buffer.asUint8List();
    final sums = await rootBundle.loadString('$_runnerAssets/SHA256SUMS.txt');
    final distribution = verifyDistribution(archive, sums);
    final assets =
        (await AssetManifest.loadFromAssetBundle(rootBundle)).listAssets();
    return (archive, distribution, assets);
  }

  Future<Map<String, dynamic>> _ownerStart(
    Map<String, dynamic> c,
    String password,
    List<int> request,
    Future<void> Function() authorize,
  ) async {
    validateConnection(c, c['owner'] as String, c['plugin_id'] as String);
    final (archive, distribution, assets) = await _runtimeBundle();
    final signer =
        assets.contains(_runnerSigners)
            ? (await rootBundle.loadString(_runnerSigners)).trim()
            : null;
    final public = (await _controllerIdentity(c)).toPublicKey().encode();
    final id = c['executor_id'] as String;
    final script = _installationScript(
      distribution.digest,
      distribution.files,
      'ssh-ed25519 ${base64Encode(public)} hivra-workspace-$id',
      id,
      owner: c['owner'] as String,
      pluginId: c['plugin_id'] as String,
      payload: archive,
      reinstall: true,
      updateSigner: signer,
      ownerStart: request,
    );
    return _withClient(c, (client) async {
      await authorize();
      final result = _json(
        await _execute(
          client,
          'sh -s',
          utf8.encode(script),
          timeout: const Duration(minutes: 4),
        ),
      );
      if (result['error'] == 'start_rejected') throw VpsStartRejected();
      return result;
    }, ownerPassword: password);
  }

  Future<SSHKeyPair> _controllerIdentity(Map<String, dynamic> c) async {
    final key = await _key(c);
    if (key == null) throw StateError('Unlock the Capsule VPS key');
    final identity = SSHKeyPair.fromPem(key).single;
    if (sha256.convert(identity.toPublicKey().encode()).toString() !=
        c['executor_id']) {
      throw StateError('Saved VPS key does not match the connection');
    }
    return identity;
  }

  Future<T> _withClient<T>(
    Map<String, dynamic> c,
    Future<T> Function(SSHClient client) action, {
    String? ownerPassword,
  }) async {
    // An administrative Start authenticates without the controller key.
    final identity =
        ownerPassword == null ? await _controllerIdentity(c) : null;
    final socket = await SSHSocket.connect(
      c['host'] as String,
      c['port'] as int,
      timeout: const Duration(seconds: 20),
    );
    final client = SSHClient(
      socket,
      username: 'root',
      identities: identity == null ? [] : [identity],
      onPasswordRequest: ownerPassword == null ? null : () => ownerPassword,
      onVerifyHostKey: (_, bytes) => utf8.decode(bytes) == c['fingerprint'],
    );
    try {
      await client.authenticated.timeout(const Duration(seconds: 30));
      return await action(client);
    } finally {
      client.close();
    }
  }

  static Future<String> _execute(
    SSHClient client,
    String command,
    List<int> input, {
    Duration timeout = const Duration(seconds: 120),
  }) async {
    final session = await client.execute(command);
    final stdout = <int>[];
    var errorBytes = 0;
    final outputDone = Completer<void>();
    final errorsDone = Completer<void>();
    final out = session.stdout.listen(
      (bytes) {
        stdout.addAll(bytes);
        if (stdout.length > 8 * 1024 * 1024) session.close();
      },
      onDone: outputDone.complete,
      onError: outputDone.completeError,
    );
    final err = session.stderr.listen(
      (bytes) {
        errorBytes += bytes.length;
        if (errorBytes > 8192) session.close();
      },
      onDone: errorsDone.complete,
      onError: errorsDone.completeError,
    );
    try {
      // Do not place passwords, provider keys or checkpoints in argv or logs.
      session.stdin.add(Uint8List.fromList(input));
      await session.stdin.close();
      await Future.wait([
        session.done,
        outputDone.future,
        errorsDone.future,
      ]).timeout(timeout);
      if (command == 'setup-checked' && session.exitCode == 64) {
        throw VpsStartRejected(
          'Update the VPS runtime to enable checked Start. The current run was not replaced.',
        );
      }
      if (command == 'update-runtime' && session.exitCode == 64) {
        throw StateError(
          'The VPS is not provisioned for signed runtime updates',
        );
      }
      if (command == 'finish-uninstall' && session.exitCode == 64) {
        throw StateError(
          'Restore VPS access to finish removing the Hivra SSH key',
        );
      }
      if (session.exitCode != 0 ||
          stdout.length > 8 * 1024 * 1024 ||
          errorBytes > 8192) {
        throw StateError(
          'VPS operation failed; no remote success acknowledged',
        );
      }
      return utf8.decode(stdout);
    } finally {
      await out.cancel();
      await err.cancel();
      session.close();
    }
  }

  static Map<String, dynamic> _json(String raw) {
    if (utf8.encode(raw).length > 8 * 1024 * 1024) {
      throw const FormatException('VPS response too large');
    }
    final value = jsonDecode(raw);
    if (value is! Map) throw const FormatException('Invalid VPS response');
    return Map<String, dynamic>.from(value);
  }

  static ({String digest, String commit, Map<String, String> files})
  verifyDistribution(List<int> bytes, String sums) {
    final digest = sha256.convert(bytes).toString();
    if (bytes.isEmpty ||
        bytes.length > 16 * 1024 * 1024 ||
        sums.trim() != '$digest  $_archive') {
      throw StateError(
        'Canonical VPS runner assets are unavailable or corrupt',
      );
    }
    final tar = GZipDecoder().decodeBytes(bytes, verify: true);
    if (tar.length > 128 * 1024 * 1024) {
      throw StateError('Runner distribution exceeds bound');
    }
    final entries = TarDecoder().decodeBytes(tar, verify: true);
    const allowed = {
      './',
      './bin/',
      './BUILD-METADATA.txt',
      './bin/hivra-workspace-runner',
      './bin/libhivra_ffi.so',
      './hivra-workspace-runner.service',
    };
    if (entries.length != allowed.length ||
        entries.files
            .map((e) => e.name)
            .toSet()
            .difference(allowed)
            .isNotEmpty ||
        entries.files.any(
          (e) =>
              e.isSymbolicLink ||
              e.nameOfLinkedFile.isNotEmpty ||
              (e.isFile == e.name.endsWith('/')),
        )) {
      throw StateError('Unexpected runner archive members');
    }
    final metadata = entries.files.singleWhere(
      (e) => e.name == './BUILD-METADATA.txt',
    );
    if (metadata.size > 8192) throw StateError('Invalid runner provenance');
    final lines = utf8.decode(metadata.content as List<int>).trim().split('\n');
    final fields = <String, String>{};
    for (final line in lines) {
      final split = line.indexOf('=');
      if (split < 1 || fields.containsKey(line.substring(0, split))) {
        throw StateError('Invalid runner provenance');
      }
      fields[line.substring(0, split)] = line.substring(split + 1);
    }
    if (fields.length != 7 ||
        fields['platform'] != 'linux-x64' ||
        fields['workspace_protocol'] != '1' ||
        fields['source_dirty'] != '0' ||
        !RegExp(r'^[0-9a-f]{40}$').hasMatch(fields['source_commit'] ?? '') ||
        !RegExp(r'^[0-9a-f]{40}$').hasMatch(fields['source_tree'] ?? '') ||
        fields['rust'] == null ||
        fields['dart'] == null) {
      throw StateError(
        'Runner provenance does not match the supported protocol',
      );
    }
    return (
      digest: digest,
      commit: fields['source_commit']!,
      files: {
        for (final entry in entries.files.where((e) => e.isFile))
          entry.name: sha256.convert(entry.content as List<int>).toString(),
      },
    );
  }

  static String installationScript(
    List<int> archive,
    String digest,
    String publicKey,
    String executorId, {
    bool reinstall = false,
    bool includeArchive = true,
    String? updateSigner,
    String? owner,
    String? pluginId,
  }) {
    final distribution = verifyDistribution(archive, '$digest  $_archive');
    return _installationScript(
      distribution.digest,
      distribution.files,
      publicKey,
      executorId,
      owner: owner,
      pluginId: pluginId,
      payload: includeArchive ? archive : null,
      reinstall: reinstall,
      updateSigner: updateSigner,
    );
  }

  static String _installationScript(
    String digest,
    Map<String, String> files,
    String publicKey,
    String executorId, {
    required String? owner,
    required String? pluginId,
    required List<int>? payload,
    required bool reinstall,
    required String? updateSigner,
    List<int>? ownerStart,
  }) {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(executorId) ||
        !RegExp(
          r'^ssh-ed25519 [A-Za-z0-9+/=]+ hivra-workspace-[0-9a-f]{64}$',
        ).hasMatch(publicKey) ||
        !publicKey.endsWith(' hivra-workspace-$executorId') ||
        (owner == null && pluginId != null) ||
        (owner != null &&
            (!RegExp(r'^[0-9a-f]{64}$').hasMatch(owner) ||
                pluginId == null ||
                !RegExp(r'^[a-z][a-z0-9.-]{0,127}$').hasMatch(pluginId)))) {
      throw StateError('Invalid installation input');
    }
    if (updateSigner != null &&
        !RegExp(
          r'^hivra-runtime ssh-ed25519 [A-Za-z0-9+/]{68}$',
        ).hasMatch(updateSigner)) {
      throw StateError('Invalid VPS runtime publisher');
    }
    if (ownerStart != null &&
        (owner == null ||
            payload == null ||
            ownerStart.isEmpty ||
            ownerStart.length > 8388608)) {
      throw StateError('An owner Start needs a verified runner and assignment');
    }
    final start = ownerStart == null ? null : _json(utf8.decode(ownerStart));
    final handoff = start?['checkpoint']?['execution']?['handoff_id'];
    if (start != null &&
        (start['owner'] != owner ||
            start['plugin_id'] != pluginId ||
            start['executor_id'] != executorId ||
            handoff is! String ||
            !RegExp(r'^[0-9a-f]{64}$').hasMatch(handoff))) {
      throw StateError('Start must match the selected VPS and plugin');
    }
    final controller =
        owner == null ? executorId : '$executorId $owner $pluginId';
    final keyLine =
        'restrict,command="/opt/hivra-workspace/control $controller" $publicKey';
    final hashes = files.entries
        .map((file) => '${file.value}  ${file.key}')
        .join('\n');
    return '''set -eu
umask 077
[ "\$(id -u)" = 0 ]
[ "\$(uname -s)" = Linux ] && [ "\$(uname -m)" = x86_64 ]
command -v systemctl >/dev/null
command -v runuser >/dev/null
$_runtimePaths
$_runtimeActivation
write_control() {
  cat >"\$1" <<'HIVRA_CONTROL'
$_controlScript
HIVRA_CONTROL
  chmod 700 "\$1"
}
replace_control() (
  [ ! -L "\$base/control" ]
  candidate="\$base/.control.next"
  [ ! -L "\$candidate" ]
  trap 'rm -f "\$candidate"' EXIT
  trap 'exit 1' HUP INT TERM
  write_control "\$candidate"
  mv -f "\$candidate" "\$base/control"
)
for path in "\$base" "\$data"; do [ ! -L "\$path" ]; done
if [ "${payload == null ? 1 : 0}" = 1 ] && [ ! -e "\$base" ]; then
  printf '%s\\n' '{"archive_required":true}'
  exit 0
fi
mkdir -p "\$base"
chmod 755 "\$base"
[ ! -L "\$base/current" ]
exec 9>"\$base/install.lock"
flock -n 9
same_distribution() (
  [ -d "\$1" ] && [ ! -L "\$1" ] || exit 1
  cd "\$1" || exit 1
  [ -d ./bin ] && [ ! -L ./bin ] || exit 1
  for file in ${files.keys.join(' ')}; do
    [ -f "\$file" ] && [ ! -L "\$file" ] || exit 1
  done
  sha256sum -c - >/dev/null 2>&1 <<'HIVRA_HASHES'
$hashes
HIVRA_HASHES
)
if [ "${ownerStart == null ? 1 : 0}" = 1 ] &&
   [ -x "\$base/current/bin/hivra-workspace-runner" ] &&
   [ -x "\$base/control" ] && [ ! -L "\$base/control" ] &&
   [ -f "\$unit" ] && [ ! -L "\$unit" ] &&
   cmp -s "\$unit" "\$base/current/hivra-workspace-runner.service" &&
   same_distribution "\$base/current"; then
  # Prune only a byte-identical rollback with the canonical file layout.
  if same_distribution "\$base/previous" &&
     [ "\$(find "\$base/previous" -mindepth 1 -print | wc -l)" -eq ${files.length + 1} ]; then
    rm -rf "\$base/previous"
  fi
elif [ "${reinstall ? 1 : 0}" = 1 ] || [ ! -x "\$base/current/bin/hivra-workspace-runner" ]; then
  # A normal Connect cannot repair a missing binary beneath a retained binding.
  # The explicit runtime update owns that operation.
  [ "${reinstall ? 1 : 0}" = 1 ] || [ ! -f "\$data/runner.json" ]
  if [ "${payload == null ? 0 : 1}" = 0 ]; then
    printf '%s\\n' '{"archive_required":true}'
    exit 0
  fi
id hivra-workspace >/dev/null 2>&1 || useradd --system --home-dir "\$data" --shell /usr/sbin/nologin hivra-workspace
${ownerStart == null ? r'install -d -m 700 -o hivra-workspace -g hivra-workspace "$data"' : ''}
prepare_runtime
base64 -d >"\$base/staging/runner.tar.gz" <<'HIVRA_ARCHIVE'
${payload == null ? '' : base64Encode(payload)}
HIVRA_ARCHIVE
printf '%s  %s\\n' '$digest' "\$base/staging/runner.tar.gz" | sha256sum -c - >/dev/null
extract_runtime
write_control "\$base/staging/control.next"
${ownerStart == null ? '' : '''
# Replaying a confirmed handoff must not stop or start the service again.
grant_file="\$data/capsules/$owner/plugin_state/$pluginId/workspace-execution.v1.json"
if [ -f "\$grant_file" ] && grep -Fq '"handoff_id":"$handoff"' "\$grant_file"; then
  cat "\$data/runner.json"
  rm -rf "\$base/staging"
  exit 0
fi
# Validate exactly one new owner Start on an empty workspace. The staged
# runtime has no timers and cannot adopt the old plugin's state or secrets.
candidate=\$(mktemp -d /var/lib/.hivra-workspace.XXXXXXXX)
trap 'rm -rf "\$candidate"; rm -f "\$base/start.next"; rollback_runtime' EXIT
install -d -m 700 -o hivra-workspace -g hivra-workspace "\$candidate"
if ! runuser -u hivra-workspace -- env HIVRA_WORKSPACE_EXECUTOR_ID="$executorId" \\
  HIVRA_WORKSPACE_CONTROLLER_OWNER="$owner" HIVRA_WORKSPACE_CONTROLLER_PLUGIN="$pluginId" \\
  "\$base/staging/bin/hivra-workspace-runner" setup "\$candidate" >"\$base/start.next" <<'HIVRA_START'
${jsonEncode(start)}
HIVRA_START
then
  printf '%s\\n' '{"error":"start_rejected"}'
  exit 0
fi
[ -s "\$candidate/runner.json" ] && [ -s "\$base/start.next" ]
rm -f "\$base/start.next"
[ -d "\$data" ] && [ ! -L "\$data" ]
[ ! -L /root/.ssh ] && [ ! -L /root/.ssh/authorized_keys ]
# Drain the managed service before moving its only bootable state. A failed
# activation may roll back binaries, never the retired execution grant.
retired=\$(mktemp -d /var/lib/.hivra-retired.XXXXXXXX)
systemctl disable hivra-workspace-runner.service >/dev/null 2>&1
systemctl stop hivra-workspace-runner.service
[ "\$(systemctl show -p ActiveState --value hivra-workspace-runner.service)" = inactive ]
[ "\$(systemctl show -p MainPID --value hivra-workspace-runner.service)" = 0 ]
mv -T "\$data" "\$retired/data"
rm -rf "\$retired"
rm -f "\$base/uninstall.json" "\$base/uninstall.next"
'''}
activate_runtime 1
fi
${updateSigner == null ? '' : '''
[ ! -L "\$base/runner-signers" ]
if [ ! -f "\$base/runner-signers" ]; then
  signers="\$base/.signers.next"
  [ ! -L "\$signers" ]
  trap 'rm -f "\$signers"' EXIT
  trap 'exit 1' HUP INT TERM
  printf '%s\\n' '$updateSigner' >"\$signers"
  replace_control
  mv -f "\$signers" "\$base/runner-signers"
  trap - EXIT HUP INT TERM
fi
'''}
# Explicit owner access can refresh the old controller without a runtime swap.
if [ -f "\$base/control" ] && [ ! -L "\$base/control" ] &&
   { grep -Fq 'payload=\$base/.start.payload' "\$base/control" ||
     { grep -Fxq '  setup|setup-checked)' "\$base/control" &&
       ! grep -Fxq '  task)' "\$base/control"; }; }; then
  replace_control
fi
[ ! -L /root/.ssh ]
install -d -m 700 /root/.ssh
[ ! -L /root/.ssh/authorized_keys ]
[ ! -L /root/.ssh/authorized_keys.hivra.next ]
if [ "${ownerStart == null ? 0 : 1}" = 1 ] || [ ! -f /root/.ssh/authorized_keys ] ||
   ! awk -v expected='$keyLine' -v marker='hivra-workspace-$executorId' '\$NF == marker { count++; exact = (\$0 == expected) } END { exit !(count == 1 && exact) }' /root/.ssh/authorized_keys; then
  trap 'rm -f /root/.ssh/authorized_keys.hivra.next' EXIT
  trap 'exit 1' HUP INT TERM
  touch /root/.ssh/authorized_keys
  awk -v retire=${ownerStart == null ? 0 : 1} -v key="hivra-workspace-$executorId" '
    \$NF == key {next}
    retire && index(\$0, "restrict,command=\\"/opt/hivra-workspace/control ") == 1 && \$NF ~ /^hivra-workspace-[0-9a-f]+\$/ {next}
    {print}
  ' /root/.ssh/authorized_keys > /root/.ssh/authorized_keys.hivra.next
  printf '%s\\n' '$keyLine' >> /root/.ssh/authorized_keys.hivra.next
  chmod 600 /root/.ssh/authorized_keys.hivra.next
  mv /root/.ssh/authorized_keys.hivra.next /root/.ssh/authorized_keys
  trap - EXIT HUP INT TERM
fi
chmod 600 /root/.ssh/authorized_keys
${ownerStart == null ? r'''printf '%s\n' '{"connected":true}' ''' : r'''
# Publish only the validated fresh grant. Never re-enable a previous one.
mv -T "$candidate" "$data"
systemctl start hivra-workspace-runner.service
systemctl is-active --quiet hivra-workspace-runner.service
cat "$data/runner.json"
'''}
''';
  }

  static const _runtimePaths = '''
base=/opt/hivra-workspace
data=/var/lib/hivra-workspace
unit=/etc/systemd/system/hivra-workspace-runner.service
pending="\$data/$workspacePendingSetupPath"
has_assignment() {
  [ -f "\$data/runner.json" ] || [ -f "\$pending" ]
}
''';

  static const _runtimeActivation = r'''
prepare_runtime() {
  [ ! -L "$base/staging" ]
  [ ! -L "$base/current" ]
  [ ! -L "$base/previous" ]
  rm -rf "$base/staging"
  mkdir -m 700 "$base/staging"
  switched=0
  restore=0
  resume=0
  install_unit=0
  trap rollback_runtime EXIT
  trap 'exit 1' HUP INT TERM
}
rollback_runtime() {
  result=$?
  if [ "$result" != 0 ]; then
    if [ "$switched" = 1 ]; then
      systemctl stop hivra-workspace-runner.service 2>/dev/null || true
      rm -rf "$base/current"
    fi
    if [ "$restore" = 1 ]; then
      mv "$base/previous" "$base/current"
      if [ "$install_unit" = 1 ]; then
        install -m 644 "$base/current/hivra-workspace-runner.service" "$unit"
        systemctl daemon-reload
      fi
    fi
    if [ "$resume" = 1 ] && [ -x "$base/current/bin/hivra-workspace-runner" ]; then
      systemctl reset-failed hivra-workspace-runner.service 2>/dev/null || true
      systemctl start hivra-workspace-runner.service ||
        printf '%s\n' 'VPS could not resume the previous runtime' >&2
    fi
  fi
  rm -rf "$base/staging"
  exit "$result"
}
extract_runtime() {
  archive="$base/staging/runner.tar.gz"
  [ "$(wc -c <"$archive")" -le 16777216 ]
  [ "$(tar -tzf "$archive" | LC_ALL=C sort)" = "$(printf '%s\n' ./ ./BUILD-METADATA.txt ./bin/ ./bin/hivra-workspace-runner ./bin/libhivra_ffi.so ./hivra-workspace-runner.service | LC_ALL=C sort)" ]
  tar -tvzf "$archive" | awk 'substr($0,1,1) != "-" && substr($0,1,1) != "d" {exit 1}'
  tar -xzf "$archive" -C "$base/staging" --no-same-owner --no-same-permissions
  rm "$archive"
  chmod 755 "$base/staging" "$base/staging/bin" "$base/staging/bin/hivra-workspace-runner"
  chmod 644 "$base/staging/bin/libhivra_ffi.so" "$base/staging/BUILD-METADATA.txt"
}
activate_runtime() {
  install_unit=$1
  if has_assignment; then
    resume=1
    systemctl stop hivra-workspace-runner.service
  fi
  if [ -d "$base/current" ]; then
    rm -rf "$base/previous"
    mv "$base/current" "$base/previous"
  fi
  if [ -d "$base/previous" ]; then
    restore=1
  fi
  mv "$base/staging" "$base/current"
  switched=1
  if [ "$install_unit" = 1 ]; then
    install -m 644 "$base/current/hivra-workspace-runner.service" "$unit"
    systemctl daemon-reload
    systemctl enable hivra-workspace-runner.service >/dev/null 2>&1
  fi
  if [ "$resume" = 1 ]; then
    systemctl start hivra-workspace-runner.service
  fi
  if [ "$install_unit" = 1 ]; then
    mv -f "$base/current/control.next" "$base/control"
  fi
  trap - EXIT HUP INT TERM
  discard_rollback
}
discard_rollback() {
  rm -rf "$base/previous" ||
    printf '%s\n' 'VPS could not remove the previous runtime' >&2
}
''';

  static const _signedRuntimeUpdate = r'''
update_runtime() {
  signers="$base/runner-signers"
  if [ ! -f "$signers" ] || [ -L "$signers" ]; then
    printf '%s\n' '{"error":"not_provisioned"}'
    exit 0
  fi
  if [ ! -f "$data/runner.json" ] || [ -L "$data/runner.json" ] ||
     ! grep -Fq '"executor_id":"'"$1"'"' "$data/runner.json"; then
    printf '%s\n' '{"error":"different_executor"}'
    exit 0
  fi
  prepare_runtime
  payload="$base/staging/transfer"
  signature="$base/staging/runner.sig"
  archive="$base/staging/runner.tar.gz"
  head -c 23000001 >"$payload"
  [ "$(wc -c <"$payload")" -le 23000000 ]
  {
    IFS= read -r encoded
    [ "${#encoded}" -le 2732 ]
    printf '%s' "$encoded" | base64 -d >"$signature"
    base64 -d >"$archive"
  } <"$payload"
  rm "$payload"
  [ "$(wc -c <"$archive")" -le 16777216 ]
  if ! ssh-keygen -Y verify -f "$signers" -I hivra-runtime \
      -n hivra-workspace-runner@hivra.space -s "$signature" <"$archive" >/dev/null 2>&1; then
    printf '%s\n' '{"error":"invalid_signature"}'
    exit 0
  fi
  rm "$signature"
  digest=$(sha256sum "$archive" | cut -d ' ' -f 1)
  extract_runtime
  # The publisher can replace code within the existing service sandbox.
  # Service configuration and the root control program require owner access.
  if ! cmp -s "$base/staging/hivra-workspace-runner.service" "$unit"; then
    printf '%s\n' '{"error":"service_changed"}'
    exit 0
  fi
  if cmp -s "$base/staging/BUILD-METADATA.txt" "$base/current/BUILD-METADATA.txt" &&
     cmp -s "$base/staging/bin/hivra-workspace-runner" "$base/current/bin/hivra-workspace-runner" &&
     cmp -s "$base/staging/bin/libhivra_ffi.so" "$base/current/bin/libhivra_ffi.so"; then
    systemctl start hivra-workspace-runner.service
    discard_rollback
  else
    activate_runtime 0
  fi
  printf '{"runtime_sha256":"%s"}\n' "$digest"
}
''';

  static const _startWorkspace = r'''
finish_start() {
  result=$?
  rm -rf "$start_stage" || result=1
  if [ "$restart" = 1 ]; then
    if has_assignment; then
      systemctl start hivra-workspace-runner.service || result=1
    else
      systemctl disable hivra-workspace-runner.service >/dev/null 2>&1 ||
        result=1
    fi
  fi
  exit "$result"
}
start_workspace() {
  executor=$1
  owner=$2
  plugin=$3
  binary="$base/current/bin/hivra-workspace-runner"
  start_stage=/run/hivra-workspace-start
  [ ! -L "$start_stage" ]
  [ ! -L "$data" ]
  rm -rf "$start_stage"
  mkdir -m 711 "$start_stage"
  restart=0
  if [ -f "$pending" ]; then restart=1; fi
  trap finish_start EXIT
  trap 'exit 1' HUP INT TERM
  rm -f "$base/.start.payload"
  payload="$start_stage/payload"
  head -c 8388609 >"$payload"
  [ "$(wc -c <"$payload")" -le 8388608 ]
  if [ ! -d "$data" ]; then
    install -d -m 700 -o hivra-workspace -g hivra-workspace "$data"
  fi
  install -d -m 700 -o hivra-workspace -g hivra-workspace "$start_stage/check"
  if ! runuser -u hivra-workspace -- env TMPDIR="$start_stage/check" \
    HIVRA_WORKSPACE_EXECUTOR_ID="$executor" HIVRA_WORKSPACE_CONTROLLER_OWNER="$owner" \
    HIVRA_WORKSPACE_CONTROLLER_PLUGIN="$plugin" "$binary" check-setup "$data" <"$payload" >/dev/null; then
    printf '%s\n' '{"error":"start_rejected"}'
    return
  fi
  if ! systemctl is-enabled --quiet hivra-workspace-runner.service; then
    systemctl enable hivra-workspace-runner.service >/dev/null 2>&1
  fi
  restart=1
  systemctl stop hivra-workspace-runner.service
  runuser -u hivra-workspace -- env HIVRA_WORKSPACE_EXECUTOR_ID="$executor" \
    HIVRA_WORKSPACE_CONTROLLER_OWNER="$owner" HIVRA_WORKSPACE_CONTROLLER_PLUGIN="$plugin" \
    "$binary" setup "$data" <"$payload"
}
''';

  static const _revokeWorkspaceKey = r'''
workspace_key_lines() {
  awk -v id="$1" -v match_key="$2" '
    {
      prefix = "restrict,command=\"/opt/hivra-workspace/control " id
      suffix = substr($0, length(prefix) + 1)
      legacy = index(suffix, "\" ssh-ed25519 ") == 1
      scoped = suffix ~ /^ [a-f0-9]+ [a-z][a-z0-9.-]*" ssh-ed25519 /
      managed = index($0, prefix) == 1 && (legacy || scoped) && $NF == "hivra-workspace-" id
      if (managed == match_key) print
    }
  ' /root/.ssh/authorized_keys
}
revoke_workspace_key() (
  keys=/root/.ssh/authorized_keys
  [ ! -L /root/.ssh ] && [ ! -L "$keys" ] || exit 1
  [ -f "$keys" ] || exit 0
  next=$(mktemp /root/.ssh/.hivra-revoke.XXXXXX)
  trap 'rm -f "$next"' EXIT
  trap 'exit 1' HUP INT TERM
  workspace_key_lines "$1" 0 >"$next"
  if ! cmp -s "$keys" "$next"; then mv -f "$next" "$keys"; fi
)
''';

  static const _controlScript = '''
#!/bin/sh
set -eu
umask 077
$_runtimePaths
$_runtimeActivation
$_signedRuntimeUpdate
$_startWorkspace
$_revokeWorkspaceKey
[ "\$#" = 1 ] || [ "\$#" = 3 ]
case "\$1" in *[!0-9a-f]*|'') exit 64 ;; esac
[ "\${#1}" = 64 ]
case "\${SSH_ORIGINAL_COMMAND:-}" in
  setup|setup-checked|uninstall|finish-uninstall|update-runtime)
    exec 9>/opt/hivra-workspace/install.lock
    flock -n 9
    ;;
esac
case "\${SSH_ORIGINAL_COMMAND:-}" in
  task)
    [ "\$#" = 3 ]
    workspace_key_lines "\$1" 1 | grep -q .
    exec runuser -u hivra-workspace -- env HIVRA_WORKSPACE_CONTROLLER_OWNER="\$2" HIVRA_WORKSPACE_CONTROLLER_PLUGIN="\$3" /opt/hivra-workspace/current/bin/hivra-workspace-runner task /var/lib/hivra-workspace
    ;;
  request)
    exec runuser -u hivra-workspace -- env HIVRA_WORKSPACE_EXECUTOR_ID="\$1" HIVRA_WORKSPACE_CONTROLLER_OWNER="\${2-}" HIVRA_WORKSPACE_CONTROLLER_PLUGIN="\${3-}" /opt/hivra-workspace/current/bin/hivra-workspace-runner request /var/lib/hivra-workspace ;;
  setup|setup-checked)
    # A connection authenticated before revocation cannot start a new run.
    workspace_key_lines "\$1" 1 | grep -q .
    start_workspace "\$1" "\${2-}" "\${3-}"
    ;;
  update-runtime)
    update_runtime "\$1"
    ;;
  uninstall)
    receipt="\$base/uninstall.json"
    next="\$base/uninstall.next"
    binding="\$data/runner.json"
    [ ! -L "\$data" ] && [ ! -L "\$binding" ] && [ ! -L "\$next" ] && [ ! -L "\$receipt" ]
    if [ -f "\$binding" ]; then
      grep -Fq '"executor_id":"'"\$1"'"' "\$binding"
      runuser -u hivra-workspace -- env HIVRA_WORKSPACE_EXECUTOR_ID="\$1" HIVRA_WORKSPACE_COMMAND=forget \\
        "\$base/current/bin/hivra-workspace-runner" request "\$data" >"\$next"
    fi
    if [ -f "\$next" ]; then
      grep -Fq '"executor_id":"'"\$1"'"' "\$next"
      systemctl stop hivra-workspace-runner.service
      systemctl disable hivra-workspace-runner.service >/dev/null 2>&1
      rm -rf "\$data"
      mv "\$next" "\$receipt"
    fi
    grep -Fq '"executor_id":"'"\$1"'"' "\$receipt"
    cat "\$receipt"
    ;;
  finish-uninstall)
    [ ! -L "\$data" ] && [ ! -L "\$data/runner.json" ] && [ ! -e "\$pending" ]
    if [ -f "\$data/runner.json" ] &&
       grep -Fq '"executor_id":"'"\$1"'"' "\$data/runner.json"; then
      exit 1
    fi
    revoke_workspace_key "\$1"
    printf '%s\\n' '{"key_revoked":true}'
    ;;
  *) exit 64 ;;
esac
''';
}
