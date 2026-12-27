// JetTrace RC app :: MainActivity.kt
//
// Home screen (loggers found nearby, OneDrive) -> the logger's own web pages in a WebView.
// The pages are bundled in the app (the same data/index.html the logger serves over WiFi).
// Every fetch() the pages make goes through a small JavaScript shim to the Bridge below:
//   - logger connected: the request crosses Bluetooth (Malcolm Messiter's HTTP-over-BLE
//     framing, see LoggerBle.kt), and flight lists, logs and heli names are copied to the
//     phone on the way past;
//   - logger not connected: the request is answered from the copies on the phone, so
//     Fleet, Flights and Trends still work.
// After each connection every flight the phone hasn't got is copied (summary, log and the raw
// ECU dump), the logger is told which flights the phone now holds (so its rolling store can
// remove those first when it runs out of room), and a backup is made (Backups.kt). New flights
// are also queued for OneDrive (OneDrive.kt) if the owner signed in.
//
// The shim and the WebView handling follow Malcolm's RXV2App MainActivity (GPL-3.0-or-later,
// used with his permission). GPL-3.0-or-later.

package com.usaheliman.jetcatlogger

import android.Manifest
import android.annotation.SuppressLint
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Typeface
import android.net.ConnectivityManager
import android.net.Network
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.util.Base64
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.webkit.*
import android.widget.*
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.FileProvider
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.io.File
import java.text.DateFormat
import java.util.Date
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

class MainActivity : AppCompatActivity() {
    // Photo picker for <input type=file> on the pages (heli photos): a WebView needs this.
    private var fileCallback: ValueCallback<Array<Uri>>? = null
    private val pickFile = registerForActivityResult(
        androidx.activity.result.contract.ActivityResultContracts.StartActivityForResult()) { res ->
        fileCallback?.onReceiveValue(WebChromeClient.FileChooserParams.parseResult(res.resultCode, res.data))
        fileCallback = null
    }
    // Backups: "Save backup to…" (a file the owner places) and "Restore backup" (a file they pick).
    private val saveBackupDoc = registerForActivityResult(
        androidx.activity.result.contract.ActivityResultContracts.CreateDocument("application/zip")) { uri ->
        if (uri != null) Thread { saveBackupTo(uri) }.start()
    }
    private val openBackupDoc = registerForActivityResult(
        androidx.activity.result.contract.ActivityResultContracts.OpenDocument()) { uri ->
        if (uri != null) Thread { restoreFrom(uri) }.start()
    }
    private val ORIGIN = "https://jetcat.logger"
    private lateinit var ble: LoggerBle
    private lateinit var store: FlightStore
    private lateinit var drive: OneDrive
    private lateinit var backups: Backups
    private lateinit var root: FrameLayout
    private var webView: WebView? = null
    /** The demo is open: the website's demo page with real BO105 and Alouette flights, no logger. */
    private var demoMode = false
    private var statusText: TextView? = null
    private var listAdapter: LoggerAdapter? = null
    private var driveText: TextView? = null
    private var driveButton: Button? = null
    @Volatile private var syncing = false
    // Connected to someone else's logger (firmware 1.4+ owners): the pages may look, but nothing
    // is copied to this phone, and the phone's own flights are not mixed into its lists.
    @Volatile private var viewOnly = false
    private lateinit var updates: Updates
    private var signInCancelled = false

    private val connected get() = ble.state is LoggerBle.State.Ready

    // ── Life cycle ──────────────────────────────────────────────────
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        store = FlightStore(this)
        drive = OneDrive(this, BuildConfig.ONEDRIVE_CLIENT_ID)
        backups = Backups(store, runCatching { packageManager.getPackageInfo(packageName, 0).versionName }.getOrNull() ?: "?",
            phone = { PhoneId.backupInfo(this) })
        // Fingerprint files from before this version, and back up anything not yet backed up.
        Thread { runCatching { backups.backupIfChanged() }; runOnUiThread { pageRefresh() } }.start()
        ble = LoggerBle(this)
        updates = Updates(this, ble, ::bleSync,
            js = { code -> runOnUiThread { webView?.evaluateJavascript(code, null) } },
            toast = { m -> runOnUiThread { toast(m) } })
        root = FrameLayout(this)
        setContentView(root)
        onBackPressedDispatcher.addCallback(this, back)
        // Android 15 draws apps edge to edge (under the status and navigation bars): keep the
        // home screen and the pages clear of them, and of any camera cut-out. Edge to edge, the
        // keyboard no longer shrinks the window by itself, so its height is padded too (or it
        // covers the Console's command line).
        ViewCompat.setOnApplyWindowInsetsListener(root) { v, insets ->
            val b = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
            val ime = insets.getInsets(WindowInsetsCompat.Type.ime())
            v.setPadding(b.left, b.top, b.right, maxOf(b.bottom, ime.bottom))
            WindowInsetsCompat.CONSUMED
        }
        androidx.core.content.ContextCompat.registerReceiver(this, sharedReceiver,
            android.content.IntentFilter(SHARED_ACTION), androidx.core.content.ContextCompat.RECEIVER_NOT_EXPORTED)
        ble.onFound = { listAdapter?.submit(it) }
        ble.onState = { s -> onBleState(s) }
        showHome()
        // Straight into the pages, from the copies on this phone, while the logger this phone
        // owns connects (fastConnect, started by showHome): no waiting on "Connecting…".
        if (ble.state is LoggerBle.State.Connecting && store.count() > 0) showWeb()
        requestPerms()
        // Upload whatever is waiting as soon as the phone has a connection.
        runCatching {
            (getSystemService(CONNECTIVITY_SERVICE) as ConnectivityManager)
                .registerDefaultNetworkCallback(object : ConnectivityManager.NetworkCallback() {
                    override fun onAvailable(network: Network) { uploadInBackground() }
                })
        }
    }

    override fun onResume() {
        super.onResume()
        ble.appInForeground = true
        if (webView == null) startScanIfPermitted()
        uploadInBackground()
        updates.resumePending()        // back from allowing app installs
    }

    override fun onDestroy() {
        runCatching { unregisterReceiver(sharedReceiver) }
        super.onDestroy()
    }

    override fun onPause() {
        super.onPause()
        runCatching { store.flush() }
        ble.appInForeground = false
        if (webView == null) ble.stopScan()
    }

    /** Back (button or edge swipe): up one level in the pages, then the home screen, then out of
     *  the app. A dispatcher callback, because apps that target Android 16 no longer get
     *  onBackPressed() there: every back swipe closed the app. */
    private val back = object : androidx.activity.OnBackPressedCallback(true) {
        override fun handleOnBackPressed() {
            val w = webView
            if (w == null) {                 // home screen: leave the app, as Android normally does
                isEnabled = false
                onBackPressedDispatcher.onBackPressed()
                isEnabled = true
                return
            }
            // The page closes what it has open (Ask an AI, a flight, a model, help) and says so.
            w.evaluateJavascript("!!(window.pageBack&&pageBack())") { handled ->
                if (handled != "true" && webView === w) showHome()
            }
        }
    }

    private fun onBleState(s: LoggerBle.State) {
        when (s) {
            is LoggerBle.State.Ready -> {
                statusText?.text = "Connected to ${s.name}"
                if (demoMode) closeWeb()   // a real logger connected while the demo was open: leave the demo
                if (webView != null) {   // pages already open: first connect at launch, or back after a reconnect
                    webView?.evaluateJavascript("window.loggerUp&&loggerUp()", null)
                    syncSoon(); return
                }
                // Owners (firmware 1.4+): find out whose logger this is before showing the pages.
                Thread {
                    val o = bleSync("GET", "/api/owner.json")?.let { r ->
                        if (r.first == 200) runCatching { JSONObject(String(r.second)) }.getOrNull() else null
                    }
                    runOnUiThread {
                        noteOwner(o)
                        if (o != null && o.optString("you") == "unclaimed" && o.optBoolean("claim_open")) askClaim(o)
                        else { showWeb(); syncSoon() }
                    }
                }.start()
            }
            is LoggerBle.State.Connecting -> statusText?.text = "Connecting to ${s.name}…"
            is LoggerBle.State.Reconnecting -> statusText?.text = "Reconnecting to ${s.name}…"
            is LoggerBle.State.Scanning -> statusText?.text = "Looking for loggers… press the logger's button or plug it into an ECU to wake it."
            is LoggerBle.State.Failed -> {
                statusText?.text = s.msg
                if (webView != null && !demoMode) toast("Logger disconnected - showing the flights on this phone")
            }
            is LoggerBle.State.Idle -> {
                if (webView != null && !demoMode) toast("Logger disconnected - showing the flights on this phone")
                else if (webView == null) startScanIfPermitted()
            }
        }
    }

    /** Owner object from the logger (null = firmware before owners: everything as before). */
    private fun noteOwner(o: JSONObject?) {
        val wasViewOnly = viewOnly
        viewOnly = o?.optString("you") == "other"
        if (o != null) PhoneId.noteOwner(this, o.optString("id"), o.optString("you"))
        if (wasViewOnly && !viewOnly && connected) syncInBackground()   // just became an owner
    }

    /** A new logger: offer to make this phone its owner (only while its claim window is open). */
    private fun askClaim(o: JSONObject) {
        val name = o.optString("name", "this logger")
        AlertDialog.Builder(this)
            .setTitle("Make this phone the owner?")
            .setMessage("$name has no owner yet. Owner phones can copy its flights, delete them and change its settings; " +
                "other phones can only look.\n\nYou can add up to 3 more phones later (Settings > Owner).")
            .setCancelable(false)
            .setPositiveButton("Make me the owner") { _, _ ->
                Thread {
                    val r = bleSync("POST", "/api/owner/claim")
                    val j = r?.let { runCatching { JSONObject(String(it.second)) }.getOrNull() }
                    runOnUiThread {
                        if (r?.first == 200) { noteOwner(j); toast("This phone now owns $name") }
                        else toast("Not claimed: ${j?.optString("error") ?: "no answer"}")
                        showWeb(); syncInBackground()
                    }
                }.start()
            }
            .setNegativeButton("Not now") { _, _ -> showWeb(); syncInBackground() }
            .show()
    }

    /** Tapped a logger in the list: someone else's asks first. */
    private fun tapLogger(d: LoggerBle.Discovered) {
        val mine = PhoneId.mine(this, d)
        if (d.claimed && !mine) {
            AlertDialog.Builder(this)
                .setTitle("Not your logger")
                .setMessage("${d.name} belongs to someone else. You can look at its flights, but nothing is copied to this phone and nothing can be changed.\n\nConnect anyway?")
                .setPositiveButton("Connect") { _, _ -> ble.connect(d) }
                .setNegativeButton("Cancel", null)
                .show()
        } else ble.connect(d)
    }

    // ── Permissions ─────────────────────────────────────────────────
    private fun neededPerms(): Array<String> =
        if (Build.VERSION.SDK_INT >= 31) arrayOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT)
        else arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)
    private fun hasPerms() = neededPerms().all { checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }
    private fun requestPerms() { if (!hasPerms()) requestPermissions(neededPerms(), 1) }
    override fun onRequestPermissionsResult(rc: Int, p: Array<out String>, g: IntArray) {
        super.onRequestPermissionsResult(rc, p, g)
        startScanIfPermitted()
    }
    private fun startScanIfPermitted() {
        if (!hasPerms()) { statusText?.text = "Bluetooth permission is needed to find the logger."; return }
        if (connected || ble.state is LoggerBle.State.Connecting) return
        ble.startScan()
        // Connect straight away to the logger used last time, if it was close enough then.
        val prefs = getSharedPreferences("scanner", MODE_PRIVATE)
        val addr = prefs.getString("lastAddr", null)
        // Only to a logger this phone owns (or one whose firmware has no owners): never
        // straight into someone else's, or a new one that hasn't been claimed yet.
        val lastId = prefs.getString("lastId", null)
        val ok = lastId == null || PhoneId.owned(this).contains(lastId)
        if (addr != null && ok && !autoTried) { autoTried = true; ble.fastConnect(prefs.getString("lastName", null) ?: "your logger", addr) }
    }
    private var autoTried = false

    // ── Home screen (native) ────────────────────────────────────────
    private fun dp(v: Int) = (v * resources.displayMetrics.density).toInt()

    private fun closeWeb() {
        webView?.let { root.removeView(it); it.destroy() }
        webView = null
        demoMode = false
    }

    private fun showHome() {
        closeWeb()
        root.removeAllViews()
        val col = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(28), dp(20), dp(20))
        }
        col.addView(TextView(this).apply { text = "JetTrace RC"; textSize = 26f; setTypeface(typeface, Typeface.BOLD) })
        statusText = TextView(this).apply { textSize = 15f; setPadding(0, dp(8), 0, dp(12)) }
        col.addView(statusText)
        col.addView(TextView(this).apply { text = "Loggers nearby"; textSize = 13f; alpha = 0.7f })
        val list = ListView(this)
        listAdapter = LoggerAdapter()
        list.adapter = listAdapter
        list.setOnItemClickListener { _, _, i, _ -> listAdapter?.item(i)?.let { tapLogger(it) } }
        col.addView(list, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))
        col.addView(Button(this).apply {
            text = "View flights on this phone (${store.count()})"
            setOnClickListener { showWeb() }
        })
        col.addView(Button(this).apply {
            text = "Try the demo: real flights, no logger needed"
            isAllCaps = false
            setOnClickListener { showWeb(demo = true) }
        })
        col.addView(TextView(this).apply { text = "OneDrive"; textSize = 13f; alpha = 0.7f; setPadding(0, dp(16), 0, 0) })
        driveText = TextView(this).apply { textSize = 14f; setPadding(0, dp(4), 0, dp(4)) }
        col.addView(driveText)
        driveButton = Button(this)
        col.addView(driveButton)
        col.addView(TextView(this).apply {
            text = "App version ${updates.versionName()} · tap to check for updates"
            textSize = 12f; alpha = 0.6f; setPadding(0, dp(14), 0, 0)
            setOnClickListener { updates.checkApp(true) }
        })
        root.addView(col)
        updates.checkApp(false)        // at most hourly; silent unless there is a newer release
        refreshDrive()
        statusText?.text = if (connected) "Connected" else "Looking for loggers… press the logger's button or plug it into an ECU to wake it."
        if (connected) ble.disconnect()       // home = leave the logger; it can go back to sleep
        startScanIfPermitted()
    }

    private fun refreshDrive() {
        val t = driveText ?: return
        val b = driveButton ?: return
        when {
            !drive.configured -> { t.text = "OneDrive upload is not set up in this build of the app."; b.visibility = View.GONE }
            !drive.signedIn -> { t.text = "Not signed in. Flights are kept on this phone."; b.text = "Sign in to OneDrive"
                b.visibility = View.VISIBLE; b.setOnClickListener { signIn() } }
            else -> {
                val n = drive.pending().size
                t.text = "Signed in${if (drive.account.isNotEmpty()) " as ${drive.account}" else ""}. " +
                    (if (n > 0) "$n file(s) waiting to upload." else "Everything uploaded.") +
                    (if (drive.lastError.isNotEmpty()) "\nLast problem: ${drive.lastError}" else "")
                b.text = "Upload now"; b.visibility = View.VISIBLE; b.setOnClickListener { uploadInBackground(true) }
            }
        }
    }

    /** Loggers nearby: this phone's own first, then the rest (someone else's greyed). */
    inner class LoggerAdapter : BaseAdapter() {
        private var rows: List<Any> = emptyList()      // String = section header, Discovered = a logger
        fun submit(l: List<LoggerBle.Discovered>) {
            val (mine, rest) = l.partition { PhoneId.mine(this@MainActivity, it) }
            rows = (if (mine.isNotEmpty()) listOf<Any>("Your loggers") + mine else emptyList()) +
                   (if (rest.isNotEmpty()) listOf<Any>(if (mine.isNotEmpty()) "Other loggers nearby" else "Loggers nearby") + rest else emptyList())
            notifyDataSetChanged()
        }
        fun item(i: Int) = rows.getOrNull(i) as? LoggerBle.Discovered
        override fun getCount() = rows.size
        override fun getItem(i: Int) = rows[i]
        override fun getItemId(i: Int) = i.toLong()
        override fun isEnabled(i: Int) = rows.getOrNull(i) is LoggerBle.Discovered
        override fun areAllItemsEnabled() = false
        override fun getViewTypeCount() = 2
        override fun getItemViewType(i: Int) = if (rows[i] is String) 0 else 1
        override fun getView(i: Int, convert: View?, parent: ViewGroup?): View {
            val r = rows[i]
            if (r is String) return (convert as? TextView ?: TextView(this@MainActivity)).apply {
                text = r; textSize = 13f; alpha = 0.7f; setPadding(dp(8), dp(12), dp(8), dp(2))
            }
            val d = r as LoggerBle.Discovered
            val mine = PhoneId.mine(this@MainActivity, d)
            val note = when {
                d.flags < 0 -> ""                                         // firmware before owners
                mine -> if (d.ecuOn) "Yours · plugged in" else "Yours"
                d.claimed -> "Someone else's · look only"
                else -> "New · no owner yet" + (if (d.ecuOn) " · plugged in" else "")
            }
            return (convert as? TextView ?: TextView(this@MainActivity)).apply {
                text = "${d.name}    ${LoggerBle.signalWord(d.rssi)} (${d.rssi} dBm)" + (if (note.isNotEmpty()) "\n$note" else "")
                textSize = 17f; setPadding(dp(8), dp(12), dp(8), dp(12))
                alpha = if (d.claimed && !mine) 0.5f else 1f
            }
        }
    }

    // ── Web pages ───────────────────────────────────────────────────
    @SuppressLint("SetJavaScriptEnabled")
    private fun showWeb(demo: Boolean = false) {
        if (webView != null) return
        ble.stopScan()
        root.removeAllViews()
        val w = WebView(this)
        webView = w
        demoMode = demo
        w.settings.javaScriptEnabled = true
        w.settings.domStorageEnabled = true
        w.settings.cacheMode = WebSettings.LOAD_NO_CACHE
        if (demo) {
            // The demo page's own shim (demo/shim.js) answers every /api/ request from its
            // data.json, exactly as on the website and in the iPhone app. No Bluetooth bridge and
            // no app bridge, so nothing reaches the logger or the flights on this phone; only
            // "Exit demo" comes back to the app.
            w.addJavascriptInterface(DemoBridge(), "AndroidDemo")
        } else {
            w.addJavascriptInterface(Bridge(), "AndroidBle")
            w.addJavascriptInterface(AppBridge(), "AndroidApp")
        }
        // alert()/confirm() show nothing in a WebView without a WebChromeClient.
        w.webChromeClient = object : WebChromeClient() {
            override fun onShowFileChooser(v: WebView?, cb: ValueCallback<Array<Uri>>?, params: FileChooserParams?): Boolean {
                fileCallback?.onReceiveValue(null)
                fileCallback = cb
                return try { pickFile.launch(params!!.createIntent()); true }
                catch (e: Exception) { fileCallback = null; toast("No app to pick a photo with"); false }
            }
            override fun onJsAlert(v: WebView?, url: String?, msg: String?, r: JsResult?): Boolean {
                AlertDialog.Builder(this@MainActivity).setMessage(msg ?: "")
                    .setPositiveButton("OK") { _, _ -> r?.confirm() }.setOnCancelListener { r?.cancel() }.show(); return true
            }
            override fun onJsConfirm(v: WebView?, url: String?, msg: String?, r: JsResult?): Boolean {
                AlertDialog.Builder(this@MainActivity).setMessage(msg ?: "")
                    .setPositiveButton("OK") { _, _ -> r?.confirm() }.setNegativeButton("Cancel") { _, _ -> r?.cancel() }
                    .setOnCancelListener { r?.cancel() }.show(); return true
            }
        }
        w.webViewClient = object : WebViewClient() {
            override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
                webView = null
                val wasDemo = demoMode
                root.post { runCatching { root.removeView(view); view.destroy() }; showWeb(wasDemo) }
                return true
            }
            override fun shouldInterceptRequest(view: WebView, req: WebResourceRequest): WebResourceResponse? {
                if (req.url.host != Uri.parse(ORIGIN).host) return null
                val path = req.url.path ?: "/"
                if (demoMode) return demoAsset(path)
                if (path == "/" || path == "/index.html") {
                    val html = assets.open("index.html").use { it.readBytes() }
                    return WebResourceResponse("text/html", "utf-8", 200, "OK",
                        mapOf("Cache-Control" to "no-store"), ByteArrayInputStream(SHIM.toByteArray() + html))
                }
                return WebResourceResponse("text/plain", "utf-8", 404, "Not Found", emptyMap(), ByteArrayInputStream(ByteArray(0)))
            }
            override fun shouldOverrideUrlLoading(view: WebView, req: WebResourceRequest): Boolean {
                // The logger's /ota page is for WiFi only; nothing else leaves the app.
                return req.url.host != Uri.parse(ORIGIN).host
            }
        }
        root.addView(w)
        if (demo) { w.loadUrl("$ORIGIN/demo/"); return }
        w.loadUrl("$ORIGIN/")
        w.postDelayed({ maybeRemind() }, 2500)
    }

    /** The demo page, built like demo/build.py does for the website: the logger's page with
     *  demo/shim.js loaded first; and its data.json. Both come from the app's assets. */
    private fun demoAsset(path: String): WebResourceResponse {
        fun asset(name: String) = assets.open(name).use { it.readBytes() }
        return when (path) {
            "/demo", "/demo/", "/demo/index.html" -> {
                var page = String(asset("index.html"), Charsets.UTF_8)
                val shim = String(asset("demo/shim.js"), Charsets.UTF_8)
                val i = page.indexOf("<script>")
                page = page.substring(0, i) + "<script>\n" + shim + "\n</script>\n" + page.substring(i)
                page = page.replaceFirst("<title>", "<title>Demo · ")
                WebResourceResponse("text/html", "utf-8", 200, "OK",
                    mapOf("Cache-Control" to "no-store"), ByteArrayInputStream(page.toByteArray()))
            }
            "/demo/data.json" -> WebResourceResponse("application/json", "utf-8", 200, "OK",
                mapOf("Cache-Control" to "no-store"), ByteArrayInputStream(asset("demo/data.json")))
            else -> WebResourceResponse("text/plain", "utf-8", 404, "Not Found", emptyMap(), ByteArrayInputStream(ByteArray(0)))
        }
    }

    inner class DemoBridge {
        @JavascriptInterface fun exit() = runOnUiThread { showHome() }
    }

    private fun resolveJs(id: Int, code: Int, type: String, body: ByteArray) = runOnUiThread {
        val b64 = Base64.encodeToString(body, Base64.NO_WRAP)
        webView?.evaluateJavascript("window.__bleResolve($id,$code,${JSONObject.quote(type)},${JSONObject.quote(b64)})", null)
    }
    private fun json(o: Any) = o.toString().toByteArray()

    // ── fetch() bridge ──────────────────────────────────────────────
    inner class Bridge {
        @JavascriptInterface
        fun request(id: Int, method: String, url: String, headersJson: String, body: String) {
            val uri = Uri.parse(if (url.startsWith("http")) url else "$ORIGIN$url")
            var pq = uri.encodedPath ?: "/"
            if (!uri.encodedQuery.isNullOrEmpty()) pq += "?" + uri.encodedQuery
            val path = uri.path ?: "/"
            val m = method.uppercase()
            if (!connected) { answerFromPhone(id, m, path, uri); return }
            // A flight's log the phone already has comes from the phone: about 9 s each over Bluetooth.
            // (When the logger has rebuilt a flight, keepFlights drops the phone's copy first.)
            if (m == "GET" && path == "/api/flight.csv" && !viewOnly) {
                val have = uri.getQueryParameter("key")?.let { store.csv(it) }
                if (have != null) { resolveJs(id, 200, "text/csv", have); return }
            }
            // A model photo the phone already has (same size as the logger says it holds) comes
            // from the phone: 30-40 KB over Bluetooth held up the app for ~20 s each time it opened.
            if (m == "GET" && path == "/api/photo" && !viewOnly) {
                val serial = uri.getQueryParameter("serial") ?: ""
                val want = store.heliInfo().optJSONObject(serial)?.optLong("photo_len", 0L) ?: 0L
                val have = store.photo(serial)
                if (want > 0 && have != null && have.size.toLong() == want) { resolveJs(id, 200, "text/plain", have); return }
            }
            ble.request(m, pq, emptyMap(), if (body.isEmpty()) null else body.toByteArray()) { res ->
                val r = res.getOrNull()
                if (r == null || r.code >= 500) {
                    // Link dropped mid-request: fall back to the phone's copies.
                    answerFromPhone(id, m, path, uri); return@request
                }
                val code = if (r.code == 0) 200 else r.code
                var out = r.body
                // Owner object on its way past (status, owner page, claim/remove/release).
                if (code == 200 && (path == "/api/status.json" || path.startsWith("/api/owner"))) runCatching {
                    val j = JSONObject(String(r.body))
                    val o = if (path == "/api/status.json") j.optJSONObject("owner") else j
                    if (o != null) runOnUiThread { noteOwner(o) }
                }
                if (viewOnly) { resolveJs(id, code, r.contentType.ifEmpty { "application/json" }, out); return@request }
                if (code == 200) runCatching {
                    when {
                        m == "GET" && path == "/api/flights.json" -> {
                            val arr = JSONArray(String(r.body))
                            keepFlights(arr)
                            out = json(store.merged(arr))
                        }
                        m == "GET" && path == "/api/helis.json" -> {
                            store.putHelis(JSONObject(String(r.body))); out = json(store.helis())
                        }
                        m == "POST" && path == "/api/heli" -> {
                            store.putHelis(JSONObject(String(r.body))); drive.queue("xlsx")
                        }
                        m == "GET" && path == "/api/flight.csv" ->
                            uri.getQueryParameter("key")?.let { store.putCsv(it, r.body) }
                        m == "GET" && path == "/api/heliinfo.json" -> {
                            store.putHeliInfo(JSONObject(String(r.body))); out = json(store.heliInfo())
                        }
                        m == "POST" && path == "/api/heliinfo" ->
                            store.putHeliInfo(JSONObject(String(r.body)), uri.getQueryParameter("serial"))
                        m == "POST" && path == "/api/photo" && uri.getQueryParameter("delete") == "1" -> {
                            val serial = uri.getQueryParameter("serial") ?: ""
                            store.putHeliInfo(JSONObject(String(r.body)), serial); store.removePhoto(serial)
                        }
                        m == "GET" && path == "/api/photo" ->
                            uri.getQueryParameter("serial")?.let { store.putPhoto(it, r.body) }
                        else -> {}
                    }
                }
                // Deleting a flight removes the phone's copy too (and it is not copied back).
                if (m == "POST" && path == "/api/delete" && code < 500) {
                    val key = uri.getQueryParameter("key") ?: ""
                    if (store.deleteFlight(key) || code == 200) { resolveJs(id, 200, "application/json", json(JSONObject().put("ok", true))); return@request }
                }
                // Rolling store: the logger may no longer have an old flight's log, or a photo of a
                // model restored from a backup - the phone's copy answers instead.
                if (code == 404 && m == "GET" && (path == "/api/flight.csv" || path == "/api/photo")) {
                    answerFromPhone(id, m, path, uri); return@request
                }
                resolveJs(id, code, r.contentType.ifEmpty { "application/json" }, out)
            }
        }
    }

    /** The logger isn't connected: answer from the copies kept on the phone. */
    private fun answerFromPhone(id: Int, method: String, path: String, uri: Uri) {
        val j = "application/json"
        when {
            method == "GET" && path == "/api/flights.json" -> resolveJs(id, 200, j, json(store.allFlights()))
            method == "GET" && path == "/api/helis.json" -> resolveJs(id, 200, j, json(store.helis()))
            method == "GET" && path == "/api/heliinfo.json" -> resolveJs(id, 200, j, json(store.heliInfo()))
            method == "GET" && path == "/api/photo" -> {
                val b = uri.getQueryParameter("serial")?.let { store.photo(it) }
                if (b != null) resolveJs(id, 200, "text/plain", b)
                else resolveJs(id, 404, j, json(JSONObject().put("error", "no photo on the phone")))
            }
            method == "GET" && path == "/api/flight.csv" -> {
                val csv = uri.getQueryParameter("key")?.let { store.csv(it) }
                if (csv != null) resolveJs(id, 200, "text/csv", csv)
                else resolveJs(id, 404, j, json(JSONObject().put("error", "this flight's log isn't on the phone")))
            }
            method == "GET" && path == "/api/status.json" -> resolveJs(id, 200, j, json(JSONObject()
                .put("fw", "").put("state", "Idle").put("downloading", false).put("dump_bytes", 0)
                .put("flights", store.count()).put("via", "phone").put("last", "").put("rtc", false)
                .put("connecting", when (val st = ble.state) {
                    is LoggerBle.State.Connecting -> st.name; is LoggerBle.State.Reconnecting -> st.name; else -> "" })))
            method == "GET" && path == "/api/console" -> resolveJs(id, 200, j,
                json(JSONObject().put("first", 0).put("next", 0).put("total", 0).put("text", "(logger not connected)\n")))
            method == "POST" && path == "/api/time" -> resolveJs(id, 200, j, json(JSONObject().put("ok", true)))
            method == "POST" && path == "/api/delete" -> {
                store.deleteFlight(uri.getQueryParameter("key") ?: "")
                resolveJs(id, 200, j, json(JSONObject().put("ok", true)))
            }
            else -> resolveJs(id, 503, j, json(JSONObject().put("error",
                "the logger isn't connected - showing the flights on this phone")))
        }
    }

    /** Copies flight summaries from a list the logger sent; new ones are queued for OneDrive. */
    private fun keepFlights(arr: JSONArray): List<String> {
        val fresh = ArrayList<String>()
        for (i in 0 until arr.length()) {
            val f = arr.optJSONObject(i) ?: continue
            val key = f.optString("key"); if (key.isEmpty() || store.isDeleted(key)) continue
            val old = store.json(key)
            if (old == null) fresh.add(key)
            else if (old.optJSONObject("last_run")?.toString() != f.optJSONObject("last_run")?.toString()) {
                store.dropCsv(key)   // the logger rebuilt this flight: fetch its log again
                drive.queue("xlsx")
            }
            store.putJson(key, f)
        }
        if (fresh.isNotEmpty()) drive.queue("xlsx")
        return fresh
    }

    // ── Sync after connecting ───────────────────────────────────────
    private fun bleSync(method: String, path: String, body: ByteArray? = null): Pair<Int, ByteArray>? {
        val latch = CountDownLatch(1)
        var out: Pair<Int, ByteArray>? = null
        ble.request(method, path, if (body != null) mapOf("Content-Type" to "application/json") else emptyMap(), body) { res ->
            res.getOrNull()?.let { out = (if (it.code == 0) 200 else it.code) to it.body }
            latch.countDown()
        }
        latch.await(40, TimeUnit.SECONDS)
        return out
    }

    /** For Updates: back to the home screen after a firmware install (the logger restarts). */
    fun goHome() = showHome()

    /** The background copy waits a few seconds so the pages' own first requests go first. */
    private fun syncSoon() { root.postDelayed({ if (connected) syncInBackground() }, 4000) }

    private fun syncInBackground() {
        if (syncing || updates.busy || viewOnly) return
        syncing = true
        Thread {
            try {
                val list = bleSync("GET", "/api/flights.json") ?: return@Thread
                if (list.first != 200) return@Thread
                val arr = JSONArray(String(list.second))
                keepFlights(arr)
                bleSync("GET", "/api/helis.json")?.let { if (it.first == 200) store.putHelis(JSONObject(String(it.second))) }
                // service details + photos (fetch a photo only when its size changed)
                bleSync("GET", "/api/heliinfo.json")?.let { r ->
                    if (r.first != 200) return@let
                    val info = JSONObject(String(r.second))
                    store.putHeliInfo(info)
                    info.keys().forEach { serial ->
                        val len = info.optJSONObject(serial)?.optLong("photo_len", 0) ?: 0L
                        if (len > 0 && len != store.photoLen(serial) && connected) {
                            bleSync("GET", "/api/photo?serial=" + Uri.encode(serial))?.let { p ->
                                if (p.first == 200) store.putPhoto(serial, p.second)
                            }
                        }
                    }
                }
                // Firmware 1.2+ sends logs compressed, the raw ECU dump too, and runs the rolling store.
                val rolling = bleSync("GET", "/api/store.json")?.first == 200
                var copied = 0
                val loggerKeys = ArrayList<String>()
                for (i in 0 until arr.length()) {
                    if (!connected) break
                    val key = arr.optJSONObject(i)?.optString("key") ?: continue
                    if (!store.safeKey(key)) continue
                    loggerKeys.add(key)
                    if (store.isDeleted(key)) {          // deleted on the phone while the logger was off
                        bleSync("POST", "/api/delete?key=" + Uri.encode(key)); continue
                    }
                    if (!store.hasCsv(key) && !store.isAbsent(key, "csv")) {
                        val csv = if (rolling) fetchGz(key, "csv")?.let { gunzip(it) } else null
                        val got = csv ?: bleSync("GET", "/api/flight.csv?key=" + Uri.encode(key))?.let { r ->
                            if (r.first == 404) store.markAbsent(key, "csv")
                            if (r.first == 200 && r.second.isNotEmpty()) r.second else null
                        }
                        if (got != null) { store.putCsv(key, got); drive.queue("csv:$key"); copied++ }
                    }
                    if (rolling && !store.hasRaw(key) && !store.isAbsent(key, "raw") && connected) {
                        fetchGz(key, "raw")?.let { z -> if (gunzip(z) != null) store.putRaw(key, z) }
                    }
                }
                // Tell the logger which of its flights the phone now holds in full.
                if (rolling && connected) {
                    val held = JSONArray()
                    loggerKeys.filter { store.holds(it) }.forEach { held.put(it) }
                    bleSync("POST", "/api/held", held.toString().toByteArray())
                }
                store.flush()
                if (copied > 0) { drive.queue("xlsx"); runOnUiThread { toast("$copied new flight(s) copied to the phone") } }
                uploadInBackground()
                val b = runCatching { backups.backupIfChanged() }.getOrNull()
                runOnUiThread {
                    if (b != null && !b.ok) toast("Backup not made: ${b.message}")
                    pageRefresh()
                    maybeRemind()
                }
            } catch (e: Exception) {
            } finally { syncing = false }
        }.start()
    }

    /** GET /api/flight.gz: a flight's log or raw dump as gzip (sent as base64). null if the
     *  logger hasn't got it (then it is remembered as absent) or the transfer failed. */
    private fun fetchGz(key: String, part: String): ByteArray? {
        val r = bleSync("GET", "/api/flight.gz?key=" + Uri.encode(key) + "&part=" + part) ?: return null
        if (r.first == 404) { store.markAbsent(key, part); return null }
        if (r.first != 200) return null
        return runCatching { Base64.decode(r.second, Base64.DEFAULT) }.getOrNull()
    }
    private fun gunzip(z: ByteArray): ByteArray? =
        runCatching { java.util.zip.GZIPInputStream(z.inputStream()).use { it.readBytes() } }.getOrNull()?.takeIf { it.isNotEmpty() }

    // ── Backups ─────────────────────────────────────────────────────
    private fun pageRefresh() { webView?.evaluateJavascript("if(window.onBackupChanged)onBackupChanged()", null) }

    /** After 20 new flights or 30 days: ask the owner to copy the flights off the phone. */
    private var reminderShown = false
    private fun maybeRemind() {
        if (reminderShown || webView == null || isFinishing) return
        val text = runCatching { backups.reminderText() }.getOrNull() ?: return
        reminderShown = true
        AlertDialog.Builder(this).setTitle("Copy your flights off this phone")
            .setMessage("$text\n\nIf this phone is lost or broken, a backup saved somewhere else (Google Drive, OneDrive, iCloud, email, a PC...) is the only way to get them back.")
            .setPositiveButton("Share backup") { _, _ -> shareBackup() }
            .setNeutralButton("Save to…") { _, _ -> saveBackup() }
            .setNegativeButton("Later") { _, _ -> backups.snooze(3) }
            .setOnCancelListener { backups.snooze(1) }
            .show()
    }

    private fun shareBackup() = Thread {
        val f = runCatching { backups.exportCopy(File(cacheDir, "exports")) }.getOrNull()
        runOnUiThread {
            if (f == null) { toast(backups.status().optString("problem").ifEmpty { "No backup to share yet" }); return@runOnUiThread }
            runCatching {
                val u = FileProvider.getUriForFile(this, "$packageName.fileprovider", f)
                val send = Intent(Intent.ACTION_SEND).apply {
                    type = "application/zip"; putExtra(Intent.EXTRA_STREAM, u)
                    putExtra(Intent.EXTRA_SUBJECT, f.nameWithoutExtension)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
                // Told which app the owner picked, so "last copied" is only set when they chose one.
                val pi = android.app.PendingIntent.getBroadcast(this, 7, Intent(SHARED_ACTION).setPackage(packageName),
                    android.app.PendingIntent.FLAG_UPDATE_CURRENT or android.app.PendingIntent.FLAG_MUTABLE)
                startActivity(Intent.createChooser(send, "Copy the backup to…", pi.intentSender))
            }.onFailure { toast("Could not share: ${it.message}") }
        }
    }.start()

    private fun saveBackup() {
        val name = "JetTraceRC-backup-" + java.text.SimpleDateFormat("yyyy-MM-dd", java.util.Locale.UK).format(Date()) + ".zip"
        runCatching { saveBackupDoc.launch(name) }.onFailure { toast("No app to save files with") }
    }
    private fun saveBackupTo(uri: Uri) {
        val f = runCatching { backups.exportCopy(File(cacheDir, "exports")) }.getOrNull()
        val ok = f != null && runCatching {
            contentResolver.openOutputStream(uri, "w")!!.use { o -> f.inputStream().use { it.copyTo(o) } }
        }.isSuccess
        if (ok) backups.markCopied("saved")
        runOnUiThread { toast(if (ok) "Backup saved" else "Could not save the backup"); pageRefresh() }
    }
    private fun restoreFrom(uri: Uri) {
        runOnUiThread { toast("Reading the backup…") }
        val r = runCatching { contentResolver.openInputStream(uri)!!.use { backups.restore(it) } }
            .getOrElse { Backups.RestoreResult(false, "Could not read that file: ${it.message}") }
        val tookOwner = r.ok && PhoneId.restore(this, r.phone)
        runOnUiThread {
            AlertDialog.Builder(this).setTitle(if (r.ok) "Restore backup" else "Restore failed")
                .setMessage(r.message + if (tookOwner) "\n\nThis phone now owns the same loggers as the phone that made the backup." else "")
                .setPositiveButton("OK", null).show()
            webView?.evaluateJavascript("if(window.notesRestored)notesRestored();if(window.reloadAll)reloadAll()", null)
            pageRefresh()
        }
    }
    private val sharedReceiver = object : android.content.BroadcastReceiver() {
        override fun onReceive(c: android.content.Context?, i: Intent?) { backups.markCopied("shared"); pageRefresh() }
    }

    private fun uploadInBackground(manual: Boolean = false) {
        if (!drive.configured || !drive.signedIn || drive.pending().isEmpty()) {
            if (manual) toast(if (drive.pending().isEmpty()) "Everything is already uploaded" else "Sign in to OneDrive first")
            return
        }
        Thread {
            val n = runCatching { drive.uploadPending(store) }.getOrDefault(0)
            runOnUiThread {
                refreshDrive()
                if (manual || n > 0) toast(if (n > 0) "Uploaded $n file(s) to OneDrive" else "Upload failed: ${drive.lastError}")
            }
        }.start()
    }

    // ── OneDrive sign-in (device code) ──────────────────────────────
    private fun signIn() {
        if (!drive.configured) return
        signInCancelled = false
        Thread {
            val dc = runCatching { drive.startSignIn() }.getOrElse { e ->
                runOnUiThread { toast("Could not reach Microsoft: ${e.message}") }; return@Thread
            }
            runOnUiThread { showCodeDialog(dc) }
            val err = runCatching { drive.finishSignIn(dc) { signInCancelled } }.getOrElse { it.message }
            runOnUiThread {
                codeDialog?.dismiss()
                if (err == null) { toast("Signed in to OneDrive"); drive.queue("xlsx"); uploadInBackground() }
                else if (err != "cancelled") toast("OneDrive sign-in: $err")
                refreshDrive(); webView?.evaluateJavascript("if(tab==='settings')render()", null)
            }
        }.start()
    }
    private var codeDialog: AlertDialog? = null
    private fun showCodeDialog(dc: OneDrive.DeviceCode) {
        val v = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(dp(24), dp(16), dp(24), dp(8)) }
        v.addView(TextView(this).apply { text = "On the Microsoft page, sign in and enter this code:"; textSize = 15f })
        v.addView(TextView(this).apply {
            text = dc.userCode; textSize = 30f; setTypeface(Typeface.MONOSPACE, Typeface.BOLD)
            gravity = Gravity.CENTER; setPadding(0, dp(16), 0, dp(16)); setTextIsSelectable(true)
        })
        v.addView(TextView(this).apply { text = "The code has been copied - paste it in. This window closes by itself once you're signed in."; textSize = 13f; alpha = 0.7f })
        (getSystemService(CLIPBOARD_SERVICE) as ClipboardManager).setPrimaryClip(ClipData.newPlainText("code", dc.userCode))
        codeDialog = AlertDialog.Builder(this).setTitle("Sign in to OneDrive").setView(v)
            .setPositiveButton("Open Microsoft page", null)
            .setNegativeButton("Cancel") { _, _ -> signInCancelled = true }
            .setCancelable(false).create()
        codeDialog?.setOnShowListener {
            codeDialog?.getButton(AlertDialog.BUTTON_POSITIVE)?.setOnClickListener {
                runCatching { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(dc.verificationUri))) }
            }
        }
        codeDialog?.show()
    }

    // ── Things the pages ask of the app ─────────────────────────────
    inner class AppBridge {
        @JavascriptInterface
        fun oneDriveStatus(): String {
            val last = drive.lastUpload
            return JSONObject().put("configured", drive.configured).put("signedIn", drive.signedIn)
                .put("account", drive.account).put("pending", drive.pending().size).put("error", drive.lastError)
                .put("flights", store.count())
                .put("lastUpload", if (last > 0) DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT).format(Date(last)) else "")
                .toString()
        }
        @JavascriptInterface fun oneDriveSignIn() = runOnUiThread { signIn() }
        @JavascriptInterface fun oneDriveUploadNow() = runOnUiThread { uploadInBackground(true) }
        @JavascriptInterface fun oneDriveSignOut() = runOnUiThread {
            drive.signOut(); refreshDrive(); webView?.evaluateJavascript("if(tab==='settings')render()", null)
        }
        @JavascriptInterface fun home() = runOnUiThread { showHome() }
        @JavascriptInterface fun ownerChanged(json: String) = runOnUiThread { noteOwner(runCatching { JSONObject(json) }.getOrNull()) }
        @JavascriptInterface fun appVersion(): String = updates.versionName()
        /** "play" in the Google Play build (Play updates the app), else "github". */
        @JavascriptInterface fun appStore(): String = if (BuildConfig.SELF_UPDATE) "github" else "play"
        @JavascriptInterface fun checkAppUpdate() = runOnUiThread { updates.checkApp(true) }
        @JavascriptInterface fun firmwareReleases() = updates.firmwareList()
        @JavascriptInterface fun firmwareReleasesTest() = updates.firmwareList(test = true)
        @JavascriptInterface fun installFirmware(tag: String, board: String) {
            if (!connected) { runOnUiThread { toast("Connect to the logger first.") }; return }
            updates.installFirmware(tag, board)
        }
        // Backups (Settings page).
        @JavascriptInterface fun backupStatus(): String = runCatching { backups.status().toString() }.getOrDefault("{}")
        @JavascriptInterface fun backupShare() = shareBackup()
        @JavascriptInterface fun backupSave() = runOnUiThread { saveBackup() }
        @JavascriptInterface fun backupRestore() = runOnUiThread {
            runCatching { openBackupDoc.launch(arrayOf("application/zip", "application/octet-stream", "application/x-zip-compressed")) }
                .onFailure { toast("No app to pick a file with") }
        }
        @JavascriptInterface fun backupNow() { Thread {
            val r = runCatching { backups.backupIfChanged(force = true) }.getOrElse { Backups.Result(false, false, it.message ?: "failed") }
            runOnUiThread { toast(r.message); pageRefresh() }
        }.start() }
        @JavascriptInterface fun backupAccept() { Thread {
            val r = runCatching { backups.acceptCurrentFiles() }.getOrElse { Backups.Result(false, false, it.message ?: "failed") }
            runOnUiThread { toast(r.message); pageRefresh() }
        }.start() }
        /** The pages' CSV exports: a WebView can't download, so hand the file to the share sheet. */
        @JavascriptInterface fun saveFile(name: String, text: String) =
            shareFile(name, text.toByteArray(), "text/csv")
        /** The pilot's notes and turbine types, kept with the flights so they are backed up. */
        @JavascriptInterface fun notes(): String = store.notes().toString()
        @JavascriptInterface fun putNotes(json: String) { runCatching { store.putNotes(JSONObject(json)) } }
        /** Plain text from the pages (Ask an AI): to another app, or the clipboard. */
        @JavascriptInterface fun shareText(text: String) = runOnUiThread {
            runCatching {
                startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).apply {
                    type = "text/plain"; putExtra(Intent.EXTRA_TEXT, text)
                }, "Send to your AI"))
            }.onFailure { toast("Could not share: ${it.message}") }
        }
        @JavascriptInterface fun copyText(text: String) = runOnUiThread {
            runCatching {
                (getSystemService(CLIPBOARD_SERVICE) as ClipboardManager).setPrimaryClip(ClipData.newPlainText("JetTrace RC", text))
            }.onFailure { toast("Could not copy: ${it.message}") }
        }
        // Binary files from the pages (the Excel workbooks), sent as base64.
        @JavascriptInterface fun saveFileB64(name: String, b64: String, mime: String) {
            val bytes = runCatching { android.util.Base64.decode(b64, android.util.Base64.DEFAULT) }
                .getOrElse { runOnUiThread { toast("Could not export: ${it.message}") }; return }
            shareFile(name, bytes, mime)
        }
    }

    private fun shareFile(name: String, bytes: ByteArray, mime: String) = runOnUiThread {
        runCatching {
            val dir = File(cacheDir, "exports").apply { mkdirs() }
            val f = File(dir, name.replace(Regex("[^A-Za-z0-9._-]"), "_"))
            f.writeBytes(bytes)
            val u = FileProvider.getUriForFile(this@MainActivity, "$packageName.fileprovider", f)
            startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).apply {
                type = mime; putExtra(Intent.EXTRA_STREAM, u)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }, "Save or send $name"))
        }.onFailure { toast("Could not export: ${it.message}") }
    }

    private fun toast(m: String) = Toast.makeText(this, m, Toast.LENGTH_LONG).show()

    companion object {
        const val SHARED_ACTION = "com.usaheliman.jetcatlogger.BACKUP_SHARED"
        // fetch() -> AndroidBle.request -> window.__bleResolve, from Malcolm's RXV2App shim.
        private const val SHIM = """<script>
(function(){
  if (window.__bleShim) return; window.__bleShim = true;
  window.__blePending = {}; window.__bleSeq = 0;
  window.__bleResolve = function(id, code, type, b64){
    var p = window.__blePending[id]; if(!p) return; delete window.__blePending[id];
    var bytes; try { bytes = Uint8Array.from(atob(b64||''), function(c){return c.charCodeAt(0);}); }
    catch(e){ bytes = new Uint8Array(); }
    p.resolve(new Response(bytes, {status: code||200, headers: {'Content-Type': type||'text/plain'}}));
  };
  window.fetch = function(input, init){
    init = init || {};
    var url = (typeof input === 'string') ? input : (input && input.url) || '';
    var method = (init.method || 'GET').toUpperCase();
    var body = (init.body != null) ? String(init.body) : '';
    var id = ++window.__bleSeq;
    return new Promise(function(resolve, reject){
      window.__blePending[id] = {resolve:resolve, reject:reject};
      try { AndroidBle.request(id, method, url, '{}', body); } catch(e){ reject(e); }
    });
  };
})();
</script>"""
    }
}
