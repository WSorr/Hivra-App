import 'dart:async';
import 'dart:io';

import '../services/plugin_capability_dispatcher.dart';
import '../services/plugin_workspace_remote_service.dart'
    show VpsRunOperation, VpsStartUnconfirmed, VpsStartRejected;

import 'package:dartssh2/dartssh2.dart' show SSHAuthFailError;
import 'package:flutter/material.dart';

typedef PluginWorkspaceAction =
    Future<Map<String, dynamic>> Function(
      String action,
      Map<String, dynamic> settings,
    );

/// Displays bounded package-owned fields, actions and evidence. This shell
/// does not know which product or strategy produced them.
class PluginWorkspaceScreen extends StatefulWidget {
  final List<String> capabilities;
  final PluginWorkspaceAction runWorkspaceAction;
  final Future<Map<String, dynamic>> Function()? readWorkspaceStatus;
  final Future<Map<String, dynamic>> Function(
    String action,
    Map<String, dynamic> access,
    bool approved,
  )?
  loadLocalChoices;
  final Future<List<Map<String, String>>> Function()? listSecrets;
  final Future<List<Map<String, String>>> Function(
    List<Map<String, String>> secrets,
  )?
  saveSecrets;
  final Future<Map<String, dynamic>> Function({
    required bool enabled,
    required int? expiresAtMs,
    int? expectedRevision,
    Map<String, dynamic>? observedAssignment,
    bool revoke,
    Map<String, dynamic>? approvedScope,
    Map<String, Map<String, String>>? credentialBindings,
    Map<String, dynamic> settings,
    String? ownerPassword,
  })?
  configureExecution;
  final Future<void> Function({
    required String host,
    required int port,
    required String password,
    required Future<bool> Function(String) trustPeer,
    bool reinstall,
  })?
  connectVps;
  final Future<void> Function()? useOnline;
  final Future<Map<String, dynamic>> Function(
    String password,
    VpsRunOperation operation,
    Map<String, dynamic>? observed,
  )?
  manageVps;

  const PluginWorkspaceScreen({
    super.key,
    this.capabilities = const [],
    required this.runWorkspaceAction,
    this.readWorkspaceStatus,
    this.loadLocalChoices,
    this.listSecrets,
    this.saveSecrets,
    this.configureExecution,
    this.connectVps,
    this.useOnline,
    this.manageVps,
  });

  @override
  State<PluginWorkspaceScreen> createState() => _PluginWorkspaceScreenState();
}

enum _StartResult { sending, checking, confirmed, rejected }

class _PluginWorkspaceScreenState extends State<PluginWorkspaceScreen>
    with WidgetsBindingObserver {
  static const _permissionDurationError =
      'Enter a duration above 0 and at most 1000000 hours. Use a decimal point for part of an hour.';
  final Map<String, TextEditingController> _fields = {};
  final Set<String> _selectedVpsChoices = {};
  String _nextStartHours = '';
  Map<String, dynamic>? _view;
  ({Map<String, dynamic> run, int viewedAt})? _currentVpsRun;
  String? _error;
  final _scroll = ScrollController();
  _StartResult? _startResult;
  String? _startReason;
  String _requested = '';
  bool _startIncludesDraft = false;
  bool _busy = false;
  bool _stopping = false;
  bool _refreshingStatus = false;
  bool _edited = false;
  bool _observationUnavailable = false;
  bool _choosing = false;
  bool _actionResultVisible = false;
  int _presentationGeneration = 0;
  Timer? _refresh;
  AppLifecycleState? _appState;

  bool get _supportsExecution =>
      widget.capabilities.contains('workspace.schedule');

  @override
  void initState() {
    super.initState();
    _appState =
        WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    _run('open');
  }

  @override
  void dispose() {
    _refresh?.cancel();
    _scroll.dispose();
    WidgetsBinding.instance.removeObserver(this);
    for (final controller in _fields.values) {
      controller.dispose();
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appState = state;
    if (state == AppLifecycleState.resumed) _refreshVisibleStatus();
  }

  bool _canPollStatus(Map<String, dynamic>? view) {
    if (view == null) return false;
    if (_checkingStart && widget.readWorkspaceStatus != null) return true;
    final connection = view['host_connection'];
    if (connection?['target'] == 'vps') {
      if (connection['revocation_unconfirmed'] == true) return false;
      switch (connection['health']) {
        case 'unavailable':
          // A retained view cannot tell us whether the VPS is still running.
          // Keep the bound, read-only status check alive through an outage.
          return connection['saved'] == true &&
              widget.readWorkspaceStatus != null;
        case 'replaced':
        case 'not_started':
        case 'detached':
          return false;
      }
    }
    return view['execution']?['running'] == true ||
        view['current_vps_run']?['state'] == 'running';
  }

  void _refreshVisibleStatus() {
    // A desktop window may remain visible while another app owns focus.
    final visible =
        _appState == AppLifecycleState.resumed ||
        _appState == AppLifecycleState.inactive;
    if (mounted &&
        visible &&
        ModalRoute.of(context)?.isCurrent == true &&
        _supportsExecution &&
        _canPollStatus(_view) &&
        !_actionResultVisible &&
        !_busy &&
        !_choosing &&
        !_refreshingStatus) {
      _run('open', background: true);
    }
  }

  Map<String, dynamic> _settings() => {
    for (final raw in _view?['fields'] as List? ?? const [])
      raw['id'] as String: switch (raw['type']) {
        'integer' => int.parse(_fields[raw['id']]!.text.trim()),
        'number' => double.parse(_fields[raw['id']]!.text.trim()),
        _ => _fields[raw['id']]!.text.trim(),
      },
  };

  bool get _checkingStart => _startResult == _StartResult.checking;

  bool get _waitingForStart =>
      _checkingStart || _startResult == _StartResult.sending;

  void _sendingStart(Map<String, dynamic> settings) {
    final selection = [
      for (final field in (_view!['fields'] as List).cast<Map>())
        if (field['type'] == 'choice' &&
            field['advanced'] != true &&
            settings.containsKey(field['id']))
          settings[field['id']],
    ];
    setState(() {
      _startResult = _StartResult.sending;
      _startIncludesDraft = settings.isNotEmpty;
      _requested = selection.take(2).join(' · ');
      _startReason = null;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  bool get _remoteSelected => _selectsVps(_view);

  static bool _selectsVps(Map? view) =>
      view?['host_connection']?['target'] == 'vps' ||
      view?['host_connection']?['selected'] == true;

  static ({Object? host, Object? port}) _vpsAddress(Map? view) => (
    host: view?['host_connection']?['host'],
    port: view?['host_connection']?['port'],
  );

  static bool _needsNewVpsChoices(Map? view, bool unavailable) {
    final connection = view?['host_connection'];
    return _selectsVps(view) &&
        (unavailable ||
            view?['current_vps_run'] != null ||
            connection['target'] != 'vps' ||
            connection['health'] != 'running' ||
            connection['package_updated'] == true) &&
        (view?['actions'] as List? ?? const []).whereType<Map>().any(
          _startsWithDraft,
        );
  }

  static bool _startsWithDraft(Map? action) =>
      action?['host'] == 'workspace.start' &&
      action?['id'] != 'open' &&
      action?['settings'] != false;

  static bool _isExternalChoice(Map field) =>
      field['type'] == 'choice' && field['source']?['access'] is Map;

  bool get _needsVpsChoices =>
      _needsNewVpsChoices(_view, _observationUnavailable);

  List<Map> get _missingVpsChoices => [
    if (_needsVpsChoices)
      for (final field in (_view?['fields'] as List).cast<Map>())
        if (_isExternalChoice(field) &&
            (!_selectedVpsChoices.contains(field['id']) ||
                _fields[field['id']]?.text.trim().isNotEmpty != true))
          field,
  ];

  bool get _assignedToVps =>
      _view?['host_connection']?['target'] == 'vps' ||
      _view?['execution']?['mode'] == 'vps';

  String? get _startDestination {
    final connection = _view?['host_connection'];
    if (connection is! Map) return null;
    if (_remoteSelected) {
      return connection['host'] == null ? 'VPS' : 'VPS ${connection['host']}';
    }
    return connection['target'] == 'local' ? 'this device' : null;
  }

  String _displayTime(int milliseconds) {
    final time = DateTime.fromMillisecondsSinceEpoch(milliseconds).toLocal();
    final labels = MaterialLocalizations.of(context);
    return '${labels.formatShortDate(time)} '
        '${labels.formatTimeOfDay(TimeOfDay.fromDateTime(time), alwaysUse24HourFormat: true)}';
  }

  Future<void> _run(String action, {bool background = false}) async {
    final descriptor = (_view?['actions'] as List? ?? const []).where(
      (a) => (a as Map)['id'] == action,
    );
    final selectedAction = descriptor.singleOrNull;
    final hostAction = selectedAction?['host'];
    if (hostAction == 'workspace.stop' && widget.configureExecution != null) {
      await _stopExecution();
      return;
    }
    if (_busy || _choosing) return;
    if (_startsWithDraft(selectedAction) && _missingVpsChoices.isNotEmpty) {
      return;
    }
    if (_observationUnavailable &&
        !_remoteSelected &&
        const {'workspace.start'}.contains(hostAction)) {
      return;
    }
    final previousView = _view;
    final previousError = _error;
    final generation =
        background ? _presentationGeneration : ++_presentationGeneration;
    bool canPresent() =>
        mounted &&
        generation == _presentationGeneration &&
        (!background ||
            (!_busy &&
                !_choosing &&
                identical(_view, previousView) &&
                _error == previousError));
    final submitSettings =
        action != 'open' && selectedAction?['settings'] != false;
    final publicAccess = selectedAction?['public_access'] as Map?;
    if (publicAccess != null && _assignedToVps) return;
    final actionAccess =
        publicAccess ??
        (hostAction == 'workspace.authorize' ? _view!['access'] as Map : null);
    if (actionAccess != null &&
        !_hasAccess(actionAccess.cast<String, dynamic>())) {
      setState(() => _choosing = true);
      try {
        final granted = await _authorize(
          actionAccess.cast<String, dynamic>(),
          settings: submitSettings ? _settings() : const {},
          publicReadLabel:
              publicAccess == null ? null : selectedAction!['label'] as String,
        );
        if (!granted) return;
      } catch (error) {
        if (mounted) setState(() => _error = '$error');
        return;
      } finally {
        if (mounted) setState(() => _choosing = false);
      }
      if (!mounted || generation != _presentationGeneration) return;
    }
    if (background) {
      // A status read must not take input away from the owner.
      _refreshingStatus = true;
    } else {
      setState(() {
        _busy = true;
        _error = null;
        _actionResultVisible = action != 'open' && hostAction == null;
      });
    }
    try {
      final settings = submitSettings ? _settings() : <String, dynamic>{};
      final Map<String, dynamic> view;
      if (hostAction == 'workspace.start') {
        final configure = widget.configureExecution;
        final schedule = _view?['schedule'];
        if (configure == null || schedule is! Map) {
          throw StateError('Scheduled execution is not available in this host');
        }
        final scope = {
          ...schedule.cast<String, dynamic>(),
          'start_action': action,
        };
        final access = Map<String, dynamic>.from(scope['access'] as Map);
        final hours = _remoteSelected && _edited ? _nextStartHours.trim() : '';
        final duration = _permissionDurationMs(hours);
        if (hours.isNotEmpty && duration == null) {
          throw const FormatException(_permissionDurationError);
        }
        final link = _view?['host_connection'];
        // A new owner Start may retire an installation whose old grant the
        // selected controller cannot read. Never turn a failed Start into this.
        final replacement =
            _startsWithDraft(selectedAction) &&
            _remoteSelected &&
            link?['saved'] == true &&
            (link?['package_updated'] == true ||
                const {
                  'unavailable',
                  'replaced',
                  'setup_unconfirmed',
                }.contains(link?['health']) ||
                _view?['current_vps_run'] != null ||
                (_edited && _view?['execution']?['running'] == true));
        if (replacement || !_hasAccess(access)) {
          setState(() {
            _choosing = true;
            _busy = false;
          });
          final granted = await _authorize(
            access,
            scope: scope,
            settings: settings,
            initialDurationHours: hours,
            replace: replacement,
            canKeepRunner:
                replacement &&
                _observedAssignment != null &&
                link?['health'] == 'running' &&
                link?['package_updated'] != true,
          );
          if (!mounted || generation != _presentationGeneration) return;
          setState(() {
            _choosing = false;
            _busy = true;
          });
          if (!granted) return;
          view = _view!;
        } else {
          if (_remoteSelected) _sendingStart(settings);
          view = await configure(
            enabled: true,
            expiresAtMs:
                duration == null
                    ? _view!['execution']['expires_at_ms'] as int?
                    : DateTime.now().millisecondsSinceEpoch + duration,
            expectedRevision: _view!['execution']['revision'] as int?,
            observedAssignment: _observedAssignment,
            approvedScope: scope,
            settings: settings,
          );
        }
      } else if (background && widget.readWorkspaceStatus != null) {
        view = await widget.readWorkspaceStatus!();
      } else {
        view = await widget.runWorkspaceAction(action, settings);
      }
      if (!canPresent()) return;
      setState(() {
        _presentFields(view, keepDraft: !submitSettings);
        if (background) _error = null;
      });
      _refresh?.cancel();
      _refresh = null;
      if (_supportsExecution && _canPollStatus(view) && !_actionResultVisible) {
        _refresh = Timer.periodic(
          const Duration(seconds: 15),
          (_) => _refreshVisibleStatus(),
        );
      }
    } catch (error) {
      if (!canPresent()) return;
      setState(() {
        if (hostAction == 'workspace.start' && _remoteSelected) {
          if (error is VpsStartUnconfirmed) {
            _startResult = _StartResult.checking;
            _refresh ??= Timer.periodic(
              const Duration(seconds: 15),
              (_) => _refreshVisibleStatus(),
            );
          } else {
            _startResult = _StartResult.rejected;
            _startReason = switch (error) {
              VpsStartRejected() =>
                'The VPS rejected the new configuration during validation. The previous run was kept. Review the settings and permissions.',
              SocketException() || TimeoutException() =>
                'Could not reach the VPS to verify the current run. Start was not sent.',
              StateError() => error.message,
              _ => _describeError(error),
            };
          }
          return;
        }
        _error = _describeError(error);
        if (action == 'open' ||
            (_remoteSelected && error is! FormatException)) {
          _markObservationUnavailable();
        }
      });
    } finally {
      if (background) {
        _refreshingStatus = false;
      } else if (canPresent()) {
        setState(() {
          _busy = false;
          _choosing = false;
        });
      }
    }
  }

  void _presentFields(
    Map<String, dynamic> view, {
    required bool keepDraft,
    bool observationFailed = false,
  }) {
    final unavailable = observationFailed || _isSavedView(view);
    final connection = view['host_connection'];
    if (connection?['start_pending'] == true) {
      _startResult = _StartResult.checking;
    } else if (_waitingForStart) {
      if (!unavailable &&
          connection?['health'] == 'running' &&
          view['execution']?['running'] == true) {
        _startResult = _StartResult.confirmed;
        keepDraft = !_startIncludesDraft;
      } else {
        _startResult = _StartResult.checking;
      }
    } else if (_startResult == _StartResult.confirmed &&
        !unavailable &&
        connection?['assignment'] != null &&
        ((_observedAssignment != null &&
                _observedAssignment?['handoff_id'] !=
                    connection['assignment']['handoff_id']) ||
            view['execution']?['running'] == false)) {
      _startResult = null;
    }
    final needsChoices = _needsNewVpsChoices(view, unavailable);
    final neededChoices = _needsVpsChoices;
    final sameVps = _vpsAddress(_view) == _vpsAddress(view);
    final previous = <String, Map>{
      for (final field in (_view?['fields'] as List? ?? const []).cast<Map>())
        field['id'] as String: field,
    };
    final ids = <String>{};
    var keptDraft = false;
    for (final field in (view['fields'] as List).cast<Map>()) {
      final id = field['id'] as String;
      ids.add(id);
      final controller = _fields.putIfAbsent(id, () => TextEditingController());
      final externalChoice = _isExternalChoice(field);
      final keepVpsChoice =
          keepDraft &&
          neededChoices &&
          sameVps &&
          _selectedVpsChoices.contains(id) &&
          previous[id]?['source']?['action'] == field['source']?['action'];
      if (needsChoices && externalChoice) {
        // A retained checkpoint or an edit to another field is not a choice
        // for a new assignment. Only the picker can set this draft value.
        if (keepVpsChoice) {
          keptDraft = true;
        } else {
          _selectedVpsChoices.remove(id);
          if (controller.text.isNotEmpty) controller.clear();
        }
        continue;
      }
      _selectedVpsChoices.remove(id);
      if (keepDraft &&
          _edited &&
          previous[id]?['type'] == field['type'] &&
          (!neededChoices || !externalChoice || keepVpsChoice)) {
        keptDraft = true;
      } else {
        final value = field['value'].toString();
        if (controller.text != value) controller.text = value;
      }
    }
    for (final id in _fields.keys.where((id) => !ids.contains(id)).toList()) {
      _fields.remove(id)!.dispose();
    }
    _selectedVpsChoices.retainAll(ids);
    if (!sameVps || view['host_connection']?['health'] != 'replaced') {
      _currentVpsRun = null;
    }
    _view = view;
    _observationUnavailable = unavailable;
    _edited = keptDraft;
    if (!keptDraft) _nextStartHours = '';
  }

  void _markObservationUnavailable() {
    if (_view case final view?) {
      _presentFields(view, keepDraft: true, observationFailed: true);
    } else {
      _observationUnavailable = true;
    }
  }

  bool _isSavedView(Map view) {
    final connection = view['host_connection'];
    return const {'replaced', 'unavailable'}.contains(connection?['health']) ||
        (connection?['target'] == 'vps' &&
            connection?['health'] == 'not_started');
  }

  Future<void> _stopExecution({bool revoke = true}) async {
    if (_stopping) return;
    final run = _view?['current_vps_run'] as Map<String, dynamic>?;
    final observingRun = run?['state'] == 'running';
    if (observingRun) {
      if (!revoke ||
          _busy ||
          _choosing ||
          _observationUnavailable ||
          run?['can_stop'] != true ||
          widget.manageVps == null) {
        return;
      }
      setState(() => _choosing = true);
      bool? confirmed;
      try {
        confirmed = await _confirmVpsOperation(context, VpsRunOperation.stop);
      } finally {
        if (mounted) setState(() => _choosing = false);
      }
      if (!mounted || confirmed != true) return;
    }
    // Both revocation intents supersede stale reads and share one host path.
    final generation = ++_presentationGeneration;
    setState(() {
      _busy = true;
      _stopping = true;
      _startResult = null;
      _actionResultVisible = false;
    });
    try {
      final Map<String, dynamic> stopped;
      if (observingRun) {
        await widget.manageVps!('', VpsRunOperation.stop, run);
        stopped =
            await (widget.readWorkspaceStatus?.call() ??
                widget.runWorkspaceAction('open', const {}));
      } else {
        stopped = await widget.configureExecution!(
          enabled: false,
          expiresAtMs: null,
          observedAssignment: _observedAssignment,
          revoke: revoke,
          settings: const {},
        );
      }
      if (mounted && generation == _presentationGeneration) {
        setState(() {
          _presentFields(stopped, keepDraft: true);
          _error = null;
        });
      }
    } catch (error) {
      if (mounted && generation == _presentationGeneration) {
        setState(() {
          _error = _describeError(error);
          _markObservationUnavailable();
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _stopping = false;
          if (generation == _presentationGeneration) _busy = false;
        });
      }
    }
  }

  String _describeError(Object error) => switch (error) {
    SSHAuthFailError() =>
      'VPS access denied. Use Restore VPS access in advanced settings to authorize this device.',
    SocketException() || TimeoutException() =>
      'Connection unavailable. Check your network and server availability, then retry. '
          'An unreachable executor may still be running.',
    FormatException() => 'Check the entered settings: ${error.message}',
    _ => error.toString(),
  };

  List<Widget> _vpsRunFacts(Map<String, dynamic> run, {bool compact = false}) {
    final summary = run['summary'] as String?;
    return [
      Text(
        run['state'] == 'running' ? 'Running on VPS' : 'No active VPS run',
        style: Theme.of(context).textTheme.titleMedium,
      ),
      if (run['observation_error'] != null)
        const Text('Workspace details unavailable.'),
      if (summary?.isNotEmpty == true) Text(summary!),
      if (!compact || summary?.isNotEmpty != true)
        for (final field in (run['fields'] as List? ?? const [])
            .whereType<Map>()
            .take(8))
          if (field['advanced'] != true &&
              field['type'] != 'password' &&
              field['label'] is String &&
              field['value'] != null)
            Text('${field['label']}: ${field['value']}'),
      if (run['expires_at_ms'] case final int expires)
        if (expires > 0) Text('Permission until ${_displayTime(expires)}'),
      if (run['last_checked_at_ms'] case final int last)
        Text('Last cycle: ${_displayTime(last)}'),
    ];
  }

  List<Widget> _vpsRunDetails(Map<String, dynamic> run) => [
    if (run['message'] case final String message)
      if (message.isNotEmpty) Text(message),
    if (run['details'] case final String details)
      if (details.isNotEmpty) Text(details),
    for (final row in (run['rows'] as List? ?? const []).whereType<List>().take(
      6,
    ))
      Text(row.join(' · ')),
  ];

  Future<bool?> _confirmVpsOperation(
    BuildContext context,
    VpsRunOperation operation,
  ) {
    final stop = operation == VpsRunOperation.stop;
    return showDialog<bool>(
      context: context,
      builder:
          (confirmation) => AlertDialog(
            title: Text(
              stop ? 'Stop VPS automation?' : 'Revoke starting device access?',
            ),
            content: Text(
              stop
                  ? 'This workspace will stop sending new requests. Existing service orders remain in effect.'
                  : 'Remove the Hivra SSH key that started this run. The run and its existing service orders are not changed.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(confirmation, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(confirmation, true),
                child: Text(stop ? 'Stop automation' : 'Revoke device'),
              ),
            ],
          ),
    );
  }

  Future<void> _manageCurrentVpsRun() async {
    final manage = widget.manageVps;
    if (manage == null || _busy || _choosing) return;
    final address = _vpsAddress(_view);
    var password = '';
    var checking = false;
    var ownerAccess = false;
    var attempted = false;
    String? error;
    ({Map<String, dynamic> run, int viewedAt})? observation;
    setState(() => _choosing = true);
    try {
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder:
            (context) => StatefulBuilder(
              builder: (dialog, update) {
                Future<void> apply(VpsRunOperation operation) async {
                  if (checking || ownerAccess && password.isEmpty) return;
                  if (operation != VpsRunOperation.view) {
                    final confirmed = await _confirmVpsOperation(
                      dialog,
                      operation,
                    );
                    if (confirmed != true || !dialog.mounted) return;
                  }
                  update(() {
                    checking = true;
                    error = null;
                  });
                  attempted = true;
                  try {
                    final result = await manage(
                      ownerAccess ? password : '',
                      operation,
                      observation?.run,
                    );
                    if (dialog.mounted) {
                      update(() {
                        observation = (
                          run: result,
                          viewedAt: DateTime.now().millisecondsSinceEpoch,
                        );
                      });
                    }
                  } catch (e) {
                    if (dialog.mounted) {
                      update(() {
                        error = _describeError(e);
                      });
                    }
                  } finally {
                    if (dialog.mounted) update(() => checking = false);
                  }
                }

                final current = observation?.run;
                final stops = error == null && current?['can_stop'] == true;
                return PopScope(
                  canPop: !checking,
                  child: AlertDialog(
                    scrollable: true,
                    title: const Text('Current VPS run'),
                    content: SizedBox(
                      width: 420,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (ownerAccess) ...[
                            TextField(
                              key: const ValueKey('vps-current-run-password'),
                              obscureText: true,
                              enableSuggestions: false,
                              autocorrect: false,
                              enabled: !checking,
                              onChanged:
                                  (value) => update(() => password = value),
                              decoration: const InputDecoration(
                                labelText: 'VPS root password',
                              ),
                            ),
                            const SizedBox(height: 12),
                          ],
                          if (current != null) ...[
                            if (error != null) const Text('Stale data'),
                            ..._vpsRunFacts(current),
                            ..._vpsRunDetails(current),
                            if (current['device_revoked'] == true)
                              const Text(
                                'Hivra access from the starting device was removed.',
                              ),
                            if (error == null &&
                                current['state'] == 'running' &&
                                !stops)
                              const Text(
                                'Update the VPS runtime to stop this run from another device.',
                              ),
                          ],
                          if (error != null)
                            Text(
                              error!,
                              style: TextStyle(
                                color: Theme.of(dialog).colorScheme.error,
                              ),
                            ),
                          if (checking) const LinearProgressIndicator(),
                        ],
                      ),
                    ),
                    actions: [
                      TextButton(
                        onPressed:
                            checking ? null : () => Navigator.pop(dialog),
                        child: const Text('Close'),
                      ),
                      TextButton(
                        onPressed:
                            checking
                                ? null
                                : () => update(() {
                                  ownerAccess = !ownerAccess;
                                  password = '';
                                }),
                        child: Text(
                          ownerAccess ? 'Use device access' : 'Owner access',
                        ),
                      ),
                      if (stops)
                        OutlinedButton(
                          onPressed:
                              checking
                                  ? null
                                  : () => apply(VpsRunOperation.stop),
                          child: const Text('Stop'),
                        ),
                      if (error == null &&
                          ownerAccess &&
                          current?['can_revoke_device'] == true)
                        TextButton(
                          onPressed:
                              checking
                                  ? null
                                  : () => apply(VpsRunOperation.revokeDevice),
                          child: const Text('Revoke starting device'),
                        ),
                      FilledButton(
                        onPressed:
                            checking || ownerAccess && password.isEmpty
                                ? null
                                : () => apply(VpsRunOperation.view),
                        child: Text(current == null ? 'Show run' : 'Refresh'),
                      ),
                    ],
                  ),
                );
              },
            ),
      );
    } finally {
      password = '';
      if (mounted) {
        setState(() {
          _choosing = false;
          if (attempted &&
              _view?['host_connection']?['health'] == 'replaced' &&
              _vpsAddress(_view) == address) {
            _currentVpsRun = observation;
          }
        });
      }
    }
  }

  Future<void> _connectVps({
    bool reinstall = false,
    bool restoreAccess = false,
  }) async {
    if (_busy || _choosing || widget.connectVps == null) return;
    var host = _view?['host_connection']?['host']?.toString() ?? '';
    var port = _view?['host_connection']?['port']?.toString() ?? '22';
    var password = '';
    var connected = false;
    if (reinstall ||
        (!restoreAccess && _view?['host_connection']?['saved'] == true)) {
      setState(() {
        _busy = true;
        _error = null;
      });
      try {
        await widget.connectVps!(
          host: host,
          port: int.parse(port),
          password: '',
          trustPeer: (_) async => false,
          reinstall: reinstall,
        );
        connected = true;
      } catch (error) {
        if (mounted) {
          setState(() {
            _error =
                reinstall
                    ? _describeError(error)
                    : 'Saved VPS connection was not acknowledged. Check server availability; no execution Start was granted.';
            _actionResultVisible = true;
          });
        }
      } finally {
        if (mounted) setState(() => _busy = false);
      }
      if (mounted && connected) await _run('open');
      return;
    }
    setState(() => _choosing = true);
    try {
      final accepted =
          await showDialog<bool>(
            context: context,
            builder:
                (context) => StatefulBuilder(
                  builder:
                      (context, update) => AlertDialog(
                        scrollable: true,
                        insetPadding: const EdgeInsets.symmetric(
                          horizontal: 24,
                          vertical: 12,
                        ),
                        title: Text(
                          restoreAccess
                              ? 'Restore VPS access'
                              : 'Connect your VPS',
                        ),
                        content: SizedBox(
                          width: 420,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                restoreAccess
                                    ? 'Enter the correct VPS address, SSH port and root password. If execution is assigned to a VPS, a changed address must match its saved server fingerprint. A new assignment requires Start. Root password is never saved.'
                                    : 'Linux x86-64 with systemd. Connect prepares SSH access and installs a runtime only if none exists. It leaves the current assignment running. Start replaces the assignment with this package and your selected settings. Website and VPN are not changed. Root password is never saved.',
                              ),
                              const SizedBox(height: 16),
                              TextFormField(
                                initialValue: host,
                                decoration: const InputDecoration(
                                  labelText: 'VPS IP or hostname',
                                ),
                                autocorrect: false,
                                onChanged: (s) => update(() => host = s.trim()),
                              ),
                              TextFormField(
                                initialValue: port,
                                decoration: const InputDecoration(
                                  labelText: 'SSH port',
                                ),
                                keyboardType: TextInputType.number,
                                onChanged: (s) => update(() => port = s.trim()),
                              ),
                              TextField(
                                obscureText: true,
                                enableSuggestions: false,
                                autocorrect: false,
                                decoration: const InputDecoration(
                                  labelText:
                                      'Root password (installation only)',
                                ),
                                onChanged: (s) => update(() => password = s),
                              ),
                            ],
                          ),
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(context, false),
                            child: const Text('Cancel'),
                          ),
                          FilledButton(
                            onPressed:
                                host.isEmpty ||
                                        password.isEmpty ||
                                        int.tryParse(port) == null
                                    ? null
                                    : () => Navigator.pop(context, true),
                            child: Text(
                              restoreAccess
                                  ? 'Restore securely'
                                  : 'Connect securely',
                            ),
                          ),
                        ],
                      ),
                ),
          ) ??
          false;
      if (!accepted || !mounted) return;
      setState(() {
        _busy = true;
        _error = null;
      });
      await widget.connectVps!(
        host: host,
        port: int.parse(port),
        password: password,
        trustPeer: (fingerprint) async {
          if (!mounted) return false;
          return await showDialog<bool>(
                context: context,
                builder:
                    (context) => AlertDialog(
                      title: const Text('Confirm server identity'),
                      content: SelectableText(
                        '$host:$port\n$fingerprint\n\nCompare this fingerprint with your VPS provider or a trusted SSH connection before sending the root password. After successful root login, this becomes the saved server identity. If it changes again, ordinary access is blocked until you confirm the new identity during VPS recovery.',
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(context, false),
                          child: const Text('Cancel'),
                        ),
                        FilledButton(
                          onPressed: () => Navigator.pop(context, true),
                          child: const Text('Trust this server'),
                        ),
                      ],
                    ),
              ) ??
              false;
        },
      );
      connected = true;
    } catch (_) {
      if (mounted) {
        setState(() {
          _error =
              'VPS connection was not completed. Check installer availability, login and server identity. No execution Start was granted.';
          _actionResultVisible = true;
        });
      }
    } finally {
      password = '';
      if (mounted) {
        setState(() {
          _busy = false;
          _choosing = false;
        });
      }
    }
    if (mounted && connected) {
      final connectionError = _error;
      await _run('open');
      if (mounted && connectionError != null) {
        setState(() => _error = connectionError);
      }
    }
  }

  Future<void> _useOnline() async {
    if (_busy || _choosing || widget.useOnline == null) return;
    final remote = _view == null || _assignedToVps;
    if (remote) {
      setState(() => _choosing = true);
      bool? accepted;
      try {
        accepted = await showDialog<bool>(
          context: context,
          builder:
              (context) => AlertDialog(
                title: const Text('Return execution control to this app?'),
                content: const Text(
                  'Retrieve this workspace after ending its VPS authority. If another device already replaced it, recover its ended handoff without changing the new runner. Previously accepted external effects remain. Local cycles require a new Start; the app must remain open.',
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context, false),
                    child: const Text('Cancel'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(context, true),
                    child: const Text('Return to this device'),
                  ),
                ],
              ),
        );
      } finally {
        if (mounted) setState(() => _choosing = false);
      }
      if (accepted != true || !mounted) return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.useOnline!();
    } catch (_) {
      if (mounted) {
        setState(
          () =>
              _error =
                  'VPS return was not acknowledged. Control remains assigned there; there is no local fallback.',
        );
      }
      return;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (mounted) await _run('open');
  }

  String _accessText(Map access) => [
    if (access['inference'] == true)
      'Allow inference using the owner-selected connection; package input is sent to that provider.',
    ...(access['network'] as List).map(
      (n) =>
          '${n['origin']}\n${(n['methods'] as List).join(', ')}${n['credential'] == null ? '' : ' / protected credentials'}',
    ),
  ].join('\n\n');

  bool get _revocationUnconfirmed =>
      _view?['host_connection']?['revocation_unconfirmed'] == true;

  bool _hasAccess(Map<String, dynamic> requested) {
    final execution = _view?['execution'];
    if (_revocationUnconfirmed ||
        execution is! Map ||
        execution['active'] != true ||
        execution['enabled'] != true ||
        execution['access'] is! Map) {
      return false;
    }
    final granted = execution['access'] as Map;
    if (requested['inference'] == true && granted['inference'] != true) {
      return false;
    }
    for (final network in requested['network'] as List) {
      for (final method in network['methods'] as List) {
        if (!PluginCapabilityDispatcher.allows(granted, {
          'url': network['origin'],
          'method': method,
          'credential': network['credential'],
        })) {
          return false;
        }
      }
    }
    final selected = execution['credentials'] as Map? ?? const {};
    return (requested['credentials'] as Map? ?? const {}).entries.every(
      (e) =>
          (e.value as List).every((f) => selected[e.key]?[f['id']] is String),
    );
  }

  int? _permissionDurationMs(String hours) {
    final duration = double.tryParse(hours);
    if (duration == null ||
        !duration.isFinite ||
        duration <= 0 ||
        duration > 1000000) {
      return null;
    }
    final milliseconds = (duration * 3600000).round();
    return milliseconds > 0 ? milliseconds : null;
  }

  Map<String, dynamic>? get _observedAssignment =>
      _view?['host_connection']?['assignment'] as Map<String, dynamic>?;

  Future<bool> _authorize(
    Map<String, dynamic> access, {
    Map<String, dynamic>? scope,
    Map<String, dynamic> settings = const {},
    bool forChoice = false,
    String? publicReadLabel,
    String initialDurationHours = '',
    bool replace = false,
    bool canKeepRunner = false,
  }) async {
    final configure = widget.configureExecution;
    if (configure == null) throw StateError('Owner permissions unavailable');
    final generation = _presentationGeneration;
    final execution = _view?['execution'] as Map?;
    final expectedRevision = execution?['revision'] as int?;
    final observedAssignment = _observedAssignment;
    final retainedScope =
        publicReadLabel != null &&
                execution?['active'] == true &&
                execution?['enabled'] == true
            ? (execution?['scope'] as Map?)
            : null;
    final declarations = access['credentials'] as Map? ?? const {};
    if (forChoice && declarations.isNotEmpty) {
      throw StateError('Local choices require public read access');
    }
    final references =
        declarations.isEmpty
            ? <Map<String, String>>[]
            : await widget.listSecrets?.call() ?? <Map<String, String>>[];
    if (!mounted) return false;
    final selected = <String, Map<String, String>>{};
    final previous = _view?['execution']?['credentials'] as Map? ?? const {};
    final fields = {
      for (final entry in declarations.entries)
        for (final field in entry.value as List)
          '${entry.key}:${field['id']}': (
            label: (field['label'] as String).trim().toLowerCase(),
            previous: previous[entry.key]?[field['id']],
          ),
    };
    final choices = <String, List<Map<String, String>>>{};
    for (final reference in references) {
      var slot = reference['secret_name'];
      if (slot == 'secret') {
        // Older owner-saved entries have no field in their vault scope.
        final bound = {
          for (final field in fields.entries)
            if (field.value.previous == reference['id']) field.key,
        };
        final label = reference['label']?.trim().toLowerCase();
        final named = {
          for (final field in fields.entries)
            if (field.value.label == label) field.key,
        };
        if (bound.isNotEmpty && named.isNotEmpty) {
          slot = bound.intersection(named).singleOrNull;
        } else {
          slot = (bound.isEmpty ? named : bound).singleOrNull;
        }
      }
      if (slot != null && fields.containsKey(slot)) {
        choices.putIfAbsent(slot, () => []).add(reference);
      }
    }
    final destinations = <String, Set<String>>{};
    for (final network in access['network'] as List) {
      if (network['credential'] case final String alias) {
        destinations
            .putIfAbsent(alias, () => {})
            .add(Uri.parse(network['origin'] as String).authority);
      }
    }
    for (final entry in declarations.entries) {
      selected[entry.key as String] = {};
      for (final field in entry.value as List) {
        final id = previous[entry.key]?[field['id']];
        if (choices['${entry.key}:${field['id']}']?.any((r) => r['id'] == id) ==
            true) {
          selected[entry.key]![field['id'] as String] = id as String;
        }
      }
    }
    var untilRevoked =
        initialDurationHours.isEmpty &&
        _view?['execution']?['expires_at_ms'] == null;
    var hours = initialDurationHours.isEmpty ? '24' : initialDurationHours;
    const newSecret = '=new=';
    final names = <String, Map<String, String>>{
      for (final entry in declarations.entries)
        entry.key as String: {
          for (final field in entry.value as List)
            field['id'] as String: field['label'] as String,
        },
    };
    final values = <String, Map<String, String>>{
      for (final entry in declarations.entries)
        entry.key as String: {
          for (final field in entry.value as List) field['id'] as String: '',
        },
    };
    var reinstall = replace && !canKeepRunner;
    var ownerPassword = '';
    String? permissionIssue() {
      if (reinstall && ownerPassword.trim().isEmpty) {
        return 'Enter the VPS root password.';
      }
      for (final entry in declarations.entries) {
        for (final field in entry.value as List) {
          final alias = entry.key as String;
          final id = field['id'] as String;
          final label = field['label'] as String;
          if (selected[alias]?[id] == null) {
            return 'Choose a saved secret or Add new secret for $label.';
          }
          if (selected[alias]?[id] != newSecret) continue;
          final name = names[alias]![id]!.trim();
          final value = values[alias]![id]!.trim();
          if (name.isEmpty) return 'Enter a secret name for $label.';
          if (name.length > 128) {
            return 'Use a secret name of at most 128 characters for $label.';
          }
          if (value.isEmpty) return 'Enter the secret value for $label.';
          if (value.length > 4096) {
            return 'The secret value for $label exceeds 4096 characters.';
          }
        }
      }
      if (!forChoice &&
          retainedScope == null &&
          !untilRevoked &&
          _permissionDurationMs(hours) == null) {
        return _permissionDurationError;
      }
      return null;
    }

    final startDestination =
        scope?['action'] == null ? null : _startDestination;
    final accepted =
        await showDialog<bool>(
          context: context,
          builder:
              (context) => StatefulBuilder(
                builder:
                    (context, update) => AlertDialog(
                      scrollable: true,
                      title: const Text('Plugin permissions'),
                      content: SizedBox(
                        width: 460,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (canKeepRunner)
                              CheckboxListTile(
                                contentPadding: EdgeInsets.zero,
                                value: reinstall,
                                title: const Text('Reinstall the VPS runner'),
                                onChanged:
                                    (value) => update(() {
                                      reinstall = value == true;
                                      ownerPassword = '';
                                    }),
                              ),
                            if (reinstall) ...[
                              const Text(
                                'Start replaces the runner on this VPS and revokes its previous permissions. You take over existing orders and positions. If the new run fails to start after the old one stops, the old run stays stopped.',
                              ),
                              TextField(
                                key: const ValueKey('vps-start-owner-password'),
                                obscureText: true,
                                enableSuggestions: false,
                                autocorrect: false,
                                onChanged:
                                    (value) =>
                                        update(() => ownerPassword = value),
                                decoration: const InputDecoration(
                                  labelText:
                                      'VPS root password for this Start only',
                                ),
                              ),
                              const SizedBox(height: 12),
                            ],
                            if (startDestination != null) ...[
                              Text(
                                'Start on $startDestination',
                                style: Theme.of(context).textTheme.titleMedium,
                              ),
                              if (scope?['start_action'] != null)
                                for (final field
                                    in (_view?['fields'] as List? ?? const [])
                                        .cast<Map>())
                                  if (field['advanced'] != true &&
                                      settings.containsKey(field['id']))
                                    Text(
                                      '${field['label']} ${settings[field['id']]}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                              const SizedBox(height: 12),
                            ],
                            Text(_accessText(access)),
                            for (final entry in declarations.entries)
                              for (final field in entry.value as List) ...[
                                DropdownButtonFormField<String>(
                                  key: ValueKey(
                                    'plugin-secret-${entry.key}-${field['id']}',
                                  ),
                                  initialValue:
                                      selected[entry.key]![field['id']],
                                  isExpanded: true,
                                  decoration: InputDecoration(
                                    labelText: field['label'] as String,
                                  ),
                                  items: [
                                    if (widget.saveSecrets != null)
                                      const DropdownMenuItem(
                                        value: newSecret,
                                        child: Text('Add new secret…'),
                                      ),
                                    for (final reference
                                        in choices['${entry.key}:${field['id']}'] ??
                                            const [])
                                      DropdownMenuItem(
                                        value: reference['id'],
                                        child: Text(
                                          [
                                            reference['label']!,
                                            ...?destinations[entry.key],
                                          ].join(' · '),
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                  ],
                                  onChanged:
                                      (value) => update(() {
                                        if (value != null) {
                                          selected[entry.key]![field['id']
                                                  as String] =
                                              value;
                                        }
                                      }),
                                ),
                                if (selected[entry.key]![field['id']] ==
                                    newSecret) ...[
                                  TextFormField(
                                    key: ValueKey(
                                      'plugin-secret-name-${entry.key}-${field['id']}',
                                    ),
                                    initialValue:
                                        names[entry.key]![field['id']],
                                    decoration: const InputDecoration(
                                      labelText: 'Secret name',
                                    ),
                                    onChanged:
                                        (value) => update(() {
                                          names[entry.key]![field['id']
                                                  as String] =
                                              value;
                                        }),
                                  ),
                                  TextFormField(
                                    key: ValueKey(
                                      'plugin-secret-value-${entry.key}-${field['id']}',
                                    ),
                                    initialValue:
                                        values[entry.key]![field['id']],
                                    obscureText: true,
                                    autocorrect: false,
                                    enableSuggestions: false,
                                    decoration: InputDecoration(
                                      labelText: '${field['label']} value',
                                      helperText:
                                          'Never enter your device password here.',
                                    ),
                                    onChanged:
                                        (value) => update(() {
                                          values[entry.key]![field['id']
                                                  as String] =
                                              value;
                                        }),
                                  ),
                                ],
                              ],
                            if (declarations.isNotEmpty && choices.isEmpty)
                              Text(
                                widget.saveSecrets == null
                                    ? 'Connect secrets to this Capsule in Keychain first.'
                                    : 'Choose Add new secret to save a connection in secure storage.',
                              ),
                            if (!forChoice && retainedScope == null)
                              SwitchListTile(
                                contentPadding: EdgeInsets.zero,
                                title: const Text('Until revoked'),
                                value: untilRevoked,
                                onChanged:
                                    (value) =>
                                        update(() => untilRevoked = value),
                              ),
                            if (!forChoice &&
                                retainedScope == null &&
                                !untilRevoked)
                              TextFormField(
                                initialValue: hours,
                                decoration: const InputDecoration(
                                  labelText: 'Permission duration (hours)',
                                ),
                                keyboardType:
                                    const TextInputType.numberWithOptions(
                                      decimal: true,
                                    ),
                                onChanged:
                                    (value) => update(() => hours = value),
                              ),
                            const SizedBox(height: 12),
                            Text(
                              forChoice
                                  ? 'Allow public reads while this choice is open.'
                                  : publicReadLabel != null
                                  ? 'Allow $publicReadLabel to read public data.'
                                  : 'This permission covers the plugin workflow. The plugin handles service logic; the service owns its account state. Revocation blocks new requests and cannot undo accepted actions.',
                            ),
                            if (retainedScope != null)
                              const Text(
                                'This access uses the current permission expiration.',
                              ),
                            if (permissionIssue() case final issue?) ...[
                              const SizedBox(height: 12),
                              Text(
                                issue,
                                key: const ValueKey('plugin-permission-issue'),
                              ),
                            ],
                          ],
                        ),
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(context, false),
                          child: const Text('Cancel'),
                        ),
                        FilledButton(
                          key: const ValueKey('plugin-confirm-permissions'),
                          onPressed:
                              permissionIssue() != null
                                  ? null
                                  : () => Navigator.pop(context, true),
                          child: Text(replace ? 'Confirm Start' : 'Allow'),
                        ),
                      ],
                    ),
              ),
        ) ??
        false;
    if (!accepted || !mounted || generation != _presentationGeneration) {
      return false;
    }
    if (forChoice) return true;
    if (scope?['start_action'] != null && _remoteSelected) {
      _sendingStart(settings);
    }
    final additions = <Map<String, String>>[];
    final targets = <(String, String)>[];
    for (final entry in declarations.entries) {
      for (final field in entry.value as List) {
        if (selected[entry.key]![field['id']] != newSecret) continue;
        final alias = entry.key as String;
        final id = field['id'] as String;
        targets.add((alias, id));
        additions.add({
          'secret_name': '$alias:$id',
          'label': names[alias]![id]!.trim(),
          'value': values[alias]![id]!.trim(),
        });
      }
    }
    if (additions.isNotEmpty) {
      final saved = await widget.saveSecrets!(additions);
      if (!mounted || generation != _presentationGeneration) return false;
      if (saved.length != targets.length ||
          saved.any((r) => r['id']?.isNotEmpty != true)) {
        throw StateError('Secret connection was not saved');
      }
      for (var i = 0; i < targets.length; i++) {
        selected[targets[i].$1]![targets[i].$2] = saved[i]['id']!;
      }
    }
    final retainedAccess = retainedScope?['access'] as Map?;
    final approvedScope =
        retainedAccess == null
            ? scope ??
                ({
                  if (_view?['execution']?['running'] == true)
                    ...?_view?['execution']?['scope'] as Map?,
                  'version': 2,
                  'access': access,
                  'description':
                      _view?['execution']?['scope']?['description'] ??
                      'Owner-granted plugin access',
                }..remove('start_action'))
            : <String, dynamic>{
              ...retainedScope!.cast<String, dynamic>(),
              'access': {
                ...retainedAccess,
                'network': [
                  ...retainedAccess['network'] as List,
                  for (final read in access['network'] as List)
                    if (!PluginCapabilityDispatcher.allows(retainedAccess, {
                      'url': read['origin'],
                      'method': 'GET',
                    }))
                      read,
                ],
              },
            };
    final view = await configure(
      enabled: true,
      expiresAtMs:
          retainedAccess != null
              ? execution!['expires_at_ms'] as int?
              : untilRevoked
              ? null
              : DateTime.now().millisecondsSinceEpoch +
                  _permissionDurationMs(hours)!,
      expectedRevision: expectedRevision,
      observedAssignment: observedAssignment,
      approvedScope: approvedScope,
      credentialBindings: retainedAccess == null ? selected : null,
      ownerPassword: reinstall ? ownerPassword : null,
      settings: retainedAccess == null ? settings : const {},
    );
    if (!mounted || generation != _presentationGeneration) return false;
    setState(
      () => _presentFields(view, keepDraft: scope?['start_action'] == null),
    );
    return true;
  }

  Widget _field(Map raw) => Padding(
    padding: const EdgeInsets.only(bottom: 14),
    child: TextField(
      key: ValueKey('plugin-field-${raw['id']}'),
      controller: _fields[raw['id']],
      enabled: !_busy && !_choosing,
      readOnly: raw['type'] == 'choice',
      onTap: raw['type'] == 'choice' ? () => _choose(raw) : null,
      onChanged: (_) => setState(() => _edited = true),
      keyboardType:
          raw['type'] == 'text'
              ? TextInputType.text
              : const TextInputType.numberWithOptions(decimal: true),
      decoration: InputDecoration(
        labelText: raw['label'] as String,
        hintText:
            _needsVpsChoices && _isExternalChoice(raw)
                ? 'Choose ${(raw['label'] as String).toLowerCase()}'
                : null,
        border: const OutlineInputBorder(),
        suffixIcon:
            raw['type'] == 'choice' ? const Icon(Icons.arrow_drop_down) : null,
      ),
    ),
  );

  Future<void> _choose(Map field) async {
    if (_busy || _choosing) return;
    final id = field['id'] as String;
    final source = field['source'] as Map;
    final action = source['action'];
    final access = (source['access'] as Map?)?.cast<String, dynamic>();
    final loadLocal = _remoteSelected ? widget.loadLocalChoices : null;
    var approved = false;
    Future<Map<String, dynamic>> load() async {
      if (action is! String) throw StateError('Choice source is unavailable');
      return loadLocal == null
          ? widget.runWorkspaceAction(action, const {})
          : loadLocal(
            action,
            access ?? const {'version': 2, 'network': []},
            approved,
          );
    }

    Future<Map<String, dynamic>>? options;
    var query = '';
    setState(() => _choosing = true);
    try {
      if (access != null && !_hasAccess(access)) {
        final granted = await _authorize(
          access,
          scope: {
            'version': 2,
            'access': access,
            'description': 'Load ${field['label']} choices',
          },
          forChoice: loadLocal != null,
        );
        if (!granted || !mounted) return;
        approved = true;
      }
      if (!mounted) return;
      final selected = await showDialog<String>(
        context: context,
        builder:
            (context) => StatefulBuilder(
              builder:
                  (context, update) => AlertDialog(
                    title: Text('Choose ${field['label']}'),
                    content: SizedBox(
                      width: 420,
                      height: 400,
                      child: Column(
                        children: [
                          TextField(
                            key: const ValueKey('plugin-choice-search'),
                            autofocus: true,
                            decoration: const InputDecoration(
                              labelText: 'Search',
                              prefixIcon: Icon(Icons.search),
                            ),
                            onChanged:
                                (text) => update(
                                  () => query = text.trim().toUpperCase(),
                                ),
                          ),
                          const SizedBox(height: 12),
                          Expanded(
                            child: FutureBuilder<Map<String, dynamic>>(
                              future: options ??= load(),
                              builder: (context, snapshot) {
                                if (snapshot.connectionState !=
                                    ConnectionState.done) {
                                  return const Center(
                                    child: CircularProgressIndicator(),
                                  );
                                }
                                if (snapshot.hasError) {
                                  return ListView(
                                    children: [
                                      Text(
                                        'Could not load choices: ${snapshot.error}',
                                      ),
                                      TextButton(
                                        onPressed:
                                            () => update(() {
                                              options = null;
                                            }),
                                        child: const Text('Retry'),
                                      ),
                                    ],
                                  );
                                }
                                final hint =
                                    snapshot.data?['message'] as String?;
                                final matches =
                                    (snapshot.data?['options'] as List? ??
                                            const [])
                                        .cast<String>()
                                        .where(
                                          (s) =>
                                              s.toUpperCase().contains(query),
                                        )
                                        .toList();
                                final hasHint = hint != null && hint.isNotEmpty;
                                return ListView.builder(
                                  itemCount:
                                      (hasHint ? 1 : 0) +
                                      (matches.isEmpty ? 1 : matches.length),
                                  itemBuilder: (context, index) {
                                    if (hasHint && index == 0) {
                                      return Padding(
                                        padding: const EdgeInsets.all(12),
                                        child: Text(hint),
                                      );
                                    }
                                    if (matches.isEmpty) {
                                      return const ListTile(
                                        title: Text('No matching choices'),
                                      );
                                    }
                                    final option =
                                        matches[index - (hasHint ? 1 : 0)];
                                    return ListTile(
                                      title: Text(option),
                                      selected: option == _fields[id]!.text,
                                      onTap:
                                          () =>
                                              Navigator.of(context).pop(option),
                                    );
                                  },
                                );
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.of(context).pop(),
                        child: const Text('Cancel'),
                      ),
                    ],
                  ),
            ),
      );
      if (mounted && selected != null && selected != _fields[id]!.text) {
        setState(() {
          _fields[id]!.text = selected;
          if (_needsVpsChoices && _isExternalChoice(field)) {
            _selectedVpsChoices.add(id);
          }
          _edited = true;
          _error = null;
        });
      }
    } catch (error) {
      if (mounted) setState(() => _error = _describeError(error));
    } finally {
      if (mounted) setState(() => _choosing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final view = _view;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final execution = view?['execution'];
    final currentRun = view?['current_vps_run'] as Map<String, dynamic>?;
    final connectionHealth = view?['host_connection']?['health'];
    final assignmentReplaced = connectionHealth == 'replaced';
    final lastObservedAt =
        connectionHealth == 'unavailable'
            ? view?['host_connection']?['last_observed_at_ms'] as int?
            : null;
    final missingVpsChoices = _missingVpsChoices;
    final statusTitle =
        assignmentReplaced
            ? 'Current VPS run'
            : _observationUnavailable
            ? 'Saved workspace'
            : _actionResultVisible
            ? 'Last action result'
            : _error != null
            ? 'Last known status'
            : 'Current status';
    final expiry = execution?['expires_at_ms'];
    final accessExpired =
        execution?['active'] == false &&
        execution?['revoked'] != true &&
        expiry is int &&
        expiry > 0 &&
        expiry <= DateTime.now().millisecondsSinceEpoch;
    final message = _busy ? 'Working…' : view?['message'] as String? ?? '';
    final messageLines = message.split('\n');
    final actions =
        (view?['actions'] as List? ?? const []).cast<Map>().where((action) {
          final host = action['host'];
          return (action['public_access'] == null || !_assignedToVps) &&
              (_supportsExecution ||
                  !const {
                    'workspace.start',
                    'workspace.stop',
                  }.contains(host)) &&
              (!_observationUnavailable ||
                  host == 'workspace.stop' ||
                  (_remoteSelected && host == 'workspace.start'));
        }).toList();
    final declaredStop =
        actions.where((a) => a['host'] == 'workspace.stop').firstOrNull;
    final clearSaved =
        assignmentReplaced ||
        connectionHealth == 'not_started' && _assignedToVps;
    final confirmedStopped =
        _supportsExecution &&
        !_observationUnavailable &&
        !_revocationUnconfirmed &&
        execution?['revoked'] == true &&
        execution?['enabled'] == false &&
        execution?['running'] == false;
    final stopDestination = _assignedToVps ? 'on VPS' : 'on this device';
    final showStop =
        widget.configureExecution != null &&
        !confirmedStopped &&
        (declaredStop != null ||
            _observationUnavailable ||
            _revocationUnconfirmed ||
            execution?['active'] == true);
    if (widget.configureExecution != null) {
      actions.removeWhere((action) => action['host'] == 'workspace.stop');
    }
    final stopControl = OutlinedButton.icon(
      key: ValueKey(
        declaredStop == null
            ? 'workspace-stop-automation'
            : 'plugin-action-${declaredStop['id']}',
      ),
      onPressed: _choosing || _stopping ? null : _stopExecution,
      icon: const Icon(Icons.stop_circle_outlined),
      label: Text(
        clearSaved
            ? 'Clear saved assignment'
            : _stopping
            ? 'Stopping automation…'
            : _revocationUnconfirmed
            ? 'Retry Stop on VPS'
            : view == null
            ? 'Stop automation'
            : 'Stop automation $stopDestination',
      ),
      style: OutlinedButton.styleFrom(foregroundColor: colors.error),
    );
    final startAccess = view?['schedule']?['access'];
    final showNextStartDuration =
        _remoteSelected &&
        _edited &&
        widget.configureExecution != null &&
        startAccess is Map &&
        actions.any((action) => action['host'] == 'workspace.start') &&
        _hasAccess(startAccess.cast<String, dynamic>());
    final fields = (view?['fields'] as List? ?? const []).cast<Map>();
    final confirmedFields =
        (view?['host_connection']?['confirmed_fields'] as List? ?? const [])
            .cast<Map>();
    final showSavedSettings =
        connectionHealth == 'unavailable' && confirmedFields.isNotEmpty;
    final primaryFields = fields.where((f) => f['advanced'] != true).toList();
    final hasAdvanced =
        fields.any((f) => f['advanced'] == true) ||
        (_supportsExecution &&
            widget.connectVps != null &&
            view?['host_connection']?['saved'] == true);
    final showConfiguration =
        primaryFields.isNotEmpty ||
        hasAdvanced ||
        confirmedFields.isNotEmpty && !showSavedSettings;
    final startInConfiguration =
        (primaryFields.isNotEmpty || fields.any(_isExternalChoice)) &&
                widget.configureExecution != null &&
                startAccess is Map
            ? actions.where(_startsWithDraft).singleOrNull
            : null;
    final configureFirst =
        startInConfiguration != null &&
        currentRun?['state'] != 'idle' &&
        !showStop &&
        !_observationUnavailable;
    final statusActions =
        actions
            .where((action) => !identical(action, startInConfiguration))
            .toList();
    final health = switch (connectionHealth) {
      'not_started' => 'No running assignment on this VPS',
      'setup_unconfirmed' => 'No assignment started from this Capsule',
      'running' =>
        confirmedStopped ? 'VPS connected' : 'VPS process is running',
      'detached' => 'Execution authority ended',
      'unavailable' => 'Previous assignment unavailable',
      _ => 'Checking connection',
    };

    Widget panel(String title, List<Widget> children, {IconData? icon}) => Card(
      margin: const EdgeInsets.only(bottom: 20),
      elevation: 0,
      color: colors.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: BorderSide(color: colors.outlineVariant.withValues(alpha: .45)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (icon != null) ...[
                  Icon(icon, size: 20, color: colors.primary),
                  const SizedBox(width: 10),
                ],
                Expanded(
                  child: Text(
                    title,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 18),
            ...children,
          ],
        ),
      ),
    );

    Widget actionButton(Map action, bool primary) {
      final VoidCallback? onPressed =
          action['host'] == 'workspace.stop'
              ? () => _run(action['id'] as String)
              : _busy ||
                  _choosing ||
                  (_checkingStart && action['host'] == 'workspace.start') ||
                  (_startsWithDraft(action) && missingVpsChoices.isNotEmpty)
              ? null
              : () => _run(action['id'] as String);
      final key = ValueKey('plugin-action-${action['id']}');
      final destination =
          action['host'] == 'workspace.start' ? _startDestination : null;
      final label = Text(
        destination == null
            ? action['label'] as String
            : '${action['label']} on $destination',
        textAlign: TextAlign.center,
      );
      return primary
          ? FilledButton(
            key: key,
            onPressed: onPressed,
            style: FilledButton.styleFrom(
              minimumSize: const Size(0, 48),
              padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 14),
            ),
            child: label,
          )
          : OutlinedButton(
            key: key,
            onPressed: onPressed,
            style: OutlinedButton.styleFrom(
              minimumSize: const Size(0, 48),
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
            ),
            child: label,
          );
    }

    Widget currentVpsRunButton() => OutlinedButton(
      key: const ValueKey('workspace-current-vps-run'),
      onPressed: _busy || _choosing ? null : _manageCurrentVpsRun,
      child: Text(assignmentReplaced ? 'View current run' : 'Current VPS run'),
    );

    List<Widget> confirmedSettings() => [
      Text(
        'Last confirmed settings (read only)',
        style: theme.textTheme.labelLarge,
      ),
      const SizedBox(height: 8),
      for (final field in confirmedFields)
        Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Text('${field['label']}: ${field['value']}'),
        ),
      const SizedBox(height: 12),
    ];

    final configurationTitle =
        assignmentReplaced || showSavedSettings
            ? 'New assignment'
            : 'Configuration';
    Widget configuration(
      Map<String, dynamic> view,
    ) => panel(configurationTitle, [
      if (_remoteSelected && startInConfiguration != null) ...[
        Text('Settings for the next Start', style: theme.textTheme.titleSmall),
        const SizedBox(height: 12),
      ],
      if (fields.isEmpty && confirmedFields.isNotEmpty && !showSavedSettings)
        ...confirmedSettings(),
      LayoutBuilder(
        builder: (context, constraints) {
          final columns =
              constraints.maxWidth >= 840
                  ? 3
                  : constraints.maxWidth >= 560
                  ? 2
                  : 1;
          final width = (constraints.maxWidth - (columns - 1) * 16) / columns;
          return Wrap(
            spacing: 16,
            children: [
              for (final field in primaryFields)
                SizedBox(width: width, child: _field(field)),
              if (showNextStartDuration)
                SizedBox(
                  width: width,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 14),
                    child: TextFormField(
                      key: const ValueKey('plugin-next-start-duration'),
                      initialValue: _nextStartHours,
                      enabled: !_busy && !_choosing,
                      autovalidateMode: AutovalidateMode.onUserInteraction,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      decoration: const InputDecoration(
                        labelText: 'Next Start duration (hours)',
                        helperText: 'Leave blank to keep the current expiry.',
                        helperMaxLines: 2,
                        errorMaxLines: 4,
                        border: OutlineInputBorder(),
                      ),
                      validator: (value) {
                        final hours = value?.trim() ?? '';
                        return hours.isNotEmpty &&
                                _permissionDurationMs(hours) == null
                            ? _permissionDurationError
                            : null;
                      },
                      onChanged: (value) => _nextStartHours = value,
                    ),
                  ),
                ),
            ],
          );
        },
      ),
      if (startInConfiguration != null) ...[
        const SizedBox(height: 8),
        actionButton(startInConfiguration, true),
        if (missingVpsChoices.isNotEmpty || _remoteSelected)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              missingVpsChoices.isNotEmpty
                  ? 'Required before Start: ${missingVpsChoices.map((field) => field['label']).join(', ')}.'
                  : 'Start applies these settings on the selected VPS. Previously accepted actions are not undone.',
            ),
          ),
      ],
      if (hasAdvanced)
        ExpansionTile(
          title: const Text('Advanced settings'),
          tilePadding: EdgeInsets.zero,
          childrenPadding: const EdgeInsets.only(top: 8),
          children: [
            for (final field in fields)
              if (field['advanced'] == true) _field(field),
            if (_supportsExecution &&
                widget.connectVps != null &&
                view['host_connection']?['host'] != null)
              TextButton(
                onPressed:
                    _busy || _choosing
                        ? null
                        : () => _connectVps(restoreAccess: true),
                child: const Text('Restore VPS access'),
              ),
            if (_supportsExecution &&
                widget.connectVps != null &&
                view['host_connection']?['host'] != null)
              TextButton(
                onPressed:
                    _busy || _choosing
                        ? null
                        : () => _connectVps(reinstall: true),
                child: const Text('Update VPS runtime'),
              ),
          ],
        ),
    ], icon: Icons.tune_outlined);

    return Scaffold(
      appBar: AppBar(
        title: Text(view?['title']?.toString() ?? 'Plugin'),
        centerTitle: false,
        toolbarHeight: 72,
      ),
      body: SafeArea(
        child: Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [colors.surface, colors.surfaceContainerLowest],
            ),
          ),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1040),
              child: ListView(
                controller: _scroll,
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 32),
                children: [
                  if (_busy)
                    const Padding(
                      padding: EdgeInsets.only(bottom: 16),
                      child: LinearProgressIndicator(),
                    ),
                  if (_startResult case final result?)
                    panel(
                      switch (result) {
                        _StartResult.sending => 'Sending Start to VPS…',
                        _StartResult.checking => 'Start not yet confirmed',
                        _StartResult.confirmed => 'Start confirmed by VPS',
                        _StartResult.rejected => 'Start rejected',
                      },
                      [
                        if (_requested.isNotEmpty)
                          Text(_requested, style: theme.textTheme.titleMedium),
                        if (result == _StartResult.rejected)
                          Text(
                            _startReason!,
                            style: TextStyle(color: colors.error),
                          ),
                        if (result == _StartResult.checking)
                          const Text(
                            'Checking the assignment automatically. Start will not be sent again.',
                          ),
                      ],
                    ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 16),
                      child: Text(
                        _error!,
                        style: TextStyle(color: colors.error),
                      ),
                    ),
                  if (view == null && showStop) stopControl,
                  if ((view == null || _observationUnavailable) && !_busy)
                    OutlinedButton(
                      onPressed: _choosing ? null : () => _run('open'),
                      child: Text(
                        view == null
                            ? 'Retry opening plugin'
                            : assignmentReplaced
                            ? 'Refresh assignment'
                            : 'Retry connection',
                      ),
                    ),
                  if (view == null &&
                      _error != null &&
                      !_busy &&
                      _supportsExecution &&
                      widget.connectVps != null)
                    OutlinedButton(
                      onPressed: _choosing ? null : _connectVps,
                      child: const Text('Connect VPS'),
                    ),
                  if (view == null &&
                      _error != null &&
                      !_busy &&
                      _supportsExecution &&
                      widget.useOnline != null)
                    TextButton(
                      onPressed: _choosing ? null : _useOnline,
                      child: const Text('Recover local access'),
                    ),
                  if (currentRun != null &&
                      currentRun['state'] == 'running') ...[
                    panel('Current status', [
                      if (_observationUnavailable)
                        Text(
                          'Stale data',
                          style: theme.textTheme.titleMedium?.copyWith(
                            color: colors.error,
                          ),
                        ),
                      Text('VPS ${view?['host_connection']?['host'] ?? ''}'),
                      ..._vpsRunFacts(currentRun),
                      if (widget.manageVps != null)
                        OutlinedButton.icon(
                          key: const ValueKey('workspace-stop-vps-run'),
                          onPressed:
                              _busy ||
                                      _choosing ||
                                      _observationUnavailable ||
                                      currentRun['can_stop'] != true
                                  ? null
                                  : _stopExecution,
                          icon: const Icon(Icons.stop_circle_outlined),
                          label: Text(
                            _stopping ? 'Stopping automation…' : 'Stop',
                          ),
                        ),
                      ..._vpsRunDetails(currentRun),
                      if (_observationUnavailable && widget.connectVps != null)
                        TextButton(
                          onPressed:
                              _busy || _choosing
                                  ? null
                                  : () => _connectVps(restoreAccess: true),
                          child: const Text('Restore VPS access'),
                        ),
                    ], icon: Icons.monitor_heart_outlined),
                    if (startInConfiguration != null &&
                        !_observationUnavailable)
                      configuration(view!),
                  ]
                  // Until the pending handoff is observed, a different ID can
                  // still be the old run replying during replacement.
                  else if (view != null &&
                      !(_checkingStart && assignmentReplaced)) ...[
                    if (configureFirst) configuration(view),
                    panel(statusTitle, [
                      if (currentRun != null && currentRun['stale'] != true)
                        const Text('No active VPS run'),
                      if (currentRun?['stale'] == true)
                        TextButton(
                          onPressed:
                              _busy || _choosing ? null : () => _run('open'),
                          child: const Text('Refresh VPS status'),
                        ),
                      if (assignmentReplaced) ...[
                        Text(
                          'Assignment replaced',
                          style: theme.textTheme.titleMedium,
                        ),
                        if (_currentVpsRun case final observation?) ...[
                          const SizedBox(height: 8),
                          ..._vpsRunFacts(observation.run, compact: true),
                          Text(
                            'Last viewed: ${_displayTime(observation.viewedAt)}',
                            style: theme.textTheme.bodySmall,
                          ),
                        ] else
                          const Text(
                            'This Capsule no longer owns the VPS run. View the current run without starting a new one.',
                          ),
                        if (view['host_connection']['saved'] == true &&
                            widget.manageVps != null) ...[
                          const SizedBox(height: 8),
                          currentVpsRunButton(),
                        ],
                        const SizedBox(height: 12),
                      ],
                      if (confirmedStopped)
                        Text(
                          'Automation stopped $stopDestination',
                          style: theme.textTheme.titleMedium,
                        ),
                      if (showStop) stopControl,
                      if (confirmedStopped || showStop && !clearSaved) ...[
                        const SizedBox(height: 6),
                        Text(
                          'Stop revokes automation permission. It does not cancel existing orders or close positions.',
                          style: theme.textTheme.bodySmall,
                        ),
                        const SizedBox(height: 12),
                      ],
                      if (_observationUnavailable && !assignmentReplaced) ...[
                        Text(
                          'Stale data',
                          style: theme.textTheme.titleMedium?.copyWith(
                            color: colors.error,
                          ),
                        ),
                        Text(switch (connectionHealth) {
                          'not_started' =>
                            'No assignment is running here. You can clear the saved assignment.',
                          _ =>
                            'Current VPS status is unavailable. The VPS may continue running while the app is disconnected.',
                        }),
                        if (accessExpired)
                          Text(
                            'Saved permission expired at ${_displayTime(expiry)}.',
                          ),
                        if (lastObservedAt != null)
                          Text(
                            'Last confirmed VPS status: ${_displayTime(lastObservedAt)}',
                            style: theme.textTheme.bodySmall,
                          ),
                        const SizedBox(height: 12),
                        if (showSavedSettings) ...confirmedSettings(),
                      ],
                      if (_revocationUnconfirmed)
                        const Padding(
                          padding: EdgeInsets.only(bottom: 12),
                          child: Text(
                            'Permissions revoked on this device. The VPS has '
                            'not confirmed the stop. Retry Stop on VPS.',
                          ),
                        ),
                      if (_edited &&
                          !assignmentReplaced &&
                          !_waitingForStart) ...[
                        Text(
                          'Changes not applied. The observation below uses the previous settings.',
                          style: TextStyle(color: colors.primary),
                        ),
                        const SizedBox(height: 12),
                      ],
                      if (_supportsExecution &&
                          view['host_connection'] is Map) ...[
                        if (!assignmentReplaced && currentRun == null)
                          Text(
                            switch (view['host_connection']['target']) {
                              'vps' =>
                                _observationUnavailable
                                    ? 'Last known location: VPS ${view['host_connection']['host'] ?? ''}'
                                    : 'Execution location: VPS ${view['host_connection']['host'] ?? ''}',
                              'local' => 'Execution location: This device',
                              _ => 'Execution location unavailable',
                            },
                            style: theme.textTheme.titleMedium?.copyWith(
                              color: colors.primary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        if (view['host_connection']['target'] == 'local' &&
                            currentRun == null) ...[
                          const SizedBox(height: 6),
                          const Text(
                            'Local execution requires this app to stay open.',
                          ),
                        ],
                        if (!assignmentReplaced &&
                            (!_observationUnavailable ||
                                connectionHealth != 'running') &&
                            (view['host_connection']['target'] == 'vps' ||
                                view['host_connection']['host'] != null)) ...[
                          const SizedBox(height: 6),
                          Text(
                            view['host_connection']['target'] == 'vps'
                                ? health
                                : '${_remoteSelected ? 'Next start' : 'Saved VPS'}: VPS ${view['host_connection']['host']}',
                            style: theme.textTheme.bodySmall,
                          ),
                          if (view['host_connection']['target'] != 'vps' &&
                              view['host_connection']['health'] ==
                                  'setup_unconfirmed' &&
                              currentRun == null)
                            Text(health, style: theme.textTheme.bodySmall),
                        ],
                        if (!assignmentReplaced &&
                            view['host_connection']['package_updated'] == true)
                          const Padding(
                            padding: EdgeInsets.only(top: 6),
                            child: Text(
                              'Start applies the installed package to this VPS. '
                              'Status refers to the previous assignment.',
                            ),
                          ),
                        if (widget.connectVps != null) ...[
                          const SizedBox(height: 12),
                          Wrap(
                            spacing: 10,
                            runSpacing: 8,
                            children: [
                              OutlinedButton.icon(
                                key: const ValueKey('workspace-target-local'),
                                onPressed:
                                    _busy ||
                                            _choosing ||
                                            widget.useOnline == null
                                        ? null
                                        : _useOnline,
                                icon: Icon(
                                  _remoteSelected
                                      ? Icons.devices_outlined
                                      : Icons.check_circle_outline,
                                ),
                                label: Text(
                                  _assignedToVps
                                      ? 'Return from VPS'
                                      : 'Use this device',
                                ),
                              ),
                              OutlinedButton.icon(
                                key: const ValueKey('workspace-target-vps'),
                                onPressed:
                                    _busy || _choosing ? null : _connectVps,
                                icon: Icon(
                                  _remoteSelected
                                      ? Icons.check_circle_outline
                                      : Icons.cloud_outlined,
                                ),
                                label: Text(
                                  view['host_connection']['saved'] == true
                                      ? 'Use VPS ${view['host_connection']['host']}'
                                      : 'Connect VPS',
                                ),
                              ),
                              if (!assignmentReplaced &&
                                  view['host_connection']['saved'] == true &&
                                  (currentRun == null ||
                                      currentRun['stale'] == true) &&
                                  widget.manageVps != null)
                                currentVpsRunButton(),
                            ],
                          ),
                        ],
                        const SizedBox(height: 12),
                      ],
                      if (!_observationUnavailable &&
                          _supportsExecution &&
                          execution is Map) ...[
                        Text(
                          '${execution['revoked'] == true
                              ? 'Permissions revoked'
                              : accessExpired
                              ? 'Permissions expired'
                              : execution['active'] == true
                              ? 'Permissions active'
                              : execution['active'] == false
                              ? 'Permissions inactive'
                              : 'Permission status unavailable'}. '
                          '${execution['running'] == true
                              ? 'Automatic cycle enabled.'
                              : execution['running'] == false
                              ? 'Automatic cycle off.'
                              : 'Workflow status unavailable.'}'
                          '${accessExpired
                              ? ' Expired at ${_displayTime(expiry)}.'
                              : execution['active'] != true
                              ? ''
                              : execution['expires_at_ms'] == null
                              ? ' Until you revoke access.'
                              : ' Until ${_displayTime(execution['expires_at_ms'] as int)}.'}'
                          '${execution['last_checked_at_ms'] == null ? '' : '\nLast completed cycle: ${_displayTime(execution['last_checked_at_ms'] as int)}'}'
                          '${execution['last_error'] == null ? '' : '\n${execution['last_error']}'}',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color:
                                accessExpired
                                    ? colors.error
                                    : colors.onSurfaceVariant,
                            height: 1.5,
                          ),
                        ),
                      ],
                      if (statusActions.isNotEmpty) ...[
                        const SizedBox(height: 22),
                        Wrap(
                          spacing: 10,
                          runSpacing: 10,
                          children: [
                            for (var i = 0; i < statusActions.length; i++)
                              actionButton(statusActions[i], i == 0),
                            if (_actionResultVisible &&
                                !_observationUnavailable &&
                                execution?['running'] == true &&
                                !actions.any((a) => a['id'] == 'open'))
                              OutlinedButton(
                                onPressed:
                                    _busy || _choosing
                                        ? null
                                        : () => _run('open'),
                                child: const Text('Refresh status'),
                              ),
                          ],
                        ),
                        if (_remoteSelected &&
                            statusActions.any(
                              (a) => a['host'] == 'workspace.start',
                            )) ...[
                          const SizedBox(height: 14),
                          const Text(
                            'Start replaces the VPS runner with this package. Already accepted service actions remain in effect.',
                          ),
                        ],
                      ],
                      if (!_observationUnavailable &&
                          _supportsExecution &&
                          execution is Map) ...[
                        if (execution['last_result'] is String &&
                            (execution['last_result'] as String)
                                .isNotEmpty) ...[
                          const SizedBox(height: 8),
                          Text(
                            'Last cycle result',
                            style: theme.textTheme.labelLarge,
                          ),
                          if ((execution['last_result'] as String).contains(
                            '\n',
                          ))
                            ExpansionTile(
                              tilePadding: EdgeInsets.zero,
                              title: Text(
                                (execution['last_result'] as String)
                                    .split('\n')
                                    .first,
                              ),
                              children: [
                                SelectableText(
                                  execution['last_result'] as String,
                                ),
                              ],
                            )
                          else
                            SelectableText(execution['last_result'] as String),
                        ],
                        if (_assignedToVps &&
                            execution['running'] == true &&
                            execution['last_checked_at_ms'] == null &&
                            execution['last_result'] == null)
                          const Text('No completed cycle reported by the VPS.'),
                      ],
                      const SizedBox(height: 16),
                      if (!assignmentReplaced &&
                          view['summary'] is String &&
                          (view['summary'] as String).isNotEmpty) ...[
                        SelectableText(
                          view['summary'] as String,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: colors.onSurfaceVariant,
                            height: 1.5,
                          ),
                        ),
                        const SizedBox(height: 18),
                      ],
                      if (!_observationUnavailable || _busy) ...[
                        SelectableText(
                          messageLines.first,
                          style: theme.textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.w500,
                            height: 1.3,
                          ),
                        ),
                        if (messageLines.length > 1) ...[
                          const SizedBox(height: 12),
                          SelectableText(
                            messageLines.skip(1).join('\n'),
                            style: theme.textTheme.bodyMedium?.copyWith(
                              height: 1.6,
                            ),
                          ),
                        ],
                      ],
                    ], icon: Icons.insights_outlined),
                    if (showConfiguration && !configureFirst)
                      configuration(view),
                    if (view['access'] is Map &&
                        widget.configureExecution != null)
                      panel('Access and execution', [
                        Wrap(
                          spacing: 10,
                          runSpacing: 10,
                          children: [
                            if (view['access'] is Map &&
                                widget.configureExecution != null)
                              OutlinedButton(
                                onPressed:
                                    _busy || _choosing
                                        ? null
                                        : () async {
                                          setState(() => _choosing = true);
                                          try {
                                            await _authorize(
                                              Map<String, dynamic>.from(
                                                view['access'] as Map,
                                              ),
                                            );
                                          } catch (error) {
                                            if (mounted) {
                                              setState(() => _error = '$error');
                                            }
                                          } finally {
                                            if (mounted) {
                                              setState(() => _choosing = false);
                                            }
                                          }
                                        },
                                child: const Text('Plugin permissions'),
                              ),
                          ],
                        ),
                      ], icon: Icons.shield_outlined),
                    if ((lastObservedAt != null ||
                            !_edited && !_observationUnavailable) &&
                        ((view['rows'] as List).isNotEmpty ||
                            (view['details'] as String).isNotEmpty))
                      Card(
                        key: const ValueKey('plugin-calculation-panel'),
                        margin: EdgeInsets.zero,
                        elevation: 0,
                        color: colors.surfaceContainerLow,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(24),
                          side: BorderSide(
                            color: colors.outlineVariant.withValues(alpha: .45),
                          ),
                        ),
                        child: ExpansionTile(
                          key: const ValueKey('plugin-calculation-details'),
                          tilePadding: const EdgeInsets.symmetric(
                            horizontal: 24,
                            vertical: 8,
                          ),
                          title: Text(
                            view['details_title'] as String? ??
                                'Calculation details',
                          ),
                          children: [
                            if ((view['rows'] as List).isNotEmpty)
                              SingleChildScrollView(
                                scrollDirection: Axis.horizontal,
                                child: DataTable(
                                  columns: [
                                    for (final column
                                        in view['columns'] as List)
                                      DataColumn(label: Text(column as String)),
                                  ],
                                  rows: [
                                    for (final row in view['rows'] as List)
                                      DataRow(
                                        cells: [
                                          for (final cell in row as List)
                                            DataCell(
                                              SelectableText(cell as String),
                                            ),
                                        ],
                                      ),
                                  ],
                                ),
                              ),
                            if ((view['details'] as String).isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.all(24),
                                child: SelectableText(
                                  view['details'] as String,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    height: 1.5,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
