#include <rfb/rfbclient.h>

#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

enum { width = 8, height = 4 };
static uint32_t framebuffer[width * height];
static bool frame_ready;
static bool received_rectangle;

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
    received_rectangle |= w > 0 && h > 0;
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
    frame_ready = received_rectangle;
}

static bool matches_frame(int stage, bool diagnostic)
{
    for (int y = 0; y < height; ++y) {
        for (int x = 0; x < width; ++x) {
            const uint32_t pixel = framebuffer[y * width + x] & 0x00ffffff;
            const uint32_t red = stage == 1 && x >= width / 2 ? 0xcc : 0x24;
            const uint32_t expected =
                (red << 16) | ((0x20 + 0x20 * y) << 8) | (0x11 + 0x10 * x);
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
        received_rectangle = false;
        while (!frame_ready) {
            if (WaitForMessage(client, 3000000) <= 0 ||
                !HandleRFBServerMessage(client)) {
                fprintf(stderr, "RFB frame %d was not delivered\n", stage);
                return false;
            }
        }
        /* An incremental request may have already queued the initial image. */
    } while (allow_previous && matches_frame(0, false));
    return matches_frame(stage, true);
}

int main(int argc, char **argv)
{
    if (argc != 4 || argv[1][0] != '/' ||
        (strcmp(argv[2], "raw") != 0 && strcmp(argv[2], "zrle") != 0) ||
        (strcmp(argv[3], "initial") != 0 && strcmp(argv[3], "changed") != 0 &&
            strcmp(argv[3], "both") != 0)) {
        fprintf(stderr, "Usage: vnc-viewer /path/to/private/socket raw|zrle initial|changed|both\n");
        return EXIT_FAILURE;
    }

    const bool changed = strcmp(argv[3], "changed") == 0;
    const bool both = strcmp(argv[3], "both") == 0;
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

    int status = EXIT_FAILURE;
    if (check_frame(client, changed ? 1 : 0, false) &&
        (!both || (putchar('n') != EOF && fflush(stdout) == 0 && check_frame(client, 1, true)))) {
        fprintf(stderr, "RFB verified all %dx%d pixels (%s, %s, RFB %d.%d)\n",
            width, height, argv[2], argv[3], client->major, client->minor);
        status = EXIT_SUCCESS;
    }
    rfbClientCleanup(client);
    return status;
}
