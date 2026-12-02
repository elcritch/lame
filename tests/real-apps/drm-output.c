/* Report connector and CRTC metadata without mapping scanout framebuffers. */
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <xf86drm.h>
#include <xf86drmMode.h>

static int connector_dpms(int fd, uint32_t connector_id) {
  drmModeObjectPropertiesPtr props =
    drmModeObjectGetProperties(fd, connector_id, DRM_MODE_OBJECT_CONNECTOR);
  if (!props)
    return -1;

  int dpms = -1;
  for (uint32_t i = 0; i < props->count_props; ++i) {
    drmModePropertyPtr prop = drmModeGetProperty(fd, props->props[i]);
    if (prop) {
      if (strcmp(prop->name, "DPMS") == 0)
        dpms = (int)props->prop_values[i];
      drmModeFreeProperty(prop);
    }
    if (dpms >= 0)
      break;
  }
  drmModeFreeObjectProperties(props);
  return dpms;
}

static int describe(int fd, const drmModeConnector *connector) {
  unsigned width = 0, height = 0, refresh = 0, crtc_id = 0, framebuffer = 0;
  int mode_valid = 0;
  if (connector->encoder_id) {
    drmModeEncoderPtr encoder = drmModeGetEncoder(fd, connector->encoder_id);
    if (!encoder)
      return 1;
    crtc_id = encoder->crtc_id;
    drmModeFreeEncoder(encoder);
  }
  if (crtc_id) {
    drmModeCrtcPtr crtc = drmModeGetCrtc(fd, crtc_id);
    if (!crtc)
      return 1;
    mode_valid = crtc->mode_valid;
    framebuffer = crtc->buffer_id;
    if (mode_valid) {
      width = crtc->mode.hdisplay;
      height = crtc->mode.vdisplay;
      refresh = crtc->mode.vrefresh;
    }
    drmModeFreeCrtc(crtc);
  }
  printf("connected=%d dpms=%d crtc=%u active=%d fb=%u width=%u height=%u hz=%u\n",
       connector->connection == DRM_MODE_CONNECTED,
       connector_dpms(fd, connector->connector_id), crtc_id, mode_valid,
       framebuffer, width, height, refresh);
  return 0;
}

int main(int argc, char **argv) {
  if (argc != 3) {
    fprintf(stderr, "Usage: %s DRM_DEVICE CONNECTOR\n", argv[0]);
    return 2;
  }
  int fd = open(argv[1], O_RDONLY | O_CLOEXEC);
  if (fd < 0) {
    perror(argv[1]);
    return 1;
  }

  drmModeResPtr resources = drmModeGetResources(fd);
  if (!resources) {
    perror("drmModeGetResources");
    close(fd);
    return 1;
  }
  int result = 1;
  for (int i = 0; i < resources->count_connectors; ++i) {
    drmModeConnectorPtr connector = drmModeGetConnectorCurrent(fd, resources->connectors[i]);
    if (!connector)
      continue;
    const char *type = drmModeGetConnectorTypeName(connector->connector_type);
    char name[64];
    snprintf(name, sizeof(name), "%s-%u", type ? type : "unknown",
         connector->connector_type_id);
    if (strcmp(name, argv[2]) == 0) {
      result = describe(fd, connector);
      drmModeFreeConnector(connector);
      break;
    }
    drmModeFreeConnector(connector);
  }
  drmModeFreeResources(resources);
  close(fd);
  if (result != 0)
    fprintf(stderr, "Could not read DRM connector %s\n", argv[2]);
  return result;
}
