import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../ble/g2c_ble_bridge.dart';
import '../ble/g2c_ble_status.dart';
import '../ble/g2c_frame_channel.dart';
import '../link/g2d_link_session.dart';
import '../widgets/app_page_body.dart';

/// Android G2-C transport controls. This screen never establishes trust or security.
class G2cBleScreen extends StatefulWidget {
  const G2cBleScreen({super.key, this.bridge, this.session});

  final G2cBleApi? bridge;

  /// Optional session injection for tests; production uses the default session.
  final G2dLinkSession? session;

  @override
  State<G2cBleScreen> createState() => _G2cBleScreenState();
}

class _G2cBleScreenState extends State<G2cBleScreen> with WidgetsBindingObserver {
  late final G2cBleApi _bridge = widget.bridge ?? G2cBleBridge();
  late final G2dLinkSession _session = widget.session ?? G2dLinkSession();
  late final bool _ownsSession = widget.session == null;
  late final StreamSubscription<G2cBleStatus> _subscription;
  StreamSubscription<G2cLinkFrame>? _frames;
  final TextEditingController _testPayload = TextEditingController();
  G2cBleStatus _status = const G2cBleStatus(
    state: G2cLinkState.disconnected,
    authenticated: false,
    testOnly: true,
  );
  bool _loading = true;
  bool _busy = false;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _subscription = _bridge.watchStatus().listen(
      _accept,
      onError: (Object _) => _accept(G2cBleStatus.unavailable(
        G2cLinkState.channelUnavailable,
        'native_service_unavailable',
      )),
    );
    _session.addListener(_onSessionChanged);
    _subscribeFrames();
    unawaited(_refresh());
  }

  void _onSessionChanged() {
    if (!mounted || _disposed) return;
    setState(() {});
  }

  /// Opens one inbound frame subscription. A cancelled subscription is never
  /// re-listened: the bridge hands out a fresh single-consumer pipe per call.
  void _subscribeFrames() {
    if (_frames != null || _disposed) return;
    _frames = _bridge.watchFrames().listen(
      _session.onFrame,
      onError: _session.onFrameError,
    );
  }

  Future<void> _cancelFrames() async {
    final subscription = _frames;
    _frames = null;
    try {
      await subscription?.cancel();
    } catch (_) {
      // Native EventChannel cancellation remains the cleanup fallback.
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      if (_status.permissionState != G2cRuntimePermissionState.requesting) {
        unawaited(_teardownForLifecycle());
      }
    } else if (state == AppLifecycleState.resumed) {
      // Refresh actual native state; never restart a scan, server, or connection automatically.
      // The frame pipe is re-subscribed so a resumed screen never writes into the
      // torn-down session's counters, and the closed record is dropped so a ready
      // link cannot resurrect the old identifier.
      _session.onLifecycleResumed();
      _subscribeFrames();
      unawaited(_refresh());
    }
  }

  /// Leaving the foreground ends the local session.
  ///
  /// The frame pipe is cancelled first so no frame can land in a session that is about
  /// to close: [_cancelFrames] drops the subscription and calls `cancel()` synchronously,
  /// before it returns the future it awaits.
  ///
  /// That future is awaited *last* on purpose. A stream cancellation may complete
  /// asynchronously, and a broadcast subscription's `cancel()` returns an already-completed
  /// future that belongs to the root zone, so awaiting it first would let a slow (or
  /// never-settling) cancellation defer the session close and the disconnect request. The
  /// foreground-only policy must take effect as soon as the lifecycle observer runs.
  Future<void> _teardownForLifecycle() async {
    final cancellation = _cancelFrames();
    _session.onLifecyclePaused();
    await _stopForLifecycle();
    await cancellation;
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _testPayload.dispose();
    unawaited(_subscription.cancel());
    unawaited(_cancelFrames());
    _session.removeListener(_onSessionChanged);
    _session.close(reason: 'screen_disposed');
    if (_ownsSession) _session.dispose();
    // Native EventChannel cancellation also cleans up, but issue explicit teardown as defense in depth.
    unawaited(_disconnectForDispose());
    super.dispose();
  }

  void _accept(G2cBleStatus value) {
    if (!mounted || _disposed) return;
    // Every transport fact feeds the local session before the UI is rebuilt.
    _session.onStatus(value);
    setState(() {
      _status = value;
      _loading = false;
    });
  }

  Future<void> _refresh() async {
    G2cBleStatus value;
    try {
      value = await _bridge.refresh();
    } catch (_) {
      value = G2cBleStatus.unavailable(
        G2cLinkState.channelUnavailable,
        'native_service_unavailable',
      );
    }
    _accept(value);
  }

  Future<void> _disconnectForDispose() async {
    try {
      await _bridge.disconnect();
    } catch (_) {
      // EventChannel cancellation and native Activity teardown remain the cleanup fallback.
    }
  }

  Future<void> _stopForLifecycle() async {
    try {
      _accept(await _bridge.disconnect());
    } catch (_) {
      // The native Activity also tears down G2-C on pause. Do not claim a live state here.
      _accept(G2cBleStatus.unavailable(
        G2cLinkState.channelUnavailable,
        'lifecycle_cleanup_unavailable',
      ));
    }
  }

  Future<void> _operation(Future<G2cBleStatus> Function() action) async {
    if (_busy || !mounted) return;
    setState(() => _busy = true);
    try {
      _accept(await action());
    } catch (_) {
      _accept(G2cBleStatus.unavailable(
        G2cLinkState.connectionFailed,
        'native_operation_failed',
      ));
    } finally {
      if (mounted && !_disposed) setState(() => _busy = false);
    }
  }

  Future<void> _permissionGatedAction({
    required String title,
    required String explanation,
    required bool permissionMissing,
    required List<String> permissionNames,
    required Future<G2cBleStatus> Function() action,
  }) async {
    final thisOperationWasPermanentlyDenied = _status.permissionPermanentlyDenied &&
        _status.permissionNames.any(permissionNames.contains);
    if (thisOperationWasPermanentlyDenied && permissionMissing) {
      final openSettings = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Permission blocked'),
          content: Text(
            'Android no longer offers the requested permission. Open app settings '
            'to grant ${_status.permissionNames.join(', ')}, then return and retry. '
            'G2-C will not start the operation without permission.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('Open settings'),
            ),
          ],
        ),
      );
      if (!mounted || openSettings != true) return;
      await _operation(_bridge.openPermissionSettings);
      return;
    }

    if (permissionMissing) {
      final proceed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(title),
          content: Text(explanation),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Not now'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('Continue'),
            ),
          ],
        ),
      );
      if (!mounted || proceed != true) return;
    }
    await _operation(action);
  }

  bool get _scanPermissionMissing => _status.scanPermissionGranted == false;
  List<String> get _scanPermissionNames => [
        (_status.apiLevel ?? 31) >= 31
            ? 'android.permission.BLUETOOTH_SCAN'
            : 'android.permission.ACCESS_FINE_LOCATION',
      ];
  List<String> get _connectPermissionNames => const [
        'android.permission.BLUETOOTH_CONNECT',
      ];
  List<String> get _serverPermissionNames => const [
        'android.permission.BLUETOOTH_CONNECT',
        'android.permission.BLUETOOTH_ADVERTISE',
      ];
  bool get _connectPermissionMissing => _status.connectPermissionGranted == false;
  bool get _serverPermissionMissing =>
      _connectPermissionMissing || _status.advertisePermissionGranted == false;

  String get _permissionExplanation {
    if ((_status.apiLevel ?? 31) <= 30) {
      return 'Android 8.1–11 requires foreground location permission for BLE scanning. '
          'G2-C uses it only for nearby BLE discovery; it does not read or store location. '
          'The app requests it only when you start scanning.';
    }
    return 'Android 12+ separates Bluetooth Scan, Connect, and Advertise permissions. '
        'G2-C requests only the permission needed for the action you selected. Denial stops '
        'that operation; discovery never grants peer trust.';
  }

  String _linkLabel(G2cLinkState state) => switch (state) {
        G2cLinkState.disconnected => 'Disconnected',
        G2cLinkState.discovered => 'Candidate discovered (not trusted)',
        G2cLinkState.connecting => 'Connecting',
        G2cLinkState.connectedUnauthenticated => 'Connected — unauthenticated',
        G2cLinkState.serviceReady => 'GATT service ready — unauthenticated',
        G2cLinkState.authenticating => 'Authentication unavailable in this build',
        G2cLinkState.authenticated => 'Invalid state: authenticated status is disabled',
        G2cLinkState.disconnecting => 'Disconnecting',
        G2cLinkState.connectionFailed => 'Connection failed',
        G2cLinkState.permissionDenied => 'Permission denied',
        G2cLinkState.timedOut => 'Timed out',
        G2cLinkState.protocolError => 'Protocol/frame error',
        G2cLinkState.unsupported => 'Unsupported on this device/platform',
        G2cLinkState.channelUnavailable => 'Native BLE service unavailable',
      };

  String _sessionLabel(G2dLinkSessionState state) => switch (state) {
        G2dLinkSessionState.idle => 'Idle — no local session',
        G2dLinkSessionState.connecting => 'Connecting — unauthenticated',
        G2dLinkSessionState.linkUp => 'Link up — unauthenticated',
        G2dLinkSessionState.serviceReady => 'Service ready — unauthenticated',
        G2dLinkSessionState.framesFlowing =>
          'Frames flowing — unauthenticated, unencrypted',
        G2dLinkSessionState.closed => 'Closed',
        G2dLinkSessionState.failed => 'Failed',
      };

  String _discoveryLabel(G2cDiscoveryState state) => switch (state) {
        G2cDiscoveryState.idle => 'Stopped',
        G2cDiscoveryState.scanning => 'Scanning in foreground',
        G2cDiscoveryState.results => 'Candidates available',
        G2cDiscoveryState.permissionDenied => 'Permission required',
        G2cDiscoveryState.timedOut => 'Scan timed out',
        G2cDiscoveryState.unsupported => 'Discovery unsupported',
        G2cDiscoveryState.failed => 'Discovery failed',
      };

  @override
  Widget build(BuildContext context) {
    final canAct = !_loading && !_busy && _status.bleHardwareSupported != false;
    // Client role: the central link must have subscribed to notifications.
    final clientSendReady = _status.state == G2cLinkState.serviceReady &&
        (_status.activeRole == null || _status.activeRole == 'client');
    // Server role: a GATT client must be connected AND subscribed to notifications.
    final serverSendReady = (_status.activeRole == null || _status.activeRole == 'server') &&
        _status.serverRunning &&
        _status.serverClientConnected &&
        _status.serverSubscriptionReady;
    final canSend = canAct && (clientSendReady || serverSendReady);
    // Honest role capability: never assume a device supports both BLE roles.
    final serverRoleBlocked = _status.advertiserAvailable == false;
    final clientRoleBlocked = _status.scannerAvailable == false;
    final session = _session.snapshot;
    return Scaffold(
      appBar: AppBar(title: const Text('G2-C BLE — TEST ONLY')),
      body: AppPageBody(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Card(
              color: Theme.of(context).colorScheme.errorContainer,
              child: const Padding(
                padding: EdgeInsets.all(16),
                child: Text(
                  'TEST ONLY. A BLE connection or ready GATT service is NOT authenticated, '
                  'trusted, encrypted end-to-end, or connected to production messaging. '
                  'No G2-C handshake is implemented.',
                ),
              ),
            ),
            const SizedBox(height: 12),
            _section('Capability and permissions', [
              _row('Platform API', _status.apiLevel?.toString() ?? 'Unknown'),
              _row('BLE hardware', _boolLabel(_status.bleHardwareSupported)),
              _row('Bluetooth radio', _radioLabel(_status.bluetoothEnabled)),
              _row('Scan permission', _boolLabel(_status.scanPermissionGranted)),
              _row('Connect permission', _boolLabel(_status.connectPermissionGranted)),
              _row('Advertise permission', _boolLabel(_status.advertisePermissionGranted)),
              _row('BLE advertiser (peripheral role)', _roleLabel(_status.advertiserAvailable)),
              _row('BLE scanner (central role)', _roleLabel(_status.scannerAvailable)),
              if (serverRoleBlocked)
                const Text(
                  'This device does not expose a BLE advertiser. The GATT server role is '
                  'unavailable here; scanner/client testing remains available.',
                ),
              if (clientRoleBlocked)
                const Text(
                  'This device does not expose a BLE scanner. The GATT client role is '
                  'unavailable here; server/peripheral testing remains available.',
                ),
              _row('Permission request', _permissionLabel(_status.permissionState)),
              if (_status.permissionNames.isNotEmpty)
                _row('Last requested', _status.permissionNames.join(', ')),
              if (_status.permissionErrorCode != null)
                _error(_status.permissionErrorCode!),
              if (_status.permissionPermanentlyDenied)
                const Text('Permission is blocked. Use app settings, then return and retry.'),
            ]),
            const SizedBox(height: 12),
            _section('Discovery', [
              _row('Discovery state', _discoveryLabel(_status.discoveryState)),
              if (_status.discoveryErrorCode != null) _error(_status.discoveryErrorCode!),
              Wrap(spacing: 8, runSpacing: 8, children: [
                FilledButton.tonal(
                  onPressed: canAct &&
                          !clientRoleBlocked &&
                          _status.discoveryState != G2cDiscoveryState.scanning
                      ? () => _permissionGatedAction(
                            title: 'Allow BLE discovery',
                            explanation: _permissionExplanation,
                            permissionMissing: _scanPermissionMissing,
                            permissionNames: _scanPermissionNames,
                            action: _bridge.startDiscovery,
                          )
                      : null,
                  child: const Text('Start discovery'),
                ),
                OutlinedButton(
                  onPressed: canAct &&
                          !clientRoleBlocked &&
                          _status.discoveryState != G2cDiscoveryState.idle
                      ? () => _operation(_bridge.stopDiscovery)
                      : null,
                  child: const Text('Stop discovery'),
                ),
              ]),
              if (_status.discoveredPeerIds.isEmpty)
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: Text('No candidates currently discovered.'),
                )
              else
                ..._status.discoveredPeerIds.asMap().entries.map((entry) => ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.bluetooth_searching),
                      title: Text('Temporary candidate ${entry.key + 1}'),
                      subtitle: const Text('Opaque scan token — identity not verified or trusted'),
                      trailing: TextButton(
                        onPressed: canAct
                            ? () => _permissionGatedAction(
                                  title: 'Connect to selected candidate',
                                  explanation: 'Android may request Bluetooth Connect permission. '
                                      'This opens a GATT transport only; it does not authenticate '
                                      'or trust the peer.',
                                  permissionMissing: _connectPermissionMissing,
                                  permissionNames: _connectPermissionNames,
                                  action: () => _bridge.connect(entry.value),
                                )
                            : null,
                        child: const Text('Connect'),
                      ),
                    )),
            ]),
            const SizedBox(height: 12),
            _section('Connection and GATT server', [
              _row('Link state', _linkLabel(_status.state)),
              _row('Authenticated', 'No — protocol not implemented'),
              _row('Trusted peer', 'No — trust ceremony/storage not implemented'),
              _row('GATT server', _status.serverRunning ? 'Running (test-only)' : 'Stopped'),
              _row('Active role', _roleActiveLabel(_status.activeRole)),
              _row(
                'Server client',
                _status.serverClientConnected
                    ? 'Connected — unauthenticated'
                    : 'None',
                valueKey: const Key('g2c-server-client'),
              ),
              _row(
                'Notify subscription',
                _status.serverSubscriptionReady
                    ? 'Ready — client subscribed'
                    : 'Not ready',
              ),
              if (serverRoleBlocked)
                const Text('Server role unavailable: no BLE advertiser on this device.'),
              if (_status.errorCode != null) _error(_status.errorCode!),
              _row(
                'Last transition',
                _status.lastDiagnostic?.label ?? 'None',
                valueKey: const Key('g2c-last-transition'),
              ),
              Wrap(spacing: 8, runSpacing: 8, children: [
                FilledButton.tonal(
                  onPressed: canAct && !_status.serverRunning && !serverRoleBlocked
                      ? () => _permissionGatedAction(
                            title: 'Start G2-C GATT server',
                            explanation: 'Android may request Bluetooth Connect and Advertise '
                                'permissions. This explicitly starts a foreground TEST-ONLY GATT '
                                'service; advertised presence does not establish identity or trust.',
                            permissionMissing: _serverPermissionMissing,
                            permissionNames: _serverPermissionNames,
                            action: _bridge.startServer,
                          )
                      : null,
                  child: const Text('Start server'),
                ),
                OutlinedButton(
                  onPressed: canAct && _status.serverRunning
                      ? () => _operation(_bridge.stopServer)
                      : null,
                  child: const Text('Stop server'),
                ),
                OutlinedButton(
                  onPressed: canAct && _status.state != G2cLinkState.disconnected
                      ? () => _operation(_bridge.disconnect)
                      : null,
                  child: const Text('Disconnect'),
                ),
                OutlinedButton(
                  key: const Key('g2c-refresh-status'),
                  onPressed: canAct ? () => _operation(_bridge.refresh) : null,
                  child: const Text('Refresh status'),
                ),
              ]),
            ]),
            const SizedBox(height: 12),
            _section('Link session (local, Dart-owned)', [
              Container(
                key: const Key('g2c-session-notice'),
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                color: Theme.of(context).colorScheme.errorContainer,
                child: const Text(
                  'NOT AUTHENTICATED — NOT ENCRYPTED',
                  textAlign: TextAlign.center,
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                'Local lifecycle record only. The session id is generated on this device, is '
                'not a secret, and is never sent to the peer. Frame counters count decoded '
                'inbound frames and locally queued test frames; they are ordering and '
                'diagnostics values, not replay protection.',
              ),
              const SizedBox(height: 8),
              _row(
                'Session state',
                _sessionLabel(session.state),
                valueKey: const Key('g2c-session-state'),
              ),
              _row(
                'Session id (local)',
                session.sessionId ?? 'None',
                valueKey: const Key('g2c-session-id'),
              ),
              _row(
                'Session frames received',
                '${session.framesReceived}',
                valueKey: const Key('g2c-session-received'),
              ),
              _row(
                'Session frames sent (queued)',
                '${session.framesSent}',
                valueKey: const Key('g2c-session-sent'),
              ),
              if (session.lastFrameType != null)
                _row('Last frame type', '${session.lastFrameType}'),
              if (session.lastFrameCounter != null)
                _row('Last frame counter', '${session.lastFrameCounter}'),
              if (session.failureCode != null)
                _row(
                  'Session failure',
                  session.failureCode!,
                  valueKey: const Key('g2c-session-failure'),
                ),
              if (session.closeReason != null)
                _row(
                  'Session ended',
                  session.closeReason!,
                  valueKey: const Key('g2c-session-end'),
                ),
              const SizedBox(height: 6),
              const Text(
                'A live session, a received frame, or a matching counter proves transport '
                'activity only. This build implements no handshake, no key agreement, no '
                'encryption, and no peer authentication.',
              ),
            ]),
            const SizedBox(height: 12),
            _section('Connection diagnostics', [
              const Text(
                'Bounded event log from Android. A connection is only a transport event: '
                'service readiness still requires successful discovery and the notifications '
                'descriptor write. No device addresses, keys, or payload bytes are recorded.',
              ),
              const SizedBox(height: 8),
              if (_status.diagnostics.isEmpty)
                const Text('No transport events yet.')
              else
                ..._status.diagnostics.reversed
                    .take(8)
                    .map((event) => _row(
                          '#${event.sequence}',
                          event.label,
                        )),
            ]),
            const SizedBox(height: 12),
            _section('Test frame (unauthenticated)', [
              const Text(
                'Optional raw test bytes only. They are not encrypted or authenticated. A local '
                'GATT write or notification is only queued for transmission; delivery is not '
                'confirmed until the remote device reports an actually received frame. These '
                'bytes are never sent as Duman messages.',
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _testPayload,
                maxLength: 512,
                decoration: const InputDecoration(
                  labelText: 'Test text payload (max 512 UTF-8 bytes)',
                  border: OutlineInputBorder(),
                ),
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton(
                  key: const Key('g2c-send-test-frame'),
                  onPressed: canSend ? _sendTestFrame : null,
                  child: const Text('Send test frame'),
                ),
              ),
              _row(
                'Last transport outcome',
                _outcomeLabel(_status.transportOutcome),
                valueKey: const Key('g2c-transport-outcome'),
              ),
              if (_status.transportOutcomeDetail != null)
                _row('Outcome detail', _status.transportOutcomeDetail!),
              _row(
                'Frames received',
                '${_status.receivedFrameCount}',
                valueKey: const Key('g2c-received-count'),
              ),
              if (_status.lastReceivedFrame != null) ...[
                _row('Last received via', _receivedRoleLabel(_status.lastReceivedFrame!.role)),
                _row('Last received type', '${_status.lastReceivedFrame!.type}'),
                _row('Last received bytes', '${_status.lastReceivedFrame!.payloadBytes}'),
                _row(
                  'Received payload',
                  'Not displayed: only the role, type and byte count are reported. '
                      'Payload bytes are never shown, encoded or summarised.',
                  valueKey: const Key('g2c-received-preview'),
                ),
              ],
              if (_status.transportOutcome == G2cTransportOutcome.received)
                const Padding(
                  padding: EdgeInsets.only(top: 6),
                  child: Text(
                    'A remote TEST-ONLY frame was actually received. This is transport '
                    'evidence only — it is not authentication, trust, or encryption.',
                  ),
                ),
              if (_status.transportOutcome == G2cTransportOutcome.queued)
                const Padding(
                  padding: EdgeInsets.only(top: 6),
                  child: Text(
                    'Queued for transmission only. Watch the peer for a received frame; a local '
                    'write or notification does not prove delivery.',
                  ),
                ),
              if (_status.operationError != null) _error(_status.operationError!),
            ]),
          ],
        ),
      ),
    );
  }

  Future<void> _sendTestFrame() async {
    final bytes = utf8.encode(_testPayload.text);
    if (bytes.length > 512) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('UTF-8 test payload exceeds the 512-byte limit.')),
      );
      return;
    }
    await _operation(() async {
      final result = await _bridge.sendTestFrame(1, bytes);
      if (result.errorCode == null && result.operationError == null) {
        // Local queueing only: this is not delivery or security evidence.
        _session.noteFrameSent();
      }
      return result;
    });
  }

  Widget _section(String title, List<Widget> children) => Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(title, style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 10),
              ...children,
            ],
          ),
        ),
      );

  Widget _row(String label, String value, {Key? valueKey}) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: Text(label)),
            const SizedBox(width: 12),
            Flexible(child: Text(value, key: valueKey, textAlign: TextAlign.end)),
          ],
        ),
      );

  Widget _error(String code) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Text('Error: $code', style: TextStyle(color: Theme.of(context).colorScheme.error)),
      );

  String _boolLabel(bool? value) => switch (value) {
        true => 'Granted / available',
        false => 'Missing / unavailable',
        null => 'Unknown',
      };

  String _radioLabel(bool? value) => switch (value) {
        true => 'Enabled',
        false => 'Disabled / unavailable',
        null => 'Unknown (CONNECT permission required to inspect)',
      };

  String _roleLabel(bool? value) => switch (value) {
        true => 'Available',
        false => 'Unavailable on this device',
        null => 'Unknown',
      };

  String _roleActiveLabel(String? role) => switch (role) {
        'client' => 'GATT client (central)',
        'server' => 'GATT server (peripheral)',
        _ => 'None',
      };

  String _receivedRoleLabel(String role) =>
      role == 'server' ? 'GATT server (peripheral)' : 'GATT client (central)';

  String _outcomeLabel(G2cTransportOutcome outcome) => switch (outcome) {
        G2cTransportOutcome.none => 'No send or receive yet',
        G2cTransportOutcome.queued => 'Queued for transmission — delivery not confirmed',
        G2cTransportOutcome.received => 'Remote frame received',
        G2cTransportOutcome.busy => 'Transport busy — nothing sent',
        G2cTransportOutcome.transportUnavailable => 'Transport unavailable — nothing sent',
        G2cTransportOutcome.disconnected => 'Disconnected — nothing sent',
        G2cTransportOutcome.malformedFrame => 'Malformed frame rejected',
        G2cTransportOutcome.timedOut => 'Transport timed out',
        G2cTransportOutcome.permissionDenied => 'Permission denied',
        G2cTransportOutcome.transportFailure => 'Transport failure',
      };

  String _permissionLabel(G2cRuntimePermissionState state) => switch (state) {
        G2cRuntimePermissionState.notRequired => 'Not required / not requested',
        G2cRuntimePermissionState.granted => 'Granted',
        G2cRuntimePermissionState.requesting => 'Awaiting Android response',
        G2cRuntimePermissionState.requestable => 'Denied; request may be retried',
        G2cRuntimePermissionState.permanentlyDenied => 'Blocked; app settings required',
      };
}
