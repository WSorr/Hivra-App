import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:hivra_app/models/plugin_contract_ids.dart';
import 'package:hivra_app/models/plugin_host_api_models.dart';
import 'package:hivra_app/services/atomic_file_write_service.dart';
import 'package:hivra_app/services/capsule_file_store.dart';
import 'package:hivra_app/services/plugin_host_api_service.dart';
import 'package:hivra_app/services/plugin_workspace_runtime.dart';
import 'package:hivra_app/services/user_visible_data_directory_service.dart';
import 'package:hivra_app/services/wasm_plugin_registry_service.dart';

import 'fixtures/plugin_icon_fixture.dart';

class _TestUserVisibleDataDirectoryService
    extends UserVisibleDataDirectoryService {
  final Directory _root;

  const _TestUserVisibleDataDirectoryService(this._root);

  @override
  Future<Directory> rootDirectory({bool create = false}) async {
    if (create && !await _root.exists()) {
      await _root.create(recursive: true);
    }
    return _root;
  }

  @override
  Future<Directory> pluginsDirectory({bool create = false}) async {
    final dir = Directory('${_root.path}/Plugins');
    if (create && !await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }
}

class _BlockingRegistryWriteService extends AtomicFileWriteService {
  final Completer<void> firstRegistryWriteStarted = Completer<void>();
  final Completer<void> _releaseFirstRegistryWrite = Completer<void>();
  bool _blocked = false;

  void release() => _releaseFirstRegistryWrite.complete();

  @override
  Future<void> writeString(File target, String contents) async {
    if (!_blocked && target.path.endsWith('/registry.json')) {
      _blocked = true;
      firstRegistryWriteStarted.complete();
      await _releaseFirstRegistryWrite.future;
    }
    await super.writeString(target, contents);
  }
}

class _FailingRegistryWriteService extends AtomicFileWriteService {
  bool failNextRegistryWrite = false;

  @override
  Future<void> writeString(File target, String contents) async {
    if (failNextRegistryWrite && target.path.endsWith('/registry.json')) {
      failNextRegistryWrite = false;
      throw FileSystemException('Injected registry write failure', target.path);
    }
    await super.writeString(target, contents);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tempDocsDir;
  late WasmPluginRegistryService service;

  setUp(() async {
    tempDocsDir = await Directory.systemTemp.createTemp(
      'hivra_wasm_registry_test_',
    );
    service = WasmPluginRegistryService(
      dataDirs: _TestUserVisibleDataDirectoryService(tempDocsDir),
    );
  });

  tearDown(() async {
    if (await tempDocsDir.exists()) {
      await tempDocsDir.delete(recursive: true);
    }
  });

  test('loadPlugins returns empty when registry is missing', () async {
    final records = await service.loadPlugins();
    expect(records, isEmpty);
  });

  test('icon follows the installed ZIP digest on replacement', () async {
    final firstPng = pluginIconFixture();
    final first = await service.installPluginFromFile(
      await _createPluginPackage(tempDocsDir, version: '1.0.0', icon: firstPng),
    );
    final firstIcon = await service.loadInstalledIcon(first);
    expect(firstIcon, orderedEquals(firstPng));
    expect(await service.loadInstalledIcon(first), same(firstIcon));

    final rejected = await _createPluginPackage(
      tempDocsDir,
      version: '1.0.1',
      icon: pluginIconFixture(animated: true),
    );
    await expectLater(
      service.installPluginFromFile(rejected),
      throwsFormatException,
    );
    expect((await service.loadPlugins()).single.id, first.id);

    final nextPng = pluginIconFixture(red: 32);
    final next = await service.installPluginFromFile(
      await _createPluginPackage(tempDocsDir, version: '1.1.0', icon: nextPng),
    );
    expect((await service.loadPlugins()).single.id, next.id);
    expect(await service.loadInstalledIcon(next), orderedEquals(nextPng));
    expect(await service.loadInstalledIcon(first), isNull);

    final withoutIcon = await service.installPluginFromFile(
      await _createPluginPackage(tempDocsDir, version: '1.2.0'),
    );
    expect(await service.loadInstalledIcon(withoutIcon), isNull);
  });

  test(
    'loadPlugins preserves legacy records and sorts by installedAt desc',
    () async {
      final pluginsDir = await service.pluginsDirectory(create: true);
      await File(
        '${pluginsDir.path}/old.wasm',
      ).writeAsString('old', flush: true);
      await File(
        '${pluginsDir.path}/new.wasm',
      ).writeAsString('new', flush: true);
      final registry = File('${pluginsDir.path}/registry.json');
      await registry.writeAsString(
        jsonEncode([
          {
            'id': 'old',
            'displayName': 'Old',
            'originalFileName': 'old.wasm',
            'storedFileName': 'old.wasm',
            'sizeBytes': 1,
            'installedAtIso': '2026-03-29T10:00:00Z',
          },
          {
            'id': 'new',
            'displayName': 'New',
            'originalFileName': 'new.wasm',
            'storedFileName': 'new.wasm',
            'sizeBytes': 2,
            'installedAtIso': '2026-03-29T12:00:00Z',
          },
        ]),
        flush: true,
      );

      final records = await service.loadPlugins();

      expect(records.map((r) => r.id).toList(), ['new', 'old']);
    },
  );

  test('loadPlugins fails closed for a corrupted registry file', () async {
    final pluginsDir = await service.pluginsDirectory(create: true);
    final registry = File('${pluginsDir.path}/registry.json');
    await registry.writeAsString('{not-json', flush: true);

    await expectLater(service.loadPlugins(), throwsA(isA<FormatException>()));
  });

  test('unavailable registry path preserves packages until retry', () async {
    final source = await _createPluginPackage(tempDocsDir, version: '1.0.0');
    final record = await service.installPluginFromFile(source);
    final plugins = await service.pluginsDirectory();
    final registry = File('${plugins.path}/registry.json');
    final stored = File('${plugins.path}/${record.storedFileName}');
    final bytes = await stored.readAsBytes();
    final savedRegistry = await registry.rename(
      '${tempDocsDir.path}/saved-registry.json',
    );
    final reopened = WasmPluginRegistryService(
      dataDirs: _TestUserVisibleDataDirectoryService(tempDocsDir),
    );

    Future<void> expectReadUnavailable() async {
      Object? failure;
      try {
        await reopened.loadPlugins();
      } catch (error) {
        failure = error;
      }
      expect(
        await stored.exists(),
        isTrue,
        reason: 'An unavailable inventory must retain installed packages',
      );
      expect(await stored.readAsBytes(), bytes);
      expect(failure, isA<FormatException>());
      await expectLater(
        reopened.resolveRuntimeBinding(record.pluginId!),
        throwsFormatException,
      );
    }

    final directory = await Directory(registry.path).create();
    await expectReadUnavailable();
    await directory.delete();

    final link = await Link(
      registry.path,
    ).create('${tempDocsDir.path}/missing-registry.json');
    await expectReadUnavailable();
    await link.delete();

    await savedRegistry.rename(registry.path);
    await IOOverrides.runZoned(
      expectReadUnavailable,
      fseGetType:
          (path, followLinks) async =>
              path == registry.path
                  ? FileSystemEntityType.notFound
                  : FileSystemEntity.typeSync(path, followLinks: followLinks),
    );
    expect(
      (await reopened.resolveRuntimeBinding(record.pluginId!)).packageId,
      record.id,
    );
    expect(await stored.readAsBytes(), bytes);
  });

  test(
    'incomplete registry entries never admit execution or destructive cleanup',
    () async {
      final source = await _createPluginPackage(tempDocsDir, version: '1.0.0');
      final record = await service.installPluginFromFile(source);
      final plugins = await service.pluginsDirectory();
      final registry = File('${plugins.path}/registry.json');
      final validRegistry = await registry.readAsString();
      final stored = File('${plugins.path}/${record.storedFileName}');
      final packageBytes = await stored.readAsBytes();
      final unaccounted = File('${plugins.path}/unaccounted.zip');
      await unaccounted.writeAsBytes(packageBytes, flush: true);
      var cleanups = 0;

      for (final invalid in <Object?>[
        null,
        'bad-entry',
        7,
        <Object?>[],
        <String, Object?>{},
        {'id': 'missing-file'},
        {'storedFileName': 'unaccounted.zip'},
        {'id': ' ', 'storedFileName': 'unaccounted.zip'},
        {'id': 7, 'storedFileName': 'unaccounted.zip'},
        {'id': 'missing-name', 'storedFileName': '', 'removalPending': true},
        {
          ...record.toJson(),
          'id': 'unsafe-duplicate',
          'installedAtIso': '2000-01-01T00:00:00Z',
          'storedFileName': '../unaccounted.zip',
        },
      ]) {
        // A valid neighbor must not make a partial inventory safe for cleanup.
        for (final entries in [
          [invalid],
          [record.toJson(), invalid],
        ]) {
          final damaged = jsonEncode(entries);
          await registry.writeAsString(damaged, flush: true);
          final reopened = WasmPluginRegistryService(
            dataDirs: _TestUserVisibleDataDirectoryService(tempDocsDir),
          );
          for (final action in <Future<Object?> Function()>[
            () => reopened.loadPlugins(),
            () => reopened.resolveRuntimeBinding(record.pluginId!),
            () => reopened.installPluginFromFile(source),
            () => reopened.removePlugin(
              record.id,
              cleanup: () async {
                cleanups++;
              },
            ),
            () => reopened.withBackupPackages(
              {record.pluginId!: base64Encode(packageBytes)},
              () async => fail('Corrupt inventory must block legacy recovery'),
            ),
          ]) {
            Object? failure;
            try {
              await action();
            } catch (error) {
              failure = error;
            }
            expect(await registry.readAsString(), damaged);
            expect(
              await stored.exists(),
              isTrue,
              reason:
                  'A corrupt inventory must not delete an installed package',
            );
            expect(await stored.readAsBytes(), packageBytes);
            expect(await unaccounted.readAsBytes(), packageBytes);
            expect(cleanups, 0);
            expect(failure, isA<FormatException>());
          }
        }
      }

      // Repairing the inventory releases the same queue; no reset or fallback.
      await registry.writeAsString(validRegistry, flush: true);
      expect(
        (await service.resolveRuntimeBinding(record.pluginId!)).packageId,
        record.id,
      );
      expect(await stored.readAsBytes(), packageBytes);
      expect(await unaccounted.exists(), isFalse);
    },
  );

  test(
    'loadPlugins rejects unsafe paths and symlinks without deleting targets',
    () async {
      final pluginsDir = await service.pluginsDirectory(create: true);
      final outside = File('${tempDocsDir.path}/outside.zip');
      await outside.writeAsString('outside', flush: true);
      final registry = File('${pluginsDir.path}/registry.json');

      await registry.writeAsString(
        jsonEncode([
          {
            'id': 'traversal',
            'storedFileName': '../outside.zip',
            'installedAtIso': '2026-03-29T12:00:00Z',
          },
        ]),
        flush: true,
      );
      await expectLater(service.loadPlugins(), throwsA(isA<FormatException>()));
      expect(await outside.exists(), isTrue);

      final link = Link('${pluginsDir.path}/linked.zip');
      await link.create(outside.path);
      await registry.writeAsString(
        jsonEncode([
          {
            'id': 'symlink',
            'storedFileName': 'linked.zip',
            'installedAtIso': '2026-03-29T12:00:00Z',
          },
        ]),
        flush: true,
      );
      await expectLater(service.loadPlugins(), throwsA(isA<FormatException>()));
      expect(await outside.exists(), isTrue);
    },
  );

  test('install and remove plugin keeps registry and files in sync', () async {
    final sourceFile = await _createPluginPackage(
      tempDocsDir,
      version: '0.1.0',
    );

    final installed = await service.installPluginFromFile(sourceFile);
    expect(installed.originalFileName, 'transactional-demo-0.1.0.zip');

    final pluginsDir = await service.pluginsDirectory();
    final storedFile = File('${pluginsDir.path}/${installed.storedFileName}');
    expect(await storedFile.exists(), isTrue);

    final loaded = await service.loadPlugins();
    expect(loaded.any((record) => record.id == installed.id), isTrue);

    await service.removePlugin(installed.id);
    expect(await storedFile.exists(), isFalse);
    expect(
      (await service.loadPlugins()).any((record) => record.id == installed.id),
      isFalse,
    );
  });

  test('pending removal survives restart and cannot be reactivated', () async {
    final source = await _createPluginPackage(tempDocsDir, version: '1.0.0');
    final record = await service.installPluginFromFile(source);
    final stored = File(
      '${(await service.pluginsDirectory()).path}/${record.storedFileName}',
    );
    final entered = Completer<void>();
    final release = Completer<void>();
    final removing = expectLater(
      service.removePlugin(
        record.id,
        cleanup: () async {
          // Draining an action may recheck admission; it must not deadlock.
          expect(
            (await service.resolveRuntimeBinding(record.pluginId!)).source,
            isNot('external_package'),
          );
          entered.complete();
          await release.future;
          throw StateError('Injected secure cleanup failure');
        },
      ),
      throwsStateError,
    );
    await entered.future;
    final restarted = WasmPluginRegistryService(
      dataDirs: _TestUserVisibleDataDirectoryService(tempDocsDir),
    );
    var duplicateCleanups = 0;
    final joined = expectLater(
      restarted.removePlugin(
        record.id,
        cleanup: () async {
          duplicateCleanups++;
        },
      ),
      throwsStateError,
    );
    expect((await restarted.loadPlugins()).single.removalPending, isTrue);
    expect(await stored.exists(), isTrue);
    await expectLater(
      restarted.installPluginFromFile(source),
      throwsStateError,
    );
    var restored = false;
    await expectLater(
      restarted.withBackupPackages(
        {record.pluginId!: base64Encode(await source.readAsBytes())},
        () async {
          restored = true;
        },
      ),
      throwsStateError,
    );
    expect(restored, isFalse);
    final other = await restarted.installPluginFromFile(
      await _createPluginPackage(
        tempDocsDir,
        version: '2.0.0',
        pluginId: 'unrelated.plugin',
      ),
    );
    expect(
      (await restarted.resolveRuntimeBinding(other.pluginId!)).source,
      'external_package',
    );
    release.complete();
    await removing;
    await joined;
    expect(duplicateCleanups, 0);
    // Losing package bytes must not erase the outstanding cleanup obligation.
    await stored.delete();
    final nextProcess = WasmPluginRegistryService(
      dataDirs: _TestUserVisibleDataDirectoryService(tempDocsDir),
    );
    expect(
      (await nextProcess.loadPlugins())
          .where((r) => r.id == record.id)
          .single
          .removalPending,
      isTrue,
    );
    var cleaned = 0;
    await nextProcess.removePlugin(
      record.id,
      cleanup: () async {
        cleaned++;
      },
    );
    expect(cleaned, 1);
    expect((await nextProcess.loadPlugins()).map((r) => r.id), [other.id]);
    expect(await stored.exists(), isFalse);
  });

  test('failed final removal commit remains denied and retryable', () async {
    final source = await _createPluginPackage(tempDocsDir, version: '1.0.0');
    final record = await service.installPluginFromFile(source);
    final writes = _FailingRegistryWriteService();
    final failing = WasmPluginRegistryService(
      dataDirs: _TestUserVisibleDataDirectoryService(tempDocsDir),
      atomicWrites: writes,
    );
    var cleanups = 0;
    await expectLater(
      failing.removePlugin(
        record.id,
        cleanup: () async {
          cleanups++;
          writes.failNextRegistryWrite = true;
        },
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect((await service.loadPlugins()).single.removalPending, isTrue);
    expect(
      (await service.resolveRuntimeBinding(record.pluginId!)).source,
      isNot('external_package'),
    );
    await service.removePlugin(
      record.id,
      cleanup: () async {
        cleanups++;
      },
    );
    expect(cleanups, 2);
    expect(await service.loadPlugins(), isEmpty);
  });

  test(
    'raw module rejection preserves the installed ZIP and its binding',
    () async {
      final record = await service.installPluginFromFile(
        await _createPluginPackage(tempDocsDir, version: '0.1.0'),
      );
      final before = await service.resolveRuntimeBinding(record.pluginId!);
      final pluginsDir = await service.pluginsDirectory();
      final registry = File('${pluginsDir.path}/registry.json');
      final retained = await registry.readAsString();
      final raw = File('${tempDocsDir.path}/replacement.wasm');
      await raw.writeAsBytes(_wasmBytes, flush: true);
      for (final source in [raw, File('${tempDocsDir.path}/replacement.zip')]) {
        if (source != raw) await source.writeAsBytes(_wasmBytes, flush: true);
        await expectLater(
          service.installPluginFromFile(source),
          throwsA(isA<FormatException>()),
        );
        expect(await registry.readAsString(), retained);
        final current = await service.resolveRuntimeBinding(record.pluginId!);
        expect(current.packageId, before.packageId);
        expect(current.packageDigestHex, before.packageDigestHex);
      }
      expect(
        (await pluginsDir.list().toList()).map((entry) => entry.path).toSet(),
        {registry.path, '${pluginsDir.path}/${record.storedFileName}'},
      );
    },
  );

  test(
    'legacy raw record cannot bind and remains explicitly removable',
    () async {
      final pluginsDir = await service.pluginsDirectory(create: true);
      final raw = File('${pluginsDir.path}/legacy.wasm');
      await raw.writeAsBytes(_wasmBytes, flush: true);
      await File('${pluginsDir.path}/registry.json').writeAsString(
        jsonEncode([
          {
            'id': 'legacy',
            'storedFileName': 'legacy.wasm',
            'packageKind': 'wasm',
            'pluginId': 'hivra.contract.legacy.v1',
            'contractKind': 'capsule_chat',
            'runtimeAbi': 'hivra_host_abi_v2',
            'runtimeEntryExport': 'hivra_evaluate_v1',
            'capabilities': ['consensus_guard.read'],
          },
        ]),
        flush: true,
      );
      expect(
        (await service.resolveRuntimeBinding(
          'hivra.contract.legacy.v1',
        )).source,
        'host_fallback',
      );
      expect(await raw.exists(), isTrue);
      expect(await service.loadPlugins(), hasLength(1));
      await service.removePlugin('legacy');
      expect(await raw.exists(), isFalse);
      expect(await service.loadPlugins(), isEmpty);
    },
  );

  test('stores manifest metadata for zip package install', () async {
    final sourceFile = File('${tempDocsDir.path}/demo_contract.zip');
    await sourceFile.writeAsBytes(
      _zipBytes(
        files: {
          'plugin/manifest.json': jsonEncode({
            'schema': 'hivra.plugin.manifest',
            'version': 1,
            'release_version': '0.1.0',
            'display_name': 'Moltbook Ambassador',
            'plugin_id': 'hivra.contract.moltbook-ambassador.v1',
            'contract': {'kind': 'plugin_workspace_v1'},
            'runtime': {
              'abi': 'hivra_host_abi_v2',
              'entry_export': 'hivra_evaluate_v1',
              'module_path': 'plugin/module.wasm',
            },
            'capabilities': ['consensus_guard.read', 'workspace.render'],
          }),
          'plugin/module.wasm': const <int>[0, 97, 115, 109, 1, 0, 0, 0],
        },
      ),
      flush: true,
    );

    final installed = await service.installPluginFromFile(sourceFile);

    expect(installed.packageKind, 'zip');
    expect(installed.displayName, 'Moltbook Ambassador');
    expect(installed.pluginId, 'hivra.contract.moltbook-ambassador.v1');
    expect(installed.pluginVersion, '0.1.0');
    expect(installed.contractKind, 'plugin_workspace_v1');
    expect(installed.runtimeAbi, 'hivra_host_abi_v2');
    expect(installed.runtimeEntryExport, 'hivra_evaluate_v1');
    expect(installed.runtimeModulePath, 'plugin/module.wasm');
    expect(installed.capabilities, [
      'consensus_guard.read',
      'workspace.render',
    ]);

    final loaded = await service.loadPlugins();
    expect(loaded, isNotEmpty);
    expect(loaded.first.packageKind, 'zip');
    expect(loaded.first.displayName, 'Moltbook Ambassador');
    expect(loaded.first.pluginId, 'hivra.contract.moltbook-ambassador.v1');
  });

  test(
    'reinstalls same plugin_id + version without creating duplicates',
    () async {
      Future<File> createPackage(String name) async {
        final sourceFile = File('${tempDocsDir.path}/$name');
        await sourceFile.writeAsBytes(
          _zipBytes(
            files: {
              'plugin/manifest.json': jsonEncode({
                'schema': 'hivra.plugin.manifest',
                'version': 1,
                'release_version': '0.1.0',
                'plugin_id': 'hivra.contract.moltbook-ambassador.v1',
                'contract': {'kind': 'plugin_workspace_v1'},
                'runtime': {
                  'abi': 'hivra_host_abi_v2',
                  'entry_export': 'hivra_evaluate_v1',
                },
                'capabilities': ['workspace.continue', 'workspace.render'],
              }),
              'plugin/module.wasm': const <int>[0, 97, 115, 109, 1, 0, 0, 0],
            },
          ),
          flush: true,
        );
        return sourceFile;
      }

      final first = await service.installPluginFromFile(
        await createPackage('moltbook-a-0.1.0.zip'),
      );
      final pluginsDir = await service.pluginsDirectory();
      final firstStored = File('${pluginsDir.path}/${first.storedFileName}');
      expect(await firstStored.exists(), isTrue);

      final second = await service.installPluginFromFile(
        await createPackage('moltbook-b-0.1.0.zip'),
      );
      final secondStored = File('${pluginsDir.path}/${second.storedFileName}');
      expect(await secondStored.exists(), isTrue);
      expect(await firstStored.exists(), isFalse);

      final records = await service.loadPlugins();
      final samePlugin =
          records
              .where(
                (r) =>
                    r.pluginId == 'hivra.contract.moltbook-ambassador.v1' &&
                    r.pluginVersion == '0.1.0',
              )
              .toList();
      expect(samePlugin.length, 1);
      expect(samePlugin.first.id, second.id);
    },
  );

  test('canonicalizes plugin_id casing for replacement and binding', () async {
    final uppercase = await _createPluginPackage(
      tempDocsDir,
      version: '0.1.0',
      pluginId: 'HIVRA.CONTRACT.CASED.V1',
    );

    final installed = await service.installPluginFromFile(uppercase);

    expect(installed.pluginId, 'hivra.contract.cased.v1');
    final binding = await service.resolveRuntimeBinding(
      'Hivra.Contract.Cased.V1',
    );
    expect(binding.packageId, installed.id);

    final lowercase = await _createPluginPackage(
      tempDocsDir,
      version: '0.2.0',
      pluginId: 'hivra.contract.cased.v1',
    );
    final replacement = await service.installPluginFromFile(lowercase);

    expect((await service.loadPlugins()).map((r) => r.id), [replacement.id]);
    expect(
      (await service.resolveRuntimeBinding(
        'HIVRA.CONTRACT.CASED.V1',
      )).packageId,
      replacement.id,
    );
  });

  test(
    'replacement and restart preserve opaque state without crossing Capsule or plugin scope',
    () async {
      final dirs = _TestUserVisibleDataDirectoryService(tempDocsDir);
      final files = CapsuleFileStore(dirs: dirs);
      var owner = 'a' * 64;
      const plugin = 'hivra.contract.replaceable.v1';
      final capsuleA = await files.capsuleDirForHex(owner, create: true);
      final capsuleB = await files.capsuleDirForHex('b' * 64, create: true);
      const original = {
        'old_layout': [7, true],
      };
      const migrated = {
        'different_private_shape': {
          'opaque': [7, true],
        },
      };
      await files.writePluginState(
        capsuleA,
        plugin,
        'workspace.v1.json',
        jsonEncode(original),
      );
      await files.writePluginState(
        capsuleB,
        plugin,
        'workspace.v1.json',
        '{"foreign_capsule":true}',
      );
      await files.writePluginState(
        capsuleA,
        '$plugin.other',
        'workspace.v1.json',
        '{"foreign_plugin":true}',
      );
      final foreignCapsule = await files.readPluginState(
        capsuleB,
        plugin,
        'workspace.v1.json',
      );
      final foreignPlugin = await files.readPluginState(
        capsuleA,
        '$plugin.other',
        'workspace.v1.json',
      );
      var invokes = 0;
      Future<void> Function()? duringInvoke;
      var expectedState = <String, dynamic>{...original};
      var outputState = <String, dynamic>{...original};
      PluginWorkspaceRuntime runtime(WasmPluginRegistryService registry) =>
          PluginWorkspaceRuntime(
            registry: registry,
            fileStore: files,
            readActiveCapsuleRootHex: () => owner,
            scheduleTimers: false,
            readCredentials:
                ({required owner, required pluginId}) async =>
                    throw StateError(
                      'Read-only replacement must not read credentials',
                    ),

            pluginHostApi: PluginHostApiService(
              handlers: [],
              resolveRuntimeBinding: registry.resolveRuntimeBinding,
              resolveRuntimeInvoke: (request, _) async {
                invokes++;
                expect(request.pluginId, plugin);
                expect(request.args['state'], expectedState);
                await duringInvoke?.call();
                return PluginRuntimeInvokeEvidence(
                  mode: 'wasmi_v1',
                  modulePath: 'plugin/module.wasm',
                  moduleSelection: 'zip_manifest',
                  moduleDigestHex: 'c' * 64,
                  invokeDigestHex: 'd' * 64,
                  semanticStatus: PluginHostApiStatus.executed,
                  semanticErrorCode: null,
                  semanticErrorMessage: null,
                  semanticResult: {
                    'state': outputState,
                    'requests': [],
                    'view': {
                      'title': 'Replaceable workspace',
                      'message': '',
                      'details': '',
                      'fields': [],
                      'actions': [],
                      'columns': [],
                      'rows': [],
                    },
                  },
                );
              },
            ),
          );
      Future<File> package(String version, String id) => _createPluginPackage(
        tempDocsDir,
        version: version,
        pluginId: id,
        contractKind: pluginWorkspaceContractKind,
        capabilities: [
          'workspace.render',
          'workspace.continue',
          'state.plugin.read_write',
        ],
      );
      final installed = await service.installPluginFromFile(
        await package('1.0.0', plugin.toUpperCase()),
      );
      await runtime(
        service,
      ).runWorkspaceAction(record: installed, action: 'open');
      final replacement = await service.installPluginFromFile(
        await package('2.0.0', plugin),
      );
      expect(replacement.id, isNot(installed.id));
      expect(
        jsonDecode(
          (await files.readPluginState(capsuleA, plugin, 'workspace.v1.json'))!,
        ),
        original,
      );
      final readsBeforeStaleAction = invokes;
      await expectLater(
        runtime(service).runWorkspaceAction(record: installed, action: 'open'),
        throwsStateError,
      );
      expect(invokes, readsBeforeStaleAction);
      outputState = {...migrated};
      await runtime(
        service,
      ).runWorkspaceAction(record: replacement, action: 'open');
      expectedState = {...migrated};
      final restartedRegistry = WasmPluginRegistryService(dataDirs: dirs);
      final reopened = (await restartedRegistry.loadPlugins()).single;
      expect(reopened.pluginId, plugin);
      await runtime(
        restartedRegistry,
      ).runWorkspaceAction(record: reopened, action: 'open');
      expect(
        jsonDecode(
          (await files.readPluginState(capsuleA, plugin, 'workspace.v1.json'))!,
        ),
        migrated,
      );
      owner = 'b' * 64;
      expectedState = {'foreign_capsule': true};
      outputState = {...expectedState};
      await runtime(
        restartedRegistry,
      ).runWorkspaceAction(record: reopened, action: 'open');
      owner = 'a' * 64;
      expectedState = {...migrated};
      outputState = {'stale_write': true};
      duringInvoke = () async {
        await restartedRegistry.installPluginFromFile(
          await package('3.0.0', plugin.toUpperCase()),
        );
      };
      await expectLater(
        runtime(
          restartedRegistry,
        ).runWorkspaceAction(record: reopened, action: 'open'),
        throwsStateError,
      );
      expect(
        jsonDecode(
          (await files.readPluginState(capsuleA, plugin, 'workspace.v1.json'))!,
        ),
        migrated,
      );
      final newest = (await restartedRegistry.loadPlugins()).single;
      duringInvoke = () => restartedRegistry.removePlugin(newest.id);
      await expectLater(
        runtime(
          restartedRegistry,
        ).runWorkspaceAction(record: newest, action: 'open'),
        throwsStateError,
      );
      expect(
        jsonDecode(
          (await files.readPluginState(capsuleA, plugin, 'workspace.v1.json'))!,
        ),
        migrated,
      );
      expect(
        await files.readPluginState(capsuleB, plugin, 'workspace.v1.json'),
        foreignCapsule,
      );
      expect(
        await files.readPluginState(
          capsuleA,
          '$plugin.other',
          'workspace.v1.json',
        ),
        foreignPlugin,
      );
      for (final file in [
        'workspace-execution.v1.json',
        'external_effects.v1.json',
      ]) {
        expect(await files.readPluginState(capsuleA, plugin, file), isNull);
      }
      final readsBeforeRemoval = invokes;
      await expectLater(
        runtime(
          restartedRegistry,
        ).runWorkspaceAction(record: reopened, action: 'open'),
        throwsStateError,
      );
      expect(invokes, readsBeforeRemoval);
      expect(
        jsonDecode(
          (await files.readPluginState(capsuleA, plugin, 'workspace.v1.json'))!,
        ),
        migrated,
      );
    },
  );

  test(
    'unsafe identities cannot escape the plugin state scope or replace a valid package',
    () async {
      final installed = await service.installPluginFromFile(
        await _createPluginPackage(tempDocsDir, version: '1.0.0'),
      );
      final files = CapsuleFileStore(
        dirs: _TestUserVisibleDataDirectoryService(tempDocsDir),
      );
      final capsule = await files.capsuleDirForHex('a' * 64, create: true);
      for (final id in [
        '.',
        '..',
        '../other',
        'one/two',
        'one\\two',
        'non-ascii-é',
      ]) {
        await expectLater(
          files.writePluginState(capsule, id, 'workspace.v1.json', '{}'),
          throwsFormatException,
        );
        await expectLater(
          service.installPluginFromFile(
            await _createPluginPackage(
              tempDocsDir,
              version: '2.0.0',
              pluginId: id,
            ),
          ),
          throwsFormatException,
        );
        expect((await service.loadPlugins()).single.id, installed.id);
      }
      expect(await Directory('${capsule.path}/plugin_state').exists(), false);
      expect(await File('${capsule.path}/workspace.v1.json').exists(), false);
    },
  );

  test(
    'loads legacy uppercase registry records into the canonical identity',
    () async {
      final source = await _createPluginPackage(
        tempDocsDir,
        version: '0.3.0',
        pluginId: 'hivra.contract.legacy-case.v1',
      );
      final installed = await service.installPluginFromFile(source);
      final registryFile = File(
        '${(await service.pluginsDirectory()).path}/registry.json',
      );
      final raw = jsonDecode(await registryFile.readAsString()) as List;
      raw.single['pluginId'] = 'HIVRA.CONTRACT.LEGACY-CASE.V1';
      await registryFile.writeAsString(jsonEncode(raw), flush: true);

      final loaded = await service.loadPlugins();

      expect(loaded.single.pluginId, 'hivra.contract.legacy-case.v1');
      expect(
        (await service.resolveRuntimeBinding(
          'HIVRA.CONTRACT.LEGACY-CASE.V1',
        )).packageId,
        installed.id,
      );
    },
  );

  test(
    'installing a newer version replaces the active plugin package',
    () async {
      Future<File> createPackage(String version) async {
        final sourceFile = File('${tempDocsDir.path}/demo-$version.zip');
        await sourceFile.writeAsBytes(
          _zipBytes(
            files: {
              'plugin/manifest.json': jsonEncode({
                'schema': 'hivra.plugin.manifest',
                'version': 1,
                'release_version': version,
                'plugin_id': 'hivra.contract.demo.v1',
                'contract': {'kind': 'demo'},
                'runtime': {
                  'abi': 'hivra_host_abi_v2',
                  'entry_export': 'hivra_evaluate_v1',
                },
                'capabilities': ['workspace.render', 'workspace.continue'],
              }),
              'plugin/module.wasm': const <int>[0, 97, 115, 109, 1, 0, 0, 0],
            },
          ),
          flush: true,
        );
        return sourceFile;
      }

      final oldRecord = await service.installPluginFromFile(
        await createPackage('0.4.0'),
      );
      final pluginsDir = await service.pluginsDirectory();
      final oldFile = File('${pluginsDir.path}/${oldRecord.storedFileName}');

      final newRecord = await service.installPluginFromFile(
        await createPackage('0.5.0'),
      );
      final records = await service.loadPlugins();

      expect(
        records.where((record) => record.pluginId == 'hivra.contract.demo.v1'),
        hasLength(1),
      );
      expect(records.first.pluginVersion, '0.5.0');
      expect(await oldFile.exists(), isFalse);
      expect(
        await File('${pluginsDir.path}/${newRecord.storedFileName}').exists(),
        isTrue,
      );
    },
  );

  test('serializes concurrent installs across registry instances', () async {
    final firstSource = _createPluginPackageSync(
      tempDocsDir,
      version: '0.1.0',
      pluginId: 'hivra.contract.first.v1',
    );
    final secondSource = _createPluginPackageSync(
      tempDocsDir,
      version: '0.2.0',
      pluginId: 'hivra.contract.second.v1',
    );
    final blockingWrites = _BlockingRegistryWriteService();
    final firstService = WasmPluginRegistryService(
      dataDirs: _TestUserVisibleDataDirectoryService(tempDocsDir),
      atomicWrites: blockingWrites,
    );
    final secondService = WasmPluginRegistryService(
      dataDirs: _TestUserVisibleDataDirectoryService(tempDocsDir),
    );

    final firstInstall = firstService.installPluginFromFile(firstSource);
    await blockingWrites.firstRegistryWriteStarted.future;
    final secondInstall = secondService.installPluginFromFile(secondSource);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    blockingWrites.release();
    await Future.wait([firstInstall, secondInstall]);

    final installed = await service.loadPlugins();
    expect(installed, hasLength(2));
    expect(
      installed.map((record) => record.pluginId),
      containsAll(<String>[
        'hivra.contract.first.v1',
        'hivra.contract.second.v1',
      ]),
    );
  });

  test('failed update preserves the active record and package', () async {
    final oldSource = await _createPluginPackage(tempDocsDir, version: '0.4.0');
    final oldRecord = await service.installPluginFromFile(oldSource);
    final pluginsDir = await service.pluginsDirectory();
    final oldStoredFile = File(
      '${pluginsDir.path}/${oldRecord.storedFileName}',
    );
    final failingWrites = _FailingRegistryWriteService();
    final failingService = WasmPluginRegistryService(
      dataDirs: _TestUserVisibleDataDirectoryService(tempDocsDir),
      atomicWrites: failingWrites,
    );
    failingWrites.failNextRegistryWrite = true;

    await expectLater(
      () => failingService.installPluginFromFile(
        _createPluginPackageSync(tempDocsDir, version: '0.5.0'),
      ),
      throwsA(isA<FileSystemException>()),
    );

    final installed = await service.loadPlugins();
    expect(installed, hasLength(1));
    expect(installed.single.id, oldRecord.id);
    expect(installed.single.pluginVersion, '0.4.0');
    expect(await oldStoredFile.exists(), isTrue);
  });

  test('failed remove preserves the active record and package', () async {
    final source = await _createPluginPackage(tempDocsDir, version: '0.1.0');
    final record = await service.installPluginFromFile(source);
    final pluginsDir = await service.pluginsDirectory();
    final storedFile = File('${pluginsDir.path}/${record.storedFileName}');
    final failingWrites = _FailingRegistryWriteService();
    final failingService = WasmPluginRegistryService(
      dataDirs: _TestUserVisibleDataDirectoryService(tempDocsDir),
      atomicWrites: failingWrites,
    );
    failingWrites.failNextRegistryWrite = true;
    var cleanups = 0;

    await expectLater(
      () => failingService.removePlugin(
        record.id,
        cleanup: () async {
          cleanups++;
        },
      ),
      throwsA(isA<FileSystemException>()),
    );

    final installed = await service.loadPlugins();
    expect(installed.map((entry) => entry.id), contains(record.id));
    expect(installed.single.removalPending, isFalse);
    expect(cleanups, 0);
    expect(await storedFile.exists(), isTrue);
  });

  test('loadPlugins removes interrupted package and temp orphans', () async {
    final pluginsDir = await service.pluginsDirectory(create: true);
    final orphanPackage = File('${pluginsDir.path}/orphan.zip');
    final orphanTemp = File('${pluginsDir.path}/registry.json.tmp.123.456');
    await orphanPackage.writeAsString('orphan', flush: true);
    await orphanTemp.writeAsString('temp', flush: true);

    expect(await service.loadPlugins(), isEmpty);
    expect(await orphanPackage.exists(), isFalse);
    expect(await orphanTemp.exists(), isFalse);
  });

  test(
    'loadPlugins self-heals duplicate plugin_id records across versions',
    () async {
      final pluginsDir = await service.pluginsDirectory(create: true);
      final staleFile = File('${pluginsDir.path}/stale.zip');
      final freshFile = File('${pluginsDir.path}/fresh.zip');
      await staleFile.writeAsString('stale', flush: true);
      await freshFile.writeAsString('fresh', flush: true);

      final registry = File('${pluginsDir.path}/registry.json');
      await registry.writeAsString(
        jsonEncode([
          {
            'id': 'fresh-id',
            'displayName': 'Moltbook',
            'originalFileName': 'moltbook_ambassador_plugin-0.2.0.zip',
            'storedFileName': 'fresh.zip',
            'sizeBytes': 10,
            'installedAtIso': '2026-04-09T12:00:00Z',
            'packageKind': 'zip',
            'pluginId': 'hivra.contract.moltbook-ambassador.v1',
            'pluginVersion': '0.2.0',
          },
          {
            'id': 'stale-id',
            'displayName': 'Moltbook',
            'originalFileName': 'moltbook_ambassador_plugin-0.1.0.zip',
            'storedFileName': 'stale.zip',
            'sizeBytes': 11,
            'installedAtIso': '2026-04-09T11:00:00Z',
            'packageKind': 'zip',
            'pluginId': 'hivra.contract.moltbook-ambassador.v1',
            'pluginVersion': '0.1.0',
          },
        ]),
        flush: true,
      );

      final records = await service.loadPlugins();
      expect(records.length, 1);
      expect(records.first.id, 'fresh-id');
      expect(await staleFile.exists(), isFalse);
      expect(await freshFile.exists(), isTrue);
    },
  );

  test(
    'loadPlugins prunes records with missing stored package files',
    () async {
      final pluginsDir = await service.pluginsDirectory(create: true);
      final presentFile = File('${pluginsDir.path}/present.zip');
      await presentFile.writeAsString('present', flush: true);

      final registry = File('${pluginsDir.path}/registry.json');
      await registry.writeAsString(
        jsonEncode([
          {
            'id': 'present-id',
            'displayName': 'Present',
            'originalFileName': 'present.zip',
            'storedFileName': 'present.zip',
            'sizeBytes': 10,
            'installedAtIso': '2026-04-10T12:00:00Z',
            'packageKind': 'zip',
            'pluginId': 'hivra.contract.moltbook-ambassador.v1',
            'pluginVersion': '0.1.0',
          },
          {
            'id': 'missing-id',
            'displayName': 'Missing',
            'originalFileName': 'missing.zip',
            'storedFileName': 'missing.zip',
            'sizeBytes': 10,
            'installedAtIso': '2026-04-10T11:00:00Z',
            'packageKind': 'zip',
            'pluginId': 'hivra.contract.capsule-chat.v1',
            'pluginVersion': '0.1.0',
          },
        ]),
        flush: true,
      );

      final loaded = await service.loadPlugins();
      expect(loaded.length, 1);
      expect(loaded.first.id, 'present-id');

      final repairedRegistry =
          jsonDecode(await registry.readAsString()) as List<dynamic>;
      expect(repairedRegistry.length, 1);
      expect(
        (repairedRegistry.first as Map<String, dynamic>)['id'],
        'present-id',
      );
    },
  );
}

const List<int> _wasmBytes = <int>[0, 97, 115, 109, 1, 0, 0, 0];

Future<File> _createPluginPackage(
  Directory root, {
  required String version,
  String pluginId = 'hivra.contract.transactional-demo.v1',
  String contractKind = 'transactional_demo',
  List<String> capabilities = const ['workspace.render'],
  List<int>? icon,
}) async {
  final file = _createPluginPackageSync(
    root,
    version: version,
    pluginId: pluginId,
    contractKind: contractKind,
    capabilities: capabilities,
    icon: icon,
  );
  await file.parent.create(recursive: true);
  return file;
}

File _createPluginPackageSync(
  Directory root, {
  required String version,
  String pluginId = 'hivra.contract.transactional-demo.v1',
  String contractKind = 'transactional_demo',
  List<String> capabilities = const ['workspace.render'],
  List<int>? icon,
}) {
  final file = File('${root.path}/transactional-demo-$version.zip');
  file.writeAsBytesSync(
    _zipBytes(
      files: {
        'plugin/manifest.json': jsonEncode({
          'schema': 'hivra.plugin.manifest',
          'version': 1,
          'release_version': version,
          'plugin_id': pluginId,
          if (icon != null) 'icon_path': 'plugin/icon.png',
          'contract': {'kind': contractKind},
          'runtime': {
            'abi': 'hivra_host_abi_v2',
            'entry_export': 'hivra_evaluate_v1',
          },
          'capabilities': capabilities,
        }),
        'plugin/module.wasm': _wasmBytes,
        if (icon != null) 'plugin/icon.png': icon,
      },
    ),
    flush: true,
  );
  return file;
}

List<int> _zipBytes({required Map<String, Object> files}) {
  final archive = Archive();
  for (final entry in files.entries) {
    final content = entry.value;
    final bytes = switch (content) {
      List<int> _ => content,
      String _ => utf8.encode(content),
      _ => throw ArgumentError('Unsupported zip content type for ${entry.key}'),
    };
    archive.addFile(ArchiveFile(entry.key, bytes.length, bytes));
  }
  final encoded = ZipEncoder().encode(archive);
  if (encoded == null) {
    throw StateError('Failed to encode zip test archive');
  }
  return encoded;
}
