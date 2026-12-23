import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hivra_app/ffi/hivra_bindings.dart';
import 'package:hivra_app/services/capsule_file_store.dart';
import 'package:hivra_app/services/plugin_capability_dispatcher.dart';
import 'package:hivra_app/services/plugin_host_api_service.dart';
import 'package:hivra_app/services/plugin_workspace_runtime.dart';
import 'package:hivra_app/services/user_visible_data_directory_service.dart';
import 'package:hivra_app/services/wasm_plugin_registry_service.dart';
import 'package:hivra_app/services/wasm_plugin_runtime_service.dart';

import '../../bin/plugin_workspace_runner.dart';

typedef Json = Map<String, dynamic>;

void main() {
  final path = Platform.environment['JACK_PRODUCT_ARTIFACTS'];
  final repo = Platform.environment['JACK_PRODUCT_REPO'];
  test(
    'dev.4 preserves retained state and rejects a second assignment until Stop',
    () async {
      final oldCwd = Directory.current;
      Directory.current = path!;
      addTearDown(() => Directory.current = oldCwd);
      final mac = 'a' * 64, phone = 'b' * 64;
      final macKey = 'c' * 64, phoneKey = 'd' * 64;
      final zip = File('$path/jack_ventura_plugin-0.3.0-dev.4.zip');
      final bytes = await zip.readAsBytes();
      expect(
        sha256.convert(bytes).toString(),
        'f815ff1b17383ca59d2875782352e7ab14942b99c578a08343e2f82b56f4916c',
      );
      final scratch = await Directory.systemTemp.createTemp('jack-vps-device-');
      addTearDown(() => scratch.delete(recursive: true));
      final sourceRoot = await scratch.createTemp('source-');
      final targetRoot = await scratch.createTemp('vps-');
      final sourceDirs = UserVisibleDataDirectoryService(
        runtimeRootOverride: sourceRoot.path,
      );
      final targetDirs = UserVisibleDataDirectoryService(
        runtimeRootOverride: targetRoot.path,
      );
      final sourceRegistry = WasmPluginRegistryService(dataDirs: sourceDirs);
      final targetRegistry = WasmPluginRegistryService(dataDirs: targetDirs);
      final record = await sourceRegistry.installPluginFromFile(zip);
      final plugin = record.pluginId!;
      final targetFiles = CapsuleFileStore(dirs: targetDirs);
      final credentials = {
        'version': 3,
        'connections': {
          'default': {
            'api_key': 'synthetic-key',
            'secret_key': 'synthetic-secret',
          },
        },
      };
      final venue = await Process.start('node', [
        '$repo/plugins/jack_ventura_plugin/tests/mock/product-transport.cjs',
      ]);
      unawaited(venue.stderr.drain<void>());
      final lines = StreamIterator(
        venue.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      );
      addTearDown(() async {
        await venue.stdin.close();
        await lines.cancel();
        await venue.exitCode;
      });
      Future<dynamic> answer(Json input) async {
        venue.stdin.writeln(jsonEncode(input));
        expect(await lines.moveNext(), isTrue);
        final output = jsonDecode(lines.current) as Json;
        expect(output['error'], isNull);
        return output['value'];
      }

      var now = (await answer({'op': 'status'}))['now'] as int;
      final transport = <String>[];
      final requests = PluginCapabilityDispatcher(
        send: (method, uri, headers, body) async {
          transport.add(method);
          final response =
              await answer({
                    'op': 'request',
                    'method': method,
                    'url': uri.toString(),
                    'signed': headers.keys.any(
                      (h) => h.toLowerCase() == 'x-bx-apikey',
                    ),
                  })
                  as Json;
          now = response.remove('now') as int;
          return response;
        },
      );
      PluginWorkspaceRuntime host({
        required String owner,
        required UserVisibleDataDirectoryService dirs,
        required WasmPluginRegistryService registry,
        String? executor,
      }) {
        final wasm = WasmPluginRuntimeService(
          invokeJson: ({
            required Uint8List moduleBytes,
            required String entryExport,
            required Uint8List inputJsonBytes,
          }) {
            final input = jsonDecode(utf8.decode(inputJsonBytes)) as Json;
            input['observed_at_ms'] = now;
            return HivraBindings.invokeInstalledWasmJson(
              moduleBytes: moduleBytes,
              entryExport: entryExport,
              inputJsonBytes: Uint8List.fromList(
                utf8.encode(jsonEncode(input)),
              ),
            );
          },
        );
        return PluginWorkspaceRuntime(
          registry: registry,
          fileStore: CapsuleFileStore(dirs: dirs),
          readActiveCapsuleRootHex: () => owner,
          pluginHostApi: PluginHostApiService(
            handlers: [],
            resolveRuntimeBinding: registry.resolveRuntimeBinding,
            resolveRuntimeInvoke:
                (request, binding) =>
                    wasm.invoke(request: request, binding: binding),
          ),
          readCredentials:
              ({required owner, required pluginId}) async =>
                  jsonEncode(credentials),
          capabilities: requests,
          executionHost: executor == null ? 'local' : 'vps',
          executionIdentity: executor,
          scheduleTimers: false,
        );
      }

      final expires =
          DateTime.now().add(const Duration(hours: 24)).millisecondsSinceEpoch;
      Future<Json> startPayload(
        String owner,
        String key,
        String symbol,
        String frame,
      ) async {
        final local = host(
          owner: owner,
          dirs: sourceDirs,
          registry: sourceRegistry,
        );
        final view = await local.runWorkspaceAction(
          record: record,
          action: 'open',
          readOnly: true,
        );
        final assignment = await local.setWorkspaceExecution(
          record: record,
          enabled: true,
          expiresAtMs: expires,
          approvedScope: {
            ...view['schedule'] as Map,
            'start_action':
                (view['actions'] as List).singleWhere(
                  (action) => action['host'] == 'workspace.start',
                )['id'],
          },
          credentialBindings: const {
            'default': {'api_key': 'test-key', 'secret_key': 'test-secret'},
          },
          settings: {
            for (final field in view['fields'] as List)
              field['id'] as String: field['value'],
            'symbol': symbol,
            'zone_timeframe': frame,
            'entry_margin': 3.0,
          },
          releaseToExecutorId: key,
        );
        return {
          'owner': owner,
          'plugin_id': plugin,
          'executor_id': key,
          'package_digest': sha256.convert(bytes).toString(),
          'package': base64Encode(bytes),
          'credentials': credentials,
          'checkpoint': assignment,
          'expected_assignment': null,
        };
      }

      final macStart = await startPayload(mac, macKey, 'ALGO-USDT', '1h');
      final mobileStart = await startPayload(
        phone,
        phoneKey,
        'MNT-USDT',
        '15m',
      );
      final oldBinding = await WorkspaceRunner.setup(targetRoot, macStart);
      final oldRecord = (await targetRegistry.loadPlugins()).single;
      final macDir = await targetFiles.capsuleDirForHex(mac);
      final phoneDir = await targetFiles.capsuleDirForHex(phone, create: true);
      final oldWorkspace =
          (await targetFiles.readPluginState(
            macDir,
            plugin,
            'workspace.v1.json',
          ))!;
      final retainedPhone = jsonDecode(oldWorkspace) as Json;
      retainedPhone['engine']['settings']['symbol'] = 'MNT-USDT';
      retainedPhone['engine']['settings']['zone_timeframe'] = '5m';
      await targetFiles.writePluginState(
        phoneDir,
        plugin,
        'workspace.v1.json',
        jsonEncode(retainedPhone),
      );
      expect(
        await targetFiles.readPluginState(
          phoneDir,
          plugin,
          'workspace-execution.v1.json',
        ),
        isNull,
      );
      final oldRuntime = host(
        owner: mac,
        dirs: targetDirs,
        registry: targetRegistry,
        executor: macKey,
      );
      final running = WorkspaceRunner(
        root: targetRoot,
        registry: targetRegistry,
        runtime: oldRuntime,
        binding: oldBinding,
      );
      await running.start();
      addTearDown(running.close);
      final before = await running.dispatch({
        ...oldBinding,
        'command': 'status',
      });
      expect(before['view']['summary'], contains('ALGO-USDT'));
      expect(before['view']['execution']['expires_at_ms'], expires);
      final invalid = jsonDecode(jsonEncode(mobileStart)) as Json;
      invalid['checkpoint']['execution']['settings']['symbol'] = 'INVALID';
      await expectLater(
        WorkspaceRunner.setup(targetRoot, invalid, checkOnly: true),
        throwsA(anything),
      );
      final retained = await running.dispatch({
        ...oldBinding,
        'command': 'status',
      });
      expect(retained['runner'], before['runner']);
      expect(retained['view']['execution'], before['view']['execution']);
      await expectLater(
        WorkspaceRunner.setup(targetRoot, mobileStart, checkOnly: true),
        throwsStateError,
      );
      expect(
        (await running.dispatch({
          ...oldBinding,
          'command': 'status',
        }))['view']['execution']['running'],
        isTrue,
      );
      final execution = before['execution'] as Map;
      await running.dispatch({
        ...oldBinding,
        'command': 'execution',
        'enabled': false,
        'settings': <String, dynamic>{},
        'scope': null,
        'revoke': true,
        'expires_at_ms': null,
        'expected_revision': execution['revision'],
        'handoff_id': execution['handoff_id'],
      });
      await running.close();
      final oldGrant = await targetFiles.readPluginState(
        macDir,
        plugin,
        'workspace-execution.v1.json',
      );
      await expectLater(
        WorkspaceRunner.setup(targetRoot, invalid),
        throwsA(anything),
      );
      expect(
        await targetFiles.readPluginState(
          macDir,
          plugin,
          'workspace-execution.v1.json',
        ),
        oldGrant,
      );
      final replacement = await WorkspaceRunner.setup(targetRoot, mobileStart);
      expect(replacement['owner'], phone);
      expect(replacement['package_id'], oldRecord.id);
      expect(
        await targetFiles.readPluginState(macDir, plugin, 'workspace.v1.json'),
        oldWorkspace,
      );
      expect(transport, isEmpty);
      final phoneRuntime = host(
        owner: phone,
        dirs: targetDirs,
        registry: targetRegistry,
        executor: phoneKey,
      );
      final ready = await phoneRuntime.runWorkspaceAction(
        record: oldRecord,
        action: 'open',
        readOnly: true,
      );
      expect(ready['summary'], contains('MNT-USDT'));
      expect(ready['summary'], contains('15m'));
      final cycle = await phoneRuntime.runScheduledWorkspaceCycle(oldRecord);
      expect(cycle['execution']['last_error'], isNull);
      final after = await phoneRuntime.runWorkspaceAction(
        record: oldRecord,
        action: 'open',
        readOnly: true,
      );
      expect(after['execution']['last_checked_at_ms'], isA<int>());
      expect(transport, isNotEmpty);
      expect(transport, everyElement('GET'));
      expect((await answer({'op': 'status'}))['sent'], isEmpty);
    },
    skip: path == null || repo == null,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
