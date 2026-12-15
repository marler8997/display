const display = @This();

pub const Config = struct {
    WindowId: type = enum {},
};

/// What a connection's storage is sized for, besides its windows.
pub const Limits = struct {
    /// The most images writeWindowBuffers takes for a window.
    max_window_images: u8,
    /// Per window: see forgetRenderer. An app that restarts its renderer
    /// gives up after at most this many restarts in a row with no frame
    /// shown.
    max_forgotten_feedbacks: u8,
};

pub const Counts = struct {
    windows: u32,
    max_window_images: u8,
    max_forgotten_feedbacks: u8,
};

pub const ConnectOptions = struct {
    /// Reports the pointer's motion, buttons and wheel in the windows, as
    /// .pointer events, and gives them the arrow cursor. X11 only for now.
    pointer: bool = false,
};
pub fn configure(config: Config) type {
    return struct {
        pub const EnvironError = display.EnvironError;
        pub const initEnviron = display.initEnviron;
        pub const Environment = display.Environment;
        pub const errorDialog = display.errorDialog;
        pub const ErrorDialogError = display.ErrorDialogError;

        pub const read_buffer_size = display.read_buffer_size;
        pub const write_buffer_size = display.write_buffer_size;

        pub const initReader = display.initReader;
        pub const initWriter = display.initWriter;

        pub const ConnectError = display.ConnectError;
        pub const ConnectOptions = display.ConnectOptions;
        pub const PresentError = display.PresentError;

        fn counts(limits: display.Limits) display.Counts {
            return .{
                .windows = @typeInfo(config.WindowId).@"enum".field_names.len,
                .max_window_images = limits.max_window_images,
                .max_forgotten_feedbacks = limits.max_forgotten_feedbacks,
            };
        }

        /// Room for the connection's state for each window, for one display
        /// server or the other: connect picks.
        pub fn Storage(comptime limits: display.Limits) type {
            return union {
                wayland: wayland.Connection(config).Arrays(counts(limits)),
                x11: x11.Connection(config).Arrays(counts(limits)),
            };
        }

        /// The connection keeps pointers to stream_reader and stream_writer,
        /// from initReader and initWriter, and into storage, so they mustn't
        /// move while it's open.
        pub fn connect(
            err: *display.ConnectError,
            env: *const display.Environment,
            io: std.Io,
            stream_reader: *std.Io.net.Stream.Reader,
            stream_writer: *std.Io.net.Stream.Writer,
            comptime limits: display.Limits,
            storage: *Storage(limits),
            options: display.ConnectOptions,
        ) error{Error}!Connection {
            switch (env.*) {
                .wayland => |*e| {
                    storage.* = .{ .wayland = undefined };
                    return .{ .wayland = try .connect(
                        err,
                        e,
                        io,
                        stream_reader,
                        stream_writer,
                        counts(limits),
                        storage.wayland.storage(),
                    ) };
                },
                .x11 => |*e| {
                    storage.* = .{ .x11 = undefined };
                    return .{ .x11 = try .connect(
                        err,
                        e,
                        io,
                        stream_reader,
                        stream_writer,
                        counts(limits),
                        storage.x11.storage(),
                        options,
                    ) };
                },
            }
        }

        pub const Connection = union(X11OrWayland) {
            wayland: wayland.Connection(config),
            x11: x11.Connection(config),

            pub fn close(c: Connection) void {
                switch (c) {
                    inline else => |*b| b.close(),
                }
            }

            pub fn socket(c: Connection) std.Io.net.Socket {
                return switch (c) {
                    inline else => |*b| b.stream.socket,
                };
            }

            /// Why the last WriteFailed happened, only call if a write function returned WriteFailed.
            pub fn writeError(c: *const Connection) std.Io.net.Stream.Writer.Error {
                return switch (c.*) {
                    inline else => |*b| b.stream_writer.err.?,
                };
            }

            /// Whether the last WriteFailed was the display server closing the
            /// connection, which a write can see before a read sees its end.
            /// std gives EPIPE as SocketUnconnected.
            pub fn writeSawClose(c: *const Connection) bool {
                return switch (c.writeError()) {
                    error.SocketUnconnected, error.ConnectionResetByPeer => true,
                    else => false,
                };
            }

            pub fn flush(c: *Connection) error{WriteFailed}!void {
                return switch (c.*) {
                    inline else => |*b| b.stream_writer.interface.flush(),
                };
            }

            pub fn writeCreateWindow(
                c: *Connection,
                id: config.WindowId,
                size: display.WindowSize,
            ) error{WriteFailed}!void {
                return switch (c.*) {
                    inline else => |*b| b.writeCreateWindow(id, size),
                };
            }

            pub fn writeShowWindow(
                c: *Connection,
                id: config.WindowId,
            ) error{WriteFailed}!void {
                return switch (c.*) {
                    inline else => |*b| b.writeShowWindow(id),
                };
            }

            /// The title the window's title bar shows, in UTF-8.
            pub fn writeSetTitle(
                c: *Connection,
                id: config.WindowId,
                title: []const u8,
            ) error{WriteFailed}!void {
                return switch (c.*) {
                    inline else => |*b| b.writeSetTitle(id, title),
                };
            }

            /// Wayland: asks for the feedback that says the window's next
            /// frame was shown, or a frame callback from a compositor with no
            /// wp_presentation. It has to reach the compositor before that
            /// frame's commit. One still waiting, after a frame that failed
            /// and was never committed, is kept: the next commit answers it.
            /// X11 needs nothing: CompleteNotify comes on its own.
            pub fn writePresentationFeedback(
                c: *Connection,
                id: config.WindowId,
            ) error{WriteFailed}!void {
                return switch (c.*) {
                    .wayland => |*b| b.writePresentationFeedback(id),
                    .x11 => {},
                };
            }

            /// Fails if writeWindowBuffers and writePresent can't work, which
            /// is known from .ready. Wayland always has what they need. A
            /// remote X server can pass and still fail to attach the images,
            /// as an .x11_error.
            pub fn checkPresent(c: *const Connection, err: *display.PresentError) error{Error}!void {
                switch (c.*) {
                    .wayland => {},
                    .x11 => |*b| {
                        if (b.setup != null) std.debug.panic("checkPresent before .ready", .{});
                        if (b.shm == null) err.* = .x11_no_shm else if (b.present == null) err.* = .x11_no_present else return;
                        return error.Error;
                    },
                }
            }

            /// Makes a buffer from each of the images, the window's frames
            /// for writePresent, and destroys the window's old ones. Returns
            /// the new buffers. On Wayland, if the ids of the window's last
            /// old buffers aren't deleted yet, it makes nothing and returns
            /// null, and a .window_images_wanted event asks for the images
            /// again once they are. For dma-buf images it returns null: the
            /// compositor makes their buffers, reported by a .window_buffers
            /// event, or fails to, reported by a .window_buffers_refused
            /// event. Either way it sends their requests before it gives
            /// their ids, which a renderer can use at once. X11 takes shm
            /// images only, with a stride of 4 bytes per pixel. Call it only
            /// with no frame in flight. The images' slices and fds need only
            /// be valid during the call. The returned buffers' slices are
            /// valid until the window's next writeWindowBuffers.
            pub fn writeWindowBuffers(
                c: *Connection,
                id: config.WindowId,
                images: display.WindowImages,
            ) error{WriteFailed}!?display.WindowBuffers {
                return switch (c.*) {
                    inline else => |*b| b.writeWindowBuffers(id, images),
                };
            }

            /// Shows buffer `index` of the window's buffers as its next
            /// frame. The buffer is the display server's until a
            /// .buffer_released for it. Not for buffers with timelines,
            /// whose renderer sets each commit's points. On Wayland, call
            /// it only after the
            /// window's .created, and writePresentationFeedback first for
            /// the frame's .shown.
            pub fn writePresent(
                c: *Connection,
                id: config.WindowId,
                index: u32,
            ) error{WriteFailed}!void {
                return switch (c.*) {
                    inline else => |*b| b.writePresent(id, index),
                };
            }

            /// Wayland, after the window's renderer stopped presenting into it,
            /// detached or exited: cancels the .window_images_wanted or
            /// .window_buffers still to come, and the presentation feedback
            /// still waiting, which answers the renderer's last commit if it
            /// made one before it exited, and whose answer isn't reported. The
            /// compositor answers a forgotten one by the next commit that's
            /// shown, or never while the window is hidden, so it fails once
            /// max_forgotten_feedbacks are waiting: the renderer restarted that
            /// many times in a row with no frame shown. X11 needs nothing:
            /// connectRenderer tells renderers' presents apart.
            pub fn forgetRenderer(
                c: *Connection,
                id: config.WindowId,
            ) error{ForgottenFeedbacksFull}!void {
                switch (c.*) {
                    .wayland => |*b| try b.forgetRenderer(id),
                    .x11 => {},
                }
            }

            /// The reader the connection handles messages from. Its err says
            /// why a ReadFailed happened.
            pub fn streamReader(c: *Connection) *std.Io.net.Stream.Reader {
                return switch (c.*) {
                    inline else => |*b| b.stream_reader,
                };
            }

            /// Reads more of what the display server sent into streamReader.
            /// A reset is EndOfStream: it's how the server's end closing
            /// arrives when some of what was sent to it was still unread.
            pub fn fillMore(c: *Connection) error{ ReadFailed, EndOfStream }!void {
                const stream_reader = c.streamReader();
                stream_reader.interface.fillMore() catch |e| switch (e) {
                    error.ReadFailed => switch (stream_reader.err.?) {
                        error.ConnectionResetByPeer => return error.EndOfStream,
                        else => return error.ReadFailed,
                    },
                    error.EndOfStream => return error.EndOfStream,
                };
            }

            /// Handles the complete messages already read, until one is an
            /// event for the app. Null when it needs more to be read. It never
            /// reads. On error the connection can't be used anymore, and err
            /// says why.
            pub fn handleBufferedEvents(c: *Connection, err: *display.EventError) error{Error}!?Event {
                return switch (c.*) {
                    inline else => |*b| b.handleBufferedEvents(err),
                };
            }
        };

        pub const WindowSize = display.WindowSize;
        pub const WindowHandle = display.WindowHandle;
        pub const WindowImages = display.WindowImages;
        pub const WindowBuffers = display.WindowBuffers;
        pub const Event = union(enum) {
            /// Wayland: one of the modifiers the compositor takes for XRGB8888
            /// dma-bufs, all before .ready. X11 has none: the renderer asks
            /// the X server itself.
            dmabuf_modifier: u64,
            /// Wayland: the compositor's main GPU, a dev_t, from linux-dmabuf's
            /// default feedback, before .ready. None before linux-dmabuf 4.
            dmabuf_main_device: u64,
            /// Wayland: the compositor takes linux-drm-syncobj-v1 timelines
            /// with dma-buf images, before .ready.
            explicit_sync,
            /// The connection's setup is done, so windows can be created, and on
            /// X11 the extensions are known. It comes once, after only
            /// dmabuf_modifier, dmabuf_main_device and explicit_sync events.
            ready,
            /// The display server has the window: on X11 the window's first
            /// property was set, on Wayland the first configure was acked.
            created: struct {
                window: config.WindowId,
                handle: display.WindowHandle,
                size: display.WindowSize,
                /// Device pixels per logical pixel. X11: Xft.dpi over 96 when
                /// the connection was made, which later changes don't reach
                /// yet. Wayland: 1 for now.
                scale: f32,
            },
            resize: struct { window: config.WindowId, size: display.WindowSize },
            /// The window's last frame was shown.
            shown: config.WindowId,
            /// The display server is done reading one of the window's
            /// buffers. None comes for buffers with explicit sync.
            buffer_released: struct { window: config.WindowId, index: u32 },
            /// Wayland: the buffers of the dma-buf images writeWindowBuffers took.
            window_buffers: struct { window: config.WindowId, buffers: display.WindowBuffers },
            /// Wayland: the window can now make buffers of the images of the
            /// last writeWindowBuffers call that made nothing, so the app
            /// calls writeWindowBuffers with them again.
            window_images_wanted: config.WindowId,
            /// Wayland: the compositor failed to make buffers of the dma-buf
            /// images writeWindowBuffers took, though it advertised their
            /// modifiers. The window has no buffers until a writeWindowBuffers
            /// of other images, such as shm ones.
            window_buffers_refused: config.WindowId,
            /// The user asked to close the window.
            close: config.WindowId,
            /// X11: another client destroyed the window, maybe before its
            /// .created. Nothing more comes for it, and it can't be used, but
            /// the app can create it again, once a renderer it's attached to
            /// is detached from it with .destroyed.
            destroyed: config.WindowId,
            /// X11: the server failed a request. The connection still works,
            /// so whether it's fatal is up to the app.
            x11_error: @import("x11").servermsg.Error,
            /// With ConnectOptions.pointer: the pointer moved in the window, a button
            /// was pressed or released in it (or, grabbed, released outside
            /// it), or the wheel turned. In the window's device pixels.
            pointer: struct {
                window: config.WindowId,
                x: i16,
                y: i16,
                /// Held before the action.
                buttons: display.Buttons,
                action: display.PointerAction,
            },
            /// X11: the reply to a request the app sent itself, a whole message,
            /// which stays in streamReader's buffer until the next fillMore.
            x11_reply: struct { sequence: u16, message: []const u8 },
            /// X11: the server is done with a pixmap the app presented itself,
            /// with a serial from app_present_serial_base: the present with
            /// this serial. A pixmap freed and made again under the same id
            /// can still get the old one's.
            x11_pixmap_idle: struct { window: config.WindowId, pixmap: u32, serial: u32 },
        };
        pub const EventError = display.EventError;
    };
}

pub const EventError = union(enum) {
    write_failed: std.Io.net.Stream.Writer.Error,
    message_too_big: struct { size: usize, buffer_size: usize },
    malformed: struct { size: usize, reason: error{ EndOfStream, Protocol } },
    /// An error in place of the reply to a request setup needs.
    x11_setup_error: @import("x11").servermsg.Error,
    x11_unexpected: Text,
    x11_foreign_window: @import("x11").Window,
    /// An event for a window before the one that says the server made it.
    x11_event_before_created: struct { window: @import("x11").Window, event: []const u8 },
    x11_reply_out_of_order: struct { sequence: u16, expected: u16 },
    /// The compositor closes the connection after it.
    wayland_error: struct { object: u32, code: u32, message: Text },
    wayland_unexpected: struct { object: u32, opcode: u16 },
    /// A delete_id of an object the compositor hadn't destroyed.
    wayland_unexpected_delete: u32,
    /// The compositor made a dma-buf buffer with an id past the ones the
    /// buffers it can have at once take.
    wayland_made_id: struct { object: u32, count: u32 },
    /// The compositor made a dma-buf buffer with the id of one it made
    /// before, which the app hasn't destroyed.
    wayland_made_id_live: struct { object: u32, window: u32 },
    wayland_configure_size: struct { width: i32, height: i32 },
    wayland_missing_global: []const u8,

    /// Text that came with the error, cut to 255 bytes.
    pub const Text = struct {
        buf: [255]u8,
        len: u8,

        pub fn print(comptime format_string: []const u8, args: anytype) Text {
            var text: Text = undefined;
            var writer: std.Io.Writer = .fixed(&text.buf);
            writer.print(format_string, args) catch |e| switch (e) {
                // full, which format shows with "..."
                error.WriteFailed => {},
            };
            text.len = @intCast(writer.end);
            return text;
        }

        pub fn format(text: *const Text, writer: *std.Io.Writer) error{WriteFailed}!void {
            try writer.writeAll(text.buf[0..text.len]);
            if (text.len == text.buf.len) try writer.writeAll("...");
        }
    };

    pub fn format(err: *const EventError, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (err.*) {
            .write_failed => |e| try writer.print("writing to the display server failed with {t}", .{e}),
            .message_too_big => |m| try writer.print(
                "a display server message of {d} bytes, the read buffer is {d}",
                .{ m.size, m.buffer_size },
            ),
            .malformed => |m| switch (m.reason) {
                error.EndOfStream => try writer.print(
                    "a display server message of {d} bytes ended before its contents",
                    .{m.size},
                ),
                error.Protocol => try writer.print(
                    "a display server message of {d} bytes broke the protocol",
                    .{m.size},
                ),
            },
            .x11_setup_error => |e| try writer.print("X11 error during setup: {f}", .{e}),
            .x11_unexpected => |*t| try writer.print("unexpected X11 {f}", .{t}),
            .x11_foreign_window => |w| try writer.print(
                "an X11 event for window {f}, which isn't this app's",
                .{w},
            ),
            .x11_event_before_created => |e| try writer.print(
                "an X11 {s} for window {f} before the server created it",
                .{ e.event, e.window },
            ),
            .x11_reply_out_of_order => |r| try writer.print(
                "X11 sent a reply to request {d}, but setup request {d} is next",
                .{ r.sequence, r.expected },
            ),
            .wayland_error => |*e| try writer.print(
                "Wayland error on object {d} code {d}: {f}",
                .{ e.object, e.code, &e.message },
            ),
            .wayland_unexpected => |u| try writer.print(
                "unexpected Wayland event {d} on object {d}",
                .{ u.opcode, u.object },
            ),
            .wayland_unexpected_delete => |object| try writer.print(
                "the compositor deleted id {d}, which it hadn't destroyed",
                .{object},
            ),
            .wayland_made_id => |m| try writer.print(
                "the compositor made a dma-buf buffer with id 0x{x}, past the {d} ids from 0xff000000 " ++
                    "that the buffers it can have at once take",
                .{ m.object, m.count },
            ),
            .wayland_made_id_live => |m| try writer.print(
                "the compositor made a dma-buf buffer with id 0x{x}, which window {d}'s buffer still has",
                .{ m.object, m.window },
            ),
            .wayland_configure_size => |s| try writer.print(
                "Wayland configure of size {d}x{d}",
                .{ s.width, s.height },
            ),
            .wayland_missing_global => |name| try writer.print("the compositor has no {s}", .{name}),
        }
    }
};

pub const WindowSize = struct { width: u16, height: u16 };

pub const Button = enum(u8) { left = 1, middle = 2, right = 3, _ };

pub const Buttons = packed struct(u3) { left: bool, middle: bool, right: bool };

pub const PointerAction = union(enum) {
    motion,
    press: Button,
    release: Button,
    /// In steps of the wheel: positive y is toward the user, which scrolls
    /// down, and positive x to the right.
    scroll: struct { x: f32, y: f32 },
};

/// A window's id on the display server.
pub const WindowHandle = union(X11OrWayland) {
    /// The wl_surface.
    wayland: u32,
    x11: u32,
};

/// XRGB8888 images of one size, at most Limits.max_window_images.
pub const WindowImages = struct {
    width: u16,
    height: u16,
    memory: union(enum) {
        /// One memfd, which a wl_shm pool maps.
        shm: Shm,
        /// A dma-buf of one plane per image.
        dmabuf: Dmabuf,
    },

    pub const Shm = struct {
        memfd: std.os.linux.fd_t,
        /// The memfd's size, which the pool maps.
        size: u32,
        /// The bytes from one row to the next.
        stride: u32,
        /// Where each image starts in the memfd.
        offsets: []const u32,
    };

    pub const Dmabuf = struct {
        fds: []const std.os.linux.fd_t,
        modifiers: []const u64,
        offsets: []const u32,
        strides: []const u32,
        /// Empty, or a DRM syncobj timeline for each image, whose points
        /// the renderer sets for explicit sync, see .explicit_sync.
        timelines: []const std.os.linux.fd_t,
    };
};

/// A window's buffers, from writeWindowBuffers or .window_buffers.
pub const WindowBuffers = struct {
    /// The buffers' ids, in the images' order.
    ids: []const u32,
    /// With timelines: the window's wp_linux_drm_syncobj_surface_v1, and
    /// each buffer's wp_linux_drm_syncobj_timeline_v1, in the images' order.
    /// The renderer sets an acquire and a release point at each commit.
    explicit_sync: ?ExplicitSync,

    pub const ExplicitSync = struct { surface: u32, timelines: []const u32 };
};

/// A stream reader for connect, reading into `buffer`. connect gives it its
/// socket.
pub fn initReader(buffer: []u8) std.Io.net.Stream.Reader {
    return .init(undefined, undefined, buffer);
}

/// A stream writer for connect, writing from `buffer`. connect gives it its
/// socket.
pub fn initWriter(buffer: []u8) std.Io.net.Stream.Writer {
    return .init(undefined, undefined, buffer);
}

/// Standard sizes for the buffers a connection reads and writes through:
/// 4096 is the largest message libwayland sends or accepts.
pub const read_buffer_size = 4096;
pub const write_buffer_size = 4096;

pub const X11OrWayland = enum { wayland, x11 };
pub const x11_or_wayland_error = "WAYLAND_DISPLAY and DISPLAY aren't set and XDG_SESSION_TYPE isn't wayland or x11";

pub fn x11OrWayland(input: X11OrWaylandInput) ?X11OrWayland {
    if (input.have_wayland_display or input.xdg_session_type == .wayland) return .wayland;
    if (input.have_display or input.xdg_session_type == .x11) return .x11;
    return null;
}

test {
    _ = wayland;
    _ = x11;
    // Zig compiles only what's referenced, and an app uses only part of the
    // API: this compiles all of it.
    std.testing.refAllDecls(@This());
    const configured = configure(.{ .WindowId = enum { a, b } });
    std.testing.refAllDecls(configured);
    std.testing.refAllDecls(configured.Connection);
}

test x11OrWayland {
    try std.testing.expectEqual(.wayland, x11OrWayland(.{ .have_wayland_display = true, .xdg_session_type = .wayland, .have_display = true }));
    try std.testing.expectEqual(.wayland, x11OrWayland(.{ .have_wayland_display = false, .xdg_session_type = .wayland, .have_display = true }));
    try std.testing.expectEqual(.wayland, x11OrWayland(.{ .have_wayland_display = false, .xdg_session_type = .wayland, .have_display = false }));
    try std.testing.expectEqual(.wayland, x11OrWayland(.{ .have_wayland_display = true, .xdg_session_type = .x11, .have_display = true }));
    try std.testing.expectEqual(.x11, x11OrWayland(.{ .have_wayland_display = false, .xdg_session_type = .x11, .have_display = true }));
    try std.testing.expectEqual(.x11, x11OrWayland(.{ .have_wayland_display = false, .xdg_session_type = .x11, .have_display = false }));
    try std.testing.expectEqual(.x11, x11OrWayland(.{ .have_wayland_display = false, .xdg_session_type = .other, .have_display = true }));
    try std.testing.expectEqual(.wayland, x11OrWayland(.{ .have_wayland_display = true, .xdg_session_type = .other, .have_display = false }));
    try std.testing.expectEqual(null, x11OrWayland(.{ .have_wayland_display = false, .xdg_session_type = .other, .have_display = false }));
}

pub const X11OrWaylandInput = struct {
    have_wayland_display: bool,
    xdg_session_type: enum { wayland, x11, other },
    have_display: bool,

    pub const Env = struct {
        WAYLAND_DISPLAY: ?[]const u8,
        XDG_SESSION_TYPE: ?[]const u8,
        DISPLAY: ?[]const u8,
    };

    pub fn init(env: Env) X11OrWaylandInput {
        const session = env.XDG_SESSION_TYPE orelse "";
        return .{
            .have_wayland_display = env.WAYLAND_DISPLAY != null,
            .xdg_session_type = if (std.mem.eql(u8, session, "wayland"))
                .wayland
            else if (std.mem.eql(u8, session, "x11"))
                .x11
            else
                .other,
            .have_display = env.DISPLAY != null,
        };
    }
};

/// Shows message in a window, on a connection of its own, and returns once
/// the user closes it. It works whatever state the app's connection is in.
pub fn errorDialog(
    err: *ErrorDialogError,
    env: *const Environment,
    io: std.Io,
    message: []const u8,
) error{Error}!void {
    switch (env.*) {
        .x11 => |*e| try x11.errorDialog(err, e, io, message),
        .wayland => |*e| try wayland.errorDialog(err, e, io, message),
    }
}

pub const ErrorDialogError = union(enum) {
    connect: ConnectError,
    event: EventError,
    write_failed: std.Io.net.Stream.Writer.Error,
    read_failed: std.Io.net.Stream.Reader.Error,
    end_of_stream,
    /// The X server broke the protocol; x11 logs how.
    x11_protocol,
    /// x11 logs the message.
    x11_unexpected_message,
    x11_error: @import("x11").servermsg.Error,
    /// How many ids the X server gave, fewer than the dialog's 3.
    x11_ids: u32,
    /// Too big for a wl_shm buffer.
    wayland_size: WindowSize,
    wayland_memfd_create: std.os.linux.E,
    wayland_ftruncate: struct { size: u32, errno: std.os.linux.E },
    wayland_mmap: std.os.linux.E,

    pub fn format(err: *const ErrorDialogError, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (err.*) {
            .connect => |c| try writer.print("{f}", .{c}),
            .event => |*e| try writer.print("{f}", .{e}),
            .write_failed => |e| try writer.print(
                "writing to the display server failed with {t}",
                .{e},
            ),
            .read_failed => |e| try writer.print(
                "reading from the display server failed with {t}",
                .{e},
            ),
            .end_of_stream => try writer.writeAll("the display server closed the connection"),
            .x11_protocol => try writer.writeAll("the X server broke the protocol"),
            .x11_unexpected_message => try writer.writeAll("an unexpected X11 message"),
            .x11_error => |e| try writer.print("X11 error: {f}", .{e}),
            .x11_ids => |count| try writer.print(
                "the X server gave {d} ids, the error dialog needs 3",
                .{count},
            ),
            .wayland_size => |s| try writer.print(
                "a {d}x{d} dialog is too big for wl_shm",
                .{ s.width, s.height },
            ),
            .wayland_memfd_create => |e| try writer.print(
                "memfd_create failed, errno {d}",
                .{@backingInt(e)},
            ),
            .wayland_ftruncate => |t| try writer.print(
                "ftruncate of the memfd to {d} failed, errno {d}",
                .{ t.size, @backingInt(t.errno) },
            ),
            .wayland_mmap => |e| try writer.print(
                "mmap of the memfd failed, errno {d}",
                .{@backingInt(e)},
            ),
        }
    }
};

pub const PresentError = union(enum) {
    x11_no_shm,
    x11_no_present,

    pub fn format(err: PresentError, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (err) {
            .x11_no_shm => try writer.writeAll("the X server has no MIT-SHM 1.2, which presenting images needs"),
            .x11_no_present => try writer.writeAll("the X server has no Present extension, which presenting images needs"),
        }
    }
};

pub const EnvironError = union(enum) {
    no_x11_or_wayland,

    pub fn format(err: EnvironError, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (err) {
            .no_x11_or_wayland => try writer.writeAll(x11_or_wayland_error),
        }
    }
};

/// The environment variables the connection needs, for the display server
/// they pick.
pub const Environment = union(X11OrWayland) {
    wayland: wl.SockaddrEnv,
    x11: x11.Environment,
};

pub fn initEnviron(err: *EnvironError, environ: std.process.Environ) error{Error}!Environment {
    const wayland_display = environ.getPosix("WAYLAND_DISPLAY");
    const x11_display = environ.getPosix("DISPLAY");
    const which = x11OrWayland(.init(.{
        .WAYLAND_DISPLAY = wayland_display,
        .XDG_SESSION_TYPE = environ.getPosix("XDG_SESSION_TYPE"),
        .DISPLAY = x11_display,
    })) orelse {
        err.* = .no_x11_or_wayland;
        return error.Error;
    };
    return switch (which) {
        .wayland => .{ .wayland = .{
            .WAYLAND_DISPLAY = wayland_display,
            .XDG_RUNTIME_DIR = environ.getPosix("XDG_RUNTIME_DIR"),
        } },
        .x11 => .{ .x11 = .{
            .display = .{ .DISPLAY = x11_display },
            .auth = .init(environ),
        } },
    };
}

pub const ConnectError = union(enum) {
    wayland_address: wl.SockaddrError,
    wayland_connect: wl.ConnectError,
    wayland_setup: SetupError,
    x11_connect: @import("x11").draft.ConnectError,
    x11_setup: SetupError,

    pub const SetupError = error{
        ReadFailed,
        WriteFailed,
        EndOfStream,
        /// The display server broke the protocol during setup; it's logged.
        Protocol,
        /// The display server lacks something this library needs; it's
        /// logged.
        Unsupported,
    };

    pub fn format(err: ConnectError, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (err) {
            .wayland_address => |*a| try writer.print("{f}", .{a}),
            .wayland_connect => |e| try writer.print("Wayland connect failed with {t}", .{e}),
            .wayland_setup => |e| try writer.print("Wayland setup failed with {t}", .{e}),
            .x11_connect => |e| try writer.print("X11 connect failed with {t}", .{e}),
            .x11_setup => |e| try writer.print("X11 setup failed with {t}", .{e}),
        }
    }
};

const std = @import("std");
const wl = @import("wl");
const wayland = @import("wayland.zig");
const x11 = @import("x11.zig");
