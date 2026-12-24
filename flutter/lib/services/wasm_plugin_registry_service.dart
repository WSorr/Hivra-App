import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../models/plugin_contract_ids.dart';
import '../models/plugin_host_api_models.dart';
import '../models/wasm_plugin_models.dart';
import 'atomic_file_write_service.dart';
import 'user_visible_data_directory_service.dart';
import 'wasm_plugin_package_preflight_service.dart';

class WasmPluginRegistryService {
  static const String _registryFileName = 'registry.json';
  static Future<void> _mutationTail = Future<void>.value();
  static final Map<String, Future<void>> _removals = {};
  static final _packageIcons = <String, Uint8List?>{};
  static const _maxCachedPackages = 16;
  final UserVisibleDataDirectoryService _dataDirs;
  final WasmPluginPackagePreflightService _preflight;
  final AtomicFileWriteService _atomicWrites;

  const WasmPluginRegistryService({
    UserVisibleDataDirectoryService dataDirs =
        const UserVisibleDataDirectoryService(),
    WasmPluginPackagePreflightService preflight =
        const WasmPluginPackagePreflightService(),
    AtomicFileWriteService atomicWrites = const AtomicFileWriteService(),
  }) : _dataDirs = dataDirs,
       _preflight = preflight,
       _atomicWrites = atomicWrites;

  Future<Directory> pluginsDirectory({bool create = false}) async {
    return _dataDirs.pluginsDirectory(create: create);
  }

  Future<Uint8List?> loadInstalledIcon(WasmPluginRecord record) async {
    if (record.packageKind != 'zip' || record.removalPending) return null;
    final file = _storedFile(await pluginsDirectory(), record);
    if (!await _isRegularFile(file)) return null;
    if (await file.length() >
        WasmPluginPackagePreflightService.maxPackageBytes) {
      throw const FormatException('Plugin package exceeds the size limit');
    }

    final bytes = await file.readAsBytes();
    final digest = sha256.convert(bytes).toString();
    if (_packageIcons.containsKey(digest)) {
      final cached = _packageIcons.remove(digest);
      _packageIcons[digest] = cached;
      return cached;
    }
    final icon = _preflight.inspectZipBytes(bytes).iconPng;
    if (_packageIcons.length == _maxCachedPackages) {
      _packageIcons.remove(_packageIcons.keys.first);
    }
    _packageIcons[digest] = icon;
    return icon;
  }

  Future<PluginRuntimeBinding> resolveRuntimeBinding(String pluginId) async {
    final normalizedPluginId = canonicalPluginId(pluginId);
    if (normalizedPluginId == null) {
      return const PluginRuntimeBinding.hostFallback();
    }

    final records = await loadPlugins();
    final pluginsDir = await pluginsDirectory();
    for (final record in records) {
      final recordPluginId = canonicalPluginId(record.pluginId);
      if (recordPluginId == null) {
        continue;
      }
      if (recordPluginId != normalizedPluginId) {
        continue;
      }
      if (record.removalPending) {
        return const PluginRuntimeBinding.hostFallback();
      }
      if (record.packageKind != 'zip') {
        return const PluginRuntimeBinding.hostFallback();
      }
      final packageFile = _storedFile(pluginsDir, record);
      final packagePath = packageFile.path;
      if (!await _isRegularFile(packageFile)) {
        return const PluginRuntimeBinding.hostFallback();
      }
      final bytes = await packageFile.readAsBytes();
      final packageDigestHex =
          bytes.isEmpty ? null : sha256.convert(bytes).toString();
      return PluginRuntimeBinding.externalPackage(
        packageId: record.id,
        packageVersion: record.pluginVersion,
        packageKind: record.packageKind,
        packageDigestHex: packageDigestHex,
        packageFilePath: packagePath,
        runtimeAbi: record.runtimeAbi,
        runtimeEntryExport: record.runtimeEntryExport,
        runtimeModulePath: record.runtimeModulePath,
        contractKind: record.contractKind,
        capabilities: record.capabilities,
      );
    }

    return const PluginRuntimeBinding.hostFallback();
  }

  Future<File> _registryFile({bool createDir = false}) async {
    final dir = await pluginsDirectory(create: createDir);
    return File('${dir.path}/$_registryFileName');
  }

  Future<List<WasmPluginRecord>> loadPlugins() async {
    return _serialized(_loadPluginsUnlocked);
  }

  Future<List<WasmPluginRecord>> _loadPluginsUnlocked() async {
    final file = await _registryFile();
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      // Type lookup also reports notFound on lookup errors.
      final RandomAccessFile opened;
      try {
        opened = await file.open();
      } on PathNotFoundException {
        await _cleanupUnreferencedFiles(const <WasmPluginRecord>[]);
        return const <WasmPluginRecord>[];
      }
      await opened.close();
    }
    if (type != FileSystemEntityType.file) {
      throw const FormatException('Plugin registry must be a regular file');
    }

    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! List) {
      throw const FormatException('Plugin registry must be a JSON list');
    }
    final records = <WasmPluginRecord>[];
    for (final entry in decoded) {
      // Cleanup needs a complete inventory, never a silently salvaged subset.
      if (entry is! Map<String, dynamic> ||
          entry['id'] is! String ||
          (entry['id'] as String).trim().isEmpty ||
          entry['storedFileName'] is! String ||
          !_isSafeStoredFileName(entry['storedFileName'] as String)) {
        throw const FormatException('Invalid plugin registry entry');
      }
      records.add(WasmPluginRecord.fromJson(entry));
    }
    records.sort((a, b) => b.installedAtIso.compareTo(a.installedAtIso));
    final deduped = _dedupeByPluginId(records);
    final existingOnly = await _filterRecordsWithStoredFile(deduped);
    if (existingOnly.length != records.length) {
      final stale =
          records
              .where(
                (record) => !existingOnly.any((kept) => kept.id == record.id),
              )
              .toList();
      await _writeRegistry(existingOnly);
      await _deleteStoredFilesForRecords(stale);
    }
    await _cleanupUnreferencedFiles(existingOnly);
    return existingOnly;
  }

  Future<void> _writeRegistry(List<WasmPluginRecord> records) async {
    final file = await _registryFile(createDir: true);
    final payload = records.map((record) => record.toJson()).toList();
    await _atomicWrites.writeString(file, jsonEncode(payload));
  }

  Future<WasmPluginRecord> installPluginFromFile(
    File sourceFile, {
    FutureOr<void> Function(WasmPluginRecord record)? validateRecord,
  }) async {
    return _serialized(
      () => _installPluginFromFileUnlocked(
        sourceFile,
        validateRecord: validateRecord,
      ),
    );
  }

  Future<WasmPluginRecord> _installPluginFromFileUnlocked(
    File sourceFile, {
    FutureOr<void> Function(WasmPluginRecord record)? validateRecord,
  }) async {
    final sourceName = _fileNameOnly(sourceFile.path);
    final extension = _fileExtension(sourceName).toLowerCase();
    if (extension != '.zip') {
      throw const FormatException(
        'Install a .zip plugin package containing manifest.json and a WASM module',
      );
    }
    final pluginsDir = await pluginsDirectory(create: true);
    final id = DateTime.now().microsecondsSinceEpoch.toString();
    final storedFileName = '$id$extension';
    final storedFile = File('${pluginsDir.path}/$storedFileName');
    var registryCommitted = false;
    try {
      final existing = await _loadPluginsUnlocked();
      await _atomicWrites.writeBytes(
        storedFile,
        await sourceFile.readAsBytes(),
      );
      final preflight = await _preflight.inspect(storedFile);
      final resolvedVersion = preflight.resolvedVersion(sourceName);
      final replaced = _recordsToReplace(
        existing: existing,
        incomingPluginId: preflight.pluginId,
      );
      if (replaced.any((record) => record.removalPending)) {
        throw StateError('Finish removing this plugin before installing it');
      }
      final record = WasmPluginRecord(
        id: id,
        displayName:
            preflight.displayName ??
            _displayNameFromFile(
              preflight.pluginId?.isNotEmpty == true
                  ? preflight.pluginId!
                  : sourceName,
            ),
        originalFileName: sourceName,
        storedFileName: storedFileName,
        sizeBytes: await storedFile.length(),
        installedAtIso: DateTime.now().toUtc().toIso8601String(),
        packageKind: preflight.packageKind,
        pluginId: preflight.pluginId,
        pluginVersion: resolvedVersion,
        contractKind: preflight.contractKind,
        runtimeAbi: preflight.runtimeAbi,
        runtimeEntryExport: preflight.runtimeEntryExport,
        runtimeModulePath: preflight.runtimeModulePath,
        capabilities: preflight.capabilities,
      );
      await validateRecord?.call(record);
      final kept =
          existing
              .where((entry) => !replaced.any((stale) => stale.id == entry.id))
              .toList();
      await _writeRegistry(<WasmPluginRecord>[record, ...kept]);
      registryCommitted = true;
      await _deleteStoredFilesForRecords(replaced);
      await _cleanupUnreferencedFiles(<WasmPluginRecord>[record, ...kept]);
      return record;
    } catch (_) {
      if (!registryCommitted) {
        await _deleteFileIfPresent(storedFile);
      }
      rethrow;
    }
  }

  Future<void> removePlugin(
    String id, {
    Future<void> Function()? cleanup,
  }) async {
    final key = '${(await pluginsDirectory()).absolute.path}::$id';
    final running = _removals[key];
    if (running != null) return running;
    final removal = _removePlugin(id, cleanup: cleanup);
    _removals[key] = removal;
    try {
      await removal;
    } finally {
      _removals.remove(key);
    }
  }

  Future<void> _removePlugin(
    String id, {
    Future<void> Function()? cleanup,
  }) async {
    final found = await _serialized(() async {
      final records = await _loadPluginsUnlocked();
      final selected = records.where((record) => record.id == id);
      if (selected.isEmpty) return false;
      if (!selected.single.removalPending) {
        await _writeRegistry([
          for (final record in records)
            if (record.id == id)
              WasmPluginRecord.fromJson({
                ...record.toJson(),
                'removalPending': true,
              })
            else
              record,
        ]);
      }
      return true;
    });
    if (!found) return;
    // Admission is durably closed. Do not hold the registry lock while draining
    // actions: their final binding checks must be able to observe that closure.
    await cleanup?.call();
    await _serialized(() => _removePluginUnlocked(id));
  }

  /// Read-only compatibility for existing full-state v3 exports. New backups
  /// never contain packages. Recovery may add missing packages but
  /// never replaces a package used by another Capsule with an older snapshot.
  Future<T> withBackupPackages<T>(
    Map<String, String> packages,
    Future<T> Function() restore,
  ) => _serialized(() async {
    final original = await _loadPluginsUnlocked();
    final dir = await pluginsDirectory();
    final stage = await Directory.systemTemp.createTemp(
      'hivra-backup-packages-',
    );
    final incoming = <File>[];
    final installed = <WasmPluginRecord>[];
    try {
      var total = 0;
      if (packages.length > 64) {
        throw const FormatException('Too many backup packages');
      }
      for (final entry in packages.entries) {
        if (canonicalPluginId(entry.key) != entry.key) {
          throw const FormatException('Invalid backup package identity');
        }
        final bytes = base64Decode(entry.value);
        total += bytes.length;
        if (bytes.length > 8 * 1024 * 1024 || total > 32 * 1024 * 1024) {
          throw const FormatException('Backup packages exceed the size limit');
        }
        final file = File('${stage.path}/${entry.key}.zip');
        await file.writeAsBytes(bytes, flush: true);
        final inspected = await _preflight.inspect(file);
        if (inspected.pluginId != entry.key) {
          throw const FormatException('Invalid backup package identity');
        }
        final current = original.where((r) => r.pluginId == entry.key);
        if (current.isNotEmpty) {
          if (current.single.removalPending) {
            throw StateError('Finish removing this plugin before recovery');
          }
          final currentBytes =
              await _storedFile(dir, current.single).readAsBytes();
          if (sha256.convert(currentBytes) != sha256.convert(bytes)) {
            throw StateError(
              'A different version of ${entry.key} is installed',
            );
          }
        } else {
          incoming.add(file);
        }
      }
      for (final file in incoming) {
        installed.add(await _installPluginFromFileUnlocked(file));
      }
      return await restore();
    } catch (_) {
      if (installed.isNotEmpty) {
        await _writeRegistry(original);
        await _deleteStoredFilesForRecords(installed);
      }
      rethrow;
    } finally {
      try {
        await stage.delete(recursive: true);
      } on FileSystemException {
        // Public package bytes only; no decrypted Capsule files or credentials.
      }
    }
  });

  Future<void> _removePluginUnlocked(String id) async {
    final records = await _loadPluginsUnlocked();
    final kept = <WasmPluginRecord>[];
    final removed = <WasmPluginRecord>[];

    for (final record in records) {
      if (record.id != id) {
        kept.add(record);
        continue;
      }
      removed.add(record);
    }

    await _writeRegistry(kept);
    await _deleteStoredFilesForRecords(removed);
    await _cleanupUnreferencedFiles(kept);
  }

  String _fileNameOnly(String path) {
    final normalized = path.replaceAll('\\', '/');
    final slash = normalized.lastIndexOf('/');
    return slash >= 0 ? normalized.substring(slash + 1) : normalized;
  }

  String _fileExtension(String fileName) {
    final dot = fileName.lastIndexOf('.');
    if (dot <= 0) return '';
    return fileName.substring(dot);
  }

  String _displayNameFromFile(String fileName) {
    final dot = fileName.lastIndexOf('.');
    final stem = dot > 0 ? fileName.substring(0, dot) : fileName;
    return stem
        .replaceAll(RegExp(r'[_\-]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  List<WasmPluginRecord> _dedupeByPluginId(List<WasmPluginRecord> records) {
    final kept = <WasmPluginRecord>[];
    final seenKeys = <String>{};
    for (final record in [
      ...records.where((record) => record.removalPending),
      ...records.where((record) => !record.removalPending),
    ]) {
      final key = _dedupeKey(record);
      if (key == null) {
        kept.add(record);
        continue;
      }
      if (seenKeys.contains(key)) {
        continue;
      }
      seenKeys.add(key);
      kept.add(record);
    }
    return kept;
  }

  String? _dedupeKey(WasmPluginRecord record) {
    final pluginId = canonicalPluginId(record.pluginId);
    if (pluginId == null) return null;
    return pluginId;
  }

  List<WasmPluginRecord> _recordsToReplace({
    required List<WasmPluginRecord> existing,
    required String? incomingPluginId,
  }) {
    final pluginId = canonicalPluginId(incomingPluginId);
    if (pluginId == null) {
      return const <WasmPluginRecord>[];
    }
    return existing.where((record) {
      final recordPluginId = canonicalPluginId(record.pluginId);
      return recordPluginId == pluginId;
    }).toList();
  }

  Future<void> _deleteStoredFilesForRecords(
    List<WasmPluginRecord> records,
  ) async {
    if (records.isEmpty) return;
    try {
      final dir = await pluginsDirectory();
      for (final record in records) {
        if (!_isSafeStoredFileName(record.storedFileName)) continue;
        final file = File('${dir.path}/${record.storedFileName}');
        await _deleteFileIfPresent(file);
      }
    } on FileSystemException {
      // Registry commit is authoritative; orphan cleanup retries on next load.
    }
  }

  Future<void> _cleanupUnreferencedFiles(List<WasmPluginRecord> records) async {
    try {
      final dir = await pluginsDirectory();
      if (!await dir.exists()) return;
      final referenced = records.map((record) => record.storedFileName).toSet();
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = _fileNameOnly(entity.path);
        if (name == _registryFileName || referenced.contains(name)) continue;
        final isPackage = name.endsWith('.wasm') || name.endsWith('.zip');
        final isAtomicTemp =
            name.startsWith('$_registryFileName.tmp.') ||
            name.contains('.wasm.tmp.') ||
            name.contains('.zip.tmp.');
        if (isPackage || isAtomicTemp) {
          await _deleteFileIfPresent(entity);
        }
      }
    } on FileSystemException {
      // Registry commit is authoritative; orphan cleanup retries on next load.
    }
  }

  Future<void> _deleteFileIfPresent(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } on FileSystemException {
      // Registry commit is authoritative; orphan cleanup retries on next load.
    }
  }

  Future<T> _serialized<T>(Future<T> Function() operation) {
    final previous = _mutationTail;
    final release = Completer<void>();
    _mutationTail = release.future;
    return (() async {
      try {
        await previous;
      } catch (_) {
        // A failed transaction must not poison the process-wide queue.
      }
      try {
        return await operation();
      } finally {
        release.complete();
      }
    })();
  }

  Future<List<WasmPluginRecord>> _filterRecordsWithStoredFile(
    List<WasmPluginRecord> records,
  ) async {
    if (records.isEmpty) {
      return const <WasmPluginRecord>[];
    }
    final dir = await pluginsDirectory();
    final kept = <WasmPluginRecord>[];
    for (final record in records) {
      // The cleanup obligation survives even if the package file was lost.
      if (record.removalPending) {
        kept.add(record);
        continue;
      }
      final file = _storedFile(dir, record);
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        continue;
      }
      if (type != FileSystemEntityType.file) {
        throw FormatException(
          'Plugin registry entry ${record.id} does not reference a regular package file',
        );
      }
      if (await _isRegularFile(file)) {
        kept.add(record);
      }
    }
    return kept;
  }

  File _storedFile(Directory directory, WasmPluginRecord record) {
    if (!_isSafeStoredFileName(record.storedFileName)) {
      throw FormatException(
        'Plugin registry entry ${record.id} has an unsafe stored file name',
      );
    }
    return File('${directory.path}/${record.storedFileName}');
  }

  bool _isSafeStoredFileName(String value) {
    return value.isNotEmpty &&
        value == value.trim() &&
        value != '.' &&
        value != '..' &&
        !value.contains('/') &&
        !value.contains('\\');
  }

  Future<bool> _isRegularFile(File file) async {
    return await FileSystemEntity.type(file.path, followLinks: false) ==
        FileSystemEntityType.file;
  }
}
