#include "screencastbus.h"

#include <errno.h>
#include <pipewire/pipewire.h>
#include <spa/buffer/meta.h>
#include <spa/param/buffers.h>
#include <spa/param/video/format-utils.h>
#include <string.h>

#define FRONTEND "org.freedesktop.portal.Desktop"
#define SERVICE "org.freedesktop.impl.portal.desktop.lame"
#define DESKTOP "/org/freedesktop/portal/desktop"
#define SCREENCAST "org.freedesktop.impl.portal.ScreenCast"
#define REQUEST "org.freedesktop.impl.portal.Request"
#define SESSION "org.freedesktop.impl.portal.Session"
#define DBUS "org.freedesktop.DBus"
#define DBUS_PATH "/org/freedesktop/DBus"
#define MONITOR 1u
#define HIDDEN 1u
#define MAX_FRAME_RATE 60u

#if G_BYTE_ORDER == G_LITTLE_ENDIAN
#define FRAME_FORMAT SPA_VIDEO_FORMAT_BGRx
#else
#define FRAME_FORMAT SPA_VIDEO_FORMAT_xRGB
#endif

#define CAST_ARGS \
    "<arg type='o' direction='in'/><arg type='o' direction='in'/>" \
    "<arg type='s' direction='in'/>"
#define CAST_OPTIONS \
    "<arg type='a{sv}' direction='in'/><arg type='u' direction='out'/>" \
    "<arg type='a{sv}' direction='out'/></method>"
#define CLOSE_OBJECT \
    "<method name='Close'/><property name='version' type='u' access='read'/>" \
    "<signal name='Created'/>"

static const char protocol_xml[] =
    "<node><interface name='" SCREENCAST "'>"
    "<method name='CreateSession'>" CAST_ARGS CAST_OPTIONS
    "<method name='SelectSources'>" CAST_ARGS CAST_OPTIONS
    "<method name='Start'>" CAST_ARGS "<arg type='s' direction='in'/>" CAST_OPTIONS
    "<property name='AvailableSourceTypes' type='u' access='read'/>"
    "<property name='AvailableCursorModes' type='u' access='read'/>"
    "<property name='version' type='u' access='read'/></interface>"
    "<interface name='" REQUEST "'>" CLOSE_OBJECT "</interface>"
    "<interface name='" SESSION "'>" CLOSE_OBJECT "<signal name='Closed'/>"
    "</interface></node>";

typedef enum {
  CastCreated,
  CastSelected,
  CastPrompt,
  CastConnecting,
  CastActive,
} CastState;

struct LameScreencastBus {
  GMainContext *context;
  GDBusConnection *connection;
  GDBusNodeInfo *protocol;
  guint backend_id, frontend_watch, peer_watch, session_id, request_id;
  gboolean shared_connection, available, taken, pipewire_initialized;
  char *frontend, *session, *app_id;
  GDBusMethodInvocation *pending;
  CastState state;

  struct pw_main_loop *loop;
  struct pw_context *pw_context;
  struct pw_core *core;
  struct pw_stream *stream;
  struct spa_hook core_listener, stream_listener;
  enum pw_stream_state stream_state;
  gboolean failed, negotiated;
  guint32 width, height, stride, frame_bytes, sequence;
  gint32 logical_width, logical_height;
  gint64 deadline, frame_interval, last_frame;
};

static void respond(GDBusMethodInvocation *invocation, guint32 response,
                    GVariant *results) {
  if (!results)
    results = g_variant_new_array(G_VARIANT_TYPE("{sv}"), NULL, 0);
  g_dbus_method_invocation_return_value(invocation, g_variant_new("(u@a{sv})", response, results));
}

static void deny(GDBusMethodInvocation *invocation) {
  g_dbus_method_invocation_return_error_literal(invocation, G_DBUS_ERROR,
      G_DBUS_ERROR_ACCESS_DENIED, "Only the portal frontend may use this backend");
}

static void emit(LameScreencastBus *bus, const char *path, const char *interface,
                 const char *signal) {
  if (bus->frontend)
    g_dbus_connection_emit_signal(bus->connection, bus->frontend, path, interface,
                                  signal, NULL, NULL);
}

static void drop_stream(LameScreencastBus *bus) {
  if (bus->stream) {
    spa_hook_remove(&bus->stream_listener);
    pw_stream_destroy(bus->stream);
    bus->stream = NULL;
  }
  if (bus->core) {
    spa_hook_remove(&bus->core_listener);
    pw_core_disconnect(bus->core);
    bus->core = NULL;
  }
  if (bus->pw_context) {
    pw_context_destroy(bus->pw_context);
    bus->pw_context = NULL;
  }
  if (bus->loop) {
    pw_main_loop_destroy(bus->loop);
    bus->loop = NULL;
  }
  bus->stream_state = PW_STREAM_STATE_UNCONNECTED;
  bus->negotiated = FALSE;
  bus->failed = FALSE;
  bus->sequence = 0;
  bus->last_frame = 0;
}

static void end_request(LameScreencastBus *bus) {
  if (bus->request_id) {
    g_dbus_connection_unregister_object(bus->connection, bus->request_id);
    bus->request_id = 0;
  }
}

static void end_session(LameScreencastBus *bus, guint32 response, gboolean signal) {
  drop_stream(bus);
  end_request(bus);
  if (bus->pending)
    respond(g_steal_pointer(&bus->pending), response, NULL);
  if (bus->session_id) {
    if (signal)
      emit(bus, bus->session, SESSION, "Closed");
    g_dbus_connection_unregister_object(bus->connection, bus->session_id);
    bus->session_id = 0;
  }
  if (bus->peer_watch) {
    g_bus_unwatch_name(bus->peer_watch);
    bus->peer_watch = 0;
  }
  g_clear_pointer(&bus->session, g_free);
  g_clear_pointer(&bus->app_id, g_free);
  bus->state = CastCreated;
  bus->taken = FALSE;
}

void lame_screencast_revoke(LameScreencastBus *bus) {
  end_session(bus, 1, TRUE);
}

void lame_screencast_set_available(LameScreencastBus *bus, int available) {
  bus->available = available != 0;
  if (!bus->available)
    lame_screencast_revoke(bus);
}

static void frontend_changed(GDBusConnection *connection, const char *sender,
    const char *path, const char *interface, const char *signal,
    GVariant *parameters, void *data) {
  (void)connection; (void)sender; (void)path; (void)interface; (void)signal;
  LameScreencastBus *bus = data;
  const char *owner;
  g_variant_get_child(parameters, 2, "&s", &owner);
  if (g_strcmp0(owner, bus->frontend) != 0) {
    end_session(bus, 1, FALSE);
    g_free(bus->frontend);
    bus->frontend = *owner ? g_strdup(owner) : NULL;
  }
}

static void peer_vanished(GDBusConnection *connection, const char *name, void *data) {
  (void)connection; (void)name;
  lame_screencast_revoke(data);
}

static GVariant *property(GDBusConnection *connection, const char *sender,
    const char *path, const char *interface, const char *name, GError **error,
    void *data) {
  (void)connection; (void)sender; (void)path; (void)error; (void)data;
  if (!g_str_equal(interface, SCREENCAST))
    return g_variant_new_uint32(2);
  if (g_str_equal(name, "version"))
    return g_variant_new_uint32(4);
  return g_variant_new_uint32(g_str_equal(name, "AvailableSourceTypes") ? MONITOR : HIDDEN);
}

static void close_object(GDBusConnection *connection, const char *sender,
    const char *path, const char *interface, const char *method,
    GVariant *parameters, GDBusMethodInvocation *invocation, void *data) {
  (void)connection; (void)method; (void)parameters;
  LameScreencastBus *bus = data;
  if (g_strcmp0(sender, bus->frontend)) {
    deny(invocation);
    return;
  }
  gboolean request = g_str_equal(interface, REQUEST);
  const char *current = request ? NULL : bus->session;
  if (request && bus->pending)
    g_variant_get_child(g_dbus_method_invocation_get_parameters(bus->pending),
                        0, "&o", &current);
  if (g_strcmp0(current, path) == 0)
    end_session(bus, 1, request);
  g_dbus_method_invocation_return_value(invocation, NULL);
}

static const GDBusInterfaceVTable close_vtable = {
    .method_call = close_object, .get_property = property,
};

static guint register_object(LameScreencastBus *bus, const char *path,
                             const char *interface, const GDBusInterfaceVTable *vtable,
                             GError **error) {
  g_main_context_push_thread_default(bus->context);
  guint id = g_dbus_connection_register_object(bus->connection, path,
      g_dbus_node_info_lookup_interface(bus->protocol, interface), vtable,
      bus, NULL, error);
  g_main_context_pop_thread_default(bus->context);
  return id;
}

/* The frontend derives the penultimate path component from the app's unique
 * bus name. A request can only operate on a session belonging to that peer. */
static char *handle_peer(const char *path, const char *prefix) {
  if (!g_str_has_prefix(path, prefix))
    return NULL;
  const char *component = path + strlen(prefix);
  const char *separator = strchr(component, '/');
  if (!separator || separator == component || strchr(separator + 1, '/'))
    return NULL;
  g_autofree char *suffix = g_strndup(component, (size_t)(separator - component));
  g_autofree char *peer = g_strconcat(":", g_strdelimit(suffix, "_", '.'), NULL);
  return g_dbus_is_unique_name(peer) ? g_steal_pointer(&peer) : NULL;
}

static gboolean select_monitor(GVariant *options) {
  g_autoptr(GVariant) types = g_variant_lookup_value(options, "types", NULL);
  g_autoptr(GVariant) cursor = g_variant_lookup_value(options, "cursor_mode", NULL);
  return (!types || (g_variant_is_of_type(types, G_VARIANT_TYPE_UINT32) &&
                     (g_variant_get_uint32(types) & MONITOR) != 0)) &&
         (!cursor || (g_variant_is_of_type(cursor, G_VARIANT_TYPE_UINT32) &&
                      g_variant_get_uint32(cursor) == HIDDEN));
}

static void screencast(GDBusConnection *connection, const char *sender,
    const char *path, const char *interface, const char *method,
    GVariant *parameters, GDBusMethodInvocation *invocation, void *data) {
  (void)connection; (void)path; (void)interface;
  LameScreencastBus *bus = data;
  if (g_strcmp0(sender, bus->frontend)) {
    deny(invocation);
    return;
  }

  const char *request, *session, *app_id;
  g_variant_get_child(parameters, 0, "&o", &request);
  g_variant_get_child(parameters, 1, "&o", &session);
  g_variant_get_child(parameters, 2, "&s", &app_id);
  g_autofree char *request_peer = handle_peer(request, DESKTOP "/request/");
  g_autofree char *session_peer = handle_peer(session, DESKTOP "/session/");
  gboolean create = g_str_equal(method, "CreateSession");
  if (!request_peer || g_strcmp0(request_peer, session_peer) || !bus->available ||
      bus->request_id || (create ? bus->session_id != 0 :
          !bus->session_id || g_strcmp0(bus->session, session) ||
          g_strcmp0(bus->app_id, app_id))) {
    respond(invocation, 2, NULL);
    return;
  }

  bus->request_id = register_object(bus, request, REQUEST, &close_vtable, NULL);
  if (!bus->request_id) {
    respond(invocation, 2, NULL);
    return;
  }
  emit(bus, request, REQUEST, "Created");

  guint32 response = 2;
  if (create) {
    bus->session_id = register_object(bus, session, SESSION, &close_vtable, NULL);
    if (bus->session_id) {
      bus->session = g_strdup(session);
      bus->app_id = g_strdup(app_id);
      g_main_context_push_thread_default(bus->context);
      bus->peer_watch = g_bus_watch_name_on_connection(bus->connection, session_peer,
          G_BUS_NAME_WATCHER_FLAGS_NONE, NULL, peer_vanished, bus, NULL);
      g_main_context_pop_thread_default(bus->context);
      emit(bus, session, SESSION, "Created");
      response = 0;
    }
  } else if (g_str_equal(method, "SelectSources") && bus->state == CastCreated) {
    g_autoptr(GVariant) options = g_variant_get_child_value(parameters, 3);
    if (select_monitor(options)) {
      bus->state = CastSelected;
      response = 0;
    } else {
      end_session(bus, 2, TRUE);
    }
  } else if (g_str_equal(method, "Start") && bus->state == CastSelected) {
    bus->state = CastPrompt;
    bus->pending = invocation;
    return;
  }
  end_request(bus);
  respond(invocation, response, NULL);
}

static const GDBusInterfaceVTable backend_vtable = {
    .method_call = screencast, .get_property = property,
};

LameScreencastBus *lame_screencast_open(const char *address,
                                       GDBusConnection *connection,
                                       GMainContext *context) {
  g_return_val_if_fail((connection == NULL) == (context == NULL), NULL);
  LameScreencastBus *bus = g_new0(LameScreencastBus, 1);
  bus->context = context ? g_main_context_ref(context) : g_main_context_new();
  bus->shared_connection = connection != NULL;
  bus->available = TRUE;
  g_autoptr(GError) error = NULL;
  g_main_context_push_thread_default(bus->context);
  bus->protocol = g_dbus_node_info_new_for_xml(protocol_xml, &error);
  if (!bus->protocol)
    goto fail;
  if (connection) {
    bus->connection = g_object_ref(connection);
  } else if (address && *address) {
    bus->connection = g_dbus_connection_new_for_address_sync(address,
        G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
            G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION, NULL, NULL, &error);
  }
  if (!bus->connection)
    goto fail;
  bus->frontend_watch = g_dbus_connection_signal_subscribe(bus->connection, DBUS, DBUS,
      "NameOwnerChanged", DBUS_PATH, FRONTEND, G_DBUS_SIGNAL_FLAGS_NONE,
      frontend_changed, bus, NULL);
  {
    g_autoptr(GError) lookup_error = NULL;
    g_autoptr(GVariant) owner = g_dbus_connection_call_sync(bus->connection, DBUS,
        DBUS_PATH, DBUS, "GetNameOwner", g_variant_new("(s)", FRONTEND),
        G_VARIANT_TYPE("(s)"), G_DBUS_CALL_FLAGS_NO_AUTO_START, 1000, NULL, &lookup_error);
    if (owner)
      g_variant_get(owner, "(s)", &bus->frontend);
    else if (!g_error_matches(lookup_error, G_DBUS_ERROR, G_DBUS_ERROR_NAME_HAS_NO_OWNER)) {
      error = g_steal_pointer(&lookup_error);
      goto fail;
    }
  }
  bus->backend_id = register_object(bus, DESKTOP, SCREENCAST, &backend_vtable, &error);
  if (!bus->backend_id)
    goto fail;
  if (!connection) {
    g_autoptr(GVariant) name = g_dbus_connection_call_sync(bus->connection, DBUS,
        DBUS_PATH, DBUS, "RequestName", g_variant_new("(su)", SERVICE, 4u),
        G_VARIANT_TYPE("(u)"), G_DBUS_CALL_FLAGS_NO_AUTO_START, 1000, NULL, &error);
    guint32 result = 0;
    if (name)
      g_variant_get(name, "(u)", &result);
    if (result != 1)
      goto fail;
  }
  g_main_context_pop_thread_default(bus->context);

  pw_init(NULL, NULL);
  bus->pipewire_initialized = TRUE;
  return bus;

fail:
  g_printerr("Could not start the ScreenCast portal: %s\n",
             error ? error->message : "backend name or session bus unavailable");
  g_main_context_pop_thread_default(bus->context);
  lame_screencast_close(bus);
  return NULL;
}

void lame_screencast_close(LameScreencastBus *bus) {
  lame_screencast_revoke(bus);
  if (bus->frontend_watch)
    g_dbus_connection_signal_unsubscribe(bus->connection, bus->frontend_watch);
  if (bus->backend_id)
    g_dbus_connection_unregister_object(bus->connection, bus->backend_id);
  if (bus->connection) {
    if (!bus->shared_connection)
      g_dbus_connection_close_sync(bus->connection, NULL, NULL);
    g_object_unref(bus->connection);
  }
  g_clear_pointer(&bus->protocol, g_dbus_node_info_unref);
  g_main_context_unref(bus->context);
  if (bus->pipewire_initialized)
    pw_deinit();
  g_free(bus->frontend);
  g_free(bus);
}

static void core_error(void *data, uint32_t id, int seq, int res, const char *message) {
  (void)seq; (void)res;
  LameScreencastBus *bus = data;
  if (id == PW_ID_CORE) {
    g_printerr("ScreenCast PipeWire core error: %s\n", message);
    bus->failed = TRUE;
  }
}

static const struct pw_core_events core_events = {
    .version = PW_VERSION_CORE_EVENTS,
    .error = core_error,
};

static void state_changed(void *data, enum pw_stream_state old,
                          enum pw_stream_state state, const char *error) {
  (void)old;
  LameScreencastBus *bus = data;
  bus->stream_state = state;
  if (state == PW_STREAM_STATE_ERROR || state == PW_STREAM_STATE_UNCONNECTED) {
    if (error)
      g_printerr("ScreenCast PipeWire stream error: %s\n", error);
    bus->failed = TRUE;
  }
}

static void format_changed(void *data, uint32_t id, const struct spa_pod *param) {
  LameScreencastBus *bus = data;
  if (id != SPA_PARAM_Format)
    return;
  bus->negotiated = FALSE;
  if (!param)
    return;
  struct spa_video_info_raw video = {0};
  uint32_t type, subtype;
  if (spa_format_parse(param, &type, &subtype) < 0 ||
      type != SPA_MEDIA_TYPE_video || subtype != SPA_MEDIA_SUBTYPE_raw ||
      spa_format_video_raw_parse(param, &video) < 0 ||
      video.format != FRAME_FORMAT || video.size.width != bus->width ||
      video.size.height != bus->height) {
    bus->failed = TRUE;
    return;
  }

  uint8_t bytes[256];
  struct spa_pod_builder builder = SPA_POD_BUILDER_INIT(bytes, sizeof(bytes));
  const struct spa_pod *params[] = {
    spa_pod_builder_add_object(&builder, SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers,
        SPA_PARAM_BUFFERS_buffers, SPA_POD_CHOICE_RANGE_Int(4, 2, 8),
        SPA_PARAM_BUFFERS_blocks, SPA_POD_Int(1),
        SPA_PARAM_BUFFERS_size, SPA_POD_Int(bus->frame_bytes),
        SPA_PARAM_BUFFERS_stride, SPA_POD_Int(bus->stride),
        SPA_PARAM_BUFFERS_dataType, SPA_POD_CHOICE_FLAGS_Int(1 << SPA_DATA_MemFd)),
    spa_pod_builder_add_object(&builder, SPA_TYPE_OBJECT_ParamMeta, SPA_PARAM_Meta,
        SPA_PARAM_META_type, SPA_POD_Id(SPA_META_Header),
        SPA_PARAM_META_size, SPA_POD_Int(sizeof(struct spa_meta_header))),
  };
  if (pw_stream_update_params(bus->stream, params, G_N_ELEMENTS(params)) < 0) {
    bus->failed = TRUE;
    return;
  }
  struct spa_fraction rate = video.framerate.num ? video.framerate : video.max_framerate;
  bus->frame_interval = (G_USEC_PER_SEC + MAX_FRAME_RATE - 1) / MAX_FRAME_RATE;
  if (rate.num && rate.denom) {
    gint64 interval = ((gint64)G_USEC_PER_SEC * rate.denom + rate.num - 1) / rate.num;
    bus->frame_interval = MAX(bus->frame_interval, interval);
  }
  bus->negotiated = TRUE;
}

static const struct pw_stream_events stream_events = {
    .version = PW_VERSION_STREAM_EVENTS,
    .state_changed = state_changed,
    .param_changed = format_changed,
};

static gboolean start_stream(LameScreencastBus *bus, unsigned int width, unsigned int height) {
  if (!width || !height || width > G_MAXINT / 4 || height > G_MAXINT / (width * 4))
    return FALSE;
  bus->width = width;
  bus->height = height;
  bus->stride = width * 4;
  bus->frame_bytes = bus->stride * height;
  bus->loop = pw_main_loop_new(NULL);
  if (!bus->loop)
    return FALSE;
  bus->pw_context = pw_context_new(pw_main_loop_get_loop(bus->loop), NULL, 0);
  if (!bus->pw_context)
    return FALSE;
  bus->core = pw_context_connect(bus->pw_context, NULL, 0);
  if (!bus->core)
    return FALSE;
  pw_core_add_listener(bus->core, &bus->core_listener, &core_events, bus);
  struct pw_properties *properties = pw_properties_new(
      PW_KEY_MEDIA_TYPE, "Video",
      PW_KEY_MEDIA_CATEGORY, "Capture",
      PW_KEY_MEDIA_ROLE, "Screen",
      PW_KEY_NODE_NAME, "lame-screencast",
      PW_KEY_NODE_DESCRIPTION, "Lame monitor",
      NULL);
  if (!properties)
    return FALSE;
  bus->stream = pw_stream_new(bus->core, "Lame monitor", properties);
  if (!bus->stream)
    return FALSE;
  pw_stream_add_listener(bus->stream, &bus->stream_listener, &stream_events, bus);

  uint8_t bytes[256];
  struct spa_pod_builder builder = SPA_POD_BUILDER_INIT(bytes, sizeof(bytes));
  const struct spa_pod *format =
      spa_pod_builder_add_object(&builder, SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat,
          SPA_FORMAT_mediaType, SPA_POD_Id(SPA_MEDIA_TYPE_video),
          SPA_FORMAT_mediaSubtype, SPA_POD_Id(SPA_MEDIA_SUBTYPE_raw),
          SPA_FORMAT_VIDEO_format, SPA_POD_Id(FRAME_FORMAT),
          SPA_FORMAT_VIDEO_size, SPA_POD_Rectangle(&SPA_RECTANGLE(width, height)),
          SPA_FORMAT_VIDEO_framerate, SPA_POD_Fraction(&SPA_FRACTION(0, 1)),
          SPA_FORMAT_VIDEO_maxFramerate, SPA_POD_CHOICE_RANGE_Fraction(
              &SPA_FRACTION(MAX_FRAME_RATE, 1), &SPA_FRACTION(1, 1),
              &SPA_FRACTION(MAX_FRAME_RATE, 1)));
  /* Drive the graph when a compositor frame arrives. */
  return pw_stream_connect(bus->stream, PW_DIRECTION_OUTPUT, PW_ID_ANY,
      PW_STREAM_FLAG_DRIVER | PW_STREAM_FLAG_MAP_BUFFERS,
      &format, 1) >= 0;
}

static void stream_ready(LameScreencastBus *bus, guint32 node_id) {
  GVariantBuilder results, streams, stream;
  g_variant_builder_init(&results, G_VARIANT_TYPE_VARDICT);
  g_variant_builder_init(&streams, G_VARIANT_TYPE("a(ua{sv})"));
  g_variant_builder_init(&stream, G_VARIANT_TYPE_VARDICT);
  g_variant_builder_add(&stream, "{sv}", "size",
                        g_variant_new("(ii)", bus->logical_width, bus->logical_height));
  g_variant_builder_add(&stream, "{sv}", "source_type", g_variant_new_uint32(MONITOR));
  g_variant_builder_add(&streams, "(u@a{sv})", node_id, g_variant_builder_end(&stream));
  g_variant_builder_add(&results, "{sv}", "streams", g_variant_builder_end(&streams));
  g_variant_builder_add(&results, "{sv}", "persist_mode", g_variant_new_uint32(0));
  bus->state = CastActive;
  end_request(bus);
  respond(g_steal_pointer(&bus->pending), 0, g_variant_builder_end(&results));
}

void lame_screencast_dispatch(LameScreencastBus *bus) {
  for (int i = 0; i < 8 && g_main_context_iteration(bus->context, FALSE); ++i) {}
  if (g_dbus_connection_is_closed(bus->connection)) {
    end_session(bus, 1, FALSE);
    return;
  }
  if (!bus->loop)
    return;

  struct pw_loop *loop = pw_main_loop_get_loop(bus->loop);
  pw_loop_enter(loop);
  int result = pw_loop_iterate(loop, 0);
  pw_loop_leave(loop);
  if (bus->failed || (result < 0 && result != -EINTR)) {
    end_session(bus, 2, TRUE);
    return;
  }
  if (bus->state == CastConnecting) {
    guint32 node_id = pw_stream_get_node_id(bus->stream);
    if ((bus->stream_state == PW_STREAM_STATE_PAUSED ||
         bus->stream_state == PW_STREAM_STATE_STREAMING) && node_id != PW_ID_ANY)
      stream_ready(bus, node_id);
    else if (g_get_monotonic_time() >= bus->deadline)
      end_session(bus, 2, TRUE);
  }
}

int lame_screencast_take(LameScreencastBus *bus) {
  if (bus->state != CastPrompt || bus->taken)
    return 0;
  bus->taken = TRUE;
  return 1;
}

const char *lame_screencast_app_id(const LameScreencastBus *bus) {
  return bus->app_id;
}

int lame_screencast_pending(const LameScreencastBus *bus) {
  return bus->state == CastPrompt && bus->taken &&
         !g_dbus_connection_is_closed(bus->connection);
}

void lame_screencast_finish(LameScreencastBus *bus, unsigned int response,
                            unsigned int width, unsigned int height,
                            unsigned int logical_width, unsigned int logical_height) {
  if (bus->state != CastPrompt || !bus->taken)
    return;
  if (!bus->available || g_dbus_connection_is_closed(bus->connection))
    response = 1;
  if (response != 0 || !logical_width || logical_width > G_MAXINT ||
      !logical_height || logical_height > G_MAXINT || !start_stream(bus, width, height)) {
    end_session(bus, response == 1 ? 1 : 2, TRUE);
    return;
  }
  bus->logical_width = (gint32)logical_width;
  bus->logical_height = (gint32)logical_height;
  bus->state = CastConnecting;
  bus->deadline = g_get_monotonic_time() + 5 * G_USEC_PER_SEC;
}

int lame_screencast_wants_frame(const LameScreencastBus *bus) {
  return bus->state == CastActive && bus->negotiated && !bus->failed &&
         bus->stream_state == PW_STREAM_STATE_STREAMING &&
         !g_dbus_connection_is_closed(bus->connection);
}

int lame_screencast_frame_due(const LameScreencastBus *bus) {
  return lame_screencast_wants_frame(bus) &&
         (!bus->last_frame || g_get_monotonic_time() - bus->last_frame >= bus->frame_interval);
}

void lame_screencast_frame(LameScreencastBus *bus, const uint32_t *pixels,
                           unsigned int width, unsigned int height,
                           unsigned int stride) {
  if (!lame_screencast_wants_frame(bus))
    return;
  if (!pixels || width != bus->width || height != bus->height || stride < bus->stride ||
      (height > 1 && stride > (G_MAXSIZE - bus->stride) / (height - 1))) {
    lame_screencast_revoke(bus);
    return;
  }

  bus->last_frame = g_get_monotonic_time();
  struct pw_buffer *buffer = pw_stream_dequeue_buffer(bus->stream);
  if (buffer) {
    struct spa_buffer *spa = buffer->buffer;
    if (spa->n_datas != 1 || !spa->datas[0].data || !spa->datas[0].chunk ||
        spa->datas[0].maxsize < bus->frame_bytes) {
      end_session(bus, 2, TRUE);
      return;
    }
    struct spa_data *plane = &spa->datas[0];
    const uint8_t *source = (const uint8_t *)pixels;
    uint8_t *dest = plane->data;
    for (guint32 row = 0; row < height; ++row)
      memcpy(dest + (size_t)row * bus->stride, source + (size_t)row * stride, bus->stride);
    *plane->chunk = (struct spa_chunk){
      .offset = 0, .size = bus->frame_bytes, .stride = (int32_t)bus->stride,
    };
    struct spa_meta_header *header = spa_buffer_find_meta_data(
        spa, SPA_META_Header, sizeof(*header));
    if (header) {
      *header = (struct spa_meta_header){
        .pts = bus->last_frame * 1000,
        .seq = bus->sequence++,
      };
    }
    if (pw_stream_queue_buffer(bus->stream, buffer) < 0) {
      end_session(bus, 2, TRUE);
      return;
    }
  }
  pw_stream_trigger_process(bus->stream);
}
