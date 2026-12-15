// display's C API, which libdisplay.a implements.  display connects to an X11
// or Wayland display server, opens windows, and reports what happens to them.
// It speaks both protocols itself, so an app that uses it links no
// libX11, libxcb, or libwayland-client, and can be a static executable.
//
// libdisplay.a doesn't depend on libc.
//
// Calling the API incorrectly is a bug in the app.  A libdisplay.a built with
// runtime safety (Debug or ReleaseSafe) prints what was wrong with a stack
// trace, and aborts.  Without runtime safety, misuse is undefined behavior.

#ifndef LIBDISPLAY_H
#define LIBDISPLAY_H

#include <stdbool.h>
#include <stdint.h>

// Errors
//
// Each call that can fail returns false and fills its error.  The message is
// for the app's log.

enum { DISPLAY_ERROR_MESSAGE_SIZE = 512 };

struct display_connect_error {
    char message[DISPLAY_ERROR_MESSAGE_SIZE];
};

enum display_write_error_kind {
    // The display server closed the connection.
    DISPLAY_WRITE_CLOSED,
    DISPLAY_WRITE_OTHER,
};
struct display_write_error {
    enum display_write_error_kind kind;
    char message[DISPLAY_ERROR_MESSAGE_SIZE];
};

enum display_read_error_kind {
    // The display server closed the connection.
    DISPLAY_READ_CLOSED,
    DISPLAY_READ_OTHER,
};
struct display_read_error {
    enum display_read_error_kind kind;
    char message[DISPLAY_ERROR_MESSAGE_SIZE];
};

// The connection can't be used after one.
struct display_event_error {
    char message[DISPLAY_ERROR_MESSAGE_SIZE];
};

struct display_present_error {
    char message[DISPLAY_ERROR_MESSAGE_SIZE];
};

struct display_error_dialog_error {
    char message[DISPLAY_ERROR_MESSAGE_SIZE];
};

// Connecting

struct display_config {
    // The app names its windows by index, from 0 to window_count - 1.
    uint32_t window_count;
    // The most images display_write_window_buffers takes for a window, up
    // to 255.
    uint32_t max_window_images;
    // Per window, up to 255: see display_forget_renderer.  An app that
    // restarts its renderer gives up after at most this many restarts in a
    // row with no frame shown.
    uint32_t max_forgotten_feedbacks;
    // Reports the pointer's motion, buttons, and wheel in the windows, as
    // DISPLAY_EVENT_POINTER events, and gives the windows the arrow cursor.
    // X11 only.
    bool pointer;
};

struct display;

// Connects to the display server that envp's WAYLAND_DISPLAY,
// XDG_SESSION_TYPE, and DISPLAY pick.  If both protocols are available, it
// picks Wayland.  It blocks until the server answers the connection's setup,
// then returns.  DISPLAY_EVENT_READY says when the rest of the setup is done.
//
// The display keeps pointers into envp's strings, so they must stay valid
// until display_close.  Returns NULL and fills err if it fails.
struct display *display_connect(
    const struct display_config *config,
    char *const *envp,
    struct display_connect_error *err);

// Closes the connection, and frees the display.
void display_close(struct display *display);

// Readable when the display server sent something.  Poll it along with the
// app's own file descriptors, then call display_fill_more.
int display_socket(const struct display *display);

// The event loop
//
// Each pass of the app's loop handles the events already read with
// display_handle_buffered_events, sends what the app wrote with
// display_flush, waits on display_socket, and reads with display_fill_more.

// Sends the requests the app wrote.  Requests stay in the display's buffer
// until then, or until it fills.
bool display_flush(struct display *display, struct display_write_error *err);

// Reads more of what the display server sent.  It blocks until the server
// sends something.
bool display_fill_more(struct display *display, struct display_read_error *err);

enum display_event_kind {
    // Wayland: one of the modifiers the compositor takes for XRGB8888
    // dma-bufs.  All come before DISPLAY_EVENT_READY.
    DISPLAY_EVENT_DMABUF_MODIFIER,
    // Wayland: the compositor's main GPU, a dev_t, before DISPLAY_EVENT_READY.
    // None comes before linux-dmabuf 4.
    DISPLAY_EVENT_DMABUF_MAIN_DEVICE,
    // Wayland: the compositor takes linux-drm-syncobj-v1 timelines with
    // dma-buf images, before DISPLAY_EVENT_READY.
    DISPLAY_EVENT_EXPLICIT_SYNC,
    // The setup is done, so the app can create windows.  It comes once.
    DISPLAY_EVENT_READY,
    // The display server has the window.
    DISPLAY_EVENT_CREATED,
    // The window's size changed.
    DISPLAY_EVENT_RESIZE,
    // The window's last frame was shown.
    DISPLAY_EVENT_SHOWN,
    // The display server is done reading one of the window's buffers.  None
    // comes for buffers with explicit sync.
    DISPLAY_EVENT_BUFFER_RELEASED,
    // Wayland: the buffers of the dma-buf images that
    // display_write_window_buffers took now exist.
    DISPLAY_EVENT_WINDOW_BUFFERS,
    // Wayland: the window can make buffers of the images that
    // display_write_window_buffers last made none of, so the app calls
    // display_write_window_buffers with them again.
    DISPLAY_EVENT_WINDOW_IMAGES_WANTED,
    // Wayland: the compositor failed to make buffers of the dma-buf images
    // that display_write_window_buffers took, though it advertised their
    // modifiers.  The window has no buffers until a
    // display_write_window_buffers of other images, such as shm ones.
    DISPLAY_EVENT_WINDOW_BUFFERS_REFUSED,
    // The user asked to close the window.
    DISPLAY_EVENT_CLOSE,
    // X11: another client destroyed the window.  Nothing more comes for it,
    // but the app can create it again.
    DISPLAY_EVENT_DESTROYED,
    // X11: the server failed a request.  The connection still works.
    DISPLAY_EVENT_X11_ERROR,
    // With display_config.pointer: the pointer moved in the window, a button
    // changed, or the wheel turned.
    DISPLAY_EVENT_POINTER,
};

// A window's buffers, from display_write_window_buffers or
// DISPLAY_EVENT_WINDOW_BUFFERS.  The arrays are display's, valid until the
// window's next display_write_window_buffers.
struct display_window_buffers {
    // The buffers' ids, in the images' order.
    const uint32_t *ids;
    uint32_t count;
    // NULL unless the images came with timelines.  Then syncobj_surface is
    // the window's wp_linux_drm_syncobj_surface_v1, and syncobj_timelines are
    // each buffer's wp_linux_drm_syncobj_timeline_v1.  The renderer sets an
    // acquire and a release point at each commit.
    const uint32_t *syncobj_timelines;
    uint32_t syncobj_surface;
};

enum display_pointer_action {
    DISPLAY_POINTER_MOTION,
    DISPLAY_POINTER_PRESS,
    DISPLAY_POINTER_RELEASE,
    DISPLAY_POINTER_SCROLL,
};

#define DISPLAY_BUTTON_LEFT (1u << 0)
#define DISPLAY_BUTTON_MIDDLE (1u << 1)
#define DISPLAY_BUTTON_RIGHT (1u << 2)

struct display_event {
    enum display_event_kind kind;
    union {
        uint64_t dmabuf_modifier;
        uint64_t dmabuf_main_device;
        struct {
            uint32_t window;
            // The X11 window, or the wl_surface's object id.
            uint32_t handle;
            uint16_t width;
            uint16_t height;
            // Device pixels per logical pixel.  X11: Xft.dpi over 96 when the
            // connection was made.  Wayland: 1 for now.
            float scale;
        } created;
        struct {
            uint32_t window;
            uint16_t width;
            uint16_t height;
        } resize;
        uint32_t shown;
        struct {
            uint32_t window;
            uint32_t index;
        } buffer_released;
        struct {
            uint32_t window;
            struct display_window_buffers buffers;
        } window_buffers;
        uint32_t window_images_wanted;
        uint32_t window_buffers_refused;
        uint32_t close;
        uint32_t destroyed;
        struct {
            // What the error says, for the app's log.
            char message[DISPLAY_ERROR_MESSAGE_SIZE];
        } x11_error;
        struct {
            uint32_t window;
            // In the window's device pixels.
            int16_t x;
            int16_t y;
            // The DISPLAY_BUTTON_* bits held before the action.
            uint32_t buttons;
            enum display_pointer_action action;
            // For PRESS and RELEASE: 1 is left, 2 middle, 3 right, and others
            // are more buttons.
            uint8_t button;
            // For SCROLL, in steps of the wheel: positive y is toward the
            // user, which scrolls down, and positive x is to the right.
            float scroll_x;
            float scroll_y;
        } pointer;
    };
};

// Handles the messages already read, until one is an event for the app.  Sets
// has_event to whether it filled event.  It never reads from the socket.
// After a failure, the connection can't be used.
bool display_handle_buffered_events(
    struct display *display,
    struct display_event_error *err,
    bool *has_event,
    struct display_event *event);

// Windows

// Creates the window, once DISPLAY_EVENT_READY came.  DISPLAY_EVENT_CREATED
// says when the server has it.  Call it once per window, and again after
// DISPLAY_EVENT_DESTROYED.
bool display_write_create_window(
    struct display *display,
    struct display_write_error *err,
    uint32_t window,
    uint16_t width,
    uint16_t height);

bool display_write_show_window(
    struct display *display,
    struct display_write_error *err,
    uint32_t window);

// The title that the window's title bar shows, in UTF-8, NUL-terminated.
bool display_write_set_title(
    struct display *display,
    struct display_write_error *err,
    uint32_t window,
    const char *title);

// Presenting

// Fails if display_write_window_buffers and display_write_present can't work,
// which is known from DISPLAY_EVENT_READY.  Wayland always has what they need.
bool display_check_present(const struct display *display, struct display_present_error *err);

enum display_window_images_memory {
    DISPLAY_WINDOW_IMAGES_SHM,
    DISPLAY_WINDOW_IMAGES_DMABUF,
};

// XRGB8888 images of one size, for a window's buffers.  Each array has
// count elements.
struct display_window_images {
    uint16_t width;
    uint16_t height;
    // From 1 to display_config.max_window_images.
    uint32_t count;
    enum display_window_images_memory memory;
    union {
        // One memfd, which a wl_shm pool maps.  On X11, the stride must be 4
        // bytes per pixel.
        struct {
            int memfd;
            // The memfd's size.
            uint32_t size;
            // The bytes from one row to the next.
            uint32_t stride;
            // Where each image starts in the memfd.
            const uint32_t *offsets;
        } shm;
        // Wayland: a dma-buf of one plane per image.
        struct {
            const int *fds;
            const uint64_t *modifiers;
            const uint32_t *offsets;
            const uint32_t *strides;
            // A DRM syncobj timeline for each image, for explicit sync, or
            // NULL without.
            const int *timelines;
        } dmabuf;
    };
};

// Makes a buffer from each of the images, the window's frames for
// display_write_present, and destroys the window's old ones.  Call it only
// with no frame in flight.
//
// Sets has_buffers to whether it filled buffers.  On Wayland, if the window's
// old buffers aren't destroyed yet, it makes nothing, and
// DISPLAY_EVENT_WINDOW_IMAGES_WANTED asks for the images again once they are.
// Dma-buf images' buffers come with DISPLAY_EVENT_WINDOW_BUFFERS, or
// DISPLAY_EVENT_WINDOW_BUFFERS_REFUSED.  The images' arrays and fds need only
// be valid during the call.
bool display_write_window_buffers(
    struct display *display,
    struct display_write_error *err,
    uint32_t window,
    const struct display_window_images *images,
    bool *has_buffers,
    struct display_window_buffers *buffers);

// Wayland: asks for the feedback that says the window's next frame was shown.
// It has to reach the compositor before that frame's commit.  X11 needs
// nothing.
bool display_write_presentation_feedback(
    struct display *display,
    struct display_write_error *err,
    uint32_t window);

// Shows buffer index of the window's buffers as its next frame.  The buffer
// is the display server's until its DISPLAY_EVENT_BUFFER_RELEASED.  Not for
// buffers with timelines.
bool display_write_present(
    struct display *display,
    struct display_write_error *err,
    uint32_t window,
    uint32_t index);

// Wayland, after the window's renderer stopped presenting into it: cancels
// the DISPLAY_EVENT_WINDOW_IMAGES_WANTED or DISPLAY_EVENT_WINDOW_BUFFERS still
// to come, and the presentation feedback still waiting.  Returns false if the window
// already has display_config.max_forgotten_feedbacks waiting: the renderer
// restarted that many times in a row with no frame shown.  X11 needs nothing.
bool display_forget_renderer(struct display *display, uint32_t window);

// A renderer in another process

// What a renderer needs to present into the app's windows on X11.
struct display_x11 {
    uint8_t depth;
    uint32_t root;
    // MIT-SHM 1.2, which takes fds.
    bool has_shm;
    uint8_t shm_opcode;
    uint8_t shm_event_base;
    bool has_present;
    uint8_t present_opcode;
    bool has_dri3;
    uint8_t dri3_opcode;
    // DRI3 1.2, which takes dma-bufs with modifiers.
    bool dri3_modifiers;
};

// On X11, fills x11 once DISPLAY_EVENT_READY came, and returns true.  On
// Wayland, returns false.
bool display_x11(const struct display *display, struct display_x11 *x11);

// X11: a second connection to the X server, already set up, for a renderer
// that presents into the app's windows from it.
struct display_renderer {
    // The app owns it.
    int socket;
    uint32_t resource_id_base;
    uint32_t resource_id_mask;
    // The renderer's Present serials have these top 8 bits.  display reports
    // only the presents of the last renderer it connected.
    uint32_t present_serial_base;
};

bool display_connect_renderer(
    struct display *display,
    struct display_connect_error *err,
    struct display_renderer *renderer);

// Errors the app can't recover from

// Shows message, NUL-terminated, in a window on a connection of its own, and
// returns once the user closes it.  It works whatever state the app's
// connection is in, and without one.
bool display_error_dialog(
    char *const *envp,
    const char *message,
    struct display_error_dialog_error *err);

#endif
