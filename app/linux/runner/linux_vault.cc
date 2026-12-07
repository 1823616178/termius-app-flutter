#include "linux_vault.h"

#include <errno.h>
#include <fcntl.h>
#include <gio/gio.h>
#include <stdint.h>
#include <string.h>
#include <sys/random.h>
#include <unistd.h>

namespace {

constexpr const char* kSecretServiceBus = "org.freedesktop.secrets";
constexpr const char* kSecretServicePath = "/org/freedesktop/secrets";
constexpr const char* kSecretServiceIface = "org.freedesktop.Secret.Service";
constexpr const char* kSecretCollectionIface =
    "org.freedesktop.Secret.Collection";
constexpr const char* kSecretItemIface = "org.freedesktop.Secret.Item";
constexpr const char* kSecretSessionIface = "org.freedesktop.Secret.Session";
constexpr const char* kSecretPromptIface = "org.freedesktop.Secret.Prompt";
constexpr const char* kDefaultCollectionPath =
    "/org/freedesktop/secrets/aliases/default";
constexpr const char* kVaultSchema = "com.graphite.orbit.vault.v1";
constexpr const char* kVaultLabel = "剑来 (Graphite Orbit) Vault Key";
constexpr const char* kVaultBackend = "secret-service";
constexpr size_t kMasterKeyLen = 32;
constexpr gint kDbusTimeoutMs = 3000;

void SecureZero(void* ptr, size_t len) {
  if (ptr == nullptr || len == 0) {
    return;
  }
  volatile uint8_t* bytes = static_cast<volatile uint8_t*>(ptr);
  for (size_t i = 0; i < len; ++i) {
    bytes[i] = 0;
  }
}

struct VaultKeyResult {
  uint8_t key[kMasterKeyLen];
  bool ok;
  gchar* error_message;
};

void VaultKeyResultFree(gpointer data) {
  auto* result = static_cast<VaultKeyResult*>(data);
  if (result == nullptr) {
    return;
  }
  SecureZero(result->key, sizeof(result->key));
  g_free(result->error_message);
  g_free(result);
}

bool FillRandomBytes(uint8_t* out, size_t len) {
  size_t filled = 0;
  while (filled < len) {
    ssize_t n = getrandom(out + filled, len - filled, 0);
    if (n > 0) {
      filled += static_cast<size_t>(n);
      continue;
    }
    if (n < 0 && errno == EINTR) {
      continue;
    }
    if (n < 0 && errno == ENOSYS) {
      break;
    }
    return false;
  }
  if (filled == len) {
    return true;
  }

  int fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
  if (fd < 0) {
    return false;
  }
  while (filled < len) {
    ssize_t n = read(fd, out + filled, len - filled);
    if (n > 0) {
      filled += static_cast<size_t>(n);
      continue;
    }
    if (n < 0 && errno == EINTR) {
      continue;
    }
    close(fd);
    return false;
  }
  close(fd);
  return true;
}

bool IsRealObjectPath(const char* path) {
  return path != nullptr && path[0] == '/' && strcmp(path, "/") != 0;
}

void DismissPromptBestEffort(GDBusConnection* bus, const char* prompt_path) {
  if (!IsRealObjectPath(prompt_path)) {
    return;
  }
  g_autoptr(GVariant) ignored = g_dbus_connection_call_sync(
      bus, kSecretServiceBus, prompt_path, kSecretPromptIface, "Dismiss",
      nullptr, nullptr, G_DBUS_CALL_FLAGS_NO_AUTO_START, kDbusTimeoutMs,
      nullptr, nullptr);
}

void CloseSessionBestEffort(GDBusConnection* bus, const char* session_path) {
  if (!IsRealObjectPath(session_path)) {
    return;
  }
  g_autoptr(GVariant) ignored = g_dbus_connection_call_sync(
      bus, kSecretServiceBus, session_path, kSecretSessionIface, "Close",
      nullptr, nullptr, G_DBUS_CALL_FLAGS_NO_AUTO_START, kDbusTimeoutMs,
      nullptr, nullptr);
}

GVariant* BuildLookupAttributes() {
  GVariantBuilder builder;
  g_variant_builder_init(&builder, G_VARIANT_TYPE("a{ss}"));
  g_variant_builder_add(&builder, "{ss}", "application", APPLICATION_ID);
  g_variant_builder_add(&builder, "{ss}", "schema", kVaultSchema);
  return g_variant_builder_end(&builder);
}

bool TryReadItemKey(GDBusConnection* bus,
                    const char* session_path,
                    const char* item_path,
                    uint8_t out_key[kMasterKeyLen]) {
  if (!IsRealObjectPath(item_path)) {
    return false;
  }
  g_autoptr(GVariant) reply = g_dbus_connection_call_sync(
      bus, kSecretServiceBus, item_path, kSecretItemIface, "GetSecret",
      g_variant_new("(o)", session_path), G_VARIANT_TYPE("((oayays))"),
      G_DBUS_CALL_FLAGS_NO_AUTO_START, kDbusTimeoutMs, nullptr, nullptr);
  if (reply == nullptr) {
    return false;
  }

  g_autoptr(GVariant) secret_tuple = g_variant_get_child_value(reply, 0);
  g_autoptr(GVariant) value_variant =
      g_variant_get_child_value(secret_tuple, 2);
  gsize raw_len = 0;
  const guchar* raw_bytes = static_cast<const guchar*>(
      g_variant_get_fixed_array(value_variant, &raw_len, sizeof(guchar)));
  if (raw_bytes == nullptr || raw_len == 0) {
    return false;
  }

  if (raw_len == kMasterKeyLen) {
    memcpy(out_key, raw_bytes, kMasterKeyLen);
    return true;
  }

  gchar* text = g_strndup(reinterpret_cast<const gchar*>(raw_bytes), raw_len);
  gsize decoded_len = 0;
  guchar* decoded = g_base64_decode(g_strstrip(text), &decoded_len);
  SecureZero(text, strlen(text));
  g_free(text);
  if (decoded == nullptr) {
    return false;
  }
  bool valid = (decoded_len == kMasterKeyLen);
  if (valid) {
    memcpy(out_key, decoded, kMasterKeyLen);
  }
  SecureZero(decoded, decoded_len);
  g_free(decoded);
  return valid;
}

bool TryUnlockObjectNonInteractive(GDBusConnection* bus,
                                   const char* object_path) {
  if (!IsRealObjectPath(object_path)) {
    return false;
  }
  GVariantBuilder builder;
  g_variant_builder_init(&builder, G_VARIANT_TYPE("ao"));
  g_variant_builder_add(&builder, "o", object_path);
  g_autoptr(GVariant) reply = g_dbus_connection_call_sync(
      bus, kSecretServiceBus, kSecretServicePath, kSecretServiceIface, "Unlock",
      g_variant_new("(@ao)", g_variant_builder_end(&builder)),
      G_VARIANT_TYPE("(aoo)"), G_DBUS_CALL_FLAGS_NO_AUTO_START, kDbusTimeoutMs,
      nullptr, nullptr);
  if (reply == nullptr) {
    return false;
  }

  g_autoptr(GVariant) unlocked_list = g_variant_get_child_value(reply, 0);
  const gchar* prompt_path = nullptr;
  g_variant_get_child(reply, 1, "&o", &prompt_path);
  if (IsRealObjectPath(prompt_path)) {
    DismissPromptBestEffort(bus, prompt_path);
    return false;
  }
  return g_variant_n_children(unlocked_list) > 0;
}

VaultKeyResult* GetOrCreateMasterKeySync() {
  auto* result = g_new0(VaultKeyResult, 1);
  g_autoptr(GError) error = nullptr;

  g_autoptr(GDBusConnection) bus =
      g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, &error);
  if (bus == nullptr) {
    result->error_message =
        g_strdup(error != nullptr ? error->message : "Session D-Bus unavailable");
    return result;
  }

  g_autoptr(GVariant) session_reply = g_dbus_connection_call_sync(
      bus, kSecretServiceBus, kSecretServicePath, kSecretServiceIface,
      "OpenSession", g_variant_new("(sv)", "plain", g_variant_new_string("")),
      G_VARIANT_TYPE("(vo)"), G_DBUS_CALL_FLAGS_NONE, kDbusTimeoutMs, nullptr,
      &error);
  if (session_reply == nullptr) {
    result->error_message = g_strdup(
        error != nullptr ? error->message : "Secret Service unavailable");
    return result;
  }

  g_autoptr(GVariant) ignored_output = nullptr;
  g_autofree gchar* session_path = nullptr;
  g_variant_get(session_reply, "(vo)", &ignored_output, &session_path);
  if (!IsRealObjectPath(session_path)) {
    result->error_message = g_strdup("Secret Service returned invalid session");
    return result;
  }

  g_autoptr(GVariant) search_reply = g_dbus_connection_call_sync(
      bus, kSecretServiceBus, kSecretServicePath, kSecretServiceIface,
      "SearchItems", g_variant_new("(@a{ss})", BuildLookupAttributes()),
      G_VARIANT_TYPE("(aoao)"), G_DBUS_CALL_FLAGS_NO_AUTO_START, kDbusTimeoutMs,
      nullptr, &error);
  if (search_reply == nullptr) {
    CloseSessionBestEffort(bus, session_path);
    result->error_message = g_strdup(
        error != nullptr ? error->message : "Secret Service search failed");
    return result;
  }

  g_autoptr(GVariant) unlocked_items =
      g_variant_get_child_value(search_reply, 0);
  g_autoptr(GVariant) locked_items = g_variant_get_child_value(search_reply, 1);

  const gsize unlocked_count = g_variant_n_children(unlocked_items);
  for (gsize i = 0; i < unlocked_count; ++i) {
    const gchar* item_path = nullptr;
    g_variant_get_child(unlocked_items, i, "&o", &item_path);
    if (TryReadItemKey(bus, session_path, item_path, result->key)) {
      result->ok = true;
      CloseSessionBestEffort(bus, session_path);
      return result;
    }
  }

  const gsize locked_count = g_variant_n_children(locked_items);
  for (gsize i = 0; i < locked_count; ++i) {
    const gchar* item_path = nullptr;
    g_variant_get_child(locked_items, i, "&o", &item_path);
    if (TryUnlockObjectNonInteractive(bus, item_path) &&
        TryReadItemKey(bus, session_path, item_path, result->key)) {
      result->ok = true;
      CloseSessionBestEffort(bus, session_path);
      return result;
    }
  }

  // Never overwrite an existing locked or unreadable master key; otherwise
  // previously encrypted passwords in SQLite would become undecryptable.
  if (unlocked_count > 0 || locked_count > 0) {
    CloseSessionBestEffort(bus, session_path);
    result->error_message =
        g_strdup("Existing Secret Service vault key is locked or unreadable");
    return result;
  }

  // Ensure the default collection is unlocked if possible without blocking on
  // an interactive prompt during startup.
  g_autoptr(GVariant) locked_prop = g_dbus_connection_call_sync(
      bus, kSecretServiceBus, kDefaultCollectionPath,
      "org.freedesktop.DBus.Properties", "Get",
      g_variant_new("(ss)", kSecretCollectionIface, "Locked"),
      G_VARIANT_TYPE("(v)"), G_DBUS_CALL_FLAGS_NO_AUTO_START, kDbusTimeoutMs,
      nullptr, &error);
  if (locked_prop == nullptr) {
    CloseSessionBestEffort(bus, session_path);
    result->error_message = g_strdup(
        error != nullptr ? error->message : "Default keyring unavailable");
    return result;
  }
  g_autoptr(GVariant) locked_val = nullptr;
  g_variant_get(locked_prop, "(v)", &locked_val);
  if (g_variant_is_of_type(locked_val, G_VARIANT_TYPE_BOOLEAN) &&
      g_variant_get_boolean(locked_val)) {
    if (!TryUnlockObjectNonInteractive(bus, kDefaultCollectionPath)) {
      CloseSessionBestEffort(bus, session_path);
      result->error_message = g_strdup("Default keyring is locked");
      return result;
    }
  }

  uint8_t new_key[kMasterKeyLen];
  if (!FillRandomBytes(new_key, sizeof(new_key))) {
    CloseSessionBestEffort(bus, session_path);
    result->error_message = g_strdup("Failed to generate random vault key");
    return result;
  }

  gchar* encoded = g_base64_encode(new_key, sizeof(new_key));
  const size_t encoded_len = strlen(encoded);

  GVariantBuilder props_builder;
  g_variant_builder_init(&props_builder, G_VARIANT_TYPE("a{sv}"));
  g_variant_builder_add(&props_builder, "{sv}",
                        "org.freedesktop.Secret.Item.Label",
                        g_variant_new_string(kVaultLabel));
  g_variant_builder_add(&props_builder, "{sv}",
                        "org.freedesktop.Secret.Item.Attributes",
                        BuildLookupAttributes());

  GVariant* empty_params =
      g_variant_new_fixed_array(G_VARIANT_TYPE_BYTE, nullptr, 0, 1);
  GVariant* secret_value = g_variant_new_fixed_array(
      G_VARIANT_TYPE_BYTE, encoded, encoded_len, 1);
  GVariant* secret_struct =
      g_variant_new("(o@ay@ays)", session_path, empty_params, secret_value,
                    "text/plain");

  g_autoptr(GVariant) create_reply = g_dbus_connection_call_sync(
      bus, kSecretServiceBus, kDefaultCollectionPath, kSecretCollectionIface,
      "CreateItem",
      g_variant_new("(@a{sv}@(oayays)b)", g_variant_builder_end(&props_builder),
                    secret_struct, TRUE),
      G_VARIANT_TYPE("(oo)"), G_DBUS_CALL_FLAGS_NO_AUTO_START, kDbusTimeoutMs,
      nullptr, &error);

  SecureZero(encoded, encoded_len);
  g_free(encoded);
  CloseSessionBestEffort(bus, session_path);

  if (create_reply == nullptr) {
    SecureZero(new_key, sizeof(new_key));
    result->error_message = g_strdup(
        error != nullptr ? error->message : "Failed to store vault key");
    return result;
  }

  const gchar* created_item = nullptr;
  const gchar* prompt_path = nullptr;
  g_variant_get(create_reply, "(&o&o)", &created_item, &prompt_path);
  if (IsRealObjectPath(prompt_path)) {
    DismissPromptBestEffort(bus, prompt_path);
  }
  if (!IsRealObjectPath(created_item)) {
    SecureZero(new_key, sizeof(new_key));
    result->error_message =
        g_strdup("Secret Service declined to store vault key without prompt");
    return result;
  }

  memcpy(result->key, new_key, sizeof(new_key));
  SecureZero(new_key, sizeof(new_key));
  result->ok = true;
  return result;
}

void GetOrCreateMasterKeyWorker(GTask* task,
                                gpointer source_object,
                                gpointer task_data,
                                GCancellable* cancellable) {
  VaultKeyResult* result = GetOrCreateMasterKeySync();
  g_task_return_pointer(task, result, VaultKeyResultFree);
}

void GetOrCreateMasterKeyFinished(GObject* source_object,
                                  GAsyncResult* res,
                                  gpointer user_data) {
  g_autoptr(FlMethodCall) method_call = FL_METHOD_CALL(user_data);
  auto* result = static_cast<VaultKeyResult*>(
      g_task_propagate_pointer(G_TASK(res), nullptr));
  g_autoptr(FlMethodResponse) response = nullptr;

  if (result != nullptr && result->ok) {
    g_autoptr(FlValue) payload = fl_value_new_map();
    fl_value_set_string_take(payload, "backend",
                             fl_value_new_string(kVaultBackend));
    fl_value_set_string_take(payload, "key",
                             fl_value_new_uint8_list(result->key, kMasterKeyLen));
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(payload));
  } else {
    const gchar* msg = (result != nullptr && result->error_message != nullptr)
                           ? result->error_message
                           : "Secret Service unavailable";
    response = FL_METHOD_RESPONSE(
        fl_method_error_response_new("SECRET_SERVICE_UNAVAILABLE", msg, nullptr));
  }

  VaultKeyResultFree(result);
  fl_method_call_respond(method_call, response, nullptr);
}

}  // namespace

void orbit_linux_vault_handle_method_call(FlMethodChannel* channel,
                                          FlMethodCall* method_call,
                                          gpointer user_data) {
  const gchar* method = fl_method_call_get_name(method_call);
  if (g_strcmp0(method, "getOrCreateMasterKey") == 0) {
    g_autoptr(GTask) task = g_task_new(
        nullptr, nullptr, GetOrCreateMasterKeyFinished, g_object_ref(method_call));
    g_task_run_in_thread(task, GetOrCreateMasterKeyWorker);
    return;
  }

  fl_method_call_respond_not_implemented(method_call, nullptr);
}
