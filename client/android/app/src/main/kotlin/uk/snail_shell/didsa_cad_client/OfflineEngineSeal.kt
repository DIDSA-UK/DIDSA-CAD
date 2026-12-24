package uk.snail_shell.didsa_cad_client

import android.os.Build
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.annotation.RequiresApi
import androidx.webkit.ProxyConfig
import androidx.webkit.ProxyController
import androidx.webkit.WebViewFeature
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugins.webviewflutter.WebViewFlutterAndroidExternalApi

/// The app's only web view is the hidden one the offline slicer runs in (client/lib/slicer/offline/engine_page.dart), and it needs no
/// network. Its page's own rules stop what the page asks for, but the web view also opens connections ahead of time. So all its traffic goes
/// to a proxy that is not there, this device's own addresses too. This holds for every web view of the app, and nothing else in it.
object OfflineEngineSeal {
    fun register(engine: FlutterEngine) {
        val channel = MethodChannel(engine.dartExecutor.binaryMessenger, "didsa/offline_engine")
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "seal" -> seal(result)
                "guard" -> {
                    val id = call.argument<Number>("id")
                    val view = call.argument<Number>("view")?.let { WebViewFlutterAndroidExternalApi.getWebView(engine, it.toLong()) }
                    if (id == null || view == null) {
                        result.error("bad_call", null, null)
                    } else {
                        view.webViewClient = Guard { channel.invokeMethod("gone", mapOf("id" to id)) }
                        result.success(null)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun seal(result: MethodChannel.Result) {
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.PROXY_OVERRIDE)) return result.error("not_sealed", "This web view is too old", null)
        val nowhere = ProxyConfig.Builder().addProxyRule("http://127.0.0.1:1").removeImplicitRules().build()
        // Said only once it holds. Both run on the main thread.
        ProxyController.getInstance().setProxyOverride(nowhere, { it.run() }) { result.success(null) }
    }

    /// In the place of the package's own, which does not know of the web view's process being ended. Android does that when memory runs out,
    /// and then ends the whole app too, unless it is told here that the app can go on. From Android 8; before that there is no such process.
    private class Guard(private val gone: () -> Unit) : WebViewClient() {
        @RequiresApi(Build.VERSION_CODES.O)
        override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
            view.destroy() // it can only be thrown away
            gone()
            return true
        }

        /// It has the text it was given, and goes nowhere from there.
        override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest) = true
    }
}
