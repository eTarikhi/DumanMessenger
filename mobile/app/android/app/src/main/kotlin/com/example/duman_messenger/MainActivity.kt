package com.example.duman_messenger

import com.example.duman_messenger.identity.G2dCapabilityProbe
import com.example.duman_messenger.identity.G2dIdentityChannelHandler
import com.example.duman_messenger.identity.G2dIdentityKeyring
import com.example.duman_messenger.identity.G2dIdentityStorage
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var bleDiagnosticManager: BleDiagnosticManager? = null
    private var bleMethodChannel: MethodChannel? = null
    private var bleEventChannel: EventChannel? = null

    private var bleDiscoveryManager: BleDiscoveryManager? = null
    private var bleDiscoveryMethodChannel: MethodChannel? = null
    private var bleDiscoveryEventChannel: EventChannel? = null

    private var g2cBleManager: G2cBleManager? = null
    private var g2cMethodChannel: MethodChannel? = null
    private var g2cEventChannel: EventChannel? = null
    private var g2cFrameEventChannel: EventChannel? = null

    private var identityChannel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        val manager = BleDiagnosticManager(this)
        bleDiagnosticManager = manager
        bleMethodChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            BleDiagnosticManager.METHOD_CHANNEL,
        ).also { channel ->
            channel.setMethodCallHandler(manager::onMethodCall)
        }
        bleEventChannel = EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            BleDiagnosticManager.EVENT_CHANNEL,
        ).also { channel ->
            channel.setStreamHandler(manager)
        }

        val discoveryManager = BleDiscoveryManager(this)
        bleDiscoveryManager = discoveryManager
        bleDiscoveryMethodChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            BleDiscoveryManager.METHOD_CHANNEL,
        ).also { channel ->
            channel.setMethodCallHandler(discoveryManager::onMethodCall)
        }
        bleDiscoveryEventChannel = EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            BleDiscoveryManager.EVENT_CHANNEL,
        ).also { channel ->
            channel.setStreamHandler(discoveryManager)
        }

        val g2cManager = G2cBleManager(this)
        g2cBleManager = g2cManager
        g2cMethodChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            G2cBleManager.METHOD_CHANNEL,
        ).also { channel -> channel.setMethodCallHandler(g2cManager::onMethodCall) }
        g2cEventChannel = EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            G2cBleManager.EVENT_CHANNEL,
        ).also { channel -> channel.setStreamHandler(g2cManager) }
        // Inbound frames get their own channel and their own handler, so the frame
        // sink can never overwrite the status sink.
        g2cFrameEventChannel = EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            G2cBleManager.FRAME_CHANNEL,
        ).also { channel -> channel.setStreamHandler(g2cManager.frameStreamHandler) }

        // G2-D identity: Keystore-backed protection facts and encrypted storage.
        // Only the record payload and non-secret facts cross this channel; see
        // G2dIdentityChannelHandler and G2dIdentityStorage.
        val identityKeyring = G2dIdentityKeyring()
        val identityStorage = G2dIdentityStorage(applicationContext.filesDir, identityKeyring)
        // Private identity keys live in their own slot, under their own Keystore
        // alias, so the two can be deleted independently and neither key protects
        // the other's compromise.
        val identityKeyMaterialStorage = G2dIdentityStorage(
            applicationContext.filesDir,
            identityKeyring,
            directoryName = "identity_keys",
            wrappingKeyAlias = "g2d.identity.keys.v1",
        )
        // Conversations get their own slot and alias too: deleting them must not
        // be able to touch identity keys, and vice versa.
        val conversationStorage = G2dIdentityStorage(
            applicationContext.filesDir,
            identityKeyring,
            directoryName = "conversations",
            wrappingKeyAlias = "g2d.conversations.v1",
        )
        val messageStorage = G2dIdentityStorage(
            applicationContext.filesDir,
            identityKeyring,
            directoryName = "messages",
            wrappingKeyAlias = "g2d.messages.v1",
        )
        // The signed Ed25519 -> X25519 binding gets its own slot and alias as well:
        // it is public material, but it is the one record that must survive even if a
        // future rotation loses the message or conversation slots.
        val bindingStorage = G2dIdentityStorage(
            applicationContext.filesDir,
            identityKeyring,
            directoryName = "bindings",
            wrappingKeyAlias = "g2d.bindings.v1",
        )
        // Imported peers get a sixth slot of their own. Same envelope, own directory and
        // own alias, so peer records share no key with the identity, its key material,
        // the conversations, the messages or this device's own binding.
        val peerStorage = G2dIdentityStorage(
            applicationContext.filesDir,
            identityKeyring,
            directoryName = "peers",
            wrappingKeyAlias = "g2d.peers.v1",
        )
        val handler = G2dIdentityChannelHandler(
            G2dCapabilityProbe(identityKeyring),
            identityStorage,
            identityKeyMaterialStorage,
            conversationStorage,
            messageStorage,
            bindingStorage,
            peerStorage,
        )
        identityChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            G2dIdentityChannelHandler.METHOD_CHANNEL,
        ).also { channel -> channel.setMethodCallHandler(handler) }
    }

    override fun onResume() {
        super.onResume()
        bleDiagnosticManager?.onActivityResumed()
        bleDiscoveryManager?.onActivityResumed()
        g2cBleManager?.onActivityResumed()
    }

    override fun onPause() {
        bleDiagnosticManager?.onActivityPaused()
        bleDiscoveryManager?.onActivityPaused()
        g2cBleManager?.onActivityPaused()
        super.onPause()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        bleDiagnosticManager?.onRequestPermissionsResult(
            requestCode,
            permissions,
            grantResults,
        )
        bleDiscoveryManager?.onRequestPermissionsResult(
            requestCode,
            permissions,
            grantResults,
        )
        g2cBleManager?.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    override fun onDestroy() {
        bleDiagnosticManager?.onActivityDestroyed()
        bleDiscoveryManager?.onActivityDestroyed()
        bleMethodChannel?.setMethodCallHandler(null)
        bleEventChannel?.setStreamHandler(null)
        bleDiscoveryMethodChannel?.setMethodCallHandler(null)
        bleDiscoveryEventChannel?.setStreamHandler(null)
        g2cBleManager?.onDestroy()
        g2cMethodChannel?.setMethodCallHandler(null)
        g2cEventChannel?.setStreamHandler(null)
        g2cFrameEventChannel?.setStreamHandler(null)
        identityChannel?.setMethodCallHandler(null)

        g2cBleManager = null
        g2cMethodChannel = null
        g2cEventChannel = null
        g2cFrameEventChannel = null
        identityChannel = null
        bleDiagnosticManager = null
        bleMethodChannel = null
        bleEventChannel = null
        bleDiscoveryManager = null
        bleDiscoveryMethodChannel = null
        bleDiscoveryEventChannel = null
        super.onDestroy()
    }
}
