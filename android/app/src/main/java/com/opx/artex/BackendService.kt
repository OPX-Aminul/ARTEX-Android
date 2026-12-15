package com.opx.artex

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.os.Build
import android.os.IBinder
import java.io.File

/**
 * Runs the Go ARTEX backend as a foreground service.
 *
 * The engine binary ships as jniLibs/arm64-v8a/libartex.so so Android packages
 * it as a native library. On first start it is copied to files/bin/artex and
 * executed with a private SQLite database and key directory. Agent tools run
 * through /system/bin/sh (sandbox mode "off").
 */
class BackendService : Service() {
    private var proc: Process? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val ch = NotificationChannel("artex", "ARTEX engine", NotificationManager.IMPORTANCE_LOW)
            getSystemService(NotificationManager::class.java).createNotificationChannel(ch)
            val n = Notification.Builder(this, "artex")
                .setContentTitle("ARTEX is running")
                .setContentText("Local engine on 127.0.0.1:8787")
                .setSmallIcon(android.R.drawable.stat_notify_sync)
                .build()
            startForeground(1, n)
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (proc == null) {
            try {
                startEngine()
            } catch (e: Exception) {
                val log = File(filesDir, "artex.log")
                log.appendText("start failed: ${e.message}\n")
            }
        }
        return START_STICKY
    }

    private fun startEngine() {
        val files = filesDir
        val binDir = File(files, "bin").apply { mkdirs() }
        val bin = File(binDir, "artex")
        val nativeLib = File(applicationInfo.nativeLibraryDir, "libartex.so")
        nativeLib.copyTo(bin, overwrite = true)
        bin.setExecutable(true, false)

        val skillsDir = File(files, "skills")
        if (!skillsDir.exists()) {
            extractAssetTree("skills", skillsDir)
        }
        val dataDir = File(files, "data").apply { mkdirs() }
        val keysDir = File(files, "keys").apply { mkdirs() }
        val tmpDir = File(files, "tmp").apply { mkdirs() }
        val dbPath = File(files, "artex.db").absolutePath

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
        pb.redirectOutput(ProcessBuilder.Redirect.appendTo(File(files, "artex.log")))

        val env = pb.environment()
        env["HOME"] = files.absolutePath
        env["TMPDIR"] = tmpDir.absolutePath
        env["ARTEX_DB"] = "sqlite"
        env["ARTEX_PG_DSN"] = dbPath
        env["ARTEX_JWT_KEY_DIR"] = keysDir.absolutePath
        env["ARTEX_SKILL_DIR"] = skillsDir.absolutePath
        env["ARTEX_ALLOW_UNISOLATED"] = "1"
        env["ARTEX_SANDBOX"] = "off"
        env["PATH"] = listOf(
            binDir.absolutePath,
            "/system/bin",
            "/system/xbin",
            "/vendor/bin",
            "/product/bin",
        ).joinToString(":")

        proc = pb.start()
    }

    private fun extractAssetTree(assetPath: String, out: File) {
        val children = try {
            assets.list(assetPath)
        } catch (e: Exception) {
            null
        }
        if (children == null || children.isEmpty()) {
            out.parentFile?.mkdirs()
            assets.open(assetPath).use { input ->
                out.outputStream().use { output -> input.copyTo(output) }
            }
            return
        }
        out.mkdirs()
        for (name in children) {
            extractAssetTree("$assetPath/$name", File(out, name))
        }
    }

    override fun onDestroy() {
        proc?.destroy()
        proc = null
        super.onDestroy()
    }
}
