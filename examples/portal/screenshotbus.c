#define _GNU_SOURCE
#include "screenshotbus.h"

#include <glib/gstdio.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define FRONTEND "org.freedesktop.portal.Desktop"
#define SERVICE "org.freedesktop.impl.portal.desktop.lame"
#define DESKTOP "/org/freedesktop/portal/desktop"
#define SCREENSHOT "org.freedesktop.impl.portal.Screenshot"
#define REQUEST "org.freedesktop.impl.portal.Request"
#define DBUS "org.freedesktop.DBus"
#define DBUS_PATH "/org/freedesktop/DBus"

static const char protocol_xml[] =
    "<node><interface name='" SCREENSHOT "'>"
    "<method name='Screenshot'><arg type='o' direction='in'/>"
    "<arg type='s' direction='in'/><arg type='s' direction='in'/>"
    "<arg type='a{sv}' direction='in'/><arg type='u' direction='out'/>"
    "<arg type='a{sv}' direction='out'/></method>"
    "<method name='PickColor'><arg type='o' direction='in'/>"
    "<arg type='s' direction='in'/><arg type='s' direction='in'/>"
    "<arg type='a{sv}' direction='in'/><arg type='u' direction='out'/>"
    "<arg type='a{sv}' direction='out'/></method>"
    "<property name='version' type='u' access='read'/>"
    "<property name='AvailableTargets' type='u' access='read'/>"
    "</interface><interface name='" REQUEST "'><method name='Close'/>"
    "<property name='version' type='u' access='read'/>"
    "<signal name='Created'/></interface></node>";

struct LameScreenshotBus {
  GMainContext *context;
  GDBusConnection *connection;
  GDBusNodeInfo *protocol;
  GDBusMethodInvocation *pending;
  guint backend_id, request_id, watch_id;
  gboolean taken, cancelled, interactive, checked;
  guint32 target, targets;
  char *image_dir;
};

static GVariant *call_bus(const LameScreenshotBus *bus, const char *method,
                          GVariant *parameters, const GVariantType *reply_type,
                          GError **error) {
  return g_dbus_connection_call_sync(bus->connection, DBUS, DBUS_PATH, DBUS,
      method, parameters, reply_type, G_DBUS_CALL_FLAGS_NO_AUTO_START,
      1000, NULL, error);
}

static gboolean is_frontend(const LameScreenshotBus *bus, const char *sender) {
  g_autoptr(GVariant) result = call_bus(bus, "GetNameOwner",
      g_variant_new("(s)", FRONTEND), G_VARIANT_TYPE("(s)"), NULL);
  const char *owner;
  if (!result)
    return FALSE;
  g_variant_get(result, "(&s)", &owner);
  return g_strcmp0(owner, sender) == 0;
}

static void deny(GDBusMethodInvocation *invocation) {
  g_dbus_method_invocation_return_error_literal(invocation, G_DBUS_ERROR,
      G_DBUS_ERROR_ACCESS_DENIED, "Only the portal frontend may use this backend");
}

static void respond(GDBusMethodInvocation *invocation, guint32 response,
                    const char *uri) {
  GVariantBuilder results;
  g_variant_builder_init(&results, G_VARIANT_TYPE_VARDICT);
  if (uri)
    g_variant_builder_add(&results, "{sv}", "uri", g_variant_new_string(uri));
  g_dbus_method_invocation_return_value(invocation,
      g_variant_new("(u@a{sv})", response, g_variant_builder_end(&results)));
}

static GVariant *property(GDBusConnection *connection, const char *sender,
    const char *object_path, const char *interface, const char *name,
    GError **error, void *data) {
  (void)connection; (void)sender; (void)object_path; (void)error;
  LameScreenshotBus *bus = data;
  if (g_str_equal(interface, REQUEST))
    return g_variant_new_uint32(2);
  return g_variant_new_uint32(g_str_equal(name, "version") ? 3 : bus->targets);
}

static void close_request(GDBusConnection *connection, const char *sender,
    const char *object_path, const char *interface, const char *method,
    GVariant *parameters, GDBusMethodInvocation *invocation, void *data) {
  (void)connection; (void)object_path; (void)interface; (void)method; (void)parameters;
  LameScreenshotBus *bus = data;
  if (!bus->pending ||
      g_strcmp0(sender, g_dbus_method_invocation_get_sender(bus->pending)) != 0) {
    deny(invocation);
    return;
  }
  bus->cancelled = TRUE;
  g_dbus_method_invocation_return_value(invocation, NULL);
}

static const GDBusInterfaceVTable request_vtable = {
    .method_call = close_request, .get_property = property,
};

static void screenshot(GDBusConnection *connection, const char *sender,
    const char *object_path, const char *interface, const char *method,
    GVariant *parameters, GDBusMethodInvocation *invocation, void *data) {
  (void)object_path; (void)interface;
  LameScreenshotBus *bus = data;
  if (!is_frontend(bus, sender)) {
    deny(invocation);
    return;
  }
  if (bus->pending || !g_str_equal(method, "Screenshot")) {
    respond(invocation, 2, NULL);
    return;
  }

  const char *handle;
  g_autoptr(GVariant) options = NULL;
  g_variant_get_child(parameters, 0, "&o", &handle);
  options = g_variant_get_child_value(parameters, 3);
  if (!g_str_has_prefix(handle, DESKTOP "/request/")) {
    respond(invocation, 2, NULL);
    return;
  }
  bus->target = 0;
  if (g_variant_lookup(options, "target", "u", &bus->target) &&
      (bus->target == 0 || (bus->target & (bus->target - 1)) != 0 ||
       (bus->targets & bus->target) == 0)) {
    respond(invocation, 2, NULL);
    return;
  }
  g_main_context_push_thread_default(bus->context);
  bus->request_id = g_dbus_connection_register_object(connection, handle,
      g_dbus_node_info_lookup_interface(bus->protocol, REQUEST),
      &request_vtable, bus, NULL, NULL);
  g_main_context_pop_thread_default(bus->context);
  if (!bus->request_id) {
    respond(invocation, 2, NULL);
    return;
  }
  bus->interactive = FALSE;
  bus->checked = FALSE;
  g_variant_lookup(options, "interactive", "b", &bus->interactive);
  g_variant_lookup(options, "permission_store_checked", "b", &bus->checked);
  bus->taken = FALSE;
  bus->cancelled = FALSE;
  bus->pending = invocation;
  g_dbus_connection_emit_signal(connection, sender, handle, REQUEST, "Created",
                                NULL, NULL);
}

static const GDBusInterfaceVTable screenshot_vtable = {
    .method_call = screenshot, .get_property = property,
};

static void frontend_changed(GDBusConnection *connection, const char *sender,
    const char *object_path, const char *interface, const char *signal,
    GVariant *parameters, void *data) {
  (void)connection; (void)sender; (void)object_path; (void)interface; (void)signal;
  LameScreenshotBus *bus = data;
  const char *previous;
  g_variant_get_child(parameters, 1, "&s", &previous);
  if (bus->pending &&
      g_strcmp0(previous, g_dbus_method_invocation_get_sender(bus->pending)) == 0)
    bus->cancelled = TRUE;
}

LameScreenshotBus *lame_screenshot_open(const char *address, const char *runtime,
                                       unsigned int targets) {
  struct stat info;
  if (!address[0] || runtime[0] != '/' || g_stat(runtime, &info) < 0 ||
      !S_ISDIR(info.st_mode) || info.st_uid != geteuid() || (info.st_mode & 0777) != 0700) {
    g_printerr("The screenshot portal requires a session bus and a private XDG_RUNTIME_DIR\n");
    return NULL;
  }

  LameScreenshotBus *bus = g_new0(LameScreenshotBus, 1);
  bus->targets = targets;
  g_autoptr(GError) error = NULL;
  g_autoptr(GVariant) name = NULL;
  g_autofree char *image_dir = g_build_filename(runtime, "lame-screenshots-XXXXXX", NULL);
  bus->context = g_main_context_new();
  g_main_context_push_thread_default(bus->context);
  bus->protocol = g_dbus_node_info_new_for_xml(protocol_xml, &error);
  if (!bus->protocol)
    goto fail;
  bus->connection = g_dbus_connection_new_for_address_sync(address,
      G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
          G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION, NULL, NULL, &error);
  if (!bus->connection)
    goto fail;
  bus->backend_id = g_dbus_connection_register_object(bus->connection, DESKTOP,
      g_dbus_node_info_lookup_interface(bus->protocol, SCREENSHOT),
      &screenshot_vtable, bus, NULL, &error);
  if (!bus->backend_id)
    goto fail;
  bus->watch_id = g_dbus_connection_signal_subscribe(bus->connection, DBUS, DBUS,
      "NameOwnerChanged", DBUS_PATH, FRONTEND, G_DBUS_SIGNAL_FLAGS_NONE,
      frontend_changed, bus, NULL);
  /* DBUS_NAME_FLAG_DO_NOT_QUEUE. Never displace a running compositor's backend. */
  name = call_bus(bus, "RequestName", g_variant_new("(su)", SERVICE, 4u),
                  G_VARIANT_TYPE("(u)"), &error);
  guint32 result = 0;
  if (name)
    g_variant_get(name, "(u)", &result);
  if (result != 1)
    goto fail;
  if (!g_mkdtemp(image_dir)) {
    g_printerr("Could not create a private screenshot directory: %s\n", g_strerror(errno));
    goto fail;
  }
  bus->image_dir = g_steal_pointer(&image_dir);
  g_main_context_pop_thread_default(bus->context);
  return bus;

fail:
  g_printerr("Could not start the screenshot portal: %s\n",
             error ? error->message : "backend name or screenshot directory unavailable");
  g_main_context_pop_thread_default(bus->context);
  lame_screenshot_close(bus);
  return NULL;
}

GDBusConnection *lame_screenshot_connection(LameScreenshotBus *bus) {
  return bus ? bus->connection : NULL;
}

GMainContext *lame_screenshot_context(LameScreenshotBus *bus) {
  return bus ? bus->context : NULL;
}

void lame_screenshot_dispatch(LameScreenshotBus *bus) {
  /* Bound the amount of bus work before returning to display presentation. */
  for (int i = 0; i < 8 && g_main_context_iteration(bus->context, FALSE); ++i) {}
}

int lame_screenshot_take(LameScreenshotBus *bus, int *interactive, int *checked,
                         unsigned int *target) {
  if (!bus->pending || bus->taken)
    return 0;
  bus->taken = TRUE;
  *interactive = bus->interactive;
  *checked = bus->checked;
  *target = bus->target;
  return 1;
}

const char *lame_screenshot_app_id(const LameScreenshotBus *bus) {
  const char *app_id;
  g_variant_get_child(g_dbus_method_invocation_get_parameters(bus->pending), 1, "&s", &app_id);
  return app_id;
}

int lame_screenshot_cancelled(const LameScreenshotBus *bus) {
  return bus->cancelled || g_dbus_connection_is_closed(bus->connection);
}

char *lame_screenshot_create_image(const LameScreenshotBus *bus) {
  char *path = g_build_filename(bus->image_dir, "screenshot-XXXXXX.png", NULL);
  int fd = mkstemps(path, 4);
  if (fd < 0) {
    g_free(path);
    return NULL;
  }
  close(fd);
  return path;
}

static gboolean is_png(const char *path) {
  static const unsigned char expected[] = {0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a};
  unsigned char signature[sizeof(expected)];
  FILE *file = g_fopen(path, "rb");
  if (!file)
    return FALSE;
  size_t count = fread(signature, 1, sizeof(signature), file);
  fclose(file);
  return count == sizeof(signature) && memcmp(signature, expected, sizeof(expected)) == 0;
}

int lame_screenshot_finish(LameScreenshotBus *bus, unsigned int response,
                           const char *image) {
  g_autofree char *uri = NULL;
  if (response == 0) {
    if (lame_screenshot_cancelled(bus) ||
        !is_frontend(bus, g_dbus_method_invocation_get_sender(bus->pending))) {
      response = 1;
    } else {
      if (is_png(image))
        uri = g_filename_to_uri(image, NULL, NULL);
      if (!uri)
        response = 2;
    }
  }
  respond(g_steal_pointer(&bus->pending), response, uri);
  g_dbus_connection_unregister_object(bus->connection, bus->request_id);
  bus->request_id = 0;
  return response == 0;
}

void lame_screenshot_close(LameScreenshotBus *bus) {
  if (bus->request_id)
    lame_screenshot_finish(bus, 1, NULL);
  if (bus->watch_id)
    g_dbus_connection_signal_unsubscribe(bus->connection, bus->watch_id);
  if (bus->backend_id)
    g_dbus_connection_unregister_object(bus->connection, bus->backend_id);
  if (bus->connection) {
    g_dbus_connection_close_sync(bus->connection, NULL, NULL);
    g_object_unref(bus->connection);
  }
  if (bus->protocol)
    g_dbus_node_info_unref(bus->protocol);
  g_main_context_unref(bus->context);
  if (bus->image_dir) {
    g_autoptr(GDir) dir = g_dir_open(bus->image_dir, 0, NULL);
    const char *entry;
    while (dir && (entry = g_dir_read_name(dir))) {
      g_autofree char *path = g_build_filename(bus->image_dir, entry, NULL);
      g_unlink(path);
    }
    g_rmdir(bus->image_dir);
    g_free(bus->image_dir);
  }
  g_free(bus);
}
