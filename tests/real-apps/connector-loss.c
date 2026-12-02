/* Simulate connector loss only in the compositor process that loads this library. */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <xf86drmMode.h>

static drmModeConnectorPtr report_connector(drmModeConnectorPtr connector) {
  const char *sentinel = getenv("LAME_TEST_DISCONNECTED");
  const char *target = getenv("LAME_TEST_CONNECTOR");
  if (!connector || !target || !sentinel || access(sentinel, F_OK) != 0)
    return connector;
  const char *type = drmModeGetConnectorTypeName(connector->connector_type);
  char name[64];
  snprintf(name, sizeof(name), "%s-%u", type ? type : "unknown",
       connector->connector_type_id);
  if (strcmp(target, name) == 0) {
    connector->connection = DRM_MODE_DISCONNECTED;
    connector->count_modes = 0;
  }
  return connector;
}

drmModeConnectorPtr drmModeGetConnector(int fd, uint32_t id) {
  drmModeConnectorPtr (*original)(int, uint32_t) = dlsym(RTLD_NEXT, "drmModeGetConnector");
  return original ? report_connector(original(fd, id)) : NULL;
}

drmModeConnectorPtr drmModeGetConnectorCurrent(int fd, uint32_t id) {
  drmModeConnectorPtr (*original)(int, uint32_t) = dlsym(RTLD_NEXT, "drmModeGetConnectorCurrent");
  return original ? report_connector(original(fd, id)) : NULL;
}
