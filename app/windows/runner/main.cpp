#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <shobjidl.h>
#include <windows.h>

#include "flutter_window.h"
#include "single_instance.h"
#include "utils.h"

namespace {

// Must match System.AppUserModel.ID on the MSI Start Menu & Desktop shortcuts
// so Windows groups and pins the taskbar icon consistently without duplicates.
constexpr wchar_t kAppUserModelId[] = L"com.graphite.orbit.GraphiteOrbit";

bool TryActivateExistingWindow() noexcept {
  HWND existing = ::FindWindowW(orbit::kMainWindowClassName, nullptr);
  if (existing == nullptr) {
    return false;
  }
  DWORD target_pid = 0;
  ::GetWindowThreadProcessId(existing, &target_pid);
  if (target_pid != 0) {
    // Hand off foreground activation privilege from this launching process so
    // the primary window comes to the front instead of only flashing.
    ::AllowSetForegroundWindow(target_pid);
  }
  const UINT activate_msg = orbit::GetActivateWindowMessage();
  if (activate_msg != 0) {
    ::PostMessageW(existing, activate_msg, 0, 0);
  }
  return true;
}

// Acquires a per-session kernel mutex before the Flutter engine or Rust core
// starts. If another instance already holds it, waits briefly for either its
// window to appear (rapid double-launch) or the mutex to be released (relaunch
// right as the old instance is closing).
class SingleInstanceGuard {
 public:
  SingleInstanceGuard() noexcept
      : handle_(::CreateMutexW(nullptr, TRUE,
                               orbit::kSingleInstanceMutexName)),
        last_error_(::GetLastError()),
        owns_mutex_(handle_ != nullptr && last_error_ != ERROR_ALREADY_EXISTS) {}

  ~SingleInstanceGuard() {
    if (handle_ != nullptr) {
      if (owns_mutex_) {
        ::ReleaseMutex(handle_);
      }
      ::CloseHandle(handle_);
    }
  }

  SingleInstanceGuard(const SingleInstanceGuard&) = delete;
  SingleInstanceGuard& operator=(const SingleInstanceGuard&) = delete;

  bool AcquireOrActivateExisting() noexcept {
    if (owns_mutex_) {
      return true;
    }
    // ERROR_ALREADY_EXISTS: another instance owns the mutex.
    // ERROR_ACCESS_DENIED: an elevated primary instance owns the mutex.
    if (last_error_ != ERROR_ALREADY_EXISTS &&
        last_error_ != ERROR_ACCESS_DENIED) {
      // Unexpected kernel failure: fail open so the user isn't locked out.
      return true;
    }

    constexpr int kMaxAttempts = 38;  // ~1.5s total
    constexpr DWORD kRetryDelayMs = 40;
    for (int attempt = 0; attempt < kMaxAttempts; ++attempt) {
      if (TryActivateExistingWindow()) {
        return false;
      }
      if (handle_ != nullptr) {
        const DWORD wait_result = ::WaitForSingleObject(handle_, kRetryDelayMs);
        if (wait_result == WAIT_OBJECT_0 || wait_result == WAIT_ABANDONED) {
          // The previous instance finished exiting or crashed; take ownership.
          owns_mutex_ = true;
          return true;
        }
      } else {
        ::Sleep(kRetryDelayMs);
      }
    }
    // Final attempt after waiting.
    TryActivateExistingWindow();
    return false;
  }

 private:
  HANDLE handle_ = nullptr;
  DWORD last_error_ = ERROR_SUCCESS;
  bool owns_mutex_ = false;
};

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  SingleInstanceGuard single_instance;
  if (!single_instance.AcquireOrActivateExisting()) {
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  // Set explicit AppUserModelID before creating any window so taskbar pinning
  // and icon grouping align with the installed shortcuts.
  ::SetCurrentProcessExplicitAppUserModelID(kAppUserModelId);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"Graphite Orbit", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
