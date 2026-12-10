package com.isvisoft.flutter_screen_recording

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothServerSocket
import android.bluetooth.BluetoothSocket
import android.content.Context
import android.content.pm.PackageManager
import android.net.LocalServerSocket
import android.net.LocalSocket
import android.os.Build
import android.util.Log
import androidx.core.content.ContextCompat
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList

/**
 * Phone-side Bluetooth Classic (RFCOMM / SPP) relay for MLRC ACCS.
 *
 * Android's SELinux policy forbids app-native code from creating raw
 * Bluetooth sockets, so Kotlin owns both ends of the bridge:
 *   - the RFCOMM socket to the PC (the phone is always the SPP server), and
 *   - an abstract Unix socket ("mlrc_bt_relay") the Rust BtRelayTransport
 *     connects to with AF_UNIX path b"\0mlrc_bt_relay".
 * Bytes are pumped in both directions on independent threads, so either
 * side may act as the frame sender over the same session.
 */
class BluetoothRelay(private val context: Context) {
    companion object {
        private const val TAG = "MlrcBluetoothRelay"
        val SPP_UUID: UUID = UUID.fromString("00001101-0000-0000-8000-00805F9B34FB")
        const val RELAY_NAME = "mlrc_bt_relay"
    }

    private var rfcommServer: BluetoothServerSocket? = null
    private var relayServer: LocalServerSocket? = null
    private var acceptThread: Thread? = null
    private var rfcommSocket: BluetoothSocket? = null
    private var relaySocket: LocalSocket? = null
    private val pumpThreads = CopyOnWriteArrayList<Thread>()

    @Volatile
    private var running = false

    val isRunning: Boolean
        get() = running

    fun hasConnectPermission(): Boolean =
        // Below Android 12 there is no BLUETOOTH_CONNECT at all; the legacy
        // BLUETOOTH permission (maxSdk 30 in the manifest) is install-time
        // granted, so the relay is always allowed there. Checking
        // BLUETOOTH_CONNECT on those devices would deny it as unknown.
        Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
            ContextCompat.checkSelfPermission(context, Manifest.permission.BLUETOOTH_CONNECT) ==
            PackageManager.PERMISSION_GRANTED

    private fun requirePermission() {
        if (!hasConnectPermission()) {
            throw SecurityException(
                "android.permission.BLUETOOTH_CONNECT is not granted; grant it with: " +
                    "adb shell pm grant ${context.packageName} android.permission.BLUETOOTH_CONNECT"
            )
        }
    }

    private fun adapter(): BluetoothAdapter {
        val manager = context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager
            ?: throw IllegalStateException("this device has no Bluetooth adapter")
        return manager.adapter
            ?: throw IllegalStateException("Bluetooth is unavailable or switched off")
    }

    /** Bonded devices, as `[{name, address}]`. Requires BLUETOOTH_CONNECT. */
    @SuppressLint("MissingPermission") // enforced by requirePermission()
    fun bondedDevices(): List<Map<String, String>> {
        requirePermission()
        return adapter().bondedDevices.map { device ->
            mapOf(
                "name" to (device.name ?: "unnamed device"),
                "address" to device.address
            )
        }
    }

    /**
     * Opens the SPP server socket and the abstract relay socket, then
     * services connections forever in the background. Idempotent.
     */
    @SuppressLint("MissingPermission") // enforced by requirePermission()
    @Synchronized
    fun start() {
        if (running) return
        requirePermission()
        val adapter = adapter()
        if (!adapter.isEnabled) {
            throw IllegalStateException("Bluetooth is switched off on the phone")
        }
        running = true
        try {
            relayServer = LocalServerSocket(RELAY_NAME)
            rfcommServer = adapter.listenUsingInsecureRfcommWithServiceRecord("MLRC ACCS", SPP_UUID)
            Log.i(TAG, "SPP server listening; relay socket @$RELAY_NAME ready")
        } catch (e: IOException) {
            stop()
            throw e
        }
        acceptThread = Thread({ acceptLoop() }, "mlrc-bt-accept").apply { isDaemon = true; start() }
    }

    @Synchronized
    fun stop() {
        running = false
        closeQuietly(rfcommServer)
        rfcommServer = null
        closeQuietly(relayServer)
        relayServer = null
        closeQuietly(rfcommSocket)
        rfcommSocket = null
        closeQuietly(relaySocket)
        relaySocket = null
        val pumps = pumpThreads.toList()
        for (thread in pumps) {
            thread.interrupt()
        }
        for (thread in pumps) {
            joinQuietly(thread, 1_000)
        }
        pumpThreads.clear()
        val accept = acceptThread
        accept?.interrupt()
        if (accept != null && accept != Thread.currentThread()) {
            joinQuietly(accept, 1_000)
        }
        acceptThread = null
    }

    private fun acceptLoop() {
        try {
            while (running) {
                // Rust (BtRelayTransport) retries until this accepts; it is
                // the local end of the bridge.
                val relay = relayServer!!.accept()
                if (!running) {
                    closeQuietly(relay)
                    break
                }
                relaySocket = relay
                // The PC connects as the RFCOMM client; this blocks until it does.
                val rfcomm = rfcommServer!!.accept()
                if (!running) {
                    closeQuietly(relay)
                    closeQuietly(rfcomm)
                    break
                }
                rfcommSocket = rfcomm
                Log.i(TAG, "RFCOMM session up with ${rfcomm.remoteDevice.address}; pumping both directions")
                pumpSession(rfcomm, relay)
            }
        } catch (e: IOException) {
            if (running) {
                Log.w(TAG, "relay accept loop stopped: ${e.message}")
            }
        } catch (_: InterruptedException) {
            // stop() interrupts the accept thread while it waits in pumpSession.
            Thread.currentThread().interrupt()
        }
    }

    private fun pumpSession(rfcomm: BluetoothSocket, relay: LocalSocket) {
        val rx = Thread(
            { copyStream("bt-to-relay", rfcomm.inputStream, relay.outputStream) },
            "mlrc-bt-rx"
        ).apply { isDaemon = true }
        val tx = Thread(
            { copyStream("relay-to-bt", relay.inputStream, rfcomm.outputStream) },
            "mlrc-bt-tx"
        ).apply { isDaemon = true }
        pumpThreads.addAll(listOf(rx, tx))
        rx.start()
        tx.start()
        // Bound the wait: a half-dead bridge (Rust closed the relay socket
        // while the PC's RFCOMM end stayed silent) would otherwise leave a
        // pump thread blocked in read() forever, freezing the accept loop
        // and blocking the next session. Closing the sockets makes the
        // blocked copies throw — Android unblocks pending reads on close —
        // which copyStream absorbs as an ended stream.
        while (running && rx.isAlive && tx.isAlive) {
            try {
                Thread.sleep(100)
            } catch (_: InterruptedException) {
                break
            }
        }
        closeQuietly(rfcomm)
        closeQuietly(relay)
        joinQuietly(rx, 1_000)
        joinQuietly(tx, 1_000)
        pumpThreads.remove(rx)
        pumpThreads.remove(tx)
        rfcommSocket = null
        relaySocket = null
        if (running) {
            Log.i(TAG, "RFCOMM session closed; waiting for the next one")
        }
    }

    private fun joinQuietly(thread: Thread, timeoutMs: Long) {
        try {
            thread.join(timeoutMs)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        }
    }

    private fun copyStream(label: String, input: InputStream, output: OutputStream) {
        val buffer = ByteArray(8192)
        try {
            while (running) {
                val read = input.read(buffer)
                if (read < 0) break
                output.write(buffer, 0, read)
                output.flush()
            }
        } catch (e: IOException) {
            if (running) {
                Log.d(TAG, "$label stream ended: ${e.message}")
            }
        }
    }

    private fun closeQuietly(closable: java.io.Closeable?) {
        try {
            closable?.close()
        } catch (_: IOException) {
        }
    }
}
