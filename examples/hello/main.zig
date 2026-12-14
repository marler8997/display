//! Opens a window whose color changes every second, and exits when the user
//! closes it. The loop waits on the display socket and a timeout together,
//! as an app with its own work to wait for would.

const std = @import("std");
const linux = std.os.linux;
const display = @import("display").configure(.{ .WindowId = enum { main } });

const image_count = 2;
const limits: @import("display").Limits = .{ .max_window_images = image_count, .max_forgotten_feedbacks = 0 };
const colors = [_]u32{ 0x2e3440, 0x5e81ac, 0xa3be8c, 0xd08770 };

pub fn main(init: std.process.Init.Minimal) !void {
    var threaded: std.Io.Threaded = .init(.failing, .{ .argv0 = .init(init.args), .environ = init.environ });
    defer threaded.deinit();
    const io = threaded.io();

    const env = env: {
        var err: display.EnvironError = undefined;
        break :env display.initEnviron(&err, init.environ) catch errExit("{f}", .{err});
    };

    var read_buffer: [display.read_buffer_size]u8 = undefined;
    var write_buffer: [display.write_buffer_size]u8 = undefined;
    var stream_reader = display.initReader(&read_buffer);
    var stream_writer = display.initWriter(&write_buffer);
    var storage: display.Storage(limits) = undefined;
    var connection = connection: {
        var err: display.ConnectError = undefined;
        break :connection display.connect(&err, &env, io, &stream_reader, &stream_writer, limits, &storage, .{}) catch
            errExit("{f}", .{err});
    };
    defer connection.close();

    var frames: Frames = .{ .memfd = try checkErrno(linux.memfd_create("hello", 0), "memfd_create") };
    var color_index: usize = 0;
    var next_change = nowMillis() + 1000;

    while (true) {
        while (nextEvent(&connection)) |event| switch (event) {
            .ready => {
                var err: display.PresentError = undefined;
                connection.checkPresent(&err) catch errExit("{f}", .{err});
                try connection.writeCreateWindow(.main, .{ .width = 640, .height = 480 });
                try connection.writeSetTitle(.main, "hello");
                try connection.writeShowWindow(.main);
            },
            .created => |created| try frames.resize(&connection, created.size),
            .resize => |resize| try frames.resize(&connection, resize.size),
            .window_buffers => frames.ready = true,
            .buffer_released => |released| frames.busy[released.index] = false,
            .shown => {
                frames.in_flight = false;
                if (frames.next_size) |size| try frames.resize(&connection, size);
            },
            .close => return,
            .x11_error => |x11_error| errExit("X11 error {any}", .{x11_error}),
            else => {},
        };

        const now = nowMillis();
        if (now >= next_change) {
            color_index = (color_index + 1) % colors.len;
            next_change = now + 1000;
            frames.dirty = true;
        }
        if (frames.dirty) try frames.present(&connection, colors[color_index]);

        try connection.flush();
        var fds = [_]std.posix.pollfd{.{ .fd = connection.socket().handle, .events = std.posix.POLL.IN, .revents = 0 }};
        const timeout: i32 = @intCast(@max(0, next_change - nowMillis()));
        if (try std.posix.poll(&fds, timeout) != 0) try connection.fillMore();
    }
}

/// The window's two images, in one memfd that grows with the window.
const Frames = struct {
    memfd: linux.fd_t,
    memfd_size: u32 = 0,
    memory: []align(std.heap.page_size_min) u8 = &.{},
    size: display.WindowSize = .{ .width = 0, .height = 0 },
    /// A resize that waits for the frame in flight.
    next_size: ?display.WindowSize = null,
    /// On Wayland, false while the old buffers' ids wait to be deleted.
    ready: bool = false,
    in_flight: bool = false,
    busy: [image_count]bool = @splat(false),
    dirty: bool = false,
    /// writeWindowBuffers can read them after it returns.
    offsets: [image_count]u32 = undefined,

    fn imageSize(frames: *const Frames) u32 {
        return @as(u32, frames.size.width) * frames.size.height * 4;
    }

    fn resize(frames: *Frames, connection: *display.Connection, size: display.WindowSize) !void {
        if (frames.in_flight) {
            frames.next_size = size;
            return;
        }
        frames.next_size = null;
        frames.size = size;
        const needed = frames.imageSize() * image_count;
        // the display server maps the memfd, and reads past a shrunk end
        // would kill it with SIGBUS, so the memfd only grows
        if (needed > frames.memfd_size) {
            if (frames.memory.len != 0) std.posix.munmap(frames.memory);
            _ = try checkErrno(linux.ftruncate(frames.memfd, needed), "ftruncate");
            frames.memfd_size = needed;
            frames.memory = try std.posix.mmap(null, needed, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, frames.memfd, 0);
        }
        for (&frames.offsets, 0..) |*offset, index| offset.* = @intCast(index * frames.imageSize());
        const buffers = try connection.writeWindowBuffers(.main, .{
            .width = size.width,
            .height = size.height,
            .memory = .{ .shm = .{
                .memfd = frames.memfd,
                .size = frames.memfd_size,
                .stride = @as(u32, size.width) * 4,
                .offsets = &frames.offsets,
            } },
        });
        frames.ready = buffers != null;
        frames.busy = @splat(false);
        frames.dirty = true;
    }

    fn present(frames: *Frames, connection: *display.Connection, color: u32) !void {
        if (!frames.ready or frames.in_flight) return;
        const index = std.mem.indexOfScalar(bool, &frames.busy, false) orelse return;
        const start = index * frames.imageSize();
        const pixels: []u32 = @ptrCast(@alignCast(frames.memory[start..][0..frames.imageSize()]));
        @memset(pixels, color);
        try connection.writePresentationFeedback(.main);
        try connection.writePresent(.main, @intCast(index));
        frames.busy[index] = true;
        frames.in_flight = true;
        frames.dirty = false;
    }
};

fn nextEvent(connection: *display.Connection) ?display.Event {
    var err: display.EventError = undefined;
    return connection.handleBufferedEvents(&err) catch errExit("{f}", .{err});
}

fn nowMillis() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, std.time.ns_per_ms);
}

fn checkErrno(rc: usize, comptime what: []const u8) !linux.fd_t {
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        else => |e| errExit(what ++ " failed: {t}", .{e}),
    };
}

fn errExit(comptime format: []const u8, args: anytype) noreturn {
    std.log.err(format, args);
    std.process.exit(1);
}
