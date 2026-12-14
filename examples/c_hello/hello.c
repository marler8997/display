// hello in C: opens a window whose color changes every second, and exits
// when the user closes it.  The loop waits on the display socket and a
// timeout together, as an app with its own work to wait for would.

#define _GNU_SOURCE
#include <display.h>

#include <errno.h>
#include <poll.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

enum { WINDOW_MAIN, WINDOW_COUNT };
enum { IMAGE_COUNT = 2 };

static const uint32_t colors[] = {0x2e3440, 0x5e81ac, 0xa3be8c, 0xd08770};

[[noreturn]] [[gnu::format(printf, 1, 2)]] static void die(const char *format, ...)
{
    va_list args;
    va_start(args, format);
    fputs("hello: ", stderr);
    vfprintf(stderr, format, args);
    fputc('\n', stderr);
    va_end(args);
    exit(1);
}

static int64_t now_millis(void)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) die("clock_gettime failed, errno %d", errno);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

// The window's two images, in one memfd that grows with the window.
struct frames {
    int memfd;
    uint32_t memfd_size;
    uint8_t *memory;
    uint16_t width;
    uint16_t height;
    // A resize that waits for the frame in flight.
    bool has_next_size;
    uint16_t next_width;
    uint16_t next_height;
    // On Wayland, false while the old buffers' ids wait to be deleted.
    bool ready;
    bool in_flight;
    bool busy[IMAGE_COUNT];
    bool dirty;
    // Where each image starts, which display reads until it has the buffers.
    uint32_t offsets[IMAGE_COUNT];
};

static uint32_t image_size(const struct frames *frames)
{
    return (uint32_t)frames->width * frames->height * 4;
}

static void resize(struct frames *frames, struct display *display, uint16_t width, uint16_t height)
{
    if (frames->in_flight) {
        frames->has_next_size = true;
        frames->next_width = width;
        frames->next_height = height;
        return;
    }
    frames->has_next_size = false;
    frames->width = width;
    frames->height = height;
    uint32_t needed = image_size(frames) * IMAGE_COUNT;
    // the display server maps the memfd, and reads past a shrunk end would
    // kill it with SIGBUS, so the memfd only grows
    if (needed > frames->memfd_size) {
        if (frames->memory && munmap(frames->memory, frames->memfd_size) != 0) {
            die("munmap failed, errno %d", errno);
        }
        if (ftruncate(frames->memfd, needed) != 0) die("ftruncate failed, errno %d", errno);
        frames->memfd_size = needed;
        frames->memory = mmap(NULL, needed, PROT_READ | PROT_WRITE, MAP_SHARED, frames->memfd, 0);
        if (frames->memory == MAP_FAILED) die("mmap failed, errno %d", errno);
    }
    struct display_window_images images = {
        .width = width,
        .height = height,
        .count = IMAGE_COUNT,
        .memory = DISPLAY_WINDOW_IMAGES_SHM,
        .shm = {
            .memfd = frames->memfd,
            .size = frames->memfd_size,
            .stride = (uint32_t)width * 4,
            .offsets = frames->offsets,
        },
    };
    for (uint32_t i = 0; i < IMAGE_COUNT; i++) frames->offsets[i] = i * image_size(frames);
    struct display_write_error err;
    struct display_window_buffers buffers;
    if (!display_write_window_buffers(display, &err, WINDOW_MAIN, &images, &frames->ready, &buffers)) {
        die("%s", err.message);
    }
    for (int i = 0; i < IMAGE_COUNT; i++) frames->busy[i] = false;
    frames->dirty = true;
}

static void present(struct frames *frames, struct display *display, uint32_t color)
{
    if (!frames->ready || frames->in_flight) return;
    int index = 0;
    while (index < IMAGE_COUNT && frames->busy[index]) index++;
    if (index == IMAGE_COUNT) return;
    uint32_t *pixels = (uint32_t *)(frames->memory + (size_t)index * image_size(frames));
    for (uint32_t i = 0; i < (uint32_t)frames->width * frames->height; i++) pixels[i] = color;
    struct display_write_error err;
    if (!display_write_presentation_feedback(display, &err, WINDOW_MAIN) ||
        !display_write_present(display, &err, WINDOW_MAIN, (uint32_t)index)) {
        die("%s", err.message);
    }
    frames->busy[index] = true;
    frames->in_flight = true;
    frames->dirty = false;
}

int main(void)
{
    struct display *display;
    {
        struct display_connect_error err;
        display = display_connect(
            &(struct display_config){
                .window_count = WINDOW_COUNT,
                .max_window_images = IMAGE_COUNT,
                .max_forgotten_feedbacks = 0,
            },
            environ,
            &err);
        if (!display) die("%s", err.message);
    }
    struct frames frames = {.memfd = memfd_create("hello", 0)};
    if (frames.memfd < 0) die("memfd_create failed, errno %d", errno);
    size_t color_index = 0;
    int64_t next_change = now_millis() + 1000;

    for (;;) {
        for (;;) {
            bool has_event;
            struct display_event event;
            {
                struct display_event_error err;
                if (!display_handle_buffered_events(display, &err, &has_event, &event)) {
                    die("%s", err.message);
                }
            }
            if (!has_event) break;
            switch (event.kind) {
            case DISPLAY_EVENT_READY: {
                struct display_present_error present_err;
                if (!display_check_present(display, &present_err)) die("%s", present_err.message);
                struct display_write_error err;
                if (!display_write_create_window(display, &err, WINDOW_MAIN, 640, 480) ||
                    !display_write_set_title(display, &err, WINDOW_MAIN, "hello") ||
                    !display_write_show_window(display, &err, WINDOW_MAIN)) {
                    die("%s", err.message);
                }
                break;
            }
            case DISPLAY_EVENT_CREATED:
                resize(&frames, display, event.created.width, event.created.height);
                break;
            case DISPLAY_EVENT_RESIZE:
                resize(&frames, display, event.resize.width, event.resize.height);
                break;
            case DISPLAY_EVENT_WINDOW_BUFFERS:
                frames.ready = true;
                break;
            case DISPLAY_EVENT_BUFFER_RELEASED:
                frames.busy[event.buffer_released.index] = false;
                break;
            case DISPLAY_EVENT_SHOWN:
                frames.in_flight = false;
                if (frames.has_next_size) resize(&frames, display, frames.next_width, frames.next_height);
                break;
            case DISPLAY_EVENT_CLOSE:
                display_close(display);
                return 0;
            case DISPLAY_EVENT_X11_ERROR:
                die("X11 error: %s", event.x11_error.message);
            case DISPLAY_EVENT_WINDOW_BUFFERS_REFUSED:
                die("a dma-buf refusal for a window of memfd images");
            case DISPLAY_EVENT_DMABUF_MODIFIER:
            case DISPLAY_EVENT_DMABUF_MAIN_DEVICE:
            case DISPLAY_EVENT_EXPLICIT_SYNC:
            case DISPLAY_EVENT_DESTROYED:
            case DISPLAY_EVENT_POINTER:
                break;
            }
        }

        int64_t now = now_millis();
        if (now >= next_change) {
            color_index = (color_index + 1) % (sizeof colors / sizeof colors[0]);
            next_change = now + 1000;
            frames.dirty = true;
        }
        if (frames.dirty) present(&frames, display, colors[color_index]);

        struct display_write_error write_err;
        if (!display_flush(display, &write_err)) die("%s", write_err.message);
        struct pollfd fds[] = {{.fd = display_socket(display), .events = POLLIN}};
        int64_t timeout = next_change - now_millis();
        int ready = poll(fds, 1, timeout < 0 ? 0 : (int)timeout);
        if (ready < 0) die("poll failed, errno %d", errno);
        if (ready != 0) {
            struct display_read_error err;
            if (!display_fill_more(display, &err)) die("%s", err.message);
        }
    }
}
