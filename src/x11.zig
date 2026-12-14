//! The connection to an X server, through zigx.

pub const Environment = struct {
    display: x11.DisplayEnv,
    auth: x11.AuthEnv,
};

const Errors = error{ WriteFailed, ReadFailed, EndOfStream, Protocol };
/// Error: the EventError says why.
const HandleErrors = error{ Error, WriteFailed, ReadFailed, EndOfStream, Protocol };

/// The requests connect writes, whose replies handleBufferedEvents reads in this order.
const Setup = struct {
    next: Request,
    sequences: std.EnumArray(Request, u16),
    /// Of the RESOURCE_MANAGER chunk asked for, in 4-byte units.
    resource_offset: u32 = 0,

    const Request = enum {
        shm_extension,
        present_extension,
        dri3_extension,
        wm_protocols,
        wm_delete_window,
        net_wm_name,
        utf8_string,
        /// Written once the shm_extension reply gives the opcode.
        shm_version,
        /// Written once the dri3_extension reply gives the opcode.
        dri3_version,
        /// Written once the replies before it are read, so a continuation
        /// of a RESOURCE_MANAGER bigger than one reply comes next.
        resource_manager,
    };
};

pub const Dri3 = struct {
    extension: x11.Extension,
    /// Whether the X server has DRI3 1.2, which takes dma-bufs with
    /// modifiers. Before 1.2, it takes a dma-buf without one.
    modifiers: bool,
};

pub const RendererConnection = struct {
    socket: std.os.linux.fd_t,
    resource_id_base: u32,
    resource_id_mask: u32,
    /// The renderer's Present serials have its top 8 bits. CompleteNotify
    /// with others is from an earlier renderer's present, which can come
    /// after it exits, and isn't reported.
    present_serial_base: u32,
};

/// Reads the whole setup reply, so the renderer's next read is a reply to
/// its own requests.
fn readRendererSetup(reader: *std.Io.Reader) Errors!x11.Setup {
    const setup = try x11.readSetupSuccess(reader);
    var source: x11.Source = .initFinishSetup(reader, &setup);
    try source.discardRemaining();
    // the renderer makes its ids from these, so they're checked here, where
    // a bad one is the app's error
    _ = try x11.IdRange.init(setup.resource_id_base, setup.resource_id_mask);
    // the reads can have taken messages after the reply, the last maybe cut
    // short, and the renderer reads the socket from where this leaves it.
    // Before a request, the server sends only MappingNotify, to every client,
    // which the renderer ignores.
    while (reader.bufferedLen() != 0) {
        switch (x11.ServerMsgKind.fromU7(@truncate(reader.buffered()[0]))) {
            .MappingNotify => try reader.discardAll(32),
            else => |kind| {
                std.log.err("the X server sent {} before the renderer's first request", .{kind});
                return error.Protocol;
            },
        }
    }
    return setup;
}

test "readRendererSetup leaves the socket at a message's start" {
    const sockets = switch (linux.socketpair(.stream, .{})) {
        .fds => |fds| fds,
        .errno => |e| std.debug.panic("socketpair failed, errno {d}", .{@backingInt(e)}),
    };
    defer linux.close(.socket, sockets[0]);
    defer linux.close(.socket, sockets[1]);
    var setup_reply: [44]u8 = @splat(0);
    setup_reply[0] = 1; // success
    std.mem.writeInt(u16, setup_reply[2..4], 11, builtin.cpu.arch.endian());
    std.mem.writeInt(u16, setup_reply[6..8], (setup_reply.len - 8) / 4, builtin.cpu.arch.endian());
    std.mem.writeInt(u32, setup_reply[12..16], 0x200000, builtin.cpu.arch.endian());
    std.mem.writeInt(u32, setup_reply[16..20], 0x1fffff, builtin.cpu.arch.endian());
    var mapping_notify: [32]u8 = @splat(0);
    mapping_notify[0] = 34;
    for ([_][]const u8{ &setup_reply, &mapping_notify, &mapping_notify, &mapping_notify }) |bytes| {
        if (linux.writeAll(sockets[0], bytes)) |_| std.debug.panic("write failed", .{});
    }
    // the first read ends halfway through the second MappingNotify
    var read_buffer: [setup_reply.len + 48]u8 = undefined;
    var reader: linux.FdReader = .init(sockets[1], &read_buffer);
    try reader.interface.fill(1);
    _ = try readRendererSetup(&reader.interface);

    var marker: [32]u8 = undefined;
    for (&marker, 0..) |*byte, index| byte.* = @intCast(index);
    if (linux.writeAll(sockets[0], &marker)) |_| std.debug.panic("write failed", .{});
    // whole MappingNotify events the reads didn't reach, then the marker
    while (true) {
        var received: [32]u8 = undefined;
        switch (linux.recv(sockets[1], &received, std.os.linux.MSG.WAITALL)) {
            .size => |size| try std.testing.expectEqual(received.len, size),
            .errno => |e| std.debug.panic("recv failed, errno {d}", .{@backingInt(e)}),
        }
        if (std.mem.eql(u8, &received, &marker)) break;
        try std.testing.expectEqualSlices(u8, &mapping_notify, &received);
    }
}

/// The top 8 bits of the app's own Present serials. Renderers' count from
/// it.
const app_generation = 0;

const ButtonEvent = struct {
    button: u8,
    event: x11.Window,
    event_x: i16,
    event_y: i16,
    state: x11.KeyButtonMask,

    fn init(comptime Event: type, event: Event) ButtonEvent {
        return .{
            .button = event.button,
            .event = event.event,
            .event_x = event.event_x,
            .event_y = event.event_y,
            .state = event.state,
        };
    }
};

fn buttonFromX11(button: u8) display.Button {
    return switch (button) {
        1 => .left,
        2 => .middle,
        3 => .right,
        else => @fromBackingInt(@intCast(button)),
    };
}

fn buttonsFromX11(state: x11.KeyButtonMask) display.Buttons {
    return .{ .left = state.button1, .middle = state.button2, .right = state.button3 };
}

/// RESOURCE_MANAGER's chunks are this big, and with a reply's header fit in
/// the read buffer.
const resource_chunk_size = 2048;
comptime {
    std.debug.assert(resource_chunk_size % 4 == 0 and resource_chunk_size + 32 <= display.read_buffer_size);
}

/// Finds Xft.dpi in RESOURCE_MANAGER, fed in chunks that can split a line.
pub const ResourceLine = struct {
    /// The start of the line, as much as fits: enough for its name.
    start: [32]u8 = undefined,
    len: usize = 0,
    /// The line went past start.
    long: bool = false,
    dpi: ?f32 = null,

    /// The dpi of the last Xft.dpi line the chunk ended, so far.
    fn feed(line: *ResourceLine, chunk: []const u8) ?f32 {
        for (chunk) |byte| {
            if (byte == '\n') {
                line.end();
                continue;
            }
            if (line.len < line.start.len) {
                line.start[line.len] = byte;
                line.len += 1;
            } else line.long = true;
        }
        return line.dpi;
    }

    /// The dpi once the last chunk was fed, which can end without a
    /// newline.
    fn finish(line: *ResourceLine) ?f32 {
        line.end();
        return line.dpi;
    }

    fn end(line: *ResourceLine) void {
        defer line.* = .{ .dpi = line.dpi };
        if (line.long) return;
        const text = line.start[0..line.len];
        const name = "Xft.dpi:";
        if (!std.mem.startsWith(u8, text, name)) return;
        const value = std.mem.trim(u8, text[name.len..], " \t");
        const dpi = std.fmt.parseFloat(f32, value) catch return;
        if (dpi > 0) line.dpi = dpi;
    }
};

test ResourceLine {
    var line: ResourceLine = .{};
    try std.testing.expectEqual(null, line.feed("Xcursor.size: 24\nXft.d"));
    try std.testing.expectEqual(144, line.feed("pi:\t144\nXft.antialias: 1\n"));
    try std.testing.expectEqual(144, line.finish());
    line = .{};
    try std.testing.expectEqual(null, line.feed("Xft.dpi: 120"));
    try std.testing.expectEqual(120, line.finish());
}

/// left_ptr in the cursor font; its mask is the glyph after it.
const xc_left_ptr = 68;

/// CreateGlyphCursor (core opcode 94, which zigx doesn't wrap): black on
/// white, from the font's glyph and the mask glyph after it.
fn createGlyphCursor(sink: *x11.RequestSink, cursor: x11.Cursor, font: x11.Font, glyph: u16) error{WriteFailed}!void {
    const len = 32;
    var request: [len]u8 = undefined;
    const endian = builtin.cpu.arch.endian();
    request[0..2].* = .{ 94, 0 };
    std.mem.writeInt(u16, request[2..4], len / 4, endian);
    std.mem.writeInt(u32, request[4..8], @backingInt(cursor), endian);
    std.mem.writeInt(u32, request[8..12], @backingInt(font), endian);
    std.mem.writeInt(u32, request[12..16], @backingInt(font), endian);
    std.mem.writeInt(u16, request[16..18], glyph, endian);
    std.mem.writeInt(u16, request[18..20], glyph + 1, endian);
    for ([_]u16{ 0, 0, 0, 0xffff, 0xffff, 0xffff }, 0..) |color, i| std.mem.writeInt(u16, request[20 + 2 * i ..][0..2], color, endian);
    try sink.writer.writeAll(&request);
    sink.sequence +%= 1;
}

pub fn Connection(comptime config: display.Config) type {
    return struct {
        io: std.Io,
        stream: std.Io.net.Stream,
        /// The app's, so they stay put when the connection moves.
        stream_reader: *std.Io.net.Stream.Reader,
        stream_writer: *std.Io.net.Stream.Writer,
        sink: x11.RequestSink,
        pointer: bool,
        /// Window i is id i.
        ids: x11.IdRange,
        root: x11.Window,
        visual: x11.Visual,
        white_pixel: u32,
        black_pixel: u32,
        /// The root window's, which the app's windows have.
        depth: u8,
        /// Null once the setup requests' replies are read, before .ready.
        setup: ?Setup,
        // set by the time of .ready
        wm_protocols: x11.Atom,
        wm_delete_window: x11.Atom,
        net_wm_name: x11.Atom,
        utf8_string: x11.Atom,
        /// Xft.dpi in the root window's RESOURCE_MANAGER over 96, or 1
        /// without one. Set by the time of .ready.
        scale: f32,
        /// RESOURCE_MANAGER's line being read, carried from one reply's
        /// chunk to the next: just enough to tell whether it's Xft.dpi's.
        resource_line: ResourceLine,
        /// Null without MIT-SHM 1.2, the version with AttachFd.
        shm: ?x11.Extension,
        present: ?x11.Extension,
        /// Null without DRI3.
        dri3: ?Dri3,
        /// Window i's state is windows[i], races[i] and buffers[i], and
        /// max_window_images from i * max_window_images in each of the
        /// per-image slices.
        windows: []Window,
        /// The window's syncs still to come. Another client destroying a
        /// window starts a race: messages naming the window's ids, until the
        /// reply to the sync sent with .destroyed, are for requests sent
        /// before it, so they're the old window's, also once the app creates
        /// it again.
        races: []u8,
        /// The requests this library sent to make the server send a message
        /// past a race, whose replies are still to come, oldest first. Other
        /// replies are the app's.
        syncs: Syncs,
        /// The last renderer connectRenderer made a connection for, the top
        /// 8 bits of its Present serials, never app_generation.
        renderer_generation: u8 = app_generation,
        buffers: []Buffers,
        max_window_images: u8,
        /// Where each image starts in the window's memfd.
        image_offsets: []u32,
        /// Each image's pixmap's present's serial until its IdleNotify, 0
        /// while it's idle. An IdleNotify for a pixmap freed and made again
        /// under the same id has an older serial.
        image_serials: []u32,
        /// The ids of the pixmaps writePresent copies the images into, set at
        /// connect: X servers often don't share pixmaps with clients, as
        /// ShmCreatePixmap would need.
        image_pixmaps: []u32,
        gc_created: bool = false,
        /// The low 24 bits of writePresent's last serial, never 0.
        present_count: u24 = 0,

        const Self = @This();

        /// Room for the connection's per-window state, each slice
        /// storageCount long. The app's, so it stays put when the connection
        /// moves.
        pub const Storage = struct {
            windows: []Window,
            races: []u8,
            buffers: []Buffers,
            syncs: []Sync,
            image_offsets: []u32,
            image_serials: []u32,
            image_pixmaps: []u32,
        };
        pub const StorageField = std.meta.FieldEnum(Storage);

        pub fn storageCount(counts: display.Counts, field: StorageField) usize {
            return switch (field) {
                .windows, .races, .buffers => counts.windows,
                .syncs => 2 * @as(usize, counts.windows),
                .image_offsets, .image_serials, .image_pixmaps => @as(usize, counts.windows) * counts.max_window_images,
            };
        }

        pub fn Arrays(comptime counts: display.Counts) type {
            return struct {
                windows: [storageCount(counts, .windows)]Window,
                races: [storageCount(counts, .races)]u8,
                buffers: [storageCount(counts, .buffers)]Buffers,
                syncs: [storageCount(counts, .syncs)]Sync,
                image_offsets: [storageCount(counts, .image_offsets)]u32,
                image_serials: [storageCount(counts, .image_serials)]u32,
                image_pixmaps: [storageCount(counts, .image_pixmaps)]u32,

                pub fn storage(arrays: *@This()) Storage {
                    var result: Storage = undefined;
                    inline for (@typeInfo(Storage).@"struct".field_names) |name| {
                        @field(result, name) = &@field(arrays, name);
                    }
                    return result;
                }
            };
        }

        pub const Buffers = struct {
            count: u8 = 0,
            size: display.WindowSize = undefined,
        };

        /// The window's part of one of the per-image slices.
        fn windowSlice(c: *const Self, slice: []u32, id: config.WindowId) []u32 {
            return slice[@as(usize, @backingInt(id)) * c.max_window_images ..][0..c.max_window_images];
        }

        /// A GetInputFocus whose reply comes after every message of the
        /// window's race.
        pub const Sync = struct {
            sequence: u16,
            window: config.WindowId,
        };

        /// Two per window: one destroyed, created again and destroyed again
        /// before the first sync's reply. More fails.
        const Syncs = struct {
            items: []Sync,
            len: usize = 0,

            fn push(syncs: *Syncs, err: *display.EventError, sync: Sync) error{Error}!void {
                if (syncs.len == syncs.items.len) {
                    err.* = .{ .x11_unexpected = .print(
                        "{d} races at once, for {d} windows",
                        .{ syncs.len + 1, syncs.items.len / 2 },
                    ) };
                    return error.Error;
                }
                syncs.items[syncs.len] = sync;
                syncs.len += 1;
            }

            /// The oldest sync, which it takes, if the reply is to it.
            fn take(syncs: *Syncs, sequence: u16) ?Sync {
                if (syncs.len == 0 or syncs.items[0].sequence != sequence) return null;
                const sync = syncs.items[0];
                std.mem.copyForwards(Sync, syncs.items[0 .. syncs.len - 1], syncs.items[1..syncs.len]);
                syncs.len -= 1;
                return sync;
            }
        };

        /// The ids this library uses: window i is id i, its Present events'
        /// window_count + i, the MIT-SHM segment of its buffers
        /// 2 * window_count + i and their pixmaps after all the segments,
        /// then the GC that copies the images into the pixmaps, and with
        /// pointer, the cursor and the cursor font it's made from. appId
        /// gives the app the rest.
        /// readSetup checks the X server gave this many ids, so each fits
        /// its range.
        fn libraryIds(c: *const Self) usize {
            return c.gcIdIndex() + 1 + 2 * @as(usize, @intFromBool(c.pointer));
        }

        fn gcIdIndex(c: *const Self) usize {
            return c.windows.len * (3 + @as(usize, c.max_window_images));
        }

        /// An id for the app's own resources, from the top of the range,
        /// which this library doesn't use. index counts from 0.
        pub fn appId(c: *const Self, index: u32) x11.Resource {
            if (index >= c.ids.capacity() - c.libraryIds()) std.debug.panic(
                "app id {d}, but the X server gave {d} ids and the display library uses {d}",
                .{ index, c.ids.capacity(), c.libraryIds() },
            );
            return c.ids.addAssumeCapacity(@intCast(c.ids.capacity() - 1 - index));
        }

        fn cursorId(c: *const Self) x11.Cursor {
            return @fromBackingInt(@backingInt(c.ids.addAssumeCapacity(@intCast(c.gcIdIndex() + 1))));
        }

        fn cursorFontId(c: *const Self) x11.Font {
            return @fromBackingInt(@backingInt(c.ids.addAssumeCapacity(@intCast(c.gcIdIndex() + 2))));
        }

        fn gcId(c: *const Self) x11.GraphicsContext {
            return c.ids.addAssumeCapacity(@intCast(c.gcIdIndex())).graphicsContext();
        }

        fn segId(c: *const Self, id: config.WindowId) u32 {
            return @backingInt(c.ids.addAssumeCapacity(@intCast(2 * c.windows.len + @backingInt(id))));
        }

        /// The index of the window's image whose pixmap it is, if it's one.
        fn pixmapIndex(c: *const Self, id: config.WindowId, pixmap: x11.Pixmap) ?usize {
            const offset = c.ids.offset(@fromBackingInt(@backingInt(pixmap))) orelse return null;
            const first = 3 * c.windows.len + @as(usize, @backingInt(id)) * c.max_window_images;
            if (offset < first or offset - first >= c.max_window_images) return null;
            return offset - first;
        }

        fn pixmapId(c: *const Self, id: config.WindowId, index: usize) x11.Pixmap {
            return c.ids.addAssumeCapacity(@intCast(3 * c.windows.len + @as(usize, @backingInt(id)) * c.max_window_images + index)).pixmap();
        }

        /// This library never destroys a window: window i is id i, and its
        /// Present events' is window_count + i, for as long as the connection
        /// lasts, and created again under them if another client destroys
        /// it.
        pub const Window = union(enum) {
            not_created,
            /// The PropertyNotify of the WM_PROTOCOLS writeCreateWindow sets
            /// says the server made it, and the app gets .created then. The
            /// server sends nothing else for the window before it.
            create_sent: display.WindowSize,
            /// The size as last reported to the app.
            created: display.WindowSize,
            /// Another client destroyed it, and the app got .destroyed. The
            /// server sends nothing for it after its DestroyNotify.
            destroyed,
        };

        /// Does the setup handshake with blocking IO through io.
        pub fn connect(
            err: *display.ConnectError,
            env: *const Environment,
            io: std.Io,
            stream_reader: *std.Io.net.Stream.Reader,
            stream_writer: *std.Io.net.Stream.Writer,
            counts: display.Counts,
            storage: Storage,
            options: display.ConnectOptions,
        ) error{Error}!Self {
            inline for (@typeInfo(Storage).@"struct".field_names) |name| {
                const count = storageCount(counts, @field(StorageField, name));
                if (@field(storage, name).len != count) std.debug.panic(
                    "storage for {d} windows has {d} " ++ name ++ ", not {d}",
                    .{ counts.windows, @field(storage, name).len, count },
                );
            }
            stream_reader.*, _ = x11.draft.connect(
                io,
                env.display,
                env.auth,
                stream_reader.interface.buffer,
            ) catch |e| {
                err.* = .{ .x11_connect = e };
                return error.Error;
            };
            const stream = stream_reader.stream;
            errdefer x11.disconnect(io, stream);
            stream_writer.* = stream.writer(io, stream_writer.interface.buffer);
            var c: Self = .{
                .io = io,
                .stream = stream,
                .stream_reader = stream_reader,
                .stream_writer = stream_writer,
                .sink = .{ .writer = &stream_writer.interface },
                .pointer = options.pointer,
                .ids = undefined,
                .root = undefined,
                .visual = undefined,
                .white_pixel = undefined,
                .black_pixel = undefined,
                .depth = undefined,
                .setup = undefined,
                .wm_protocols = undefined,
                .wm_delete_window = undefined,
                .net_wm_name = undefined,
                .utf8_string = undefined,
                .scale = 1,
                .resource_line = .{},
                .shm = undefined,
                .present = undefined,
                .dri3 = undefined,
                .windows = storage.windows,
                .races = storage.races,
                .buffers = storage.buffers,
                .max_window_images = counts.max_window_images,
                .image_offsets = storage.image_offsets,
                .image_serials = storage.image_serials,
                .image_pixmaps = storage.image_pixmaps,
                .syncs = .{ .items = storage.syncs },
            };
            @memset(c.windows, .not_created);
            @memset(c.races, 0);
            @memset(c.buffers, .{});
            @memset(c.image_serials, 0);
            c.readSetup(&c.stream_reader.interface) catch |e| {
                err.* = .{ .x11_setup = e };
                return error.Error;
            };
            for (c.image_pixmaps, 0..) |*pixmap, index| {
                pixmap.* = @backingInt(c.pixmapId(
                    @fromBackingInt(@intCast(index / c.max_window_images)),
                    index % c.max_window_images,
                ));
            }
            return c;
        }

        /// Reads the setup reply and writes the setup requests, whose replies
        /// handleBufferedEvents reads.
        fn readSetup(c: *Self, reader: *std.Io.Reader) (Errors || error{Unsupported})!void {
            const setup_header = try x11.readSetupSuccess(reader);
            var setup_source: x11.Source = .initFinishSetup(reader, &setup_header);
            var setup_reader: x11.SetupReader = .init(&setup_header);
            // indexed by depth, a CARD8; the formats come before the screens
            var bits_per_pixel: [256]?u8 = @splat(null);
            const screen = while (try setup_reader.next(&setup_source)) |item| switch (item) {
                .format => |f| {
                    if (bits_per_pixel[f.format.depth] != null) {
                        std.log.err(
                            "the X server has two pixmap formats of depth {d}",
                            .{f.format.depth},
                        );
                        return error.Protocol;
                    }
                    bits_per_pixel[f.format.depth] = f.format.bits_per_pixel;
                },
                .screen => |s| break s.header,
                .vendor, .depth, .visual => {},
            } else {
                std.log.err("the X server has no screen", .{});
                return error.Unsupported;
            };
            try setup_reader.discardRemaining(&setup_source);
            const root_bits_per_pixel = bits_per_pixel[screen.root_depth] orelse {
                std.log.err(
                    "the X server has no pixmap format of depth {d}",
                    .{screen.root_depth},
                );
                return error.Protocol;
            };
            // renderers draw blue, green, red and an unused byte
            if (root_bits_per_pixel != 32) {
                std.log.err(
                    "the X server's pixmaps of depth {d} have {d} bits per pixel, not 32",
                    .{ screen.root_depth, root_bits_per_pixel },
                );
                return error.Unsupported;
            }
            c.root = screen.root;
            c.depth = screen.root_depth;
            c.visual = screen.root_visual;
            c.white_pixel = screen.white_pixel;
            c.black_pixel = screen.black_pixel;
            c.ids = try x11.IdRange.init(
                setup_header.resource_id_base,
                setup_header.resource_id_mask,
            );
            if (c.ids.capacity() < c.libraryIds()) {
                std.log.err("the X server gave {} ids, the app's {} windows need {}", .{
                    c.ids.capacity(),
                    c.windows.len,
                    c.libraryIds(),
                });
                return error.Unsupported;
            }
            var sequences: std.EnumArray(Setup.Request, u16) = .initUndefined();
            try c.sink.QueryExtension(x11.shm.name);
            sequences.set(.shm_extension, c.sink.sequence);
            try c.sink.QueryExtension(x11.present.name);
            sequences.set(.present_extension, c.sink.sequence);
            try c.sink.QueryExtension(x11.dri3.name);
            sequences.set(.dri3_extension, c.sink.sequence);
            try c.sink.InternAtom(.{
                .only_if_exists = false,
                .name = .initComptime("WM_PROTOCOLS"),
            });
            sequences.set(.wm_protocols, c.sink.sequence);
            try c.sink.InternAtom(.{
                .only_if_exists = false,
                .name = .initComptime("WM_DELETE_WINDOW"),
            });
            sequences.set(.wm_delete_window, c.sink.sequence);
            try c.sink.InternAtom(.{
                .only_if_exists = false,
                .name = .initComptime("_NET_WM_NAME"),
            });
            sequences.set(.net_wm_name, c.sink.sequence);
            try c.sink.InternAtom(.{
                .only_if_exists = false,
                .name = .initComptime("UTF8_STRING"),
            });
            sequences.set(.utf8_string, c.sink.sequence);
            if (c.pointer) {
                // the arrow: without a cursor of its own, a window shows the
                // root window's, which some servers (MobaXterm) draw with its
                // hotspot away from where it appears to point
                const font = c.cursorFontId();
                try c.sink.OpenFont(font, .initComptime("cursor"));
                try createGlyphCursor(&c.sink, c.cursorId(), font, xc_left_ptr);
                try c.sink.CloseFont(font);
            }
            try c.sink.writer.flush();
            c.setup = .{ .next = .shm_extension, .sequences = sequences };
        }

        /// Reads the reply to the setup request next, returning .ready after
        /// the last.
        fn readSetupReply(
            c: *Self,
            err: *display.EventError,
            source: *x11.Source,
            reply: x11.servermsg.Reply,
            message: []const u8,
        ) HandleErrors!?display.configure(config).Event {
            const setup = if (c.setup) |*setup| setup else {
                if (c.syncs.take(reply.sequence)) |sync| {
                    c.races[@backingInt(sync.window)] -= 1;
                    try source.discardRemaining();
                    return null;
                }
                return .{ .x11_reply = .{ .sequence = reply.sequence, .message = message } };
            };
            if (reply.sequence != setup.sequences.get(setup.next)) {
                err.* = .{ .x11_reply_out_of_order = .{
                    .sequence = reply.sequence,
                    .expected = setup.sequences.get(setup.next),
                } };
                return error.Error;
            }
            switch (setup.next) {
                .shm_extension => {
                    const ext, _ = try source.readReplyFull(reply, .QueryExtension);
                    c.shm = try x11.Extension.init(ext);
                    if (c.shm) |shm| {
                        // the app flushes it
                        try x11.shm.request.QueryVersion(&c.sink, shm.opcode_base);
                        setup.sequences.set(.shm_version, c.sink.sequence);
                    }
                    setup.next = .present_extension;
                },
                .present_extension => {
                    const ext, _ = try source.readReplyFull(reply, .QueryExtension);
                    c.present = try x11.Extension.init(ext);
                    setup.next = .dri3_extension;
                },
                .dri3_extension => {
                    const ext, _ = try source.readReplyFull(reply, .QueryExtension);
                    const dri3_extension = try x11.Extension.init(ext);
                    c.dri3 = if (dri3_extension) |extension| .{
                        .extension = extension,
                        .modifiers = undefined,
                    } else null;
                    if (dri3_extension) |extension| {
                        // the app flushes it
                        try x11.dri3.queryVersion(
                            &c.sink,
                            extension.opcode_base,
                            x11.dri3.modifiers_version.major,
                            x11.dri3.modifiers_version.minor,
                        );
                        setup.sequences.set(.dri3_version, c.sink.sequence);
                    }
                    setup.next = .wm_protocols;
                },
                .wm_protocols => {
                    const atom, _ = try source.readReplyFull(reply, .InternAtom);
                    c.wm_protocols = atom.atom;
                    setup.next = .wm_delete_window;
                },
                .wm_delete_window => {
                    const atom, _ = try source.readReplyFull(reply, .InternAtom);
                    c.wm_delete_window = atom.atom;
                    setup.next = .net_wm_name;
                },
                .net_wm_name => {
                    const atom, _ = try source.readReplyFull(reply, .InternAtom);
                    c.net_wm_name = atom.atom;
                    setup.next = .utf8_string;
                },
                .utf8_string => {
                    const atom, _ = try source.readReplyFull(reply, .InternAtom);
                    c.utf8_string = atom.atom;
                    if (c.shm != null) {
                        setup.next = .shm_version;
                    } else if (c.dri3 != null) {
                        setup.next = .dri3_version;
                    } else {
                        try c.writeResourceManager(setup, 0);
                    }
                },
                .shm_version => {
                    const version, _ = try source.readReplyFull(reply, .shm_QueryVersion);
                    const have: x11.shm.Version = .{
                        .major = version.major,
                        .minor = version.minor,
                    };
                    if (!have.atLeast(x11.shm.attach_fd_version)) c.shm = null;
                    if (c.dri3 != null) {
                        setup.next = .dri3_version;
                    } else {
                        try c.writeResourceManager(setup, 0);
                    }
                },
                .dri3_version => {
                    const version, _ = try source.readReplyFull(reply, .dri3_QueryVersion);
                    const have: x11.dri3.Version = .{
                        .major = version.major,
                        .minor = version.minor,
                    };
                    c.dri3.?.modifiers = have.atLeast(x11.dri3.modifiers_version);
                    try c.writeResourceManager(setup, 0);
                },
                .resource_manager => {
                    const property, const format = try source.readReplyHeader(reply, .GetProperty);
                    // None: no RESOURCE_MANAGER, so no Xft.dpi
                    if (@backingInt(property.type) != 0) {
                        if (property.type != .STRING or format != 8) {
                            err.* = .{ .x11_unexpected = .print(
                                "RESOURCE_MANAGER of type {d}, format {d}",
                                .{ @backingInt(property.type), format },
                            ) };
                            return error.Error;
                        }
                        var chunk: [resource_chunk_size]u8 = undefined;
                        const len = property.value_size_in_format_units;
                        if (len > chunk.len) return error.Protocol;
                        try source.readReply(chunk[0..len]);
                        if (c.resource_line.feed(chunk[0..len])) |dpi| c.scale = dpi / 96;
                        // the value is padded to 4 bytes
                        try source.discardRemaining();
                        if (property.bytes_after != 0) {
                            const offset = setup.resource_offset + @as(u32, @intCast(len / 4));
                            try c.writeResourceManager(setup, offset);
                            return null;
                        }
                        if (c.resource_line.finish()) |dpi| c.scale = dpi / 96;
                    }
                    c.setup = null;
                    return .ready;
                },
            }
            return null;
        }

        /// Asks for the chunk of RESOURCE_MANAGER at offset, in 4-byte
        /// units, which handleBufferedEvents reads next. The app flushes it.
        fn writeResourceManager(c: *Self, setup: *Setup, offset: u32) error{WriteFailed}!void {
            try c.sink.GetProperty(c.root, .{
                .property = .RESOURCE_MANAGER,
                .type = .STRING,
                .offset = offset,
                .len = resource_chunk_size / 4,
                .delete = false,
            });
            setup.sequences.set(.resource_manager, c.sink.sequence);
            setup.resource_offset = offset;
            setup.next = .resource_manager;
        }

        /// Opens a second connection to the X server, for a renderer that
        /// presents into the app's windows from it, which then reports only
        /// that renderer's presents. The caller owns its fd.
        pub fn connectRenderer(
            c: *Self,
            err: *display.ConnectError,
            env: *const Environment,
        ) error{Error}!RendererConnection {
            var read_buffer: [display.read_buffer_size]u8 = undefined;
            var stream_reader: std.Io.net.Stream.Reader = undefined;
            stream_reader, _ = x11.draft.connect(
                c.io,
                env.display,
                env.auth,
                &read_buffer,
            ) catch |e| {
                err.* = .{ .x11_connect = e };
                return error.Error;
            };
            errdefer x11.disconnect(c.io, stream_reader.stream);
            const renderer_setup = readRendererSetup(&stream_reader.interface) catch |e| {
                err.* = .{ .x11_setup = e };
                return error.Error;
            };
            c.renderer_generation +%= 1;
            if (c.renderer_generation == app_generation) c.renderer_generation +%= 1;
            return .{
                .socket = stream_reader.stream.socket.handle,
                .resource_id_base = @backingInt(renderer_setup.resource_id_base),
                .resource_id_mask = @backingInt(renderer_setup.resource_id_mask),
                .present_serial_base = @as(u32, c.renderer_generation) << 24,
            };
        }

        pub fn close(c: *const Self) void {
            x11.disconnect(c.io, c.stream);
        }

        /// Once for each window, and again once it's destroyed.
        pub fn writeCreateWindow(
            c: *Self,
            id: config.WindowId,
            size: display.WindowSize,
        ) error{WriteFailed}!void {
            if (c.setup != null) std.debug.panic("writeCreateWindow before .ready", .{});
            switch (c.windows[@backingInt(id)]) {
                .not_created, .destroyed => {},
                .create_sent, .created => std.debug.panic(
                    "writeCreateWindow of window {d}, which is created",
                    .{@backingInt(id)},
                ),
            }
            const window = c.ids.addAssumeCapacity(@intCast(@backingInt(id))).window();
            try c.sink.CreateWindow(.{
                .window_id = window,
                .parent_window_id = c.root,
                .depth = 0,
                .x = 0,
                .y = 0,
                .width = size.width,
                .height = size.height,
                .border_width = 0,
                .class = .input_output,
                .visual_id = c.visual,
            }, .{
                .event_mask = .{
                    .StructureNotify = 1,
                    .PropertyChange = 1,
                    .ButtonPress = @intFromBool(c.pointer),
                    .ButtonRelease = @intFromBool(c.pointer),
                    .PointerMotion = @intFromBool(c.pointer),
                },
                .cursor = if (c.pointer) c.cursorId() else .none,
            });
            // the server sends it for every present into the window, so
            // the renderer's presents come back as .shown
            if (c.present) |present| try x11.present.selectInput(
                &c.sink,
                present.opcode_base,
                // readSetup checks there are 2 ids per window
                @backingInt(c.ids.addAssumeCapacity(@intCast(c.windows.len + @backingInt(id)))),
                window,
                // idle for the app's own presents, .x11_pixmap_idle
                .{ .complete_notify = true, .idle_notify = true },
            );
            try c.sink.ChangeProperty(
                .replace,
                window,
                c.wm_protocols,
                .ATOM,
                u32,
                .init(&[_]u32{@backingInt(c.wm_delete_window)}, 1),
            );
            c.windows[@backingInt(id)] = .{ .create_sent = size };
        }

        pub fn writeShowWindow(c: *Self, id: config.WindowId) error{WriteFailed}!void {
            try c.sink.MapWindow(c.windowId(id, "writeShowWindow"));
        }

        /// As _NET_WM_NAME, and as WM_NAME for window managers without it,
        /// which takes Latin-1: there, the title's bytes past ASCII are
        /// wrong.
        pub fn writeSetTitle(c: *Self, id: config.WindowId, title: []const u8) error{WriteFailed}!void {
            const window = c.windowId(id, "writeSetTitle");
            const len = std.math.cast(u16, title.len) orelse std.debug.panic(
                "a title of {d} bytes, the most is {d}",
                .{ title.len, std.math.maxInt(u16) },
            );
            try c.sink.ChangeProperty(.replace, window, c.net_wm_name, c.utf8_string, u8, .init(title.ptr, len));
            try c.sink.ChangeProperty(.replace, window, .WM_NAME, .STRING, u8, .init(title.ptr, len));
        }

        pub fn writeWindowBuffers(
            c: *Self,
            id: config.WindowId,
            images: display.WindowImages,
        ) error{WriteFailed}!?display.WindowBuffers {
            const window = c.windowId(id, "writeWindowBuffers");
            const shm = c.shm orelse std.debug.panic(
                "writeWindowBuffers on an X server without MIT-SHM 1.2, see checkPresent",
                .{},
            );
            const memory = switch (images.memory) {
                .shm => |*memory| memory,
                .dmabuf => std.debug.panic("X11 windows take shm images only", .{}),
            };
            if (memory.offsets.len == 0 or memory.offsets.len > c.max_window_images) std.debug.panic(
                "{d} images for a window, which takes 1 to {d}",
                .{ memory.offsets.len, c.max_window_images },
            );
            // ShmPutImage's rows are the server's, 4 bytes a pixel at depth
            // 24 and 32
            if (memory.stride != @as(u32, images.width) * 4) std.debug.panic(
                "images {d} wide with a stride of {d} bytes, X11 takes {d}",
                .{ images.width, memory.stride, @as(u32, images.width) * 4 },
            );
            const buffers = &c.buffers[@backingInt(id)];
            const seg = c.segId(id);
            if (buffers.count != 0) {
                for (0..buffers.count) |index| try c.sink.FreePixmap(c.pixmapId(id, index));
                try x11.shm.request.Detach(&c.sink, shm.opcode_base, @fromBackingInt(seg));
            }
            buffers.count = 0;
            if (!c.gc_created) {
                try c.sink.CreateGc(c.gcId(), c.root.drawable(), .{});
                c.gc_created = true;
            }
            try c.writeShmAttachFd(shm.opcode_base, seg, memory.memfd);
            for (memory.offsets, 0..) |offset, index| {
                const pixmap = c.pixmapId(id, index);
                try c.sink.CreatePixmap(pixmap, window.drawable(), .{
                    .depth = c.pixmapDepth(),
                    .width = images.width,
                    .height = images.height,
                });
                c.windowSlice(c.image_offsets, id)[index] = offset;
            }
            buffers.size = .{ .width = images.width, .height = images.height };
            buffers.count = @intCast(memory.offsets.len);
            @memset(c.windowSlice(c.image_serials, id), 0);
            return .{ .ids = c.windowSlice(c.image_pixmaps, id)[0..buffers.count], .explicit_sync = null };
        }

        pub fn writePresent(c: *Self, id: config.WindowId, index: u32) error{WriteFailed}!void {
            const window = c.windowId(id, "writePresent");
            const buffers = &c.buffers[@backingInt(id)];
            if (index >= buffers.count) std.debug.panic(
                "writePresent of buffer {d} of window {d}, which has {d}",
                .{ index, @backingInt(id), buffers.count },
            );
            const present = c.present orelse std.debug.panic(
                "writePresent on an X server without Present, see checkPresent",
                .{},
            );
            const size = buffers.size;
            try x11.shm.request.PutImage(&c.sink, c.shm.?.opcode_base, .{
                .drawable = c.pixmapId(id, index).drawable(),
                .gc_id = c.gcId(),
                .total_width = size.width,
                .total_height = size.height,
                .src_width = size.width,
                .src_height = size.height,
                .dst_x = 0,
                .dst_y = 0,
                .depth = c.pixmapDepth(),
                .format = .z_pixmap,
                .send_event = false,
                .seg = @fromBackingInt(c.segId(id)),
                .offset = c.windowSlice(c.image_offsets, id)[index],
            });
            c.present_count +%= 1;
            if (c.present_count == 0) c.present_count = 1;
            const serial = app_present_serial_base | c.present_count;
            try x11.present.presentPixmap(&c.sink, present.opcode_base, window, c.pixmapId(id, index), serial, .{}, 0, 0, 0);
            c.windowSlice(c.image_serials, id)[index] = serial;
        }

        fn pixmapDepth(c: *const Self) x11.Depth {
            return x11.Depth.init(c.depth) orelse std.debug.panic("the root window has depth {d}", .{c.depth});
        }

        /// Passes the fd with the request, in a sendmsg of its own after
        /// what's buffered, so the server takes them in order.
        fn writeShmAttachFd(c: *Self, opcode: u8, seg: u32, fd: std.os.linux.fd_t) error{WriteFailed}!void {
            var request: [12]u8 = undefined;
            request[0..4].* = .{ opcode, @backingInt(x11.shm.Opcode.AttachFd), request.len / 4, 0 };
            std.mem.writeInt(u32, request[4..8], seg, builtin.cpu.arch.endian());
            // read-only: the server only reads the images
            request[8..12].* = .{ 1, 0, 0, 0 };
            try c.sink.writer.flush();
            const Cmsg = extern struct {
                len: usize = @offsetOf(@This(), "fd") + @sizeOf(std.os.linux.fd_t),
                level: c_int = std.os.linux.SOL.SOCKET,
                type: c_int = std.os.linux.SCM.RIGHTS,
                fd: std.os.linux.fd_t,
                _padding: [4]u8 = @splat(0),
            };
            const cmsg: Cmsg = .{ .fd = fd };
            const result = c.io.operate(.{ .net_write = .{
                .socket_handle = c.stream.socket.handle,
                .data = &.{&request},
                .control = std.mem.asBytes(&cmsg)[0..cmsg.len],
            } }) catch |e| {
                c.stream_writer.err = e;
                return error.WriteFailed;
            };
            const sent = result.net_write catch |e| {
                c.stream_writer.err = e;
                return error.WriteFailed;
            };
            // a blocking unix socket sends a message this small whole
            if (sent != request.len) std.debug.panic("sent {d} of ShmAttachFd's {d} bytes", .{ sent, request.len });
            c.sink.sequence +%= 1;
        }

        /// The Present serials for the app's own presents into its windows,
        /// whose CompleteNotify is .shown and IdleNotify .x11_pixmap_idle:
        /// the low 24 bits count, and the top 8 are this.
        pub const app_present_serial_base: u32 = @as(u32, app_generation) << 24;

        pub fn handleBufferedEvents(
            c: *Self,
            err: *display.EventError,
        ) error{Error}!?display.configure(config).Event {
            const buffered_reader = &c.stream_reader.interface;
            while (true) {
                const buffered = buffered_reader.buffered();
                const size = x11.serverMsgSize(buffered) orelse return null;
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
                var source: x11.Source = .initAfterSetup(&reader);
                if (c.handleMessage(err, &source, buffered[0..size]) catch |e| switch (e) {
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
            source: *x11.Source,
            /// The whole message, which stays in the read buffer until the
            /// next fillMore.
            message: []const u8,
        ) HandleErrors!?display.configure(config).Event {
            const kind = try source.readKind();
            switch (kind) {
                .ClientMessage => {
                    const event = try source.read2(.ClientMessage);
                    const protocol = std.mem.readInt(
                        u32,
                        event.data[0..4],
                        builtin.cpu.arch.endian(),
                    );
                    if (event.type == c.wm_protocols and
                        event.format == 32 and
                        protocol == @backingInt(c.wm_delete_window))
                    {
                        const id = try c.createdWindow(err, event.window, "ClientMessage") orelse
                            return null;
                        return .{ .close = id };
                    }
                },
                // a request this library sent was wrong, or raced another
                // client destroying the window it named
                .Error => {
                    const x11_error = try source.read2(.Error);
                    if (c.setup != null) {
                        err.* = .{ .x11_setup_error = x11_error };
                        return error.Error;
                    }
                    switch (x11_error.code) {
                        .window, .drawable => if (c.raceError(x11_error)) {
                            std.log.debug(
                                "ignoring X11 error for a window another client destroyed: {f}",
                                .{x11_error},
                            );
                            return null;
                        },
                        else => {},
                    }
                    return .{ .x11_error = x11_error };
                },
                // The WM_PROTOCOLS property writeCreateWindow sets: the
                // server has made the window, so other connections can use
                // it. Other properties change as the window manager manages
                // the window.
                .PropertyNotify => {
                    const event = try source.read2(.PropertyNotify);
                    const id = try c.windowFromX11(err, event.window);
                    if (c.oldWindowMessage(id)) return null;
                    const state = &c.windows[@backingInt(id)];
                    switch (state.*) {
                        .not_created => {
                            err.* = .{ .x11_event_before_created = .{
                                .window = event.window,
                                .event = "PropertyNotify",
                            } };
                            return error.Error;
                        },
                        .create_sent => |size| {
                            if (event.atom != c.wm_protocols or event.state != .new_value) {
                                err.* = .{ .x11_event_before_created = .{
                                    .window = event.window,
                                    .event = "PropertyNotify",
                                } };
                                return error.Error;
                            }
                            state.* = .{ .created = size };
                            return .{ .created = .{
                                .window = id,
                                .handle = .{ .x11 = @backingInt(event.window) },
                                .size = size,
                                .scale = c.scale,
                            } };
                        },
                        .destroyed => return null,
                        .created => {
                            if (event.atom == c.wm_protocols) {
                                err.* = .{ .x11_unexpected = .print(
                                    "WM_PROTOCOLS of window {d} changed after it was set",
                                    .{@backingInt(id)},
                                ) };
                                return error.Error;
                            }
                            return null;
                        },
                    }
                },
                .ConfigureNotify => {
                    const event = try source.read2(.ConfigureNotify);
                    const id = try c.createdWindow(err, event.window, "ConfigureNotify") orelse
                        return null;
                    if (event.width == 0 or event.height == 0) {
                        err.* = .{ .x11_unexpected = .print(
                            "ConfigureNotify of window {d} at {d}x{d}",
                            .{ @backingInt(id), event.width, event.height },
                        ) };
                        return error.Error;
                    }
                    const created = &c.windows[@backingInt(id)].created;
                    const size: display.WindowSize = .{
                        .width = event.width,
                        .height = event.height,
                    };
                    // it's also sent for moves and restacks
                    if (std.meta.eql(size, created.*)) return null;
                    created.* = size;
                    return .{ .resize = .{ .window = id, .size = size } };
                },
                .DestroyNotify => {
                    const send_event = source.sendEvent();
                    const event = try source.read2(.DestroyNotify);
                    // only the server's says the window is gone
                    if (send_event) return null;
                    const id = try c.windowFromX11(err, event.window);
                    if (c.oldWindowMessage(id)) return null;
                    const state = &c.windows[@backingInt(id)];
                    switch (state.*) {
                        .not_created => {
                            err.* = .{ .x11_event_before_created = .{
                                .window = event.window,
                                .event = "DestroyNotify",
                            } };
                            return error.Error;
                        },
                        // the PropertyNotify for its WM_PROTOCOLS can't come,
                        // since the server took the ChangeProperty after
                        .create_sent, .created => {},
                        .destroyed => {
                            err.* = .{ .x11_unexpected = .print(
                                "a second DestroyNotify for window {d}",
                                .{@backingInt(id)},
                            ) };
                            return error.Error;
                        },
                    }
                    state.* = .destroyed;
                    // its reply is past every message for a request sent
                    // before the app gets .destroyed
                    c.races[@backingInt(id)] += 1;
                    try c.sink.GetInputFocus();
                    try c.syncs.push(err, .{ .sequence = c.sink.sequence, .window = id });
                    return .{ .destroyed = id };
                },
                .Reply => return c.readSetupReply(err, source, try source.read2(.Reply), message),
                .GenericEvent => {
                    const event = try source.read2(.GenericEvent);
                    if (c.present) |present| if (event.isPresentCompleteNotify(present.opcode_base)) {
                        const complete = try source.read3Full(.present_CompleteNotify);
                        const generation = complete.serial >> 24;
                        if (generation != app_generation and generation != c.renderer_generation) return null;
                        return .{
                            .shown = try c.createdWindow(
                                err,
                                complete.window,
                                "Present CompleteNotify",
                            ) orelse return null,
                        };
                    };
                    if (c.present) |present| if (event.isPresentIdleNotify(present.opcode_base)) {
                        const idle = try source.read3Full(.present_IdleNotify);
                        // a renderer's pixmaps are its own business
                        if (idle.serial >> 24 != app_generation) return null;
                        const id = try c.createdWindow(err, idle.window, "Present IdleNotify") orelse
                            return null;
                        if (c.pixmapIndex(id, idle.pixmap)) |index| {
                            // from a present into a pixmap since freed
                            const serial = &c.windowSlice(c.image_serials, id)[index];
                            if (index >= c.buffers[@backingInt(id)].count or serial.* != idle.serial) return null;
                            serial.* = 0;
                            return .{ .buffer_released = .{ .window = id, .index = @intCast(index) } };
                        }
                        return .{ .x11_pixmap_idle = .{
                            .window = id,
                            .pixmap = @backingInt(idle.pixmap),
                            .serial = idle.serial,
                        } };
                    };
                    err.* = .{ .x11_unexpected = .print("generic event {}", .{event}) };
                    return error.Error;
                },
                .ButtonPress, .ButtonRelease => {
                    if (!c.pointer) return c.ignore(source);
                    const event: ButtonEvent = if (kind == .ButtonPress)
                        .init(x11.servermsg.ButtonPress, try source.read2(.ButtonPress))
                    else
                        .init(x11.servermsg.ButtonRelease, try source.read2(.ButtonRelease));
                    const id = try c.createdWindow(err, event.event, "ButtonPress") orelse return null;
                    const action: display.PointerAction = switch (event.button) {
                        // the wheel, a press for each step
                        4, 5, 6, 7 => if (kind == .ButtonRelease) return null else .{ .scroll = switch (event.button) {
                            4 => .{ .x = 0, .y = -1 },
                            5 => .{ .x = 0, .y = 1 },
                            6 => .{ .x = -1, .y = 0 },
                            else => .{ .x = 1, .y = 0 },
                        } },
                        else => |button| if (kind == .ButtonPress) .{ .press = buttonFromX11(button) } else .{ .release = buttonFromX11(button) },
                    };
                    return .{ .pointer = .{
                        .window = id,
                        .x = event.event_x,
                        .y = event.event_y,
                        .buttons = buttonsFromX11(event.state),
                        .action = action,
                    } };
                },
                .MotionNotify => {
                    if (!c.pointer) return c.ignore(source);
                    const event = try source.read2(.MotionNotify);
                    const id = try c.createdWindow(err, event.event, "MotionNotify") orelse return null;
                    return .{ .pointer = .{
                        .window = id,
                        .x = event.event_x,
                        .y = event.event_y,
                        .buttons = buttonsFromX11(event.state),
                        .action = .motion,
                    } };
                },
                // the core protocol doesn't define them and SendEvent can't
                // send them
                .UnknownCoreEvent => {
                    err.* = .{ .x11_unexpected = .print("{f}", .{source.readFmtDropError()}) };
                    return error.Error;
                },
                // sent to every client
                .MappingNotify,
                // StructureNotify is selected for ConfigureNotify
                .UnmapNotify,
                .MapNotify,
                .ReparentNotify,
                .GravityNotify,
                .CirculateNotify,
                // this library doesn't select these, they come from another
                // client's SendEvent or from requests the app made itself
                .KeyPress,
                .KeyRelease,
                .EnterNotify,
                .LeaveNotify,
                .FocusIn,
                .FocusOut,
                .KeymapNotify,
                .Expose,
                .GraphicsExposure,
                .NoExposure,
                .VisibilityNotify,
                .CreateNotify,
                .MapRequest,
                .ConfigureRequest,
                .ResizeRequest,
                .CirculateRequest,
                .SelectionClear,
                .SelectionRequest,
                .SelectionNotify,
                .ColormapNotify,
                .ExtensionEvent,
                => return c.ignore(source),
            }
            return null;
        }

        fn ignore(c: *const Self, source: *x11.Source) HandleErrors!?display.configure(config).Event {
            _ = c;
            std.log.debug("ignoring X11 {f}", .{source.readFmtDropError()});
            // discards the rest of the message if logging is disabled
            try source.discardRemaining();
            return null;
        }

        fn windowFromX11(
            c: *const Self,
            err: *display.EventError,
            window: x11.Window,
        ) error{Error}!config.WindowId {
            if (c.ids.offset(@fromBackingInt(@backingInt(window)))) |offset| {
                if (offset < c.windows.len) return @fromBackingInt(@intCast(offset));
            }
            err.* = .{ .x11_foreign_window = window };
            return error.Error;
        }

        /// The window the event names, which the server has to have made,
        /// or null if another client destroyed it.
        fn createdWindow(
            c: *const Self,
            err: *display.EventError,
            window: x11.Window,
            comptime event: []const u8,
        ) error{Error}!?config.WindowId {
            const id = try c.windowFromX11(err, window);
            if (c.oldWindowMessage(id)) return null;
            switch (c.windows[@backingInt(id)]) {
                .not_created, .create_sent => {
                    err.* = .{ .x11_event_before_created = .{ .window = window, .event = event } };
                    return error.Error;
                },
                .created => return id,
                .destroyed => return null,
            }
        }

        /// Whether the error names a window's ids, or its Present events',
        /// for a request sent before the window was destroyed.
        fn raceError(c: *const Self, x11_error: x11.servermsg.Error) bool {
            const offset = c.ids.offset(@fromBackingInt(x11_error.generic)) orelse return false;
            if (offset >= 2 * c.windows.len) return false;
            return c.oldWindowMessage(@fromBackingInt(@intCast(offset % c.windows.len)));
        }

        /// Whether the message being handled, which names the window, is for
        /// a request sent before the window was destroyed.
        fn oldWindowMessage(c: *const Self, id: config.WindowId) bool {
            return c.races[@backingInt(id)] != 0;
        }

        fn windowId(c: *const Self, id: config.WindowId, comptime api: []const u8) x11.Window {
            return switch (c.windows[@backingInt(id)]) {
                .not_created => std.debug.panic(
                    api ++ " of window {d}, which isn't created",
                    .{@backingInt(id)},
                ),
                .create_sent, .created => c.ids.addAssumeCapacity(@intCast(@backingInt(id))).window(),
                .destroyed => std.debug.panic(
                    api ++ " of window {d} after its .destroyed",
                    .{@backingInt(id)},
                ),
            };
        }
    };
}

/// Shows message in a window, in the server's default font, on a connection
/// of its own, and returns once the user closes it.
pub fn errorDialog(
    err: *display.ErrorDialogError,
    env: *const Environment,
    io: std.Io,
    message: []const u8,
) error{Error}!void {
    var read_buffer: [display.read_buffer_size]u8 = undefined;
    var write_buffer: [display.write_buffer_size]u8 = undefined;
    var stream_reader = display.initReader(&read_buffer);
    var stream_writer = display.initWriter(&write_buffer);
    const counts: display.Counts = .{ .windows = 1, .max_window_images = 0, .max_forgotten_feedbacks = 0 };
    var arrays: DialogConnection.Arrays(counts) = undefined;
    var c = blk: {
        var connect_err: display.ConnectError = undefined;
        break :blk DialogConnection.connect(
            &connect_err,
            env,
            io,
            &stream_reader,
            &stream_writer,
            counts,
            arrays.storage(),
            .{ .pointer = false },
        ) catch {
            err.* = .{ .connect = connect_err };
            return error.Error;
        };
    };
    // closing the connection frees everything the dialog made
    defer c.close();
    showDialog(err, &c, message) catch |e| {
        err.* = switch (e) {
            error.Error => return error.Error,
            error.WriteFailed => .{ .write_failed = c.stream_writer.err.? },
            error.ReadFailed => .{ .read_failed = c.stream_reader.err.? },
            error.EndOfStream => .end_of_stream,
            error.Protocol => .x11_protocol,
            error.UnexpectedMessage => .x11_unexpected_message,
        };
        return error.Error;
    };
}

const DialogConnection = Connection(.{ .WindowId = enum { error_dialog } });

fn showDialog(err: *display.ErrorDialogError, c: *DialogConnection, message: []const u8) error{
    Error,
    WriteFailed,
    ReadFailed,
    EndOfStream,
    Protocol,
    UnexpectedMessage,
}!void {
    // connect leaves the setup replies for handleBufferedEvents
    setup: while (true) {
        try c.stream_reader.interface.fillMore();
        while (true) {
            var event_err: display.EventError = undefined;
            const event = c.handleBufferedEvents(&event_err) catch {
                err.* = .{ .event = event_err };
                return error.Error;
            } orelse break;
            switch (event) {
                .ready => break :setup,
                else => dialog_log.debug("discarding the {t} event", .{event}),
            }
        }
        try c.sink.writer.flush();
    }

    // the id after the window's and its Present events'
    if (c.ids.capacity() < 3) {
        err.* = .{ .x11_ids = c.ids.capacity() };
        return error.Error;
    }
    const gc = c.ids.addAssumeCapacity(2).graphicsContext();
    // on the root window, which has the dialog's depth, since the dialog is
    // sized from the font first
    try c.sink.CreateGc(gc, c.root.drawable(), .{
        .foreground = c.black_pixel,
        .background = c.white_pixel,
    });
    try c.sink.QueryTextExtents(gc.fontable(), .initComptime(&[_]u16{'m'}));
    try c.sink.writer.flush();
    var source: x11.Source = .initAfterSetup(&c.stream_reader.interface);
    const metrics = while (true) switch (try source.readSynchronousReplyOrEvent(c.sink.sequence)) {
        .reply => |reply| {
            const extents, _ = try source.readReplyFull(reply, .QueryTextExtents);
            break extents;
        },
        .event => {
            dialog_log.debug("discarding X11 {f}", .{source.readFmtDropError()});
            try source.discardRemaining();
        },
    };

    const char_width: usize = @intCast(metrics.overall_width);
    const ascent: usize = @intCast(metrics.font_ascent);
    const line_height = ascent + @as(usize, @intCast(metrics.font_descent));
    const margin = line_height;
    var line_count: usize = 0;
    var max_line_len: usize = 0;
    var lines = std.mem.splitScalar(u8, message, '\n');
    while (lines.next()) |line| {
        line_count += 1;
        max_line_len = @max(max_line_len, line.len);
    }
    try c.writeCreateWindow(.error_dialog, .{
        .width = @intCast(@min(max_line_len * char_width + 2 * margin, std.math.maxInt(u16))),
        .height = @intCast(@min(line_count * line_height + 2 * margin, std.math.maxInt(u16))),
    });
    const window = c.windowId(.error_dialog, "errorDialog");
    try c.sink.ChangeWindowAttributes(window, .{
        .bg_pixel = c.white_pixel,
        .event_mask = .{ .Exposure = 1 },
    });
    const title = "Error";
    try c.sink.ChangeProperty(.replace, window, .WM_NAME, .STRING, u8, .init(title, title.len));
    try c.writeShowWindow(.error_dialog);
    try c.sink.writer.flush();

    while (true) switch (try source.readKind()) {
        .Expose => {
            const event = try source.read2(.Expose);
            if (event.count != 0) continue;
            var y = margin + ascent;
            lines = std.mem.splitScalar(u8, message, '\n');
            while (lines.next()) |line| : (y += line_height) {
                // ImageText8 takes at most 255 bytes
                var rest = line;
                var x = margin;
                while (rest.len > 0) {
                    const chunk = rest[0..@min(rest.len, 255)];
                    try c.sink.ImageText8(
                        window.drawable(),
                        gc,
                        .{ .x = @intCast(x), .y = @intCast(y) },
                        .init(chunk.ptr, @intCast(chunk.len)),
                    );
                    rest = rest[chunk.len..];
                    x += chunk.len * char_width;
                }
            }
            try c.sink.writer.flush();
        },
        .ClientMessage => {
            const event = try source.read2(.ClientMessage);
            const protocol = std.mem.readInt(u32, event.data[0..4], builtin.cpu.arch.endian());
            if (event.type == c.wm_protocols and
                event.format == 32 and
                protocol == @backingInt(c.wm_delete_window)) return;
        },
        .DestroyNotify => {
            const send_event = source.sendEvent();
            const event = try source.read2(.DestroyNotify);
            // another client destroyed it
            if (!send_event and event.window == window) return;
        },
        .Error => {
            err.* = .{ .x11_error = try source.read2(.Error) };
            return error.Error;
        },
        else => {
            dialog_log.debug("discarding X11 {f}", .{source.readFmtDropError()});
            try source.discardRemaining();
        },
    };
}

/// Keeps the error dialog's own problems apart from the error it reports.
const dialog_log = std.log.scoped(.error_dialog);

test "a CompleteNotify for a restarted renderer's presents is ignored" {
    const opcode_base = 130;
    const ids = try x11.IdRange.init(@fromBackingInt(0x200000), @fromBackingInt(0x1fffff));
    const window = ids.addAssumeCapacity(0).window();
    var bytes: [2][40]u8 = undefined;
    // the killed renderer's present, answered after the restart, then the
    // new renderer's
    for (&bytes, [_]u8{ 1, 2 }) |*event, generation| {
        const header: x11.servermsg.GenericEvent = .{
            .kind = .GenericEvent,
            .ext_opcode_base = opcode_base,
            .sequence = 0,
            .word_count = (event.len - 32) / 4,
            .type = @backingInt(x11.present.EventType.complete_notify),
            .unused = 0,
        };
        const complete: x11.stage3.present_CompleteNotify = .{
            .event_id = 0,
            .window = window,
            .serial = @as(u32, generation) << 24,
            .unadjusted_system_time = 0,
            .media_stream_counter = 0,
        };
        event.* = std.mem.toBytes(header) ++ std.mem.toBytes(complete);
    }
    var stream_reader: std.Io.net.Stream.Reader = undefined;
    stream_reader.interface = .fixed(std.mem.asBytes(&bytes));
    const Test = Connection(.{ .WindowId = enum { only } });
    var windows: [1]Test.Window = .{.{ .created = .{ .width = 1, .height = 1 } }};
    var races: [1]u8 = .{0};
    var buffers: [1]Test.Buffers = .{.{}};
    var syncs: [2]Test.Sync = undefined;
    var image_offsets: [1]u32 = undefined;
    var image_serials: [1]u32 = .{0};
    var image_pixmaps: [1]u32 = undefined;
    var c: Test = .{
        .io = undefined,
        .stream = undefined,
        .stream_reader = &stream_reader,
        .stream_writer = undefined,
        .sink = undefined,
        .pointer = false,
        .ids = ids,
        .root = undefined,
        .visual = undefined,
        .white_pixel = undefined,
        .black_pixel = undefined,
        .depth = undefined,
        .setup = null,
        .wm_protocols = undefined,
        .wm_delete_window = undefined,
        .net_wm_name = undefined,
        .utf8_string = undefined,
        .scale = 1,
        .resource_line = .{},
        .shm = null,
        .present = .{ .opcode_base = opcode_base, .event_base = 0, .error_base = 0 },
        .dri3 = null,
        .windows = &windows,
        .races = &races,
        .buffers = &buffers,
        .max_window_images = 1,
        .image_offsets = &image_offsets,
        .image_serials = &image_serials,
        .image_pixmaps = &image_pixmaps,
        .syncs = .{ .items = &syncs },
        .renderer_generation = 2,
    };
    var err: display.EventError = undefined;
    const event = try c.handleBufferedEvents(&err) orelse return error.TestNoEvent;
    try std.testing.expectEqual(.only, event.shown);
    // the shown event was the second's
    try std.testing.expectEqual(0, stream_reader.interface.bufferedLen());
}

test "a window another client destroyed" {
    const ids = try x11.IdRange.init(@fromBackingInt(0x200000), @fromBackingInt(0x1fffff));
    const window = ids.addAssumeCapacity(0).window();
    const endian = builtin.cpu.arch.endian();
    // the server took request 65535 before it destroyed the window, and the
    // app had sent through 2, wrapping. The DestroyNotify; a PropertyNotify
    // of its property's deletion; a BadWindow for request 1, which the app
    // sent before it got .destroyed; the reply to the GetInputFocus display
    // sends then, request 3; a BadWindow for request 4, sent after
    var bytes: [5][32]u8 = @splat(@splat(0));
    const kinds = [_]x11.ServerMsgKind{ .DestroyNotify, .PropertyNotify, .Error, .Reply, .Error };
    for (&bytes, kinds, [_]u16{ 65535, 0, 1, 3, 4 }) |*message, kind, sequence| {
        message[0] = @backingInt(kind);
        std.mem.writeInt(u16, message[2..4], sequence, endian);
        if (kind != .Reply) std.mem.writeInt(u32, message[4..8], @backingInt(window), endian);
        if (kind == .Error) message[1] = @backingInt(x11.ErrorCode.window);
    }
    std.mem.writeInt(u32, bytes[0][8..12], @backingInt(window), endian);
    bytes[1][16] = 1; // deleted
    var stream_reader: std.Io.net.Stream.Reader = undefined;
    stream_reader.interface = .fixed(std.mem.asBytes(&bytes));
    var write_buffer: [4]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&write_buffer);
    const Test = Connection(.{ .WindowId = enum { only } });
    var windows: [1]Test.Window = .{.{ .created = .{ .width = 1, .height = 1 } }};
    var races: [1]u8 = .{0};
    var buffers: [1]Test.Buffers = .{.{}};
    var syncs: [2]Test.Sync = undefined;
    var image_offsets: [1]u32 = undefined;
    var image_serials: [1]u32 = .{0};
    var image_pixmaps: [1]u32 = undefined;
    var c: Test = .{
        .io = undefined,
        .stream = undefined,
        .stream_reader = &stream_reader,
        .stream_writer = undefined,
        .sink = .{ .writer = &writer, .sequence = 2 },
        .pointer = false,
        .ids = ids,
        .root = undefined,
        .visual = undefined,
        .white_pixel = undefined,
        .black_pixel = undefined,
        .depth = undefined,
        .setup = null,
        .wm_protocols = undefined,
        .wm_delete_window = undefined,
        .net_wm_name = undefined,
        .utf8_string = undefined,
        .scale = 1,
        .resource_line = .{},
        .shm = null,
        .present = null,
        .dri3 = null,
        .windows = &windows,
        .races = &races,
        .buffers = &buffers,
        .max_window_images = 1,
        .image_offsets = &image_offsets,
        .image_serials = &image_serials,
        .image_pixmaps = &image_pixmaps,
        .syncs = .{ .items = &syncs },
    };
    var err: display.EventError = undefined;
    const destroyed = try c.handleBufferedEvents(&err) orelse return error.TestNoEvent;
    try std.testing.expectEqual(.only, destroyed.destroyed);
    // the app creates it again
    c.windows[0] = .{ .create_sent = .{ .width = 1, .height = 1 } };
    const after = try c.handleBufferedEvents(&err) orelse return error.TestNoEvent;
    try std.testing.expectEqual(4, after.x11_error.sequence);
    try std.testing.expectEqual(0, c.races[0]);
    try std.testing.expectEqual(0, c.syncs.len);
}

const builtin = @import("builtin");
const std = @import("std");
const linux = @import("linux");
const x11 = @import("x11");
const display = @import("display.zig");
