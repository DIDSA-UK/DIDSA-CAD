package uk.snail_shell.didsa_cad_client

import androidx.webkit.ProxyConfig
import androidx.webkit.ProxyController
import androidx.webkit.WebViewFeature
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/// The app's only web view is the hidden one the offline slicer runs in (client/lib/slicer/offline/engine_page.dart), and it needs no
/// network. Its page's own rules stop what the page asks for, but the web view also opens connections ahead of time. So all its traffic goes
/// to a proxy that is not there, this device's own addresses too. This holds for every web view of the app, and nothing else in it.
object OfflineEngineSeal {
    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, "didsa/offline_engine").setMethodCallHandler { call, result ->
            when {
                call.method != "seal" -> result.notImplemented()
                !WebViewFeature.isFeatureSupported(WebViewFeature.PROXY_OVERRIDE) -> result.error("not_sealed", "This web view is too old", null)
                else -> {
                    val nowhere = ProxyConfig.Builder().addProxyRule("http://127.0.0.1:1").removeImplicitRules().build()
                    // Said only once it holds. Both run on the main thread.
                    ProxyController.getInstance().setProxyOverride(nowhere, { it.run() }) { result.success(null) }
                }
            }
        }
    }
}
