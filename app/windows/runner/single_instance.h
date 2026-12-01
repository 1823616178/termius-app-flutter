#ifndef RUNNER_SINGLE_INSTANCE_H_
#define RUNNER_SINGLE_INSTANCE_H_

#include <windows.h>

namespace orbit {

// Shared across Debug and Release builds so only one Graphite Orbit client
// instance can run in the current Windows user session at any time.
inline constexpr wchar_t kSingleInstanceMutexName[] =
    L"Local\\com.graphite.orbit.GraphiteOrbit.SingleInstance";
inline constexpr wchar_t kMainWindowClassName[] =
    L"GRAPHITE_ORBIT_MAIN_WINDOW";
inline constexpr wchar_t kActivateWindowMessageName[] =
    L"com.graphite.orbit.GraphiteOrbit.Activate";
inline constexpr char kSingleInstanceChannelName[] =
    "com.graphite.orbit/single_instance";

inline UINT GetActivateWindowMessage() noexcept {
  static const UINT message =
      ::RegisterWindowMessageW(kActivateWindowMessageName);
  return message;
}

}  // namespace orbit

#endif  // RUNNER_SINGLE_INSTANCE_H_
