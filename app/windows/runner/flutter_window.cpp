#include "flutter_window.h"

#include <commctrl.h>

#include <optional>

#include "flutter/generated_plugin_registrant.h"

#pragma comment(lib, "Comctl32.lib")
#pragma comment(lib, "Wtsapi32.lib")

namespace {

constexpr UINT_PTR kFlutterViewKeyGuardSubclassId = 0x4F524249;  // 'ORBI'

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
  if (wts_registered_ && hwnd) {
    ::WTSUnRegisterSessionNotification(hwnd);
    wts_registered_ = false;
  }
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

  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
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
