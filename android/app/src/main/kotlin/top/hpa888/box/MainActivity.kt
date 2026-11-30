package top.hpa888.box

import android.content.Intent
import android.content.res.Configuration
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.view.View
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.android.RenderMode
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {

    /**
     * HyperOS 自由小窗在 resize 后会偶发让默认 SurfaceView 丢掉绘制层，
     * 因此这里固定使用 TextureView。代价是多一次纹理合成，但普通全屏行为不变，
     * 且只影响 Flutter 的承载 View，可随时回退这一处 override。
     */
    override fun getRenderMode(): RenderMode = RenderMode.texture

    override fun onResume() {
        super.onResume()
        logFlutterWindowState("resume")
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        logFlutterWindowState("window_focus:$hasFocus")
    }

    override fun onMultiWindowModeChanged(
        isInMultiWindowMode: Boolean,
        newConfig: Configuration,
    ) {
        super.onMultiWindowModeChanged(isInMultiWindowMode, newConfig)
        logFlutterWindowState("multi_window:$isInMultiWindowMode")
        // 同步读 decorView 仍是旧像素（朋友机退出分屏：1080x1728），layout 后再采一次。
        scheduleAfterLayoutLog("multi_window:$isInMultiWindowMode")
    }

    /**
     * 画中画进出（⑥A）：告诉 Dart 侧「现在在小窗里」，那边据此收起控件。
     */
    override fun onPictureInPictureModeChanged(
        isInPictureInPictureMode: Boolean,
        newConfig: Configuration,
    ) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        PlayerPipChannel.onModeChanged(isInPictureInPictureMode)
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        logFlutterWindowState("configuration_changed")
        scheduleAfterLayoutLog("configuration_changed")
    }

    private fun logFlutterWindowState(event: String) {
        val root = window?.decorView
        val cfg = resources.configuration
        FlutterWindowDiagnostics.record(
            "event=$event renderMode=${getRenderMode()} " +
                "size=${root?.width ?: 0}x${root?.height ?: 0} " +
                "configDp=${cfg.screenWidthDp}x${cfg.screenHeightDp} " +
                "multiWindow=$isInMultiWindowMode " +
                "orientation=${cfg.orientation}",
        )
    }

    /**
     * 朋友机 2026-09-04T18:33:22 现场：退出分屏的
     * `onMultiWindowModeChanged` / `onConfigurationChanged` 同步读到的仍是
     * 分屏高度 1080x1728，之后再无采样。真正的 layout 发生在回调返回之后。
     *
     * 同步那条保留（证明回调发生过）；layout 后再记 `after_layout`。
     * 若 [AFTER_LAYOUT_LOG_TIMEOUT_MS] 内 bounds 没变，记 `after_layout_timeout`——
     * 那才是「高度卡住」的证据，而不是「日志采早了」。
     *
     * resume / 焦点变化本身常发生在 layout 之后，不再预约，避免把
     * AppLogger 1000 行环刷满。
     */
    private fun scheduleAfterLayoutLog(sourceEvent: String) {
        val root = window?.decorView ?: return
        pendingAfterLayoutListener?.let { root.removeOnLayoutChangeListener(it) }
        afterLayoutTimeoutRunnable?.let { afterLayoutHandler.removeCallbacks(it) }

        // 只认「尺寸真的变了」的那次 layout：位置平移（拖动小窗）不代表
        // 高度恢复，记下来只会淹没有效证据。
        val listener = object : View.OnLayoutChangeListener {
            override fun onLayoutChange(
                v: View,
                left: Int,
                top: Int,
                right: Int,
                bottom: Int,
                oldLeft: Int,
                oldTop: Int,
                oldRight: Int,
                oldBottom: Int,
            ) {
                if (right - left == oldRight - oldLeft &&
                    bottom - top == oldBottom - oldTop
                ) {
                    return
                }
                v.removeOnLayoutChangeListener(this)
                if (pendingAfterLayoutListener === this) pendingAfterLayoutListener = null
                afterLayoutTimeoutRunnable?.let { afterLayoutHandler.removeCallbacks(it) }
                afterLayoutTimeoutRunnable = null
                logFlutterWindowState("after_layout:$sourceEvent")
            }
        }
        pendingAfterLayoutListener = listener
        root.addOnLayoutChangeListener(listener)

        val timeout = Runnable {
            pendingAfterLayoutListener?.let { root.removeOnLayoutChangeListener(it) }
            pendingAfterLayoutListener = null
            afterLayoutTimeoutRunnable = null
            logFlutterWindowState("after_layout_timeout:$sourceEvent")
        }
        afterLayoutTimeoutRunnable = timeout
        afterLayoutHandler.postDelayed(timeout, AFTER_LAYOUT_LOG_TIMEOUT_MS)
    }

    private fun cancelAfterLayoutLog() {
        val root = window?.decorView
        pendingAfterLayoutListener?.let { listener ->
            root?.removeOnLayoutChangeListener(listener)
        }
        pendingAfterLayoutListener = null
        afterLayoutTimeoutRunnable?.let { afterLayoutHandler.removeCallbacks(it) }
        afterLayoutTimeoutRunnable = null
    }

    companion object {
        // 视频下载 MethodChannel — top.hpa888.box/video_downloads
        const val DOWNLOAD_CHANNEL = "top.hpa888.box/video_downloads"

        private const val CHANNEL = "top.hpa888.box/quiz_plugin"

        // 阅读器按键 MethodChannel — 音量键翻页
        const val READER_KEYS_CHANNEL = "top.hpa888.box/reader_keys"

        // 屏幕物理尺寸 MethodChannel — 刻度尺读真实 xdpi/ydpi
        const val SCREEN_METRICS_CHANNEL = "top.hpa888.box/screen_metrics"

        private const val REQUEST_OVERLAY_PERMISSION = 1001
        private const val REQUEST_NOTIFICATION_PERMISSION = 1002

        /**
         * layout 后补采样的等待上限（启发式）。
         *
         * 调大：慢机/复杂页面更不容易误报 `after_layout_timeout`，代价是
         * 「高度真卡住」这条证据来得更晚。
         * 调小：卡住时更快留痕，但正常但偏慢的一次 relayout 会被误记成 timeout。
         * 600ms 是量级判断，尚未在朋友机上按真实样本校准。
         */
        private const val AFTER_LAYOUT_LOG_TIMEOUT_MS = 600L
    }

    private var overlayManager: QuizOverlayManager? = null

    /// layout 后补采样：只保留最近一次预约，避免连续 resize 时堆叠回调。
    private val afterLayoutHandler = Handler(Looper.getMainLooper())
    private var pendingAfterLayoutListener: View.OnLayoutChangeListener? = null
    private var afterLayoutTimeoutRunnable: Runnable? = null

    /// 仅当阅读页开启「音量键翻页」时才拦截音量键；
    /// 其余场景必须放行，否则整个 App 都调不了系统音量。
    private var volumeKeyNavEnabled = false
    private var readerKeyChannel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // 缓存 Engine 供 AccessibilityService 使用
        FlutterEngineCache.getInstance().put("quiz_engine", flutterEngine)

        overlayManager = QuizOverlayManager(this)

        // 网络类型上报（287 P1）：传输队列的"仅 Wi-Fi"闸门靠它拿当前网络。
        NetworkStatusProvider.attach(this, flutterEngine.dartExecutor.binaryMessenger)

        // 伪装成计算器：桌面图标/名称切换（activity-alias 双入口互斥）、
        // 最近任务缩略图遮挡（FLAG_SECURE）、分身检测。界面全在 Dart 侧。
        DisguiseController.attach(this, flutterEngine.dartExecutor.binaryMessenger)

        // 播放器亮度 / 音量手势（④）：只改本窗口亮度与媒体音量，失败不抛。
        PlayerGestureChannel.attach(this, flutterEngine.dartExecutor.binaryMessenger)

        // 画中画（⑥A）：进/出小窗 + 播放中自动进小窗。
        PlayerPipChannel.attach(this, flutterEngine.dartExecutor.binaryMessenger)

        // 后台播放（⑥B）：媒体通知 + 息屏保活；通知按钮从这里推回 Dart。
        PlaybackNotificationChannel.attach(
            this,
            flutterEngine.dartExecutor.binaryMessenger,
        )

        // 小窗诊断通道：logcat 之外再给 Dart 侧 AppLogger 一份，
        // 让拿不到 adb 的用户能直接在「调试日志」页复制现场。
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            FlutterWindowDiagnostics.CHANNEL,
        ).also { diagnosticsChannel ->
            FlutterWindowDiagnostics.attachChannel(diagnosticsChannel)
            diagnosticsChannel.setMethodCallHandler { call, result ->
                when (call.method) {
                    FlutterWindowDiagnostics.METHOD_READY -> {
                        // Dart handler 已就位，回放引擎就绪前攒下的早期事件。
                        FlutterWindowDiagnostics.onDartReady()
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        }

        // 尽早请求通知权限，避免 setOverlayVisible 时权限还没授予
        if (Build.VERSION.SDK_INT >= 33) {
            if (checkSelfPermission("android.permission.POST_NOTIFICATIONS") !=
                android.content.pm.PackageManager.PERMISSION_GRANTED
            ) {
                requestPermissions(arrayOf("android.permission.POST_NOTIFICATIONS"), REQUEST_NOTIFICATION_PERMISSION)
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "isAccessibilityEnabled" -> {
                    result.success(isAccessibilityServiceEnabled())
                }
                // 无障碍「开关」与「服务在跑」是两件事，分开如实回报。
                // 真机 2026-11-29：自检页第一格显示「未启用」而用户坚称开关是开的，
                // 单看一个布尔值无法区分「开关被系统关了」与「服务被 ROM 杀掉了」。
                "accessibilityDiagnostics" -> {
                    result.success(accessibilityDiagnostics())
                }
                "requestAccessibility" -> {
                    openAccessibilitySettings()
                    result.success(true)
                }
                "requestOverlayPermission" -> {
                    requestOverlayPermission()
                    result.success(true)
                }
                "requestNotificationPermission" -> {
                    requestNotificationPermission()
                    result.success(true)
                }
                "setOverlayVisible" -> {
                    val visible = call.argument<Boolean>("visible") ?: false
                    val mode = call.argument<String>("displayMode")
                    if (overlayManager == null) overlayManager = QuizOverlayManager(this)
                    overlayManager?.setDisplayMode(mode)
                    try {
                        if (visible) {
                            overlayManager?.setVisible(true)
                        } else {
                            overlayManager?.setVisible(false)
                        }
                        val diag = overlayManager?.diagnose() ?: mapOf(
                            "visible" to false,
                            "accessibilityRunning" to false,
                            "hasOverlayView" to false,
                            "canDrawOverlays" to false,
                            "notificationReady" to false,
                            "reason" to "unknown"
                        )
                        // 若悬浮窗未显示出且缺少悬浮窗权限，自动跳转设置页（与通知权限同理）
                        val reason = diag["reason"] as? String ?: "unknown"
                        val needOverlay = reason == "need_overlay_or_notification" ||
                            reason == "need_permission" ||
                            reason == "a11y_failed_need_overlay"
                        if (visible && diag["visible"] == false && needOverlay &&
                            !(diag["canDrawOverlays"] as? Boolean ?: false)
                        ) {
                            requestOverlayPermission()
                        }
                        result.success(diag)
                    } catch (e: Throwable) {
                        result.success(mapOf(
                            "visible" to false,
                            "accessibilityRunning" to false,
                            "hasOverlayView" to false,
                            "canDrawOverlays" to false,
                            "notificationReady" to false,
                            "reason" to "exception:${e.message}"
                        ))
                    }
                }
                "isOverlayVisible" -> {
                    result.success(overlayManager?.hasOverlayWindow() ?: false)
                }
                "hasOverlayPermission" -> {
                    result.success(hasOverlayPermission())
                }
                "updateOverlayContent" -> {
                    val question = call.argument<String>("question") ?: ""
                    val answers = call.argument<String>("answers")
                    val isSearching = call.argument<Boolean>("isSearching")
                    val mode = call.argument<String>("displayMode")
                    val status = call.argument<String>("status")
                    val answerKey = call.argument<String>("answerKey")
                    val similarity = call.argument<Int>("similarity")
                    val matchIndex = call.argument<Int>("matchIndex")
                    val matchCount = call.argument<Int>("matchCount")
                    @Suppress("UNCHECKED_CAST")
                    val answersList = call.argument<List<String>>("answersList")
                        ?: (call.argument<List<*>>("answersList")?.mapNotNull { it?.toString() })
                    if (overlayManager == null) overlayManager = QuizOverlayManager(this)
                    overlayManager?.setDisplayMode(mode)
                    overlayManager?.updateContent(
                        question, answers, isSearching,
                        status = status,
                        answerKey = answerKey,
                        similarity = similarity,
                        matchIndex = matchIndex,
                        matchCount = matchCount,
                        answersList = answersList,
                    )
                    result.success(true)
                }
                "onQuestionCaptured" -> {
                    // 来自 AccessibilityService 的题目捕获回调
                    val question = call.argument<String>("question") ?: ""
                    // 转发到 Flutter 层做搜题
                    flutterEngine.dartExecutor.binaryMessenger.let {
                        MethodChannel(it, CHANNEL).invokeMethod("onQuestionCaptured", mapOf(
                            "question" to question
                        ))
                    }
                    result.success(true)
                }
                "updateRegion" -> {
                    val left = call.argument<Double>("left")?.toInt() ?: return@setMethodCallHandler
                    val top = call.argument<Double>("top")?.toInt() ?: return@setMethodCallHandler
                    val right = call.argument<Double>("right")?.toInt() ?: return@setMethodCallHandler
                    val bottom = call.argument<Double>("bottom")?.toInt() ?: return@setMethodCallHandler

                    val intent = Intent(QuizAccessibilityService.ACTION_UPDATE_REGION).apply {
                        setPackage(packageName)
                        putExtra("left", left)
                        putExtra("top", top)
                        putExtra("right", right)
                        putExtra("bottom", bottom)
                    }
                    try {
                        sendBroadcast(intent)
                    } catch (_: Exception) {}

                    result.success(true)
                }
                "updateAiProcess" -> {
                    val text = call.argument<String>("text")
                    val ok = QuizAccessibilityService.updateAiProcessIfRunning(text)
                    result.success(ok)
                }
                "openRegionSelector" -> {
                    val opened = QuizAccessibilityService.enterRegionModeIfRunning()
                    result.success(opened)
                }
                "openImageRegionSelector" -> {
                    val opened = QuizAccessibilityService.enterImageRegionModeIfRunning()
                    result.success(opened)
                }
                "captureImageRegionScreenshot" -> {
                    val requestId = call.argument<Int>("requestId") ?: 0
                    val started = QuizAccessibilityService.captureImageRegionIfRunning(
                        requestId = requestId,
                        callback = { bytes ->
                            runOnUiThread {
                                if (bytes != null) {
                                    val dHash = QuizAccessibilityService.computeDHashFromPng(bytes)
                                    result.success(mapOf("bytes" to bytes, "dHash" to dHash))
                                } else {
                                    result.success(null)
                                }
                            }
                        },
                    )
                    if (!started) result.success(null)
                }
                "captureRegionScreenshot" -> {
                    val requestId = call.argument<Int>("requestId") ?: 0
                    val started = QuizAccessibilityService.captureRegionIfRunningWithRequestId(
                        requestId = requestId,
                        callback = { bytes ->
                            runOnUiThread {
                                if (bytes != null) {
                                    val dHash = QuizAccessibilityService.computeDHashFromPng(bytes)
                                    result.success(mapOf("bytes" to bytes, "dHash" to dHash))
                                } else {
                                    result.success(null)
                                }
                            }
                        },
                    )
                    if (!started) result.success(null)
                }
                "getLastScreenshot" -> {
                    // 兼容旧客户端；新代码不再依赖此全局缓存。
                    result.success(QuizAccessibilityService.lastScreenshotBytes)
                }
                "probeFromSavedRegion" -> {
                    val ok = QuizAccessibilityService.probeFromSavedRegionIfRunning()
                    result.success(ok)
                }
                "readScreenProbe" -> {
                    // 只读探针：读一次前台窗口文本并回报，不触发搜题、不弹浮层。
                    // 自检页用它判断「无障碍服务此刻到底能不能读屏」。
                    val bypassRegion = call.argument<Boolean>("bypassRegion") ?: true
                    val started = QuizAccessibilityService.readScreenProbeIfRunning(
                        bypassRegion,
                    ) { payload ->
                        // 回调在无障碍服务的主线程上执行，必须切回 Activity 的
                        // UI 线程再回 result（MethodChannel.Result 要求主线程）。
                        runOnUiThread { result.success(payload) }
                    }
                    if (!started) {
                        // 服务没在跑：直接给结构化结论，而不是让 Dart 侧等超时。
                        result.success(
                            mapOf(
                                "ok" to false,
                                "reason" to "service_not_running",
                                "detail" to "无障碍服务进程没有在运行。" +
                                    "系统可能把它清理了：到「设置 → 无障碍」确认服务仍开启，" +
                                    "并在系统设置里放行 Box 的自启动 / 后台运行。",
                                "ms" to 0,
                                "bypassRegion" to bypassRegion,
                            ),
                        )
                    }
                }
                "onConfigChanged" -> {
                    val ok = QuizAccessibilityService.onConfigChangedIfRunning()
                    result.success(ok)
                }
                "setOverlayOpacity" -> {
                    val opacity = (call.argument<Double>("opacity") ?: 1.0).toFloat()
                        .coerceIn(0.3f, 1.0f)
                    QuizAccessibilityService.setOverlayOpacityIfRunning(opacity)
                    result.success(true)
                }
                "setOverlaySize" -> {
                    val widthDp = (call.argument<Double>("widthDp") ?: 320.0).toFloat()
                    val heightDp = (call.argument<Double>("heightDp") ?: 320.0).toFloat()
                    result.success(QuizAccessibilityService.setOverlaySizeIfRunning(widthDp, heightDp))
                }
                "resetOverlaySize" -> {
                    result.success(QuizAccessibilityService.resetOverlaySizeIfRunning())
                }
                "applyRegionPreset" -> {
                    val l = (call.argument<Double>("left") ?: 0.0).toFloat()
                    val t = (call.argument<Double>("top") ?: 0.0).toFloat()
                    val r = (call.argument<Double>("right") ?: 1.0).toFloat()
                    val b = (call.argument<Double>("bottom") ?: 1.0).toFloat()
                    // 主路径是 service-owned selector；仅在服务未运行时兼容旧 manager。
                    val appliedByService = QuizAccessibilityService.applyRegionPresetIfRunning(l, t, r, b)
                    if (!appliedByService) {
                        if (overlayManager == null) overlayManager = QuizOverlayManager(this)
                        overlayManager?.applyRegionPreset(l, t, r, b)
                    }
                    result.success(true)
                }
                "setRegionProbeResult" -> {
                    val title = call.argument<String>("title") ?: "预览"
                    val body = call.argument<String>("body") ?: ""
                    QuizAccessibilityService.setProbeResultIfRunning(title, body)
                    result.success(true)
                }
                "showOcrEntryOverlay" -> {
                    val opened = QuizAccessibilityService.showOcrEntryOverlayIfRunning()
                    result.success(opened)
                }
                "hideOcrEntryOverlay" -> {
                    QuizAccessibilityService.hideOcrEntryOverlay()
                    result.success(true)
                }
                "ocrEntryFill" -> {
                    val question = call.argument<String>("question") ?: ""
                    val options = call.argument<String>("options") ?: ""
                    val answer = call.argument<String>("correctAnswer") ?: ""
                    val analysis = call.argument<String>("analysis") ?: ""
                    val raw = call.argument<String>("raw") ?: ""
                    val status = call.argument<String>("status") ?: "已填充"
                    QuizOcrEntryOverlay.applyParsed(question, options, answer, analysis, raw, status)
                    result.success(true)
                }
                "ocrEntrySetStatus" -> {
                    val msg = call.argument<String>("message") ?: ""
                    QuizOcrEntryOverlay.setStatus(msg)
                    result.success(true)
                }

                else -> result.notImplemented()
            }
        }

        // ── 远程存储：传输保活（284 P1）──
        // 传输入队期间挂一个前台服务，避免 app 退到后台被系统回收导致传输中断；
        // 通知 ID 与视频下载分开（1002 / 1001），两边状态机互不干扰。
        TransferKeepAliveChannel.register(flutterEngine.dartExecutor.binaryMessenger, this)
        // ── 漫画离线下载：下载期间保活 + 下完留一条通知（2026-10-02）──
        // 通知 ID 1003，与视频下载 1001、远端传输 1002 分开：各管各的状态机。
        ComicKeepAliveChannel.register(flutterEngine.dartExecutor.binaryMessenger, this)
        // 换过通道口令之后，终端页要先把 WebView 缓存的旧 Basic 凭据清掉，否则它会
        // 一直用旧身份（缓存命中时 onReceivedHttpAuthRequest 不会被调用）。
        WebViewAuthCacheChannel.register(flutterEngine.dartExecutor.binaryMessenger, this)

        // ── 远程存储：接收系统分享（286 P3）──
        // 冷启动：Intent 在 configureFlutterEngine 时已经就位，这里先收下来攒着
        // （Dart 侧 handler 还没挂）；热启动走下面的 onNewIntent。
        ShareInboxReceiver.register(flutterEngine.dartExecutor.binaryMessenger)
        ShareInboxReceiver.handleIntent(intent, this)

        // ── 插件分享码深链（boxapp://plugin?c=CODE）──
        // 与分享同一条"冷启动攒着 / 热启动直接推"的路子，见 DeepLinkReceiver。
        DeepLinkReceiver.register(flutterEngine.dartExecutor.binaryMessenger, this)
        DeepLinkReceiver.handleIntent(intent)

        // ── 插件 openUrl：打开 https 链接 ──
        ExternalLinkBridge.register(flutterEngine.dartExecutor.binaryMessenger, this)

        // ── 远程存储：视频首帧抽取（284 D8）──
        // 为什么在原生：Flutter 没有视频解码器，video_player 只能播不能抽帧；
        // MediaMetadataRetriever 能对 http(s) URL 直接取关键帧（按需 Range），
        // 远端视频不必先整段下载。非 Android / 失败时 Dart 侧回退通用图标。
        VideoFrameExtractor.register(flutterEngine.dartExecutor.binaryMessenger)

        // ── 视频下载 MethodChannel（独立通道）──
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, DOWNLOAD_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "enqueue" -> {
                    val args = mutableMapOf<String, Any?>()
                    call.arguments?.let {
                        if (it is Map<*, *>) {
                            @Suppress("UNCHECKED_CAST")
                            args.putAll(it as Map<String, Any?>)
                        }
                    }
                    handleEnqueue(args, result)
                }
                "pause" -> handleControlPause(call.argument("id"), result)
                "resume" -> handleControlResume(call.argument("id"), result)
                "cancel" -> handleControlCancel(call.argument("id"), result)
                "remove" -> handleRemove(call.argument("id"), result)
                "snapshots" -> handleSnapshots(result)
                else -> result.notImplemented()
            }
        }

        // ── 屏幕物理尺寸 MethodChannel（刻度尺用真实 xdpi/ydpi）──
        // 为什么不用 Dart 侧 devicePixelRatio*160 估算：那是 Android 基准密度，
        // 不同机型系统性偏几毫米。DisplayMetrics.xdpi/ydpi 才是本机真实值。
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            SCREEN_METRICS_CHANNEL,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "getScreenMetrics" -> {
                    val dm = resources.displayMetrics
                    result.success(
                        mapOf(
                            "widthPx" to dm.widthPixels,
                            "heightPx" to dm.heightPixels,
                            "xdpi" to dm.xdpi.toDouble(),
                            "ydpi" to dm.ydpi.toDouble(),
                            "densityDpi" to dm.densityDpi,
                        )
                    )
                }
                else -> result.notImplemented()
            }
        }

        // ── 阅读器按键 MethodChannel（音量键翻页）──
        readerKeyChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            READER_KEYS_CHANNEL,
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    // 阅读页进入/退出、或用户拨动开关时调用。
                    // 退出阅读页必须置 false，否则音量键在别的页面也被吞掉。
                    "setVolumeKeyNavEnabled" -> {
                        volumeKeyNavEnabled = call.argument<Boolean>("enabled") ?: false
                        result.success(true)
                    }
                    "isVolumeKeyNavEnabled" -> result.success(volumeKeyNavEnabled)
                    else -> result.notImplemented()
                }
            }
        }
    }

    // ─────────────────────── 音量键翻页 ───────────────────────

    /// 在 dispatch 阶段拦截，早于任何 View 消费音量键。
    /// 只吞 ACTION_DOWN 并向 Flutter 派发一次翻页；ACTION_UP 同样吞掉，
    /// 否则系统会在抬起时补一次音量 UI。长按 repeatCount>0 也放行给翻页，
    /// 让用户可以按住连续翻页。
    override fun dispatchKeyEvent(event: android.view.KeyEvent): Boolean {
        if (!volumeKeyNavEnabled) return super.dispatchKeyEvent(event)

        val direction = when (event.keyCode) {
            android.view.KeyEvent.KEYCODE_VOLUME_UP -> "previous"
            android.view.KeyEvent.KEYCODE_VOLUME_DOWN -> "next"
            else -> return super.dispatchKeyEvent(event)
        }

        if (event.action == android.view.KeyEvent.ACTION_DOWN) {
            try {
                readerKeyChannel?.invokeMethod(
                    "onVolumeKey",
                    mapOf("direction" to direction),
                )
            } catch (_: Throwable) {
                // 通道异常不能让按键卡死，也不回落到系统音量——
                // 用户已明确开启翻页，突然改音量比无响应更糟。
            }
        }
        return true
    }

    // ─────────────────────── 下载任务处理 ───────────────────────

    private fun handleEnqueue(args: Map<String, Any?>, result: MethodChannel.Result) {
        try {
            val taskId = args["id"]?.toString() ?: ""
            val mediaUrl = args["media_url"]?.toString() ?: ""
            val episodeName = args["episode_name"]?.toString() ?: ""
            val sourceName = args["source_name"]?.toString() ?: ""

            if (taskId.isEmpty()) {
                result.error("INVALID_ARGS", "Missing task id", null)
                return
            }
            if (mediaUrl.isEmpty()) {
                result.error("INVALID_ARGS", "Missing media url", null)
                return
            }
            if (!mediaUrl.startsWith("https://")) {
                result.error("UNSUPPORTED_URL", "仅支持 HTTPS 地址", null)
                return
            }

            val referer = args["referer"]?.toString() ?: ""

            val bundle = Bundle().apply {
                putString("id", taskId)
                putString("media_url", mediaUrl)
                putString("episode_name", episodeName)
                putString("source_name", sourceName)
                putString("referer", referer)
            }

            val intent = Intent(this, VideoDownloadService::class.java).apply {
                action = VideoDownloadService.ACTION_ENQUEUE
                putExtra(VideoDownloadService.EXTRA_TASK_DATA, bundle)
            }
            // startForegroundService 在 Android 8+ 上需要 FOREGROUND_SERVICE_MEDIA_PLAYBACK 权限
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(intent)
            } else {
                startService(intent)
            }
            result.success(true)
        } catch (e: Exception) {
            result.error("ENQUEUE_FAILED", e.message, null)
        }
    }

    private fun sendControlIntent(action: String, taskId: String) {
        val intent = Intent(this, VideoDownloadService::class.java).apply {
            this.action = action
            putExtra(VideoDownloadService.EXTRA_TASK_ID, taskId)
        }
        // 控制指令不启动前台服务：若服务已死，控制无意义（任务快照也已清空）。
        try {
            startService(intent)
        } catch (_: Exception) {
            // 服务未运行时 startService 可能抛异常，静默忽略——控制目标已不存在。
        }
    }

    private fun handleControlPause(taskId: String?, result: MethodChannel.Result) {
        if (taskId == null || taskId.isEmpty()) {
            return result.error("INVALID_ARGS", "Missing task id", null)
        }
        sendControlIntent(VideoDownloadService.ACTION_PAUSE, taskId)
        result.success(true)
    }

    private fun handleControlResume(taskId: String?, result: MethodChannel.Result) {
        if (taskId == null || taskId.isEmpty()) {
            return result.error("INVALID_ARGS", "Missing task id", null)
        }
        if (VideoDownloadService.taskForId(this, taskId) == null) {
            return result.error("TASK_NOT_FOUND", "下载任务不存在，请重新创建", null)
        }
        sendControlIntent(VideoDownloadService.ACTION_RESUME, taskId)
        result.success(true)
    }

    private fun handleControlCancel(taskId: String?, result: MethodChannel.Result) {
        if (taskId == null || taskId.isEmpty()) {
            return result.error("INVALID_ARGS", "Missing task id", null)
        }
        sendControlIntent(VideoDownloadService.ACTION_CANCEL, taskId)
        result.success(true)
    }

    private fun handleRemove(taskId: String?, result: MethodChannel.Result) {
        if (taskId == null || taskId.isEmpty()) {
            return result.error("INVALID_ARGS", "Missing task id", null)
        }
        sendControlIntent(VideoDownloadService.ACTION_REMOVE, taskId)
        result.success(true)
    }

    private fun handleSnapshots(result: MethodChannel.Result) {
        VideoDownloadService.restoreTasks(this)
        result.success(VideoDownloadService.snapshotList())
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        // 热启动（App 已在后台/前台）：launchMode=singleTop 复用本 Activity，
        // 分享进来的文件直接推给 Dart 侧弹面板。
        setIntent(intent)
        ShareInboxReceiver.handleIntent(intent, this)
        // 点分享码链接时 App 可能正在别的页面：这里把码推给 Dart 弹导入确认。
        DeepLinkReceiver.handleIntent(intent)
    }

    override fun onDestroy() {
        // 分享接收通道绑在本次 engine 上，随 Activity 解绑（同 FlutterWindowDiagnostics）。
        ShareInboxReceiver.detach()
        // 深链通道同理：不解绑的话重建后码会投向失效 channel。
        DeepLinkReceiver.detach()
        // 打开链接通道同理。
        ExternalLinkBridge.detach()
        // 关键：只清掉 Activity 持有的普通悬浮窗/区域选择器。
        // 无障碍答案窗（TYPE_ACCESSIBILITY_OVERLAY）必须跨 Activity 存活——
        // 用户切到驾考/考试 App 时 MainActivity 常被 destroy，若这里 hide 全部，
        // 就会出现「启用成功但屏幕上看不到悬浮窗」。
        overlayManager?.hideActivityOwned()
        // layout 后补采样的 listener/timeout 都持有 decorView 与 this，
        // Activity 销毁时必须撤掉，否则泄漏且会往失效 channel 投递。
        cancelAfterLayoutLog()
        // 诊断通道绑在这个 Activity 的 engine 上，必须随之解绑，
        // 否则重建后事件会投向失效 channel 而静默丢掉。
        FlutterWindowDiagnostics.detachChannel()
        // 仅在 AccessibilityService 已停止时才移除引擎缓存。
        // 若无障碍服务仍在运行（如用户切到驾考App），quiz_engine 必须保留在缓存中，
        // 否则 QuizAccessibilityService.resolveChannel() 拿不到 FlutterEngine，
        // 导致 onQuestionCaptured 等回调静默丢失。
        try {
            if (EngineCacheRetentionPolicy.shouldEvictEngineCache(
                    QuizAccessibilityService.isRunning()
                )
            ) {
                FlutterEngineCache.getInstance().remove("quiz_engine")
            }
        } catch (_: Throwable) {
        }
        super.onDestroy()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQUEST_OVERLAY_PERMISSION) {
            if (hasOverlayPermission()) {
                // 悬浮窗权限已授予：立即尝试普通悬浮窗展示答案（不再仅限区域选择器）
                overlayManager?.setVisible(true)
            }
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int, permissions: Array<out String>, grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQUEST_NOTIFICATION_PERMISSION) {
            if (grantResults.isNotEmpty() && grantResults[0] == android.content.pm.PackageManager.PERMISSION_GRANTED) {
                // 权限已授予，立即触发通知栏兜底
                overlayManager?.retryShowNotification()
            }
        }
    }

    /**
     * 无障碍服务「开关已打开」与「进程真的活着」是两件事。
     *
     * 2026-11-29 真机自检的坑：第一格显示「未启用」，可悬浮窗当时明明没有、
     * 「悬浮窗可见」也是否 —— 只看开关值会把两种完全不同的故障混成一句
     * 「未启用」，用户去无障碍设置里看到开关是开的，就不知道下一步该做什么。
     *
     * 返回三个独立事实：
     *   - enabled：系统设置里的开关值（用户视角的「我开了」）；
     *   - running：服务进程真的在跑（isRunning()，截图/读屏的唯一前提）；
     *   - apiLevelOk：takeScreenshot 需要 API 30+，低版本读屏永远拿不到图。
     */
    private fun accessibilityDiagnostics(): Map<String, Any> = mapOf(
        "enabled" to isAccessibilityServiceEnabled(),
        "running" to QuizAccessibilityService.isRunning(),
        "overlayView" to QuizAccessibilityService.hasOverlayView(),
        "apiLevelOk" to (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R),
        "apiLevel" to Build.VERSION.SDK_INT,
    )

    /**
     * 系统设置里的无障碍开关是否指向本服务。
     *
     * ⚠️ 2026-11-30 修复：原来只按完整形式 `${packageName}/top.hpa888.box.QuizAccessibilityService`
     * 做 `contains` 比对，**不认缩写形式**。
     *
     * Android 在 `ENABLED_ACCESSIBILITY_SERVICES` 里存的组件名，不同 ROM/系统版本
     * 写法不一致：
     *   · 完整：top.hpa888.box/top.hpa888.box.QuizAccessibilityService
     *   · 缩写：top.hpa888.box/.QuizAccessibilityService     ← 只有包名 + 短类名
     * 缩写形式不含完整串，`contains` 直接返回 false ⇒ 自检页报「未启用」，
     * 而用户去设置页看开关明明是开的。这就是「设置里开着、App 说没开」的死结。
     *
     * 现在两种写法都认，并且逐项比对（用 ':' 分隔的多服务串），
     * 不做宽泛的 contains —— 否则同包名下挂别的服务也会被误判成本服务已启用。
     */
    private fun isAccessibilityServiceEnabled(): Boolean {
        val cls = "top.hpa888.box.QuizAccessibilityService"
        val shortForm = "$packageName/.QuizAccessibilityService"
        val fullForm = "$packageName/$cls"
        return try {
            val enabled = Settings.Secure.getString(
                contentResolver,
                Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES
            ) ?: return false
            enabled.split(':').any { entry ->
                val e = entry.trim()
                e.equals(fullForm, ignoreCase = true) ||
                    e.equals(shortForm, ignoreCase = true) ||
                    // 有些 ROM 大写类名或带额外空格
                    e.replace(" ", "").equals(fullForm, ignoreCase = true)
            }
        } catch (_: Exception) {
            false
        }
    }

    private fun openAccessibilitySettings() {
        // 直接打开系统无障碍设置页（最稳，全 ROM 通用）。附带跳转到本服务的深链参数，
        // 部分 AOSP/原生 ROM 会直接定位到“答题助手”开关；不支持的 ROM 也只是停在列表页。
        val intent = Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).apply {
            putExtra(":settings:fragment_args_key", "top.hpa888.box/.QuizAccessibilityService")
            putExtra(":settings:fragment_package", "top.hpa888.box")
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        try {
            startActivity(intent)
        } catch (_: Exception) {
            // 极端兜底：仅打开无障碍总页
            try {
                startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                })
            } catch (_: Exception) {
            }
        }
    }

    private fun hasOverlayPermission(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            return Settings.canDrawOverlays(this)
        }
        return true
    }

    private fun requestOverlayPermission() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val intent = Intent(
                Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                android.net.Uri.parse("package:$packageName")
            ).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivityForResult(intent, REQUEST_OVERLAY_PERMISSION)
        }
    }

    private fun requestNotificationPermission() {
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission("android.permission.POST_NOTIFICATIONS") != android.content.pm.PackageManager.PERMISSION_GRANTED
        ) {
            requestPermissions(arrayOf("android.permission.POST_NOTIFICATIONS"), REQUEST_NOTIFICATION_PERMISSION)
        }
    }
}
