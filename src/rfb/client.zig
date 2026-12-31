const std = @import("std");
const monotonic = @import("../monotonic.zig");
const resolve = @import("../resolve.zig");
const io_deadline = @import("../io_deadline.zig");
const protocol = @import("protocol.zig");
const encodings = @import("encodings.zig");

const log = std.log.scoped(.rfb);

pub const TestSendPhase = enum { admitted, submitted };
/// Test-only hook around nonblocking send admission/submission. Invoked
/// while the write gate is held before the syscall, and after the gate is
/// released on success.
pub var test_send_hook: ?*const fn (phase: TestSendPhase, data: []const u8) void = null;

const initial_encodings = [_]protocol.EncodingType{ .tight, .zrle, .zlib, .raw, .extended_desktop_size, .desktop_size };
const cursor_encodings = [_]protocol.EncodingType{ .tight, .zrle, .zlib, .raw, .cursor, .extended_desktop_size, .desktop_size };

pub const ClientError = error{
    ConnectionFailed,
    VersionMismatch,
    AuthFailed,
    AuthRequired,
    NoSupportedSecurity,
    ProtocolError,
    Timeout,
    Disconnected,
    UnsupportedEncoding,
    FramebufferNotReady,
    OutOfMemory,
    Unexpected,
    ConnectionResetByPeer,
    EndOfStream,
    BrokenPipe,
    InputOutput,
    NotOpenForReading,
    OperationAborted,
    SocketNotConnected,
    WouldBlock,
    ConnectionRefused,
    NetworkUnreachable,
    AddressNotAvailable,
    AddressInUse,
    FileDescriptorInvalid,
    AccessDenied,
    HostUnreachable,
    SystemResources,
    InvalidArgument,
    NameTooLong,
    TemporaryNameError,
    AddressFamilyNotSupported,
    SymLinkLoop,
    FileNotFound,
    IsDir,
    PermissionDenied,
    NotDir,
    TimedOut,
    NetworkSubsystemFailed,
    UnexpectedReadFailure,
    ProcessFdInterrupted,
};

pub const Framebuffer = struct {
    width: u16,
    height: u16,
    pixel_format: protocol.PixelFormat,
    data: []u8,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, width: u16, height: u16, pf: protocol.PixelFormat) !Framebuffer {
        const bpp: usize = pf.bytesPerPixel();
        const size = @as(usize, width) * @as(usize, height) * bpp;
        const data = try allocator.alloc(u8, size);
        @memset(data, 0);
        return Framebuffer{
            .width = width,
            .height = height,
            .pixel_format = pf,
            .data = data,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Framebuffer) void {
        self.allocator.free(self.data);
    }

    /// Get RGB pixel values at (x, y) — always returns (R, G, B) regardless of pixel format
    pub fn getPixelRgb(self: *const Framebuffer, x: u16, y: u16) [3]u8 {
        const bpp: usize = self.pixel_format.bytesPerPixel();
        const offset = (@as(usize, y) * @as(usize, self.width) + @as(usize, x)) * bpp;
        return pixelRgbAt(self.data[offset..], self.pixel_format);
    }

    /// Set a pixel from RGB888 in this framebuffer's native pixel format.
    pub fn setPixelRgb(self: *Framebuffer, x: u16, y: u16, rgb: [3]u8) void {
        if (x >= self.width or y >= self.height) return;
        const pf = self.pixel_format;
        const bpp: usize = pf.bytesPerPixel();
        if (bpp < 1 or bpp > 4) return;
        const offset = (@as(usize, y) * @as(usize, self.width) + @as(usize, x)) * bpp;
        if (offset + bpp > self.data.len) return;
        if (pf.red_shift >= 32 or pf.green_shift >= 32 or pf.blue_shift >= 32) return;
        const r: u32 = if (pf.red_max > 0) (@as(u32, rgb[0]) * @as(u32, pf.red_max)) / 255 else 0;
        const g: u32 = if (pf.green_max > 0) (@as(u32, rgb[1]) * @as(u32, pf.green_max)) / 255 else 0;
        const b: u32 = if (pf.blue_max > 0) (@as(u32, rgb[2]) * @as(u32, pf.blue_max)) / 255 else 0;
        const raw: u32 = (r << @intCast(pf.red_shift)) |
            (g << @intCast(pf.green_shift)) |
            (b << @intCast(pf.blue_shift));
        if (bpp == 4) {
            if (pf.big_endian) {
                std.mem.writeInt(u32, self.data[offset..][0..4], raw, .big);
            } else {
                std.mem.writeInt(u32, self.data[offset..][0..4], raw, .little);
            }
        } else if (bpp == 2) {
            const v: u16 = @truncate(raw);
            if (pf.big_endian) {
                std.mem.writeInt(u16, self.data[offset..][0..2], v, .big);
            } else {
                std.mem.writeInt(u16, self.data[offset..][0..2], v, .little);
            }
        } else if (bpp == 3) {
            if (pf.big_endian) {
                self.data[offset] = @truncate(raw >> 16);
                self.data[offset + 1] = @truncate(raw >> 8);
                self.data[offset + 2] = @truncate(raw);
            } else {
                self.data[offset] = @truncate(raw);
                self.data[offset + 1] = @truncate(raw >> 8);
                self.data[offset + 2] = @truncate(raw >> 16);
            }
        } else {
            self.data[offset] = @truncate(raw);
        }
    }

    /// Convert framebuffer to packed RGB888 for JPEG encoding
    pub fn toRgb888(self: *const Framebuffer, allocator: std.mem.Allocator) ![]u8 {
        const pixel_count = @as(usize, self.width) * @as(usize, self.height);
        const rgb = try allocator.alloc(u8, pixel_count * 3);

        for (0..@as(usize, self.height)) |y| {
            for (0..@as(usize, self.width)) |x| {
                const px = self.getPixelRgb(@intCast(x), @intCast(y));
                const idx = (y * @as(usize, self.width) + x) * 3;
                rgb[idx] = px[0];
                rgb[idx + 1] = px[1];
                rgb[idx + 2] = px[2];
            }
        }

        return rgb;
    }
};

/// Decode one raw pixel (bytesPerPixel wide) to RGB.
fn pixelRgbAt(data: []const u8, pf: protocol.PixelFormat) [3]u8 {
    const bpp: usize = pf.bytesPerPixel();

    var raw: u32 = 0;
    if (bpp == 4) {
        if (pf.big_endian) {
            raw = std.mem.readInt(u32, data[0..4], .big);
        } else {
            raw = std.mem.readInt(u32, data[0..4], .little);
        }
    } else if (bpp == 2) {
        if (pf.big_endian) {
            raw = std.mem.readInt(u16, data[0..2], .big);
        } else {
            raw = std.mem.readInt(u16, data[0..2], .little);
        }
    } else if (bpp == 1) {
        raw = data[0];
    }

    const r: u8 = if (pf.red_max > 0) @truncate(((raw >> @intCast(pf.red_shift)) & pf.red_max) * 255 / pf.red_max) else 0;
    const g: u8 = if (pf.green_max > 0) @truncate(((raw >> @intCast(pf.green_shift)) & pf.green_max) * 255 / pf.green_max) else 0;
    const b: u8 = if (pf.blue_max > 0) @truncate(((raw >> @intCast(pf.blue_shift)) & pf.blue_max) * 255 / pf.blue_max) else 0;

    return .{ r, g, b };
}

/// Cursor shape received via the cursor pseudo-encoding (-239). Kept apart
/// from the framebuffer: incremental screen updates never touch it and a
/// moved cursor replaces it wholesale, so stale copies cannot linger in
/// captured screen content.
pub const Cursor = struct {
    /// Hotspot offset within the shape (the -239 rect x,y per rfbproto):
    /// the point on the cursor that sits on the pointer, e.g. an arrow's
    /// tip. stampInto places the shape so this lands on the pointer.
    hotspot_x: u16,
    hotspot_y: u16,
    width: u16,
    height: u16,
    visible: bool,
    /// width*height*bpp pixel values, framebuffer pixel format
    pixels: []u8,
    /// floor((width+7)/8)*height bitmask, MSB-first, 1 bit = pixel valid
    mask: []u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Cursor) void {
        self.allocator.free(self.pixels);
        self.allocator.free(self.mask);
    }

    /// Paint the valid cursor pixels over a framebuffer copy so the hotspot
    /// lands on (pointer_x, pointer_y): the shape's top-left is therefore
    /// (pointer - hotspot), which can hang off the top/left edge and is
    /// clipped there. The cursor payload already carries the framebuffer's
    /// pixel format, so masked-in pixels are copied byte-for-byte: any
    /// decode/re-encode round trip would quantize colors in low-depth
    /// formats (e.g. RGB565).
    fn stampInto(self: *const Cursor, fb: *Framebuffer, pointer_x: u16, pointer_y: u16) void {
        const row_bytes: usize = (@as(usize, self.width) + 7) / 8;
        const bpp: usize = fb.pixel_format.bytesPerPixel();
        // Signed origin: pointer minus hotspot can be negative when the
        // pointer sits within hotspot distance of the top/left edge.
        const ox: i32 = @as(i32, pointer_x) - @as(i32, self.hotspot_x);
        const oy: i32 = @as(i32, pointer_y) - @as(i32, self.hotspot_y);
        const fb_w: i32 = @intCast(fb.width);
        const fb_h: i32 = @intCast(fb.height);
        var row: usize = 0;
        while (row < self.height) : (row += 1) {
            const y: i32 = oy + @as(i32, @intCast(row));
            if (y < 0) continue;
            if (y >= fb_h) break;
            var col: usize = 0;
            while (col < self.width) : (col += 1) {
                const x: i32 = ox + @as(i32, @intCast(col));
                if (x < 0) continue;
                if (x >= fb_w) break;
                const byte = self.mask[row * row_bytes + col / 8];
                if ((byte >> @intCast(7 - (col % 8))) & 1 == 0) continue;
                const src = (row * @as(usize, self.width) + col) * bpp;
                const dst = (@as(usize, @intCast(y)) * @as(usize, fb.width) + @as(usize, @intCast(x))) * bpp;
                @memcpy(fb.data[dst .. dst + bpp], self.pixels[src .. src + bpp]);
            }
        }
    }
};

pub const CursorSnapshot = struct {
    pointer_known: bool = false,
    pointer_x: u16 = 0,
    pointer_y: u16 = 0,
    shape_known: bool = false,
    shape_visible: bool = false,
    hotspot_x: u16 = 0,
    hotspot_y: u16 = 0,
    width: u16 = 0,
    height: u16 = 0,
    shape: []const u8 = "unknown",
};

const cursor_beacon_points = [_][2]i32{
    .{ 0, 0 },   .{ 0, 40 },  .{ 10, 31 }, .{ 17, 47 },
    .{ 24, 44 }, .{ 16, 28 }, .{ 28, 28 },
};
const cursor_beacon_glow_r2: i64 = 4096;
const cursor_beacon_glow_max_alpha: i64 = 148;
const cursor_beacon_outline_r2: i64 = 10;
const cursor_beacon_halo_r2: i64 = 33;
const cursor_beacon_shadow_dx: i32 = 1;
const cursor_beacon_shadow_dy: i32 = 2;
const cursor_beacon_shadow_keep: i32 = 168;

fn cursorBeaconInside(px: i32, py: i32) bool {
    const pxi: i64 = px;
    const pyi: i64 = py;
    var wn: i32 = 0;
    var i: usize = 0;
    while (i < cursor_beacon_points.len) : (i += 1) {
        const j = (i + 1) % cursor_beacon_points.len;
        const x0: i64 = cursor_beacon_points[i][0];
        const y0: i64 = cursor_beacon_points[i][1];
        const x1: i64 = cursor_beacon_points[j][0];
        const y1: i64 = cursor_beacon_points[j][1];
        const is_left = (x1 - x0) * (pyi - y0) - (pxi - x0) * (y1 - y0);
        if (y0 <= pyi) {
            if (y1 > pyi and is_left > 0) wn += 1;
        } else {
            if (y1 <= pyi and is_left < 0) wn -= 1;
        }
    }
    return wn != 0;
}

fn cursorBeaconWithin(px: i32, py: i32, r2: i64) bool {
    const pxi: i64 = px;
    const pyi: i64 = py;
    var i: usize = 0;
    while (i < cursor_beacon_points.len) : (i += 1) {
        const j = (i + 1) % cursor_beacon_points.len;
        const x0: i64 = cursor_beacon_points[i][0];
        const y0: i64 = cursor_beacon_points[i][1];
        const x1: i64 = cursor_beacon_points[j][0];
        const y1: i64 = cursor_beacon_points[j][1];
        const ex = x1 - x0;
        const ey = y1 - y0;
        const vx = pxi - x0;
        const vy = pyi - y0;
        const l2 = ex * ex + ey * ey;
        const dot = vx * ex + vy * ey;
        if (dot <= 0) {
            if (vx * vx + vy * vy <= r2) return true;
        } else if (dot >= l2) {
            const wx = pxi - x1;
            const wy = pyi - y1;
            if (wx * wx + wy * wy <= r2) return true;
        } else {
            const cross = vx * ey - vy * ex;
            if (cross * cross <= r2 * l2) return true;
        }
    }
    return false;
}

fn blendCursorBeacon(base: u8, src: u8, alpha: i32) u8 {
    const inv = 255 - alpha;
    return @intCast(@divTrunc(@as(i32, base) * inv + @as(i32, src) * alpha + 127, 255));
}

/// Draw an oversized cyan pointer beacon with the arrow tip on the hotspot:
/// black outline, white outer rim, soft drop shadow and soft radial cyan glow.
fn drawCursorHighlight(fb: *Framebuffer, cx: i32, cy: i32) bool {
    const w: i32 = @intCast(fb.width);
    const h: i32 = @intCast(fb.height);
    if (cx + 35 < 0 or cx - 6 >= w or cy + 55 < 0 or cy - 6 >= h) return false;
    const x0 = @max(cx - 50, 0);
    const y0 = @max(cy - 40, 0);
    const x1 = @min(cx + 78, w - 1);
    const y1 = @min(cy + 88, h - 1);
    if (x1 < x0 or y1 < y0) return false;
    var drawn = false;
    var py = y0;
    while (py <= y1) : (py += 1) {
        var px = x0;
        while (px <= x1) : (px += 1) {
            const dx = px - cx;
            const dy = py - cy;
            const p = fb.getPixelRgb(@intCast(px), @intCast(py));
            var r: u8 = p[0];
            var g: u8 = p[1];
            var b: u8 = p[2];
            var modified = false;
            const gx: i64 = @as(i64, dx) - 14;
            const gy: i64 = @as(i64, dy) - 24;
            const gd2 = gx * gx + gy * gy;
            if (gd2 < cursor_beacon_glow_r2) {
                const t = cursor_beacon_glow_r2 - gd2;
                const alpha: i32 = @intCast(@divTrunc(
                    cursor_beacon_glow_max_alpha * t * t,
                    cursor_beacon_glow_r2 * cursor_beacon_glow_r2,
                ));
                if (alpha > 0) {
                    r = blendCursorBeacon(r, 0, alpha);
                    g = blendCursorBeacon(g, 230, alpha);
                    b = blendCursorBeacon(b, 255, alpha);
                    modified = true;
                    drawn = true;
                }
            }
            const sdx = dx - cursor_beacon_shadow_dx;
            const sdy = dy - cursor_beacon_shadow_dy;
            if (cursorBeaconInside(sdx, sdy) or
                cursorBeaconWithin(sdx, sdy, cursor_beacon_halo_r2))
            {
                r = @intCast(@divTrunc(@as(i32, r) * cursor_beacon_shadow_keep + 127, 255));
                g = @intCast(@divTrunc(@as(i32, g) * cursor_beacon_shadow_keep + 127, 255));
                b = @intCast(@divTrunc(@as(i32, b) * cursor_beacon_shadow_keep + 127, 255));
                modified = true;
                drawn = true;
            }
            if (cursorBeaconInside(dx, dy)) {
                fb.setPixelRgb(@intCast(px), @intCast(py), .{ 0, 230, 255 });
                drawn = true;
            } else if (cursorBeaconWithin(dx, dy, cursor_beacon_outline_r2)) {
                fb.setPixelRgb(@intCast(px), @intCast(py), .{ 0, 0, 0 });
                drawn = true;
            } else if (cursorBeaconWithin(dx, dy, cursor_beacon_halo_r2)) {
                fb.setPixelRgb(@intCast(px), @intCast(py), .{ 255, 255, 255 });
                drawn = true;
            } else if (modified) {
                // Preserve exact raw pixels for untouched low-depth formats.
                fb.setPixelRgb(@intCast(px), @intCast(py), .{ r, g, b });
            }
        }
    }
    return drawn;
}

pub const Client = struct {
    /// The live socket, or null while the client is a reservation that has
    /// not connected yet. Absence is represented explicitly: a retired or
    /// pre-connect client must never carry an invalid descriptor, because
    /// closing or shutting one down is not a catchable error (Zig 0.15.2
    /// treats EBADF from close/shutdown as unreachable). Written once by
    /// publishStream before the client is used; teardown never rewrites it,
    /// so the owning call's I/O path cannot race a concurrent write.
    stream: ?std.net.Stream = null,
    server_name: [256]u8 = undefined,
    server_name_len: usize = 0,
    framebuffer: ?Framebuffer = null,
    pixel_format: protocol.PixelFormat = protocol.PixelFormat.default_rgb888,
    width: u16 = 0,
    height: u16 = 0,
    allocator: std.mem.Allocator,
    /// Connection health, atomic: the pool reads it under its mutex while
    /// the owning call's I/O path (or a cancellation shutdown) writes it,
    /// and a plain bool would be a data race.
    connected: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// True from the moment a fresh client is published for an RFB handshake
    /// until the handshake finishes. A client in this state is neither
    /// healthy nor dead: the pool must not replace or hand it out while the
    /// handshake runs (it is cancellable — shutdown reaches its socket).
    handshaking: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Set by shutdown() (cancellation) under stream_mutex: the socket was
    /// shut down or the client retired. Persistent, unlike connected: a
    /// handshake completing after a cancellation must not mark the client
    /// ready (markReady refuses), so a cancelled call can never leave a
    /// healthy-looking client with a dead socket.
    shut_down: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Latched when the owning call is hard-cancelled. Normal input writes
    /// are refused immediately; a worker inside a stateful input scope keeps
    /// a bounded, release-only cleanup window on the still-framed socket.
    cancel_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Coordinates cancellation and force shutdown with the stateful input
    /// owner so a held key/button can be released before teardown and no
    /// new input or lease reuse can race that cleanup.
    state_mutex: std.Thread.Mutex = .{},
    stateful_input_active: bool = false,
    force_shutdown_pending: bool = false,
    /// Serializes the cancellation transition with normal-write admission
    /// and submission. Held across check + nonblocking send only; never
    /// over readiness waits or blocking I/O.
    write_gate: std.Thread.Mutex = .{},
    /// Set by disconnect(); makes it idempotent. Callers can reach
    /// disconnect more than once (pool eviction of a client that dropped
    /// mid-stream, error paths, test teardown) and the stream close is not
    /// repeatable (EBADF), so repeat calls no-op. Guarded by stream_mutex.
    torn_down: bool = false,
    /// Serializes the socket close (disconnect) against a cancellation
    /// shutdown so a shutdown can never target a descriptor that was closed
    /// and reused by another socket.
    stream_mutex: std.Thread.Mutex = .{},
    /// Connection-pool reference count, guarded by the pool's mutex: the
    /// pool holds one reference for the map slot plus one per active request
    /// lease. The client is destroyed when the last reference drops, so a
    /// detached worker's pointer stays valid until its lease is released.
    /// Zero for clients that never entered a pool.
    pool_refs: u32 = 0,
    last_clipboard: ?[]u8 = null,
    /// Incremented only after a complete ServerCutText frame is observed
    /// (installed or explicitly invalidated when too large/unallocatable).
    clipboard_generation: u32 = 0,
    /// True when the newest complete observation could not be represented
    /// (over size cap or allocation failure); the old cache was invalidated.
    clipboard_unrepresentable: bool = false,
    /// Last cursor pseudo-encoding update; null until the server sends one.
    cursor: ?Cursor = null,
    /// Pointer position estimate, packed (x << 16) | y: the last position
    /// commanded via PointerEvent, or recorded from a successful
    /// helper-driven move in the same coordinate space. The -239 encoding
    /// carries no screen position, so this is where the cursor shape is
    /// drawn, hotspot aligned to it. A best-effort estimate, not
    /// server-confirmed. Atomic: helper input threads record estimates
    /// through the pool while the lease holder composites captures.
    last_pointer: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// True once a pointer estimate exists (see last_pointer).
    has_pointer: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Cursor pseudo-encoding requested on this connection. Enabled lazily
    /// once a position estimate exists; see enableCursorEncoding.
    cursor_encoding_on: bool = false,
    /// FIFO of outstanding FramebufferUpdateRequests (value = incremental
    /// flag). RFB has no request/response correlation, but servers reply in
    /// request order over the ordered TCP stream, so each received
    /// FramebufferUpdate is mapped to the oldest unsatisfied request. This
    /// lets a caller tell a full (non-incremental) response — which by
    /// itself completely defines the frame — apart from a straggler delta
    /// belonging to an earlier call, which must not be mistaken for a
    /// fresh baseline.
    pending_updates: std.ArrayList(bool) = .{},
    /// Absolute monotonic I/O deadline for bounded acquisition/capture
    /// phases (0 = no deadline, preserve the socket's default timeout).
    read_deadline_ns: u64 = 0,
    /// Persistent RFB compression stream state (Zlib/ZRLE/Tight), lazily
    /// allocated on the first compressed rectangle and freed on disconnect.
    compressed: ?*encodings.Decoder = null,
    /// Server screen layout from ExtendedDesktopSize, or an implicit single
    /// screen covering the framebuffer until the server sends one. Stored
    /// inline (max 255 screens per RFB); screen_count is at least one once
    /// handshake dimensions are known.
    screens: [255]protocol.Screen = [_]protocol.Screen{protocol.Screen.empty} ** 255,
    screen_count: u8 = 0,
    /// True once the server has sent an ExtendedDesktopSize pseudo-rectangle
    /// (including a rejected SetDesktopSize reply), proving support.
    extended_desktop_seen: bool = false,
    /// Increments whenever the screen layout or framebuffer dimensions are
    /// replaced by a desktop-size update.
    layout_generation: u32 = 0,
    /// True after a complete framebuffer update for the current dimensions.
    /// A dimension change invalidates all pixels and clears this until a
    /// covering data update arrives.
    framebuffer_valid: bool = false,

    pub fn setReadDeadline(self: *Client, deadline_ns: u64) void {
        self.read_deadline_ns = deadline_ns;
        if (deadline_ns == 0) {
            self.stream_mutex.lock();
            defer self.stream_mutex.unlock();
            // Never touch the descriptor after disconnect closed it: a new
            // socket may already have reused the fd number.
            if (self.torn_down) return;
            if (self.stream) |s| {
                const timeout = std.posix.timeval{ .sec = 15, .usec = 0 };
                std.posix.setsockopt(s.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeout)) catch |err| {
                    log.warn("failed to restore SO_RCVTIMEO: {}", .{err});
                };
            }
        }
    }

    /// Establish the TCP connection and prepare the socket for RFB, without
    /// running the protocol handshake. The client is not usable yet: run
    /// start_handshake to finish connecting. Splitting the two lets a pool
    /// publish the socket (and therefore make it cancellable via shutdown)
    /// before the handshake blocks, and lets the handshake run outside any
    /// shared lock. On error the socket is closed.
    pub fn connect_socket(allocator: std.mem.Allocator, host: []const u8, port: u16) ClientError!Client {
        const stream = std.net.tcpConnectToHost(allocator, host, port) catch return error.ConnectionFailed;
        errdefer stream.close();

        // Set socket read timeout to prevent indefinite hangs.
        // Without this, any tool call that reads from the VNC server
        // (screenshot, clipboard_get, etc.) can block the MCP server
        // process forever if the VNC server is unresponsive.
        const timeout = std.posix.timeval{ .sec = 15, .usec = 0 };
        std.posix.setsockopt(stream.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeout)) catch |err| {
            log.warn("failed to set SO_RCVTIMEO: {}", .{err});
        };

        var self = Client{
            .stream = stream,
            .allocator = allocator,
        };
        self.handshaking.store(true, .release);
        return self;
    }

    /// Deadline-bounded variant of connect_socket for calls whose budget
    /// includes acquisition. DNS/connect are bounded by the monotonic
    /// deadline; expiry returns error.Timeout before any socket is published.
    pub fn connect_socket_deadline(allocator: std.mem.Allocator, host: []const u8, port: u16, deadline_ns: u64) ClientError!Client {
        if (deadline_ns == 0) return connect_socket(allocator, host, port);
        if (monotonic.nowNs() >= deadline_ns) return error.Timeout;
        const list = resolve.getAddressListDeadline(allocator, host, port, deadline_ns) catch |err| {
            return if (err == error.ResolutionTimeout) error.Timeout else error.ConnectionFailed;
        };
        defer list.deinit();
        if (list.addrs.len == 0) return error.ConnectionFailed;

        for (list.addrs) |addr| {
            if (monotonic.nowNs() >= deadline_ns) return error.Timeout;
            const sock = std.posix.socket(addr.any.family, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, std.posix.IPPROTO.TCP) catch continue;
            var keep = false;
            defer if (!keep) std.posix.close(sock);
            std.posix.connect(sock, &addr.any, addr.getOsSockLen()) catch |err| switch (err) {
                error.WouldBlock => {},
                else => continue,
            };

            io_deadline.waitReady(sock, std.posix.POLL.OUT, deadline_ns) catch |err| switch (err) {
                error.Timeout => return error.Timeout,
                error.WaitFailed => continue,
            };
            if (monotonic.nowNs() >= deadline_ns) return error.Timeout;

            std.posix.getsockoptError(sock) catch {
                if (monotonic.nowNs() >= deadline_ns) return error.Timeout;
                continue;
            };

            const flags = std.posix.fcntl(sock, std.posix.F.GETFL, 0) catch continue;
            const nonblock: u32 = @bitCast(std.posix.O{ .NONBLOCK = true });
            _ = std.posix.fcntl(sock, std.posix.F.SETFL, flags & ~@as(@TypeOf(flags), nonblock)) catch continue;

            const timeout = std.posix.timeval{ .sec = 15, .usec = 0 };
            std.posix.setsockopt(sock, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeout)) catch |err| {
                log.warn("failed to set SO_RCVTIMEO: {}", .{err});
            };

            keep = true;
            var self = Client{
                .stream = std.net.Stream{ .handle = sock },
                .allocator = allocator,
                .read_deadline_ns = deadline_ns,
            };
            self.handshaking.store(true, .release);
            return self;
        }
        return error.ConnectionFailed;
    }

    /// Run the RFB handshake on a client from connect_socket and mark it
    /// connected. On any failure the client is torn down (socket closed)
    /// and the error returned; the handshaking flag is cleared either way.
    /// The ready transition is synchronized (markReady): a cancellation
    /// that shut the client down during the handshake fails the call with
    /// error.OperationAborted instead of marking a dead client healthy.
    pub fn start_handshake(self: *Client, password: ?[]const u8) ClientError!void {
        errdefer self.disconnect();
        try self.handshake(password);
        if (!self.markReady()) {
            self.disconnect();
            return error.OperationAborted;
        }
    }

    /// Publish a freshly connected socket into a reservation. Synchronized
    /// with cancellation and retirement under stream_mutex: a client that
    /// was already shut down or torn down is never handed a live socket,
    /// the fresh one is closed here and false is returned, so the caller
    /// fails the call instead of handshaking on a socket a cancellation
    /// has passed.
    pub fn publishStream(self: *Client, stream: std.net.Stream) bool {
        self.stream_mutex.lock();
        defer self.stream_mutex.unlock();
        if (self.torn_down or self.shut_down.load(.acquire)) {
            stream.close();
            return false;
        }
        self.stream = stream;
        return true;
    }

    /// Transition a handshaking client to ready. The single synchronization
    /// point between handshake completion, a cancellation shutdown and
    /// disconnect: a client that was shut down or torn down mid-handshake
    /// is never marked ready, and connected/handshaking move together so
    /// no reader ever sees a half-transitioned state.
    pub fn markReady(self: *Client) bool {
        self.stream_mutex.lock();
        defer self.stream_mutex.unlock();
        if (self.torn_down or self.shut_down.load(.acquire)) return false;
        self.connected.store(true, .release);
        self.handshaking.store(false, .release);
        return true;
    }

    /// Retire a reservation whose connect or handshake failed: no longer
    /// handshaking or connected, socket torn down, and marked shut down so
    /// a late publish or ready transition can never revive it. The object
    /// stays allocated (cancellation records and leases may still
    /// reference it); the pool destroys it when the last reference drops.
    pub fn retire(self: *Client) void {
        self.stream_mutex.lock();
        self.handshaking.store(false, .release);
        self.shut_down.store(true, .release);
        self.stream_mutex.unlock();
        self.disconnect();
    }

    pub fn connect(allocator: std.mem.Allocator, host: []const u8, port: u16, password: ?[]const u8) ClientError!Client {
        var self = try connect_socket(allocator, host, port);
        try self.start_handshake(password);
        return self;
    }

    pub fn disconnect(self: *Client) void {
        // Close the socket under stream_mutex so a concurrent cancellation
        // shutdown can never fire at a descriptor that was closed and reused.
        // The stream is optional: a reservation that never connected, or a
        // client already torn down, has nothing to close (closing an invalid
        // descriptor is not a catchable error).
        self.stream_mutex.lock();
        if (self.torn_down) {
            self.stream_mutex.unlock();
            return;
        }
        self.torn_down = true;
        if (self.stream) |s| s.close();
        self.stream = null;
        self.stream_mutex.unlock();

        if (self.framebuffer) |*fb| {
            fb.deinit();
            self.framebuffer = null;
        }
        if (self.last_clipboard) |cb| {
            self.allocator.free(cb);
            self.last_clipboard = null;
        }
        if (self.cursor) |*c| {
            c.deinit();
            self.cursor = null;
        }
        if (self.compressed) |decoder| {
            decoder.deinit();
            self.allocator.destroy(decoder);
            self.compressed = null;
        }
        self.pending_updates.deinit(self.allocator);
        self.connected.store(false, .release);
    }

    /// Request cancellation from the call owner: latch new normal input off
    /// immediately and mark the connection non-reusable. Outside a stateful
    /// input scope, force the socket down to unblock pending I/O. During a
    /// stateful scope, keep the write side intact for bounded release-only
    /// cleanup and wake a blocked reader; the scope owner retires the stream
    /// when cleanup completes (or fails).
    pub fn requestCancel(self: *Client) void {
        // Publish cancellation through the same gate that admits and submits
        // normal writes: an admitted send completes before cancellation, and
        // anything cancelled before admission is refused before its syscall.
        self.write_gate.lock();
        self.cancel_requested.store(true, .release);
        self.connected.store(false, .release);
        self.state_mutex.lock();
        const stateful = self.stateful_input_active;
        if (stateful) self.force_shutdown_pending = true;
        self.state_mutex.unlock();
        self.write_gate.unlock();
        if (stateful) {
            self.stream_mutex.lock();
            defer self.stream_mutex.unlock();
            if (!self.torn_down) {
                if (self.stream) |s| std.posix.shutdown(s.handle, .recv) catch {};
            }
            return;
        }
        self.forceShutdownNow();
    }

    /// Mark the start of a scope that may leave state (held keys/buttons) on
    /// the target until its matching endStatefulInput. Cancellation defers
    /// force shutdown during this scope so cleanup releases can be written.
    pub fn beginStatefulInput(self: *Client) void {
        self.state_mutex.lock();
        self.stateful_input_active = true;
        self.state_mutex.unlock();
    }

    /// End the stateful input scope. If cancellation or a force shutdown is
    /// pending, retire the stream now that cleanup has finished; otherwise
    /// leave the healthy connection reusable.
    pub fn endStatefulInput(self: *Client) void {
        self.state_mutex.lock();
        self.stateful_input_active = false;
        const teardown = self.force_shutdown_pending or self.cancel_requested.load(.acquire);
        self.force_shutdown_pending = false;
        self.state_mutex.unlock();
        if (teardown) self.retire();
    }

    pub fn isCancelRequested(self: *const Client) bool {
        return self.cancel_requested.load(.acquire);
    }

    /// Shut the socket down in both directions without tearing down client
    /// state. This unblocks a thread stuck in a stream read (and a pending
    /// send) so a cancelled call can unwind; the connection is marked
    /// disconnected so the pool replaces it on the next call instead of
    /// handing out the dead socket. Serialized against disconnect's close
    /// under stream_mutex. During a stateful input scope the shutdown is
    /// deferred to the cleanup owner instead of tearing a healthy framed
    /// stream down mid-release.
    pub fn shutdown(self: *Client) void {
        self.state_mutex.lock();
        if (self.stateful_input_active) {
            self.force_shutdown_pending = true;
            self.state_mutex.unlock();
            return;
        }
        self.state_mutex.unlock();
        self.forceShutdownNow();
    }

    fn forceShutdownNow(self: *Client) void {
        self.stream_mutex.lock();
        defer self.stream_mutex.unlock();
        if (self.torn_down) return;
        self.shut_down.store(true, .release);
        if (self.stream) |s| std.posix.shutdown(s.handle, .both) catch {};
        self.connected.store(false, .release);
    }

    pub fn readExact(self: *Client, buf: []u8) ClientError!void {
        const s = self.stream orelse return error.Disconnected;
        var total: usize = 0;
        while (total < buf.len) {
            if (self.read_deadline_ns != 0) {
                const now = monotonic.nowNs();
                if (now >= self.read_deadline_ns) {
                    self.connected.store(false, .release);
                    return error.Disconnected;
                }
                const remaining_ms = @max(@as(u64, 1), (self.read_deadline_ns - now + std.time.ns_per_ms - 1) / std.time.ns_per_ms);
                const wait_ms: u64 = if (remaining_ms > 15000) 15000 else remaining_ms;
                const tv = std.posix.timeval{
                    .sec = @intCast(wait_ms / 1000),
                    .usec = @intCast((wait_ms % 1000) * @as(u64, 1000)),
                };
                std.posix.setsockopt(s.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
            }
            const n = s.read(buf[total..]) catch |err| {
                log.warn("read error: {}", .{err});
                self.connected.store(false, .release);
                return error.Disconnected;
            };
            if (n == 0) {
                self.connected.store(false, .release);
                return error.Disconnected;
            }
            total += n;
        }
    }

    const WriteMode = enum { normal, cleanup };

    const MessageWriter = struct {
        client: *Client,
        mode: WriteMode = .normal,
        wrote_any: bool = false,

        fn push(self: *MessageWriter, data: []const u8) ClientError!void {
            self.client.writePiece(data, &self.wrote_any, self.mode) catch |err| {
                if (self.wrote_any or err == error.Disconnected or err == error.ConnectionFailed) {
                    self.client.retire();
                    return if (self.wrote_any) error.Disconnected else err;
                }
                return err;
            };
        }
    };

    fn checkWriteAllowed(self: *const Client, mode: WriteMode, wrote_any: *const bool) ClientError!void {
        if (self.torn_down) return error.Disconnected;
        if (self.shut_down.load(.acquire) or
            (mode == .normal and self.cancel_requested.load(.acquire)))
        {
            return if (wrote_any.*) error.Disconnected else error.OperationAborted;
        }
    }

    fn sendPieceLocked(self: *Client, data: []const u8, wrote_any: *bool, mode: WriteMode) ClientError!usize {
        try self.checkWriteAllowed(mode, wrote_any);
        if (monotonic.nowNs() >= self.read_deadline_ns) {
            return if (wrote_any.*) error.Disconnected else error.Timeout;
        }
        if (test_send_hook) |hook| hook(.admitted, data);
        // Recheck after the admission hook and immediately before the
        // nonblocking syscall.
        try self.checkWriteAllowed(mode, wrote_any);
        if (monotonic.nowNs() >= self.read_deadline_ns) {
            return if (wrote_any.*) error.Disconnected else error.Timeout;
        }
        const s = self.stream orelse return error.Disconnected;
        const n = std.posix.send(s.handle, data, std.posix.MSG.DONTWAIT) catch {
            self.connected.store(false, .release);
            return error.Disconnected;
        };
        if (n == 0) {
            self.connected.store(false, .release);
            return error.Disconnected;
        }
        return n;
    }

    fn sendPiece(self: *Client, data: []const u8, wrote_any: *bool, mode: WriteMode) ClientError!usize {
        self.write_gate.lock();
        const result = self.sendPieceLocked(data, wrote_any, mode);
        self.write_gate.unlock();
        if (result) |n| {
            if (test_send_hook) |hook| hook(.submitted, data);
            return n;
        } else |err| return err;
    }

    fn writePiece(self: *Client, data: []const u8, wrote_any: *bool, mode: WriteMode) ClientError!void {
        if (data.len == 0) return;
        try self.checkWriteAllowed(mode, wrote_any);
        const s = self.stream orelse return error.Disconnected;
        if (self.read_deadline_ns == 0) {
            var off: usize = 0;
            while (off < data.len) {
                // Admission is serialized with cancellation; the blocking
                // syscall itself runs outside the gate.
                self.write_gate.lock();
                const allowed = self.checkWriteAllowed(mode, wrote_any);
                self.write_gate.unlock();
                try allowed;
                const n = s.write(data[off..]) catch {
                    self.connected.store(false, .release);
                    return error.Disconnected;
                };
                if (n == 0) {
                    self.connected.store(false, .release);
                    return error.Disconnected;
                }
                wrote_any.* = true;
                off += n;
            }
            return;
        }
        var off: usize = 0;
        while (off < data.len) {
            try self.checkWriteAllowed(mode, wrote_any);
            if (monotonic.nowNs() >= self.read_deadline_ns) {
                return if (wrote_any.*) error.Disconnected else error.Timeout;
            }
            io_deadline.waitReady(s.handle, std.posix.POLL.OUT, self.read_deadline_ns) catch {
                return if (wrote_any.*) error.Disconnected else error.Timeout;
            };
            const n = try self.sendPiece(data[off..], wrote_any, mode);
            wrote_any.* = true;
            off += n;
        }
    }

    fn writeAll(self: *Client, data: []const u8) ClientError!void {
        var writer = MessageWriter{ .client = self };
        try writer.push(data);
    }

    fn writeAllCleanup(self: *Client, data: []const u8) ClientError!void {
        var writer = MessageWriter{ .client = self, .mode = .cleanup };
        try writer.push(data);
    }

    fn handshake(self: *Client, password: ?[]const u8) ClientError!void {
        // Read server version
        var ver_buf: [12]u8 = undefined;
        try self.readExact(&ver_buf);

        const server_ver = protocol.Version.parse(&ver_buf) orelse return error.VersionMismatch;
        log.info("server version: {d}.{d}", .{ server_ver.major, server_ver.minor });

        // Send our version (match server, capped at 3.8)
        const our_ver = if (server_ver.minor >= 8) protocol.Version.v3_8 else if (server_ver.minor >= 7) protocol.Version.v3_7 else protocol.Version.v3_3;

        const ver_str = our_ver.format();
        try self.writeAll(&ver_str);

        // Security negotiation
        if (our_ver.minor >= 7) {
            // 3.7+: server sends list of security types
            var num_types_buf: [1]u8 = undefined;
            try self.readExact(&num_types_buf);
            const num_types = num_types_buf[0];

            if (num_types == 0) {
                // Read error reason
                try self.readErrorMessage();
                return error.AuthFailed;
            }

            var types_buf: [256]u8 = undefined;
            try self.readExact(types_buf[0..num_types]);

            // Prefer VNC auth if password provided, otherwise None
            var chosen: ?protocol.SecurityType = null;
            for (types_buf[0..num_types]) |t| {
                const st: protocol.SecurityType = @enumFromInt(t);
                if (password != null and st == .vnc_authentication) {
                    chosen = st;
                    break;
                }
                if (st == .none) {
                    chosen = st;
                }
            }

            if (chosen == null) return error.NoSupportedSecurity;

            // Send chosen type
            const chosen_byte = [_]u8{@intFromEnum(chosen.?)};
            try self.writeAll(&chosen_byte);

            switch (chosen.?) {
                .vnc_authentication => {
                    if (password) |pw| {
                        try self.doVncAuth(pw);
                    } else {
                        return error.AuthRequired;
                    }
                },
                .none => {},
                else => return error.NoSupportedSecurity,
            }

            // Read security result (3.8 always sends it)
            if (our_ver.minor >= 8) {
                var result_buf: [4]u8 = undefined;
                try self.readExact(&result_buf);
                const result: protocol.SecurityResult = @enumFromInt(std.mem.readInt(u32, &result_buf, .big));
                if (result != .ok) {
                    try self.readErrorMessage();
                    return error.AuthFailed;
                }
            }
        } else {
            // 3.3: server chooses security type
            var type_buf: [4]u8 = undefined;
            try self.readExact(&type_buf);
            const sec_type: protocol.SecurityType = @enumFromInt(std.mem.readInt(u32, &type_buf, .big));

            switch (sec_type) {
                .vnc_authentication => {
                    if (password) |pw| {
                        try self.doVncAuth(pw);
                    } else {
                        return error.AuthRequired;
                    }
                },
                .none => {},
                else => return error.NoSupportedSecurity,
            }
        }

        // ClientInit — shared flag = 1 (don't disconnect other clients)
        try self.writeAll(&[_]u8{1});

        // ServerInit
        var init_buf: [24]u8 = undefined;
        try self.readExact(&init_buf);

        self.width = std.mem.readInt(u16, init_buf[0..2], .big);
        self.height = std.mem.readInt(u16, init_buf[2..4], .big);
        var server_pf = protocol.PixelFormat.decode(init_buf[4..20]);
        if (server_ver.minor == 889) {
            // Apple Remote Desktop quirk: the ServerInit pixel format claims
            // big_endian=false, but pixels arrive big-endian on the wire.
            server_pf.big_endian = true;
        }
        log.info("server pixel format: {d}bpp depth={d} be={} tc={} rmax={d} gmax={d} bmax={d} rs={d} gs={d} bs={d}", .{
            server_pf.bits_per_pixel, server_pf.depth,      server_pf.big_endian, server_pf.true_colour,
            server_pf.red_max,        server_pf.green_max,  server_pf.blue_max,   server_pf.red_shift,
            server_pf.green_shift,    server_pf.blue_shift,
        });

        const name_len = std.mem.readInt(u32, init_buf[20..24], .big);
        if (name_len > 0) {
            const read_len = @min(name_len, self.server_name.len);
            try self.readExact(self.server_name[0..read_len]);
            self.server_name_len = read_len;
            // Skip remainder if name is longer than buffer
            if (name_len > self.server_name.len) {
                var skip_buf: [256]u8 = undefined;
                var remaining = name_len - self.server_name.len;
                while (remaining > 0) {
                    const chunk = @min(remaining, skip_buf.len);
                    try self.readExact(skip_buf[0..chunk]);
                    remaining -= chunk;
                }
            }
        }

        log.info("connected: {d}x{d} \"{s}\"", .{ self.width, self.height, self.server_name[0..self.server_name_len] });

        // Explicitly set pixel format — use server's native format but send
        // SetPixelFormat to confirm (TightVNC requires explicit confirmation)
        try self.setPixelFormat(server_pf);

        // Prefer compressed encodings when the server supports them, keeping
        // Raw as the universal fallback. The cursor pseudo-encoding is
        // enabled lazily by enableCursorEncoding: servers such as
        // LibVNCServer stop drawing the cursor into Raw pixels once they see
        // -239, so requesting it before any position estimate exists would
        // lose the server-rendered pointer from captures (read-only sessions
        // and the first frames after a connect or reconnect).
        try self.setEncodings(&initial_encodings);

        // Allocate framebuffer
        self.framebuffer = try Framebuffer.init(self.allocator, self.width, self.height, self.pixel_format);
        self.setImplicitScreen(self.width, self.height);
        self.framebuffer_valid = false;
    }

    fn doVncAuth(self: *Client, password: []const u8) ClientError!void {
        var challenge: [16]u8 = undefined;
        try self.readExact(&challenge);

        const response = protocol.VncAuth.encrypt(&challenge, password);
        try self.writeAll(&response);
    }

    fn readErrorMessage(self: *Client) ClientError!void {
        var len_buf: [4]u8 = undefined;
        try self.readExact(&len_buf);
        const len = std.mem.readInt(u32, &len_buf, .big);
        if (len > 0) {
            var msg_buf: [1024]u8 = undefined;
            const read_len = @min(len, msg_buf.len);
            try self.readExact(msg_buf[0..read_len]);
            log.err("server error: {s}", .{msg_buf[0..read_len]});
        }
    }

    fn setPixelFormat(self: *Client, pf: protocol.PixelFormat) ClientError!void {
        var msg: [20]u8 = [_]u8{0} ** 20;
        msg[0] = @intFromEnum(protocol.ClientMessageType.set_pixel_format);
        // 3 bytes padding
        const encoded = pf.encode();
        @memcpy(msg[4..20], &encoded);
        try self.writeAll(&msg);
        self.pixel_format = pf;
    }

    fn setEncodings(self: *Client, enc_types: []const protocol.EncodingType) ClientError!void {
        var writer = MessageWriter{ .client = self };
        var msg: [4]u8 = undefined;
        msg[0] = @intFromEnum(protocol.ClientMessageType.set_encodings);
        msg[1] = 0; // padding
        std.mem.writeInt(u16, msg[2..4], @intCast(enc_types.len), .big);
        try writer.push(&msg);

        for (enc_types) |et| {
            var enc_buf: [4]u8 = undefined;
            std.mem.writeInt(i32, &enc_buf, @intFromEnum(et), .big);
            try writer.push(&enc_buf);
        }
    }

    /// Request a framebuffer update. The request is queued in
    /// pending_updates so a later FramebufferUpdate response can be
    /// classified as delta (incremental) or complete (non-incremental).
    pub fn requestUpdate(self: *Client, incremental: bool) ClientError!void {
        var msg: [10]u8 = undefined;
        msg[0] = @intFromEnum(protocol.ClientMessageType.framebuffer_update_request);
        msg[1] = if (incremental) 1 else 0;
        std.mem.writeInt(u16, msg[2..4], 0, .big);
        std.mem.writeInt(u16, msg[4..6], 0, .big);
        std.mem.writeInt(u16, msg[6..8], self.width, .big);
        std.mem.writeInt(u16, msg[8..10], self.height, .big);
        try self.writeAll(&msg);
        // Bound the queue; if it overflows the mapping has already desynced
        // (server ignoring requests), so restart it — full-coverage detection
        // in receiveUpdate keeps syncFullFrame correct regardless.
        if (self.pending_updates.items.len >= 64) {
            log.warn("pending update queue desynced, resetting", .{});
            self.pending_updates.clearRetainingCapacity();
        }
        self.pending_updates.append(self.allocator, incremental) catch {};
    }

    /// One FramebufferUpdate response summary. `complete` keeps the classic
    /// meaning (non-incremental request answered or every pixel rewritten),
    /// except that a layout-only ExtendedDesktopSize/DesktopSize reply is not
    /// a pixel frame: servers send that first in response to every
    /// non-incremental request and expect a follow-up incremental request.
    const UpdateOutcome = struct {
        complete: bool,
        mapped_full: bool,
        had_data: bool,
        desktop_size_only: bool,
        legacy_desktop_size: bool,
        resized: bool,
        layout_changed: bool,
    };

    /// Read and process server messages until a framebuffer update has been
    /// applied. Returns true when the local framebuffer is afterwards a
    /// complete pixel frame (that is, the update answered a non-incremental
    /// request (per the pending_updates FIFO) with framebuffer data, or the
    /// received rects rewrote every pixel, in which case prior state no
    /// longer matters. False means only a delta, a pseudo-rectangle, or a
    /// layout-only desktop-size reply was applied. Callers that need the
    /// layout-only distinction use receiveUpdateOutcome.
    const ServerMessageOutcome = union(enum) {
        update: UpdateOutcome,
        clipboard,
        other,
    };

    fn receiveNextServerMessage(self: *Client) ClientError!ServerMessageOutcome {
        var msg_type_buf: [1]u8 = undefined;
        try self.readExact(&msg_type_buf);

        const msg_type: protocol.ServerMessageType = @enumFromInt(msg_type_buf[0]);

        switch (msg_type) {
            .framebuffer_update => {
                const info = self.handleFramebufferUpdate() catch |err| {
                    switch (err) {
                        error.ProtocolError, error.UnsupportedEncoding => self.retire(),
                        else => {},
                    }
                    return err;
                };
                const mapped_full = if (self.pending_updates.items.len > 0)
                    !self.pending_updates.orderedRemove(0)
                else
                    false;
                const desktop_size_only = info.had_desktop_size and !info.had_data;
                const complete = info.covered_full or (mapped_full and !desktop_size_only);
                if (complete and info.had_data) self.framebuffer_valid = true;
                return .{ .update = .{
                    .complete = complete,
                    .mapped_full = mapped_full,
                    .had_data = info.had_data,
                    .desktop_size_only = desktop_size_only,
                    .legacy_desktop_size = info.legacy_desktop_size,
                    .resized = info.resized,
                    .layout_changed = info.layout_changed,
                } };
            },
            .set_colour_map_entries => {
                try self.skipColourMapEntries();
                return .other;
            },
            .bell => return .other,
            .server_cut_text => {
                try self.storeServerCutText();
                return .clipboard;
            },
            else => {
                log.warn("unknown server message type: {d}", .{msg_type_buf[0]});
                self.retire();
                return error.ProtocolError;
            },
        }
    }

    fn receiveUpdateOutcome(self: *Client) ClientError!UpdateOutcome {
        while (true) {
            switch (try self.receiveNextServerMessage()) {
                .update => |u| return u,
                .clipboard, .other => {},
            }
        }
    }

    pub fn receiveUpdate(self: *Client) ClientError!bool {
        const outcome = try self.receiveUpdateOutcome();
        return outcome.complete;
    }

    /// Wait for a new complete ServerCutText observation while consuming any
    /// interleaved framebuffer updates, bounded by the absolute deadline.
    /// Returns true only when the clipboard generation advanced (including an
    /// observed empty clipboard); false means no new observation before the
    /// deadline. Socket/framing errors propagate so callers do not mistake a
    /// failed read for an empty clipboard.
    pub fn waitForClipboardChange(self: *Client, generation_before: u32, deadline_ns: u64) ClientError!bool {
        if (deadline_ns == 0) return false;
        // Scope the read deadline to this wait so a partial message cannot
        // block past the caller's absolute deadline. setReadDeadline(0)
        // also restores the socket's default SO_RCVTIMEO.
        const saved_deadline = self.read_deadline_ns;
        self.read_deadline_ns = deadline_ns;
        defer self.setReadDeadline(saved_deadline);
        while (self.clipboard_generation == generation_before) {
            const s = self.stream orelse return error.Disconnected;
            if (monotonic.nowNs() >= deadline_ns) return false;
            io_deadline.waitReady(s.handle, std.posix.POLL.IN, deadline_ns) catch |err| switch (err) {
                error.Timeout => return false,
                error.WaitFailed => return error.Disconnected,
            };
            _ = try self.receiveNextServerMessage();
        }
        return true;
    }

    /// Consume all server messages already queued on the socket without
    /// waiting. Framebuffer updates and other messages are processed (so
    /// stream state stays aligned), and any complete ServerCutText installs
    /// the newest clipboard observation. Returns true if a clipboard
    /// observation was installed while draining.
    pub fn drainQueuedServerMessages(self: *Client) ClientError!bool {
        var saw_clipboard = false;
        while (true) {
            const s = self.stream orelse return error.Disconnected;
            var pfd = [_]std.posix.pollfd{.{
                .fd = s.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const rc = std.posix.poll(&pfd, 0) catch return error.Disconnected;
            if (rc == 0) break;
            switch (try self.receiveNextServerMessage()) {
                .clipboard => saw_clipboard = true,
                .update, .other => {},
            }
        }
        return saw_clipboard;
    }

    const FbUpdateInfo = struct {
        covered_full: bool = false,
        had_data: bool = false,
        had_desktop_size: bool = false,
        legacy_desktop_size: bool = false,
        resized: bool = false,
        layout_changed: bool = false,
    };

    /// Allocate a fresh zeroed framebuffer for new dimensions and drop the old
    /// one. Any pixel data from the previous dimensions is invalidated.
    fn replaceFramebuffer(self: *Client, new_width: u16, new_height: u16) ClientError!void {
        const fresh = Framebuffer.init(self.allocator, new_width, new_height, self.pixel_format) catch return error.OutOfMemory;
        if (self.framebuffer) |*old| old.deinit();
        self.framebuffer = fresh;
        self.width = new_width;
        self.height = new_height;
        self.framebuffer_valid = false;
    }

    fn setImplicitScreen(self: *Client, width: u16, height: u16) void {
        self.screens[0] = .{
            .id = 0,
            .x = 0,
            .y = 0,
            .width = width,
            .height = height,
            .flags = 0,
        };
        self.screen_count = 1;
    }

    /// Active screen layout: server-provided screens when ExtendedDesktopSize
    /// has been received, otherwise one implicit screen covering the whole
    /// framebuffer.
    pub fn screenLayout(self: *const Client) []const protocol.Screen {
        return self.screens[0..self.screen_count];
    }

    pub fn supportsExtendedDesktopSize(self: *const Client) bool {
        return self.extended_desktop_seen;
    }

    pub fn layoutGeneration(self: *const Client) u32 {
        return self.layout_generation;
    }

    fn handleExtendedDesktopSize(self: *Client, rect: protocol.RectHeader, info: *FbUpdateInfo) ClientError!bool {
        var payload_header: [4]u8 = undefined;
        try self.readExact(&payload_header);
        const n_screens: usize = payload_header[0];
        // payload_header[1..4] is padding.
        var parsed: [255]protocol.Screen = undefined;
        var i: usize = 0;
        while (i < n_screens) : (i += 1) {
            var buf: [16]u8 = undefined;
            try self.readExact(&buf);
            parsed[i] = .{
                .id = std.mem.readInt(u32, buf[0..4], .big),
                .x = std.mem.readInt(u16, buf[4..6], .big),
                .y = std.mem.readInt(u16, buf[6..8], .big),
                .width = std.mem.readInt(u16, buf[8..10], .big),
                .height = std.mem.readInt(u16, buf[10..12], .big),
                .flags = std.mem.readInt(u32, buf[12..16], .big),
            };
        }
        self.extended_desktop_seen = true;

        const reason = rect.x;
        const status = rect.y;
        if (reason == protocol.extended_desktop_reasons.client and
            status != protocol.set_desktop_result.success)
        {
            // A denied SetDesktopSize reply carries undefined dimensions and
            // screens; consume the rect but keep the current layout.
            log.warn("SetDesktopSize rejected with status {d}", .{status});
            return false;
        }
        if (!protocol.validateScreenLayout(parsed[0..n_screens], rect.width, rect.height)) {
            log.warn("invalid ExtendedDesktopSize layout: {d}x{d} with {d} screens", .{ rect.width, rect.height, n_screens });
            return error.ProtocolError;
        }
        const resized = rect.width != self.width or rect.height != self.height;
        if (resized) try self.replaceFramebuffer(rect.width, rect.height);
        @memcpy(self.screens[0..n_screens], parsed[0..n_screens]);
        self.screen_count = @intCast(n_screens);
        self.layout_generation +%= 1;
        info.layout_changed = true;
        if (resized) info.resized = true;
        return resized;
    }

    fn handleDesktopSize(self: *Client, rect: protocol.RectHeader, info: *FbUpdateInfo) ClientError!bool {
        if (rect.width == 0 or rect.height == 0) {
            log.warn("invalid DesktopSize {d}x{d}", .{ rect.width, rect.height });
            return error.ProtocolError;
        }
        const resized = rect.width != self.width or rect.height != self.height;
        if (resized) try self.replaceFramebuffer(rect.width, rect.height);
        self.setImplicitScreen(rect.width, rect.height);
        self.layout_generation +%= 1;
        info.layout_changed = true;
        info.legacy_desktop_size = true;
        if (resized) info.resized = true;
        return resized;
    }

    /// Applies one FramebufferUpdate message.
    fn handleFramebufferUpdate(self: *Client) ClientError!FbUpdateInfo {
        var header: [3]u8 = undefined;
        try self.readExact(&header);
        // header[0] = padding
        const num_rects = std.mem.readInt(u16, header[1..3], .big);

        var info = FbUpdateInfo{};
        var covered: u64 = 0;

        for (0..num_rects) |_| {
            var rect_buf: [12]u8 = undefined;
            try self.readExact(&rect_buf);
            const rect = protocol.RectHeader.decode(&rect_buf);

            switch (rect.encoding) {
                .raw => {
                    // Cursor pseudo-rects carry no screen pixels, so they
                    // must not count toward full-coverage detection.
                    const fb = &(self.framebuffer orelse return error.FramebufferNotReady);
                    info.had_data = true;
                    covered +|= @as(u64, rect.width) * @as(u64, rect.height);
                    try encodings.decodeRaw(self, fb, rect);
                },
                .zlib => {
                    const fb = &(self.framebuffer orelse return error.FramebufferNotReady);
                    info.had_data = true;
                    covered +|= @as(u64, rect.width) * @as(u64, rect.height);
                    encodings.decodeZlib(self, fb, rect) catch |err| {
                        self.retire();
                        return err;
                    };
                },
                .zrle => {
                    const fb = &(self.framebuffer orelse return error.FramebufferNotReady);
                    info.had_data = true;
                    covered +|= @as(u64, rect.width) * @as(u64, rect.height);
                    encodings.decodeZrle(self, fb, rect) catch |err| {
                        self.retire();
                        return err;
                    };
                },
                .tight => {
                    const fb = &(self.framebuffer orelse return error.FramebufferNotReady);
                    info.had_data = true;
                    covered +|= @as(u64, rect.width) * @as(u64, rect.height);
                    encodings.decodeTight(self, fb, rect) catch |err| {
                        self.retire();
                        return err;
                    };
                },
                .cursor => {
                    const fb = &(self.framebuffer orelse return error.FramebufferNotReady);
                    try encodings.decodeCursor(self, fb, rect);
                },
                .extended_desktop_size => {
                    info.had_desktop_size = true;
                    if (try self.handleExtendedDesktopSize(rect, &info)) {
                        // Data preceding a resize belonged to the old
                        // framebuffer and was discarded with it.
                        covered = 0;
                        info.had_data = false;
                    }
                },
                .desktop_size => {
                    info.had_desktop_size = true;
                    if (try self.handleDesktopSize(rect, &info)) {
                        covered = 0;
                        info.had_data = false;
                    }
                },
                else => {
                    log.warn("unsupported encoding: {}", .{rect.encoding});
                    return error.UnsupportedEncoding;
                },
            }
        }

        const fb = &(self.framebuffer orelse return error.FramebufferNotReady);
        const full_area: u64 = @as(u64, fb.width) * @as(u64, fb.height);
        info.covered_full = info.had_data and covered >= full_area;
        if (info.covered_full) self.framebuffer_valid = true;
        return info;
    }

    fn skipColourMapEntries(self: *Client) ClientError!void {
        var header: [5]u8 = undefined;
        try self.readExact(&header);
        const num_colours = std.mem.readInt(u16, header[3..5], .big);
        const skip_bytes = @as(usize, num_colours) * 6;
        try self.skipBytes(skip_bytes);
    }

    fn invalidateClipboardObservation(self: *Client) void {
        if (self.last_clipboard) |old| self.allocator.free(old);
        self.last_clipboard = null;
        self.clipboard_unrepresentable = true;
        self.clipboard_generation +%= 1;
    }

    fn storeServerCutText(self: *Client) ClientError!void {
        var header: [7]u8 = undefined;
        try self.readExact(&header);
        const length = std.mem.readInt(u32, header[3..7], .big);
        if (length > 4 * 1024 * 1024) {
            try self.skipBytes(length);
            self.invalidateClipboardObservation();
            log.warn("clipboard update exceeds 4 MiB; cached value invalidated", .{});
            return;
        }
        const buf = self.allocator.alloc(u8, length) catch {
            try self.skipBytes(length);
            self.invalidateClipboardObservation();
            log.warn("clipboard update allocation failed; cached value invalidated", .{});
            return;
        };
        // Only replace the previous complete clipboard observation after
        // the new payload has been read successfully.
        self.readExact(buf) catch |err| {
            self.allocator.free(buf);
            return err;
        };
        if (self.last_clipboard) |old| self.allocator.free(old);
        self.last_clipboard = buf;
        self.clipboard_unrepresentable = false;
        self.clipboard_generation +%= 1;
        log.info("clipboard received: {d} bytes", .{length});
    }

    fn skipBytes(self: *Client, count: anytype) ClientError!void {
        var remaining: usize = @intCast(count);
        var buf: [4096]u8 = undefined;
        while (remaining > 0) {
            const chunk = @min(remaining, buf.len);
            try self.readExact(buf[0..chunk]);
            remaining -= chunk;
        }
    }

    /// Wait for data on the VNC socket using kqueue (event-driven).
    /// Returns true if data is available, false on timeout or error.
    pub fn waitForData(self: *Client, timeout_ms: u32) bool {
        const EV_EOF: u16 = 0x8000;
        const s = self.stream orelse return false;
        const kq = std.posix.kqueue() catch return false;
        defer std.posix.close(kq);

        var changelist = [_]std.posix.Kevent{.{
            .ident = @intCast(s.handle),
            .filter = std.c.EVFILT.READ,
            .flags = std.c.EV.ADD | std.c.EV.ONESHOT,
            .fflags = 0,
            .data = 0,
            .udata = 0,
        }};
        var eventlist: [1]std.posix.Kevent = undefined;

        const sec: isize = @intCast(timeout_ms / 1000);
        const nsec: isize = @intCast((@as(u64, timeout_ms) % 1000) * 1_000_000);
        const timeout = std.posix.timespec{ .sec = sec, .nsec = nsec };

        const n = std.posix.kevent(kq, &changelist, &eventlist, &timeout) catch return false;
        if (n == 0) return false;
        if (eventlist[0].flags & EV_EOF != 0) return false;
        return eventlist[0].data > 0;
    }

    /// Synchronize the framebuffer with the server: request a full
    /// (non-incremental) update and keep consuming updates until one is
    /// received that completely defines the frame. Straggler responses to
    /// requests still in flight from earlier tool calls are consumed first
    /// (FIFO), so they can never be mistaken for a fresh baseline — this is
    /// what kept the first frame of vnc_capture_burst stale (#21).
    /// Request a non-incremental frame and consume updates until the
    /// framebuffer content is defined for the current dimensions. Servers
    /// supporting ExtendedDesktopSize answer every non-incremental request
    /// with a layout-only update and expect a follow-up incremental request
    /// for pixels (RFB forbids answering the layout with another
    /// non-incremental request, which would loop). Legacy DesktopSize keeps
    /// the classic non-incremental refresh.
    pub fn syncFullFrame(self: *Client) ClientError!void {
        try self.requestUpdate(false);
        var rounds: u32 = 0;
        var waiting_for_pixels = false;
        while (rounds < 16) : (rounds += 1) {
            const outcome = try self.receiveUpdateOutcome();
            if (outcome.complete and outcome.had_data) return;
            if (outcome.desktop_size_only) {
                if (outcome.legacy_desktop_size) {
                    try self.requestUpdate(false);
                } else {
                    try self.requestUpdate(true);
                }
                waiting_for_pixels = true;
                continue;
            }
            if (outcome.complete) {
                if (self.framebuffer_valid) return;
                // A non-incremental answer with no pixel data and no known
                // frame: ask for an incremental refresh instead of returning
                // an uninitialized framebuffer.
                try self.requestUpdate(true);
                waiting_for_pixels = true;
                continue;
            }
            if (waiting_for_pixels and self.framebuffer_valid) {
                // The follow-up request was answered without new pixels;
                // the already valid framebuffer is unchanged (layout-only).
                return;
            }
        }
        return error.ProtocolError;
    }

    /// syncFullFrame plus a guard against cold-server blank frames: some
    /// VNC servers (TightVNC-class, poll-driven mirror) answer a new or
    /// long-idle client with an all-black frame until their desktop poll
    /// cycle catches up with the newly attached client. A screenshot's long
    /// multi-request exchange rides out the cold period, but a burst's
    /// single quick baseline does not. If the synced framebuffer is all
    /// black, wait and re-sync (3 retries). Returns false when the frame is
    /// still all-black — the caller decides how to surface that.
    pub fn syncSettledFrame(self: *Client) ClientError!bool {
        var retries: u32 = 0;
        while (true) {
            try self.syncFullFrame();
            if (!self.framebufferAllBlack()) return true;
            if (retries >= 3) return false;
            retries += 1;
            std.Thread.sleep(300 * std.time.ns_per_ms);
        }
    }

    /// True when every framebuffer pixel decodes to RGB black.
    pub fn framebufferAllBlack(self: *Client) bool {
        const fb = &(self.framebuffer orelse return false);
        for (0..fb.height) |y| {
            for (0..fb.width) |x| {
                const px = fb.getPixelRgb(@intCast(x), @intCast(y));
                if (px[0] != 0 or px[1] != 0 or px[2] != 0) return false;
            }
        }
        return true;
    }

    /// Best-effort: consume responses to requests still in flight so the
    /// connection returns quiescent — no unread bytes, nothing owed by the
    /// server — when a tool call ends. Bounded by budget_ms.
    pub fn drainInflight(self: *Client, budget_ms: u32) void {
        var timer = std.time.Timer.start() catch return;
        while (self.pending_updates.items.len > 0) {
            const elapsed: u32 = @intCast(timer.read() / std.time.ns_per_ms);
            if (elapsed >= budget_ms) break;
            if (!self.waitForData(budget_ms - elapsed)) break;
            _ = self.receiveUpdate() catch break;
        }
    }

    /// Capture the current framebuffer as a screenshot
    pub fn screenshot(self: *Client) ClientError!*const Framebuffer {
        // Strategy: request incremental updates and wait for actual server
        // data using kqueue. This adapts to TightVNC's polling cycle —
        // returns as soon as the frame stabilizes instead of blind sleeping.
        //
        // 1. Non-incremental request for baseline frame (with cold-server
        //    all-black retry guard)
        // 2. Incremental requests to flush pending screen changes
        // 3. When no more data arrives within timeout, frame is current
        if (self.pointerEstimate() != null) try self.enableCursorEncoding();
        _ = try self.syncSettledFrame();

        // Flush pending changes: request incremental updates until the
        // server has nothing new (kqueue timeout = frame is stable)
        var rounds: u32 = 0;
        while (rounds < 5) : (rounds += 1) {
            try self.requestUpdate(true);
            if (!self.waitForData(300)) break; // No data — frame is stable
            _ = try self.receiveUpdate();
        }

        // Final non-incremental capture for a clean definitive frame
        try self.syncFullFrame();
        self.drainInflight(100);

        return &(self.framebuffer orelse return error.FramebufferNotReady);
    }

    /// True when the server has sent a visible cursor shape via the
    /// cursor pseudo-encoding.
    pub fn cursorVisible(self: *const Client) bool {
        if (self.cursor) |c| return c.visible;
        return false;
    }

    /// Snapshot of the cursor shape and pointer estimate for capture metadata.
    pub fn cursorSnapshot(self: *const Client) CursorSnapshot {
        var snap = CursorSnapshot{};
        if (self.pointerEstimate()) |lp| {
            snap.pointer_known = true;
            snap.pointer_x = lp[0];
            snap.pointer_y = lp[1];
        }
        if (self.cursor) |*c| {
            snap.shape_known = true;
            snap.shape_visible = c.visible;
            snap.hotspot_x = c.hotspot_x;
            snap.hotspot_y = c.hotspot_y;
            snap.width = c.width;
            snap.height = c.height;
            snap.shape = "color";
        }
        return snap;
    }

    /// Copy of the framebuffer with the cursor overlay stamped on top.
    /// The live framebuffer stays pure server state; image output uses
    /// this so composited cursor pixels never pollute screen content.
    pub fn compositedFramebuffer(self: *Client, allocator: std.mem.Allocator) ClientError!Framebuffer {
        return self.compositedFramebufferWithHighlight(allocator, false);
    }

    /// compositedFramebuffer with an optional oversized cyan pointer beacon
    /// drawn over the composited cursor shape. When the server does not send a
    /// cursor shape, the beacon is drawn at the pointer estimate on top of the
    /// server-rendered pointer. A shape the server explicitly hides is never
    /// highlighted.
    pub fn compositedFramebufferWithHighlight(self: *Client, allocator: std.mem.Allocator, highlight: bool) ClientError!Framebuffer {
        const fb = &(self.framebuffer orelse return error.FramebufferNotReady);
        var out = try Framebuffer.init(allocator, fb.width, fb.height, fb.pixel_format);
        errdefer out.deinit();
        @memcpy(out.data, fb.data);
        // The -239 encoding carries the shape and its hotspot, not the
        // screen position; the pointer position this client last commanded
        // is the only place to draw it from. Without a commanded position
        // there is nothing to anchor the shape to, so it is not painted.
        if (self.cursor) |*c| {
            if (c.visible) {
                if (self.pointerEstimate()) |lp| {
                    c.stampInto(&out, lp[0], lp[1]);
                    if (highlight) _ = drawCursorHighlight(&out, lp[0], lp[1]);
                }
            }
        } else if (highlight) {
            if (self.pointerEstimate()) |lp| _ = drawCursorHighlight(&out, lp[0], lp[1]);
        }
        return out;
    }

    /// screenshot() plus the cursor composite, for image output.
    pub fn screenshotComposited(self: *Client, allocator: std.mem.Allocator) ClientError!Framebuffer {
        return self.screenshotCompositedWithHighlight(allocator, false);
    }

    /// screenshot() plus the cursor composite and optional highlight overlay.
    pub fn screenshotCompositedWithHighlight(self: *Client, allocator: std.mem.Allocator, highlight: bool) ClientError!Framebuffer {
        _ = try self.screenshot();
        return try self.compositedFramebufferWithHighlight(allocator, highlight);
    }

    /// Send a key event
    pub fn sendKeyEvent(self: *Client, keysym: u32, down: bool) ClientError!void {
        try self.sendKeyEventMode(keysym, down, .normal);
    }

    fn sendKeyEventMode(self: *Client, keysym: u32, down: bool, mode: WriteMode) ClientError!void {
        var msg: [8]u8 = undefined;
        msg[0] = @intFromEnum(protocol.ClientMessageType.key_event);
        msg[1] = if (down) 1 else 0;
        msg[2] = 0; // padding
        msg[3] = 0; // padding
        std.mem.writeInt(u32, msg[4..8], keysym, .big);
        if (mode == .cleanup) {
            try self.writeAllCleanup(&msg);
        } else {
            try self.writeAll(&msg);
        }
    }

    pub const release_cleanup_grace_ns: u64 = 100 * std.time.ns_per_ms;

    /// Send the button-up release for a press already accepted on the wire,
    /// with a separately bounded cleanup grace even if the tool deadline has
    /// expired or the call was hard-cancelled. Does not extend the caller's
    /// budget for new input.
    pub fn sendPointerReleaseCleanup(self: *Client, x: u16, y: u16) ClientError!void {
        const saved = self.read_deadline_ns;
        self.read_deadline_ns = monotonic.nowNs() + release_cleanup_grace_ns;
        defer self.read_deadline_ns = saved;
        try self.sendPointerEventMode(x, y, 0, .cleanup);
    }

    /// Send a key-up release for a key-down already accepted on the wire,
    /// with the same separately bounded cleanup grace as pointer release.
    pub fn sendKeyReleaseCleanup(self: *Client, keysym: u32) ClientError!void {
        const saved = self.read_deadline_ns;
        self.read_deadline_ns = monotonic.nowNs() + release_cleanup_grace_ns;
        defer self.read_deadline_ns = saved;
        try self.sendKeyEventMode(keysym, false, .cleanup);
    }

    /// Send a pointer (mouse) event
    pub fn sendPointerEvent(self: *Client, x: u16, y: u16, button_mask: u8) ClientError!void {
        try self.sendPointerEventMode(x, y, button_mask, .normal);
    }

    fn sendPointerEventMode(self: *Client, x: u16, y: u16, button_mask: u8, mode: WriteMode) ClientError!void {
        var msg: [6]u8 = undefined;
        msg[0] = @intFromEnum(protocol.ClientMessageType.pointer_event);
        msg[1] = button_mask;
        std.mem.writeInt(u16, msg[2..4], x, .big);
        std.mem.writeInt(u16, msg[4..6], y, .big);
        if (mode == .cleanup) {
            try self.writeAllCleanup(&msg);
        } else {
            try self.writeAll(&msg);
        }
        // The estimate is recorded only after the command reached the
        // server; a failed write must not leave a position behind. Cursor
        // encoding negotiation happens on the capture path, never on the
        // input push/release path, so negotiation cannot make a delivered
        // press look unsent.
        self.setPointerEstimate(x, y);
    }

    /// Request the cursor pseudo-encoding. Servers such as LibVNCServer stop
    /// drawing the cursor into Raw pixels once they see -239, so this is only
    /// called on the capture path once a position estimate exists; before
    /// that the server-rendered cursor stays in the Raw pixels and captures
    /// keep showing it. Idempotent per connection.
    pub fn enableCursorEncoding(self: *Client) ClientError!void {
        if (self.cursor_encoding_on) return;
        try self.setEncodings(&cursor_encodings);
        self.cursor_encoding_on = true;
    }

    /// Record a pointer position established outside RFB, e.g. a successful
    /// helper-driven move in the same coordinate space. The RFB overlay is
    /// only an estimate; an external move supersedes it so captures do not
    /// keep drawing the shape at a stale position. Does not enable the
    /// cursor encoding: while it is off the server keeps rendering the
    /// pointer into Raw pixels at the true position.
    pub fn setPointerEstimate(self: *Client, x: u16, y: u16) void {
        self.last_pointer.store((@as(u32, x) << 16) | y, .release);
        self.has_pointer.store(true, .release);
    }

    /// Current pointer position estimate: commanded via PointerEvent or
    /// recorded from a helper-driven move; null when none exists.
    pub fn pointerEstimate(self: *const Client) ?[2]u16 {
        if (!self.has_pointer.load(.acquire)) return null;
        const packed_xy = self.last_pointer.load(.acquire);
        return .{ @intCast(packed_xy >> 16), @intCast(packed_xy & 0xffff) };
    }

    /// Get the last clipboard text received from the server (ServerCutText)
    pub fn getClipboard(self: *Client) ?[]const u8 {
        return self.last_clipboard;
    }

    pub fn clipboardGeneration(self: *const Client) u32 {
        return self.clipboard_generation;
    }

    pub fn clipboardUnrepresentable(self: *const Client) bool {
        return self.clipboard_unrepresentable;
    }

    /// Send clipboard text to remote (ClientCutText)
    pub fn sendClipboard(self: *Client, text: []const u8) ClientError!void {
        var writer = MessageWriter{ .client = self };
        var header: [8]u8 = undefined;
        header[0] = @intFromEnum(protocol.ClientMessageType.client_cut_text);
        header[1] = 0; // padding
        header[2] = 0;
        header[3] = 0;
        std.mem.writeInt(u32, header[4..8], @intCast(text.len), .big);
        try writer.push(&header);
        try writer.push(text);
    }
};

// --- Tests ---

const TestConn = struct {
    client: Client,
    server: std.net.Stream,
    listener: std.net.Server,

    fn deinit(self: *TestConn) void {
        self.client.disconnect();
        self.server.close();
        self.listener.deinit();
    }
};

/// Loopback TCP pair standing in for a VNC server connection.
fn testConnect(allocator: std.mem.Allocator, w: u16, h: u16) !TestConn {
    return testConnectPf(allocator, w, h, protocol.PixelFormat.default_rgb888);
}

fn testConnectPf(allocator: std.mem.Allocator, w: u16, h: u16, pf: protocol.PixelFormat) !TestConn {
    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(.{});
    errdefer listener.deinit();

    const server_side = try std.net.tcpConnectToAddress(listener.listen_address);
    errdefer server_side.close();

    const accepted = try listener.accept();
    errdefer accepted.stream.close();

    var client = Client{
        .stream = accepted.stream,
        .width = w,
        .height = h,
        .allocator = allocator,
    };
    client.framebuffer = try Framebuffer.init(allocator, w, h, pf);
    client.setImplicitScreen(w, h);
    return .{ .client = client, .server = server_side, .listener = listener };
}

/// Write a FramebufferUpdate carrying one cursor pseudo-encoding rect with
/// every pixel valid in the mask; pixels are supplied by the caller in the
/// framebuffer's pixel format.
fn writeCursorMsg(s: std.net.Stream, x: u16, y: u16, w: u16, h: u16, pixels: []const u8) !void {
    var msg = [_]u8{0} ** 16;
    msg[0] = 0;
    std.mem.writeInt(u16, msg[2..4], 1, .big);
    std.mem.writeInt(u16, msg[4..6], x, .big);
    std.mem.writeInt(u16, msg[6..8], y, .big);
    std.mem.writeInt(u16, msg[8..10], w, .big);
    std.mem.writeInt(u16, msg[10..12], h, .big);
    std.mem.writeInt(i32, msg[12..16], -239, .big);
    try writeServer(s, &msg);
    try writeServer(s, pixels);
    const row_bytes = (@as(usize, w) + 7) / 8;
    var mask: [64]u8 = [_]u8{0} ** 64;
    for (0..h) |row| {
        for (0..w) |col| {
            mask[row * row_bytes + col / 8] |= @as(u8, 0x80) >> @intCast(col % 8);
        }
    }
    try writeServer(s, mask[0 .. row_bytes * h]);
}

fn writeServer(s: std.net.Stream, bytes: []const u8) !void {
    try s.writeAll(bytes);
}

/// Write a raw framebuffer_update server message: one rect + pixel bytes.
fn writeUpdateMsg(s: std.net.Stream, x: u16, y: u16, w: u16, h: u16, pixels: []const u8) !void {
    var msg: [16]u8 = undefined;
    msg[0] = 0; // framebuffer_update
    msg[1] = 0; // padding
    std.mem.writeInt(u16, msg[2..4], 1, .big); // 1 rect
    std.mem.writeInt(u16, msg[4..6], x, .big);
    std.mem.writeInt(u16, msg[6..8], y, .big);
    std.mem.writeInt(u16, msg[8..10], w, .big);
    std.mem.writeInt(u16, msg[10..12], h, .big);
    std.mem.writeInt(i32, msg[12..16], 0, .big); // raw encoding
    try writeServer(s, &msg);
    try writeServer(s, pixels);
}

/// Write one ExtendedDesktopSize pseudo-rectangle update, optionally
/// followed by raw framebuffer data is NOT included (servers send layout in
/// its own update).
fn writeExtendedDesktopSizeMsg(s: std.net.Stream, reason: u16, status: u16, w: u16, h: u16, screens: []const protocol.Screen) !void {
    var msg: [4100]u8 = undefined;
    msg[0] = 0;
    msg[1] = 0;
    std.mem.writeInt(u16, msg[2..4], 1, .big);
    var off: usize = 4;
    std.mem.writeInt(u16, msg[off..][0..2], reason, .big);
    off += 2;
    std.mem.writeInt(u16, msg[off..][0..2], status, .big);
    off += 2;
    std.mem.writeInt(u16, msg[off..][0..2], w, .big);
    off += 2;
    std.mem.writeInt(u16, msg[off..][0..2], h, .big);
    off += 2;
    std.mem.writeInt(i32, msg[off..][0..4], -308, .big);
    off += 4;
    msg[off] = @intCast(screens.len);
    off += 1;
    msg[off] = 0;
    msg[off + 1] = 0;
    msg[off + 2] = 0;
    off += 3;
    for (screens) |scr| {
        std.mem.writeInt(u32, msg[off..][0..4], scr.id, .big);
        off += 4;
        std.mem.writeInt(u16, msg[off..][0..2], scr.x, .big);
        off += 2;
        std.mem.writeInt(u16, msg[off..][0..2], scr.y, .big);
        off += 2;
        std.mem.writeInt(u16, msg[off..][0..2], scr.width, .big);
        off += 2;
        std.mem.writeInt(u16, msg[off..][0..2], scr.height, .big);
        off += 2;
        std.mem.writeInt(u32, msg[off..][0..4], scr.flags, .big);
        off += 4;
    }
    try writeServer(s, msg[0..off]);
}

fn writeDesktopSizeMsg(s: std.net.Stream, w: u16, h: u16) !void {
    var msg: [16]u8 = undefined;
    msg[0] = 0;
    msg[1] = 0;
    std.mem.writeInt(u16, msg[2..4], 1, .big);
    std.mem.writeInt(u16, msg[4..6], 0, .big);
    std.mem.writeInt(u16, msg[6..8], 0, .big);
    std.mem.writeInt(u16, msg[8..10], w, .big);
    std.mem.writeInt(u16, msg[10..12], h, .big);
    std.mem.writeInt(i32, msg[12..16], -223, .big);
    try writeServer(s, &msg);
}

fn writeEmptyUpdateMsg(s: std.net.Stream) !void {
    const msg = [_]u8{ 0, 0, 0, 0 };
    try writeServer(s, &msg);
}

test "syncFullFrame skips stale straggler delta (burst first-frame regression)" {
    // Regression for vnc_capture_burst (#21): a previous tool call ended with
    // an incremental request still owed by the server. Its response (a delta)
    // must not be mistaken for the new non-incremental baseline — otherwise
    // frame 0 snapshots a stale, partially-updated framebuffer.
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 4, 2);
    defer conn.deinit();

    // Previous call's leftover: an incremental request, still in flight.
    try conn.client.requestUpdate(true);

    // Server responses, in wire order: the stale delta answering the old
    // request (1 pixel), then the full frame answering the new baseline.
    try writeUpdateMsg(conn.server, 0, 0, 1, 1, &.{ 0xFF, 0x00, 0x00, 0x00 });
    const full_pixels = [_]u8{0xAA} ** 32; // 4x2 px * 4bpp
    try writeUpdateMsg(conn.server, 0, 0, 4, 2, &full_pixels);

    try conn.client.syncFullFrame();

    // Every pixel came from the fresh full frame; the stale 0xFF delta at
    // (0,0) was overwritten, not used as the baseline.
    try std.testing.expectEqualSlices(u8, &full_pixels, conn.client.framebuffer.?.data);
    try std.testing.expectEqual(@as(usize, 0), conn.client.pending_updates.items.len);
}

test "ExtendedDesktopSize resizes framebuffer, stores screens and invalidates pixels" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 4, 2);
    defer conn.deinit();

    try std.testing.expectEqual(@as(usize, 1), conn.client.screenLayout().len);
    try std.testing.expectEqual(@as(u16, 4), conn.client.screenLayout()[0].width);

    var old_pixels: [4 * 2 * 4]u8 = undefined;
    @memset(&old_pixels, 0x55);
    try writeUpdateMsg(conn.server, 0, 0, 4, 2, &old_pixels);
    try std.testing.expect(try conn.client.receiveUpdate());
    try std.testing.expect(conn.client.framebuffer_valid);

    const screens = [_]protocol.Screen{
        .{ .id = 10, .x = 0, .y = 0, .width = 4, .height = 4, .flags = 0 },
        .{ .id = 20, .x = 4, .y = 0, .width = 4, .height = 4, .flags = 3 },
    };
    try writeExtendedDesktopSizeMsg(conn.server, 0, 0, 8, 4, &screens);
    try std.testing.expect(!try conn.client.receiveUpdate());
    try std.testing.expect(conn.client.supportsExtendedDesktopSize());
    try std.testing.expectEqual(@as(u16, 8), conn.client.width);
    try std.testing.expectEqual(@as(u16, 4), conn.client.height);
    try std.testing.expectEqual(@as(u16, 8), conn.client.framebuffer.?.width);
    try std.testing.expectEqual(@as(u16, 4), conn.client.framebuffer.?.height);
    try std.testing.expect(!conn.client.framebuffer_valid);
    try std.testing.expectEqual(@as(usize, 2), conn.client.screenLayout().len);
    try std.testing.expectEqual(@as(u32, 10), conn.client.screenLayout()[0].id);
    try std.testing.expectEqual(@as(u32, 20), conn.client.screenLayout()[1].id);
    try std.testing.expectEqual(@as(u32, 3), conn.client.screenLayout()[1].flags);
    try std.testing.expectEqual(@as(u32, 1), conn.client.layoutGeneration());
    for (conn.client.framebuffer.?.data) |b| try std.testing.expectEqual(@as(u8, 0), b);

    var fresh: [8 * 4 * 4]u8 = undefined;
    @memset(&fresh, 0x7A);
    try writeUpdateMsg(conn.server, 0, 0, 8, 4, &fresh);
    try std.testing.expect(try conn.client.receiveUpdate());
    try std.testing.expect(conn.client.framebuffer_valid);
    try std.testing.expectEqualSlices(u8, &fresh, conn.client.framebuffer.?.data);
}

test "ExtendedDesktopSize layout-only update preserves framebuffer pixels" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 8, 4);
    defer conn.deinit();

    var pixels: [8 * 4 * 4]u8 = undefined;
    @memset(&pixels, 0x33);
    try writeUpdateMsg(conn.server, 0, 0, 8, 4, &pixels);
    try std.testing.expect(try conn.client.receiveUpdate());

    const layout_a = [_]protocol.Screen{
        .{ .id = 1, .x = 0, .y = 0, .width = 4, .height = 4 },
        .{ .id = 2, .x = 4, .y = 0, .width = 4, .height = 4 },
    };
    try writeExtendedDesktopSizeMsg(conn.server, 0, 0, 8, 4, &layout_a);
    try std.testing.expect(!try conn.client.receiveUpdate());
    try std.testing.expectEqual(@as(usize, 2), conn.client.screenLayout().len);
    try std.testing.expect(conn.client.framebuffer_valid);
    try std.testing.expectEqualSlices(u8, &pixels, conn.client.framebuffer.?.data);

    const layout_b = [_]protocol.Screen{
        .{ .id = 2, .x = 0, .y = 0, .width = 3, .height = 4 },
        .{ .id = 1, .x = 3, .y = 0, .width = 5, .height = 4 },
    };
    try writeExtendedDesktopSizeMsg(conn.server, 2, 0, 8, 4, &layout_b);
    try std.testing.expect(!try conn.client.receiveUpdate());
    try std.testing.expectEqual(@as(u32, 2), conn.client.screenLayout()[0].id);
    try std.testing.expectEqual(@as(u16, 3), conn.client.screenLayout()[0].width);
    try std.testing.expectEqual(@as(u16, 5), conn.client.screenLayout()[1].width);
    try std.testing.expectEqualSlices(u8, &pixels, conn.client.framebuffer.?.data);
    try std.testing.expectEqual(@as(u32, 2), conn.client.layoutGeneration());
}

test "rejected SetDesktopSize reply keeps layout and consumes its payload" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 8, 4);
    defer conn.deinit();

    var pixels: [8 * 4 * 4]u8 = undefined;
    @memset(&pixels, 0x44);
    try writeUpdateMsg(conn.server, 0, 0, 8, 4, &pixels);
    try std.testing.expect(try conn.client.receiveUpdate());

    // Defined fields are undefined on denial; even a bogus layout must be
    // consumed without touching the active framebuffer or screen list.
    const bogus = [_]protocol.Screen{.{ .id = 99, .x = 0, .y = 0, .width = 0, .height = 0 }};
    try writeExtendedDesktopSizeMsg(conn.server, 1, 1, 0, 0, &bogus);
    try std.testing.expect(!try conn.client.receiveUpdate());
    try std.testing.expect(conn.client.supportsExtendedDesktopSize());
    try std.testing.expectEqual(@as(u16, 8), conn.client.width);
    try std.testing.expectEqual(@as(u16, 4), conn.client.height);
    try std.testing.expectEqual(@as(usize, 1), conn.client.screenLayout().len);
    try std.testing.expectEqual(@as(u16, 8), conn.client.screenLayout()[0].width);
    try std.testing.expectEqualSlices(u8, &pixels, conn.client.framebuffer.?.data);

    // Stream stays aligned for the next valid layout update.
    const good = [_]protocol.Screen{.{ .id = 7, .x = 0, .y = 0, .width = 8, .height = 4 }};
    try writeExtendedDesktopSizeMsg(conn.server, 0, 0, 8, 4, &good);
    try std.testing.expect(!try conn.client.receiveUpdate());
    try std.testing.expectEqual(@as(u32, 7), conn.client.screenLayout()[0].id);
}

test "invalid ExtendedDesktopSize layouts fail closed" {
    const allocator = std.testing.allocator;
    const Case = struct {
        w: u16,
        h: u16,
        screens: []const protocol.Screen,
    };
    const cases = [_]Case{
        .{ .w = 8, .h = 4, .screens = &.{} },
        .{ .w = 8, .h = 4, .screens = &.{.{ .id = 1, .x = 0, .y = 0, .width = 0, .height = 4 }} },
        .{ .w = 8, .h = 4, .screens = &.{.{ .id = 1, .x = 6, .y = 0, .width = 4, .height = 4 }} },
        .{ .w = 8, .h = 4, .screens = &.{.{ .id = 1, .x = 0, .y = 3, .width = 8, .height = 2 }} },
        .{ .w = 8, .h = 4, .screens = &.{
            .{ .id = 1, .x = 0, .y = 0, .width = 4, .height = 4 },
            .{ .id = 1, .x = 4, .y = 0, .width = 4, .height = 4 },
        } },
        .{ .w = 0, .h = 4, .screens = &.{.{ .id = 1, .x = 0, .y = 0, .width = 1, .height = 1 }} },
    };
    for (cases) |case| {
        var conn = try testConnect(allocator, 8, 4);
        defer conn.deinit();
        try writeExtendedDesktopSizeMsg(conn.server, 0, 0, case.w, case.h, case.screens);
        try std.testing.expectError(error.ProtocolError, conn.client.receiveUpdate());
        try std.testing.expect(conn.client.torn_down);
    }
}

test "syncFullFrame follows ExtendedDesktopSize reply with an incremental request" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 4, 2);
    defer conn.deinit();

    const screens = [_]protocol.Screen{
        .{ .id = 1, .x = 0, .y = 0, .width = 4, .height = 4 },
        .{ .id = 2, .x = 4, .y = 0, .width = 4, .height = 4 },
    };
    try writeExtendedDesktopSizeMsg(conn.server, 0, 0, 8, 4, &screens);
    var pixels: [8 * 4 * 4]u8 = undefined;
    @memset(&pixels, 0x66);
    try writeUpdateMsg(conn.server, 0, 0, 8, 4, &pixels);

    try conn.client.syncFullFrame();
    try std.testing.expectEqual(@as(u16, 8), conn.client.width);
    try std.testing.expectEqual(@as(u16, 4), conn.client.height);
    try std.testing.expectEqual(@as(usize, 2), conn.client.screenLayout().len);
    try std.testing.expectEqualSlices(u8, &pixels, conn.client.framebuffer.?.data);
    try std.testing.expect(conn.client.framebuffer_valid);
    try std.testing.expectEqual(@as(usize, 0), conn.client.pending_updates.items.len);

    var reqs: [20]u8 = undefined;
    try readExactStream(conn.server, &reqs);
    try std.testing.expectEqual(@as(u8, 3), reqs[0]);
    try std.testing.expectEqual(@as(u8, 0), reqs[1]); // non-incremental baseline
    try std.testing.expectEqual(@as(u8, 3), reqs[10]);
    try std.testing.expectEqual(@as(u8, 1), reqs[11]); // follow-up incremental
    try std.testing.expectEqual(@as(u16, 8), std.mem.readInt(u16, reqs[16..18], .big));
    try std.testing.expectEqual(@as(u16, 4), std.mem.readInt(u16, reqs[18..20], .big));
}

test "syncFullFrame follows legacy DesktopSize with a non-incremental refresh" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 4, 2);
    defer conn.deinit();

    try writeDesktopSizeMsg(conn.server, 6, 3);
    var pixels: [6 * 3 * 4]u8 = undefined;
    @memset(&pixels, 0x11);
    try writeUpdateMsg(conn.server, 0, 0, 6, 3, &pixels);

    try conn.client.syncFullFrame();
    try std.testing.expectEqual(@as(u16, 6), conn.client.width);
    try std.testing.expectEqual(@as(u16, 3), conn.client.height);
    try std.testing.expectEqual(@as(usize, 1), conn.client.screenLayout().len);
    try std.testing.expectEqual(@as(u16, 6), conn.client.screenLayout()[0].width);
    try std.testing.expectEqualSlices(u8, &pixels, conn.client.framebuffer.?.data);

    var reqs: [20]u8 = undefined;
    try readExactStream(conn.server, &reqs);
    try std.testing.expectEqual(@as(u8, 0), reqs[1]);
    try std.testing.expectEqual(@as(u8, 0), reqs[11]);
}

test "syncFullFrame accepts layout-only reply when framebuffer is already valid" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 4, 2);
    defer conn.deinit();

    var pixels: [4 * 2 * 4]u8 = undefined;
    @memset(&pixels, 0x22);
    try writeUpdateMsg(conn.server, 0, 0, 4, 2, &pixels);
    try std.testing.expect(try conn.client.receiveUpdate());
    try std.testing.expect(conn.client.framebuffer_valid);

    const screens = [_]protocol.Screen{.{ .id = 7, .x = 0, .y = 0, .width = 4, .height = 2 }};
    try writeExtendedDesktopSizeMsg(conn.server, 0, 0, 4, 2, &screens);
    try writeEmptyUpdateMsg(conn.server);

    try conn.client.syncFullFrame();
    try std.testing.expectEqual(@as(usize, 1), conn.client.screenLayout().len);
    try std.testing.expectEqual(@as(u32, 7), conn.client.screenLayout()[0].id);
    try std.testing.expectEqualSlices(u8, &pixels, conn.client.framebuffer.?.data);
    try std.testing.expectEqual(@as(usize, 0), conn.client.pending_updates.items.len);

    var reqs: [20]u8 = undefined;
    try readExactStream(conn.server, &reqs);
    try std.testing.expectEqual(@as(u8, 0), reqs[1]);
    try std.testing.expectEqual(@as(u8, 1), reqs[11]);
    try std.testing.expectEqual(@as(u16, 4), std.mem.readInt(u16, reqs[16..18], .big));
}

test "syncSettledFrame retries past a cold all-black first frame" {
    // Cold-server guard: first non-incremental response is a blank frame
    // (server poll cycle hasn't caught the new client yet); the retry must
    // fetch the real frame instead of handing the caller a black image.
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 4, 2);
    defer conn.deinit();

    const black = [_]u8{0} ** 32;
    const real = [_]u8{0x7F} ** 32;
    try writeUpdateMsg(conn.server, 0, 0, 4, 2, &black);
    try writeUpdateMsg(conn.server, 0, 0, 4, 2, &real);

    try std.testing.expect(try conn.client.syncSettledFrame());
    try std.testing.expectEqualSlices(u8, &real, conn.client.framebuffer.?.data);
}

test "syncSettledFrame gives up with false on persistent black" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 4, 2);
    defer conn.deinit();

    const black = [_]u8{0} ** 32;
    for (0..4) |_| try writeUpdateMsg(conn.server, 0, 0, 4, 2, &black);

    try std.testing.expect(!try conn.client.syncSettledFrame());
}

test "drainInflight consumes owed responses and idle returns immediately" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 4, 2);
    defer conn.deinit();

    // Burst-tail shape: incremental request sent, response arrives late.
    try conn.client.requestUpdate(true);
    try writeUpdateMsg(conn.server, 0, 0, 1, 1, &.{ 0x55, 0x55, 0x55, 0x55 });

    conn.client.drainInflight(1000);
    try std.testing.expectEqual(@as(usize, 0), conn.client.pending_updates.items.len);

    // Nothing owed: bounded by the kqueue timeout, consumes nothing.
    conn.client.drainInflight(50);
    try std.testing.expectEqual(@as(usize, 0), conn.client.pending_updates.items.len);
}

fn delayedCutTextThread(s: std.net.Stream, text: []const u8, delay_ms: u64) void {
    std.Thread.sleep(delay_ms * std.time.ns_per_ms);
    writeServerCutText(s, text) catch {};
}

fn overLimitCutTextThread(s: std.net.Stream, length: u32) void {
    const hdr: [8]u8 = .{ 3, 0, 0, 0, 0, 0, 0, 0 };
    var h = hdr;
    std.mem.writeInt(u32, h[4..8], length, .big);
    s.writeAll(&h) catch return;
    var zeros: [65536]u8 = [_]u8{0} ** 65536;
    var remaining: usize = length;
    while (remaining > 0) {
        const chunk = @min(remaining, zeros.len);
        s.writeAll(zeros[0..chunk]) catch return;
        remaining -= chunk;
    }
}

fn writeServerCutText(s: std.net.Stream, text: []const u8) !void {
    var hdr: [8]u8 = undefined;
    hdr[0] = 3; // server_cut_text
    hdr[1] = 0;
    hdr[2] = 0;
    hdr[3] = 0;
    std.mem.writeInt(u32, hdr[4..8], @intCast(text.len), .big);
    try s.writeAll(&hdr);
    if (text.len > 0) try s.writeAll(text);
}

test "waitForClipboardChange consumes update before queued cut text" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 4, 2);
    defer conn.deinit();

    // A valid empty FramebufferUpdate followed immediately by ServerCutText
    // in the same TCP write: the update must not stop clipboard reception.
    const text = "queued-after-frame";
    var combined: [4 + 8 + text.len]u8 = undefined;
    @memset(combined[0..4], 0);
    combined[4] = 3;
    combined[5] = 0;
    combined[6] = 0;
    combined[7] = 0;
    std.mem.writeInt(u32, combined[8..12], @intCast(text.len), .big);
    @memcpy(combined[12..], text);
    try writeServer(conn.server, &combined);

    const before = conn.client.clipboardGeneration();
    try std.testing.expect(try conn.client.waitForClipboardChange(before, monotonic.nowNs() + std.time.ns_per_s));
    try std.testing.expectEqualStrings(text, conn.client.getClipboard().?);
    try std.testing.expectEqual(before + 1, conn.client.clipboardGeneration());

    // An observed empty clipboard advances the generation and is valid.
    try writeServerCutText(conn.server, "");
    try std.testing.expect(try conn.client.waitForClipboardChange(before + 1, monotonic.nowNs() + std.time.ns_per_s));
    try std.testing.expectEqualStrings("", conn.client.getClipboard().?);

    // No new observation times out cleanly without fabricating empty text.
    const now = conn.client.clipboardGeneration();
    try std.testing.expect(!try conn.client.waitForClipboardChange(now, monotonic.nowNs() + 30 * std.time.ns_per_ms));
}

test "waitForClipboardChange bounds partial frame read by its deadline" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 4, 2);
    defer conn.deinit();
    try std.testing.expectEqual(@as(u64, 0), conn.client.read_deadline_ns);

    // Header promises 10 bytes but only 3 arrive; the peer stays open.
    const hdr: [8]u8 = .{ 3, 0, 0, 0, 0, 0, 0, 10 };
    try conn.server.writeAll(&hdr);
    try conn.server.writeAll("abc");

    const start = monotonic.nowNs();
    try std.testing.expectError(error.Disconnected, conn.client.waitForClipboardChange(conn.client.clipboardGeneration(), start + 60 * std.time.ns_per_ms));
    const elapsed = monotonic.nowNs() - start;
    try std.testing.expect(elapsed < 500 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u64, 0), conn.client.read_deadline_ns);
}

test "successful clipboard wait restores default socket read timeout" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 4, 2);
    defer conn.deinit();
    try std.testing.expectEqual(@as(u64, 0), conn.client.read_deadline_ns);

    try writeServerCutText(conn.server, "first");
    const before = conn.client.clipboardGeneration();
    try std.testing.expect(try conn.client.waitForClipboardChange(before, monotonic.nowNs() + 100 * std.time.ns_per_ms));
    try std.testing.expectEqual(@as(u64, 0), conn.client.read_deadline_ns);

    // A successful short wait must not leave a ~100ms SO_RCVTIMEO behind:
    // this next message arrives after 180ms and must use the default timeout.
    const t = try std.Thread.spawn(.{}, delayedCutTextThread, .{ conn.server, "second", 180 });
    var joined = false;
    defer if (!joined) t.join();
    _ = try conn.client.receiveNextServerMessage();
    t.join();
    joined = true;
    try std.testing.expectEqualStrings("second", conn.client.getClipboard().?);
}

test "drainQueuedServerMessages installs newer clipboard observations" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 4, 2);
    defer conn.deinit();

    try writeServerCutText(conn.server, "first");
    try std.testing.expect(conn.client.waitForData(200));
    try std.testing.expect(try conn.client.drainQueuedServerMessages());
    try std.testing.expectEqualStrings("first", conn.client.getClipboard().?);

    // Queued update + newer cut text in one write supersedes the cache.
    const text = "second";
    var combined: [4 + 8 + text.len]u8 = undefined;
    @memset(combined[0..4], 0);
    combined[4] = 3;
    combined[5] = 0;
    combined[6] = 0;
    combined[7] = 0;
    std.mem.writeInt(u32, combined[8..12], @intCast(text.len), .big);
    @memcpy(combined[12..], text);
    try writeServer(conn.server, &combined);
    try std.testing.expect(conn.client.waitForData(200));
    try std.testing.expect(try conn.client.drainQueuedServerMessages());
    try std.testing.expectEqualStrings("second", conn.client.getClipboard().?);
    try std.testing.expect(!try conn.client.drainQueuedServerMessages());
}

test "over-limit clipboard observation invalidates cache and later recovers" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 4, 2);
    defer conn.deinit();

    try writeServerCutText(conn.server, "small");
    try std.testing.expect(conn.client.waitForData(200));
    try std.testing.expect(try conn.client.drainQueuedServerMessages());
    try std.testing.expectEqualStrings("small", conn.client.getClipboard().?);
    try std.testing.expect(!conn.client.clipboardUnrepresentable());

    const over_len: u32 = 4 * 1024 * 1024 + 1;
    const t = try std.Thread.spawn(.{}, overLimitCutTextThread, .{ conn.server, over_len });
    var joined = false;
    defer if (!joined) t.join();
    try std.testing.expect(conn.client.waitForData(500));
    try std.testing.expect(try conn.client.drainQueuedServerMessages());
    t.join();
    joined = true;
    try std.testing.expect(conn.client.clipboardUnrepresentable());
    try std.testing.expect(conn.client.getClipboard() == null);

    // A later supported observation clears the invalidation and recovers.
    try writeServerCutText(conn.server, "recovered");
    try std.testing.expect(conn.client.waitForData(200));
    try std.testing.expect(try conn.client.drainQueuedServerMessages());
    try std.testing.expect(!conn.client.clipboardUnrepresentable());
    try std.testing.expectEqualStrings("recovered", conn.client.getClipboard().?);
}

test "framing errors retire the stream" {
    const allocator = std.testing.allocator;
    {
        var conn = try testConnect(allocator, 4, 2);
        defer conn.deinit();
        try conn.server.writeAll(&[_]u8{99});
        try std.testing.expectError(error.ProtocolError, conn.client.receiveNextServerMessage());
        try std.testing.expect(!conn.client.connected.load(.acquire));
        try std.testing.expect(conn.client.shut_down.load(.acquire));
        try std.testing.expect(conn.client.torn_down);
    }
    {
        var conn = try testConnect(allocator, 4, 2);
        defer conn.deinit();
        var msg: [16]u8 = undefined;
        @memset(&msg, 0);
        std.mem.writeInt(u16, msg[2..4], 1, .big);
        std.mem.writeInt(u16, msg[8..10], 1, .big);
        std.mem.writeInt(u16, msg[10..12], 1, .big);
        std.mem.writeInt(i32, msg[12..16], 99, .big);
        try conn.server.writeAll(&msg);
        try std.testing.expectError(error.UnsupportedEncoding, conn.client.receiveNextServerMessage());
        try std.testing.expect(!conn.client.connected.load(.acquire));
        try std.testing.expect(conn.client.shut_down.load(.acquire));
        try std.testing.expect(conn.client.torn_down);
    }
}

test "disconnect clears stream so deadline restoration cannot touch a closed fd" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 4, 2);
    defer conn.deinit();

    conn.client.setReadDeadline(monotonic.nowNs() + 100 * std.time.ns_per_ms);
    conn.client.disconnect();
    try std.testing.expect(conn.client.torn_down);
    try std.testing.expect(conn.client.stream == null);
    conn.client.setReadDeadline(0);
    try std.testing.expectEqual(@as(u64, 0), conn.client.read_deadline_ns);
}

test "failed ServerCutText read preserves the previous clipboard buffer" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 4, 2);
    defer conn.deinit();

    try writeServerCutText(conn.server, "first");
    _ = try conn.client.receiveNextServerMessage();
    try std.testing.expectEqualStrings("first", conn.client.getClipboard().?);

    // Second frame promises 10 bytes but only sends 3 before EOF.
    const hdr: [8]u8 = .{ 3, 0, 0, 0, 0, 0, 0, 10 };
    try conn.server.writeAll(&hdr);
    try conn.server.writeAll("abc");
    std.posix.shutdown(conn.server.handle, .send) catch {};
    try std.testing.expectError(error.Disconnected, conn.client.receiveNextServerMessage());
    try std.testing.expectEqualStrings("first", conn.client.getClipboard().?);
}

fn readExactStream(s: std.net.Stream, buf: []u8) !void {
    var total: usize = 0;
    while (total < buf.len) {
        const n = try s.read(buf[total..]);
        if (n == 0) return error.EndOfStream;
        total += n;
    }
}

const HsResult = struct { client: Client, err: ?ClientError = null };

fn hsConnectThread(r: *HsResult, allocator: std.mem.Allocator, port: u16) void {
    if (Client.connect(allocator, "127.0.0.1", port, null)) |client| {
        r.client = client;
    } else |err| {
        r.err = err;
    }
}

test "handshake negotiates compressed encodings with Raw fallback, cursor stays lazy" {
    const allocator = std.testing.allocator;
    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(.{});
    defer listener.deinit();
    const port = listener.listen_address.getPort();

    var res = HsResult{ .client = undefined };
    const thread = try std.Thread.spawn(.{}, hsConnectThread, .{ &res, allocator, port });

    // Server half of the handshake: version, None security, ServerInit.
    const accepted = try listener.accept();
    try accepted.stream.writeAll("RFB 003.008\n");
    try accepted.stream.writeAll(&[_]u8{ 1, 1 }); // one security type: None

    var ver: [12]u8 = undefined;
    try readExactStream(accepted.stream, &ver);
    var chosen: [1]u8 = undefined;
    try readExactStream(accepted.stream, &chosen);
    try std.testing.expectEqual(@as(u8, 1), chosen[0]);

    try accepted.stream.writeAll(&[_]u8{ 0, 0, 0, 0 }); // security result ok

    var client_init: [1]u8 = undefined;
    try readExactStream(accepted.stream, &client_init);

    var init: [24]u8 = [_]u8{0} ** 24;
    std.mem.writeInt(u16, init[0..2], 4, .big);
    std.mem.writeInt(u16, init[2..4], 2, .big);
    @memcpy(init[4..20], &protocol.PixelFormat.default_rgb888.encode());
    try accepted.stream.writeAll(&init);

    var pf_msg: [20]u8 = undefined;
    try readExactStream(accepted.stream, &pf_msg);

    var enc_hdr: [4]u8 = undefined;
    try readExactStream(accepted.stream, &enc_hdr);
    try std.testing.expectEqual(@as(u8, 2), enc_hdr[0]); // set_encodings
    const n_enc = std.mem.readInt(u16, enc_hdr[2..4], .big);
    // Tight/ZRLE/Zlib preferred ahead of Raw; requesting -239 up front would
    // make LibVNCServer-class servers stop drawing the cursor into Raw pixels
    // before the client has a position to draw it at. DesktopSize and
    // ExtendedDesktopSize are negotiated up front so the layout is known.
    try std.testing.expectEqual(@as(u16, 6), n_enc);
    var enc_body = try allocator.alloc(u8, n_enc * 4);
    defer allocator.free(enc_body);
    try readExactStream(accepted.stream, enc_body);
    const want_enc = [_]i32{ 7, 16, 6, 0, -308, -223 };
    for (want_enc, 0..) |want, idx| {
        try std.testing.expectEqual(want, std.mem.readInt(i32, enc_body[idx * 4 ..][0..4], .big));
    }

    accepted.stream.close();
    thread.join();
    if (res.err) |e| return e;
    res.client.disconnect();
}

test "cursor encoding enabled lazily, first capture keeps the server-rendered cursor" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 8, 8);
    defer conn.deinit();

    // A server that embeds the cursor into Raw pixels by default: the first
    // frame carries the pointer at (3,3). No input has been commanded, so
    // the client must not have requested -239 (a LibVNCServer-class server
    // stops drawing the cursor once it sees the encoding) and the first
    // capture must show the baked pixel.
    var bg_pixels: [256]u8 = [_]u8{0} ** 256;
    for (0..64) |i| bg_pixels[i * 4] = 0x80;
    const baked = (3 * 8 + 3) * 4;
    bg_pixels[baked] = 0xFF;
    bg_pixels[baked + 1] = 0xFF;
    bg_pixels[baked + 2] = 0xFF;
    try writeUpdateMsg(conn.server, 0, 0, 8, 8, &bg_pixels);
    _ = try conn.client.receiveUpdate();

    try std.testing.expect(conn.client.cursor == null);
    var comp = try conn.client.compositedFramebuffer(allocator);
    defer comp.deinit();
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 255, 255 }, &comp.getPixelRgb(3, 3));

    // Commanding the pointer records the estimate and sends only the
    // PointerEvent; cursor negotiation is deferred to the capture path.
    try conn.client.sendPointerEvent(5, 5, 0);
    var pe_msg: [6]u8 = undefined;
    try readExactStream(conn.server, &pe_msg);
    try std.testing.expectEqual(@as(u16, 5), std.mem.readInt(u16, pe_msg[2..4], .big));
    try std.testing.expectEqual(@as(u16, 5), std.mem.readInt(u16, pe_msg[4..6], .big));
    try conn.client.enableCursorEncoding();
    var enc_hdr: [4]u8 = undefined;
    try readExactStream(conn.server, &enc_hdr);
    try std.testing.expectEqual(@as(u16, 7), std.mem.readInt(u16, enc_hdr[2..4], .big));
    var enc_body: [28]u8 = undefined;
    try readExactStream(conn.server, &enc_body);
    const want_enc = [_]i32{ 7, 16, 6, 0, -239, -308, -223 };
    for (want_enc, 0..) |want, idx| {
        try std.testing.expectEqual(want, std.mem.readInt(i32, enc_body[idx * 4 ..][0..4], .big));
    }

    // The shape now arrives and is stamped at the commanded position.
    const white4 = [_]u8{ 0xFF, 0xFF, 0xFF, 0x00 } ** 4;
    try writeCursorMsg(conn.server, 0, 0, 2, 2, &white4);
    _ = try conn.client.receiveUpdate();
    comp.deinit();
    comp = try conn.client.compositedFramebuffer(allocator);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 255, 255 }, &comp.getPixelRgb(5, 5));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 255, 255 }, &comp.getPixelRgb(6, 6));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 128 }, &comp.getPixelRgb(4, 4));
    // The server-rendered pixel is still in the frame underneath.
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 255, 255 }, &comp.getPixelRgb(3, 3));
}

test "cursor pseudo-encoding stamps shapes at the commanded pointer position" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 8, 8);
    defer conn.deinit();

    // Background frame: rgb888 pixel 0x00000080 = RGB(0,0,128).
    var bg_pixels: [256]u8 = [_]u8{0} ** 256;
    for (0..64) |i| bg_pixels[i * 4] = 0x80;
    try writeUpdateMsg(conn.server, 0, 0, 8, 8, &bg_pixels);
    _ = try conn.client.receiveUpdate();

    const white9 = [_]u8{ 0xFF, 0xFF, 0xFF, 0x00 } ** 9; // little-endian rgb888
    const white4 = [_]u8{ 0xFF, 0xFF, 0xFF, 0x00 } ** 4;

    // A shape arrives before any pointer is commanded: it is stored but not
    // painted, because there is no position to anchor the hotspot to.
    try writeCursorMsg(conn.server, 1, 1, 3, 3, &white9);
    _ = try conn.client.receiveUpdate();
    try std.testing.expect(conn.client.cursorVisible());
    var comp = try conn.client.compositedFramebuffer(allocator);
    defer comp.deinit();
    try std.testing.expectEqualSlices(u8, conn.client.framebuffer.?.data, comp.data);

    // Command the pointer to (4,4). The 3x3 shape's hotspot is (1,1), so it
    // is placed with top-left at (4,4)-(1,1) = (3,3).
    try conn.client.sendPointerEvent(4, 4, 0);
    comp.deinit();
    comp = try conn.client.compositedFramebuffer(allocator);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 255, 255 }, &comp.getPixelRgb(3, 3));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 255, 255 }, &comp.getPixelRgb(4, 4));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 255, 255 }, &comp.getPixelRgb(5, 5));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 128 }, &comp.getPixelRgb(2, 2));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 128 }, &comp.getPixelRgb(6, 6));
    // The live framebuffer stays pure server state.
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 128 }, &conn.client.framebuffer.?.getPixelRgb(4, 4));

    // Same shape, pointer moved to (7,7): top-left (6,6). The 3x3 span would
    // reach (8,8); the part past the 8x8 frame is clipped, not written.
    try conn.client.sendPointerEvent(7, 7, 0);
    comp.deinit();
    comp = try conn.client.compositedFramebuffer(allocator);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 255, 255 }, &comp.getPixelRgb(6, 6));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 255, 255 }, &comp.getPixelRgb(7, 7));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 128 }, &comp.getPixelRgb(5, 5));

    // A new shape replaces the old wholesale. Hotspot (2,2), pointer (1,1):
    // top-left (-1,-1), so the top/left rows and columns hang off-frame and
    // are clipped; the visible quarter lands on (0,0)..(1,1).
    try conn.client.sendPointerEvent(1, 1, 0);
    try writeCursorMsg(conn.server, 2, 2, 3, 3, &white9);
    _ = try conn.client.receiveUpdate();
    comp.deinit();
    comp = try conn.client.compositedFramebuffer(allocator);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 255, 255 }, &comp.getPixelRgb(0, 0));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 255, 255 }, &comp.getPixelRgb(1, 1));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 128 }, &comp.getPixelRgb(2, 2));
    // The previous shape's pixels are gone.
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 128 }, &comp.getPixelRgb(6, 6));

    // Mask gating: 2x2 shape, hotspot (0,0), pointer (2,2) -> top-left (2,2).
    // Only the top mask row is set, so only that pixel row is painted.
    try conn.client.sendPointerEvent(2, 2, 0);
    var mask_msg = [_]u8{0} ** 16;
    mask_msg[0] = 0;
    std.mem.writeInt(u16, mask_msg[2..4], 1, .big);
    std.mem.writeInt(u16, mask_msg[4..6], 0, .big); // hotspot x
    std.mem.writeInt(u16, mask_msg[6..8], 0, .big); // hotspot y
    std.mem.writeInt(u16, mask_msg[8..10], 2, .big); // width
    std.mem.writeInt(u16, mask_msg[10..12], 2, .big); // height
    std.mem.writeInt(i32, mask_msg[12..16], -239, .big);
    try writeServer(conn.server, &mask_msg);
    try writeServer(conn.server, &white4);
    try writeServer(conn.server, &[_]u8{ 0xC0, 0x00 }); // row0: both valid, row1: none
    _ = try conn.client.receiveUpdate();
    comp.deinit();
    comp = try conn.client.compositedFramebuffer(allocator);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 255, 255 }, &comp.getPixelRgb(2, 2));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 255, 255 }, &comp.getPixelRgb(3, 2));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 128 }, &comp.getPixelRgb(2, 3));

    // A zero-sized cursor rect hides the pointer; no payload follows.
    var hide_msg = [_]u8{0} ** 16;
    hide_msg[0] = 0;
    std.mem.writeInt(u16, hide_msg[2..4], 1, .big);
    std.mem.writeInt(u16, hide_msg[8..10], 0, .big); // width 0
    std.mem.writeInt(u16, hide_msg[10..12], 0, .big); // height 0
    std.mem.writeInt(i32, hide_msg[12..16], -239, .big);
    try writeServer(conn.server, &hide_msg);
    _ = try conn.client.receiveUpdate();
    try std.testing.expect(!conn.client.cursorVisible());
    comp.deinit();
    comp = try conn.client.compositedFramebuffer(allocator);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 128 }, &comp.getPixelRgb(2, 2));
}

test "cursor pixels stamp byte-exact in RGB565" {
    const allocator = std.testing.allocator;
    const pf = protocol.PixelFormat{
        .bits_per_pixel = 16,
        .depth = 16,
        .big_endian = false,
        .true_colour = true,
        .red_max = 31,
        .green_max = 63,
        .blue_max = 31,
        .red_shift = 11,
        .green_shift = 5,
        .blue_shift = 0,
    };
    var conn = try testConnectPf(allocator, 4, 2, pf);
    defer conn.deinit();

    // Background: rgb565 0xF800 = RGB(255,0,0), little-endian bytes.
    var bg_pixels: [16]u8 = [_]u8{ 0x00, 0xF8 } ** 8;
    try writeUpdateMsg(conn.server, 0, 0, 4, 2, &bg_pixels);
    _ = try conn.client.receiveUpdate();

    // Cursor pixel 0x0800: red component 1 of 31. An RGB round trip would
    // quantize it away (1 -> 8 -> 0); the byte-exact copy must preserve
    // the original pixel bytes.
    try conn.client.sendPointerEvent(1, 1, 0);
    const cur_pixels = [_]u8{ 0x00, 0x08 };
    // Hotspot (0,0): the 1x1 shape is placed at the pointer position (1,1).
    try writeCursorMsg(conn.server, 0, 0, 1, 1, &cur_pixels);
    _ = try conn.client.receiveUpdate();

    var comp = try conn.client.compositedFramebuffer(allocator);
    defer comp.deinit();
    const off = (1 * @as(usize, conn.client.width) + 1) * 2; // pixel (1,1), 2 bytes each
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x08 }, comp.data[off .. off + 2]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 8, 0, 0 }, &comp.getPixelRgb(1, 1));
    // Neighbouring pixel untouched.
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0xF8 }, comp.data[off - 2 .. off]);
}

test "cursor pixels stamp byte-exact in RGB332" {
    const allocator = std.testing.allocator;
    const pf = protocol.PixelFormat{
        .bits_per_pixel = 8,
        .depth = 8,
        .big_endian = false,
        .true_colour = true,
        .red_max = 7,
        .green_max = 7,
        .blue_max = 3,
        .red_shift = 5,
        .green_shift = 2,
        .blue_shift = 0,
    };
    var conn = try testConnectPf(allocator, 4, 2, pf);
    defer conn.deinit();

    // Background: rgb332 0x00, black.
    var bg_pixels: [8]u8 = [_]u8{0} ** 8;
    try writeUpdateMsg(conn.server, 0, 0, 4, 2, &bg_pixels);
    _ = try conn.client.receiveUpdate();

    // Cursor pixel 0x6D: r=3/7, g=3/7, b=1/3, mid-range components. A
    // decode and floor re-encode round trip would quantize it to 0x49;
    // the byte-exact copy must preserve the original pixel byte.
    try conn.client.sendPointerEvent(1, 1, 0);
    const cur_pixels = [_]u8{0x6D};
    // Hotspot (0,0): the 1x1 shape is placed at the pointer position (1,1).
    try writeCursorMsg(conn.server, 0, 0, 1, 1, &cur_pixels);
    _ = try conn.client.receiveUpdate();

    var comp = try conn.client.compositedFramebuffer(allocator);
    defer comp.deinit();
    const off = 1 * @as(usize, conn.client.width) + 1; // pixel (1,1), 1 byte each
    try std.testing.expectEqualSlices(u8, &[_]u8{0x6D}, comp.data[off .. off + 1]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 109, 109, 85 }, &comp.getPixelRgb(1, 1));
    // Neighbouring pixel untouched.
    try std.testing.expectEqualSlices(u8, &[_]u8{0x00}, comp.data[off - 1 .. off]);
}

test "cursor rect beyond the payload budget drops the connection" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 4, 2);
    defer conn.deinit();

    // Wire-supplied dimensions are untrusted: 513x513 would ask for over
    // 1 MB. The client must reject on the rect header alone, before
    // touching the payload, and drop the connection rather than desync
    // the stream; the pool reconnects on next use.
    var msg = [_]u8{0} ** 16;
    msg[0] = 0; // framebuffer_update
    std.mem.writeInt(u16, msg[2..4], 1, .big); // 1 rect
    std.mem.writeInt(u16, msg[8..10], 513, .big); // width over budget
    std.mem.writeInt(u16, msg[10..12], 513, .big); // height over budget
    std.mem.writeInt(i32, msg[12..16], -239, .big);
    try writeServer(conn.server, &msg);

    try std.testing.expectError(error.ProtocolError, conn.client.receiveUpdate());
    try std.testing.expect(!conn.client.connected.load(.acquire));
}

test "cursor allocation failure retires the partially read stream" {
    // mode 0 fails the pixel allocation; mode 1 reads pixels then fails the
    // mask allocation. Both leave the payload partially read, so the stream
    // must be retired rather than reused.
    for ([_]u8{ 0, 1 }) |mode| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var conn = try testConnect(failing.allocator(), 4, 2);
        defer conn.deinit();
        const bpp = conn.client.framebuffer.?.pixel_format.bytesPerPixel();
        var pixel_buf = [_]u8{0xFF} ** 16;
        try writeCursorMsg(conn.server, 0, 0, 1, 1, pixel_buf[0..bpp]);
        failing.fail_index = failing.alloc_index + mode;
        try std.testing.expectError(error.OutOfMemory, conn.client.receiveNextServerMessage());
        try std.testing.expect(conn.client.torn_down);
        try std.testing.expect(conn.client.shut_down.load(.acquire));
        try std.testing.expect(!conn.client.connected.load(.acquire));
    }
}

test "client state transitions are cancellation-safe" {
    // The pool's reservation lifecycle (reserve -> publish -> ready, with
    // cancellation and retirement interleaved) must never leave a client
    // that looks healthy with a dead socket, or carry an invalid descriptor
    // into close/shutdown. Each scenario uses a real loopback socket pair;
    // the kernel completes the handshake into the accept backlog, so one
    // thread suffices.
    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(.{ .reuse_address = true });
    defer listener.deinit();

    const pair = struct {
        fn one(l: *std.net.Server) !struct { c: std.net.Stream, s: std.net.Stream } {
            const c = try std.net.tcpConnectToAddress(l.listen_address);
            const a = try l.accept();
            return .{ .c = c, .s = a.stream };
        }
    }.one;

    // Happy path: publish installs the socket, ready marks it healthy.
    {
        const p = try pair(&listener);
        defer p.s.close();
        var client = Client{ .allocator = std.testing.allocator };
        client.handshaking.store(true, .release);
        try std.testing.expect(client.publishStream(p.c));
        try std.testing.expect(client.markReady());
        try std.testing.expect(client.connected.load(.acquire));
        try std.testing.expect(!client.handshaking.load(.acquire));
        client.disconnect();
    }

    // Cancellation before publication: the fresh socket is never installed
    // (and is closed, not leaked), and a late ready transition fails.
    {
        const p = try pair(&listener);
        defer p.s.close();
        var client = Client{ .allocator = std.testing.allocator };
        client.handshaking.store(true, .release);
        client.shutdown();
        try std.testing.expect(!client.publishStream(p.c));
        try std.testing.expect(!client.markReady());
        try std.testing.expect(!client.connected.load(.acquire));
        // The rejected socket was closed by publishStream: the server end
        // sees EOF, not a silent hang.
        const tv = std.posix.timeval{ .sec = 2, .usec = 0 };
        std.posix.setsockopt(p.s.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
        var buf: [16]u8 = undefined;
        const n = p.s.read(&buf) catch return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 0), n);
        client.disconnect();
    }

    // Cancellation at the end of the handshake (the race a plain
    // connected.store after the last successful read would lose): the
    // client must not be marked ready over a shut-down socket.
    {
        const p = try pair(&listener);
        defer p.s.close();
        var client = Client{ .allocator = std.testing.allocator };
        client.handshaking.store(true, .release);
        try std.testing.expect(client.publishStream(p.c));
        client.shutdown();
        try std.testing.expect(!client.markReady());
        try std.testing.expect(!client.connected.load(.acquire));
        client.disconnect();
    }

    // Retirement: a failed reservation stops being handshaking, tears the
    // socket down, and refuses any later publish or ready transition.
    // Repeated disconnect is harmless (the close is not repeatable).
    {
        const p = try pair(&listener);
        defer p.s.close();
        var client = Client{ .allocator = std.testing.allocator };
        client.handshaking.store(true, .release);
        try std.testing.expect(client.publishStream(p.c));
        client.retire();
        try std.testing.expect(!client.handshaking.load(.acquire));
        try std.testing.expect(!client.connected.load(.acquire));
        try std.testing.expect(client.shut_down.load(.acquire));
        client.disconnect(); // torn down by retire: no-op, no double close
        const p2 = try pair(&listener);
        defer p2.s.close();
        try std.testing.expect(!client.publishStream(p2.c));
        try std.testing.expect(!client.markReady());
    }
}

const ClientWaitGate = struct {
    var block_at: u32 = 0;
    var calls: u32 = 0;

    fn reset(at: u32) void {
        block_at = at;
        calls = 0;
    }

    fn hook(fd: std.posix.fd_t, events: i16, deadline_ns: u64) io_deadline.WaitError!void {
        calls += 1;
        if (calls == block_at) {
            while (monotonic.nowNs() < deadline_ns) std.Thread.sleep(1 * std.time.ns_per_ms);
            return;
        }
        const saved = io_deadline.test_wait_hook;
        io_deadline.test_wait_hook = null;
        defer io_deadline.test_wait_hook = saved;
        return io_deadline.waitReady(fd, events, deadline_ns);
    }
};

fn readPeerAvailable(peer: std.net.Stream, out: []u8) usize {
    var pfd = [_]std.posix.pollfd{.{
        .fd = peer.handle,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    const rc = std.posix.poll(&pfd, 30) catch return 0;
    if (rc == 0) return 0;
    return peer.read(out) catch 0;
}

test "first click and wheel press readiness across expiry send nothing" {
    const allocator = std.testing.allocator;
    io_deadline.test_wait_hook = ClientWaitGate.hook;
    defer io_deadline.test_wait_hook = null;
    for ([_]u8{ 1, 8 }) |mask| {
        var conn = try testConnect(allocator, 4, 2);
        defer conn.deinit();
        conn.client.connected.store(true, .release);
        conn.client.setReadDeadline(monotonic.nowNs() + 80 * std.time.ns_per_ms);
        ClientWaitGate.reset(1);
        try std.testing.expectError(error.Timeout, conn.client.sendPointerEvent(10, 20, mask));
        try std.testing.expectEqual(@as(u32, 1), ClientWaitGate.calls);
        try std.testing.expect(conn.client.connected.load(.acquire));
        var wire: [32]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 0), readPeerAvailable(conn.server, &wire));
    }
}

test "first click and wheel press send only pointer events" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 4, 2);
    defer conn.deinit();
    conn.client.connected.store(true, .release);

    var expected: [6]u8 = undefined;
    expected[0] = 5;
    expected[1] = 1;
    std.mem.writeInt(u16, expected[2..4], 10, .big);
    std.mem.writeInt(u16, expected[4..6], 20, .big);
    try conn.client.sendPointerEvent(10, 20, 1);
    var pe: [6]u8 = undefined;
    try readExactStream(conn.server, &pe);
    try std.testing.expectEqualSlices(u8, &expected, &pe);
    var extra: [32]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), readPeerAvailable(conn.server, &extra));

    expected[1] = 8;
    try conn.client.sendPointerEvent(10, 20, 8);
    try readExactStream(conn.server, &pe);
    try std.testing.expectEqualSlices(u8, &expected, &pe);
    try std.testing.expectEqual(@as(usize, 0), readPeerAvailable(conn.server, &extra));
}

test "ClientCutText body expiry retires the desynchronized stream" {
    const allocator = std.testing.allocator;
    io_deadline.test_wait_hook = ClientWaitGate.hook;
    defer io_deadline.test_wait_hook = null;
    var conn = try testConnect(allocator, 4, 2);
    defer conn.deinit();
    conn.client.connected.store(true, .release);
    conn.client.setReadDeadline(monotonic.nowNs() + 80 * std.time.ns_per_ms);
    // Call 1 is the 8-byte header; call 2 is the body.
    ClientWaitGate.reset(2);
    try std.testing.expectError(error.Disconnected, conn.client.sendClipboard("abc"));
    try std.testing.expectEqual(@as(u32, 2), ClientWaitGate.calls);
    try std.testing.expect(!conn.client.connected.load(.acquire));
    try std.testing.expect(conn.client.shut_down.load(.acquire));
    try std.testing.expect(conn.client.torn_down);
    var wire: [32]u8 = undefined;
    const n = readPeerAvailable(conn.server, &wire);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 6, 0, 0, 0, 0, 0, 0, 3 }, wire[0..n]);
}

test "SetEncodings entry expiry retires the desynchronized stream" {
    const allocator = std.testing.allocator;
    io_deadline.test_wait_hook = ClientWaitGate.hook;
    defer io_deadline.test_wait_hook = null;
    var conn = try testConnect(allocator, 4, 2);
    defer conn.deinit();
    conn.client.connected.store(true, .release);
    conn.client.setReadDeadline(monotonic.nowNs() + 80 * std.time.ns_per_ms);
    // Calls: header, tight, ZRLE, Zlib, raw (blocks), cursor, -308, -223.
    ClientWaitGate.reset(5);
    try std.testing.expectError(error.Disconnected, conn.client.enableCursorEncoding());
    try std.testing.expectEqual(@as(u32, 5), ClientWaitGate.calls);
    try std.testing.expect(!conn.client.cursor_encoding_on);
    try std.testing.expect(!conn.client.connected.load(.acquire));
    try std.testing.expect(conn.client.shut_down.load(.acquire));
    try std.testing.expect(conn.client.torn_down);
    var wire: [32]u8 = undefined;
    const n = readPeerAvailable(conn.server, &wire);
    try std.testing.expectEqualSlices(u8, &[_]u8{
        2, 0, 0, 7,
        0, 0, 0, 7,
        0, 0, 0, 16,
        0, 0, 0, 6,
    }, wire[0..n]);
}

test "cursor highlight draws pointer beacon and metadata follows pointer estimate" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 80, 80);
    defer conn.deinit();
    conn.client.setPointerEstimate(40, 40);

    const snap = conn.client.cursorSnapshot();
    try std.testing.expect(snap.pointer_known);
    try std.testing.expectEqual(@as(u16, 40), snap.pointer_x);
    try std.testing.expectEqual(@as(u16, 40), snap.pointer_y);
    try std.testing.expect(!snap.shape_known);

    conn.client.framebuffer.?.setPixelRgb(38, 50, .{ 200, 100, 50 });
    var plain = try conn.client.compositedFramebuffer(allocator);
    defer plain.deinit();
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0 }, &plain.getPixelRgb(42, 50));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 200, 100, 50 }, &plain.getPixelRgb(38, 50));

    var highlighted = try conn.client.compositedFramebufferWithHighlight(allocator, true);
    defer highlighted.deinit();
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 230, 255 }, &highlighted.getPixelRgb(42, 50));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0 }, &highlighted.getPixelRgb(38, 50));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 255, 255 }, &highlighted.getPixelRgb(36, 50));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 93, 103 }, &highlighted.getPixelRgb(28, 64));
    // The live framebuffer stays pure server state.
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0 }, &conn.client.framebuffer.?.getPixelRgb(42, 50));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 200, 100, 50 }, &conn.client.framebuffer.?.getPixelRgb(38, 50));

    // A visible shape is stamped first and the beacon is drawn over it; a
    // zero-sized shape hides the pointer and suppresses the highlight without
    // clearing the shape metadata.
    const white20 = [_]u8{ 0xFF, 0xFF, 0xFF, 0x00 } ** (20 * 20);
    try writeCursorMsg(conn.server, 0, 0, 20, 20, &white20);
    _ = try conn.client.receiveUpdate();
    const visible_snap = conn.client.cursorSnapshot();
    try std.testing.expect(visible_snap.shape_known);
    try std.testing.expect(visible_snap.shape_visible);
    var stamped = try conn.client.compositedFramebuffer(allocator);
    defer stamped.deinit();
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 255, 255 }, &stamped.getPixelRgb(42, 50));
    var stamped_highlighted = try conn.client.compositedFramebufferWithHighlight(allocator, true);
    defer stamped_highlighted.deinit();
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 230, 255 }, &stamped_highlighted.getPixelRgb(42, 50));
    try writeCursorMsg(conn.server, 0, 0, 0, 0, "");
    _ = try conn.client.receiveUpdate();
    try std.testing.expect(conn.client.cursorSnapshot().shape_known);
    try std.testing.expect(!conn.client.cursorSnapshot().shape_visible);
    var hidden = try conn.client.compositedFramebufferWithHighlight(allocator, true);
    defer hidden.deinit();
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0 }, &hidden.getPixelRgb(42, 50));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0 }, &hidden.getPixelRgb(28, 64));
}

test "cursor highlight preserves untouched low-depth pixels" {
    const allocator = std.testing.allocator;
    const pf565 = protocol.PixelFormat{
        .bits_per_pixel = 16,
        .depth = 16,
        .big_endian = false,
        .true_colour = true,
        .red_max = 31,
        .green_max = 63,
        .blue_max = 31,
        .red_shift = 11,
        .green_shift = 5,
        .blue_shift = 0,
    };
    var conn565 = try testConnectPf(allocator, 80, 80, pf565);
    defer conn565.deinit();
    const off565 = (20 * 80 + 10) * 2;
    conn565.client.framebuffer.?.data[off565] = 0x00;
    conn565.client.framebuffer.?.data[off565 + 1] = 0x08;
    conn565.client.setPointerEstimate(60, 60);
    var plain565 = try conn565.client.compositedFramebuffer(allocator);
    defer plain565.deinit();
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x08 }, plain565.data[off565 .. off565 + 2]);
    var hl565 = try conn565.client.compositedFramebufferWithHighlight(allocator, true);
    defer hl565.deinit();
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x08 }, hl565.data[off565 .. off565 + 2]);

    const pf332 = protocol.PixelFormat{
        .bits_per_pixel = 8,
        .depth = 8,
        .big_endian = false,
        .true_colour = true,
        .red_max = 7,
        .green_max = 7,
        .blue_max = 3,
        .red_shift = 5,
        .green_shift = 2,
        .blue_shift = 0,
    };
    var conn332 = try testConnectPf(allocator, 80, 80, pf332);
    defer conn332.deinit();
    const off332 = 20 * 80 + 10;
    conn332.client.framebuffer.?.data[off332] = 0x6D;
    conn332.client.setPointerEstimate(60, 60);
    var plain332 = try conn332.client.compositedFramebuffer(allocator);
    defer plain332.deinit();
    try std.testing.expectEqualSlices(u8, &[_]u8{0x6D}, plain332.data[off332 .. off332 + 1]);
    var hl332 = try conn332.client.compositedFramebufferWithHighlight(allocator, true);
    defer hl332.deinit();
    try std.testing.expectEqualSlices(u8, &[_]u8{0x6D}, hl332.data[off332 .. off332 + 1]);
}

test "setPixelRgb encodes RGB565 pixels" {
    const allocator = std.testing.allocator;
    const pf = protocol.PixelFormat{
        .bits_per_pixel = 16,
        .depth = 16,
        .big_endian = false,
        .true_colour = true,
        .red_max = 31,
        .green_max = 63,
        .blue_max = 31,
        .red_shift = 11,
        .green_shift = 5,
        .blue_shift = 0,
    };
    var fb = try Framebuffer.init(allocator, 2, 2, pf);
    defer fb.deinit();
    fb.setPixelRgb(1, 1, .{ 255, 0, 0 });
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 0, 0 }, &fb.getPixelRgb(1, 1));
    fb.setPixelRgb(1, 0, .{ 0, 255, 0 });
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 255, 0 }, &fb.getPixelRgb(1, 0));
    fb.setPixelRgb(0, 1, .{ 0, 0, 255 });
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 255 }, &fb.getPixelRgb(0, 1));
}

test "RFB write backpressure honors the absolute I/O deadline" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 4, 2);
    defer conn.deinit();

    const small: c_int = 4096;
    if (conn.client.stream) |s| {
        std.posix.setsockopt(s.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDBUF, std.mem.asBytes(&small)) catch {};
    }
    std.posix.setsockopt(conn.server.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVBUF, std.mem.asBytes(&small)) catch {};

    const started = monotonic.nowNs();
    conn.client.setReadDeadline(started + 100 * std.time.ns_per_ms);
    defer conn.client.setReadDeadline(0);

    var stopped = false;
    var i: usize = 0;
    while (i < 200_000) : (i += 1) {
        conn.client.sendPointerEvent(0, 0, 1) catch |err| {
            try std.testing.expect(err == error.Timeout or err == error.Disconnected);
            stopped = true;
            break;
        };
    }
    try std.testing.expect(stopped);
    const elapsed_ms = (monotonic.nowNs() - started) / std.time.ns_per_ms;
    try std.testing.expect(elapsed_ms < 1000);
}

const TestDeflate = struct {
    const c = @cImport({
        @cInclude("zlib.h");
    });

    strm: c.z_stream = std.mem.zeroes(c.z_stream),
    active: bool = false,

    fn init(self: *TestDeflate) !void {
        self.strm = std.mem.zeroes(c.z_stream);
        const rc = c.deflateInit_(&self.strm, c.Z_DEFAULT_COMPRESSION, c.ZLIB_VERSION, @intCast(@sizeOf(c.z_stream)));
        if (rc != c.Z_OK) return error.TestUnexpectedResult;
        self.active = true;
    }

    fn deinit(self: *TestDeflate) void {
        if (self.active) {
            _ = c.deflateEnd(&self.strm);
            self.active = false;
        }
    }

    fn reset(self: *TestDeflate) !void {
        if (c.deflateReset(&self.strm) != c.Z_OK) return error.TestUnexpectedResult;
    }

    fn syncFlush(self: *TestDeflate, allocator: std.mem.Allocator, input: []const u8) ![]u8 {
        self.strm.next_in = @constCast(input.ptr);
        self.strm.avail_in = @intCast(input.len);
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(allocator);
        var chunk: [4096]u8 = undefined;
        while (true) {
            self.strm.next_out = @ptrCast(&chunk);
            self.strm.avail_out = chunk.len;
            const rc = c.deflate(&self.strm, c.Z_SYNC_FLUSH);
            if (rc != c.Z_OK) return error.TestUnexpectedResult;
            const n = chunk.len - self.strm.avail_out;
            if (n > 0) try out.appendSlice(allocator, chunk[0..n]);
            if (self.strm.avail_in == 0 and self.strm.avail_out != 0) break;
        }
        return out.toOwnedSlice(allocator);
    }
};

fn testUpdateStart(s: std.net.Stream, rects: u16) !void {
    var msg: [4]u8 = undefined;
    msg[0] = 0;
    msg[1] = 0;
    std.mem.writeInt(u16, msg[2..4], rects, .big);
    try writeServer(s, &msg);
}

fn testRectHeader(s: std.net.Stream, x: u16, y: u16, w: u16, h: u16, encoding: i32) !void {
    var msg: [12]u8 = undefined;
    std.mem.writeInt(u16, msg[0..2], x, .big);
    std.mem.writeInt(u16, msg[2..4], y, .big);
    std.mem.writeInt(u16, msg[4..6], w, .big);
    std.mem.writeInt(u16, msg[6..8], h, .big);
    std.mem.writeInt(i32, msg[8..12], encoding, .big);
    try writeServer(s, &msg);
}

fn testWriteU32(s: std.net.Stream, v: u32) !void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, v, .big);
    try writeServer(s, &buf);
}

fn testAppendCompactLen(list: *std.ArrayList(u8), allocator: std.mem.Allocator, len: usize) !void {
    if (len <= 0x7F) {
        try list.append(allocator, @intCast(len));
    } else if (len <= 0x3FFF) {
        try list.append(allocator, @intCast(0x80 | (len & 0x7F)));
        try list.append(allocator, @intCast((len >> 7) & 0x7F));
    } else {
        try list.append(allocator, @intCast(0x80 | (len & 0x7F)));
        try list.append(allocator, @intCast(0x80 | ((len >> 7) & 0x7F)));
        try list.append(allocator, @intCast((len >> 14) & 0xFF));
    }
}

fn testRawPixelRgb(r: u8, g: u8, b: u8) [4]u8 {
    return .{ b, g, r, 0 };
}

fn testCpixelRgb(r: u8, g: u8, b: u8) [3]u8 {
    return .{ b, g, r };
}

test "Zlib encoding decodes rectangles across a persistent stream" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 8, 8);
    defer conn.deinit();
    var comp = TestDeflate{};
    try comp.init();
    defer comp.deinit();

    const raw1 = try allocator.alloc(u8, 4 * 4 * 4);
    defer allocator.free(raw1);
    for (0..4) |y| {
        for (0..4) |x| {
            const px = testRawPixelRgb(10 + @as(u8, @intCast(x * 10)), 20, 30 + @as(u8, @intCast(y * 10)));
            @memcpy(raw1[(y * 4 + x) * 4 ..][0..4], &px);
        }
    }
    const z1 = try comp.syncFlush(allocator, raw1);
    defer allocator.free(z1);
    try testUpdateStart(conn.server, 1);
    try testRectHeader(conn.server, 0, 0, 4, 4, 6);
    try testWriteU32(conn.server, @intCast(z1.len));
    try writeServer(conn.server, z1);
    _ = try conn.client.receiveUpdate();
    try std.testing.expectEqualSlices(u8, &[_]u8{ 10, 20, 30 }, &conn.client.framebuffer.?.getPixelRgb(0, 0));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 40, 20, 60 }, &conn.client.framebuffer.?.getPixelRgb(3, 3));

    const raw2 = try allocator.alloc(u8, 4 * 4 * 4);
    defer allocator.free(raw2);
    for (0..4) |y| {
        for (0..4) |x| {
            const px = testRawPixelRgb(200, 210, 220);
            @memcpy(raw2[(y * 4 + x) * 4 ..][0..4], &px);
        }
    }
    const z2 = try comp.syncFlush(allocator, raw2);
    defer allocator.free(z2);
    try testUpdateStart(conn.server, 1);
    try testRectHeader(conn.server, 4, 4, 4, 4, 6);
    try testWriteU32(conn.server, @intCast(z2.len));
    try writeServer(conn.server, z2);
    _ = try conn.client.receiveUpdate();
    try std.testing.expectEqualSlices(u8, &[_]u8{ 200, 210, 220 }, &conn.client.framebuffer.?.getPixelRgb(7, 7));
    // The first rectangle stays intact and the same zlib stream was continued.
    try std.testing.expectEqualSlices(u8, &[_]u8{ 10, 20, 30 }, &conn.client.framebuffer.?.getPixelRgb(0, 0));
}

test "ZRLE encoding decodes tile subencodings and persistent stream" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 70, 8);
    defer conn.deinit();
    var comp = TestDeflate{};
    try comp.init();
    defer comp.deinit();

    const SendZrle = struct {
        fn send(tc: *TestConn, compressor: *TestDeflate, ally: std.mem.Allocator, x: u16, y: u16, w: u16, h: u16, payload: []const u8) !void {
            const z = try compressor.syncFlush(ally, payload);
            defer ally.free(z);
            try testUpdateStart(tc.server, 1);
            try testRectHeader(tc.server, x, y, w, h, 16);
            try testWriteU32(tc.server, @intCast(z.len));
            try writeServer(tc.server, z);
            _ = try tc.client.receiveUpdate();
        }
    };

    var payload = std.ArrayList(u8).empty;
    defer payload.deinit(allocator);

    // Solid tile.
    try payload.append(allocator, 1);
    const red = testCpixelRgb(255, 0, 0);
    try payload.appendSlice(allocator, &red);
    try SendZrle.send(&conn, &comp, allocator, 0, 0, 8, 8, payload.items);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 0, 0 }, &conn.client.framebuffer.?.getPixelRgb(7, 7));
    payload.clearRetainingCapacity();

    // Raw tile.
    try payload.append(allocator, 0);
    for (0..8) |row| {
        for (0..8) |col| {
            const px = testCpixelRgb(@intCast(col * 20), @intCast(row * 20), 55);
            try payload.appendSlice(allocator, &px);
        }
    }
    try SendZrle.send(&conn, &comp, allocator, 8, 0, 8, 8, payload.items);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 140, 55 }, &conn.client.framebuffer.?.getPixelRgb(8, 7));
    payload.clearRetainingCapacity();

    // 2-color packed palette.
    try payload.append(allocator, 2);
    const blue = testCpixelRgb(0, 0, 255);
    try payload.appendSlice(allocator, &red);
    try payload.appendSlice(allocator, &blue);
    try payload.append(allocator, 0b10100000);
    try SendZrle.send(&conn, &comp, allocator, 16, 0, 4, 1, payload.items);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 255 }, &conn.client.framebuffer.?.getPixelRgb(16, 0));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 0, 0 }, &conn.client.framebuffer.?.getPixelRgb(17, 0));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 255 }, &conn.client.framebuffer.?.getPixelRgb(18, 0));
    payload.clearRetainingCapacity();

    // 4-color packed palette (2 bits per pixel).
    try payload.append(allocator, 4);
    const g = testCpixelRgb(0, 255, 0);
    const y = testCpixelRgb(255, 255, 0);
    const wcol = testCpixelRgb(255, 255, 255);
    try payload.appendSlice(allocator, &red);
    try payload.appendSlice(allocator, &g);
    try payload.appendSlice(allocator, &blue);
    try payload.appendSlice(allocator, &y);
    try payload.append(allocator, 0b00011011); // indices 0,1,2,3
    try SendZrle.send(&conn, &comp, allocator, 20, 0, 4, 1, payload.items);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 0, 0 }, &conn.client.framebuffer.?.getPixelRgb(20, 0));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 255, 0 }, &conn.client.framebuffer.?.getPixelRgb(21, 0));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 255 }, &conn.client.framebuffer.?.getPixelRgb(22, 0));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 255, 0 }, &conn.client.framebuffer.?.getPixelRgb(23, 0));
    payload.clearRetainingCapacity();

    // Plain RLE.
    try payload.append(allocator, 128);
    try payload.appendSlice(allocator, &g);
    try payload.append(allocator, 3); // run length 1 + 3 = 4
    try SendZrle.send(&conn, &comp, allocator, 24, 0, 4, 1, payload.items);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 255, 0 }, &conn.client.framebuffer.?.getPixelRgb(27, 0));
    payload.clearRetainingCapacity();

    // Palette RLE (2 colors).
    try payload.append(allocator, 130);
    try payload.appendSlice(allocator, &red);
    try payload.appendSlice(allocator, &blue);
    try payload.appendSlice(allocator, &[_]u8{ 0x80, 1, 0x81, 1 }); // 2x red, 2x blue
    try SendZrle.send(&conn, &comp, allocator, 28, 0, 4, 1, payload.items);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 0, 0 }, &conn.client.framebuffer.?.getPixelRgb(28, 0));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 0, 0 }, &conn.client.framebuffer.?.getPixelRgb(29, 0));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 255 }, &conn.client.framebuffer.?.getPixelRgb(30, 0));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 255 }, &conn.client.framebuffer.?.getPixelRgb(31, 0));
    payload.clearRetainingCapacity();

    // Two tiles across a 65-pixel wide rectangle (64 + 1).
    try payload.append(allocator, 1);
    try payload.appendSlice(allocator, &y);
    try payload.append(allocator, 1);
    try payload.appendSlice(allocator, &wcol);
    try SendZrle.send(&conn, &comp, allocator, 0, 2, 65, 1, payload.items);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 255, 0 }, &conn.client.framebuffer.?.getPixelRgb(0, 2));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 255, 255 }, &conn.client.framebuffer.?.getPixelRgb(64, 2));
    payload.clearRetainingCapacity();

    // A final compressed rectangle confirms the stream remains usable.
    try payload.append(allocator, 1);
    try payload.appendSlice(allocator, &blue);
    try SendZrle.send(&conn, &comp, allocator, 0, 4, 2, 2, payload.items);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 255 }, &conn.client.framebuffer.?.getPixelRgb(1, 5));
}

test "ZRLE full 64x64 tile decodes without tile-area overflow" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 64, 64);
    defer conn.deinit();
    var comp = TestDeflate{};
    try comp.init();
    defer comp.deinit();

    var payload = std.ArrayList(u8).empty;
    defer payload.deinit(allocator);
    try payload.append(allocator, 1); // solid tile
    const green = testCpixelRgb(0, 255, 0);
    try payload.appendSlice(allocator, &green);

    const z = try comp.syncFlush(allocator, payload.items);
    defer allocator.free(z);
    try testUpdateStart(conn.server, 1);
    try testRectHeader(conn.server, 0, 0, 64, 64, 16);
    try testWriteU32(conn.server, @intCast(z.len));
    try writeServer(conn.server, z);
    try std.testing.expect(try conn.client.receiveUpdate());
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 255, 0 }, &conn.client.framebuffer.?.getPixelRgb(0, 0));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 255, 0 }, &conn.client.framebuffer.?.getPixelRgb(63, 63));
}

test "Tight encoding decodes fill, copy, palette, gradient and resets" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 16, 16);
    defer conn.deinit();
    var s0 = TestDeflate{};
    try s0.init();
    defer s0.deinit();

    // Fill compression: TPIXEL is RGB order for 32bpp depth24 8-bit RGB.
    try testUpdateStart(conn.server, 1);
    try testRectHeader(conn.server, 0, 0, 8, 8, 7);
    try writeServer(conn.server, &[_]u8{ 0x80, 10, 20, 30 });
    _ = try conn.client.receiveUpdate();
    try std.testing.expectEqualSlices(u8, &[_]u8{ 10, 20, 30 }, &conn.client.framebuffer.?.getPixelRgb(7, 7));

    // Compressed CopyFilter on stream 0 (no explicit filter byte).
    var copy_payload = std.ArrayList(u8).empty;
    defer copy_payload.deinit(allocator);
    for (0..8) |row| {
        for (0..8) |col| {
            try copy_payload.appendSlice(allocator, &[_]u8{ @intCast(col * 30), @intCast(row * 30), 77 });
        }
    }
    var z = try s0.syncFlush(allocator, copy_payload.items);
    defer allocator.free(z);
    var msg = std.ArrayList(u8).empty;
    defer msg.deinit(allocator);
    try msg.append(allocator, 0x00);
    try testAppendCompactLen(&msg, allocator, z.len);
    try msg.appendSlice(allocator, z);
    try testUpdateStart(conn.server, 1);
    try testRectHeader(conn.server, 8, 0, 8, 8, 7);
    try writeServer(conn.server, msg.items);
    _ = try conn.client.receiveUpdate();
    try std.testing.expectEqualSlices(u8, &[_]u8{ 210, 210, 77 }, &conn.client.framebuffer.?.getPixelRgb(15, 7));

    // Second CopyFilter continues stream 0.
    allocator.free(z);
    z = try s0.syncFlush(allocator, copy_payload.items);
    msg.clearRetainingCapacity();
    try msg.append(allocator, 0x00);
    try testAppendCompactLen(&msg, allocator, z.len);
    try msg.appendSlice(allocator, z);
    try testUpdateStart(conn.server, 1);
    try testRectHeader(conn.server, 0, 8, 8, 8, 7);
    try writeServer(conn.server, msg.items);
    _ = try conn.client.receiveUpdate();
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 77 }, &conn.client.framebuffer.?.getPixelRgb(0, 8));

    // Reset bit 0 starts a fresh stream 0 before decoding.
    try s0.reset();
    allocator.free(z);
    z = try s0.syncFlush(allocator, copy_payload.items);
    msg.clearRetainingCapacity();
    try msg.append(allocator, 0x01); // reset stream 0, CopyFilter
    try testAppendCompactLen(&msg, allocator, z.len);
    try msg.appendSlice(allocator, z);
    try testUpdateStart(conn.server, 1);
    try testRectHeader(conn.server, 8, 8, 8, 8, 7);
    try writeServer(conn.server, msg.items);
    _ = try conn.client.receiveUpdate();
    try std.testing.expectEqualSlices(u8, &[_]u8{ 210, 210, 77 }, &conn.client.framebuffer.?.getPixelRgb(15, 15));

    // Uncompressed CopyFilter below the 12-byte threshold.
    try testUpdateStart(conn.server, 1);
    try testRectHeader(conn.server, 14, 0, 1, 3, 7);
    try writeServer(conn.server, &[_]u8{ 0x00, 1, 2, 3, 4, 5, 6, 7, 8, 9 });
    _ = try conn.client.receiveUpdate();
    try std.testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3 }, &conn.client.framebuffer.?.getPixelRgb(14, 0));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 7, 8, 9 }, &conn.client.framebuffer.?.getPixelRgb(14, 2));

    // PaletteFilter with 2 colors (1-bit packed, raw below threshold).
    const pal_words = [_]u8{
        0x40, // BasicCompression + explicit filter, stream 0
        0x01, // PaletteFilter
        0x01, // 2 colors
        255,
        0,
        0,
        0,
        0,
        255,
        0b10100000,
    };
    try testUpdateStart(conn.server, 1);
    try testRectHeader(conn.server, 0, 13, 4, 1, 7);
    try writeServer(conn.server, &pal_words);
    _ = try conn.client.receiveUpdate();
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 255 }, &conn.client.framebuffer.?.getPixelRgb(0, 13));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 0, 0 }, &conn.client.framebuffer.?.getPixelRgb(1, 13));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 255 }, &conn.client.framebuffer.?.getPixelRgb(2, 13));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 0, 0 }, &conn.client.framebuffer.?.getPixelRgb(3, 13));

    // PaletteFilter with 4 colors (8-bit indices, compressed stream 0).
    var idx = [16]u8{ 0, 1, 2, 3, 0, 1, 2, 3, 0, 1, 2, 3, 0, 1, 2, 3 };
    allocator.free(z);
    z = try s0.syncFlush(allocator, &idx);
    msg.clearRetainingCapacity();
    try msg.append(allocator, 0x40);
    try msg.append(allocator, 0x01);
    try msg.append(allocator, 0x03); // 4 colors
    try msg.appendSlice(allocator, &[_]u8{ 255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 0 });
    try testAppendCompactLen(&msg, allocator, z.len);
    try msg.appendSlice(allocator, z);
    try testUpdateStart(conn.server, 1);
    try testRectHeader(conn.server, 4, 12, 4, 4, 7);
    try writeServer(conn.server, msg.items);
    _ = try conn.client.receiveUpdate();
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 0, 0 }, &conn.client.framebuffer.?.getPixelRgb(4, 12));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 255, 0 }, &conn.client.framebuffer.?.getPixelRgb(5, 12));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 255 }, &conn.client.framebuffer.?.getPixelRgb(6, 12));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 255, 0 }, &conn.client.framebuffer.?.getPixelRgb(7, 15));

    // GradientFilter 24-bit: two constant rows with a row-change diff.
    var grad = try allocator.alloc(u8, 8 * 2 * 3);
    defer allocator.free(grad);
    @memset(grad, 0);
    grad[0] = 20;
    grad[1] = 40;
    grad[2] = 60;
    grad[8 * 3 + 0] = 100; // 120 - 20 mod 256
    grad[8 * 3 + 1] = 100; // 140 - 40
    grad[8 * 3 + 2] = 100; // 160 - 60
    allocator.free(z);
    z = try s0.syncFlush(allocator, grad);
    msg.clearRetainingCapacity();
    try msg.append(allocator, 0x40);
    try msg.append(allocator, 0x02); // GradientFilter
    try testAppendCompactLen(&msg, allocator, z.len);
    try msg.appendSlice(allocator, z);
    try testUpdateStart(conn.server, 1);
    try testRectHeader(conn.server, 0, 8, 8, 2, 7);
    try writeServer(conn.server, msg.items);
    _ = try conn.client.receiveUpdate();
    try std.testing.expectEqualSlices(u8, &[_]u8{ 20, 40, 60 }, &conn.client.framebuffer.?.getPixelRgb(0, 8));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 20, 40, 60 }, &conn.client.framebuffer.?.getPixelRgb(7, 8));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 120, 140, 160 }, &conn.client.framebuffer.?.getPixelRgb(0, 9));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 120, 140, 160 }, &conn.client.framebuffer.?.getPixelRgb(7, 9));
}

test "Tight palette preserves native RGB565 pixel bits" {
    const allocator = std.testing.allocator;
    const pf = protocol.PixelFormat{
        .bits_per_pixel = 16,
        .depth = 16,
        .big_endian = false,
        .true_colour = true,
        .red_max = 31,
        .green_max = 63,
        .blue_max = 31,
        .red_shift = 11,
        .green_shift = 5,
        .blue_shift = 0,
    };
    var conn = try testConnectPf(allocator, 4, 1, pf);
    defer conn.deinit();
    const msg = [_]u8{
        0x40, // explicit filter, stream 0
        0x01, // PaletteFilter
        0x01, // 2 colors
        0x00,
        0x08, // red=1 raw RGB565 0x0800
        0x01,
        0x00, // blue=1 raw RGB565 0x0001
        0x50, // indices 0,1,0,1
    };
    try testUpdateStart(conn.server, 1);
    try testRectHeader(conn.server, 0, 0, 4, 1, 7);
    try writeServer(conn.server, &msg);
    _ = try conn.client.receiveUpdate();
    const fb = &conn.client.framebuffer.?;
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x08 }, fb.data[0..2]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x01, 0x00 }, fb.data[2..4]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x08 }, fb.data[4..6]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x01, 0x00 }, fb.data[6..8]);
}

test "Tight streams 1-3 and multi-byte compact lengths decode" {
    const allocator = std.testing.allocator;
    var conn = try testConnect(allocator, 128, 128);
    defer conn.deinit();
    var s1 = TestDeflate{};
    try s1.init();
    defer s1.deinit();
    var s2 = TestDeflate{};
    try s2.init();
    defer s2.deinit();
    var s3 = TestDeflate{};
    try s3.init();
    defer s3.deinit();

    const SendTight = struct {
        fn send(tc: *TestConn, comp: *TestDeflate, ally: std.mem.Allocator, control: u8, x: u16, y: u16, w: u16, h: u16, payload: []const u8) !usize {
            const z = try comp.syncFlush(ally, payload);
            defer ally.free(z);
            var msg = std.ArrayList(u8).empty;
            defer msg.deinit(ally);
            try msg.append(ally, control);
            try testAppendCompactLen(&msg, ally, z.len);
            try msg.appendSlice(ally, z);
            try testUpdateStart(tc.server, 1);
            try testRectHeader(tc.server, x, y, w, h, 7);
            try writeServer(tc.server, msg.items);
            _ = try tc.client.receiveUpdate();
            return z.len;
        }
    };

    // Streams 1, 2 and 3 are independent persistent zlib streams.
    const small = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24 };
    try std.testing.expect((try SendTight.send(&conn, &s1, allocator, 0x10, 0, 0, 4, 2, &small)) > 0);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 16, 17, 18 }, &conn.client.framebuffer.?.getPixelRgb(1, 1));
    try std.testing.expect((try SendTight.send(&conn, &s2, allocator, 0x20, 4, 0, 4, 2, &small)) > 0);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 16, 17, 18 }, &conn.client.framebuffer.?.getPixelRgb(5, 1));
    try std.testing.expect((try SendTight.send(&conn, &s3, allocator, 0x30, 8, 0, 4, 2, &small)) > 0);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 16, 17, 18 }, &conn.client.framebuffer.?.getPixelRgb(9, 1));

    // Seed deterministic incompressible-ish bytes for 2-byte and 3-byte
    // compact lengths.
    var seed: u32 = 0x12345678;
    const fillRand = struct {
        fn fill(buf: []u8, state: *u32) void {
            for (buf) |*b| {
                state.* = state.* *% 1664525 +% 1013904223;
                b.* = @truncate(state.* >> 24);
            }
        }
    }.fill;

    const p16 = try allocator.alloc(u8, 16 * 16 * 3);
    defer allocator.free(p16);
    fillRand(p16, &seed);
    const len16 = try SendTight.send(&conn, &s1, allocator, 0x10, 0, 4, 16, 16, p16);
    try std.testing.expect(len16 > 0x7F and len16 <= 0x3FFF);
    try std.testing.expectEqualSlices(u8, p16[15 * 16 * 3 + 15 * 3 ..][0..3], &conn.client.framebuffer.?.getPixelRgb(15, 4 + 15));

    const p128 = try allocator.alloc(u8, 128 * 128 * 3);
    defer allocator.free(p128);
    fillRand(p128, &seed);
    const len128 = try SendTight.send(&conn, &s2, allocator, 0x20, 0, 0, 128, 128, p128);
    try std.testing.expect(len128 > 0x3FFF);
    try std.testing.expectEqualSlices(u8, p128[0..3], &conn.client.framebuffer.?.getPixelRgb(0, 0));
    try std.testing.expectEqualSlices(u8, p128[127 * 128 * 3 + 127 * 3 ..][0..3], &conn.client.framebuffer.?.getPixelRgb(127, 127));
}

test "compressed encoding errors fail closed and retire the stream" {
    const allocator = std.testing.allocator;
    {
        var conn = try testConnect(allocator, 4, 4);
        defer conn.deinit();
        // Zlib rect with a valid length prefix but corrupt deflate bytes.
        try testUpdateStart(conn.server, 1);
        try testRectHeader(conn.server, 0, 0, 4, 4, 6);
        try testWriteU32(conn.server, 4);
        try writeServer(conn.server, &[_]u8{ 0, 1, 2, 3 });
        try std.testing.expectError(error.ProtocolError, conn.client.receiveUpdate());
        try std.testing.expect(conn.client.torn_down);
    }
    {
        var conn = try testConnect(allocator, 4, 4);
        defer conn.deinit();
        // Tight JPEG is rejected because no JPEG quality pseudo-encoding was
        // negotiated.
        try testUpdateStart(conn.server, 1);
        try testRectHeader(conn.server, 0, 0, 4, 4, 7);
        try writeServer(conn.server, &[_]u8{0x90});
        try std.testing.expectError(error.UnsupportedEncoding, conn.client.receiveUpdate());
        try std.testing.expect(conn.client.torn_down);
    }
    {
        var conn = try testConnect(allocator, 4, 4);
        defer conn.deinit();
        // Tight control with an unknown filter id is rejected.
        try testUpdateStart(conn.server, 1);
        try testRectHeader(conn.server, 0, 0, 4, 1, 7);
        try writeServer(conn.server, &[_]u8{ 0x40, 0x03 });
        try std.testing.expectError(error.ProtocolError, conn.client.receiveUpdate());
        try std.testing.expect(conn.client.torn_down);
    }
    for ([_]u8{ 0xA0, 0xE0 }) |ctl| {
        var conn = try testConnect(allocator, 4, 4);
        defer conn.deinit();
        // Tight WITHOUT zlib (0xA0/0xE0) is not advertised and rejected.
        try testUpdateStart(conn.server, 1);
        try testRectHeader(conn.server, 0, 0, 4, 4, 7);
        try writeServer(conn.server, &[_]u8{ctl});
        try std.testing.expectError(error.UnsupportedEncoding, conn.client.receiveUpdate());
        try std.testing.expect(conn.client.torn_down);
    }
    {
        var conn = try testConnect(allocator, 4, 4);
        defer conn.deinit();
        var comp = TestDeflate{};
        try comp.init();
        defer comp.deinit();
        // ZRLE palette index 3 with a 3-entry palette is rejected.
        var payload = std.ArrayList(u8).empty;
        defer payload.deinit(allocator);
        try payload.appendSlice(allocator, &[_]u8{ 3, 1, 2, 3, 4, 5, 6, 7, 8, 9, 0xC0 });
        const z = try comp.syncFlush(allocator, payload.items);
        defer allocator.free(z);
        try testUpdateStart(conn.server, 1);
        try testRectHeader(conn.server, 0, 0, 1, 1, 16);
        try testWriteU32(conn.server, @intCast(z.len));
        try writeServer(conn.server, z);
        try std.testing.expectError(error.ProtocolError, conn.client.receiveUpdate());
        try std.testing.expect(conn.client.torn_down);
    }
    {
        var conn = try testConnect(allocator, 4, 4);
        defer conn.deinit();
        var comp = TestDeflate{};
        try comp.init();
        defer comp.deinit();
        // ZRLE trailing decompressed bytes are rejected.
        var payload = std.ArrayList(u8).empty;
        defer payload.deinit(allocator);
        try payload.appendSlice(allocator, &[_]u8{ 1, 1, 2, 3, 0x99 });
        const z = try comp.syncFlush(allocator, payload.items);
        defer allocator.free(z);
        try testUpdateStart(conn.server, 1);
        try testRectHeader(conn.server, 0, 0, 1, 1, 16);
        try testWriteU32(conn.server, @intCast(z.len));
        try writeServer(conn.server, z);
        try std.testing.expectError(error.ProtocolError, conn.client.receiveUpdate());
        try std.testing.expect(conn.client.torn_down);
    }
    for ([_]u8{ 17, 129, 128, 130 }) |mode| {
        var conn = try testConnect(allocator, 2, 2);
        defer conn.deinit();
        var comp = TestDeflate{};
        try comp.init();
        defer comp.deinit();
        var payload = std.ArrayList(u8).empty;
        defer payload.deinit(allocator);
        if (mode == 17 or mode == 129) {
            try payload.append(allocator, mode);
        } else if (mode == 128) {
            // Plain RLE run of 6 pixels on a 1-pixel tile overruns.
            try payload.appendSlice(allocator, &[_]u8{ 128, 1, 2, 3, 5 });
        } else {
            // Palette RLE run of 6 pixels on a 1-pixel tile overruns.
            try payload.appendSlice(allocator, &[_]u8{ 130, 1, 2, 3, 4, 5, 6, 0x80, 5 });
        }
        const z = try comp.syncFlush(allocator, payload.items);
        defer allocator.free(z);
        try testUpdateStart(conn.server, 1);
        try testRectHeader(conn.server, 0, 0, 1, 1, 16);
        try testWriteU32(conn.server, @intCast(z.len));
        try writeServer(conn.server, z);
        try std.testing.expectError(error.ProtocolError, conn.client.receiveUpdate());
        try std.testing.expect(conn.client.torn_down);
    }
    {
        var conn = try testConnect(allocator, 4, 4);
        defer conn.deinit();
        // Out-of-bounds ZRLE rectangle fails before consuming payload.
        try testUpdateStart(conn.server, 1);
        try testRectHeader(conn.server, 3, 3, 2, 2, 16);
        try std.testing.expectError(error.ProtocolError, conn.client.receiveUpdate());
        try std.testing.expect(conn.client.torn_down);
    }
}

test "Tight palette rejects unsupported bits-per-pixel without panicking" {
    const allocator = std.testing.allocator;
    var pf = protocol.PixelFormat.default_rgb888;
    pf.bits_per_pixel = 40;
    pf.depth = 30;
    var conn = try testConnectPf(allocator, 2, 2, pf);
    defer conn.deinit();
    try testUpdateStart(conn.server, 1);
    try testRectHeader(conn.server, 0, 0, 2, 2, 7);
    try writeServer(conn.server, &[_]u8{ 0x40, 0x01, 0x01 });
    try std.testing.expectError(error.ProtocolError, conn.client.receiveUpdate());
    try std.testing.expect(conn.client.torn_down);
}
