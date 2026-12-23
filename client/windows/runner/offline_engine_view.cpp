#include "offline_engine_view.h"

#include <windows.h>

#include <WebView2.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <wrl/client.h>

#include <atomic>
#include <functional>
#include <map>
#include <memory>
#include <string>
#include <utility>

#include "utils.h"

namespace {

using flutter::EncodableMap;
using flutter::EncodableValue;
using Microsoft::WRL::ComPtr;

// The page's own rules do not stop everything: a browser goes to a new page, opens connections ahead of time and asks for names by itself.
// So this one has no way out at all: no names are looked up, all traffic goes to a proxy that is not there, this computer's own addresses
// too, and nothing goes round it. The rule for WebRTC has two names: a whole browser knows only the first, a smaller build of it the second.
constexpr wchar_t kNoNetwork[] =
    L"--host-resolver-rules=\"MAP * ~NOTFOUND\" --proxy-server=http://127.0.0.1:1 --proxy-bypass-list=<-loopback> "
    L"--webrtc-ip-handling-policy=disable_non_proxied_udp --force-webrtc-ip-handling-policy=disable_non_proxied_udp "
    L"--disable-background-networking --disable-component-update";

constexpr wchar_t kBridge[] =
    L"window.DidsaSlicer = {postMessage: (text) => window.chrome.webview.postMessage(text)};";

// What any WebView2 that has all that is used here says it is at least.
constexpr wchar_t kOldestBrowser[] = L"107.0.1418.22";

std::wstring Wide(const std::string& text) {
  if (text.empty()) return std::wstring();
  const int size = ::MultiByteToWideChar(CP_UTF8, 0, text.data(), static_cast<int>(text.size()), nullptr, 0);
  std::wstring out(size, L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, text.data(), static_cast<int>(text.size()), out.data(), size);
  return out;
}

// One of WebView2's many callbacks, as a function.
template <typename Interface, typename... Args>
class Handler final : public Interface {
 public:
  explicit Handler(std::function<void(Args...)> work) : work_(std::move(work)) {}
  Handler(const Handler&) = delete;
  Handler& operator=(const Handler&) = delete;
  virtual ~Handler() = default;

  HRESULT STDMETHODCALLTYPE Invoke(Args... args) override {
    work_(args...);
    return S_OK;
  }
  ULONG STDMETHODCALLTYPE AddRef() override { return ++count_; }
  ULONG STDMETHODCALLTYPE Release() override {
    const ULONG left = --count_;
    if (left == 0) delete this;
    return left;
  }
  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID id, void** out) override {
    if (out == nullptr) return E_POINTER;
    if (id != __uuidof(IUnknown) && id != __uuidof(Interface)) {
      *out = nullptr;
      return E_NOINTERFACE;
    }
    *out = static_cast<Interface*>(this);
    AddRef();
    return S_OK;
  }

 private:
  std::atomic<ULONG> count_{0};
  std::function<void(Args...)> work_;
};

// The arguments of the browser, by the way that is meant for it. The rest is as it would be without.
class Options final : public ICoreWebView2EnvironmentOptions {
 public:
  Options() = default;
  Options(const Options&) = delete;
  Options& operator=(const Options&) = delete;
  virtual ~Options() = default;

  HRESULT STDMETHODCALLTYPE get_AdditionalBrowserArguments(LPWSTR* value) override { return Give(kNoNetwork, value); }
  HRESULT STDMETHODCALLTYPE put_AdditionalBrowserArguments(LPCWSTR) override { return E_NOTIMPL; }
  HRESULT STDMETHODCALLTYPE get_Language(LPWSTR* value) override { return Give(L"", value); }
  HRESULT STDMETHODCALLTYPE put_Language(LPCWSTR) override { return E_NOTIMPL; }
  HRESULT STDMETHODCALLTYPE get_TargetCompatibleBrowserVersion(LPWSTR* value) override { return Give(kOldestBrowser, value); }
  HRESULT STDMETHODCALLTYPE put_TargetCompatibleBrowserVersion(LPCWSTR) override { return E_NOTIMPL; }
  HRESULT STDMETHODCALLTYPE get_AllowSingleSignOnUsingOSPrimaryAccount(BOOL* allow) override {
    if (allow == nullptr) return E_POINTER;
    *allow = FALSE;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE put_AllowSingleSignOnUsingOSPrimaryAccount(BOOL) override { return E_NOTIMPL; }

  ULONG STDMETHODCALLTYPE AddRef() override { return ++count_; }
  ULONG STDMETHODCALLTYPE Release() override {
    const ULONG left = --count_;
    if (left == 0) delete this;
    return left;
  }
  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID id, void** out) override {
    if (out == nullptr) return E_POINTER;
    if (id != __uuidof(IUnknown) && id != __uuidof(ICoreWebView2EnvironmentOptions)) {
      *out = nullptr;
      return E_NOINTERFACE;
    }
    *out = static_cast<ICoreWebView2EnvironmentOptions*>(this);
    AddRef();
    return S_OK;
  }

 private:
  static HRESULT Give(const wchar_t* text, LPWSTR* value) {
    if (value == nullptr) return E_POINTER;
    const size_t size = (::wcslen(text) + 1) * sizeof(wchar_t);
    *value = static_cast<LPWSTR>(::CoTaskMemAlloc(size));
    if (*value == nullptr) return E_OUTOFMEMORY;
    ::memcpy(*value, text, size);
    return S_OK;
  }

  std::atomic<ULONG> count_{0};
};

using Result = std::shared_ptr<flutter::MethodResult<EncodableValue>>;

struct View {
  int id = 0;
  bool closed = false;
  // The one page it may go to is on its way.
  bool loading = false;
  std::wstring html;
  Result opening;
  ComPtr<ICoreWebView2Environment> environment;
  ComPtr<ICoreWebView2Controller> controller;
  ComPtr<ICoreWebView2> web;
};

std::unique_ptr<flutter::MethodChannel<EncodableValue>> channel;
std::map<int, std::shared_ptr<View>> views;

void Tell(const char* what, const View& view, const std::string* text) {
  if (!channel || view.closed) return;
  EncodableMap said{{EncodableValue("id"), EncodableValue(view.id)}};
  if (text != nullptr) said[EncodableValue("text")] = EncodableValue(*text);
  channel->InvokeMethod(what, std::make_unique<EncodableValue>(said));
}

void Answer(View& view, HRESULT result) {
  if (!view.opening) return;
  Result opening = std::move(view.opening);
  view.opening = nullptr;
  if (SUCCEEDED(result)) {
    opening->Success();
  } else {
    opening->Error("no_web_view", std::to_string(result));
  }
}

void Close(const std::shared_ptr<View>& view) {
  if (view->closed) return;
  view->closed = true;
  Answer(*view, E_ABORT);
  // This ends the page and its workers, and the browser with it when no other view is left.
  if (view->controller) view->controller->Close();
  view->web = nullptr;
  view->controller = nullptr;
  view->environment = nullptr;
}

// Whether the browser has to go somewhere for this. The page's own workers are at `blob:` addresses, which are inside it.
bool Outside(const wchar_t* uri) {
  for (const wchar_t* inside : {L"blob:", L"data:", L"about:"}) {
    if (::_wcsnicmp(uri, inside, ::wcslen(inside)) == 0) return false;
  }
  return true;
}

HRESULT Prepare(const std::shared_ptr<View>& view) {
  ICoreWebView2* web = view->web.Get();
  ComPtr<ICoreWebView2Settings> settings;
  HRESULT hr = web->get_Settings(&settings);
  if (FAILED(hr)) return hr;
  settings->put_AreHostObjectsAllowed(FALSE);
  settings->put_AreDefaultScriptDialogsEnabled(FALSE);
  settings->put_AreDefaultContextMenusEnabled(FALSE);
  settings->put_AreDevToolsEnabled(FALSE);
  settings->put_IsStatusBarEnabled(FALSE);
  settings->put_IsBuiltInErrorPageEnabled(FALSE);

  EventRegistrationToken token;
  // The views live in `views`; what is called back later must not keep one alive by itself.
  std::weak_ptr<View> weak = view;

  hr = web->add_NavigationStarting(
      new Handler<ICoreWebView2NavigationStartingEventHandler, ICoreWebView2*, ICoreWebView2NavigationStartingEventArgs*>(
          [weak](ICoreWebView2*, ICoreWebView2NavigationStartingEventArgs* args) {
            auto view = weak.lock();
            if (view && view->loading) {
              view->loading = false;
              return;
            }
            args->put_Cancel(TRUE);
          }),
      &token);
  if (FAILED(hr)) return hr;
  hr = web->add_FrameNavigationStarting(
      new Handler<ICoreWebView2NavigationStartingEventHandler, ICoreWebView2*, ICoreWebView2NavigationStartingEventArgs*>(
          [](ICoreWebView2*, ICoreWebView2NavigationStartingEventArgs* args) { args->put_Cancel(TRUE); }),
      &token);
  if (FAILED(hr)) return hr;
  hr = web->add_NewWindowRequested(
      new Handler<ICoreWebView2NewWindowRequestedEventHandler, ICoreWebView2*, ICoreWebView2NewWindowRequestedEventArgs*>(
          [](ICoreWebView2*, ICoreWebView2NewWindowRequestedEventArgs* args) { args->put_Handled(TRUE); }),
      &token);
  if (FAILED(hr)) return hr;
  hr = web->add_PermissionRequested(
      new Handler<ICoreWebView2PermissionRequestedEventHandler, ICoreWebView2*, ICoreWebView2PermissionRequestedEventArgs*>(
          [](ICoreWebView2*, ICoreWebView2PermissionRequestedEventArgs* args) {
            args->put_State(COREWEBVIEW2_PERMISSION_STATE_DENY);
          }),
      &token);
  if (FAILED(hr)) return hr;

  // Every request is answered here, so none has to go out.
  hr = web->AddWebResourceRequestedFilter(L"*", COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL);
  if (FAILED(hr)) return hr;
  hr = web->add_WebResourceRequested(
      new Handler<ICoreWebView2WebResourceRequestedEventHandler, ICoreWebView2*, ICoreWebView2WebResourceRequestedEventArgs*>(
          [weak](ICoreWebView2*, ICoreWebView2WebResourceRequestedEventArgs* args) {
            auto view = weak.lock();
            if (!view || !view->environment) return;
            ComPtr<ICoreWebView2WebResourceRequest> request;
            LPWSTR uri = nullptr;
            if (SUCCEEDED(args->get_Request(&request)) && SUCCEEDED(request->get_Uri(&uri)) && uri != nullptr) {
              const bool outside = Outside(uri);
              ::CoTaskMemFree(uri);
              if (!outside) return;
            }
            ComPtr<ICoreWebView2WebResourceResponse> no;
            if (SUCCEEDED(view->environment->CreateWebResourceResponse(nullptr, 403, L"No network", L"", &no))) {
              args->put_Response(no.Get());
            }
          }),
      &token);
  if (FAILED(hr)) return hr;

  hr = web->add_WebMessageReceived(
      new Handler<ICoreWebView2WebMessageReceivedEventHandler, ICoreWebView2*, ICoreWebView2WebMessageReceivedEventArgs*>(
          [weak](ICoreWebView2*, ICoreWebView2WebMessageReceivedEventArgs* args) {
            auto view = weak.lock();
            LPWSTR said = nullptr;
            if (!view || FAILED(args->TryGetWebMessageAsString(&said)) || said == nullptr) return;
            const std::string text = Utf8FromUtf16(said);
            ::CoTaskMemFree(said);
            Tell("message", *view, &text);
          }),
      &token);
  if (FAILED(hr)) return hr;
  hr = web->add_ProcessFailed(
      new Handler<ICoreWebView2ProcessFailedEventHandler, ICoreWebView2*, ICoreWebView2ProcessFailedEventArgs*>(
          [weak](ICoreWebView2*, ICoreWebView2ProcessFailedEventArgs* args) {
            auto view = weak.lock();
            COREWEBVIEW2_PROCESS_FAILED_KIND kind = COREWEBVIEW2_PROCESS_FAILED_KIND_UNKNOWN_PROCESS_EXITED;
            args->get_ProcessFailedKind(&kind);
            // The drawing process and such start again by themselves. A page that only takes long is the engine at work.
            if (view && (kind == COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED ||
                         kind == COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_EXITED)) {
              Tell("gone", *view, nullptr);
            }
          }),
      &token);
  if (FAILED(hr)) return hr;

  return web->AddScriptToExecuteOnDocumentCreated(
      kBridge, new Handler<ICoreWebView2AddScriptToExecuteOnDocumentCreatedCompletedHandler, HRESULT, LPCWSTR>(
                   [weak](HRESULT added, LPCWSTR) {
                     auto view = weak.lock();
                     if (!view || view->closed) return;
                     if (SUCCEEDED(added)) {
                       view->loading = true;
                       added = view->web->NavigateToString(view->html.c_str());
                       view->html.clear();
                     }
                     Answer(*view, added);
                   }));
}

HRESULT WithEnvironment(const std::shared_ptr<View>& view) {
  // Nothing is kept: no history, no stored data.
  ComPtr<ICoreWebView2Environment10> environment;
  HRESULT hr = view->environment.As(&environment);
  if (FAILED(hr)) return hr;
  ComPtr<ICoreWebView2ControllerOptions> options;
  hr = environment->CreateCoreWebView2ControllerOptions(&options);
  if (FAILED(hr)) return hr;
  hr = options->put_IsInPrivateModeEnabled(TRUE);
  if (FAILED(hr)) return hr;
  // In no window: it is never seen.
  return environment->CreateCoreWebView2ControllerWithOptions(
      HWND_MESSAGE, options.Get(),
      new Handler<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler, HRESULT, ICoreWebView2Controller*>(
          [view](HRESULT made, ICoreWebView2Controller* controller) {
            if (view->closed) {
              if (controller != nullptr) controller->Close();
              return;
            }
            if (SUCCEEDED(made)) {
              view->controller = controller;
              made = controller->get_CoreWebView2(&view->web);
            }
            if (SUCCEEDED(made)) made = Prepare(view);
            if (FAILED(made)) Answer(*view, made);
          }));
}

void Open(const std::shared_ptr<View>& view, const std::wstring& folder) {
  ComPtr<ICoreWebView2EnvironmentOptions> options(new Options());
  const HRESULT hr = CreateCoreWebView2EnvironmentWithOptions(
      nullptr, folder.c_str(), options.Get(),
      new Handler<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler, HRESULT, ICoreWebView2Environment*>(
          [view](HRESULT made, ICoreWebView2Environment* environment) {
            if (view->closed) return;
            if (SUCCEEDED(made)) {
              view->environment = environment;
              made = WithEnvironment(view);
            }
            if (FAILED(made)) Answer(*view, made);
          }));
  if (FAILED(hr)) Answer(*view, hr);
}

const std::string* TextIn(const EncodableMap& args, const char* name) {
  const auto found = args.find(EncodableValue(name));
  return found == args.end() ? nullptr : std::get_if<std::string>(&found->second);
}

void OnCall(const flutter::MethodCall<EncodableValue>& call, std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
  const auto* args = std::get_if<EncodableMap>(call.arguments());
  const auto number = args == nullptr ? EncodableMap::const_iterator() : args->find(EncodableValue("id"));
  const int* id = args == nullptr || number == args->end() ? nullptr : std::get_if<int>(&number->second);
  if (id == nullptr) return result->Error("bad_call");
  const auto found = views.find(*id);
  const std::shared_ptr<View> view = found == views.end() ? nullptr : found->second;
  const std::string* html = TextIn(*args, "html");
  const std::string* folder = TextIn(*args, "folder");
  const std::string* script = TextIn(*args, "script");
  if (call.method_name() == "open" && html != nullptr && folder != nullptr && view == nullptr) {
    auto made = std::make_shared<View>();
    made->id = *id;
    made->html = Wide(*html);
    made->opening = std::move(result);
    views[*id] = made;
    return Open(made, Wide(*folder));
  }
  if (call.method_name() == "run" && script != nullptr && view != nullptr && view->web != nullptr) {
    view->web->ExecuteScript(Wide(*script).c_str(), nullptr);
    return result->Success();
  }
  if (call.method_name() == "close") {
    if (view != nullptr) {
      Close(view);
      views.erase(*id);
    }
    return result->Success();
  }
  result->Error("bad_call");
}

}  // namespace

void RegisterOfflineEngineView(flutter::BinaryMessenger* messenger) {
  channel = std::make_unique<flutter::MethodChannel<EncodableValue>>(messenger, "didsa/offline_engine",
                                                                      &flutter::StandardMethodCodec::GetInstance());
  channel->SetMethodCallHandler(OnCall);
}

void CloseOfflineEngineViews() {
  for (const auto& [id, view] : views) Close(view);
  views.clear();
  channel = nullptr;
}
