import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hivra_app/ffi/hivra_bindings.dart';
import 'package:hivra_app/models/plugin_contract_ids.dart';
import 'package:hivra_app/models/plugin_host_api_models.dart';
import 'package:hivra_app/models/wasm_plugin_models.dart';
import 'package:hivra_app/screens/plugin_workspace_screen.dart';
import 'package:hivra_app/screens/wasm_plugins_screen.dart';
import 'package:hivra_app/services/capsule_file_store.dart';
import 'package:hivra_app/services/capsule_chat_delivery_service.dart';
import 'package:hivra_app/services/capsule_contact_label_store.dart';
import 'package:hivra_app/services/capsule_passive_receive_coordinator.dart';
import 'package:hivra_app/services/capsule_scoped_secret_vault.dart';
import 'package:hivra_app/services/consensus_attestation_exchange_service.dart';
import 'package:hivra_app/services/manual_consensus_check_service.dart';
import 'package:hivra_app/services/plugin_capability_dispatcher.dart';
import 'package:hivra_app/services/plugin_host_api_service.dart';
import 'package:hivra_app/services/plugin_runtime_module_service.dart';
import 'package:hivra_app/services/plugin_workspace_remote_service.dart';
import 'package:hivra_app/services/plugin_workspace_runtime.dart';
import 'package:hivra_app/services/ui_event_log_service.dart';
import 'package:hivra_app/services/user_visible_data_directory_service.dart';
import 'package:hivra_app/services/wasm_plugin_registry_service.dart';
import 'package:hivra_app/services/wasm_plugin_runtime_service.dart';
import 'package:hivra_app/services/wasm_plugin_source_catalog_service.dart';

import '../bin/plugin_workspace_runner.dart';
import 'fixtures/plugin_icon_fixture.dart';
import 'fixtures/plugin_workspace_headless_probe.dart' show legacyVpsCheckpoint;

Future<void> _approveOwnerStart(WidgetTester tester) async {
  final password = find.byKey(const ValueKey('vps-start-owner-password'));
  final submit = find.byKey(const ValueKey('plugin-confirm-permissions'));
  expect(tester.widget<FilledButton>(submit).onPressed, isNull);
  await tester.enterText(password, 'test-owner-only');
  await tester.pumpAndSettle();
  await tester.ensureVisible(submit);
  await tester.tap(submit);
  await tester.pumpAndSettle();
}

void main() {
  test('owner recovery removes only the initiating Hivra SSH key', () async {
    final home = await Directory.systemTemp.createTemp('hivra-revoke-key-');
    addTearDown(() => home.delete(recursive: true));
    final oldId = 'c' * 64;
    final newId = 'd' * 64;
    final keys = File('${home.path}/authorized_keys');
    final removed =
        'restrict,command="/opt/hivra-workspace/control $oldId" '
        'ssh-ed25519 to-remove hivra-workspace-$oldId\n';
    final retained =
        'ssh-ed25519 other-admin-key hivra-workspace-$oldId\n'
        'restrict,command="/opt/hivra-workspace/control $newId" '
        'ssh-ed25519 keep-phone hivra-workspace-$newId\n';
    await keys.writeAsString(removed + retained);
    final flock = File('${home.path}/flock');
    await flock.writeAsString('#!/bin/sh\nexit 0\n');
    expect((await Process.run('chmod', ['700', flock.path])).exitCode, 0);
    final binding = {
      'owner': 'a' * 64,
      'plugin_id': 'example.workspace',
      'package_id': 'active-package',
      'package_digest': 'b' * 64,
      'executor_id': oldId,
    };
    var statusCalls = 0;
    Future<Map<String, dynamic>> apply(
      VpsRunOperation operation, [
      Map<String, dynamic>? observed,
    ]) => PluginWorkspaceRemoteService.currentRunFromOwnerChannel(
      {'plugin_id': 'example.workspace', 'executor_id': newId},
      operation: operation,
      observed: observed,
      execute: (command, input) async {
        if (input.isNotEmpty) {
          expect((jsonDecode(utf8.decode(input)) as Map)['command'], 'status');
          statusCalls++;
          return jsonEncode({
            'ok': true,
            'result': {
              'binding': binding,
              'runner': {'state': 'running', 'started_at_ms': 100},
              'view': {
                'execution': {'running': true, 'revision': 1},
              },
            },
          });
        }
        if (!command.contains('authorized_keys')) return jsonEncode(binding);
        final local = command
            .replaceAll('/root/.ssh', home.path)
            .replaceAll(
              '/opt/hivra-workspace/install.lock',
              '${home.path}/lock',
            );
        final result = await Process.run(
          '/bin/sh',
          ['-c', local],
          environment: {'PATH': '${home.path}:${Platform.environment['PATH']}'},
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
        return result.stdout as String;
      },
    );
    final state = await apply(VpsRunOperation.view);
    expect(await keys.readAsString(), removed + retained);
    final observed = await apply(VpsRunOperation.revokeDevice, state);
    expect(await keys.readAsString(), retained);
    expect(observed['state'], 'running');
    expect(observed['device_revoked'], isTrue);
    expect(statusCalls, 2);
  });

  test(
    'an enrolled second device can stop the same VPS assignment across restart',
    () async {
      final source = await Fixture.create();
      addTearDown(source.close);
      final server = await Fixture.create(headless: true);
      addTearDown(server.close);
      expect(
        (await Process.run('chmod', ['700', server.home.path])).exitCode,
        0,
      );
      final local = source.runtime();
      final checkpoint = await local.setWorkspaceExecution(
        record: source.registry.record,
        enabled: true,
        expiresAtMs:
            DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
        approvedScope: source.schedule,
        credentialBindings: const {
          'default': {'token': 'ref-token'},
        },
        releaseToExecutorId: 'e' * 64,
      );
      final runtime = server.runtime(
        executionHost: 'vps',
        executionIdentity: 'e' * 64,
      );
      final record = server.registry.record;
      await runtime.adoptWorkspaceFromLocal(
        record: record,
        checkpoint: checkpoint,
      );
      final binding = {
        'owner': server.owner,
        'plugin_id': record.pluginId,
        'package_id': record.id,
        'package_digest': server.registry.digest,
        'executor_id': 'e' * 64,
      };
      final config = File('${server.home.path}/runner.json');
      await config.writeAsString(jsonEncode(binding));
      expect((await Process.run('chmod', ['600', config.path])).exitCode, 0);
      final ownerChannel = WorkspaceRunner(
        root: server.home,
        runtime: runtime,
        registry: server.registry,
        binding: binding,
      );
      await ownerChannel.start();
      addTearDown(ownerChannel.close);
      await expectLater(
        WorkspaceRunner.controlTask(
          server.home,
          {'command': 'binding'},
          owner: 'f' * 64,
          plugin: record.pluginId,
        ),
        throwsStateError,
      );
      final normal = await ownerChannel.dispatch({
        ...binding,
        'owner': server.owner,
        'executor_id': 'f' * 64,
        'command': 'status',
      });
      expect(normal['view'], isNull);
      final before = await runtime.readWorkspaceExecution(record);
      final calls = <String>[];
      var renewBeforeStop = false;
      var disconnected = false;
      final renewedExpiry = (before!['expires_at_ms'] as int) + 3600000;
      final phone = await Fixture.create();
      addTearDown(() => phone.home.delete(recursive: true));
      final phoneDir = await phone.files.capsuleDirForHex(phone.owner);
      await phone.files.writePluginState(
        phoneDir,
        record.pluginId!,
        PluginWorkspaceRemoteService.connectionFile,
        jsonEncode({
          ...binding,
          'executor_id': 'f' * 64,
          'package_id': null,
          'package_digest': null,
          'host': 'server.example',
          'port': 22,
          'fingerprint': 'SHA256:${'A' * 43}',
          'selected': true,
        }),
      );
      final ports = UnusedWorkspacePorts();
      final remote = PluginWorkspaceRemoteService(
        files: phone.files,
        vault: ports,
        registry: phone.registry,
        requestTransport: (connection, command, bytes) async {
          expect(connection['executor_id'], 'f' * 64);
          expect(command, 'task');
          if (disconnected) throw const SocketException('VPS is unavailable');
          final request =
              jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
          if (request['command'] != 'binding') {
            calls.add(request['command'] as String);
          }
          if (renewBeforeStop && request['command'] == 'execution') {
            renewBeforeStop = false;
            expect(request['expected_revision'], before['revision']);
            await runtime.setWorkspaceExecution(
              record: record,
              enabled: true,
              expiresAtMs: renewedExpiry,
              expectedRevision: before['revision'] as int,
              approvedScope: server.schedule,
            );
          }
          return jsonEncode(
            await WorkspaceRunner.controlTask(
              server.home,
              request,
              owner: server.owner,
              plugin: record.pluginId,
            ),
          );
        },
      );
      final controller = PluginRuntimeModule(
        registry: phone.registry,
        sourceCatalog: const WasmPluginSourceCatalogService(),
        pluginHostApi: phone.runtime().pluginHostApi,
        uiLog: ports,
        fileStore: phone.files,
        secretVault: ports,
        readActiveCapsuleRootHex: () => phone.owner,
        workspaceRemote: remote,
      );
      Future<Map<String, dynamic>> open() => controller.runWorkspaceAction(
        record: record,
        action: 'open',
        readOnly: true,
      );
      Future<Map<String, dynamic>> operation(
        VpsRunOperation action, [
        Map<String, dynamic>? observed,
      ]) async {
        if (action == VpsRunOperation.view) {
          return (await open())['current_vps_run'] as Map<String, dynamic>;
        }
        return controller.manageWorkspaceVps(
          record: record,
          password: '',
          operation: action,
          observed: observed,
        );
      }

      final workspace = await open();
      expect(workspace['host_connection']['target'], 'vps');
      expect(workspace['actions'], isEmpty);
      expect(phone.actions, ['open']);
      expect(workspace['host_connection']['assignment'], {
        'handoff_id': before['handoff_id'],
        'revision': before['revision'],
        'fingerprint': 'SHA256:${'A' * 43}',
      });
      expect(
        await controller.readWorkspaceExecution(record, enforceHost: false),
        isNull,
      );
      final observed = workspace['current_vps_run'] as Map<String, dynamic>;
      expect(calls, ['status']);
      expect(observed['state'], 'running');
      expect(observed['expires_at_ms'], before['expires_at_ms']);
      expect(await runtime.readWorkspaceExecution(record), before);
      expect(server.sends, 0);
      disconnected = true;
      final saved = await open();
      expect(saved['host_connection']['health'], 'unavailable');
      expect(saved['current_vps_run']['token'], observed['token']);
      expect(saved['current_vps_run']['can_stop'], isFalse);
      disconnected = false;

      await expectLater(
        operation(VpsRunOperation.stop, {
          ...observed,
          'token': {...observed['token'] as Map, 'revision': -1},
        }),
        throwsStateError,
      );
      expect(calls, ['status', 'status']);
      renewBeforeStop = true;
      await expectLater(
        operation(VpsRunOperation.stop, observed),
        throwsStateError,
      );
      expect(calls, ['status', 'status', 'status', 'execution']);
      final renewed = (await runtime.readWorkspaceExecution(record))!;
      expect(renewed['handoff_id'], before['handoff_id']);
      expect(renewed['revision'], (before['revision'] as int) + 1);
      expect(renewed['enabled'], isTrue);
      expect(renewed['revoked'], isFalse);

      server.onInvoke = (action) async {
        if (action == 'open') throw StateError('Package view unavailable');
      };
      final degraded = await operation(VpsRunOperation.view);
      expect(degraded['can_stop'], isTrue);
      expect(degraded['observation_error'], isNotNull);
      expect(degraded['token']['handoff_id'], observed['token']['handoff_id']);
      expect(degraded['token']['revision'], renewed['revision']);
      calls.clear();
      final observations = server.actions.length;
      final stopped = await operation(VpsRunOperation.stop, degraded);
      expect(calls, ['status', 'execution']);
      expect(server.actions.skip(observations), ['open']);
      expect(stopped['state'], 'idle');
      final grant = await runtime.readWorkspaceExecution(record);
      expect(grant?['revoked'], isTrue);
      expect(grant?['expires_at_ms'], renewedExpiry);
      disconnected = true;
      final savedStop = await operation(VpsRunOperation.view);
      expect(savedStop['state'], 'idle');
      expect(savedStop['token'], stopped['token']);
      disconnected = false;
      await ownerChannel.close();
      final restarted = WorkspaceRunner(
        root: server.home,
        runtime: server.runtime(
          executionHost: 'vps',
          executionIdentity: 'e' * 64,
        ),
        registry: server.registry,
        binding: binding,
      );
      await restarted.start();
      addTearDown(restarted.close);
      final afterRestart = await operation(VpsRunOperation.view);
      expect(afterRestart['state'], 'idle');
      expect(
        afterRestart['token']['handoff_id'],
        observed['token']['handoff_id'],
      );
      expect(afterRestart['token']['revision'], grant?['revision']);
      expect(server.sends, 0);
    },
  );

  for (final failure in ['unsent', 'rejected', 'unacknowledged']) {
    test(
      'VPS Start recovery preserves the expected handoff when $failure',
      () async {
        final source = await Fixture.create();
        addTearDown(source.close);
        final server = await Fixture.create();
        addTearDown(server.close);
        final record = source.registry.record;
        final bytes = utf8.encode('synthetic package transport');
        final package = File('${source.home.path}/package.zip');
        await package.writeAsBytes(bytes);
        source.registry.packagePath = package.path;
        source.registry.digest = sha256.convert(bytes).toString();
        server.registry.digest = source.registry.digest;
        final executor = 'e' * 64;
        final local = source.runtime();
        await source.enable();
        final checkpoint = await legacyVpsCheckpoint(
          files: source.files,
          owner: source.owner,
          record: record,
          executorId: executor,
        );
        final vps = server.runtime(
          executionHost: 'vps',
          executionIdentity: executor,
        );
        await vps.adoptWorkspaceFromLocal(
          record: record,
          checkpoint: checkpoint,
        );
        final binding = {
          'owner': source.owner,
          'plugin_id': record.pluginId,
          'executor_id': executor,
          'package_id': record.id,
          'package_digest': source.registry.digest,
        };
        final dir = await source.files.capsuleDirForHex(source.owner);
        await source.files.writePluginState(
          dir,
          record.pluginId!,
          PluginWorkspaceRemoteService.connectionFile,
          jsonEncode({
            ...binding,
            'host': 'server.example',
            'port': 22,
            'fingerprint': 'SHA256:${'A' * 43}',
            'selected': true,
          }),
        );
        final runner = WorkspaceRunner(
          root: server.home,
          runtime: vps,
          registry: server.registry,
          binding: binding,
        );
        final before = await local.readWorkspaceExecution(
          record,
          enforceHost: false,
        );
        final previous = await vps.readWorkspaceExecution(record);
        // A fresh installation started at one. Capsule history remains intact.
        await source.changeGrant((g) => g['revision'] = 133);
        final history = await local.readWorkspaceExecution(
          record,
          enforceHost: false,
        );
        final ports = UnusedWorkspacePorts();
        if (failure == 'unsent') {
          ports.beforeResolve =
              () async => throw StateError('Test vault unavailable');
        }
        String? sentHandoff;
        late final PluginRuntimeModule module;
        Map<String, dynamic>? observed;
        Future<Map<String, dynamic>> start() => module.setWorkspaceExecution(
          record: record,
          enabled: true,
          expiresAtMs:
              DateTime.now()
                  .add(const Duration(hours: 2))
                  .millisecondsSinceEpoch,
          observedAssignment: observed,
          approvedScope: {...source.schedule, 'start_action': 'prepare'},
        );
        final remote = PluginWorkspaceRemoteService(
          files: source.files,
          vault: ports,
          registry: source.registry,
          requestTransport: (_, command, payload) async {
            final request =
                jsonDecode(utf8.decode(payload)) as Map<String, dynamic>;
            if (command == 'setup-checked') {
              sentHandoff =
                  request['checkpoint']['execution']['handoff_id'] as String;
              expect(sentHandoff, isNot(before!['handoff_id']));
              expect(request['expected_assignment'], {
                'handoff_id': previous!['handoff_id'],
                'revision': previous['revision'],
              });
              if (failure == 'unacknowledged') {
                throw StateError('Test acknowledgement lost');
              }
              await expectLater(start(), throwsStateError);
              return jsonEncode({'error': 'start_rejected'});
            }
            return jsonEncode({
              'ok': true,
              'result': await runner.dispatch(request),
            });
          },
        );
        module = PluginRuntimeModule(
          registry: source.registry,
          sourceCatalog: const WasmPluginSourceCatalogService(),
          pluginHostApi: local.pluginHostApi,
          uiLog: ports,
          fileStore: source.files,
          secretVault: ports,
          readActiveCapsuleRootHex: () => source.owner,
          workspaceRemote: remote,
        );
        final view = await module.runWorkspaceAction(
          record: record,
          action: 'open',
        );
        observed = view['host_connection']['assignment'];
        expect(observed?['handoff_id'], previous!['handoff_id']);
        expect(observed?['revision'], lessThan(history!['revision'] as int));
        // A second controller reviewed the same revision on another handoff.
        final confirmed = observed;
        observed = {...confirmed!, 'handoff_id': 'a' * 64};
        await expectLater(start(), throwsStateError);
        expect(sentHandoff, isNull);
        observed = {
          ...confirmed,
          'revision': (confirmed['revision'] as int) + 1,
        };
        await expectLater(start(), throwsStateError);
        expect(sentHandoff, isNull);
        observed = confirmed;
        await expectLater(start(), switch (failure) {
          'unsent' => throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              'Test vault unavailable',
            ),
          ),
          'rejected' => throwsA(isA<VpsStartRejected>()),
          _ => throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              'Test acknowledgement lost',
            ),
          ),
        });
        expect(sentHandoff, failure == 'unsent' ? isNull : isNotNull);
        expect(await vps.readWorkspaceExecution(record), previous);
        if (failure == 'unacknowledged') {
          final retained = await local.readWorkspaceExecution(
            record,
            enforceHost: false,
          );
          expect(retained?['handoff_id'], sentHandoff);
          return;
        }
        expect(
          await local.readWorkspaceExecution(record, enforceHost: false),
          history,
        );
        final reopened = await module.runWorkspaceAction(
          record: record,
          action: 'open',
        );
        expect(reopened['host_connection']['health'], 'running');
        expect(reopened['execution']['running'], isTrue);
        await module.setWorkspaceExecution(
          record: record,
          enabled: false,
          expiresAtMs: null,
          revoke: true,
        );
        expect((await vps.readWorkspaceExecution(record))?['revoked'], isTrue);
        expect(server.sends, 0);
      },
    );
  }

  test(
    'runner startup completes a prepared Start before loading its binding',
    () async {
      final fixture = await Fixture.create();
      addTearDown(fixture.close);
      final root = await fixture.home.createTemp('runner-');
      expect((await Process.run('chmod', ['700', root.path])).exitCode, 0);
      final plugin = fixture.registry.record.pluginId!;
      final package = await _workspaceUpgradeArchive(
        fixture,
        plugin,
        '1.0.0',
        null,
      );
      final bytes = await package.readAsBytes();
      final binding = await WorkspaceRunner.setup(root, {
        'owner': fixture.owner,
        'plugin_id': plugin,
        'package_digest': sha256.convert(bytes).toString(),
        'executor_id': 'e' * 64,
        'package': base64Encode(bytes),
        'credentials': null,
      });
      final pending = File('${root.path}/$workspacePendingSetupPath');
      await pending.parent.create();
      final preparedBinding = await File(
        '${root.path}/runner.json',
      ).rename('${pending.parent.path}/runner.json');
      await pending.writeAsString(
        jsonEncode({'runner.json': await preparedBinding.length()}),
      );
      expect((await Process.run('chmod', ['600', pending.path])).exitCode, 0);

      final runner = WorkspaceRunner.installed(root);
      addTearDown(runner.close);
      await runner.start();
      expect(runner.binding, binding);
      expect(
        jsonDecode(await File('${root.path}/runner.json').readAsString()),
        binding,
      );
      expect(await pending.parent.exists(), isFalse);
      await runner.close();

      fixture.registry.digest = sha256.convert(bytes).toString();
      final request = await fixture.runtime().setWorkspaceExecution(
        record: fixture.registry.record,
        enabled: true,
        expiresAtMs:
            DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
        approvedScope: fixture.schedule,
        credentialBindings: const {
          'default': {'token': 'ref-token'},
        },
        releaseToExecutorId: 'e' * 64,
      );
      final start = {
        'owner': fixture.owner,
        'plugin_id': plugin,
        'package_digest': fixture.registry.digest,
        'executor_id': 'e' * 64,
        'package': base64Encode(bytes),
        'credentials': null,
        'checkpoint': request,
        'expected_assignment': null,
      };
      final accepted = await WorkspaceRunner.setup(root, start);
      final files = CapsuleFileStore(
        dirs: UserVisibleDataDirectoryService(runtimeRootOverride: root.path),
      );
      final capsule = await files.capsuleDirForHex(fixture.owner);
      Future<String?> persisted() =>
          files.readPluginState(capsule, plugin, 'workspace-execution.v1.json');
      final grant = await persisted();
      expect(grant, isNotNull);
      expect(await WorkspaceRunner.setup(root, start), accepted);
      await expectLater(
        WorkspaceRunner.setup(root, {
          ...start,
          'checkpoint': {
            ...request,
            'execution': {
              ...request['execution'] as Map,
              'handoff_id': '8' * 64,
            },
          },
        }),
        throwsStateError,
      );
      expect(await persisted(), grant);
    },
  );

  testWidgets('a saved phone capsule opens the current VPS run without Start', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(410, 840));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final serverCalls = <VpsRunOperation>[];
    var statusReads = 0;
    var disconnected = false;
    var running = true;
    const token = {'handoff_id': 'current run', 'revision': 1};
    Future<Map<String, dynamic>> open() async {
      statusReads++;
      return {
        ...presentation(),
        'current_vps_run': {
          'state': running ? 'running' : 'idle',
          'summary': 'ALGO-USDT / 1H / 3 USDT',
          'expires_at_ms': 1797177600000,
          'last_checked_at_ms': 1797141600000,
          'can_stop': running && !disconnected,
          'stale': disconnected,
          'token': token,
        },
        'host_connection': {
          'target': running ? 'vps' : 'local',
          'health': disconnected ? 'unavailable' : 'running',
          'selected': true,
          'saved': true,
          'host': 'isolated.example',
        },
      };
    }

    await tester.pumpWidget(
      MaterialApp(
        home: PluginWorkspaceScreen(
          capabilities: const ['workspace.schedule'],
          useOnline: () async {},
          connectVps:
              ({
                required host,
                required port,
                required password,
                required trustPeer,
                reinstall = false,
              }) async => fail('Viewing a run must not reconnect or install'),
          manageVps: (password, action, observed) async {
            expect(password, isEmpty);
            serverCalls.add(action);
            expect(action, VpsRunOperation.stop);
            expect(observed?['token'], token);
            expect(disconnected, isFalse);
            running = false;
            return {'state': 'idle'};
          },
          runWorkspaceAction: (action, _) async {
            expect(action, 'open');
            return open();
          },
          readWorkspaceStatus: open,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final stop = find.byKey(const ValueKey('workspace-stop-vps-run'));
    expect(find.byType(AlertDialog), findsNothing);
    expect(
      find.byKey(const ValueKey('workspace-current-vps-run')),
      findsNothing,
    );
    expect(find.text('Running on VPS'), findsOneWidget);
    expect(find.text('ALGO-USDT / 1H / 3 USDT'), findsOneWidget);
    expect(find.textContaining('Permission until'), findsOneWidget);
    expect(find.textContaining('Last cycle:'), findsOneWidget);
    expect(stop.hitTestable(), findsOneWidget);
    expect(serverCalls, isEmpty);
    expect(statusReads, 1);
    disconnected = true;
    await tester.pump(const Duration(seconds: 15));
    await tester.pumpAndSettle();
    expect(find.text('Stale data'), findsOneWidget);
    expect(find.text('ALGO-USDT / 1H / 3 USDT'), findsOneWidget);
    expect(tester.widget<OutlinedButton>(stop).onPressed, isNull);
    disconnected = false;
    await tester.pump(const Duration(seconds: 15));
    await tester.pumpAndSettle();
    expect(find.text('Stale data'), findsNothing);
    await tester.tap(stop);
    await tester.pumpAndSettle();
    expect(serverCalls, isEmpty);
    await tester.tap(find.widgetWithText(FilledButton, 'Stop automation'));
    await tester.pumpAndSettle();
    expect(find.text('No active VPS run'), findsOneWidget);
    expect(serverCalls, [VpsRunOperation.stop]);
    expect(stop, findsNothing);
  });

  for (final error in [
    const FormatException('PRIVATE_REGISTRY_CONTENT'),
    const FileSystemException('PRIVATE_REGISTRY_PATH'),
  ]) {
    for (final width in [360.0, 1200.0]) {
      testWidgets(
        'plugin inventory failure can retry without admission or data cleanup (${error.runtimeType}, width $width)',
        (tester) async {
          tester.view.physicalSize = Size(width, 900);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final f = (await tester.runAsync(Fixture.create))!;
          addTearDown(() => tester.runAsync(f.close));
          f.registry.loadError = error;
          final ports =
              UnusedWorkspacePorts()
                ..catalog = const WasmPluginSourceCatalog(
                  sourceId: 'source',
                  sourceName: 'Public source',
                  fetchedAtIso: '2026-11-11T00:00:00Z',
                  entries: [
                    WasmPluginSourceCatalogEntry(
                      id: 'other',
                      pluginId: 'other.application',
                      displayName: 'Another application',
                      version: '1.0.0',
                      downloadUrl: 'https://source.example/app.zip',
                      packageKind: 'zip',
                      sha256Hex: null,
                    ),
                  ],
                );
          var opened = 0;
          final module = PluginRuntimeModule(
            registry: f.registry,
            sourceCatalog: ports,
            pluginHostApi: f.runtime().pluginHostApi,
            uiLog: ports,
            fileStore: f.files,
            secretVault: ports,
            readActiveCapsuleRootHex: () => f.owner,
          );
          await tester.pumpWidget(
            MaterialApp(
              home: WasmPluginsScreen(
                module: module,
                onOpenWorkspacePressed:
                    (_) => () {
                      opened++;
                    },
              ),
            ),
          );
          await tester.pumpAndSettle(
            const Duration(milliseconds: 100),
            EnginePhase.sendSemanticsUpdate,
            const Duration(seconds: 1),
          );
          expect(tester.takeException(), isNull);
          expect(find.byType(CircularProgressIndicator), findsNothing);
          expect(find.text('0 installed'), findsNothing);
          expect(find.text('No plugin packages installed yet.'), findsNothing);
          expect(find.textContaining('PRIVATE_REGISTRY'), findsNothing);
          expect(ports.logs.join(), isNot(contains('PRIVATE_REGISTRY')));
          final add = find.widgetWithText(FilledButton, 'Add package');
          expect(tester.widget<FilledButton>(add).onPressed, isNull);
          await tester.tap(find.text('Discover'));
          await tester.pumpAndSettle();
          final install = find.widgetWithText(FilledButton, 'Install');
          expect(tester.widget<FilledButton>(install).onPressed, isNull);
          await tester.tap(find.text('Installed'));
          await tester.pumpAndSettle();
          final retry = find.widgetWithText(
            OutlinedButton,
            'Retry loading plugins',
          );
          expect(retry, findsOneWidget);
          await tester.ensureVisible(retry);
          await tester.pumpAndSettle();
          await tester.tap(retry);
          await tester.pumpAndSettle();
          expect(retry, findsOneWidget);
          expect(find.byType(CircularProgressIndicator), findsNothing);
          f.registry.loadError = null;
          await tester.tap(retry);
          await tester.pumpAndSettle();
          expect(find.bySemanticsLabel(RegExp(r'1 installed')), findsOneWidget);
          expect(find.text(f.registry.record.displayName), findsOneWidget);
          expect(retry, findsNothing);
          final open = find.text(f.registry.record.displayName);
          await tester.ensureVisible(open);
          await tester.pumpAndSettle();
          await tester.tap(open);
          expect(opened, 1);
          expect(f.actions, isEmpty);
          expect(f.sends, 0);
          await tester.pumpWidget(const SizedBox());
        },
      );
    }
  }

  testWidgets(
    'installed launcher opens with a keyboard and refreshes its icon',
    (tester) async {
      final f = (await tester.runAsync(Fixture.create))!;
      addTearDown(() => tester.runAsync(f.close));
      final registry = WasmPluginRegistryService(
        dataDirs: UserVisibleDataDirectoryService(
          runtimeRootOverride: f.home.path,
        ),
      );
      const pluginId = 'example.icon-launcher';
      final firstPng = pluginIconFixture();
      final nextPng = pluginIconFixture(red: 32);
      final packages = <String, File>{};
      Future<void> prepare(String version, Uint8List? png) async {
        final file = File('${f.home.path}/launcher-$version.zip');
        final manifest = utf8.encode(
          jsonEncode({
            'schema': 'hivra.plugin.manifest',
            'version': 1,
            'release_version': version,
            'plugin_id': pluginId,
            'display_name': 'Launcher demo',
            if (png != null) 'icon_path': 'plugin/icon.png',
            'contract': {'kind': pluginWorkspaceContractKind},
            'runtime': {
              'abi': 'hivra_host_abi_v2',
              'entry_export': 'hivra_evaluate_v1',
              'module_path': 'plugin/module.wasm',
            },
            'capabilities': ['workspace.render', 'workspace.continue'],
          }),
        );
        final archive =
            Archive()
              ..addFile(
                ArchiveFile('plugin/manifest.json', manifest.length, manifest),
              )
              ..addFile(
                ArchiveFile('plugin/module.wasm', 8, [
                  0,
                  97,
                  115,
                  109,
                  1,
                  0,
                  0,
                  0,
                ]),
              );
        if (png != null) {
          archive.addFile(ArchiveFile('plugin/icon.png', png.length, png));
        }
        await file.writeAsBytes(ZipEncoder().encode(archive)!);
        packages[version] = file;
      }

      await tester.runAsync(() async {
        await prepare('1.0.0', null);
        await prepare('1.1.0', firstPng);
        await prepare('1.2.0', nextPng);
        await registry.installPluginFromFile(packages['1.0.0']!);
      });
      final ports = UnusedWorkspacePorts();
      ports.catalog = WasmPluginSourceCatalog(
        sourceId: 'fixture',
        sourceName: 'Fixture catalog',
        fetchedAtIso: '2026-11-11T00:00:00Z',
        entries: [
          for (final version in ['1.1.0', '1.2.0'])
            WasmPluginSourceCatalogEntry(
              id: version,
              pluginId: pluginId,
              displayName: 'Launcher demo $version',
              version: version,
              downloadUrl: 'https://source.example/launcher-$version.zip',
              packageKind: 'zip',
              sha256Hex: null,
            ),
        ],
      );
      final opened = <String?>[];
      final module = PluginRuntimeModule(
        registry: registry,
        sourceCatalog: ports,
        pluginHostApi: f.runtime().pluginHostApi,
        uiLog: ports,
        fileStore: f.files,
        secretVault: ports,
        readActiveCapsuleRootHex: () => f.owner,
      );
      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            home: WasmPluginsScreen(
              module: module,
              onOpenWorkspacePressed:
                  (record) => () => opened.add(record.pluginVersion),
            ),
          ),
        );
        await registry.loadPlugins();
      });
      await tester.pumpAndSettle();
      final launcher = find.text('Launcher demo');
      expect(launcher, findsOneWidget);
      expect(find.byIcon(Icons.archive_rounded), findsOneWidget);
      expect(find.byType(Image), findsNothing);
      expect(opened, isEmpty);

      await tester.tap(find.byTooltip('Advanced tools'));
      await tester.pumpAndSettle();
      expect(find.text('Boundary Rules'), findsOneWidget);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();

      for (
        var i = 0;
        i < 6 && !Focus.of(tester.element(launcher)).hasFocus;
        i++
      ) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
      }
      expect(Focus.of(tester.element(launcher)).hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(opened, ['1.0.0']);

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('Technical details'), findsOneWidget);
      await tester.tap(find.text('Technical details'));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text(pluginId),
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Manage Launcher demo'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remove plugin'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(launcher, findsOneWidget);

      for (final (version, png) in [('1.1.0', firstPng), ('1.2.0', nextPng)]) {
        expect(find.text('Installed'), findsOneWidget);
        await tester.tap(find.text('Discover'));
        await tester.pumpAndSettle();
        final catalogEntry = find.text('Launcher demo $version');
        await tester.ensureVisible(catalogEntry);
        await tester.pumpAndSettle();
        final card = find.byWidget(
          tester
              .element(catalogEntry)
              .findAncestorWidgetOfExactType<Container>()!,
        );
        final install = find.descendant(
          of: card,
          matching: find.text('Install'),
        );
        final installed = Completer<WasmPluginRecord>();
        ports.onInstallPackage = (entry) {
          installed.complete(
            registry.installPluginFromFile(packages[entry.version]!),
          );
          return installed.future;
        };
        await tester.ensureVisible(install);
        await tester.runAsync(() async {
          await tester.tap(install);
          final record = await installed.future.timeout(
            const Duration(seconds: 5),
          );
          expect(record.pluginVersion, version);
        });
        final icon = find.byType(Image);
        for (var attempt = 0; attempt < 80; attempt++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (icon.evaluate().isNotEmpty &&
              listEquals(
                (tester.widget<Image>(icon).image as MemoryImage).bytes,
                png,
              )) {
            break;
          }
        }
        expect(icon, findsOneWidget);
        expect(tester.getSize(icon), const Size(80, 80));
        expect(
          (tester.widget<Image>(icon).image as MemoryImage).bytes,
          orderedEquals(png),
        );
        expect(find.byIcon(Icons.archive_rounded), findsNothing);
        await tester.ensureVisible(launcher);
        await tester.pumpAndSettle();
        ScaffoldMessenger.of(tester.element(launcher)).removeCurrentSnackBar();
        await tester.pumpAndSettle();
      }
      expect(opened, ['1.0.0']);
      expect(f.actions, isEmpty);
      expect(f.sends, 0);
      await tester.pumpWidget(const SizedBox());
    },
  );

  Future<void> upgradeBeforeStart(
    bool fromFile,
    void Function(Map<String, dynamic>) opened,
  ) {
    return HttpOverrides.runZoned(
      () async {
        final f = await Fixture.create();
        addTearDown(f.close);
        final fixtures = Platform.environment['HIVRA_JACK_UPGRADE_FIXTURES'];
        final oldVersion =
            Platform.environment['HIVRA_JACK_UPGRADE_FROM'] ?? '0.2.7';
        final newVersion =
            Platform.environment['HIVRA_JACK_UPGRADE_TO'] ?? '0.2.9';
        final product = newVersion.startsWith('0.3.');
        final plugin =
            fixtures == null
                ? 'hivra.contract.upgrade-fixture.v1'
                : 'hivra.contract.jack-ventura.v1';
        final dirs = UserVisibleDataDirectoryService(homeOverride: f.home.path);
        final registry = WasmPluginRegistryService(dataDirs: dirs);
        final source = WasmPluginSourceCatalogService(
          registry: registry,
          dataDirs: dirs,
        );
        final wasm = WasmPluginRuntimeService(
          invokeJson: HivraBindings.invokeInstalledWasmJson,
        );
        if (fixtures != null) {
          final previousDirectory = Directory.current;
          Directory.current = fixtures;
          addTearDown(() => Directory.current = previousDirectory);
        }
        const start = {
          'id': 'start',
          'label': 'Start workflow',
          'host': 'workspace.start',
        };
        final executorId = 'e' * 64;
        f.requestOnOpen = true;
        f.newSchema = true;
        final hybrid = fixtures == null || oldVersion.contains('hybrid');
        final oldSettings = {
          'symbol': 'ENA-USDT',
          'timeframes': hybrid ? '5m' : '1m',
          if (hybrid) 'zone_timeframe': '1m',
          if (hybrid) 'entry_mode': 'First Sweep (Market + 2 limits)',
          'entry_margin': 2.0,
          'stop_percent': 20.0,
          'detection_length': 3,
          'margin': 6.9,
        };
        final assignedSettings = {
          'symbol': 'THETA-USDT',
          if (hybrid) 'zone_timeframe': '5m' else 'timeframes': '5m',
          if (hybrid)
            'entry_mode': 'Hybrid (1 + 2 limits)'
          else
            'stop_percent': 20.0,
          'entry_margin': 1.0,
          'detection_length': 7,
          'margin': 6.9,
          if (fixtures == null) 'removed_field': 'not part of the new form',
          if (fixtures == null) 'changed_type': 'legacy text',
        };
        final host =
            fixtures == null
                ? f
                    .runtime(
                      runtimeRegistry: registry,
                      workspaceFields: [
                        for (final entry in oldSettings.entries.where(
                          (e) =>
                              !{'stop_percent', 'timeframes'}.contains(e.key),
                        ))
                          {
                            'id': entry.key,
                            'label': entry.key,
                            'type': switch (entry.value) {
                              int() => 'integer',
                              num() => 'number',
                              _ => 'choice',
                            },
                            if (entry.value is String)
                              'source': {'action': 'choices'},
                            'value': entry.value,
                          },
                        {
                          'id': 'changed_type',
                          'label': 'Changed',
                          'type': 'integer',
                          'value': 4,
                        },
                      ],
                      workspaceActions: [
                        start,
                        {'id': 'run', 'label': 'Run workflow'},
                      ],
                    )
                    .pluginHostApi
                : PluginHostApiService(
                  handlers: [],
                  resolveRuntimeBinding: registry.resolveRuntimeBinding,
                  resolveRuntimeInvoke:
                      (request, binding) =>
                          wasm.invoke(request: request, binding: binding),
                );
        final oldArchive = await _workspaceUpgradeArchive(
          f,
          plugin,
          oldVersion,
          fixtures,
        );
        final newArchive = await _workspaceUpgradeArchive(
          f,
          plugin,
          newVersion,
          fixtures,
        );
        final newDigest =
            sha256.convert(await newArchive.readAsBytes()).toString();
        final old = await registry.installPluginFromFile(oldArchive);
        expect(old.pluginVersion, oldVersion);
        final directory = await f.files.capsuleDirForHex(f.owner, create: true);
        var newSettings = <String, dynamic>{...assignedSettings};
        final workspace = jsonEncode({
          'version': 2,
          'new_entries': true,
          'intents': {},
          'engine': {
            'version': 1,
            'settings': oldSettings,
            'frames': [],
            'complete': false,
            'account': {
              'symbol': oldSettings['symbol'],
              'endpoint': 'LIVE',
              'account_id': 'a' * 64,
              'account_label': 'Synthetic account',
              'available_margin': 10.0,
              'long_leverage': 10,
              'short_leverage': 10,
              'price_precision': 6,
              'quantity_precision': 0,
              'min_quantity': 1.0,
              'min_notional': 1.0,
              'observed_at_ms': DateTime.now().millisecondsSinceEpoch,
            },
          },
        });
        const executionFile = 'workspace-execution.v1.json';
        const workspaceFile = 'workspace.v1.json';
        const connectionFile = PluginWorkspaceRemoteService.connectionFile;
        Future<String?> readState(String file) =>
            f.files.readPluginState(directory, plugin, file);
        await f.files.writePluginState(
          directory,
          plugin,
          workspaceFile,
          workspace,
        );
        final local = PluginWorkspaceRuntime(
          registry: registry,
          pluginHostApi: host,
          fileStore: f.files,
          readActiveCapsuleRootHex: () => f.owner,
          scheduleTimers: false,
        );
        final oldView = await local.runWorkspaceAction(
          record: old,
          action: 'open',
          readOnly: true,
        );
        Map<String, dynamic> startScope(Map<String, dynamic> view) => {
          ...view['schedule'] as Map,
          'start_action':
              (view['actions'] as List).singleWhere(
                (a) => a['host'] == 'workspace.start',
              )['id'],
        };
        Map<String, Map<String, String>> references(
          Map<String, dynamic> scope,
        ) => {
          for (final alias in (scope['access']['credentials'] as Map).entries)
            alias.key: {
              for (final field in alias.value as List)
                field['id']: 'test-${field['id']}',
            },
        };
        final oldScope = startScope(oldView);
        final oldReferences = references(oldScope);
        final checkpoint = await local.setWorkspaceExecution(
          record: old,
          enabled: true,
          expiresAtMs: null,
          approvedScope: oldScope,
          credentialBindings: oldReferences,
          releaseToExecutorId: executorId,
          settings: assignedSettings,
        );
        final oldBinding = <String, dynamic>{
          'owner': f.owner,
          'plugin_id': plugin,
          'executor_id': executorId,
          'package_digest': checkpoint['package_digest'],
        };
        final isolatedRunner = await f.home.createTemp('runner-');
        expect(
          (await Process.run('chmod', ['700', isolatedRunner.path])).exitCode,
          0,
        );
        final runnerRegistry = WasmPluginRegistryService(
          dataDirs: UserVisibleDataDirectoryService(
            runtimeRootOverride: isolatedRunner.path,
          ),
        );
        final ports = UnusedWorkspacePorts();
        var binding = {...oldBinding, 'package_id': 'server-package-027'};
        Map<String, dynamic>? runnerGrant;
        var dropSetupReply = true;
        await f.files.writePluginState(
          directory,
          plugin,
          connectionFile,
          jsonEncode({
            ...binding,
            'host': 'runner.invalid',
            'port': 22,
            'fingerprint': 'SHA256:${'A' * 43}',
            'selected': true,
          }),
        );
        Future<List<String?>> snapshot() => Future.wait([
          readState(executionFile),
          readState(workspaceFile),
          readState(connectionFile),
        ]);
        final before = await snapshot();
        final calls = <String>[];
        final catalogOrigin =
            fixtures == null ? f.origin : 'https://open-api.bingx.com';
        var catalogReads = 0;
        var reachable = false;
        var oldRunnerReachable = false;
        var wrongHandoff = false;
        var manualCustody = false;
        const completedAt = 1795968000000;
        final remote = PluginWorkspaceRemoteService(
          files: f.files,
          vault: ports,
          registry: registry,
          requestTransport: (_, command, payload) async {
            final body = Map<String, dynamic>.from(
              jsonDecode(utf8.decode(payload)) as Map,
            );
            final operation = command == 'request' ? body['command'] : command;
            calls.add(operation as String);
            expect(operation, isIn(['status', 'setup-checked', 'adopt']));
            if (oldRunnerReachable) {
              expect(operation, 'status');
              expect(body['owner'], f.owner);
              expect(body['executor_id'], executorId);
              expect(body['package_digest'], oldBinding['package_digest']);
              final handoff = checkpoint['execution']['handoff_id'];
              expect(body['handoff_id'], handoff);
              return jsonEncode({
                'ok': true,
                'result': {
                  'binding': binding,
                  'handoff_id': wrongHandoff ? 'a' * 64 : handoff,
                  'runner': {'state': 'running', 'execution_controls': 5},
                  'view': {
                    'summary': 'Previous assignment settings',
                    'details': 'Previous assignment evidence',
                    'fields': [
                      {
                        'id': 'symbol',
                        'label': 'Remote draft',
                        'type': 'text',
                        'value': 'DOGE-USDT',
                      },
                    ],
                    'execution': {
                      'active': true,
                      'enabled': true,
                      'running': true,
                      'revision': 100,
                      'access': oldScope['access'],
                      'credentials': oldReferences,
                      'last_checked_at_ms': completedAt,
                      'last_result': 'Previous assignment finished a cycle',
                    },
                  },
                },
              });
            }
            if (!reachable) {
              throw const SocketException('Isolated runner unavailable');
            }
            if (runnerGrant == null && operation == 'status') {
              final reply = await WorkspaceRunner.request(isolatedRunner, body);
              expect(reply['result']['runner']['state'], 'not_started');
              return jsonEncode(reply);
            }
            if (operation == 'setup-checked') {
              expect(body['package_digest'], newDigest);
              expect(body['checkpoint']['execution']['settings'], newSettings);
              expect(
                body['checkpoint']['execution']['handoff_id'],
                isNot(checkpoint['execution']['handoff_id']),
              );
              binding =
                  fixtures == null
                      ? {
                        ...oldBinding,
                        'package_digest': newDigest,
                        'package_id': 'server-package-029',
                      }
                      : await WorkspaceRunner.setup(isolatedRunner, body);
              runnerGrant = Map<String, dynamic>.from(
                body['checkpoint']['execution'] as Map,
              );
              if (dropSetupReply) {
                throw const SocketException(
                  'Setup acknowledged by runner only',
                );
              }
              return jsonEncode(binding);
            }
            final result =
                fixtures == null
                    ? {
                      'binding': binding,
                      if (body.containsKey('handoff_id'))
                        'handoff_id': runnerGrant!['handoff_id'],
                      'runner': {'state': 'running', 'execution_controls': 5},
                      'execution': {
                        'handoff_id': runnerGrant!['handoff_id'],
                        'revision': runnerGrant!['revision'],
                        'revoked': runnerGrant!['revoked'],
                      },
                      'view': {
                        ...presentation(),
                        'execution': {
                          'mode': 'vps',
                          'running': true,
                          'revision': runnerGrant!['revision'],
                        },
                      },
                    }
                    : await WorkspaceRunner(
                      root: isolatedRunner,
                      registry: runnerRegistry,
                      binding: binding,
                      runtime: WorkspaceRunner.runtimeFor(
                        isolatedRunner,
                        binding,
                        runnerRegistry,
                        scheduleTimers: false,
                      ),
                    ).dispatch(body);
            if (manualCustody && operation == 'status') {
              return jsonEncode({
                'ok': true,
                'result': {
                  ...result,
                  'view': {
                    ...result['view'] as Map,
                    'fields': [],
                    'actions': [
                      {'id': 'manual', 'label': 'Check manual close'},
                    ],
                    'execution': {
                      ...result['view']['execution'] as Map,
                      'active': false,
                      'enabled': false,
                      'running': false,
                      'revoked': true,
                    },
                  },
                },
              });
            }
            return jsonEncode({'ok': true, 'result': result});
          },
        );
        PluginRuntimeModule module() => PluginRuntimeModule(
          registry: registry,
          sourceCatalog: source,
          pluginHostApi: host,
          uiLog: ports,
          fileStore: f.files,
          secretVault: ports,
          readActiveCapsuleRootHex: () => f.owner,
          workspaceRemote: remote,
          capabilities: PluginCapabilityDispatcher(
            send: (method, uri, _, body) async {
              expect(method, 'GET');
              expect(uri.origin, catalogOrigin);
              expect(body, isNull);
              catalogReads++;
              return {
                'status': 200,
                'body': jsonEncode({
                  'code': 0,
                  'data': [
                    {
                      'symbol': newSettings['symbol'],
                      'status': 1,
                      'apiStateOpen': 'true',
                    },
                  ],
                }),
              };
            },
          ),
        );
        final catalogFile = await File(
          '${f.home.path}/catalog.json',
        ).writeAsString(
          jsonEncode({
            'schema': 'hivra.plugin.catalog',
            'version': 1,
            'source_id': 'fixture',
            'source_name': 'Isolated Discovery',
            'entries': [
              {
                'id': 'workspace',
                'plugin_id': plugin,
                'display_name': 'Workspace',
                'version': newVersion,
                'download_url': newArchive.uri.toString(),
                'package_kind': 'zip',
                'sha256_hex': newDigest,
              },
            ],
          }),
        );
        final updated =
            fromFile
                ? await module().installPluginFromFile(newArchive)
                : await module().installPluginFromSource(
                  (await source.fetchCatalogWithFallback(
                    localCatalogPathOverride: catalogFile.path,
                  )).entries.single,
                );
        expect((await registry.loadPlugins()).single.id, updated.id);
        expect(updated.pluginVersion, newVersion);
        expect(updated.id, isNot(old.id));
        final reopened = module();
        final offline = await reopened.runWorkspaceAction(
          record: updated,
          action: 'open',
        );
        expect(offline['host_connection']['health'], 'unavailable');
        expect(offline['execution']['running'], isNull);
        expect(calls, ['status']);
        calls.clear();
        oldRunnerReachable = true;
        final view = await module().runWorkspaceAction(
          record: updated,
          action: 'open',
        );
        expect(view['host_connection']['health'], 'running');
        expect(view['host_connection']['package_updated'], isTrue);
        Map<String, dynamic> draft(Map<String, dynamic> view) => {
          for (final field in view['fields'])
            field['id'] as String: field['value'],
        };
        for (final reopenedView in [offline, view]) {
          final fields = draft(reopenedView);
          expect(fields['symbol'], 'THETA-USDT');
          expect(fields['entry_margin'], 1.0);
          if (hybrid) {
            if (product) {
              expect(fields, isNot(contains('entry_mode')));
            } else {
              expect(fields['entry_mode'], 'Hybrid (1 + 2 limits)');
            }
            expect(fields['zone_timeframe'], '5m');
            expect(fields['detection_length'], 7);
          }
          if (fixtures == null) {
            expect(fields, isNot(contains('removed_field')));
            expect(fields['changed_type'], 4);
            expect(f.settingsSeen.last, isEmpty);
          }
        }
        // Confirm the form as presented; do not repair its values in the test.
        newSettings = draft(view);
        opened(view);
        expect(view['summary'], 'Previous assignment settings');
        expect(view['details'], 'Previous assignment evidence');
        expect(view['execution']['active'], isTrue);
        expect(view['execution']['running'], isTrue);
        expect(view['execution']['last_checked_at_ms'], completedAt);
        expect(
          view['execution']['last_result'],
          'Previous assignment finished a cycle',
        );
        expect(view['host_connection']['assignment'], isNull);
        expect(view['execution']['access'], isNull);
        expect(view['execution']['credentials'], isNull);
        expect(view['actions'], hasLength(1));
        expect(calls, ['status']);
        calls.clear();
        wrongHandoff = true;
        final mismatched = await reopened.runWorkspaceAction(
          record: updated,
          action: 'open',
        );
        expect(mismatched['host_connection']['health'], 'unavailable');
        expect(mismatched['execution']['last_result'], isNull);
        expect(draft(mismatched), draft(view));
        expect(calls, ['status']);
        calls.clear();
        oldRunnerReachable = false;
        final choice =
            fixtures == null
                ? {
                  'action': 'run',
                  'access': {
                    'version': 2,
                    'network': [
                      {
                        'origin': catalogOrigin,
                        'methods': ['GET'],
                      },
                    ],
                  },
                }
                : (view['fields'] as List).singleWhere(
                      (field) => field['id'] == 'symbol',
                    )['source']
                    as Map;
        f.method = 'GET';
        final choices = await reopened.runWorkspaceAction(
          record: updated,
          action: choice['action'] as String,
          choiceAccess: Map<String, dynamic>.from(choice['access'] as Map),
          choiceAccessApproved: true,
        );
        expect(catalogReads, 1);
        if (fixtures != null) {
          expect(choices['options'], contains(newSettings['symbol']));
        }
        expect(calls, isEmpty);
        expect(await snapshot(), before);
        final scope = startScope(view);
        final reviewed =
            view['host_connection']['assignment'] as Map<String, dynamic>?;
        Future<Map<String, dynamic>> confirmStart({
          bool confirmed = true,
          Map<String, dynamic>? assignment,
        }) => reopened.setWorkspaceExecution(
          record: updated,
          enabled: true,
          expiresAtMs: null,
          observedAssignment: assignment ?? reviewed,
          approvedScope: scope,
          credentialBindings: confirmed ? references(scope) : null,
          settings: newSettings,
        );
        await expectLater(
          reopened.runWorkspaceAction(record: updated, action: 'start'),
          throwsStateError,
        );
        await expectLater(confirmStart(confirmed: false), throwsStateError);
        await expectLater(
          confirmStart(assignment: {'fingerprint': 'changed'}),
          throwsStateError,
        );
        expect(calls, isEmpty);
        expect(await snapshot(), before);
        await expectLater(confirmStart(), throwsA(isA<SocketException>()));
        expect(calls, ['status']);
        expect(await snapshot(), before);
        calls.clear();
        reachable = true;
        await expectLater(confirmStart(), throwsA(isA<VpsStartUnconfirmed>()));
        expect(calls, ['status', 'setup-checked']);
        expect(await readState(connectionFile), before[2]);
        final firstHandoff = runnerGrant!['handoff_id'];
        calls.clear();
        final started = await module().runWorkspaceAction(
          record: updated,
          action: 'open',
        );
        expect(calls, ['status']);
        expect(started['host_connection']['health'], 'running');
        expect(started['execution']['running'], isTrue);
        expect(
          jsonDecode((await readState(connectionFile))!)['package_id'],
          binding['package_id'],
        );
        expect(
          jsonDecode((await readState(executionFile))!)['package_id'],
          updated.id,
        );
        expect(await readState(workspaceFile), workspace);
        expect(runnerGrant!['handoff_id'], firstHandoff);
        expect(runnerGrant!['settings'], newSettings);
        manualCustody = true;
        calls.clear();
        final locked = await module().runWorkspaceAction(
          record: updated,
          action: 'open',
        );
        expect(calls, ['status']);
        expect(locked['fields'], isEmpty);
        expect((locked['actions'] as List).single['id'], 'manual');
        final confirmed = locked['host_connection']['confirmed_fields'] as List;
        for (final field in confirmed) {
          expect(
            (field as Map).keys,
            unorderedEquals(['id', 'label', 'value']),
          );
        }
        expect({
          for (final field in confirmed) field['id']: field['value'],
        }, newSettings);
        if (fixtures != null && hybrid) {
          expect(
            confirmed.singleWhere((f) => f['id'] == 'entry_margin')['label'],
            'Entry margin (USDT)',
          );
        }
        expect(await readState(workspaceFile), workspace);
        manualCustody = false;
        dropSetupReply = false;
        newSettings = {...newSettings, 'symbol': 'BTC-USDT'};
        calls.clear();
        final second = await confirmStart(
          confirmed: false,
          assignment: started['host_connection']['assignment'],
        );
        expect(second['execution']['running'], isTrue);
        expect(calls.where((operation) => operation != 'status'), [
          'setup-checked',
        ]);
        expect(runnerGrant!['handoff_id'], isNot(firstHandoff));
        expect(runnerGrant!['settings'], newSettings);
        if (fixtures != null) {
          final runnerPackage = (await runnerRegistry.loadPlugins()).single;
          final runtime = WorkspaceRunner.runtimeFor(
            isolatedRunner,
            binding,
            runnerRegistry,
            scheduleTimers: false,
          );
          final persisted = await runtime.readWorkspaceExecution(runnerPackage);
          expect(runnerPackage.pluginVersion, newVersion);
          expect(persisted?['settings'], newSettings);
          final stale = await WorkspaceRunner(
            root: isolatedRunner,
            registry: runnerRegistry,
            binding: binding,
            runtime: runtime,
          ).dispatch({
            ...binding,
            'package_id': old.id,
            'command': 'status',
            'handoff_id': firstHandoff,
          });
          expect(stale['runner']['state'], 'replaced');
          expect(stale['view'], isNull);
          expect(stale, isNot(contains('handoff_id')));
        }
      },
      createHttpClient:
          (_) => fail('Isolated upgrade must not contact service endpoints'),
    );
  }

  for (final route in ['Discovery', 'Add package']) {
    testWidgets('$route updates an assigned package before owner Start', (
      tester,
    ) async {
      late Map<String, dynamic> form;
      await tester.runAsync(
        () => upgradeBeforeStart(route == 'Add package', (view) => form = view),
      );
      await tester.binding.setSurfaceSize(const Size(1280, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: PluginWorkspaceScreen(
            capabilities: const ['workspace.schedule'],
            runWorkspaceAction: (action, _) async {
              expect(action, 'open');
              return form;
            },
            listSecrets: () async => [],
            configureExecution:
                ({
                  required enabled,
                  required expiresAtMs,
                  expectedRevision,
                  observedAssignment,
                  revoke = false,
                  approvedScope,
                  credentialBindings,
                  ownerPassword,
                  settings = const {},
                }) async => fail(
                  'Opening or cancelling the confirmation must not start a runner',
                ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final expected = {
        'symbol': 'THETA-USDT',
        'entry_margin': '1.0',
        if ((form['fields'] as List).any((f) => f['id'] == 'zone_timeframe'))
          'zone_timeframe': '5m',
        if ((form['fields'] as List).any((f) => f['id'] == 'entry_mode'))
          'entry_mode': 'Hybrid (1 + 2 limits)',
      };
      for (final entry in expected.entries) {
        final field = find.byKey(ValueKey('plugin-field-${entry.key}'));
        await tester.scrollUntilVisible(
          field,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        expect(tester.widget<TextField>(field).controller!.text, entry.value);
      }
      final action = (form['actions'] as List).single['id'];
      final start = find.byKey(ValueKey('plugin-action-$action'));
      await tester.scrollUntilVisible(
        start,
        -200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      final configuration = find.ancestor(
        of: start,
        matching: find.byType(Card),
      );
      expect(
        find.descendant(
          of: configuration,
          matching: find.byKey(const ValueKey('plugin-field-symbol')),
        ),
        findsOneWidget,
      );
      await tester.tap(start);
      await tester.pumpAndSettle();
      expect(find.text('Start on VPS runner.invalid'), findsOneWidget);
      for (final entry in expected.entries) {
        final field = (form['fields'] as List).singleWhere(
          (f) => f['id'] == entry.key,
        );
        expect(find.text("${field['label']} ${entry.value}"), findsOneWidget);
      }
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
    });
  }

  for (final authority in ['local', 'vps', 'corrupt', 'return completed']) {
    test(
      'package removal uses execution authority rather than a saved VPS ($authority)',
      () async {
        final f = await Fixture.create();
        addTearDown(f.close);
        await f.enable();
        await f.changeGrant((grant) {
          grant['package_id'] = 'previous-package';
          grant['package_digest'] = 'c' * 64;
          grant['expires_at_ms'] = DateTime.now().millisecondsSinceEpoch - 1;
          if (authority == 'vps') {
            grant['executor'] = 'vps';
            grant['executor_id'] = 'e' * 64;
            grant['handoff_id'] = 'd' * 64;
          }
        });
        final registry = WasmPluginRegistryService(
          dataDirs: UserVisibleDataDirectoryService(homeOverride: f.home.path),
        );
        final plugins = await registry.pluginsDirectory(create: true);
        await File(
          '${plugins.path}/${f.registry.record.storedFileName}',
        ).writeAsString('inactive fixture package');
        await File(
          '${plugins.path}/registry.json',
        ).writeAsString(jsonEncode([f.registry.record.toJson()]));
        final dir = await f.files.capsuleDirForHex(f.owner);
        final plugin = f.registry.record.pluginId!;
        if (authority == 'corrupt') {
          await f.files.writePluginState(
            dir,
            plugin,
            'workspace-execution.v1.json',
            '{',
          );
        }
        final retained = await f.files.readPluginState(
          dir,
          plugin,
          'workspace-execution.v1.json',
        );
        const pending = '{"private_shape":["unresolved-delivery"]}';
        await f.files.writePluginState(
          dir,
          plugin,
          'workspace.v1.json',
          pending,
        );
        final binding = {
          'owner': f.owner,
          'plugin_id': plugin,
          'executor_id': 'e' * 64,
          'package_id': 'old-server-package',
          'package_digest': 'c' * 64,
        };
        await f.files.writePluginState(
          dir,
          plugin,
          PluginWorkspaceRemoteService.connectionFile,
          jsonEncode({
            ...binding,
            'host': 'offline.example',
            'port': 22,
            'fingerprint': 'SHA256:${'A' * 43}',
            'selected': true,
            if (authority == 'return completed') 'removal': 'pending',
          }),
        );
        final calls = <String>[];
        var secretCleanup = false;
        final ports =
            UnusedWorkspacePorts()
              ..onDeletePlugin = (id, owners) async {
                expect(id, plugin);
                expect(owners, {f.owner});
                secretCleanup = true;
              };
        PluginRuntimeModule module() => PluginRuntimeModule(
          registry: registry,
          sourceCatalog: const WasmPluginSourceCatalogService(),
          pluginHostApi: f.runtime().pluginHostApi,
          uiLog: ports,
          fileStore: f.files,
          secretVault: ports,
          readActiveCapsuleRootHex: () => f.owner,
          workspaceRemote: PluginWorkspaceRemoteService(
            files: f.files,
            vault: ports,
            registry: registry,
            requestTransport: (_, command, _) async {
              calls.add(command);
              if (authority == 'return completed') {
                if (command == 'uninstall') {
                  return jsonEncode({
                    'ok': true,
                    'result': {'binding': binding},
                  });
                }
                expect(command, 'finish-uninstall');
                if (calls.length == 2) {
                  throw const SocketException('Lost reply');
                }
                return '{"key_revoked":true}';
              }
              throw StateError('VPS unavailable');
            },
          ),
        );
        if (authority == 'local') {
          await module().removePlugin(f.registry.record);
          expect(await registry.loadPlugins(), isEmpty);
          expect(secretCleanup, isTrue);
          expect(calls, isEmpty);
        } else if (authority == 'return completed') {
          await expectLater(
            module().removePlugin(f.registry.record),
            throwsA(isA<SocketException>()),
          );
          expect((await registry.loadPlugins()).single.removalPending, isFalse);
          expect(secretCleanup, isFalse);
          final connection = await f.files.readPluginState(
            dir,
            plugin,
            PluginWorkspaceRemoteService.connectionFile,
          );
          expect(jsonDecode(connection!)['removal'], 'acknowledged');
          await module().removePlugin(f.registry.record);
          expect(calls, ['uninstall', 'finish-uninstall', 'finish-uninstall']);
          expect(await registry.loadPlugins(), isEmpty);
          expect(secretCleanup, isTrue);
        } else {
          await expectLater(
            module().removePlugin(f.registry.record),
            throwsA(anything),
          );
          expect((await registry.loadPlugins()).single.removalPending, isFalse);
          expect(secretCleanup, isFalse);
          expect(calls, authority == 'vps' ? ['request'] : isEmpty);
        }
        expect(
          await f.files.readPluginState(dir, plugin, 'workspace.v1.json'),
          pending,
        );
        expect(
          await f.files.readPluginState(
            dir,
            plugin,
            'workspace-execution.v1.json',
          ),
          retained,
        );
        expect(f.sends, 0);
      },
    );
  }

  for (final scenario in [
    'absent',
    'empty root',
    'offline',
    'wrong handoff',
    'other grant',
  ]) {
    test('VPS revocation preserves local recovery data ($scenario)', () async {
      final source = await Fixture.create();
      addTearDown(source.close);
      final server = await Fixture.create(headless: true);
      addTearDown(server.close);
      const host = '127.0.0.1';
      final executor = 'e' * 64;
      final pin = 'SHA256:${'A' * 43}';
      final record = source.registry.record;
      final plugin = record.pluginId!;
      final registry = WasmPluginRegistryService(
        dataDirs: UserVisibleDataDirectoryService(
          homeOverride: source.home.path,
        ),
      );
      final packages = await registry.pluginsDirectory(create: true);
      final package = File('${packages.path}/${record.storedFileName}');
      await package.writeAsString('fixture package');
      await File(
        '${packages.path}/registry.json',
      ).writeAsString(jsonEncode([record.toJson()]));
      source.registry.digest =
          (await registry.resolveRuntimeBinding(plugin)).packageDigestHex!;
      server.registry.digest = source.registry.digest;
      await source.enable();
      final checkpoint = await legacyVpsCheckpoint(
        files: source.files,
        owner: source.owner,
        record: record,
        executorId: executor,
      );
      final handoff = checkpoint['execution']['handoff_id'];
      final local = await source.files.capsuleDirForHex(source.owner);
      const workspace = '{"private_state":{"pending":"keep"}}';
      const journal = '{"operations":[{"state":"unresolved"}]}';
      await source.files.writePluginState(
        local,
        plugin,
        'workspace.v1.json',
        workspace,
      );
      await source.files.writePluginState(
        local,
        plugin,
        'external_effects.v1.json',
        journal,
      );
      final connection = {
        'owner': source.owner,
        'plugin_id': plugin,
        'executor_id': executor,
        'package_id': 'remote-package',
        'package_digest': source.registry.digest,
        'selected': true,
        'host': host,
        'port': 22,
        'fingerprint': pin,
      };
      final connectionJson = jsonEncode(connection);
      await source.files.writePluginState(
        local,
        plugin,
        PluginWorkspaceRemoteService.connectionFile,
        connectionJson,
      );
      final serverBinding = {
        'owner': server.owner,
        'plugin_id': plugin,
        'package_id': server.registry.record.id,
        'package_digest': server.registry.digest,
        'executor_id': scenario == 'other grant' ? executor : 'f' * 64,
      };
      final root = server.home;
      expect((await Process.run('chmod', ['700', root.path])).exitCode, 0);
      final serverDirectory = await server.files.capsuleDirForHex(server.owner);
      if (scenario == 'other grant') {
        await server.enable();
        await server.changeGrant((grant) {
          grant['executor'] = 'vps';
          grant['executor_id'] = executor;
          grant['handoff_id'] = '9' * 64;
        });
        // Status and revocation address the same installation, but an older
        // handoff must not stop its newer grant.
        connection['package_id'] = server.registry.record.id;
        await source.files.writePluginState(
          local,
          plugin,
          PluginWorkspaceRemoteService.connectionFile,
          jsonEncode(connection),
        );
      }
      final before = await server.files.readPluginState(
        serverDirectory,
        plugin,
        'workspace-execution.v1.json',
      );
      final runner = WorkspaceRunner(
        root: root,
        runtime: server.runtime(
          executionHost: 'vps',
          executionIdentity: serverBinding['executor_id'] as String,
        ),
        registry: server.registry,
        binding: serverBinding,
      );
      var updated = false;
      final commands = <String>[];
      final ports = UnusedWorkspacePorts();
      var removed = false;
      ports.onDeletePlugin = (id, owners) async {
        expect(id, plugin);
        expect(owners, {source.owner});
        removed = true;
      };
      PluginRuntimeModule module() => PluginRuntimeModule(
        registry: registry,
        sourceCatalog: ports,
        pluginHostApi: source.runtime(runtimeRegistry: registry).pluginHostApi,
        uiLog: ports,
        secretVault: ports,
        fileStore: source.files,
        readActiveCapsuleRootHex: () => source.owner,
        workspaceRemote: PluginWorkspaceRemoteService(
          files: source.files,
          vault: ports,
          registry: registry,
          requestTransport: (target, command, payload) async {
            expect(target['host'], host);
            expect(target['fingerprint'], pin);
            expect(command, 'request');
            final request =
                jsonDecode(utf8.decode(payload)) as Map<String, dynamic>;
            commands.add(request['command'] as String);
            if (!updated) {
              if (request['command'] == 'status') {
                return jsonEncode({
                  'ok': true,
                  'result': {
                    'runner': {'state': 'replaced', 'execution_controls': 5},
                    'binding': {
                      for (final key in serverBinding.keys) key: request[key],
                    },
                  },
                });
              }
              return '{"ok":false}';
            }
            if (scenario == 'offline') {
              throw const SocketException('fixture unavailable');
            }
            final result = await WorkspaceRunner.request(root, request);
            if (scenario == 'wrong handoff' &&
                request['command'] == 'execution') {
              result['result']['handoff_id'] = '8' * 64;
            }
            return jsonEncode(result);
          },
        ),
      );
      final app = module();
      Future<Map<String, dynamic>> revoke(PluginRuntimeModule host) =>
          host.setWorkspaceExecution(
            record: record,
            enabled: false,
            expiresAtMs: null,
            revoke: true,
          );
      Future<Map<String, dynamic>> control() async =>
          jsonDecode(
                (await source.files.readPluginState(
                  local,
                  plugin,
                  'workspace-execution.v1.json',
                ))!,
              )
              as Map<String, dynamic>;

      if (scenario != 'empty root') {
        await expectLater(revoke(app), throwsStateError);
        expect((await control())['revoked'], isTrue);
      }
      expect((await control())['executor'], 'vps');
      // Replace the runtime on this test endpoint while preserving its installation.
      if (scenario != 'empty root') {
        await runner.start();
        addTearDown(runner.close);
      }
      updated = true;
      if (scenario == 'absent' || scenario == 'empty root') {
        final view = await app.runWorkspaceAction(
          record: record,
          action: 'open',
        );
        expect(view['host_connection']['health'], 'not_started');
        expect((await control())['executor'], 'vps');
        final detached = await revoke(app);
        expect(detached['host_connection']['target'], 'local');
        expect(detached['execution']['revoked'], isTrue);
        expect((await control())['handoff_id'], isNull);
        expect((await control())['expires_at_ms'], 0);
        expect((await control())['enabled'], isFalse);
        expect(
          await source.files.readPluginState(
            local,
            plugin,
            PluginWorkspaceRemoteService.connectionFile,
          ),
          connectionJson,
        );
        final beforeRestart = List.of(commands);
        final restarted = module();
        final reopened = await restarted.runWorkspaceAction(
          record: record,
          action: 'open',
          readOnly: true,
        );
        expect(reopened['host_connection']['target'], 'local');
        await restarted.removePlugin(record);
        expect(await registry.loadPlugins(), isEmpty);
        expect(removed, isTrue);
        expect(commands, beforeRestart);
        expect(await serverDirectory.exists(), isFalse);
      } else {
        await expectLater(revoke(app), throwsStateError);
        expect((await control())['executor'], 'vps');
        expect((await control())['handoff_id'], handoff);
        expect((await control())['revoked'], isTrue);
        expect(
          await server.files.readPluginState(
            serverDirectory,
            plugin,
            'workspace-execution.v1.json',
          ),
          before,
        );
        expect(removed, isFalse);
      }
      expect(
        await source.files.readPluginState(local, plugin, 'workspace.v1.json'),
        workspace,
      );
      expect(
        await source.files.readPluginState(
          local,
          plugin,
          'external_effects.v1.json',
        ),
        journal,
      );
      expect(source.sends, 0);
      expect(server.sends, 0);
    });
  }

  for (final deleteSavedData in [false, true]) {
    test(
      'failed secret cleanup preserves private data across retry (delete saved data: $deleteSavedData)',
      () async {
        final f = await Fixture.create();
        addTearDown(f.close);
        final dirs = UserVisibleDataDirectoryService(homeOverride: f.home.path);
        var registry = WasmPluginRegistryService(dataDirs: dirs);
        final plugins = await registry.pluginsDirectory(create: true);
        await File(
          '${plugins.path}/${f.registry.record.storedFileName}',
        ).writeAsString('inactive fixture package');
        await File(
          '${plugins.path}/registry.json',
        ).writeAsString(jsonEncode([f.registry.record.toJson()]));
        final ownerDir = await f.files.capsuleDirForHex(f.owner, create: true);
        final otherOwner = 'c' * 64;
        await f.files.capsuleDirForHex(otherOwner, create: true);
        final plugin = f.registry.record.pluginId!;
        const pending = '{"private_shape":["unresolved-request"]}';
        await f.files.writePluginState(
          ownerDir,
          plugin,
          'workspace.v1.json',
          pending,
        );
        await f.files.writePluginState(
          ownerDir,
          plugin,
          'cache.json',
          'keep on failure',
        );
        final ports = UnusedWorkspacePorts();
        var failCleanup = true;
        var cleanupCalls = 0;
        ports.onDeletePlugin = (id, owners) async {
          cleanupCalls++;
          expect(id, plugin);
          expect(owners, {f.owner, otherOwner});
          expect(
            await f.files.readPluginState(
              ownerDir,
              plugin,
              'workspace.v1.json',
            ),
            pending,
          );
          expect(
            await f.files.readPluginState(ownerDir, plugin, 'cache.json'),
            'keep on failure',
          );
          expect((await registry.loadPlugins()).single.removalPending, isTrue);
          expect(
            (await registry.resolveRuntimeBinding(plugin)).source,
            'host_fallback',
          );
          if (failCleanup) throw StateError('Native secret cleanup denied');
        };
        PluginRuntimeModule module() => PluginRuntimeModule(
          registry: registry,
          sourceCatalog: const WasmPluginSourceCatalogService(),
          pluginHostApi: f.runtime().pluginHostApi,
          uiLog: ports,
          fileStore: f.files,
          secretVault: ports,
          readActiveCapsuleRootHex: () => f.owner,
        );
        await expectLater(
          module().removePlugin(
            f.registry.record,
            deleteSavedData: deleteSavedData,
          ),
          throwsStateError,
        );
        expect((await registry.loadPlugins()).single.removalPending, isTrue);
        expect(
          await f.files.readPluginState(ownerDir, plugin, 'cache.json'),
          'keep on failure',
        );
        failCleanup = false;
        registry = WasmPluginRegistryService(dataDirs: dirs);
        await module().removePlugin(
          (await registry.loadPlugins()).single,
          deleteSavedData: deleteSavedData,
        );
        expect(cleanupCalls, 2);
        expect(await registry.loadPlugins(), isEmpty);
        expect(
          await f.files.readPluginState(ownerDir, plugin, 'cache.json'),
          isNull,
        );
        expect(
          await f.files.readPluginState(ownerDir, plugin, 'workspace.v1.json'),
          deleteSavedData ? isNull : pending,
        );
        expect(f.sends, 0);
      },
    );
  }

  testWidgets(
    'failed first open keeps confirmed return reachable and never starts execution',
    (tester) async {
      var returned = false;
      final actions = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: PluginWorkspaceScreen(
            capabilities: const ['workspace.schedule'],
            runWorkspaceAction: (action, settings) async {
              actions.add(action);
              if (!returned) throw StateError('Previous installation replaced');
              return presentation();
            },
            useOnline: () async {
              returned = true;
            },
            connectVps: ({
              required host,
              required port,
              required password,
              required trustPeer,
              bool reinstall = false,
            }) async {
              fail('Cancelling reconnection must not change the VPS');
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Connect VPS'));
      await tester.pumpAndSettle();
      expect(find.text('Connect your VPS'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(actions, ['open']);
      await tester.tap(find.text('Recover local access'));
      await tester.pumpAndSettle();
      expect(returned, isFalse);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(returned, isFalse);
      await tester.tap(find.text('Recover local access'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Return to this device'));
      await tester.pumpAndSettle();
      expect(returned, isTrue);
      expect(find.text('Unrelated application'), findsOneWidget);
      expect(actions, ['open', 'open']);
      expect(find.text('Recover local access'), findsNothing);
    },
  );

  testWidgets('updated package shows status and confirms Start', (
    tester,
  ) async {
    final pending = {
      ...presentation(),
      'execution': {
        'active': true,
        'running': true,
        'revision': 7,
        'last_checked_at_ms': 1795968000000,
        'last_result': 'Previous assignment finished a cycle',
      },
      'host_connection': {
        'target': 'vps',
        'health': 'running',
        'package_updated': true,
        'saved': true,
        'host': 'runner.invalid',
      },
      'actions': [
        {'id': 'start', 'label': 'Start Jack', 'host': 'workspace.start'},
      ],
      'schedule': {
        'version': 2,
        'action': 'run',
        'interval_seconds': 60,
        'access': {'version': 2, 'network': [], 'credentials': {}},
      },
    };
    var starts = 0;
    var polls = 0;
    final replacement = {
      ...pending,
      'host_connection': {
        ...pending['host_connection'] as Map<String, dynamic>,
        'package_updated': false,
        'assignment': {'handoff_id': 'second', 'revision': 8},
      },
      'execution': {
        ...pending['execution'] as Map<String, dynamic>,
        'revision': 8,
        'last_result': 'Second assignment is active',
      },
    };
    await tester.pumpWidget(
      MaterialApp(
        home: PluginWorkspaceScreen(
          capabilities: const ['workspace.schedule'],
          runWorkspaceAction: (action, _) async {
            expect(action, 'open');
            return pending;
          },
          readWorkspaceStatus: () async {
            polls++;
            if (polls < 3) return pending;
            if (polls < 5) return replacement;
            return {
              ...replacement,
              'host_connection': {
                ...replacement['host_connection'] as Map<String, dynamic>,
                'assignment': {'handoff_id': 'third', 'revision': 9},
              },
            };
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
          }) async {
            starts++;
            expect(enabled, isTrue);
            expect(expectedRevision, 7);
            expect(approvedScope?['start_action'], 'start');
            expect(credentialBindings, isEmpty);
            expect(ownerPassword, 'test-owner-only');
            if (starts == 1) throw VpsStartRejected();
            throw VpsStartUnconfirmed(const SocketException('Lost reply'));
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('VPS process is running'), findsOneWidget);
    expect(find.text('Stale data'), findsNothing);
    await tester.scrollUntilVisible(
      find.text('Previous assignment finished a cycle'),
      150,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.textContaining('Last completed cycle:'), findsOneWidget);
    expect(find.text('Previous assignment finished a cycle'), findsOneWidget);
    final start = find.text('Start Jack on VPS runner.invalid');
    expect(start, findsOneWidget);
    expect(starts, 0);
    await tester.scrollUntilVisible(
      start,
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(start);
    await tester.pumpAndSettle();
    await tester.tap(start);
    await tester.pumpAndSettle();
    expect(find.text('Start on VPS runner.invalid'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(starts, 0);
    await tester.tap(start);
    await tester.pumpAndSettle();
    await _approveOwnerStart(tester);
    await tester.pumpAndSettle();
    expect(starts, 1);
    expect(find.text('Start rejected'), findsOneWidget);
    await tester.pump(const Duration(seconds: 16));
    await tester.pumpAndSettle();
    expect(polls, 1);
    expect(find.text('Start rejected'), findsOneWidget);
    expect(find.text('Previous assignment finished a cycle'), findsOneWidget);
    await tester.scrollUntilVisible(
      start,
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(start);
    await tester.pumpAndSettle();
    await tester.tap(start);
    await tester.pumpAndSettle();
    await _approveOwnerStart(tester);
    await tester.pumpAndSettle();
    expect(find.text('Start not yet confirmed'), findsOneWidget);
    for (final expected in [2, 3]) {
      await tester.pump(const Duration(seconds: 16));
      await tester.pumpAndSettle();
      expect(polls, expected);
      expect(starts, 2);
    }
    await tester.pump(const Duration(seconds: 16));
    await tester.pumpAndSettle();
    expect(polls, 4);
    expect(find.text('Start confirmed by VPS'), findsOneWidget);
    expect(find.text('Second assignment is active'), findsOneWidget);
    await tester.pump(const Duration(seconds: 16));
    await tester.pumpAndSettle();
    expect(find.text('Start confirmed by VPS'), findsNothing);
    expect(starts, 2);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'a saved VPS view keeps return confirmation and describes unavailable revocation',
    (tester) async {
      var returns = 0;
      final saved = {
        ...presentation(),
        'execution': {'mode': 'local', 'running': false},
        'host_connection': {
          'target': 'vps',
          'health': 'unavailable',
          'saved': true,
          'host': 'server.example',
        },
      };
      await tester.pumpWidget(
        MaterialApp(
          home: PluginWorkspaceScreen(
            capabilities: const ['workspace.schedule'],
            runWorkspaceAction: (_, _) async => saved,
            connectVps:
                ({
                  required host,
                  required port,
                  required password,
                  required trustPeer,
                  bool reinstall = false,
                }) async => fail('No VPS connection expected'),
            useOnline: () async {
              returns++;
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
            }) async {
              expect(enabled, isFalse);
              expect(revoke, isTrue);
              return saved;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Return from VPS'));
      await tester.pumpAndSettle();
      expect(returns, 0);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(returns, 0);
      await tester.tap(find.text('Stop automation on VPS'));
      await tester.pumpAndSettle();
      expect(find.text('Saved workspace'), findsOneWidget);
      expect(find.text('Retry connection'), findsOneWidget);
      await tester.tap(find.text('Return from VPS'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Return to this device'));
      await tester.pumpAndSettle();
      expect(returns, 1);
    },
  );

  testWidgets(
    'full Stop and a package pause stay distinct; a reopened manual assignment is read only',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(750, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final stopReply = Completer<Map<String, dynamic>>();
      final actions = <String>[];
      var revocations = 0;
      var stopped = false;
      Map<String, dynamic> view() => {
        ...presentation(),
        'fields': [
          if (!stopped)
            {
              'id': 'symbol',
              'label': 'Draft instrument',
              'type': 'text',
              'value': 'THETA-USDT',
            },
        ],
        'actions': [
          if (!stopped)
            {'id': 'stop', 'label': 'Stop new entries', 'settings': false}
          else
            {'id': 'manual', 'label': 'Check manual close', 'settings': false},
        ],
        'host_connection': {
          'target': 'vps',
          'health': 'running',
          'saved': true,
          if (stopped)
            'confirmed_fields': [
              {'label': 'Instrument', 'value': 'THETA-USDT'},
              {'label': 'Zone timeframe', 'value': '5m'},
              {'label': 'Entry mode', 'value': 'Hybrid (1 + 2 limits)'},
              {'label': 'Entry margin (USDT)', 'value': 1.0},
            ],
        },
        'execution': {
          'mode': 'vps',
          'active': !stopped,
          'enabled': !stopped,
          'running': !stopped,
          'revoked': stopped,
        },
      };
      Widget app() => MaterialApp(
        home: PluginWorkspaceScreen(
          capabilities: const ['workspace.schedule'],
          runWorkspaceAction: (action, settings) async {
            actions.add(action);
            return view();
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
          }) async {
            expect(enabled, isFalse);
            expect(revoke, isTrue);
            expect(settings, isEmpty);
            revocations++;
            return stopReply.future;
          },
        ),
      );
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      expect(find.text('Stop new entries'), findsOneWidget);
      final stop = find.text('Stop automation on VPS');
      expect(stop.hitTestable(), findsOneWidget);
      final input = find.byKey(const ValueKey('plugin-field-symbol'));
      await tester.ensureVisible(input);
      await tester.enterText(input, 'ENA-USDT');
      await tester.ensureVisible(stop);
      await tester.tap(stop);
      await tester.tap(stop);
      stopped = true;
      stopReply.complete(view());
      await tester.pumpAndSettle();
      for (var pass = 0; pass < 2; pass++) {
        expect(find.text('Automation stopped on VPS'), findsOneWidget);
        expect(find.textContaining('Changes not applied'), findsNothing);
        expect(find.text('Stop automation on VPS'), findsNothing);
        expect(find.text('VPS process is running'), findsNothing);
        expect(find.text('Check manual close'), findsOneWidget);
        for (final text in [
          'Instrument: THETA-USDT',
          'Zone timeframe: 5m',
          'Entry mode: Hybrid (1 + 2 limits)',
          'Entry margin (USDT): 1.0',
        ]) {
          expect(find.text(text), findsOneWidget);
        }
        expect(find.byType(TextField), findsNothing);
        await tester.pumpWidget(const SizedBox());
        if (pass == 0) {
          await tester.pumpWidget(app());
          await tester.pumpAndSettle();
        }
      }
      expect(actions, ['open', 'open']);
      expect(revocations, 1);
    },
  );
  testWidgets(
    'failed first open keeps one revocation control and recovery reachable',
    (tester) async {
      final actions = <String>[];
      var revocations = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: PluginWorkspaceScreen(
            capabilities: const ['workspace.schedule'],
            runWorkspaceAction: (action, settings) async {
              actions.add(action);
              throw const SocketException('VPS unavailable');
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
            }) async {
              expect(enabled, isFalse);
              expect(revoke, isTrue);
              revocations++;
              throw StateError('Remote stop unavailable');
            },
            connectVps:
                ({
                  required host,
                  required port,
                  required password,
                  required trustPeer,
                  bool reinstall = false,
                }) async => fail('Revocation must not install a server'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final revoke = find.text('Stop automation');
      expect(revoke, findsOneWidget);
      await tester.tap(revoke);
      await tester.pumpAndSettle();
      expect(revocations, 1);
      expect(actions, ['open']);
      expect(revoke, findsOneWidget);
      expect(find.text('Connect VPS'), findsOneWidget);
      await tester.tap(find.text('Retry opening plugin'));
      await tester.pumpAndSettle();
      expect(actions, ['open', 'open']);
      expect(revocations, 1);
      await tester.pumpWidget(const SizedBox());
    },
  );

  test(
    'missing VPS, failed transport or package replacement cannot prevent local revocation',
    () async {
      for (final fault in ['missing', 'unavailable', 'replacement']) {
        final connected = fault != 'missing';
        final f = await Fixture.create();
        try {
          await f.enable();
          final local = f.runtime();
          await local.runWorkspaceAction(
            record: f.registry.record,
            action: 'open',
          );
          final checkpoint = await legacyVpsCheckpoint(
            files: f.files,
            owner: f.owner,
            record: f.registry.record,
            executorId: 'e' * 64,
          );
          if (fault == 'replacement') f.registry.digest = 'c' * 64;
          final directory = await f.files.capsuleDirForHex(f.owner);
          if (connected) {
            await f.files.writePluginState(
              directory,
              f.registry.record.pluginId!,
              PluginWorkspaceRemoteService.connectionFile,
              jsonEncode({
                'owner': f.owner,
                'plugin_id': f.registry.record.pluginId,
                'executor_id': 'e' * 64,
                'host': 'server.example',
                'port': 22,
                'fingerprint': 'SHA256:${'A' * 43}',
                'selected': true,
                'package_id': f.registry.record.id,
                'package_digest': checkpoint['package_digest'],
              }),
            );
          }
          final ports = UnusedWorkspacePorts();
          final commands = <String>[];
          var statusReachable = false;
          final module = PluginRuntimeModule(
            registry: f.registry,
            sourceCatalog: const WasmPluginSourceCatalogService(),
            pluginHostApi: local.pluginHostApi,
            uiLog: ports,
            fileStore: f.files,
            secretVault: ports,
            readActiveCapsuleRootHex: () => f.owner,
            workspaceRemote: PluginWorkspaceRemoteService(
              files: f.files,
              vault: ports,
              registry: f.registry,
              requestTransport: (c, command, input) async {
                final request = jsonDecode(utf8.decode(input)) as Map;
                commands.add(request['command'] as String);
                if (statusReachable) {
                  expect(command, 'request');
                  expect(request['command'], 'status');
                  expect(
                    request['handoff_id'],
                    checkpoint['execution']['handoff_id'],
                  );
                  return jsonEncode({
                    'ok': true,
                    'result': {
                      'binding': {
                        for (final key in [
                          'owner',
                          'plugin_id',
                          'executor_id',
                          'package_id',
                          'package_digest',
                        ])
                          key: request[key],
                      },
                      'handoff_id': request['handoff_id'],
                      'runner': {'state': 'running', 'execution_controls': 6},
                      'view': {
                        ...presentation(),
                        'execution': {'running': true, 'revoked': false},
                      },
                    },
                  });
                }
                throw const SocketException('VPS unavailable');
              },
            ),
          );
          await expectLater(
            module.setWorkspaceExecution(
              record: f.registry.record,
              enabled: false,
              expiresAtMs: null,
              revoke: true,
            ),
            throwsStateError,
          );
          // Reopen the custody owner: recovery must carry the revoked grant,
          // not the old active permission, while preserving opaque evidence.
          final recovered = await legacyVpsCheckpoint(
            files: f.files,
            owner: f.owner,
            record: f.registry.record,
            executorId: 'e' * 64,
          );
          expect(recovered['execution']['enabled'], isFalse);
          expect(recovered['execution']['revoked'], isTrue);
          expect(
            recovered['execution']['revision'],
            checkpoint['execution']['revision'] + 1,
          );
          expect(recovered['workspace'], checkpoint['workspace']);
          expect(recovered['effects'], checkpoint['effects']);
          expect(recovered['package_digest'], checkpoint['package_digest']);
          expect(
            recovered['execution']['handoff_id'],
            checkpoint['execution']['handoff_id'],
          );
          if (fault == 'replacement') {
            await expectLater(
              f.runtime().setReleasedWorkspaceEntries(
                f.registry.record,
                executorId: 'e' * 64,
                enabled: true,
                expectedRevision: recovered['execution']['revision'] as int,
              ),
              throwsStateError,
            );
          }
          expect(commands, connected ? ['status'] : isEmpty);
          if (fault == 'unavailable') {
            commands.clear();
            statusReachable = true;
            final observation = await module.runWorkspaceAction(
              record: f.registry.record,
              action: 'open',
            );
            expect(commands, ['status']);
            expect(
              observation['host_connection']['revocation_unconfirmed'],
              isTrue,
            );
            expect(observation['execution']['running'], isTrue);
            expect(
              (await local.readWorkspaceExecution(
                f.registry.record,
                enforceHost: false,
              ))?['revoked'],
              isTrue,
            );
          }
          expect(f.sends, 0);
          expect(f.actions, everyElement('open'));
        } finally {
          await f.close();
        }
      }
    },
  );

  test(
    'replaced and unavailable workspaces retain only their own checkpoint and recovery',
    () async {
      final f = await Fixture.create();
      final serverFiles = await Fixture.create();
      try {
        await f.enable();
        await f.changeGrant((grant) {
          grant['settings'] = {'symbol': 'AVAX-USDT', 'zone_timeframe': '1h'};
        });
        final local = f.runtime(
          workspaceFields: [
            {
              'id': 'symbol',
              'label': 'Instrument',
              'type': 'text',
              'value': 'BTC-USDT',
            },
            {
              'id': 'zone_timeframe',
              'label': 'Zone timeframe',
              'type': 'text',
              'value': '4h',
            },
          ],
        );
        final checkpoint = await legacyVpsCheckpoint(
          files: f.files,
          owner: f.owner,
          record: f.registry.record,
          executorId: 'e' * 64,
        );
        final directory = await serverFiles.files.capsuleDirForHex(
          f.owner,
          create: true,
        );
        await serverFiles.files.restorePluginCheckpoint(
          directory,
          f.registry.record.pluginId!,
          {
            'workspace-execution.v1.json': jsonEncode(checkpoint['execution']),
            if (checkpoint['workspace'] != null)
              'workspace.v1.json': checkpoint['workspace'] as String,
          },
        );
        final root =
            await UserVisibleDataDirectoryService(
              homeOverride: serverFiles.home.path,
            ).rootDirectory();
        final oldBinding = {
          'owner': f.owner,
          'plugin_id': f.registry.record.pluginId,
          'package_id': 'old-server-package',
          'package_digest': f.registry.digest,
          'executor_id': 'e' * 64,
        };
        final newBinding = {
          ...oldBinding,
          'owner': 'c' * 64,
          'package_id': serverFiles.registry.record.id,
          'executor_id': 'f' * 64,
        };
        serverFiles.owner = newBinding['owner']!;
        await serverFiles.enable();
        final currentDirectory = await serverFiles.files.capsuleDirForHex(
          serverFiles.owner,
        );
        final currentGrant = await serverFiles.files.readPluginState(
          currentDirectory,
          serverFiles.registry.record.pluginId!,
          'workspace-execution.v1.json',
        );
        final runner = WorkspaceRunner(
          root: root,
          registry: serverFiles.registry,
          binding: newBinding,
          runtime: WorkspaceRunner.runtimeFor(
            root,
            newBinding,
            serverFiles.registry,
            scheduleTimers: false,
          ),
        );
        final displaced = await runner.dispatch({
          ...oldBinding,
          'command': 'status',
        });
        expect(displaced['binding'], oldBinding);
        expect(displaced['runner']['state'], 'replaced');
        expect(displaced['view'], isNull);
        expect(jsonEncode(displaced), isNot(contains(newBinding['owner'])));
        await expectLater(
          runner.dispatch({
            ...oldBinding,
            'command': 'action',
            'action': 'run',
            'settings': const {},
          }),
          throwsStateError,
        );
        final request = {
          ...oldBinding,
          'command': 'return',
          'handoff_id': checkpoint['execution']['handoff_id'],
        };
        // A stale device cannot end an active grant, even with its handoff ID.
        await expectLater(runner.dispatch(request), throwsStateError);
        final prior = WorkspaceRunner.runtimeFor(
          root,
          oldBinding,
          serverFiles.registry,
          scheduleTimers: false,
        );
        await prior.returnWorkspaceToLocal(serverFiles.registry.record);
        final sealed = await serverFiles.files.readPluginState(
          directory,
          f.registry.record.pluginId!,
          'workspace-execution.v1.json',
        );
        await expectLater(
          runner.dispatch({...request, 'handoff_id': '9' * 64}),
          throwsStateError,
        );
        await expectLater(
          runner.dispatch({...request}..remove('handoff_id')),
          throwsFormatException,
        );
        await expectLater(
          runner.dispatch({...request, 'owner': '9' * 64}),
          throwsStateError,
        );
        expect(
          await (await serverFiles.files.capsuleDirForHex('9' * 64)).exists(),
          isFalse,
        );
        final c = {
          ...oldBinding,
          'host': 'server.example',
          'port': 22,
          'fingerprint': 'SHA256:${'A' * 43}',
          'selected': true,
        };
        final dir = await f.files.capsuleDirForHex(f.owner);
        await f.files.writePluginState(
          dir,
          f.registry.record.pluginId!,
          PluginWorkspaceRemoteService.connectionFile,
          jsonEncode(c),
        );
        final calls = <String>[];
        var removeDuringReturn = false;
        var observation = 'replaced';
        const observationError = 'Test observation unavailable';
        var orderStatus = 'Pending';
        final unused = UnusedWorkspacePorts();
        final remote = PluginWorkspaceRemoteService(
          files: f.files,
          vault: unused,
          registry: f.registry,
          requestTransport: (_, command, payload) async {
            expect(command, 'request');
            final input = Map<String, dynamic>.from(
              jsonDecode(utf8.decode(payload)) as Map,
            );
            final operation = input['command'] as String;
            calls.add(operation);
            if (observation == 'legacy' && operation == 'status') {
              throw StateError(
                'VPS operation failed; no remote success acknowledged',
              );
            }
            final response = switch ((observation, operation)) {
              ('unobserved' || 'ready', 'status') => {
                'binding': oldBinding,
                'handoff_id': input['handoff_id'],
                'runner': {'state': 'running', 'execution_controls': 6},
                'view':
                    observation == 'ready'
                        ? {
                          ...presentation(),
                          'title': 'Fresh VPS view',
                          'summary': 'AVAX-USDT · 1H',
                          'columns': ['Order', 'Status'],
                          'rows': [
                            ['limit-1', orderStatus],
                          ],
                          'details': 'Current VPS orders',
                        }
                        : null,
                if (observation == 'unobserved')
                  'observation_error': observationError,
              },
              _ => await runner.dispatch(input),
            };
            if (removeDuringReturn && operation == 'return') {
              f.registry.installed = false;
            }
            return jsonEncode({'ok': true, 'result': response});
          },
        );
        final module = PluginRuntimeModule(
          registry: f.registry,
          sourceCatalog: const WasmPluginSourceCatalogService(),
          pluginHostApi: local.pluginHostApi,
          uiLog: unused,
          fileStore: f.files,
          secretVault: unused,
          readActiveCapsuleRootHex: () => f.owner,
          workspaceRemote: remote,
        );
        final retainedWorkspace = await f.state();
        f.newSchema = true;
        f.requestOnOpen = true;
        for (final (scenario, health, retainedOrder) in const [
          ('legacy', 'unavailable', null),
          ('ready', 'running', 'Pending'),
          ('legacy', 'unavailable', 'Pending'),
          ('unobserved', 'unavailable', 'Pending'),
          ('ready', 'running', 'Filled'),
          ('legacy', 'unavailable', 'Filled'),
          ('replaced', 'replaced', null),
          ('legacy', 'unavailable', null),
        ]) {
          observation = scenario;
          if (scenario == 'ready') orderStatus = retainedOrder!;
          calls.clear();
          final view = await module.runWorkspaceAction(
            record: f.registry.record,
            action: 'open',
          );
          expect(
            view['host_connection'],
            containsPair('health', health),
            reason: scenario,
          );
          expect(view['host_connection']['target'], 'vps');
          expect(view['host_connection']['saved'], isTrue);
          expect(
            view['host_connection']['observation_error'],
            scenario == 'unobserved' ? observationError : null,
          );
          expect(
            view['title'],
            scenario == 'ready' ? 'Fresh VPS view' : presentation()['title'],
          );
          if (scenario != 'ready') {
            expect(view['execution']['running'], isFalse);
          }
          if (health == 'unavailable') {
            final fields = view['host_connection']['confirmed_fields'] as List;
            expect(
              {for (final field in fields) field['label']: field['value']},
              {'Instrument': 'AVAX-USDT', 'Zone timeframe': '1h'},
            );
            expect(
              view['host_connection']['last_observed_at_ms'],
              retainedOrder == null ? isNull : isA<int>(),
            );
            expect(
              view['summary'],
              retainedOrder == null ? '' : 'AVAX-USDT · 1H',
            );
          }
          if (retainedOrder != null) {
            expect(view['columns'], ['Order', 'Status']);
            expect(view['rows'], [
              ['limit-1', retainedOrder],
            ]);
            expect(view['details'], 'Current VPS orders');
          } else {
            expect(view['rows'], isEmpty);
          }
          expect(calls, ['status']);
          expect(await f.state(), retainedWorkspace);
          expect(
            await serverFiles.files.readPluginState(
              currentDirectory,
              serverFiles.registry.record.pluginId!,
              'workspace-execution.v1.json',
            ),
            currentGrant,
          );
        }
        expect(f.sends, 0);
        f.newSchema = false;
        f.requestOnOpen = false;
        observation = 'replaced';
        calls.clear();
        removeDuringReturn = true;
        await expectLater(
          module.useWorkspaceOnline(f.registry.record),
          throwsStateError,
        );
        f.registry.installed = true;
        removeDuringReturn = false;
        expect(
          (await local.readWorkspaceExecution(
            f.registry.record,
            enforceHost: false,
          ))!['executor'],
          'vps',
        );
        await module.useWorkspaceOnline(f.registry.record);
        final reopened = await module.runWorkspaceAction(
          record: f.registry.record,
          action: 'open',
        );
        expect(reopened['host_connection']['target'], 'local');
        expect(reopened['execution']['active'], isFalse);
        expect(reopened['execution']['running'], isFalse);
        expect(
          (await remote.connection(
            f.owner,
            f.registry.record.pluginId!,
          ))!['selected'],
          isFalse,
        );
        expect(calls, ['return', 'return']);
        expect(f.sends, 0);
        expect(
          await serverFiles.files.readPluginState(
            directory,
            f.registry.record.pluginId!,
            'workspace-execution.v1.json',
          ),
          sealed,
        );
        expect(
          await serverFiles.files.readPluginState(
            currentDirectory,
            serverFiles.registry.record.pluginId!,
            'workspace-execution.v1.json',
          ),
          currentGrant,
        );
        final afterReturn = [...calls];
        await module.useWorkspaceOnline(f.registry.record);
        expect(calls, afterReturn);

        // A runtime update may install a new package while this owner's old
        // sealed receipt still names the previous digest. A fresh authorized
        // Start must retain those bytes, not treat the destination as empty.
        serverFiles.registry.digest = 'd' * 64;
        final retained = '{"package_owned":{"unresolved":"keep"}}';
        await serverFiles.files.writePluginState(
          directory,
          f.registry.record.pluginId!,
          'workspace.v1.json',
          retained,
        );
        serverFiles.owner = f.owner;
        final nextRuntime = serverFiles.runtime(
          executionHost: 'vps',
          executionIdentity: oldBinding['executor_id'],
        );
        final nextCheckpoint = {
          ...checkpoint,
          'package_digest': serverFiles.registry.digest,
          'execution': {
            ...checkpoint['execution'] as Map,
            'package_digest': serverFiles.registry.digest,
            'handoff_id': '8' * 64,
            'scope': {
              ...checkpoint['execution']['scope'] as Map,
              'start_action': 'begin_owner_workflow',
            },
          },
          'workspace': '{"new_shape":["stale device copy"]}',
        };
        final starting = Completer<void>(), releaseStart = Completer<void>();
        serverFiles.onInvoke = (action) async {
          if (action == 'begin_owner_workflow') {
            starting.complete();
            await releaseStart.future;
          }
        };
        final firstAdoption = nextRuntime.adoptWorkspaceFromLocal(
          record: serverFiles.registry.record,
          checkpoint: nextCheckpoint,
        );
        await starting.future;
        try {
          await nextRuntime
              .adoptWorkspaceFromLocal(
                record: serverFiles.registry.record,
                checkpoint: nextCheckpoint,
              )
              .timeout(const Duration(seconds: 2));
        } finally {
          releaseStart.complete();
          await firstAdoption;
        }
        expect(
          serverFiles.actions.where((a) => a == 'begin_owner_workflow'),
          hasLength(1),
        );
        final persisted = await serverFiles.files.readPluginState(
          directory,
          f.registry.record.pluginId!,
          'workspace.v1.json',
        );
        final payload = jsonDecode(persisted!) as Map;
        expect(payload.remove('_hivra_start'), isA<String>());
        expect(payload, jsonDecode(retained));
        final adopted = await nextRuntime.readWorkspaceExecution(
          serverFiles.registry.record,
        );
        expect(adopted!['handoff_id'], '8' * 64);
        expect(adopted['package_digest'], serverFiles.registry.digest);
        final prepared = serverFiles.executionSeen.lastWhere(
          (execution) => execution['preparing_start'] == true,
        );
        expect(prepared['continuing'], isFalse);
        final assignment = prepared['runner_assignment'];
        expect(assignment, matches(RegExp(r'^[0-9a-f]{64}$')));
        await nextRuntime.runWorkspaceAction(
          record: serverFiles.registry.record,
          action: 'open',
          readOnly: true,
        );
        expect(serverFiles.executionSeen.last['runner_assignment'], assignment);
        expect(serverFiles.executionSeen.last['continuing'], isTrue);
        await serverFiles.files.writePluginState(
          directory,
          f.registry.record.pluginId!,
          'workspace.v1.json',
          retained,
        );
        await nextRuntime.runWorkspaceAction(
          record: serverFiles.registry.record,
          action: 'open',
          readOnly: true,
        );
        expect(serverFiles.executionSeen.last['continuing'], isFalse);
        await serverFiles.files.writePluginState(
          directory,
          f.registry.record.pluginId!,
          'workspace.v1.json',
          persisted,
        );
        await nextRuntime.returnWorkspaceToLocal(serverFiles.registry.record);
        serverFiles.onInvoke = (action) async {
          if (action == 'begin_owner_workflow') {
            throw StateError('Start failed');
          }
        };
        final failedCheckpoint = {
          ...nextCheckpoint,
          'execution': {
            ...nextCheckpoint['execution'] as Map,
            'handoff_id': '9' * 64,
          },
        };
        await expectLater(
          nextRuntime.adoptWorkspaceFromLocal(
            record: serverFiles.registry.record,
            checkpoint: failedCheckpoint,
          ),
          throwsStateError,
        );
        final failed = await nextRuntime.readWorkspaceExecution(
          serverFiles.registry.record,
        );
        expect(failed!['revoked'], isTrue);
        expect(failed['enabled'], isFalse);
        final rejected = serverFiles.executionSeen.lastWhere(
          (execution) => execution['preparing_start'] == true,
        );
        expect(rejected['runner_assignment'], isNot(assignment));
        expect(rejected['continuing'], isFalse);
        await nextRuntime.adoptWorkspaceFromLocal(
          record: serverFiles.registry.record,
          checkpoint: failedCheckpoint,
        );
        expect(
          serverFiles.actions.where((a) => a == 'begin_owner_workflow'),
          hasLength(2),
        );
      } finally {
        await f.close();
        await serverFiles.close();
      }
    },
  );

  test(
    'remote status and adoption replay remain readable during a blocked cycle',
    () async {
      final source = await Fixture.create();
      final server = await Fixture.create();
      final entered = Completer<void>(), release = Completer<void>();
      Future<Map<String, dynamic>>? cycle;
      PluginWorkspaceRuntime? runtime;
      try {
        final local = source.runtime();
        await source.enable();
        await local.runWorkspaceAction(
          record: source.registry.record,
          action: 'open',
        );
        final checkpoint = await legacyVpsCheckpoint(
          files: source.files,
          owner: source.owner,
          record: source.registry.record,
          executorId: 'e' * 64,
        );
        runtime = server.runtime(
          executionHost: 'vps',
          executionIdentity: 'e' * 64,
        );
        await runtime.adoptWorkspaceFromLocal(
          record: server.registry.record,
          checkpoint: checkpoint,
        );
        final binding = {
          'owner': server.owner,
          'plugin_id': server.registry.record.pluginId,
          'package_id': server.registry.record.id,
          'package_digest': server.registry.digest,
          'executor_id': 'e' * 64,
        };
        final root =
            await UserVisibleDataDirectoryService(
              homeOverride: server.home.path,
            ).rootDirectory();
        WorkspaceRunner runner(PluginWorkspaceRuntime host) => WorkspaceRunner(
          root: root,
          registry: server.registry,
          binding: binding,
          runtime: host,
        );
        final directory = await server.files.capsuleDirForHex(server.owner);
        Future<List<String?>> retainedBytes() => Future.wait([
          for (final file in [
            'workspace.v1.json',
            'external_effects.v1.json',
            'workspace-execution.v1.json',
          ])
            server.files.readPluginState(
              directory,
              server.registry.record.pluginId!,
              file,
            ),
        ]);
        server.onSend = () async {
          entered.complete();
          await release.future;
        };
        cycle = runtime.runScheduledWorkspaceCycle(server.registry.record);
        await entered.future.timeout(const Duration(seconds: 2));
        final retained = await retainedBytes();
        // A replacement schema and requests proposed by open are presentation
        // output only; neither may overwrite or advance the in-flight workflow.
        server.newSchema = server.requestOnOpen = true;
        final status = await runner(runtime)
            .dispatch({...binding, 'command': 'status'})
            .timeout(const Duration(seconds: 2));
        expect(status['view']['message'], 'Ready');
        expect(status['view']['execution']['running'], isTrue);
        expect(status['observation_error'], isNull);
        expect(await retainedBytes(), retained);
        expect(server.sends, 1);
        expect(server.received, isEmpty);
        await runner(runtime)
            .dispatch({
              ...binding,
              'command': 'adopt',
              'checkpoint': checkpoint,
            })
            .timeout(const Duration(seconds: 2));
        expect(await retainedBytes(), retained);
        await expectLater(
          runner(runtime).dispatch({
            ...binding,
            'command': 'adopt',
            'checkpoint': {...checkpoint, 'workspace': '{"different":true}'},
          }),
          throwsStateError,
        );
        expect(await retainedBytes(), retained);

        // A lost Stop acknowledgement still travels with the frozen checkpoint
        // without waiting for the network response or renewing authority.
        server.chain = true;
        await runner(runtime)
            .dispatch({
              ...binding,
              'command': 'adopt',
              'checkpoint': {
                ...checkpoint,
                'execution': {
                  ...checkpoint['execution'] as Map,
                  'enabled': false,
                  'revoked': true,
                },
              },
            })
            .timeout(const Duration(seconds: 2));
        final stopped = await runner(
          runtime,
        ).dispatch({...binding, 'command': 'status'});
        expect(stopped['view']['execution']['running'], isFalse);
        expect(stopped['view']['execution']['revoked'], isTrue);
        expect((await retainedBytes()).take(2), retained.take(2));
        release.complete();
        await cycle;
        expect(server.sends, 1);
        expect(server.received.last['outcome'], 'not_dispatched');

        final completed = await retainedBytes();
        final restarted = server.runtime(
          executionHost: 'vps',
          executionIdentity: 'e' * 64,
        );
        final reopened = await runner(
          restarted,
        ).dispatch({...binding, 'command': 'status'});
        expect(reopened['view']['execution']['revoked'], isTrue);
        expect(await retainedBytes(), completed);
        expect(server.sends, 1);
      } finally {
        if (!release.isCompleted) release.complete();
        await cycle;
        await runtime?.drainWorkspaceActions(server.registry.record.pluginId!);
        await source.close();
        await server.close();
      }
    },
  );

  test(
    'concurrent VPS viewers share one render and refresh after it',
    () async {
      final fixture = await Fixture.create();
      addTearDown(fixture.close);
      final runtime = _StatusRuntime();
      final binding = {
        'owner': runtime.activeCapsuleRootHex(),
        'plugin_id': fixture.registry.record.pluginId,
        'package_id': fixture.registry.record.id,
        'package_digest': fixture.registry.digest,
        'executor_id': runtime.executionIdentity,
      };
      final runner = WorkspaceRunner(
        root: fixture.home,
        registry: fixture.registry,
        binding: binding,
        runtime: runtime,
      );
      final status = {...binding, 'command': 'status'};
      final views = Future.wait([
        runner.dispatch(status),
        runner.dispatch({...status, 'handoff_id': runtime.grant['handoff_id']}),
      ]);
      try {
        await runtime.concurrentReads.future.timeout(
          const Duration(seconds: 2),
        );
        // Both authority reads have begun. Let their await continuations enter
        // the render before opening the gate, without relying on elapsed time.
        await Future<void>(() {});
        expect(runtime.renders, 1);
      } finally {
        runtime.finishRender.complete();
        await views;
      }
      final [owner, viewer] = await views;
      expect(viewer['view'], owner['view']);
      expect(viewer['handoff_id'], runtime.grant['handoff_id']);
      expect((await runner.dispatch(status))['view'], {'render': 2});
    },
  );

  for (final change in ['replace', 'remove', 'owner', 'revoke']) {
    test('read-only presentation rechecks $change during rendering', () async {
      final f = await Fixture.create();
      addTearDown(f.close);
      final runtime = f.runtime();
      await f.enable();
      await runtime.runWorkspaceAction(
        record: f.registry.record,
        action: 'open',
      );
      final retained = await f.state();
      f.newSchema = f.requestOnOpen = true;
      f.onInvoke = (_) async {
        switch (change) {
          case 'replace':
            f.registry.digest = 'c' * 64;
          case 'remove':
            f.registry.installed = false;
          case 'owner':
            f.owner = 'c' * 64;
          case 'revoke':
            await f.changeGrant((grant) {
              grant['revoked'] = true;
              grant['enabled'] = false;
              grant['revision'] = (grant['revision'] as int) + 1;
            });
        }
      };
      final observation = runtime.runWorkspaceAction(
        record: f.registry.record,
        action: 'open',
        readOnly: true,
      );
      if (change == 'revoke') {
        final view = await observation;
        expect(view['execution']['revoked'], isTrue);
        expect(view['execution']['running'], isFalse);
      } else {
        await expectLater(observation, throwsStateError);
      }
      expect(await f.state(), retained);
      expect(f.sends, 0);
    });
  }

  for (final operation in [
    'connect',
    'bootstrap',
    'update',
    'failedUpdate',
    'interruptedUpdate',
    'signedUpdate',
    'equalWithDuplicate',
    'equalWithRollback',
  ]) {
    test(
      'VPS $operation changes only its authorized installation scope',
      () async {
        final home = await Directory.systemTemp.createTemp('hivra_connect_');
        addTearDown(() => home.delete(recursive: true));
        final base = '${home.path}/runtime';
        final data = '${home.path}/data';
        final ssh = '${home.path}/ssh';
        final startStage = '${home.path}/run/hivra-workspace-start';
        await Directory('${home.path}/run').create();
        final commands = Directory('${home.path}/commands');
        await commands.create();
        await Directory(data).create();
        await Directory(ssh).create();
        final calls = File('${home.path}/service-calls');
        await calls.writeAsString('');
        final buildFiles = {
          'bin/hivra-workspace-runner': 'candidate runtime',
          'bin/libhivra_ffi.so': 'candidate library',
          'hivra-workspace-runner.service': 'candidate unit',
          'BUILD-METADATA.txt':
              'source_commit=${'a' * 40}\nsource_tree=${'b' * 40}\n'
              'source_dirty=0\nplatform=linux-x64\nworkspace_protocol=1\n'
              'rust=1.93.0\ndart=3.13.3\n',
        };
        List<int> pack(Map<String, String> files) {
          final archive =
              Archive()
                ..addFile(
                  ArchiveFile('./', 0, <int>[])
                    ..isFile = false
                    ..mode = 0x1ed,
                )
                ..addFile(
                  ArchiveFile('./bin/', 0, <int>[])
                    ..isFile = false
                    ..mode = 0x1ed,
                );
          for (final item in files.entries) {
            archive.addFile(ArchiveFile.string('./${item.key}', item.value));
          }
          return GZipEncoder().encode(TarEncoder().encode(archive))!;
        }

        final bytes = pack(buildFiles);
        final protected = <File, List<int>>{};
        final same = operation.startsWith('equal');
        final signed = operation == 'signedUpdate';
        final bootstrap = operation == 'bootstrap' || signed;
        final interrupted = operation == 'interruptedUpdate';
        final failsReadiness = operation == 'failedUpdate' || interrupted;
        final update = operation == 'update' || failsReadiness;
        final unit = File('${home.path}/service');
        final publisher = '${home.path}/publisher';
        String? signer;
        if (signed) {
          final key = await Process.run('ssh-keygen', [
            '-q',
            '-t',
            'ed25519',
            '-N',
            '',
            '-f',
            publisher,
          ]);
          expect(key.exitCode, 0, reason: '${key.stderr}');
          final public = (await File('$publisher.pub').readAsString()).split(
            ' ',
          );
          signer = 'hivra-runtime ${public[0]} ${public[1]}';
        }
        if (!bootstrap) {
          await Directory('$base/current/bin').create(recursive: true);
          for (final path in [
            '$base/current/bin/hivra-workspace-runner',
            '$base/current/hivra-workspace-runner.service',
            '$base/control',
            '$data/runner.json',
            '$data/credentials.json',
          ]) {
            final f = File(path);
            await f.writeAsString('retained ${f.uri.pathSegments.last}');
            if (!same || !path.startsWith('$base/current/')) {
              protected[f] = await f.readAsBytes();
            }
          }
          await Process.run('chmod', [
            '755',
            '$base/current/bin/hivra-workspace-runner',
            '$base/control',
          ]);
          await File(
            '$base/current/hivra-workspace-runner.service',
          ).copy(unit.path);
          if (failsReadiness) protected[unit] = await unit.readAsBytes();
          if (interrupted) {
            await Directory('$base/current').rename('$base/previous');
            await Directory('$base/staging').create();
            await File(
              '$base/staging/transfer',
            ).writeAsString('partial upload');
          }
        }
        if (same) {
          await Directory('$base/previous/bin').create(recursive: true);
          for (final item in buildFiles.entries) {
            final file = File('$base/current/${item.key}');
            await file.writeAsString(item.value);
            protected[file] = await file.readAsBytes();
            await File('$base/previous/${item.key}').writeAsString(item.value);
          }
          await unit.writeAsString(
            buildFiles['hivra-workspace-runner.service']!,
          );
          if (operation == 'equalWithRollback') {
            final library = File('$base/previous/bin/libhivra_ffi.so');
            await library.writeAsString('different rollback library');
            protected[library] = await library.readAsBytes();
          }
        }
        final keys = File('$ssh/authorized_keys');
        await keys.writeAsString('retained owner key\n');
        if (failsReadiness) protected[keys] = await keys.readAsBytes();
        for (final entry
            in <String, String>{
              'id': 'if [ "\$1" = -u ]; then printf 0; fi',
              'uname':
                  'if [ "\$1" = -s ]; then printf Linux; else printf x86_64; fi',
              'flock': 'exit 0',
              'systemctl': '''
if [ "\$1" = is-enabled ]; then
  [ -f "\$HIVRA_TEST_CONTROL_LOG.enabled" ]
  exit \$?
fi
printf '%s\\n' "\$*" >> "\$HIVRA_TEST_CONTROL_LOG"
case "\$1" in
  enable) touch "\$HIVRA_TEST_CONTROL_LOG.enabled" ;;
  disable) rm -f "\$HIVRA_TEST_CONTROL_LOG.enabled" ;;
esac
if [ "\$1" = start ] && grep -Fxq 'candidate runtime' '$base/current/bin/hivra-workspace-runner'; then
  if [ '${failsReadiness ? 1 : 0}' = 1 ]; then exit 1; fi
fi''',
              'useradd': 'exit 91',
              'runuser': 'exit 92',
              'sha256sum':
                  Platform.isMacOS
                      ? 'exec /usr/bin/shasum -a 256 "\$@"'
                      : 'exec /usr/bin/sha256sum "\$@"',
              'install':
                  'if [ "\$1" = -d ]; then for last do :; done; exec /usr/bin/install -d -m 700 "\$last"; fi\nexec /usr/bin/install "\$@"',
            }.entries) {
          final f = File('${commands.path}/${entry.key}');
          await f.writeAsString('#!/bin/sh\n${entry.value}\n');
          await Process.run('chmod', ['755', f.path]);
        }
        Future<ProcessResult> install({required bool withArchive}) {
          final script = PluginWorkspaceRemoteService.installationScript(
                bytes,
                sha256.convert(bytes).toString(),
                'ssh-ed25519 AAAA hivra-workspace-${'f' * 64}',
                'f' * 64,
                reinstall: update || same,
                includeArchive: withArchive,
                updateSigner: signer,
              )
              .replaceAll('/opt/hivra-workspace', base)
              .replaceAll('/var/lib/hivra-workspace', data)
              .replaceAll('/run/hivra-workspace-start', startStage)
              .replaceAll('/root/.ssh', ssh)
              .replaceAll(
                '/etc/systemd/system/hivra-workspace-runner.service',
                '${home.path}/service',
              );
          expect(script.contains(base64Encode(bytes)), withArchive);
          return Process.run(
            '/bin/sh',
            ['-c', script],
            environment: {
              'PATH': '${commands.path}:${Platform.environment['PATH']}',
              'HIVRA_TEST_CONTROL_LOG': calls.path,
            },
          );
        }

        var result = await install(withArchive: false);
        if (bootstrap || update) {
          expect(result.exitCode, 0, reason: '${result.stderr}');
          expect(jsonDecode(result.stdout as String), {
            'archive_required': true,
          });
          expect(await calls.readAsString(), isEmpty);
          expect(Directory('$base/staging').existsSync(), interrupted);
          if (bootstrap) expect(Directory(base).existsSync(), isFalse);
          result = await install(withArchive: true);
        }
        if (failsReadiness) {
          expect(result.exitCode, isNot(0));
          expect(result.stdout, isEmpty);
          expect(
            (await calls.readAsLines()).where(
              (call) => call.startsWith('start '),
            ),
            hasLength(2),
          );
          for (final file in protected.entries) {
            expect(
              await file.key.readAsBytes(),
              file.value,
              reason: file.key.path,
            );
          }
          expect(Directory('$base/staging').existsSync(), isFalse);
          expect(Directory('$base/previous').existsSync(), isFalse);
          expect(File('$base/current/control.next').existsSync(), isFalse);
          return;
        }
        expect(result.exitCode, 0, reason: '${result.stderr}');
        expect(jsonDecode(result.stdout as String), {'connected': true});
        expect(await keys.readAsString(), contains('retained owner key'));
        expect(
          await keys.readAsString(),
          contains('hivra-workspace-${'f' * 64}'),
        );
        Future<({int exitCode, String output, String errors})> runControl(
          String command,
          String input, {
          String? executor,
        }) async {
          final process = await Process.start(
            '$base/control',
            [executor ?? 'f' * 64],
            environment: {
              'PATH': '${commands.path}:${Platform.environment['PATH']}',
              'HIVRA_TEST_CONTROL_LOG': calls.path,
              'SSH_ORIGINAL_COMMAND': command,
            },
          );
          final output = process.stdout.transform(utf8.decoder).join();
          final errors = process.stderr.transform(utf8.decoder).join();
          process.stdin.write(input);
          await process.stdin.close();
          return (
            exitCode: await process.exitCode,
            output: await output,
            errors: await errors,
          );
        }

        if (signed) {
          final control = File('$base/control');
          final binding = File('$data/runner.json');
          await binding.writeAsString(jsonEncode({'executor_id': 'f' * 64}));
          final execution = File('$data/retained-grant');
          await execution.writeAsString(
            'original handoff, settings and expiry',
          );
          final credentials = File('$data/credentials.json');
          await credentials.writeAsString('retained credential');
          for (final file in [
            control,
            unit,
            binding,
            execution,
            credentials,
            keys,
            File('$base/runner-signers'),
          ]) {
            protected[file] = await file.readAsBytes();
          }
          await control.writeAsString(
            '#!/bin/sh\npayload=\$base/.start.payload\n',
          );
          final beforeRestore = await calls.readAsString();
          final restored = await install(withArchive: false);
          expect(restored.exitCode, 0, reason: '${restored.stderr}');
          expect(jsonDecode(restored.stdout as String), {'connected': true});
          expect(await calls.readAsString(), beforeRestore);
          expect(await control.readAsBytes(), protected[control]);
          List<int> candidate({String? service}) => pack({
            ...buildFiles,
            'bin/hivra-workspace-runner': 'signed replacement',
            if (service != null) 'hivra-workspace-runner.service': service,
          });
          Future<List<int>> sign(List<int> archive) async {
            final file = File(
              '${home.path}/update-${sha256.convert(archive)}.tar.gz',
            );
            await file.writeAsBytes(archive);
            final signature = await Process.run('ssh-keygen', [
              '-Y',
              'sign',
              '-n',
              'hivra-workspace-runner@hivra.space',
              '-f',
              publisher,
              file.path,
            ]);
            expect(signature.exitCode, 0, reason: '${signature.stderr}');
            return File('${file.path}.sig').readAsBytes();
          }

          Future<Map<String, dynamic>> apply(
            List<int> archive,
            List<int> signature, {
            String? executor,
          }) async {
            final result = await runControl(
              'update-runtime',
              '${base64Encode(signature)}\n${base64Encode(archive)}\n',
              executor: executor,
            );
            expect(result.exitCode, 0, reason: result.errors);
            return Map<String, dynamic>.from(jsonDecode(result.output) as Map);
          }

          final before = await calls.readAsString();
          final next = candidate();
          final signature = await sign(next);
          expect(await apply(next, signature, executor: '9' * 64), {
            'error': 'different_executor',
          });
          final changedService = candidate(service: 'different systemd unit');
          expect(await apply(changedService, signature), {
            'error': 'invalid_signature',
          });
          expect(await apply(changedService, await sign(changedService)), {
            'error': 'service_changed',
          });
          expect(await calls.readAsString(), before);
          final receipt = {'runtime_sha256': sha256.convert(next).toString()};
          expect(await apply(next, signature), receipt);
          expect(Directory('$base/previous').existsSync(), isFalse);
          expect(await apply(next, signature), receipt);
          expect(
            await File(
              '$base/current/bin/hivra-workspace-runner',
            ).readAsString(),
            'signed replacement',
          );
          expect(Directory('$base/previous').existsSync(), isFalse);
          expect(
            (await calls.readAsLines()).where(
              (call) => call.startsWith('stop '),
            ),
            hasLength(1),
          );
          for (final file in protected.entries) {
            expect(
              await file.key.readAsBytes(),
              file.value,
              reason: file.key.path,
            );
          }
          expect(Directory('$base/staging').existsSync(), isFalse);
          return;
        }
        final serviceCalls = await calls.readAsString();
        if (operation == 'connect' || same) {
          expect(serviceCalls, isEmpty);
          for (final f in protected.entries) {
            expect(await f.key.readAsBytes(), f.value);
          }
          if (same) {
            expect(
              Directory('$base/previous').existsSync(),
              operation == 'equalWithRollback',
            );
            expect(Directory('$base/staging').existsSync(), isFalse);
            final keyModified = await keys.lastModified();
            final repeated = await install(withArchive: false);
            expect(repeated.exitCode, 0, reason: '${repeated.stderr}');
            expect(jsonDecode(repeated.stdout as String), {'connected': true});
            expect(await calls.readAsString(), isEmpty);
            expect(await keys.lastModified(), keyModified);
          }
        } else {
          expect(
            await File(
              '$base/current/bin/hivra-workspace-runner',
            ).readAsString(),
            'candidate runtime',
          );
          if (operation == 'bootstrap') {
            expect(serviceCalls, isNot(contains('start ')));
            expect(serviceCalls, isNot(contains('stop ')));
            expect(File('$data/runner.json').existsSync(), isFalse);
            expect(File('$data/credentials.json').existsSync(), isFalse);
            // The fake check-setup command fails. Even this early rejection
            // must not call Stop or leave the request contents on disk.
            await Directory(startStage).create();
            await File('$startStage/stale').writeAsString('interrupted check');
            final legacyUpload = File('$base/.start.payload');
            await legacyUpload.writeAsString('obsolete upload');
            final rejected = await runControl(
              'setup-checked',
              'rejected input',
            );
            expect(rejected.exitCode, 0, reason: rejected.errors);
            expect(jsonDecode(rejected.output), {'error': 'start_rejected'});
            expect(await calls.readAsString(), serviceCalls);
            expect(Directory(startStage).existsSync(), isFalse);
            expect(legacyUpload.existsSync(), isFalse);

            final assignment = File('$data/runner.json');
            final binding = jsonEncode({'executor_id': 'f' * 64});
            await File('${commands.path}/runuser').writeAsString('''
#!/bin/sh
shift 3
exec "\$@"
''');
            await File(
              '$base/current/bin/hivra-workspace-runner',
            ).writeAsString('''
#!/bin/sh
set -eu
case "\$1" in
  check-setup)
    [ "\$(cat)" = 'candidate upload' ]
    [ "\$TMPDIR" = '$startStage/check' ]
    [ -d "\$2" ]
    printf 'prepared' >"\$TMPDIR/candidate"
    ;;
  setup)
    [ "\$(cat)" = 'candidate upload' ]
    [ -f '$startStage/check/candidate' ]
    printf '%s' '$binding' >'${assignment.path}'
    printf '%s' '$binding'
    ;;
  request)
    [ "\$HIVRA_WORKSPACE_COMMAND" = forget ]
    printf '%s' '$binding'
    ;;
  *) exit 64 ;;
esac
''');
            for (var iteration = 0; iteration < 2; iteration++) {
              await calls.writeAsString('');
              final started = await runControl(
                'setup-checked',
                'candidate upload',
              );
              expect(started.exitCode, 0, reason: started.errors);
              expect(started.output, binding);
              expect(await assignment.readAsString(), binding);
              expect(Directory(startStage).existsSync(), isFalse);
              expect(await calls.readAsLines(), [
                if (iteration == 1) 'enable hivra-workspace-runner.service',
                'stop hivra-workspace-runner.service',
                'start hivra-workspace-runner.service',
              ]);
              if (iteration == 0) {
                final executor = 'f' * 64;
                final retainedKeys =
                    'retained owner key\n'
                    'ssh-ed25519 same-label hivra-workspace-$executor\n'
                    'restrict,command="$base/control ${'e' * 64}" '
                    'ssh-ed25519 second-device hivra-workspace-${'e' * 64}\n';
                await keys.writeAsString(
                  retainedKeys.substring('retained owner key\n'.length),
                  mode: FileMode.append,
                );
                final before = await keys.readAsString();
                final rejected = await runControl('finish-uninstall', '');
                expect(rejected.exitCode, isNot(0));
                expect(await keys.readAsString(), before);
                final forgotten = await runControl(
                  'uninstall',
                  'remove assignment',
                );
                expect(forgotten.exitCode, 0, reason: forgotten.errors);
                expect(forgotten.output, binding);
                expect(Directory(data).existsSync(), isFalse);
                final retried = await runControl('uninstall', '');
                expect(retried.exitCode, 0, reason: retried.errors);
                expect(retried.output, binding);
                expect(await keys.readAsString(), before);
                final revoked = await runControl('finish-uninstall', '');
                expect(revoked.exitCode, 0, reason: revoked.errors);
                expect(jsonDecode(revoked.output), {'key_revoked': true});
                expect(await keys.readAsString(), retainedKeys);
                expect(Directory(ssh).listSync().map((entry) => entry.path), [
                  keys.path,
                ]);
                final stale = await runControl(
                  'setup-checked',
                  'candidate upload',
                );
                expect(stale.exitCode, isNot(0));
                expect(Directory(data).existsSync(), isFalse);
                final reconnected = await install(withArchive: false);
                expect(
                  reconnected.exitCode,
                  0,
                  reason: '${reconnected.stderr}',
                );
              }
            }
          } else {
            expect(
              serviceCalls,
              contains('stop hivra-workspace-runner.service'),
            );
            expect(
              serviceCalls,
              contains('start hivra-workspace-runner.service'),
            );
            expect(Directory('$base/staging').existsSync(), isFalse);
            expect(Directory('$base/previous').existsSync(), isFalse);
            for (final f in protected.entries.where(
              (e) => e.key.path.startsWith(data),
            )) {
              expect(await f.key.readAsBytes(), f.value);
            }
          }
        }
      },
    );
  }

  test('status before adoption does not initialize a workspace', () async {
    final f = await Fixture.create();
    addTearDown(f.close);
    final root =
        await UserVisibleDataDirectoryService(
          homeOverride: f.home.path,
        ).rootDirectory();
    final binding = {
      'owner': f.owner,
      'plugin_id': f.registry.record.pluginId,
      'package_id': f.registry.record.id,
      'package_digest': f.registry.digest,
      'executor_id': 'e' * 64,
    };
    final vacant = await f.home.createTemp('vacant-');
    expect((await Process.run('chmod', ['700', vacant.path])).exitCode, 0);
    final request = {...binding, 'command': 'status'};
    final readiness = await WorkspaceRunner.request(vacant, request);
    expect(readiness['ok'], isTrue);
    expect(readiness['result']['runner']['state'], 'not_started');
    expect(readiness['result']['view'], isNull);
    expect(await vacant.list().isEmpty, isTrue);
    final adoption = await WorkspaceRunner.request(vacant, {
      ...binding,
      'command': 'adopt',
      'checkpoint': <String, dynamic>{},
    });
    expect(adoption['result']['runner']['state'], 'not_started');
    expect(adoption['result']['view'], isNull);
    expect(await vacant.list().isEmpty, isTrue);
    await expectLater(
      WorkspaceRunner.request(vacant, {...request, 'handoff_id': 'invalid'}),
      throwsFormatException,
    );
    final revoke = {
      ...binding,
      'command': 'execution',
      'handoff_id': 'b' * 64,
      'enabled': false,
      'revoke': true,
      'settings': <String, dynamic>{},
      'scope': null,
      'expires_at_ms': null,
      'expected_revision': null,
    };
    await expectLater(
      WorkspaceRunner.request(vacant, {...revoke, 'revoke': false}),
      throwsFormatException,
    );
    final absent = await WorkspaceRunner.request(vacant, revoke);
    expect(absent['ok'], isTrue);
    expect(absent['result']['runner']['state'], 'not_started');
    expect(absent['result']['handoff_id'], revoke['handoff_id']);
    expect(absent['result']['view'], isNull);
    expect(
      (await vacant.list().toList()).map(
        (entry) => entry.uri.pathSegments.last,
      ),
      ['runner.lock'],
    );
    final journal = File('${vacant.path}/$workspacePendingSetupPath');
    final stagedBinding = File('${journal.parent.path}/runner.json');
    await stagedBinding.create(recursive: true);
    await stagedBinding.writeAsString(jsonEncode(binding));
    expect(
      (await WorkspaceRunner.request(
        vacant,
        request,
      ))['result']['runner']['state'],
      'not_started',
    );
    expect(
      (await WorkspaceRunner.request(vacant, {
        ...binding,
        'command': 'adopt',
        'checkpoint': <String, dynamic>{},
      }))['result']['runner']['state'],
      'not_started',
    );
    final stagedRevoke = await WorkspaceRunner.request(vacant, revoke);
    expect(stagedRevoke['result']['runner']['state'], 'not_started');
    expect(stagedRevoke['result']['handoff_id'], revoke['handoff_id']);
    expect(await stagedBinding.exists(), isTrue);
    await journal.writeAsString('{}');
    await expectLater(
      WorkspaceRunner.request(vacant, revoke),
      throwsA(isA<SocketException>()),
    );
    await journal.delete();
    await File('${vacant.path}/runner.json').writeAsString(jsonEncode(binding));
    await expectLater(
      WorkspaceRunner.request(vacant, request),
      throwsA(isA<SocketException>()),
    );
    await expectLater(
      WorkspaceRunner.request(vacant, revoke),
      throwsA(isA<SocketException>()),
    );
    final runner = WorkspaceRunner(
      root: root,
      registry: f.registry,
      binding: binding,
      runtime: f.runtime(executionHost: 'vps', executionIdentity: 'e' * 64),
    );
    final status = await runner.dispatch({...binding, 'command': 'status'});
    expect(status['view'], isNull);
    expect(f.actions, isEmpty);
    expect(f.sends, 0);
    expect((await f.files.capsuleDirForHex(f.owner)).existsSync(), isFalse);
  });

  test(
    'read-only local presentation retains delegated state without execution',
    () async {
      final f = await Fixture.create();
      addTearDown(f.close);
      await f.enable();
      await legacyVpsCheckpoint(
        files: f.files,
        owner: f.owner,
        record: f.registry.record,
        executorId: 'e' * 64,
      );
      final before = await f.state();
      final grant = await f.runtime().readWorkspaceExecution(
        f.registry.record,
        enforceHost: false,
      );
      f.requestOnOpen = true;
      f.onReadSecrets =
          () async => fail('Observation must not open credentials');
      final view = await f.runtime().runWorkspaceAction(
        record: f.registry.record,
        action: 'open',
        readOnly: true,
      );
      expect(view['title'], f.registry.record.displayName);
      expect(view['execution']['running'], isFalse);
      expect(f.executionSeen.last['running'], isFalse);
      expect(f.executionSeen.last['enabled'], isFalse);
      expect(await f.state(), before);
      expect(
        await f.runtime().readWorkspaceExecution(
          f.registry.record,
          enforceHost: false,
        ),
        grant,
      );
      expect(f.sends, 0);
      await expectLater(
        f.runtime().runWorkspaceAction(
          record: f.registry.record,
          action: 'run',
        ),
        throwsStateError,
      );
    },
  );

  test(
    'delegated choices read locally without state, secrets or changes to execution',
    () async {
      final f = await Fixture.create();
      addTearDown(f.close);
      await f.enable();
      final runtime = f.runtime();
      await legacyVpsCheckpoint(
        files: f.files,
        owner: f.owner,
        record: f.registry.record,
        executorId: 'e' * 64,
      );
      final before = await f.state();
      final grant = await runtime.readWorkspaceExecution(
        f.registry.record,
        enforceHost: false,
      );
      f.onReadSecrets = () async => fail('Choices must not open credentials');
      final readAccess = {
        'version': 2,
        'network': [
          {
            'origin': f.origin,
            'methods': ['GET'],
          },
        ],
      };
      Future<Map<String, dynamic>> load({bool approved = false}) =>
          runtime.runWorkspaceAction(
            record: f.registry.record,
            action: 'run',
            choiceAccess: readAccess,
            choiceAccessApproved: approved,
          );

      f.method = 'GET';
      await load();
      expect(f.sends, 1);
      expect(f.executionSeen.last, {
        'running': false,
        'enabled': false,
        'scope': null,
      });
      expect(await f.state(), before);
      expect(
        await runtime.readWorkspaceExecution(
          f.registry.record,
          enforceHost: false,
        ),
        grant,
      );

      f.method = 'POST';
      await expectLater(load(approved: true), throwsStateError);
      f.method = 'GET';
      f.credential = 'default';
      await expectLater(load(approved: true), throwsStateError);
      f.credential = null;
      expect(f.sends, 1);

      final expiredAt = DateTime.now().millisecondsSinceEpoch - 1000;
      await f.changeGrant((grant) => grant['expires_at_ms'] = expiredAt);
      await load();
      expect(f.sends, 1);
      expect(f.received.last['outcome'], 'not_dispatched');
      await load(approved: true);
      expect(f.sends, 2);
      expect(await f.state(), before);
      expect(
        await runtime.readWorkspaceExecution(
          f.registry.record,
          enforceHost: false,
        ),
        {...grant!, 'expires_at_ms': expiredAt},
      );

      f.onInvoke = (_) async {
        f.registry.digest = 'd' * 64;
      };
      await expectLater(load(approved: true), throwsStateError);
      expect(f.sends, 2);
    },
  );

  test(
    'authorized local Start applies prepared settings once before the new cycle',
    () async {
      final f = await Fixture.create();
      addTearDown(f.close);
      await f.enable();
      final runtime = f.runtime();
      final prior = (await runtime.readWorkspaceExecution(f.registry.record))!;
      final before = await f.state();
      final selection = {'symbol': 'NEW', 'interval': 120};
      Future<Map<String, dynamic>> start(String action) =>
          runtime.setWorkspaceExecution(
            record: f.registry.record,
            enabled: true,
            expiresAtMs: null,
            expectedRevision: prior['revision'] as int,
            approvedScope: {...f.schedule, 'start_action': action},
            settings: selection,
          );

      await expectLater(start('run'), throwsStateError);
      expect(f.sends, 0);
      expect(await f.state(), before);
      expect(await runtime.readWorkspaceExecution(f.registry.record), prior);

      f.actions.clear();
      await start('start');
      expect(f.actions, ['start', 'open']);
      final startExecution = f.executionSeen.lastWhere(
        (execution) => execution['preparing_start'] == true,
      );
      expect(startExecution['preparing_start'], true);
      expect(
        startExecution['runner_generation'],
        matches(RegExp(r'^[0-9a-f]{64}$')),
      );
      expect((await f.state())['prepared_settings'], selection);
      final grant = (await runtime.readWorkspaceExecution(f.registry.record))!;
      expect(grant['scope']['interval_seconds'], 120);
      expect(grant['scope']['start_action'], isNull);
      expect(grant['settings'], selection);
      await expectLater(
        runtime.runScheduledWorkspaceCycle(
          f.registry.record,
          expectedRevision: prior['revision'] as int,
        ),
        throwsStateError,
      );
      expect(f.sends, 0);
      await runtime.runScheduledWorkspaceCycle(
        f.registry.record,
        expectedRevision: grant['revision'] as int,
      );
      expect(f.executionSeen.last['preparing_start'], isNull);
      expect(f.executionSeen.last['continuing'], isTrue);
      expect(
        f.executionSeen.last['invocation_id'],
        isNot(startExecution['invocation_id']),
      );
      expect(
        f.executionSeen.last['runner_generation'],
        startExecution['runner_generation'],
      );
      expect(f.sends, 1);
      expect(f.actions.where((a) => a == 'start'), hasLength(1));
      expect(f.settingsSeen.last, selection);
    },
  );

  for (final host in ['local', 'vps']) {
    test(
      'scheduled background GET yields and is delivered once on a later $host tick',
      () async {
        final f = await Fixture.create();
        addTearDown(f.close);
        f.method = 'GET';
        f.extraRequest = {'background': true};
        final began = Completer<void>();
        final transport = Completer<void>();
        f.onSend = () async {
          if (!began.isCompleted) began.complete();
          await transport.future;
        };
        f.onReadSecrets =
            () async => fail('Public history requested credentials');
        await f.enable();
        final executor = 'e' * 64;
        if (host == 'vps') {
          await f.changeGrant((grant) {
            grant['executor'] = 'vps';
            grant['executor_id'] = executor;
          });
        }
        final runtime = f.runtime(
          executionHost: host,
          executionIdentity: host == 'vps' ? executor : null,
        );
        Future<void> cycle() async {
          await runtime
              .runScheduledWorkspaceCycle(f.registry.record)
              .timeout(const Duration(seconds: 2));
        }

        await cycle();
        await began.future.timeout(const Duration(seconds: 2));
        await cycle();
        expect(f.received.map((r) => r['outcome']), ['pending', 'pending']);
        expect(f.sends, 1);
        transport.complete();
        await cycle();
        expect(f.received.last['outcome'], 'response');
        expect(f.received.last['body'], 'arbitrary service bytes');
        expect(f.sends, 1);
        await cycle();
        expect(f.received.last['outcome'], 'pending');
        expect(f.sends, 2);
        // Each run action and continuation still passed through the serial state lease.
        expect((await f.state())['private_schema'], {'pending': true});
      },
    );
  }

  test('a background request cannot use a signed or mutating grant', () async {
    final f = await Fixture.create();
    addTearDown(f.close);
    f.extraRequest = {'background': true};
    await f.enable();
    final runtime = f.runtime();
    await expectLater(
      runtime.runScheduledWorkspaceCycle(f.registry.record),
      throwsStateError,
    );
    f.method = 'GET';
    f.credential = 'default';
    await expectLater(
      runtime.runScheduledWorkspaceCycle(f.registry.record),
      throwsStateError,
    );
    expect(f.sends, 0);
  });

  test(
    'Start wakes the package immediately; observation never starts a second cycle',
    () async {
      final f = await Fixture.create();
      final runtime = f.runtime(scheduleTimers: true);
      addTearDown(() async {
        runtime.stopWorkspaceScheduling(permanently: true);
        await f.close();
      });
      final permissions =
          {...f.schedule}
            ..remove('action')
            ..remove('interval_seconds');
      await runtime.setWorkspaceExecution(
        record: f.registry.record,
        enabled: true,
        expiresAtMs: null,
        approvedScope: permissions,
        credentialBindings: {
          'default': {'token': 'ref-token'},
        },
      );
      expect(f.sends, 0);
      final finished = Completer<void>();
      f.onInvoke = (action) async {
        if (action == 'finish_custom_operation') finished.complete();
      };
      await runtime.setWorkspaceExecution(
        record: f.registry.record,
        enabled: true,
        expiresAtMs: null,
        expectedRevision: 1,
        approvedScope: {...f.schedule, 'interval_seconds': 1800},
      );
      await finished.future.timeout(const Duration(seconds: 2));
      final observed = await runtime.runWorkspaceAction(
        record: f.registry.record,
        action: 'open',
      );
      expect(observed['execution']['last_result'], 'response');
      expect(f.sends, 1);
      runtime.stopWorkspaceScheduling();
      await runtime.resumeWorkspaceScheduling(f.registry.record);
      await runtime.runWorkspaceAction(
        record: f.registry.record,
        action: 'open',
      );
      // Give a zero-delay wake an opportunity to run: restoration must retain
      // the interval rather than treating process/UI recovery as a new Start.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(f.actions.where((action) => action == 'run'), hasLength(1));
      expect(f.sends, 1);
      expect(
        (await runtime.readWorkspaceExecution(f.registry.record))!['revision'],
        2,
      );
    },
  );

  test(
    'immediate Start still checks revocation and package replacement before dispatch',
    () async {
      for (final replace in [false, true]) {
        final f = await Fixture.create();
        final runtime = f.runtime(scheduleTimers: true);
        final entered = Completer<void>();
        final release = Completer<void>();
        f.onInvoke = (action) async {
          if (action == 'run') {
            entered.complete();
            await release.future;
          }
        };
        try {
          await runtime.setWorkspaceExecution(
            record: f.registry.record,
            enabled: true,
            expiresAtMs: null,
            approvedScope: f.schedule,
            credentialBindings: {
              'default': {'token': 'ref-token'},
            },
          );
          await entered.future.timeout(const Duration(seconds: 2));
          Future<Map<String, dynamic>>? stopped;
          if (replace) {
            f.registry.digest = 'c' * 64;
          } else {
            stopped = runtime.setWorkspaceExecution(
              record: f.registry.record,
              enabled: false,
              revoke: true,
              expiresAtMs: null,
            );
            for (var i = 0; i < 100; i++) {
              if ((await runtime.readWorkspaceExecution(
                    f.registry.record,
                  ))?['revoked'] ==
                  true) {
                break;
              }
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            expect(
              (await runtime.readWorkspaceExecution(
                f.registry.record,
              ))?['revoked'],
              true,
            );
          }
          release.complete();
          await stopped;
          // The serialized read waits for the interrupted first cycle to end.
          await runtime.runWorkspaceAction(
            record: f.registry.record,
            action: 'open',
          );
          expect(f.sends, 0);
        } finally {
          if (!release.isCompleted) release.complete();
          runtime.stopWorkspaceScheduling(permanently: true);
          await f.close();
        }
      }
    },
  );

  test(
    'direct Start reserves its VPS without a local grant or a duplicate setup',
    () async {
      for (final fault in [
        'none',
        'secret',
        'other executor',
        'destination',
        'lost reply',
      ]) {
        final nextDeadline =
            DateTime.now().add(const Duration(hours: 2)).millisecondsSinceEpoch;
        final f = await Fixture.create();
        try {
          final bytes = utf8.encode('synthetic package transport');
          final package = File('${f.home.path}/package.zip');
          await package.writeAsBytes(bytes);
          f.registry.packagePath = package.path;
          f.registry.digest = sha256.convert(bytes).toString();
          if (fault == 'other executor') {
            await f.enable();
            await f.changeGrant((g) {
              g['executor'] = 'vps';
              g['executor_id'] = 'e' * 64;
              g['handoff_id'] = 'd' * 64;
            });
          }
          final dir = await f.files.capsuleDirForHex(f.owner);
          final connection = {
            'owner': f.owner,
            'plugin_id': f.registry.record.pluginId,
            'executor_id': 'f' * 64,
            'host': 'server.example',
            'port': 22,
            'fingerprint': 'SHA256:${'A' * 43}',
            'selected': true,
            'package_id': null,
            'package_digest': null,
          };
          await f.files.writePluginState(
            dir,
            f.registry.record.pluginId!,
            PluginWorkspaceRemoteService.connectionFile,
            jsonEncode(connection),
          );
          final calls = <String>[];
          final binding = {...connection}..removeWhere(
            (key, _) =>
                ![
                  'owner',
                  'plugin_id',
                  'executor_id',
                  'package_id',
                  'package_digest',
                ].contains(key),
          );
          binding['package_id'] = 'new-server-package';
          binding['package_digest'] = f.registry.digest;
          Map<String, dynamic>? accepted;
          final unused = UnusedWorkspacePorts();
          if (fault == 'secret') {
            unused.beforeResolve =
                () => f.changeGrant((g) {
                  g['enabled'] = false;
                  g['revision']++;
                });
          }
          if (fault == 'destination') {
            unused.beforeResolve =
                () => f.files.writePluginState(
                  dir,
                  f.registry.record.pluginId!,
                  PluginWorkspaceRemoteService.connectionFile,
                  jsonEncode({...connection, 'host': 'different.example'}),
                );
          }
          final remote = PluginWorkspaceRemoteService(
            files: f.files,
            vault: unused,
            registry: f.registry,
            requestTransport: (c, command, payload) async {
              final body = jsonDecode(utf8.decode(payload)) as Map;
              calls.add(
                command == 'request' ? body['command'] as String : command,
              );
              if (command == 'setup-checked') {
                final local = await f.runtime().readWorkspaceExecution(
                  f.registry.record,
                  enforceHost: false,
                );
                expect(local?['executor'], 'vps');
                expect(local?['enabled'], false);
                expect(local?['start_pending'], true);
                expect(body['expected_assignment'], isNull);
                expect(body['checkpoint']['workspace'], isNull);
                expect(body['checkpoint']['effects'], isNull);
                expect(body['checkpoint']['execution']['settings'], {
                  'selection': 'new-choice',
                });
                expect(
                  body['checkpoint']['execution']['expires_at_ms'],
                  nextDeadline,
                );
                expect(
                  body['checkpoint']['execution']['executor_id'],
                  'f' * 64,
                );
                accepted = Map<String, dynamic>.from(
                  body['checkpoint']['execution'] as Map,
                );
                if (fault == 'lost reply') {
                  throw const SocketException('Start reply lost');
                }
                return jsonEncode(binding);
              }
              return jsonEncode({
                'ok': true,
                'result': {
                  'binding': binding,
                  if (body.containsKey('handoff_id'))
                    'handoff_id': accepted?['handoff_id'],
                  'runner': {'state': 'running', 'execution_controls': 4},
                  'execution': accepted,
                  'view': {
                    ...presentation(),
                    'execution': {
                      'mode': 'vps',
                      'active': true,
                      'running': true,
                    },
                  },
                },
              });
            },
          );
          await remote.connect(
            owner: f.owner,
            record: f.registry.record,
            host: 'server.example',
            port: 22,
            password: '',
            trustPeer:
                (_) async => throw StateError('Saved pin must not be replaced'),
            stillOwned: () => true,
            saveAuthorized: (save) => save(),
          );
          expect(
            calls,
            isEmpty,
            reason: 'Selecting a saved VPS must not control its prior runner',
          );
          final module = PluginRuntimeModule(
            registry: f.registry,
            sourceCatalog: const WasmPluginSourceCatalogService(),
            pluginHostApi: f.runtime().pluginHostApi,
            uiLog: unused,
            fileStore: f.files,
            secretVault: unused,
            readActiveCapsuleRootHex: () => f.owner,
            workspaceRemote: remote,
          );
          if (fault == 'none') {
            await expectLater(
              module.setWorkspaceExecution(
                record: f.registry.record,
                enabled: true,
                expiresAtMs: null,
                expectedRevision: 1,
                approvedScope: f.schedule,
                credentialBindings: {
                  'default': {'token': 'ref-token'},
                },
              ),
              throwsStateError,
            );
            expect(
              calls,
              isEmpty,
              reason: 'A permissions edit must not replace the runner',
            );
          }
          Future<Map<String, dynamic>> begin() => module.setWorkspaceExecution(
            record: f.registry.record,
            enabled: true,
            expiresAtMs: nextDeadline,
            approvedScope: {
              ...f.schedule,
              'start_action': 'begin_owner_workflow',
            },
            credentialBindings: {
              'default': {'token': 'ref-token'},
            },
            settings: const {'selection': 'new-choice'},
          );
          if (fault == 'secret' ||
              fault == 'other executor' ||
              fault == 'destination') {
            await expectLater(begin(), throwsStateError);
            expect(calls, isEmpty);
          } else {
            if (fault == 'lost reply') {
              await expectLater(begin(), throwsA(isA<VpsStartUnconfirmed>()));
            }
            final view = await begin();
            expect(view['host_connection']['target'], 'vps');
            expect(calls.first, 'setup-checked');
            expect(
              calls.where((call) => call == 'setup-checked'),
              hasLength(1),
            );
            expect(
              (await module.readWorkspaceExecution(
                f.registry.record,
                enforceHost: false,
              ))?['start_pending'],
              isNull,
            );
            expect(calls, isNot(contains('action')));
            expect(calls, isNot(contains('execution')));
          }
          expect(f.sends, 0);
        } finally {
          await f.close();
        }
      }
    },
  );

  for (final scenario in [
    'running',
    'replaced',
    'unavailable',
    'expired',
    'new duration',
    'invalid duration',
  ]) {
    testWidgets(
      'VPS next Start settings are editable without stopping or reconnecting ($scenario)',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final expired = scenario == 'expired';
        final newDuration = scenario == 'new duration';
        final invalidDuration = scenario == 'invalid duration';
        final health =
            expired
                ? 'replaced'
                : newDuration || invalidDuration
                ? 'running'
                : scenario;
        final access = permission('https://one.example');
        final readAccess = {
          'version': 2,
          'network': [
            {
              'origin': 'https://one.example',
              'methods': ['GET'],
            },
          ],
        };
        final deadline =
            DateTime.now().millisecondsSinceEpoch +
            (expired ? -3600000 : 3600000);
        var started = false;
        late int submittedAt;
        final configuration = <Map<String, dynamic>>[];
        final actions = <String>[];
        final choices = <String>[];
        Map<String, dynamic> view() => {
          ...presentation(),
          'fields': [
            {
              'id': 'selection',
              'label': 'Owner selection',
              'type': 'choice',
              'value': 'retained-choice',
              'source': {'action': 'select_item', 'access': readAccess},
            },
            {
              'id': 'period',
              'label': 'Period',
              'type': 'choice',
              'value': 'all',
              'source': {'action': 'select_period'},
            },
          ],
          'actions': [
            {
              'id': 'begin_owner_workflow',
              'label': 'Start application',
              'host': 'workspace.start',
            },
            if (health == 'running' && !started)
              {'id': 'stop', 'label': 'Stop new entries', 'settings': false},
          ],
          'schedule': {
            'version': 2,
            'action': 'run',
            'interval_seconds': 60,
            'description': 'Owner workflow',
            'access': access,
          },
          'execution': {
            'active': !expired,
            'enabled': !expired,
            'running': started || health == 'running',
            'revision': 1,
            'expires_at_ms': deadline,
            'access': access,
            'credentials': {
              'default': {'token': 'saved-reference'},
            },
          },
          'host_connection': {
            'target': 'vps',
            'host': 'server.example',
            'port': 22,
            'saved': true,
            'health': started ? 'running' : health,
          },
        };
        await tester.pumpWidget(
          MaterialApp(
            home: PluginWorkspaceScreen(
              capabilities: const ['workspace.schedule'],
              runWorkspaceAction: (action, settings) async {
                actions.add(action);
                return view();
              },
              loadLocalChoices: (action, access, approved) async {
                choices.add(action);
                expect(approved, expired && action == 'select_item');
                return {
                  if (action == 'select_period')
                    'message': 'All uses six frames; 1m is separate.',
                  'options': action == 'select_item' ? ['new-choice'] : ['1m'],
                };
              },
              listSecrets:
                  () async => [
                    {
                      'id': 'saved-reference',
                      'secret_name': 'default:token',
                      'label': 'Connection token',
                    },
                  ],
              connectVps:
                  ({
                    required host,
                    required port,
                    required password,
                    required trustPeer,
                    bool reinstall = false,
                  }) async => fail('Start must not reconnect'),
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
              }) async {
                expect(enabled, isTrue);
                expect(invalidDuration, isFalse);
                expect(
                  expiresAtMs,
                  inInclusiveRange(
                    submittedAt +
                        (newDuration
                                ? const Duration(minutes: 90)
                                : const Duration(hours: 24))
                            .inMilliseconds,
                    DateTime.now()
                        .add(
                          newDuration
                              ? const Duration(minutes: 90)
                              : const Duration(hours: 24),
                        )
                        .millisecondsSinceEpoch,
                  ),
                );
                expect(expectedRevision, 1);
                expect(approvedScope?['start_action'], 'begin_owner_workflow');
                expect(ownerPassword, 'test-owner-only');
                expect(credentialBindings, {
                  'default': {'token': 'saved-reference'},
                });
                configuration.add(Map<String, dynamic>.from(settings));
                started = true;
                return view();
              },
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.text(switch (health) {
            'replaced' => 'Assignment replaced',
            'unavailable' => 'Previous assignment unavailable',
            _ => 'VPS process is running',
          }),
          findsOneWidget,
        );
        expect(
          find.textContaining('Execution location: This device'),
          findsNothing,
        );
        expect(find.text('Retry opening plugin'), findsNothing);
        final selection = find.byKey(const ValueKey('plugin-field-selection'));
        await tester.scrollUntilVisible(
          selection,
          300,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.ensureVisible(selection);
        await tester.pumpAndSettle();
        await tester.tap(selection);
        await tester.pumpAndSettle();
        if (expired) {
          expect(choices, isEmpty);
          await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
          await tester.pumpAndSettle();
          expect(choices, isEmpty);
          await tester.tap(selection);
          await tester.pumpAndSettle();
          await tester.tap(find.widgetWithText(FilledButton, 'Allow'));
          await tester.pumpAndSettle();
        }
        await tester.tap(find.widgetWithText(ListTile, 'new-choice'));
        await tester.pumpAndSettle();
        final period = find.byKey(const ValueKey('plugin-field-period'));
        await tester.ensureVisible(period);
        await tester.pumpAndSettle();
        await tester.tap(period);
        await tester.pumpAndSettle();
        expect(
          find.text('All uses six frames; 1m is separate.'),
          findsOneWidget,
        );
        await tester.tap(find.widgetWithText(ListTile, '1m'));
        await tester.pumpAndSettle();
        expect(choices, ['select_item', 'select_period']);
        if (expired) {
          expect(configuration, isEmpty);
          expect(actions, ['open']);
          return;
        }
        if (newDuration || invalidDuration) {
          final duration = find.byKey(
            const ValueKey('plugin-next-start-duration'),
          );
          await tester.scrollUntilVisible(
            duration,
            300,
            scrollable: find.byType(Scrollable).first,
          );
          await tester.ensureVisible(duration);
          await tester.enterText(duration, invalidDuration ? '0' : '1.5');
          await tester.pumpAndSettle();
          expect(configuration, isEmpty);
          final input = tester.widget<InputDecorator>(
            find.descendant(
              of: duration,
              matching: find.byType(InputDecorator),
            ),
          );
          expect(
            input.decoration.errorText,
            invalidDuration ? isNotNull : isNull,
          );
        }
        final start = find.byKey(
          const ValueKey('plugin-action-begin_owner_workflow'),
        );
        await tester.scrollUntilVisible(
          start,
          -300,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.ensureVisible(start);
        await tester.pumpAndSettle();
        submittedAt = DateTime.now().millisecondsSinceEpoch;
        await tester.tap(start);
        await tester.pumpAndSettle();
        if (invalidDuration) {
          expect(configuration, isEmpty);
          expect(actions, ['open']);
          await tester.pumpWidget(const SizedBox());
          return;
        }
        await _approveOwnerStart(tester);
        expect(configuration, [
          {'selection': 'new-choice', 'period': '1m'},
        ]);
        expect(find.text('Plugin permissions'), findsNothing);
        expect(find.text('VPS process is running'), findsOneWidget);
        expect(actions, ['open']);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgets('Stop keeps the draft even with a missing numeric input', (
    tester,
  ) async {
    final stop = find.byKey(const ValueKey('plugin-action-stop'));
    var stopped = false;
    final submitted = <Map<String, dynamic>>[];
    await tester.pumpWidget(
      MaterialApp(
        home: PluginWorkspaceScreen(
          runWorkspaceAction: (action, settings) async {
            if (action == 'stop') {
              submitted.add(settings);
              stopped = true;
            }
            return {
              ...presentation(),
              'fields': [
                {
                  'id': 'symbol',
                  'label': 'Instrument',
                  'type': 'text',
                  'value': 'MNT-USDT',
                },
                {
                  'id': 'period',
                  'label': 'Timeframe',
                  'type': 'text',
                  'value': 'all',
                },
                {
                  'id': 'margin',
                  'label': 'Margin',
                  'type': 'number',
                  'value': 1.0,
                },
              ],
              'actions': [
                if (!stopped)
                  {
                    'id': 'stop',
                    'label': 'Stop new entries',
                    'settings': false,
                  },
              ],
            };
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    final symbol = find.byKey(const ValueKey('plugin-field-symbol'));
    final period = find.byKey(const ValueKey('plugin-field-period'));
    final margin = find.byKey(const ValueKey('plugin-field-margin'));
    await tester.enterText(symbol, 'ACH-USDT');
    await tester.enterText(period, '1m');
    await tester.enterText(margin, '');
    await tester.ensureVisible(stop);
    await tester.pumpAndSettle();
    await tester.tap(stop);
    await tester.pumpAndSettle();
    expect(submitted, [<String, dynamic>{}]);
    expect(tester.widget<TextField>(symbol).controller!.text, 'ACH-USDT');
    expect(tester.widget<TextField>(period).controller!.text, '1m');
    expect(tester.widget<TextField>(margin).controller!.text, isEmpty);
    expect(stop, findsNothing);
  });

  for (final target in ['local', 'selected', 'vps']) {
    testWidgets('execution destination is visible before Start ($target)', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(360, 780));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final actions = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: PluginWorkspaceScreen(
            capabilities: const ['workspace.schedule'],
            runWorkspaceAction: (action, _) async {
              actions.add(action);
              return {
                ...presentation(),
                'fields': [
                  {
                    'id': 'selection',
                    'label': 'Selection',
                    'type': 'text',
                    'value': 'unchanged',
                  },
                ],
                'actions': [
                  {
                    'id': 'start',
                    'label': 'Begin workflow',
                    'host': 'workspace.start',
                  },
                ],
                'host_connection': {
                  'target': target == 'vps' ? 'vps' : 'local',
                  'selected': target != 'local',
                  'saved': target != 'local',
                  if (target != 'local') 'host': 'server.example',
                  'health': target == 'vps' ? 'running' : 'not_started',
                },
                'execution': {
                  'mode': target == 'vps' ? 'vps' : 'local',
                  'active': false,
                  'running': false,
                },
              };
            },
            connectVps: ({
              required host,
              required port,
              required password,
              required trustPeer,
              bool reinstall = false,
            }) async {
              fail('Rendering must not connect a server');
            },
            useOnline: () async => fail('Rendering must not change execution'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final start = find.byKey(const ValueKey('plugin-action-start'));
      final expected = target == 'local' ? 'this device' : 'VPS server.example';
      expect(
        find.descendant(of: start, matching: find.textContaining(expected)),
        findsOneWidget,
      );
      final location = find.text(
        'Execution location: ${target == 'vps' ? 'VPS server.example' : 'This device'}',
      );
      expect(location, findsOneWidget);
      final choose = find.byKey(const ValueKey('workspace-target-vps'));
      expect(
        tester.getTopLeft(choose).dy,
        lessThan(tester.getTopLeft(start).dy),
      );
      expect(tester.getBottomRight(start).dy, lessThan(780));
      expect(actions, ['open']);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('running server does not hide expired workflow permission', (
    tester,
  ) async {
    final expired = DateTime(2020, 2, 3, 4, 5).millisecondsSinceEpoch;
    await tester.pumpWidget(
      MaterialApp(
        home: PluginWorkspaceScreen(
          capabilities: const ['workspace.schedule'],
          runWorkspaceAction:
              (_, _) async => {
                ...presentation(),
                'host_connection': {
                  'target': 'vps',
                  'host': 'server.example',
                  'health': 'running',
                },
                'execution': {
                  'mode': 'vps',
                  'active': false,
                  'running': false,
                  'revoked': false,
                  'expires_at_ms': expired,
                },
              },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Permissions expired'), findsOneWidget);
    expect(find.textContaining('04:05'), findsOneWidget);
    expect(find.textContaining('Automatic cycle off.'), findsOneWidget);
    expect(find.textContaining('VPS process is running'), findsOneWidget);
    expect(find.textContaining('Permissions active'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  for (final remote in [false, true]) {
    testWidgets(
      'Start permission names its destination and Cancel does not start ($remote)',
      (tester) async {
        final access = permission('https://one.example');
        final scope = {
          'version': 2,
          'action': 'run',
          'interval_seconds': 60,
          'description': 'Owner workflow',
          'access': access,
        };
        final observed = <String>[];
        Map<String, dynamic> nextView() => {
          ...presentation(),
          'actions': [
            {
              'id': 'start',
              'label': 'Begin workflow',
              'host': 'workspace.start',
            },
          ],
          'schedule': scope,
          'access': access,
          'execution': {'active': false, 'running': false},
          'host_connection': {
            'target': 'local',
            'selected': remote,
            if (remote) 'host': 'server.example',
          },
        };
        await tester.pumpWidget(
          MaterialApp(
            home: PluginWorkspaceScreen(
              capabilities: const ['workspace.schedule'],
              runWorkspaceAction: (action, _) async {
                observed.add(action);
                return nextView();
              },
              listSecrets:
                  () async => [
                    {
                      'id': 'ref-token',
                      'label': 'Saved connection',
                      'secret_name': 'default:token',
                    },
                  ],
              configureExecution:
                  ({
                    required enabled,
                    required expiresAtMs,
                    expectedRevision,
                    observedAssignment,
                    revoke = false,
                    approvedScope,
                    credentialBindings,
                    ownerPassword,
                    settings = const {},
                  }) async => fail('Cancel must not grant or start execution'),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('plugin-action-start')));
        await tester.pumpAndSettle();
        expect(observed, ['open']);
        expect(
          find.text(
            'Start on ${remote ? 'VPS server.example' : 'this device'}',
          ),
          findsOneWidget,
        );
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(observed, ['open']);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgets(
    'remote Start applies the selected settings while resumed status is pending',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final actions = <String>[];
      final starts = <Map<String, dynamic>>[];
      final pendingStatus = Completer<Map<String, dynamic>>();
      final pendingStart = Completer<Map<String, dynamic>>();
      final access = permission('https://one.example');
      final scope = {
        'version': 2,
        'action': 'run',
        'interval_seconds': 60,
        'description': 'Owner workflow',
        'access': access,
      };
      Map<String, dynamic> view(String symbol, int revision) => {
        ...presentation(),
        'summary': 'Running $symbol on VPS',
        'fields': [
          {
            'id': 'symbol',
            'type': 'choice',
            'label': 'Instrument',
            'value': symbol,
            'source': {'action': 'instruments'},
          },
          {
            'id': 'timeframes',
            'type': 'text',
            'label': 'Timeframe',
            'value': '1m',
          },
          {
            'id': 'entry_margin',
            'type': 'number',
            'label': 'Entry margin',
            'value': 1.0,
          },
          {
            'id': 'stop_percent',
            'type': 'number',
            'label': 'Stop budget',
            'value': 20.0,
          },
        ],
        'actions': [
          {'id': 'start', 'label': 'Start', 'host': 'workspace.start'},
          {'id': 'stop', 'label': 'Stop new entries', 'settings': false},
        ],
        'schedule': scope,
        'execution': {
          'mode': 'vps',
          'enabled': true,
          'active': true,
          'running': true,
          'revision': revision,
          'expires_at_ms': null,
          'access': access,
          'credentials': {
            'default': {'token': 'ref-token'},
          },
        },
        'host_connection': {
          'target': 'vps',
          'selected': true,
          'host': 'server.example',
        },
      };
      await tester.pumpWidget(
        MaterialApp(
          home: PluginWorkspaceScreen(
            capabilities: const ['workspace.schedule'],
            runWorkspaceAction: (action, settings) async {
              actions.add(action);
              return actions.length == 1
                  ? view('ZIL-USDT', 2)
                  : pendingStatus.future;
            },
            loadLocalChoices: (action, _, _) async {
              expect(action, 'instruments');
              return {
                'options': ['ZIL-USDT', 'ACH-USDT'],
              };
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
            }) async {
              expect(enabled, isTrue);
              expect(revoke, isFalse);
              expect(expectedRevision, 2);
              expect(approvedScope?['start_action'], 'start');
              starts.add(settings);
              return pendingStart.future;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      final instrument = find.byKey(const ValueKey('plugin-field-symbol'));
      final start = find.byKey(const ValueKey('plugin-action-start'));
      try {
        await tester.ensureVisible(instrument);
        await tester.tap(instrument);
        await tester.pumpAndSettle();
        await tester.tap(find.text('ACH-USDT'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(start);
        await tester.pumpAndSettle();

        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        expect(actions, ['open', 'open']);
        await tester.tap(start);
        await tester.pump();
        expect(starts, [
          {
            'symbol': 'ACH-USDT',
            'timeframes': '1m',
            'entry_margin': 1.0,
            'stop_percent': 20.0,
          },
        ]);

        pendingStart.complete(view('ACH-USDT', 3));
        await tester.pumpAndSettle();
        pendingStatus.complete(view('ZIL-USDT', 2));
        await tester.pumpAndSettle();
        expect(find.text('Running ACH-USDT on VPS'), findsOneWidget);
        expect(find.text('Running ZIL-USDT on VPS'), findsNothing);
        expect(actions, ['open', 'open']);
        expect(starts, hasLength(1));
      } finally {
        await tester.pumpWidget(const SizedBox());
      }
    },
  );

  testWidgets(
    'scheduled package result remains visible beside fresh observations',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 780));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var opens = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: PluginWorkspaceScreen(
            capabilities: const ['workspace.schedule'],
            runWorkspaceAction:
                (_, _) async => {
                  ...presentation(),
                  'message': 'Fresh observation ${++opens}',
                  'actions': [
                    {
                      'id': 'start',
                      'label': 'Run cycle now',
                      'host': 'workspace.start',
                    },
                    {
                      'id': 'stop',
                      'label': 'Stop and revoke access',
                      'host': 'workspace.stop',
                    },
                  ],
                  'fields': [
                    {
                      'id': 'repository',
                      'label': 'Repository',
                      'type': 'text',
                      'value': 'owner/project',
                    },
                  ],
                  'execution': {
                    'active': true,
                    'enabled': true,
                    'running': true,
                    'last_checked_at_ms': 1793750978108,
                    'last_result':
                        'Stopped: provider rejected content; nothing sent',
                  },
                },
          ),
        ),
      );
      await tester.pumpAndSettle();
      final start = find.byKey(const ValueKey('plugin-action-start'));
      final stop = find.byKey(const ValueKey('plugin-action-stop'));
      final result = find.text('Last cycle result');
      final configuration = find.text('Configuration');
      expect(tester.getBottomRight(stop).dy, lessThan(780));
      expect(
        tester.getTopLeft(start).dy,
        lessThan(tester.getTopLeft(result).dy),
      );
      expect(
        tester.getTopLeft(result).dy,
        lessThan(tester.getTopLeft(configuration).dy),
      );
      expect(
        find.text('Stopped: provider rejected content; nothing sent'),
        findsOneWidget,
      );
      expect(find.textContaining('Last completed cycle:'), findsOneWidget);
      await tester.pump(const Duration(seconds: 15));
      await tester.pumpAndSettle();
      expect(opens, greaterThan(1));
      expect(
        find.text('Stopped: provider rejected content; nothing sent'),
        findsOneWidget,
      );
      expect(find.textContaining('Last successful cycle:'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'VPS status distinguishes a lost connection from a replaced assignment',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final actions = <String>[];
      var health = 'running';
      var hasCompletedCycle = false;
      await tester.pumpWidget(
        MaterialApp(
          home: PluginWorkspaceScreen(
            capabilities: const ['workspace.schedule'],
            runWorkspaceAction: (action, _) async {
              actions.add(action);
              final reachable = health == 'running';
              return {
                ...presentation(),
                'message': 'Jack is running',
                'summary': 'ETH-USDT',
                'host_connection': {
                  'target': 'vps',
                  'host': 'server.example',
                  'health': health,
                },
                'execution': {
                  'running': reachable,
                  'active': reachable,
                  if (hasCompletedCycle) ...{
                    'last_checked_at_ms': 1793750978108,
                    'last_result': 'Waiting for an eligible entry',
                  },
                },
                'actions': [
                  if (!reachable) {'id': 'inspect', 'label': 'Preview market'},
                ],
              };
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Current status'), findsOneWidget);
      expect(
        find.text('No completed cycle reported by the VPS.'),
        findsOneWidget,
      );

      hasCompletedCycle = true;
      await tester.pump(const Duration(seconds: 60));
      await tester.pumpAndSettle();
      expect(find.textContaining('Last completed cycle:'), findsOneWidget);
      expect(find.text('Waiting for an eligible entry'), findsOneWidget);

      health = 'unavailable';
      await tester.pump(const Duration(seconds: 60));
      await tester.pumpAndSettle();
      expect(find.text('Stale data'), findsOneWidget);
      expect(find.text('ETH-USDT'), findsOneWidget);
      expect(find.text('Jack is running'), findsNothing);
      expect(find.text('VPS process is running'), findsNothing);
      expect(find.text('Preview market'), findsNothing);
      expect(find.textContaining('Last completed cycle:'), findsNothing);

      health = 'running';
      await tester.tap(find.text('Retry connection'));
      await tester.pumpAndSettle();
      expect(find.text('Stale data'), findsNothing);
      expect(find.text('Jack is running'), findsOneWidget);
      expect(find.text('Waiting for an eligible entry'), findsOneWidget);
      health = 'replaced';
      await tester.pump(const Duration(seconds: 60));
      await tester.pumpAndSettle();
      expect(find.text('Assignment replaced'), findsOneWidget);
      expect(find.text('Stale data'), findsNothing);
      expect(find.text('VPS process is running'), findsNothing);
      expect(find.textContaining('Last completed cycle:'), findsNothing);
      expect(find.text('Waiting for an eligible entry'), findsNothing);
      expect(actions, everyElement('open'));
      expect(actions.length, greaterThanOrEqualTo(5));
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'long cycle receipt stays expandable above settings and does not replace a preview',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 780));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const receipt =
          'Service confirmed publication\nExact content ID: result-123\nPrepared content and provider evidence';
      await tester.pumpWidget(
        MaterialApp(
          home: PluginWorkspaceScreen(
            capabilities: const ['workspace.schedule'],
            runWorkspaceAction:
                (action, _) async => {
                  ...presentation(),
                  'message':
                      action == 'preview'
                          ? 'Prepared without sending'
                          : 'Fresh observation',
                  'actions': [
                    {'id': 'preview', 'label': 'Preview'},
                  ],
                  'fields': [
                    {
                      'id': 'repository',
                      'label': 'Repository',
                      'type': 'text',
                      'value': 'owner/project',
                    },
                  ],
                  'execution': {
                    'active': true,
                    'enabled': true,
                    'running': true,
                    'last_result': receipt,
                  },
                },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Service confirmed publication'), findsOneWidget);
      expect(find.text(receipt), findsNothing);
      await tester.tap(find.text('Service confirmed publication'));
      await tester.pumpAndSettle();
      expect(find.text(receipt), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('plugin-action-preview')));
      await tester.pumpAndSettle();
      expect(find.text('Prepared without sending'), findsOneWidget);
      expect(find.text('Last cycle result'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  test(
    'selected but unacknowledged VPS cannot relabel local execution',
    () async {
      final f = await Fixture.create();
      addTearDown(f.close);
      await f.enable();
      final directory = await f.files.capsuleDirForHex('a' * 64);
      await f.files.writePluginState(
        directory,
        f.registry.record.pluginId!,
        PluginWorkspaceRemoteService.connectionFile,
        jsonEncode({
          'owner': 'a' * 64,
          'plugin_id': f.registry.record.pluginId,
          'host': 'server.example',
          'port': 22,
          'fingerprint': 'SHA256:${'A' * 43}',
          'executor_id': 'e' * 64,
          'package_id': null,
          'package_digest': null,
          'selected': true,
        }),
      );
      final unused = UnusedWorkspacePorts();
      final module = PluginRuntimeModule(
        registry: f.registry,
        sourceCatalog: const WasmPluginSourceCatalogService(),
        pluginHostApi: f.runtime().pluginHostApi,
        uiLog: unused,
        fileStore: f.files,
        secretVault: unused,
        readActiveCapsuleRootHex: () => f.owner,
      );
      final view = await module.runWorkspaceAction(
        record: f.registry.record,
        action: 'open',
      );
      expect(view['execution']['mode'], 'local');
      expect(view['execution']['running'], isTrue);
      expect(view['host_connection']['target'], 'local');
      expect(view['host_connection']['selected'], isTrue);
      expect(view['host_connection']['health'], 'setup_unconfirmed');
      expect(f.sends, 0);
    },
  );

  testWidgets(
    'failed VPS connection retains the local workflow without relabelling execution',
    (tester) async {
      var opens = 0, connections = 0;
      final busy = StateError('Synthetic connection failure');
      await tester.pumpWidget(
        MaterialApp(
          home: PluginWorkspaceScreen(
            capabilities: const ['workspace.schedule'],
            runWorkspaceAction: (action, settings) async {
              opens++;
              return {
                ...presentation(),
                'execution': {'mode': 'local', 'running': true, 'active': true},
                'host_connection': {
                  'target': 'local',
                  'selected': true,
                  'host': 'server.example',
                  'port': 22,
                  'saved': false,
                  'health': 'setup_unconfirmed',
                },
              };
            },
            connectVps: ({
              required host,
              required port,
              required password,
              required trustPeer,
              bool reinstall = false,
            }) async {
              connections++;
              throw busy;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Execution location: This device'), findsOneWidget);
      expect(find.textContaining('Execution location: VPS'), findsNothing);
      expect(
        find.textContaining('No assignment started from this Capsule'),
        findsOneWidget,
      );
      final connect = find.text('Connect VPS');
      await tester.ensureVisible(connect);
      await tester.tap(connect);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byWidgetPredicate((w) => w is TextField && w.obscureText),
        'synthetic-test-password',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Connect securely'));
      await tester.pumpAndSettle();
      expect(connections, 1);
      expect(
        find.textContaining('VPS connection was not completed'),
        findsOneWidget,
      );
      final observedOpens = opens;
      await tester.pump(const Duration(seconds: 61));
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pumpAndSettle();
      expect(
        find.textContaining('VPS connection was not completed'),
        findsOneWidget,
      );
      expect(opens, observedOpens);
      expect(find.textContaining('Execution location: VPS'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('Restore saves a corrected VPS address after acknowledgement', (
    tester,
  ) async {
    var savedHost = 'old.example';
    var savedPort = 22;
    var attempts = 0;
    var updates = 0;
    final actions = <String>[];
    Widget workspace() => MaterialApp(
      home: PluginWorkspaceScreen(
        capabilities: const ['workspace.schedule'],
        runWorkspaceAction: (action, _) async {
          actions.add(action);
          return {
            ...presentation(),
            'execution': {'mode': 'vps', 'running': false, 'active': false},
            'host_connection': {
              'target': 'vps',
              'selected': true,
              'host': savedHost,
              'port': savedPort,
              'saved': true,
              'health': 'unavailable',
            },
          };
        },
        connectVps: ({
          required host,
          required port,
          required password,
          required trustPeer,
          bool reinstall = false,
        }) async {
          if (reinstall) {
            expect(host, 'old.example');
            expect(port, 22);
            expect(password, isEmpty);
            updates++;
            return;
          }
          expect(host, 'correct.example');
          expect(port, 2222);
          expect(password, 'synthetic-test-password');
          if (++attempts == 1) throw StateError('Access was not acknowledged');
          savedHost = host;
          savedPort = port;
        },
      ),
    );
    await tester.pumpWidget(workspace());
    await tester.pumpAndSettle();
    Future<void> openForm(String title) async {
      final control = find.text(title);
      await tester.ensureVisible(control);
      await tester.pumpAndSettle();
      await tester.tap(control);
      await tester.pumpAndSettle();
    }

    await openForm('Advanced settings');
    await openForm('Update VPS runtime');
    expect(updates, 1);
    expect(find.byType(AlertDialog), findsNothing);
    final ip = find.widgetWithText(TextField, 'VPS IP or hostname');
    final port = find.widgetWithText(TextField, 'SSH port');
    expect(ip, findsNothing);

    for (final action in ['Cancel', 'Restore securely', 'Restore securely']) {
      if (find.text('Restore VPS access').evaluate().isEmpty) {
        await openForm('Advanced settings');
      }
      await openForm('Restore VPS access');
      expect(tester.widget<TextField>(ip).readOnly, isFalse);
      expect(tester.widget<TextField>(port).readOnly, isFalse);
      expect(tester.widget<TextField>(ip).controller!.text, 'old.example');
      expect(tester.widget<TextField>(port).controller!.text, '22');
      await tester.enterText(ip, 'correct.example');
      await tester.enterText(port, '2222');
      await tester.enterText(
        find.byWidgetPredicate((w) => w is TextField && w.obscureText),
        'synthetic-test-password',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(action));
      await tester.pumpAndSettle();
      if (action == 'Cancel') expect(attempts, 0);
      if (attempts < 2) {
        expect(find.text('Use VPS old.example'), findsOneWidget);
      }
    }
    expect(attempts, 2);
    expect(find.text('Use VPS correct.example'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(workspace());
    await tester.pumpAndSettle();
    expect(find.text('Use VPS correct.example'), findsOneWidget);
    expect(actions, ['open', 'open', 'open', 'open']);
    await tester.pumpWidget(const SizedBox());
  });

  for (final trust in [false, true]) {
    testWidgets(
      'VPS connection confirms the presented identity before continuing (trust: $trust)',
      (tester) async {
        final actions = <String>[];
        bool? trusted;
        final fingerprint = 'SHA256:${'B' * 43}';
        await tester.pumpWidget(
          MaterialApp(
            home: PluginWorkspaceScreen(
              capabilities: const ['workspace.schedule'],
              runWorkspaceAction: (action, settings) async {
                actions.add(action);
                return {
                  ...presentation(),
                  'host_connection': {
                    'host': 'server.example',
                    'port': 22,
                    'saved': false,
                  },
                };
              },
              connectVps: ({
                required host,
                required port,
                required password,
                required trustPeer,
                bool reinstall = false,
              }) async {
                expect(host, 'server.example');
                expect(port, 22);
                expect(password, 'synthetic-test-password');
                trusted = await trustPeer(fingerprint);
                if (!trusted!) throw StateError('Server identity declined');
              },
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Connect VPS'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byWidgetPredicate((w) => w is TextField && w.obscureText),
          'synthetic-test-password',
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Connect securely'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(trusted, isNull);
        expect(
          find.textContaining(
            'server.example:22\n$fingerprint',
            findRichText: true,
          ),
          findsOneWidget,
        );
        expect(actions, ['open']);
        await tester.tap(find.text(trust ? 'Trust this server' : 'Cancel'));
        await tester.pumpAndSettle();
        expect(trusted, trust);
        expect(actions, trust ? ['open', 'open'] : ['open']);
        expect(
          find.textContaining('VPS connection was not completed'),
          trust ? findsNothing : findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgets(
    'scheduled observation preserves owner draft edits until an explicit package action',
    (tester) async {
      final actions = <String>[];
      final pendingStatus = Completer<void>();
      Map<String, dynamic>? submitted;
      await tester.pumpWidget(
        MaterialApp(
          home: PluginWorkspaceScreen(
            capabilities: const ['workspace.schedule'],
            runWorkspaceAction: (action, settings) async {
              actions.add(action);
              if (action == 'open' && actions.length > 1) {
                await pendingStatus.future;
              }
              if (action == 'apply') submitted = settings;
              return {
                ...presentation(),
                'execution': {'active': true, 'enabled': true, 'running': true},
                'fields': [
                  {
                    'id': 'limit',
                    'label': 'Owner limit',
                    'type': 'number',
                    'value': 1,
                  },
                ],
                'actions': [
                  {'id': 'apply', 'label': 'Apply choice'},
                ],
              };
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      final field = find.byKey(const ValueKey('plugin-field-limit'));
      await tester.pump(const Duration(seconds: 16));
      expect(actions, ['open', 'open']);
      await tester.enterText(field, '2.5');
      await tester.pump(const Duration(seconds: 15));
      expect(actions, ['open', 'open']);
      pendingStatus.complete();
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(field).controller!.text, '2.5');
      expect(submitted, isNull);
      await tester.tap(find.byKey(const ValueKey('plugin-action-apply')));
      await tester.pumpAndSettle();
      expect(submitted?['limit'], 2.5);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'workspace keeps status readable and submits edited inputs on narrow and wide screens',
    (tester) async {
      addTearDown(() => tester.binding.setSurfaceSize(null));
      for (final size in [const Size(360, 780), const Size(1280, 900)]) {
        await tester.binding.setSurfaceSize(size);
        var limit = 1.0;
        Map<String, dynamic>? submitted;
        Map<String, dynamic> view() => {
          ...presentation(),
          'summary': 'Owner connection · saved settings',
          'message':
              'Current observation\nThe external result remains unverified.',
          'fields': [
            {
              'id': 'asset',
              'label': 'Instrument',
              'type': 'text',
              'value': 'EXAMPLE',
            },
            {
              'id': 'limit',
              'label': 'Owner limit',
              'type': 'number',
              'value': limit,
            },
            {'id': 'budget', 'label': 'Budget', 'type': 'number', 'value': 20},
          ],
          'actions': [
            {'id': 'refresh', 'label': 'Refresh observation'},
            {'id': 'other', 'label': 'Other action'},
          ],
          'execution': {
            'active': false,
            'enabled': false,
            'running': false,
            'expires_at_ms': null,
          },
        };
        await tester.pumpWidget(
          MaterialApp(
            home: PluginWorkspaceScreen(
              key: ValueKey(size),
              capabilities: const ['workspace.schedule'],
              runWorkspaceAction: (action, settings) async {
                if (action == 'refresh') {
                  submitted = settings;
                  limit = (settings['limit'] as num).toDouble();
                }
                return view();
              },
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
          tester.getTopLeft(find.text('Current status')).dy,
          lessThan(tester.getTopLeft(find.text('Configuration')).dy),
        );
        final field = find.byKey(const ValueKey('plugin-field-limit'));
        await tester.ensureVisible(field);
        await tester.enterText(field, '1.25');
        await tester.pumpAndSettle();
        expect(find.text('Current observation'), findsOneWidget);
        expect(
          find.text(
            'Changes not applied. The observation below uses the previous settings.',
          ),
          findsOneWidget,
        );
        final action = find.byKey(const ValueKey('plugin-action-refresh'));
        await Scrollable.ensureVisible(tester.element(action), alignment: 0.5);
        await tester.pumpAndSettle();
        await tester.tap(action);
        await tester.pumpAndSettle();
        expect(submitted?['limit'], 1.25);
        expect(find.text('Current observation'), findsOneWidget);
        expect(find.text('Last action result'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      }
    },
  );

  testWidgets(
    'inactive or unavailable access never claims authorization until revocation',
    (tester) async {
      for (final active in [false, null, true]) {
        await tester.pumpWidget(
          MaterialApp(
            home: PluginWorkspaceScreen(
              key: ValueKey(active),
              capabilities: const ['workspace.schedule'],
              runWorkspaceAction:
                  (_, _) async => {
                    ...presentation(),
                    'execution': {
                      'active': active,
                      'enabled': active,
                      'running': false,
                      'expires_at_ms': null,
                    },
                  },
            ),
          ),
        );
        await tester.pumpAndSettle();
        final text = find.textContaining(
          active == true
              ? 'Permissions active'
              : active == false
              ? 'Permissions inactive'
              : 'Permission status unavailable',
        );
        await tester.ensureVisible(text);
        expect(text, findsOneWidget);
        expect(
          find.textContaining('Until you revoke access.'),
          active == true ? findsOneWidget : findsNothing,
        );
        expect(tester.takeException(), isNull);
      }
    },
  );

  test(
    'catalog is common and an unrelated package selects its continuation',
    () async {
      for (final origin in ['https://one.example', 'https://two.example']) {
        final f = await Fixture.create(origin: origin);
        addTearDown(f.close);
        await f.enable();
        final view = await f.runtime().runWorkspaceAction(
          record: f.registry.record,
          action: 'run',
        );
        expect(f.sends, 1);
        expect(view['message'], 'response');
        expect(f.actions, contains('finish_custom_operation'));
        expect(
          PluginCapabilityDispatcher.catalog.keys,
          containsAll([
            'http.request',
            'storage.read',
            'storage.write',
            'api.describe',
          ]),
        );
        expect(f.received.single['body'], 'arbitrary service bytes');
      }
    },
  );
  test(
    'owner permission controls destination, method, credential, expiry and revocation',
    () async {
      for (final fault in [
        'absent',
        'origin',
        'method',
        'credential',
        'expired',
        'revoked',
        'disabled',
      ]) {
        final f = await Fixture.create();
        addTearDown(f.close);
        f.credential = 'default';
        f.auth = {
          'headers': {
            'Authorization': {'field': 'token', 'prefix': 'Bearer '},
          },
        };
        var credentialReads = 0;
        f.onReadSecrets = () async {
          credentialReads++;
        };
        if (fault != 'absent') await f.enable();
        if (fault == 'origin') f.url = 'https://elsewhere.example/action';
        if (fault == 'method') f.method = 'DELETE';
        if (fault == 'credential') f.credential = 'different';
        if (['expired', 'revoked', 'disabled'].contains(fault)) {
          await f.changeGrant((g) {
            if (fault == 'expired') g['expires_at_ms'] = 1;
            if (fault == 'revoked') {
              g['revoked'] = true;
              g['enabled'] = false;
            }
            if (fault == 'disabled') g['enabled'] = false;
          });
        }
        await f.runtime().runWorkspaceAction(
          record: f.registry.record,
          action: 'run',
        );
        expect(f.sends, 0, reason: fault);
        expect(credentialReads, 0, reason: fault);
        expect(f.received.single['outcome'], 'not_dispatched', reason: fault);
      }
    },
  );
  test(
    'a legacy risk grant stays custody evidence and never grants network effects',
    () async {
      final f = await Fixture.create();
      addTearDown(f.close);
      await f.enable();
      await f.changeGrant((g) {
        g['version'] = 1;
        g.remove('enabled');
        g['allow_new_entries'] = true;
        g['scope'] = {
          'action': 'cycle',
          'interval_seconds': 60,
          'account_id': 'a' * 64,
          'symbol': 'BTC-USDT',
          'max_margin': 1.0,
          'max_stop_percent': 20.0,
        };
      });
      await f.runtime().runWorkspaceAction(
        record: f.registry.record,
        action: 'run',
      );
      expect(f.sends, 0);
      expect(f.received.single['outcome'], 'not_dispatched');
      final grant = await f.runtime().readWorkspaceExecution(f.registry.record);
      expect(grant!['version'], 1);
    },
  );
  test(
    'revocation, removal, package and Capsule changes during secret read refuse dispatch',
    () async {
      for (final fault in [
        'revoke',
        'remove',
        'replace',
        'capsule',
        'capability',
      ]) {
        final f = await Fixture.create();
        addTearDown(f.close);
        await f.enable();
        f.extraRequest = {
          'response_json_paths': {
            'value': ['data', 'value'],
          },
        };
        f.credential = 'default';
        f.auth = {
          'headers': {
            'Authorization': {'field': 'token', 'prefix': 'Bearer '},
          },
        };
        f.onReadSecrets = () async {
          if (fault == 'revoke') {
            await f.changeGrant((g) {
              g['enabled'] = false;
              g['revision'] = (g['revision'] as int) + 1;
            });
          }
          if (fault == 'remove') f.registry.installed = false;
          if (fault == 'replace') f.registry.digest = 'c' * 64;
          if (fault == 'capsule') f.owner = 'd' * 64;
          if (fault == 'capability') f.registry.network = false;
        };
        try {
          await f.runtime().runWorkspaceAction(
            record: f.registry.record,
            action: 'run',
          );
        } catch (_) {}
        expect(f.sends, 0, reason: fault);
      }
    },
  );
  test(
    'uncertain transport persists package intent before dispatch and never retries',
    () async {
      final f = await Fixture.create();
      addTearDown(f.close);
      await f.enable();
      f.onSend = () async {
        final state = await f.state();
        expect(state['private_schema']['pending'], true);
        throw TimeoutException('signed URL and secret must not escape');
      };
      await f.runtime().runWorkspaceAction(
        record: f.registry.record,
        action: 'run',
      );
      expect(f.sends, 1);
      expect(f.received.single, containsPair('outcome', 'unknown'));
      expect(jsonEncode(f.received), isNot(contains('signed URL')));
      final retained = await f.state();
      expect(retained['private_schema']['pending'], true);
      await f.runtime().runWorkspaceAction(
        record: f.registry.record,
        action: 'open',
      );
      expect(f.sends, 1);
      expect(await f.state(), retained);
    },
  );
  test(
    'replacement changes private schema without a host migration or inherited grant',
    () async {
      final f = await Fixture.create();
      addTearDown(f.close);
      await f.enable();
      await f.runtime().runWorkspaceAction(
        record: f.registry.record,
        action: 'run',
      );
      f.registry.digest = 'c' * 64;
      f.newSchema = true;
      await f.runtime().runWorkspaceAction(
        record: f.registry.record,
        action: 'open',
      );
      expect((await f.state())['entirely_different_shape'], isList);
      expect(
        await f.runtime().readWorkspaceExecution(f.registry.record),
        isNull,
      );
      await f.runtime().runWorkspaceAction(
        record: f.registry.record,
        action: 'run',
      );
      expect(f.sends, 1);
      expect(f.received.last['outcome'], 'not_dispatched');
    },
  );
  test(
    'owner can stop while a network read is in flight; next request is refused',
    () async {
      final f = await Fixture.create();
      addTearDown(f.close);
      await f.enable();
      f.onSend = () async {
        await f.changeGrant((g) {
          g['enabled'] = false;
          g['revision'] = (g['revision'] as int) + 1;
        });
      };
      f.chain = true;
      await f.runtime().runWorkspaceAction(
        record: f.registry.record,
        action: 'run',
      );
      expect(f.sends, 1);
      expect(f.received.last['outcome'], 'not_dispatched');
    },
  );
  test(
    'old service request shapes are rejected rather than routed by the host',
    () async {
      final f = await Fixture.create();
      addTearDown(f.close);
      f.requestKind = 'order.entry.place';
      await expectLater(
        f.runtime().runWorkspaceAction(
          record: f.registry.record,
          action: 'run',
        ),
        throwsStateError,
      );
      expect(f.sends, 0);
    },
  );
  test(
    'protected authentication applies only at its granted destination',
    () async {
      for (final signature in [false, true]) {
        var calls = 0;
        final transport = PluginCapabilityDispatcher(
          send: (method, uri, headers, body) async {
            calls++;
            expect(headers['X-Key'], 'test-token');
            if (signature) {
              expect(
                uri.queryParameters['signature'],
                matches(r'^[0-9a-f]{64}$'),
              );
            }
            return {'status': 201, 'body': 'created'};
          },
        );
        final request = {
          'kind': 'http.request',
          'url': 'https://one.example/action?timestamp=1',
          'method': 'POST',
          'credential': 'default',
          'auth': {
            'headers': {
              'X-Key': {'field': 'token'},
            },
            if (signature)
              'hmac_query': {'parameter': 'signature', 'field': 'secret'},
          },
        };
        final access = permission('https://one.example');
        final result = await transport.http(
          request,
          access: access,
          readCredentials:
              () async => {'token': 'test-token', 'secret': 'test-secret'},
          authorize: () async {},
        );
        expect(result['outcome'], 'response');
        expect(calls, 1);
        request['url'] = 'https://foreign.example/action';
        expect(
          (await transport.http(
            request,
            access: access,
            readCredentials: () async => fail('Secret read outside scope'),
            authorize: () async {},
          ))['outcome'],
          'not_dispatched',
        );
        expect(calls, 1);
      }
    },
  );
  test(
    'response limits, invalid headers and echoed credentials cannot escape into WASM',
    () async {
      for (final fault in ['limit', 'echo', 'header']) {
        var calls = 0;
        final transport = PluginCapabilityDispatcher(
          send: (m, u, h, b) async {
            calls++;
            return {
              'status': 200,
              'body': fault == 'limit' ? 'x' * (24 * 1024 + 1) : 'test-token',
            };
          },
        );
        final request = {
          'url': 'https://one.example/action',
          'method': 'POST',
          'credential': 'default',
          'auth': {
            'headers': {
              'X-Key': {'field': 'token'},
            },
          },
          if (fault == 'header') 'headers': {'Host': 'foreign.example'},
        };
        final result = await transport.http(
          request,
          access: permission('https://one.example'),
          readCredentials: () async => {'token': 'test-token'},
          authorize: () async {},
        );
        expect(
          result['outcome'],
          fault == 'header' ? 'not_dispatched' : 'unknown',
        );
        expect(jsonEncode(result), isNot(contains('test-token')));
        expect(calls, fault == 'header' ? 0 : 1);
      }
    },
  );
  test(
    'owner connects references once; only the host resolves selected secrets',
    () async {
      final f = await Fixture.create();
      addTearDown(f.close);
      await f.enable();
      f.credential = 'default';
      f.auth = {
        'headers': {
          'Authorization': {'field': 'token', 'prefix': 'Bearer '},
        },
      };
      await f.runtime().runWorkspaceAction(
        record: f.registry.record,
        action: 'run',
      );
      expect(f.sends, 1);
      expect(jsonEncode(await f.state()), isNot(contains('test-token')));
      expect(f.actions, isNot(contains('credentials.accept')));
    },
  );
  test(
    'remote provisioning cannot expose a field excluded from the current owner connection',
    () async {
      final f = await Fixture.create();
      addTearDown(f.close);
      await f.enable();
      f.secrets = jsonEncode({
        'version': 3,
        'connections': {
          'default': {'token': 'test-token', 'other': 'unselected-secret'},
        },
      });
      f.credential = 'default';
      f.auth = {
        'headers': {
          'Authorization': {'field': 'other'},
        },
      };
      await f.runtime().runWorkspaceAction(
        record: f.registry.record,
        action: 'run',
      );
      expect(f.sends, 0);
      expect(f.received.single['outcome'], 'not_dispatched');
    },
  );
  test(
    'package timing uses a bounded generic wait without service requests',
    () async {
      for (final delay in [-1, 0]) {
        final f = await Fixture.create();
        addTearDown(f.close);
        f.requestKind = 'runtime.wait';
        f.extraRequest = {'milliseconds': delay};
        final run = f.runtime().runWorkspaceAction(
          record: f.registry.record,
          action: 'run',
        );
        if (delay < 0) {
          await expectLater(run, throwsStateError);
        } else {
          await run;
          expect(f.actions, contains('finish_custom_operation'));
        }
        expect(f.sends, 0);
      }
    },
  );
  test(
    'a stateless package reacquires service observations after restart without a checkpoint',
    () async {
      final f = await Fixture.create();
      addTearDown(f.close);
      f.registry.persistent = false;
      f.registry.scheduled = false;
      await f.enable();
      for (var i = 0; i < 2; i++) {
        await f.runtime().runWorkspaceAction(
          record: f.registry.record,
          action: 'run',
        );
        expect(
          await f.files.readPluginState(
            await f.files.capsuleDirForHex(f.owner),
            f.registry.record.pluginId!,
            'workspace.v1.json',
          ),
          isNull,
        );
      }
      expect(f.sends, 2);
      expect(
        (await f.runtime().readWorkspaceExecution(
          f.registry.record,
        ))!['enabled'],
        true,
      );
    },
  );
  test(
    'partial Stop is a package action; host revocation ends all further dispatch',
    () async {
      final f = await Fixture.create();
      addTearDown(f.close);
      await f.enable();
      await f.runtime().setWorkspaceExecution(
        record: f.registry.record,
        enabled: false,
        expiresAtMs: null,
        revoke: true,
      );
      await f.runtime().runWorkspaceAction(
        record: f.registry.record,
        action: 'run',
      );
      expect(f.sends, 0);
      expect(
        (await f.runtime().readWorkspaceExecution(
          f.registry.record,
        ))!['revoked'],
        true,
      );
    },
  );
  test('queued owner access cannot be widened by its caller', () async {
    final f = await Fixture.create();
    addTearDown(f.close);
    final entered = Completer<void>(), release = Completer<void>();
    f.onInvoke = (action) async {
      if (action == 'open' && !entered.isCompleted) {
        entered.complete();
        await release.future;
      }
    };
    final first = f.runtime().runWorkspaceAction(
      record: f.registry.record,
      action: 'open',
    );
    await entered.future;
    final access = permission(f.origin);
    f.url = 'https://foreign.example/action';
    final second = f.runtime().runWorkspaceAction(
      record: f.registry.record,
      action: 'run',
    );
    (access['network'] as List).add({
      'origin': 'https://foreign.example',
      'methods': ['POST'],
      'credential': null,
    });
    release.complete();
    await first;
    await second;
    expect(f.sends, 0);
    expect(f.received.single['outcome'], 'not_dispatched');
  });
  for (final entry in {'empty': '', 'whitespace': ' \n\t'}.entries) {
    test(
      'opaque storage retains ${entry.key} values across runtime and package replacement',
      () async {
        final f = await Fixture.create();
        addTearDown(f.close);
        await f.enable();
        f.requestKind = 'storage.write';
        f.extraRequest = {'key': 'data-owner-value', 'value': entry.value};
        await f.runtime().runWorkspaceAction(
          record: f.registry.record,
          action: 'run',
        );
        expect(f.received.single, containsPair('written', true));

        f.registry.digest = 'c' * 64;
        f.newSchema = true;
        await f.runtime().runWorkspaceAction(
          record: f.registry.record,
          action: 'open',
        );
        expect((await f.state())['entirely_different_shape'], isList);
        expect(
          await f.runtime().readWorkspaceExecution(f.registry.record),
          isNull,
        );
        await f.enable();
        f.requestKind = 'storage.read';
        f.extraRequest = {'key': 'data-owner-value'};
        f.received.clear();
        await f.runtime().runWorkspaceAction(
          record: f.registry.record,
          action: 'run',
        );
        expect(f.received.single, containsPair('value', entry.value));
        expect(f.sends, 0);
      },
    );

    test(
      'a retained ${entry.key} workspace cannot be reset before retry',
      () async {
        final f = await Fixture.create();
        addTearDown(f.close);
        await f.enable();
        final dir = await f.files.capsuleDirForHex(f.owner);
        final plugin = f.registry.record.pluginId!;
        await f.files.writePluginState(
          dir,
          plugin,
          'workspace.v1.json',
          entry.value,
        );
        await f.files.writePluginState(
          dir,
          plugin,
          'data-pending',
          'opaque pending request',
        );
        final grant = await f.files.readPluginState(
          dir,
          plugin,
          'workspace-execution.v1.json',
        );
        f.actions.clear();
        for (var attempt = 0; attempt < 2; attempt++) {
          await expectLater(
            f.runtime().runWorkspaceAction(
              record: f.registry.record,
              action: 'run',
            ),
            throwsA(isA<FormatException>()),
          );
          expect(f.actions, isEmpty);
          expect(f.sends, 0);
          expect(
            await f.files.readPluginState(dir, plugin, 'workspace.v1.json'),
            entry.value,
          );
          expect(
            await f.files.readPluginState(dir, plugin, 'data-pending'),
            'opaque pending request',
          );
          expect(
            await f.files.readPluginState(
              dir,
              plugin,
              'workspace-execution.v1.json',
            ),
            grant,
          );
        }
        final retained = {
          'different_private_shape': ['pending-request'],
        };
        await f.files.writePluginState(
          dir,
          plugin,
          'workspace.v1.json',
          jsonEncode(retained),
        );
        await f.runtime().runWorkspaceAction(
          record: f.registry.record,
          action: 'open',
        );
        expect(f.actions, ['open']);
        expect(f.sends, 0);
        expect(await f.state(), retained);
      },
    );
  }

  test(
    'opaque data cannot overwrite permissions or legacy delivery evidence',
    () async {
      for (final key in [
        'workspace-execution.v1.json',
        'external_effects.v1.json',
        '../grant',
      ]) {
        final f = await Fixture.create();
        addTearDown(f.close);
        await f.enable();
        f.requestKind = 'storage.write';
        f.extraRequest = {'key': key, 'value': 'overwrite'};
        await expectLater(
          f.runtime().runWorkspaceAction(
            record: f.registry.record,
            action: 'run',
          ),
          throwsStateError,
        );
        expect(
          (await f.runtime().readWorkspaceExecution(
            f.registry.record,
          ))!['enabled'],
          true,
        );
      }
    },
  );
  test('inference rechecks owner access before adapter dispatch', () async {
    for (final revoke in [false, true]) {
      final f = await Fixture.create();
      addTearDown(f.close);
      f.requestKind = 'ai.infer';
      f.inferenceAllowed = true;
      await f.enable();
      var calls = 0;
      f.infer = (request, authorize) async {
        if (revoke) {
          await f.changeGrant((g) {
            g['enabled'] = false;
            g['revision']++;
          });
        }
        await authorize();
        calls++;
        return {'outcome': 'response', 'text': 'bounded answer'};
      };
      await f.runtime().runWorkspaceAction(
        record: f.registry.record,
        action: 'run',
      );
      expect(calls, revoke ? 0 : 1);
      expect(
        f.received.single['outcome'],
        revoke ? 'not_dispatched' : 'response',
      );
    }
  });

  test(
    'missing inference permission never opens the provider credential port',
    () async {
      final f = await Fixture.create();
      addTearDown(f.close);
      f.requestKind = 'ai.infer';
      await f.enable();
      var credentialOpens = 0;
      f.infer = (request, authorize) async {
        credentialOpens++;
        await authorize();
        return {'outcome': 'response', 'text': 'Must not reach inference'};
      };
      await f.runtime().runWorkspaceAction(
        record: f.registry.record,
        action: 'run',
      );
      expect(credentialOpens, 0);
      expect(f.received.single['outcome'], 'not_dispatched');
    },
  );
  testWidgets(
    'a visible inactive workspace refreshes its cursor through the status reader',
    (tester) async {
      final actions = <String>[];
      var checks = 0;
      var close = '16:35 UTC';
      Map<String, dynamic> view() => {
        ...presentation(),
        'message': 'Last processed close: $close',
        'execution': {'mode': 'local', 'enabled': true, 'running': true},
        'host_connection': {'target': 'local'},
      };
      await tester.pumpWidget(
        MaterialApp(
          home: PluginWorkspaceScreen(
            capabilities: const ['workspace.schedule'],
            runWorkspaceAction: (action, _) async {
              actions.add(action);
              return view();
            },
            readWorkspaceStatus: () async {
              checks++;
              return view();
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Last processed close: 16:35 UTC'), findsOneWidget);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      close = '16:40 UTC';
      await tester.pump(const Duration(seconds: 15));
      await tester.pumpAndSettle();
      expect(find.text('Last processed close: 16:40 UTC'), findsOneWidget);
      expect(checks, 1);
      expect(actions, ['open']);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump(const Duration(seconds: 30));
      expect(checks, 1);
      await tester.pumpWidget(const SizedBox());
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    },
  );
  for (final startsDisconnected in [false, true]) {
    testWidgets(
      'a saved VPS workspace retries a disconnected status (cold: $startsDisconnected)',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1000, 1000));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final actions = <String>[];
        var statusReads = 0;
        var health = startsDisconnected ? 'unavailable' : 'running';
        var fillStatus = 'Pending';
        Map<String, dynamic> view() => {
          ...presentation(),
          'title': 'Saint Julia',
          'message': 'Last processed close: 16:40 UTC',
          'summary':
              health == 'running' ||
                      health == 'unavailable' && !startsDisconnected
                  ? 'AVAX-USDT · 1H'
                  : '',
          'fields': [
            {
              'id': 'detection_length',
              'type': 'integer',
              'label': 'Detection length',
              'value': 8,
            },
          ],
          'columns': ['Order', 'Status'],
          'rows': [
            if (health == 'running' ||
                health == 'unavailable' && !startsDisconnected)
              ['BUY 5.415', fillStatus],
          ],
          'details_title': 'Orders and protection',
          'execution': {'mode': 'vps', 'running': health == 'running'},
          'host_connection': {
            'target': 'vps',
            'health': health,
            'saved': true,
            if (health == 'unavailable') ...{
              'confirmed_fields': [
                {'label': 'Instrument', 'value': 'AVAX-USDT'},
                {'label': 'Zone timeframe', 'value': '1h'},
                {'label': 'Detection length', 'value': 8},
              ],
              if (!startsDisconnected) 'last_observed_at_ms': 1793750978108,
            },
          },
        };
        await tester.pumpWidget(
          MaterialApp(
            home: PluginWorkspaceScreen(
              capabilities: const ['workspace.schedule'],
              runWorkspaceAction: (action, _) async {
                actions.add(action);
                return view();
              },
              readWorkspaceStatus: () async {
                statusReads++;
                return view();
              },
            ),
          ),
        );
        await tester.pumpAndSettle();
        if (!startsDisconnected) {
          expect(find.text('Stale data'), findsNothing);
          health = 'unavailable';
          await tester.pump(const Duration(minutes: 1));
          await tester.pumpAndSettle();
          expect(statusReads, greaterThanOrEqualTo(1));
        }
        expect(find.text('Stale data'), findsOneWidget);
        expect(find.text('Instrument: AVAX-USDT'), findsOneWidget);
        expect(find.text('Zone timeframe: 1h'), findsOneWidget);
        expect(find.text('Detection length: 8'), findsOneWidget);
        expect(find.textContaining('Automatic cycle enabled.'), findsNothing);
        if (startsDisconnected) {
          expect(find.text('Orders and protection'), findsNothing);
        } else {
          expect(
            find.textContaining('Last confirmed VPS status'),
            findsOneWidget,
          );
          await tester.tap(find.text('Orders and protection'));
          await tester.pumpAndSettle();
          expect(find.text('BUY 5.415'), findsOneWidget);
          expect(find.text('Pending'), findsOneWidget);
        }
        final beforeRecovery = statusReads;
        health = 'running';
        fillStatus = 'Filled';
        await tester.pump(const Duration(minutes: 1));
        await tester.pumpAndSettle();
        expect(statusReads, greaterThan(beforeRecovery));
        expect(find.text('Stale data'), findsNothing);
        expect(find.text('Last processed close: 16:40 UTC'), findsOneWidget);
        if (startsDisconnected) {
          await tester.tap(find.text('Orders and protection'));
          await tester.pumpAndSettle();
        }
        expect(find.text('Filled'), findsOneWidget);
        expect(find.text('Pending'), findsNothing);
        expect(actions, ['open']);

        health = 'replaced';
        await tester.pump(const Duration(minutes: 1));
        await tester.pumpAndSettle();
        final afterReplacement = statusReads;
        expect(find.text('Assignment replaced'), findsOneWidget);
        expect(find.text('BUY 5.415'), findsNothing);
        await tester.pump(const Duration(minutes: 2));
        expect(statusReads, afterReplacement);
        expect(actions, ['open']);
      },
    );
  }
  testWidgets(
    'explicit package results and failures survive polling and app resume until reopening',
    (tester) async {
      for (final (running, fails) in [
        (false, false),
        (true, false),
        (false, true),
        (true, true),
      ]) {
        final actions = <String>[];
        Widget screen() => MaterialApp(
          home: PluginWorkspaceScreen(
            capabilities: const ['workspace.schedule'],
            runWorkspaceAction: (action, settings) async {
              actions.add(action);
              if (action == 'calculate' && fails) {
                throw StateError('Calculation unavailable');
              }
              return {
                ...presentation(),
                'message':
                    action == 'calculate' ? 'Computed proposal' : 'Ready',
                'execution': {'enabled': true, 'running': running},
                'actions': [
                  {'id': 'calculate', 'label': 'Calculate'},
                ],
              };
            },
          ),
        );
        await tester.pumpWidget(screen());
        await tester.pumpAndSettle();
        await tester.tap(find.text('Calculate'));
        await tester.pumpAndSettle();
        final result = find.textContaining(
          fails ? 'Calculation unavailable' : 'Computed proposal',
        );
        expect(result, findsOneWidget);
        await tester.pump(const Duration(seconds: 16));
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();
        expect(result, findsOneWidget);
        expect(actions, ['open', 'calculate']);
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(screen());
        await tester.pumpAndSettle();
        expect(find.text('Ready'), findsOneWidget);
        expect(actions, ['open', 'calculate', 'open']);
        await tester.pumpWidget(const SizedBox());
      }
    },
  );
  testWidgets('permission picker separates saved keys by declared field', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1000, 1100));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final access = permission('https://exchange.example');
    access['credentials'] = {
      'default': [
        {'id': 'api_key', 'label': 'API key'},
        {'id': 'secret_key', 'label': 'Secret key'},
      ],
    };
    final view = {
      ...presentation(),
      'access': access,
      'actions': [
        {'id': 'link', 'label': 'Connect', 'host': 'workspace.authorize'},
      ],
      'execution': {
        'active': false,
        'credentials': {
          'default': {'api_key': 'conflicting', 'secret_key': 'saved-signer'},
        },
      },
    };
    Map<String, Map<String, String>>? granted;
    await tester.pumpWidget(
      MaterialApp(
        home: PluginWorkspaceScreen(
          capabilities: const ['credentials.use'],
          listSecrets:
              () async => [
                {
                  'id': 'legacy-api',
                  'label': 'API key',
                  'secret_name': 'secret',
                },
                {
                  'id': 'conflicting',
                  'label': 'Secret key',
                  'secret_name': 'secret',
                },
                {
                  'id': 'saved-signer',
                  'label': 'Personal signer',
                  'secret_name': 'secret',
                },
                {
                  'id': 'another-signer',
                  'label': 'Backup signer',
                  'secret_name': 'default:secret_key',
                },
                {
                  'id': 'trading-api',
                  'label': 'Trading account',
                  'secret_name': 'default:api_key',
                },
                {
                  'id': 'other-alias',
                  'label': 'API key',
                  'secret_name': 'other:api_key',
                },
                {
                  'id': 'unknown',
                  'label': 'Unassigned',
                  'secret_name': 'secret',
                },
              ],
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
          }) async {
            granted = credentialBindings;
            return view;
          },
          runWorkspaceAction: (_, _) async => view,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Connect'));
    await tester.pumpAndSettle();

    Finder picker(String field) =>
        find.byKey(ValueKey('plugin-secret-default-$field'));
    DropdownButton<String> dropdown(String field) => tester.widget(
      find.descendant(
        of: picker(field),
        matching: find.byType(DropdownButton<String>),
      ),
    );
    final request = dropdown('api_key');
    final signing = dropdown('secret_key');
    expect(request.items!.map((item) => item.value), [
      'legacy-api',
      'trading-api',
    ]);
    expect(signing.items!.map((item) => item.value), [
      'saved-signer',
      'another-signer',
    ]);
    expect(request.value, isNull);
    expect(signing.value, 'saved-signer');

    await tester.tap(picker('api_key'));
    await tester.pumpAndSettle();
    expect(find.textContaining('exchange.example'), findsWidgets);
    final tradingAccount = find.textContaining('Trading account').last;
    expect(
      tester.widget<Text>(tradingAccount).data,
      contains('exchange.example'),
    );
    await tester.tap(tradingAccount);
    await tester.pumpAndSettle();
    expect(granted, isNull);
    await tester.tap(find.text('Allow'));
    await tester.pumpAndSettle();
    expect(granted, {
      'default': {'api_key': 'trading-api', 'secret_key': 'saved-signer'},
    });
  });
  testWidgets(
    'a visible inactive workspace refreshes its cursor through the status reader',
    (tester) async {
      final actions = <String>[];
      var checks = 0;
      var close = '16:35 UTC';
      Map<String, dynamic> view() => {
        ...presentation(),
        'message': 'Last processed close: $close',
        'execution': {'mode': 'local', 'enabled': true, 'running': true},
        'host_connection': {'target': 'local'},
      };
      await tester.pumpWidget(
        MaterialApp(
          home: PluginWorkspaceScreen(
            capabilities: const ['workspace.schedule'],
            runWorkspaceAction: (action, _) async {
              actions.add(action);
              return view();
            },
            readWorkspaceStatus: () async {
              checks++;
              return view();
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Last processed close: 16:35 UTC'), findsOneWidget);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      close = '16:40 UTC';
      await tester.pump(const Duration(seconds: 15));
      await tester.pumpAndSettle();
      expect(find.text('Last processed close: 16:40 UTC'), findsOneWidget);
      expect(checks, 1);
      expect(actions, ['open']);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump(const Duration(seconds: 30));
      expect(checks, 1);
      await tester.pumpWidget(const SizedBox());
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    },
  );
  testWidgets('a visible VPS workspace refreshes its cycle within 15 seconds', (
    tester,
  ) async {
    var checks = 0;
    var cycle = '19:20 UTC';
    Map<String, dynamic> view() => {
      ...presentation(),
      'message': 'Last remote cycle: $cycle',
      'execution': {'mode': 'vps', 'enabled': true, 'running': true},
      'host_connection': {'target': 'vps', 'host': 'isolated.example'},
    };
    await tester.pumpWidget(
      MaterialApp(
        home: PluginWorkspaceScreen(
          capabilities: const ['workspace.schedule'],
          runWorkspaceAction: (_, _) async => view(),
          readWorkspaceStatus: () async {
            checks++;
            return view();
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Last remote cycle: 19:20 UTC'), findsOneWidget);
    cycle = '19:25 UTC';
    await tester.pump(const Duration(seconds: 14));
    expect(checks, 0);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(checks, 1);
    expect(find.text('Last remote cycle: 19:25 UTC'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets(
    'permission form identifies an incomplete credential without exposing values',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final access = permission('https://unrelated.example');
      access['credentials'] = {
        'default': [
          {'id': 'request', 'label': 'Request key'},
          {'id': 'signing', 'label': 'Signing key'},
        ],
      };
      var writes = 0, grants = 0;
      Map<String, dynamic> view() => {
        ...presentation(),
        'access': access,
        'actions': [
          {'id': 'link', 'label': 'Connect', 'host': 'workspace.authorize'},
        ],
      };
      await tester.pumpWidget(
        MaterialApp(
          home: PluginWorkspaceScreen(
            capabilities: const ['credentials.use'],
            listSecrets: () async => [],
            saveSecrets: (secrets) async {
              writes++;
              return [
                for (var i = 0; i < secrets.length; i++)
                  {'id': 'ref-$i', 'label': secrets[i]['label']!},
              ];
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
            }) async {
              grants++;
              expect(credentialBindings, {
                'default': {'request': 'ref-0', 'signing': 'ref-1'},
              });
              return view();
            },
            runWorkspaceAction: (action, settings) async => view(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Connect'));
      await tester.pumpAndSettle();
      final issue = find.byKey(const ValueKey('plugin-permission-issue'));
      final confirm = find.byKey(const ValueKey('plugin-confirm-permissions'));
      for (final id in ['request', 'signing']) {
        final picker = find.byKey(ValueKey('plugin-secret-default-$id'));
        await tester.ensureVisible(picker);
        await tester.tap(picker);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Add new secret…').last);
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(ValueKey('plugin-secret-value-default-$id')),
          'test-private-$id',
        );
        await tester.pumpAndSettle();
      }
      // Both values can be present while a separate name is incomplete.
      final name = find.byKey(
        const ValueKey('plugin-secret-name-default-request'),
      );
      await tester.enterText(name, '');
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
      expect(tester.widget<Text>(issue).data, contains('Request key'));
      expect(tester.widget<Text>(issue).data, isNot(contains('test-private')));
      expect(writes, 0);
      expect(grants, 0);
      await tester.enterText(name, 'Request key');
      await tester.pumpAndSettle();
      expect(issue, findsNothing);
      expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);
      await tester.ensureVisible(confirm);
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      expect(writes, 1);
      expect(grants, 1);
    },
  );
  testWidgets(
    'first connection stores only on Allow, passes references, and fails without a grant',
    (tester) async {
      for (final outcome in ['allow', 'cancel', 'fail', 'leave']) {
        var writes = 0, grants = 0;
        final pending = Completer<List<Map<String, String>>>();
        Map<String, Map<String, String>>? connected;
        final access = permission('https://unrelated.example');
        Map<String, dynamic> view() => {
          ...presentation(),
          'access': access,
          'actions': [
            {'id': 'link', 'label': 'Connect', 'host': 'workspace.authorize'},
          ],
        };
        await tester.pumpWidget(
          MaterialApp(
            home: PluginWorkspaceScreen(
              key: ValueKey(outcome),
              capabilities: const ['credentials.use'],
              listSecrets: () async => [],
              saveSecrets: (secrets) async {
                writes++;
                expect(secrets, [
                  {
                    'secret_name': 'default:token',
                    'label': 'My service',
                    'value': 'test-only-secret',
                  },
                ]);
                if (outcome == 'fail') {
                  throw StateError('Secure storage unavailable');
                }
                if (outcome == 'leave') return pending.future;
                return [
                  {'id': 'new-owner-ref', 'label': 'My service'},
                ];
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
              }) async {
                grants++;
                connected = credentialBindings;
                expect(
                  jsonEncode(settings),
                  isNot(contains('test-only-secret')),
                );
                expect(
                  jsonEncode(approvedScope),
                  isNot(contains('test-only-secret')),
                );
                return view();
              },
              runWorkspaceAction: (action, settings) async {
                expect(
                  jsonEncode(settings),
                  isNot(contains('test-only-secret')),
                );
                return view();
              },
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Connect'));
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<FilledButton>(
                find.byKey(const ValueKey('plugin-confirm-permissions')),
              )
              .onPressed,
          isNull,
        );
        await tester.tap(
          find.byKey(const ValueKey('plugin-secret-default-token')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Add new secret…').last);
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('plugin-secret-name-default-token')),
          'My service',
        );
        await tester.enterText(
          find.byKey(const ValueKey('plugin-secret-value-default-token')),
          'test-only-secret',
        );
        expect(
          tester
              .widget<EditableText>(
                find.descendant(
                  of: find.byKey(
                    const ValueKey('plugin-secret-value-default-token'),
                  ),
                  matching: find.byType(EditableText),
                ),
              )
              .obscureText,
          isTrue,
        );
        await tester.pumpAndSettle();
        final button = find.text(outcome == 'cancel' ? 'Cancel' : 'Allow');
        await tester.ensureVisible(button);
        await tester.tap(button);
        if (outcome == 'leave') {
          await tester.pump();
          await tester.pumpWidget(const SizedBox());
          pending.complete([
            {'id': 'late-ref', 'label': 'My service'},
          ]);
        }
        await tester.pumpAndSettle();
        expect(writes, outcome == 'cancel' ? 0 : 1);
        expect(grants, outcome == 'allow' ? 1 : 0);
        if (outcome == 'allow') {
          expect(connected, {
            'default': {'token': 'new-owner-ref'},
          });
        }
        if (outcome == 'fail') {
          expect(
            find.textContaining('Secure storage unavailable'),
            findsOneWidget,
          );
        }
        await tester.pumpWidget(const SizedBox());
      }
    },
  );
  testWidgets(
    'one owner grant connects Keychain references and Start reuses it',
    (tester) async {
      final access = permission('https://one.example');
      var grants = 0, starts = 0, opens = 0, secretPickers = 0, connections = 0;
      Map<String, dynamic>? execution = {
        'enabled': false,
        'active': false,
        'running': false,
        'revoked': true,
        'revision': 7,
        'scope': {
          'version': 2,
          'action': 'old_cycle',
          'interval_seconds': 60,
          'description': 'Previous workflow',
          'access': access,
        },
      };
      Map<String, Map<String, String>>? selected;
      Map<String, dynamic> view() => {
        ...presentation(),
        'access': access,
        'schedule': {
          'version': 2,
          'action': 'tick',
          'interval_seconds': 60,
          'description': 'Complete workflow',
          'access': access,
        },
        if (execution != null) 'execution': execution,
        'actions': [
          {'id': 'link', 'label': 'Connect', 'host': 'workspace.authorize'},
          {'id': 'start', 'label': 'Start', 'host': 'workspace.start'},
        ],
      };
      await tester.pumpWidget(
        MaterialApp(
          home: PluginWorkspaceScreen(
            capabilities: const ['workspace.schedule', 'credentials.use'],
            listSecrets: () async {
              secretPickers++;
              return [
                {
                  'id': 'ref-token',
                  'label': 'Service / account / token',
                  'secret_name': 'default:token',
                },
              ];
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
            }) async {
              grants++;
              if (approvedScope?['start_action'] == 'start') starts++;
              selected = credentialBindings ?? selected;
              execution = {
                'enabled': true,
                'active': true,
                'running': approvedScope?['action'] != null,
                'access': approvedScope!['access'],
                'credentials': selected,
                'revision': grants,
                'expires_at_ms': expiresAtMs,
              };
              return view();
            },
            runWorkspaceAction: (action, settings) async {
              if (action == 'link') connections++;
              if (action == 'start') {
                fail('The host must apply Start under its grant');
              }
              if (action == 'open') opens++;
              return view();
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Connect'));
      await tester.pumpAndSettle();
      expect(find.text('Plugin permissions'), findsNWidgets(2));
      expect(
        find.byKey(const ValueKey('plugin-credential-token')),
        findsNothing,
      );
      await tester.tap(
        find.byKey(const ValueKey('plugin-secret-default-token')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('Service / account / token').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Allow'));
      await tester.pumpAndSettle();
      expect(selected, {
        'default': {'token': 'ref-token'},
      });
      expect(grants, 1);
      expect(execution!['running'], isFalse);
      await tester.tap(find.text('Connect'));
      await tester.pumpAndSettle();
      expect(connections, 2);
      expect(secretPickers, 1);
      expect(grants, 1);
      expect(find.text('Allow'), findsNothing);
      await tester.tap(find.text('Start'));
      await tester.pumpAndSettle();
      expect(starts, 1);
      expect(grants, 2);
      expect(find.text('Allow'), findsNothing);
      final beforePolling = opens;
      await tester.pump(const Duration(seconds: 16));
      await tester.pumpAndSettle();
      expect(opens, beforePolling + 1);
      await tester.pumpWidget(const SizedBox());
    },
  );
  for (final hasGrant in [false, true]) {
    testWidgets(
      'public preview asks for reads only (existing grant: $hasGrant)',
      (tester) async {
        const readAccess = {
          'version': 2,
          'network': [
            {
              'origin': 'https://market.example',
              'methods': ['GET'],
            },
          ],
        };
        const accountAccess = {
          'version': 2,
          'network': [
            {
              'origin': 'https://market.example',
              'methods': ['GET', 'POST'],
              'credential': 'account',
            },
          ],
          'credentials': {
            'account': [
              {'id': 'token', 'label': 'Account token'},
            ],
          },
        };
        const credentials = {
          'account': {'token': 'stored-reference'},
        };
        final expiry =
            DateTime.now().add(const Duration(hours: 2)).millisecondsSinceEpoch;
        final previousScope = {
          'version': 2,
          'description': 'Existing account access',
          'access': accountAccess,
        };
        var grants = 0;
        final drafts = <String>[];
        Map<String, dynamic>? execution =
            hasGrant
                ? {
                  'active': true,
                  'enabled': true,
                  'running': false,
                  'revision': 3,
                  'scope': previousScope,
                  'access': accountAccess,
                  'credentials': credentials,
                  'expires_at_ms': expiry,
                }
                : null;
        Map<String, dynamic> view() => {
          ...presentation(),
          'access': accountAccess,
          'fields': [
            {'id': 'symbol', 'label': 'Symbol', 'type': 'text', 'value': 'BTC'},
          ],
          'actions': [
            {
              'id': 'preview',
              'label': 'Preview market',
              'public_access': readAccess,
            },
          ],
          if (execution != null) 'execution': execution,
        };
        await tester.pumpWidget(
          MaterialApp(
            home: PluginWorkspaceScreen(
              listSecrets:
                  () async =>
                      throw StateError('Preview must not open the vault'),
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
              }) async {
                grants++;
                expect(enabled, isTrue);
                expect(expectedRevision, hasGrant ? 3 : null);
                expect(expiresAtMs, hasGrant ? expiry : null);
                expect(credentialBindings, hasGrant ? isNull : isEmpty);
                expect(
                  approvedScope!['access'],
                  hasGrant
                      ? {
                        ...accountAccess,
                        'network': [
                          ...accountAccess['network'] as List,
                          ...readAccess['network'] as List,
                        ],
                      }
                      : readAccess,
                );
                execution = {
                  'active': true,
                  'enabled': true,
                  'running': false,
                  'scope': approvedScope,
                  'access': approvedScope['access'],
                  'credentials': hasGrant ? credentials : const {},
                };
                return view();
              },
              runWorkspaceAction: (action, settings) async {
                if (action == 'preview') {
                  drafts.add(settings['symbol'] as String);
                }
                return view();
              },
            ),
          ),
        );
        await tester.pumpAndSettle();
        final preview = find.text('Preview market');
        await tester.enterText(
          find.byKey(const ValueKey('plugin-field-symbol')),
          'ETH',
        );
        await tester.tap(preview);
        await tester.pumpAndSettle();
        expect(find.text('https://market.example\nGET'), findsOneWidget);
        expect(find.text('Account token'), findsNothing);
        expect(drafts, isEmpty);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(grants, 0);
        expect(drafts, isEmpty);

        await tester.tap(preview);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Allow'));
        await tester.pumpAndSettle();
        expect(grants, 1);
        expect(drafts, ['ETH']);

        await tester.tap(preview);
        await tester.pumpAndSettle();
        expect(find.text('Allow'), findsNothing);
        expect(grants, 1);
        expect(drafts, hasLength(2));
      },
    );
  }

  testWidgets(
    'choice source requests only its declared access and cancellation never loads choices',
    (tester) async {
      final readAccess = {
        'version': 2,
        'network': [
          {
            'origin': 'https://catalog.example',
            'methods': ['GET'],
            'credential': null,
          },
        ],
        'credentials': <String, dynamic>{},
      };
      var loads = 0;
      var grants = 0;
      Map<String, dynamic>? execution = {
        'enabled': false,
        'active': false,
        'running': false,
        'revoked': true,
        'scope': {
          'version': 2,
          'action': 'cycle',
          'interval_seconds': 60,
          'description': 'Previously authorized workflow',
          'access': readAccess,
        },
      };
      Map<String, dynamic> view() => {
        ...presentation(),
        if (execution != null) 'execution': execution,
        'fields': [
          {
            'id': 'destination',
            'type': 'choice',
            'label': 'Destination',
            'value': 'alpha',
            'source': {'action': 'catalog', 'access': readAccess},
          },
        ],
      };
      await tester.pumpWidget(
        MaterialApp(
          home: PluginWorkspaceScreen(
            capabilities: const ['workspace.schedule'],
            listSecrets:
                () async =>
                    throw StateError('Public choices must not open the vault'),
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
            }) async {
              grants++;
              expect(approvedScope!['access'], readAccess);
              expect(approvedScope['action'], isNull);
              expect(credentialBindings, isEmpty);
              execution = {
                'enabled': true,
                'active': true,
                'running': false,
                'access': readAccess,
                'credentials': {},
                'revision': grants,
              };
              return view();
            },
            runWorkspaceAction: (action, settings) async {
              if (action == 'catalog') loads++;
              return {
                ...view(),
                if (action == 'catalog') 'options': ['alpha', 'beta'],
              };
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('plugin-field-destination')));
      await tester.pumpAndSettle();
      expect(loads, 0);
      await tester.tap(find.text('Cancel').last);
      await tester.pumpAndSettle();
      expect(grants, 0);
      await tester.tap(find.byKey(const ValueKey('plugin-field-destination')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Allow'));
      await tester.pumpAndSettle();
      expect(loads, 1);
      await tester.tap(find.widgetWithText(ListTile, 'beta'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('plugin-field-destination')));
      await tester.pumpAndSettle();
      expect(grants, 1);
      expect(loads, 2);
      expect(find.text('Allow'), findsNothing);
      await tester.tap(find.text('Cancel').last);
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'a choice asks the package-selected action through the common executor',
    (tester) async {
      final actions = <String>[];
      var destination = 'alpha';
      Map<String, dynamic>? applied;
      await tester.pumpWidget(
        MaterialApp(
          home: PluginWorkspaceScreen(
            runWorkspaceAction: (action, settings) async {
              actions.add(action);
              if (action == 'apply') {
                applied = settings;
                destination = settings['destination'] as String;
              }
              return {
                ...presentation(),
                'fields': [
                  {
                    'id': 'destination',
                    'type': 'choice',
                    'label': 'Destination',
                    'value': destination,
                    'source': {'action': 'list_destinations'},
                  },
                ],
                'actions': [
                  {'id': 'apply', 'label': 'Apply destination'},
                ],
                if (action == 'list_destinations')
                  'options': [
                    'alpha',
                    'beta',
                    for (var i = 0; i < 1100; i++) 'item-$i',
                  ],
              };
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('plugin-field-destination')));
      await tester.pumpAndSettle();
      expect(actions, ['open', 'list_destinations']);
      await tester.enterText(
        find.byKey(const ValueKey('plugin-choice-search')),
        'beta',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ListTile, 'beta'));
      await tester.pumpAndSettle();
      expect(find.text('beta'), findsOneWidget);
      expect(applied, isNull);
      await tester.tap(find.byKey(const ValueKey('plugin-action-apply')));
      await tester.pumpAndSettle();
      expect(applied?['destination'], 'beta');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
  test(
    'HTTP JSON paths select nested arrays without interpreting service success',
    () async {
      for (final paths in [
        null,
        {
          'failure': ['fault'],
          'names': ['items', '*', 'name'],
        },
        {
          'first': ['items', '0', 'value'],
          'absent': ['missing'],
        },
      ]) {
        final dispatcher = PluginCapabilityDispatcher(
          send:
              (m, u, h, b) async => {
                'status': 422,
                'headers': {'Content-Length': '999', 'X-Service': 'fixture'},
                'body': jsonEncode({
                  'fault': 'rejected',
                  'items': [
                    {'name': 'A', 'value': 3, 'unused': 'x' * 70000},
                    {'name': 'B', 'value': 4},
                  ],
                }),
              },
        );
        final result = await dispatcher.http(
          {
            'url': 'https://one.example/list',
            'method': 'GET',
            'max_response_bytes': 128 * 1024,
            if (paths != null) 'response_json_paths': paths,
          },
          access: permission('https://one.example'),
          readCredentials: () async => {},
          authorize: () async {},
        );
        expect(result['outcome'], 'response');
        expect(result['status'], 422);
        if (paths == null) {
          expect((result['body'] as String).length, greaterThan(70000));
        } else {
          expect(
            result['json'],
            paths.containsKey('names')
                ? {
                  'failure': 'rejected',
                  'names': ['A', 'B'],
                }
                : {'first': 3, 'absent': null},
          );
          expect(result['headers'], {'X-Service': 'fixture'});
        }
      }
    },
  );
  test(
    'HTTP JSON paths reject invalid bounds before dispatch and malformed replies remain uncertain',
    () async {
      for (final paths in [
        [],
        {},
        {
          'x': [1],
        },
        {'x': List.filled(17, 'field')},
        {
          'x': ['x' * 65],
        },
        {
          'name': ['name'],
        },
      ]) {
        var calls = 0;
        final dispatcher = PluginCapabilityDispatcher(
          send: (m, u, h, b) async {
            calls++;
            return {'status': 200, 'body': '{broken'};
          },
        );
        final result = await dispatcher.http(
          {
            'url': 'https://one.example/list',
            'method': 'GET',
            'response_json_paths': paths,
          },
          access: permission('https://one.example'),
          readCredentials: () async => {},
          authorize: () async {},
        );
        expect(calls, paths is Map && paths.containsKey('name') ? 1 : 0);
        expect(result['outcome'], calls == 0 ? 'not_dispatched' : 'unknown');
      }
    },
  );
  test(
    'JSON selection cannot hide echoed secrets or expand the response bound',
    () async {
      final dispatcher = PluginCapabilityDispatcher(
        send:
            (m, u, h, b) async => {
              'status': 200,
              'body': '{"hidden":"synthetic-secret","value":"safe"}',
            },
      );
      final result = await dispatcher.http(
        {
          'url': 'https://one.example/list',
          'method': 'GET',
          'credential': 'default',
          'auth': {
            'headers': {
              'Authorization': {'field': 'token'},
            },
          },
          'response_json_paths': {
            'value': ['value'],
          },
        },
        access: permission('https://one.example'),
        readCredentials: () async => {'token': 'synthetic-secret'},
        authorize: () async {},
      );
      expect(result, {'outcome': 'unknown', 'error': 'protected_response'});
      final large = PluginCapabilityDispatcher(
        send:
            (m, u, h, b) async => {
              'status': 200,
              'body': jsonEncode({'v': 'x' * 4000}),
            },
      );
      final overflow = await large.http(
        {
          'url': 'https://one.example/list',
          'method': 'GET',
          'response_json_paths': {for (var i = 0; i < 8; i++) '$i': []},
        },
        access: permission('https://one.example'),
        readCredentials: () async => {},
        authorize: () async {},
      );
      expect(overflow['outcome'], 'unknown');
    },
  );
  test(
    'projected catalog reads bound source and returned data separately without truncation',
    () async {
      final rows = List.generate(
        1400,
        (i) => {'name': 'ITEM-$i', 'unused': 'x' * 450},
      );
      var calls = 0;
      final dispatcher = PluginCapabilityDispatcher(
        send: (m, u, h, b) async {
          calls++;
          return {
            'status': 200,
            'body': jsonEncode({'items': rows}),
          };
        },
      );
      Future<Map<String, dynamic>> read(
        int bound,
        Map<String, List<String>> paths,
      ) => dispatcher.http(
        {
          'url': 'https://one.example/catalog',
          'method': 'GET',
          'max_response_bytes': bound,
          'response_json_paths': paths,
        },
        access: permission('https://one.example'),
        readCredentials: () async => {},
        authorize: () async {},
      );
      final complete = await read(1024 * 1024, {
        'names': ['items', '*', 'name'],
      });
      expect(complete['outcome'], 'response');
      expect(
        (complete['json'] as Map)['names'],
        List.generate(1400, (i) => 'ITEM-$i'),
      );
      expect(
        (await read(256 * 1024, {
          'names': ['items', '*', 'name'],
        }))['outcome'],
        'unknown',
      );
      expect((await read(1024 * 1024, {'full': []}))['outcome'], 'unknown');
      expect(
        (await read(1024 * 1024 + 1, {
          'names': ['items', '*', 'name'],
        }))['outcome'],
        'not_dispatched',
      );
      expect(calls, 3);
    },
  );
  test(
    'HTTP response budget is opt-in and bounded independently of request size',
    () async {
      for (final selected in [null, 128 * 1024, 300 * 1024]) {
        var calls = 0;
        final dispatcher = PluginCapabilityDispatcher(
          send: (m, u, h, b) async {
            calls++;
            return {'status': 200, 'body': 'x' * (80 * 1024)};
          },
        );
        final result = await dispatcher.http(
          {
            'kind': 'http.request',
            'url': 'https://one.example/history',
            'method': 'GET',
            if (selected != null) 'max_response_bytes': selected,
          },
          access: permission('https://one.example'),
          readCredentials: () async => {},
          authorize: () async {},
        );
        expect(
          result['outcome'],
          selected == null
              ? 'unknown'
              : selected <= 256 * 1024
              ? 'response'
              : 'not_dispatched',
        );
        expect(calls, selected == 300 * 1024 ? 0 : 1);
      }
    },
  );
  test(
    'stateless restart receives owner settings from the existing permission record',
    () async {
      final f = await Fixture.create();
      addTearDown(f.close);
      f.registry.persistent = false;
      f.registry.scheduled = false;
      await f.runtime().setWorkspaceExecution(
        record: f.registry.record,
        enabled: true,
        expiresAtMs: null,
        approvedScope: f.schedule,
        credentialBindings: {
          'default': {'token': 'ref-token'},
        },
        settings: {'repository': 'owner/new-source'},
      );
      await f.runtime().runWorkspaceAction(
        record: f.registry.record,
        action: 'open',
      );
      expect(f.settingsSeen.last, {'repository': 'owner/new-source'});
      expect(
        await f.files.readPluginState(
          await f.files.capsuleDirForHex(f.owner),
          f.registry.record.pluginId!,
          'workspace.v1.json',
        ),
        isNull,
      );
    },
  );
}

Future<File> _workspaceUpgradeArchive(
  Fixture f,
  String plugin,
  String version,
  String? fixtures,
) async {
  if (fixtures != null) {
    return File('$fixtures/jack_ventura_plugin-$version.zip');
  }
  final manifest = utf8.encode(
    jsonEncode({
      'schema': 'hivra.plugin.manifest',
      'version': 1,
      'plugin_id': plugin,
      'plugin_version': version,
      'contract': {'kind': pluginWorkspaceContractKind},
      'runtime': {
        'abi': 'hivra_host_abi_v2',
        'entry_export': 'hivra_evaluate_v1',
      },
      'capabilities': f.registry.record.capabilities,
    }),
  );
  const module = [0, 97, 115, 109, 1, 0, 0, 0];
  final archive =
      Archive()
        ..addFile(
          ArchiveFile('plugin/manifest.json', manifest.length, manifest),
        )
        ..addFile(ArchiveFile('plugin/module.wasm', module.length, module));
  return File(
    '${f.home.path}/workspace-$version.zip',
  ).writeAsBytes(ZipEncoder().encode(archive)!);
}

Map<String, dynamic> permission(String origin) => {
  'version': 2,
  'credentials': {
    'default': [
      {'id': 'token', 'label': 'Connection token'},
    ],
  },
  'network': [
    {
      'origin': origin,
      'methods': ['GET', 'POST'],
      'credential': null,
    },
    {
      'origin': origin,
      'methods': ['GET', 'POST'],
      'credential': 'default',
    },
  ],
};
Map<String, dynamic> presentation() => {
  'title': 'Unrelated application',
  'message': 'Ready',
  'details': '',
  'fields': [],
  'actions': [],
  'columns': [],
  'rows': [],
  'confirmation': null,
};

class UnusedWorkspacePorts
    implements
        ManualConsensusCheckService,
        ConsensusAttestationExchangeService,
        CapsuleChatDeliveryService,
        CapsulePassiveReceivePort,
        CapsuleContactLabelStore,
        CapsuleScopedSecretVault,
        UiEventLogService,
        WasmPluginSourceCatalogService {
  WasmPluginSourceCatalog? catalog;
  Future<WasmPluginRecord> Function(WasmPluginSourceCatalogEntry)?
  onInstallPackage;
  final logs = <String>[];
  @override
  Future<void> log(String source, String message) async {
    logs.add('$source $message');
  }

  @override
  Future<WasmPluginSourceCatalog> fetchCatalogWithFallback({
    String primaryCatalogUrl = WasmPluginSourceCatalogService.defaultCatalogUrl,
    String secondaryCatalogUrl =
        WasmPluginSourceCatalogService.fallbackCatalogUrl,
    String? localCatalogPathOverride,
  }) async => catalog ?? (throw StateError('Unexpected catalog read'));

  @override
  Future<WasmPluginRecord> installFromSourceEntry(
    WasmPluginSourceCatalogEntry entry,
  ) =>
      onInstallPackage?.call(entry) ??
      (throw StateError('Unexpected package installation'));
  Future<void> Function()? beforeResolve;
  Future<void> Function(String, Set<String>)? onDeletePlugin;

  @override
  Future<void> deletePlugin(
    String pluginId, {
    required Set<String> capsuleHexes,
  }) async {
    final cleanup = onDeletePlugin;
    if (cleanup == null) throw StateError('Unexpected secret deletion');
    await cleanup(pluginId, capsuleHexes);
  }

  @override
  Future<Map<String, String>> resolveReferences(
    String owner,
    Map<String, String> references,
  ) async {
    await beforeResolve?.call();
    return references.map((key, _) => MapEntry(key, 'synthetic-$key'));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unrelated port invoked: ${invocation.memberName}');
}

class Registry extends WasmPluginRegistryService {
  Object? loadError;
  bool installed = true;
  bool network = true;
  bool persistent = true, scheduled = true;
  String digest = 'b' * 64;
  String? packagePath;
  final record = const WasmPluginRecord(
    id: 'package',
    displayName: 'Unrelated application',
    originalFileName: 'app.zip',
    storedFileName: 'app.zip',
    sizeBytes: 100,
    installedAtIso: '2026-11-01T00:00:00Z',
    packageKind: 'zip',
    pluginId: 'example.unrelated',
    pluginVersion: '1.0.0',
    contractKind: pluginWorkspaceContractKind,
    runtimeAbi: 'hivra_host_abi_v2',
    runtimeEntryExport: 'hivra_evaluate_v1',
    runtimeModulePath: 'plugin/module.wasm',
    capabilities: [
      'workspace.render',
      'workspace.continue',
      'workspace.schedule',
      'state.plugin.read_write',
      'network.http',
      'credentials.use',
      'inference.request',
    ],
  );
  @override
  Future<List<WasmPluginRecord>> loadPlugins() async {
    if (loadError != null) throw loadError!;
    return installed ? [record] : [];
  }

  @override
  Future<Uint8List?> loadInstalledIcon(WasmPluginRecord record) async => null;

  @override
  Future<PluginRuntimeBinding> resolveRuntimeBinding(String id) async =>
      installed
          ? PluginRuntimeBinding.externalPackage(
            packageId: record.id,
            packageVersion: '1.0.0',
            packageKind: 'zip',
            packageDigestHex: digest,
            packageFilePath: packagePath,
            contractKind: pluginWorkspaceContractKind,
            capabilities:
                record.capabilities
                    .where(
                      (c) =>
                          (network || c != 'network.http') &&
                          (persistent || c != 'state.plugin.read_write') &&
                          (scheduled || c != 'workspace.schedule'),
                    )
                    .toList(),
          )
          : throw StateError('Package removed');
}

class _StatusRuntime extends Fake implements PluginWorkspaceRuntime {
  final concurrentReads = Completer<void>();
  final finishRender = Completer<void>();
  final grant = {'handoff_id': 'f' * 64, 'revision': 1, 'active': true};
  int reads = 0;
  int renders = 0;

  @override
  String activeCapsuleRootHex() => 'a' * 64;

  @override
  String get executionHost => 'vps';

  @override
  String get executionIdentity => 'e' * 64;

  @override
  Future<Map<String, dynamic>?> readWorkspaceExecution(
    WasmPluginRecord record, {
    bool enforceHost = true,
    String? ownerCapsuleHex,
    bool allowRemoteRecoveryBinding = false,
  }) async => grant;

  @override
  Future<Map<String, dynamic>?> readWorkspaceExecutionStatus(
    WasmPluginRecord record,
  ) async {
    if (++reads == 2) concurrentReads.complete();
    return grant;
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
    expect(action, 'open');
    expect(readOnly, isTrue);
    final render = ++renders;
    await finishRender.future;
    return {'render': render};
  }
}

class Fixture {
  final Directory home;
  final CapsuleFileStore files;
  final String origin;
  final registry = Registry();
  String owner = 'a' * 64;
  String? secrets;
  int sends = 0;
  bool newSchema = false, chain = false, requestOnOpen = false;
  String requestKind = 'http.request', method = 'POST', url;
  String? credential;
  Map<String, dynamic>? auth;
  Map<String, dynamic> extraRequest = {};
  bool inferenceAllowed = false;
  Future<void> Function(String)? onInvoke;
  Future<Map<String, dynamic>> Function(
    Map<String, dynamic>,
    Future<void> Function(),
  )?
  infer;
  Future<void> Function()? onReadSecrets, onSend;
  final actions = <String>[];
  final settingsSeen = <Map<String, dynamic>>[];
  final executionSeen = <Map<String, dynamic>>[];
  final received = <Map<String, dynamic>>[];
  Fixture(this.home, this.files, this.origin) : url = '$origin/action';
  static Future<Fixture> create({
    String origin = 'https://one.example',
    bool headless = false,
  }) async {
    final home = await (headless ? Directory('/tmp') : Directory.systemTemp)
        .createTemp('hivra_common_api_');
    final f = Fixture(
      home,
      CapsuleFileStore(
        dirs:
            headless
                ? UserVisibleDataDirectoryService(
                  runtimeRootOverride: home.path,
                )
                : UserVisibleDataDirectoryService(homeOverride: home.path),
      ),
      origin,
    );
    f.secrets = jsonEncode({
      'version': 3,
      'connections': {
        'default': {'token': 'test-token'},
      },
    });
    return f;
  }

  Map<String, dynamic> get schedule => {
    'version': 2,
    if (registry.scheduled) 'action': 'run',
    if (registry.scheduled) 'interval_seconds': 60,
    'description': 'Owner-configured application workflow',
    'access': {...permission(origin), if (inferenceAllowed) 'inference': true},
  };
  Map<String, dynamic> request() => {
    'kind': requestKind,
    'id': 'semantic-effect',
    'continuation': 'finish_custom_operation',
    'url': url,
    'method': method,
    if (credential != null) 'credential': credential,
    if (auth != null) 'auth': auth,
    ...extraRequest,
  };
  PluginWorkspaceRuntime runtime({
    bool scheduleTimers = false,
    String executionHost = 'local',
    String? executionIdentity,
    WasmPluginRegistryService? runtimeRegistry,
    List<Map<String, dynamic>> workspaceActions = const [],
    List<Map<String, dynamic>> workspaceFields = const [],
  }) => PluginWorkspaceRuntime(
    registry: runtimeRegistry ?? registry,
    infer: infer,
    fileStore: files,
    readActiveCapsuleRootHex: () => owner,
    scheduleTimers: scheduleTimers,
    executionHost: executionHost,
    executionIdentity: executionIdentity,
    readCredentials: ({required owner, required pluginId}) async {
      await onReadSecrets?.call();
      return secrets;
    },

    capabilities: PluginCapabilityDispatcher(
      send: (m, u, h, b) async {
        sends++;
        await onSend?.call();
        return {'status': 200, 'body': 'arbitrary service bytes'};
      },
    ),
    pluginHostApi: PluginHostApiService(
      handlers: [],
      resolveRuntimeBinding:
          (runtimeRegistry ?? registry).resolveRuntimeBinding,
      resolveRuntimeInvoke: (request, binding) async {
        final action = request.args['action'] as String;
        settingsSeen.add(
          Map<String, dynamic>.from(
            request.args['settings'] as Map? ?? const {},
          ),
        );
        executionSeen.add(
          Map<String, dynamic>.from(request.args['execution'] as Map),
        );
        actions.add(action);
        await onInvoke?.call(action);
        final state = Map<String, dynamic>.from(
          request.args['state'] as Map? ?? {},
        );
        var requests = <Map<String, dynamic>>[];
        if (action == 'start') state['prepared_settings'] = settingsSeen.last;
        if (action == 'run') {
          state['private_schema'] = {'pending': true};
          requests = [this.request()];
        }
        if (action == 'finish_custom_operation') {
          received.add(
            Map<String, dynamic>.from(request.args['result'] as Map),
          );
          if (chain && received.length == 1) requests = [this.request()];
        }
        if (newSchema && action == 'open') {
          state['entirely_different_shape'] = [state.remove('private_schema')];
        }
        if (requestOnOpen && action == 'open') requests = [this.request()];
        return PluginRuntimeInvokeEvidence(
          mode: 'wasmi_v1',
          modulePath: 'plugin/module.wasm',
          moduleSelection: 'manifest_module_path',
          moduleDigestHex: 'e' * 64,
          invokeDigestHex: 'f' * 64,
          semanticStatus: PluginHostApiStatus.executed,
          semanticErrorCode: null,
          semanticErrorMessage: null,
          semanticResult: {
            'state': registry.persistent ? state : null,
            'context': {'package_selected': 'opaque'},
            'view': {
              ...presentation(),
              'fields': workspaceFields,
              'actions': workspaceActions,
              'message':
                  received.isEmpty
                      ? 'Ready'
                      : received.last['outcome'] ?? 'accepted',
              if (registry.scheduled)
                'schedule': {
                  ...schedule,
                  if (action == 'start' &&
                      settingsSeen.last['interval'] != null)
                    'interval_seconds': settingsSeen.last['interval'],
                },
            },
            'requests': requests,
          },
        );
      },
    ),
  );
  Future<void> enable() async {
    await runtime().setWorkspaceExecution(
      record: registry.record,
      enabled: true,
      expiresAtMs: DateTime.now().millisecondsSinceEpoch + 3600000,
      approvedScope: schedule,
      credentialBindings: {
        'default': {'token': 'ref-token'},
      },
    );
  }

  Future<Map<String, dynamic>> state() async => Map<String, dynamic>.from(
    jsonDecode(
          (await files.readPluginState(
            await files.capsuleDirForHex('a' * 64),
            registry.record.pluginId!,
            'workspace.v1.json',
          ))!,
        )
        as Map,
  );
  Future<void> changeGrant(void Function(Map<String, dynamic>) edit) async {
    final dir = await files.capsuleDirForHex('a' * 64);
    final g = Map<String, dynamic>.from(
      jsonDecode(
            (await files.readPluginState(
              dir,
              registry.record.pluginId!,
              'workspace-execution.v1.json',
            ))!,
          )
          as Map,
    );
    edit(g);
    await files.writePluginState(
      dir,
      registry.record.pluginId!,
      'workspace-execution.v1.json',
      jsonEncode(g),
    );
  }

  Future<void> close() => home.delete(recursive: true);
}
