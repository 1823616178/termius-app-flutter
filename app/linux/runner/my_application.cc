#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"
#include "linux_vault.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  GtkWindow* main_window;
  FlView* main_view;
  FlMethodChannel* single_instance_channel;
  FlMethodChannel* linux_vault_channel;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Applies the bundled PNG icon next to the executable, falling back to the
// themed hicolor icon installed by the DEB package.
static void apply_window_icon(GtkWindow* window) {
  g_autofree gchar* exe_path = g_file_read_link("/proc/self/exe", nullptr);
  if (exe_path != nullptr) {
    g_autofree gchar* exe_dir = g_path_get_dirname(exe_path);
    g_autofree gchar* icon_path =
        g_build_filename(exe_dir, "app_icon.png", nullptr);
    if (g_file_test(icon_path, G_FILE_TEST_IS_REGULAR) &&
        gtk_window_set_icon_from_file(window, icon_path, nullptr)) {
      return;
    }
  }
  gtk_window_set_icon_name(window, APPLICATION_ID);
}

static gboolean window_state_event_cb(GtkWidget* widget,
                                      GdkEventWindowState* event,
                                      gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (self->main_view != nullptr &&
      (event->changed_mask & GDK_WINDOW_STATE_ICONIFIED) != 0 &&
      (event->new_window_state & GDK_WINDOW_STATE_ICONIFIED) == 0) {
    gtk_widget_queue_draw(GTK_WIDGET(self->main_view));
  }
  return FALSE;
}

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  if (self->main_window != nullptr) {
    gtk_widget_show(GTK_WIDGET(self->main_window));
    gtk_window_deiconify(self->main_window);
    gtk_window_present(self->main_window);
    if (self->main_view != nullptr) {
      gtk_widget_queue_draw(GTK_WIDGET(self->main_view));
    }
    if (self->single_instance_channel != nullptr) {
      fl_method_channel_invoke_method(self->single_instance_channel,
                                      "activate", nullptr, nullptr, nullptr,
                                      nullptr);
    }
    return;
  }

  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  self->main_window = window;
  g_object_add_weak_pointer(G_OBJECT(window),
                            reinterpret_cast<gpointer*>(&self->main_window));

  // Keep the window title and icon set in all environments so taskbars, docks,
  // and Alt-Tab switchers show 剑来 even when custom title bar mode hides the
  // native GTK header bar or X11 frame.
  gtk_window_set_title(window, "剑来");
  apply_window_icon(window);

  // Use a hidden GtkHeaderBar under GNOME Shell / Wayland so window_manager can
  // toggle client-side decorations cleanly without flashing a native bar on
  // startup. On other X11 window managers, start undecorated to match Dart's
  // TitleBarStyle.hidden + OrbitTitleBar chrome.
  gboolean use_header_bar = TRUE;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  if (use_header_bar) {
    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_header_bar_set_title(header_bar, "剑来");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
    gtk_widget_set_visible(GTK_WIDGET(header_bar), FALSE);
  } else {
    gtk_window_set_decorated(window, FALSE);
  }

  // Match WindowOptions in main.dart from frame 0 to avoid an early resize stall.
  gtk_window_set_default_size(window, 1340, 860);
  GdkGeometry geometry = {};
  geometry.min_width = 960;
  geometry.min_height = 620;
  gtk_window_set_geometry_hints(window, nullptr, &geometry, GDK_HINT_MIN_SIZE);
  g_signal_connect(window, "window-state-event",
                   G_CALLBACK(window_state_event_cb), self);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  self->main_view = view;
  g_object_add_weak_pointer(G_OBJECT(view),
                            reinterpret_cast<gpointer*>(&self->main_view));
  GdkRGBA background_color;
  gdk_rgba_parse(&background_color, "#080B0A");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  FlBinaryMessenger* messenger =
      fl_engine_get_binary_messenger(fl_view_get_engine(view));
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->single_instance_channel = fl_method_channel_new(
      messenger, "com.graphite.orbit/single_instance", FL_METHOD_CODEC(codec));
  self->linux_vault_channel = fl_method_channel_new(
      messenger, "com.graphite.orbit/linux_vault", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      self->linux_vault_channel, orbit_linux_vault_handle_method_call, nullptr,
      nullptr);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  if (self->main_window != nullptr) {
    g_object_remove_weak_pointer(
        G_OBJECT(self->main_window),
        reinterpret_cast<gpointer*>(&self->main_window));
    self->main_window = nullptr;
  }
  if (self->main_view != nullptr) {
    g_object_remove_weak_pointer(
        G_OBJECT(self->main_view),
        reinterpret_cast<gpointer*>(&self->main_view));
    self->main_view = nullptr;
  }
  if (self->linux_vault_channel != nullptr) {
    fl_method_channel_set_method_call_handler(self->linux_vault_channel,
                                              nullptr, nullptr, nullptr);
  }
  g_clear_object(&self->linux_vault_channel);
  g_clear_object(&self->single_instance_channel);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  // Enforce a single instance per user D-Bus session (shared across Debug and
  // Release builds). Secondary launches forward activate to the primary window.
#if GLIB_CHECK_VERSION(2, 74, 0)
  const GApplicationFlags flags = G_APPLICATION_DEFAULT_FLAGS;
#else
  const GApplicationFlags flags = G_APPLICATION_FLAGS_NONE;
#endif
  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     flags, nullptr));
}
