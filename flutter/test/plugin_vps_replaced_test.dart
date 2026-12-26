import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hivra_app/screens/plugin_workspace_screen.dart';
import 'package:hivra_app/services/plugin_workspace_remote_service.dart';

const _access = {
  'version': 2,
  'network': [
    {
      'origin': 'https://market.invalid',
      'methods': ['GET'],
    },
  ],
};

Map<String, dynamic> _view({
  String health = 'replaced',
  int port = 22,
  bool updated = false,
  bool hasAccess = true,
  bool hasSavedStart = false,
}) => {
  'title': 'Jack Ventura',
  'summary': 'THETA-USDT / 5m / 1 USDT',
  'message': 'Last retained cycle',
  'details': '',
  'columns': [],
  'rows': [],
  'fields': [
    {
      'id': 'symbol',
      'label': 'Instrument',
      'type': 'choice',
      'source': {'action': 'instruments', 'access': _access},
      'value': 'THETA-USDT',
    },
    {
      'id': 'period',
      'label': 'Timeframe',
      'type': 'choice',
      'source': {'action': 'timeframes'},
      'value': '5m',
    },
    {'id': 'margin', 'label': 'Margin', 'type': 'number', 'value': 1},
  ],
  'actions': [
    {'id': 'start', 'label': 'Start Jack', 'host': 'workspace.start'},
    if (hasSavedStart)
      {
        'id': 'start_saved',
        'label': 'Start saved configuration',
        'host': 'workspace.start',
        'settings': false,
      },
  ],
  'schedule': {
    'version': 2,
    'action': 'run',
    'interval_seconds': 60,
    'access': _access,
  },
  'execution': {
    'active': hasAccess,
    'enabled': hasAccess,
    'running': health == 'running',
    'revision': 6,
    'access': _access,
  },
  'host_connection': {
    'target': health == 'setup_unconfirmed' ? 'local' : 'vps',
    'selected': true,
    'health': health,
    'host': 'runner.invalid',
    'port': port,
    'saved': true,
    if (updated) 'package_updated': true,
  },
};

final _symbol = find.byKey(const ValueKey('plugin-field-symbol'));
final _period = find.byKey(const ValueKey('plugin-field-period'));
final _margin = find.byKey(const ValueKey('plugin-field-margin'));
final _start = find.byKey(const ValueKey('plugin-action-start'));

Future<void> _show(WidgetTester tester, Finder finder) async {
  if (finder.evaluate().isEmpty) {
    final list = find.byType(Scrollable).first;
    tester.state<ScrollableState>(list).position.jumpTo(0);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(finder, 180, scrollable: list);
  }
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
}

Future<void> _press(WidgetTester tester, Finder finder) async {
  await _show(tester, finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

String _value(WidgetTester tester, Finder field) =>
    tester.widget<TextField>(field).controller!.text;

Future<void> _chooseSymbol(WidgetTester tester) async {
  await _press(tester, _symbol);
  final allow = find.byKey(const ValueKey('plugin-confirm-permissions'));
  if (allow.evaluate().isNotEmpty) {
    await tester.tap(allow);
    await tester.pumpAndSettle();
  }
  await tester.tap(find.widgetWithText(ListTile, 'LINK-USDT'));
  await tester.pumpAndSettle();
}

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
  for (final (device, size) in [
    ('phone', const Size(393, 820)),
    ('desktop', const Size(1180, 900)),
  ]) {
    testWidgets(
      'replaced VPS run is read-only and separate from Start ($device)',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final reads = <VpsRunOperation>[];
        final starts = <Map<String, dynamic>>[];
        final hasAccess = device == 'phone';
        var port = 22;
        Widget screen() => MaterialApp(
          home: PluginWorkspaceScreen(
            capabilities: const ['workspace.schedule'],
            runWorkspaceAction: (action, settings) async {
              expectSync(action, 'open');
              expectSync(settings, isEmpty);
              return _view(port: port, hasAccess: hasAccess);
            },
            manageVps: (password, operation, _) async {
              expectSync(password, 'isolated-owner');
              reads.add(operation);
              return {
                'state': 'running',
                'summary': 'REDSTONE-USDT / 15m / 1 USDT',
                'last_checked_at_ms': 1797446760000,
              };
            },
            loadLocalChoices: (action, access, approved) async {
              expectSync(action, 'instruments');
              expectSync(approved, !hasAccess);
              return {
                'options': ['THETA-USDT', 'LINK-USDT'],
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
              expectSync(enabled, isTrue);
              expectSync(revoke, isFalse);
              expectSync(approvedScope?['start_action'], 'start');
              expectSync(ownerPassword, 'test-owner-only');
              starts.add(Map.of(settings));
              return _view(health: 'running', port: port);
            },
          ),
        );
        await tester.pumpWidget(screen());
        await tester.pumpAndSettle();
        expect(find.text('Current VPS run'), findsOneWidget);
        expect(find.textContaining('THETA-USDT'), findsNothing);
        await _press(
          tester,
          find.byKey(const ValueKey('workspace-current-vps-run')),
        );
        await tester.tap(find.text('Owner access'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('vps-current-run-password')),
          'isolated-owner',
        );
        await tester.pump();
        await tester.tap(find.text('Show run'));
        await tester.pumpAndSettle();
        expect(find.text('REDSTONE-USDT / 15m / 1 USDT'), findsOneWidget);
        await tester.tap(find.text('Close'));
        await tester.pumpAndSettle();
        expect(find.text('REDSTONE-USDT / 15m / 1 USDT'), findsOneWidget);
        expect(find.textContaining('Last viewed:'), findsOneWidget);
        expect(reads, [VpsRunOperation.view]);

        await _show(tester, _start);
        expect(find.text('New assignment'), findsOneWidget);
        expect(_value(tester, _symbol), isEmpty);
        expect(_value(tester, _period), '5m');
        expect(tester.widget<FilledButton>(_start).onPressed, isNull);
        expect(starts, isEmpty);
        await _chooseSymbol(tester);
        await _press(tester, find.text('Refresh assignment'));
        await _show(tester, _symbol);
        expect(_value(tester, _symbol), 'LINK-USDT');

        // Reusing the screen for a different endpoint must clear both panes.
        port = 2222;
        await _press(tester, find.text('Refresh assignment'));
        expect(find.textContaining('REDSTONE-USDT'), findsNothing);
        await _show(tester, _start);
        expect(_value(tester, _symbol), isEmpty);
        expect(tester.widget<FilledButton>(_start).onPressed, isNull);

        await _chooseSymbol(tester);
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(screen());
        await tester.pumpAndSettle();
        await _show(tester, _start);
        expect(_value(tester, _symbol), isEmpty);
        expect(tester.widget<FilledButton>(_start).onPressed, isNull);

        await _chooseSymbol(tester);
        await _press(tester, _start);
        expect(starts, isEmpty);
        await _approveOwnerStart(tester);
        expect(starts, [
          {'symbol': 'LINK-USDT', 'period': '5m', 'margin': 1.0},
        ]);
        expect(reads, [VpsRunOperation.view]);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgets('a VPS Start that does not submit settings keeps the draft', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1180, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final savedStart = find.byKey(const ValueKey('plugin-action-start_saved'));
    final starts = <Map<String, dynamic>>[];
    await tester.pumpWidget(
      MaterialApp(
        home: PluginWorkspaceScreen(
          capabilities: const ['workspace.schedule'],
          runWorkspaceAction: (_, _) async => _view(hasSavedStart: true),
          loadLocalChoices:
              (_, _, _) async => {
                'options': ['THETA-USDT', 'LINK-USDT'],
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
            expectSync(approvedScope?['start_action'], 'start_saved');
            starts.add(Map.of(settings));
            return _view(health: 'running', hasSavedStart: true);
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _show(tester, _start);
    expect(tester.widget<FilledButton>(_start).onPressed, isNull);
    await _show(tester, savedStart);
    expect(tester.widget<FilledButton>(savedStart).onPressed, isNotNull);

    await _chooseSymbol(tester);
    await _show(tester, _margin);
    await tester.enterText(_margin, '4');
    await _press(tester, savedStart);
    expect(starts, [isEmpty]);
    await _show(tester, _symbol);
    expect(_value(tester, _symbol), 'LINK-USDT');
    await _show(tester, _margin);
    expect(_value(tester, _margin), '4');
  });

  for (final transportError in [false, true]) {
    testWidgets(
      'replacement discards the old ticker with another field edited (transport error: $transportError)',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1180, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        var health = 'running';
        var failObservation = false;
        var clears = 0;
        Widget screen() => MaterialApp(
          home: PluginWorkspaceScreen(
            capabilities: const ['workspace.schedule'],
            runWorkspaceAction: (action, _) async {
              expectSync(action, 'open');
              return _view(health: health);
            },
            readWorkspaceStatus: () async {
              if (failObservation) throw StateError('Test transport failure');
              return _view(health: health);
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
              expectSync(enabled, isFalse);
              expectSync(revoke, isTrue);
              expectSync(settings, isEmpty);
              clears++;
              health = 'setup_unconfirmed';
              return _view(health: health);
            },
          ),
        );
        await tester.pumpWidget(screen());
        await tester.pumpAndSettle();
        await _show(tester, _margin);
        expect(_value(tester, _symbol), 'THETA-USDT');
        await tester.enterText(_margin, '3');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        if (transportError) {
          failObservation = true;
          await tester.pump(const Duration(seconds: 15));
          await tester.pumpAndSettle();
          await _show(tester, _start);
          expect(_value(tester, _symbol), isEmpty);
          expect(tester.widget<FilledButton>(_start).onPressed, isNull);
          failObservation = false;
          health = 'replaced';
          await _press(tester, find.text('Retry connection'));
        } else {
          health = 'replaced';
          await tester.pump(const Duration(seconds: 15));
          await tester.pumpAndSettle();
        }
        await _show(tester, _start);
        expect(_value(tester, _symbol), isEmpty);
        expect(_value(tester, _margin), '3');
        expect(tester.widget<FilledButton>(_start).onPressed, isNull);

        await _press(tester, find.text('Clear saved assignment'));
        expect(clears, 1);
        await _show(tester, _start);
        expect(_value(tester, _symbol), isEmpty);
        expect(tester.widget<FilledButton>(_start).onPressed, isNull);
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(screen());
        await tester.pumpAndSettle();
        await _show(tester, _start);
        expect(_value(tester, _symbol), isEmpty);
        expect(tester.widget<FilledButton>(_start).onPressed, isNull);
      },
    );
  }

  testWidgets('cached settings from a previous package cannot arm Start', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: PluginWorkspaceScreen(
          capabilities: const ['workspace.schedule'],
          runWorkspaceAction:
              (_, _) async => _view(health: 'running', updated: true),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _show(tester, _symbol);
    expect(_value(tester, _symbol), isEmpty);
    await _show(tester, _start);
    expect(tester.widget<FilledButton>(_start).onPressed, isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
