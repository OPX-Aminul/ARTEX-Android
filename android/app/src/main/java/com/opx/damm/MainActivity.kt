package com.opx.damm

import android.app.Activity
import android.content.Intent
import android.graphics.Color
import android.graphics.Typeface
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.ScrollView
import android.widget.TextView

class MainActivity : Activity() {
    private lateinit var root: FrameLayout
    private lateinit var splash: LinearLayout
    private lateinit var stageView: TextView
    private lateinit var detailView: TextView
    private lateinit var progressBar: ProgressBar
    private lateinit var logView: TextView
    private lateinit var logPathView: TextView
    private lateinit var retryButton: Button
    private lateinit var logScroll: ScrollView
    private var web: WebView? = null
    private var loaded = false
    private val handler = Handler(Looper.getMainLooper())
    private val ticker = object : Runnable {
        override fun run() {
            refresh()
            if (!loaded) {
                handler.postDelayed(this, 400)
            }
        }
    }

    private fun dp(value: Int): Int =
        TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value.toFloat(), resources.displayMetrics).toInt()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        buildUi()
        startForegroundService(Intent(this, BackendService::class.java))
        handler.post(ticker)
    }

    private fun buildUi() {
        root = FrameLayout(this)
        root.setBackgroundColor(Color.rgb(7, 11, 20))
        splash = LinearLayout(this)
        splash.orientation = LinearLayout.VERTICAL
        splash.setPadding(dp(20), dp(36), dp(20), dp(20))

        val title = TextView(this).apply {
            text = "OPX Damm"
            textSize = 28f
            setTextColor(Color.rgb(0, 229, 255))
            setTypeface(Typeface.DEFAULT_BOLD)
        }
        splash.addView(title)

        val subtitle = TextView(this).apply {
            text = "Local engine on this phone"
            textSize = 13f
            setTextColor(Color.rgb(150, 165, 185))
            setPadding(0, dp(2), 0, dp(18))
        }
        splash.addView(subtitle)

        stageView = TextView(this).apply {
            text = "Starting engine..."
            textSize = 18f
            setTextColor(Color.WHITE)
            setTypeface(Typeface.DEFAULT_BOLD)
        }
        splash.addView(stageView)

        detailView = TextView(this).apply {
            text = ""
            textSize = 12f
            setTextColor(Color.rgb(170, 185, 205))
            setPadding(0, dp(4), 0, dp(10))
        }
        splash.addView(detailView)

        progressBar = ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal).apply {
            max = 100
            progress = 0
            isIndeterminate = true
        }
        splash.addView(
            progressBar,
            LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(8)),
        )

        logPathView = TextView(this).apply {
            text = "Log file: Download/OPX Damm/artex.log"
            textSize = 11f
            setTextColor(Color.rgb(120, 200, 170))
            setPadding(0, dp(12), 0, dp(4))
        }
        splash.addView(logPathView)

        retryButton = Button(this).apply {
            text = "Retry"
            visibility = View.GONE
        }
        retryButton.setOnClickListener {
            EngineState.failed = ""
            EngineState.running = false
            startForegroundService(Intent(this@MainActivity, BackendService::class.java))
            refresh()
        }
        splash.addView(
            retryButton,
            LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT),
        )

        logScroll = ScrollView(this)
        logView = TextView(this).apply {
            text = "(waiting for log lines)"
            textSize = 10f
            setTextColor(Color.rgb(185, 200, 215))
            typeface = Typeface.MONOSPACE
            setTextIsSelectable(true)
        }
        logScroll.addView(
            logView,
            ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT),
        )
        val scrollLp = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f)
        scrollLp.topMargin = dp(8)
        splash.addView(logScroll, scrollLp)

        root.addView(
            splash,
            FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT),
        )
        setContentView(root)
    }

    private fun refresh() {
        if (loaded) return
        stageView.text = EngineState.stage
        detailView.text = EngineState.detail
        val p = EngineState.progress
        val failed = EngineState.failed
        if (failed.isNotBlank()) {
            stageView.text = "Engine not running"
            stageView.setTextColor(Color.rgb(255, 120, 120))
            progressBar.visibility = View.GONE
            retryButton.visibility = View.VISIBLE
        } else {
            stageView.setTextColor(Color.WHITE)
            progressBar.visibility = View.VISIBLE
            retryButton.visibility = View.GONE
            if (p in 0..100) {
                progressBar.isIndeterminate = false
                progressBar.progress = p
            } else {
                progressBar.isIndeterminate = true
            }
        }
        val tail = EngineState.tail()
        val shown = if (tail.isBlank()) "(waiting for log lines)" else tail
        if (logView.text.toString() != shown) {
            logView.text = shown
            logScroll.post { logScroll.fullScroll(View.FOCUS_DOWN) }
        }
        logPathView.text = "Log file: ${EngineState.logPath}"
        if (EngineState.running && failed.isBlank()) {
            loaded = true
            showWeb()
        }
    }

    private fun showWeb() {
        val view = WebView(this)
        val ws: WebSettings = view.settings
        ws.javaScriptEnabled = true
        ws.domStorageEnabled = true
        ws.databaseEnabled = true
        ws.loadWithOverviewMode = true
        ws.useWideViewPort = true
        ws.allowFileAccess = false
        view.setBackgroundColor(Color.rgb(7, 11, 20))
        view.webViewClient = WebViewClient()
        root.removeAllViews()
        root.addView(
            view,
            FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT),
        )
        view.loadUrl("http://127.0.0.1:8787/")
        web = view
    }

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() {
        val view = web
        if (view != null && view.canGoBack()) {
            view.goBack()
        } else {
            @Suppress("DEPRECATION")
            super.onBackPressed()
        }
    }

    override fun onDestroy() {
        handler.removeCallbacks(ticker)
        super.onDestroy()
    }
}
