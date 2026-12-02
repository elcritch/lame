/* Receive and verify composed frames over the public portal's PipeWire FD. */
#include <pipewire/pipewire.h>
#include <spa/param/video/format-utils.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
#define TEST_VIDEO_FORMAT SPA_VIDEO_FORMAT_xRGB
#else
#define TEST_VIDEO_FORMAT SPA_VIDEO_FORMAT_BGRx
#endif

struct fixture {
    struct pw_main_loop *loop;
    struct pw_stream *stream;
    uint32_t width, height;
    uint32_t colors[2];
    unsigned seen;
    int result;
};

static void fail(struct fixture *test, const char *reason)
{
    fprintf(stderr, "%s\n", reason);
    test->result = 1;
    pw_main_loop_quit(test->loop);
}

static void core_error(void *data, uint32_t id, int seq, int res, const char *message)
{
    (void)id;
    (void)seq;
    (void)res;
    fail(data, message);
}

static void state_changed(void *data, enum pw_stream_state previous,
                          enum pw_stream_state state, const char *error)
{
    (void)previous;
    if (state == PW_STREAM_STATE_ERROR)
        fail(data, error ? error : "PipeWire stream error");
}

static void format_changed(void *data, uint32_t id, const struct spa_pod *parameter)
{
    struct fixture *test = data;
    struct spa_video_info_raw format;
    if (id == SPA_PARAM_Format && parameter != NULL &&
        (spa_format_video_raw_parse(parameter, &format) < 0 ||
         format.format != TEST_VIDEO_FORMAT ||
         format.size.width != test->width || format.size.height != test->height))
        fail(test, "Unexpected PipeWire video format or dimensions");
}

static void process_frame(void *data)
{
    struct fixture *test = data;
    struct pw_buffer *buffer = pw_stream_dequeue_buffer(test->stream);
    if (buffer == NULL)
        return;
    const struct spa_data *plane = buffer->buffer->datas;
    if (buffer->buffer->n_datas != 1 || plane->chunk == NULL || plane->data == NULL) {
        fail(test, "Expected one mapped PipeWire video plane");
        goto recycle;
    }

    const struct spa_chunk *chunk = plane->chunk;
    /* A buffer may have no video payload while the stream is starting. */
    if (chunk->size == 0)
        goto recycle;
    uint32_t row_bytes = test->width * sizeof(uint32_t);
    uint64_t required = (uint64_t)(test->height - 1) * chunk->stride + row_bytes;
    if (chunk->stride <= 0 || (uint32_t)chunk->stride < row_bytes ||
        chunk->offset > plane->maxsize ||
        chunk->size > plane->maxsize - chunk->offset || required > chunk->size) {
        fail(test, "Unexpected PipeWire video buffer layout");
        goto recycle;
    }

    const unsigned char *pixels = (const unsigned char *)plane->data + chunk->offset;
    uint32_t first;
    memcpy(&first, pixels, sizeof first);
    first &= 0xffffff;
    bool before = test->seen < 2 && first == test->colors[0];
    bool after = test->seen > 0 && first == test->colors[1];
    if (!before && !after) {
        fprintf(stderr, "Unexpected initial pixel %06x after %u frame changes\n",
                first, test->seen);
        fail(test, "Unexpected PipeWire frame content");
        goto recycle;
    }
    for (uint32_t y = 0; y < test->height; y++) {
        const unsigned char *row = pixels + (size_t)y * chunk->stride;
        for (uint32_t x = 0; x < test->width; x++) {
            uint32_t pixel;
            memcpy(&pixel, row + x * sizeof pixel, sizeof pixel);
            if ((pixel & 0xffffff) != first) {
                fprintf(stderr, "Unexpected pixel at (%u, %u): %06x, expected %06x\n",
                        x, y, pixel & 0xffffff, first);
                fail(test, "PipeWire frame contains pixels outside the desktop fixture");
                goto recycle;
            }
        }
    }

    if (test->seen < 2 && first == test->colors[test->seen]) {
        test->seen++;
        printf("FRAME %06x\n", first);
        fflush(stdout);
    }

recycle:
    pw_stream_queue_buffer(test->stream, buffer);
}

int main(int argc, char **argv)
{
    if (argc != 7) {
        fprintf(stderr, "Usage: %s remote-fd node-id width height first-rgb second-rgb\n", argv[0]);
        return 2;
    }

    int fd = atoi(argv[1]);
    uint32_t node = strtoul(argv[2], NULL, 10);
    struct fixture test = {
        .width = strtoul(argv[3], NULL, 10),
        .height = strtoul(argv[4], NULL, 10),
        .colors = {strtoul(argv[5], NULL, 16), strtoul(argv[6], NULL, 16)},
    };
    if (test.width == 0 || test.width > UINT32_MAX / 4 || test.height == 0)
        return 2;

    pw_init(NULL, NULL);
    test.loop = pw_main_loop_new(NULL);
    if (test.loop == NULL)
        return 1;
    struct pw_context *context = pw_context_new(pw_main_loop_get_loop(test.loop), NULL, 0);
    if (context == NULL)
        return 1;
    struct pw_core *core = pw_context_connect_fd(context, fd, NULL, 0);
    if (core == NULL) {
        perror("Could not connect the portal's PipeWire remote");
        return 1;
    }
    static const struct pw_core_events core_events = {
        PW_VERSION_CORE_EVENTS,
        .error = core_error,
    };
    struct spa_hook core_listener;
    pw_core_add_listener(core, &core_listener, &core_events, &test);

    static const struct pw_stream_events stream_events = {
        PW_VERSION_STREAM_EVENTS,
        .state_changed = state_changed,
        .param_changed = format_changed,
        .process = process_frame,
    };
    test.stream = pw_stream_new(core, "Portal test consumer",
                               pw_properties_new(PW_KEY_MEDIA_TYPE, "Video",
                                                 PW_KEY_MEDIA_CATEGORY, "Capture", NULL));
    if (test.stream == NULL)
        return 1;
    struct spa_hook stream_listener;
    pw_stream_add_listener(test.stream, &stream_listener, &stream_events, &test);

    uint8_t space[256];
    struct spa_pod_builder builder = SPA_POD_BUILDER_INIT(space, sizeof space);
    const struct spa_pod *parameters[] = {
        spa_format_video_raw_build(&builder, SPA_PARAM_EnumFormat,
            &SPA_VIDEO_INFO_RAW_INIT(.format = TEST_VIDEO_FORMAT,
                                    .size = SPA_RECTANGLE(test.width, test.height))),
    };
    if (pw_stream_connect(test.stream, PW_DIRECTION_INPUT, node,
                          PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS,
                          parameters, SPA_N_ELEMENTS(parameters)) < 0) {
        fprintf(stderr, "Could not link the PipeWire consumer to source %u\n", node);
        return 1;
    }

    pw_main_loop_run(test.loop);
    spa_hook_remove(&stream_listener);
    pw_stream_destroy(test.stream);
    spa_hook_remove(&core_listener);
    pw_core_disconnect(core);
    pw_context_destroy(context);
    pw_main_loop_destroy(test.loop);
    pw_deinit();
    return test.result;
}
