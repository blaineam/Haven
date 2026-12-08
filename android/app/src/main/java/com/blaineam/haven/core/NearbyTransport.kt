package com.blaineam.haven.core

import android.content.Context
import android.util.Log
import com.google.android.gms.nearby.Nearby
import com.google.android.gms.nearby.connection.AdvertisingOptions
import com.google.android.gms.nearby.connection.ConnectionInfo
import com.google.android.gms.nearby.connection.ConnectionLifecycleCallback
import com.google.android.gms.nearby.connection.ConnectionResolution
import com.google.android.gms.nearby.connection.ConnectionsClient
import com.google.android.gms.nearby.connection.DiscoveredEndpointInfo
import com.google.android.gms.nearby.connection.DiscoveryOptions
import com.google.android.gms.nearby.connection.EndpointDiscoveryCallback
import com.google.android.gms.nearby.connection.Payload
import com.google.android.gms.nearby.connection.PayloadCallback
import com.google.android.gms.nearby.connection.PayloadTransferUpdate
import com.google.android.gms.nearby.connection.Strategy
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Offline mesh over Nearby Connections (BLE + Wi-Fi) — the Android take on the iOS
 * MultipeerConnectivity path. Carries the SAME Haven frames as iroh, so a nearby phone with no
 * internet still exchanges posts/handshakes. Opt-in (Settings) and fully self-contained so it can
 * never destabilize the online transport. Verified delivery needs two nearby devices.
 */
object NearbyTransport : NearbyLink {
    private const val TAG = "NearbyMesh"
    private const val SEND_TIMEOUT_MS = 15_000L
    private const val RETRY_GAP_MS = 60_000L
    private const val SERVICE_ID = "com.blaineam.haven.mesh"
    private val strategy = Strategy.P2P_CLUSTER

    private var client: ConnectionsClient? = null
    private var ctx: Context? = null
    private val endpoints = SharedCollections.set()   // Nearby callbacks write, IO sends iterate — see [SharedCollections]

    private val names = NearbyPeerNames()
    private val reassembler = NearbyReassembler()
    /** Endpoints whose Play services refused a payload over 32 KB: send them fragments. */
    private val smallOnly = SharedCollections.set()
    /** Seen by discovery (still advertising), so a failed connection can be asked for again. */
    private val discovered = SharedCollections.set()
    /** payload id → (endpoint, done): a targeted send waiting for its bytes to cross. */
    private val inFlight = java.util.concurrent.ConcurrentHashMap<Long, Pair<String, CompletableDeferred<Boolean>>>()
    private val messageIds = java.util.concurrent.atomic.AtomicLong(java.security.SecureRandom().nextLong())
    @Volatile private var advertiseFailed = false
    @Volatile private var discoveryFailed = false
    @Volatile private var lastRetryMs = 0L

    /** True if at least one nearby peer is currently connected (a post would reach them immediately). */
    fun hasConnectedPeers(): Boolean = endpoints.isNotEmpty()
    var active = false; private set

    /** Outbound bridge: HavenNet calls this to flood a frame to all nearby peers. */
    fun broadcast(frame: ByteArray) {
        val c = client ?: return
        val whole = if (frame.size <= ConnectionsClient.MAX_BYTES_DATA_SIZE) Payload.fromBytes(frame) else null
        for (id in endpoints.toList()) {
            if (whole == null || (frame.size > NearbyFragments.FRAGMENT_BYTES && id in smallOnly)) {
                sendFragments(c, id, frame)
                continue
            }
            runCatching {
                c.sendPayload(id, whole).addOnFailureListener {
                    if (frame.size > NearbyFragments.FRAGMENT_BYTES && id in endpoints) sendFragments(c, id, frame)
                }
            }
        }
    }

    private fun sendFragments(c: ConnectionsClient, endpointId: String, frame: ByteArray) {
        val parts = NearbyFragments.split(frame, messageIds.incrementAndGet()) ?: return
        for (part in parts) runCatching { c.sendPayload(endpointId, Payload.fromBytes(part)) }
    }

    override fun isConnected(accountHex: String): Boolean =
        endpoints.isNotEmpty() && names.endpointsFor(accountHex, endpoints.toList()).isNotEmpty()

    override suspend fun sendTo(accountHex: String, frame: ByteArray): Boolean {
        var delivered = false
        for (id in names.endpointsFor(accountHex, endpoints.toList())) {
            if (sendToEndpoint(id, frame)) delivered = true
        }
        return delivered
    }

    private suspend fun sendToEndpoint(endpointId: String, frame: ByteArray): Boolean {
        val big = frame.size > NearbyFragments.FRAGMENT_BYTES
        if (frame.size <= ConnectionsClient.MAX_BYTES_DATA_SIZE && !(big && endpointId in smallOnly)) {
            if (sendAwait(endpointId, frame)) return true
            if (!big || endpointId !in endpoints) return false
        }
        val parts = NearbyFragments.split(frame, messageIds.incrementAndGet()) ?: return false
        for (part in parts) if (!sendAwait(endpointId, part)) return false
        smallOnly.add(endpointId)
        return true
    }

    /** One payload, awaited until Nearby says it crossed: the sender cannot outrun the link. */
    private suspend fun sendAwait(endpointId: String, bytes: ByteArray): Boolean {
        val c = client ?: return false
        if (endpointId !in endpoints) return false
        val payload = Payload.fromBytes(bytes)
        val done = CompletableDeferred<Boolean>()
        inFlight[payload.id] = endpointId to done
        return try {
            c.sendPayload(endpointId, payload).addOnFailureListener { done.complete(false) }
            withTimeoutOrNull(SEND_TIMEOUT_MS) { done.await() } == true
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (e: Exception) {
            false
        } finally {
            inFlight.remove(payload.id)
        }
    }

    private fun forget(endpointId: String) {
        endpoints.remove(endpointId)
        names.remove(endpointId)
        smallOnly.remove(endpointId)
        reassembler.drop(endpointId)
        for (waiting in inFlight.values) if (waiting.first == endpointId) waiting.second.complete(false)
    }

    /** The runtime permissions Nearby needs. The one place precise location is asked for: Android 10-12
     *  require it (with coarse in the same request, or Android 12 ignores it); 13+ must not. */
    fun runtimePermissions(): Array<String> =
        if (android.os.Build.VERSION.SDK_INT >= 33)
            arrayOf(android.Manifest.permission.BLUETOOTH_ADVERTISE, android.Manifest.permission.BLUETOOTH_CONNECT,
                android.Manifest.permission.BLUETOOTH_SCAN, android.Manifest.permission.NEARBY_WIFI_DEVICES)
        else arrayOf(android.Manifest.permission.ACCESS_FINE_LOCATION, android.Manifest.permission.ACCESS_COARSE_LOCATION)

    /** True if the runtime perms Nearby needs are already granted (so we can auto-start on launch). */
    fun hasPermissions(context: Context): Boolean = runtimePermissions().all {
        androidx.core.content.ContextCompat.checkSelfPermission(context, it) == android.content.pm.PackageManager.PERMISSION_GRANTED
    }

    @Synchronized
    fun start(context: Context) {
        // haven_no_net: nearby is the loudest lane in a test lab — it advertises and discovers over
        // Wi-Fi/Bluetooth, and any other Haven install in range can ask to connect.
        if (HavenOffline.enabled) return
        if (active) return
        val appCtx = context.applicationContext
        ctx = appCtx
        val c = Nearby.getConnectionsClient(appCtx)
        client = c
        active = true
        advertise(c)
        discover(c)
        Log.i(TAG, "nearby mesh started")
    }

    private fun advertise(c: ConnectionsClient) {
        advertiseFailed = false
        rotateBeacon()
        c.startAdvertising(endpointName, SERVICE_ID, lifecycle, AdvertisingOptions.Builder().setStrategy(strategy).build())
            .addOnFailureListener { advertiseFailed = true; Log.w(TAG, "advertise failed: ${it.message}") }
    }

    private fun discover(c: ConnectionsClient) {
        discoveryFailed = false
        c.startDiscovery(SERVICE_ID, discovery, DiscoveryOptions.Builder().setStrategy(strategy).build())
            .addOnFailureListener { discoveryFailed = true; Log.w(TAG, "discovery failed: ${it.message}") }
    }

    /** While something is waiting to cross to a friend: restart whichever half failed to start (a
     *  radio that was off) and ask again for peers seen but not connected. At most once a minute. */
    fun ensureSearching() {
        val c = client ?: return
        val now = System.currentTimeMillis()
        if (!active || now - lastRetryMs < RETRY_GAP_MS) return
        lastRetryMs = now
        if (advertiseFailed) advertise(c)
        if (discoveryFailed) discover(c)
        for (id in discovered.toList()) if (id !in endpoints) c.requestConnection(endpointName, id, lifecycle)
    }

    fun stop() {
        client?.apply { stopAdvertising(); stopDiscovery(); stopAllEndpoints() }
        for (id in endpoints.toList()) forget(id)
        endpoints.clear()
        names.clear()
        discovered.clear()
        smallOnly.clear()
        reassembler.clear()
        SyncMetrics.setNearbyPeers(0)
        active = false
        client = null
    }

    /** Per-DEVICE endpoint name (account id + this device's id) so two of the user's own seed-copies
     *  don't advertise an identical name on the mesh and fail to disambiguate / connect. */
    @Volatile private var beacon: String = ""
    private val endpointName: String
        get() = beacon.ifEmpty { rotateBeacon() }

    /** A new random advertised name; the account id never goes out in the clear. */
    private fun rotateBeacon(): String {
        val nonce = ByteArray(4).also { java.security.SecureRandom().nextBytes(it) }
        return NearbyPeerNames.beaconName(HavenNet.nodeIdHex, nonce).also { beacon = it }
    }

    private val discovery = object : EndpointDiscoveryCallback() {
        override fun onEndpointFound(endpointId: String, info: DiscoveredEndpointInfo) {
            if (info.serviceId == SERVICE_ID) {
                discovered.add(endpointId)
                client?.requestConnection(endpointName, endpointId, lifecycle)
            }
        }
        override fun onEndpointLost(endpointId: String) { discovered.remove(endpointId); forget(endpointId) }
    }

    private val lifecycle = object : ConnectionLifecycleCallback() {
        override fun onConnectionInitiated(endpointId: String, info: ConnectionInfo) {
            names.put(endpointId, info.endpointName)   // unauthenticated: picks a route, nothing more
            client?.acceptConnection(endpointId, payloads)   // trust handled at the Haven crypto layer
        }
        override fun onConnectionResult(endpointId: String, resolution: ConnectionResolution) {
            if (resolution.status.isSuccess) {
                endpoints.add(endpointId)
                SyncMetrics.setNearbyPeers(endpoints.size)   // observable → the connection chip lights up
                HavenNet.onNearbyConnected()   // say hello over the new link
            }
        }
        override fun onDisconnected(endpointId: String) {
            forget(endpointId)
            SyncMetrics.setNearbyPeers(endpoints.size)
        }
    }

    private val payloads = object : PayloadCallback() {
        override fun onPayloadReceived(endpointId: String, payload: Payload) {
            // viaNearby = true: a Hello from an unknown node over proximity must not spawn a request.
            val bytes = payload.asBytes() ?: return
            reassembler.accept(endpointId, bytes)?.let { HavenNet.onInbound(it, viaNearby = true) }
        }
        override fun onPayloadTransferUpdate(endpointId: String, update: PayloadTransferUpdate) {
            val waiting = inFlight[update.payloadId] ?: return
            if (waiting.first != endpointId) return
            when (update.status) {
                PayloadTransferUpdate.Status.SUCCESS -> waiting.second.complete(true)
                PayloadTransferUpdate.Status.FAILURE, PayloadTransferUpdate.Status.CANCELED -> waiting.second.complete(false)
            }
        }
    }
}
