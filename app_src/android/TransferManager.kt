package com.touchshare.touchshare

import android.annotation.SuppressLint
import android.content.BroadcastReceiver
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.Uri
import android.net.wifi.WifiManager
import android.net.wifi.p2p.WifiP2pConfig
import android.net.wifi.p2p.WifiP2pManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.MediaStore
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import java.util.zip.CRC32
import kotlin.math.max
import kotlin.math.min

data class FileItem(val uri: Uri, val name: String, val size: Long, val mime: String)

private class Meta(val name: String, val size: Long, val mime: String)

/**
 * File transfer after the Custom NFC touch.
 * Sender = Wi-Fi Direct group owner (credentials derived from its BLE id) + TCP server.
 * Receiver = joins that group by name/passphrase (Android 10+) + TCP client.
 * Protocol: MAGIC, count, [name,size,mime]*, device name  ->  accept byte  ->
 *           per file: raw bytes + CRC32  ->  final ack byte.
 */
@SuppressLint("MissingPermission")
class TransferManager(
    private val ctx: Context,
    private val emit: (Map<String, Any?>) -> Unit
) {
    companion object {
        const val PORT = 8888
        const val MAGIC = 0x54534831
    }

    private val main = Handler(Looper.getMainLooper())
    private val offerQueue = LinkedBlockingQueue<Boolean>()

    @Volatile private var cancelled = false
    @Volatile private var finished = false
    @Volatile private var server: ServerSocket? = null
    @Volatile private var socket: Socket? = null
    private var p2p: WifiP2pManager? = null
    private var channel: WifiP2pManager.Channel? = null
    private var p2pReceiver: BroadcastReceiver? = null
    private var worker: Thread? = null
    private var startTime = 0L
    private var lastProgress = 0L

    private val noop = object : WifiP2pManager.ActionListener {
        override fun onSuccess() {}
        override fun onFailure(reason: Int) {}
    }

    // ---------- helpers ----------
    private fun stage(msg: String) = emit(mapOf("type" to "stage", "msg" to msg))

    private fun finishOk(m: Map<String, Any?>) {
        if (finished) return
        finished = true
        emit(m)
    }

    private fun finishError(msg: String) {
        if (finished) return
        finished = true
        emit(mapOf("type" to "error", "msg" to msg))
    }

    private fun fatal(msg: String) {
        if (!cancelled) finishError(msg)
        try { server?.close() } catch (_: Exception) {}
        try { socket?.close() } catch (_: Exception) {}
    }

    private fun wifiOn(): Boolean {
        val wm = ctx.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
        return wm?.isWifiEnabled == true
    }

    private fun begin() {
        cancelled = false
        finished = false
        offerQueue.clear()
        startTime = SystemClock.elapsedRealtime()
        lastProgress = 0L
    }

    private fun netName(id: String) = "DIRECT-TS-$id"

    private fun passphrase(id: String): String {
        val sb = StringBuilder(id)
        for (i in 0 until id.length / 2) {
            val b = id.substring(i * 2, i * 2 + 2).toInt(16) xor 0x5A
            sb.append("%02X".format(b and 0xFF))
        }
        return sb.toString()
    }

    private fun reasonText(r: Int): String = when (r) {
        WifiP2pManager.P2P_UNSUPPORTED -> "Wi-Fi Direct is not supported on this device."
        WifiP2pManager.BUSY -> "Wi-Fi Direct is busy. Turn Wi-Fi off and on, then try again."
        else -> "Wi-Fi Direct failed (code $r). Make sure Wi-Fi (and Location on Android 10-12) is on."
    }

    private fun progress(done: Long, total: Long, file: String, idx: Int, count: Int, force: Boolean = false) {
        val now = SystemClock.elapsedRealtime()
        if (!force && now - lastProgress < 150) return
        lastProgress = now
        val secs = max(1L, now - startTime).toDouble() / 1000.0
        emit(
            mapOf(
                "type" to "progress", "done" to done, "total" to total, "file" to file,
                "idx" to idx, "count" to count, "speed" to (done / secs)
            )
        )
    }

    private fun sanitize(n: String): String {
        val c = n.replace(Regex("[\\\\/:*?\"<>|\\u0000-\\u001F]"), "_").trim().trimStart('.')
        return if (c.isEmpty()) "file" else c.take(120)
    }

    // ---------- control ----------
    fun respond(accept: Boolean) {
        offerQueue.offer(accept)
    }

    fun cancel() {
        cancelled = true
        offerQueue.offer(false)
        try { socket?.close() } catch (_: Exception) {}
        try { server?.close() } catch (_: Exception) {}
    }

    private fun cleanup() {
        try { socket?.close() } catch (_: Exception) {}
        try { server?.close() } catch (_: Exception) {}
        main.post {
            try { p2pReceiver?.let { ctx.unregisterReceiver(it) } } catch (_: Exception) {}
            p2pReceiver = null
            try {
                val m = p2p
                val ch = channel
                if (m != null && ch != null) {
                    m.cancelConnect(ch, noop)
                    m.removeGroup(ch, noop)
                }
            } catch (_: Exception) {}
        }
    }

    // ---------- Wi-Fi Direct ----------
    private fun initP2p(): Boolean {
        val m = ctx.getSystemService(Context.WIFI_P2P_SERVICE) as? WifiP2pManager ?: return false
        p2p = m
        channel = m.initialize(ctx, Looper.getMainLooper(), null)
        return channel != null
    }

    private fun createGroup(id: String) {
        main.post {
            try {
                if (!initP2p()) {
                    fatal("Wi-Fi Direct is not supported on this device.")
                    return@post
                }
                val m = p2p!!
                val ch = channel!!
                m.removeGroup(ch, noop)
                main.postDelayed({
                    if (cancelled || finished) return@postDelayed
                    try {
                        val cfg = WifiP2pConfig.Builder()
                            .setNetworkName(netName(id))
                            .setPassphrase(passphrase(id))
                            .build()
                        m.createGroup(ch, cfg, object : WifiP2pManager.ActionListener {
                            override fun onSuccess() {}
                            override fun onFailure(reason: Int) {
                                fatal(reasonText(reason))
                            }
                        })
                    } catch (e: Exception) {
                        fatal("Wi-Fi Direct error: ${e.message}")
                    }
                }, 500)
            } catch (e: Exception) {
                fatal("Wi-Fi Direct error: ${e.message}")
            }
        }
    }

    private fun queryInfo(l: WifiP2pManager.ConnectionInfoListener) {
        main.post {
            try {
                val ch = channel
                if (ch != null) p2p?.requestConnectionInfo(ch, l)
            } catch (_: Exception) {}
        }
    }

    private fun postConnect(peerId: String) {
        main.post {
            try {
                val m = p2p
                val ch = channel
                if (m != null && ch != null) {
                    val cfg = WifiP2pConfig.Builder()
                        .setNetworkName(netName(peerId))
                        .setPassphrase(passphrase(peerId))
                        .build()
                    m.connect(ch, cfg, noop)
                }
            } catch (_: Exception) {}
        }
    }

    private fun joinGroup(peerId: String): String {
        val ownerIp = AtomicReference<String?>(null)
        val latch = CountDownLatch(1)
        val infoListener = WifiP2pManager.ConnectionInfoListener { info ->
            val addr = info?.groupOwnerAddress
            if (info != null && info.groupFormed && !info.isGroupOwner && addr != null) {
                ownerIp.set(addr.hostAddress)
                latch.countDown()
            }
        }
        val rcv = object : BroadcastReceiver() {
            override fun onReceive(c: Context?, i: Intent?) {
                queryInfo(infoListener)
            }
        }
        p2pReceiver = rcv
        val filter = IntentFilter(WifiP2pManager.WIFI_P2P_CONNECTION_CHANGED_ACTION)
        main.post {
            try {
                if (Build.VERSION.SDK_INT >= 33) {
                    ctx.registerReceiver(rcv, filter, Context.RECEIVER_NOT_EXPORTED)
                } else {
                    ctx.registerReceiver(rcv, filter)
                }
                if (!initP2p()) {
                    fatal("Wi-Fi Direct is not supported on this device.")
                } else {
                    val m = p2p!!
                    val ch = channel!!
                    m.cancelConnect(ch, noop)
                    m.removeGroup(ch, noop)
                }
            } catch (e: Exception) {
                fatal("Wi-Fi Direct error: ${e.message}")
            }
        }
        val deadline = SystemClock.elapsedRealtime() + 35000
        var nextConnect = SystemClock.elapsedRealtime() + 1200
        var nextQuery = 0L
        while (!cancelled && !finished && SystemClock.elapsedRealtime() < deadline) {
            if (latch.await(300, TimeUnit.MILLISECONDS)) break
            val now = SystemClock.elapsedRealtime()
            if (now >= nextConnect) {
                nextConnect = now + 9000
                postConnect(peerId)
            }
            if (now >= nextQuery) {
                nextQuery = now + 2000
                queryInfo(infoListener)
            }
        }
        return ownerIp.get()
            ?: throw IOException("Could not join the other device. Touch again and make sure Wi-Fi is on.")
    }

    private fun connectSocket(ip: String): Socket {
        val deadline = SystemClock.elapsedRealtime() + 25000
        var last: Exception? = null
        while (!cancelled && SystemClock.elapsedRealtime() < deadline) {
            val s = Socket()
            try {
                s.connect(InetSocketAddress(ip, PORT), 3000)
                s.tcpNoDelay = true
                return s
            } catch (e: IOException) {
                last = e
                try { s.close() } catch (_: Exception) {}
                Thread.sleep(600)
            }
        }
        throw IOException("Could not reach the other device (${last?.message ?: "timeout"}).")
    }

    // ---------- sender ----------
    fun startSend(files: List<FileItem>, myId: String) {
        begin()
        worker = Thread {
            try {
                if (!wifiOn()) throw IOException("Wi-Fi is off. Turn Wi-Fi on and try again.")
                val srv = ServerSocket()
                srv.reuseAddress = true
                srv.bind(InetSocketAddress(PORT))
                server = srv
                stage("Starting Wi-Fi Direct...")
                createGroup(myId)
                stage("Waiting for the other device...")
                srv.soTimeout = 45000
                val s = try {
                    srv.accept()
                } catch (e: SocketTimeoutException) {
                    throw IOException("The other device did not connect. Try again.")
                }
                socket = s
                runSender(s, files)
            } catch (e: Exception) {
                if (!cancelled) finishError(e.message ?: "Transfer failed")
            } finally {
                try { Thread.sleep(400) } catch (_: InterruptedException) {}
                cleanup()
            }
        }.also { it.start() }
    }

    private fun runSender(s: Socket, files: List<FileItem>) {
        s.soTimeout = 120000
        val out = DataOutputStream(BufferedOutputStream(s.getOutputStream(), 65536))
        val inp = DataInputStream(BufferedInputStream(s.getInputStream()))
        out.writeInt(MAGIC)
        out.writeInt(files.size)
        for (f in files) {
            out.writeUTF(f.name)
            out.writeLong(f.size)
            out.writeUTF(f.mime)
        }
        out.writeUTF(Build.MODEL ?: "Android")
        out.flush()
        stage("Waiting for the other device to accept...")
        if (inp.readByte().toInt() != 1) {
            finishOk(mapOf("type" to "declined"))
            return
        }
        val total = files.sumOf { it.size }
        var sent = 0L
        startTime = SystemClock.elapsedRealtime()
        val buf = ByteArray(64 * 1024)
        for ((i, f) in files.withIndex()) {
            val crc = CRC32()
            val ins = ctx.contentResolver.openInputStream(f.uri)
                ?: throw IOException("Cannot open ${f.name}")
            ins.use {
                var remaining = f.size
                while (remaining > 0) {
                    if (cancelled) throw IOException("Cancelled")
                    val n = it.read(buf, 0, min(buf.size.toLong(), remaining).toInt())
                    if (n < 0) throw IOException("Could not read ${f.name}")
                    out.write(buf, 0, n)
                    crc.update(buf, 0, n)
                    remaining -= n
                    sent += n
                    progress(sent, total, f.name, i + 1, files.size)
                }
            }
            out.writeLong(crc.value)
            out.flush()
        }
        if (inp.readByte().toInt() != 1) throw IOException("The other device reported a problem.")
        progress(sent, total, "", files.size, files.size, true)
        finishOk(mapOf("type" to "done", "role" to "send", "count" to files.size, "bytes" to total))
    }

    // ---------- receiver ----------
    fun startReceive(peerId: String) {
        begin()
        worker = Thread {
            try {
                if (!wifiOn()) throw IOException("Wi-Fi is off. Turn Wi-Fi on and try again.")
                stage("Joining Wi-Fi Direct...")
                val ip = joinGroup(peerId)
                stage("Connecting...")
                val s = connectSocket(ip)
                socket = s
                runReceiver(s)
            } catch (e: Exception) {
                if (!cancelled) finishError(e.message ?: "Transfer failed")
            } finally {
                try { Thread.sleep(400) } catch (_: InterruptedException) {}
                cleanup()
            }
        }.also { it.start() }
    }

    private fun createItem(name: String, mime: String): Uri {
        val (collection, rel) = when {
            mime.startsWith("image/") -> Pair(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, "Pictures/TouchShare")
            mime.startsWith("video/") -> Pair(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, "Movies/TouchShare")
            mime.startsWith("audio/") -> Pair(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, "Music/TouchShare")
            else -> Pair(MediaStore.Downloads.EXTERNAL_CONTENT_URI, "Download/TouchShare")
        }
        val v = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, name)
            put(MediaStore.MediaColumns.MIME_TYPE, mime)
            put(MediaStore.MediaColumns.RELATIVE_PATH, rel)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        return ctx.contentResolver.insert(collection, v)
            ?: throw IOException("Could not create $name in storage.")
    }

    private fun runReceiver(s: Socket) {
        s.soTimeout = 120000
        val inp = DataInputStream(BufferedInputStream(s.getInputStream(), 65536))
        val out = DataOutputStream(BufferedOutputStream(s.getOutputStream()))
        if (inp.readInt() != MAGIC) throw IOException("The other device is not running TouchShare.")
        val count = inp.readInt()
        if (count < 1 || count > 1000) throw IOException("Invalid transfer request.")
        val metas = ArrayList<Meta>()
        var total = 0L
        for (i in 0 until count) {
            val n = sanitize(inp.readUTF())
            val sz = inp.readLong()
            val mt = inp.readUTF().ifEmpty { "application/octet-stream" }
            if (sz < 0) throw IOException("Invalid file size.")
            metas.add(Meta(n, sz, mt))
            total += sz
        }
        val from = inp.readUTF()
        emit(
            mapOf(
                "type" to "offer", "from" to from, "total" to total,
                "files" to metas.map { mapOf("name" to it.name, "size" to it.size, "mime" to it.mime) }
            )
        )
        val accepted = offerQueue.poll(90, TimeUnit.SECONDS) ?: false
        out.writeByte(if (accepted) 1 else 0)
        out.flush()
        if (!accepted) {
            finishOk(mapOf("type" to "declined"))
            return
        }
        startTime = SystemClock.elapsedRealtime()
        val resolver = ctx.contentResolver
        val saved = ArrayList<Map<String, Any?>>()
        val buf = ByteArray(64 * 1024)
        var received = 0L
        for ((i, m) in metas.withIndex()) {
            val uri = createItem(m.name, m.mime)
            var ok = false
            try {
                val crc = CRC32()
                val os = resolver.openOutputStream(uri) ?: throw IOException("Cannot write ${m.name}")
                os.use {
                    var remaining = m.size
                    while (remaining > 0) {
                        if (cancelled) throw IOException("Cancelled")
                        val n = inp.read(buf, 0, min(buf.size.toLong(), remaining).toInt())
                        if (n < 0) throw IOException("Connection lost during ${m.name}")
                        it.write(buf, 0, n)
                        crc.update(buf, 0, n)
                        remaining -= n
                        received += n
                        progress(received, total, m.name, i + 1, metas.size)
                    }
                }
                val theirs = inp.readLong()
                if (theirs != crc.value) throw IOException("\"${m.name}\" arrived damaged. Please try again.")
                val v = ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }
                resolver.update(uri, v, null, null)
                ok = true
            } finally {
                if (!ok) {
                    try { resolver.delete(uri, null, null) } catch (_: Exception) {}
                }
            }
            saved.add(mapOf("name" to m.name, "size" to m.size, "mime" to m.mime, "uri" to uri.toString()))
        }
        out.writeByte(1)
        out.flush()
        progress(received, total, "", metas.size, metas.size, true)
        finishOk(mapOf("type" to "done", "role" to "receive", "files" to saved))
    }
}
