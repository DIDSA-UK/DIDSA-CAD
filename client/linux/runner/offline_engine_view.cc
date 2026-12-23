#include "offline_engine_view.h"

#include <webkit2/webkit2.h>

namespace {

// For the page and its helpers together. The web process is ended when it needs more.
constexpr guint kMemoryLimitMb = 3072;

// Nobody is there. The page's own rules forbid all network, but WebKit still opens connections ahead of time, for a link that is clicked
// or that asks for it. Everything it tries goes here instead, this device's own addresses too.
constexpr char kNowhere[] = "http://127.0.0.1:1";

constexpr char kHandler[] = "DidsaSlicer";
constexpr char kBridge[] =
    "window.DidsaSlicer = {postMessage: (text) => window.webkit.messageHandlers.DidsaSlicer.postMessage(text)};";

FlMethodChannel* channel = nullptr;
GHashTable* views = nullptr;  // id -> WebKitWebView, which it owns

int64_t id_of(gpointer view) { return GPOINTER_TO_INT(g_object_get_data(G_OBJECT(view), "didsa-id")); }

void tell(const char* what, gpointer view, const char* text) {
  g_autoptr(FlValue) args = fl_value_new_map();
  fl_value_set_string_take(args, "id", fl_value_new_int(id_of(view)));
  if (text != nullptr) fl_value_set_string_take(args, "text", fl_value_new_string(text));
  fl_method_channel_invoke_method(channel, what, args, nullptr, nullptr, nullptr);
}

void on_message(WebKitUserContentManager*, WebKitJavascriptResult* result, gpointer view) {
  JSCValue* value = webkit_javascript_result_get_js_value(result);
  if (!jsc_value_is_string(value)) return;
  g_autofree char* text = jsc_value_to_string(value);
  tell("message", view, text);
}

void on_gone(WebKitWebView* view, WebKitWebProcessTerminationReason, gpointer) { tell("gone", view, nullptr); }

// Only the text it was given: no other page, no new window, no download.
gboolean on_decide(WebKitWebView*, WebKitPolicyDecision* decision, WebKitPolicyDecisionType type, gpointer) {
  if (type == WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION) {
    WebKitNavigationAction* action =
        webkit_navigation_policy_decision_get_navigation_action(WEBKIT_NAVIGATION_POLICY_DECISION(decision));
    const gchar* uri = webkit_uri_request_get_uri(webkit_navigation_action_get_request(action));
    if (g_strcmp0(uri, "about:blank") == 0) return FALSE;
  } else if (type == WEBKIT_POLICY_DECISION_TYPE_RESPONSE) {
    const gchar* uri = webkit_uri_request_get_uri(
        webkit_response_policy_decision_get_request(WEBKIT_RESPONSE_POLICY_DECISION(decision)));
    if (g_strcmp0(uri, "about:blank") == 0) return FALSE;
  }
  webkit_policy_decision_ignore(decision);
  return TRUE;
}

gboolean on_permission(WebKitWebView*, WebKitPermissionRequest* request, gpointer) {
  webkit_permission_request_deny(request);
  return TRUE;
}

void let_go(gpointer data) {
  WebKitWebView* view = WEBKIT_WEB_VIEW(data);
  g_signal_handlers_disconnect_by_func(webkit_web_view_get_user_content_manager(view),
                                       reinterpret_cast<gpointer>(on_message), view);
  g_signal_handlers_disconnect_by_func(view, reinterpret_cast<gpointer>(on_gone), nullptr);
  // Whatever still runs in it ends here, not when the last reference happens to go.
  webkit_web_view_terminate_web_process(view);
  gtk_widget_destroy(GTK_WIDGET(view));
  g_object_unref(view);
}

void open_view(int id, const char* html) {
  WebKitMemoryPressureSettings* memory = webkit_memory_pressure_settings_new();
  webkit_memory_pressure_settings_set_memory_limit(memory, kMemoryLimitMb);
  webkit_memory_pressure_settings_set_kill_threshold(memory, 1.0);
  g_autoptr(WebKitWebsiteDataManager) nothing_kept = webkit_website_data_manager_new_ephemeral();
  WebKitNetworkProxySettings* nowhere = webkit_network_proxy_settings_new(kNowhere, nullptr);
  webkit_website_data_manager_set_network_proxy_settings(nothing_kept, WEBKIT_NETWORK_PROXY_MODE_CUSTOM, nowhere);
  webkit_network_proxy_settings_free(nowhere);
  g_autoptr(WebKitWebContext) context = WEBKIT_WEB_CONTEXT(g_object_new(
      WEBKIT_TYPE_WEB_CONTEXT, "website-data-manager", nothing_kept, "memory-pressure-settings", memory, nullptr));
  webkit_memory_pressure_settings_free(memory);

  g_autoptr(WebKitUserContentManager) content = webkit_user_content_manager_new();
  WebKitUserScript* bridge = webkit_user_script_new(kBridge, WEBKIT_USER_CONTENT_INJECT_TOP_FRAME,
                                                    WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START, nullptr, nullptr);
  webkit_user_content_manager_add_script(content, bridge);
  webkit_user_script_unref(bridge);

  GtkWidget* view = GTK_WIDGET(g_object_ref_sink(g_object_new(WEBKIT_TYPE_WEB_VIEW, "web-context", context,
                                                             "user-content-manager", content, nullptr)));
  g_object_set_data(G_OBJECT(view), "didsa-id", GINT_TO_POINTER(id));
  g_signal_connect(content, "script-message-received::DidsaSlicer", G_CALLBACK(on_message), view);
  webkit_user_content_manager_register_script_message_handler(content, kHandler);
  g_signal_connect(view, "web-process-terminated", G_CALLBACK(on_gone), nullptr);
  g_signal_connect(view, "decide-policy", G_CALLBACK(on_decide), nullptr);
  g_signal_connect(view, "permission-request", G_CALLBACK(on_permission), nullptr);
  g_hash_table_replace(views, GINT_TO_POINTER(id), view);
  webkit_web_view_load_html(WEBKIT_WEB_VIEW(view), html, nullptr);
}

const char* text_in(FlValue* args, const char* name) {
  FlValue* value = fl_value_lookup_string(args, name);
  return value != nullptr && fl_value_get_type(value) == FL_VALUE_TYPE_STRING ? fl_value_get_string(value) : nullptr;
}

void on_call(FlMethodChannel*, FlMethodCall* call, gpointer) {
  const gchar* name = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  FlValue* number =
      fl_value_get_type(args) == FL_VALUE_TYPE_MAP ? fl_value_lookup_string(args, "id") : nullptr;
  if (number == nullptr || fl_value_get_type(number) != FL_VALUE_TYPE_INT) {
    fl_method_call_respond_error(call, "bad_call", nullptr, nullptr, nullptr);
    return;
  }
  const int id = static_cast<int>(fl_value_get_int(number));
  gpointer view = g_hash_table_lookup(views, GINT_TO_POINTER(id));
  const char* html = text_in(args, "html");
  const char* script = text_in(args, "script");
  if (g_strcmp0(name, "open") == 0 && html != nullptr) {
    open_view(id, html);
  } else if (g_strcmp0(name, "run") == 0 && script != nullptr && view != nullptr) {
    webkit_web_view_evaluate_javascript(WEBKIT_WEB_VIEW(view), script, -1, nullptr, nullptr, nullptr, nullptr, nullptr);
  } else if (g_strcmp0(name, "close") == 0) {
    g_hash_table_remove(views, GINT_TO_POINTER(id));
  } else {
    fl_method_call_respond_error(call, "bad_call", nullptr, nullptr, nullptr);
    return;
  }
  fl_method_call_respond_success(call, nullptr, nullptr);
}

}  // namespace

void offline_engine_view_register(FlBinaryMessenger* messenger) {
  if (channel != nullptr) return;
  views = g_hash_table_new_full(g_direct_hash, g_direct_equal, nullptr, let_go);
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  channel = fl_method_channel_new(messenger, "didsa/offline_engine", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel, on_call, nullptr, nullptr);
}
