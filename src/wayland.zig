//! The connection to a Wayland compositor, through wayland-zig.

/// Error: the EventError says why.
const Errors = error{ Error, WriteFailed, ReadFailed, EndOfStream, Protocol };

pub fn Connection(comptime config: display.Config) type {
    return struct {
        io: std.Io,
        stream: std.Io.net.Stream,
        /// The app's, so they stay put when the connection moves.
        stream_reader: *std.Io.net.Stream.Reader,
        stream_writer: *std.Io.net.Stream.Writer,
        id_next: u32,
        /// Room for every object the connection can have, so every deleted
        /// id is reused.
        id_recycle_stack: []wl.object,
        id_recycle_count: u32,
        registry: wl.object,
        /// Set until the compositor answers the sync connect writes, then
        /// the one after the binds, which .ready waits for.
        sync_callback: wl.object,
        bound: bool,
        /// The globals' registry names, from before the sync's answer.
        compositor_name: ?u32,
        xdg_wm_base_name: ?u32,
        shm_name: ?u32,
        presentation_name: ?u32,
        linux_dmabuf_name: ?u32,
        linux_dmabuf_version: u32,
        syncobj_manager_name: ?u32,
        compositor: wl.object,
        xdg_wm_base: wl.object,
        shm: wl.object,
        /// Null if the compositor has none, as KWin 5 doesn't; frame callbacks
        /// stand in for its feedback.
        presentation: wl.object,
        /// Null if the compositor takes no dma-bufs.
        linux_dmabuf: wl.object,
        /// linux_dmabuf again, at version 4, for its default feedback, which
        /// says the compositor's GPU. 4 sends the modifiers through an fd,
        /// which the reader can't take, so linux_dmabuf stays at 3. Null
        /// before version 4.
        feedback_linux_dmabuf: wl.object,
        feedback: wl.object,
        /// Null if the compositor has no linux-drm-syncobj-v1, or takes no
        /// dma-bufs.
        syncobj_manager: wl.object,
        windows: []?Window,
        /// Objects the app destroyed whose ids the compositor hasn't deleted
        /// yet. A buffer among them can still be sent a release made before
        /// the destroy.
        destroyed: []Destroyed,
        destroyed_count: u32,

        const Self = @This();

        /// The objects the connection can have at once: the display, registry,
        /// two sync callbacks (the second is made before the first one's id is
        /// deleted), compositor, xdg_wm_base, shm, presentation, linux_dmabuf
        /// twice and its feedback, the syncobj manager, then each window's
        /// surface, xdg_surface and xdg_toplevel, two feedbacks (the next
        /// frame's can be made before the last one's id is deleted), two
        /// delete syncs (likewise), its stale sync, the pool of its shm
        /// buffers, two sets of buffers and of their timelines (the old ones
        /// until their ids are deleted), its syncobj surface, one set of the
        /// dma-buf params that make the buffers, and the forgotten feedbacks.
        /// New buffers wait for every old object's id to be deleted, so the
        /// old pool, params and syncobj surface are gone before new ones are
        /// made.
        fn objectCount(window_count: usize) usize {
            return 12 + window_count *
                (3 + 2 + 2 + 1 + 1 + 1 + 5 * display.max_window_images + display.max_forgotten_feedbacks);
        }

        /// Room for the connection's per-window state, each slice
        /// storageCount long. The app's, so it stays put when the connection
        /// moves.
        pub const Storage = struct {
            windows: []?Window,
            id_recycle_stack: []wl.object,
            destroyed: []Destroyed,
        };
        pub const StorageField = std.meta.FieldEnum(Storage);

        pub fn storageCount(window_count: usize, field: StorageField) usize {
            return switch (field) {
                .windows => window_count,
                .id_recycle_stack, .destroyed => objectCount(window_count),
            };
        }

        pub fn Arrays(comptime window_count: usize) type {
            return struct {
                windows: [window_count]?Window,
                id_recycle_stack: [objectCount(window_count)]wl.object,
                destroyed: [objectCount(window_count)]Destroyed,

                pub fn storage(arrays: *@This()) Storage {
                    return .{
                        .windows = &arrays.windows,
                        .id_recycle_stack = &arrays.id_recycle_stack,
                        .destroyed = &arrays.destroyed,
                    };
                }
            };
        }

        pub const Destroyed = struct { object: wl.object, window: config.WindowId };

        pub const Window = struct {
            surface: wl.object,
            xdg_surface: wl.object,
            xdg_toplevel: wl.object,
            /// The size last reported to the app, or asked for until the
            /// first configure.
            size: display.WindowSize,
            /// The size from the toplevel's configure, applied by the
            /// xdg_surface's configure that follows.
            next_size: display.WindowSize,
            configured: bool,
            /// The window's buffers. A dma-buf image's is the compositor's own
            /// id, .null until it makes the buffer, and for good if it fails.
            buffers: [display.max_window_images]wl.object,
            buffer_count: u8,
            /// Each dma-buf image's params, until the compositor answers them
            /// with its buffer or a failure, .null after. Until every one is
            /// answered, new images wait in replacement.
            params: [display.max_window_images]wl.object,
            /// Whether the renderer gets the answered buffers, in a
            /// .window_buffers or .window_buffers_refused, which
            /// forgetRenderer cancels.
            give_buffers: bool,
            /// The compositor's ids of dma-buf buffers the window destroyed,
            /// whose events can come until stale_sync's done.
            stale_buffers: [display.max_window_images]wl.object,
            stale_sync: wl.object,
            /// Null unless the buffers came from images with timelines, then
            /// the surface's wp_linux_drm_syncobj_surface_v1, with each
            /// buffer's timeline in timelines.
            syncobj_surface: wl.object,
            timelines: [display.max_window_images]wl.object,
            buffer_size: display.WindowSize,
            /// Objects of the window's old buffers whose ids aren't deleted
            /// yet. Until they are, new images wait in replacement, so a
            /// window never has more than two sets of buffers.
            deleting: u8,
            replacement: ?display.WindowImages,
            /// The compositor queues delete_id events until it sends another
            /// event, so a sync's done brings the ones replacement waits for.
            delete_sync: wl.object,
            /// The frame in flight's presentation feedback, or frame callback.
            feedback: wl.object,
            /// Feedbacks forgetRenderer took from feedback, whose answers are
            /// ignored until their ids are deleted, .null when free.
            forgotten: [display.max_forgotten_feedbacks]wl.object,
        };

        /// Connects with blocking IO through io, and writes the requests for
        /// the globals, which handleBufferedEvents binds before .ready.
        pub fn connect(
            err: *display.ConnectError,
            env: *const wl.SockaddrEnv,
            io: std.Io,
            stream_reader: *std.Io.net.Stream.Reader,
            stream_writer: *std.Io.net.Stream.Writer,
            storage: Storage,
        ) error{Error}!Self {
            inline for (@typeInfo(Storage).@"struct".field_names) |name| {
                const count = storageCount(storage.windows.len, @field(StorageField, name));
                if (@field(storage, name).len != count) std.debug.panic(
                    "storage for {d} windows has {d} " ++ name ++ ", not {d}",
                    .{ storage.windows.len, @field(storage, name).len, count },
                );
            }
            const addr = blk: {
                var addr_err: wl.SockaddrError = undefined;
                break :blk wl.getSockaddr(env.*, &addr_err) catch {
                    err.* = .{ .wayland_address = addr_err };
                    return error.Error;
                };
            };
            const stream = wl.connect(io, &addr) catch |e| {
                err.* = .{ .wayland_connect = e };
                return error.Error;
            };
            errdefer wl.disconnect(io, stream);
            stream_reader.* = stream.reader(io, stream_reader.interface.buffer);
            stream_writer.* = stream.writer(io, stream_writer.interface.buffer);
            var c: Self = .{
                .io = io,
                .stream = stream,
                .stream_reader = stream_reader,
                .stream_writer = stream_writer,
                .id_next = @backingInt(wl.object.display) + 1,
                .id_recycle_stack = storage.id_recycle_stack,
                .id_recycle_count = 0,
                .registry = .null,
                .sync_callback = .null,
                .bound = false,
                .compositor_name = null,
                .xdg_wm_base_name = null,
                .shm_name = null,
                .presentation_name = null,
                .linux_dmabuf_name = null,
                .linux_dmabuf_version = 0,
                .syncobj_manager_name = null,
                .compositor = .null,
                .xdg_wm_base = .null,
                .shm = .null,
                .presentation = .null,
                .linux_dmabuf = .null,
                .feedback_linux_dmabuf = .null,
                .feedback = .null,
                .syncobj_manager = .null,
                .windows = storage.windows,
                .destroyed = storage.destroyed,
                .destroyed_count = 0,
            };
            @memset(c.windows, null);
            c.writeSetup(&c.stream_writer.interface) catch |e| {
                err.* = .{ .wayland_setup = e };
                return error.Error;
            };
            return c;
        }

        fn writeSetup(c: *Self, writer: *std.Io.Writer) error{WriteFailed}!void {
            c.registry = c.newId();
            try wl.display.get_registry(writer, .display, c.registry);
            c.sync_callback = c.newId();
            try wl.display.sync(writer, .display, c.sync_callback);
            try writer.flush();
        }

        /// Binds version 1, which sends only the events this library handles.
        fn bind(
            c: *Self,
            err: *display.EventError,
            writer: *std.Io.Writer,
            interface: []const u8,
            name: ?u32,
        ) Errors!wl.object {
            const global = name orelse {
                err.* = .{ .wayland_missing_global = interface };
                return error.Error;
            };
            const id = c.newId();
            try wl.registry.bind(writer, c.registry, global, interface, 1, id);
            return id;
        }

        pub fn close(c: *const Self) void {
            wl.disconnect(c.io, c.stream);
        }

        pub fn writeCreateWindow(
            c: *Self,
            id: config.WindowId,
            size: display.WindowSize,
        ) error{WriteFailed}!void {
            if (c.compositor == .null) std.debug.panic("writeCreateWindow before .ready", .{});
            if (c.windows[@backingInt(id)] != null) std.debug.panic(
                "writeCreateWindow of window {d}, which is created",
                .{@backingInt(id)},
            );
            const writer = &c.stream_writer.interface;
            const window: Window = .{
                .surface = c.newId(),
                .xdg_surface = c.newId(),
                .xdg_toplevel = c.newId(),
                .size = size,
                .next_size = size,
                .configured = false,
                .buffers = undefined,
                .buffer_count = 0,
                .params = @splat(.null),
                .give_buffers = false,
                .stale_buffers = @splat(.null),
                .stale_sync = .null,
                .syncobj_surface = .null,
                .timelines = undefined,
                .buffer_size = undefined,
                .deleting = 0,
                .replacement = null,
                .delete_sync = .null,
                .feedback = .null,
                .forgotten = @splat(.null),
            };
            try wl.compositor.create_surface(writer, c.compositor, window.surface);
            try wl.xdg_wm_base.get_xdg_surface(
                writer,
                c.xdg_wm_base,
                window.xdg_surface,
                window.surface,
            );
            try wl.xdg_surface.get_toplevel(writer, window.xdg_surface, window.xdg_toplevel);
            c.windows[@backingInt(id)] = window;
        }

        pub fn writeSetTitle(c: *Self, id: config.WindowId, title: []const u8) error{WriteFailed}!void {
            try wl.xdg_toplevel.set_title(
                &c.stream_writer.interface,
                c.windows[@backingInt(id)].?.xdg_toplevel,
                title,
            );
        }

        /// A commit without a buffer asks for the first configure. The window
        /// appears once a buffer is committed after it.
        pub fn writeShowWindow(c: *Self, id: config.WindowId) error{WriteFailed}!void {
            try wl.surface.commit(
                &c.stream_writer.interface,
                c.windows[@backingInt(id)].?.surface,
            );
        }

        pub fn handleBufferedEvents(
            c: *Self,
            err: *display.EventError,
        ) error{Error}!?display.configure(config).Event {
            const buffered_reader = &c.stream_reader.interface;
            while (true) {
                const buffered = buffered_reader.buffered();
                if (buffered.len < 8) return null;
                const size = std.mem.readInt(u32, buffered[4..8], wl.native_endian) >> 16;
                if (size > buffered_reader.buffer.len) {
                    err.* = .{ .message_too_big = .{
                        .size = size,
                        .buffer_size = buffered_reader.buffer.len,
                    } };
                    return error.Error;
                }
                if (buffered.len < size) return null;
                var reader: std.Io.Reader = .fixed(buffered[0..size]);
                buffered_reader.toss(size);
                if (c.handleMessage(err, &reader, &c.stream_writer.interface) catch |e| switch (e) {
                    // a fixed reader can't fail to read
                    error.ReadFailed => unreachable,
                    error.Error => return error.Error,
                    error.WriteFailed => {
                        err.* = .{ .write_failed = c.stream_writer.err.? };
                        return error.Error;
                    },
                    error.EndOfStream, error.Protocol => |reason| {
                        err.* = .{ .malformed = .{ .size = size, .reason = reason } };
                        return error.Error;
                    },
                }) |event| return event;
            }
        }

        fn handleMessage(
            c: *Self,
            err: *display.EventError,
            reader: *std.Io.Reader,
            writer: *std.Io.Writer,
        ) Errors!?display.configure(config).Event {
            const sender, const opcode, const size = try wl.readHeader(reader);
            if (sender == .display) switch (opcode) {
                wl.display.event.@"error" => {
                    err.* = .{ .wayland_error = .{
                        .object = try takeU32(reader),
                        .code = try takeU32(reader),
                        .message = .print("{s}", .{try takeString(reader)}),
                    } };
                    return error.Error;
                },
                wl.display.event.delete_id => {
                    const id: wl.object = @fromBackingInt(try takeU32(reader));
                    c.deleteId(id);
                    for (c.windows) |*maybe_window| {
                        const window = if (maybe_window.*) |*window| window else continue;
                        const slot = std.mem.indexOfScalar(wl.object, &window.forgotten, id) orelse
                            continue;
                        window.forgotten[slot] = .null;
                        return null;
                    }
                    const index = c.destroyedIndex(id) orelse return null;
                    const window_id = c.destroyed[index].window;
                    c.destroyed[index] = c.destroyed[c.destroyed_count - 1];
                    c.destroyed_count -= 1;
                    const window = &c.windows[@backingInt(window_id)].?;
                    window.deleting -= 1;
                    if (window.deleting != 0) return null;
                    const images = window.replacement orelse return null;
                    window.replacement = null;
                    const buffers = try c.makeBuffers(window_id, &images) orelse return null;
                    return .{ .window_buffers = .{ .window = window_id, .buffers = buffers } };
                },
                else => return unexpected(err, sender, opcode),
            };
            if (sender == c.registry) switch (opcode) {
                wl.registry.event.global => {
                    const name = try takeU32(reader);
                    const interface = try takeString(reader);
                    const version = try takeU32(reader);
                    if (std.mem.eql(u8, interface, wl.compositor.name)) c.compositor_name = name;
                    if (std.mem.eql(u8, interface, wl.xdg_wm_base.name)) c.xdg_wm_base_name = name;
                    if (std.mem.eql(u8, interface, wl.shm.name)) c.shm_name = name;
                    if (std.mem.eql(u8, interface, wl.presentation.name)) {
                        c.presentation_name = name;
                    }
                    if (std.mem.eql(u8, interface, wl.linux_dmabuf.name)) {
                        c.linux_dmabuf_name = name;
                        c.linux_dmabuf_version = version;
                    }
                    if (std.mem.eql(u8, interface, wl.linux_drm_syncobj_manager.name)) {
                        c.syncobj_manager_name = name;
                    }
                    return null;
                },
                wl.registry.event.global_remove => {
                    _ = try takeU32(reader);
                    return null;
                },
                else => return unexpected(err, sender, opcode),
            };
            // every global came before the first; the app flushes the binds
            // and the second sync, after which everything the binds send has
            // come too
            if (sender == c.sync_callback) {
                _ = try takeU32(reader);
                if (c.bound) {
                    c.sync_callback = .null;
                    return .ready;
                }
                c.bound = true;
                c.compositor = try c.bind(err, writer, wl.compositor.name, c.compositor_name);
                c.xdg_wm_base = try c.bind(err, writer, wl.xdg_wm_base.name, c.xdg_wm_base_name);
                c.shm = try c.bind(err, writer, wl.shm.name, c.shm_name);
                if (c.presentation_name) |name| {
                    c.presentation = try c.bind(err, writer, wl.presentation.name, name);
                }
                if (c.linux_dmabuf_name) |name| {
                    c.linux_dmabuf = c.newId();
                    // 3 sends the modifiers as modifier events, where 4 sends
                    // them in a table through an fd
                    try wl.registry.bind(
                        writer,
                        c.registry,
                        name,
                        wl.linux_dmabuf.name,
                        3,
                        c.linux_dmabuf,
                    );
                    if (c.linux_dmabuf_version >= 4) {
                        c.feedback_linux_dmabuf = c.newId();
                        try wl.registry.bind(
                            writer,
                            c.registry,
                            name,
                            wl.linux_dmabuf.name,
                            4,
                            c.feedback_linux_dmabuf,
                        );
                        c.feedback = c.newId();
                        try wl.linux_dmabuf.get_default_feedback(
                            writer,
                            c.feedback_linux_dmabuf,
                            c.feedback,
                        );
                    }
                }
                // it's for dma-bufs only
                if (c.linux_dmabuf != .null) if (c.syncobj_manager_name) |name| {
                    c.syncobj_manager = try c.bind(
                        err,
                        writer,
                        wl.linux_drm_syncobj_manager.name,
                        name,
                    );
                };
                c.sync_callback = c.newId();
                try wl.display.sync(writer, .display, c.sync_callback);
                return if (c.syncobj_manager != .null) .explicit_sync else null;
            }
            if (sender == c.linux_dmabuf) switch (opcode) {
                // the formats, each again in a modifier event
                wl.linux_dmabuf.event.format => {
                    _ = try takeU32(reader);
                    return null;
                },
                wl.linux_dmabuf.event.modifier => {
                    const format = try takeU32(reader);
                    const modifier = @as(u64, try takeU32(reader)) << 32 | try takeU32(reader);
                    if (format != drm_format_xrgb8888) return null;
                    return .{ .dmabuf_modifier = modifier };
                },
                else => return unexpected(err, sender, opcode),
            };
            if (sender == c.feedback) switch (opcode) {
                wl.linux_dmabuf_feedback.event.main_device => {
                    const device = try takeArray(reader);
                    if (device.len != @sizeOf(u64)) return error.Protocol;
                    return .{ .dmabuf_main_device = std.mem.readInt(
                        u64,
                        device[0..@sizeOf(u64)],
                        wl.native_endian,
                    ) };
                },
                // the kernel closes its fd, which the reader doesn't take
                wl.linux_dmabuf_feedback.event.format_table => {
                    _ = try takeU32(reader);
                    return null;
                },
                wl.linux_dmabuf_feedback.event.tranche_target_device,
                wl.linux_dmabuf_feedback.event.tranche_formats,
                => {
                    _ = try takeArray(reader);
                    return null;
                },
                wl.linux_dmabuf_feedback.event.tranche_flags => {
                    _ = try takeU32(reader);
                    return null;
                },
                wl.linux_dmabuf_feedback.event.tranche_done,
                wl.linux_dmabuf_feedback.event.done,
                => return null,
                else => return unexpected(err, sender, opcode),
            };
            if (sender == c.shm) switch (opcode) {
                // the formats it takes, which always include XRGB8888
                wl.shm.event.format => {
                    _ = try takeU32(reader);
                    return null;
                },
                else => return unexpected(err, sender, opcode),
            };
            if (sender == c.presentation) switch (opcode) {
                wl.presentation.event.clock_id => {
                    _ = try takeU32(reader);
                    return null;
                },
                else => return unexpected(err, sender, opcode),
            };
            if (c.destroyedIndex(sender) != null) {
                try reader.discardAll(size -| 8);
                return null;
            }
            if (sender == c.xdg_wm_base) switch (opcode) {
                wl.xdg_wm_base.event.ping => {
                    try wl.xdg_wm_base.pong(writer, c.xdg_wm_base, try takeU32(reader));
                    return null;
                },
                else => return unexpected(err, sender, opcode),
            };
            for (c.windows, 0..) |*maybe_window, index| {
                const window = if (maybe_window.*) |*window| window else continue;
                const id: config.WindowId = @fromBackingInt(@intCast(index));
                if (sender == window.surface) {
                    // the outputs it entered or left
                    try reader.discardAll(size -| 8);
                    return null;
                }
                if (sender == window.delete_sync) {
                    _ = try takeU32(reader);
                    window.delete_sync = .null;
                    // buffers destroyed after the sync, whose delete_ids the
                    // compositor can still be holding, until it sends another
                    // event
                    if (window.replacement != null) {
                        window.delete_sync = c.newId();
                        try wl.display.sync(writer, .display, window.delete_sync);
                        try writer.flush();
                    }
                    return null;
                }
                if (std.mem.indexOfScalar(wl.object, &window.forgotten, sender) != null) {
                    // presented, discarded or sync_output, or a callback's done
                    try reader.discardAll(size -| 8);
                    return null;
                }
                if (sender == window.feedback and c.presentation == .null) switch (opcode) {
                    wl.callback.event.done => {
                        _ = try takeU32(reader);
                        window.feedback = .null;
                        return .{ .shown = id };
                    },
                    else => return unexpected(err, sender, opcode),
                };
                if (sender == window.feedback) switch (opcode) {
                    wl.presentation_feedback.event.sync_output => {
                        _ = try takeU32(reader);
                        return null;
                    },
                    // the compositor destroys the feedback after either
                    wl.presentation_feedback.event.presented,
                    wl.presentation_feedback.event.discarded,
                    => {
                        try reader.discardAll(size -| 8);
                        window.feedback = .null;
                        return .{ .shown = id };
                    },
                    else => return unexpected(err, sender, opcode),
                };
                if (sender == window.stale_sync) {
                    _ = try takeU32(reader);
                    window.stale_sync = .null;
                    window.stale_buffers = @splat(.null);
                    return null;
                }
                if (std.mem.indexOfScalar(wl.object, &window.stale_buffers, sender) != null) {
                    // a release, sent before the compositor took the destroy
                    try reader.discardAll(size -| 8);
                    return null;
                }
                if (std.mem.indexOfScalar(wl.object, &window.params, sender)) |image| {
                    switch (opcode) {
                        wl.linux_buffer_params.event.created => {
                            window.buffers[image] = @fromBackingInt(try takeU32(reader));
                        },
                        wl.linux_buffer_params.event.failed => {},
                        else => return unexpected(err, sender, opcode),
                    }
                    try wl.linux_buffer_params.destroy(writer, sender);
                    c.addDestroyed(sender, id);
                    window.params[image] = .null;
                    return c.paramsAnswered(id, window);
                }
                for (window.buffers[0..window.buffer_count], 0..) |buffer, buffer_index| {
                    if (sender != buffer) continue;
                    // the renderer's buffer indices are the replacement's
                    // already, and a release point stands in for a release
                    if (window.replacement != null or window.syncobj_surface != .null) {
                        try reader.discardAll(size -| 8);
                        return null;
                    }
                    return switch (opcode) {
                        wl.buffer.event.release => .{ .buffer_released = .{
                            .window = id,
                            .index = @intCast(buffer_index),
                        } },
                        else => unexpected(err, sender, opcode),
                    };
                }
                if (sender == window.xdg_surface) switch (opcode) {
                    wl.xdg_surface.event.configure => {
                        try wl.xdg_surface.ack_configure(
                            writer,
                            window.xdg_surface,
                            try takeU32(reader),
                        );
                        if (!window.configured) {
                            window.configured = true;
                            window.size = window.next_size;
                            return .{
                                .created = .{
                                    .window = id,
                                    .handle = .{ .wayland = @backingInt(window.surface) },
                                    .size = window.size,
                                    // TODO: the surface's preferred scale
                                    .scale = 1,
                                },
                            };
                        }
                        if (std.meta.eql(window.next_size, window.size)) return null;
                        window.size = window.next_size;
                        return .{ .resize = .{ .window = id, .size = window.size } };
                    },
                    else => return unexpected(err, sender, opcode),
                };
                if (sender == window.xdg_toplevel) switch (opcode) {
                    wl.xdg_toplevel.event.configure => {
                        const width: i32 = @bitCast(try takeU32(reader));
                        const height: i32 = @bitCast(try takeU32(reader));
                        // the states
                        try reader.discardAll(size -| 16);
                        if (width < 0 or width > std.math.maxInt(u16) or
                            height < 0 or height > std.math.maxInt(u16))
                        {
                            err.* = .{ .wayland_configure_size = .{
                                .width = width,
                                .height = height,
                            } };
                            return error.Error;
                        }
                        // 0 leaves the size to the app
                        if (width != 0) window.next_size.width = @intCast(width);
                        if (height != 0) window.next_size.height = @intCast(height);
                        return null;
                    },
                    wl.xdg_toplevel.event.close => return .{ .close = id },
                    else => return unexpected(err, sender, opcode),
                };
            }
            return unexpected(err, sender, opcode);
        }

        pub fn writePresentationFeedback(c: *Self, id: config.WindowId) error{WriteFailed}!void {
            const window = &c.windows[@backingInt(id)].?;
            if (window.feedback != .null) return;
            window.feedback = c.newId();
            if (c.presentation == .null) {
                return wl.surface.frame(
                    &c.stream_writer.interface,
                    window.surface,
                    window.feedback,
                );
            }
            try wl.presentation.feedback(
                &c.stream_writer.interface,
                c.presentation,
                window.surface,
                window.feedback,
            );
        }

        pub fn writeWindowBuffers(
            c: *Self,
            id: config.WindowId,
            images: display.WindowImages,
        ) error{WriteFailed}!?display.WindowBuffers {
            c.checkImages(&images);
            const window = &c.windows[@backingInt(id)].?;
            if (window.deleting != 0 or paramsPending(window)) {
                window.replacement = images;
                // with params pending, the sync comes once they're answered
                if (window.deleting != 0 and window.delete_sync == .null) {
                    window.delete_sync = c.newId();
                    try wl.display.sync(&c.stream_writer.interface, .display, window.delete_sync);
                }
                return null;
            }
            return c.makeBuffers(id, &images);
        }

        /// The new buffers, or null if they're dma-bufs, which come once the
        /// compositor answers their params.
        fn makeBuffers(
            c: *Self,
            id: config.WindowId,
            images: *const display.WindowImages,
        ) error{WriteFailed}!?display.WindowBuffers {
            try c.replaceBuffers(id, images);
            const window = &c.windows[@backingInt(id)].?;
            if (paramsPending(window)) {
                window.give_buffers = true;
                return null;
            }
            return windowBuffers(window);
        }

        fn paramsPending(window: *const Window) bool {
            for (window.params) |params| if (params != .null) return true;
            return false;
        }

        /// Once every params of the window is answered: its buffers, or that
        /// the compositor failed some.
        fn paramsAnswered(
            c: *Self,
            id: config.WindowId,
            window: *Window,
        ) error{WriteFailed}!?display.configure(config).Event {
            if (paramsPending(window)) return null;
            // newer images, made once the params' ids are deleted
            if (window.replacement != null) {
                if (window.delete_sync == .null) {
                    window.delete_sync = c.newId();
                    const writer = &c.stream_writer.interface;
                    try wl.display.sync(writer, .display, window.delete_sync);
                    try writer.flush();
                }
                return null;
            }
            if (!window.give_buffers) return null;
            window.give_buffers = false;
            const buffers = window.buffers[0..window.buffer_count];
            if (std.mem.indexOfScalar(wl.object, buffers, .null) != null) {
                return .{ .window_buffers_refused = id };
            }
            return .{ .window_buffers = .{ .window = id, .buffers = windowBuffers(window) } };
        }

        /// Here rather than where the images are used, which can be after
        /// the call that passed them.
        fn checkImages(c: *const Self, images: *const display.WindowImages) void {
            const count = switch (images.memory) {
                .shm => |*shm| shm.offsets.len,
                .dmabuf => |*dmabuf| count: {
                    if (c.linux_dmabuf == .null) std.debug.panic(
                        "dma-buf images for a window, but the compositor takes no dma-bufs",
                        .{},
                    );
                    if (dmabuf.timelines.len != 0) {
                        if (dmabuf.timelines.len != dmabuf.fds.len) std.debug.panic(
                            "{d} timelines for {d} dma-buf images",
                            .{ dmabuf.timelines.len, dmabuf.fds.len },
                        );
                        if (c.syncobj_manager == .null) std.debug.panic(
                            "timelines for a window's images, but the compositor has no " ++
                                "linux-drm-syncobj-v1, see .explicit_sync",
                            .{},
                        );
                    }
                    break :count dmabuf.fds.len;
                },
            };
            if (count > display.max_window_images) std.debug.panic(
                "{d} images for a window, at most {d}",
                .{ count, display.max_window_images },
            );
        }

        fn windowBuffers(window: *const Window) display.WindowBuffers {
            return .{
                .ids = @ptrCast(window.buffers[0..window.buffer_count]),
                .explicit_sync = if (window.syncobj_surface == .null) null else .{
                    .surface = @backingInt(window.syncobj_surface),
                    .timelines = @ptrCast(window.timelines[0..window.buffer_count]),
                },
            };
        }

        pub fn writePresent(c: *Self, id: config.WindowId, index: u32) error{WriteFailed}!void {
            const window = &c.windows[@backingInt(id)].?;
            if (!window.configured) std.debug.panic("writePresent of window {d} before its .created", .{@backingInt(id)});
            if (index >= window.buffer_count) std.debug.panic(
                "writePresent of buffer {d} of window {d}, which has {d}",
                .{ index, @backingInt(id), window.buffer_count },
            );
            if (window.syncobj_surface != .null) std.debug.panic(
                "writePresent of window {d}, whose buffers have timelines",
                .{@backingInt(id)},
            );
            const writer = &c.stream_writer.interface;
            try wl.surface.attach(writer, window.surface, window.buffers[index], 0, 0);
            try wl.surface.damage(writer, window.surface, 0, 0, window.buffer_size.width, window.buffer_size.height);
            try wl.surface.commit(writer, window.surface);
        }

        pub fn forgetRenderer(
            c: *Self,
            id: config.WindowId,
        ) error{ForgottenFeedbacksFull}!void {
            const window = &c.windows[@backingInt(id)].?;
            window.replacement = null;
            window.give_buffers = false;
            if (window.feedback == .null) return;
            const slot = std.mem.indexOfScalar(wl.object, &window.forgotten, .null) orelse
                return error.ForgottenFeedbacksFull;
            window.forgotten[slot] = window.feedback;
            window.feedback = .null;
        }

        fn replaceBuffers(
            c: *Self,
            id: config.WindowId,
            images: *const display.WindowImages,
        ) error{WriteFailed}!void {
            const window = &c.windows[@backingInt(id)].?;
            const writer = &c.stream_writer.interface;
            var stale_count: usize = 0;
            for (window.buffers[0..window.buffer_count]) |buffer| {
                // a dma-buf image the compositor failed
                if (buffer == .null) continue;
                try wl.buffer.destroy(writer, buffer);
                // a dma-buf buffer's id is the compositor's, which sends no
                // delete_id for it, and can make a new buffer with it
                if (@backingInt(buffer) < server_id_start) {
                    c.addDestroyed(buffer, id);
                } else {
                    window.stale_buffers[stale_count] = buffer;
                    stale_count += 1;
                }
            }
            if (stale_count != 0) {
                // new buffers wait for the params' answers, which come after
                if (window.stale_sync != .null) std.debug.panic(
                    "window {d} destroyed dma-buf buffers before its last ones' sync",
                    .{@backingInt(id)},
                );
                window.stale_sync = c.newId();
                try wl.display.sync(writer, .display, window.stale_sync);
            }
            if (window.syncobj_surface != .null) {
                for (window.timelines[0..window.buffer_count]) |timeline| {
                    try wl.linux_drm_syncobj_timeline.destroy(writer, timeline);
                    c.addDestroyed(timeline, id);
                }
            }
            const timelines = switch (images.memory) {
                .shm => &.{},
                .dmabuf => |*dmabuf| dmabuf.timelines,
            };
            // with a syncobj surface, a commit of a buffer without release
            // points is a protocol error
            if (timelines.len == 0 and window.syncobj_surface != .null) {
                try wl.linux_drm_syncobj_surface.destroy(writer, window.syncobj_surface);
                c.addDestroyed(window.syncobj_surface, id);
                window.syncobj_surface = .null;
            }
            window.buffer_size = .{ .width = images.width, .height = images.height };
            switch (images.memory) {
                .shm => |*shm| try c.writeShmBuffers(id, window, images.width, images.height, shm),
                .dmabuf => |*dmabuf| try c.writeDmabufBuffers(
                    window,
                    images.width,
                    images.height,
                    dmabuf,
                ),
            }
            // the renderer presents into them as soon as it has their ids,
            // on its own writes to the socket
            try writer.flush();
        }

        fn addDestroyed(c: *Self, object: wl.object, window: config.WindowId) void {
            c.destroyed[c.destroyed_count] = .{ .object = object, .window = window };
            c.destroyed_count += 1;
            c.windows[@backingInt(window)].?.deleting += 1;
        }

        fn destroyedIndex(c: *const Self, object: wl.object) ?usize {
            for (c.destroyed[0..c.destroyed_count], 0..) |destroyed, index| {
                if (destroyed.object == object) return index;
            }
            return null;
        }

        fn writeShmBuffers(
            c: *Self,
            id: config.WindowId,
            window: *Window,
            width: u16,
            height: u16,
            images: *const display.WindowImages.Shm,
        ) error{WriteFailed}!void {
            const writer = &c.stream_writer.interface;
            // a pool for each set of buffers: the memfd can be another one
            // than last time, and libwayland-server defers a pool's resize
            // while the compositor references the pool, as KWin does
            const pool = c.newId();
            // the fd goes in a sendmsg of its own, after what's written
            try writer.flush();
            wl.shm.create_pool(
                c.io,
                c.stream,
                c.shm,
                pool,
                images.memfd,
                images.size,
            ) catch |e| switch (e) {
                // a blocking unix socket sends a message this small whole
                error.WriteTruncated => unreachable,
                else => |write_error| {
                    c.stream_writer.err = write_error;
                    return error.WriteFailed;
                },
            };
            for (images.offsets, window.buffers[0..images.offsets.len]) |offset, *buffer| {
                buffer.* = c.newId();
                try wl.shm_pool.create_buffer(
                    writer,
                    pool,
                    buffer.*,
                    @intCast(offset),
                    width,
                    height,
                    @intCast(images.stride),
                    .xrgb8888,
                );
            }
            window.buffer_count = @intCast(images.offsets.len);
            // the buffers keep the memfd mapped
            try wl.shm_pool.destroy(writer, pool);
            c.addDestroyed(pool, id);
        }

        fn writeDmabufBuffers(
            c: *Self,
            window: *Window,
            width: u16,
            height: u16,
            images: *const display.WindowImages.Dmabuf,
        ) error{WriteFailed}!void {
            const writer = &c.stream_writer.interface;
            for (
                images.fds,
                images.modifiers,
                images.offsets,
                images.strides,
                window.buffers[0..images.fds.len],
                window.params[0..images.fds.len],
            ) |fd, modifier, offset, stride, *buffer, *params_slot| {
                const params = c.newId();
                try wl.linux_dmabuf.create_params(writer, c.linux_dmabuf, params);
                // the fd goes in a sendmsg of its own, after what's written
                try writer.flush();
                wl.linux_buffer_params.add(
                    c.io,
                    c.stream,
                    params,
                    fd,
                    0,
                    offset,
                    stride,
                    @truncate(modifier >> 32),
                    @truncate(modifier),
                ) catch |e| switch (e) {
                    // a blocking unix socket sends a message this small whole
                    error.WriteTruncated => unreachable,
                    else => |write_error| {
                        c.stream_writer.err = write_error;
                        return error.WriteFailed;
                    },
                };
                // not create_immed, whose failure is a protocol error: a
                // compositor can fail an import of a modifier it advertised,
                // as KWin's QPainter compositing does with NVIDIA's tiled ones
                try wl.linux_buffer_params.create(
                    writer,
                    params,
                    width,
                    height,
                    drm_format_xrgb8888,
                    0,
                );
                buffer.* = .null;
                params_slot.* = params;
            }
            window.buffer_count = @intCast(images.fds.len);
            if (images.timelines.len == 0) return;
            for (images.timelines, window.timelines[0..images.timelines.len]) |fd, *timeline| {
                timeline.* = c.newId();
                // the fd goes in a sendmsg of its own, after what's written
                try writer.flush();
                wl.linux_drm_syncobj_manager.import_timeline(
                    c.io,
                    c.stream,
                    c.syncobj_manager,
                    timeline.*,
                    fd,
                ) catch |e| switch (e) {
                    // a blocking unix socket sends a message this small whole
                    error.WriteTruncated => unreachable,
                    else => |write_error| {
                        c.stream_writer.err = write_error;
                        return error.WriteFailed;
                    },
                };
            }
            if (window.syncobj_surface == .null) {
                window.syncobj_surface = c.newId();
                try wl.linux_drm_syncobj_manager.get_surface(
                    writer,
                    c.syncobj_manager,
                    window.syncobj_surface,
                    window.surface,
                );
            }
        }

        fn newId(c: *Self) wl.object {
            var pool = c.idPool();
            defer c.saveIdPool(pool);
            return pool.new();
        }

        fn deleteId(c: *Self, id: wl.object) void {
            // IdPool would drop it, and the compositor's id table would grow
            if (c.id_recycle_count == c.id_recycle_stack.len) {
                std.debug.panic("objectCount is missing an object, id {}", .{@backingInt(id)});
            }
            var pool = c.idPool();
            defer c.saveIdPool(pool);
            pool.delete(id);
        }

        fn idPool(c: *Self) wl.IdPool {
            return .{
                .next = c.id_next,
                .recycle_stack = c.id_recycle_stack,
                .recycle_count = c.id_recycle_count,
            };
        }

        fn saveIdPool(c: *Self, pool: wl.IdPool) void {
            c.id_next = pool.next;
            c.id_recycle_count = pool.recycle_count;
        }
    };
}

const dialog_config: display.Config = .{ .WindowId = enum { error_dialog } };
const DialogConnection = Connection(dialog_config);
const DialogEvent = display.configure(dialog_config).Event;

pub fn errorDialog(
    err: *display.ErrorDialogError,
    env: *const wl.SockaddrEnv,
    io: std.Io,
    message: []const u8,
) error{Error}!void {
    var read_buffer: [display.read_buffer_size]u8 = undefined;
    var write_buffer: [display.write_buffer_size]u8 = undefined;
    var stream_reader = display.initReader(&read_buffer);
    var stream_writer = display.initWriter(&write_buffer);
    var arrays: DialogConnection.Arrays(1) = undefined;
    var c = blk: {
        var connect_err: display.ConnectError = undefined;
        break :blk DialogConnection.connect(
            &connect_err,
            env,
            io,
            &stream_reader,
            &stream_writer,
            arrays.storage(),
        ) catch {
            err.* = .{ .connect = connect_err };
            return error.Error;
        };
    };
    // the compositor frees everything the dialog made
    defer c.close();
    showDialog(err, &c, message) catch |e| {
        err.* = switch (e) {
            error.Error => return error.Error,
            error.WriteFailed => .{ .write_failed = c.stream_writer.err.? },
            error.ReadFailed => .{ .read_failed = c.stream_reader.err.? },
            error.EndOfStream => .end_of_stream,
        };
        return error.Error;
    };
}

fn showDialog(
    err: *display.ErrorDialogError,
    c: *DialogConnection,
    message: []const u8,
) error{ Error, WriteFailed, ReadFailed, EndOfStream }!void {
    const writer = &c.stream_writer.interface;
    while (try nextDialogEvent(err, c) != .ready) {}

    const margin = fixed6x13.height;
    var line_count: usize = 0;
    var max_line_size: usize = 0;
    var lines = std.mem.splitScalar(u8, message, '\n');
    while (lines.next()) |line| {
        line_count += 1;
        max_line_size = @max(max_line_size, line.len);
    }
    try c.writeCreateWindow(.error_dialog, .{
        .width = @intCast(@min(
            max_line_size * fixed6x13.width + 2 * margin,
            std.math.maxInt(u16),
        )),
        .height = @intCast(@min(
            line_count * fixed6x13.height + 2 * margin,
            std.math.maxInt(u16),
        )),
    });
    const surface = c.windows[0].?.surface;
    try wl.xdg_toplevel.set_title(writer, c.windows[0].?.xdg_toplevel, "Error");
    try c.writeShowWindow(.error_dialog);

    // one image in one memfd, which only grows: the pool maps all of it
    var memfd: DialogMemfd = .{};
    defer memfd.close();
    var size: display.WindowSize = undefined;
    while (true) switch (try nextDialogEvent(err, c)) {
        .created => |created| {
            size = created.size;
            if (try writeDialogBuffer(err, c, &memfd, size, message)) |buffer| {
                try commitDialog(writer, surface, buffer, size);
            }
        },
        .resize => |resize| {
            size = resize.size;
            if (try writeDialogBuffer(err, c, &memfd, size, message)) |buffer| {
                try commitDialog(writer, surface, buffer, size);
            }
        },
        .window_buffers => |window_buffers| {
            try commitDialog(writer, surface, window_buffers.buffers.ids[0], size);
        },
        .close => return,
        else => |event| dialog_log.debug("discarding the {t} event", .{event}),
    };
}

/// Handles what the compositor sent until an event for the dialog, reading
/// more when it needs to, and flushing what handling it wrote first.
fn nextDialogEvent(
    err: *display.ErrorDialogError,
    c: *DialogConnection,
) error{ Error, WriteFailed, ReadFailed, EndOfStream }!DialogEvent {
    while (true) {
        var event_err: display.EventError = undefined;
        if (c.handleBufferedEvents(&event_err) catch {
            err.* = .{ .event = event_err };
            return error.Error;
        }) |event| return event;
        try c.stream_writer.interface.flush();
        try c.stream_reader.interface.fillMore();
    }
}

const DialogMemfd = struct {
    fd: ?std.os.linux.fd_t = null,
    size: u32 = 0,

    fn close(memfd: *const DialogMemfd) void {
        if (memfd.fd) |fd| linux.close(.memfd, fd);
    }
};

/// Draws the message at size into the memfd and makes its buffer, or
/// returns null if a .window_buffers event will give it.
fn writeDialogBuffer(
    err: *display.ErrorDialogError,
    c: *DialogConnection,
    memfd: *DialogMemfd,
    size: display.WindowSize,
    message: []const u8,
) error{ Error, WriteFailed }!?u32 {
    const stride = @as(u32, size.width) * 4;
    const image_size = std.math.mul(u32, stride, size.height) catch {
        err.* = .{ .wayland_size = size };
        return error.Error;
    };
    const fd = memfd.fd orelse switch (linux.memfdCreate("error dialog", .{})) {
        .fd => |fd| fd,
        .errno => |e| {
            err.* = .{ .wayland_memfd_create = e };
            return error.Error;
        },
    };
    memfd.fd = fd;
    if (image_size > memfd.size) {
        const errno = linux.ftruncate(fd, image_size);
        if (errno != .SUCCESS) {
            err.* = .{ .wayland_ftruncate = .{ .size = image_size, .errno = errno } };
            return error.Error;
        }
        memfd.size = image_size;
    }
    const mapped = switch (linux.mmap(.shared_rw, fd, image_size)) {
        .mapped => |mapped| mapped,
        .errno => |e| {
            err.* = .{ .wayland_mmap = e };
            return error.Error;
        },
    };
    defer linux.munmap(mapped);
    drawDialog(std.mem.bytesAsSlice(u32, mapped), size, message);
    const buffers = try c.writeWindowBuffers(.error_dialog, .{
        .width = size.width,
        .height = size.height,
        .memory = .{ .shm = .{
            .memfd = fd,
            .size = memfd.size,
            .stride = stride,
            .offsets = &.{0},
        } },
    }) orelse return null;
    return buffers.ids[0];
}

/// Black text on white, in XRGB8888, clipped to size.
fn drawDialog(pixels: []u32, size: display.WindowSize, message: []const u8) void {
    @memset(pixels, 0xffffff);
    const margin = fixed6x13.height;
    var lines = std.mem.splitScalar(u8, message, '\n');
    var top: usize = margin;
    while (lines.next()) |line| : (top += fixed6x13.height) {
        for (line, 0..) |byte, column| {
            const left = margin + column * fixed6x13.width;
            for (fixed6x13.glyph(byte), top..) |row, y| {
                if (y >= size.height) break;
                for (0..fixed6x13.width) |x| {
                    if (left + x >= size.width) break;
                    if (row & (@as(u8, 0x80) >> @intCast(x)) != 0) {
                        pixels[y * size.width + left + x] = 0;
                    }
                }
            }
        }
    }
}

fn commitDialog(
    writer: *std.Io.Writer,
    surface: wl.object,
    buffer: u32,
    size: display.WindowSize,
) error{WriteFailed}!void {
    try wl.surface.attach(writer, surface, @fromBackingInt(buffer), 0, 0);
    try wl.surface.damage(writer, surface, 0, 0, size.width, size.height);
    try wl.surface.commit(writer, surface);
}

fn unexpected(err: *display.EventError, object: wl.object, opcode: u16) error{Error} {
    err.* = .{ .wayland_unexpected = .{ .object = @backingInt(object), .opcode = opcode } };
    return error.Error;
}

fn takeU32(reader: *std.Io.Reader) error{ ReadFailed, EndOfStream }!u32 {
    return reader.takeInt(u32, wl.native_endian);
}

/// Reads a string argument, without its 0. It points into the message,
/// which handleBufferedEvents has checked fits the read buffer.
fn takeString(reader: *std.Io.Reader) error{ ReadFailed, EndOfStream }![]const u8 {
    const size = try takeU32(reader);
    const padded = try reader.take(std.mem.alignForward(u32, size, 4));
    return padded[0..size -| 1];
}

/// Reads an array argument. It points into the message, like takeString's.
fn takeArray(reader: *std.Io.Reader) error{ ReadFailed, EndOfStream }![]const u8 {
    const size = try takeU32(reader);
    const padded = try reader.take(std.mem.alignForward(u32, size, 4));
    return padded[0..size];
}

/// DRM's fourcc for XRGB8888, which wl_shm numbers 1 instead.
const drm_format_xrgb8888 = 0x34325258;
/// libwayland's first id for objects the compositor makes.
const server_id_start = 0xff000000;

/// Keeps the error dialog's own problems apart from the error it reports.
const dialog_log = std.log.scoped(.error_dialog);

test "a feedback for a restarted renderer's frame is ignored" {
    const Test = Connection(.{ .WindowId = enum { only } });
    // the requests, which nothing reads
    var write_buffer: [256]u8 = undefined;
    var stream_writer: std.Io.net.Stream.Writer = undefined;
    stream_writer.interface = .fixed(&write_buffer);
    var stream_reader: std.Io.net.Stream.Reader = undefined;
    var arrays: Test.Arrays(1) = undefined;
    var c: Test = .{
        .io = undefined,
        .stream = undefined,
        .stream_reader = &stream_reader,
        .stream_writer = &stream_writer,
        .id_next = 10,
        .id_recycle_stack = &arrays.id_recycle_stack,
        .id_recycle_count = 0,
        .registry = .null,
        .sync_callback = .null,
        .bound = true,
        .compositor_name = null,
        .xdg_wm_base_name = null,
        .shm_name = null,
        .presentation_name = null,
        .linux_dmabuf_name = null,
        .linux_dmabuf_version = 0,
        .syncobj_manager_name = null,
        .compositor = @fromBackingInt(2),
        .xdg_wm_base = @fromBackingInt(3),
        .shm = @fromBackingInt(4),
        .presentation = @fromBackingInt(5),
        .linux_dmabuf = .null,
        .feedback_linux_dmabuf = .null,
        .feedback = .null,
        .syncobj_manager = .null,
        .windows = &arrays.windows,
        .destroyed = &arrays.destroyed,
        .destroyed_count = 0,
    };
    @memset(c.windows, null);
    try c.writeCreateWindow(.only, .{ .width = 1, .height = 1 });
    // the killed renderer's frame's feedback, then the new renderer's
    try c.writePresentationFeedback(.only);
    const old = c.windows[0].?.feedback;
    try c.forgetRenderer(.only);
    try c.writePresentationFeedback(.only);
    const new = c.windows[0].?.feedback;

    // the old feedback's answer comes after the restart, then the new one's
    const presented: u32 = (8 + 7 * 4) << 16 | wl.presentation_feedback.event.presented;
    const delete_id: u32 = (8 + 4) << 16 | wl.display.event.delete_id;
    var events = [_]u32{ @backingInt(old), presented } ++ @as([7]u32, @splat(0)) ++
        [_]u32{ @backingInt(wl.object.display), delete_id, @backingInt(old) } ++
        [_]u32{ @backingInt(new), presented } ++ @as([7]u32, @splat(0));
    stream_reader.interface = .fixed(std.mem.sliceAsBytes(&events));
    var err: display.EventError = undefined;
    const event = try c.handleBufferedEvents(&err) orelse return error.TestNoEvent;
    try std.testing.expectEqual(.only, event.shown);
    // the shown event was the new feedback's
    try std.testing.expectEqual(0, stream_reader.interface.bufferedLen());
    // and the old feedback's slot is free again
    const forgotten = &c.windows[0].?.forgotten;
    try std.testing.expectEqual(null, std.mem.indexOfNone(wl.object, forgotten, &.{.null}));
}

const std = @import("std");
const linux = @import("linux");
const wl = @import("wl");
const display = @import("display.zig");
const fixed6x13 = @import("fixed6x13.zig");
