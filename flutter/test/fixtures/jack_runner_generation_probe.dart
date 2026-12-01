import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:hivra_app/ffi/hivra_bindings.dart';
import 'package:hivra_app/models/plugin_contract_ids.dart';
import 'package:hivra_app/models/plugin_host_api_models.dart';
import 'package:hivra_app/services/capsule_file_store.dart';
import 'package:hivra_app/services/plugin_capability_dispatcher.dart';
import 'package:hivra_app/services/plugin_host_api_service.dart';
import 'package:hivra_app/services/plugin_workspace_runtime.dart';
import 'package:hivra_app/services/user_visible_data_directory_service.dart';
import 'package:hivra_app/services/wasm_plugin_registry_service.dart';
import 'package:hivra_app/services/wasm_plugin_runtime_service.dart';

import '../../bin/plugin_workspace_runner.dart';

const _plugin = 'hivra.contract.jack-ventura.v1';
const _symbol = 'BTC-USDT';
final _owner = 'a' * 64;
final _executor = 'e' * 64;
final _account = sha256.convert(utf8.encode('bingx:LIVE:123456789')).toString();

typedef Json = Map<String, dynamic>;

void _check(bool ok, String step) {
  if (!ok) throw StateError(step);
}

Json _read(File file) => (jsonDecode(file.readAsStringSync()) as Map).cast();

String _normalized(Object? input) {
  Object? sort(Object? value) {
    if (value is Map<String, dynamic>) {
      return {
        for (final key in value.keys.toList()..sort()) key: sort(value[key]),
      };
    }
    if (value is List) return value.map(sort).toList();
    return value;
  }

  return jsonEncode(sort(input));
}

Json _response(Object data) => {
  'status': 200,
  'body': jsonEncode({'code': 0, 'data': data}),
};

Json _order() => {
  'orderId': '123',
  'symbol': _symbol,
  'clientOrderId': 'b' * 40,
  'side': 'BUY',
  'positionSide': 'LONG',
  'type': 'LIMIT',
  'origQty': '1',
  'price': '96.5',
  'executedQty': '0.5',
  'avgPrice': '96.5',
  'status': 'PARTIALLY_FILLED',
};

class _Fixture {
  final Directory root;
  final UserVisibleDataDirectoryService dirs;
  final WasmPluginRegistryService registry;
  final CapsuleFileStore files;
  final WasmPluginRuntimeService wasm = WasmPluginRuntimeService(
    invokeJson: HivraBindings.invokeInstalledWasmJson,
  );

  _Fixture(this.root)
    : dirs = UserVisibleDataDirectoryService(runtimeRootOverride: root.path),
      registry = WasmPluginRegistryService(
        dataDirs: UserVisibleDataDirectoryService(
          runtimeRootOverride: root.path,
        ),
      ),
      files = CapsuleFileStore(
        dirs: UserVisibleDataDirectoryService(runtimeRootOverride: root.path),
      );

  File file(String name) => File('${root.path}/$name');

  PluginWorkspaceRuntime runtime(
    PluginHostApiService host, {
    String? generation,
    PluginCapabilityDispatcher? dispatcher,
  }) => PluginWorkspaceRuntime(
    registry: registry,
    pluginHostApi: host,
    fileStore: files,
    readActiveCapsuleRootHex: () => _owner,
    scheduleTimers: false,
    executionHost: 'vps',
    executionIdentity: _executor,
    runnerGeneration: generation,
    readCredentials:
        ({required owner, required pluginId}) async => jsonEncode({
          'version': 3,
          'connections': {
            'default': {
              'api_key': 'fixture-api',
              'secret_key': 'fixture-secret',
            },
          },
        }),
    capabilities:
        dispatcher ??
        PluginCapabilityDispatcher(
          send:
              (_, _, _, _) async =>
                  throw StateError('Test transport is required'),
        ),
  );

  Future<void> child(String mode) async {
    final generation = WorkspaceRunner.processGeneration;
    final host = PluginHostApiService(
      handlers: [],
      resolveRuntimeBinding: registry.resolveRuntimeBinding,
      resolveRuntimeInvoke: (request, binding) async {
        final args = request.args;
        final output = await wasm.invoke(request: request, binding: binding);
        final workspace = output?.semanticResult;
        if (output?.semanticErrorMessage != null && mode == 'hold') {
          stderr.writeln(
            'Mock WASM rejection: ${output?.semanticErrorMessage}',
          );
        }
        for (final raw in (workspace?['requests'] as List? ?? const [])) {
          final next = (raw as Map).cast<String, dynamic>();
          final url = next['url'] as String?;
          if (mode == 'hold' &&
              url != null &&
              Uri.parse(url).path.endsWith('/trade/order')) {
            file('continuation.json').writeAsStringSync(
              jsonEncode({
                'state': workspace?['state'],
                'context': workspace?['context'],
                'id': next['id'],
                'generation': args['execution']['runner_generation'],
              }),
              flush: true,
            );
          }
        }
        return output;
      },
    );
    final runtime = this.runtime(
      host,
      generation: mode == 'unknown' ? null : generation,
      dispatcher: PluginCapabilityDispatcher(
        send: (method, uri, _, _) async {
          final path = uri.path;
          file('requests.jsonl').writeAsStringSync(
            '${jsonEncode({'mode': mode, 'method': method, 'path': path})}\n',
            mode: FileMode.append,
            flush: true,
          );
          _check(
            method == 'GET' && uri.host == 'open-api.bingx.com',
            'Unexpected effect',
          );
          if (path.endsWith('/uid')) return _response({'uid': '123456789'});
          if (path.endsWith('/trade/order')) {
            if (mode == 'hold') {
              file(
                'in-flight',
              ).writeAsStringSync('accepted by mock', flush: true);
              await Completer<void>().future;
            }
            if (uri.queryParameters['orderId'] == '999' ||
                uri.queryParameters['clientOrderId'] == 'c' * 40) {
              return _response({
                ..._order(),
                'orderId': '999',
                'clientOrderId': 'c' * 40,
                'side': 'SELL',
                'origQty': '0.5',
                'price': '105',
                'executedQty': '0',
                'avgPrice': '0',
                'status': 'NEW',
              });
            }
            return _response(_order());
          }
          if (path.endsWith('/positions')) {
            return _response([
              {
                'symbol': _symbol,
                'positionId': '456',
                'positionSide': 'LONG',
                'positionAmt': '0.5',
                'avgPrice': '96.5',
              },
            ]);
          }
          if (path.endsWith('/openOrders')) return _response([]);
          throw StateError('Unexpected fixture service path');
        },
      ),
    );
    final runner = WorkspaceRunner(
      root: root,
      runtime: runtime,
      registry: registry,
      binding: _read(file('binding.json')),
    );
    await runner.start();
    stdout.writeln('READY $generation');
    await for (final command in stdin
        .transform(utf8.decoder)
        .transform(const LineSplitter())) {
      if (command == 'close') break;
      if (command == 'late') {
        final old = _read(file('continuation.json'));
        final late = _read(file('late.json'));
        final record = (await registry.loadPlugins()).single;
        final directory = await files.capsuleDirForHex(_owner);
        final current = jsonDecode(
          (await files.readPluginState(
            directory,
            record.pluginId!,
            'workspace.v1.json',
          ))!,
        );
        for (final state in [old['state'], current]) {
          final reply = await host.executeWithRuntimeHook(
            PluginHostApiRequest(
              schemaVersion: pluginHostApiSchemaVersion,
              pluginId: _plugin,
              method: pluginWorkspaceMethod,
              args: {
                'api_version': 2,
                'action': 'service_result',
                'state': state,
                'context': old['context'],
                'result': late,
                'observed_at_ms': DateTime.now().millisecondsSinceEpoch,
                'execution': {
                  'enabled': true,
                  'running': true,
                  'runner_generation': generation,
                },
              },
            ),
          );
          _check(
            reply.status != PluginHostApiStatus.executed &&
                (reply.errorMessage ?? '').contains('previous or unauthorized'),
            'Late response was not fenced by the package',
          );
        }
        stdout.writeln('LATE REJECTED');
      }
    }
    await runner.close();
  }
}

Json _seed(String generation, int now) {
  final open = now ~/ 60000 * 60000 - 60000;
  final settings = {
    'symbol': _symbol,
    'detection_length': 3,
    'margin': 6.9,
    'timeframes': '1m',
    'entry_margin': 1.93,
    'stop_percent': 20.0,
  };
  final plan = {
    'account_id': _account,
    'symbol': _symbol,
    'side': 'long',
    'timeframe': '1m',
    'origin': now - 3600000,
    'first_known': now - 1800000,
    'line_price': 96.5,
    'price': 96.5,
    'quantity': 1.0,
    'stop_price': 96.4,
    'margin': 1.93,
    'leverage': 50,
    'prepared_at_ms': now - 1000,
    'expires_at_ms': now + 3600000,
  };
  Json evidence(String id, String client, String status, double filled) => {
    'account_id': _account,
    'symbol': _symbol,
    'client_order_id': client,
    'order_id': id,
    'status': status,
    'filled_quantity': filled,
    'average_price': filled > 0 ? 96.5 : 0.0,
    'observed_at_ms': now,
  };
  return {
    'version': 2,
    'runner_generation': generation,
    'assignment_revision': 1,
    'new_entries': true,
    'engine': {
      'version': 1,
      'settings': settings,
      'complete': true,
      'observed_at': now,
      'current_price': 100.0,
      'frames': [
        {
          'timeframe': '1m',
          'last_open': open,
          'checked_at_ms': now,
          'formation_start': open,
          'atr': 2.0,
          'seed_sum': 20.0,
          'seed_count': 10,
          'bars': [
            [open, 100.0, 101.0, 99.0, 100.0],
          ],
          'swings': [],
          'buy': [],
          'sell': [],
        },
      ],
      'account': {
        'symbol': _symbol,
        'endpoint': 'LIVE',
        'account_id': _account,
        'account_label': 'Mock account',
        'available_margin': 30.0,
        'long_leverage': 50,
        'short_leverage': 20,
        'price_precision': 2,
        'quantity_precision': 3,
        'min_quantity': 0.001,
        'min_notional': 5.0,
        'observed_at_ms': now,
      },
      'entry': {
        'plan': plan,
        'attempted': true,
        'evidence': evidence('123', 'b' * 40, 'partial', 0.5),
        'observed_position_id': '456',
        'lifecycle_observed_at_ms': now,
        'position': {
          'position_id': '456',
          'side': 'long',
          'quantity': 0.5,
          'average_price': 96.5,
        },
        'profit_exit': {
          'plan': {
            'entry_plan': plan,
            'position_id': '456',
            'quantity': 0.5,
            'average_price': 96.5,
            'price': 105.0,
            'prepared_at_ms': now - 500,
            'expires_at_ms': now + 59500,
          },
          'attempted': true,
          'evidence': evidence('999', 'c' * 40, 'open', 0),
        },
      },
    },
  };
}

Future<void> main(List<String> args) async {
  if (args.first == 'child') {
    Directory.current = Directory(args[3]);
    await _Fixture(Directory(args[1])).child(args[2]);
    return;
  }
  final zip = File(args[0]).absolute;
  final libraries = Directory(args[1]).absolute;
  final fixture = _Fixture(
    await Directory('/tmp').createTemp('jack_generation.'),
  );
  final children = <Process>[];
  try {
    final record = await fixture.registry.installPluginFromFile(zip);
    final binding = await fixture.registry.resolveRuntimeBinding(_plugin);
    final transport = {
      'owner': _owner,
      'plugin_id': _plugin,
      'package_id': record.id,
      'package_digest': binding.packageDigestHex,
      'executor_id': _executor,
    };
    fixture.file('binding.json').writeAsStringSync(jsonEncode(transport));
    final runtime = fixture.runtime(
      PluginHostApiService(
        handlers: [],
        resolveRuntimeBinding: fixture.registry.resolveRuntimeBinding,
        resolveRuntimeInvoke:
            (request, binding) =>
                fixture.wasm.invoke(request: request, binding: binding),
      ),
    );
    final cwd = Directory.current;
    Directory.current = libraries;
    await runtime.setWorkspaceExecution(
      record: record,
      enabled: true,
      expiresAtMs: null,
      approvedScope: {
        'version': 2,
        'action': 'cycle',
        'interval_seconds': 60,
        'description': 'Isolated exchange mock',
        'access': {
          'version': 2,
          'network': [
            {
              'origin': 'https://open-api.bingx.com',
              'methods': ['GET', 'POST', 'DELETE'],
              'credential': 'default',
            },
          ],
          'credentials': {
            'default': [
              {'id': 'api_key', 'label': 'Mock key'},
              {'id': 'secret_key', 'label': 'Mock secret'},
            ],
          },
        },
      },
      credentialBindings: {
        'default': {'api_key': 'fixture-ref-a', 'secret_key': 'fixture-ref-b'},
      },
    );
    Directory.current = cwd;
    final directory = await fixture.files.capsuleDirForHex(_owner);
    Future<(Process, String, Stream<String>)> spawn(String mode) async {
      final child = await Process.start(Platform.resolvedExecutable, [
        ...Platform.executableArguments,
        Platform.script.toFilePath(),
        'child',
        fixture.root.path,
        mode,
        libraries.path,
      ]);
      children.add(child);
      child.stderr.transform(utf8.decoder).listen(stderr.write);
      final output =
          child.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .asBroadcastStream();
      final ready = await output
          .firstWhere((line) => line.startsWith('READY '))
          .timeout(const Duration(seconds: 15));
      return (child, ready.substring(6), output);
    }

    Future<Json> action(String name) async => WorkspaceRunner.request(
      fixture.root,
      {...transport, 'command': 'action', 'action': name, 'settings': {}},
    );
    Future<Json> saved() async =>
        (jsonDecode(
                  (await fixture.files.readPluginState(
                    directory,
                    _plugin,
                    'workspace.v1.json',
                  ))!,
                )
                as Map)
            .cast();

    final (first, originalGeneration, _) = await spawn('hold');
    final initial = _seed(
      originalGeneration,
      DateTime.now().millisecondsSinceEpoch,
    );
    await fixture.files.writePluginState(
      directory,
      _plugin,
      'workspace.v1.json',
      jsonEncode(initial),
    );
    for (var i = 0; i < 2; i++) {
      final status = await action('open');
      _check(
        status['ok'] == true &&
            (await saved())['runner_generation'] == originalGeneration,
        'A new connection changed the active assignment',
      );
    }
    Object? holdResult;
    final held = action('refresh_order').then<void>(
      (result) {
        holdResult = result;
      },
      onError: (Object error) {
        holdResult = error;
      },
    );
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!fixture.file('in-flight').existsSync()) {
      _check(
        holdResult == null,
        'Old runner returned before the mock request: $holdResult',
      );
      _check(
        DateTime.now().isBefore(deadline),
        'Old runner did not reach provider',
      );
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    final context = _read(fixture.file('continuation.json'));
    _check(
      context['generation'] == originalGeneration,
      'Continuations changed generation',
    );
    first.kill(ProcessSignal.sigkill);
    await first.exitCode.timeout(const Duration(seconds: 10));
    await held.timeout(const Duration(seconds: 10));

    final (second, restartedGeneration, output) = await spawn('replacement');
    _check(
      restartedGeneration != originalGeneration,
      'Process restart did not rotate generation',
    );
    fixture
        .file('late.json')
        .writeAsStringSync(
          jsonEncode({
            ..._response({..._order(), 'executedQty': '0.75'}),
            'id': context['id'],
            'outcome': 'response',
          }),
        );
    final wake = await action('cycle');
    _check(wake['ok'] == true, 'Replacement wake failed');
    final detached = await saved();
    _check(
      detached['engine']['entry'] == null &&
          detached['runner_generation'] == null,
      'Existing order was still assigned after restart',
    );
    _check(
      detached['manual_orders'][0]['order_id'] == '123' &&
          detached['manual_orders'][0]['position_id'] == '456' &&
          detached['manual_orders'][0]['exit_order_id'] == '999',
      'Manual references missing',
    );
    _check(
      _normalized(detached['engine']['frames']) ==
          _normalized(initial['engine']['frames']),
      'Candle calculation was discarded',
    );
    final acknowledgement = output.firstWhere(
      (line) => line == 'LATE REJECTED',
    );
    second.stdin.writeln('late');
    await acknowledgement.timeout(const Duration(seconds: 10));
    _check(
      jsonEncode(await saved()) == jsonEncode(detached),
      'Late response changed checkpoint',
    );
    second.stdin.writeln('close');
    _check(
      await second.exitCode.timeout(const Duration(seconds: 10)) == 0,
      'Replacement shutdown failed',
    );

    final (unknown, _, _) = await spawn('unknown');
    await fixture.files.writePluginState(
      directory,
      _plugin,
      'workspace.v1.json',
      jsonEncode(initial),
    );
    final read = await action('refresh_order');
    _check(read['ok'] == true, 'Unknown-generation read failed');
    unknown.stdin.writeln('close');
    _check(
      await unknown.exitCode.timeout(const Duration(seconds: 10)) == 0,
      'Read-only shutdown failed',
    );
    final requests =
        fixture
            .file('requests.jsonl')
            .readAsLinesSync()
            .map((line) => jsonDecode(line) as Map)
            .toList();
    _check(
      requests.any(
        (r) =>
            r['mode'] == 'unknown' &&
            r['path'].toString().endsWith('/positions'),
      ),
      'Unknown-generation order reconciliation did not run',
    );
    _check(
      requests.every((r) => r['method'] == 'GET' && r['mode'] != 'replacement'),
      'Restart or replay caused an external request on the old assignment',
    );
    stdout.writeln(
      'Runner process restart PASS: partial fill, late response fenced, candle cache retained, unknown generation GET only, zero mutations',
    );
  } finally {
    for (final child in children) {
      child.kill(ProcessSignal.sigkill);
      await child.exitCode;
    }
    await fixture.root.delete(recursive: true);
  }
}
