# display

display is a Zig display client that supports both X11 and Wayland. Your
app uses one API, and display picks the protocol at runtime. display
connects to the display server, opens windows, and reports what happens to
them. It doesn't draw. Your app draws its frames into shared memory and
display presents them, or a renderer in another process presents them.

Your app owns its event loop. display never blocks except when your app
asks it to read, and `connection.socket()` gives the socket to wait on. Your
app can wait on that socket together with its own file descriptors, such as
a timer or another process.

display speaks both protocols itself, so your app doesn't link libX11,
libxcb, or libwayland-client. An app that uses it can be a static executable.

This README is for Zig developers who want a window on Linux. It covers
configuring display, running its event loop, and presenting frames.
The doc comments in `src/display.zig` describe each function.

## Configure display

Configure the module for your app's windows:

```zig
const display = @import("display").configure(.{ .WindowId = enum { main } });
```

`configure` returns the types and functions for your configuration. Its one
option, `WindowId`, is an enum with one value per window. Your requests name
windows by these values, and so do the events.

## Open a window

[`examples/hello`](examples/hello/main.zig) opens a window whose color
changes every second, and exits when the user closes it. Run it with
`zig build hello`.

The example takes the same steps as any app that uses display:

1. `initEnviron` picks X11 or Wayland from the environment variables
   `WAYLAND_DISPLAY`, `XDG_SESSION_TYPE`, and `DISPLAY`. If both protocols
   are available, it picks Wayland.
2. `initReader` and `initWriter` make the stream reader and writer from your
   buffers. Size the buffers with `display.read_buffer_size` and
   `display.write_buffer_size`.
3. `connect` connects to the display server and starts the setup. It gives
   the reader and writer their socket. It keeps the state of each window in
   your `display.Storage(limits)`, which `display.Limits` sizes:
   - `max_window_images`: the most images a window's buffers are made from.
   - `max_forgotten_feedbacks`: how many times in a row a window's renderer
     can restart with no frame shown. See `forgetRenderer`.

   The connection keeps pointers to the reader, the writer, and the storage,
   so they must not move while the connection is open. `connect` takes these
   options:
   - `pointer`: whether display reports the pointer's motion, buttons, and
     wheel as `.pointer` events. The option also gives the windows the arrow
     cursor. X11 only.
4. The loop handles events, sends requests, and waits for the socket or a
   timeout.
5. After the `.ready` event, the example creates its window.
6. After the `.created` event, the example makes the window's buffers and
   presents its first frame.

A function that can fail takes a pointer to an error description, such as
`display.ConnectError`. When the function returns `error.Error`, the
description says why. Print it with `{f}`.

## Run the event loop

Your app's loop makes three calls into display:

- `handleBufferedEvents` handles the messages already read from the server.
  It returns the next event for your app, or null when it needs more data.
  It never reads from the socket.
- `flush` sends the requests your app has written. Requests stay in the
  write buffer until then.
- `fillMore` reads more from the server. It blocks until the server sends
  something.

Between those calls, your app waits however it likes. To wait only for the
server, call `fillMore`. To wait for the server and something else, such as
a timer or another process, poll `connection.socket()` with your own file
descriptors, and call `fillMore` when the socket is readable. The hello
example polls the socket with a timeout. Call `flush` before you wait, or
the server never gets your requests.

`handleBufferedEvents` returns these events:

| Event | When it comes |
|---|---|
| `.ready` | The setup is done. Your app can create windows. |
| `.created` | The server has the window. It carries the window's handle, size, and scale. |
| `.resize` | The window's size changed. |
| `.shown` | The window's last frame was shown. |
| `.buffer_released` | The server is done reading one of the window's buffers. None comes for buffers with explicit sync. |
| `.close` | The user asked to close the window. |
| `.pointer` | With the `pointer` option, the pointer moved, a button changed, or the wheel turned. X11 only. |
| `.window_buffers` | Wayland only. The buffers of the dma-buf images that `writeWindowBuffers` took now exist. |
| `.window_images_wanted` | Wayland only. The window can now make buffers of the images of the last `writeWindowBuffers` call that made nothing. Call `writeWindowBuffers` with them again. |
| `.window_buffers_refused` | Wayland only. The compositor failed the buffers of the dma-buf images that `writeWindowBuffers` took. The window has no buffers until your app calls `writeWindowBuffers` with other images, such as memfd ones. |
| `.dmabuf_modifier`, `.dmabuf_main_device` | Wayland only, before `.ready`. They describe the dma-bufs the compositor takes. |
| `.explicit_sync` | Wayland only, before `.ready`. The compositor takes a DRM timeline with each dma-buf image, for explicit sync. |
| `.destroyed` | X11 only. Another client destroyed the window. |
| `.x11_error` | X11 only. The server failed a request. |
| `.x11_reply` | X11 only. The server replied to a request your app sent itself. |
| `.x11_pixmap_idle` | X11 only. The server is done with a pixmap your app presented itself. |

## Present frames

Your app presents frames from images in a memfd, on both protocols:

1. After `.ready`, call `checkPresent`. It fails if the display server
   lacks something that presenting needs, and its error description says
   what.
2. After `.created`, call `writeWindowBuffers` with the memfd and where each
   image starts in it. The function makes one buffer per image, at most
   two.
3. To present a frame, draw into an image whose buffer isn't busy. Then call
   `writePresentationFeedback` and `writePresent`.
4. The buffer is busy until its `.buffer_released` event. The frame is in
   flight until its `.shown` event.
5. When the window resizes, call `writeWindowBuffers` again once no frame is
   in flight.

On Wayland, `writeWindowBuffers` makes nothing and returns null when the old
buffers aren't destroyed yet. Once they are, a `.window_images_wanted` event
asks for the images again. For dma-buf images, it always returns null,
because the compositor makes their buffers. Then either `.window_buffers` or
`.window_buffers_refused` comes. `writeWindowBuffers` doesn't keep the
images, so their arrays and fds need only be valid during the call.
On Wayland, the compositor maps the memfd. So that the compositor never
reads past its end, grow the memfd and never shrink it.

An app can also present in other ways on X11. The X11 connection,
`connection.x11`, has what it needs:

- `shm`, `present`, and `dri3` describe the extensions the server has. Each
  is null if the server doesn't have it.
- `depth` and `root` are the depth and root window for your pixmaps.
- `appId` gives resource ids that don't collide with the ones display uses.
- `app_present_serial_base` is the base of the serials for your presents.
  display reports the presents with these serials as `.shown` and
  `.x11_pixmap_idle` events.
- `connectRenderer` opens a second connection, for a renderer in another
  process that presents into your windows.

## Show a fatal error

`errorDialog` shows a message in a window and returns when the user closes
it. It opens a connection of its own, so it works whatever state your app's
connection is in. Use it to report an error your app can't recover from.

## TODO

- Pointer events on Wayland.
- Keyboard input.
- The scale on Wayland, which is always 1 for now.
- Changes to `Xft.dpi` on X11 after connecting. The scale in `.created` is
  `Xft.dpi` divided by 96, read when the connection was made.
