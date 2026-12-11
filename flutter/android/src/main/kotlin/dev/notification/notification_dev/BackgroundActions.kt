package dev.notification.notification_dev

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import dev.notification.sdk.NotificationActionEvent
import dev.notification.sdk.NotificationDev
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.FlutterCallbackInformation
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json

/**
 * Runs the Dart `NotificationDev.onBackgroundAction` handler in a headless Flutter engine.
 *
 * Dart stores two raw callback handles: the plugin's dispatcher entry point and the app's handler.
 * On a tap, the engine starts from the dispatcher (once per process, then reused), the dispatcher
 * calls `ready` on [CHANNEL], and each tap is sent as `action` with `{handle, event}`; the Dart reply
 * finishes the tap. The native SDK records the tap first and cancels this after its ~9 s budget.
 */
internal object BackgroundActions {
    const val CHANNEL = "dev.notification/sdk/background"
    private const val PREFERENCES = "dev.notification.notification_dev.background"
    private const val DISPATCHER = "dispatcherHandle"
    private const val CALLBACK = "callbackHandle"
    private val json = Json { encodeDefaults = true }

    data class Handles(val dispatcher: Long, val callback: Long)

    // Main thread only.
    private var engine: FlutterEngine? = null
    private var ready: CompletableDeferred<MethodChannel>? = null
    private var engineDispatcher = 0L
    private var startedAt = 0L

    @Volatile private var installed = false

    private fun preferences(context: Context) =
        context.applicationContext.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)

    fun load(context: Context): Handles? {
        val preferences = preferences(context)
        if (!preferences.contains(DISPATCHER) || !preferences.contains(CALLBACK)) return null
        return Handles(preferences.getLong(DISPATCHER, 0), preferences.getLong(CALLBACK, 0))
    }

    /** Persists [handles] (null removes them) and updates the native handler. */
    fun save(context: Context, handles: Handles?) {
        preferences(context).edit().apply {
            if (handles == null) clear() else putLong(DISPATCHER, handles.dispatcher).putLong(CALLBACK, handles.callback)
        }.commit()
        install(context)
    }

    /**
     * Sets the native SDK handler when Dart registered one. Runs at process start (AndroidX Startup),
     * before Android delivers the button broadcast to a cold process. A native handler set by the app
     * in Application.onCreate replaces this one.
     */
    fun install(context: Context) {
        val application = context.applicationContext
        if (load(application) != null) {
            NotificationDev.onBackgroundAction { event -> run(application, event) }
            installed = true
        } else if (installed) {
            NotificationDev.onBackgroundAction(null)
            installed = false
        }
    }

    private suspend fun run(context: Context, event: NotificationActionEvent) {
        // Removed after the handler was installed: the SDK already recorded the tap.
        val handles = load(context) ?: return
        val encoded = json.encodeToString(NotificationActionEvent.serializer(), event)
        withContext(Dispatchers.Main.immediate) {
            val channel = start(context, handles.dispatcher).await()
            suspendCancellableCoroutine { continuation ->
                channel.invokeMethod(
                    "action", mapOf("handle" to handles.callback, "event" to encoded),
                    object : MethodChannel.Result {
                        override fun success(result: Any?) {
                            if (continuation.isActive) continuation.resumeWith(Result.success(Unit))
                        }

                        override fun error(code: String, message: String?, details: Any?) {
                            if (continuation.isActive) {
                                continuation.resumeWith(Result.failure(IllegalStateException("$code: $message")))
                            }
                        }

                        override fun notImplemented() {
                            if (continuation.isActive) {
                                continuation.resumeWith(Result.failure(IllegalStateException("Background dispatcher missing")))
                            }
                        }
                    })
            }
        }
    }

    /** Gets or starts the background engine; completes when its Dart dispatcher is ready. */
    private fun start(context: Context, dispatcher: Long): CompletableDeferred<MethodChannel> {
        // A dispatcher that never reported ready (for example after a Dart error) is restarted.
        ready?.takeIf {
            engineDispatcher == dispatcher && (it.isCompleted || SystemClock.elapsedRealtime() - startedAt < 9_000)
        }?.let { return it }
        stop()
        startedAt = SystemClock.elapsedRealtime()
        val deferred = CompletableDeferred<MethodChannel>()
        ready = deferred
        engineDispatcher = dispatcher
        fun fail(error: Throwable) {
            deferred.completeExceptionally(error)
            if (ready === deferred) stop()
        }
        try {
            val loader = FlutterInjector.instance().flutterLoader()
            loader.startInitialization(context)
            loader.ensureInitializationCompleteAsync(context, null, Handler(Looper.getMainLooper())) {
                if (ready !== deferred) return@ensureInitializationCompleteAsync
                try {
                    // Null after an app update until the app runs again and re-registers the handler.
                    val information = FlutterCallbackInformation.lookupCallbackInformation(dispatcher)
                        ?: throw IllegalStateException("Background dispatcher not found; open the app once")
                    // Registers the app's plugins, so the handler can use them.
                    val flutterEngine = FlutterEngine(context)
                    engine = flutterEngine
                    val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
                    channel.setMethodCallHandler { call, result ->
                        if (call.method == "ready") {
                            deferred.complete(channel)
                            result.success(null)
                        } else {
                            result.notImplemented()
                        }
                    }
                    flutterEngine.dartExecutor.executeDartCallback(
                        DartExecutor.DartCallback(context.assets, loader.findAppBundlePath(), information))
                } catch (error: Exception) {
                    fail(error)
                }
            }
        } catch (error: Exception) {
            fail(error)
        }

        return deferred
    }

    private fun stop() {
        ready?.completeExceptionally(IllegalStateException("Background engine restarted"))
        engine?.destroy()
        engine = null
        ready = null
        engineDispatcher = 0
    }
}
