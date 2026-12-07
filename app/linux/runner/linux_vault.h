#ifndef RUNNER_LINUX_VAULT_H_
#define RUNNER_LINUX_VAULT_H_

#include <flutter_linux/flutter_linux.h>

// Handles method calls on the "com.graphite.orbit/linux_vault" channel using
// the FreeDesktop Secret Service D-Bus API (org.freedesktop.secrets) without
// blocking the GTK main thread.
void orbit_linux_vault_handle_method_call(FlMethodChannel* channel,
                                          FlMethodCall* method_call,
                                          gpointer user_data);

#endif  // RUNNER_LINUX_VAULT_H_
