package com.opx.damm

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.ContentValues
import android.content.ContentUris
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.IBinder
import android.os.PowerManager
import android.provider.MediaStore
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread
import kotlin.math.max

/**
 * Runs the Go engine as a foreground service.
 *
 * The engine ships as jniLibs/arm64-v8a/libartex.so. Android unpacks it into
 * applicationInfo.nativeLibraryDir, the only directory an app targeting
 * API 29+ may execute from. The binary is executed there directly; it is not
 * copied to filesDir (which is not executable).
 */
class BackendService : Service() {
    @Volatile private var proc: Process? = null
    @Volatile private var destroying = false
    private val busy = AtomicBoolean(false)
    private var mirrorThread: Thread? = null
    private var logFile: File? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private val channelId = "opx_engine"

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val ch = NotificationChannel(channelId, "OPX Damm engine", NotificationManager.IMPORTANCE_LOW)
        ch.setShowBadge(false)
        nm.createNotificationChannel(ch)
        startForeground(1, buildNotification("OPX Damm", "Engine is starting..."))
        try {
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "OPXDamm:engine")
            wakeLock?.setReferenceCounted(false)
            wakeLock?.acquire()
        } catch (_: Exception) {
        }
        EngineState.logPath = publicLogLabel()
        startMirror()
    }

    private fun buildNotification(title: String, text: String): Notification {
        val intent = Intent(this, MainActivity::class.java)
        intent.flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        val pi = PendingIntent.getActivity(this, 0, intent, flags)
        return Notification.Builder(this, channelId)
            .setContentTitle(title)
            .setContentText(text)
            .setSmallIcon(R.drawable.ic_stat_engine)
            .setContentIntent(pi)
            .setOngoing(true)
            .build()
    }

    private fun updateNotification(title: String, text: String) {
        try {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.notify(1, buildNotification(title, text))
        } catch (_: Exception) {
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val p = proc
        if (p != null && p.isAlive) {
            return START_STICKY
        }
        if (busy.compareAndSet(false, true)) {
            thread(name = "opx-engine-start") {
                try {
                    startEngine()
                } catch (t: Throwable) {
                    fail("Start failed: ${t.javaClass.simpleName}: ${t.message}")
                } finally {
                    busy.set(false)
                }
            }
        }
        return START_STICKY
    }

    private fun startEngine() {
        EngineState.failed = ""
        EngineState.running = false
        EngineState.clearLog()
        val files = filesDir
        val log = File(files, "artex.log")
        logFile = log
        try {
            if (log.exists() && log.length() > 512 * 1024) {
                log.writeText(log.readText().takeLast(128 * 1024))
            }
        } catch (_: Exception) {
        }
        appendLog("=== OPX Damm engine start ${stamp()} ===")
        appendLog("device: ${Build.MANUFACTURER} ${Build.MODEL}, Android ${Build.VERSION.RELEASE} (SDK ${Build.VERSION.SDK_INT}), ${Build.SUPPORTED_ABIS.joinToString(",")}")
        appendLog("app version: ${versionName()}")

        EngineState.update("Checking engine binary", 5)
        val bin = File(applicationInfo.nativeLibraryDir, "libartex.so")
        val exists = bin.exists() && bin.length() > 0
        appendLog("engine binary: ${bin.absolutePath} exists=$exists size=${bin.length()}")
        if (!exists) {
            fail("Engine binary not found in ${applicationInfo.nativeLibraryDir}")
            return
        }

        EngineState.update("Extracting bundled skills", 10, "Reading package assets")
        val skillsDir = File(files, "skills")
        val skillAssets = listAssets("skills")
        val markerValue = "${versionName()}-${skillAssets.size}"
        val marker = File(files, "skills.version")
        val markerOk = marker.exists() && marker.readText().trim() == markerValue
        if (!skillsDir.exists() || !markerOk) {
            skillsDir.mkdirs()
            var done = 0
            for (item in skillAssets) {
                val out = File(skillsDir, item.second)
                out.parentFile?.mkdirs()
                assets.open(item.first).use { input ->
                    out.outputStream().use { output -> input.copyTo(output) }
                }
                done++
                if (done == skillAssets.size || done % 2 == 0) {
                    val pct = 10 + (done * 25 / max(1, skillAssets.size))
                    EngineState.update("Extracting bundled skills", pct, "${item.second} ($done/${skillAssets.size})")
                }
            }
            marker.writeText(markerValue)
            appendLog("extracted skills: ${skillAssets.size} files -> ${skillsDir.absolutePath}")
        } else {
            EngineState.update("Bundled skills ready", 35, "${skillAssets.size} files")
            appendLog("skills already extracted: ${skillAssets.size} files")
        }

        EngineState.update("Preparing secure network settings", 40)
        val certBundle = File(files, "cacerts.pem")
        val certCount = buildCertBundle(certBundle)
        appendLog("system CA bundle: ${certBundle.absolutePath} certs=$certCount")
        val dnsServers = collectDnsServers()
        appendLog("dns servers: ${dnsServers.joinToString(",")}")

        val dataDir = File(files, "data").apply { mkdirs() }
        val keysDir = File(files, "keys").apply { mkdirs() }
        val tmpDir = File(files, "tmp").apply { mkdirs() }
        val dbPath = File(files, "opx-damm.db").absolutePath

        EngineState.update("Starting engine", 50, bin.absolutePath)
        val pb = ProcessBuilder(
            bin.absolutePath,
            "-addr", "127.0.0.1:8787",
            "-proxy", "",
            "-data", dataDir.absolutePath,
            "-exec-uid", "-1",
            "-exec-gid", "-1",
        )
        pb.directory(files)
        pb.redirectErrorStream(true)
        val env = pb.environment()
        env["HOME"] = files.absolutePath
        env["TMPDIR"] = tmpDir.absolutePath
        env["ARTEX_DB"] = "sqlite"
        env["ARTEX_PG_DSN"] = dbPath
        env["ARTEX_JWT_KEY_DIR"] = keysDir.absolutePath
        env["ARTEX_SKILL_DIR"] = skillsDir.absolutePath
        env["ARTEX_ALLOW_UNISOLATED"] = "1"
        env["ARTEX_SANDBOX"] = "off"
        env["ARTEX_NO_AUTH"] = "1"
        if (certCount > 0) {
            env["SSL_CERT_FILE"] = certBundle.absolutePath
        }
        if (dnsServers.isNotEmpty()) {
            env["ARTEX_DNS_SERVERS"] = dnsServers.joinToString(",")
        }
        env["PATH"] = "/system/bin:/system/xbin:/vendor/bin:/product/bin"

        appendLog("starting engine on 127.0.0.1:8787")
        val p = pb.start()
        proc = p
        thread(name = "opx-engine-log") { pumpOutput(p) }
        thread(name = "opx-engine-watch") {
            val code = try {
                p.waitFor()
            } catch (_: InterruptedException) {
                -999
            }
            appendLog("engine exited code=$code")
            if (!destroying) {
                EngineState.running = false
                if (EngineState.failed.isBlank()) {
                    EngineState.failed = "Engine stopped (exit code $code)."
                }
                updateNotification("OPX Damm stopped", "Tap to open and see the log")
            }
        }
        pollHealth(p)
    }

    private fun pumpOutput(p: Process) {
        try {
            val reader = p.inputStream.bufferedReader()
            while (true) {
                val line = reader.readLine() ?: break
                appendLog(line)
            }
        } catch (_: Exception) {
        }
    }

    @Synchronized
    private fun appendLog(line: String) {
        EngineState.log(line)
        try {
            logFile?.appendText(line + "\n")
        } catch (_: Exception) {
        }
    }

    private fun pollHealth(p: Process) {
        EngineState.update("Waiting for engine", 70, "http://127.0.0.1:8787")
        val deadline = System.currentTimeMillis() + 180_000L
        while (System.currentTimeMillis() < deadline && !destroying) {
            if (!p.isAlive) {
                return
            }
            if (healthOk()) {
                EngineState.running = true
                EngineState.update("Engine ready", 100, "http://127.0.0.1:8787")
                appendLog("engine health check OK")
                updateNotification("OPX Damm is running", "Engine on 127.0.0.1:8787")
                return
            }
            try {
                Thread.sleep(500)
            } catch (_: InterruptedException) {
                return
            }
        }
        if (!destroying && p.isAlive) {
            EngineState.failed = "Engine did not answer health check in time."
            appendLog("ERROR: health check timed out")
        }
    }

    private fun healthOk(): Boolean {
        return try {
            val conn = URL("http://127.0.0.1:8787/api/health").openConnection() as HttpURLConnection
            conn.connectTimeout = 1500
            conn.readTimeout = 1500
            val code = conn.responseCode
            conn.disconnect()
            code == 200
        } catch (_: Exception) {
            false
        }
    }

    private fun listAssets(prefix: String): List<Pair<String, String>> {
        val out = ArrayList<Pair<String, String>>()
        fun walk(path: String, rel: String) {
            val kids: Array<String>? = try {
                assets.list(path)
            } catch (_: Exception) {
                null
            }
            if (kids == null || kids.isEmpty()) {
                out.add(path to rel)
                return
            }
            for (k in kids) {
                val childRel = if (rel.isEmpty()) k else "$rel/$k"
                walk("$path/$k", childRel)
            }
        }
        walk(prefix, "")
        return out
    }

    private fun buildCertBundle(out: File): Int {
        val dirs = listOf(
            "/system/etc/security/cacerts",
            "/apex/com.android.conscrypt/certificates",
            "/product/etc/security/cacerts",
        )
        val sb = StringBuilder()
        var count = 0
        val seen = HashSet<String>()
        for (d in dirs) {
            val files = try {
                File(d).listFiles()
            } catch (_: Exception) {
                null
            } ?: continue
            for (f in files) {
                try {
                    if (!f.isFile || !f.canRead()) continue
                    val text = f.readText()
                    if (!text.contains("BEGIN CERTIFICATE")) continue
                    if (!seen.add(text)) continue
                    sb.append(text.trim()).append("\n")
                    count++
                } catch (_: Exception) {
                }
            }
        }
        if (count > 0) {
            try {
                out.writeText(sb.toString())
            } catch (_: Exception) {
                return 0
            }
        }
        return count
    }

    private fun collectDnsServers(): List<String> {
        val list = ArrayList<String>()
        try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            val network = cm.activeNetwork
            if (network != null) {
                val lp = cm.getLinkProperties(network)
                lp?.dnsServers?.forEach { addr ->
                    val raw = addr.hostAddress
                    if (!raw.isNullOrBlank()) {
                        val h = raw.substringBefore('%')
                        if (!h.startsWith("fe80", ignoreCase = true) && !list.contains(h)) {
                            list.add(h)
                        }
                    }
                }
            }
        } catch (_: Exception) {
        }
        for (fallback in listOf("8.8.8.8", "1.1.1.1")) {
            if (!list.contains(fallback)) {
                list.add(fallback)
            }
        }
        return list
    }

    private fun versionName(): String {
        return try {
            packageManager.getPackageInfo(packageName, 0).versionName ?: "?"
        } catch (_: Exception) {
            "?"
        }
    }

    private fun publicLogLabel(): String {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            "Download/OPX Damm/artex.log"
        } else {
            "Android/data/$packageName/files/Download/OPX Damm/artex.log"
        }
    }

    private fun startMirror() {
        if (mirrorThread != null) return
        mirrorThread = thread(name = "opx-log-mirror", isDaemon = true) {
            while (!destroying) {
                try {
                    mirrorLog()
                } catch (_: Exception) {
                }
                try {
                    Thread.sleep(1500)
                } catch (_: InterruptedException) {
                    break
                }
            }
        }
    }

    private fun mirrorLog() {
        val file = logFile ?: return
        if (!file.exists()) return
        val text = file.readText()
        val cut = if (text.length > 300_000) text.substring(text.length - 300_000) else text
        val bytes = cut.toByteArray(Charsets.UTF_8)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val resolver = contentResolver
            val collection = MediaStore.Downloads.EXTERNAL_CONTENT_URI
            val relPath = Environment.DIRECTORY_DOWNLOADS + "/OPX Damm/"
            var uri: Uri? = null
            try {
                resolver.query(
                    collection,
                    arrayOf(MediaStore.Downloads._ID),
                    "${MediaStore.Downloads.DISPLAY_NAME}=? AND ${MediaStore.Downloads.RELATIVE_PATH}=?",
                    arrayOf("artex.log", relPath),
                    null,
                )?.use { c ->
                    if (c.moveToFirst()) {
                        uri = ContentUris.withAppendedId(collection, c.getLong(0))
                    }
                }
            } catch (_: Exception) {
            }
            if (uri == null) {
                val values = ContentValues().apply {
                    put(MediaStore.Downloads.DISPLAY_NAME, "artex.log")
                    put(MediaStore.Downloads.MIME_TYPE, "text/plain")
                    put(MediaStore.Downloads.RELATIVE_PATH, relPath)
                    put(MediaStore.Downloads.IS_PENDING, 1)
                }
                uri = resolver.insert(collection, values)
                if (uri != null) {
                    resolver.openOutputStream(uri!!, "w")?.use { it.write(bytes) }
                    val done = ContentValues().apply {
                        put(MediaStore.Downloads.IS_PENDING, 0)
                    }
                    resolver.update(uri!!, done, null, null)
                    return
                }
            }
            if (uri != null) {
                resolver.openOutputStream(uri!!, "wt")?.use { it.write(bytes) }
            }
        } else {
            val base = getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS) ?: return
            val dir = File(base, "OPX Damm").apply { mkdirs() }
            File(dir, "artex.log").writeText(cut)
        }
    }

    private fun fail(message: String) {
        appendLog("ERROR: $message")
        EngineState.failed = message
        EngineState.running = false
        EngineState.update("Engine failed", -1, message)
        updateNotification("OPX Damm failed", "Tap to see the error and log")
    }

    private fun stamp(): String =
        SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.US).format(Date())

    override fun onDestroy() {
        destroying = true
        try {
            mirrorLog()
        } catch (_: Exception) {
        }
        proc?.destroy()
        proc = null
        EngineState.running = false
        try {
            wakeLock?.release()
        } catch (_: Exception) {
        }
        wakeLock = null
        super.onDestroy()
    }
}
