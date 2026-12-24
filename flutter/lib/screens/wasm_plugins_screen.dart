import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../models/plugin_contract_ids.dart';
import '../models/wasm_plugin_models.dart';
import '../services/hivra_file_picker_service.dart';
import '../services/plugin_runtime_module_service.dart';
import '../services/wasm_plugin_runtime_service.dart';

class WasmPluginsScreen extends StatefulWidget {
  final bool embedded;
  final PluginRuntimeModule module;
  final VoidCallback? Function(WasmPluginRecord record) onOpenWorkspacePressed;

  const WasmPluginsScreen({
    super.key,
    this.embedded = false,
    required this.module,
    required this.onOpenWorkspacePressed,
  });

  @override
  State<WasmPluginsScreen> createState() => _WasmPluginsScreenState();
}

class _WasmPluginsScreenState extends State<WasmPluginsScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  late final PluginRuntimeModule _module;
  List<WasmPluginRecord>? _installed;
  WasmPluginSourceCatalog? _sourceCatalogSnapshot;
  String? _sourceCatalogError;
  bool _loading = true;
  bool _loadingSourceCatalog = true;
  bool _installing = false;
  Set<String> _installingSourceEntryIds = <String>{};
  WasmPluginRecord? _removingPlugin;
  String? _removalError;
  bool get _registryUnavailable => _installed == null;
  bool get _packageBusy =>
      _loading ||
      _registryUnavailable ||
      _installing ||
      _installingSourceEntryIds.isNotEmpty ||
      _removingPlugin != null;

  static const List<_BoundaryRule> _boundaryRules = <_BoundaryRule>[
    _BoundaryRule(
      title: 'Bytes Only',
      description:
          'Plugins move bytes. They do not invent ledger meaning or bypass domain rules.',
      icon: Icons.data_object_rounded,
      accent: Color(0xFF6AD0FF),
    ),
    _BoundaryRule(
      title: 'Downward Only',
      description:
          'Core never depends on a plugin. Plugins hang from stable contracts below the app.',
      icon: Icons.south_rounded,
      accent: Color(0xFFFFC76A),
    ),
    _BoundaryRule(
      title: 'Determinism First',
      description:
          'Ledger and runtime stay authoritative. Replay and delivery must not rewrite local truth.',
      icon: Icons.gavel_rounded,
      accent: Color(0xFF82E39D),
    ),
  ];

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 2, vsync: this);
    _module = widget.module;
    _reload();
    _reloadSourceCatalog();
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  Future<void> _reload() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
    });
    try {
      final installed = await _module.registry.loadPlugins();
      if (!mounted) return;
      setState(() {
        _installed = installed;
        _loading = false;
      });
    } catch (_) {
      // An unavailable inventory is neither empty nor permission to repair it
      // in the screen. Registry loading owns reconciliation and preservation.
      if (!mounted) return;
      setState(() {
        _installed = null;
        _loading = false;
      });
    }
  }

  Future<void> _reloadSourceCatalog() async {
    setState(() {
      _loadingSourceCatalog = true;
      _sourceCatalogError = null;
    });
    await _module.uiLog.log('plugin.source.catalog.refresh', 'start');
    try {
      final catalog = await _module.sourceCatalog.fetchCatalogWithFallback();
      await _module.uiLog.log(
        'plugin.source.catalog.refresh',
        'success source=${catalog.sourceId} count=${catalog.entries.length}',
      );
      if (!mounted) return;
      setState(() {
        _sourceCatalogSnapshot = WasmPluginSourceCatalog(
          sourceId: catalog.sourceId,
          sourceName: catalog.sourceName,
          fetchedAtIso: catalog.fetchedAtIso,
          entries:
              catalog.entries
                  .where(
                    (entry) =>
                        canonicalPluginId(entry.pluginId) !=
                        capsuleChatPluginId,
                  )
                  .toList(),
        );
      });
    } catch (error) {
      await _module.uiLog.log('plugin.source.catalog.refresh', 'error=$error');
      if (!mounted) return;
      setState(() {
        _sourceCatalogError = error.toString();
      });
    } finally {
      if (mounted) {
        setState(() {
          _loadingSourceCatalog = false;
        });
      }
    }
  }

  Future<void> _installPlugin() async {
    if (_packageBusy) return;
    final file = await HivraFilePickerService.openPluginPackage();
    if (file == null) return;
    await _module.uiLog.log(
      'plugin.install.pick',
      'path=${file.path} name=${file.name} mime=${file.mimeType ?? "-"}',
    );

    setState(() {
      _installing = true;
    });

    Directory? tempDir;
    try {
      tempDir = await Directory.systemTemp.createTemp('hivra_plugin_import_');
      final safeName = _safePluginImportFileName(file.name, file.path);
      final source = File('${tempDir.path}/$safeName');
      await file.saveTo(source.path);
      final record = await _module.installPluginFromFile(source);
      await _module.uiLog.log(
        'plugin.install.success',
        'id=${record.id} plugin=${record.pluginId ?? "-"} '
            'version=${record.pluginVersion ?? "-"} kind=${record.packageKind} '
            'file=${record.originalFileName}',
      );
      await _reload();
      if (!mounted) return;
      _tabs.animateTo(0);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Installed ${record.displayName}')),
      );
    } on FormatException catch (error) {
      await _module.uiLog.log(
        'plugin.install.error',
        'format=${error.message}',
      );
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(error.message)));
    } catch (error) {
      await _module.uiLog.log('plugin.install.error', 'exception=$error');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to install plugin package: $error')),
      );
    } finally {
      if (tempDir != null && await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
      if (mounted) {
        setState(() {
          _installing = false;
        });
      }
    }
  }

  String _safePluginImportFileName(String name, String fallbackPath) {
    final rawName = name.trim().isNotEmpty ? name.trim() : fallbackPath.trim();
    final normalized = rawName.replaceAll('\\', '/');
    final slash = normalized.lastIndexOf('/');
    final fileName = slash >= 0 ? normalized.substring(slash + 1) : normalized;
    final safe = fileName.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    return safe.endsWith('.zip') || safe.endsWith('.wasm')
        ? safe
        : 'plugin.zip';
  }

  Future<void> _removePlugin(WasmPluginRecord record) async {
    if (_packageBusy) return;
    final workspace = record.contractKind == pluginWorkspaceContractKind;
    var deleteSavedData = false;
    final confirmed =
        await showDialog<bool>(
          context: context,
          builder:
              (context) => StatefulBuilder(
                builder:
                    (context, update) => AlertDialog(
                      title: const Text('Remove plugin'),
                      content: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              workspace
                                  ? 'Remove ${record.displayName} and its secrets from all Capsules on this device? Saved app data is retained for recovery. Reinstalling requires fresh access. Existing external operations are not undone.'
                                  : 'Remove ${record.displayName}, its local settings and secrets from all Capsules on this device?',
                            ),
                            if (workspace)
                              CheckboxListTile(
                                value: deleteSavedData,
                                onChanged:
                                    (value) => update(
                                      () => deleteSavedData = value ?? false,
                                    ),
                                title: const Text('Delete saved app data'),
                                subtitle: const Text(
                                  'Also erase pending operation identities. External operations may still exist; their recovery data will be lost.',
                                ),
                              ),
                            const Text(
                              'Any assigned VPS must return authority before its runner is removed.',
                            ),
                          ],
                        ),
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(context, false),
                          child: const Text('Cancel'),
                        ),
                        TextButton(
                          onPressed: () => Navigator.pop(context, true),
                          child: const Text('Remove'),
                        ),
                      ],
                    ),
              ),
        ) ??
        false;
    if (!confirmed || !mounted || _packageBusy) return;
    setState(() {
      _removingPlugin = record;
      _removalError = null;
    });
    try {
      await _module.removePlugin(record, deleteSavedData: deleteSavedData);
      await _reload();
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Removed ${record.displayName}')));
    } catch (_) {
      // Provider/Keychain exceptions can contain credentials. Keep the failure
      // visible without rendering or logging their raw payload.
      if (!mounted) return;
      setState(() {
        _removalError =
            'Removal did not complete. Check Keychain access and '
            'the assigned VPS, then retry.';
      });
      await _reload();
    } finally {
      if (mounted) setState(() => _removingPlugin = null);
    }
  }

  Future<void> _installFromSource(WasmPluginSourceCatalogEntry entry) async {
    if (_packageBusy) return;
    await _module.uiLog.log(
      'plugin.source.install.start',
      'id=${entry.id} plugin=${entry.pluginId} version=${entry.version}',
    );
    setState(() {
      _installingSourceEntryIds = <String>{
        ..._installingSourceEntryIds,
        entry.id,
      };
    });

    try {
      final record = await _module.installPluginFromSource(entry);
      await _module.uiLog.log(
        'plugin.source.install.success',
        'id=${entry.id} plugin=${record.pluginId ?? "-"} '
            'version=${record.pluginVersion ?? "-"} kind=${record.packageKind}',
      );
      await _reload();
      if (!mounted) return;
      _tabs.animateTo(0);
      final messenger = ScaffoldMessenger.of(context);
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          content: Text('Installed ${record.displayName} from source'),
          duration: const Duration(seconds: 2),
        ),
      );
    } on FormatException catch (error) {
      await _module.uiLog.log(
        'plugin.source.install.error',
        'id=${entry.id} format=${error.message}',
      );
      if (!mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          content: Text(error.message),
          duration: const Duration(seconds: 2),
        ),
      );
    } catch (error) {
      await _module.uiLog.log(
        'plugin.source.install.error',
        'id=${entry.id} exception=$error',
      );
      if (!mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          content: Text('Failed to install ${entry.displayName}: $error'),
          duration: const Duration(seconds: 2),
        ),
      );
    } finally {
      if (mounted) {
        setState(() {
          _installingSourceEntryIds =
              _installingSourceEntryIds
                  .where((value) => value != entry.id)
                  .toSet();
        });
      }
    }
  }

  void _showAdvancedTools() {
    showDialog<void>(
      context: context,
      builder:
          (context) => AlertDialog(
            title: const Text('Advanced tools'),
            scrollable: true,
            content: SizedBox(
              width: 480,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 12,
                children: [
                  const _SectionTitle(
                    title: 'Boundary Rules',
                    subtitle: 'The safety constraints applied to every plugin.',
                  ),
                  for (final rule in _boundaryRules) _RuleTile(rule: rule),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Close'),
              ),
            ],
          ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final compact =
        MediaQuery.sizeOf(context).width < 340 ||
        MediaQuery.textScalerOf(context).scale(14) > 18;
    final add = _installing ? 'Installing' : 'Add package';
    final addIcon =
        _installing
            ? const SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
            : const Icon(Icons.add_rounded);
    final install = _packageBusy ? null : _installPlugin;
    final count = _installed?.length;
    final header = AppBar(
      automaticallyImplyLeading: !widget.embedded,
      backgroundColor: Colors.transparent,
      title: const Text(
        'Plugins',
        style: TextStyle(fontWeight: FontWeight.w700),
      ),
      actions: [
        if (compact)
          IconButton(tooltip: add, onPressed: install, icon: addIcon)
        else
          FilledButton.tonalIcon(
            onPressed: install,
            icon: addIcon,
            label: Text(add),
          ),
        IconButton(
          tooltip: 'Advanced tools',
          onPressed: _showAdvancedTools,
          icon: const Icon(Icons.tune_rounded),
        ),
        const SizedBox(width: 4),
      ],
    );
    final tabs = TabBar(
      controller: _tabs,
      isScrollable: true,
      tabAlignment: TabAlignment.start,
      indicatorSize: TabBarIndicatorSize.label,
      labelStyle: theme.textTheme.titleSmall?.copyWith(
        fontWeight: FontWeight.w600,
      ),
      tabs: [
        Tab(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('Installed'),
              if (count != null) ...[
                const SizedBox(width: 8),
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: theme.colorScheme.primary.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(7),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 1,
                    ),
                    child: Text(
                      '$count',
                      semanticsLabel: '$count installed',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: theme.colorScheme.primary,
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        const Tab(text: 'Discover'),
      ],
    );
    Widget page(Widget child) => ListView(
      padding: EdgeInsets.symmetric(
        horizontal: MediaQuery.sizeOf(context).width < 600 ? 12 : 24,
        vertical: 16,
      ),
      children: [
        Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1360),
            child: child,
          ),
        ),
      ],
    );
    return Scaffold(
      backgroundColor: const Color(0xFF101218),
      appBar: header,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          tabs,
          Expanded(
            child: TabBarView(
              controller: _tabs,
              children: [
                page(
                  _InstalledSection(
                    loading: _loading,
                    loadFailed: _registryUnavailable,
                    onRetryLoad: _reload,
                    busy: _packageBusy,
                    removingName: _removingPlugin?.displayName,
                    removalError: _removalError,
                    installed: _installed ?? const [],
                    loadIcon: _module.registry.loadInstalledIcon,
                    onRemovePressed: _removePlugin,
                    onOpenWorkspacePressed:
                        (record) =>
                            _packageBusy
                                ? null
                                : widget.onOpenWorkspacePressed(record),
                  ),
                ),
                page(
                  _SourceCatalogSection(
                    loading: _loadingSourceCatalog,
                    sourceName: _sourceCatalogSnapshot?.sourceName,
                    sourceId: _sourceCatalogSnapshot?.sourceId,
                    sourceError: _sourceCatalogError,
                    entries:
                        _sourceCatalogSnapshot?.entries ??
                        const <WasmPluginSourceCatalogEntry>[],
                    installed: _installed ?? const [],
                    installingEntryIds: _installingSourceEntryIds,
                    packageBusy: _packageBusy,
                    onRefreshPressed: _reloadSourceCatalog,
                    onInstallPressed: _installFromSource,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _InstalledSection extends StatelessWidget {
  final bool loading;
  final bool loadFailed;
  final Future<void> Function() onRetryLoad;
  final bool busy;
  final String? removingName;
  final String? removalError;
  final List<WasmPluginRecord> installed;
  final Future<Uint8List?> Function(WasmPluginRecord) loadIcon;
  final Future<void> Function(WasmPluginRecord record) onRemovePressed;
  final VoidCallback? Function(WasmPluginRecord record) onOpenWorkspacePressed;

  const _InstalledSection({
    required this.loading,
    required this.loadFailed,
    required this.onRetryLoad,
    required this.busy,
    required this.removingName,
    required this.removalError,
    required this.installed,
    required this.loadIcon,
    required this.onRemovePressed,
    required this.onOpenWorkspacePressed,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (removingName != null) ...[
          const LinearProgressIndicator(),
          Text('Removing $removingName. Waiting for secure cleanup…'),
          const SizedBox(height: 12),
        ],
        if (removalError != null) ...[
          Text(removalError!, style: const TextStyle(color: Color(0xFFFFA4A4))),
          const SizedBox(height: 12),
        ],
        if (loading)
          const Center(child: CircularProgressIndicator())
        else if (loadFailed) ...[
          const Text(
            'Installed plugins could not be read. Retry loading the list.',
            style: TextStyle(color: Color(0xFFFFA4A4)),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: onRetryLoad,
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('Retry loading plugins'),
          ),
        ] else if (installed.isEmpty)
          const _EmptyInstalledState()
        else
          _PluginGrid(
            minTileWidth: math.max(
              MediaQuery.sizeOf(context).width < 600 ? 104.0 : 140.0,
              7.4 * MediaQuery.textScalerOf(context).scale(14),
            ),
            children:
                installed
                    .map(
                      (record) => _InstalledPluginTile(
                        key: ValueKey(record.id),
                        record: record,
                        loadIcon: loadIcon,
                        onRemovePressed:
                            busy ? null : () => onRemovePressed(record),
                        onOpenWorkspacePressed: onOpenWorkspacePressed(record),
                      ),
                    )
                    .toList(),
          ),
      ],
    );
  }
}

class _SourceCatalogSection extends StatelessWidget {
  final bool loading;
  final String? sourceName;
  final String? sourceId;
  final String? sourceError;
  final List<WasmPluginSourceCatalogEntry> entries;
  final List<WasmPluginRecord> installed;
  final Set<String> installingEntryIds;
  final bool packageBusy;
  final Future<void> Function() onRefreshPressed;
  final Future<void> Function(WasmPluginSourceCatalogEntry entry)
  onInstallPressed;

  const _SourceCatalogSection({
    required this.loading,
    required this.sourceName,
    required this.sourceId,
    required this.sourceError,
    required this.entries,
    required this.installed,
    required this.installingEntryIds,
    required this.packageBusy,
    required this.onRefreshPressed,
    required this.onInstallPressed,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: const Color(0xFF12161D),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: const Color(0xFF292F38)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              final title = Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Discover plugins',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    sourceName == null
                        ? 'Packages published by the configured source.'
                        : sourceName!,
                    style: const TextStyle(
                      color: Color(0xFF9CA7B5),
                      height: 1.35,
                    ),
                  ),
                ],
              );
              final action = IconButton(
                onPressed: loading ? null : onRefreshPressed,
                tooltip: 'Refresh catalog',
                icon:
                    loading
                        ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            semanticsLabel: 'Refreshing plugin catalog',
                          ),
                        )
                        : const Icon(
                          Icons.refresh_rounded,
                          semanticLabel: 'Refresh plugin catalog',
                        ),
              );

              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: title),
                  const SizedBox(width: 8),
                  action,
                ],
              );
            },
          ),
          const SizedBox(height: 12),
          if (sourceError != null)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFF2A1D1F),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFF6B3A3F)),
              ),
              child: Text(
                sourceError!,
                style: const TextStyle(color: Color(0xFFFFA4A4), height: 1.35),
              ),
            )
          else if (loading)
            const Center(child: CircularProgressIndicator())
          else if (entries.isEmpty)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: const Color(0xFF11161D),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFF262F3B)),
              ),
              child: const Text(
                'Source catalog is empty.',
                style: TextStyle(color: Color(0xFF93A0B1)),
              ),
            )
          else
            _PluginGrid(
              maxColumns: 3,
              children:
                  entries.map((entry) {
                    final busy = installingEntryIds.contains(entry.id);
                    final installedAlready = _isEntryInstalled(entry);
                    return _CatalogEntryTile(
                      entry: entry,
                      busy: busy,
                      installed: installedAlready,
                      onInstallPressed:
                          packageBusy ? null : () => onInstallPressed(entry),
                    );
                  }).toList(),
            ),
        ],
      ),
    );
  }

  bool _isEntryInstalled(WasmPluginSourceCatalogEntry entry) {
    final pluginId = entry.pluginId.trim().toLowerCase();
    final version = entry.version.trim().toLowerCase();
    final packageKind = entry.packageKind.trim().toLowerCase();
    return installed.any((record) {
      final recordPluginId = (record.pluginId ?? '').trim().toLowerCase();
      final recordVersion = (record.pluginVersion ?? '').trim().toLowerCase();
      final recordPackageKind = record.packageKind.trim().toLowerCase();
      return recordPluginId == pluginId &&
          recordVersion == version &&
          recordPackageKind == packageKind;
    });
  }
}

class _EmptyInstalledState extends StatelessWidget {
  const _EmptyInstalledState();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: const Color(0xFF11161D),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0xFF262F3B)),
      ),
      child: const Column(
        children: [
          Icon(Icons.extension_off_rounded, color: Color(0xFF728196), size: 26),
          SizedBox(height: 10),
          Text(
            'No plugin packages installed yet.',
            style: TextStyle(fontWeight: FontWeight.w700),
          ),
          SizedBox(height: 6),
          Text(
            'Install a .zip package containing manifest.json and a WASM module.',
            textAlign: TextAlign.center,
            style: TextStyle(color: Color(0xFF93A0B1), height: 1.35),
          ),
        ],
      ),
    );
  }
}

class _CatalogEntryTile extends StatelessWidget {
  final WasmPluginSourceCatalogEntry entry;
  final bool busy;
  final bool installed;
  final VoidCallback? onInstallPressed;

  const _CatalogEntryTile({
    required this.entry,
    required this.busy,
    required this.installed,
    required this.onInstallPressed,
  });

  @override
  Widget build(BuildContext context) {
    final accent = _InstalledPluginTile._accentForName(entry.displayName);
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFF171B23),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFF2B323D)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _PluginIconPlate(
                icon: Icons.extension_rounded,
                accent: accent,
                glow: accent.withAlpha(25),
                size: 36,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      entry.displayName,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 15,
                        height: 1.2,
                      ),
                    ),
                    const SizedBox(height: 5),
                    Text(
                      entry.pluginId,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Color(0xFF8E98A7),
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            spacing: 12,
            runSpacing: 8,
            children: [
              _InfoChip(icon: Icons.sell_outlined, label: 'v${entry.version}'),
              FilledButton.tonalIcon(
                onPressed: busy || installed ? null : onInstallPressed,
                icon:
                    installed
                        ? const Icon(Icons.check_circle_rounded, size: 18)
                        : busy
                        ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                        : const Icon(Icons.download_rounded, size: 18),
                label: Text(
                  installed
                      ? 'Installed'
                      : busy
                      ? 'Installing'
                      : 'Install',
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

enum _PluginManagementAction { technicalDetails, remove }

class _InstalledPluginTile extends StatelessWidget {
  final WasmPluginRecord record;
  final Future<Uint8List?> Function(WasmPluginRecord) loadIcon;
  final Future<void> Function()? onRemovePressed;
  final VoidCallback? onOpenWorkspacePressed;

  const _InstalledPluginTile({
    super.key,
    required this.record,
    required this.loadIcon,
    required this.onRemovePressed,
    required this.onOpenWorkspacePressed,
  });

  String get _displayName =>
      record.displayName.isEmpty ? record.originalFileName : record.displayName;

  bool get _isZip => record.packageKind.trim().toLowerCase() == 'zip';
  String get _abi => record.runtimeAbi?.trim() ?? '';
  String get _entryExport => record.runtimeEntryExport?.trim() ?? '';
  bool get _abiMatches => _abi == WasmPluginRuntimeService.requiredRuntimeAbi;
  bool get _entryMatches =>
      _entryExport == WasmPluginRuntimeService.requiredEntryExport;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final capabilitiesMatch = pluginCapabilitiesSatisfyContract(
      pluginId: record.pluginId,
      contractKind: record.contractKind,
      capabilities: record.capabilities,
    );
    final builtInChat =
        canonicalPluginId(record.pluginId) == capsuleChatPluginId;
    final attention = switch (record) {
      _ when record.removalPending => 'Removal pending',
      _ when builtInChat => 'Chat is built in',
      _ when _isZip && !capabilitiesMatch =>
        'Update plugin. Saved data is retained.',
      _ when _isZip && (!_abiMatches || !_entryMatches) => 'Needs attention',
      _ => null,
    };
    final open = attention == null ? onOpenWorkspacePressed : null;
    final fallback = Icon(
      _iconForFileName(record.originalFileName),
      size: 50,
      color: _accentForName(_displayName),
    );

    return Column(
      children: [
        Stack(
          children: [
            SizedBox(
              width: double.infinity,
              child: Tooltip(
                message: open == null ? _displayName : 'Open $_displayName',
                child: Material(
                  color: Colors.transparent,
                  child: InkWell(
                    onTap: open,
                    borderRadius: BorderRadius.circular(14),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(2, 36, 2, 8),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _InstalledPluginIcon(
                            record: record,
                            loadIcon: loadIcon,
                            fallback: fallback,
                          ),
                          const SizedBox(height: 8),
                          Text(
                            _displayName,
                            textAlign: TextAlign.center,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelLarge,
                          ),
                          if (record.pluginVersion
                                  ?.split('+')
                                  .first
                                  .contains('-') ==
                              true)
                            const Text(
                              'Test',
                              style: TextStyle(
                                color: Color(0xFFF3BB71),
                                fontSize: 12,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              top: 0,
              right: 0,
              child: PopupMenuButton<_PluginManagementAction>(
                icon: const Icon(Icons.more_horiz),
                tooltip: 'Manage $_displayName',
                onSelected: (action) {
                  switch (action) {
                    case _PluginManagementAction.technicalDetails:
                      _showTechnicalDetails(context);
                    case _PluginManagementAction.remove:
                      onRemovePressed?.call();
                  }
                },
                itemBuilder:
                    (context) => [
                      PopupMenuItem(
                        enabled: false,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              _displayName,
                              style: theme.textTheme.titleSmall,
                            ),
                            if (record.pluginVersion?.trim().isNotEmpty == true)
                              Text(
                                record.pluginVersion!,
                                style: theme.textTheme.bodySmall,
                              ),
                          ],
                        ),
                      ),
                      const PopupMenuDivider(),
                      const PopupMenuItem(
                        value: _PluginManagementAction.technicalDetails,
                        child: Text('Technical details'),
                      ),
                      PopupMenuItem(
                        value: _PluginManagementAction.remove,
                        enabled: onRemovePressed != null,
                        child: Text(
                          record.removalPending
                              ? 'Retry removal'
                              : 'Remove plugin',
                        ),
                      ),
                    ],
              ),
            ),
          ],
        ),
        if (attention != null)
          Text(
            attention,
            textAlign: TextAlign.center,
            style: const TextStyle(color: Color(0xFFFFA06B)),
          ),
        if (record.removalPending)
          TextButton(
            onPressed: onRemovePressed,
            child: const Text('Retry removal'),
          ),
      ],
    );
  }

  Future<void> _showTechnicalDetails(BuildContext context) {
    return showDialog<void>(
      context: context,
      builder:
          (context) => AlertDialog(
            title: const Text('Technical details'),
            scrollable: true,
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _displayName,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 4),
                if (record.pluginVersion?.trim().isNotEmpty == true)
                  Text('v${record.pluginVersion}'),
                SelectableText(record.pluginId ?? record.originalFileName),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    _InfoChip(
                      icon: Icons.inventory_2_outlined,
                      label:
                          '${record.packageKind.toUpperCase()} · ${_formatBytes(record.sizeBytes)}',
                    ),
                    _InfoChip(
                      icon: Icons.schedule_rounded,
                      label: _formatInstalledAt(record.installedAtIso),
                    ),
                    if (record.contractKind?.trim().isNotEmpty == true)
                      _InfoChip(
                        icon: Icons.gavel_outlined,
                        label: record.contractKind!,
                      ),
                    if (_isZip)
                      _InfoChip(
                        icon:
                            _abiMatches
                                ? Icons.check_circle_outline_rounded
                                : Icons.error_outline_rounded,
                        label: _abi.isEmpty ? 'ABI missing' : _abi,
                        accent:
                            _abiMatches
                                ? const Color(0xFF75D98A)
                                : const Color(0xFFFF8A7A),
                      ),
                    if (_isZip)
                      _InfoChip(
                        icon:
                            _entryMatches
                                ? Icons.check_circle_outline_rounded
                                : Icons.error_outline_rounded,
                        label:
                            _entryExport.isEmpty
                                ? 'Entry missing'
                                : _entryExport,
                        accent:
                            _entryMatches
                                ? const Color(0xFF75D98A)
                                : const Color(0xFFFF8A7A),
                      ),
                    if (record.capabilities.isNotEmpty)
                      _InfoChip(
                        icon: Icons.verified_user_outlined,
                        label: '${record.capabilities.length} capabilities',
                      ),
                  ],
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Close'),
              ),
            ],
          ),
    );
  }

  static String _formatBytes(int sizeBytes) {
    if (sizeBytes < 1024) return '$sizeBytes B';
    final kb = sizeBytes / 1024;
    if (kb < 1024) return '${kb.toStringAsFixed(1)} KB';
    final mb = kb / 1024;
    return '${mb.toStringAsFixed(1)} MB';
  }

  static String _formatInstalledAt(String iso) {
    if (iso.isEmpty) return 'Unknown install time';
    final parsed = DateTime.tryParse(iso)?.toLocal();
    if (parsed == null) return iso;
    final month = _monthName(parsed.month);
    final minute = parsed.minute.toString().padLeft(2, '0');
    return '$month ${parsed.day}, ${parsed.hour}:$minute';
  }

  static String _monthName(int month) {
    const months = <String>[
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    return months[month - 1];
  }

  static Color _accentForName(String name) {
    final lower = name.toLowerCase();
    if (lower.contains('chat')) return const Color(0xFFC5A8FF);
    if (lower.contains('matrix')) return const Color(0xFFFFB347);
    if (lower.contains('bluetooth') || lower.contains('ble')) {
      return const Color(0xFF69C7FF);
    }
    if (lower.contains('local') || lower.contains('mesh')) {
      return const Color(0xFF82E39D);
    }
    if (lower.contains('nostr')) return const Color(0xFF67DA75);
    return const Color(0xFF7E9CFF);
  }

  static IconData _iconForFileName(String fileName) {
    final lower = fileName.toLowerCase();
    if (lower.contains('chat')) return Icons.forum_outlined;
    if (lower.contains('matrix')) return Icons.grid_view_rounded;
    if (lower.contains('bluetooth') || lower.contains('ble')) {
      return Icons.bluetooth_rounded;
    }
    if (lower.contains('local') || lower.contains('lan')) {
      return Icons.router_rounded;
    }
    if (lower.contains('nostr')) return Icons.hub_rounded;
    if (lower.endsWith('.zip')) return Icons.archive_rounded;
    return Icons.extension_rounded;
  }
}

class _InstalledPluginIcon extends StatefulWidget {
  final WasmPluginRecord record;
  final Future<Uint8List?> Function(WasmPluginRecord) loadIcon;
  final Widget fallback;

  const _InstalledPluginIcon({
    required this.record,
    required this.loadIcon,
    required this.fallback,
  });

  @override
  State<_InstalledPluginIcon> createState() => _InstalledPluginIconState();
}

class _InstalledPluginIconState extends State<_InstalledPluginIcon> {
  late final Future<Uint8List?> _icon = widget.loadIcon(widget.record);

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: 80,
      child: FutureBuilder<Uint8List?>(
        future: _icon,
        builder: (context, snapshot) {
          final bytes = snapshot.data;
          if (bytes == null) return Center(child: widget.fallback);
          return Image.memory(
            bytes,
            fit: BoxFit.contain,
            excludeFromSemantics: true,
            errorBuilder:
                (context, error, stackTrace) => Center(child: widget.fallback),
          );
        },
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  final String title;
  final String subtitle;

  const _SectionTitle({required this.title, required this.subtitle});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
        ),
        const SizedBox(height: 4),
        Text(
          subtitle,
          style: const TextStyle(color: Color(0xFF96A2B2), height: 1.35),
        ),
      ],
    );
  }
}

class _PluginGrid extends StatelessWidget {
  final List<Widget> children;
  final int? maxColumns;
  final double? minTileWidth;

  const _PluginGrid({
    required this.children,
    this.maxColumns,
    this.minTileWidth,
  });

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        const gap = 12.0;
        var columns =
            minTileWidth != null
                ? math.max(1, ((width + gap) / (minTileWidth! + gap)).floor())
                : width >= 1120
                ? 4
                : width >= 780
                ? 3
                : width >= 540
                ? 2
                : 1;
        if (maxColumns != null && columns > maxColumns!) {
          columns = maxColumns!;
        }

        final itemWidth =
            columns == 1 ? width : (width - (gap * (columns - 1))) / columns;

        return Wrap(
          spacing: gap,
          runSpacing: gap,
          children:
              children
                  .map((child) => SizedBox(width: itemWidth, child: child))
                  .toList(),
        );
      },
    );
  }
}

class _RuleTile extends StatelessWidget {
  final _BoundaryRule rule;

  const _RuleTile({required this.rule});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFF12171E),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: const Color(0xFF2A3440)),
      ),
      child: ListTile(
        contentPadding: EdgeInsets.zero,
        leading: Icon(rule.icon, color: rule.accent),
        title: Text(rule.title),
        subtitle: Text(rule.description),
      ),
    );
  }
}

class _PluginIconPlate extends StatelessWidget {
  final IconData icon;
  final Color accent;
  final Color glow;
  final double size;

  const _PluginIconPlate({
    required this.icon,
    required this.accent,
    required this.glow,
    this.size = 24,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: <Color>[glow, glow.withAlpha(0)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: accent.withAlpha(70)),
      ),
      child: Icon(icon, color: accent, size: size * 0.52),
    );
  }
}

class _InfoChip extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color? accent;

  const _InfoChip({required this.icon, required this.label, this.accent});

  @override
  Widget build(BuildContext context) {
    final iconAndTextColor = accent ?? const Color(0xFFAEB9C7);
    final backgroundColor =
        accent == null ? const Color(0xFF10161D) : accent!.withAlpha(28);
    final borderColor =
        accent == null ? const Color(0xFF29313D) : accent!.withAlpha(120);
    final maxWidth = (MediaQuery.sizeOf(context).width - 80).clamp(
      160.0,
      520.0,
    );
    return Container(
      constraints: BoxConstraints(maxWidth: maxWidth),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: borderColor),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: iconAndTextColor),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: iconAndTextColor,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _BoundaryRule {
  final String title;
  final String description;
  final IconData icon;
  final Color accent;

  const _BoundaryRule({
    required this.title,
    required this.description,
    required this.icon,
    required this.accent,
  });
}
