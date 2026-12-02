#include <rfb/rfbclient.h>

#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

enum { surface_width = 8, surface_height = 4, desktop_width = 800, desktop_height = 400 };
static uint32_t framebuffer[desktop_width * desktop_height];
static int width, height;
static bool frame_ready;
static size_t received_pixels;

static rfbBool use_framebuffer(rfbClient *client)
{
    if (client->width != width || client->height != height) {
        fprintf(stderr, "Unexpected RFB framebuffer size %dx%d\n", client->width, client->height);
        return FALSE;
    }
    memset(framebuffer, 0, sizeof(framebuffer));
    client->frameBuffer = (uint8_t *)framebuffer;
    return TRUE;
}

static void rectangle_received(rfbClient *client, int x, int y, int w, int h)
{
    (void)client;
    (void)x;
    (void)y;
    if (w > 0 && h > 0)
        received_pixels += (size_t)w * h;
}

static int connect_unix(const char *path)
{
    struct sockaddr_un address = { .sun_family = AF_UNIX };
    if (strlen(path) >= sizeof(address.sun_path)) {
        fprintf(stderr, "RFB socket path is too long\n");
        return -1;
    }
    strcpy(address.sun_path, path);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        perror("socket");
        return -1;
    }
    /* Pass the full address, including FreeBSD's sun_len field. */
    if (connect(fd, (const struct sockaddr *)&address, sizeof(address)) < 0) {
        perror("RFB connect");
        close(fd);
        return -1;
    }
    return fd;
}

static void frame_finished(rfbClient *client)
{
    (void)client;
    frame_ready = received_pixels > 0;
}

static uint32_t expected_pixel(int stage, int x, int y)
{
    if (x >= surface_width || y >= surface_height)
        return 0x556677;
    const uint32_t colors[] = { 0x24, 0xcc, 0x78 };
    const uint32_t red = x < surface_width / 2 ? colors[0] : colors[stage];
    return (red << 16) | ((0x20 + 0x20 * y) << 8) | (0x11 + 0x10 * x);
}

static bool matches_frame(int stage, bool diagnostic)
{
    for (int y = 0; y < height; ++y) {
        for (int x = 0; x < width; ++x) {
            const uint32_t pixel = framebuffer[y * width + x] & 0x00ffffff;
            const uint32_t expected = expected_pixel(stage, x, y);
            if (pixel != expected) {
                if (diagnostic) {
                    fprintf(stderr, "Frame %d pixel (%d,%d) was %06x, expected %06x\n",
                        stage, x, y, (unsigned)pixel, (unsigned)expected);
                }
                return false;
            }
        }
    }
    return true;
}

static bool check_frame(rfbClient *client, int stage, bool allow_previous)
{
    do {
        frame_ready = false;
        received_pixels = 0;
        while (!frame_ready) {
            if (WaitForMessage(client, 3000000) <= 0 ||
                !HandleRFBServerMessage(client)) {
                fprintf(stderr, "RFB frame %d was not delivered\n", stage);
                return false;
            }
        }
        /* An incremental request may have already queued the previous image. */
    } while (allow_previous && matches_frame(stage - 1, false));
    return matches_frame(stage, true);
}

int main(int argc, char **argv)
{
    if (argc != 4 || argv[1][0] != '/' ||
        (strcmp(argv[2], "raw") != 0 && strcmp(argv[2], "zrle") != 0) ||
        (strcmp(argv[3], "initial") != 0 && strcmp(argv[3], "reconnect") != 0 &&
            strcmp(argv[3], "mirror") != 0)) {
        fprintf(stderr, "Usage: vnc-viewer /path/to/private/socket raw|zrle initial|reconnect|mirror\n");
        return EXIT_FAILURE;
    }

    const bool reconnect = strcmp(argv[3], "reconnect") == 0;
    const bool mirror = strcmp(argv[3], "mirror") == 0;
    const bool raw = strcmp(argv[2], "raw") == 0;
    const int first_stage = reconnect ? 1 : 0;
    width = mirror ? surface_width : desktop_width;
    height = mirror ? surface_height : desktop_height;
    rfbEnableClientLogging = FALSE;
    rfbClient *client = rfbGetClient(8, 3, 4);
    if (!client)
        return EXIT_FAILURE;
    client->sock = connect_unix(argv[1]);
    if (client->sock == RFB_INVALID_SOCKET) {
        rfbClientCleanup(client);
        return EXIT_FAILURE;
    }
    client->listenSpecified = TRUE; /* Use the already connected socket. */
    client->readTimeout = 3;
    client->appData.encodingsString = argv[2];
    client->appData.viewOnly = TRUE;
    client->format.redShift = 16;
    client->format.greenShift = 8;
    client->format.blueShift = 0;
    client->MallocFrameBuffer = use_framebuffer;
    client->GotFrameBufferUpdate = rectangle_received;
    client->FinishedFrameBufferUpdate = frame_finished;
    if (!rfbInitClient(client, NULL, NULL))
        return EXIT_FAILURE; /* LibVNCClient releases the client on failure. */

    bool verified = check_frame(client, first_stage, false);
    if (verified && raw) {
        fprintf(stderr, "Raw full refresh contained %zu pixel bytes\n",
            received_pixels * sizeof(framebuffer[0]));
        verified = received_pixels == (size_t)width * height;
    }
    if (verified && (reconnect || mirror)) {
        verified = putchar('n') != EOF && fflush(stdout) == 0 &&
            check_frame(client, first_stage + 1, true);
    }
    if (verified && raw && reconnect) {
        fprintf(stderr, "Raw incremental update contained %zu pixel bytes\n",
            received_pixels * sizeof(framebuffer[0]));
        verified = received_pixels < (size_t)width * height;
    }
    if (verified) {
        fprintf(stderr, "RFB verified all %dx%d pixels (%s, %s, RFB %d.%d)\n",
            width, height, argv[2], argv[3], client->major, client->minor);
    }
    rfbClientCleanup(client);
    return verified ? EXIT_SUCCESS : EXIT_FAILURE;
}
