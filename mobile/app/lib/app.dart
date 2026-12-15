// import 'package:flutter/foundation.dart';
import 'dart:async';

import 'package:flutter/material.dart';

import 'app_routes.dart';
import 'ble/ble_diagnostic_bridge.dart';
import 'ble/ble_discovery_bridge.dart';
import 'ble/g2c_ble_bridge.dart';
import 'conversations/conversation_repository.dart';
import 'messages/message_repository.dart';
import 'messaging/g2d_message_delivery.dart';
import 'messaging/g2d_message_transport.dart';
import 'screens/conversation_detail_screen.dart';
import 'identity/identity_runtime_controller.dart';
import 'screens/ble_diagnostic_screen.dart';
import 'screens/ble_discovery_screen.dart';
import 'screens/g2c_ble_screen.dart';
import 'screens/my_identity_screen.dart';
import 'screens/conversation_list_screen.dart';
import 'screens/diagnostics_screen.dart';
import 'screens/onboarding_screen.dart';
import 'screens/peer_bindings_screen.dart';
import 'identity/peer_binding_repository.dart';
import 'screens/settings_screen.dart';

class DumanMessengerApp extends StatefulWidget {
  const DumanMessengerApp({
    super.key,
    this.bleDiagnosticApi,
    this.bleDiscoveryApi,
    this.g2cBleApi,
    this.identityRuntime,
    this.conversationRepository,
    this.messageRepository,
    this.peerBindingRepository,
    this.messageTransport,
  });

  final BleDiagnosticApi? bleDiagnosticApi;
  final BleDiscoveryApi? bleDiscoveryApi;
  final G2cBleApi? g2cBleApi;

  /// The application message transport (an unauthenticated, unencrypted G2-C BLE link).
  /// Optional so tests and secondary entry points build the app local-only; when present,
  /// opening a conversation wires a delivery service scoped to that screen's lifetime.
  final G2dMessageTransport? messageTransport;

  /// The application's single identity runtime, created in `main`.
  ///
  /// Optional so tests and secondary entry points can build the app without a
  /// platform behind them; the diagnostics screen then reports the runtime as
  /// not wired rather than inventing a state.
  final G2dIdentityRuntimeController? identityRuntime;

  /// The application's conversation repository, created in `main`.
  ///
  /// Optional so tests can build the app without one; the conversations screen
  /// then keeps its own in-memory repository and says it persists nothing.
  final G2dConversationRepository? conversationRepository;

  /// The application's message repository, created in `main`. Optional for the
  /// same reason as the conversation repository.
  final G2dMessageRepository? messageRepository;

  /// The application's peer repository, created in `main` over the encrypted peer
  /// slot. Optional so tests can build the app without a platform behind them; the
  /// peers screen then keeps its list in memory and says it persists nothing.
  final G2dPeerBindingRepository? peerBindingRepository;

  @override
  State<DumanMessengerApp> createState() => _DumanMessengerAppState();
}

class _DumanMessengerAppState extends State<DumanMessengerApp> {
  final ValueNotifier<ThemeMode> _themeMode = ValueNotifier(ThemeMode.system);

  @override
  void dispose() {
    _themeMode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: _themeMode,
      builder: (context, themeMode, _) {
        return MaterialApp(
          title: 'Duman Messenger',
          debugShowCheckedModeBanner: false,
          theme: _themeFor(Brightness.light),
          darkTheme: _themeFor(Brightness.dark),
          themeMode: themeMode,
          initialRoute: AppRoutes.onboarding,
          onGenerateRoute: (RouteSettings settings) {
            if (settings.name == AppRoutes.conversationDetail) {
              final Object? arguments = settings.arguments;
              return MaterialPageRoute<void>(
                settings: settings,
                builder: (BuildContext context) => _ConversationDeliveryScope(
                  transport: widget.messageTransport,
                  repository: widget.messageRepository,
                  conversationRepository: widget.conversationRepository,
                  conversationId: arguments is String ? arguments : null,
                ),
              );
            }
            return null;
          },
          routes: {
            AppRoutes.onboarding: (_) => const OnboardingScreen(),
            AppRoutes.conversations: (_) => ConversationListScreen(
              repository: widget.conversationRepository,
              messageRepository: widget.messageRepository,
            ),
            AppRoutes.peers: (_) => PeerBindingsScreen(
              repository: widget.peerBindingRepository,
            ),
            AppRoutes.identity: (_) => MyIdentityScreen(
              identityRuntime: widget.identityRuntime,
            ),
            AppRoutes.settings: (_) => SettingsScreen(
              themeMode: _themeMode,
              onThemeModeChanged: (mode) => _themeMode.value = mode,
            ),
            AppRoutes.diagnostics: (_) => DiagnosticsScreen(
              identityRuntime: widget.identityRuntime,
            ),
            AppRoutes.bleDiagnostics: (_) => BleDiagnosticScreen(
              bridge: widget.bleDiagnosticApi,
            ),
            AppRoutes.bleDiscovery: (_) => BleDiscoveryScreen(
              bridge: widget.bleDiscoveryApi,
            ),
            AppRoutes.g2cBle: (_) => G2cBleScreen(bridge: widget.g2cBleApi),
          },
        );
      },
    );
  }

  ThemeData _themeFor(Brightness brightness) {
    return ThemeData(
      colorScheme: ColorScheme.fromSeed(
        seedColor: const Color(0xFF3B7564),
        brightness: brightness,
      ),
      useMaterial3: true,
    );
  }
}

/// Owns one [G2dMessageDelivery] for the lifetime of a single conversation screen.
///
/// The delivery is created when the conversation is opened and disposed when it is
/// closed, so its bounded retry/ack timers can never outlive the conversation that
/// owns them. On a link-down transition it calls [G2dMessageDelivery.reset] to
/// invalidate in-flight attempts; it never attempts an automatic reconnect. When no
/// transport, repository, or conversation id is available it wires nothing and the
/// screen stays local-only (the honest default).
class _ConversationDeliveryScope extends StatefulWidget {
  const _ConversationDeliveryScope({
    required this.transport,
    required this.repository,
    required this.conversationRepository,
    required this.conversationId,
  });

  final G2dMessageTransport? transport;
  final G2dMessageRepository? repository;
  final G2dConversationRepository? conversationRepository;
  final String? conversationId;

  @override
  State<_ConversationDeliveryScope> createState() =>
      _ConversationDeliveryScopeState();
}

class _ConversationDeliveryScopeState extends State<_ConversationDeliveryScope> {
  G2dMessageDelivery? _delivery;
  StreamSubscription<bool>? _linkSub;

  @override
  void initState() {
    super.initState();
    final G2dMessageTransport? transport = widget.transport;
    final G2dMessageRepository? repository = widget.repository;
    final String? conversationId = widget.conversationId;
    if (transport == null || repository == null || conversationId == null) {
      return; // local-only: no transport submission is possible or claimed.
    }
    final G2dMessageDelivery delivery = G2dMessageDelivery(
      repository: repository,
      transport: transport,
      conversationId: conversationId,
    );
    delivery.start();
    _linkSub = transport.linkUp.listen((bool up) {
      if (!up) delivery.reset();
    });
    _delivery = delivery;
  }

  @override
  void dispose() {
    _linkSub?.cancel();
    _delivery?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ConversationDetailScreen(
      conversationId: widget.conversationId,
      conversationRepository: widget.conversationRepository,
      messageRepository: widget.repository,
      delivery: _delivery,
    );
  }
}
