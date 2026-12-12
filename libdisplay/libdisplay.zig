//! display's C API, include/display.h, over configure. Window ids are
//! any u32, and each display's mapping holds its per-window state, sized by
//! the app's window count. The pointer option picks one of two
//! configurations.

comptime {
    checkExports();
    checkKinds(std.meta.Tag(display.PointerAction), "DISPLAY_POINTER_");
    checkSame(c.DISPLAY_MAX_WINDOW_IMAGES, display.max_window_images, "DISPLAY_MAX_WINDOW_IMAGES");
    checkSame(
        c.DISPLAY_MAX_FORGOTTEN_FEEDBACKS,
        display.max_forgotten_feedbacks,
        "DISPLAY_MAX_FORGOTTEN_FEEDBACKS",
    );
    for (@typeInfo(display.Buttons).@"struct".field_names, 0..) |name, bit| {
        checkSame(@field(c, "DISPLAY_BUTTON_" ++ upper(name)), 1 << bit, "DISPLAY_BUTTON_" ++ upper(name));
    }
}

/// That libdisplay exports each function display.h declares, with
/// display.h's type.
fn checkExports() void {
    // the translation declares libc's macros too
    @setEvalBranchQuota(100_000);
    for (@typeInfo(c).@"struct".decl_names) |name| {
        if (!std.mem.startsWith(u8, name, "display_")) continue;
        const Declared = @TypeOf(@field(c, name));
        if (@typeInfo(Declared) != .@"fn") continue;
        if (!@hasDecl(@This(), name)) @compileError("libdisplay lacks " ++ name);
        const Exported = @TypeOf(@field(@This(), name));
        if (Exported != Declared) @compileError(std.fmt.comptimePrint(
            "libdisplay's {s} is {s}, but display.h declares {s}",
            .{ name, @typeName(Exported), @typeName(Declared) },
        ));
    }
}

/// That each of Kind's values is display.h's constant of the same name.
fn checkKinds(comptime Kind: type, comptime prefix: []const u8) void {
    for (std.meta.tags(Kind)) |tag| {
        const name = prefix ++ upper(@tagName(tag));
        if (!@hasDecl(c, name)) @compileError("display.h lacks " ++ name);
        checkSame(@field(c, name), @backingInt(tag), name);
    }
}

fn checkSame(
    comptime header: comptime_int,
    comptime zig: comptime_int,
    comptime what: []const u8,
) void {
    if (header != zig) @compileError(std.fmt.comptimePrint(
        "display.h has {d} for {s}, and display has {d}",
        .{ header, what, zig },
    ));
}

fn upper(comptime name: []const u8) []const u8 {
    var result: [name.len]u8 = undefined;
    for (name, &result) |char, *upper_char| upper_char.* = std.ascii.toUpper(char);
    const final = result;
    return &final;
}

/// Any window index: C sets the count at run time, and Display.window checks
/// it.
const WindowId = enum(u32) { _ };

const Plain = display.configure(.{ .WindowId = WindowId });
const Pointer = display.configure(.{ .WindowId = WindowId, .pointer = true });

const Connection = union(enum) {
    plain: Plain.Connection,
    pointer: Pointer.Connection,
};

const Display = struct {
    /// Without the signal handlers that std.Io.Threaded.init installs, which
    /// are the app's to set.
    threaded: std.Io.Threaded,
    /// Points into the app's envp.
    environment: display.Environment,
    /// Whether .ready came, which display_x11 needs.
    ready: bool,
    read_buffer: [display.read_buffer_size]u8,
    write_buffer: [display.write_buffer_size]u8,
    stream_reader: std.Io.net.Stream.Reader,
    stream_writer: std.Io.net.Stream.Writer,
    connection: Connection,
    /// All of the display's memory: this struct, then the connection's
    /// storage.
    mapping: []align(std.heap.page_size_min) u8,

    fn window(d: *const Display, index: u32) WindowId {
        const count = switch (d.connection) {
            inline else => |*connection| switch (connection.*) {
                inline else => |*backend| backend.windows.len,
            },
        };
        if (index >= count) misuse(
            "window {d}, but the configuration has {d} windows",
            .{ index, count },
        );
        return @fromBackingInt(index);
    }
};

fn misuse(comptime format: []const u8, args: anytype) noreturn {
    if (std.debug.runtime_safety) {
        std.debug.panic("API misuse: " ++ format, args);
    } else unreachable;
}

fn fromC(d: ?*c.struct_display) *Display {
    return @ptrCast(@alignCast(d orelse misuse("a NULL display", .{})));
}

fn fromConstC(d: ?*const c.struct_display) *const Display {
    return @ptrCast(@alignCast(d orelse misuse("a NULL display", .{})));
}

fn out(comptime T: type, pointer: [*c]T) *T {
    return @as(?*T, pointer) orelse misuse("a NULL {s}", .{@typeName(T)});
}

fn in(comptime T: type, pointer: [*c]const T) *const T {
    return @as(?*const T, pointer) orelse misuse("a NULL {s}", .{@typeName(T)});
}

/// Formats into message, NUL-terminated, cut short with "..." if it doesn't
/// fit.
fn formatMessage(
    message: *[c.DISPLAY_ERROR_MESSAGE_SIZE]u8,
    comptime format: []const u8,
    args: anytype,
) void {
    var writer: std.Io.Writer = .fixed(message[0 .. message.len - 1]);
    writer.print(format, args) catch @memcpy(message[message.len - 4 ..][0..3], "...");
    message[writer.end] = 0;
}

fn environFromC(envp: [*c]const [*c]u8) std.process.Environ {
    if (envp == null) misuse("a NULL envp", .{});
    const entries: [*:null]const ?[*:0]const u8 = @ptrCast(envp);
    return .{ .block = .{ .slice = std.mem.span(entries) } };
}

pub export fn display_connect(
    c_config: [*c]const c.struct_display_config,
    envp: [*c]const [*c]u8,
    c_err: [*c]c.struct_display_connect_error,
) ?*c.struct_display {
    const config = in(c.struct_display_config, c_config);
    const err = out(c.struct_display_connect_error, c_err);
    const environment = blk: {
        var environ_err: display.EnvironError = undefined;
        break :blk display.initEnviron(&environ_err, environFromC(envp)) catch {
            formatMessage(&err.message, "{f}", .{environ_err});
            return null;
        };
    };
    const d = if (config.pointer)
        connect(.pointer, err, &environment, config.window_count)
    else
        connect(.plain, err, &environment, config.window_count);
    return @ptrCast(d);
}

fn connect(
    comptime variant: std.meta.Tag(Connection),
    err: *c.struct_display_connect_error,
    environment: *const display.Environment,
    window_count: u32,
) ?*Display {
    const Configured = @FieldType(Connection, @tagName(variant));
    switch (environment.*) {
        inline else => |_, backend| {
            const Backend = @FieldType(Configured, @tagName(backend));
            const fields = @typeInfo(Backend.Storage).@"struct".field_names;
            var reserver: Reserver = .{ .size = @sizeOf(Display) };
            var offsets: [fields.len]usize = undefined;
            inline for (fields, &offsets) |name, *offset| offset.* = reserver.reserve(
                @typeInfo(@FieldType(Backend.Storage, name)).pointer.child,
                Backend.storageCount(window_count, @field(Backend.StorageField, name)),
            );
            const size = std.mem.alignForward(usize, reserver.size, std.heap.page_size_min);
            const rc = std.os.linux.mmap(
                null,
                size,
                .{ .READ = true, .WRITE = true },
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
                -1,
                0,
            );
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => {},
                else => |e| {
                    formatMessage(
                        &err.message,
                        "mmap of {d} bytes for a display of {d} windows failed, errno {d}",
                        .{ size, window_count, @backingInt(e) },
                    );
                    return null;
                },
            }
            const mapping = @as([*]align(std.heap.page_size_min) u8, @ptrFromInt(rc))[0..size];
            var storage: Backend.Storage = undefined;
            inline for (fields, offsets) |name, offset| {
                const Element = @typeInfo(@FieldType(Backend.Storage, name)).pointer.child;
                const count = Backend.storageCount(window_count, @field(Backend.StorageField, name));
                @field(storage, name) = @as([*]Element, @ptrCast(@alignCast(mapping[offset..].ptr)))[0..count];
            }
            const d: *Display = @ptrCast(mapping.ptr);
            d.threaded = .init_single_threaded;
            d.environment = environment.*;
            d.ready = false;
            d.stream_reader = display.initReader(&d.read_buffer);
            d.stream_writer = display.initWriter(&d.write_buffer);
            d.mapping = mapping;
            var connect_err: display.ConnectError = undefined;
            const connection = Backend.connect(
                &connect_err,
                &@field(d.environment, @tagName(backend)),
                d.threaded.io(),
                &d.stream_reader,
                &d.stream_writer,
                storage,
            ) catch {
                formatMessage(&err.message, "{f}", .{connect_err});
                unmap(d);
                return null;
            };
            d.connection = @unionInit(
                Connection,
                @tagName(variant),
                @unionInit(Configured, @tagName(backend), connection),
            );
            return d;
        },
    }
}

/// Room for each part of a mapping, in order.
const Reserver = struct {
    size: usize,

    fn reserve(reserver: *Reserver, comptime T: type, count: usize) usize {
        const offset = std.mem.alignForward(usize, reserver.size, @alignOf(T));
        reserver.size = offset + @sizeOf(T) * count;
        return offset;
    }
};

fn unmap(d: *Display) void {
    const mapping = d.mapping;
    switch (std.os.linux.errno(std.os.linux.munmap(mapping.ptr, mapping.len))) {
        .SUCCESS => {},
        else => |e| std.debug.panic("munmap of the display failed, errno {d}", .{@backingInt(e)}),
    }
}

pub export fn display_close(c_display: ?*c.struct_display) void {
    const d = fromC(c_display);
    switch (d.connection) {
        inline else => |*connection| connection.close(),
    }
    unmap(d);
}

pub export fn display_socket(c_display: ?*const c.struct_display) c_int {
    return switch (fromConstC(c_display).connection) {
        inline else => |*connection| connection.socket().handle,
    };
}

fn writeFailed(d: *const Display, c_err: [*c]c.struct_display_write_error) bool {
    const err = out(c.struct_display_write_error, c_err);
    switch (d.connection) {
        inline else => |*connection| if (connection.writeSawClose()) {
            err.kind = c.DISPLAY_WRITE_CLOSED;
            formatMessage(&err.message, "the display server closed the connection", .{});
        } else {
            err.kind = c.DISPLAY_WRITE_OTHER;
            formatMessage(
                &err.message,
                "writing to the display server failed with {t}",
                .{connection.writeError()},
            );
        },
    }
    return false;
}

pub export fn display_flush(
    c_display: ?*c.struct_display,
    c_err: [*c]c.struct_display_write_error,
) bool {
    const d = fromC(c_display);
    switch (d.connection) {
        inline else => |*connection| connection.flush() catch return writeFailed(d, c_err),
    }
    return true;
}

pub export fn display_fill_more(
    c_display: ?*c.struct_display,
    c_err: [*c]c.struct_display_read_error,
) bool {
    const d = fromC(c_display);
    switch (d.connection) {
        inline else => |*connection| connection.fillMore() catch |e| {
            const err = out(c.struct_display_read_error, c_err);
            switch (e) {
                error.EndOfStream => {
                    err.kind = c.DISPLAY_READ_CLOSED;
                    formatMessage(&err.message, "the display server closed the connection", .{});
                },
                error.ReadFailed => {
                    err.kind = c.DISPLAY_READ_OTHER;
                    formatMessage(
                        &err.message,
                        "reading from the display server failed with {t}",
                        .{connection.streamReader().err.?},
                    );
                },
            }
            return false;
        },
    }
    return true;
}

pub export fn display_handle_buffered_events(
    c_display: ?*c.struct_display,
    c_err: [*c]c.struct_display_event_error,
    has_event: [*c]bool,
    c_event: [*c]c.struct_display_event,
) bool {
    const d = fromC(c_display);
    switch (d.connection) {
        inline else => |*connection, variant| {
            const Configured = switch (variant) {
                .plain => Plain,
                .pointer => Pointer,
            };
            var err: display.EventError = undefined;
            const event = connection.handleBufferedEvents(&err) catch {
                formatMessage(&out(c.struct_display_event_error, c_err).message, "{f}", .{&err});
                return false;
            } orelse {
                out(bool, has_event).* = false;
                return true;
            };
            if (event == .ready) d.ready = true;
            eventToC(Configured.Event, &event, out(c.struct_display_event, c_event));
            out(bool, has_event).* = true;
            return true;
        },
    }
}

fn eventToC(comptime Event: type, event: *const Event, result: *c.struct_display_event) void {
    switch (event.*) {
        .dmabuf_modifier => |modifier| {
            result.kind = c.DISPLAY_EVENT_DMABUF_MODIFIER;
            result.unnamed_0.dmabuf_modifier = modifier;
        },
        .dmabuf_main_device => |device| {
            result.kind = c.DISPLAY_EVENT_DMABUF_MAIN_DEVICE;
            result.unnamed_0.dmabuf_main_device = device;
        },
        .explicit_sync => result.kind = c.DISPLAY_EVENT_EXPLICIT_SYNC,
        .ready => result.kind = c.DISPLAY_EVENT_READY,
        .created => |*created| {
            result.kind = c.DISPLAY_EVENT_CREATED;
            result.unnamed_0.created = .{
                .window = @backingInt(created.window),
                .handle = switch (created.handle) {
                    inline else => |handle| handle,
                },
                .width = created.size.width,
                .height = created.size.height,
                .scale = created.scale,
            };
        },
        .resize => |*resize| {
            result.kind = c.DISPLAY_EVENT_RESIZE;
            result.unnamed_0.resize = .{
                .window = @backingInt(resize.window),
                .width = resize.size.width,
                .height = resize.size.height,
            };
        },
        .shown => |window| {
            result.kind = c.DISPLAY_EVENT_SHOWN;
            result.unnamed_0.shown = @backingInt(window);
        },
        .buffer_released => |*released| {
            result.kind = c.DISPLAY_EVENT_BUFFER_RELEASED;
            result.unnamed_0.buffer_released = .{
                .window = @backingInt(released.window),
                .index = released.index,
            };
        },
        .window_buffers => |*new| {
            result.kind = c.DISPLAY_EVENT_WINDOW_BUFFERS;
            result.unnamed_0.window_buffers.window = @backingInt(new.window);
            buffersToC(&new.buffers, &result.unnamed_0.window_buffers.buffers);
        },
        .close => |window| {
            result.kind = c.DISPLAY_EVENT_CLOSE;
            result.unnamed_0.close = @backingInt(window);
        },
        .destroyed => |window| {
            result.kind = c.DISPLAY_EVENT_DESTROYED;
            result.unnamed_0.destroyed = @backingInt(window);
        },
        .x11_error => |*e| {
            result.kind = c.DISPLAY_EVENT_X11_ERROR;
            formatMessage(&result.unnamed_0.x11_error.message, "{f}", .{e});
        },
        .pointer => |*pointer| {
            result.kind = c.DISPLAY_EVENT_POINTER;
            result.unnamed_0.pointer = .{
                .window = @backingInt(pointer.window),
                .x = pointer.x,
                .y = pointer.y,
                .buttons = @as(u3, @bitCast(pointer.buttons)),
                .action = @backingInt(std.meta.activeTag(pointer.action)),
                .button = switch (pointer.action) {
                    .press, .release => |button| @backingInt(button),
                    .motion, .scroll => 0,
                },
                .scroll_x = switch (pointer.action) {
                    .scroll => |scroll| scroll.x,
                    .motion, .press, .release => 0,
                },
                .scroll_y = switch (pointer.action) {
                    .scroll => |scroll| scroll.y,
                    .motion, .press, .release => 0,
                },
            };
        },
        // a C app sends no X11 requests or presents of its own
        .x11_reply, .x11_pixmap_idle => unreachable,
    }
}

fn buffersToC(buffers: *const display.WindowBuffers, result: *c.struct_display_window_buffers) void {
    result.* = .{
        .count = @intCast(buffers.ids.len),
        .explicit_sync = buffers.explicit_sync != null,
    };
    @memcpy(result.ids[0..buffers.ids.len], buffers.ids);
    if (buffers.explicit_sync) |*sync| {
        result.syncobj_surface = sync.surface;
        @memcpy(result.syncobj_timelines[0..sync.timelines.len], sync.timelines);
    }
}

pub export fn display_write_create_window(
    c_display: ?*c.struct_display,
    c_err: [*c]c.struct_display_write_error,
    window: u32,
    width: u16,
    height: u16,
) bool {
    const d = fromC(c_display);
    const id = d.window(window);
    switch (d.connection) {
        inline else => |*connection| connection.writeCreateWindow(id, .{
            .width = width,
            .height = height,
        }) catch return writeFailed(d, c_err),
    }
    return true;
}

pub export fn display_write_show_window(
    c_display: ?*c.struct_display,
    c_err: [*c]c.struct_display_write_error,
    window: u32,
) bool {
    const d = fromC(c_display);
    const id = d.window(window);
    switch (d.connection) {
        inline else => |*connection| connection.writeShowWindow(id) catch
            return writeFailed(d, c_err),
    }
    return true;
}

pub export fn display_write_set_title(
    c_display: ?*c.struct_display,
    c_err: [*c]c.struct_display_write_error,
    window: u32,
    title: [*c]const u8,
) bool {
    const d = fromC(c_display);
    const id = d.window(window);
    const title_z = @as(?[*:0]const u8, title) orelse misuse("a NULL title", .{});
    switch (d.connection) {
        inline else => |*connection| connection.writeSetTitle(id, std.mem.span(title_z)) catch
            return writeFailed(d, c_err),
    }
    return true;
}

pub export fn display_check_present(
    c_display: ?*const c.struct_display,
    c_err: [*c]c.struct_display_present_error,
) bool {
    const d = fromConstC(c_display);
    var err: display.PresentError = undefined;
    switch (d.connection) {
        inline else => |*connection| connection.checkPresent(&err) catch {
            formatMessage(&out(c.struct_display_present_error, c_err).message, "{f}", .{err});
            return false;
        },
    }
    return true;
}

pub export fn display_write_window_buffers(
    c_display: ?*c.struct_display,
    c_err: [*c]c.struct_display_write_error,
    window: u32,
    c_images: [*c]const c.struct_display_window_images,
    has_buffers: [*c]bool,
    c_buffers: [*c]c.struct_display_window_buffers,
) bool {
    const d = fromC(c_display);
    const id = d.window(window);
    const images = in(c.struct_display_window_images, c_images);
    if (images.count == 0 or images.count > display.max_window_images) misuse(
        "window images with a count of {d}",
        .{images.count},
    );
    const count = images.count;
    const memory = &images.unnamed_0;
    const window_images: display.WindowImages = .{
        .width = images.width,
        .height = images.height,
        .memory = switch (images.memory) {
            c.DISPLAY_WINDOW_IMAGES_SHM => .{ .shm = .{
                .memfd = memory.shm.memfd,
                .size = memory.shm.size,
                .stride = memory.shm.stride,
                .offsets = memory.shm.offsets[0..count],
            } },
            c.DISPLAY_WINDOW_IMAGES_DMABUF => .{ .dmabuf = .{
                .fds = memory.dmabuf.fds[0..count],
                .modifiers = memory.dmabuf.modifiers[0..count],
                .offsets = memory.dmabuf.offsets[0..count],
                .strides = memory.dmabuf.strides[0..count],
                .timelines = if (memory.dmabuf.timelines[0] == -1)
                    &.{}
                else
                    memory.dmabuf.timelines[0..count],
            } },
            else => misuse("window images with memory {d}", .{images.memory}),
        },
    };
    switch (d.connection) {
        inline else => |*connection| {
            const buffers = connection.writeWindowBuffers(id, window_images) catch
                return writeFailed(d, c_err);
            out(bool, has_buffers).* = buffers != null;
            if (buffers) |*new| buffersToC(new, out(c.struct_display_window_buffers, c_buffers));
        },
    }
    return true;
}

pub export fn display_write_presentation_feedback(
    c_display: ?*c.struct_display,
    c_err: [*c]c.struct_display_write_error,
    window: u32,
) bool {
    const d = fromC(c_display);
    const id = d.window(window);
    switch (d.connection) {
        inline else => |*connection| connection.writePresentationFeedback(id) catch
            return writeFailed(d, c_err),
    }
    return true;
}

pub export fn display_write_present(
    c_display: ?*c.struct_display,
    c_err: [*c]c.struct_display_write_error,
    window: u32,
    index: u32,
) bool {
    const d = fromC(c_display);
    const id = d.window(window);
    switch (d.connection) {
        inline else => |*connection| connection.writePresent(id, index) catch
            return writeFailed(d, c_err),
    }
    return true;
}

pub export fn display_forget_renderer(c_display: ?*c.struct_display, window: u32) bool {
    const d = fromC(c_display);
    const id = d.window(window);
    switch (d.connection) {
        inline else => |*connection| connection.forgetRenderer(id) catch |e| switch (e) {
            error.ForgottenFeedbacksFull => return false,
        },
    }
    return true;
}

pub export fn display_x11(
    c_display: ?*const c.struct_display,
    c_x11: [*c]c.struct_display_x11,
) bool {
    const d = fromConstC(c_display);
    switch (d.connection) {
        inline else => |*connection| switch (connection.*) {
            .wayland => return false,
            .x11 => |*x11| {
                if (!d.ready) misuse("display_x11 before DISPLAY_EVENT_READY", .{});
                out(c.struct_display_x11, c_x11).* = .{
                    .depth = x11.depth,
                    .root = @backingInt(x11.root),
                    .has_shm = x11.shm != null,
                    .shm_opcode = if (x11.shm) |shm| shm.opcode_base else 0,
                    .shm_event_base = if (x11.shm) |shm| shm.event_base else 0,
                    .has_present = x11.present != null,
                    .present_opcode = if (x11.present) |present| present.opcode_base else 0,
                    .has_dri3 = x11.dri3 != null,
                    .dri3_opcode = if (x11.dri3) |dri3| dri3.extension.opcode_base else 0,
                    .dri3_modifiers = if (x11.dri3) |dri3| dri3.modifiers else false,
                };
                return true;
            },
        },
    }
}

pub export fn display_connect_renderer(
    c_display: ?*c.struct_display,
    c_err: [*c]c.struct_display_connect_error,
    c_renderer: [*c]c.struct_display_renderer,
) bool {
    const d = fromC(c_display);
    switch (d.connection) {
        inline else => |*connection| switch (connection.*) {
            .wayland => misuse("display_connect_renderer on Wayland", .{}),
            .x11 => |*x11| {
                var err: display.ConnectError = undefined;
                const renderer = x11.connectRenderer(&err, &d.environment.x11) catch {
                    formatMessage(
                        &out(c.struct_display_connect_error, c_err).message,
                        "{f}",
                        .{err},
                    );
                    return false;
                };
                out(c.struct_display_renderer, c_renderer).* = .{
                    .socket = renderer.socket,
                    .resource_id_base = renderer.resource_id_base,
                    .resource_id_mask = renderer.resource_id_mask,
                    .present_serial_base = renderer.present_serial_base,
                };
                return true;
            },
        },
    }
}

pub export fn display_error_dialog(
    envp: [*c]const [*c]u8,
    message: [*c]const u8,
    c_err: [*c]c.struct_display_error_dialog_error,
) bool {
    const err = out(c.struct_display_error_dialog_error, c_err);
    const message_z = @as(?[*:0]const u8, message) orelse misuse("a NULL message", .{});
    const environment = blk: {
        var environ_err: display.EnvironError = undefined;
        break :blk display.initEnviron(&environ_err, environFromC(envp)) catch {
            formatMessage(&err.message, "{f}", .{environ_err});
            return false;
        };
    };
    var threaded: std.Io.Threaded = .init_single_threaded;
    var dialog_err: display.ErrorDialogError = undefined;
    display.errorDialog(&dialog_err, &environment, threaded.io(), std.mem.span(message_z)) catch {
        formatMessage(&err.message, "{f}", .{&dialog_err});
        return false;
    };
    return true;
}

const std = @import("std");
const c = @import("display_h");
const display = @import("display");
