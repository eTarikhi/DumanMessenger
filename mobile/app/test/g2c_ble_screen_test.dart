import 'dart:async';
import 'dart:typed_data';

import 'package:duman_messenger/ble/g2c_ble_bridge.dart';
import 'package:duman_messenger/ble/g2c_ble_status.dart';
import 'package:duman_messenger/ble/g2c_frame_channel.dart';
import 'package:duman_messenger/link/g2d_link_session.dart';
import 'package:duman_messenger/screens/g2c_ble_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'renders all G2-C test sections for empty candidates and unknown BLE status',
    (tester) async {
      final api = _FakeG2cBleApi(
        G2cBleStatus.unavailable(
          G2cLinkState.unsupported,
          'unsupported_platform',
        ),
      );
      addTearDown(api.close);

      await tester.pumpWidget(
        MaterialApp(home: G2cBleScreen(bridge: api)),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('G2-C BLE — TEST ONLY'), findsOneWidget);
      expect(find.textContaining('TEST ONLY. A BLE connection'), findsOneWidget);
      expect(find.text('Capability and permissions'), findsOneWidget);
      expect(find.text('Discovery'), findsOneWidget);
      expect(find.text('Connection and GATT server'), findsOneWidget);
      expect(find.text('Test frame (unauthenticated)'), findsOneWidget);
      expect(find.text('No candidates currently discovered.'), findsOneWidget);
      expect(find.text('Unknown'), findsWidgets);
      expect(_text(tester, const Key('g2c-transport-outcome')),
          'No send or receive yet');
      expect(_text(tester, const Key('g2c-received-count')), '0');
      expect(api.operations, isEmpty);
    },
  );

  testWidgets('keeps send disabled without any ready transport', (tester) async {
    final api = _FakeG2cBleApi(_status());
    addTearDown(api.close);

    await tester.pumpWidget(MaterialApp(home: G2cBleScreen(bridge: api)));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(_sendButton(tester).onPressed, isNull);
  });

  testWidgets('enables client sending only for a ready central GATT link',
      (tester) async {
    final api = _FakeG2cBleApi(
      _status(
        state: G2cLinkState.connectedUnauthenticated,
        activeRole: 'client',
      ),
    );
    addTearDown(api.close);

    await tester.pumpWidget(MaterialApp(home: G2cBleScreen(bridge: api)));
    await tester.pumpAndSettle();
    expect(_sendButton(tester).onPressed, isNull);

    api.publish(
      _status(state: G2cLinkState.serviceReady, activeRole: 'client'),
    );
    await tester.pumpAndSettle();
    expect(_sendButton(tester).onPressed, isNotNull);
  });

  testWidgets('requires a connected and subscribed client for server sending',
      (tester) async {
    final api = _FakeG2cBleApi(
      _status(
        serverRunning: true,
        activeRole: 'server',
        serverClientConnected: false,
      ),
    );
    addTearDown(api.close);

    await tester.pumpWidget(MaterialApp(home: G2cBleScreen(bridge: api)));
    await tester.pumpAndSettle();
    expect(_sendButton(tester).onPressed, isNull);

    api.publish(
      _status(
        state: G2cLinkState.connectedUnauthenticated,
        serverRunning: true,
        activeRole: 'server',
        serverClientConnected: true,
        serverSubscriptionReady: false,
      ),
    );
    await tester.pumpAndSettle();
    expect(_sendButton(tester).onPressed, isNull);

    api.publish(
      _status(
        state: G2cLinkState.serviceReady,
        serverRunning: true,
        activeRole: 'server',
        serverClientConnected: true,
        serverSubscriptionReady: true,
      ),
    );
    await tester.pumpAndSettle();
    expect(_sendButton(tester).onPressed, isNotNull);

    await tester.ensureVisible(find.byKey(const Key('g2c-send-test-frame')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('g2c-send-test-frame')));
    await tester.pumpAndSettle();
    expect(api.sendCount, 1);
  });

  testWidgets('shows queued transport separately from an actually received frame',
      (tester) async {
    final api = _FakeG2cBleApi(
      _status(state: G2cLinkState.serviceReady, activeRole: 'client'),
    );
    api.sendResult = _status(
      state: G2cLinkState.serviceReady,
      activeRole: 'client',
      transportOutcome: G2cTransportOutcome.queued,
      transportOutcomeDetail: 'queued_for_transmission',
    );
    addTearDown(api.close);

    await tester.pumpWidget(MaterialApp(home: G2cBleScreen(bridge: api)));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.byKey(const Key('g2c-send-test-frame')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('g2c-send-test-frame')));
    await tester.pumpAndSettle();

    expect(
      _text(tester, const Key('g2c-transport-outcome')),
      'Queued for transmission — delivery not confirmed',
    );
    expect(find.textContaining('Queued for transmission only'), findsOneWidget);
    expect(find.textContaining('transport evidence only'), findsNothing);
    expect(_text(tester, const Key('g2c-received-count')), '0');

    api.publish(
      _status(
        state: G2cLinkState.serviceReady,
        activeRole: 'client',
        transportOutcome: G2cTransportOutcome.received,
        receivedFrameCount: 2,
        lastReceivedFrame: const G2cReceivedFrame(
          role: 'client',
          type: 1,
          payloadBytes: 5,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(_text(tester, const Key('g2c-transport-outcome')), 'Remote frame received');
    expect(_text(tester, const Key('g2c-received-count')), '2');
    // Privacy: no payload representation ever reaches the widget tree.
    expect(
      _text(tester, const Key('g2c-received-preview')),
      contains('Not displayed'),
    );
    expect(find.textContaining('68656c6c6f'), findsNothing);
    expect(find.textContaining('transport evidence only'), findsOneWidget);
    expect(find.text('GATT client (central)'), findsWidgets);
  });

  testWidgets('shows a malformed frame diagnostic without a layout exception',
      (tester) async {
    final api = _FakeG2cBleApi(
      _status(
        state: G2cLinkState.protocolError,
        errorCode: 'protocol_error',
        activeRole: 'server',
        serverRunning: true,
        transportOutcome: G2cTransportOutcome.malformedFrame,
        transportOutcomeDetail: 'invalid_fragment_header',
      ),
    );
    addTearDown(api.close);

    await tester.pumpWidget(MaterialApp(home: G2cBleScreen(bridge: api)));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(_text(tester, const Key('g2c-transport-outcome')),
        'Malformed frame rejected');
    expect(find.text('Outcome detail'), findsOneWidget);
    expect(find.text('invalid_fragment_header'), findsOneWidget);
    expect(find.text('Error: protocol_error'), findsOneWidget);
    expect(_sendButton(tester).onPressed, isNull);
  });

  testWidgets('distinguishes transport unavailable from disconnected',
      (tester) async {
    final api = _FakeG2cBleApi(
      _status(
        transportOutcome: G2cTransportOutcome.transportUnavailable,
        transportOutcomeDetail: 'transport_unavailable',
      ),
    );
    addTearDown(api.close);

    await tester.pumpWidget(MaterialApp(home: G2cBleScreen(bridge: api)));
    await tester.pumpAndSettle();
    expect(_text(tester, const Key('g2c-transport-outcome')),
        'Transport unavailable — nothing sent');

    api.publish(
      _status(
        serverRunning: true,
        activeRole: 'server',
        transportOutcome: G2cTransportOutcome.disconnected,
      ),
    );
    await tester.pumpAndSettle();
    expect(_text(tester, const Key('g2c-transport-outcome')),
        'Disconnected — nothing sent');
    expect(find.text('None'), findsWidgets);
  });

  testWidgets('disables sending after the GATT client disconnects',
      (tester) async {
    final api = _FakeG2cBleApi(
      _status(
        state: G2cLinkState.serviceReady,
        serverRunning: true,
        activeRole: 'server',
        serverClientConnected: true,
        serverSubscriptionReady: true,
        transportOutcome: G2cTransportOutcome.received,
        receivedFrameCount: 1,
        lastReceivedFrame: const G2cReceivedFrame(
          role: 'server',
          type: 1,
          payloadBytes: 2,
        ),
      ),
    );
    addTearDown(api.close);

    await tester.pumpWidget(MaterialApp(home: G2cBleScreen(bridge: api)));
    await tester.pumpAndSettle();
    expect(_sendButton(tester).onPressed, isNotNull);
    expect(find.text('Connected — unauthenticated'), findsOneWidget);

    api.publish(
      _status(
        state: G2cLinkState.disconnected,
        serverRunning: false,
        transportOutcome: G2cTransportOutcome.disconnected,
        transportOutcomeDetail: 'explicit_disconnect',
        receivedFrameCount: 1,
        lastReceivedFrame: const G2cReceivedFrame(
          role: 'server',
          type: 1,
          payloadBytes: 2,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(_sendButton(tester).onPressed, isNull);
    // Both the GATT server row and the idle discovery row read "Stopped".
    expect(find.text('Stopped'), findsWidgets);
    expect(find.text('Not ready'), findsOneWidget);
    expect(find.text('Disconnected — nothing sent'), findsOneWidget);
    // Disconnect clears connection and subscription state on this device.
    expect(_text(tester, const Key('g2c-server-client')), 'None');
    expect(find.text('GATT service ready — unauthenticated'), findsNothing);
    // Reception evidence is historical and is not erased by a later disconnect.
    expect(_text(tester, const Key('g2c-received-count')), '1');
  });

  testWidgets('does not offer the server role when no BLE advertiser exists',
      (tester) async {
    final api = _FakeG2cBleApi(_status(advertiserAvailable: false));
    addTearDown(api.close);

    await tester.pumpWidget(MaterialApp(home: G2cBleScreen(bridge: api)));
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, 'Start server'))
          .onPressed,
      isNull,
    );
    expect(
      find.text('Server role unavailable: no BLE advertiser on this device.'),
      findsOneWidget,
    );
    expect(
      find.textContaining('does not expose a BLE advertiser'),
      findsOneWidget,
    );
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Start discovery'),
          )
          .onPressed,
      isNotNull,
    );
  });

  testWidgets('retains the server role when no BLE scanner exists',
      (tester) async {
    final api = _FakeG2cBleApi(_status(scannerAvailable: false));
    addTearDown(api.close);

    await tester.pumpWidget(MaterialApp(home: G2cBleScreen(bridge: api)));
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Start discovery'),
          )
          .onPressed,
      isNull,
    );
    expect(
      find.textContaining('does not expose a BLE scanner'),
      findsOneWidget,
    );
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, 'Start server'))
          .onPressed,
      isNotNull,
    );
  });
  testWidgets('scanning and discovered candidates do not imply a connection',
      (tester) async {
    final api = _FakeG2cBleApi(
      _status(
        discoveryState: G2cDiscoveryState.results,
        discoveredPeerIds: const <String>['candidate-1'],
        diagnostics: const <G2cDiagnosticEvent>[
          G2cDiagnosticEvent(sequence: 1, code: 'scan_requested'),
          G2cDiagnosticEvent(sequence: 2, code: 'scan_candidates', detail: 'count=1'),
        ],
      ),
    );
    addTearDown(api.close);

    await tester.pumpWidget(MaterialApp(home: G2cBleScreen(bridge: api)));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('Temporary candidate 1'), findsOneWidget);
    expect(find.text('Disconnected'), findsWidgets);
    expect(find.text('No transport events yet.'), findsNothing);
    expect(find.text('#2'), findsOneWidget);
    expect(_sendButton(tester).onPressed, isNull);
  });

  testWidgets('a connection attempt does not imply service readiness',
      (tester) async {
    final api = _FakeG2cBleApi(
      _status(state: G2cLinkState.connecting, activeRole: 'client'),
    );
    addTearDown(api.close);

    await tester.pumpWidget(MaterialApp(home: G2cBleScreen(bridge: api)));
    await tester.pumpAndSettle();
    expect(_sendButton(tester).onPressed, isNull);

    api.publish(
      _status(
        state: G2cLinkState.connectedUnauthenticated,
        activeRole: 'client',
      ),
    );
    await tester.pumpAndSettle();
    expect(_sendButton(tester).onPressed, isNull);
    expect(find.text('Connected — unauthenticated'), findsOneWidget);
    expect(find.text('GATT service ready — unauthenticated'), findsNothing);

    api.publish(
      _status(state: G2cLinkState.serviceReady, activeRole: 'client'),
    );
    await tester.pumpAndSettle();
    expect(_sendButton(tester).onPressed, isNotNull);
  });

  testWidgets('failed service discovery never produces a ready state',
      (tester) async {
    final api = _FakeG2cBleApi(
      _status(
        state: G2cLinkState.protocolError,
        errorCode: 'service_discovery_failed',
        activeRole: 'client',
        diagnostics: const <G2cDiagnosticEvent>[
          G2cDiagnosticEvent(sequence: 1, code: 'client_connect_attempt'),
          G2cDiagnosticEvent(
            sequence: 2,
            code: 'client_service_discovery_result',
            detail: 'status=129',
          ),
        ],
      ),
    );
    addTearDown(api.close);

    await tester.pumpWidget(MaterialApp(home: G2cBleScreen(bridge: api)));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('Error: service_discovery_failed'), findsOneWidget);
    expect(
      _text(tester, const Key('g2c-last-transition')),
      'client_service_discovery_result (status=129)',
    );
    expect(find.text('#2'), findsOneWidget);
    expect(_sendButton(tester).onPressed, isNull);
    expect(find.text('GATT service ready — unauthenticated'), findsNothing);
  });

  testWidgets('server client state follows the server callback only',
      (tester) async {
    final api = _FakeG2cBleApi(
      _status(serverRunning: true, activeRole: 'server'),
    );
    addTearDown(api.close);

    await tester.pumpWidget(MaterialApp(home: G2cBleScreen(bridge: api)));
    await tester.pumpAndSettle();
    expect(find.text('Server client'), findsOneWidget);
    expect(find.text('None'), findsWidgets);
    expect(_sendButton(tester).onPressed, isNull);

    api.publish(
      _status(
        state: G2cLinkState.connectedUnauthenticated,
        serverRunning: true,
        activeRole: 'server',
        serverClientConnected: true,
        diagnostics: const <G2cDiagnosticEvent>[
          G2cDiagnosticEvent(
            sequence: 1,
            code: 'server_connection_callback',
            detail: 'status=0,state=3',
          ),
          G2cDiagnosticEvent(sequence: 2, code: 'server_client_connected'),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(
      _text(tester, const Key('g2c-server-client')),
      'Connected — unauthenticated',
    );
    expect(
      _text(tester, const Key('g2c-last-transition')),
      'server_client_connected',
    );
    // Connected but not subscribed: sending must stay disabled.
    expect(_sendButton(tester).onPressed, isNull);
  });


  testWidgets('a central-only device connects without advertiser capability',
      (tester) async {
    final api = _FakeG2cBleApi(
      _status(
        state: G2cLinkState.serviceReady,
        activeRole: 'client',
        advertiserAvailable: false,
        scannerAvailable: true,
      ),
    );
    addTearDown(api.close);

    await tester.pumpWidget(MaterialApp(home: G2cBleScreen(bridge: api)));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('GATT service ready — unauthenticated'), findsOneWidget);
    expect(_sendButton(tester).onPressed, isNotNull);
    // The missing peripheral role is informational and must not read as a link error.
    expect(
      find.text('Server role unavailable: no BLE advertiser on this device.'),
      findsOneWidget,
    );
    expect(find.textContaining('Error: advertiser'), findsNothing);
    expect(find.textContaining('Error: advertiser_unavailable'), findsNothing);
  });


  testWidgets('refresh status asks Android to revalidate the current session',
      (tester) async {
    final api = _FakeG2cBleApi(
      _status(state: G2cLinkState.serviceReady, activeRole: 'client'),
    );
    addTearDown(api.close);
    // The G2-C form is much taller than the default 800x600 test surface, so the
    // revalidation control sits below the fold and a tap would land outside the
    // viewport clip. A taller surface lays the whole form out; `ensureVisible` plus
    // explicit pumps below then guarantee a real, hit-testable tap target.
    await tester.binding.setSurfaceSize(const Size(1000, 2400));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(MaterialApp(home: G2cBleScreen(bridge: api)));
    await tester.pumpAndSettle();
    expect(api.refreshCount, 1);

    api.publish(_status(transportOutcome: G2cTransportOutcome.disconnected));
    // Apply the pushed status before measuring or scrolling the form.
    await tester.pumpAndSettle();

    final refresh = find.byKey(const Key('g2c-refresh-status'));
    await tester.ensureVisible(refresh);
    await tester.pumpAndSettle();
    expect(refresh.hitTestable(), findsOneWidget);

    await tester.tap(refresh);
    await tester.pumpAndSettle();

    expect(api.refreshCount, 2);
    expect(find.text('Disconnected — nothing sent'), findsOneWidget);
    expect(_sendButton(tester).onPressed, isNull);
  });

  testWidgets('the local link session starts idle and explicitly unauthenticated',
      (tester) async {
    final api = _FakeG2cBleApi(_status());
    addTearDown(api.close);

    await tester.pumpWidget(MaterialApp(home: G2cBleScreen(bridge: api)));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('Link session (local, Dart-owned)'), findsOneWidget);
    expect(find.text('NOT AUTHENTICATED — NOT ENCRYPTED'), findsOneWidget);
    expect(
      _text(tester, const Key('g2c-session-state')),
      'Idle — no local session',
    );
    expect(_text(tester, const Key('g2c-session-id')), 'None');
    expect(_text(tester, const Key('g2c-session-received')), '0');
    expect(_text(tester, const Key('g2c-session-sent')), '0');
    // The pre-existing honest rows are unchanged.
    expect(find.text('No — protocol not implemented'), findsOneWidget);
    expect(find.text('No — trust ceremony/storage not implemented'), findsOneWidget);
    expect(find.text('Authenticated: Yes'), findsNothing);
    expect(find.textContaining('Authenticated — Yes'), findsNothing);
  });

  testWidgets('received frames advance the local session counters', (tester) async {
    final api = _FakeG2cBleApi(
      _status(state: G2cLinkState.connecting, activeRole: 'client'),
    );
    addTearDown(api.close);

    await tester.pumpWidget(MaterialApp(home: G2cBleScreen(bridge: api)));
    await tester.pumpAndSettle();
    expect(_text(tester, const Key('g2c-session-state')),
        'Connecting — unauthenticated');

    api.publish(_status(
      state: G2cLinkState.connectedUnauthenticated,
      activeRole: 'client',
    ));
    await tester.pumpAndSettle();
    expect(_text(tester, const Key('g2c-session-state')), 'Link up — unauthenticated');

    api.publish(_status(state: G2cLinkState.serviceReady, activeRole: 'client'));
    await tester.pumpAndSettle();
    expect(_text(tester, const Key('g2c-session-state')),
        'Service ready — unauthenticated');
    final id = _text(tester, const Key('g2c-session-id'));
    expect(RegExp(r'^[0-9a-f]{32}$').hasMatch(id), isTrue);

    api.pushFrame(_frame(type: 7, counter: 1));
    await tester.pumpAndSettle();
    api.pushFrame(_frame(type: 8, counter: 2));
    await tester.pumpAndSettle();

    expect(
      _text(tester, const Key('g2c-session-state')),
      'Frames flowing — unauthenticated, unencrypted',
    );
    expect(_text(tester, const Key('g2c-session-received')), '2');
    expect(_text(tester, const Key('g2c-session-id')), id);
    expect(find.text('Last frame type'), findsOneWidget);
    expect(find.text('8'), findsOneWidget);
    // Frames are transport evidence only: no row may claim authentication.
    expect(find.text('No — protocol not implemented'), findsOneWidget);
  });

  testWidgets('a frame with no local session fails closed and is shown',
      (tester) async {
    final api = _FakeG2cBleApi(_status());
    addTearDown(api.close);

    await tester.pumpWidget(MaterialApp(home: G2cBleScreen(bridge: api)));
    await tester.pumpAndSettle();

    api.pushFrame(_frame(counter: 1));
    await tester.pumpAndSettle();

    expect(_text(tester, const Key('g2c-session-state')), 'Failed');
    expect(_text(tester, const Key('g2c-session-failure')), 'frame_without_session');
    expect(_text(tester, const Key('g2c-session-received')), '0');
  });

  testWidgets('leaving the foreground closes the session and cancels the frame pipe',
      (tester) async {
    final api = _FakeG2cBleApi(
      _status(state: G2cLinkState.serviceReady, activeRole: 'client'),
    );
    addTearDown(api.close);
    final session = G2dLinkSession();

    await tester.pumpWidget(
      MaterialApp(home: G2cBleScreen(bridge: api, session: session)),
    );
    await tester.pumpAndSettle();
    expect(session.snapshot.state, G2dLinkSessionState.serviceReady);
    expect(api.hasFrameListener, isTrue);
    expect(api.framePipeCount, 1);
    final pausedId = session.snapshot.sessionId;
    expect(pausedId, isNotNull);

    // Simulate the transition the platform really sends. ServicesBinding generates every
    // intermediate state (services/binding.dart `_generateStateTransitions`), while
    // AppLifecycleListener - held by the payload TextField's EditableText
    // (widgets/editable_text.dart:3320) - asserts on illegal jumps
    // (widgets/app_lifecycle_listener.dart:222-270). resumed -> paused is illegal too,
    // so the way out of the foreground is driven in full as well.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);

    // The foreground transition must not wait for the frame-cancel future to settle, so
    // the latch, the close and the disconnect request are all recorded by the time the
    // lifecycle observer returns - before any pump.
    expect(session.isBackgrounded, isTrue);
    expect(session.snapshot.state, G2dLinkSessionState.closed);
    expect(session.snapshot.closeReason, 'foreground_required');
    expect(api.hasFrameListener, isFalse);
    expect(api.operations, contains('disconnect'));

    await tester.pumpAndSettle();

    // A paused widget cannot repaint, so the lifecycle guarantees stay asserted on the
    // session record and the frame pipe instead of on stale rendered text.
    expect(session.isBackgrounded, isTrue);
    expect(session.snapshot.state, G2dLinkSessionState.closed);
    expect(session.snapshot.closeReason, 'foreground_required');
    expect(session.snapshot.sessionId, pausedId);
    expect(session.authenticated, isFalse);
    expect(api.hasFrameListener, isFalse);
    expect(api.operations, contains('disconnect'));

    // The only legal way back is paused -> hidden -> inactive -> resumed
    // (services/binding.dart:361-382 and widgets/app_lifecycle_listener.dart). Sending
    // `resumed` straight after `paused` trips the AppLifecycleListener assertion.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();

    // The resumed screen listens on a fresh pipe and shows no stale identifier.
    expect(api.framePipeCount, 2);
    expect(api.hasFrameListener, isTrue);
    expect(session.isBackgrounded, isFalse);
    expect(session.snapshot.state, G2dLinkSessionState.idle);
    expect(session.snapshot.sessionId, isNull);
    expect(_text(tester, const Key('g2c-session-id')), 'None');
    expect(_text(tester, const Key('g2c-session-received')), '0');

    api.publish(_status(state: G2cLinkState.connecting, activeRole: 'client'));
    await tester.pumpAndSettle();
    final nextId = session.snapshot.sessionId;
    expect(nextId, isNotNull);
    expect(nextId, isNot(pausedId));
    expect(_text(tester, const Key('g2c-session-id')), nextId);
  });

  testWidgets('a foreground disconnect renders the closed session and its reason',
      (tester) async {
    final api = _FakeG2cBleApi(
      _status(state: G2cLinkState.serviceReady, activeRole: 'client'),
    );
    addTearDown(api.close);

    await tester.pumpWidget(MaterialApp(home: G2cBleScreen(bridge: api)));
    await tester.pumpAndSettle();
    // In the foreground the widget tree does repaint, so the close is visible.
    expect(_text(tester, const Key('g2c-session-state')),
        'Service ready — unauthenticated');

    api.publish(_status(
      state: G2cLinkState.disconnected,
      activeRole: 'client',
      transportOutcome: G2cTransportOutcome.disconnected,
      transportOutcomeDetail: 'explicit_disconnect',
    ));
    await tester.pumpAndSettle();

    expect(_text(tester, const Key('g2c-session-state')), 'Closed');
    expect(_text(tester, const Key('g2c-session-end')), 'disconnected');
    expect(find.text('No — protocol not implemented'), findsOneWidget);
  });

  testWidgets('known payload bytes never appear in the status-derived widget tree',
      (tester) async {
    // Built through the real status parser so the native map is exercised end to end.
    final status = G2cBleStatus.fromMap(<Object?, Object?>{
      'testOnly': true,
      'state': 'service_ready',
      'authenticated': false,
      'discoveryState': 'idle',
      'permissionState': 'granted',
      'permissionNames': <Object?>[],
      'discoveredPeerIds': <Object?>[],
      'activeRole': 'client',
      'transportOutcome': 'received',
      'receivedFrameCount': 1,
      'lastReceivedFrameRole': 'client',
      'lastReceivedFrameType': 9,
      'lastReceivedFrameBytes': 6,
      // A bridge that still sent a payload-derived preview must not leak it into the UI.
      'lastReceivedFramePreview': 'deadbeefcafe',
    });
    final api = _FakeG2cBleApi(status);
    addTearDown(api.close);

    await tester.pumpWidget(MaterialApp(home: G2cBleScreen(bridge: api)));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.textContaining('deadbeef'), findsNothing);
    expect(
      _text(tester, const Key('g2c-received-preview')),
      contains('Not displayed'),
    );
    // Reception is still reported as transport evidence only.
    expect(_text(tester, const Key('g2c-received-count')), '1');
    expect(find.textContaining('transport evidence only'), findsOneWidget);
  });

  testWidgets('a frame-pipe error tears the session down with a visible code',
      (tester) async {
    final api = _FakeG2cBleApi(
      _status(state: G2cLinkState.serviceReady, activeRole: 'client'),
    );
    addTearDown(api.close);

    await tester.pumpWidget(MaterialApp(home: G2cBleScreen(bridge: api)));
    await tester.pumpAndSettle();

    api.pushFrame(_frame(counter: 1));
    await tester.pumpAndSettle();
    expect(_text(tester, const Key('g2c-session-received')), '1');

    // A counter regression is a protocol fault: the session must stop counting.
    api.pushFrame(_frame(counter: 1));
    await tester.pumpAndSettle();

    expect(_text(tester, const Key('g2c-session-state')), 'Failed');
    expect(_text(tester, const Key('g2c-session-failure')), 'frame_counter_regression');
    expect(_text(tester, const Key('g2c-session-received')), '1');
  });



}

String _text(WidgetTester tester, Key key) =>
    tester.widget<Text>(find.byKey(key)).data ?? '';

OutlinedButton _sendButton(WidgetTester tester) => tester.widget<OutlinedButton>(
      find.byKey(const Key('g2c-send-test-frame')),
    );

G2cBleStatus _status({
  G2cLinkState state = G2cLinkState.disconnected,
  String? errorCode,
  String? operationError,
  int? apiLevel = 34,
  bool? bleHardwareSupported = true,
  bool? bluetoothEnabled = true,
  bool? connectPermissionGranted = true,
  bool? scanPermissionGranted = true,
  bool? advertisePermissionGranted = true,
  G2cRuntimePermissionState permissionState = G2cRuntimePermissionState.granted,
  G2cDiscoveryState discoveryState = G2cDiscoveryState.idle,
  List<String> discoveredPeerIds = const <String>[],
  bool? advertiserAvailable = true,
  bool? scannerAvailable = true,
  String? activeRole,
  bool serverRunning = false,
  bool serverClientConnected = false,
  bool serverSubscriptionReady = false,
  G2cTransportOutcome transportOutcome = G2cTransportOutcome.none,
  String? transportOutcomeDetail,
  int receivedFrameCount = 0,
  G2cReceivedFrame? lastReceivedFrame,
  List<G2cDiagnosticEvent> diagnostics = const <G2cDiagnosticEvent>[],
}) =>
    G2cBleStatus(
      state: state,
      authenticated: false,
      testOnly: true,
      errorCode: errorCode,
      operationError: operationError,
      apiLevel: apiLevel,
      bleHardwareSupported: bleHardwareSupported,
      bluetoothEnabled: bluetoothEnabled,
      connectPermissionGranted: connectPermissionGranted,
      scanPermissionGranted: scanPermissionGranted,
      advertisePermissionGranted: advertisePermissionGranted,
      permissionState: permissionState,
      discoveryState: discoveryState,
      discoveredPeerIds: discoveredPeerIds,
      advertiserAvailable: advertiserAvailable,
      scannerAvailable: scannerAvailable,
      activeRole: activeRole,
      serverRunning: serverRunning,
      serverClientConnected: serverClientConnected,
      serverSubscriptionReady: serverSubscriptionReady,
      transportOutcome: transportOutcome,
      transportOutcomeDetail: transportOutcomeDetail,
      receivedFrameCount: receivedFrameCount,
      lastReceivedFrame: lastReceivedFrame,
      diagnostics: diagnostics,
    );

class _FakeG2cBleApi implements G2cBleApi {
  _FakeG2cBleApi(this.status);

  G2cBleStatus status;
  G2cBleStatus? sendResult;
  int sendCount = 0;
  int refreshCount = 0;
  final List<String> operations = <String>[];
  final StreamController<G2cBleStatus> _controller =
      StreamController<G2cBleStatus>.broadcast();
  final StreamController<G2cLinkFrame> _frameController =
      StreamController<G2cLinkFrame>.broadcast();
  int framePipeCount = 0;

  void publish(G2cBleStatus next) {
    status = next;
    _controller.add(next);
  }

  void pushFrame(G2cLinkFrame frame) => _frameController.add(frame);

  bool get hasFrameListener => _frameController.hasListener;

  void close() {
    unawaited(_controller.close());
    unawaited(_frameController.close());
  }

  @override
  Future<G2cBleStatus> refresh() async {
    refreshCount++;
    return status;
  }

  @override
  Future<G2cBleStatus> startDiscovery() async {
    operations.add('startDiscovery');
    return status;
  }

  @override
  Future<G2cBleStatus> stopDiscovery() async {
    operations.add('stopDiscovery');
    return status;
  }

  @override
  Future<G2cBleStatus> connect(String peerId) async {
    operations.add('connect');
    return status;
  }

  @override
  Future<G2cBleStatus> disconnect() async {
    operations.add('disconnect');
    // The native side answers a disconnect with a disconnected snapshot.
    status = _status(
      state: G2cLinkState.disconnected,
      activeRole: status.activeRole,
      transportOutcome: G2cTransportOutcome.disconnected,
    );
    return status;
  }

  @override
  Future<G2cBleStatus> startServer() async {
    operations.add('startServer');
    return status;
  }

  @override
  Future<G2cBleStatus> stopServer() async {
    operations.add('stopServer');
    return status;
  }

  @override
  Future<G2cBleStatus> openPermissionSettings() async => status;

  @override
  Future<G2cBleStatus> sendTestFrame(int type, List<int> payload) async {
    sendCount++;
    operations.add('sendTestFrame');
    final result = sendResult ?? status;
    status = result;
    return result;
  }

  @override
  Stream<G2cBleStatus> watchStatus() => _controller.stream;

  @override
  Stream<G2cLinkFrame> watchFrames() {
    framePipeCount += 1;
    return _frameController.stream;
  }
}

G2cLinkFrame _frame({int type = 7, int counter = 1}) => decodeG2cLinkFrame(
      <String, Object?>{
        'role': 'client',
        'type': type,
        'counter': counter,
        'payload': Uint8List.fromList(<int>[1, 2, 3, 4]),
      },
    );
