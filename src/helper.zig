const std = @import("std");
const monotonic = @import("monotonic.zig");
const resolve = @import("resolve.zig");
const io_deadline = @import("io_deadline.zig");
const VncAuth = @import("rfb/protocol.zig").VncAuth;

const log = std.log.scoped(.helper);

// EV_EOF is defined in FreeBSD sys/event.h but missing from Zig's std.c.EV
const EV_EOF: u16 = 0x8000;

/// Pre-send abort check: returns true when the call this request belongs to
/// has been cancelled (for example by an R6 timeout that fired while the
/// connection was still being established). Checked immediately before the
/// request is written, so a cancelled call never delivers input after its
/// timeout result.
pub const AbortCheck = *const fn (?*anyopaque) bool;

/// Optional delivery-state observer for multiplexed frame writes. Called
/// after the first frame byte is written and when the frame write finishes
/// (success or failure), allowing the caller to distinguish a call that is
/// still completing a started frame from one that never started.
pub const DeliveryObserver = struct {
    ctx: ?*anyopaque,
    frame_started: *const fn (?*anyopaque) void,
    frame_finished: *const fn (?*anyopaque) void,
};

/// Protocol 2 asynchronous notification observer. Called on the mux reader
/// thread; implementations must not block or perform mux I/O. `on_disconnect`
/// fires once when the mux stream fails without an explicit local stop.
pub const EventCallback = struct {
    ctx: ?*anyopaque = null,
    on_event: *const fn (?*anyopaque, []const u8, []const u8) void,
    on_disconnect: *const fn (?*anyopaque, []const u8) void,
};

var event_callback_mutex: std.Thread.Mutex = .{};
var event_callback: ?EventCallback = null;

pub fn setEventCallback(cb: ?EventCallback) void {
    event_callback_mutex.lock();
    event_callback = cb;
    event_callback_mutex.unlock();
}

fn dispatchEvent(endpoint_id: []const u8, line: []const u8) void {
    event_callback_mutex.lock();
    defer event_callback_mutex.unlock();
    if (event_callback) |cb| cb.on_event(cb.ctx, endpoint_id, line);
}

fn dispatchDisconnect(endpoint_id: []const u8) void {
    event_callback_mutex.lock();
    defer event_callback_mutex.unlock();
    if (event_callback) |cb| cb.on_disconnect(cb.ctx, endpoint_id);
}

fn deadlineExpired(deadline_ns: u64) bool {
    return deadline_ns != 0 and monotonic.nowNs() >= deadline_ns;
}

fn remainingDeadlineMs(deadline_ns: u64) ?u64 {
    if (deadline_ns == 0) return null;
    const now = monotonic.nowNs();
    if (now >= deadline_ns) return 0;
    return (deadline_ns - now + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
}

fn shouldAbort(abort: ?AbortCheck, abort_ctx: ?*anyopaque, deadline_ns: u64) bool {
    if (deadlineExpired(deadline_ns)) return true;
    if (abort) |f| {
        if (f(abort_ctx)) return true;
    }
    return false;
}

fn timevalFromMs(ms: u64) std.posix.timeval {
    const clamped: u64 = if (ms > 3600 * 1000) 3600 * 1000 else ms;
    return .{
        .sec = @intCast(clamped / 1000),
        .usec = @intCast((clamped % 1000) * @as(u64, 1000)),
    };
}

fn setStreamReadTimeoutMs(stream: std.net.Stream, ms: u64) void {
    const tv = timevalFromMs(ms);
    std.posix.setsockopt(stream.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch |err| {
        log.warn("failed to set SO_RCVTIMEO: {}", .{err});
    };
}

fn writeAllDeadline(
    stream: std.net.Stream,
    data: []const u8,
    abort: ?AbortCheck,
    abort_ctx: ?*anyopaque,
    deadline_ns: u64,
    wrote_any: *bool,
) !void {
    var off: usize = 0;
    while (off < data.len) {
        if (deadline_ns != 0) {
            if (shouldAbort(abort, abort_ctx, deadline_ns)) {
                return if (wrote_any.*) error.AmbiguousSend else error.CallCancelled;
            }
            if (monotonic.nowNs() >= deadline_ns) {
                return if (wrote_any.*) error.AmbiguousSend else error.CallCancelled;
            }
            io_deadline.waitReady(stream.handle, std.posix.POLL.OUT, deadline_ns) catch {
                return if (wrote_any.*) error.AmbiguousSend else error.CallCancelled;
            };
            // Recheck immediately before sending: the wait can round up or
            // the thread can be scheduled after readiness past the deadline.
            if (shouldAbort(abort, abort_ctx, deadline_ns) or monotonic.nowNs() >= deadline_ns) {
                return if (wrote_any.*) error.AmbiguousSend else error.CallCancelled;
            }
        }
        const n = std.posix.send(stream.handle, data[off..], std.posix.MSG.DONTWAIT) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return error.AmbiguousSend,
        };
        if (n == 0) return error.AmbiguousSend;
        wrote_any.* = true;
        off += n;
    }
}

/// Escape a string for embedding in a JSON string value.
pub fn jsonEscape(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var result = std.ArrayList(u8){};
    errdefer result.deinit(allocator);

    for (input) |ch| {
        switch (ch) {
            '"' => try result.appendSlice(allocator, "\\\""),
            '\\' => try result.appendSlice(allocator, "\\\\"),
            '\n' => try result.appendSlice(allocator, "\\n"),
            '\r' => try result.appendSlice(allocator, "\\r"),
            '\t' => try result.appendSlice(allocator, "\\t"),
            else => {
                if (ch < 0x20) {
                    // Control character — encode as \u00XX
                    const hex = try std.fmt.allocPrint(allocator, "\\u{x:0>4}", .{ch});
                    defer allocator.free(hex);
                    try result.appendSlice(allocator, hex);
                } else {
                    try result.append(allocator, ch);
                }
            },
        }
    }

    const owned = try allocator.dupe(u8, result.items);
    result.deinit(allocator);
    return owned;
}

fn readExactDeadline(
    stream: std.net.Stream,
    buf: []u8,
    abort: ?AbortCheck,
    abort_ctx: ?*anyopaque,
    deadline_ns: u64,
) !void {
    var total: usize = 0;
    while (total < buf.len) {
        if (shouldAbort(abort, abort_ctx, deadline_ns)) return error.CallCancelled;
        if (deadline_ns != 0) {
            const rem = remainingDeadlineMs(deadline_ns) orelse 0;
            if (rem == 0) return error.CallCancelled;
            setStreamReadTimeoutMs(stream, rem);
        }
        const n = stream.read(buf[total..]) catch {
            if (shouldAbort(abort, abort_ctx, deadline_ns)) return error.CallCancelled;
            return error.ConnectionFailed;
        };
        if (n == 0) return error.ConnectionFailed;
        total += n;
    }
}

/// Perform VNC DES challenge-response authentication with the helper.
/// The helper sends a 16-byte challenge, we encrypt it with the VNC password
/// and send back the 16-byte response, then read a 4-byte result.
fn authenticate(
    stream: std.net.Stream,
    password: ?[]const u8,
    abort: ?AbortCheck,
    abort_ctx: ?*anyopaque,
    deadline_ns: u64,
) !void {
    // Read 16-byte challenge
    var challenge: [16]u8 = undefined;
    try readExactDeadline(stream, &challenge, abort, abort_ctx, deadline_ns);

    // Encrypt with VNC DES
    const pw = password orelse "";
    const response = VncAuth.encrypt(&challenge, pw);
    if (shouldAbort(abort, abort_ctx, deadline_ns)) return error.CallCancelled;
    if (deadline_ns != 0) {
        var wrote_any = false;
        writeAllDeadline(stream, &response, abort, abort_ctx, deadline_ns, &wrote_any) catch |err| {
            if (err == error.CallCancelled) return error.CallCancelled;
            return error.ConnectionFailed;
        };
    } else {
        stream.writeAll(&response) catch {
            if (shouldAbort(abort, abort_ctx, deadline_ns)) return error.CallCancelled;
            return error.ConnectionFailed;
        };
    }

    // Read 4-byte security result (big-endian u32: 0=OK, 1=failed)
    var result_buf: [4]u8 = undefined;
    try readExactDeadline(stream, &result_buf, abort, abort_ctx, deadline_ns);

    const result = std.mem.readInt(u32, &result_buf, .big);
    if (result != 0) {
        log.warn("helper auth failed (wrong password)", .{});
        return error.AuthFailed;
    }
}

const MuxPending = struct {
    owner: ?*anyopaque = null,
    done: bool = false,
    response: ?[]u8 = null,
    err: ?anyerror = null,
};

const MuxLineId = struct { id: u64, end: usize };
const MuxEnvelope = struct {
    id: i64,
    status: []const u8,
};

fn muxLineId(line: []const u8) ?MuxLineId {
    const prefix = "{\"id\":";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    var i: usize = prefix.len;
    if (i >= line.len) return null;
    if (line[i] < '1' or line[i] > '9') return null;
    var id: u64 = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (c < '0' or c > '9') break;
        id = id * 10 + @as(u64, c - '0');
        if (id > 2147483647) return null;
    }
    if (i >= line.len or line[i] != ',') return null;
    return .{ .id = id, .end = i + 1 };
}

fn muxEnvelopeValid(allocator: std.mem.Allocator, line: []const u8, expected_id: u64) bool {
    const parsed = std.json.parseFromSlice(MuxEnvelope, allocator, line, .{
        .ignore_unknown_fields = true,
        .duplicate_field_behavior = .@"error",
    }) catch return false;
    defer parsed.deinit();
    if (parsed.value.id <= 0 or parsed.value.id > 2147483647) return false;
    if (@as(u64, @intCast(parsed.value.id)) != expected_id) return false;
    return parsed.value.status.len > 0;
}

const MuxSession = struct {
    allocator: std.mem.Allocator,
    stream: std.net.Stream,
    endpoint_id: []const u8 = "",
    generation: u32,
    max_response: usize,
    supports_cancel: bool = false,
    refs: std.atomic.Value(u32),
    dead: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    pending_mutex: std.Thread.Mutex = .{},
    pending_cond: std.Thread.Condition = .{},
    pending: std.AutoHashMap(u64, *MuxPending),
    next_id: u64 = 1,
    write_mutex: std.Thread.Mutex = .{},
    reader: ?std.Thread = null,
    bytes_scanned: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    read_capacity: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    fn retain(self: *MuxSession) *MuxSession {
        _ = self.refs.fetchAdd(1, .acq_rel);
        return self;
    }

    fn release(self: *MuxSession) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.destroy();
    }

    fn destroy(self: *MuxSession) void {
        if (self.reader) |reader| {
            reader.join();
            self.reader = null;
        }
        var it = self.pending.valueIterator();
        while (it.next()) |pending_ptr| {
            const pending = pending_ptr.*;
            if (pending.response) |response| self.allocator.free(response);
            self.allocator.destroy(pending);
        }
        self.pending.deinit();
        self.stream.close();
        self.allocator.destroy(self);
    }

    fn failAllPendingLocked(self: *MuxSession, err: anyerror) void {
        var it = self.pending.valueIterator();
        while (it.next()) |pending_ptr| {
            const pending = pending_ptr.*;
            if (pending.done) continue;
            pending.done = true;
            pending.err = err;
        }
    }

    fn cancelOwner(self: *MuxSession, owner: ?*anyopaque) void {
        self.pending_mutex.lock();
        var it = self.pending.valueIterator();
        while (it.next()) |pending_ptr| {
            const pending = pending_ptr.*;
            if (pending.owner != owner or pending.done) continue;
            pending.done = true;
            pending.err = error.AmbiguousReply;
        }
        self.pending_cond.broadcast();
        self.pending_mutex.unlock();
    }

    /// Send a best-effort one-way `{"cancel":<id>}` frame for a retired
    /// request when the agent advertised the protocol 2 cancel feature.
    /// Never blocks a caller indefinitely on a busy writer; a partial or
    /// failed cancel write tears down the stream to avoid framing desync.
    fn sendCancelBestEffort(self: *MuxSession, id: u64) void {
        if (!self.supports_cancel or self.dead.load(.acquire)) return;
        var buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{{\"cancel\":{d}}}\n", .{id}) catch return;
        const deadline = monotonic.nowNs() + 500 * std.time.ns_per_ms;
        while (!self.write_mutex.tryLock()) {
            if (self.dead.load(.acquire) or monotonic.nowNs() >= deadline) return;
            std.Thread.sleep(1 * std.time.ns_per_ms);
        }
        defer self.write_mutex.unlock();
        if (self.dead.load(.acquire)) return;
        var wrote_any = false;
        writeAllDeadline(self.stream, line, null, null, deadline, &wrote_any) catch {
            if (wrote_any) {
                self.dead.store(true, .release);
                std.posix.shutdown(self.stream.handle, .both) catch {};
            }
            return;
        };
    }

    fn handleLine(self: *MuxSession, line: []const u8) !void {
        const parsed = muxLineId(line) orelse {
            const EventEnvelope = struct {
                schema: []const u8 = "",
                event: []const u8 = "",
            };
            if (line.len > 1024 * 1024) return error.ProtocolError;
            const event_parsed = std.json.parseFromSlice(EventEnvelope, self.allocator, line, .{
                .ignore_unknown_fields = true,
                .duplicate_field_behavior = .@"error",
            }) catch return error.ProtocolError;
            defer event_parsed.deinit();
            if (!std.mem.eql(u8, event_parsed.value.schema, "desktop.event.v1") or
                event_parsed.value.event.len == 0 or
                event_parsed.value.event.len > 64)
                return error.ProtocolError;
            dispatchEvent(self.endpoint_id, line);
            return;
        };
        if (parsed.end >= line.len) return error.ProtocolError;
        if (!muxEnvelopeValid(self.allocator, line, parsed.id)) return error.ProtocolError;
        const rest = line[parsed.end..];
        const stripped = try self.allocator.alloc(u8, rest.len + 1);
        stripped[0] = '{';
        @memcpy(stripped[1..], rest);

        self.pending_mutex.lock();
        if (self.pending.get(parsed.id)) |pending| {
            if (!pending.done) {
                pending.response = stripped;
                pending.done = true;
                self.pending_cond.broadcast();
                self.pending_mutex.unlock();
                return;
            }
        }
        self.pending_mutex.unlock();
        self.allocator.free(stripped);
    }

    fn runReader(self: *MuxSession) void {
        var buffered: std.ArrayList(u8) = .empty;
        defer buffered.deinit(self.allocator);
        var buf: [8192]u8 = undefined;
        var fatal = false;
        var oversized_id: ?u64 = null;
        var scan_from: usize = 0;
        while (!fatal) {
            const n = self.stream.read(&buf) catch |err| {
                if (err == error.WouldBlock) continue;
                log.warn("helper mux read error: {}", .{err});
                fatal = true;
                break;
            };
            if (n == 0) {
                fatal = true;
                break;
            }
            buffered.appendSlice(self.allocator, buf[0..n]) catch {
                fatal = true;
                break;
            };
            while (true) {
                const search = buffered.items[scan_from..];
                const nl_rel = std.mem.indexOfScalar(u8, search, '\n') orelse {
                    _ = self.bytes_scanned.fetchAdd(search.len, .release);
                    scan_from = buffered.items.len;
                    break;
                };
                _ = self.bytes_scanned.fetchAdd(nl_rel + 1, .release);
                const nl = scan_from + nl_rel;
                const raw_line = buffered.items[0..nl];
                if (raw_line.len > self.max_response) {
                    if (muxLineId(raw_line)) |parsed| oversized_id = parsed.id;
                    fatal = true;
                    break;
                }
                const line = if (raw_line.len > 0 and raw_line[raw_line.len - 1] == '\r')
                    raw_line[0 .. raw_line.len - 1]
                else
                    raw_line;
                self.handleLine(line) catch |err| {
                    log.warn("helper mux frame error: {}", .{err});
                    fatal = true;
                    break;
                };
                const consumed = nl + 1;
                const rest = buffered.items.len - consumed;
                std.mem.copyForwards(u8, buffered.items[0..rest], buffered.items[consumed..]);
                buffered.items.len = rest;
                scan_from = 0;
            }
            if (!fatal and buffered.items.len > self.max_response) {
                log.warn("helper mux line exceeded {d} bytes", .{self.max_response});
                if (muxLineId(buffered.items)) |parsed| oversized_id = parsed.id;
                fatal = true;
            }
            // Release exceptional high-water receive capacity after a large
            // frame has been consumed, keeping a modest reusable buffer and
            // preserving any small trailing partial frame.
            const keep_cap: usize = 64 * 1024;
            if (!fatal and buffered.items.len <= keep_cap and buffered.capacity > keep_cap) {
                var fresh: std.ArrayList(u8) = .empty;
                fresh.ensureTotalCapacityPrecise(self.allocator, keep_cap) catch {};
                if (fresh.capacity >= keep_cap) {
                    fresh.items.len = buffered.items.len;
                    @memcpy(fresh.items, buffered.items);
                    buffered.deinit(self.allocator);
                    buffered = fresh;
                    scan_from = buffered.items.len;
                } else {
                    fresh.deinit(self.allocator);
                }
            }
            self.read_capacity.store(buffered.capacity, .release);
        }
        self.pending_mutex.lock();
        self.dead.store(true, .release);
        if (oversized_id) |id| {
            if (self.pending.get(id)) |pending| {
                if (!pending.done) {
                    pending.done = true;
                    pending.err = error.ResponseTooLarge;
                }
            }
        }
        self.failAllPendingLocked(error.AmbiguousReply);
        self.pending_cond.broadcast();
        self.pending_mutex.unlock();
        // Terminal reader failure makes the stream unusable; shut it down so
        // the peer sees EOF immediately. Final close stays ref-counted in
        // MuxSession.destroy. An unexpected stream loss invalidates agent
        // event subscriptions; an explicit local stop does not.
        std.posix.shutdown(self.stream.handle, .both) catch {};
        if (!self.stopping.load(.acquire))
            dispatchDisconnect(self.endpoint_id);
    }

    fn stop(self: *MuxSession) void {
        self.stopping.store(true, .release);
        std.posix.shutdown(self.stream.handle, .both) catch {};
        if (self.reader) |reader| {
            reader.join();
            self.reader = null;
        }
    }
};

/// Owned packed RGB888 frame captured through the protocol 2 binary channel.
pub const RawFrame = struct {
    allocator: std.mem.Allocator,
    width: u32,
    height: u32,
    rgb: []u8,

    pub fn deinit(self: *RawFrame) void {
        self.allocator.free(self.rgb);
        self.* = undefined;
    }
};

pub const RawCaptureRequest = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    cursor: u8 = 0,
    cursor_highlight: bool = false,
    virtual_desktop: bool = false,
};

pub const RawCaptureReply = union(enum) {
    frame: RawFrame,
    /// Agent rejected the capture; owned message text.
    rejected: []u8,
};

pub const StreamStartRequest = struct {
    fps: u16 = 10,
    monitor: ?u32 = null,
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    cursor: u8 = 0,
    cursor_highlight: bool = false,
};

pub const StreamInfo = struct {
    width: u32,
    height: u32,
    fps: u16,
    interval_ms: u16,
    sequence: u32,
};

pub const StreamStartReply = union(enum) {
    started: StreamInfo,
    /// Agent rejected the stream start; owned message text.
    rejected: []u8,
};

pub const StreamFrame = struct {
    raw: RawFrame,
    sequence: u32,
    timestamp_ms: u64,
};

pub const StreamGetReply = union(enum) {
    frame: StreamFrame,
    /// Agent rejected the stream read; owned message text.
    rejected: []u8,
};

pub const binary_frame_max_request: usize = 65536;
/// Protocol maximum response frame payload (32 MiB).
pub const binary_frame_max_payload_hard: usize = 32 * 1024 * 1024;
pub const binary_frame_max_pixels: u64 = 4096 * 2160;
const binary_frame_max_error_json: u32 = 256 * 1024;
const binary_default_capture_timeout_ns: u64 = 60 * std.time.ns_per_s;
const binary_header_size: usize = 16;
const binary_raw_header_size: usize = 12;
const binary_stream_header_size: usize = 24;

const StreamWireReply = struct {
    stream: std.net.Stream,
    id: u32,
    typ: u8,
    len: u32,
};

fn binaryReadExact(
    stream: std.net.Stream,
    buf: []u8,
    abort: ?AbortCheck,
    abort_ctx: ?*anyopaque,
    deadline_ns: u64,
) !void {
    var off: usize = 0;
    while (off < buf.len) {
        if (shouldAbort(abort, abort_ctx, deadline_ns)) return error.CallCancelled;
        var chunk_deadline: u64 = monotonic.nowNs() + 250 * std.time.ns_per_ms;
        if (deadline_ns != 0 and deadline_ns < chunk_deadline) chunk_deadline = deadline_ns;
        io_deadline.waitReady(stream.handle, std.posix.POLL.IN, chunk_deadline) catch |err| switch (err) {
            error.Timeout => {
                if (deadlineExpired(deadline_ns)) return error.CallCancelled;
                continue;
            },
            else => return error.ConnectionFailed,
        };
        if (shouldAbort(abort, abort_ctx, deadline_ns)) return error.CallCancelled;
        const n = std.posix.recv(stream.handle, buf[off..], std.posix.MSG.DONTWAIT) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return error.ConnectionFailed,
        };
        if (n == 0) return error.ConnectionFailed;
        off += n;
    }
}

fn binaryReadJsonLine(
    allocator: std.mem.Allocator,
    stream: std.net.Stream,
    max_len: usize,
    abort: ?AbortCheck,
    abort_ctx: ?*anyopaque,
    deadline_ns: u64,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var byte: [1]u8 = undefined;
    while (out.items.len < max_len) {
        try binaryReadExact(stream, &byte, abort, abort_ctx, deadline_ns);
        if (byte[0] == '\n') return out.toOwnedSlice(allocator);
        if (byte[0] != '\r') try out.append(allocator, byte[0]);
    }
    return error.ResponseTooLarge;
}

/// Persistent helper connection with auto-reconnect.
/// Thread-safe: serializes legacy requests on a mutex; negotiated protocol 2
/// endpoints use a per-connection reader and request ids for concurrent calls.
pub const HelperConnection = struct {
    allocator: std.mem.Allocator,
    host: []const u8,
    port: u16,
    password: ?[]const u8,
    /// Registry endpoint id for routing protocol 2 event lines; null for
    /// standalone/test connections.
    endpoint_id: ?[]u8 = null,
    stream: ?std.net.Stream = null,
    mutex: std.Thread.Mutex = .{},
    /// Serializes capability negotiation probes for this endpoint connection.
    capability_probe_mutex: std.Thread.Mutex = .{},
    /// Serializes socket close/replace against cancellation shutdowns so a
    /// shutdown can never target a descriptor that was closed and reused.
    stream_mutex: std.Thread.Mutex = .{},
    /// The cancellation record of the call currently inside callAbort on
    /// this connection (null when no transaction is in flight). Helper
    /// connections are pooled and shared between calls, so a cancellation
    /// shutdown fires only for the record that owns the active transaction
    /// (shutdownForCall): one call's timeout can never tear down the shared
    /// socket under another call's in-flight request. Written under mutex by
    /// callAbort, read under stream_mutex by shutdownForCall.
    active_owner: std.atomic.Value(?*anyopaque) = std.atomic.Value(?*anyopaque).init(null),
    /// Stream generation, bumped on every stream publication (guarded by
    /// stream_mutex). tx_generation is the generation the active
    /// transaction's stream was published as; a bound shutdown only fires
    /// while both match, so it always targets the live stream of the
    /// transaction it belongs to and never a stale or later generation.
    stream_generation: u32 = 0,
    tx_generation: u32 = 0,
    /// Largest accepted response line. A longer one fails the call and drops
    /// the connection, since its unread tail would desync the next response.
    max_response: usize = 32 * 1024 * 1024,
    /// Active multiplex session for the negotiated protocol 2 stream.
    mux_mutex: std.Thread.Mutex = .{},
    mux: ?*MuxSession = null,
    /// Dedicated protocol 2 binary channel for raw frame capture (serialized
    /// synchronous requests, lazily connected on demand).
    binary_mutex: std.Thread.Mutex = .{},
    binary_stream: ?std.net.Stream = null,
    binary_next_id: u32 = 1,
    binary_max_frame: u32 = 0,

    /// The password is duplicated — the connection owns its copy so that
    /// re-authentication after an idle drop never touches caller memory
    /// (callers free their copy when the tool call returns).
    pub fn init(allocator: std.mem.Allocator, host: []const u8, port: u16, password: ?[]const u8) !HelperConnection {
        return .{
            .allocator = allocator,
            .host = host,
            .port = port,
            .password = if (password) |pw| try allocator.dupe(u8, pw) else null,
        };
    }

    /// Close the stream and free the owned password copy.
    pub fn deinit(self: *HelperConnection) void {
        self.disconnect();
        self.binary_mutex.lock();
        self.closeBinaryLocked();
        self.binary_mutex.unlock();
        if (self.password) |pw| {
            self.allocator.free(pw);
            self.password = null;
        }
        if (self.endpoint_id) |id| {
            self.allocator.free(id);
            self.endpoint_id = null;
        }
    }

    /// Check if a socket is still alive using kqueue (event-driven, instant).
    /// Returns false if the remote end has closed (EV_EOF) or an error occurred.
    fn isSocketAlive(fd: std.posix.fd_t) bool {
        const kq = std.posix.kqueue() catch return false;
        defer std.posix.close(kq);

        var changelist = [_]std.posix.Kevent{.{
            .ident = @intCast(fd),
            .filter = std.c.EVFILT.READ,
            .flags = std.c.EV.ADD | std.c.EV.ONESHOT,
            .fflags = 0,
            .data = 0,
            .udata = 0,
        }};
        var eventlist: [1]std.posix.Kevent = undefined;

        const timeout = std.posix.timespec{ .sec = 0, .nsec = 0 };
        const n = std.posix.kevent(kq, &changelist, &eventlist, &timeout) catch return false;

        if (n == 0) return true; // No events — socket is idle and alive

        if (eventlist[0].flags & EV_EOF != 0) return false;
        if (eventlist[0].flags & std.c.EV.ERROR != 0) return false;
        // Unexpected data on an idle helper socket means remote closed or protocol desync
        if (eventlist[0].data > 0) return false;

        return true;
    }

    /// TCP connect with a bounded timeout (non-blocking + kqueue).
    /// A blocked helper host (agent down, firewall drop) otherwise hangs
    /// connect() for the kernel's ~75s SYN retransmit stack — wedging the
    /// MCP server and the IDE's session with it.
    fn connectWithTimeout(allocator: std.mem.Allocator, host: []const u8, port: u16, timeout_ms: u64, deadline_ns: u64) !std.net.Stream {
        const list = try resolve.getAddressListDeadline(allocator, host, port, deadline_ns);
        defer list.deinit();
        if (list.addrs.len == 0) return error.UnknownHostName;

        var wait_ms = timeout_ms;
        if (deadline_ns != 0) {
            const rem = remainingDeadlineMs(deadline_ns) orelse 0;
            if (rem == 0) return error.ConnectionFailed;
            if (rem < wait_ms) wait_ms = rem;
        }
        if (wait_ms == 0) return error.ConnectionFailed;

        const addr = list.addrs[0];
        const sock = try std.posix.socket(addr.any.family, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, std.posix.IPPROTO.TCP);
        errdefer std.posix.close(sock);

        std.posix.connect(sock, &addr.any, addr.getOsSockLen()) catch |err| switch (err) {
            error.WouldBlock => {}, // in progress — wait below
            else => return error.ConnectionFailed,
        };

        const own_deadline = monotonic.nowNs() + wait_ms * std.time.ns_per_ms;
        const connect_deadline = if (deadline_ns != 0 and deadline_ns < own_deadline) deadline_ns else own_deadline;
        io_deadline.waitReady(sock, std.posix.POLL.OUT, connect_deadline) catch |err| switch (err) {
            error.Timeout => return error.ConnectTimeout,
            error.WaitFailed => return error.ConnectionFailed,
        };

        std.posix.getsockoptError(sock) catch |err| {
            return switch (err) {
                error.ConnectionRefused => error.ConnectionRefused,
                else => error.ConnectionFailed,
            };
        };

        // Connected — restore blocking mode for the read/write loop.
        const flags = try std.posix.fcntl(sock, std.posix.F.GETFL, 0);
        const nonblock: u32 = @bitCast(std.posix.O{ .NONBLOCK = true });
        _ = try std.posix.fcntl(sock, std.posix.F.SETFL, flags & ~@as(@TypeOf(flags), nonblock));

        return std.net.Stream{ .handle = sock };
    }

    /// Ensure we have a live TCP connection. Connect + auth if needed.
    /// `abort`/`abort_ctx` are the calling call's cancellation check (see
    /// AbortCheck): a cancellation that fires while the connection is being
    /// established must not leave the call entering blocking authentication.
    fn ensureConnected(self: *HelperConnection, abort: ?AbortCheck, abort_ctx: ?*anyopaque, deadline_ns: u64) !std.net.Stream {
        if (deadlineExpired(deadline_ns)) return error.CallCancelled;
        // A legacy reconnect must not leave a dead mux session attached.
        self.clearMuxForLegacy();
        self.stream_mutex.lock();
        if (self.stream) |s| {
            if (isSocketAlive(s.handle)) {
                self.stream_mutex.unlock();
                if (deadlineExpired(deadline_ns)) return error.CallCancelled;
                return s;
            }
            log.info("stale helper socket detected, reconnecting", .{});
            s.close();
            self.stream = null;
        }
        self.stream_mutex.unlock();

        var connect_timeout_ms: u64 = 5000;
        if (deadline_ns != 0) {
            const rem = remainingDeadlineMs(deadline_ns) orelse 0;
            if (rem == 0) return error.CallCancelled;
            if (rem < connect_timeout_ms) connect_timeout_ms = rem;
        }
        const stream = connectWithTimeout(self.allocator, self.host, self.port, connect_timeout_ms, deadline_ns) catch |err| {
            log.warn("helper connection to {s}:{d} failed: {}", .{ self.host, self.port, err });
            if (deadlineExpired(deadline_ns)) return error.CallCancelled;
            return error.ConnectionFailed;
        };

        // Set a default read timeout: every request re-applies the effective
        // timeout (see effectiveReadTimeoutSecs).
        setStreamReadTimeoutMs(stream, DEFAULT_READ_TIMEOUT_SECS * 1000);

        // Publish the stream before authenticating: a cancellation shutdown
        // arriving mid-handshake must still be able to reach this socket.
        // The generation bump keeps a transaction-bound shutdown (see
        // shutdownForCall) targeting the stream this transaction now runs
        // on, never a stale generation.
        self.stream_mutex.lock();
        self.stream = stream;
        self.stream_generation += 1;
        if (self.active_owner.load(.acquire) != null) self.tx_generation = self.stream_generation;
        self.stream_mutex.unlock();

        // Publication recheck: a cancellation that fired before this socket
        // was published was invisible to shutdownForCall (there was no
        // stream to shut down, and the transaction's generation snapshot
        // predates this publication), so recheck the latch here, before the
        // blocking authentication below. Without it the call would enter
        // authenticate on a socket its call no longer owns and hold the
        // connection's request mutex for the full read timeout. The socket
        // is closed and un-published so it does not linger.
        if (shouldAbort(abort, abort_ctx, deadline_ns)) {
            self.closePublished(stream);
            return error.CallCancelled;
        }

        if (self.password != null and self.password.?.len > 0) {
            authenticate(stream, self.password, abort, abort_ctx, deadline_ns) catch |err| {
                self.disconnect();
                if (err == error.CallCancelled or deadlineExpired(deadline_ns)) return error.CallCancelled;
                log.warn("helper auth handshake failed: {}", .{err});
                return error.AuthFailed;
            };
        }
        if (deadlineExpired(deadline_ns)) {
            self.closePublished(stream);
            return error.CallCancelled;
        }

        log.info("helper connected to {s}:{d}", .{ self.host, self.port });
        return stream;
    }

    /// Close and un-publish a socket that was just published: the call it
    /// was published for turned out to be cancelled (see the publication
    /// recheck in ensureConnected). Serialized with shutdownForCall and
    /// disconnect under stream_mutex so a shutdown can never target a
    /// descriptor that was closed and reused.
    fn closePublished(self: *HelperConnection, stream: std.net.Stream) void {
        self.stream_mutex.lock();
        defer self.stream_mutex.unlock();
        if (self.stream) |s| {
            if (s.handle == stream.handle) {
                s.close();
                self.stream = null;
            }
        }
    }

    fn clearMuxForLegacy(self: *HelperConnection) void {
        self.mux_mutex.lock();
        const session = self.mux;
        self.mux = null;
        self.mux_mutex.unlock();
        if (session) |s| {
            s.stop();
            s.release();
        }
    }

    fn retainMux(self: *HelperConnection) ?*MuxSession {
        self.mux_mutex.lock();
        defer self.mux_mutex.unlock();
        if (self.mux) |session| {
            if (!session.dead.load(.acquire)) return session.retain();
        }
        return null;
    }

    fn cancelMuxOwner(self: *HelperConnection, owner: ?*anyopaque) bool {
        self.mux_mutex.lock();
        const session = if (self.mux) |s| s.retain() else null;
        self.mux_mutex.unlock();
        const s = session orelse return false;
        defer s.release();
        if (!s.dead.load(.acquire)) s.cancelOwner(owner);
        return true;
    }

    /// Enable protocol 2 request multiplexing on the authenticated stream
    /// that produced capability generation `expected_generation`. Serialized
    /// with legacy transactions so the stream is quiescent when handed to
    /// the reader; a legacy caller that queued behind this re-checks mux
    /// state under `mutex` and routes its request through the mux.
    pub fn enableMux(self: *HelperConnection, expected_generation: u32) !void {
        return self.enableMuxWithCancel(expected_generation, false);
    }

    /// Enable multiplexing and record whether the negotiated capabilities
    /// advertised the one-way cancel frame (`{"cancel":<id>}`).
    pub fn enableMuxWithCancel(self: *HelperConnection, expected_generation: u32, supports_cancel: bool) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.mux_mutex.lock();
        if (self.mux) |existing| {
            if (!existing.dead.load(.acquire)) {
                const generation = existing.generation;
                self.mux_mutex.unlock();
                if (generation != expected_generation) return error.StaleHelperGeneration;
                // supports_cancel is fixed for a mux session's stream
                // generation; a live same-generation session keeps the value
                // recorded when it was created.
                return;
            }
            self.mux = null;
            existing.stop();
            existing.release();
        }
        self.stream_mutex.lock();
        if (self.stream_generation != expected_generation) {
            self.stream_mutex.unlock();
            self.mux_mutex.unlock();
            return error.StaleHelperGeneration;
        }
        const stream = self.stream orelse {
            self.stream_mutex.unlock();
            self.mux_mutex.unlock();
            return error.Disconnected;
        };
        if (!isSocketAlive(stream.handle)) {
            self.stream_mutex.unlock();
            self.mux_mutex.unlock();
            return error.Disconnected;
        }
        const generation = self.stream_generation;
        self.stream = null;
        self.stream_mutex.unlock();

        const session = self.allocator.create(MuxSession) catch |err| {
            self.stream_mutex.lock();
            if (self.stream == null) self.stream = stream;
            self.stream_mutex.unlock();
            self.mux_mutex.unlock();
            return err;
        };
        session.* = .{
            .allocator = self.allocator,
            .stream = stream,
            .endpoint_id = self.endpoint_id orelse "",
            .generation = generation,
            .max_response = self.max_response,
            .supports_cancel = supports_cancel,
            .refs = std.atomic.Value(u32).init(1),
            .pending = std.AutoHashMap(u64, *MuxPending).init(self.allocator),
        };
        setStreamReadTimeoutMs(stream, 0);
        session.reader = std.Thread.spawn(.{}, MuxSession.runReader, .{session}) catch |err| {
            session.pending.deinit();
            self.allocator.destroy(session);
            setStreamReadTimeoutMs(stream, DEFAULT_READ_TIMEOUT_SECS * 1000);
            self.stream_mutex.lock();
            if (self.stream == null) self.stream = stream;
            self.stream_mutex.unlock();
            self.mux_mutex.unlock();
            return err;
        };
        self.mux = session;
        self.mux_mutex.unlock();
    }

    fn closeBinaryLocked(self: *HelperConnection) void {
        if (self.binary_stream) |s| {
            s.close();
            self.binary_stream = null;
        }
        self.binary_max_frame = 0;
    }

    fn ensureBinaryConnectedLocked(
        self: *HelperConnection,
        abort: ?AbortCheck,
        abort_ctx: ?*anyopaque,
        deadline_ns: u64,
    ) !std.net.Stream {
        if (self.binary_stream) |s| {
            if (isSocketAlive(s.handle)) return s;
            self.closeBinaryLocked();
        }
        if (shouldAbort(abort, abort_ctx, deadline_ns)) return error.CallCancelled;
        var connect_timeout_ms: u64 = 5000;
        if (deadline_ns != 0) {
            const rem = remainingDeadlineMs(deadline_ns) orelse 0;
            if (rem == 0) return error.CallCancelled;
            if (rem < connect_timeout_ms) connect_timeout_ms = rem;
        }
        const stream = connectWithTimeout(self.allocator, self.host, self.port, connect_timeout_ms, deadline_ns) catch |err| {
            if (shouldAbort(abort, abort_ctx, deadline_ns)) return error.CallCancelled;
            if (err == error.ConnectTimeout or err == error.ConnectionRefused) return error.ConnectionFailed;
            return err;
        };
        if (self.password != null and self.password.?.len > 0) {
            authenticate(stream, self.password, abort, abort_ctx, deadline_ns) catch |err| {
                stream.close();
                if (err == error.CallCancelled or shouldAbort(abort, abort_ctx, deadline_ns)) return error.CallCancelled;
                return err;
            };
        }
        const handshake = "{\"command\":\"binary_channel\",\"version\":1}\n";
        var wrote_any = false;
        writeAllDeadline(stream, handshake, abort, abort_ctx, deadline_ns, &wrote_any) catch |err| {
            stream.close();
            if (err == error.CallCancelled and !wrote_any) return error.CallCancelled;
            return error.ConnectionFailed;
        };
        const line = binaryReadJsonLine(self.allocator, stream, 2048, abort, abort_ctx, deadline_ns) catch |err| {
            stream.close();
            return err;
        };
        defer self.allocator.free(line);
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, line, .{
            .ignore_unknown_fields = true,
            .duplicate_field_behavior = .@"error",
        }) catch {
            stream.close();
            return error.InvalidHelperReply;
        };
        defer parsed.deinit();
        var ok = false;
        var max_frame: u64 = 0;
        if (parsed.value == .object) {
            const root = parsed.value.object;
            if (root.get("status")) |st| {
                if (st == .string and std.mem.eql(u8, st.string, "ok")) {
                    if (root.get("data")) |data_val| {
                        if (data_val == .object) {
                            const data = data_val.object;
                            const chan = data.get("channel");
                            const ver = data.get("version");
                            const hs = data.get("header_size");
                            const max_req = data.get("max_request_bytes");
                            const max_frame_val = data.get("max_frame_bytes");
                            const raw_format = data.get("raw_format");
                            if (chan != null and chan.? == .string and std.mem.eql(u8, chan.?.string, "binary") and
                                ver != null and ver.? == .integer and ver.?.integer == 1 and
                                hs != null and hs.? == .integer and hs.?.integer == 16 and
                                raw_format != null and raw_format.? == .string and std.mem.eql(u8, raw_format.?.string, "rgb888") and
                                max_req != null and max_req.? == .integer and max_req.?.integer >= 512 and
                                max_frame_val != null and max_frame_val.? == .integer and
                                max_frame_val.?.integer >= 1024 * 1024 and
                                max_frame_val.?.integer <= binary_frame_max_payload_hard)
                            {
                                ok = true;
                                max_frame = @intCast(max_frame_val.?.integer);
                            }
                        }
                    }
                }
            }
        }
        if (!ok) {
            stream.close();
            return error.AgentFeatureUnsupported;
        }
        self.binary_max_frame = @intCast(max_frame);
        self.binary_stream = stream;
        return stream;
    }

    fn binaryCaptureOnceLocked(
        self: *HelperConnection,
        allocator: std.mem.Allocator,
        req: RawCaptureRequest,
        abort: ?AbortCheck,
        abort_ctx: ?*anyopaque,
        deadline_ns: u64,
    ) !RawCaptureReply {
        const stream = try self.ensureBinaryConnectedLocked(abort, abort_ctx, deadline_ns);
        if (self.binary_next_id == 0 or self.binary_next_id > 2147483647) {
            self.closeBinaryLocked();
            return error.ConnectionFailed;
        }
        const id = self.binary_next_id;
        self.binary_next_id += 1;
        var payload_buf: [256]u8 = undefined;
        const vd_suffix: []const u8 = if (req.virtual_desktop) ",\"virtual_desktop\":1" else "";
        const payload = std.fmt.bufPrint(
            &payload_buf,
            "{{\"command\":\"capture_raw\",\"x\":{d},\"y\":{d},\"w\":{d},\"h\":{d},\"cursor\":{d},\"cursor_highlight\":{d}{s}}}",
            .{ req.x, req.y, req.w, req.h, req.cursor, @as(u8, if (req.cursor_highlight) 1 else 0), vd_suffix },
        ) catch return error.OutOfMemory;
        var hdr: [binary_header_size]u8 = undefined;
        @memcpy(hdr[0..4], "WBM1");
        hdr[4] = 1;
        hdr[5] = 0;
        hdr[6] = 0;
        hdr[7] = 0;
        std.mem.writeInt(u32, hdr[8..12], id, .little);
        std.mem.writeInt(u32, hdr[12..16], @intCast(payload.len), .little);
        var wrote_any = false;
        writeAllDeadline(stream, &hdr, abort, abort_ctx, deadline_ns, &wrote_any) catch |err| {
            self.closeBinaryLocked();
            if (err == error.CallCancelled and !wrote_any) return error.CallCancelled;
            return error.ConnectionFailed;
        };
        writeAllDeadline(stream, payload, abort, abort_ctx, deadline_ns, &wrote_any) catch |err| {
            self.closeBinaryLocked();
            if (err == error.CallCancelled and !wrote_any) return error.CallCancelled;
            return error.ConnectionFailed;
        };

        var resp_hdr: [binary_header_size]u8 = undefined;
        binaryReadExact(stream, &resp_hdr, abort, abort_ctx, deadline_ns) catch |err| {
            self.closeBinaryLocked();
            return err;
        };
        if (!std.mem.eql(u8, resp_hdr[0..4], "WBM1") or
            resp_hdr[4] < 2 or resp_hdr[4] > 3 or
            resp_hdr[5] != 0 or resp_hdr[6] != 0 or resp_hdr[7] != 0)
        {
            self.closeBinaryLocked();
            return error.InvalidHelperReply;
        }
        const resp_id = std.mem.readInt(u32, resp_hdr[8..12], .little);
        const resp_len = std.mem.readInt(u32, resp_hdr[12..16], .little);
        if (resp_id != id or resp_id == 0 or resp_len == 0 or resp_len > self.binary_max_frame) {
            self.closeBinaryLocked();
            return error.InvalidHelperReply;
        }
        if (resp_hdr[4] == 2) {
            if (resp_len > binary_frame_max_error_json) {
                self.closeBinaryLocked();
                return error.InvalidHelperReply;
            }
            const json = allocator.alloc(u8, resp_len) catch |err| {
                self.closeBinaryLocked();
                return err;
            };
            defer allocator.free(json);
            binaryReadExact(stream, json, abort, abort_ctx, deadline_ns) catch |err| {
                self.closeBinaryLocked();
                return err;
            };
            const ErrEnvelope = struct {
                status: []const u8,
                message: ?[]const u8 = null,
            };
            const parsed = std.json.parseFromSlice(ErrEnvelope, self.allocator, json, .{
                .ignore_unknown_fields = true,
                .duplicate_field_behavior = .@"error",
            }) catch {
                self.closeBinaryLocked();
                return error.InvalidHelperReply;
            };
            defer parsed.deinit();
            if (std.mem.eql(u8, parsed.value.status, "error")) {
                const msg = parsed.value.message orelse "agent rejected raw frame capture";
                const owned = allocator.dupe(u8, msg) catch |err| {
                    self.closeBinaryLocked();
                    return err;
                };
                return .{ .rejected = owned };
            }
            self.closeBinaryLocked();
            return error.InvalidHelperReply;
        }

        if (resp_len < binary_raw_header_size or resp_len > binary_frame_max_payload_hard) {
            self.closeBinaryLocked();
            return error.InvalidHelperReply;
        }
        var raw_hdr: [binary_raw_header_size]u8 = undefined;
        binaryReadExact(stream, &raw_hdr, abort, abort_ctx, deadline_ns) catch |err| {
            self.closeBinaryLocked();
            return err;
        };
        const width = std.mem.readInt(u32, raw_hdr[0..4], .little);
        const height = std.mem.readInt(u32, raw_hdr[4..8], .little);
        const format = std.mem.readInt(u32, raw_hdr[8..12], .little);
        if (format != 0 or width == 0 or height == 0 or
            @as(u64, width) * @as(u64, height) > binary_frame_max_pixels)
        {
            self.closeBinaryLocked();
            return error.InvalidHelperReply;
        }
        const pixel_len64 = @as(u64, width) * @as(u64, height) * 3;
        if (pixel_len64 + binary_raw_header_size != resp_len) {
            self.closeBinaryLocked();
            return error.InvalidHelperReply;
        }
        const pixel_len: usize = @intCast(pixel_len64);
        const rgb = allocator.alloc(u8, pixel_len) catch |err| {
            self.closeBinaryLocked();
            return err;
        };
        binaryReadExact(stream, rgb, abort, abort_ctx, deadline_ns) catch |err| {
            allocator.free(rgb);
            self.closeBinaryLocked();
            return err;
        };
        return .{ .frame = .{
            .allocator = allocator,
            .width = width,
            .height = height,
            .rgb = rgb,
        } };
    }

    /// Capture one packed RGB888 frame over the dedicated protocol 2 binary
    /// channel. The channel is lazily connected and reconnected when dead.
    /// A zero deadline selects the bounded one-minute default capture budget.
    pub fn captureRawFrame(
        self: *HelperConnection,
        allocator: std.mem.Allocator,
        req: RawCaptureRequest,
        abort: ?AbortCheck,
        abort_ctx: ?*anyopaque,
        deadline_ns: u64,
    ) !RawCaptureReply {
        const effective_deadline = if (deadline_ns != 0)
            deadline_ns
        else
            monotonic.nowNs() + binary_default_capture_timeout_ns;
        while (!self.binary_mutex.tryLock()) {
            if (shouldAbort(abort, abort_ctx, effective_deadline)) return error.CallCancelled;
            std.Thread.sleep(2 * std.time.ns_per_ms);
        }
        defer self.binary_mutex.unlock();
        if (shouldAbort(abort, abort_ctx, effective_deadline)) return error.CallCancelled;
        const first = self.binaryCaptureOnceLocked(allocator, req, abort, abort_ctx, effective_deadline);
        if (first) |reply| return reply else |err| {
            if (err == error.ConnectionFailed and !shouldAbort(abort, abort_ctx, effective_deadline)) {
                return self.binaryCaptureOnceLocked(allocator, req, abort, abort_ctx, effective_deadline);
            }
            return err;
        }
    }

    fn binaryStreamSendLocked(
        self: *HelperConnection,
        payload: []const u8,
        abort: ?AbortCheck,
        abort_ctx: ?*anyopaque,
        deadline_ns: u64,
    ) !StreamWireReply {
        const stream = try self.ensureBinaryConnectedLocked(abort, abort_ctx, deadline_ns);
        if (self.binary_next_id == 0 or self.binary_next_id > 2147483647) {
            self.closeBinaryLocked();
            return error.ConnectionFailed;
        }
        const id = self.binary_next_id;
        self.binary_next_id += 1;
        var hdr: [binary_header_size]u8 = undefined;
        @memcpy(hdr[0..4], "WBM1");
        hdr[4] = 1;
        hdr[5] = 0;
        hdr[6] = 0;
        hdr[7] = 0;
        std.mem.writeInt(u32, hdr[8..12], id, .little);
        std.mem.writeInt(u32, hdr[12..16], @intCast(payload.len), .little);
        var wrote_any = false;
        writeAllDeadline(stream, &hdr, abort, abort_ctx, deadline_ns, &wrote_any) catch |err| {
            self.closeBinaryLocked();
            if (err == error.CallCancelled and !wrote_any) return error.CallCancelled;
            return error.ConnectionFailed;
        };
        writeAllDeadline(stream, payload, abort, abort_ctx, deadline_ns, &wrote_any) catch |err| {
            self.closeBinaryLocked();
            if (err == error.CallCancelled and !wrote_any) return error.CallCancelled;
            return error.ConnectionFailed;
        };
        var resp_hdr: [binary_header_size]u8 = undefined;
        binaryReadExact(stream, &resp_hdr, abort, abort_ctx, deadline_ns) catch |err| {
            self.closeBinaryLocked();
            return err;
        };
        if (!std.mem.eql(u8, resp_hdr[0..4], "WBM1") or
            resp_hdr[4] < 2 or resp_hdr[4] > 4 or
            resp_hdr[5] != 0 or resp_hdr[6] != 0 or resp_hdr[7] != 0)
        {
            self.closeBinaryLocked();
            return error.InvalidHelperReply;
        }
        const resp_id = std.mem.readInt(u32, resp_hdr[8..12], .little);
        const resp_len = std.mem.readInt(u32, resp_hdr[12..16], .little);
        if (resp_id != id or resp_id == 0 or resp_len == 0 or resp_len > self.binary_max_frame) {
            self.closeBinaryLocked();
            return error.InvalidHelperReply;
        }
        return .{ .stream = stream, .id = id, .typ = resp_hdr[4], .len = resp_len };
    }

    /// Start a bounded agent capture stream over the protocol 2 binary
    /// channel. The stream is owned by this helper connection and stops on
    /// streamStop or channel close/agent shutdown.
    pub fn streamStart(
        self: *HelperConnection,
        allocator: std.mem.Allocator,
        req: StreamStartRequest,
        abort: ?AbortCheck,
        abort_ctx: ?*anyopaque,
        deadline_ns: u64,
    ) !StreamStartReply {
        while (!self.binary_mutex.tryLock()) {
            if (shouldAbort(abort, abort_ctx, deadline_ns)) return error.CallCancelled;
            std.Thread.sleep(2 * std.time.ns_per_ms);
        }
        defer self.binary_mutex.unlock();
        if (shouldAbort(abort, abort_ctx, deadline_ns)) return error.CallCancelled;
        var payload_buf: [256]u8 = undefined;
        const highlight: u8 = if (req.cursor_highlight) 1 else 0;
        const payload = if (req.monitor) |mid|
            std.fmt.bufPrint(
                &payload_buf,
                "{{\"command\":\"stream_start\",\"fps\":{d},\"monitor\":{d},\"x\":{d},\"y\":{d},\"w\":{d},\"h\":{d},\"cursor\":{d},\"cursor_highlight\":{d}}}",
                .{ req.fps, mid, req.x, req.y, req.w, req.h, req.cursor, highlight },
            ) catch return error.OutOfMemory
        else
            std.fmt.bufPrint(
                &payload_buf,
                "{{\"command\":\"stream_start\",\"fps\":{d},\"x\":{d},\"y\":{d},\"w\":{d},\"h\":{d},\"cursor\":{d},\"cursor_highlight\":{d}}}",
                .{ req.fps, req.x, req.y, req.w, req.h, req.cursor, highlight },
            ) catch return error.OutOfMemory;
        const reply = try self.binaryStreamSendLocked(payload, abort, abort_ctx, deadline_ns);
        if (reply.typ != 2) {
            self.closeBinaryLocked();
            return error.InvalidHelperReply;
        }
        const json = allocator.alloc(u8, reply.len) catch |err| {
            self.closeBinaryLocked();
            return err;
        };
        defer allocator.free(json);
        binaryReadExact(reply.stream, json, abort, abort_ctx, deadline_ns) catch |err| {
            self.closeBinaryLocked();
            return err;
        };
        const StreamStartEnvelope = struct {
            status: []const u8,
            message: ?[]const u8 = null,
            data: ?struct {
                width: i64,
                height: i64,
                fps: i64,
                interval_ms: i64,
                sequence: i64,
            } = null,
        };
        const parsed = std.json.parseFromSlice(StreamStartEnvelope, self.allocator, json, .{
            .ignore_unknown_fields = true,
            .duplicate_field_behavior = .@"error",
        }) catch {
            self.closeBinaryLocked();
            return error.InvalidHelperReply;
        };
        defer parsed.deinit();
        if (std.mem.eql(u8, parsed.value.status, "error")) {
            const msg = parsed.value.message orelse "agent rejected capture stream start";
            return .{ .rejected = allocator.dupe(u8, msg) catch |err| return err };
        }
        if (!std.mem.eql(u8, parsed.value.status, "ok")) {
            self.closeBinaryLocked();
            return error.InvalidHelperReply;
        }
        const d = parsed.value.data orelse {
            self.closeBinaryLocked();
            return error.InvalidHelperReply;
        };
        if (d.width <= 0 or d.height <= 0 or d.width > 65535 or d.height > 65535 or
            d.fps <= 0 or d.fps > 30 or d.interval_ms <= 0 or d.interval_ms > 1000 or
            d.sequence <= 0 or d.sequence > 2147483647 or
            @as(u64, @intCast(d.width)) * @as(u64, @intCast(d.height)) > binary_frame_max_pixels)
        {
            self.closeBinaryLocked();
            return error.InvalidHelperReply;
        }
        return .{ .started = .{
            .width = @intCast(d.width),
            .height = @intCast(d.height),
            .fps = @intCast(d.fps),
            .interval_ms = @intCast(d.interval_ms),
            .sequence = @intCast(d.sequence),
        } };
    }

    /// Read the latest frame from the capture stream. When after_seq is set,
    /// waits up to timeout_ms for a newer sequence (drop-oldest cache returns
    /// the latest frame when the wait ends).
    pub fn streamGet(
        self: *HelperConnection,
        allocator: std.mem.Allocator,
        after_seq: ?u32,
        timeout_ms: u32,
        abort: ?AbortCheck,
        abort_ctx: ?*anyopaque,
        deadline_ns: u64,
    ) !StreamGetReply {
        while (!self.binary_mutex.tryLock()) {
            if (shouldAbort(abort, abort_ctx, deadline_ns)) return error.CallCancelled;
            std.Thread.sleep(2 * std.time.ns_per_ms);
        }
        defer self.binary_mutex.unlock();
        if (shouldAbort(abort, abort_ctx, deadline_ns)) return error.CallCancelled;
        var payload_buf: [192]u8 = undefined;
        const payload = if (after_seq) |seq|
            std.fmt.bufPrint(
                &payload_buf,
                "{{\"command\":\"stream_get\",\"after_seq\":{d},\"timeout_ms\":{d}}}",
                .{ seq, timeout_ms },
            ) catch return error.OutOfMemory
        else
            std.fmt.bufPrint(
                &payload_buf,
                "{{\"command\":\"stream_get\",\"timeout_ms\":{d}}}",
                .{timeout_ms},
            ) catch return error.OutOfMemory;
        const reply = try self.binaryStreamSendLocked(payload, abort, abort_ctx, deadline_ns);
        if (reply.typ == 2) {
            const json = allocator.alloc(u8, reply.len) catch |err| {
                self.closeBinaryLocked();
                return err;
            };
            defer allocator.free(json);
            binaryReadExact(reply.stream, json, abort, abort_ctx, deadline_ns) catch |err| {
                self.closeBinaryLocked();
                return err;
            };
            const ErrorEnvelope = struct {
                status: []const u8,
                message: ?[]const u8 = null,
            };
            const parsed = std.json.parseFromSlice(ErrorEnvelope, self.allocator, json, .{
                .ignore_unknown_fields = true,
                .duplicate_field_behavior = .@"error",
            }) catch {
                self.closeBinaryLocked();
                return error.InvalidHelperReply;
            };
            defer parsed.deinit();
            if (std.mem.eql(u8, parsed.value.status, "error")) {
                const msg = parsed.value.message orelse "agent capture stream failed";
                return .{ .rejected = allocator.dupe(u8, msg) catch |err| return err };
            }
            self.closeBinaryLocked();
            return error.InvalidHelperReply;
        }
        if (reply.typ != 4) {
            self.closeBinaryLocked();
            return error.InvalidHelperReply;
        }
        if (reply.len < binary_stream_header_size) {
            self.closeBinaryLocked();
            return error.InvalidHelperReply;
        }
        var sh: [binary_stream_header_size]u8 = undefined;
        binaryReadExact(reply.stream, &sh, abort, abort_ctx, deadline_ns) catch |err| {
            self.closeBinaryLocked();
            return err;
        };
        const width = std.mem.readInt(u32, sh[0..4], .little);
        const height = std.mem.readInt(u32, sh[4..8], .little);
        const format = std.mem.readInt(u32, sh[8..12], .little);
        const sequence = std.mem.readInt(u32, sh[12..16], .little);
        const timestamp_ms = std.mem.readInt(u64, sh[16..24], .little);
        if (format != 0 or width == 0 or height == 0 or sequence == 0 or
            @as(u64, width) * @as(u64, height) > binary_frame_max_pixels)
        {
            self.closeBinaryLocked();
            return error.InvalidHelperReply;
        }
        const pixel_len64 = @as(u64, width) * @as(u64, height) * 3;
        if (pixel_len64 + binary_stream_header_size != reply.len) {
            self.closeBinaryLocked();
            return error.InvalidHelperReply;
        }
        const pixel_len: usize = @intCast(pixel_len64);
        const rgb = allocator.alloc(u8, pixel_len) catch |err| {
            self.closeBinaryLocked();
            return err;
        };
        binaryReadExact(reply.stream, rgb, abort, abort_ctx, deadline_ns) catch |err| {
            allocator.free(rgb);
            self.closeBinaryLocked();
            return err;
        };
        return .{ .frame = .{
            .raw = .{
                .allocator = allocator,
                .width = width,
                .height = height,
                .rgb = rgb,
            },
            .sequence = sequence,
            .timestamp_ms = timestamp_ms,
        } };
    }

    /// Best-effort stop of the capture stream over the existing binary
    /// channel with an internal bounded deadline.
    pub fn streamStop(self: *HelperConnection, allocator: std.mem.Allocator) void {
        const deadline_ns = monotonic.nowNs() + 5 * std.time.ns_per_s;
        while (!self.binary_mutex.tryLock()) {
            if (monotonic.nowNs() >= deadline_ns) return;
            std.Thread.sleep(2 * std.time.ns_per_ms);
        }
        defer self.binary_mutex.unlock();
        if (self.binary_stream == null) return;
        const payload = "{\"command\":\"stream_stop\"}";
        const reply = self.binaryStreamSendLocked(payload, null, null, deadline_ns) catch {
            self.closeBinaryLocked();
            return;
        };
        if (reply.typ != 2) {
            self.closeBinaryLocked();
            return;
        }
        const json = allocator.alloc(u8, reply.len) catch {
            self.closeBinaryLocked();
            return;
        };
        defer allocator.free(json);
        binaryReadExact(reply.stream, json, null, null, deadline_ns) catch {
            self.closeBinaryLocked();
            return;
        };
        const Envelope = struct { status: []const u8 };
        const parsed = std.json.parseFromSlice(Envelope, self.allocator, json, .{
            .ignore_unknown_fields = true,
        }) catch {
            self.closeBinaryLocked();
            return;
        };
        defer parsed.deinit();
        if (!std.mem.eql(u8, parsed.value.status, "ok")) self.closeBinaryLocked();
    }

    pub fn disconnect(self: *HelperConnection) void {
        self.mux_mutex.lock();
        const session = self.mux;
        self.mux = null;
        self.mux_mutex.unlock();
        if (session) |s| {
            s.stop();
            s.release();
            return;
        }
        self.stream_mutex.lock();
        defer self.stream_mutex.unlock();
        if (self.stream) |s| {
            s.close();
            self.stream = null;
        }
    }

    /// Shut the socket down in both directions without closing it. This
    /// unblocks any thread blocked in recv() or a pending send(): it will
    /// see EOF (read returns 0) or a write error. The socket is NOT closed
    /// here; the worker thread's error path will call disconnect().
    /// Serialized against disconnect's close under stream_mutex so the
    /// shutdown can never target a descriptor that was closed and reused.
    pub fn shutdown(self: *HelperConnection) void {
        self.mux_mutex.lock();
        const session = if (self.mux) |s| s.retain() else null;
        self.mux_mutex.unlock();
        if (session) |s| {
            defer s.release();
            std.posix.shutdown(s.stream.handle, .both) catch {};
            return;
        }
        self.stream_mutex.lock();
        defer self.stream_mutex.unlock();
        if (self.stream) |s| {
            std.posix.shutdown(s.handle, .both) catch {};
        }
    }

    /// Cancellation shutdown bound to one call's transaction record. For a
    /// multiplexed connection only that owner's pending request is completed
    /// with an ambiguous-reply error; other concurrent requests and the shared
    /// stream remain intact. Legacy connections shut down the socket under the
    /// same generation/owner checks as before.
    pub fn shutdownForCall(self: *HelperConnection, owner: ?*anyopaque) void {
        if (owner == null) return;
        if (self.cancelMuxOwner(owner)) return;
        self.stream_mutex.lock();
        defer self.stream_mutex.unlock();
        if (self.active_owner.load(.acquire) != owner) return;
        if (self.stream_generation != self.tx_generation) return;
        if (self.stream) |s| {
            std.posix.shutdown(s.handle, .both) catch {};
        }
    }

    /// Read one newline-delimited response from the stream before the
    /// absolute read deadline. Returns error.ReadTimeout when a receive or
    /// the deadline elapses before a complete line; returns
    /// error.AmbiguousReply for any other connection loss, including EOF
    /// before the newline. The request was delivered, so callers must never
    /// replay it. Returns error.ResponseTooLarge past max_response. Every
    /// error path drops the connection.
    fn readResponse(self: *HelperConnection, stream: std.net.Stream, read_deadline_ns: u64) ![]u8 {
        var response: std.ArrayList(u8) = .empty;
        defer response.deinit(self.allocator);

        var buf: [8192]u8 = undefined;
        while (true) {
            const now = monotonic.nowNs();
            if (now >= read_deadline_ns) {
                self.disconnect();
                return error.ReadTimeout;
            }
            const remaining_ns = read_deadline_ns - now;
            const remaining_ms = @max(@as(u64, 1), (remaining_ns + std.time.ns_per_ms - 1) / std.time.ns_per_ms);
            setStreamReadTimeoutMs(stream, remaining_ms);
            const n = stream.read(&buf) catch |err| {
                self.disconnect();
                if (err == error.WouldBlock or monotonic.nowNs() >= read_deadline_ns) return error.ReadTimeout;
                return error.AmbiguousReply;
            };
            if (n == 0) {
                self.disconnect();
                // EOF before the newline: an incomplete reply to a delivered
                // request. The command may have run; never replay it.
                return error.AmbiguousReply;
            }

            const nl = std.mem.indexOfScalar(u8, buf[0..n], '\n');
            const take = nl orelse n;
            if (response.items.len + take > self.max_response) {
                log.warn("helper response exceeded {d} bytes, dropping connection", .{self.max_response});
                self.disconnect();
                return error.ResponseTooLarge;
            }
            try response.appendSlice(self.allocator, buf[0..take]);
            if (nl != null) return self.allocator.dupe(u8, response.items);
        }
    }

    /// Send a JSON request and return the response. Thread-safe.
    /// Retries once with a fresh connection only when the request was never
    /// delivered (a connection failure before the write). Once the request is
    /// on the wire it is never replayed: read timeout, send failure, EOF
    /// mid-reply and oversized replies all mean the command may have run.
    pub fn call(self: *HelperConnection, request_json: []const u8) ![]u8 {
        return self.callAbort(request_json, 0, null, null);
    }

    /// Like call(), but sets SO_RCVTIMEO to `timeout_secs` for this request.
    /// Pass 0 to use the default (30s). The receive deadline is absolute from
    /// request write, so fragmented replies cannot extend it.
    pub fn callWithTimeout(self: *HelperConnection, request_json: []const u8, timeout_secs: u32) ![]u8 {
        return self.callAbort(request_json, timeout_secs, null, null);
    }

    /// Like callWithTimeout(), with an optional pre-send abort check (see
    /// AbortCheck). A call cancelled while the connection was being
    /// established is failed with error.CallCancelled before the request is
    /// written, including on the retry path, so it never delivers input
    /// after its timeout result.
    pub fn callAbort(self: *HelperConnection, request_json: []const u8, timeout_secs: u32, abort: ?AbortCheck, abort_ctx: ?*anyopaque) ![]u8 {
        return self.callAbortWithDeadline(request_json, timeout_secs, abort, abort_ctx, 0);
    }

    /// Deadline-aware call: the absolute monotonic deadline bounds mutex
    /// wait, connect, authentication, pre-send checks, and the receive
    /// window. Expiry before the request write is pre-send (CallCancelled);
    /// expiry or fragmentation after the write is outcome-unknown
    /// (ReadTimeout/AmbiguousReply) and is never replayed.
    pub fn callAbortWithDeadline(
        self: *HelperConnection,
        request_json: []const u8,
        timeout_secs: u32,
        abort: ?AbortCheck,
        abort_ctx: ?*anyopaque,
        deadline_ns: u64,
    ) ![]u8 {
        return self.callAbortWithDeadlineGen(request_json, timeout_secs, abort, abort_ctx, deadline_ns, null, null);
    }

    fn callMux(
        self: *HelperConnection,
        session: *MuxSession,
        request_json: []const u8,
        timeout_secs: u32,
        abort: ?AbortCheck,
        abort_ctx: ?*anyopaque,
        deadline_ns: u64,
        generation_out: ?*u32,
        observer: ?DeliveryObserver,
    ) ![]u8 {
        _ = self;
        const max_mux_inflight: usize = 16;
        if (shouldAbort(abort, abort_ctx, deadline_ns)) return error.CallCancelled;
        if (request_json.len == 0 or request_json[0] != '{') return error.ConnectionFailed;
        const start_now = monotonic.nowNs();
        const write_deadline = if (deadline_ns != 0)
            deadline_ns
        else
            start_now + @as(u64, effectiveReadTimeoutSecs(timeout_secs)) * std.time.ns_per_s;

        while (!session.write_mutex.tryLock()) {
            if (session.dead.load(.acquire)) return error.StaleHelperGeneration;
            if (shouldAbort(abort, abort_ctx, deadline_ns) or
                monotonic.nowNs() >= write_deadline)
            {
                return error.CallCancelled;
            }
            std.Thread.sleep(2 * std.time.ns_per_ms);
        }
        var write_locked = true;
        defer if (write_locked) session.write_mutex.unlock();

        session.pending_mutex.lock();
        while (session.pending.count() >= max_mux_inflight) {
            if (session.dead.load(.acquire)) {
                session.pending_mutex.unlock();
                return error.StaleHelperGeneration;
            }
            const now = monotonic.nowNs();
            if (shouldAbort(abort, abort_ctx, deadline_ns) or now >= write_deadline) {
                session.pending_mutex.unlock();
                return error.CallCancelled;
            }
            const wait_limit = if (deadline_ns != 0 and deadline_ns < write_deadline)
                deadline_ns
            else
                write_deadline;
            const wait_ns = wait_limit - now;
            session.pending_cond.timedWait(&session.pending_mutex, wait_ns) catch |err| switch (err) {
                error.Timeout => {},
            };
        }
        if (session.dead.load(.acquire)) {
            session.pending_mutex.unlock();
            return error.StaleHelperGeneration;
        }
        if (session.next_id == 0 or session.next_id > 2147483647) {
            session.pending_mutex.unlock();
            std.posix.shutdown(session.stream.handle, .both) catch {};
            return error.StaleHelperGeneration;
        }
        const id = session.next_id;
        session.next_id += 1;
        if (session.pending.contains(id)) {
            session.pending_mutex.unlock();
            return error.ConnectionFailed;
        }
        const pending = session.allocator.create(MuxPending) catch |err| {
            session.pending_mutex.unlock();
            return err;
        };
        pending.* = .{ .owner = abort_ctx };
        session.pending.put(id, pending) catch |err| {
            session.allocator.destroy(pending);
            session.pending_mutex.unlock();
            return err;
        };
        const generation = session.generation;
        if (session.dead.load(.acquire)) {
            _ = session.pending.remove(id);
            session.pending_cond.broadcast();
            session.pending_mutex.unlock();
            session.allocator.destroy(pending);
            return error.StaleHelperGeneration;
        }
        session.pending_mutex.unlock();

        if (shouldAbort(abort, abort_ctx, deadline_ns)) {
            session.pending_mutex.lock();
            _ = session.pending.remove(id);
            const stale_response = pending.response;
            pending.response = null;
            session.pending_cond.broadcast();
            session.pending_mutex.unlock();
            if (stale_response) |response| session.allocator.free(response);
            session.allocator.destroy(pending);
            return error.CallCancelled;
        }

        var prefix_buf: [48]u8 = undefined;
        const prefix = std.fmt.bufPrint(&prefix_buf, "{{\"id\":{d},", .{id}) catch unreachable;
        const first_byte_deadline = if (deadline_ns != 0)
            deadline_ns
        else
            monotonic.nowNs() + @as(u64, effectiveReadTimeoutSecs(timeout_secs)) * std.time.ns_per_s;
        var wrote_any = false;
        var write_err: ?anyerror = null;
        var frame_complete = false;
        // Keep this call's cancellation/deadline in force until the first
        // byte is actually written. A cancellation while backpressured
        // before the first byte therefore sends nothing.
        writeAllDeadline(session.stream, prefix[0..1], abort, abort_ctx, first_byte_deadline, &wrote_any) catch |err| {
            write_err = err;
        };
        if (write_err == null) {
            // Once the frame starts, completion uses a fixed transport write
            // budget independent of this call's cancellation/deadline so a
            // partial frame can never be left on the shared stream.
            if (observer) |obs| obs.frame_started(obs.ctx);
            const frame_write_deadline = monotonic.nowNs() + 30 * std.time.ns_per_s;
            writeAllDeadline(session.stream, prefix[1..], null, null, frame_write_deadline, &wrote_any) catch |err| {
                write_err = err;
            };
            if (write_err == null) {
                writeAllDeadline(session.stream, request_json[1..], null, null, frame_write_deadline, &wrote_any) catch |err| {
                    write_err = err;
                };
            }
            if (write_err == null) {
                writeAllDeadline(session.stream, "\n", null, null, frame_write_deadline, &wrote_any) catch |err| {
                    write_err = err;
                };
            }
            frame_complete = write_err == null;
            if (observer) |obs| obs.frame_finished(obs.ctx);
        }
        if (write_err) |err| {
            session.pending_mutex.lock();
            _ = session.pending.remove(id);
            const stale_response = pending.response;
            pending.response = null;
            session.pending_cond.broadcast();
            session.pending_mutex.unlock();
            if (stale_response) |response| session.allocator.free(response);
            session.allocator.destroy(pending);
            if (err == error.CallCancelled and !wrote_any)
                return error.CallCancelled;
            std.posix.shutdown(session.stream.handle, .both) catch {};
            return error.AmbiguousSend;
        }
        session.write_mutex.unlock();
        write_locked = false;

        const write_time = monotonic.nowNs();
        var read_deadline = write_time + @as(u64, effectiveReadTimeoutSecs(timeout_secs)) * std.time.ns_per_s;
        if (deadline_ns != 0 and deadline_ns < read_deadline) read_deadline = deadline_ns;

        var result_response: ?[]u8 = null;
        var result_err: ?anyerror = null;
        session.pending_mutex.lock();
        while (!pending.done) {
            const now = monotonic.nowNs();
            if (now >= read_deadline) {
                result_err = error.ReadTimeout;
                break;
            }
            const wait_ns = read_deadline - now;
            session.pending_cond.timedWait(&session.pending_mutex, wait_ns) catch |err| switch (err) {
                error.Timeout => {},
            };
        }
        if (pending.done) {
            if (pending.response) |response| {
                result_response = response;
                pending.response = null;
            } else if (pending.err) |err| {
                result_err = err;
            } else {
                result_err = error.AmbiguousReply;
            }
        }
        _ = session.pending.remove(id);
        session.pending_cond.broadcast();
        session.pending_mutex.unlock();
        session.allocator.destroy(pending);

        if (result_response) |response| {
            if (generation_out) |out| out.* = generation;
            return response;
        }
        if (frame_complete) session.sendCancelBestEffort(id);
        return result_err orelse error.AmbiguousReply;
    }

    /// Like callAbortWithDeadline, and on success writes the stream
    /// generation that delivered the reply to generation_out (when set).
    /// When expected_generation is set, the transaction refuses to write
    /// unless the live stream is still that exact generation (no reconnect).
    pub fn callAbortWithDeadlineGen(
        self: *HelperConnection,
        request_json: []const u8,
        timeout_secs: u32,
        abort: ?AbortCheck,
        abort_ctx: ?*anyopaque,
        deadline_ns: u64,
        generation_out: ?*u32,
        expected_generation: ?u32,
    ) ![]u8 {
        return self.callAbortWithDeadlineGenObserved(request_json, timeout_secs, abort, abort_ctx, deadline_ns, generation_out, expected_generation, null);
    }

    pub fn callAbortWithDeadlineGenObserved(
        self: *HelperConnection,
        request_json: []const u8,
        timeout_secs: u32,
        abort: ?AbortCheck,
        abort_ctx: ?*anyopaque,
        deadline_ns: u64,
        generation_out: ?*u32,
        expected_generation: ?u32,
        observer: ?DeliveryObserver,
    ) ![]u8 {
        if (self.retainMux()) |session| {
            defer session.release();
            if (expected_generation) |expected| {
                if (session.generation != expected) return error.StaleHelperGeneration;
            }
            return self.callMux(session, request_json, timeout_secs, abort, abort_ctx, deadline_ns, generation_out, observer);
        }
        if (deadline_ns == 0) {
            self.mutex.lock();
        } else {
            while (!self.mutex.tryLock()) {
                if (shouldAbort(abort, abort_ctx, deadline_ns)) return error.CallCancelled;
                std.Thread.sleep(2 * std.time.ns_per_ms);
            }
        }
        var legacy_locked = true;
        defer if (legacy_locked) self.mutex.unlock();

        // The wait for ownership above may have taken long enough for this
        // call to be cancelled or its budget to expire: never send input
        // after that point.
        if (shouldAbort(abort, abort_ctx, deadline_ns)) return error.CallCancelled;

        // A concurrent capability probe may have enabled mux while this
        // caller waited for the legacy lock. Re-check under the lock so no
        // request is ever sent legacy after the stream moved to the reader.
        if (self.retainMux()) |session| {
            self.mutex.unlock();
            legacy_locked = false;
            defer session.release();
            if (expected_generation) |expected| {
                if (session.generation != expected) return error.StaleHelperGeneration;
            }
            return self.callMux(session, request_json, timeout_secs, abort, abort_ctx, deadline_ns, generation_out, observer);
        }

        // Bind cancellation to this transaction: shutdownForCall reaches
        // this connection only while abort_ctx owns it and the stream is
        // still the generation the transaction runs on.
        self.active_owner.store(abort_ctx, .release);
        defer self.active_owner.store(null, .release);
        self.stream_mutex.lock();
        self.tx_generation = self.stream_generation;
        self.stream_mutex.unlock();

        const first_result = self.sendAndReceive(request_json, timeout_secs, abort, abort_ctx, deadline_ns, expected_generation);
        if (first_result) |resp| {
            if (generation_out) |out| self.captureGeneration(out);
            return resp;
        } else |err| {
            switch (err) {
                // A generation-bound transaction must not reconnect: the
                // caller renegotiates capabilities before retrying.
                error.StaleHelperGeneration => return error.StaleHelperGeneration,
                // The request never reached the socket: safe to retry on a
                // fresh connection only if the deadline has not expired.
                error.ConnectionFailed => {
                    if (expected_generation != null) return error.StaleHelperGeneration;
                    self.disconnect();
                    if (shouldAbort(abort, abort_ctx, deadline_ns)) return error.CallCancelled;
                    const retry = self.sendAndReceive(request_json, timeout_secs, abort, abort_ctx, deadline_ns, null);
                    if (retry) |resp| {
                        if (generation_out) |out| self.captureGeneration(out);
                        return resp;
                    } else |retry_err| return retry_err;
                },
                // The helper is busy processing the command we sent: a retry
                // would run it twice.
                error.ReadTimeout => {
                    log.warn("helper read timeout ({}s): not retrying", .{effectiveReadTimeoutSecs(timeout_secs)});
                    return error.ReadTimeout;
                },
                // The command ran; repeating it would produce the same
                // oversized reply.
                error.ResponseTooLarge => return error.ResponseTooLarge,
                // Delivered, outcome unknown (send failure or incomplete
                // reply): the command may have run, so it is never replayed.
                error.AmbiguousSend, error.AmbiguousReply => return err,
                // The call was cancelled or its budget expired before the
                // request was written.
                error.CallCancelled => return err,
                else => return err,
            }
        }
    }

    fn captureGeneration(self: *HelperConnection, out: *u32) void {
        self.stream_mutex.lock();
        defer self.stream_mutex.unlock();
        out.* = self.stream_generation;
    }

    /// Return the generation of the live authenticated stream, or null when
    /// there is no live stream (never connected, dropped, or EOF pending).
    pub fn liveStreamGeneration(self: *HelperConnection) ?u32 {
        self.mux_mutex.lock();
        if (self.mux) |session| {
            const dead = session.dead.load(.acquire);
            const generation = session.generation;
            self.mux_mutex.unlock();
            if (!dead) return generation;
            return null;
        }
        self.mux_mutex.unlock();
        self.stream_mutex.lock();
        defer self.stream_mutex.unlock();
        const s = self.stream orelse return null;
        if (!isSocketAlive(s.handle)) return null;
        return self.stream_generation;
    }

    fn sendAndReceive(self: *HelperConnection, request_json: []const u8, timeout_secs: u32, abort: ?AbortCheck, abort_ctx: ?*anyopaque, deadline_ns: u64, expected_generation: ?u32) ![]u8 {
        // The call may have been cancelled or the deadline may have expired
        // before the connection attempt: fail without connecting, so no
        // socket is opened for input that will not be sent.
        if (shouldAbort(abort, abort_ctx, deadline_ns)) return error.CallCancelled;

        const stream = if (expected_generation) |expected| blk: {
            self.stream_mutex.lock();
            defer self.stream_mutex.unlock();
            if (self.stream_generation != expected) return error.StaleHelperGeneration;
            const s = self.stream orelse return error.StaleHelperGeneration;
            if (!isSocketAlive(s.handle)) return error.StaleHelperGeneration;
            break :blk s;
        } else try self.ensureConnected(abort, abort_ctx, deadline_ns);

        // Recheck after acquisition (connect/auth can consume the budget)
        // before writing the request: expiry here is pre-send, not ambiguous.
        if (shouldAbort(abort, abort_ctx, deadline_ns)) return error.CallCancelled;

        if (deadline_ns != 0) {
            if (shouldAbort(abort, abort_ctx, deadline_ns)) return error.CallCancelled;
            var wrote_any = false;
            writeAllDeadline(stream, request_json, abort, abort_ctx, deadline_ns, &wrote_any) catch |err| {
                if (err == error.AmbiguousSend) self.disconnect();
                return err;
            };
            writeAllDeadline(stream, "\n", abort, abort_ctx, deadline_ns, &wrote_any) catch |err| {
                if (err == error.AmbiguousSend) self.disconnect();
                return err;
            };
        } else {
            stream.writeAll(request_json) catch {
                self.disconnect();
                // The bytes may have reached the agent before the socket died.
                return error.AmbiguousSend;
            };
            stream.writeAll("\n") catch {
                self.disconnect();
                return error.AmbiguousSend;
            };
        }

        const write_time = monotonic.nowNs();
        var read_deadline_ns = write_time + @as(u64, effectiveReadTimeoutSecs(timeout_secs)) * std.time.ns_per_s;
        if (deadline_ns != 0 and deadline_ns < read_deadline_ns) read_deadline_ns = deadline_ns;
        return self.readResponse(stream, read_deadline_ns);
    }
};

/// Default SO_RCVTIMEO applied when a call does not request a custom one.
pub const DEFAULT_READ_TIMEOUT_SECS: u32 = 30;

/// Effective SO_RCVTIMEO for a request: the caller's override when set,
/// otherwise the default. Applied per request so a pooled socket never
/// keeps a previous call's timeout.
pub fn effectiveReadTimeoutSecs(requested_secs: u32) u32 {
    return if (requested_secs > 0) requested_secs else DEFAULT_READ_TIMEOUT_SECS;
}

/// Legacy connect-per-request call (convenience wrapper).
/// Creates a temporary connection, sends one request, returns the response.
pub fn call(allocator: std.mem.Allocator, host: []const u8, port: u16, password: ?[]const u8, request_json: []const u8) ![]u8 {
    var conn = try HelperConnection.init(allocator, host, port, password);
    defer conn.deinit();
    return conn.call(request_json);
}

/// Legacy connect-per-request call with custom timeout.
pub fn callWithTimeout(allocator: std.mem.Allocator, host: []const u8, port: u16, password: ?[]const u8, request_json: []const u8, timeout_secs: u32) ![]u8 {
    var conn = try HelperConnection.init(allocator, host, port, password);
    defer conn.deinit();
    return conn.callWithTimeout(request_json, timeout_secs);
}

const FakeAgent = struct {
    server: std.net.Server,
    second_request: [64]u8 = undefined,
    second_len: usize = 0,

    fn readLine(stream: std.net.Stream, out: []u8) !usize {
        var n: usize = 0;
        while (n < out.len) {
            var b: [1]u8 = undefined;
            if (try stream.read(&b) == 0) return error.EndOfStream;
            if (b[0] == '\n') return n;
            out[n] = b[0];
            n += 1;
        }
        return error.LineTooLong;
    }

    /// First connection: one oversized reply. Second: echo which request arrived.
    fn run(self: *FakeAgent) !void {
        var buf: [256]u8 = undefined;
        const c1 = try self.server.accept();
        defer c1.stream.close();
        _ = try readLine(c1.stream, &buf);
        try c1.stream.writeAll("[" ++ "\"x\"," ** 40 ++ "0]\n");

        const c2 = try self.server.accept();
        defer c2.stream.close();
        self.second_len = try readLine(c2.stream, &self.second_request);
        try c2.stream.writeAll("{\"ok\":1}\n");
    }
};

test "oversized helper response fails the call and never desyncs the next one" {
    const allocator = std.testing.allocator;
    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = FakeAgent{ .server = try addr.listen(.{ .reuse_address = true }) };
    defer agent.server.deinit();
    const t = try std.Thread.spawn(.{}, FakeAgent.run, .{&agent});

    var conn = try HelperConnection.init(allocator, "127.0.0.1", agent.server.listen_address.getPort(), null);
    defer conn.deinit();
    conn.max_response = 64;

    const first = conn.call("{\"command\":\"first\"}");
    if (first) |resp| {
        allocator.free(resp);
    } else |_| {}
    const stream_after_first = conn.stream;

    const second = conn.call("{\"command\":\"second\"}");

    // Join the agent before asserting: a failing expectation must not leak
    // the agent thread.
    t.join();

    try std.testing.expectError(error.ResponseTooLarge, first);
    try std.testing.expect(stream_after_first == null);
    const resp = try second;
    defer allocator.free(resp);
    try std.testing.expectEqualStrings("{\"ok\":1}", resp);
    // The oversized call was not retried: the second connection saw only the second request.
    try std.testing.expectEqualStrings("{\"command\":\"second\"}", agent.second_request[0..agent.second_len]);
}

const HalfReplyAgent = struct {
    server: std.net.Server,
    replayed: bool = false,

    /// Accepts one connection, reads one request, writes a partial reply and
    /// hangs up (EOF mid-line). Then watches the listener for up to 2s: a
    /// second connection means the client replayed the command (a bug).
    fn run(self: *HalfReplyAgent) !void {
        var buf: [256]u8 = undefined;
        const c1 = try self.server.accept();
        _ = try FakeAgent.readLine(c1.stream, &buf);
        try c1.stream.writeAll("{\"partial\":");
        // Deliver the EOF now, before the observation window opens: the
        // client must handle the incomplete reply (and any replay it
        // triggers) while the window is still open.
        c1.stream.close();

        const kq = try std.posix.kqueue();
        defer std.posix.close(kq);
        const ke = std.posix.Kevent{
            .ident = @intCast(self.server.stream.handle),
            .filter = std.c.EVFILT.READ,
            .flags = std.c.EV.ADD | std.c.EV.ONESHOT,
            .fflags = 0,
            .data = 0,
            .udata = 0,
        };
        var events: [1]std.posix.Kevent = undefined;
        const ts = std.posix.timespec{ .sec = 2, .nsec = 0 };
        const n = try std.posix.kevent(kq, &[_]std.posix.Kevent{ke}, &events, &ts);
        if (n > 0) {
            self.replayed = true;
            const c2 = try self.server.accept();
            defer c2.stream.close();
            var buf2: [256]u8 = undefined;
            _ = FakeAgent.readLine(c2.stream, &buf2) catch {};
            try c2.stream.writeAll("{\"ok\":1}\n");
        }
    }
};

test "a delivered request with an incomplete reply is never replayed" {
    const allocator = std.testing.allocator;
    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = HalfReplyAgent{ .server = try addr.listen(.{ .reuse_address = true }) };
    defer agent.server.deinit();
    const t = try std.Thread.spawn(.{}, HalfReplyAgent.run, .{&agent});

    var conn = try HelperConnection.init(allocator, "127.0.0.1", agent.server.listen_address.getPort(), null);
    defer conn.deinit();

    // Join the agent before asserting: a failing expectation must not leak
    // the agent thread.
    const result = conn.call("{\"command\":\"once\"}");
    if (result) |resp| {
        allocator.free(resp);
    } else |_| {}
    t.join();
    try std.testing.expectError(error.AmbiguousReply, result);
    // No replay: the listener never saw a second connection.
    try std.testing.expect(!agent.replayed);
}

test "helper write backpressure respects the absolute deadline" {
    const allocator = std.testing.allocator;
    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(.{});
    defer listener.deinit();

    var stop = std.atomic.Value(bool).init(false);
    var accepted = std.atomic.Value(bool).init(false);
    const HoldAgent = struct {
        fn run(server: *std.net.Server, stop_flag: *std.atomic.Value(bool), accepted_flag: *std.atomic.Value(bool)) void {
            var conn: ?std.net.Stream = null;
            while (!stop_flag.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = server.stream.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch return;
                if (rc == 0) continue;
                const c = server.accept() catch return;
                conn = c.stream;
                accepted_flag.store(true, .release);
                break;
            }
            const s = conn orelse return;
            defer s.close();
            while (!stop_flag.load(.acquire)) std.Thread.sleep(5 * std.time.ns_per_ms);
        }
    };
    const agent = try std.Thread.spawn(.{}, HoldAgent.run, .{ &listener, &stop, &accepted });
    defer {
        stop.store(true, .release);
        agent.join();
    }

    var conn = try HelperConnection.init(allocator, "127.0.0.1", listener.listen_address.getPort(), null);
    defer conn.deinit();
    const payload = try allocator.alloc(u8, 16 * 1024 * 1024);
    defer allocator.free(payload);
    @memset(payload, 'x');
    const started = monotonic.nowNs();
    const deadline = started + 200 * std.time.ns_per_ms;
    const result = conn.callAbortWithDeadline(payload, 0, null, null, deadline);
    const elapsed_ms = (monotonic.nowNs() - started) / std.time.ns_per_ms;
    try std.testing.expectError(error.AmbiguousSend, result);
    try std.testing.expect(elapsed_ms < 1000);
}

const HelperReadyHook = struct {
    var block_call: u32 = 0;
    var calls: u32 = 0;
    var entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
    var release: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

    fn reset(block_at: u32) void {
        block_call = block_at;
        calls = 0;
        entered.store(false, .release);
        release.store(false, .release);
    }

    fn hook(fd: std.posix.fd_t, events: i16, deadline_ns: u64) io_deadline.WaitError!void {
        calls += 1;
        if (calls == block_call) {
            entered.store(true, .release);
            while (!release.load(.acquire)) std.Thread.sleep(1 * std.time.ns_per_ms);
            return;
        }
        const saved = io_deadline.test_wait_hook;
        io_deadline.test_wait_hook = null;
        defer io_deadline.test_wait_hook = saved;
        return io_deadline.waitReady(fd, events, deadline_ns);
    }
};

const ReadBytesAgent = struct {
    listener: std.net.Server,
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    closed: bool = false,
    received: [2048]u8 = undefined,
    received_len: usize = 0,
    saw_newline: bool = false,

    fn start(self: *ReadBytesAgent) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn close(self: *ReadBytesAgent) void {
        if (self.closed) return;
        self.closed = true;
        self.stop.store(true, .release);
        if (self.thread) |t| t.join();
        self.thread = null;
        self.listener.deinit();
    }

    fn run(self: *ReadBytesAgent) void {
        var conn: ?std.net.Stream = null;
        while (!self.stop.load(.acquire)) {
            var pfd = [_]std.posix.pollfd{.{
                .fd = self.listener.stream.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const rc = std.posix.poll(&pfd, 20) catch return;
            if (rc == 0) continue;
            const accepted = self.listener.accept() catch return;
            conn = accepted.stream;
            break;
        }
        const s = conn orelse return;
        defer s.close();
        while (!self.stop.load(.acquire) and self.received_len < self.received.len) {
            var pfd = [_]std.posix.pollfd{.{
                .fd = s.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const rc = std.posix.poll(&pfd, 20) catch break;
            if (rc == 0) continue;
            const n = s.read(self.received[self.received_len..]) catch break;
            if (n == 0) break;
            self.received_len += n;
            if (std.mem.indexOfScalar(u8, self.received[0..self.received_len], '\n') != null) self.saw_newline = true;
        }
    }
};

const HelperCallWorker = struct {
    var result_outcome: u8 = 0; // 1 cancelled, 2 ambiguous, 3 other

    fn run(conn: *HelperConnection, request: []const u8, deadline_ns: u64, out: *std.atomic.Value(u8), done: *std.atomic.Value(bool)) void {
        const r = conn.callAbortWithDeadline(request, 30, null, null, deadline_ns);
        const outcome: u8 = if (r) |resp| blk: {
            conn.allocator.free(resp);
            break :blk 3;
        } else |err| switch (err) {
            error.CallCancelled => 1,
            error.AmbiguousSend => 2,
            else => 3,
        };
        out.store(outcome, .release);
        done.store(true, .release);
    }
};

test "helper readiness across expiry blocks first byte pre-send" {
    const allocator = std.testing.allocator;
    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = ReadBytesAgent{ .listener = try addr.listen(.{}) };
    defer agent.close();
    try agent.start();

    var conn = try HelperConnection.init(allocator, "127.0.0.1", agent.listener.listen_address.getPort(), null);
    defer conn.deinit();

    io_deadline.test_wait_hook = HelperReadyHook.hook;
    defer io_deadline.test_wait_hook = null;
    // Call 1 is connect writability; call 2 is the request's first-byte write.
    HelperReadyHook.reset(2);

    var outcome = std.atomic.Value(u8).init(0);
    var done = std.atomic.Value(bool).init(false);
    const deadline = monotonic.nowNs() + 80 * std.time.ns_per_ms;
    const worker = try std.Thread.spawn(.{}, HelperCallWorker.run, .{ &conn, "{\"command\":\"first\"}", deadline, &outcome, &done });
    var joined = false;
    defer {
        HelperReadyHook.release.store(true, .release);
        if (!joined) worker.join();
    }
    var waited: usize = 0;
    while (!HelperReadyHook.entered.load(.acquire) and waited < 500) : (waited += 1) {
        std.Thread.sleep(1 * std.time.ns_per_ms);
    }
    try std.testing.expect(HelperReadyHook.entered.load(.acquire));
    while (monotonic.nowNs() < deadline) std.Thread.sleep(1 * std.time.ns_per_ms);
    HelperReadyHook.release.store(true, .release);
    worker.join();
    joined = true;
    try std.testing.expect(done.load(.acquire));
    try std.testing.expectEqual(@as(u8, 1), outcome.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), HelperReadyHook.calls);

    conn.deinit();
    agent.close();
    try std.testing.expectEqual(@as(usize, 0), agent.received_len);
}

test "helper readiness across expiry blocks delimiter after body sent" {
    const allocator = std.testing.allocator;
    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = ReadBytesAgent{ .listener = try addr.listen(.{}) };
    defer agent.close();
    try agent.start();

    var conn = try HelperConnection.init(allocator, "127.0.0.1", agent.listener.listen_address.getPort(), null);
    defer conn.deinit();

    io_deadline.test_wait_hook = HelperReadyHook.hook;
    defer io_deadline.test_wait_hook = null;
    // Call 1 connect, call 2 body, call 3 delimiter.
    HelperReadyHook.reset(3);

    const request = "{\"command\":\"second\"}";
    var outcome = std.atomic.Value(u8).init(0);
    var done = std.atomic.Value(bool).init(false);
    const deadline = monotonic.nowNs() + 80 * std.time.ns_per_ms;
    const worker = try std.Thread.spawn(.{}, HelperCallWorker.run, .{ &conn, request, deadline, &outcome, &done });
    var joined = false;
    defer {
        HelperReadyHook.release.store(true, .release);
        if (!joined) worker.join();
    }
    var waited: usize = 0;
    while (!HelperReadyHook.entered.load(.acquire) and waited < 500) : (waited += 1) {
        std.Thread.sleep(1 * std.time.ns_per_ms);
    }
    try std.testing.expect(HelperReadyHook.entered.load(.acquire));
    while (monotonic.nowNs() < deadline) std.Thread.sleep(1 * std.time.ns_per_ms);
    HelperReadyHook.release.store(true, .release);
    worker.join();
    joined = true;
    try std.testing.expect(done.load(.acquire));
    try std.testing.expectEqual(@as(u8, 2), outcome.load(.acquire));
    try std.testing.expectEqual(@as(u32, 3), HelperReadyHook.calls);

    conn.deinit();
    agent.close();
    try std.testing.expectEqualStrings(request, agent.received[0..agent.received_len]);
    try std.testing.expect(!agent.saw_newline);
}

test "mux session dispatches concurrent requests and matches out-of-order responses" {
    const allocator = std.testing.allocator;
    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(.{ .reuse_address = true });
    defer listener.deinit();

    var stop = std.atomic.Value(bool).init(false);
    const MuxAgent = struct {
        listener: std.net.Server,
        stop: *std.atomic.Value(bool),
        accepted: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        lines: [2][512]u8 = .{ [_]u8{0} ** 512, [_]u8{0} ** 512 },
        lens: [2]usize = .{ 0, 0 },

        fn extractId(line: []const u8) ?u64 {
            const marker = "\"id\":";
            const pos = std.mem.indexOf(u8, line, marker) orelse return null;
            var i = pos + marker.len;
            const start = i;
            var id: u64 = 0;
            while (i < line.len and line[i] >= '0' and line[i] <= '9') : (i += 1) {
                id = id * 10 + @as(u64, line[i] - '0');
            }
            if (i == start or i >= line.len or line[i] != ',') return null;
            return id;
        }

        fn extractCommand(line: []const u8) ?[]const u8 {
            const marker = "\"command\":\"";
            const pos = std.mem.indexOf(u8, line, marker) orelse return null;
            const start = pos + marker.len;
            const end = std.mem.indexOfScalarPos(u8, line, start, '"') orelse return null;
            return line[start..end];
        }

        fn run(self: *@This()) void {
            var accepted: ?std.net.Stream = null;
            while (!self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = self.listener.stream.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch return;
                if (rc == 0) continue;
                const conn = self.listener.accept() catch return;
                accepted = conn.stream;
                self.accepted.store(true, .release);
                break;
            }
            const s = accepted orelse return;
            defer s.close();
            var buf: [2048]u8 = undefined;
            var plen: usize = 0;
            var count: usize = 0;
            while (!self.stop.load(.acquire) and count < 2) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = s.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch break;
                if (rc == 0) continue;
                const n = s.read(buf[plen..]) catch break;
                if (n == 0) break;
                plen += n;
                var start: usize = 0;
                var i: usize = 0;
                while (i < plen) : (i += 1) {
                    if (buf[i] != '\n') continue;
                    const line = buf[start..i];
                    if (count < 2 and line.len <= self.lines[0].len) {
                        @memcpy(self.lines[count][0..line.len], line);
                        self.lens[count] = line.len;
                        count += 1;
                    }
                    start = i + 1;
                }
                if (start > 0) {
                    std.mem.copyForwards(u8, buf[0 .. plen - start], buf[start..plen]);
                    plen -= start;
                }
            }
            if (count == 2) {
                // Reply in reverse receive order.
                var reply_a: [256]u8 = undefined;
                var reply_b: [256]u8 = undefined;
                const line1 = self.lines[1][0..self.lens[1]];
                const line0 = self.lines[0][0..self.lens[0]];
                if (extractId(line1)) |id1| {
                    if (extractCommand(line1)) |cmd1| {
                        const out = std.fmt.bufPrint(&reply_a, "{{\"id\":{d},\"status\":\"ok\",\"data\":{{\"which\":\"{s}\"}}}}\n", .{ id1, cmd1 }) catch return;
                        s.writeAll(out) catch return;
                    }
                }
                if (extractId(line0)) |id0| {
                    if (extractCommand(line0)) |cmd0| {
                        const out = std.fmt.bufPrint(&reply_b, "{{\"id\":{d},\"status\":\"ok\",\"data\":{{\"which\":\"{s}\"}}}}\n", .{ id0, cmd0 }) catch return;
                        s.writeAll(out) catch return;
                    }
                }
            }
            while (!self.stop.load(.acquire)) std.Thread.sleep(5 * std.time.ns_per_ms);
        }
    };
    var agent = MuxAgent{ .listener = listener, .stop = &stop };
    const agent_thread = try std.Thread.spawn(.{}, MuxAgent.run, .{&agent});
    defer {
        stop.store(true, .release);
        agent_thread.join();
    }

    var conn = try HelperConnection.init(allocator, "127.0.0.1", listener.listen_address.getPort(), null);
    defer conn.deinit();
    _ = try conn.ensureConnected(null, null, 0);
    const generation = conn.liveStreamGeneration() orelse return error.TestUnexpectedResult;
    try conn.enableMux(generation);

    const CallCtx = struct {
        conn: *HelperConnection,
        request: []const u8,
        response: ?[]u8 = null,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            const deadline = monotonic.nowNs() + 5 * std.time.ns_per_s;
            if (self.conn.callAbortWithDeadline(self.request, 5, null, null, deadline)) |resp| {
                self.response = resp;
            } else |err| {
                self.err = err;
            }
        }
    };
    var first = CallCtx{ .conn = &conn, .request = "{\"command\":\"one\"}" };
    var second = CallCtx{ .conn = &conn, .request = "{\"command\":\"two\"}" };
    const t1 = try std.Thread.spawn(.{}, CallCtx.run, .{&first});
    const t2 = try std.Thread.spawn(.{}, CallCtx.run, .{&second});
    t1.join();
    t2.join();

    try std.testing.expect(first.err == null);
    try std.testing.expect(second.err == null);
    const resp1 = first.response orelse return error.TestUnexpectedResult;
    defer allocator.free(resp1);
    const resp2 = second.response orelse return error.TestUnexpectedResult;
    defer allocator.free(resp2);
    try std.testing.expectEqualStrings("{\"status\":\"ok\",\"data\":{\"which\":\"one\"}}", resp1);
    try std.testing.expectEqualStrings("{\"status\":\"ok\",\"data\":{\"which\":\"two\"}}", resp2);
    try std.testing.expect(agent.accepted.load(.acquire));
    const id1 = MuxAgent.extractId(agent.lines[0][0..agent.lens[0]]) orelse return error.TestUnexpectedResult;
    const id2 = MuxAgent.extractId(agent.lines[1][0..agent.lens[1]]) orelse return error.TestUnexpectedResult;
    try std.testing.expect(id1 > 0 and id2 > 0 and id1 != id2);
}

fn testMuxLineId(line: []const u8) ?u64 {
    const parsed = muxLineId(line) orelse return null;
    return parsed.id;
}

fn testMuxCommand(line: []const u8) ?[]const u8 {
    const marker = "\"command\":\"";
    const pos = std.mem.indexOf(u8, line, marker) orelse return null;
    const start = pos + marker.len;
    const end = std.mem.indexOfScalarPos(u8, line, start, '"') orelse return null;
    return line[start..end];
}

test "mux rejects malformed echoed ids and duplicate id fields" {
    const allocator = std.testing.allocator;
    try std.testing.expect(muxLineId("{\"id\":01,\"status\":\"ok\"}") == null);
    try std.testing.expect(muxLineId("{\"id\":0,\"status\":\"ok\"}") == null);
    try std.testing.expect(muxLineId("{\"id\":-1,\"status\":\"ok\"}") == null);
    try std.testing.expect(muxLineId("{\"id\":2147483648,\"status\":\"ok\"}") == null);
    try std.testing.expect(muxLineId("{\"id\":1,\"status\":\"ok\"}") != null);

    try std.testing.expect(muxEnvelopeValid(allocator, "{\"id\":1,\"status\":\"ok\"}", 1));
    try std.testing.expect(!muxEnvelopeValid(allocator, "{\"id\":1,\"id\":1,\"status\":\"ok\"}", 1));
    try std.testing.expect(!muxEnvelopeValid(allocator, "{\"id\":1,\"status\":\"ok\",\"\\u0069d\":1}", 1));
    try std.testing.expect(!muxEnvelopeValid(allocator, "{\"id\":2,\"status\":\"ok\"}", 1));
    try std.testing.expect(!muxEnvelopeValid(allocator, "{\"id\":1,\"status\":42}", 1));
    try std.testing.expect(!muxEnvelopeValid(allocator, "{\"id\":1}", 1));
    try std.testing.expect(!muxEnvelopeValid(allocator, "{\"id\":1,\"status\":\"ok\"", 1));
}

const MuxCancelCtx = struct {
    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn abort(ctx: ?*anyopaque) bool {
        const self: *MuxCancelCtx = @ptrCast(@alignCast(ctx.?));
        return self.cancelled.load(.acquire);
    }
};

const MuxWriteCancelHook = struct {
    var conn: ?*HelperConnection = null;
    var cancel: ?*MuxCancelCtx = null;
    var waits: u32 = 0;
    var armed: bool = false;
    var fired: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

    fn reset() void {
        conn = null;
        cancel = null;
        waits = 0;
        armed = false;
        fired.store(false, .release);
    }

    fn hook(fd: std.posix.fd_t, events: i16, deadline_ns: u64) io_deadline.WaitError!void {
        if (armed) {
            waits += 1;
            if (waits == 2) {
                if (conn) |c| {
                    if (cancel) |ctx| {
                        ctx.cancelled.store(true, .release);
                        c.shutdownForCall(@ptrCast(ctx));
                    }
                }
                fired.store(true, .release);
            }
        }
        const saved = io_deadline.test_wait_hook;
        io_deadline.test_wait_hook = null;
        defer io_deadline.test_wait_hook = saved;
        return io_deadline.waitReady(fd, events, deadline_ns);
    }
};

test "mux mid-write cancellation preserves framing and other pending requests" {
    const allocator = std.testing.allocator;
    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(.{ .reuse_address = true });
    defer listener.deinit();

    var stop = std.atomic.Value(bool).init(false);
    const Agent = struct {
        listener: std.net.Server,
        stop: *std.atomic.Value(bool),
        accepted: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        got_a: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        lines: [3][512]u8 = .{ [_]u8{0} ** 512, [_]u8{0} ** 512, [_]u8{0} ** 512 },
        lens: [3]usize = .{ 0, 0, 0 },

        fn reply(stream: std.net.Stream, id: u64, payload: []const u8) void {
            var out: [256]u8 = undefined;
            const line = std.fmt.bufPrint(&out, "{{\"id\":{d},{s}\n", .{ id, payload[1..] }) catch return;
            stream.writeAll(line) catch {};
        }

        fn run(self: *@This()) void {
            var accepted_stream: ?std.net.Stream = null;
            while (!self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = self.listener.stream.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch return;
                if (rc == 0) continue;
                const conn = self.listener.accept() catch return;
                accepted_stream = conn.stream;
                _ = self.accepted.fetchAdd(1, .acq_rel);
                break;
            }
            const s = accepted_stream orelse return;
            defer s.close();
            var buf: [2048]u8 = undefined;
            var plen: usize = 0;
            var count: usize = 0;
            while (!self.stop.load(.acquire) and count < 3) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = s.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch break;
                if (rc == 0) continue;
                const n = s.read(buf[plen..]) catch break;
                if (n == 0) break;
                plen += n;
                var start: usize = 0;
                var i: usize = 0;
                while (i < plen) : (i += 1) {
                    if (buf[i] != '\n') continue;
                    const line = buf[start..i];
                    if (count < 3 and line.len <= self.lines[0].len) {
                        @memcpy(self.lines[count][0..line.len], line);
                        self.lens[count] = line.len;
                        count += 1;
                        if (count == 1) self.got_a.store(true, .release);
                        if (count == 2) {
                            const line2 = self.lines[1][0..self.lens[1]];
                            if (testMuxLineId(line2)) |id2|
                                reply(s, id2, "{\"status\":\"ok\",\"data\":{\"which\":\"late_b\"}}");
                        } else if (count == 3) {
                            const line1 = self.lines[0][0..self.lens[0]];
                            const line3 = self.lines[2][0..self.lens[2]];
                            if (testMuxLineId(line1)) |id1|
                                reply(s, id1, "{\"status\":\"ok\",\"data\":{\"which\":\"a\"}}");
                            if (testMuxLineId(line3)) |id3|
                                reply(s, id3, "{\"status\":\"ok\",\"data\":{\"which\":\"third\"}}");
                        }
                    }
                    start = i + 1;
                }
                if (start > 0) {
                    std.mem.copyForwards(u8, buf[0 .. plen - start], buf[start..plen]);
                    plen -= start;
                }
            }
            while (!self.stop.load(.acquire)) std.Thread.sleep(5 * std.time.ns_per_ms);
        }
    };
    var agent = Agent{ .listener = listener, .stop = &stop };
    const agent_thread = try std.Thread.spawn(.{}, Agent.run, .{&agent});
    defer {
        stop.store(true, .release);
        agent_thread.join();
    }

    var conn = try HelperConnection.init(allocator, "127.0.0.1", listener.listen_address.getPort(), null);
    defer conn.deinit();
    _ = try conn.ensureConnected(null, null, 0);
    const generation = conn.liveStreamGeneration() orelse return error.TestUnexpectedResult;
    try conn.enableMux(generation);

    const HoldCtx = struct {
        conn: *HelperConnection,
        response: ?[]u8 = null,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            const deadline = monotonic.nowNs() + 5 * std.time.ns_per_s;
            if (self.conn.callAbortWithDeadline("{\"command\":\"hold_a\"}", 5, null, null, deadline)) |resp| {
                self.response = resp;
            } else |err| {
                self.err = err;
            }
        }
    };
    var held = HoldCtx{ .conn = &conn };
    const held_thread = try std.Thread.spawn(.{}, HoldCtx.run, .{&held});
    var held_joined = false;
    defer if (!held_joined) held_thread.join();

    const wait_deadline = monotonic.nowNs() + 2 * std.time.ns_per_s;
    while (!agent.got_a.load(.acquire) and monotonic.nowNs() < wait_deadline) {
        std.Thread.sleep(2 * std.time.ns_per_ms);
    }
    try std.testing.expect(agent.got_a.load(.acquire));

    var cancel_ctx = MuxCancelCtx{};
    MuxWriteCancelHook.reset();
    MuxWriteCancelHook.conn = &conn;
    MuxWriteCancelHook.cancel = &cancel_ctx;
    MuxWriteCancelHook.armed = true;
    io_deadline.test_wait_hook = MuxWriteCancelHook.hook;
    defer {
        io_deadline.test_wait_hook = null;
        MuxWriteCancelHook.reset();
    }

    const cancelled = conn.callAbortWithDeadline(
        "{\"command\":\"cancel_b\"}",
        5,
        MuxCancelCtx.abort,
        @ptrCast(&cancel_ctx),
        monotonic.nowNs() + 5 * std.time.ns_per_s,
    );
    io_deadline.test_wait_hook = null;
    MuxWriteCancelHook.armed = false;
    try std.testing.expect(MuxWriteCancelHook.fired.load(.acquire));
    try std.testing.expectError(error.AmbiguousReply, cancelled);

    const third = try conn.callAbortWithDeadline(
        "{\"command\":\"third\"}",
        5,
        null,
        null,
        monotonic.nowNs() + 5 * std.time.ns_per_s,
    );
    defer allocator.free(third);
    try std.testing.expectEqualStrings("{\"status\":\"ok\",\"data\":{\"which\":\"third\"}}", third);

    held_thread.join();
    held_joined = true;
    try std.testing.expect(held.err == null);
    const held_resp = held.response orelse return error.TestUnexpectedResult;
    defer allocator.free(held_resp);
    try std.testing.expectEqualStrings("{\"status\":\"ok\",\"data\":{\"which\":\"a\"}}", held_resp);

    try std.testing.expectEqual(@as(u32, 1), agent.accepted.load(.acquire));
    const line_a = agent.lines[0][0..agent.lens[0]];
    const line_b = agent.lines[1][0..agent.lens[1]];
    const line_c = agent.lines[2][0..agent.lens[2]];
    try std.testing.expect(std.mem.indexOf(u8, line_a, "\"command\":\"hold_a\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, line_b, "\"command\":\"cancel_b\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, line_c, "\"command\":\"third\"") != null);
    const id_a = testMuxLineId(line_a) orelse return error.TestUnexpectedResult;
    const id_b = testMuxLineId(line_b) orelse return error.TestUnexpectedResult;
    const id_c = testMuxLineId(line_c) orelse return error.TestUnexpectedResult;
    try std.testing.expect(id_a > 0 and id_b > 0 and id_c > 0);
    try std.testing.expect(id_a != id_b and id_a != id_c and id_b != id_c);
}

const MuxFirstByteHook = struct {
    var armed: bool = false;
    var entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
    var release: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

    fn reset() void {
        armed = false;
        entered.store(false, .release);
        release.store(false, .release);
    }

    fn hook(fd: std.posix.fd_t, events: i16, deadline_ns: u64) io_deadline.WaitError!void {
        if (armed) {
            armed = false;
            entered.store(true, .release);
            while (!release.load(.acquire)) std.Thread.sleep(1 * std.time.ns_per_ms);
        }
        const saved = io_deadline.test_wait_hook;
        io_deadline.test_wait_hook = null;
        defer io_deadline.test_wait_hook = saved;
        return io_deadline.waitReady(fd, events, deadline_ns);
    }
};

test "mux cancellation before first-byte readiness sends nothing" {
    const allocator = std.testing.allocator;
    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(.{ .reuse_address = true });
    defer listener.deinit();

    var stop = std.atomic.Value(bool).init(false);
    const Agent = struct {
        listener: std.net.Server,
        stop: *std.atomic.Value(bool),
        accepted: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        first_recorded: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        first_len: usize = 0,
        first_buf: [128]u8 = undefined,

        fn reply(stream: std.net.Stream, id: u64, command: []const u8) void {
            var payload_buf: [128]u8 = undefined;
            const payload = std.fmt.bufPrint(&payload_buf, "{{\"status\":\"ok\",\"data\":{{\"which\":\"{s}\"}}}}", .{command}) catch return;
            var out_buf: [256]u8 = undefined;
            const out = std.fmt.bufPrint(&out_buf, "{{\"id\":{d},{s}\n", .{ id, payload[1..] }) catch return;
            stream.writeAll(out) catch {};
        }

        fn run(self: *@This()) void {
            var accepted_stream: ?std.net.Stream = null;
            while (!self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = self.listener.stream.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch return;
                if (rc == 0) continue;
                const conn = self.listener.accept() catch return;
                accepted_stream = conn.stream;
                _ = self.accepted.fetchAdd(1, .acq_rel);
                break;
            }
            const s = accepted_stream orelse return;
            defer s.close();
            var buf: [1024]u8 = undefined;
            var plen: usize = 0;
            while (!self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = s.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch break;
                if (rc == 0) continue;
                const n = s.read(buf[plen..]) catch break;
                if (n == 0) break;
                plen += n;
                var start: usize = 0;
                var i: usize = 0;
                while (i < plen) : (i += 1) {
                    if (buf[i] != '\n') continue;
                    const line = buf[start..i];
                    if (!self.first_recorded.load(.acquire)) {
                        const copy_len = @min(line.len, self.first_buf.len);
                        @memcpy(self.first_buf[0..copy_len], line[0..copy_len]);
                        self.first_len = copy_len;
                        self.first_recorded.store(true, .release);
                    }
                    if (testMuxLineId(line)) |id| {
                        if (testMuxCommand(line)) |cmd| reply(s, id, cmd);
                    }
                    start = i + 1;
                }
                if (start > 0) {
                    std.mem.copyForwards(u8, buf[0 .. plen - start], buf[start..plen]);
                    plen -= start;
                }
            }
            while (!self.stop.load(.acquire)) std.Thread.sleep(5 * std.time.ns_per_ms);
        }
    };
    var agent = Agent{ .listener = listener, .stop = &stop };
    const agent_thread = try std.Thread.spawn(.{}, Agent.run, .{&agent});
    defer {
        stop.store(true, .release);
        agent_thread.join();
    }

    var conn = try HelperConnection.init(allocator, "127.0.0.1", listener.listen_address.getPort(), null);
    defer conn.deinit();
    _ = try conn.ensureConnected(null, null, 0);
    const generation = conn.liveStreamGeneration() orelse return error.TestUnexpectedResult;
    try conn.enableMux(generation);

    var cancel_ctx = MuxCancelCtx{};
    MuxFirstByteHook.reset();
    MuxFirstByteHook.armed = true;
    io_deadline.test_wait_hook = MuxFirstByteHook.hook;
    defer {
        MuxFirstByteHook.release.store(true, .release);
        io_deadline.test_wait_hook = null;
        MuxFirstByteHook.reset();
    }

    const CancelCtx = struct {
        conn: *HelperConnection,
        cancel: *MuxCancelCtx,
        response: ?[]u8 = null,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            const deadline = monotonic.nowNs() + 5 * std.time.ns_per_s;
            if (self.conn.callAbortWithDeadline("{\"command\":\"cancel_first\"}", 5, MuxCancelCtx.abort, @ptrCast(self.cancel), deadline)) |resp| {
                self.response = resp;
            } else |err| {
                self.err = err;
            }
        }
    };
    var cancelled = CancelCtx{ .conn = &conn, .cancel = &cancel_ctx };
    const cancelled_thread = try std.Thread.spawn(.{}, CancelCtx.run, .{&cancelled});
    var cancelled_joined = false;
    defer {
        MuxFirstByteHook.release.store(true, .release);
        if (!cancelled_joined) cancelled_thread.join();
    }

    const wait_deadline = monotonic.nowNs() + 2 * std.time.ns_per_s;
    while (!MuxFirstByteHook.entered.load(.acquire) and monotonic.nowNs() < wait_deadline) {
        std.Thread.sleep(1 * std.time.ns_per_ms);
    }
    const hook_entered = MuxFirstByteHook.entered.load(.acquire);
    if (hook_entered) {
        cancel_ctx.cancelled.store(true, .release);
        conn.shutdownForCall(@ptrCast(&cancel_ctx));
    }
    cancel_ctx.cancelled.store(true, .release);
    MuxFirstByteHook.release.store(true, .release);
    cancelled_thread.join();
    cancelled_joined = true;
    io_deadline.test_wait_hook = null;
    MuxFirstByteHook.armed = false;

    try std.testing.expect(hook_entered);
    try std.testing.expect(cancelled.response == null);
    try std.testing.expect(cancelled.err != null and cancelled.err.? == error.CallCancelled);

    const after = try conn.callAbortWithDeadline(
        "{\"command\":\"after\"}",
        5,
        null,
        null,
        monotonic.nowNs() + 5 * std.time.ns_per_s,
    );
    defer allocator.free(after);
    try std.testing.expectEqualStrings("{\"status\":\"ok\",\"data\":{\"which\":\"after\"}}", after);
    try std.testing.expect(agent.first_recorded.load(.acquire));
    const first_line = agent.first_buf[0..agent.first_len];
    const first_cmd = testMuxCommand(first_line) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("after", first_cmd);
    const first_id = testMuxLineId(first_line) orelse return error.TestUnexpectedResult;
    try std.testing.expect(first_id > 0);
    try std.testing.expectEqual(@as(u32, 1), agent.accepted.load(.acquire));
}

fn testMuxPaddedResponse(out: []u8) []const u8 {
    const prefix = "{\"status\":\"ok\",\"data\":{\"text\":\"";
    const suffix = "\"}}";
    var pos: usize = 0;
    @memcpy(out[pos .. pos + prefix.len], prefix);
    pos += prefix.len;
    const pad_end = out.len - suffix.len;
    @memset(out[pos..pad_end], 'a');
    @memcpy(out[pad_end..], suffix);
    return out;
}

test "mux response cap is consistent across fragmented CRLF replies" {
    const allocator = std.testing.allocator;
    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(.{ .reuse_address = true });
    defer listener.deinit();

    const max_response: usize = 4096;
    const id_prefix_len: usize = "{\"id\":1,".len;
    var fit_buf: [max_response]u8 = undefined;
    var over_buf: [max_response + 1]u8 = undefined;
    const fit_json = testMuxPaddedResponse(fit_buf[0 .. max_response - id_prefix_len]);
    const over_json = testMuxPaddedResponse(over_buf[0 .. max_response - id_prefix_len + 1]);

    var stop = std.atomic.Value(bool).init(false);
    const Agent = struct {
        listener: std.net.Server,
        stop: *std.atomic.Value(bool),
        accepted: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        fit_json: []const u8,
        over_json: []const u8,

        fn sendReply(stream: std.net.Stream, id: u64, json: []const u8) void {
            var prefix_buf: [32]u8 = undefined;
            const prefix = std.fmt.bufPrint(&prefix_buf, "{{\"id\":{d},", .{id}) catch return;
            stream.writeAll(prefix) catch return;
            var off: usize = 1;
            while (off < json.len) {
                const take = @min(@as(usize, 64), json.len - off);
                stream.writeAll(json[off .. off + take]) catch return;
                off += take;
            }
            stream.writeAll("\r") catch return;
            std.Thread.sleep(10 * std.time.ns_per_ms);
            stream.writeAll("\n") catch {};
        }

        fn run(self: *@This()) void {
            var accepted_stream: ?std.net.Stream = null;
            while (!self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = self.listener.stream.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch return;
                if (rc == 0) continue;
                const conn = self.listener.accept() catch return;
                accepted_stream = conn.stream;
                _ = self.accepted.fetchAdd(1, .acq_rel);
                break;
            }
            const s = accepted_stream orelse return;
            defer s.close();
            var buf: [1024]u8 = undefined;
            var plen: usize = 0;
            while (!self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = s.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch break;
                if (rc == 0) continue;
                const n = s.read(buf[plen..]) catch break;
                if (n == 0) break;
                plen += n;
                var start: usize = 0;
                var i: usize = 0;
                while (i < plen) : (i += 1) {
                    if (buf[i] != '\n') continue;
                    const line = buf[start..i];
                    if (testMuxCommand(line)) |cmd| {
                        if (testMuxLineId(line)) |id| {
                            if (std.mem.eql(u8, cmd, "fit")) sendReply(s, id, self.fit_json);
                            if (std.mem.eql(u8, cmd, "over")) sendReply(s, id, self.over_json);
                        }
                    }
                    start = i + 1;
                }
                if (start > 0) {
                    std.mem.copyForwards(u8, buf[0 .. plen - start], buf[start..plen]);
                    plen -= start;
                }
            }
            while (!self.stop.load(.acquire)) std.Thread.sleep(5 * std.time.ns_per_ms);
        }
    };
    var agent = Agent{
        .listener = listener,
        .stop = &stop,
        .fit_json = fit_json,
        .over_json = over_json,
    };
    const agent_thread = try std.Thread.spawn(.{}, Agent.run, .{&agent});
    defer {
        stop.store(true, .release);
        agent_thread.join();
    }

    var conn = try HelperConnection.init(allocator, "127.0.0.1", listener.listen_address.getPort(), null);
    conn.max_response = max_response;
    defer conn.deinit();
    _ = try conn.ensureConnected(null, null, 0);
    const generation = conn.liveStreamGeneration() orelse return error.TestUnexpectedResult;
    try conn.enableMux(generation);

    const fit = try conn.callAbortWithDeadline(
        "{\"command\":\"fit\"}",
        5,
        null,
        null,
        monotonic.nowNs() + 5 * std.time.ns_per_s,
    );
    defer allocator.free(fit);
    try std.testing.expectEqualStrings(fit_json, fit);

    const over = conn.callAbortWithDeadline(
        "{\"command\":\"over\"}",
        5,
        null,
        null,
        monotonic.nowNs() + 5 * std.time.ns_per_s,
    );
    try std.testing.expectError(error.ResponseTooLarge, over);
    try std.testing.expectEqual(@as(?u32, null), conn.liveStreamGeneration());
    try std.testing.expectEqual(@as(u32, 1), agent.accepted.load(.acquire));
}

test "mux fragmented large reply scans each byte linearly" {
    const allocator = std.testing.allocator;
    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(.{ .reuse_address = true });
    defer listener.deinit();

    const response_len = 512 * 1024;
    const json_buf = try allocator.alloc(u8, response_len);
    defer allocator.free(json_buf);
    const json = testMuxPaddedResponse(json_buf);

    var stop = std.atomic.Value(bool).init(false);
    const Agent = struct {
        listener: std.net.Server,
        stop: *std.atomic.Value(bool),
        json: []const u8,
        accepted: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

        fn run(self: *@This()) void {
            var accepted_stream: ?std.net.Stream = null;
            while (!self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = self.listener.stream.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch return;
                if (rc == 0) continue;
                const conn = self.listener.accept() catch return;
                accepted_stream = conn.stream;
                _ = self.accepted.fetchAdd(1, .acq_rel);
                break;
            }
            const s = accepted_stream orelse return;
            defer s.close();
            var buf: [1024]u8 = undefined;
            var plen: usize = 0;
            while (!self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = s.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch break;
                if (rc == 0) continue;
                const n = s.read(buf[plen..]) catch break;
                if (n == 0) break;
                plen += n;
                if (std.mem.indexOfScalar(u8, buf[0..plen], '\n') == null) continue;
                const line = buf[0..std.mem.indexOfScalar(u8, buf[0..plen], '\n').?];
                if (testMuxLineId(line)) |id| {
                    var prefix_buf: [32]u8 = undefined;
                    const prefix = std.fmt.bufPrint(&prefix_buf, "{{\"id\":{d},", .{id}) catch return;
                    s.writeAll(prefix) catch return;
                    var off: usize = 1;
                    while (off < self.json.len) {
                        const take = @min(@as(usize, 4096), self.json.len - off);
                        s.writeAll(self.json[off .. off + take]) catch return;
                        off += take;
                    }
                    s.writeAll("\n") catch return;
                }
                break;
            }
            while (!self.stop.load(.acquire)) std.Thread.sleep(5 * std.time.ns_per_ms);
        }
    };
    var agent = Agent{ .listener = listener, .stop = &stop, .json = json };
    const agent_thread = try std.Thread.spawn(.{}, Agent.run, .{&agent});
    defer {
        stop.store(true, .release);
        agent_thread.join();
    }

    var conn = try HelperConnection.init(allocator, "127.0.0.1", listener.listen_address.getPort(), null);
    conn.max_response = response_len + 1024;
    defer conn.deinit();
    _ = try conn.ensureConnected(null, null, 0);
    const generation = conn.liveStreamGeneration() orelse return error.TestUnexpectedResult;
    try conn.enableMux(generation);

    const reply = try conn.callAbortWithDeadline(
        "{\"command\":\"big\"}",
        5,
        null,
        null,
        monotonic.nowNs() + 5 * std.time.ns_per_s,
    );
    defer allocator.free(reply);
    try std.testing.expectEqualStrings(json, reply);
    const mux = conn.mux orelse return error.TestUnexpectedResult;
    try std.testing.expect(mux.bytes_scanned.load(.acquire) <= @as(u64, response_len + 64) * 2);
    const shrink_deadline = monotonic.nowNs() + 2 * std.time.ns_per_s;
    while (mux.read_capacity.load(.acquire) > 64 * 1024 and monotonic.nowNs() < shrink_deadline) {
        std.Thread.sleep(1 * std.time.ns_per_ms);
    }
    try std.testing.expect(mux.read_capacity.load(.acquire) <= 64 * 1024);
    try std.testing.expectEqual(@as(u32, 1), agent.accepted.load(.acquire));
}

test "mux reader failure shuts down peer socket and fails pending requests" {
    const allocator = std.testing.allocator;
    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(.{ .reuse_address = true });
    defer listener.deinit();

    var stop = std.atomic.Value(bool).init(false);
    const Agent = struct {
        listener: std.net.Server,
        stop: *std.atomic.Value(bool),
        accepted: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        peer_eof: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            var accepted_stream: ?std.net.Stream = null;
            while (!self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = self.listener.stream.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch return;
                if (rc == 0) continue;
                const conn = self.listener.accept() catch return;
                accepted_stream = conn.stream;
                _ = self.accepted.fetchAdd(1, .acq_rel);
                break;
            }
            const s = accepted_stream orelse return;
            defer s.close();
            var buf: [512]u8 = undefined;
            var plen: usize = 0;
            while (!self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = s.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch return;
                if (rc == 0) continue;
                const n = s.read(buf[plen..]) catch break;
                if (n == 0) break;
                plen += n;
                if (std.mem.indexOfScalar(u8, buf[0..plen], '\n') != null) break;
            }
            s.writeAll("{\"status\":\"ok\"}\n") catch return;
            while (!self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = s.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch return;
                if (rc == 0) continue;
                var drain: [128]u8 = undefined;
                const n = s.read(&drain) catch break;
                if (n == 0) {
                    self.peer_eof.store(true, .release);
                    break;
                }
            }
            while (!self.stop.load(.acquire)) std.Thread.sleep(5 * std.time.ns_per_ms);
        }
    };
    var agent = Agent{ .listener = listener, .stop = &stop };
    const agent_thread = try std.Thread.spawn(.{}, Agent.run, .{&agent});
    defer {
        stop.store(true, .release);
        agent_thread.join();
    }

    var conn = try HelperConnection.init(allocator, "127.0.0.1", listener.listen_address.getPort(), null);
    defer conn.deinit();
    _ = try conn.ensureConnected(null, null, 0);
    const generation = conn.liveStreamGeneration() orelse return error.TestUnexpectedResult;
    try conn.enableMux(generation);

    const result = conn.callAbortWithDeadline(
        "{\"command\":\"missing_id_reply\"}",
        5,
        null,
        null,
        monotonic.nowNs() + 5 * std.time.ns_per_s,
    );
    try std.testing.expectError(error.AmbiguousReply, result);

    const wait_deadline = monotonic.nowNs() + 2 * std.time.ns_per_s;
    while (!agent.peer_eof.load(.acquire) and monotonic.nowNs() < wait_deadline) {
        std.Thread.sleep(2 * std.time.ns_per_ms);
    }
    try std.testing.expect(agent.peer_eof.load(.acquire));
    try std.testing.expectEqual(@as(?u32, null), conn.liveStreamGeneration());
    try std.testing.expectEqual(@as(u32, 1), agent.accepted.load(.acquire));
}

test "mux timeout sends cancel frame and keeps stream usable" {
    const allocator = std.testing.allocator;
    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(.{ .reuse_address = true });
    defer listener.deinit();

    var stop = std.atomic.Value(bool).init(false);
    const TimeoutAgent = struct {
        listener: std.net.Server,
        stop: *std.atomic.Value(bool),
        accepted: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        slow_received: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        cancel_received: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        cancel_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        slow_id: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
        cancel_line: [64]u8 = [_]u8{0} ** 64,
        cancel_len: usize = 0,

        fn reply(stream: std.net.Stream, id: u64, payload: []const u8) void {
            var out: [256]u8 = undefined;
            const line = std.fmt.bufPrint(&out, "{{\"id\":{d},{s}\n", .{ id, payload[1..] }) catch return;
            stream.writeAll(line) catch {};
        }

        fn cancelId(line: []const u8) ?u64 {
            const prefix = "{\"cancel\":";
            if (!std.mem.startsWith(u8, line, prefix)) return null;
            var i = prefix.len;
            var id: u64 = 0;
            var digits: usize = 0;
            while (i < line.len and line[i] >= '0' and line[i] <= '9') : (i += 1) {
                id = id * 10 + @as(u64, line[i] - '0');
                digits += 1;
            }
            if (digits == 0 or i >= line.len or line[i] != '}' or i + 1 != line.len) return null;
            return id;
        }

        fn handle(self: *@This(), stream: std.net.Stream, line: []const u8) void {
            if (cancelId(line)) |id| {
                const n = @min(line.len, self.cancel_line.len);
                @memcpy(self.cancel_line[0..n], line[0..n]);
                self.cancel_len = n;
                _ = self.cancel_count.fetchAdd(1, .acq_rel);
                self.cancel_received.store(true, .release);
                // Late reply for the retired id must be ignored by the client.
                reply(stream, id, "{\"status\":\"ok\",\"data\":{\"which\":\"stale\"}}");
                return;
            }
            const id = testMuxLineId(line) orelse return;
            if (std.mem.indexOf(u8, line, "\"command\":\"slow\"") != null) {
                self.slow_id.store(id, .release);
                self.slow_received.store(true, .release);
            } else if (std.mem.indexOf(u8, line, "\"command\":\"fast\"") != null) {
                reply(stream, id, "{\"status\":\"ok\",\"data\":{\"which\":\"fast\"}}");
            } else if (std.mem.indexOf(u8, line, "\"command\":\"third\"") != null) {
                reply(stream, id, "{\"status\":\"ok\",\"data\":{\"which\":\"third\"}}");
            }
        }

        fn run(self: *@This()) void {
            var accepted_stream: ?std.net.Stream = null;
            while (!self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = self.listener.stream.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch return;
                if (rc == 0) continue;
                const conn = self.listener.accept() catch return;
                accepted_stream = conn.stream;
                _ = self.accepted.fetchAdd(1, .acq_rel);
                break;
            }
            const s = accepted_stream orelse return;
            defer s.close();
            var buf: [2048]u8 = undefined;
            var plen: usize = 0;
            while (!self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = s.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch break;
                if (rc == 0) continue;
                const n = s.read(buf[plen..]) catch break;
                if (n == 0) break;
                plen += n;
                var start: usize = 0;
                var i: usize = 0;
                while (i < plen) : (i += 1) {
                    if (buf[i] != '\n') continue;
                    self.handle(s, buf[start..i]);
                    start = i + 1;
                }
                if (start > 0) {
                    std.mem.copyForwards(u8, buf[0 .. plen - start], buf[start..plen]);
                    plen -= start;
                }
            }
            while (!self.stop.load(.acquire)) std.Thread.sleep(5 * std.time.ns_per_ms);
        }
    };
    var agent = TimeoutAgent{ .listener = listener, .stop = &stop };
    const agent_thread = try std.Thread.spawn(.{}, TimeoutAgent.run, .{&agent});
    defer {
        stop.store(true, .release);
        agent_thread.join();
    }

    var conn = try HelperConnection.init(allocator, "127.0.0.1", listener.listen_address.getPort(), null);
    defer conn.deinit();
    _ = try conn.ensureConnected(null, null, 0);
    const generation = conn.liveStreamGeneration() orelse return error.TestUnexpectedResult;
    try conn.enableMuxWithCancel(generation, true);

    const SlowCtx = struct {
        conn: *HelperConnection,
        response: ?[]u8 = null,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            const deadline = monotonic.nowNs() + 500 * std.time.ns_per_ms;
            if (self.conn.callAbortWithDeadline("{\"command\":\"slow\"}", 5, null, null, deadline)) |resp| {
                self.response = resp;
            } else |err| {
                self.err = err;
            }
        }
    };
    var slow = SlowCtx{ .conn = &conn };
    const slow_thread = try std.Thread.spawn(.{}, SlowCtx.run, .{&slow});
    var slow_joined = false;
    defer if (!slow_joined) slow_thread.join();

    const wait_deadline = monotonic.nowNs() + 2 * std.time.ns_per_s;
    while (!agent.slow_received.load(.acquire) and monotonic.nowNs() < wait_deadline) {
        std.Thread.sleep(2 * std.time.ns_per_ms);
    }
    try std.testing.expect(agent.slow_received.load(.acquire));

    const fast = try conn.callAbortWithDeadline(
        "{\"command\":\"fast\"}",
        5,
        null,
        null,
        monotonic.nowNs() + 5 * std.time.ns_per_s,
    );
    defer allocator.free(fast);
    try std.testing.expectEqualStrings("{\"status\":\"ok\",\"data\":{\"which\":\"fast\"}}", fast);

    slow_thread.join();
    slow_joined = true;
    try std.testing.expect(slow.response == null);
    try std.testing.expect(slow.err != null and slow.err.? == error.ReadTimeout);
    try std.testing.expectEqual(@as(?u32, generation), conn.liveStreamGeneration());

    const third = try conn.callAbortWithDeadline(
        "{\"command\":\"third\"}",
        5,
        null,
        null,
        monotonic.nowNs() + 5 * std.time.ns_per_s,
    );
    defer allocator.free(third);
    try std.testing.expectEqualStrings("{\"status\":\"ok\",\"data\":{\"which\":\"third\"}}", third);
    try std.testing.expectEqual(@as(u32, 1), agent.accepted.load(.acquire));

    const cancel_wait = monotonic.nowNs() + 2 * std.time.ns_per_s;
    while (!agent.cancel_received.load(.acquire) and monotonic.nowNs() < cancel_wait)
        std.Thread.sleep(2 * std.time.ns_per_ms);
    try std.testing.expect(agent.cancel_received.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.cancel_count.load(.acquire));
    const slow_id = agent.slow_id.load(.acquire);
    try std.testing.expect(slow_id > 0);
    var expected_cancel: [64]u8 = undefined;
    const expected = try std.fmt.bufPrint(&expected_cancel, "{{\"cancel\":{d}}}", .{slow_id});
    try std.testing.expectEqualStrings(expected, agent.cancel_line[0..agent.cancel_len]);
}

test "mux timeout omits cancel frame when the agent lacks cancel" {
    const allocator = std.testing.allocator;
    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(.{ .reuse_address = true });
    defer listener.deinit();

    var stop = std.atomic.Value(bool).init(false);
    const PlainAgent = struct {
        listener: std.net.Server,
        stop: *std.atomic.Value(bool),
        received: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        cancel_frames: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

        fn run(self: *@This()) void {
            var stream: ?std.net.Stream = null;
            while (!self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = self.listener.stream.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch return;
                if (rc == 0) continue;
                const conn = self.listener.accept() catch return;
                stream = conn.stream;
                break;
            }
            const s = stream orelse return;
            defer s.close();
            var buf: [512]u8 = undefined;
            var plen: usize = 0;
            while (!self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = s.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch break;
                if (rc == 0) continue;
                const n = s.read(buf[plen..]) catch break;
                if (n == 0) break;
                plen += n;
                var start: usize = 0;
                var i: usize = 0;
                while (i < plen) : (i += 1) {
                    if (buf[i] != '\n') continue;
                    const line = buf[start..i];
                    if (std.mem.startsWith(u8, line, "{\"cancel\":")) {
                        _ = self.cancel_frames.fetchAdd(1, .acq_rel);
                    } else {
                        _ = self.received.fetchAdd(1, .acq_rel);
                        if (std.mem.indexOf(u8, line, "\"command\":\"after\"") != null) {
                            if (testMuxLineId(line)) |id| {
                                var out: [128]u8 = undefined;
                                const reply = std.fmt.bufPrint(&out, "{{\"id\":{d},\"status\":\"ok\",\"data\":{{\"which\":\"after\"}}}}\n", .{id}) catch continue;
                                s.writeAll(reply) catch {};
                            }
                        }
                    }
                    start = i + 1;
                }
                if (start > 0) {
                    std.mem.copyForwards(u8, buf[0 .. plen - start], buf[start..plen]);
                    plen -= start;
                }
            }
            while (!self.stop.load(.acquire)) std.Thread.sleep(5 * std.time.ns_per_ms);
        }
    };
    var agent = PlainAgent{ .listener = listener, .stop = &stop };
    const agent_thread = try std.Thread.spawn(.{}, PlainAgent.run, .{&agent});
    defer {
        stop.store(true, .release);
        agent_thread.join();
    }

    var conn = try HelperConnection.init(allocator, "127.0.0.1", listener.listen_address.getPort(), null);
    defer conn.deinit();
    _ = try conn.ensureConnected(null, null, 0);
    const generation = conn.liveStreamGeneration() orelse return error.TestUnexpectedResult;
    try conn.enableMux(generation);
    try std.testing.expectError(error.ReadTimeout, conn.callAbortWithDeadline(
        "{\"command\":\"slow\"}",
        5,
        null,
        null,
        monotonic.nowNs() + 250 * std.time.ns_per_ms,
    ));
    // Any cancel frame would have been written synchronously before the
    // timeout returned; a following successful request synchronizes the
    // final line count instead of relying on a fixed sleep.
    const after = try conn.callAbortWithDeadline(
        "{\"command\":\"after\"}",
        5,
        null,
        null,
        monotonic.nowNs() + 5 * std.time.ns_per_s,
    );
    defer allocator.free(after);
    try std.testing.expectEqualStrings("{\"status\":\"ok\",\"data\":{\"which\":\"after\"}}", after);
    try std.testing.expectEqual(@as(u32, 2), agent.received.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), agent.cancel_frames.load(.acquire));
}

test "binary channel captures raw frame, reuses after rejection, reconnects after close" {
    const allocator = std.testing.allocator;
    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(.{ .reuse_address = true });
    defer listener.deinit();

    var stop = std.atomic.Value(bool).init(false);
    const RawAgent = struct {
        listener: std.net.Server,
        stop: *std.atomic.Value(bool),
        connections: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        requests: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        last_payload: [256]u8 = undefined,
        last_len: usize = 0,

        fn readLine(stream: std.net.Stream, out: []u8, max: usize) ![]u8 {
            var n: usize = 0;
            while (n < max) {
                var b: [1]u8 = undefined;
                if (try stream.read(&b) == 0) return error.EndOfStream;
                if (b[0] == '\n') return out[0..n];
                out[n] = b[0];
                n += 1;
            }
            return error.LineTooLong;
        }

        fn readExact(stream: std.net.Stream, out: []u8) !void {
            var n: usize = 0;
            while (n < out.len) {
                const got = try stream.read(out[n..]);
                if (got == 0) return error.EndOfStream;
                n += got;
            }
        }

        fn serve(self: *@This(), s: std.net.Stream) void {
            defer s.close();
            var line_buf: [512]u8 = undefined;
            const handshake = readLine(s, &line_buf, line_buf.len) catch return;
            if (!std.mem.eql(u8, handshake, "{\"command\":\"binary_channel\",\"version\":1}"))
                return;
            s.writeAll("{\"status\":\"ok\",\"data\":{\"channel\":\"binary\",\"version\":1,\"header_size\":16,\"max_request_bytes\":65536,\"max_frame_bytes\":33554432,\"raw_format\":\"rgb888\"}}\n") catch return;

            while (!self.stop.load(.acquire)) {
                var hdr: [16]u8 = undefined;
                readExact(s, &hdr) catch return;
                if (!std.mem.eql(u8, hdr[0..4], "WBM1") or hdr[4] != 1) return;
                const id = std.mem.readInt(u32, hdr[8..12], .little);
                const len = std.mem.readInt(u32, hdr[12..16], .little);
                if (len == 0 or len > 4096) return;
                var payload: [4096]u8 = undefined;
                readExact(s, payload[0..len]) catch return;
                _ = self.requests.fetchAdd(1, .acq_rel);
                const copy_len = @min(@as(usize, len), self.last_payload.len);
                @memcpy(self.last_payload[0..copy_len], payload[0..copy_len]);
                self.last_len = copy_len;
                if (std.mem.indexOf(u8, payload[0..len], "\"w\":10") != null) {
                    const msg = "{\"status\":\"error\",\"message\":\"bad region\"}";
                    var out: [128]u8 = undefined;
                    @memcpy(out[0..4], "WBM1");
                    out[4] = 2;
                    out[5] = 0;
                    out[6] = 0;
                    out[7] = 0;
                    std.mem.writeInt(u32, out[8..12], id, .little);
                    std.mem.writeInt(u32, out[12..16], @intCast(msg.len), .little);
                    s.writeAll(out[0..16]) catch return;
                    s.writeAll(msg) catch return;
                    continue;
                }
                var raw: [12 + 12]u8 = undefined;
                std.mem.writeInt(u32, raw[0..4], 2, .little);
                std.mem.writeInt(u32, raw[4..8], 2, .little);
                std.mem.writeInt(u32, raw[8..12], 0, .little);
                for (0..12) |i| raw[12 + i] = @intCast(i + 1);
                var out: [16]u8 = undefined;
                @memcpy(out[0..4], "WBM1");
                out[4] = 3;
                out[5] = 0;
                out[6] = 0;
                out[7] = 0;
                std.mem.writeInt(u32, out[8..12], id, .little);
                std.mem.writeInt(u32, out[12..16], @intCast(raw.len), .little);
                s.writeAll(out[0..16]) catch return;
                s.writeAll(raw[0..]) catch return;
                // Close after a raw frame so the next capture must reconnect.
                return;
            }
        }

        fn run(self: *@This()) void {
            while (!self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = self.listener.stream.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch return;
                if (rc == 0) continue;
                const conn = self.listener.accept() catch return;
                _ = self.connections.fetchAdd(1, .acq_rel);
                self.serve(conn.stream);
            }
        }
    };
    var agent = RawAgent{ .listener = listener, .stop = &stop };
    const agent_thread = try std.Thread.spawn(.{}, RawAgent.run, .{&agent});
    defer {
        stop.store(true, .release);
        agent_thread.join();
    }

    var conn = try HelperConnection.init(allocator, "127.0.0.1", listener.listen_address.getPort(), null);
    defer conn.deinit();
    const deadline = monotonic.nowNs() + 5 * std.time.ns_per_s;
    const rejected = try conn.captureRawFrame(allocator, .{ .x = 10, .w = 10 }, null, null, deadline);
    switch (rejected) {
        .rejected => |msg| {
            defer allocator.free(msg);
            try std.testing.expectEqualStrings("bad region", msg);
        },
        .frame => return error.TestUnexpectedResult,
    }
    const expectGradient = struct {
        fn check(reply: RawCaptureReply) !void {
            switch (reply) {
                .frame => |value| {
                    var frame = value;
                    defer frame.deinit();
                    try std.testing.expectEqual(@as(u32, 2), frame.width);
                    try std.testing.expectEqual(@as(u32, 2), frame.height);
                    try std.testing.expectEqual(@as(usize, 12), frame.rgb.len);
                    for (frame.rgb, 0..) |b, i| try std.testing.expectEqual(@as(u8, @intCast(i + 1)), b);
                },
                .rejected => return error.TestUnexpectedResult,
            }
        }
    };
    const first = try conn.captureRawFrame(allocator, .{ .cursor = 1, .cursor_highlight = true }, null, null, deadline);
    try expectGradient.check(first);
    try std.testing.expect(std.mem.indexOf(u8, agent.last_payload[0..agent.last_len], "\"virtual_desktop\"") == null);
    try std.testing.expectEqual(@as(u32, 1), agent.connections.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), agent.requests.load(.acquire));

    // The agent closed the channel after the raw reply: the next capture
    // reconnects transparently and re-handshakes on a fresh connection. A
    // zero deadline exercises the bounded default capture timeout and the
    // request carries the virtual_desktop selector.
    const second = try conn.captureRawFrame(allocator, .{ .virtual_desktop = true }, null, null, 0);
    try expectGradient.check(second);
    try std.testing.expect(std.mem.indexOf(u8, agent.last_payload[0..agent.last_len], "\"virtual_desktop\":1") != null);
    try std.testing.expectEqual(@as(u32, 2), agent.connections.load(.acquire));
    try std.testing.expectEqual(@as(u32, 3), agent.requests.load(.acquire));
}

test "binary channel capture stream starts gets and stops" {
    const allocator = std.testing.allocator;
    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(.{ .reuse_address = true });
    defer listener.deinit();

    var stop = std.atomic.Value(bool).init(false);
    const StreamAgent = struct {
        listener: std.net.Server,
        stop: *std.atomic.Value(bool),
        request_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        requests: [8][256]u8 = undefined,
        request_lens: [8]usize = [_]usize{0} ** 8,
        get_count: u32 = 0,

        fn readLine(stream: std.net.Stream, out: []u8, max: usize) ![]u8 {
            var n: usize = 0;
            while (n < max) {
                var b: [1]u8 = undefined;
                if (try stream.read(&b) == 0) return error.EndOfStream;
                if (b[0] == '\n') return out[0..n];
                out[n] = b[0];
                n += 1;
            }
            return error.LineTooLong;
        }

        fn readExact(stream: std.net.Stream, out: []u8) !void {
            var n: usize = 0;
            while (n < out.len) {
                const got = try stream.read(out[n..]);
                if (got == 0) return error.EndOfStream;
                n += got;
            }
        }

        fn sendJson(stream: std.net.Stream, id: u32, msg: []const u8) !void {
            var hdr: [16]u8 = undefined;
            @memcpy(hdr[0..4], "WBM1");
            hdr[4] = 2;
            hdr[5] = 0;
            hdr[6] = 0;
            hdr[7] = 0;
            std.mem.writeInt(u32, hdr[8..12], id, .little);
            std.mem.writeInt(u32, hdr[12..16], @intCast(msg.len), .little);
            try stream.writeAll(&hdr);
            try stream.writeAll(msg);
        }

        fn serve(self: *@This(), s: std.net.Stream) void {
            defer s.close();
            var line_buf: [512]u8 = undefined;
            const handshake = readLine(s, &line_buf, line_buf.len) catch return;
            if (!std.mem.eql(u8, handshake, "{\"command\":\"binary_channel\",\"version\":1}"))
                return;
            s.writeAll("{\"status\":\"ok\",\"data\":{\"channel\":\"binary\",\"version\":1,\"header_size\":16,\"max_request_bytes\":65536,\"max_frame_bytes\":33554432,\"raw_format\":\"rgb888\"}}\n") catch return;
            while (!self.stop.load(.acquire)) {
                var hdr: [16]u8 = undefined;
                readExact(s, &hdr) catch return;
                if (!std.mem.eql(u8, hdr[0..4], "WBM1") or hdr[4] != 1) return;
                const id = std.mem.readInt(u32, hdr[8..12], .little);
                const len = std.mem.readInt(u32, hdr[12..16], .little);
                if (len == 0 or len > 512) return;
                var payload: [512]u8 = undefined;
                readExact(s, payload[0..len]) catch return;
                const idx = self.request_count.fetchAdd(1, .acq_rel);
                if (idx < self.requests.len) {
                    const n = @min(@as(usize, len), self.requests[0].len);
                    @memcpy(self.requests[idx][0..n], payload[0..n]);
                    self.request_lens[idx] = n;
                }
                if (std.mem.indexOf(u8, payload[0..len], "\"command\":\"stream_start\"") != null) {
                    sendJson(s, id, "{\"status\":\"ok\",\"data\":{\"width\":2,\"height\":2,\"fps\":10,\"interval_ms\":100,\"sequence\":1}}") catch return;
                } else if (std.mem.indexOf(u8, payload[0..len], "\"command\":\"stream_get\"") != null) {
                    self.get_count += 1;
                    const seq = self.get_count + 1;
                    var out: [16]u8 = undefined;
                    @memcpy(out[0..4], "WBM1");
                    out[4] = 4;
                    out[5] = 0;
                    out[6] = 0;
                    out[7] = 0;
                    std.mem.writeInt(u32, out[8..12], id, .little);
                    std.mem.writeInt(u32, out[12..16], @intCast(24 + 12), .little);
                    s.writeAll(&out) catch return;
                    var sh: [24]u8 = undefined;
                    std.mem.writeInt(u32, sh[0..4], 2, .little);
                    std.mem.writeInt(u32, sh[4..8], 2, .little);
                    std.mem.writeInt(u32, sh[8..12], 0, .little);
                    std.mem.writeInt(u32, sh[12..16], seq, .little);
                    std.mem.writeInt(u64, sh[16..24], 4240 + seq, .little);
                    s.writeAll(&sh) catch return;
                    var rgb: [12]u8 = undefined;
                    for (0..12) |i| rgb[i] = @intCast(i + 1);
                    s.writeAll(&rgb) catch return;
                } else if (std.mem.indexOf(u8, payload[0..len], "\"command\":\"stream_stop\"") != null) {
                    sendJson(s, id, "{\"status\":\"ok\"}") catch return;
                } else {
                    return;
                }
            }
        }

        fn run(self: *@This()) void {
            while (!self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = self.listener.stream.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch return;
                if (rc == 0) continue;
                const conn = self.listener.accept() catch return;
                self.serve(conn.stream);
            }
        }
    };
    var agent = StreamAgent{ .listener = listener, .stop = &stop };
    const agent_thread = try std.Thread.spawn(.{}, StreamAgent.run, .{&agent});
    defer {
        stop.store(true, .release);
        agent_thread.join();
    }

    var conn = try HelperConnection.init(allocator, "127.0.0.1", listener.listen_address.getPort(), null);
    defer conn.deinit();
    const deadline = monotonic.nowNs() + 5 * std.time.ns_per_s;
    const started = try conn.streamStart(allocator, .{ .fps = 10, .cursor = 1 }, null, null, deadline);
    switch (started) {
        .started => |info| {
            try std.testing.expectEqual(@as(u32, 2), info.width);
            try std.testing.expectEqual(@as(u32, 2), info.height);
            try std.testing.expectEqual(@as(u16, 10), info.fps);
            try std.testing.expectEqual(@as(u16, 100), info.interval_ms);
            try std.testing.expectEqual(@as(u32, 1), info.sequence);
        },
        .rejected => return error.TestUnexpectedResult,
    }
    const first = try conn.streamGet(allocator, null, 5000, null, null, deadline);
    switch (first) {
        .frame => |frame| {
            var raw = frame.raw;
            defer raw.deinit();
            try std.testing.expectEqual(@as(u32, 2), frame.sequence);
            try std.testing.expectEqual(@as(u64, 4242), frame.timestamp_ms);
            try std.testing.expectEqual(@as(u32, 2), raw.width);
            try std.testing.expectEqual(@as(u32, 2), raw.height);
            try std.testing.expectEqual(@as(usize, 12), raw.rgb.len);
            for (raw.rgb, 0..) |b, i| try std.testing.expectEqual(@as(u8, @intCast(i + 1)), b);
        },
        .rejected => return error.TestUnexpectedResult,
    }
    const second = try conn.streamGet(allocator, 2, 250, null, null, deadline);
    switch (second) {
        .frame => |frame| {
            var raw = frame.raw;
            defer raw.deinit();
            try std.testing.expectEqual(@as(u32, 3), frame.sequence);
            try std.testing.expectEqual(@as(u64, 4243), frame.timestamp_ms);
        },
        .rejected => return error.TestUnexpectedResult,
    }
    conn.streamStop(allocator);
    try std.testing.expectEqual(@as(u32, 4), agent.request_count.load(.acquire));
    try std.testing.expect(std.mem.indexOf(u8, agent.requests[0][0..agent.request_lens[0]], "\"command\":\"stream_start\",\"fps\":10") != null);
    try std.testing.expect(std.mem.indexOf(u8, agent.requests[1][0..agent.request_lens[1]], "\"command\":\"stream_get\",\"timeout_ms\":5000") != null);
    try std.testing.expect(std.mem.indexOf(u8, agent.requests[2][0..agent.request_lens[2]], "\"after_seq\":2,\"timeout_ms\":250") != null);
    try std.testing.expect(std.mem.indexOf(u8, agent.requests[3][0..agent.request_lens[3]], "\"command\":\"stream_stop\"") != null);
}

test "effective read timeout always applies the default" {
    try std.testing.expectEqual(@as(u32, 30), effectiveReadTimeoutSecs(0));
    try std.testing.expectEqual(@as(u32, 465), effectiveReadTimeoutSecs(465));
}
