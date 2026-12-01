#include "flutter_window.h"

#include <commctrl.h>
#include <flutter/standard_method_codec.h>
#include <propkey.h>
#include <propvarutil.h>
#include <shobjidl.h>

#include <optional>
#include <string>

#include "flutter/generated_plugin_registrant.h"
#include "single_instance.h"

#pragma comment(lib, "Comctl32.lib")
#pragma comment(lib, "Propsys.lib")
#pragma comment(lib, "Shell32.lib")
#pragma comment(lib, "Wtsapi32.lib")

namespace {

constexpr UINT_PTR kFlutterViewKeyGuardSubclassId = 0x4F524249;  // 'ORBI'
constexpr wchar_t kAppUserModelId[] = L"com.graphite.orbit.GraphiteOrbit";
constexpr wchar_t kAppDisplayName[] = L"Graphite Orbit";

std::wstring GetCurrentExecutablePath() noexcept {
  std::wstring buffer(MAX_PATH, L'\0');
  while (true) {
    DWORD copied = ::GetModuleFileNameW(
        nullptr, buffer.data(), static_cast<DWORD>(buffer.size()));
    if (copied == 0) {
      return L"";
    }
    if (copied < buffer.size()) {
      buffer.resize(copied);
      return buffer;
    }
    if (buffer.size() >= 32768) {
      return L"";
    }
    buffer.resize(buffer.size() * 2);
  }
}

void SetStoreString(IPropertyStore* store, const PROPERTYKEY& key,
                    const wchar_t* value) noexcept {
  PROPVARIANT pv;
  if (SUCCEEDED(::InitPropVariantFromString(value, &pv))) {
    store->SetValue(key, pv);
    ::PropVariantClear(&pv);
  }
}

void ConfigureTaskbarWindowIdentity(HWND hwnd) noexcept {
  if (!hwnd) return;
  IPropertyStore* store = nullptr;
  if (FAILED(::SHGetPropertyStoreForWindow(hwnd, IID_PPV_ARGS(&store))) ||
      !store) {
    return;
  }
  SetStoreString(store, PKEY_AppUserModel_ID, kAppUserModelId);
  const std::wstring exe_path = GetCurrentExecutablePath();
  if (!exe_path.empty()) {
    const std::wstring relaunch_cmd = L"\"" + exe_path + L"\"";
    const std::wstring icon_resource = exe_path + L",0";
    SetStoreString(store, PKEY_AppUserModel_RelaunchCommand,
                   relaunch_cmd.c_str());
    SetStoreString(store, PKEY_AppUserModel_RelaunchDisplayNameResource,
                   kAppDisplayName);
    SetStoreString(store, PKEY_AppUserModel_RelaunchIconResource,
                   icon_resource.c_str());
  }
  store->Commit();
  store->Release();
}

void ClearTaskbarWindowIdentity(HWND hwnd) noexcept {
  if (!hwnd) return;
  IPropertyStore* store = nullptr;
  if (FAILED(::SHGetPropertyStoreForWindow(hwnd, IID_PPV_ARGS(&store))) ||
      !store) {
    return;
  }
  PROPVARIANT empty;
  PropVariantInit(&empty);
  store->SetValue(PKEY_AppUserModel_ID, empty);
  store->SetValue(PKEY_AppUserModel_RelaunchCommand, empty);
  store->SetValue(PKEY_AppUserModel_RelaunchDisplayNameResource, empty);
  store->SetValue(PKEY_AppUserModel_RelaunchIconResource, empty);
  store->Commit();
  store->Release();
}

constexpr bool IsBogusSentinelVirtualKey(WPARAM wparam) noexcept {
  // Windows Chinese IMEs (Microsoft Pinyin / Sogou / WeType) and some OEM
  // keyboard drivers emit synthetic WM_KEYDOWN/WM_KEYUP messages with VK 0xFF
  // (unassigned) or 0x00 carrying a modifier scan code (e.g. Left Shift 0x2A).
  // Flutter's Windows embedder maps 0xFF to Unicode 0x00FF ("Key Ÿ") paired
  // with PhysicalKeyboardKey.shiftLeft, tripping HardwareKeyboard assertions
  // (`!_pressedKeys.containsKey(event.physicalKey)`) and leaving the key event
  // queue poisoned in debug builds.
  return wparam == 0xFF || wparam == 0x00;
}

constexpr bool IsKeyTransitionMessage(UINT message) noexcept {
  return message == WM_KEYDOWN || message == WM_KEYUP ||
         message == WM_SYSKEYDOWN || message == WM_SYSKEYUP;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

void FlutterWindow::NudgeSurfaceRedraw(HWND hwnd) noexcept {
  if (!flutter_controller_) return;
  if (::IsWindowVisible(hwnd) && !::IsIconic(hwnd)) {
    flutter_controller_->ForceRedraw();
    ::InvalidateRect(hwnd, nullptr, FALSE);
  }
}

// static
LRESULT CALLBACK FlutterWindow::FlutterViewSubclassProc(
    HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam, UINT_PTR subclass_id,
    DWORD_PTR ref_data) noexcept {
  auto* self = reinterpret_cast<FlutterWindow*>(ref_data);

  if (message == WM_NCDESTROY) {
    if (self) {
      self->key_subclass_installed_ = false;
      self->flutter_view_hwnd_ = nullptr;
    }
    ::RemoveWindowSubclass(hwnd, FlutterViewSubclassProc, subclass_id);
    return ::DefSubclassProc(hwnd, message, wparam, lparam);
  }

  if (IsKeyTransitionMessage(message) && IsBogusSentinelVirtualKey(wparam)) {
    return 0;
  }

  return ::DefSubclassProc(hwnd, message, wparam, lparam);
}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());

  single_instance_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          orbit::kSingleInstanceChannelName,
          &flutter::StandardMethodCodec::GetInstance());

  flutter_view_hwnd_ = flutter_controller_->view()->GetNativeWindow();
  SetChildContent(flutter_view_hwnd_);
  if (flutter_view_hwnd_) {
    key_subclass_installed_ =
        ::SetWindowSubclass(flutter_view_hwnd_, FlutterViewSubclassProc,
                            kFlutterViewKeyGuardSubclassId,
                            reinterpret_cast<DWORD_PTR>(this)) != FALSE;
  }

  HWND hwnd = GetHandle();
  if (hwnd) {
    ConfigureTaskbarWindowIdentity(hwnd);
    activate_window_message_ = orbit::GetActivateWindowMessage();
    if (activate_window_message_ != 0) {
      // Allow lower-privilege launches to wake an elevated primary instance.
      ::ChangeWindowMessageFilterEx(hwnd, activate_window_message_,
                                    MSGFLT_ALLOW, nullptr);
    }
    wts_registered_ =
        ::WTSRegisterSessionNotification(hwnd, NOTIFY_FOR_THIS_SESSION) != 0;
  }

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (key_subclass_installed_ && flutter_view_hwnd_) {
    ::RemoveWindowSubclass(flutter_view_hwnd_, FlutterViewSubclassProc,
                           kFlutterViewKeyGuardSubclassId);
    key_subclass_installed_ = false;
  }
  flutter_view_hwnd_ = nullptr;

  HWND hwnd = GetHandle();
  if (hwnd) {
    ClearTaskbarWindowIdentity(hwnd);
  }
  if (wts_registered_ && hwnd) {
    ::WTSUnRegisterSessionNotification(hwnd);
    wts_registered_ = false;
  }
  single_instance_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (IsKeyTransitionMessage(message) && IsBogusSentinelVirtualKey(wparam)) {
    return 0;
  }

  if (activate_window_message_ != 0 && message == activate_window_message_) {
    if (::IsIconic(hwnd)) {
      ::ShowWindow(hwnd, SW_RESTORE);
    } else if (!::IsWindowVisible(hwnd)) {
      ::ShowWindow(hwnd, SW_SHOW);
    }
    ::SetForegroundWindow(hwnd);
    NudgeSurfaceRedraw(hwnd);
    if (single_instance_channel_) {
      single_instance_channel_->InvokeMethod("activate", nullptr);
    }
    return 0;
  }

  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_DESTROY:
      ClearTaskbarWindowIdentity(hwnd);
      break;
    case WM_FONTCHANGE:
      if (flutter_controller_) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
    case WM_POWERBROADCAST:
      if (wparam == PBT_APMRESUMEAUTOMATIC || wparam == PBT_APMRESUMESUSPEND) {
        NudgeSurfaceRedraw(hwnd);
      }
      break;
    case WM_WTSSESSION_CHANGE:
      if (wparam == WTS_SESSION_UNLOCK || wparam == WTS_CONSOLE_CONNECT) {
        NudgeSurfaceRedraw(hwnd);
      }
      break;
    case WM_SHOWWINDOW:
      if (wparam == TRUE) {
        NudgeSurfaceRedraw(hwnd);
      }
      break;
    case WM_ACTIVATE:
      if (LOWORD(wparam) != WA_INACTIVE) {
        NudgeSurfaceRedraw(hwnd);
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
