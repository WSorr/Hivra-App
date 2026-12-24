import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' hide ZLibDecoder;

import '../models/plugin_contract_ids.dart';
import 'wasm_plugin_capability_policy_service.dart';

class WasmPluginPackagePreflight {
  final String packageKind;
  final String? pluginId;
  final String? pluginVersion;
  final String? displayName;
  final String? contractKind;
  final String? runtimeAbi;
  final String? runtimeEntryExport;
  final String? runtimeModulePath;
  final Uint8List? iconPng;
  final List<String> capabilities;

  const WasmPluginPackagePreflight({
    required this.packageKind,
    this.pluginId,
    this.pluginVersion,
    this.displayName,
    this.contractKind,
    this.runtimeAbi,
    this.runtimeEntryExport,
    this.runtimeModulePath,
    this.iconPng,
    this.capabilities = const <String>[],
  });

  String? resolvedVersion(String sourceFileName) {
    final declared = pluginVersion?.trim() ?? '';
    if (declared.isNotEmpty) return declared;
    final match = RegExp(
      r'-([0-9]+(?:\.[0-9]+){1,3})\.',
    ).firstMatch(sourceFileName);
    return match?.group(1);
  }
}

class WasmPluginPackagePreflightService {
  static const String requiredRuntimeAbi = 'hivra_host_abi_v2';
  static const String requiredRuntimeEntryExport = 'hivra_evaluate_v1';
  static const int maxPackageBytes = 8 * 1024 * 1024;
  static const int _maxModuleBytes = 4 * 1024 * 1024;
  static const int _maxArchiveEntries = 128;
  static const int _maxExpandedArchiveBytes = 16 * 1024 * 1024;
  static const String _iconPath = 'plugin/icon.png';
  static const int _maxIconBytes = 512 * 1024;
  static const int _maxIconDimension = 512;

  final WasmPluginCapabilityPolicyService _capabilityPolicy;

  const WasmPluginPackagePreflightService({
    WasmPluginCapabilityPolicyService capabilityPolicy =
        const WasmPluginCapabilityPolicyService(),
  }) : _capabilityPolicy = capabilityPolicy;

  Future<WasmPluginPackagePreflight> inspect(File sourceFile) async {
    if (await sourceFile.length() > maxPackageBytes) {
      throw const FormatException('Plugin package exceeds the size limit');
    }
    final fileName = _fileNameOnly(sourceFile.path);
    final extension = _fileExtension(fileName).toLowerCase();
    if (extension == '.zip') {
      return inspectZipBytes(await sourceFile.readAsBytes());
    }
    throw const FormatException(
      'Install a .zip plugin package containing manifest.json and a WASM module',
    );
  }

  WasmPluginPackagePreflight inspectZipBytes(Uint8List bytes) {
    if (bytes.length > maxPackageBytes) {
      throw const FormatException('Plugin package exceeds the size limit');
    }
    // CRC verification in the ZIP library inflates entries. Check the
    // directory and bound the optional icon before admitting that read.
    final directory = ZipDirectory.read(InputStream(bytes));
    if (directory.fileHeaders.isEmpty) {
      throw const FormatException('Plugin package archive is empty');
    }
    if (directory.fileHeaders.length > _maxArchiveEntries) {
      throw const FormatException('Plugin package has too many entries');
    }
    final expandedBytes = directory.fileHeaders.fold<int>(
      0,
      (total, header) => total + (header.file!.uncompressedSize ?? 0),
    );
    if (expandedBytes > _maxExpandedArchiveBytes) {
      throw const FormatException('Expanded plugin package is too large');
    }
    final icon = _readIconEntry(directory);
    final archive = ZipDecoder().decodeBytes(bytes, verify: true);

    final manifestFile = archive.files.firstWhere(
      (file) => file.isFile && file.name.split('/').last == 'manifest.json',
      orElse:
          () =>
              throw const FormatException(
                'Zip plugin package must include manifest.json',
              ),
    );
    final manifestText = utf8.decode(_archiveFileBytes(manifestFile));
    final decoded = jsonDecode(manifestText);
    if (decoded is! Map) {
      throw const FormatException('Plugin manifest must be a JSON object');
    }
    final manifest = Map<String, dynamic>.from(decoded);

    if (manifest['schema'] != 'hivra.plugin.manifest') {
      throw const FormatException('Unsupported plugin manifest schema');
    }
    if (manifest['version'] != 1) {
      throw const FormatException('Unsupported plugin manifest version');
    }
    final declaresIcon = manifest.containsKey('icon_path');
    if (declaresIcon) {
      if (manifest['icon_path'] != _iconPath || icon == null) {
        throw const FormatException(
          'Plugin icon_path must point to plugin/icon.png in the package',
        );
      }
      _validatePng(icon);
    }

    final pluginId = canonicalPluginId(manifest['plugin_id']?.toString());
    if (pluginId == null || pluginId.isEmpty) {
      throw const FormatException('Plugin manifest is missing plugin_id');
    }
    final pluginVersion = _parsePluginVersion(manifest);
    final displayName = manifest['display_name'];
    if (displayName != null &&
        (displayName is! String ||
            displayName.trim().isEmpty ||
            displayName.length > 128)) {
      throw const FormatException(
        'Plugin display_name must be a non-empty name of at most 128 characters',
      );
    }

    final contract = manifest['contract'];
    if (contract is! Map) {
      throw const FormatException(
        'Plugin manifest is missing contract section',
      );
    }
    final contractKind = contract['kind']?.toString().trim() ?? '';
    if (contractKind.isEmpty) {
      throw const FormatException(
        'Plugin manifest contract.kind must be a non-empty string',
      );
    }
    final runtime = manifest['runtime'];
    if (runtime is! Map) {
      throw const FormatException('Plugin manifest is missing runtime section');
    }
    final runtimeMap = Map<String, dynamic>.from(runtime);
    final runtimeAbi = runtimeMap['abi']?.toString().trim() ?? '';
    final runtimeEntryExport =
        runtimeMap['entry_export']?.toString().trim() ?? '';
    final runtimeModulePath = _parseRuntimeModulePath(
      runtimeMap['module_path'],
    );
    if (runtimeAbi != requiredRuntimeAbi) {
      throw const FormatException('Unsupported plugin runtime ABI');
    }
    if (runtimeEntryExport != requiredRuntimeEntryExport) {
      throw const FormatException('Unsupported plugin runtime entry export');
    }
    final wasmModulePaths = <String>{};
    for (final file in archive.files) {
      if (!file.isFile) continue;
      final normalizedPath = _normalizeArchivePath(file.name);
      if (normalizedPath == null) continue;
      if (!normalizedPath.toLowerCase().endsWith('.wasm')) continue;
      if (_archiveFileBytes(file).length > _maxModuleBytes) {
        throw const FormatException('WASM module exceeds the size limit');
      }
      wasmModulePaths.add(normalizedPath);
    }
    if (wasmModulePaths.isEmpty) {
      throw const FormatException(
        'Zip plugin package must include at least one .wasm module',
      );
    }
    if (runtimeModulePath != null) {
      final normalizedRuntimeModulePath =
          _normalizeArchivePath(
            runtimeModulePath,
            rejectParentTraversal: true,
          )!;
      final hasDeclaredModule = wasmModulePaths.contains(
        normalizedRuntimeModulePath,
      );
      if (!hasDeclaredModule) {
        throw const FormatException(
          'Plugin runtime module_path not found in package',
        );
      }
    }
    final capabilities = _parseCapabilities(manifest['capabilities']);
    if (capabilities.isEmpty) {
      throw const FormatException(
        'Plugin manifest must declare at least one capability',
      );
    }

    return WasmPluginPackagePreflight(
      packageKind: 'zip',
      pluginId: pluginId,
      pluginVersion: pluginVersion,
      displayName: (displayName as String?)?.trim(),
      contractKind: contractKind,
      runtimeAbi: runtimeAbi,
      runtimeEntryExport: runtimeEntryExport,
      runtimeModulePath: runtimeModulePath,
      iconPng: declaresIcon ? icon!.asUnmodifiableView() : null,
      capabilities: capabilities,
    );
  }

  Uint8List? _readIconEntry(ZipDirectory directory) {
    final matches =
        directory.fileHeaders
            .where(
              (header) =>
                  header.filename == _iconPath ||
                  header.file?.filename == _iconPath,
            )
            .toList();
    if (matches.isEmpty) return null;
    if (matches.length != 1) {
      throw const FormatException('Plugin package contains duplicate icons');
    }
    final header = matches.single;
    final file = header.file!;
    final size = file.uncompressedSize!;
    final unixFileType = (header.externalFileAttributes! >> 16) & 0xF000;
    if (header.filename != _iconPath ||
        file.filename != _iconPath ||
        (header.versionMadeBy >> 8 == 3 &&
            unixFileType != 0 &&
            unixFileType != 0x8000) ||
        file.flags & 1 != 0) {
      throw const FormatException('Plugin icon must be a regular package file');
    }
    if (size <= 0 || size > _maxIconBytes) {
      throw const FormatException('Plugin icon exceeds the 512 KiB size limit');
    }
    final payload = file.rawContent!.toUint8List();
    final png = switch (file.compressionMethod) {
      ZipFile.zipCompressionStore => payload,
      ZipFile.zipCompressionDeflate => _inflateIcon(payload, size, raw: true),
      _ => throw const FormatException('Unsupported plugin icon compression'),
    };
    if (png.length != size) {
      throw const FormatException('Plugin icon has an invalid ZIP size');
    }
    return png;
  }

  void _validatePng(Uint8List png) {
    const invalid = FormatException('Plugin icon must be a valid static PNG');
    final data = ByteData.sublistView(png);
    if (data.lengthInBytes < 33 ||
        data.getUint32(0) != 0x89504E47 ||
        data.getUint32(4) != 0x0D0A1A0A ||
        data.getUint32(8) != 13 ||
        data.getUint32(12) != 0x49484452) {
      throw invalid;
    }
    final width = data.getUint32(16);
    final height = data.getUint32(20);
    if (width == 0 ||
        width > _maxIconDimension ||
        height == 0 ||
        height > _maxIconDimension) {
      throw const FormatException(
        'Plugin icon dimensions must be at most 512 × 512',
      );
    }
    final depth = data.getUint8(24);
    final colorType = data.getUint8(25);
    const depths = {
      0: [1, 2, 4, 8, 16],
      2: [8, 16],
      3: [1, 2, 4, 8],
      4: [8, 16],
      6: [8, 16],
    };
    final interlaced = data.getUint8(28);
    if (depths[colorType]?.contains(depth) != true ||
        data.getUint8(26) != 0 ||
        data.getUint8(27) != 0 ||
        interlaced > 1) {
      throw invalid;
    }

    final imageData = BytesBuilder(copy: false);
    var offset = 8;
    var imageDataEnded = false;
    var ended = false;
    while (offset + 12 <= png.length) {
      final length = data.getUint32(offset);
      final end = offset + 8 + length;
      if (end + 4 > png.length ||
          getCrc32(Uint8List.sublistView(png, offset + 4, end)) !=
              data.getUint32(end)) {
        throw invalid;
      }
      final type = String.fromCharCodes(png, offset + 4, offset + 8);
      if (type == 'acTL' ||
          type == 'fcTL' ||
          type == 'fdAT' ||
          (type == 'IHDR' && offset != 8)) {
        throw invalid;
      }
      if (type == 'IDAT') {
        if (imageDataEnded) throw invalid;
        imageData.add(Uint8List.sublistView(png, offset + 8, end));
      } else if (imageData.isNotEmpty) {
        imageDataEnded = true;
      }
      offset = end + 4;
      if (type == 'IEND') {
        ended = length == 0 && offset == png.length;
        break;
      }
    }
    if (!ended || imageData.isEmpty) throw invalid;

    final channels = const {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}[colorType]!;
    final passes =
        interlaced == 0
            ? const [(0, 0, 1, 1)]
            : const [
              (0, 0, 8, 8),
              (4, 0, 8, 8),
              (0, 4, 4, 8),
              (2, 0, 4, 4),
              (0, 2, 2, 4),
              (1, 0, 2, 2),
              (0, 1, 1, 2),
            ];
    var imageSize = 0;
    for (final (x, y, dx, dy) in passes) {
      if (x >= width || y >= height) continue;
      final columns = (width - x + dx - 1) ~/ dx;
      final rows = (height - y + dy - 1) ~/ dy;
      imageSize += rows * (1 + (columns * depth * channels + 7) ~/ 8);
    }
    final decoded = _inflateIcon(imageData.takeBytes(), imageSize);
    if (decoded.length != imageSize) throw invalid;
  }

  Uint8List _inflateIcon(Uint8List bytes, int limit, {bool raw = false}) {
    final sink = _BoundedIconOutput(limit);
    final decoder = ZLibDecoder(raw: raw).startChunkedConversion(sink);
    try {
      decoder.add(bytes);
      decoder.close();
    } on FormatException {
      throw const FormatException(
        'Plugin icon contains invalid compressed data',
      );
    }
    return sink.bytes.takeBytes();
  }

  String? _parseRuntimeModulePath(Object? raw) {
    if (raw == null) return null;
    final value = raw.toString().trim();
    if (value.isEmpty) {
      throw const FormatException(
        'Plugin runtime module_path must be a non-empty string',
      );
    }
    final normalized =
        _normalizeArchivePath(value, rejectParentTraversal: true)!;
    if (!normalized.toLowerCase().endsWith('.wasm')) {
      throw const FormatException(
        'Plugin runtime module_path must point to a .wasm file',
      );
    }
    return normalized;
  }

  String? _normalizeArchivePath(
    String path, {
    bool rejectParentTraversal = false,
  }) {
    var normalized = path.replaceAll('\\', '/').trim();
    if (normalized.isEmpty) {
      return null;
    }
    while (normalized.startsWith('./')) {
      normalized = normalized.substring(2);
    }
    while (normalized.startsWith('/')) {
      normalized = normalized.substring(1);
    }
    final segments = normalized.split('/');
    final hasParentTraversal = segments.any(
      (segment) => segment.trim() == '..',
    );
    if (hasParentTraversal) {
      if (rejectParentTraversal) {
        throw const FormatException(
          'Plugin runtime module_path must not include parent traversal',
        );
      }
      return null;
    }
    return normalized;
  }

  String? _parsePluginVersion(Map<String, dynamic> manifest) {
    final raw = manifest['release_version'] ?? manifest['plugin_version'];
    final value = raw?.toString().trim() ?? '';
    return value.isEmpty ? null : value;
  }

  List<String> _parseCapabilities(Object? raw) {
    if (raw == null) return const <String>[];
    if (raw is! List) {
      throw const FormatException(
        'Plugin manifest capabilities must be a list',
      );
    }
    final unique = <String>{};
    for (final entry in raw) {
      final value = entry?.toString().trim() ?? '';
      if (value.isEmpty) {
        throw const FormatException(
          'Plugin manifest capabilities entries must be non-empty strings',
        );
      }
      unique.add(value);
    }
    final normalized = unique.toList()..sort();
    return _capabilityPolicy.normalizeAndValidate(normalized);
  }

  List<int> _archiveFileBytes(ArchiveFile file) {
    final content = file.content;
    if (content is Uint8List) return content;
    if (content is List<int>) return content;
    if (content is String) return utf8.encode(content);
    throw const FormatException(
      'Unable to read file content from plugin archive',
    );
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
}

class _BoundedIconOutput implements Sink<List<int>> {
  final int limit;
  final bytes = BytesBuilder();

  _BoundedIconOutput(this.limit);

  @override
  void add(List<int> data) {
    if (bytes.length + data.length > limit) {
      throw const FormatException(
        'Expanded plugin icon exceeds its size limit',
      );
    }
    bytes.add(data);
  }

  @override
  void close() {}
}
