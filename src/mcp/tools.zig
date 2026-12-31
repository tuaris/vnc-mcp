const std = @import("std");
const monotonic = @import("../monotonic.zig");
const io_deadline = @import("../io_deadline.zig");
const rfb_client = @import("../rfb/client.zig");
const protocol_mod = @import("../rfb/protocol.zig");
const keysym = @import("../rfb/keysym.zig");
const registry_mod = @import("../registry.zig");
const image = @import("../image.zig");
const helper = @import("../helper.zig");
const capabilities_mod = @import("../capabilities.zig");
const subscriptions_mod = @import("../subscriptions.zig");
const cal = @import("../calibration.zig");

const log = std.log.scoped(.tools);
const JsonValue = std.json.Value;

/// Connection pool — maps endpoint ID to active RFB client
var connections: ?*ConnectionPool = null;
pub var helper_connections: ?*HelperPool = null;
var global_registry: ?*registry_mod.Registry = null;
var global_allocator: std.mem.Allocator = undefined;

/// Zig runs tests in parallel threads; tests that manipulate the globals
/// above hold this mutex for their whole body and leave them clean.
var tool_globals_mutex = std.Thread.Mutex{};

/// Per-call cancellation record: the connections a tool call acquired. The
/// R6 timeout handler shuts down exactly these sockets, so the worker's
/// blocked I/O ends without touching other sessions' connections.
pub const CallCancel = struct {
    mutex: std.Thread.Mutex = .{},
    helpers: std.ArrayList(*helper.HelperConnection) = .{},
    rfbs: std.ArrayList(*rfb_client.Client) = .{},
    /// Latched by shutdownAll(): cancellation is a state, not a snapshot.
    /// Acquisitions and sends check it, so a call that times out during a
    /// handshake (when there is no socket to shut down yet) can never
    /// connect, register and send input after its timeout result.
    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Set while a multiplexed request frame has written its first byte and
    /// has not yet completed or failed; the worker must finish that frame
    /// even after this call's cancellation.
    frame_write_in_progress: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Set once any multiplexed request frame has started writing; delivery
    /// outcome is unknown if this call later times out.
    delivery_started: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Absolute monotonic tool-budget deadline in nanoseconds (0 = none).
    /// The server sets this before its hard timeout so multi-step input
    /// tools stop between steps and return a partial outcome instead of
    /// losing progress to a generic timeout.
    deadline_ns: u64 = 0,

    pub fn isCancelled(self: *CallCancel) bool {
        return self.cancelled.load(.acquire);
    }

    /// Cancel every tracked connection (best effort, idempotent). Safe to
    /// call while the worker is still using them: cancellation latches
    /// first, so anything this call acquires afterwards fails closed instead
    /// of delivering input late. Helper connections are pooled and shared
    /// between calls, so their shutdown is bound to this call's transaction
    /// (shutdownForCall): a socket another call is mid-request on is left
    /// alone. RFB clients are lease-exclusive; requestCancel stops new
    /// normal input immediately while a stateful worker keeps a bounded,
    /// release-only cleanup window on its still-framed socket before the
    /// stream is retired. Non-stateful RFB work is shut down directly.
    pub fn shutdownAll(self: *CallCancel) void {
        self.cancelled.store(true, .release);
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.helpers.items) |c| c.shutdownForCall(@ptrCast(self));
        for (self.rfbs.items) |c| c.requestCancel();
    }

    /// Release every pool lease this call took and free the record. Called
    /// from the call context's destroy path, so all shared-state use happens
    /// before the detached-worker completion signal.
    pub fn deinit(self: *CallCancel) void {
        if (connections) |pool| {
            for (self.rfbs.items) |client| pool.release(client);
        }
        self.helpers.deinit(global_allocator);
        self.rfbs.deinit(global_allocator);
    }
};

/// The cancellation record of the tool call running on this thread, set by
/// the server worker before it dispatches the handler.
threadlocal var tls_cancel: ?*CallCancel = null;

/// Per-read capability decision shared by composite resource fields: one
/// fresh probe per read, reused by the remaining field lookups even when the
/// reply is invalid or unsupported.
const CapabilityMemo = struct {
    endpoint_id: []const u8 = "",
    attempted: bool = false,
    entry: ?*capabilities_mod.Cache.Entry = null,
    generation: u32 = 0,
    stale: bool = false,

    fn clear(self: *CapabilityMemo) void {
        if (self.entry) |entry| entry.release();
        self.entry = null;
        self.attempted = false;
        self.generation = 0;
        self.stale = false;
        self.endpoint_id = "";
    }
};
threadlocal var tls_capability_memo: ?*CapabilityMemo = null;

/// Active vnc_batch shared deadline (0 outside a batch). Tools with bounded
/// helper waits (such as vnc_wait_for_window) clamp their agent-side timeout
/// against this so a batch step returns before the server's hard deadline.
threadlocal var tls_batch_deadline_ns: u64 = 0;

/// A negotiation outcome for one stream generation. entry is set for a
/// validated or legacy-unsupported response (retained); generation is set for
/// any response received, including an uncached invalid reply that allows
/// ungated dispatch only on that same stream generation.
const CapabilityDecision = struct {
    entry: ?*capabilities_mod.Cache.Entry = null,
    generation: ?u32 = null,
};

pub fn beginCallTracking(cancel: ?*CallCancel) void {
    tls_cancel = cancel;
}

/// True when the tool call running on this thread has been cancelled or its
/// absolute monotonic deadline has expired.
fn callCancelled() bool {
    const c = tls_cancel orelse return false;
    if (c.isCancelled()) return true;
    return c.deadline_ns != 0 and monotonic.nowNs() >= c.deadline_ns;
}

fn nowNs() u64 {
    return monotonic.nowNs();
}

fn deadlineExpired(deadline_ns: u64) bool {
    return deadline_ns != 0 and monotonic.nowNs() >= deadline_ns;
}

/// Hard deadline for a bounded multi-step tool call: the server-provided
/// budget when present, otherwise a local default. Multi-step input tools
/// check this before each helper request so confirmed work is returned
/// before the server's hard timeout.
fn toolDeadlineNs(default_budget_ns: u64) u64 {
    if (tls_cancel) |c| {
        if (c.deadline_ns != 0) return c.deadline_ns;
    }
    return nowNs() + default_budget_ns;
}

fn deadlineRemainingNs(deadline_ns: u64) u64 {
    const now = nowNs();
    return if (deadline_ns > now) deadline_ns - now else 0;
}

/// Helper receive timeout in whole seconds that expires before the tool
/// deadline. Null means less than one second remains; callers must not start
/// new helper work.
fn helperTimeoutForDeadline(deadline_ns: u64) ?u32 {
    const secs = deadlineRemainingNs(deadline_ns) / std.time.ns_per_s;
    if (secs == 0) return null;
    return @intCast(@min(secs, @as(u64, helper.DEFAULT_READ_TIMEOUT_SECS)));
}

const multi_step_budget_ns: u64 = 55 * std.time.ns_per_s;
const rfb_click_pacing_ns: u64 = 50 * std.time.ns_per_ms;
const rfb_wheel_pacing_ns: u64 = 20 * std.time.ns_per_ms;
const rfb_stateful_reserve_ns: u64 = 100 * std.time.ns_per_ms;

/// Tracks keys whose down event was accepted on the RFB wire. Releases are
/// attempted in reverse order on normal completion or bounded cleanup grace
/// on any error path; cleanup failure retires the client stream.
const RfbKeyTracker = struct {
    client: *rfb_client.Client,
    down: [8]u32 = undefined,
    down_count: usize = 0,

    fn press(self: *RfbKeyTracker, key_code: u32) !void {
        try self.client.sendKeyEvent(key_code, true);
        if (self.down_count < self.down.len) {
            self.down[self.down_count] = key_code;
            self.down_count += 1;
        }
    }

    fn release(self: *RfbKeyTracker, key_code: u32) !void {
        try self.client.sendKeyEvent(key_code, false);
        var i = self.down_count;
        while (i > 0) {
            i -= 1;
            if (self.down[i] == key_code) {
                var j = i;
                while (j + 1 < self.down_count) : (j += 1) self.down[j] = self.down[j + 1];
                self.down_count -= 1;
                break;
            }
        }
    }

    fn cleanup(self: *RfbKeyTracker) bool {
        var all_ok = true;
        var i = self.down_count;
        while (i > 0) {
            i -= 1;
            self.client.sendKeyReleaseCleanup(self.down[i]) catch {
                all_ok = false;
            };
        }
        self.down_count = 0;
        // A latched cancellation retires the stream even after successful
        // releases so the cancelled generation is never handed out again.
        if (!all_ok or self.client.isCancelRequested()) self.client.retire();
        return all_ok;
    }
};

fn rfbPreInputExpired(deadline_ns: u64) bool {
    return deadlineRemainingNs(deadline_ns) <= rfb_stateful_reserve_ns or callCancelled();
}

fn rfbPointerReleaseCleanup(client: *rfb_client.Client, x: u16, y: u16) bool {
    client.sendPointerReleaseCleanup(x, y) catch {
        client.retire();
        return false;
    };
    if (client.isCancelRequested()) client.retire();
    return true;
}

/// True when the given cancellation record (if any) has latched. Pool code
/// takes the record explicitly so it can check a call's latch without
/// thread-local state.
fn recordCancelled(cancel: ?*CallCancel) bool {
    const c = cancel orelse return false;
    if (c.isCancelled()) return true;
    return c.deadline_ns != 0 and monotonic.nowNs() >= c.deadline_ns;
}

/// Pre-send abort check handed to the helper transport (see
/// helper.AbortCheck): a call cancelled while the connection was being
/// established must not deliver its request.
fn helperAbortCheck(ctx: ?*anyopaque) bool {
    _ = ctx;
    return callCancelled();
}

fn deliveryFrameStarted(ctx: ?*anyopaque) void {
    const raw = ctx orelse return;
    const cancel: *CallCancel = @ptrCast(@alignCast(raw));
    cancel.delivery_started.store(true, .release);
    cancel.frame_write_in_progress.store(true, .release);
}

fn deliveryFrameFinished(ctx: ?*anyopaque) void {
    const raw = ctx orelse return;
    const cancel: *CallCancel = @ptrCast(@alignCast(raw));
    cancel.frame_write_in_progress.store(false, .release);
}

/// True when the given cancellation record tracks this client. The record
/// is passed explicitly (not read from thread-local state) so pool code and
/// its tests can name the call whose ownership is being checked.
fn isTrackedBy(cancel: ?*CallCancel, client: *rfb_client.Client) bool {
    const c = cancel orelse return false;
    c.mutex.lock();
    defer c.mutex.unlock();
    for (c.rfbs.items) |t| {
        if (t == client) return true;
    }
    return false;
}

/// Register a helper connection in the calling call's cancellation list.
/// Fail closed: a pooled connection the record does not track cannot be
/// cancelled, so the caller must fail the call instead of serving it on a
/// connection a timeout would leave running.
fn trackHelperConn(conn: *helper.HelperConnection) !void {
    const c = tls_cancel orelse return;
    c.mutex.lock();
    defer c.mutex.unlock();
    for (c.helpers.items) |tracked| {
        if (tracked == conn) return;
    }
    c.helpers.append(global_allocator, conn) catch return error.OutOfMemory;
}

/// Register a client in a call's cancellation list (one entry per client
/// per call). Used by ConnectionPool.acquire under the pool mutex: the
/// cancellation mutex nests inside the pool mutex there, the order
/// isTrackedBy already established.
fn trackRfbClientIn(cancel: ?*CallCancel, client: *rfb_client.Client) !void {
    const c = cancel orelse return;
    c.mutex.lock();
    defer c.mutex.unlock();
    for (c.rfbs.items) |t| {
        if (t == client) return;
    }
    c.rfbs.append(global_allocator, client) catch return error.OutOfMemory;
}

// ---- Detached-worker accounting ----
// A worker detached after the R6 timeout keeps running (and using the
// registry and the pools) until it unwinds. Shutdown waits for those
// workers; if one refuses to stop, the caller leaks the shared state
// instead of freeing it under the worker.
var detached_mutex = std.Thread.Mutex{};
var detached_count: u32 = 0;

pub fn detachedWorkerStarted() void {
    detached_mutex.lock();
    detached_count += 1;
    detached_mutex.unlock();
}

pub fn detachedWorkerFinished() void {
    detached_mutex.lock();
    if (detached_count > 0) detached_count -= 1;
    detached_mutex.unlock();
}

/// Wait until every detached worker finished. Returns false when
/// `timeout_ns` elapsed with workers still running.
pub fn quiesceDetachedWorkers(timeout_ns: u64) bool {
    const deadline = @as(u64, @intCast(std.time.nanoTimestamp())) + timeout_ns;
    while (true) {
        detached_mutex.lock();
        const count = detached_count;
        detached_mutex.unlock();
        if (count == 0) return true;
        if (@as(u64, @intCast(std.time.nanoTimestamp())) >= deadline) return false;
        std.Thread.sleep(5 * std.time.ns_per_ms);
    }
}

pub const ConnectionPool = struct {
    /// Heap-allocated clients: pointers handed to workers stay valid even
    /// when a later connect rehashes the map.
    entries: std.StringHashMap(*rfb_client.Client),
    allocator: std.mem.Allocator,
    /// Guards the map and every client's pool_refs. Tool calls are normally
    /// serialized by the dispatcher, but a worker detached after the R6
    /// timeout can overlap the next call.
    mutex: std.Thread.Mutex = .{},

    pub fn init(allocator: std.mem.Allocator) ConnectionPool {
        return ConnectionPool{
            .entries = std.StringHashMap(*rfb_client.Client).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *ConnectionPool) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.*.disconnect();
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.entries.deinit();
    }

    /// Drop the lease an active request took on a client (acquire took it;
    /// the call's cancellation record releases it at teardown). When the
    /// last reference goes away (the map slot was already replaced while the
    /// request held the client), the client is destroyed here.
    pub fn release(self: *ConnectionPool, client: *rfb_client.Client) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (client.pool_refs == 0) return; // defensive: nothing to release
        client.pool_refs -= 1;
        if (client.pool_refs == 0 and self.notInMap(client)) {
            client.disconnect();
            self.allocator.destroy(client);
        }
    }

    fn notInMap(self: *ConnectionPool, client: *rfb_client.Client) bool {
        var it = self.entries.valueIterator();
        while (it.next()) |slot| {
            if (slot.* == client) return false;
        }
        return true;
    }

    /// Connection state for an endpoint, read under the pool mutex.
    pub fn isConnected(self: *ConnectionPool, ep_id: []const u8) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.entries.get(ep_id)) |c| return c.connected.load(.acquire);
        return false;
    }

    /// Record a pointer estimate on the endpoint's live client, under the
    /// pool mutex: the client pointer never escapes the lock, so a
    /// concurrent cancellation shutdown and slot replacement can never free
    /// it mid-update. No-op when no healthy client is connected for the
    /// endpoint. Used to keep pointer estimates in sync after
    /// helper-driven input without forcing an RFB connection no tool path
    /// needs, and without exposing an unleased pointer to callers. The
    /// estimate itself is atomic on the client, so a lease holder
    /// compositing a capture concurrently reads a consistent position.
    pub fn notePointerEstimate(self: *ConnectionPool, ep: *const registry_mod.Endpoint, x: u16, y: u16) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.entries.getPtr(ep.id)) |slot| {
            const client = slot.*;
            if (client.connected.load(.acquire)) client.setPointerEstimate(x, y);
        }
    }

    /// Look up the endpoint's client, connect if needed, and lease it for
    /// the calling call — atomically, so two calls can never acquire the
    /// same client and a tracked client can never escape unleased. DNS, TCP
    /// connect and the RFB handshake run outside the pool mutex: the slot is
    /// reserved with the handshaking flag for the duration, so a concurrent
    /// caller gets Busy instead of connecting a second client, and a slow
    /// endpoint cannot block acquisitions for unrelated ones.
    ///
    /// `cancel` is the calling call's cancellation record (null for callers
    /// that do not track cancellations). A tracked client is leased and
    /// registered for cancellation shutdown before the handshake runs, so a
    /// timeout arriving mid-handshake reaches the socket. Registration and
    /// acquisition are transactional: a tracking allocation failure rolls
    /// the lease back instead of stranding it.
    pub fn acquire(self: *ConnectionPool, ep: *const registry_mod.Endpoint, cancel: ?*CallCancel) !*rfb_client.Client {
        if (!ep.vncEnabled()) return error.VncNotConfigured;
        if (recordCancelled(cancel)) return error.CallCancelled;
        self.mutex.lock();
        if (recordCancelled(cancel)) {
            self.mutex.unlock();
            return error.CallCancelled;
        }
        if (self.entries.getPtr(ep.id)) |slot| {
            const client = slot.*;
            if (client.handshaking.load(.acquire)) {
                // A connect is in flight for this endpoint.
                self.mutex.unlock();
                return error.Busy;
            }
            if (client.connected.load(.acquire)) {
                // Exclusive request ownership: a client leased by another
                // (possibly detached) request is not handed out again. A call
                // may reacquire its own client without tripping this.
                if (client.pool_refs > 1 and !isTrackedBy(cancel, client)) {
                    self.mutex.unlock();
                    return error.Busy;
                }
                // Lease atomically with the lookup: a caller paused between
                // lookup and lease cannot let a second call acquire the same
                // client. One lease per client per call; callers without a
                // cancellation record take no lease (the map slot is the
                // only reference).
                if (cancel != null and !isTrackedBy(cancel, client)) client.pool_refs += 1;
                // Register for cancellation shutdown in the same critical
                // section. A tracking failure must not strand the lease
                // (Busy forever, never released by teardown), so roll it
                // back and fail the call.
                trackRfbClientIn(cancel, client) catch {
                    if (client.pool_refs > 0) client.pool_refs -= 1;
                    self.mutex.unlock();
                    return error.OutOfMemory;
                };
                client.setReadDeadline(if (cancel) |c| c.deadline_ns else 0);
                self.mutex.unlock();
                return client;
            }
            // Dead socket.
            if (client.pool_refs > 1) {
                // Leased by a request that may still hold the pointer: it can
                // be neither destroyed nor handed out. The reservation takes
                // the map slot (dropping the dead client's map reference);
                // the old client is destroyed by the last lease release. A
                // failed connect leaves its refcount untouched.
                const reserved = self.reserveSlot(ep, client) catch |err| {
                    self.mutex.unlock();
                    return err;
                };
                return self.finishReservation(ep, reserved, cancel);
            }
            client.disconnect();
            self.allocator.destroy(client);
            _ = self.entries.remove(ep.id);
        }

        const reserved = self.reserveSlot(ep, null) catch |err| {
            self.mutex.unlock();
            return err;
        };
        return self.finishReservation(ep, reserved, cancel);
    }

    /// Lease and track a fresh reservation for the calling call (caller
    /// holds self.mutex), then unlock and connect. Tracking happens before
    /// the handshake so a cancellation arriving mid-handshake reaches the
    /// reservation's socket; a tracking allocation failure rolls the lease
    /// back instead of stranding it.
    fn finishReservation(self: *ConnectionPool, ep: *const registry_mod.Endpoint, reserved: *rfb_client.Client, cancel: ?*CallCancel) !*rfb_client.Client {
        if (cancel != null) {
            reserved.pool_refs += 1;
            trackRfbClientIn(cancel, reserved) catch {
                reserved.pool_refs -= 1;
                self.retireReservationLocked(reserved);
                self.mutex.unlock();
                return error.OutOfMemory;
            };
        }
        self.mutex.unlock();
        return self.connectReserved(ep, reserved, cancel);
    }

    /// Connect-and-acquire without a cancellation record (callers that do
    /// not track cancellations; tests).
    pub fn getOrConnect(self: *ConnectionPool, ep: *const registry_mod.Endpoint) !*rfb_client.Client {
        return self.acquire(ep, null);
    }

    /// Reserve the endpoint's slot with a fresh handshaking client. Caller
    /// holds self.mutex. `old` is a dead client being replaced: its map
    /// reference drops here and it is destroyed by the last lease release.
    /// Run connectReserved to fill the reservation.
    fn reserveSlot(self: *ConnectionPool, ep: *const registry_mod.Endpoint, old: ?*rfb_client.Client) !*rfb_client.Client {
        const client = try self.allocator.create(rfb_client.Client);
        errdefer self.allocator.destroy(client);
        // No socket yet: the reservation carries no stream at all (absence is
        // explicit, so teardown never closes an invalid descriptor) until
        // connectReserved publishes the connected one.
        client.* = .{ .allocator = self.allocator };
        client.handshaking.store(true, .release);
        client.pool_refs = 1; // the map slot holds the first reference
        try self.entries.put(ep.id, client);
        // Drop the replaced dead client's map reference only once the
        // reservation is actually in the slot: a failed put must leave the
        // old client's accounting untouched.
        if (old) |o| o.pool_refs -= 1;
        return client;
    }

    /// Retire a reservation that failed to connect: leave it in the slot as
    /// a dead entry (cancellation records still tracking it stay valid) and
    /// clear the handshaking flag so the next caller replaces it.
    fn retireReservation(self: *ConnectionPool, reserved: *rfb_client.Client) void {
        self.mutex.lock();
        self.retireReservationLocked(reserved);
        self.mutex.unlock();
    }

    /// retireReservation without the lock; caller holds self.mutex.
    fn retireReservationLocked(self: *ConnectionPool, reserved: *rfb_client.Client) void {
        _ = self;
        // Single synchronized transition: not handshaking, not connected,
        // socket torn down, and marked shut down so a late publish or ready
        // transition can never revive a reservation that failed to connect.
        reserved.retire();
    }

    /// Connect and handshake a reserved client, outside the pool mutex. On
    /// success the reservation is live (connected, handshaking cleared) and
    /// returned. On failure the reservation is retired as a dead entry.
    fn connectReserved(self: *ConnectionPool, ep: *const registry_mod.Endpoint, reserved: *rfb_client.Client, cancel: ?*CallCancel) !*rfb_client.Client {
        // A call cancelled before connecting must not connect.
        if (recordCancelled(cancel)) {
            self.retireReservation(reserved);
            return error.CallCancelled;
        }

        // Read password if configured
        var password: ?[]u8 = null;
        defer if (password) |pw| self.allocator.free(pw);
        const deadline_ns: u64 = if (cancel) |c| c.deadline_ns else 0;

        if (ep.password_file.len > 0) {
            password = (if (deadline_ns != 0)
                registry_mod.Registry.readPasswordDeadline(self.allocator, ep.password_file, deadline_ns)
            else
                registry_mod.Registry.readPassword(self.allocator, ep.password_file)) catch |err| {
                log.warn("failed to read password for {s}: {}", .{ ep.id, err });
                self.retireReservation(reserved);
                if (recordCancelled(cancel) or err == error.ReadTimeout) return error.CallCancelled;
                return error.AuthFailed;
            };
            // The credential read can block (slow storage, a named-pipe
            // fixture): recheck the latch before the blocking connect so a
            // cancelled call never opens a TCP connection after its timeout
            // result.
            if (recordCancelled(cancel)) {
                self.retireReservation(reserved);
                return error.CallCancelled;
            }
        }

        const pw_slice: ?[]const u8 = if (password) |pw| pw else null;

        log.info("connecting to {s} ({s}:{d})", .{ ep.id, ep.host, ep.port });

        // TCP connect outside the shared mutex: a blocked host must not
        // wedge acquisitions for every other endpoint.
        const fresh = if (deadline_ns != 0)
            rfb_client.Client.connect_socket_deadline(self.allocator, ep.host, ep.port, deadline_ns)
        else
            rfb_client.Client.connect_socket(self.allocator, ep.host, ep.port);
        const fresh_client = fresh catch |err| {
            log.warn("connection failed for {s}: {}", .{ ep.id, err });
            self.retireReservation(reserved);
            // A cancellation/deadline that fired during the connect owns the outcome.
            return if (recordCancelled(cancel)) error.CallCancelled else err;
        };

        // Publish the live socket into the reservation before the handshake:
        // a cancellation shutdown arriving mid-handshake reaches it. The
        // publication is a single synchronized transition (the client's
        // stream_mutex): a cancellation that already shut the reservation
        // down closes the fresh socket here instead of leaving it to linger,
        // and the call fails. connect_socket always installs its socket.
        reserved.read_deadline_ns = deadline_ns;
        if (!reserved.publishStream(fresh_client.stream.?)) {
            self.retireReservation(reserved);
            return error.CallCancelled;
        }

        // A cancellation that latched while the socket was being established
        // but whose shutdown has not reached the reservation yet: close the
        // live socket here so it does not linger, then fail the call.
        if (recordCancelled(cancel)) {
            reserved.disconnect();
            self.retireReservation(reserved);
            return error.CallCancelled;
        }

        // Handshake outside the mutex.
        reserved.start_handshake(pw_slice) catch |err| {
            log.warn("handshake failed for {s}: {}", .{ ep.id, err });
            // start_handshake already tore the client down (socket closed);
            // a cancellation that fired during the handshake owns the
            // outcome, any other failure surfaces as-is.
            self.retireReservation(reserved);
            return if (recordCancelled(cancel)) error.CallCancelled else err;
        };
        return reserved;
    }
};

pub const HelperPool = struct {
    /// Heap-allocated connections: pointers handed to workers stay valid
    /// even when a later create rehashes the map.
    entries: std.StringHashMap(*helper.HelperConnection),
    allocator: std.mem.Allocator,
    /// Guards the map (see ConnectionPool).
    mutex: std.Thread.Mutex = .{},
    /// Validated WinMCP capability responses cached per endpoint id.
    capabilities: capabilities_mod.Cache,

    pub fn init(allocator: std.mem.Allocator) HelperPool {
        return HelperPool{
            .entries = std.StringHashMap(*helper.HelperConnection).init(allocator),
            .allocator = allocator,
            .capabilities = capabilities_mod.Cache.init(allocator),
        };
    }

    pub fn deinit(self: *HelperPool) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.entries.deinit();
        self.capabilities.deinit();
    }

    pub fn getOrCreate(self: *HelperPool, ep: *const registry_mod.Endpoint, password: ?[]const u8) !*helper.HelperConnection {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.entries.getPtr(ep.id)) |slot| return slot.*;

        const conn = try self.allocator.create(helper.HelperConnection);
        errdefer self.allocator.destroy(conn);
        conn.* = try helper.HelperConnection.init(self.allocator, ep.host, ep.helper_port, password);
        errdefer conn.deinit();
        conn.endpoint_id = try self.allocator.dupe(u8, ep.id);
        try self.entries.put(ep.id, conn);
        return conn;
    }
};

pub fn setup(allocator: std.mem.Allocator, reg: *registry_mod.Registry, pool: *ConnectionPool, h_pool: *HelperPool) void {
    global_allocator = allocator;
    global_registry = reg;
    connections = pool;
    helper_connections = h_pool;
}

fn getEndpoint(arguments: ?JsonValue) !*const registry_mod.Endpoint {
    const reg = global_registry orelse return error.FramebufferNotReady;

    if (arguments) |args| {
        if (args == .object) {
            if (args.object.get("endpoint")) |ep_val| {
                if (ep_val == .string) {
                    if (reg.getById(ep_val.string)) |ep| return ep;
                    return error.ConnectionFailed;
                }
            }
        }
    }

    return reg.getDefault() orelse return error.ConnectionFailed;
}

/// Acquisition result for an RFB fallback after the agent path declined or
/// was unavailable. `not_configured` is distinct from an acquisition failure
/// so tools can report that this endpoint has no VNC fallback instead of
/// surfacing a raw internal error.
const RfbFallbackOutcome = union(enum) {
    client: *rfb_client.Client,
    not_configured,
    deadline_expired,
    cancelled,
    failed: anyerror,
};

/// Desktop backend selection and fallback boundary. Tools and resources
/// select the WinMCP agent path first, then use this interface for the
/// endpoint's RFB backend when VNC is configured. Direct pool/client access
/// stays inside these methods.
const DesktopBackend = struct {
    endpoint: *const registry_mod.Endpoint,
    arguments: ?JsonValue,

    fn init(arguments: ?JsonValue) !DesktopBackend {
        return .{ .endpoint = try getEndpoint(arguments), .arguments = arguments };
    }

    fn forEndpoint(ep: *const registry_mod.Endpoint, arguments: ?JsonValue) DesktopBackend {
        return .{ .endpoint = ep, .arguments = arguments };
    }

    fn rfbFallbackConfigured(self: DesktopBackend) bool {
        return self.endpoint.vncEnabled() and connections != null;
    }

    fn acquireRfb(self: DesktopBackend) !*rfb_client.Client {
        const pool = connections orelse return error.ConnectionFailed;
        if (!self.endpoint.vncEnabled()) return error.VncNotConfigured;
        // A call cancelled before it acquired anything must not acquire now.
        if (callCancelled()) return error.CallCancelled;
        // Lookup, lease and cancellation tracking happen atomically inside
        // acquire: a caller paused between lookup and lease cannot let a
        // second call acquire the same client, and a tracked client can never
        // escape unleased.
        const client = try pool.acquire(self.endpoint, tls_cancel);
        // Cancellation may have latched while connecting: fail before the
        // caller sends anything. The lease is released when the call's context
        // is destroyed.
        if (callCancelled()) return error.CallCancelled;
        return client;
    }

    fn acquireRfbFallback(self: DesktopBackend, deadline_ns: u64) RfbFallbackOutcome {
        if (!self.endpoint.vncEnabled()) return .not_configured;
        if (deadline_ns != 0 and deadlineExpired(deadline_ns))
            return .deadline_expired;
        if (callCancelled()) return .cancelled;
        const client = self.acquireRfb() catch |err| switch (err) {
            error.VncNotConfigured => return .not_configured,
            error.CallCancelled => return if (deadline_ns != 0 and deadlineExpired(deadline_ns))
                .deadline_expired
            else
                .cancelled,
            else => return .{ .failed = err },
        };
        return .{ .client = client };
    }

    fn rfbDimensions(self: DesktopBackend) !ScreenDims {
        const client = try self.acquireRfb();
        return .{ .w = client.width, .h = client.height };
    }

    fn rfbClipboardResource(self: DesktopBackend, allocator: std.mem.Allocator, deadline: u64) !ResourceContent {
        if (connections == null) return error.ResourceUnavailable;
        var cancel = CallCancel{};
        cancel.deadline_ns = deadline;
        beginCallTracking(&cancel);
        defer {
            beginCallTracking(null);
            cancel.deinit();
        }
        const client = self.acquireRfb() catch return error.ResourceUnavailable;
        // RFB is last-observed: consume already-queued messages so newer
        // clipboard observations supersede the cache, and return the cached
        // observation when the connection is healthy. Only wait for a first
        // observation when none is known.
        _ = client.drainQueuedServerMessages() catch return error.ResourceUnavailable;
        if (client.clipboardUnrepresentable()) return error.ResourceUnavailable;
        if (client.getClipboard() == null) {
            const generation_before = client.clipboardGeneration();
            client.requestUpdate(true) catch return error.ResourceUnavailable;
            const observed = client.waitForClipboardChange(generation_before, deadline) catch return error.ResourceUnavailable;
            if (!observed) return error.ResourceUnavailable;
            // Consume any already-queued follow-up observations before selecting
            // the newest complete value.
            _ = client.drainQueuedServerMessages() catch return error.ResourceUnavailable;
            if (client.clipboardUnrepresentable()) return error.ResourceUnavailable;
        }
        const text = client.getClipboard() orelse return error.ResourceUnavailable;
        return .{ .text = .{ .body = try latin1ToUtf8(allocator, text), .mime_type = "text/plain" } };
    }

    fn rfbScreenshotResource(self: DesktopBackend, allocator: std.mem.Allocator, deadline: u64) !ResourceContent {
        if (connections == null) return error.ResourceUnavailable;
        var cancel = CallCancel{};
        cancel.deadline_ns = deadline;
        beginCallTracking(&cancel);
        defer {
            beginCallTracking(null);
            cancel.deinit();
        }
        const client = self.acquireRfb() catch return error.ResourceUnavailable;
        var frame = client.screenshotCompositedWithHighlight(allocator, true) catch return error.ResourceUnavailable;
        defer frame.deinit();
        const jpeg = image.encodeJpeg(allocator, &frame, 90) catch return error.ResourceUnavailable;
        defer allocator.free(jpeg);
        const base64_encoder = std.base64.standard;
        const encoded_len = base64_encoder.Encoder.calcSize(jpeg.len);
        const encoded = try allocator.alloc(u8, encoded_len);
        errdefer allocator.free(encoded);
        _ = base64_encoder.Encoder.encode(encoded, jpeg);
        var meta_buf = std.ArrayList(u8){};
        errdefer meta_buf.deinit(allocator);
        const base = try std.fmt.allocPrint(allocator, "Resolution: {d}x{d} pixels", .{ frame.width, frame.height });
        defer allocator.free(base);
        try meta_buf.appendSlice(allocator, base);
        try appendRfbCursorSummary(allocator, &meta_buf, client, true);
        return .{ .image = .{ .base64 = encoded, .meta_text = try meta_buf.toOwnedSlice(allocator), .mime_type = "image/jpeg" } };
    }

    fn rfbMonitorScreenshotResource(
        self: DesktopBackend,
        allocator: std.mem.Allocator,
        monitor_index: u32,
        deadline: u64,
    ) !ResourceContent {
        if (connections == null) return error.ResourceUnavailable;
        var cancel = CallCancel{};
        cancel.deadline_ns = deadline;
        beginCallTracking(&cancel);
        defer {
            beginCallTracking(null);
            cancel.deinit();
        }
        const client = self.acquireRfb() catch return error.ResourceUnavailable;
        if (client.pointerEstimate() != null)
            client.enableCursorEncoding() catch return error.ResourceUnavailable;
        // One non-incremental frame establishes the screen layout and current
        // pixels; no full screenshot flush loop is needed for a crop.
        client.syncFullFrame() catch return error.ResourceUnavailable;
        const layout = client.screenLayout();
        var sx: u16 = 0;
        var sy: u16 = 0;
        const frame_dims = blk: {
            const fb = &(client.framebuffer orelse return error.ResourceUnavailable);
            break :blk .{ fb.width, fb.height };
        };
        var sw: u16 = frame_dims[0];
        var sh: u16 = frame_dims[1];
        if (layout.len == 0) {
            // A client without layout details still exposes monitor 0 as the
            // whole framebuffer (legacy single-screen semantics).
            if (monitor_index != 0) return error.ResourceNotFound;
        } else {
            if (monitor_index >= layout.len) return error.ResourceNotFound;
            const screen = layout[monitor_index];
            if (screen.width == 0 or screen.height == 0 or
                screen.x >= frame_dims[0] or screen.y >= frame_dims[1])
                return error.ResourceUnavailable;
            sx = screen.x;
            sy = screen.y;
            sw = @min(screen.width, frame_dims[0] - sx);
            sh = @min(screen.height, frame_dims[1] - sy);
        }
        if (sw == 0 or sh == 0) return error.ResourceUnavailable;
        var frame = client.compositedFramebufferWithHighlight(allocator, true) catch return error.ResourceUnavailable;
        defer frame.deinit();
        const jpeg = image.encodeJpegRegion(allocator, &frame, 90, sx, sy, sw, sh, 1.0) catch return error.ResourceUnavailable;
        defer allocator.free(jpeg);
        const encoded_len = std.base64.standard.Encoder.calcSize(jpeg.len);
        const encoded = try allocator.alloc(u8, encoded_len);
        errdefer allocator.free(encoded);
        _ = std.base64.standard.Encoder.encode(encoded, jpeg);
        const meta = try formatRfbMonitorScreenshotMeta(allocator, monitor_index, sx, sy, sw, sh, frame.width, frame.height, client);
        return .{ .image = .{ .base64 = encoded, .meta_text = meta, .mime_type = "image/jpeg" } };
    }
};

fn getClient(arguments: ?JsonValue) !*rfb_client.Client {
    const backend = try DesktopBackend.init(arguments);
    return backend.acquireRfb();
}

fn acquireRfbFallback(arguments: ?JsonValue, deadline_ns: u64) RfbFallbackOutcome {
    const backend = DesktopBackend.init(arguments) catch |err| return .{ .failed = err };
    return backend.acquireRfbFallback(deadline_ns);
}

fn rfbFallbackReason(allocator: std.mem.Allocator, outcome: RfbFallbackOutcome) ![]u8 {
    return switch (outcome) {
        .not_configured => try allocator.dupe(u8, "no VNC fallback is configured for this endpoint"),
        .deadline_expired => try allocator.dupe(u8, "the tool deadline expired during RFB acquisition"),
        .cancelled => try allocator.dupe(u8, "the call was cancelled during RFB acquisition"),
        .failed => |err| try std.fmt.allocPrint(allocator, "RFB acquisition failed ({s})", .{@errorName(err)}),
        .client => try allocator.dupe(u8, "RFB fallback is available"),
    };
}

fn rfbFallbackError(
    allocator: std.mem.Allocator,
    action: []const u8,
    consequence: []const u8,
    outcome: RfbFallbackOutcome,
) !JsonValue {
    const reason = try rfbFallbackReason(allocator, outcome);
    defer allocator.free(reason);
    const msg = try std.fmt.allocPrint(allocator, "ERROR: {s} because {s}. {s}", .{ action, reason, consequence });
    defer allocator.free(msg);
    return errorTextContent(allocator, msg);
}

/// Record a pointer position established outside RFB (a successful
/// helper-driven move, click or drag in framebuffer coordinates) so the
/// RFB overlay estimate does not keep pointing at a stale position. No-op
/// when no client is connected for the endpoint. The helper reply only
/// echoes the requested coordinates, so this remains an estimate, never a
/// measured position. The update goes through the pool so the client
/// pointer never escapes the pool mutex.
fn noteExternalPointerMove(arguments: ?JsonValue, x: u16, y: u16) void {
    const pool = connections orelse return;
    const ep = getEndpoint(arguments) catch return;
    pool.notePointerEstimate(ep, x, y);
}

/// Classification of a WinMCP reply. Only an explicit status=error with the
/// exact "Unknown command: <requested>" message is safe for fallback; any
/// malformed or nonconforming reply leaves a mutating command's outcome
/// unknown.
const HelperReplyClass = enum { ok, rejected, unknown_command, invalid };

fn helperClassifyParsedReply(root: std.json.ObjectMap, command: []const u8) HelperReplyClass {
    const status = if (root.get("status")) |s| (if (s == .string) s.string else null) else null;
    if (status == null) return .invalid;
    if (std.mem.eql(u8, status.?, "ok")) return .ok;
    if (!std.mem.eql(u8, status.?, "error")) return .invalid;
    const msg = if (root.get("message")) |m| (if (m == .string) m.string else null) else null;
    if (msg == null) return .invalid;
    const prefix = "Unknown command: ";
    if (std.mem.startsWith(u8, msg.?, prefix) and
        std.mem.eql(u8, msg.?[prefix.len..], command))
        return .unknown_command;
    return .rejected;
}

fn helperClassifyReply(allocator: std.mem.Allocator, resp: []const u8, command: []const u8) HelperReplyClass {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, resp, .{
        .ignore_unknown_fields = true,
    }) catch return .invalid;
    defer parsed.deinit();
    const root = if (parsed.value == .object) parsed.value.object else return .invalid;
    return helperClassifyParsedReply(root, command);
}

/// True when a WinMCP screenshot error is specifically about cursor
/// composition (legacy DLL without the export, rotated output, or cursor
/// scope/shape failure). Other capture errors must not trigger a raw retry.
fn helperCursorComposeRejected(allocator: std.mem.Allocator, resp: []const u8) bool {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, resp, .{
        .ignore_unknown_fields = true,
    }) catch return false;
    defer parsed.deinit();
    const root = if (parsed.value == .object) parsed.value.object else return false;
    const status = if (root.get("status")) |s| (if (s == .string) s.string else null) else null;
    if (status == null or !std.mem.eql(u8, status.?, "error")) return false;
    const msg = if (root.get("message")) |m| (if (m == .string) m.string else null) else null;
    if (msg == null) return false;
    return std.mem.eql(u8, msg.?, "Requested cursor mode requires native DLL cursor support") or
        std.mem.eql(u8, msg.?, "Cursor capture request failed (DPI scope, rotation, or pointer shape error)");
}

fn getBoolFlag(obj: std.json.ObjectMap, key: []const u8, default: bool) bool {
    if (obj.get(key)) |v| {
        if (v == .bool) return v.bool;
    }
    return default;
}

fn getInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    if (obj.get(key)) |val| {
        return switch (val) {
            .integer => val.integer,
            .float => @intFromFloat(val.float),
            else => null,
        };
    }
    return null;
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    if (obj.get(key)) |val| {
        if (val == .string) return val.string;
    }
    return null;
}

fn getBool(obj: std.json.ObjectMap, key: []const u8) bool {
    if (obj.get(key)) |val| {
        if (val == .bool) return val.bool;
    }
    return false;
}

/// MCP resource content. Image resources carry a pre-encoded base64 image
/// plus metadata text; text resources carry one JSON or plain-text body.
pub const ResourceContent = union(enum) {
    image: struct {
        base64: []const u8,
        meta_text: []const u8,
        mime_type: []const u8,
    },
    text: struct {
        body: []const u8,
        mime_type: []const u8,
    },
};

const resource_budget_ns: u64 = 10 * std.time.ns_per_s;
/// Test-only override for the shared resource-read deadline.
pub var test_resource_budget_ns: ?u64 = null;

fn resourceBudgetNs() u64 {
    return test_resource_budget_ns orelse resource_budget_ns;
}

fn isEndpointUriUnreserved(ch: u8) bool {
    return (ch >= 'a' and ch <= 'z') or
        (ch >= 'A' and ch <= 'Z') or
        (ch >= '0' and ch <= '9') or
        ch == '-' or ch == '.' or ch == '_' or ch == '~';
}

fn hexDigit(ch: u8) ?u8 {
    // Canonical encoder emits uppercase hex only.
    if (ch >= '0' and ch <= '9') return ch - '0';
    if (ch >= 'A' and ch <= 'F') return ch - 'A' + 10;
    return null;
}

/// Canonical percent-encoding for endpoint IDs in resource URI authorities.
/// Simple IDs are unchanged; reserved bytes (`/`, quotes, spaces, `%`, ...)
/// are encoded so listings stay valid URIs and round-trip exactly.
fn percentEncodeEndpointId(allocator: std.mem.Allocator, id: []const u8) ![]u8 {
    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    const hex = "0123456789ABCDEF";
    for (id) |ch| {
        if (isEndpointUriUnreserved(ch)) {
            try out.append(allocator, ch);
        } else {
            try out.append(allocator, '%');
            try out.append(allocator, hex[ch >> 4]);
            try out.append(allocator, hex[ch & 0x0f]);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn percentDecodeEndpointId(allocator: std.mem.Allocator, encoded: []const u8) ![]u8 {
    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < encoded.len) {
        const ch = encoded[i];
        if (ch == '%') {
            if (i + 2 >= encoded.len) return error.InvalidEndpointUri;
            const hi = hexDigit(encoded[i + 1]) orelse return error.InvalidEndpointUri;
            const lo = hexDigit(encoded[i + 2]) orelse return error.InvalidEndpointUri;
            const decoded = (hi << 4) | lo;
            // Unreserved bytes must be emitted literally by the canonical
            // encoder; accepting %61 here would admit noncanonical aliases.
            if (isEndpointUriUnreserved(decoded)) return error.InvalidEndpointUri;
            try out.append(allocator, decoded);
            i += 3;
        } else if (isEndpointUriUnreserved(ch)) {
            try out.append(allocator, ch);
            i += 1;
        } else {
            return error.InvalidEndpointUri;
        }
    }
    if (out.items.len == 0) return error.InvalidEndpointUri;
    return out.toOwnedSlice(allocator);
}

/// Classic RFB ServerCutText carries ISO-8859-1 bytes; convert to UTF-8
/// before placing clipboard text in a JSON/MCP string.
fn latin1ToUtf8(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, bytes.len);
    for (bytes) |ch| {
        if (ch < 0x80) {
            try out.append(allocator, ch);
        } else {
            try out.append(allocator, 0xC0 | (ch >> 6));
            try out.append(allocator, 0x80 | (ch & 0x3F));
        }
    }
    return out.toOwnedSlice(allocator);
}

fn appendJsonString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    const escaped = try helper.jsonEscape(allocator, text);
    defer allocator.free(escaped);
    try out.append(allocator, '"');
    try out.appendSlice(allocator, escaped);
    try out.append(allocator, '"');
}

fn appendResourceDescriptor(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    first: *bool,
    uri: []const u8,
    name: []const u8,
    description: []const u8,
    mime_type: []const u8,
) !void {
    if (!first.*) try out.append(allocator, ',');
    first.* = false;
    try out.appendSlice(allocator, "{\"uri\":");
    try appendJsonString(allocator, out, uri);
    try out.appendSlice(allocator, ",\"name\":");
    try appendJsonString(allocator, out, name);
    try out.appendSlice(allocator, ",\"description\":");
    try appendJsonString(allocator, out, description);
    try out.appendSlice(allocator, ",\"mimeType\":");
    try appendJsonString(allocator, out, mime_type);
    try out.append(allocator, '}');
}

fn appendResourceTemplate(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    first: *bool,
    uri_template: []const u8,
    name: []const u8,
    description: []const u8,
    mime_type: []const u8,
) !void {
    if (!first.*) try out.append(allocator, ',');
    first.* = false;
    try out.appendSlice(allocator, "{\"uriTemplate\":");
    try appendJsonString(allocator, out, uri_template);
    try out.appendSlice(allocator, ",\"name\":");
    try appendJsonString(allocator, out, name);
    try out.appendSlice(allocator, ",\"description\":");
    try appendJsonString(allocator, out, description);
    try out.appendSlice(allocator, ",\"mimeType\":");
    try appendJsonString(allocator, out, mime_type);
    try out.append(allocator, '}');
}

fn appendEndpointResourceDescriptor(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    first: *bool,
    base: []const u8,
    endpoint_id: []const u8,
    suffix: []const u8,
    label: []const u8,
    description: []const u8,
    mime_type: []const u8,
) !void {
    const uri = try std.fmt.allocPrint(allocator, "{s}{s}", .{ base, suffix });
    defer allocator.free(uri);
    const name = try std.fmt.allocPrint(allocator, "{s}: {s}", .{ label, endpoint_id });
    defer allocator.free(name);
    try appendResourceDescriptor(allocator, out, first, uri, name, description, mime_type);
}

const BrowserResourceListEntry = struct {
    suffix: []const u8,
    label: []const u8,
    description: []const u8,
    mime_type: []const u8,
};

const browser_resource_list_entries = [_]BrowserResourceListEntry{
    .{
        .suffix = "/browser/marionette",
        .label = "Browser state",
        .description = "Replaces former vnc_browser_state tool. Marionette shared session status and current tab (WinMCP browser_state).",
        .mime_type = "application/json",
    },
    .{
        .suffix = "/browser/marionette/screenshot",
        .label = "Browser screenshot",
        .description = "Replaces former vnc_browser_screenshot viewport mode. PNG screenshot of the browser viewport (WinMCP browser_screenshot).",
        .mime_type = "image/png",
    },
    .{
        .suffix = "/browser/devtools",
        .label = "Browser devtools",
        .description = "Replaces former vnc_browser_devtools action=state. Firefox devtools attachment state, current tab and capture buffers (WinMCP rdp_state).",
        .mime_type = "application/json",
    },
    .{
        .suffix = "/browser/tabs",
        .label = "Browser tabs",
        .description = "Replaces former vnc_browser_devtools action=tabs. Open browser tabs with selected/attached markers (WinMCP rdp_tabs).",
        .mime_type = "application/json",
    },
    .{
        .suffix = "/browser/console",
        .label = "Browser console",
        .description = "Replaces former vnc_browser_console tool. Captured console messages, errors and lifecycle events (WinMCP rdp_console).",
        .mime_type = "application/json",
    },
    .{
        .suffix = "/browser/network",
        .label = "Browser network",
        .description = "Replaces former vnc_browser_network list mode. Captured network request summaries (WinMCP rdp_network).",
        .mime_type = "application/json",
    },
};

const BrowserResourceTemplate = struct {
    uri_template: []const u8,
    name: []const u8,
    description: []const u8,
    mime_type: []const u8,
};

const browser_resource_templates = [_]BrowserResourceTemplate{
    .{
        .uri_template = "desktop://{endpoint}/browser/marionette",
        .name = "Browser Marionette state",
        .description = "Replaces former vnc_browser_state tool. Shared Marionette session state and current tab (WinMCP browser_state). No query parameters.",
        .mime_type = "application/json",
    },
    .{
        .uri_template = "desktop://{endpoint}/browser/marionette/screenshot",
        .name = "Browser viewport screenshot",
        .description = "Replaces former vnc_browser_screenshot viewport mode. PNG screenshot of the browser viewport (WinMCP browser_screenshot). Optional port, timeout_ms.",
        .mime_type = "image/png",
    },
    .{
        .uri_template = "desktop://{endpoint}/browser/elements",
        .name = "Browser element query",
        .description = "Replaces former vnc_browser_find tool. Read-only Marionette element query; requires value and optional using (css|xpath|id|tag), all, port, timeout_ms. Returns handles for browser action tools.",
        .mime_type = "application/json",
    },
    .{
        .uri_template = "desktop://{endpoint}/browser/elements/{handle}/text",
        .name = "Browser element text",
        .description = "Replaces former vnc_browser_text tool. Rendered text of one Marionette element handle (WinMCP browser_text). Optional port, timeout_ms.",
        .mime_type = "application/json",
    },
    .{
        .uri_template = "desktop://{endpoint}/browser/elements/{handle}/screenshot",
        .name = "Browser element screenshot",
        .description = "Replaces former vnc_browser_screenshot element mode. PNG screenshot of one Marionette element handle (WinMCP browser_screenshot). Optional port, timeout_ms.",
        .mime_type = "image/png",
    },
    .{
        .uri_template = "desktop://{endpoint}/browser/devtools",
        .name = "Browser devtools state",
        .description = "Replaces former vnc_browser_devtools action=state. Devtools attachment state, current tab and capture buffers (WinMCP rdp_state). Optional connect, port, timeout_ms.",
        .mime_type = "application/json",
    },
    .{
        .uri_template = "desktop://{endpoint}/browser/tabs",
        .name = "Browser tabs",
        .description = "Replaces former vnc_browser_devtools action=tabs. Open browser tabs (WinMCP rdp_tabs). Optional port, timeout_ms.",
        .mime_type = "application/json",
    },
    .{
        .uri_template = "desktop://{endpoint}/browser/console",
        .name = "Browser console",
        .description = "Replaces former vnc_browser_console tool. Captured console messages and errors (WinMCP rdp_console). Optional since, limit, level, source, text, port, timeout_ms.",
        .mime_type = "application/json",
    },
    .{
        .uri_template = "desktop://{endpoint}/browser/network",
        .name = "Browser network",
        .description = "Replaces former vnc_browser_network list mode. Captured network request summaries (WinMCP rdp_network). Optional since, limit, url, method, failed, port, timeout_ms.",
        .mime_type = "application/json",
    },
    .{
        .uri_template = "desktop://{endpoint}/browser/network/{seq}",
        .name = "Browser network detail",
        .description = "Replaces former vnc_browser_network seq mode. One captured network request by seq (WinMCP rdp_network_detail). Optional body, body_max, port, timeout_ms.",
        .mime_type = "application/json",
    },
    .{
        .uri_template = "desktop://{endpoint}/browser/network/resource/{resource_id}",
        .name = "Browser network detail by resource id",
        .description = "Replaces former vnc_browser_network resource_id mode. One captured network request by resource_id (WinMCP rdp_network_detail). Optional body, body_max, port, timeout_ms.",
        .mime_type = "application/json",
    },
    .{
        .uri_template = "desktop://{endpoint}/browser/dom",
        .name = "Browser DOM query",
        .description = "Replaces former vnc_browser_dom tool. Read-only DOM query over the devtools inspector; requires selector and optional all, limit, selectors, html, html_max, port, timeout_ms.",
        .mime_type = "application/json",
    },
};

/// Dynamic MCP resources/list payload for configured endpoints and
/// protocols. The vnc://screenshot alias remains available for compatibility.
pub fn buildResourceList(allocator: std.mem.Allocator) ![]u8 {
    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    try out.append(allocator, '[');
    var first = true;
    try appendResourceDescriptor(
        allocator,
        &out,
        &first,
        "vnc://screenshot",
        "Desktop Screenshot",
        "Full-resolution screenshot of the default desktop endpoint (alias for desktop://<endpoint>/screenshot).",
        "image/jpeg",
    );
    if (global_registry) |reg| {
        for (reg.endpoints) |ep| {
            const encoded_id = try percentEncodeEndpointId(allocator, ep.id);
            defer allocator.free(encoded_id);
            const base = try std.fmt.allocPrint(allocator, "desktop://{s}", .{encoded_id});
            defer allocator.free(base);
            {
                const name = try std.fmt.allocPrint(allocator, "Desktop state: {s}", .{ep.id});
                defer allocator.free(name);
                try appendResourceDescriptor(allocator, &out, &first, base, name, "Composite endpoint, protocol, and live desktop state.", "application/json");
            }
            {
                const uri = try std.fmt.allocPrint(allocator, "{s}/features", .{base});
                defer allocator.free(uri);
                const name = try std.fmt.allocPrint(allocator, "Features: {s}", .{ep.id});
                defer allocator.free(name);
                try appendResourceDescriptor(allocator, &out, &first, uri, name, "Normalized desktop.features.v1 capability and feature map.", "application/json");
            }
            if (ep.winmcpEnabled() or ep.vncEnabled()) {
                const uri = try std.fmt.allocPrint(allocator, "{s}/screenshot", .{base});
                defer allocator.free(uri);
                const name = try std.fmt.allocPrint(allocator, "Desktop screenshot: {s}", .{ep.id});
                defer allocator.free(name);
                try appendResourceDescriptor(allocator, &out, &first, uri, name, "Current desktop screenshot (WinMCP agent DXGI when available, RFB fallback).", "image/jpeg");
            }
            if (ep.winmcpEnabled()) {
                {
                    const uri = try std.fmt.allocPrint(allocator, "{s}/windows", .{base});
                    defer allocator.free(uri);
                    const name = try std.fmt.allocPrint(allocator, "Windows: {s}", .{ep.id});
                    defer allocator.free(name);
                    try appendResourceDescriptor(allocator, &out, &first, uri, name, "Top-level window list from the WinMCP agent.", "application/json");
                }
                {
                    const uri = try std.fmt.allocPrint(allocator, "{s}/ui-tree", .{base});
                    defer allocator.free(uri);
                    const name = try std.fmt.allocPrint(allocator, "UI tree: {s}", .{ep.id});
                    defer allocator.free(name);
                    try appendResourceDescriptor(allocator, &out, &first, uri, name, "UI Automation tree snapshot from the WinMCP agent.", "application/json");
                }
                for (browser_resource_list_entries) |entry| {
                    try appendEndpointResourceDescriptor(
                        allocator,
                        &out,
                        &first,
                        base,
                        ep.id,
                        entry.suffix,
                        entry.label,
                        entry.description,
                        entry.mime_type,
                    );
                }
            }
            if (ep.winmcpEnabled() or ep.vncEnabled()) {
                const uri = try std.fmt.allocPrint(allocator, "{s}/clipboard", .{base});
                defer allocator.free(uri);
                const name = try std.fmt.allocPrint(allocator, "Clipboard: {s}", .{ep.id});
                defer allocator.free(name);
                try appendResourceDescriptor(allocator, &out, &first, uri, name, "Current desktop clipboard text.", "text/plain");
            }
        }
    }
    try out.append(allocator, ']');
    return out.toOwnedSlice(allocator);
}

/// MCP resources/templates/list payload for endpoint-parameterized desktop
/// resources. Agent-only templates are advertised only when at least one
/// configured endpoint enables WinMCP.
pub fn buildResourceTemplates(allocator: std.mem.Allocator) ![]u8 {
    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    var any_winmcp = global_registry == null;
    var any_capture = global_registry == null;
    if (global_registry) |reg| {
        for (reg.endpoints) |ep| {
            if (ep.winmcpEnabled()) any_winmcp = true;
            if (ep.winmcpEnabled() or ep.vncEnabled()) any_capture = true;
        }
    }
    try out.append(allocator, '[');
    var first = true;
    try appendResourceTemplate(allocator, &out, &first, "desktop://{endpoint}", "Desktop state", "Composite endpoint, protocol, and live desktop state.", "application/json");
    try appendResourceTemplate(allocator, &out, &first, "desktop://{endpoint}/features", "Features", "Normalized desktop.features.v1 capability and feature map.", "application/json");
    if (any_capture) {
        try appendResourceTemplate(allocator, &out, &first, "desktop://{endpoint}/screenshot", "Desktop screenshot", "Current desktop screenshot (WinMCP agent DXGI when available, RFB fallback).", "image/jpeg");
        try appendResourceTemplate(allocator, &out, &first, "desktop://{endpoint}/monitor/{n}/screenshot", "Monitor screenshot", "Zero-based monitor capture: WinMCP indexed capture or RFB ExtendedDesktopSize screen crop.", "image/jpeg");
    }
    if (any_winmcp) {
        try appendResourceTemplate(allocator, &out, &first, "desktop://{endpoint}/windows", "Window list", "Top-level window list from the WinMCP agent (desktop.windows.v1 or legacy v0).", "application/json");
        try appendResourceTemplate(allocator, &out, &first, "desktop://{endpoint}/windows/{window_id}", "Window detail", "Single window detail from a desktop.windows.v1 agent.", "application/json");
        try appendResourceTemplate(allocator, &out, &first, "desktop://{endpoint}/windows/{window_id}/screenshot", "Window screenshot", "Current bounds capture of one window (requires WinMCP window_capture).", "image/jpeg");
        try appendResourceTemplate(allocator, &out, &first, "desktop://{endpoint}/windows/{window_id}/ui-tree", "Window UI tree", "Bounded ui.v1 accessibility tree page for one window.", "application/json");
        try appendResourceTemplate(allocator, &out, &first, "desktop://{endpoint}/windows/{window_id}/ui-tree/{node_id}", "Window UI subtree", "Bounded ui.v1 accessibility subtree rooted at one node id.", "application/json");
        try appendResourceTemplate(allocator, &out, &first, "desktop://{endpoint}/ui-tree", "UI tree", "UI Automation tree snapshot from the WinMCP agent (ui.v1 page on ui_snapshot_v1 agents, legacy snapshot otherwise).", "application/json");
    }
    if (any_capture) {
        try appendResourceTemplate(allocator, &out, &first, "desktop://{endpoint}/clipboard", "Clipboard", "Current desktop clipboard text.", "text/plain");
    }
    if (any_winmcp) {
        for (browser_resource_templates) |entry| {
            try appendResourceTemplate(allocator, &out, &first, entry.uri_template, entry.name, entry.description, entry.mime_type);
        }
    }
    try out.append(allocator, ']');
    return out.toOwnedSlice(allocator);
}

fn endpointArguments(allocator: std.mem.Allocator, endpoint_id: []const u8) !JsonValue {
    var obj = std.json.ObjectMap.init(allocator);
    try obj.put("endpoint", JsonValue{ .string = endpoint_id });
    return JsonValue{ .object = obj };
}

const HelperJsonShape = enum { ui_tree };

fn validateUiTreeNode(value: JsonValue, depth: usize) bool {
    if (depth > 16) return false;
    if (value != .object) return false;
    const node = value.object;
    if (getString(node, "name") == null) return false;
    if (getString(node, "controlType") == null) return false;
    if (getString(node, "automationId") == null) return false;
    if (getString(node, "className") == null) return false;
    const enabled = node.get("isEnabled") orelse return false;
    if (enabled != .bool) return false;
    const geometry = [_][]const u8{ "x", "y", "w", "h" };
    for (geometry) |key| {
        const coordinate = node.get(key) orelse return false;
        if (coordinate != .integer) return false;
    }
    if (node.get("children")) |children| {
        if (children != .array) return false;
        if (children.array.items.len > 10000) return false;
        for (children.array.items) |child| {
            if (!validateUiTreeNode(child, depth + 1)) return false;
        }
    }
    return true;
}

fn helperJsonResource(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    arguments: JsonValue,
    command: []const u8,
    params: ?[]const u8,
    shape: HelperJsonShape,
    deadline: u64,
) !ResourceContent {
    if (!ep.winmcpEnabled()) return error.ResourceUnsupported;
    const timeout = helperTimeoutForDeadline(deadline) orelse return error.ResourceUnavailable;
    const response = callHelperWithDeadline(allocator, arguments, command, params, timeout, deadline) catch |err| {
        if (err == error.AgentCommandUnsupported or err == error.AgentNativeUnsupported) {
            return error.ResourceUnsupported;
        }
        return error.ResourceUnavailable;
    };
    const parsed = std.json.parseFromSlice(JsonValue, allocator, response, .{ .ignore_unknown_fields = true }) catch {
        allocator.free(response);
        return error.ResourceUnavailable;
    };
    defer parsed.deinit();
    const root = if (parsed.value == .object) parsed.value.object else {
        allocator.free(response);
        return error.ResourceUnavailable;
    };
    if (helperClassifyParsedReply(root, command) != .ok) {
        allocator.free(response);
        return error.ResourceUnavailable;
    }
    const data_value: ?JsonValue = if (root.get("data")) |d| (if (d == .object) d else null) else null;
    if (data_value == null) {
        allocator.free(response);
        return error.ResourceUnavailable;
    }
    switch (shape) {
        .ui_tree => {
            if (!validateUiTreeNode(data_value.?, 0)) {
                allocator.free(response);
                return error.ResourceUnavailable;
            }
        },
    }
    return .{ .text = .{ .body = response, .mime_type = "application/json" } };
}

fn readAgentClipboardResource(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    arguments: JsonValue,
    deadline: u64,
) !?ResourceContent {
    _ = ep;
    const timeout = helperTimeoutForDeadline(deadline) orelse return null;
    const response = callHelperWithDeadline(allocator, arguments, "clipboard_get", null, timeout, deadline) catch |err| {
        if (helperPreSendFailure(err)) return null;
        return error.ResourceUnavailable;
    };
    defer allocator.free(response);
    const parsed = std.json.parseFromSlice(JsonValue, allocator, response, .{ .ignore_unknown_fields = true }) catch return error.ResourceUnavailable;
    defer parsed.deinit();
    const root = if (parsed.value == .object) parsed.value.object else return error.ResourceUnavailable;
    switch (helperClassifyParsedReply(root, "clipboard_get")) {
        .ok => {
            const data = if (root.get("data")) |d| (if (d == .object) d.object else null) else null;
            const text = if (data) |d| (if (d.get("text")) |t| (if (t == .string) t.string else null) else null) else null;
            if (text == null) return error.ResourceUnavailable;
            return .{ .text = .{ .body = try allocator.dupe(u8, text.?), .mime_type = "text/plain" } };
        },
        .unknown_command => return null,
        .rejected, .invalid => return error.ResourceUnavailable,
    }
}

fn clipboardResource(allocator: std.mem.Allocator, ep: *const registry_mod.Endpoint, arguments: JsonValue, deadline: u64) !ResourceContent {
    const backend = DesktopBackend.forEndpoint(ep, arguments);
    if (ep.winmcpEnabled()) {
        if (try readAgentClipboardResource(allocator, ep, arguments, deadline)) |res| return res;
        // Helper unavailable/unknown command: fall back to RFB when
        // configured. clipboard_get is read-only, so no replay concern.
        if (!ep.vncEnabled()) return error.ResourceUnavailable;
    }
    if (backend.rfbFallbackConfigured())
        return backend.rfbClipboardResource(allocator, deadline);
    return error.ResourceUnavailable;
}

fn screenshotResource(allocator: std.mem.Allocator, ep: *const registry_mod.Endpoint, arguments: JsonValue, deadline: u64) !ResourceContent {
    const backend = DesktopBackend.forEndpoint(ep, arguments);
    if (ep.winmcpEnabled()) {
        switch (fetchAgentScreenshotRegionOutcome(allocator, arguments, 90, null, true, deadline)) {
            .data => |shot| {
                const meta = try formatAgentScreenshotMeta(allocator, null, shot, null, false);
                return .{ .image = .{ .base64 = shot.content_b64, .meta_text = meta, .mime_type = "image/jpeg" } };
            },
            .unsupported => {
                if (!ep.vncEnabled()) return error.ResourceUnsupported;
            },
            .unavailable => {},
        }
        if (!ep.vncEnabled()) return error.ResourceUnavailable;
    }
    if (backend.rfbFallbackConfigured())
        return backend.rfbScreenshotResource(allocator, deadline);
    return error.ResourceUnavailable;
}

const MonitorAgentOutcome = union(enum) {
    content: ResourceContent,
    not_found,
    unsupported,
    unavailable,
};

fn monitorScreenshotAgentResource(
    allocator: std.mem.Allocator,
    arguments: JsonValue,
    monitor_index: u32,
    deadline: u64,
) !MonitorAgentOutcome {
    const timeout = helperTimeoutForDeadline(deadline) orelse return .unavailable;
    const response = callHelperWithDeadline(allocator, arguments, "screen_info", null, timeout, deadline) catch |err| {
        if (err == error.AgentCommandUnsupported) return .unsupported;
        return .unavailable;
    };
    defer allocator.free(response);
    const parsed = std.json.parseFromSlice(JsonValue, allocator, response, .{ .ignore_unknown_fields = true }) catch return .unavailable;
    defer parsed.deinit();
    const root = if (parsed.value == .object) parsed.value.object else return .unavailable;
    switch (helperClassifyParsedReply(root, "screen_info")) {
        .ok => {},
        else => return .unavailable,
    }
    const data = if (root.get("data")) |d| (if (d == .object) d.object else null) else null;
    if (data == null) return .unavailable;
    const monitors = if (data.?.get("monitors")) |m| (if (m == .array) m.array else null) else null;
    if (monitors == null) return .unavailable;
    if (monitor_index >= monitors.?.items.len) return .not_found;
    const mon = if (monitors.?.items[monitor_index] == .object) monitors.?.items[monitor_index].object else return .unavailable;
    const mx = if (mon.get("x")) |v| (if (v == .integer) v.integer else null) else null;
    const my = if (mon.get("y")) |v| (if (v == .integer) v.integer else null) else null;
    const mw = if (mon.get("w")) |v| (if (v == .integer) v.integer else null) else null;
    const mh = if (mon.get("h")) |v| (if (v == .integer) v.integer else null) else null;
    if (mx == null or my == null or mw == null or mh == null or mw.? <= 0 or mh.? <= 0) return .unavailable;
    // Agents advertising native multi_monitor capture the selected monitor
    // directly by index (coordinates relative to that monitor). Older agents
    // keep the legacy virtual-desktop region crop.
    const shot = switch (fetchAgentScreenshotMonitorOutcome(allocator, arguments, 90, monitor_index, true, deadline)) {
        .data => |shot_data| shot_data,
        .unsupported => blk: {
            const region = [4]i64{ mx.?, my.?, mw.?, mh.? };
            break :blk switch (fetchAgentScreenshotRegionOutcome(allocator, arguments, 90, region, true, deadline)) {
                .data => |shot_data| shot_data,
                .unsupported => return .unsupported,
                .unavailable => return .unavailable,
            };
        },
        .unavailable => return .unavailable,
    };
    const meta = try formatAgentScreenshotMeta(allocator, null, shot, monitor_index, false);
    return .{ .content = .{ .image = .{ .base64 = shot.content_b64, .meta_text = meta, .mime_type = "image/jpeg" } } };
}

fn monitorScreenshotResource(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    arguments: JsonValue,
    monitor_index: u32,
    deadline: u64,
) !ResourceContent {
    if (ep.winmcpEnabled()) {
        switch (try monitorScreenshotAgentResource(allocator, arguments, monitor_index, deadline)) {
            .content => |res| return res,
            .not_found => return error.ResourceNotFound,
            .unsupported => if (!ep.vncEnabled()) return error.ResourceUnsupported,
            .unavailable => if (!ep.vncEnabled()) return error.ResourceUnavailable,
        }
    } else if (!ep.vncEnabled()) {
        return error.ResourceUnsupported;
    }
    const backend = DesktopBackend.forEndpoint(ep, arguments);
    if (!backend.rfbFallbackConfigured()) return error.ResourceUnavailable;
    return backend.rfbMonitorScreenshotResource(allocator, monitor_index, deadline);
}

/// Classify a composite-state helper reply. Returns null when the reply has
/// the expected success envelope and field shape, otherwise the normalized
/// per-field error label.
fn compositeHelperError(field: []const u8, root: std.json.ObjectMap, response_len: usize) ?[]const u8 {
    const status_val = root.get("status") orelse return "invalid reply";
    if (status_val != .string) return "invalid reply";
    if (!std.mem.eql(u8, status_val.string, "ok")) return "rejected";
    const data_val = root.get("data") orelse return "invalid reply";
    if (data_val != .object) return "invalid reply";
    const data = data_val.object;
    if (std.mem.eql(u8, field, "capabilities")) {
        if (capabilities_mod.validateBoundedRoot(.{ .object = root }, response_len) == null) return "invalid reply";
    } else if (std.mem.eql(u8, field, "screen_info")) {
        const monitors = data.get("monitors") orelse return "invalid reply";
        if (monitors != .array) return "invalid reply";
    } else if (std.mem.eql(u8, field, "cursor_position")) {
        const x = data.get("x") orelse return "invalid reply";
        const y = data.get("y") orelse return "invalid reply";
        if (x != .integer or y != .integer) return "invalid reply";
    } else if (std.mem.eql(u8, field, "active_window")) {
        const title = data.get("title") orelse return "invalid reply";
        if (title != .string) return "invalid reply";
    } else {
        return "invalid reply";
    }
    return null;
}

fn compositeDesktopResource(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    arguments: JsonValue,
    deadline: u64,
) !ResourceContent {
    var caps_memo = CapabilityMemo{};
    const previous_memo = tls_capability_memo;
    tls_capability_memo = &caps_memo;
    defer {
        tls_capability_memo = previous_memo;
        caps_memo.clear();
    }

    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"endpoint\":{\"id\":");
    try appendJsonString(allocator, &out, ep.id);
    try out.appendSlice(allocator, ",\"description\":");
    try appendJsonString(allocator, &out, ep.description);
    try out.appendSlice(allocator, ",\"host\":");
    try appendJsonString(allocator, &out, ep.host);
    try out.appendSlice(allocator, ",\"vnc_enabled\":");
    try out.appendSlice(allocator, if (ep.vncEnabled()) "true" else "false");
    try out.appendSlice(allocator, ",\"winmcp_enabled\":");
    try out.appendSlice(allocator, if (ep.winmcpEnabled()) "true" else "false");
    try out.appendSlice(allocator, ",\"default\":");
    try out.appendSlice(allocator, if (ep.default) "true" else "false");
    try out.appendSlice(allocator, "},\"vnc\":{\"connected\":");
    const connected = if (ep.vncEnabled()) (if (connections) |pool| pool.isConnected(ep.id) else false) else false;
    try out.appendSlice(allocator, if (connected) "true" else "false");
    try out.append(allocator, '}');

    if (ep.winmcpEnabled()) {
        try out.appendSlice(allocator, ",\"winmcp\":{");
        const commands = [_]struct { field: []const u8, command: []const u8, params: ?[]const u8 }{
            .{ .field = "capabilities", .command = "capabilities", .params = "\"protocol\":2" },
            .{ .field = "screen_info", .command = "screen_info", .params = null },
            .{ .field = "cursor_position", .command = "cursor_position", .params = null },
            .{ .field = "active_window", .command = "active_window", .params = null },
        };
        var first = true;
        for (commands) |item| {
            if (!first) try out.append(allocator, ',');
            first = false;
            try appendJsonString(allocator, &out, item.field);
            try out.append(allocator, ':');
            const timeout = helperTimeoutForDeadline(deadline) orelse {
                try out.appendSlice(allocator, "{\"error\":\"deadline expired\"}");
                continue;
            };
            const response = callHelperWithDeadline(allocator, arguments, item.command, item.params, timeout, deadline) catch |err| {
                if (err == error.CapabilitySnapshotStale) {
                    try out.appendSlice(allocator, "{\"error\":\"stale generation\"}");
                    caps_memo.stale = true;
                } else if (err == error.AgentCommandUnsupported or err == error.AgentNativeUnsupported) {
                    try out.appendSlice(allocator, "{\"error\":\"unsupported\"}");
                } else {
                    try out.appendSlice(allocator, "{\"error\":\"unavailable\"}");
                }
                continue;
            };
            defer allocator.free(response);
            const parsed = std.json.parseFromSlice(JsonValue, allocator, response, .{ .ignore_unknown_fields = true }) catch {
                try out.appendSlice(allocator, "{\"error\":\"invalid reply\"}");
                continue;
            };
            defer parsed.deinit();
            if (parsed.value != .object) {
                try out.appendSlice(allocator, "{\"error\":\"invalid reply\"}");
                continue;
            }
            if (compositeHelperError(item.field, parsed.value.object, response.len)) |label| {
                if (std.mem.eql(u8, label, "rejected")) {
                    try out.appendSlice(allocator, "{\"error\":\"rejected\"}");
                } else {
                    try out.appendSlice(allocator, "{\"error\":\"invalid reply\"}");
                }
                continue;
            }
            const serialized = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(parsed.value, .{})});
            defer allocator.free(serialized);
            try out.appendSlice(allocator, serialized);
        }
        if (caps_memo.stale) {
            try out.appendSlice(allocator, ",\"generation_stale\":true");
        }
        try out.append(allocator, '}');
    }
    try out.append(allocator, '}');
    return .{ .text = .{ .body = try out.toOwnedSlice(allocator), .mime_type = "application/json" } };
}

fn formatRfc3339Utc(allocator: std.mem.Allocator, epoch_secs: i64) ![]u8 {
    const days = @divFloor(epoch_secs, 86400);
    const sod = @mod(epoch_secs, 86400);
    const hour = @divFloor(sod, 3600);
    const minute = @divFloor(@mod(sod, 3600), 60);
    const second = @mod(sod, 60);
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    var year = yoe + era * 400;
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const day = doy - @divFloor(153 * mp + 2, 5) + 1;
    const month = mp + (if (mp < 10) @as(i64, 3) else -9);
    if (month <= 2) year += 1;
    return std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        @as(u64, @intCast(year)),
        @as(u64, @intCast(month)),
        @as(u64, @intCast(day)),
        @as(u64, @intCast(hour)),
        @as(u64, @intCast(minute)),
        @as(u64, @intCast(second)),
    });
}

fn appendJsonValueFormatted(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: JsonValue) !void {
    const text = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(value, .{})});
    defer allocator.free(text);
    try out.appendSlice(allocator, text);
}

fn appendCapsField(allocator: std.mem.Allocator, out: *std.ArrayList(u8), caps_data: ?JsonValue, key: []const u8, fallback: []const u8) !void {
    if (caps_data) |data| {
        if (data == .object) {
            if (data.object.get(key)) |v| {
                try appendJsonValueFormatted(allocator, out, v);
                return;
            }
        }
    }
    try out.appendSlice(allocator, fallback);
}

fn jsonArrayContains(value: ?JsonValue, needle: []const u8) bool {
    const v = value orelse return false;
    if (v != .array) return false;
    for (v.array.items) |item| {
        if (item == .string and std.mem.eql(u8, item.string, needle)) return true;
    }
    return false;
}

fn jsonArrayHasPrefix(value: ?JsonValue, prefix: []const u8) bool {
    const v = value orelse return false;
    if (v != .array) return false;
    for (v.array.items) |item| {
        if (item == .string and std.mem.startsWith(u8, item.string, prefix)) return true;
    }
    return false;
}

fn isUnknownCapabilitiesResponse(value: JsonValue) bool {
    if (value != .object) return false;
    const status = value.object.get("status") orelse return false;
    if (status != .string) return false;
    if (!std.mem.eql(u8, status.string, "error")) return false;
    const message = value.object.get("message") orelse return false;
    if (message != .string) return false;
    return std.mem.eql(u8, message.string, "Unknown command: capabilities");
}

fn featuresResource(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    arguments: JsonValue,
    deadline: u64,
) !ResourceContent {
    var caps_memo = CapabilityMemo{};
    const previous_memo = tls_capability_memo;
    tls_capability_memo = &caps_memo;
    defer {
        tls_capability_memo = previous_memo;
        caps_memo.clear();
    }

    var caps_parsed: ?std.json.Parsed(JsonValue) = null;
    defer if (caps_parsed) |*p| p.deinit();
    var caps_unsupported = false;

    if (ep.winmcpEnabled()) {
        const timeout = helperTimeoutForDeadline(deadline) orelse return error.ResourceUnavailable;
        if (callHelperWithDeadline(allocator, arguments, "capabilities", "\"protocol\":2", timeout, deadline)) |response| {
            defer allocator.free(response);
            const parsed = std.json.parseFromSlice(JsonValue, allocator, response, .{ .ignore_unknown_fields = true }) catch return error.ResourceUnavailable;
            if (capabilities_mod.validateBoundedRoot(parsed.value, response.len) == null) {
                if (isUnknownCapabilitiesResponse(parsed.value)) {
                    parsed.deinit();
                    caps_unsupported = true;
                } else {
                    parsed.deinit();
                    return error.ResourceUnavailable;
                }
            } else {
                caps_parsed = parsed;
            }
        } else |err| {
            if (err == error.AgentCommandUnsupported) {
                caps_unsupported = true;
            } else {
                return error.ResourceUnavailable;
            }
        }
    }

    var caps_data: ?JsonValue = null;
    var caps_protocol: ?i64 = null;
    if (caps_parsed) |p| {
        if (p.value == .object) {
            if (p.value.object.get("data")) |data| {
                if (data == .object) {
                    caps_data = data;
                    if (data.object.get("protocol")) |proto| {
                        caps_protocol = if (proto == .integer) proto.integer else null;
                    }
                }
            }
        }
    }

    const captured_at = try formatRfc3339Utc(allocator, std.time.timestamp());
    defer allocator.free(captured_at);
    const features_val = if (caps_data) |data| data.object.get("features") else null;
    const commands_val = if (caps_data) |data| data.object.get("commands") else null;
    const legacy = caps_protocol != null and caps_protocol.? == 1;
    const stable_ids = jsonArrayContains(features_val, "window_identity_v1");
    const ui_snapshot = jsonArrayContains(features_val, "ui_snapshot_v1");
    const window_capture = jsonArrayContains(features_val, "window_capture");
    const notifications = jsonArrayContains(features_val, "notifications");
    const browser_marionette = jsonArrayHasPrefix(commands_val, "browser_");
    const browser_devtools = jsonArrayHasPrefix(commands_val, "rdp_");

    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"schema\":\"desktop.features.v1\",\"captured_at\":");
    try appendJsonString(allocator, &out, captured_at);
    try out.appendSlice(allocator, ",\"stale_generation\":");
    try out.appendSlice(allocator, if (caps_memo.stale) "true" else "false");
    try out.appendSlice(allocator, ",\"endpoint\":{\"id\":");
    try appendJsonString(allocator, &out, ep.id);
    try out.appendSlice(allocator, ",\"description\":");
    try appendJsonString(allocator, &out, ep.description);
    try out.appendSlice(allocator, ",\"protocols\":{\"vnc\":");
    try out.appendSlice(allocator, if (ep.vncEnabled()) "true" else "false");
    try out.appendSlice(allocator, ",\"winmcp\":");
    try out.appendSlice(allocator, if (ep.winmcpEnabled()) "true" else "false");
    try out.appendSlice(allocator, "}},\"transport\":{\"vnc\":");
    try out.appendSlice(allocator, if (ep.vncEnabled()) "true" else "false");
    try out.appendSlice(allocator, ",\"winmcp\":");
    try out.appendSlice(allocator, if (ep.winmcpEnabled()) "true" else "false");
    if (caps_data) |data| {
        const transport_fields = [_][]const u8{ "protocol", "bind", "port", "auth_enabled", "auth_mode", "auth_modes" };
        for (transport_fields) |key| {
            if (data.object.get(key)) |v| {
                try out.append(allocator, ',');
                try appendJsonString(allocator, &out, key);
                try out.append(allocator, ':');
                try appendJsonValueFormatted(allocator, &out, v);
            }
        }
    }
    try out.appendSlice(allocator, ",\"features\":");
    try appendCapsField(allocator, &out, caps_data, "features", "[]");
    try out.append(allocator, '}');

    if (caps_data != null) {
        try out.appendSlice(allocator, ",\"agent\":{\"version\":");
        try appendCapsField(allocator, &out, caps_data, "version", "null");
        try out.appendSlice(allocator, ",\"legacy\":");
        try out.appendSlice(allocator, if (legacy) "true" else "false");
        if (caps_data) |data| {
            for ([_][]const u8{ "pid", "image_path" }) |key| {
                if (data.object.get(key)) |v| {
                    try out.append(allocator, ',');
                    try appendJsonString(allocator, &out, key);
                    try out.append(allocator, ':');
                    try appendJsonValueFormatted(allocator, &out, v);
                }
            }
        }
        try out.append(allocator, '}');
        if (caps_data) |data| {
            if (data.object.get("session")) |session| {
                try out.appendSlice(allocator, ",\"session\":");
                try appendJsonValueFormatted(allocator, &out, session);
            }
            if (data.object.get("integrity")) |integrity| {
                try out.appendSlice(allocator, ",\"integrity\":");
                try appendJsonValueFormatted(allocator, &out, integrity);
            }
            if (data.object.get("monitors")) |monitors| {
                try out.appendSlice(allocator, ",\"monitors\":{\"list\":");
                try appendJsonValueFormatted(allocator, &out, monitors);
                if (data.object.get("monitors_complete")) |v| {
                    try out.appendSlice(allocator, ",\"complete\":");
                    try appendJsonValueFormatted(allocator, &out, v);
                }
                if (data.object.get("dpi")) |v| {
                    try out.appendSlice(allocator, ",\"dpi\":");
                    try appendJsonValueFormatted(allocator, &out, v);
                }
                if (data.object.get("dpi_known")) |v| {
                    try out.appendSlice(allocator, ",\"dpi_known\":");
                    try appendJsonValueFormatted(allocator, &out, v);
                }
                try out.append(allocator, '}');
            }
        }
    }

    try out.appendSlice(allocator, ",\"native\":");
    try appendCapsField(allocator, &out, caps_data, "native", "[]");
    try out.appendSlice(allocator, ",\"commands\":");
    try appendCapsField(allocator, &out, caps_data, "commands", "[]");
    try out.appendSlice(allocator, ",\"command_families\":");
    try appendCapsField(allocator, &out, caps_data, "command_families", "{}");
    try out.appendSlice(allocator, ",\"resources\":{\"schemas\":[\"ui.v1\",\"desktop.browser.v1\"],\"stable_window_ids\":");
    try out.appendSlice(allocator, if (stable_ids) "true" else "false");
    try out.appendSlice(allocator, ",\"ui_snapshot\":");
    try out.appendSlice(allocator, if (ui_snapshot) "true" else "false");
    try out.appendSlice(allocator, ",\"window_capture\":");
    try out.appendSlice(allocator, if (window_capture) "true" else "false");
    try out.appendSlice(allocator, ",\"browser\":{\"marionette\":");
    try out.appendSlice(allocator, if (browser_marionette) "true" else "false");
    try out.appendSlice(allocator, ",\"devtools\":");
    try out.appendSlice(allocator, if (browser_devtools) "true" else "false");
    try out.appendSlice(allocator, "},\"subscriptions\":");
    try out.appendSlice(allocator, if (notifications) "true" else "false");
    try out.appendSlice(allocator, ",\"subscription_events\":");
    const notification_events: ?JsonValue = if (legacy)
        null
    else if (caps_data) |data|
        (if (data.object.get("notifications")) |n|
            (if (n == .object) n.object.get("events") else null)
        else
            null)
    else
        null;
    if (notification_events != null and notification_events.? == .array and
        notification_events.?.array.items.len <= 16)
    {
        var valid = true;
        for (notification_events.?.array.items) |item| {
            if (item != .string or item.string.len == 0 or item.string.len > 64) {
                valid = false;
                break;
            }
            for (item.string) |ch| {
                if (ch < 'a' or ch > 'z') {
                    if (ch != '_') {
                        valid = false;
                        break;
                    }
                }
            }
            if (!valid) break;
        }
        if (valid) {
            try appendJsonValueFormatted(allocator, &out, notification_events.?);
        } else {
            try out.appendSlice(allocator, "[]");
        }
    } else {
        try out.appendSlice(allocator, "[]");
    }
    try out.appendSlice(allocator, "},\"limits\":{\"page_default\":256,\"page_max\":2048,\"depth_default\":4,\"depth_max\":16,\"read_deadline_ms\":10000,\"notification_coalesce_ms\":100,\"coalesce_queue_max\":64}");
    if (caps_unsupported or caps_memo.stale) {
        try out.appendSlice(allocator, ",\"errors\":{");
        if (caps_unsupported) {
            try out.appendSlice(allocator, "\"capabilities\":\"unsupported\"");
        }
        if (caps_memo.stale) {
            if (caps_unsupported) try out.append(allocator, ',');
            try out.appendSlice(allocator, "\"stale_generation\":\"stale generation\"");
        }
        try out.append(allocator, '}');
    }
    try out.append(allocator, '}');
    return .{ .text = .{ .body = try out.toOwnedSlice(allocator), .mime_type = "application/json" } };
}

const QueryParams = struct {
    depth: ?u32 = null,
    limit: ?u32 = null,
    cursor: ?[]const u8 = null,
    include: ?[]const u8 = null,
};

fn queryHasAny(query: QueryParams) bool {
    return query.depth != null or query.limit != null or query.cursor != null or query.include != null;
}

fn queryHexDigit(ch: u8) ?u8 {
    if (ch >= '0' and ch <= '9') return ch - '0';
    if (ch >= 'A' and ch <= 'F') return ch - 'A' + 10;
    if (ch >= 'a' and ch <= 'f') return ch - 'a' + 10;
    return null;
}

fn percentDecodeQueryValue(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < raw.len) {
        const ch = raw[i];
        if (ch == '%') {
            if (i + 2 >= raw.len) return error.ResourceInvalidArgument;
            const hi = queryHexDigit(raw[i + 1]) orelse return error.ResourceInvalidArgument;
            const lo = queryHexDigit(raw[i + 2]) orelse return error.ResourceInvalidArgument;
            const decoded = (hi << 4) | lo;
            if (decoded == 0 or decoded < 0x21 or decoded > 0x7e) return error.ResourceInvalidArgument;
            try out.append(allocator, decoded);
            i += 3;
        } else {
            if (ch < 0x21 or ch > 0x7e) return error.ResourceInvalidArgument;
            try out.append(allocator, ch);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

fn validateIncludeValue(value: []const u8) bool {
    var seen: u8 = 0;
    var it = std.mem.splitScalar(u8, value, ',');
    var count: usize = 0;
    while (it.next()) |token| {
        var bit: u8 = 0;
        if (std.mem.eql(u8, token, "actions")) {
            bit = 1;
        } else if (std.mem.eql(u8, token, "states")) {
            bit = 2;
        } else if (std.mem.eql(u8, token, "hints")) {
            bit = 4;
        } else if (std.mem.eql(u8, token, "provenance")) {
            bit = 8;
        } else {
            return false;
        }
        if ((seen & bit) != 0) return false;
        seen |= bit;
        count += 1;
    }
    return count > 0;
}

fn parseQueryString(allocator: std.mem.Allocator, text: []const u8) !QueryParams {
    if (text.len == 0) return error.ResourceInvalidArgument;
    var params = QueryParams{};
    var seen: u8 = 0;
    var it = std.mem.splitScalar(u8, text, '&');
    while (it.next()) |part| {
        if (part.len == 0) return error.ResourceInvalidArgument;
        const eq = std.mem.indexOfScalar(u8, part, '=') orelse return error.ResourceInvalidArgument;
        const key = part[0..eq];
        const raw_val = part[eq + 1 ..];
        if (raw_val.len == 0) return error.ResourceInvalidArgument;
        if (std.mem.eql(u8, key, "depth")) {
            if ((seen & 1) != 0) return error.ResourceInvalidArgument;
            seen |= 1;
            const val = try percentDecodeQueryValue(allocator, raw_val);
            const n = std.fmt.parseInt(u32, val, 10) catch return error.ResourceInvalidArgument;
            if (n > 16) return error.ResourceInvalidArgument;
            params.depth = n;
        } else if (std.mem.eql(u8, key, "limit")) {
            if ((seen & 2) != 0) return error.ResourceInvalidArgument;
            seen |= 2;
            const val = try percentDecodeQueryValue(allocator, raw_val);
            const n = std.fmt.parseInt(u32, val, 10) catch return error.ResourceInvalidArgument;
            if (n < 1 or n > 2048) return error.ResourceInvalidArgument;
            params.limit = n;
        } else if (std.mem.eql(u8, key, "cursor")) {
            if ((seen & 4) != 0) return error.ResourceInvalidArgument;
            seen |= 4;
            const val = try percentDecodeQueryValue(allocator, raw_val);
            if (val.len == 0 or val.len > 2048) return error.ResourceInvalidArgument;
            params.cursor = val;
        } else if (std.mem.eql(u8, key, "include")) {
            if ((seen & 8) != 0) return error.ResourceInvalidArgument;
            seen |= 8;
            const val = try percentDecodeQueryValue(allocator, raw_val);
            if (!validateIncludeValue(val)) return error.ResourceInvalidArgument;
            params.include = val;
        } else {
            return error.ResourceInvalidArgument;
        }
    }
    return params;
}

fn windowsResource(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    arguments: JsonValue,
    deadline: u64,
    window_id: ?[]const u8,
) !ResourceContent {
    if (!ep.winmcpEnabled()) return error.ResourceUnsupported;
    const timeout = helperTimeoutForDeadline(deadline) orelse return error.ResourceUnavailable;
    const response = callHelperWithDeadline(allocator, arguments, "window_list", null, timeout, deadline) catch |err| {
        if (err == error.AgentCommandUnsupported or err == error.AgentNativeUnsupported) {
            return error.ResourceUnsupported;
        }
        return error.ResourceUnavailable;
    };
    defer allocator.free(response);
    const parsed = std.json.parseFromSlice(JsonValue, allocator, response, .{ .ignore_unknown_fields = true }) catch return error.ResourceUnavailable;
    defer parsed.deinit();
    if (parsed.value != .object) return error.ResourceUnavailable;
    const root = parsed.value.object;
    if (helperClassifyParsedReply(root, "window_list") != .ok) return error.ResourceUnavailable;
    const data_val = root.get("data") orelse return error.ResourceUnavailable;
    if (data_val != .object) return error.ResourceUnavailable;
    const data = data_val.object;
    const windows_val = data.get("windows") orelse return error.ResourceUnavailable;
    if (windows_val != .array or windows_val.array.items.len > 10000) return error.ResourceUnavailable;
    for (windows_val.array.items) |item| {
        if (item != .object) return error.ResourceUnavailable;
    }

    var is_v1 = false;
    if (data.get("schema")) |schema| {
        if (schema != .string) return error.ResourceUnavailable;
        if (std.mem.eql(u8, schema.string, "desktop.windows.v1")) {
            is_v1 = true;
        } else if (!std.mem.eql(u8, schema.string, "desktop.windows.v0")) {
            return error.ResourceUnavailable;
        }
    }
    if (is_v1) {
        const revision = data.get("revision") orelse return error.ResourceUnavailable;
        if (revision != .integer) return error.ResourceUnavailable;
        if (data.get("active_window_id")) |active| {
            if (active != .string and active != .null) return error.ResourceUnavailable;
        }
        for (windows_val.array.items) |item| {
            const id = item.object.get("window_id") orelse return error.ResourceUnavailable;
            if (id != .string or id.string.len == 0) return error.ResourceUnavailable;
        }
    }

    if (window_id) |want| {
        if (!is_v1) return error.ResourceUnsupported;
        for (windows_val.array.items) |item| {
            const id = item.object.get("window_id") orelse continue;
            if (id == .string and std.mem.eql(u8, id.string, want)) {
                const body = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(item, .{})});
                return .{ .text = .{ .body = body, .mime_type = "application/json" } };
            }
        }
        return error.ResourceNotFound;
    }

    if (is_v1) {
        const body = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(data_val, .{})});
        return .{ .text = .{ .body = body, .mime_type = "application/json" } };
    }

    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"schema\":\"desktop.windows.v0\",\"windows\":");
    try appendJsonValueFormatted(allocator, &out, windows_val);
    try out.append(allocator, '}');
    return .{ .text = .{ .body = try out.toOwnedSlice(allocator), .mime_type = "application/json" } };
}

fn windowScreenshotResource(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    arguments: JsonValue,
    window_id: []const u8,
    deadline: u64,
) !ResourceContent {
    if (!ep.winmcpEnabled()) return error.ResourceUnsupported;
    const outcome = fetchAgentWindowScreenshotOutcome(allocator, arguments, 90, window_id, true, deadline);
    const shot = switch (outcome) {
        .data => |s| s,
        .unsupported => return error.ResourceUnsupported,
        .unavailable => return error.ResourceUnavailable,
    };
    const base = try formatAgentScreenshotMeta(allocator, null, shot, null, false);
    const meta = try std.fmt.allocPrint(allocator, "Window: {s}\n{s}", .{ window_id, base });
    return .{ .image = .{ .base64 = shot.content_b64, .meta_text = meta, .mime_type = "image/jpeg" } };
}

fn includeHasToken(include: ?[]const u8, token: []const u8) bool {
    const inc = include orelse return true;
    var it = std.mem.splitScalar(u8, inc, ',');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, token)) return true;
    }
    return false;
}

fn appendJsonField(allocator: std.mem.Allocator, out: *std.ArrayList(u8), first: *bool, key: []const u8) !void {
    if (!first.*) try out.append(allocator, ',');
    first.* = false;
    try appendJsonString(allocator, out, key);
    try out.append(allocator, ':');
}

fn serializeFilteredUiSnapshot(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    data_val: JsonValue,
    include: ?[]const u8,
) ![]u8 {
    const inc_actions = includeHasToken(include, "actions");
    const inc_states = includeHasToken(include, "states");
    const inc_hints = includeHasToken(include, "hints");
    const inc_provenance = includeHasToken(include, "provenance");
    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    try out.append(allocator, '{');
    var first = true;
    var it = data_val.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "endpoint")) continue;
        try appendJsonField(allocator, &out, &first, key);
        if (std.mem.eql(u8, key, "nodes") and include != null and entry.value_ptr.* == .array) {
            try out.append(allocator, '[');
            for (entry.value_ptr.array.items, 0..) |node, i| {
                if (i > 0) try out.append(allocator, ',');
                if (node != .object) {
                    try appendJsonValueFormatted(allocator, &out, node);
                    continue;
                }
                try out.append(allocator, '{');
                var nfirst = true;
                var nit = node.object.iterator();
                while (nit.next()) |ne| {
                    const nk = ne.key_ptr.*;
                    if (std.mem.eql(u8, nk, "actions") and !inc_actions) continue;
                    if (std.mem.eql(u8, nk, "states") and !inc_states) continue;
                    if (std.mem.eql(u8, nk, "hints") and !inc_hints) continue;
                    if (std.mem.eql(u8, nk, "provenance") and !inc_provenance) continue;
                    try appendJsonField(allocator, &out, &nfirst, nk);
                    try appendJsonValueFormatted(allocator, &out, ne.value_ptr.*);
                }
                try out.append(allocator, '}');
            }
            try out.append(allocator, ']');
        } else {
            try appendJsonValueFormatted(allocator, &out, entry.value_ptr.*);
        }
    }
    if (!first) try out.append(allocator, ',');
    try appendJsonString(allocator, &out, "endpoint");
    try out.append(allocator, ':');
    try appendJsonString(allocator, &out, ep.id);
    try out.append(allocator, '}');
    return out.toOwnedSlice(allocator);
}

fn agentUiSnapshotResource(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    arguments: JsonValue,
    window_id: ?[]const u8,
    node_id: ?[]const u8,
    query: QueryParams,
    deadline: u64,
) !ResourceContent {
    if (!ep.winmcpEnabled()) return error.ResourceUnsupported;
    var params = std.ArrayList(u8){};
    defer params.deinit(allocator);
    var first = true;
    if (window_id) |wid| {
        try appendJsonField(allocator, &params, &first, "window_id");
        try appendJsonString(allocator, &params, wid);
    }
    if (node_id) |nid| {
        try appendJsonField(allocator, &params, &first, "node_id");
        try appendJsonString(allocator, &params, nid);
    }
    if (query.depth) |depth| {
        try appendJsonField(allocator, &params, &first, "depth");
        const s = try std.fmt.allocPrint(allocator, "{d}", .{depth});
        defer allocator.free(s);
        try params.appendSlice(allocator, s);
    } else if (query.cursor == null) {
        try appendJsonField(allocator, &params, &first, "depth");
        try params.appendSlice(allocator, "4");
    }
    if (query.limit) |limit| {
        try appendJsonField(allocator, &params, &first, "limit");
        const s = try std.fmt.allocPrint(allocator, "{d}", .{limit});
        defer allocator.free(s);
        try params.appendSlice(allocator, s);
    } else if (query.cursor == null) {
        try appendJsonField(allocator, &params, &first, "limit");
        try params.appendSlice(allocator, "256");
    }
    if (query.cursor) |cursor| {
        try appendJsonField(allocator, &params, &first, "cursor");
        try appendJsonString(allocator, &params, cursor);
    }

    const timeout = helperTimeoutForDeadline(deadline) orelse return error.ResourceUnavailable;
    const response = callHelperWithDeadline(allocator, arguments, "ui_snapshot", params.items, timeout, deadline) catch |err| {
        if (err == error.AgentCommandUnsupported or err == error.AgentNativeUnsupported or err == error.AgentFeatureUnsupported) {
            return error.ResourceUnsupported;
        }
        return error.ResourceUnavailable;
    };
    defer allocator.free(response);
    var parsed = std.json.parseFromSlice(JsonValue, allocator, response, .{ .ignore_unknown_fields = true }) catch return error.ResourceUnavailable;
    defer parsed.deinit();
    if (parsed.value != .object) return error.ResourceUnavailable;
    const root = parsed.value.object;
    switch (helperClassifyParsedReply(root, "ui_snapshot")) {
        .ok => {},
        .rejected => {
            const msg = getString(root, "message") orelse "";
            if (std.mem.eql(u8, msg, "stale_revision")) return error.ResourceStaleRevision;
            if (std.mem.eql(u8, msg, "node_not_found") or std.mem.eql(u8, msg, "window_not_found")) return error.ResourceNotFound;
            if (std.mem.eql(u8, msg, "Invalid cursor")) return error.ResourceInvalidArgument;
            return error.ResourceUnavailable;
        },
        .unknown_command => return error.ResourceUnsupported,
        .invalid => return error.ResourceUnavailable,
    }
    const data_val = if (root.get("data")) |d| (if (d == .object) d else null) else null;
    if (data_val == null) return error.ResourceUnavailable;
    const schema = data_val.?.object.get("schema") orelse return error.ResourceUnavailable;
    if (schema != .string or !std.mem.eql(u8, schema.string, "ui.v1")) return error.ResourceUnavailable;
    const nodes = data_val.?.object.get("nodes") orelse return error.ResourceUnavailable;
    if (nodes != .array) return error.ResourceUnavailable;
    const body = try serializeFilteredUiSnapshot(allocator, ep, data_val.?, query.include);
    return .{ .text = .{ .body = body, .mime_type = "application/json" } };
}

/// Browser resources: read-only views into the target browser over the
/// WinMCP agent's Marionette and devtools commands. Each JSON resource wraps
/// the agent payload in a desktop.browser.v1 envelope; screenshots return
/// image/png with metadata text.
const browser_resource_budget_margin_ns: u64 = 10 * std.time.ns_per_s;
const browser_resource_budget_cap_ns: u64 = 60 * std.time.ns_per_s;
const browser_query_max_bytes: usize = 16 * 1024;
const browser_query_value_max_bytes: usize = 8 * 1024;
const browser_query_max_pairs: usize = 32;
const browser_timeout_min_ms: u32 = 1000;
const browser_timeout_max_ms: u32 = 50000;
const browser_marionette_timeout_default_ms: u32 = 30000;
const browser_devtools_timeout_default_ms: u32 = 15000;
const browser_state_timeout_default_ms: u32 = 10000;
const browser_port_timeout_keys = [_][]const u8{ "port", "timeout_ms" };

const BrowserQueryPair = struct {
    key: []const u8,
    value: []const u8,
};

const BrowserQuery = struct {
    items: []const BrowserQueryPair = &.{},

    fn get(self: BrowserQuery, key: []const u8) ?[]const u8 {
        for (self.items) |pair| {
            if (std.mem.eql(u8, pair.key, key)) return pair.value;
        }
        return null;
    }
};

const BrowserBudget = struct {
    deadline_ns: u64,
    timeout_secs: u32,
    timeout_ms: ?u32,
};

const BrowserShape = enum {
    marionette_state,
    devtools_state,
    screenshot,
    elements,
    text,
    tabs,
    console,
    network,
    network_detail,
    dom,
};

fn browserQueryKeyValid(key: []const u8) bool {
    if (key.len == 0 or key.len > 32) return false;
    for (key) |ch| {
        if (!((ch >= 'a' and ch <= 'z') or
            (ch >= '0' and ch <= '9') or
            ch == '_')) return false;
    }
    return true;
}

fn decodeBrowserQueryValue(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    if (raw.len == 0) return error.ResourceInvalidArgument;
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < raw.len) {
        const ch = raw[i];
        if (ch == '%') {
            if (i + 2 >= raw.len) return error.ResourceInvalidArgument;
            const hi = queryHexDigit(raw[i + 1]) orelse return error.ResourceInvalidArgument;
            const lo = queryHexDigit(raw[i + 2]) orelse return error.ResourceInvalidArgument;
            const decoded: u8 = (hi << 4) | lo;
            if (decoded == 0 or decoded < 0x20 or decoded == 0x7f) return error.ResourceInvalidArgument;
            try out.append(allocator, decoded);
            i += 3;
        } else {
            if (ch < 0x21 or ch > 0x7e) return error.ResourceInvalidArgument;
            try out.append(allocator, ch);
            i += 1;
        }
        if (out.items.len > browser_query_value_max_bytes) return error.ResourceInvalidArgument;
    }
    if (!std.unicode.utf8ValidateSlice(out.items)) return error.ResourceInvalidArgument;
    return out.toOwnedSlice(allocator);
}

fn parseBrowserQuery(allocator: std.mem.Allocator, raw: ?[]const u8) !BrowserQuery {
    const text = raw orelse return .{};
    if (text.len == 0 or text.len > browser_query_max_bytes) return error.ResourceInvalidArgument;
    var items = std.ArrayList(BrowserQueryPair).empty;
    errdefer items.deinit(allocator);
    var it = std.mem.splitScalar(u8, text, '&');
    while (it.next()) |part| {
        if (items.items.len >= browser_query_max_pairs) return error.ResourceInvalidArgument;
        if (part.len == 0) return error.ResourceInvalidArgument;
        const eq = std.mem.indexOfScalar(u8, part, '=') orelse return error.ResourceInvalidArgument;
        const key = part[0..eq];
        if (!browserQueryKeyValid(key)) return error.ResourceInvalidArgument;
        for (items.items) |previous| {
            if (std.mem.eql(u8, previous.key, key)) return error.ResourceInvalidArgument;
        }
        const value = try decodeBrowserQueryValue(allocator, part[eq + 1 ..]);
        try items.append(allocator, .{ .key = key, .value = value });
    }
    return .{ .items = try items.toOwnedSlice(allocator) };
}

fn browserQueryAllowOnly(query: BrowserQuery, allowed: []const []const u8) !void {
    for (query.items) |pair| {
        var known = false;
        for (allowed) |name| {
            if (std.mem.eql(u8, pair.key, name)) {
                known = true;
                break;
            }
        }
        if (!known) return error.ResourceInvalidArgument;
    }
}

fn browserQueryU32(query: BrowserQuery, key: []const u8, min: u32, max: u32) !?u32 {
    const raw = query.get(key) orelse return null;
    for (raw) |ch| {
        if (ch < '0' or ch > '9') return error.ResourceInvalidArgument;
    }
    const value = std.fmt.parseInt(u32, raw, 10) catch return error.ResourceInvalidArgument;
    if (value < min or value > max) return error.ResourceInvalidArgument;
    return value;
}

fn browserQueryU64(query: BrowserQuery, key: []const u8, max: u64) !?u64 {
    const raw = query.get(key) orelse return null;
    for (raw) |ch| {
        if (ch < '0' or ch > '9') return error.ResourceInvalidArgument;
    }
    const value = std.fmt.parseInt(u64, raw, 10) catch return error.ResourceInvalidArgument;
    if (value > max) return error.ResourceInvalidArgument;
    return value;
}

fn browserQueryBool(query: BrowserQuery, key: []const u8) !?bool {
    const raw = query.get(key) orelse return null;
    if (std.mem.eql(u8, raw, "true")) return true;
    if (std.mem.eql(u8, raw, "false")) return false;
    return error.ResourceInvalidArgument;
}

/// Shared resource-read deadline: derived from timeout_ms (default per
/// backend) plus a 10 s margin, capped at 60 s. Tests may override it.
fn browserBudget(query: BrowserQuery, default_timeout_ms: u32, start_ns: u64) !BrowserBudget {
    const timeout_ms = try browserQueryU32(query, "timeout_ms", browser_timeout_min_ms, browser_timeout_max_ms);
    const budget_ns = if (test_resource_budget_ns) |override| override else blk: {
        const ms = timeout_ms orelse default_timeout_ms;
        const with_margin = @as(u64, ms) * std.time.ns_per_ms + browser_resource_budget_margin_ns;
        break :blk @min(with_margin, browser_resource_budget_cap_ns);
    };
    const deadline_ns = start_ns + budget_ns;
    const remaining_secs = deadlineRemainingNs(deadline_ns) / std.time.ns_per_s;
    if (remaining_secs == 0) return error.ResourceUnavailable;
    return .{
        .deadline_ns = deadline_ns,
        .timeout_secs = @intCast(@min(remaining_secs, 600)),
        .timeout_ms = timeout_ms,
    };
}

fn appendBrowserStringParam(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    first: *bool,
    key: []const u8,
    value: []const u8,
) !void {
    try appendJsonField(allocator, out, first, key);
    try appendJsonString(allocator, out, value);
}

fn appendBrowserIntParam(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    first: *bool,
    key: []const u8,
    value: anytype,
) !void {
    try appendJsonField(allocator, out, first, key);
    const text = try std.fmt.allocPrint(allocator, "{d}", .{value});
    defer allocator.free(text);
    try out.appendSlice(allocator, text);
}

fn appendBrowserBoolParam(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    first: *bool,
    key: []const u8,
    value: bool,
) !void {
    try appendJsonField(allocator, out, first, key);
    try out.appendSlice(allocator, if (value) "true" else "false");
}

fn appendBrowserCommonParams(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    first: *bool,
    query: BrowserQuery,
    budget: BrowserBudget,
) !void {
    if (budget.timeout_ms) |ms| try appendBrowserIntParam(allocator, out, first, "timeout_ms", ms);
    if (try browserQueryU32(query, "port", 1, 65535)) |port| {
        try appendBrowserIntParam(allocator, out, first, "port", port);
    }
}

fn browserErrorNotFound(message: []const u8) bool {
    return std.mem.indexOf(u8, message, "no such element") != null or
        std.mem.indexOf(u8, message, "Unable to locate element") != null or
        std.mem.indexOf(u8, message, "stale element reference") != null;
}

fn callBrowserCommand(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    arguments: JsonValue,
    command: []const u8,
    params: ?[]const u8,
    budget: BrowserBudget,
) !std.json.Parsed(JsonValue) {
    if (!ep.winmcpEnabled()) return error.ResourceUnsupported;
    const response = callHelperWithDeadline(allocator, arguments, command, params, budget.timeout_secs, budget.deadline_ns) catch |err| {
        if (err == error.AgentCommandUnsupported or err == error.AgentNativeUnsupported or err == error.AgentFeatureUnsupported) {
            return error.ResourceUnsupported;
        }
        return error.ResourceUnavailable;
    };
    defer allocator.free(response);
    var parsed = std.json.parseFromSlice(JsonValue, allocator, response, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return error.ResourceUnavailable;
    errdefer parsed.deinit();
    if (parsed.value != .object) return error.ResourceUnavailable;
    const root = parsed.value.object;
    switch (helperClassifyParsedReply(root, command)) {
        .ok => {},
        .unknown_command => return error.ResourceUnsupported,
        .rejected => {
            const message = getString(root, "message") orelse "";
            if (browserErrorNotFound(message)) return error.ResourceNotFound;
            return error.ResourceUnavailable;
        },
        .invalid => return error.ResourceUnavailable,
    }
    const data_val = root.get("data") orelse return error.ResourceUnavailable;
    if (data_val != .object) return error.ResourceUnavailable;
    return parsed;
}

fn isJsonBoolField(map: std.json.ObjectMap, key: []const u8) bool {
    const value = map.get(key) orelse return false;
    return value == .bool;
}

fn isJsonStringField(map: std.json.ObjectMap, key: []const u8) bool {
    const value = map.get(key) orelse return false;
    return value == .string;
}

fn isJsonArrayField(map: std.json.ObjectMap, key: []const u8) bool {
    const value = map.get(key) orelse return false;
    return value == .array;
}

fn isJsonObjectField(map: std.json.ObjectMap, key: []const u8) bool {
    const value = map.get(key) orelse return false;
    return value == .object;
}

fn validateBrowserData(shape: BrowserShape, data_val: JsonValue) bool {
    if (data_val != .object) return false;
    const data = data_val.object;
    return switch (shape) {
        .marionette_state => isJsonBoolField(data, "alive"),
        .devtools_state => isJsonBoolField(data, "connected"),
        .screenshot => isJsonStringField(data, "png_b64"),
        .elements => isJsonArrayField(data, "elements"),
        .text => isJsonStringField(data, "text"),
        .tabs => isJsonArrayField(data, "tabs"),
        .console => isJsonArrayField(data, "messages"),
        .network => isJsonArrayField(data, "requests"),
        .network_detail => isJsonObjectField(data, "request"),
        .dom => isJsonArrayField(data, "nodes"),
    };
}

fn serializeBrowserEnvelope(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    backend: []const u8,
    view: []const u8,
    data_val: JsonValue,
) ![]u8 {
    const captured_at = try formatRfc3339Utc(allocator, std.time.timestamp());
    defer allocator.free(captured_at);
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"schema\":\"desktop.browser.v1\",\"backend\":");
    try appendJsonString(allocator, &out, backend);
    try out.appendSlice(allocator, ",\"view\":");
    try appendJsonString(allocator, &out, view);
    try out.appendSlice(allocator, ",\"endpoint\":");
    try appendJsonString(allocator, &out, ep.id);
    try out.appendSlice(allocator, ",\"captured_at\":");
    try appendJsonString(allocator, &out, captured_at);
    try out.appendSlice(allocator, ",\"data\":");
    try appendJsonValueFormatted(allocator, &out, data_val);
    try out.append(allocator, '}');
    return out.toOwnedSlice(allocator);
}

fn browserJsonResource(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    command: []const u8,
    params: ?[]const u8,
    budget: BrowserBudget,
    backend: []const u8,
    view: []const u8,
    shape: BrowserShape,
) !ResourceContent {
    const arguments = try endpointArguments(allocator, ep.id);
    var parsed = try callBrowserCommand(allocator, ep, arguments, command, params, budget);
    defer parsed.deinit();
    const data_val = parsed.value.object.get("data") orelse return error.ResourceUnavailable;
    if (!validateBrowserData(shape, data_val)) return error.ResourceUnavailable;
    const body = try serializeBrowserEnvelope(allocator, ep, backend, view, data_val);
    return .{ .text = .{ .body = body, .mime_type = "application/json" } };
}

fn browserMarionetteStateResource(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    raw_query: ?[]const u8,
    start_ns: u64,
) !ResourceContent {
    const query = try parseBrowserQuery(allocator, raw_query);
    try browserQueryAllowOnly(query, &[_][]const u8{});
    const budget = try browserBudget(query, browser_state_timeout_default_ms, start_ns);
    return browserJsonResource(
        allocator,
        ep,
        "browser_state",
        null,
        budget,
        "marionette",
        "marionette_state",
        .marionette_state,
    );
}

fn browserScreenshotMeta(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    element: ?[]const u8,
    data_val: JsonValue,
) ![]u8 {
    const is_element = element != null or getBoolFlag(data_val.object, "element", false);
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    const header = try std.fmt.allocPrint(allocator, "Browser {s} screenshot (PNG)\nEndpoint: {s}\nBackend: marionette", .{
        if (is_element) "element" else "viewport",
        ep.id,
    });
    defer allocator.free(header);
    try out.appendSlice(allocator, header);
    if (element) |handle| {
        const line = try std.fmt.allocPrint(allocator, "\nElement: {s}", .{handle});
        defer allocator.free(line);
        try out.appendSlice(allocator, line);
    }
    if (data_val.object.get("elapsed_ms")) |elapsed_val| {
        if (elapsed_val == .integer and elapsed_val.integer >= 0) {
            const line = try std.fmt.allocPrint(allocator, "\nElapsed: {d} ms", .{elapsed_val.integer});
            defer allocator.free(line);
            try out.appendSlice(allocator, line);
        }
    }
    const established = getBoolFlag(data_val.object, "session_established", false);
    const line = try std.fmt.allocPrint(allocator, "\nShared session re-established by this call: {s}", .{
        if (established) "yes (previously found element handles are now stale)" else "no",
    });
    defer allocator.free(line);
    try out.appendSlice(allocator, line);
    return out.toOwnedSlice(allocator);
}

fn browserScreenshotResource(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    raw_query: ?[]const u8,
    start_ns: u64,
    element: ?[]const u8,
) !ResourceContent {
    const query = try parseBrowserQuery(allocator, raw_query);
    try browserQueryAllowOnly(query, &browser_port_timeout_keys);
    const budget = try browserBudget(query, browser_marionette_timeout_default_ms, start_ns);
    var params = std.ArrayList(u8).empty;
    defer params.deinit(allocator);
    var first = true;
    try appendBrowserCommonParams(allocator, &params, &first, query, budget);
    if (element) |handle| {
        try appendBrowserStringParam(allocator, &params, &first, "element", handle);
    }
    const extra: ?[]const u8 = if (first) null else params.items;
    const arguments = try endpointArguments(allocator, ep.id);
    var parsed = try callBrowserCommand(allocator, ep, arguments, "browser_screenshot", extra, budget);
    defer parsed.deinit();
    const data_val = parsed.value.object.get("data") orelse return error.ResourceUnavailable;
    if (!validateBrowserData(.screenshot, data_val)) return error.ResourceUnavailable;
    const b64 = getString(data_val.object, "png_b64") orelse return error.ResourceUnavailable;
    if (b64.len == 0) return error.ResourceUnavailable;
    const b64_owned = try allocator.dupe(u8, b64);
    const meta = try browserScreenshotMeta(allocator, ep, element, data_val);
    return .{ .image = .{ .base64 = b64_owned, .meta_text = meta, .mime_type = "image/png" } };
}

fn validBrowserUsing(using: []const u8) bool {
    return std.mem.eql(u8, using, "css") or
        std.mem.eql(u8, using, "xpath") or
        std.mem.eql(u8, using, "id") or
        std.mem.eql(u8, using, "tag");
}

fn validBrowserHandle(handle: []const u8) bool {
    if (handle.len == 0 or !std.unicode.utf8ValidateSlice(handle)) return false;
    for (handle) |ch| {
        if (ch < 0x20 or ch == 0x7f) return false;
    }
    return true;
}

fn browserElementsResource(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    raw_query: ?[]const u8,
    start_ns: u64,
) !ResourceContent {
    const query = try parseBrowserQuery(allocator, raw_query);
    try browserQueryAllowOnly(query, &[_][]const u8{ "using", "value", "all", "port", "timeout_ms" });
    const using = query.get("using") orelse "css";
    if (!validBrowserUsing(using)) return error.ResourceInvalidArgument;
    const value = query.get("value") orelse return error.ResourceInvalidArgument;
    const all = (try browserQueryBool(query, "all")) orelse false;
    const budget = try browserBudget(query, browser_marionette_timeout_default_ms, start_ns);
    var params = std.ArrayList(u8).empty;
    defer params.deinit(allocator);
    var first = true;
    try appendBrowserStringParam(allocator, &params, &first, "using", using);
    try appendBrowserStringParam(allocator, &params, &first, "value", value);
    try appendBrowserBoolParam(allocator, &params, &first, "all", all);
    try appendBrowserCommonParams(allocator, &params, &first, query, budget);
    return browserJsonResource(
        allocator,
        ep,
        "browser_find",
        params.items,
        budget,
        "marionette",
        "element_query",
        .elements,
    );
}

fn browserElementTextResource(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    raw_query: ?[]const u8,
    start_ns: u64,
    handle: []const u8,
) !ResourceContent {
    const query = try parseBrowserQuery(allocator, raw_query);
    try browserQueryAllowOnly(query, &browser_port_timeout_keys);
    const budget = try browserBudget(query, browser_marionette_timeout_default_ms, start_ns);
    var params = std.ArrayList(u8).empty;
    defer params.deinit(allocator);
    var first = true;
    try appendBrowserStringParam(allocator, &params, &first, "element", handle);
    try appendBrowserCommonParams(allocator, &params, &first, query, budget);
    return browserJsonResource(
        allocator,
        ep,
        "browser_text",
        params.items,
        budget,
        "marionette",
        "element_text",
        .text,
    );
}

fn browserDevtoolsStateResource(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    raw_query: ?[]const u8,
    start_ns: u64,
) !ResourceContent {
    const query = try parseBrowserQuery(allocator, raw_query);
    try browserQueryAllowOnly(query, &[_][]const u8{ "connect", "port", "timeout_ms" });
    const connect = try browserQueryBool(query, "connect");
    const budget = try browserBudget(query, browser_devtools_timeout_default_ms, start_ns);
    var params = std.ArrayList(u8).empty;
    defer params.deinit(allocator);
    var first = true;
    if (connect) |value| {
        try appendBrowserBoolParam(allocator, &params, &first, "connect", value);
    }
    try appendBrowserCommonParams(allocator, &params, &first, query, budget);
    const extra: ?[]const u8 = if (first) null else params.items;
    return browserJsonResource(
        allocator,
        ep,
        "rdp_state",
        extra,
        budget,
        "devtools",
        "devtools_state",
        .devtools_state,
    );
}

fn browserTabsResource(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    raw_query: ?[]const u8,
    start_ns: u64,
) !ResourceContent {
    const query = try parseBrowserQuery(allocator, raw_query);
    try browserQueryAllowOnly(query, &browser_port_timeout_keys);
    const budget = try browserBudget(query, browser_devtools_timeout_default_ms, start_ns);
    var params = std.ArrayList(u8).empty;
    defer params.deinit(allocator);
    var first = true;
    try appendBrowserCommonParams(allocator, &params, &first, query, budget);
    const extra: ?[]const u8 = if (first) null else params.items;
    return browserJsonResource(
        allocator,
        ep,
        "rdp_tabs",
        extra,
        budget,
        "devtools",
        "tabs",
        .tabs,
    );
}

fn browserConsoleResource(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    raw_query: ?[]const u8,
    start_ns: u64,
) !ResourceContent {
    const query = try parseBrowserQuery(allocator, raw_query);
    try browserQueryAllowOnly(query, &[_][]const u8{ "since", "limit", "level", "source", "text", "port", "timeout_ms" });
    const since = try browserQueryU64(query, "since", std.math.maxInt(i64));
    const limit = try browserQueryU32(query, "limit", 1, 2000);
    const level = query.get("level");
    const source = query.get("source");
    const text = query.get("text");
    const budget = try browserBudget(query, browser_devtools_timeout_default_ms, start_ns);
    var params = std.ArrayList(u8).empty;
    defer params.deinit(allocator);
    var first = true;
    if (since) |value| try appendBrowserIntParam(allocator, &params, &first, "since", value);
    if (limit) |value| try appendBrowserIntParam(allocator, &params, &first, "limit", value);
    if (level) |value| try appendBrowserStringParam(allocator, &params, &first, "level", value);
    if (source) |value| try appendBrowserStringParam(allocator, &params, &first, "source", value);
    if (text) |value| try appendBrowserStringParam(allocator, &params, &first, "text", value);
    try appendBrowserCommonParams(allocator, &params, &first, query, budget);
    const extra: ?[]const u8 = if (first) null else params.items;
    return browserJsonResource(
        allocator,
        ep,
        "rdp_console",
        extra,
        budget,
        "devtools",
        "console",
        .console,
    );
}

fn browserNetworkListResource(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    raw_query: ?[]const u8,
    start_ns: u64,
) !ResourceContent {
    const query = try parseBrowserQuery(allocator, raw_query);
    try browserQueryAllowOnly(query, &[_][]const u8{ "since", "limit", "url", "method", "failed", "port", "timeout_ms" });
    const since = try browserQueryU64(query, "since", std.math.maxInt(i64));
    const limit = try browserQueryU32(query, "limit", 1, 1000);
    const url = query.get("url");
    const method = query.get("method");
    const failed = try browserQueryBool(query, "failed");
    const budget = try browserBudget(query, browser_devtools_timeout_default_ms, start_ns);
    var params = std.ArrayList(u8).empty;
    defer params.deinit(allocator);
    var first = true;
    if (since) |value| try appendBrowserIntParam(allocator, &params, &first, "since", value);
    if (limit) |value| try appendBrowserIntParam(allocator, &params, &first, "limit", value);
    if (url) |value| try appendBrowserStringParam(allocator, &params, &first, "url", value);
    if (method) |value| try appendBrowserStringParam(allocator, &params, &first, "method", value);
    if (failed) |value| try appendBrowserBoolParam(allocator, &params, &first, "failed", value);
    try appendBrowserCommonParams(allocator, &params, &first, query, budget);
    const extra: ?[]const u8 = if (first) null else params.items;
    return browserJsonResource(
        allocator,
        ep,
        "rdp_network",
        extra,
        budget,
        "devtools",
        "network",
        .network,
    );
}

fn browserNetworkDetailResource(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    raw_query: ?[]const u8,
    start_ns: u64,
    id_key: []const u8,
    id_value: u64,
) !ResourceContent {
    const query = try parseBrowserQuery(allocator, raw_query);
    try browserQueryAllowOnly(query, &[_][]const u8{ "body", "body_max", "port", "timeout_ms" });
    const body = try browserQueryBool(query, "body");
    const body_max = try browserQueryU32(query, "body_max", 0, 8388608);
    const budget = try browserBudget(query, browser_devtools_timeout_default_ms, start_ns);
    var params = std.ArrayList(u8).empty;
    defer params.deinit(allocator);
    var first = true;
    try appendBrowserIntParam(allocator, &params, &first, id_key, id_value);
    if (body) |value| try appendBrowserBoolParam(allocator, &params, &first, "body", value);
    if (body_max) |value| try appendBrowserIntParam(allocator, &params, &first, "body_max", value);
    try appendBrowserCommonParams(allocator, &params, &first, query, budget);
    return browserJsonResource(
        allocator,
        ep,
        "rdp_network_detail",
        params.items,
        budget,
        "devtools",
        "network_detail",
        .network_detail,
    );
}

fn browserDomResource(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    raw_query: ?[]const u8,
    start_ns: u64,
) !ResourceContent {
    const query = try parseBrowserQuery(allocator, raw_query);
    try browserQueryAllowOnly(query, &[_][]const u8{
        "selector", "all", "limit", "selectors", "html", "html_max", "port", "timeout_ms",
    });
    const selector = query.get("selector") orelse return error.ResourceInvalidArgument;
    const all = try browserQueryBool(query, "all");
    const limit = try browserQueryU32(query, "limit", 1, 200);
    const selectors = try browserQueryBool(query, "selectors");
    const html = try browserQueryBool(query, "html");
    const html_max = try browserQueryU32(query, "html_max", 1024, 8388608);
    const budget = try browserBudget(query, browser_devtools_timeout_default_ms, start_ns);
    var params = std.ArrayList(u8).empty;
    defer params.deinit(allocator);
    var first = true;
    try appendBrowserStringParam(allocator, &params, &first, "selector", selector);
    if (all) |value| try appendBrowserBoolParam(allocator, &params, &first, "all", value);
    if (limit) |value| try appendBrowserIntParam(allocator, &params, &first, "limit", value);
    if (selectors) |value| try appendBrowserBoolParam(allocator, &params, &first, "selectors", value);
    if (html) |value| try appendBrowserBoolParam(allocator, &params, &first, "html", value);
    if (html_max) |value| try appendBrowserIntParam(allocator, &params, &first, "html_max", value);
    try appendBrowserCommonParams(allocator, &params, &first, query, budget);
    return browserJsonResource(
        allocator,
        ep,
        "rdp_dom_query",
        params.items,
        budget,
        "devtools",
        "dom",
        .dom,
    );
}

fn parseBrowserPathId(raw: []const u8, max: u64) !u64 {
    if (raw.len == 0 or raw.len > 20) return error.ResourceNotFound;
    for (raw) |ch| {
        if (ch < '0' or ch > '9') return error.ResourceNotFound;
    }
    const value = std.fmt.parseInt(u64, raw, 10) catch return error.ResourceNotFound;
    if (value > max) return error.ResourceNotFound;
    return value;
}

fn browserResource(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    path: []const u8,
    raw_query: ?[]const u8,
    start_ns: u64,
) !ResourceContent {
    if (!ep.winmcpEnabled()) return error.ResourceUnsupported;
    if (!std.mem.startsWith(u8, path, "/browser/")) return error.ResourceNotFound;
    const tail = path["/browser/".len..];
    if (std.mem.eql(u8, tail, "marionette")) {
        return browserMarionetteStateResource(allocator, ep, raw_query, start_ns);
    }
    if (std.mem.eql(u8, tail, "marionette/screenshot")) {
        return browserScreenshotResource(allocator, ep, raw_query, start_ns, null);
    }
    if (std.mem.eql(u8, tail, "elements")) {
        return browserElementsResource(allocator, ep, raw_query, start_ns);
    }
    if (std.mem.startsWith(u8, tail, "elements/")) {
        const rest = tail["elements/".len..];
        const text_suffix = "/text";
        const shot_suffix = "/screenshot";
        const raw_handle: []const u8 = if (std.mem.endsWith(u8, rest, text_suffix))
            rest[0 .. rest.len - text_suffix.len]
        else if (std.mem.endsWith(u8, rest, shot_suffix))
            rest[0 .. rest.len - shot_suffix.len]
        else
            return error.ResourceNotFound;
        if (raw_handle.len == 0 or std.mem.indexOfScalar(u8, raw_handle, '/') != null) {
            return error.ResourceNotFound;
        }
        const handle = percentDecodeEndpointId(allocator, raw_handle) catch return error.ResourceNotFound;
        defer allocator.free(handle);
        if (!validBrowserHandle(handle)) return error.ResourceNotFound;
        if (std.mem.endsWith(u8, rest, text_suffix)) {
            return browserElementTextResource(allocator, ep, raw_query, start_ns, handle);
        }
        return browserScreenshotResource(allocator, ep, raw_query, start_ns, handle);
    }
    if (std.mem.eql(u8, tail, "devtools")) {
        return browserDevtoolsStateResource(allocator, ep, raw_query, start_ns);
    }
    if (std.mem.eql(u8, tail, "tabs")) {
        return browserTabsResource(allocator, ep, raw_query, start_ns);
    }
    if (std.mem.eql(u8, tail, "console")) {
        return browserConsoleResource(allocator, ep, raw_query, start_ns);
    }
    if (std.mem.eql(u8, tail, "network")) {
        return browserNetworkListResource(allocator, ep, raw_query, start_ns);
    }
    if (std.mem.startsWith(u8, tail, "network/resource/")) {
        const raw_id = tail["network/resource/".len..];
        if (std.mem.indexOfScalar(u8, raw_id, '/') != null) return error.ResourceNotFound;
        const id = try parseBrowserPathId(raw_id, 9007199254740991);
        return browserNetworkDetailResource(allocator, ep, raw_query, start_ns, "resource_id", id);
    }
    if (std.mem.startsWith(u8, tail, "network/")) {
        const raw_seq = tail["network/".len..];
        if (std.mem.indexOfScalar(u8, raw_seq, '/') != null) return error.ResourceNotFound;
        const seq = try parseBrowserPathId(raw_seq, std.math.maxInt(i64));
        return browserNetworkDetailResource(allocator, ep, raw_query, start_ns, "seq", seq);
    }
    if (std.mem.eql(u8, tail, "dom")) {
        return browserDomResource(allocator, ep, raw_query, start_ns);
    }
    return error.ResourceNotFound;
}

fn readDesktopResource(allocator: std.mem.Allocator, ep: *const registry_mod.Endpoint, tail: []const u8) !ResourceContent {
    const start_ns = nowNs();
    const qmark = std.mem.indexOfScalar(u8, tail, '?');
    const path = if (qmark) |q| tail[0..q] else tail;
    if (std.mem.eql(u8, path, "/browser") or std.mem.startsWith(u8, path, "/browser/")) {
        const raw_query: ?[]const u8 = if (qmark) |q| tail[q + 1 ..] else null;
        return browserResource(allocator, ep, path, raw_query, start_ns);
    }
    const deadline = start_ns + resourceBudgetNs();
    const query = if (qmark) |q| try parseQueryString(allocator, tail[q + 1 ..]) else QueryParams{};
    const has_query = queryHasAny(query);
    const arguments = try endpointArguments(allocator, ep.id);
    if (path.len == 0) {
        if (has_query) return error.ResourceInvalidArgument;
        return compositeDesktopResource(allocator, ep, arguments, deadline);
    }
    if (std.mem.eql(u8, path, "/features")) {
        if (has_query) return error.ResourceInvalidArgument;
        return featuresResource(allocator, ep, arguments, deadline);
    }
    if (std.mem.eql(u8, path, "/screenshot")) {
        if (has_query) return error.ResourceInvalidArgument;
        return screenshotResource(allocator, ep, arguments, deadline);
    }
    if (std.mem.eql(u8, path, "/clipboard")) {
        if (has_query) return error.ResourceInvalidArgument;
        return clipboardResource(allocator, ep, arguments, deadline);
    }
    if (std.mem.eql(u8, path, "/windows")) {
        if (has_query) return error.ResourceInvalidArgument;
        return windowsResource(allocator, ep, arguments, deadline, null);
    }
    if (std.mem.startsWith(u8, path, "/windows/")) {
        const rest = path["/windows/".len..];
        const ui_marker = "/ui-tree";
        if (std.mem.indexOf(u8, rest, ui_marker)) |marker_pos| {
            const raw_id = rest[0..marker_pos];
            if (raw_id.len == 0 or std.mem.indexOfScalar(u8, raw_id, '/') != null) return error.ResourceNotFound;
            const after = rest[marker_pos + ui_marker.len ..];
            const window_id = percentDecodeEndpointId(allocator, raw_id) catch return error.ResourceNotFound;
            defer allocator.free(window_id);
            if (after.len == 0)
                return agentUiSnapshotResource(allocator, ep, arguments, window_id, null, query, deadline);
            if (after[0] != '/' or after.len == 1) return error.ResourceNotFound;
            if (std.mem.indexOfScalar(u8, after[1..], '/') != null) return error.ResourceNotFound;
            const node_id = percentDecodeEndpointId(allocator, after[1..]) catch return error.ResourceNotFound;
            defer allocator.free(node_id);
            return agentUiSnapshotResource(allocator, ep, arguments, window_id, node_id, query, deadline);
        }
        if (has_query) return error.ResourceInvalidArgument;
        const screenshot_suffix = "/screenshot";
        if (std.mem.endsWith(u8, rest, screenshot_suffix)) {
            const raw_id = rest[0 .. rest.len - screenshot_suffix.len];
            if (raw_id.len == 0 or std.mem.indexOfScalar(u8, raw_id, '/') != null) return error.ResourceNotFound;
            const window_id = percentDecodeEndpointId(allocator, raw_id) catch return error.ResourceNotFound;
            defer allocator.free(window_id);
            return windowScreenshotResource(allocator, ep, arguments, window_id, deadline);
        }
        if (rest.len == 0 or std.mem.indexOfScalar(u8, rest, '/') != null) return error.ResourceNotFound;
        const window_id = percentDecodeEndpointId(allocator, rest) catch return error.ResourceNotFound;
        defer allocator.free(window_id);
        return windowsResource(allocator, ep, arguments, deadline, window_id);
    }
    if (std.mem.eql(u8, path, "/ui-tree")) {
        if (agentUiSnapshotResource(allocator, ep, arguments, null, null, query, deadline)) |res| {
            return res;
        } else |err| {
            if (err != error.ResourceUnsupported) return err;
        }
        if (query.limit != null or query.cursor != null or query.include != null) return error.ResourceUnsupported;
        const depth = query.depth orelse 3;
        if (depth < 1 or depth > 10) return error.ResourceUnsupported;
        const params = try std.fmt.allocPrint(allocator, "\"depth\":{d}", .{depth});
        defer allocator.free(params);
        return helperJsonResource(allocator, ep, arguments, "ui_tree", params, .ui_tree, deadline);
    }
    if (std.mem.startsWith(u8, path, "/monitor/")) {
        if (has_query) return error.ResourceInvalidArgument;
        const rest = path["/monitor/".len..];
        const suffix = "/screenshot";
        if (!std.mem.endsWith(u8, rest, suffix)) return error.ResourceNotFound;
        const label = rest[0 .. rest.len - suffix.len];
        if (label.len == 0 or label.len > 4) return error.ResourceNotFound;
        for (label) |ch| {
            if (ch < '0' or ch > '9') return error.ResourceNotFound;
        }
        const index = std.fmt.parseInt(u32, label, 10) catch return error.ResourceNotFound;
        return monitorScreenshotResource(allocator, ep, arguments, index, deadline);
    }
    return error.ResourceNotFound;
}

/// MCP resource reader. Supports the compatibility vnc://screenshot alias
/// (optionally /{endpoint}) and the desktop://{endpoint}/... resource family.
pub fn readResource(allocator: std.mem.Allocator, uri: []const u8) !ResourceContent {
    if (std.mem.startsWith(u8, uri, "vnc://screenshot")) {
        const prefix = "vnc://screenshot";
        var endpoint_id: ?[]u8 = null;
        if (uri.len > prefix.len) {
            if (uri[prefix.len] != '/') return error.ResourceNotFound;
            const encoded = uri[prefix.len + 1 ..];
            if (encoded.len == 0 or std.mem.indexOfScalar(u8, encoded, '/') != null) return error.ResourceNotFound;
            endpoint_id = percentDecodeEndpointId(allocator, encoded) catch return error.ResourceNotFound;
        }
        defer if (endpoint_id) |id| allocator.free(id);
        const reg = global_registry orelse return error.ResourceUnavailable;
        const ep = if (endpoint_id) |id|
            (reg.getById(id) orelse return error.ResourceNotFound)
        else
            (reg.getDefault() orelse return error.ResourceUnavailable);
        const deadline = nowNs() + resourceBudgetNs();
        const arguments = try endpointArguments(allocator, ep.id);
        return screenshotResource(allocator, ep, arguments, deadline);
    }
    if (!std.mem.startsWith(u8, uri, "desktop://")) return error.ResourceNotFound;
    const rest = uri["desktop://".len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/');
    const encoded_id = if (slash) |p| rest[0..p] else rest;
    if (encoded_id.len == 0) return error.ResourceNotFound;
    const id = percentDecodeEndpointId(allocator, encoded_id) catch return error.ResourceNotFound;
    defer allocator.free(id);
    const reg = global_registry orelse return error.ResourceUnavailable;
    const ep = reg.getById(id) orelse return error.ResourceNotFound;
    const tail = if (slash) |p| rest[p..] else "";
    return readDesktopResource(allocator, ep, tail);
}

pub const SubscriptionTarget = struct {
    endpoint_id: []const u8,
    kind: subscriptions_mod.Kind,
    /// Owned by the caller when non-null.
    window_id: ?[]u8,
};

fn rejectSubscriptionQuery(raw_query: ?[]const u8) !void {
    if (raw_query != null) return error.ResourceInvalidArgument;
}

fn validateSubscriptionTreeQuery(allocator: std.mem.Allocator, raw_query: ?[]const u8) !void {
    const q = raw_query orelse return;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    _ = parseQueryString(arena.allocator(), q) catch return error.ResourceInvalidArgument;
}

fn decodeSubscriptionSegment(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    if (raw.len == 0 or std.mem.indexOfScalar(u8, raw, '/') != null)
        return error.ResourceNotFound;
    const decoded = percentDecodeEndpointId(allocator, raw) catch return error.ResourceNotFound;
    if (decoded.len == 0) {
        allocator.free(decoded);
        return error.ResourceNotFound;
    }
    return decoded;
}

/// Parse and validate a resource URI as a subscription target. Returns the
/// endpoint id (borrowed from the registry), resource kind and optionally an
/// owned decoded window id. Unsupported subscription targets map to
/// ResourceUnsupported so a subscriptions/listen acknowledgement can omit
/// them without failing the whole stream.
pub fn parseSubscriptionUri(allocator: std.mem.Allocator, uri: []const u8) !SubscriptionTarget {
    const reg = global_registry orelse return error.ResourceUnavailable;
    if (std.mem.startsWith(u8, uri, "vnc://screenshot")) {
        const prefix = "vnc://screenshot";
        if (uri.len > prefix.len and uri[prefix.len] != '/')
            return error.ResourceNotFound;
        var endpoint_id: ?[]u8 = null;
        if (uri.len > prefix.len) {
            const encoded = uri[prefix.len + 1 ..];
            if (encoded.len == 0 or std.mem.indexOfScalar(u8, encoded, '/') != null)
                return error.ResourceNotFound;
            endpoint_id = percentDecodeEndpointId(allocator, encoded) catch return error.ResourceNotFound;
        }
        defer if (endpoint_id) |id| allocator.free(id);
        const ep = if (endpoint_id) |id|
            (reg.getById(id) orelse return error.ResourceNotFound)
        else
            (reg.getDefault() orelse return error.ResourceUnavailable);
        if (!ep.winmcpEnabled()) return error.ResourceUnsupported;
        return .{ .endpoint_id = ep.id, .kind = .screenshot, .window_id = null };
    }
    if (!std.mem.startsWith(u8, uri, "desktop://")) return error.ResourceNotFound;
    const rest = uri["desktop://".len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/');
    const encoded_id = if (slash) |p| rest[0..p] else rest;
    if (encoded_id.len == 0) return error.ResourceNotFound;
    const id = percentDecodeEndpointId(allocator, encoded_id) catch return error.ResourceNotFound;
    defer allocator.free(id);
    const ep = reg.getById(id) orelse return error.ResourceNotFound;
    if (!ep.winmcpEnabled()) return error.ResourceUnsupported;
    const tail0 = if (slash) |p| rest[p..] else "";
    if (tail0.len == 0) return error.ResourceUnsupported;
    const qmark = std.mem.indexOfScalar(u8, tail0, '?');
    const path = if (qmark) |q| tail0[0..q] else tail0;
    const raw_query: ?[]const u8 = if (qmark) |q| tail0[q + 1 ..] else null;

    if (std.mem.eql(u8, path, "/features")) {
        try rejectSubscriptionQuery(raw_query);
        return .{ .endpoint_id = ep.id, .kind = .features, .window_id = null };
    }
    if (std.mem.eql(u8, path, "/windows")) {
        try rejectSubscriptionQuery(raw_query);
        return .{ .endpoint_id = ep.id, .kind = .windows, .window_id = null };
    }
    if (std.mem.eql(u8, path, "/clipboard")) {
        try rejectSubscriptionQuery(raw_query);
        return .{ .endpoint_id = ep.id, .kind = .clipboard, .window_id = null };
    }
    if (std.mem.eql(u8, path, "/screenshot")) {
        try rejectSubscriptionQuery(raw_query);
        return .{ .endpoint_id = ep.id, .kind = .screenshot, .window_id = null };
    }
    if (std.mem.eql(u8, path, "/ui-tree")) {
        try validateSubscriptionTreeQuery(allocator, raw_query);
        return .{ .endpoint_id = ep.id, .kind = .ui_tree, .window_id = null };
    }
    if (std.mem.startsWith(u8, path, "/windows/")) {
        const restp = path["/windows/".len..];
        const ui_marker = "/ui-tree";
        if (std.mem.indexOf(u8, restp, ui_marker)) |marker_pos| {
            const raw_id = restp[0..marker_pos];
            if (raw_id.len == 0 or std.mem.indexOfScalar(u8, raw_id, '/') != null)
                return error.ResourceNotFound;
            const after = restp[marker_pos + ui_marker.len ..];
            if (after.len > 0) {
                if (after[0] != '/' or after.len == 1) return error.ResourceNotFound;
                if (std.mem.indexOfScalar(u8, after[1..], '/') != null)
                    return error.ResourceNotFound;
                const node_id = try decodeSubscriptionSegment(allocator, after[1..]);
                allocator.free(node_id);
            }
            try validateSubscriptionTreeQuery(allocator, raw_query);
            const window_id = try decodeSubscriptionSegment(allocator, raw_id);
            return .{ .endpoint_id = ep.id, .kind = .window_ui_tree, .window_id = window_id };
        }
        const screenshot_suffix = "/screenshot";
        if (std.mem.endsWith(u8, restp, screenshot_suffix)) {
            try rejectSubscriptionQuery(raw_query);
            const raw_id = restp[0 .. restp.len - screenshot_suffix.len];
            const window_id = try decodeSubscriptionSegment(allocator, raw_id);
            return .{ .endpoint_id = ep.id, .kind = .window_screenshot, .window_id = window_id };
        }
        if (restp.len == 0 or std.mem.indexOfScalar(u8, restp, '/') != null)
            return error.ResourceNotFound;
        try rejectSubscriptionQuery(raw_query);
        const window_id = try decodeSubscriptionSegment(allocator, restp);
        return .{ .endpoint_id = ep.id, .kind = .window, .window_id = window_id };
    }
    if (std.mem.startsWith(u8, path, "/monitor/")) {
        try rejectSubscriptionQuery(raw_query);
        const restm = path["/monitor/".len..];
        const suffix = "/screenshot";
        if (!std.mem.endsWith(u8, restm, suffix)) return error.ResourceNotFound;
        const label = restm[0 .. restm.len - suffix.len];
        if (label.len == 0 or label.len > 4) return error.ResourceNotFound;
        for (label) |ch| {
            if (ch < '0' or ch > '9') return error.ResourceNotFound;
        }
        _ = std.fmt.parseInt(u32, label, 10) catch return error.ResourceNotFound;
        return .{ .endpoint_id = ep.id, .kind = .monitor_screenshot, .window_id = null };
    }
    if (std.mem.eql(u8, path, "/browser") or std.mem.startsWith(u8, path, "/browser/"))
        return error.ResourceUnsupported;
    return error.ResourceNotFound;
}

pub const NotificationSupport = struct {
    supported: bool = false,
    events_mask: u8 = 0,
};

pub fn anyWinMCPEndpointConfigured() bool {
    const reg = global_registry orelse return false;
    for (reg.endpoints) |ep| {
        if (ep.winmcpEnabled()) return true;
    }
    return false;
}

/// Probe fresh protocol 2 capabilities for an endpoint and return whether it
/// advertises the notifications feature and which event kinds it supports.
pub fn probeEndpointNotificationSupport(
    allocator: std.mem.Allocator,
    endpoint_id: []const u8,
    deadline: u64,
) !NotificationSupport {
    const reg = global_registry orelse return error.ResourceUnavailable;
    const ep = reg.getById(endpoint_id) orelse return error.ResourceNotFound;
    if (!ep.winmcpEnabled()) return error.ResourceUnsupported;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const args = try endpointArguments(aa, ep.id);
    const timeout = helperTimeoutForDeadline(deadline) orelse return error.ResourceUnavailable;
    const response = callHelperWithDeadline(aa, args, "capabilities", "\"protocol\":2", timeout, deadline) catch |err| {
        if (err == error.AgentCommandUnsupported) return .{};
        return err;
    };
    const parsed = std.json.parseFromSlice(JsonValue, aa, response, .{ .ignore_unknown_fields = true }) catch
        return error.ResourceUnavailable;
    if (capabilities_mod.validateBoundedRoot(parsed.value, response.len) == null)
        return .{};
    if (parsed.value != .object) return .{};
    const data_val = parsed.value.object.get("data") orelse return .{};
    if (data_val != .object) return .{};
    const data = data_val.object;
    const protocol_val = data.get("protocol") orelse return .{};
    if (protocol_val != .integer or protocol_val.integer != 2) return .{};
    if (!jsonArrayContains(data.get("features"), "notifications")) return .{};
    if (!jsonArrayContains(data.get("features"), "request_ids") or
        !jsonArrayContains(data.get("features"), "concurrent_requests"))
        return .{};
    var support = NotificationSupport{ .supported = true };
    if (data.get("notifications")) |n| {
        if (n == .object) {
            if (n.object.get("events")) |ev| {
                if (ev == .array and ev.array.items.len <= 32) {
                    for (ev.array.items) |item| {
                        if (item != .string) continue;
                        if (subscriptions_mod.eventKindFromName(item.string)) |kind| {
                            support.events_mask |= subscriptions_mod.eventMask(kind);
                        }
                    }
                }
            }
        }
    }
    return support;
}

/// Update the WinMCP agent's connection subscription mask for one endpoint.
/// Mask 0 clears all event kinds on that connection.
pub fn syncEndpointEventSubscription(
    allocator: std.mem.Allocator,
    endpoint_id: []const u8,
    mask: u8,
    deadline: u64,
) !void {
    const reg = global_registry orelse return error.ResourceUnavailable;
    const ep = reg.getById(endpoint_id) orelse return error.ResourceNotFound;
    if (!ep.winmcpEnabled()) return error.ResourceUnsupported;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var params: std.ArrayList(u8) = .empty;
    try params.appendSlice(aa, "\"events\":[");
    const defs = [_]struct { bit: u8, name: []const u8 }{
        .{ .bit = subscriptions_mod.event_windows_changed, .name = "windows_changed" },
        .{ .bit = subscriptions_mod.event_clipboard_changed, .name = "clipboard_changed" },
        .{ .bit = subscriptions_mod.event_display_changed, .name = "display_changed" },
        .{ .bit = subscriptions_mod.event_session_changed, .name = "session_changed" },
        .{ .bit = subscriptions_mod.event_ui_changed, .name = "ui_changed" },
    };
    var first = true;
    for (defs) |def| {
        if ((mask & def.bit) == 0) continue;
        if (!first) try params.append(aa, ',');
        first = false;
        try params.append(aa, '"');
        try params.appendSlice(aa, def.name);
        try params.append(aa, '"');
    }
    try params.append(aa, ']');
    const args = try endpointArguments(aa, ep.id);
    const timeout = helperTimeoutForDeadline(deadline) orelse return error.ResourceUnavailable;
    const response = callHelperWithDeadline(aa, args, "subscribe_events", params.items, timeout, deadline) catch |err| {
        if (err == error.AgentCommandUnsupported or err == error.AgentFeatureUnsupported)
            return error.ResourceUnsupported;
        return err;
    };
    const parsed = std.json.parseFromSlice(JsonValue, aa, response, .{ .ignore_unknown_fields = true }) catch
        return error.ResourceUnavailable;
    if (parsed.value != .object) return error.ResourceUnavailable;
    if (helperClassifyParsedReply(parsed.value.object, "subscribe_events") != .ok)
        return error.ResourceUnavailable;
}

/// MCP tool content response helpers
fn textContent(allocator: std.mem.Allocator, text: []const u8) !JsonValue {
    var content_arr = std.json.Array.init(allocator);
    var item = std.json.ObjectMap.init(allocator);
    try item.put("type", JsonValue{ .string = "text" });
    try item.put("text", JsonValue{ .string = text });
    try content_arr.append(JsonValue{ .object = item });

    var result = std.json.ObjectMap.init(allocator);
    try result.put("content", JsonValue{ .array = content_arr });
    return JsonValue{ .object = result };
}

fn imageContentWithMeta(allocator: std.mem.Allocator, jpeg_data: []const u8, meta_text: []const u8) !JsonValue {
    const base64_encoder = std.base64.standard;
    const encoded_len = base64_encoder.Encoder.calcSize(jpeg_data.len);
    const encoded = try allocator.alloc(u8, encoded_len);
    _ = base64_encoder.Encoder.encode(encoded, jpeg_data);

    var content_arr = std.json.Array.init(allocator);

    // Text metadata (resolution, etc.). Own the copy: callers build it in
    // temporary buffers that are released when their function returns, while
    // the serialized result is consumed after the tool handler returns.
    var text_item = std.json.ObjectMap.init(allocator);
    try text_item.put("type", JsonValue{ .string = "text" });
    try text_item.put("text", JsonValue{ .string = try allocator.dupe(u8, meta_text) });
    try content_arr.append(JsonValue{ .object = text_item });

    // Image data
    var img_item = std.json.ObjectMap.init(allocator);
    try img_item.put("type", JsonValue{ .string = "image" });
    try img_item.put("data", JsonValue{ .string = encoded });
    try img_item.put("mimeType", JsonValue{ .string = "image/jpeg" });
    try content_arr.append(JsonValue{ .object = img_item });

    var result = std.json.ObjectMap.init(allocator);
    try result.put("content", JsonValue{ .array = content_arr });
    return JsonValue{ .object = result };
}

fn imageContent(allocator: std.mem.Allocator, jpeg_data: []const u8) !JsonValue {
    const base64_encoder = std.base64.standard;
    const encoded_len = base64_encoder.Encoder.calcSize(jpeg_data.len);
    const encoded = try allocator.alloc(u8, encoded_len);
    _ = base64_encoder.Encoder.encode(encoded, jpeg_data);

    var content_arr = std.json.Array.init(allocator);
    var item = std.json.ObjectMap.init(allocator);
    try item.put("type", JsonValue{ .string = "image" });
    try item.put("data", JsonValue{ .string = encoded });
    try item.put("mimeType", JsonValue{ .string = "image/jpeg" });
    try content_arr.append(JsonValue{ .object = item });

    var result = std.json.ObjectMap.init(allocator);
    try result.put("content", JsonValue{ .array = content_arr });
    return JsonValue{ .object = result };
}

/// Main tool dispatch — called by MCP server
/// Test support: serialize access to the package globals and clear them
/// after an external test tears down its registry and pools.
pub fn lockTestGlobals() void {
    tool_globals_mutex.lock();
}

pub fn unlockTestGlobals() void {
    tool_globals_mutex.unlock();
}

pub fn clearTestGlobals() void {
    connections = null;
    helper_connections = null;
    global_registry = null;
}

const batch_max_steps: usize = 32;
const batch_max_wait_ms: i64 = 10000;
const batch_max_images: usize = 4;
const batch_max_image_b64_bytes: usize = 8 * 1024 * 1024;
const batch_max_summary_bytes: usize = 512;
var test_batch_max_image_b64_bytes: ?usize = null;

const BatchCall = struct {
    tool: []const u8,
    args: ?JsonValue,
};

const BatchStep = union(enum) {
    wait_ms: u64,
    call: BatchCall,
};

const batch_allowed_tools = [_][]const u8{
    "vnc_screenshot",
    "vnc_capture_burst",
    "vnc_probe",
    "vnc_grid",
    "vnc_click",
    "vnc_type_text",
    "vnc_key_press",
    "vnc_move_mouse",
    "vnc_drag",
    "vnc_scroll",
    "vnc_clipboard_set",
    "vnc_paste_text",
    "vnc_list_endpoints",
    "vnc_cursor_position",
    "vnc_window_list",
    "vnc_active_window",
    "vnc_set_active_window",
    "vnc_manage_window",
    "vnc_move_window",
    "vnc_resize_window",
    "vnc_wait_for_window",
    "vnc_run_command",
    "vnc_shell",
    "vnc_shell_state",
    "vnc_browser_eval",
    "vnc_browser",
    "vnc_browser_devtools_eval",
    "vnc_browser_devtools",
    "vnc_screen_info",
    "vnc_upload_file",
    "vnc_download_file",
    "vnc_ocr_region",
    "vnc_clipboard_get",
    "vnc_helper_clipboard_get",
    "vnc_helper_clipboard_set",
    "vnc_ui_tree",
    "vnc_ui_element_text",
    "vnc_ui_click_element",
    "vnc_registry_read",
    "vnc_registry_write",
    "vnc_registry_list",
    "vnc_list_processes",
    "vnc_kill_process",
    "vnc_list_services",
    "vnc_service_control",
    "vnc_browser_find",
    "vnc_browser_text",
    "vnc_browser_screenshot",
    "vnc_browser_state",
    "vnc_browser_console",
    "vnc_browser_network",
    "vnc_browser_dom",
};

fn batchToolAllowed(name: []const u8) bool {
    for (batch_allowed_tools) |allowed| {
        if (std.mem.eql(u8, name, allowed)) return true;
    }
    return false;
}

fn batchUnknownKey(obj: std.json.ObjectMap, allowed: []const []const u8) ?[]const u8 {
    var it = obj.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        var found = false;
        for (allowed) |want| {
            if (std.mem.eql(u8, key, want)) {
                found = true;
                break;
            }
        }
        if (!found) return key;
    }
    return null;
}

fn batchAppendSummaryText(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8, max_len: usize) !bool {
    if (out.items.len > 0) {
        if (out.items.len >= max_len) return true;
        try out.append(allocator, '\n');
    }
    if (out.items.len >= max_len) return true;
    const remaining = max_len - out.items.len;
    if (text.len <= remaining) {
        try out.appendSlice(allocator, text);
        return false;
    }
    var end: usize = 0;
    while (end < text.len and end < remaining) {
        const n = std.unicode.utf8ByteSequenceLength(text[end]) catch break;
        if (end + n > remaining or end + n > text.len) break;
        _ = std.unicode.utf8Decode(text[end..][0..n]) catch break;
        end += n;
    }
    try out.appendSlice(allocator, text[0..end]);
    return true;
}

fn batchStopReason(deadline_ns: u64) []const u8 {
    if (deadlineExpired(deadline_ns)) return "deadline_exceeded";
    if (tls_cancel) |c| {
        if (c.deadline_ns != 0 and nowNs() >= c.deadline_ns) return "deadline_exceeded";
    }
    return "cancelled";
}

fn batchWait(ms: u64, deadline_ns: u64) bool {
    var remaining_ns: u64 = ms * std.time.ns_per_ms;
    while (remaining_ns > 0) {
        if (callCancelled() or deadlineExpired(deadline_ns)) return false;
        var step_ns = @min(remaining_ns, 50 * std.time.ns_per_ms);
        if (deadline_ns != 0) {
            const now = nowNs();
            if (now >= deadline_ns) return false;
            step_ns = @min(step_ns, deadline_ns - now);
        }
        if (step_ns == 0) return false;
        std.Thread.sleep(step_ns);
        remaining_ns -= @min(remaining_ns, step_ns);
    }
    return !callCancelled() and !deadlineExpired(deadline_ns);
}

/// vnc_batch - execute an ordered bounded sequence of existing tools and waits.
///
/// Steps are validated completely before the first action runs. Nested
/// vnc_batch and vnc_calibrate steps are rejected. Images returned by steps are
/// included only up to batch_max_images and an 8 MiB total base64 cap; every
/// step still gets a bounded text summary.
fn toolBatch(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return errorTextContent(allocator, "ERROR: vnc_batch arguments must be an object")) else return errorTextContent(allocator, "ERROR: vnc_batch requires an arguments object");

    if (batchUnknownKey(args, &.{ "endpoint", "stop_on_error", "steps" })) |bad| {
        const msg = try std.fmt.allocPrint(allocator, "ERROR: unknown vnc_batch argument '{s}'", .{bad});
        defer allocator.free(msg);
        return errorTextContent(allocator, msg);
    }

    var stop_on_error = true;
    if (args.get("stop_on_error")) |v| {
        if (v != .bool) return errorTextContent(allocator, "ERROR: 'stop_on_error' must be a boolean");
        stop_on_error = v.bool;
    }

    var batch_endpoint: ?[]const u8 = null;
    if (args.get("endpoint")) |v| {
        if (v != .string or v.string.len == 0) return errorTextContent(allocator, "ERROR: 'endpoint' must be a non-empty string");
        batch_endpoint = v.string;
    }

    const steps_val = args.get("steps") orelse return errorTextContent(allocator, "ERROR: 'steps' is required");
    if (steps_val != .array) return errorTextContent(allocator, "ERROR: 'steps' must be an array");
    const steps = steps_val.array.items;
    if (steps.len == 0) return errorTextContent(allocator, "ERROR: 'steps' must contain at least one step");
    if (steps.len > batch_max_steps) {
        const msg = try std.fmt.allocPrint(allocator, "ERROR: 'steps' exceeds the maximum of {d} steps", .{batch_max_steps});
        defer allocator.free(msg);
        return errorTextContent(allocator, msg);
    }

    var parsed_steps = std.ArrayList(BatchStep){};
    defer parsed_steps.deinit(allocator);

    for (steps, 0..) |step_val, idx| {
        if (step_val != .object) {
            const msg = try std.fmt.allocPrint(allocator, "ERROR: steps[{d}] must be an object", .{idx});
            defer allocator.free(msg);
            return errorTextContent(allocator, msg);
        }
        const obj = step_val.object;
        if (batchUnknownKey(obj, &.{ "tool", "action", "arguments", "wait_ms" })) |bad| {
            const msg = try std.fmt.allocPrint(allocator, "ERROR: steps[{d}] has unknown field '{s}'", .{ idx, bad });
            defer allocator.free(msg);
            return errorTextContent(allocator, msg);
        }

        const wait_v = obj.get("wait_ms");
        const tool_v = obj.get("tool");
        const action_v = obj.get("action");
        const args_v = obj.get("arguments");

        if (wait_v) |wv| {
            if (tool_v != null or action_v != null or args_v != null) {
                const msg = try std.fmt.allocPrint(allocator, "ERROR: steps[{d}] wait_ms cannot be combined with tool/action/arguments", .{idx});
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            }
            if (wv != .integer or wv.integer < 0 or wv.integer > batch_max_wait_ms) {
                const msg = try std.fmt.allocPrint(allocator, "ERROR: steps[{d}].wait_ms must be an integer from 0 to {d}", .{ idx, batch_max_wait_ms });
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            }
            try parsed_steps.append(allocator, .{ .wait_ms = @intCast(wv.integer) });
            continue;
        }

        if (tool_v == null and action_v == null) {
            const msg = try std.fmt.allocPrint(allocator, "ERROR: steps[{d}] needs tool/action or wait_ms", .{idx});
            defer allocator.free(msg);
            return errorTextContent(allocator, msg);
        }
        if (tool_v != null and action_v != null) {
            const msg = try std.fmt.allocPrint(allocator, "ERROR: steps[{d}] must specify only one of tool or action", .{idx});
            defer allocator.free(msg);
            return errorTextContent(allocator, msg);
        }
        const name_val = tool_v orelse action_v.?;
        if (name_val != .string or name_val.string.len == 0) {
            const msg = try std.fmt.allocPrint(allocator, "ERROR: steps[{d}] tool/action must be a non-empty string", .{idx});
            defer allocator.free(msg);
            return errorTextContent(allocator, msg);
        }
        const raw_name = name_val.string;
        if (std.mem.eql(u8, raw_name, "wait") or std.mem.eql(u8, raw_name, "vnc_wait")) {
            const msg = try std.fmt.allocPrint(allocator, "ERROR: steps[{d}] uses wait_ms for wait steps", .{idx});
            defer allocator.free(msg);
            return errorTextContent(allocator, msg);
        }
        const canonical = if (std.mem.startsWith(u8, raw_name, "vnc_"))
            try allocator.dupe(u8, raw_name)
        else
            try std.fmt.allocPrint(allocator, "vnc_{s}", .{raw_name});
        if (std.mem.eql(u8, canonical, "vnc_batch")) {
            return errorTextContent(allocator, "ERROR: recursive vnc_batch steps are not allowed");
        }
        if (std.mem.eql(u8, canonical, "vnc_calibrate")) {
            return errorTextContent(allocator, "ERROR: vnc_calibrate steps are not allowed inside vnc_batch");
        }
        if (!batchToolAllowed(canonical)) {
            const msg = try std.fmt.allocPrint(allocator, "ERROR: steps[{d}] unknown tool '{s}'", .{ idx, raw_name });
            defer allocator.free(msg);
            return errorTextContent(allocator, msg);
        }

        var step_args: ?JsonValue = null;
        if (args_v) |av| {
            if (av != .object) {
                const msg = try std.fmt.allocPrint(allocator, "ERROR: steps[{d}].arguments must be an object", .{idx});
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            }
            var map = std.json.ObjectMap.init(allocator);
            var it = av.object.iterator();
            while (it.next()) |entry| {
                try map.put(entry.key_ptr.*, entry.value_ptr.*);
            }
            if (batch_endpoint) |ep| {
                if (!map.contains("endpoint")) try map.put("endpoint", .{ .string = ep });
            }
            step_args = .{ .object = map };
        } else if (batch_endpoint) |ep| {
            var map = std.json.ObjectMap.init(allocator);
            try map.put("endpoint", .{ .string = ep });
            step_args = .{ .object = map };
        }
        try parsed_steps.append(allocator, .{ .call = .{ .tool = canonical, .args = step_args } });
    }

    const deadline = toolDeadlineNs(multi_step_budget_ns);
    const previous_batch_deadline = tls_batch_deadline_ns;
    tls_batch_deadline_ns = deadline;
    defer tls_batch_deadline_ns = previous_batch_deadline;
    const image_b64_cap = test_batch_max_image_b64_bytes orelse batch_max_image_b64_bytes;
    const total_steps = parsed_steps.items.len;
    var executed: usize = 0;
    var succeeded: usize = 0;
    var failed: usize = 0;
    var images_included_total: usize = 0;
    var images_omitted_total: usize = 0;
    var images_bytes_total: usize = 0;
    var stop_reason: ?[]const u8 = null;
    var step_summaries = std.json.Array.init(allocator);
    var included_images = std.json.Array.init(allocator);

    for (parsed_steps.items, 0..) |step, idx| {
        if (callCancelled() or deadlineExpired(deadline)) {
            stop_reason = batchStopReason(deadline);
            break;
        }

        switch (step) {
            .wait_ms => |ms| {
                if (batchWait(ms, deadline)) {
                    executed += 1;
                    succeeded += 1;
                    var sobj = std.json.ObjectMap.init(allocator);
                    try sobj.put("index", .{ .integer = @intCast(idx) });
                    try sobj.put("wait_ms", .{ .integer = @intCast(ms) });
                    try sobj.put("status", .{ .string = "ok" });
                    const text = try std.fmt.allocPrint(allocator, "waited {d} ms", .{ms});
                    try sobj.put("summary", .{ .string = text });
                    try step_summaries.append(.{ .object = sobj });
                } else {
                    executed += 1;
                    failed += 1;
                    stop_reason = batchStopReason(deadline);
                    var sobj = std.json.ObjectMap.init(allocator);
                    try sobj.put("index", .{ .integer = @intCast(idx) });
                    try sobj.put("wait_ms", .{ .integer = @intCast(ms) });
                    try sobj.put("status", .{ .string = "error" });
                    try sobj.put("summary", .{ .string = "ERROR: wait interrupted by batch deadline or cancellation" });
                    try step_summaries.append(.{ .object = sobj });
                    break;
                }
            },
            .call => |call| {
                // Run each step in a page-backed child arena so transient
                // capture buffers and omitted inner images are released before
                // the next step, independent of parent arena allocations.
                var step_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer step_arena.deinit();
                const step_alloc = step_arena.allocator();
                const inner = handleTool(step_alloc, call.tool, call.args) catch |err| blk: {
                    const msg = try std.fmt.allocPrint(step_alloc, "ERROR: tool failed: {s}", .{@errorName(err)});
                    break :blk try errorTextContent(step_alloc, msg);
                };
                var text_buf = std.ArrayList(u8){};
                var summary_truncated = false;
                var is_error = inner != .object;
                var step_images_total: usize = 0;
                var step_images_included: usize = 0;

                if (inner == .object) {
                    if (inner.object.get("isError")) |e| {
                        if (e == .bool and e.bool) is_error = true;
                    }
                    if (inner.object.get("content")) |content_v| {
                        if (content_v == .array) {
                            for (content_v.array.items) |item| {
                                if (item != .object) continue;
                                const typ = item.object.get("type") orelse continue;
                                if (typ != .string) continue;
                                if (std.mem.eql(u8, typ.string, "text")) {
                                    const tv = item.object.get("text") orelse continue;
                                    if (tv != .string) continue;
                                    if (try batchAppendSummaryText(allocator, &text_buf, tv.string, batch_max_summary_bytes)) {
                                        summary_truncated = true;
                                    }
                                } else if (std.mem.eql(u8, typ.string, "image")) {
                                    step_images_total += 1;
                                    const dv = item.object.get("data") orelse continue;
                                    if (dv != .string) continue;
                                    const mime = if (item.object.get("mimeType")) |m|
                                        (if (m == .string) m.string else "image/jpeg")
                                    else
                                        "image/jpeg";
                                    if (images_included_total < batch_max_images and
                                        images_bytes_total + dv.string.len <= image_b64_cap)
                                    {
                                        const data_copy = try allocator.dupe(u8, dv.string);
                                        const mime_copy = try allocator.dupe(u8, mime);
                                        var img = std.json.ObjectMap.init(allocator);
                                        try img.put("type", .{ .string = "image" });
                                        try img.put("data", .{ .string = data_copy });
                                        try img.put("mimeType", .{ .string = mime_copy });
                                        try included_images.append(.{ .object = img });
                                        images_included_total += 1;
                                        images_bytes_total += dv.string.len;
                                        step_images_included += 1;
                                    } else {
                                        images_omitted_total += 1;
                                    }
                                }
                            }
                        }
                    }
                }
                if (text_buf.items.len == 0) {
                    try text_buf.appendSlice(allocator, if (is_error) "ERROR: tool returned an error" else "ok");
                }

                executed += 1;
                if (is_error) failed += 1 else succeeded += 1;

                var sobj = std.json.ObjectMap.init(allocator);
                try sobj.put("index", .{ .integer = @intCast(idx) });
                try sobj.put("tool", .{ .string = call.tool });
                try sobj.put("status", .{ .string = if (is_error) "error" else "ok" });
                try sobj.put("summary", .{ .string = text_buf.items });
                if (summary_truncated) try sobj.put("summary_truncated", .{ .bool = true });
                try sobj.put("images_total", .{ .integer = @intCast(step_images_total) });
                try sobj.put("images_included", .{ .integer = @intCast(step_images_included) });
                try sobj.put("images_omitted", .{ .integer = @intCast(step_images_total - step_images_included) });
                try step_summaries.append(.{ .object = sobj });

                if (is_error and stop_on_error) {
                    stop_reason = "error";
                    break;
                }
            },
        }
    }

    var summary = std.json.ObjectMap.init(allocator);
    try summary.put("steps_total", .{ .integer = @intCast(total_steps) });
    try summary.put("executed", .{ .integer = @intCast(executed) });
    try summary.put("succeeded", .{ .integer = @intCast(succeeded) });
    try summary.put("failed", .{ .integer = @intCast(failed) });
    try summary.put("stopped_early", .{ .bool = executed < total_steps });
    if (stop_reason) |reason| try summary.put("stop_reason", .{ .string = reason });
    try summary.put("steps", .{ .array = step_summaries });
    try summary.put("images_included", .{ .integer = @intCast(images_included_total) });
    try summary.put("images_omitted", .{ .integer = @intCast(images_omitted_total) });

    const summary_json = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(JsonValue{ .object = summary }, .{})});

    var content_arr = std.json.Array.init(allocator);
    var text_item = std.json.ObjectMap.init(allocator);
    try text_item.put("type", .{ .string = "text" });
    try text_item.put("text", .{ .string = summary_json });
    try content_arr.append(.{ .object = text_item });
    for (included_images.items) |img| try content_arr.append(img);

    var result = std.json.ObjectMap.init(allocator);
    try result.put("content", .{ .array = content_arr });
    if (failed > 0 or executed < total_steps) {
        try result.put("isError", .{ .bool = true });
    }
    return .{ .object = result };
}

pub fn handleTool(allocator: std.mem.Allocator, name: []const u8, arguments: ?JsonValue) anyerror!JsonValue {
    if (std.mem.eql(u8, name, "vnc_batch")) {
        return toolBatch(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_screenshot")) {
        return toolScreenshot(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_capture_burst")) {
        return toolCaptureBurst(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_probe")) {
        return toolProbe(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_grid")) {
        return toolGrid(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_click")) {
        return toolClick(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_type_text")) {
        return toolTypeText(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_key_press")) {
        return toolKeyPress(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_move_mouse")) {
        return toolMoveMouse(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_drag")) {
        return toolDrag(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_scroll")) {
        return toolScroll(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_clipboard_set")) {
        return toolClipboardSet(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_paste_text")) {
        return toolPasteText(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_list_endpoints")) {
        return toolListEndpoints(allocator);
    } else if (std.mem.eql(u8, name, "vnc_cursor_position")) {
        return toolCursorPosition(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_window_list")) {
        return toolWindowList(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_active_window")) {
        return toolActiveWindow(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_set_active_window")) {
        return toolSetActiveWindow(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_manage_window")) {
        return toolManageWindow(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_move_window")) {
        return toolMoveWindow(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_resize_window")) {
        return toolResizeWindow(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_wait_for_window")) {
        return toolWaitForWindow(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_helper_clipboard_get")) {
        return toolHelperClipboardGet(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_helper_clipboard_set")) {
        return toolHelperClipboardSet(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_run_command")) {
        return toolRunCommand(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_shell")) {
        return toolShell(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_shell_state")) {
        return toolShellState(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_browser")) {
        return toolBrowserAction(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_browser_eval")) {
        return toolBrowserEval(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_browser_find")) {
        return toolBrowserFind(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_browser_text")) {
        return toolBrowserElemOp(allocator, arguments, "browser_text");
    } else if (std.mem.eql(u8, name, "vnc_browser_screenshot")) {
        return toolBrowserScreenshot(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_browser_state")) {
        return toolBrowserSimple(allocator, arguments, "browser_state");
    } else if (std.mem.eql(u8, name, "vnc_browser_console") or
        std.mem.eql(u8, name, "vnc_browser_network") or
        std.mem.eql(u8, name, "vnc_browser_dom") or
        std.mem.eql(u8, name, "vnc_browser_devtools_eval") or
        std.mem.eql(u8, name, "vnc_browser_devtools"))
    {
        return toolDevtools(allocator, name, arguments);
    } else if (std.mem.eql(u8, name, "vnc_screen_info")) {
        return toolScreenInfo(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_upload_file")) {
        return toolUploadFile(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_download_file")) {
        return toolDownloadFile(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_ocr_region")) {
        return toolOcrRegion(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_clipboard_get")) {
        return toolClipboardGet(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_ui_tree")) {
        return toolUiTree(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_ui_element_text")) {
        return toolUiElementText(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_ui_click_element")) {
        return toolUiClickElement(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_registry_read")) {
        return toolRegistryRead(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_registry_write")) {
        return toolRegistryWrite(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_registry_list")) {
        return toolRegistryList(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_list_processes")) {
        return toolListProcesses(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_kill_process")) {
        return toolKillProcess(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_list_services")) {
        return toolListServices(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_service_control")) {
        return toolServiceControl(allocator, arguments);
    } else if (std.mem.eql(u8, name, "vnc_calibrate")) {
        return toolCalibrate(allocator, arguments);
    } else {
        return textContent(allocator, "Unknown tool");
    }
}

fn toolScreenshot(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    var quality: u8 = 75;
    var delay_ms: u64 = 0;
    var cursor_highlight = true;
    if (arguments) |args| {
        if (args == .object) {
            if (getInt(args.object, "quality")) |q| {
                quality = @intCast(std.math.clamp(q, 1, 100));
            }
            if (getInt(args.object, "delay")) |d| {
                delay_ms = @intCast(std.math.clamp(d, 0, 10000));
            }
            cursor_highlight = getBoolFlag(args.object, "cursor_highlight", true);
        }
    }

    // Wait for screen to settle after prior actions (click, type, paste)
    if (delay_ms > 0) {
        std.Thread.sleep(delay_ms * std.time.ns_per_ms);
    }

    // Prefer the WinMCP agent's DXGI capture; fall back to RFB framebuffer
    // when the agent is absent or its capture response is unusable.
    const agent_outcome = fetchAgentScreenshotRegionOutcome(allocator, arguments, quality, null, cursor_highlight, null);
    switch (agent_outcome) {
        .data => |shot| {
            if (agentScreenshotContent(allocator, arguments, shot)) |agent_result| return agent_result;
        },
        .unsupported => |err| {
            const ep = getEndpoint(arguments) catch return helperErr(allocator, err);
            if (!ep.vncEnabled()) return helperErr(allocator, err);
        },
        .unavailable => {},
    }

    // VNC framebuffer capture (fallback and non-agent endpoints)
    const fallback = acquireRfbFallback(arguments, 0);
    const client = switch (fallback) {
        .client => |c| c,
        else => return rfbFallbackError(allocator, "screenshot was not taken", "No image was returned.", fallback),
    };
    var frame = try client.screenshotCompositedWithHighlight(allocator, cursor_highlight);
    defer frame.deinit();
    const fb = &frame;
    const jpeg = try image.encodeJpeg(allocator, fb, quality);
    defer allocator.free(jpeg);

    const ep = try getEndpoint(arguments);
    const meta = try formatRfbScreenshotMeta(allocator, ep.id, fb.width, fb.height, client, cursor_highlight);
    return imageContentWithMeta(allocator, jpeg, meta);
}

/// Resolution and cursor metadata so AI agents can compute coordinates, plus
/// calibration state for this endpoint/resolution. Returns owned text;
/// imageContentWithMeta copies it into the result.
fn formatRfbScreenshotMeta(
    allocator: std.mem.Allocator,
    endpoint_id: []const u8,
    width: u16,
    height: u16,
    client: *rfb_client.Client,
    highlighted: bool,
) ![]u8 {
    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    const status = cal.statusLine(allocator, endpoint_id, width, height);
    defer allocator.free(status);
    const base = try std.fmt.allocPrint(allocator, "Resolution: {d}x{d} pixels\n{s}", .{ width, height, status });
    defer allocator.free(base);
    try out.appendSlice(allocator, base);
    try appendRfbCursorSummary(allocator, &out, client, highlighted);
    return out.toOwnedSlice(allocator);
}

fn formatRfbMonitorScreenshotMeta(
    allocator: std.mem.Allocator,
    monitor_index: u32,
    sx: u16,
    sy: u16,
    sw: u16,
    sh: u16,
    fw: u16,
    fh: u16,
    client: *rfb_client.Client,
) ![]u8 {
    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    const base = try std.fmt.allocPrint(
        allocator,
        "Resolution: {d}x{d} pixels (RFB framebuffer crop, monitor {d} at {d},{d} of {d}x{d})",
        .{ sw, sh, monitor_index, sx, sy, fw, fh },
    );
    defer allocator.free(base);
    try out.appendSlice(allocator, base);
    try appendRfbCursorSummary(allocator, &out, client, true);
    return out.toOwnedSlice(allocator);
}

/// vnc_capture_burst (#21) — rapid frame sequence for transient UI states
/// (toasts, hover highlights, animations) whose lifetime is shorter than
/// one screenshot round trip. One non-incremental baseline frame, then
/// ticks on a fixed interval; between ticks incremental server updates are
/// pumped via kqueue waits, so mostly-static screens cost almost nothing
/// per frame. Frames are snapshotted (region crop + scale) at tick time
/// and JPEG-encoded after capture, with quality degraded if the payload
/// cap is exceeded.
fn toolCaptureBurst(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    var count: u32 = 15;
    var interval_ms: u32 = 333;
    var quality: u8 = 60;
    var scale: f32 = 0.5;
    var region: ?[4]u16 = null; // x, y, w, h in framebuffer pixels
    if (arguments) |args| {
        if (args == .object) {
            if (getInt(args.object, "count")) |v| count = @intCast(@max(1, @min(v, 30)));
            if (getInt(args.object, "interval_ms")) |v| interval_ms = @intCast(@max(50, @min(v, 5000)));
            if (getInt(args.object, "quality")) |v| quality = @intCast(@max(1, @min(v, 100)));
            if (getFloat(args.object, "scale")) |v| scale = @floatCast(std.math.clamp(v, 0.05, 4.0));
            const rx_v = getInt(args.object, "region_x");
            const ry_v = getInt(args.object, "region_y");
            const rw_v = getInt(args.object, "region_w");
            const rh_v = getInt(args.object, "region_h");
            if (rx_v != null and ry_v != null and rw_v != null and rh_v != null and
                rw_v.? > 0 and rh_v.? > 0)
            {
                region = .{
                    @intCast(@max(0, @min(rx_v.?, 65535))),
                    @intCast(@max(0, @min(ry_v.?, 65535))),
                    @intCast(@min(rw_v.?, 65535)),
                    @intCast(@min(rh_v.?, 65535)),
                };
            }
        }
    }

    const deadline = toolDeadlineNs(multi_step_budget_ns);
    var timer = try std.time.Timer.start();

    var snaps: std.ArrayList([]u8) = .empty;
    defer for (snaps.items) |s| allocator.free(s);
    var snap_dims: std.ArrayList([2]u16) = .empty;
    defer snap_dims.deinit(allocator);
    var stamps: std.ArrayList(i64) = .empty;
    defer stamps.deinit(allocator);
    var fb_w: u16 = 0;
    var fb_h: u16 = 0;
    var first_rect: [4]u16 = .{ 0, 0, 0, 0 };
    var frame_ok = true;
    var backend: ?FrameBackend = null;
    var rfb_client_opt: ?*rfb_client.Client = null;

    // Agent capture stream: one bounded latest-frame worker initialized with
    // the first frame; fall back to per-tick capture when the agent does not
    // advertise feature stream or rejects the stream start. RFB paths never
    // use the agent stream.
    var stream_conn: ?*helper.HelperConnection = null;
    var stream_seq: u32 = 0;
    if (deadlineRemainingNs(deadline) > 0 and !callCancelled()) {
        const fps_u32: u32 = std.math.clamp(@max(2, @divTrunc(1000 + interval_ms - 1, interval_ms)), 1, 30);
        switch (startAgentCaptureStream(allocator, arguments, @intCast(fps_u32), deadline)) {
            .started => |s| {
                stream_conn = s.conn;
                stream_seq = s.info.sequence;
            },
            .rejected => |msg| allocator.free(msg),
            .unsupported, .unavailable => {},
        }
    }
    defer if (stream_conn) |conn| conn.streamStop(allocator);

    if (stream_conn) |conn| {
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            if (i > 0) {
                const target: i64 = @as(i64, i) * interval_ms;
                while (true) {
                    if (callCancelled() or deadlineExpired(deadline))
                        return errorTextContent(allocator, "ERROR: burst capture canceled or timed out");
                    const now: i64 = @intCast(timer.read() / std.time.ns_per_ms);
                    const remain = target - now;
                    if (remain <= 0) break;
                    const sleep_ms: u64 = @intCast(@min(remain, 50));
                    std.Thread.sleep(sleep_ms * std.time.ns_per_ms);
                }
            }
            const timeout_ms: u32 = @intCast(std.math.clamp(interval_ms * 2, 100, 5000));
            const owner: ?*anyopaque = if (tls_cancel) |c| @ptrCast(c) else null;
            const reply = conn.streamGet(
                allocator,
                if (i == 0) null else stream_seq,
                timeout_ms,
                helperAbortCheck,
                owner,
                deadline,
            ) catch |err| {
                if (err == error.CallCancelled)
                    return errorTextContent(allocator, "ERROR: burst capture canceled or timed out");
                const text = try std.fmt.allocPrint(allocator, "ERROR: agent capture stream failed: {s}", .{@errorName(err)});
                return errorTextContent(allocator, text);
            };
            const stream_frame = switch (reply) {
                .frame => |f| f,
                .rejected => |msg| {
                    defer allocator.free(msg);
                    const text = try std.fmt.allocPrint(allocator, "ERROR: agent capture stream rejected: {s}", .{msg});
                    return errorTextContent(allocator, text);
                },
            };
            var frame = stream_frame.raw;
            defer frame.deinit();
            stream_seq = stream_frame.sequence;
            const dims = frameDims(&frame) catch |err| {
                const text = try std.fmt.allocPrint(allocator, "ERROR: frame capture returned invalid dimensions: {s}", .{@errorName(err)});
                return errorTextContent(allocator, text);
            };
            if (i == 0) {
                fb_w = dims.w;
                fb_h = dims.h;
                first_rect = region orelse .{ 0, 0, dims.w, dims.h };
            } else if (dims.w != fb_w or dims.h != fb_h) {
                const text = try std.fmt.allocPrint(allocator, "ERROR: display resolution changed during burst capture (started {d}x{d}, got {d}x{d}); no frames returned.", .{ fb_w, fb_h, dims.w, dims.h });
                return errorTextContent(allocator, text);
            }
            const rect: [4]u16 = first_rect;
            var snap_w: u16 = 0;
            var snap_h: u16 = 0;
            const snap = try image.snapshotRegionRgbFromRgb(allocator, frame.rgb, dims.w, dims.h, rect[0], rect[1], rect[2], rect[3], scale, &snap_w, &snap_h);
            try snaps.append(allocator, snap);
            try snap_dims.append(allocator, .{ snap_w, snap_h });
            try stamps.append(allocator, @intCast(timer.read() / std.time.ns_per_ms));
        }
        conn.streamStop(allocator);
        stream_conn = null;
    } else {
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            if (i > 0) {
                if (rfb_client_opt) |client| {
                    // RFB fallback: request deltas up front so they stream in
                    // DURING the wait, then pump updates as they arrive.
                    try client.requestUpdate(true);
                }
                const target: i64 = @as(i64, i) * interval_ms;
                while (true) {
                    if (callCancelled() or deadlineExpired(deadline))
                        return errorTextContent(allocator, "ERROR: burst capture canceled or timed out");
                    const now: i64 = @intCast(timer.read() / std.time.ns_per_ms);
                    const remain = target - now;
                    if (remain <= 0) break;
                    if (rfb_client_opt) |client| {
                        if (client.waitForData(@intCast(@min(remain, 50)))) {
                            _ = client.receiveUpdate() catch break;
                        }
                    } else {
                        const sleep_ms: u64 = @intCast(@min(remain, 50));
                        std.Thread.sleep(sleep_ms * std.time.ns_per_ms);
                    }
                }
            }
            var frame: helper.RawFrame = undefined;
            var acquire_rfb_client = false;
            if (i > 0 and backend == .rfb) {
                const client = rfb_client_opt orelse return error.FramebufferNotReady;
                var comp: ?rfb_client.Framebuffer = null;
                defer if (comp) |*c| c.deinit();
                var fbp: *rfb_client.Framebuffer = &(client.framebuffer orelse return error.FramebufferNotReady);
                if (client.cursorVisible()) {
                    comp = try client.compositedFramebuffer(allocator);
                    fbp = &comp.?;
                }
                const rgb = try fbp.toRgb888(allocator);
                frame = .{ .allocator = allocator, .width = fbp.width, .height = fbp.height, .rgb = rgb };
            } else {
                const outcome = captureFrame(allocator, arguments, 1, false, deadline);
                const captured = switch (outcome) {
                    .frame => |f| f,
                    .rejected, .unsupported => return frameCaptureErrorJson(allocator, outcome),
                    .unavailable => |err| return err,
                };
                if (i == 0) {
                    backend = captured.backend;
                    if (backend == .rfb) {
                        acquire_rfb_client = true;
                        frame_ok = !captured.all_black;
                    }
                } else if (backend == null or backend.? != captured.backend) {
                    // A mid-burst fallback (for example the agent binary channel
                    // became unavailable on a dual endpoint) switches remaining
                    // ticks to the RFB delta path.
                    backend = captured.backend;
                    if (backend == .rfb) acquire_rfb_client = true;
                }
                frame = captured.raw;
            }
            defer frame.deinit();
            if (acquire_rfb_client) {
                const rfb_backend = try DesktopBackend.init(arguments);
                rfb_client_opt = try rfb_backend.acquireRfb();
            }
            const dims = frameDims(&frame) catch |err| {
                const text = try std.fmt.allocPrint(allocator, "ERROR: frame capture returned invalid dimensions: {s}", .{@errorName(err)});
                return errorTextContent(allocator, text);
            };
            if (i == 0) {
                fb_w = dims.w;
                fb_h = dims.h;
                first_rect = region orelse .{ 0, 0, dims.w, dims.h };
            } else if (dims.w != fb_w or dims.h != fb_h) {
                const text = try std.fmt.allocPrint(allocator, "ERROR: display resolution changed during burst capture (started {d}x{d}, got {d}x{d}); no frames returned.", .{ fb_w, fb_h, dims.w, dims.h });
                return errorTextContent(allocator, text);
            }
            const rect: [4]u16 = first_rect;
            var snap_w: u16 = 0;
            var snap_h: u16 = 0;
            const snap = try image.snapshotRegionRgbFromRgb(allocator, frame.rgb, dims.w, dims.h, rect[0], rect[1], rect[2], rect[3], scale, &snap_w, &snap_h);
            try snaps.append(allocator, snap);
            try snap_dims.append(allocator, .{ snap_w, snap_h });
            try stamps.append(allocator, @intCast(timer.read() / std.time.ns_per_ms));
        }
    }
    if (rfb_client_opt) |client| client.drainInflight(200);

    // Encode; degrade quality if the payload cap (6MB raw, ~8MB base64) trips
    const payload_cap: usize = 6_000_000;
    var degrade_note: []const u8 = "";
    var q = quality;
    var jpegs = std.ArrayList([]u8){};
    defer for (jpegs.items) |j| allocator.free(j);
    while (true) {
        for (snaps.items, 0..) |s, idx| {
            const sd = snap_dims.items[idx];
            try jpegs.append(allocator, try image.encodeJpegRgb(allocator, s, sd[0], sd[1], q));
        }
        var total: usize = 0;
        for (jpegs.items) |j| total += j.len;
        if (total <= payload_cap) break;
        if (q <= 25) {
            degrade_note = try std.fmt.allocPrint(allocator, "\nNOTE: payload cap hit — kept quality {d}; response may be large.", .{q});
            break;
        }
        for (jpegs.items) |j| allocator.free(j);
        jpegs.clearRetainingCapacity();
        q = @max(25, q - 15);
        degrade_note = try std.fmt.allocPrint(allocator, "\nNOTE: quality reduced to {d} (payload cap).", .{q});
    }

    var meta_buf = std.ArrayList(u8){};
    defer meta_buf.deinit(allocator);
    const header = try std.fmt.allocPrint(allocator, "Burst: {d} frames, interval {d} ms, region {d}x{d}+{d}+{d} @ {d:.2}x scale, Resolution: {d}x{d} framebuffer\nFrames (ms from start):", .{ snaps.items.len, interval_ms, first_rect[2], first_rect[3], first_rect[0], first_rect[1], scale, fb_w, fb_h });
    defer allocator.free(header);
    try meta_buf.appendSlice(allocator, header);
    for (stamps.items, 0..) |t, n| {
        const s = try std.fmt.allocPrint(allocator, " {d}:{d}", .{ n + 1, t });
        defer allocator.free(s);
        try meta_buf.appendSlice(allocator, s);
    }
    try meta_buf.appendSlice(allocator, degrade_note);
    if (!frame_ok) {
        try meta_buf.appendSlice(allocator, "\nWARNING: framebuffer stayed all black through 4 sync attempts — the VNC server may be cold, locked, or not capturing the desktop.");
    }
    try meta_buf.append(allocator, '\n');
    const ep = try getEndpoint(arguments);
    const status = cal.statusLine(allocator, ep.id, fb_w, fb_h);
    defer allocator.free(status);
    try meta_buf.appendSlice(allocator, status);

    const base64_encoder = std.base64.standard;
    var content_arr = std.json.Array.init(allocator);
    var text_item = std.json.ObjectMap.init(allocator);
    try text_item.put("type", JsonValue{ .string = "text" });
    try text_item.put("text", JsonValue{ .string = try allocator.dupe(u8, meta_buf.items) });
    try content_arr.append(JsonValue{ .object = text_item });
    for (jpegs.items) |j| {
        const encoded_len = base64_encoder.Encoder.calcSize(j.len);
        const encoded = try allocator.alloc(u8, encoded_len);
        _ = base64_encoder.Encoder.encode(encoded, j);
        var img_item = std.json.ObjectMap.init(allocator);
        try img_item.put("type", JsonValue{ .string = "image" });
        try img_item.put("data", JsonValue{ .string = encoded });
        try img_item.put("mimeType", JsonValue{ .string = "image/jpeg" });
        try content_arr.append(JsonValue{ .object = img_item });
    }
    var result = std.json.ObjectMap.init(allocator);
    try result.put("content", JsonValue{ .array = content_arr });
    return JsonValue{ .object = result };
}

/// Try to capture a screenshot via the WinMCP agent's native DXGI backend.
/// Returns null if the agent is unavailable, has no DLL, or the response
/// cannot be parsed — the caller should fall back to VNC framebuffer.
const AgentCursorResult = enum { raw, composed, not_separate, free, unknown };
const AgentCursorShape = enum { unknown, color, monochrome, masked_color };

const AgentScreenshotData = struct {
    content_b64: []u8,
    width: i64,
    height: i64,
    virtual_desktop: bool = false,
    origin_x: ?i64 = null,
    origin_y: ?i64 = null,
    has_cursor_meta: bool = false,
    cursor_result: ?AgentCursorResult = null,
    cursor_highlighted: bool = false,
    cursor_visible: bool = false,
    cursor_x: ?i64 = null,
    cursor_y: ?i64 = null,
    cursor_screen_x: ?i64 = null,
    cursor_screen_y: ?i64 = null,
    cursor_hotspot_x: ?i64 = null,
    cursor_hotspot_y: ?i64 = null,
    cursor_width: ?i64 = null,
    cursor_height: ?i64 = null,
    cursor_shape: AgentCursorShape = .unknown,
};

fn parseAgentCursorResult(value: ?JsonValue) ?AgentCursorResult {
    const v = value orelse return null;
    if (v != .string) return .unknown;
    if (std.mem.eql(u8, v.string, "raw")) return .raw;
    if (std.mem.eql(u8, v.string, "composed")) return .composed;
    if (std.mem.eql(u8, v.string, "not_separate")) return .not_separate;
    if (std.mem.eql(u8, v.string, "free")) return .free;
    return .unknown;
}

fn parseAgentCursorShape(value: ?JsonValue) AgentCursorShape {
    const v = value orelse return .unknown;
    if (v != .string) return .unknown;
    if (std.mem.eql(u8, v.string, "color")) return .color;
    if (std.mem.eql(u8, v.string, "monochrome")) return .monochrome;
    if (std.mem.eql(u8, v.string, "masked_color")) return .masked_color;
    return .unknown;
}

fn agentCursorResultName(result: ?AgentCursorResult) []const u8 {
    return switch (result orelse return "unknown") {
        .raw => "raw",
        .composed => "composed",
        .not_separate => "not_separate",
        .free => "free",
        .unknown => "unknown",
    };
}

fn agentCursorShapeName(shape: AgentCursorShape) []const u8 {
    return switch (shape) {
        .unknown => "unknown",
        .color => "color",
        .monochrome => "monochrome",
        .masked_color => "masked_color",
    };
}

fn jsonIntField(data: std.json.ObjectMap, key: []const u8) ?i64 {
    if (data.get(key)) |v| {
        if (v == .integer) return v.integer;
    }
    return null;
}

fn parseAgentScreenshotResponse(allocator: std.mem.Allocator, arguments: ?JsonValue, response: []const u8, deadline_ns: ?u64) ?AgentScreenshotData {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, response, .{
        .ignore_unknown_fields = true,
    }) catch return null;
    defer parsed.deinit();

    const root = if (parsed.value == .object) parsed.value.object else return null;
    const status = if (root.get("status")) |s| (if (s == .string) s.string else null) else null;
    if (status == null or !std.mem.eql(u8, status.?, "ok")) return null;

    const data = if (root.get("data")) |d| (if (d == .object) d.object else null) else null;
    if (data == null) return null;
    const d = data.?;

    const content_b64_ref = if (d.get("content")) |c| (if (c == .string) c.string else null) else null;
    if (content_b64_ref == null or content_b64_ref.?.len == 0) return null;

    const content_b64 = allocator.dupe(u8, content_b64_ref.?) catch return null;

    // Get resolution from agent response (w/h may be 0 for full-screen)
    var res_w: i64 = if (d.get("width")) |w| (if (w == .integer) w.integer else 0) else 0;
    var res_h: i64 = if (d.get("height")) |h| (if (h == .integer) h.integer else 0) else 0;

    // If agent reported 0×0 (full-screen capture), look up actual dims from
    // screen_info within the same call budget; if the lookup cannot finish
    // in time, retain the image with unknown (0x0) dimensions.
    if (res_w <= 0 or res_h <= 0) {
        getScreenDimsDeadline(allocator, arguments, &res_w, &res_h, deadline_ns orelse 0);
    }

    const virtual_desktop = if (d.get("virtual_desktop")) |v|
        (v == .bool and v.bool)
    else
        false;
    const has_cursor_meta = d.get("cursor_result") != null or
        d.get("cursor_highlighted") != null or d.get("cursor_visible") != null;
    const cursor_highlighted = if (d.get("cursor_highlighted")) |v|
        (v == .bool and v.bool)
    else
        false;
    const cursor_visible = if (d.get("cursor_visible")) |v|
        (v == .bool and v.bool)
    else
        false;

    return AgentScreenshotData{
        .content_b64 = content_b64,
        .width = res_w,
        .height = res_h,
        .virtual_desktop = virtual_desktop,
        .origin_x = jsonIntField(d, "origin_x"),
        .origin_y = jsonIntField(d, "origin_y"),
        .has_cursor_meta = has_cursor_meta,
        .cursor_result = parseAgentCursorResult(d.get("cursor_result")),
        .cursor_highlighted = cursor_highlighted,
        .cursor_visible = cursor_visible,
        .cursor_x = jsonIntField(d, "cursor_x"),
        .cursor_y = jsonIntField(d, "cursor_y"),
        .cursor_screen_x = jsonIntField(d, "cursor_screen_x"),
        .cursor_screen_y = jsonIntField(d, "cursor_screen_y"),
        .cursor_hotspot_x = jsonIntField(d, "cursor_hotspot_x"),
        .cursor_hotspot_y = jsonIntField(d, "cursor_hotspot_y"),
        .cursor_width = jsonIntField(d, "cursor_width"),
        .cursor_height = jsonIntField(d, "cursor_height"),
        .cursor_shape = parseAgentCursorShape(d.get("cursor_shape")),
    };
}

fn appendCursorInt(allocator: std.mem.Allocator, out: *std.ArrayList(u8), label: []const u8, value: ?i64) !void {
    const v = value orelse return;
    const seg = try std.fmt.allocPrint(allocator, " {s}={d}", .{ label, v });
    defer allocator.free(seg);
    try out.appendSlice(allocator, seg);
}

fn appendCursorPair(allocator: std.mem.Allocator, out: *std.ArrayList(u8), label: []const u8, a: ?i64, b: ?i64) !void {
    if (a == null or b == null) return;
    const seg = try std.fmt.allocPrint(allocator, " {s}=({d},{d})", .{ label, a.?, b.? });
    defer allocator.free(seg);
    try out.appendSlice(allocator, seg);
}

fn appendCursorSize(allocator: std.mem.Allocator, out: *std.ArrayList(u8), width: ?i64, height: ?i64) !void {
    if (width == null or height == null) return;
    const seg = try std.fmt.allocPrint(allocator, " size={d}x{d}", .{ width.?, height.? });
    defer allocator.free(seg);
    try out.appendSlice(allocator, seg);
}

fn appendAgentCursorSummary(allocator: std.mem.Allocator, out: *std.ArrayList(u8), shot: AgentScreenshotData) !void {
    if (!shot.has_cursor_meta) return;
    if (out.items.len > 0) try out.append(allocator, '\n');
    try out.appendSlice(allocator, "Cursor: visible=");
    try out.appendSlice(allocator, if (shot.cursor_visible) "true" else "false");
    if (shot.cursor_visible) {
        try appendCursorInt(allocator, out, "x", shot.cursor_x);
        try appendCursorInt(allocator, out, "y", shot.cursor_y);
        try appendCursorPair(allocator, out, "screen", shot.cursor_screen_x, shot.cursor_screen_y);
        try appendCursorPair(allocator, out, "hotspot", shot.cursor_hotspot_x, shot.cursor_hotspot_y);
        try appendCursorSize(allocator, out, shot.cursor_width, shot.cursor_height);
        if (shot.cursor_shape != .unknown) {
            const seg = try std.fmt.allocPrint(allocator, " shape={s}", .{agentCursorShapeName(shot.cursor_shape)});
            defer allocator.free(seg);
            try out.appendSlice(allocator, seg);
        }
    }
    try out.appendSlice(allocator, if (shot.cursor_highlighted) " highlighted=true" else " highlighted=false");
    if (shot.cursor_result) |r| {
        const seg = try std.fmt.allocPrint(allocator, " result={s}", .{agentCursorResultName(r)});
        defer allocator.free(seg);
        try out.appendSlice(allocator, seg);
    }
}

fn formatAgentScreenshotMeta(
    allocator: std.mem.Allocator,
    arguments: ?JsonValue,
    shot: AgentScreenshotData,
    monitor_index: ?u32,
    with_calibration: bool,
) ![]u8 {
    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    if (monitor_index) |idx| {
        const base = try std.fmt.allocPrint(allocator, "Resolution: {d}x{d} pixels (WinMCP agent DXGI capture, monitor {d})", .{ shot.width, shot.height, idx });
        defer allocator.free(base);
        try out.appendSlice(allocator, base);
    } else if (shot.virtual_desktop) {
        const base = if (shot.origin_x != null and shot.origin_y != null)
            try std.fmt.allocPrint(allocator, "Resolution: {d}x{d} pixels (WinMCP agent DXGI virtual desktop capture, origin ({d},{d}))", .{ shot.width, shot.height, shot.origin_x.?, shot.origin_y.? })
        else
            try std.fmt.allocPrint(allocator, "Resolution: {d}x{d} pixels (WinMCP agent DXGI virtual desktop capture)", .{ shot.width, shot.height });
        defer allocator.free(base);
        try out.appendSlice(allocator, base);
    } else {
        const base = try std.fmt.allocPrint(allocator, "Resolution: {d}x{d} pixels (WinMCP agent DXGI capture)", .{ shot.width, shot.height });
        defer allocator.free(base);
        try out.appendSlice(allocator, base);
    }
    if (with_calibration) {
        const ep = try getEndpoint(arguments);
        const status = cal.statusLine(allocator, ep.id, @intCast(@max(0, @min(shot.width, 65535))), @intCast(@max(0, @min(shot.height, 65535))));
        defer allocator.free(status);
        try out.append(allocator, '\n');
        try out.appendSlice(allocator, status);
    }
    try appendAgentCursorSummary(allocator, &out, shot);
    return out.toOwnedSlice(allocator);
}

fn appendRfbCursorSummary(allocator: std.mem.Allocator, out: *std.ArrayList(u8), client: *rfb_client.Client, highlighted: bool) !void {
    const snap = client.cursorSnapshot();
    if (!snap.pointer_known and !snap.shape_known) return;
    if (out.items.len > 0) try out.append(allocator, '\n');
    const visible = if (snap.shape_known) snap.shape_visible else snap.pointer_known;
    try out.appendSlice(allocator, "Cursor: visible=");
    try out.appendSlice(allocator, if (visible) "true" else "false");
    if (visible and snap.pointer_known) {
        const x: i64 = snap.pointer_x;
        const y: i64 = snap.pointer_y;
        try appendCursorInt(allocator, out, "x", x);
        try appendCursorInt(allocator, out, "y", y);
        try appendCursorPair(allocator, out, "screen", x, y);
    }
    if (snap.shape_known) {
        const hx: i64 = snap.hotspot_x;
        const hy: i64 = snap.hotspot_y;
        const w: i64 = snap.width;
        const h: i64 = snap.height;
        try appendCursorPair(allocator, out, "hotspot", hx, hy);
        try appendCursorSize(allocator, out, w, h);
        const seg = try std.fmt.allocPrint(allocator, " shape={s}", .{snap.shape});
        defer allocator.free(seg);
        try out.appendSlice(allocator, seg);
    }
    const did_highlight = highlighted and visible and snap.pointer_known;
    try out.appendSlice(allocator, if (did_highlight) " highlighted=true" else " highlighted=false");
    try out.appendSlice(allocator, " source=rfb");
}

const ScreenshotAttempt = union(enum) {
    data: AgentScreenshotData,
    cursor_rejected,
    unsupported: anyerror,
    unavailable,
};

const AgentScreenshotOutcome = union(enum) {
    data: AgentScreenshotData,
    unsupported: anyerror,
    unavailable,
};

fn fetchAgentScreenshotAttempt(allocator: std.mem.Allocator, arguments: ?JsonValue, quality: u8, cursor_mode: u8, highlight: bool, region: ?[4]i64, window_id: ?[]const u8, monitor: ?u32, virtual_desktop: bool, timeout_secs: u32, deadline_ns: u64) ScreenshotAttempt {
    const highlight_param: []const u8 = if (cursor_mode == 1 and highlight) ",\"cursor_highlight\":1" else "";
    const params = if (window_id) |wid| blk: {
        const escaped = helper.jsonEscape(allocator, wid) catch return .unavailable;
        defer allocator.free(escaped);
        break :blk std.fmt.allocPrint(allocator, "\"window_id\":\"{s}\",\"quality\":{d},\"cursor\":{d}{s}", .{ escaped, quality, cursor_mode, highlight_param }) catch return .unavailable;
    } else if (monitor) |mid|
        std.fmt.allocPrint(allocator, "\"monitor\":{d},\"quality\":{d},\"cursor\":{d}{s}", .{ mid, quality, cursor_mode, highlight_param }) catch return .unavailable
    else if (region) |r|
        std.fmt.allocPrint(allocator, "\"x\":{d},\"y\":{d},\"w\":{d},\"h\":{d},\"quality\":{d},\"cursor\":{d}{s}", .{ r[0], r[1], r[2], r[3], quality, cursor_mode, highlight_param }) catch return .unavailable
    else if (virtual_desktop)
        std.fmt.allocPrint(allocator, "\"virtual_desktop\":1,\"quality\":{d},\"cursor\":{d}{s}", .{ quality, cursor_mode, highlight_param }) catch return .unavailable
    else
        std.fmt.allocPrint(allocator, "\"quality\":{d},\"cursor\":{d}{s}", .{ quality, cursor_mode, highlight_param }) catch return .unavailable;
    defer allocator.free(params);

    const response = callHelperWithDeadline(allocator, arguments, "screenshot", params, timeout_secs, deadline_ns) catch |err| {
        if (err == error.CursorComposeUnsupported) return .cursor_rejected;
        if (err == error.AgentCommandUnsupported or err == error.AgentNativeUnsupported or err == error.AgentFeatureUnsupported) {
            return .{ .unsupported = err };
        }
        return .unavailable;
    };
    defer allocator.free(response);
    if (cursor_mode == 1 and helperCursorComposeRejected(allocator, response)) return .cursor_rejected;
    const data = parseAgentScreenshotResponse(allocator, arguments, response, if (deadline_ns != 0) deadline_ns else null) orelse return .unavailable;
    return .{ .data = data };
}

fn fetchAgentScreenshotFullAttempt(allocator: std.mem.Allocator, arguments: ?JsonValue, quality: u8, cursor_mode: u8, highlight: bool, timeout_secs: u32, deadline_ns: u64) ScreenshotAttempt {
    switch (fetchAgentScreenshotAttempt(allocator, arguments, quality, cursor_mode, highlight, null, null, null, true, timeout_secs, deadline_ns)) {
        .unsupported => |err| {
            if (err == error.AgentNativeUnsupported or err == error.AgentFeatureUnsupported) {
                const retry_timeout: u32 = if (deadline_ns != 0) (helperTimeoutForDeadline(deadline_ns) orelse return .unavailable) else timeout_secs;
                return fetchAgentScreenshotAttempt(allocator, arguments, quality, cursor_mode, highlight, null, null, null, false, retry_timeout, deadline_ns);
            }
            return .{ .unsupported = err };
        },
        else => |outcome| return outcome,
    }
}

fn fetchAgentScreenshotRegionOutcome(allocator: std.mem.Allocator, arguments: ?JsonValue, quality: u8, region: ?[4]i64, highlight: bool, deadline: ?u64) AgentScreenshotOutcome {
    const deadline_ns = deadline orelse 0;
    const compose_timeout: u32 = if (deadline != null) (helperTimeoutForDeadline(deadline_ns) orelse return .unavailable) else 0;
    const first = if (region == null)
        fetchAgentScreenshotFullAttempt(allocator, arguments, quality, 1, highlight, compose_timeout, deadline_ns)
    else
        fetchAgentScreenshotAttempt(allocator, arguments, quality, 1, highlight, region, null, null, false, compose_timeout, deadline_ns);
    switch (first) {
        .data => |shot| return .{ .data = shot },
        .unsupported => |err| return .{ .unsupported = err },
        .cursor_rejected => {
            const raw_timeout: u32 = if (deadline != null) (helperTimeoutForDeadline(deadline_ns) orelse return .unavailable) else 0;
            const raw_first = if (region == null)
                fetchAgentScreenshotFullAttempt(allocator, arguments, quality, 0, false, raw_timeout, deadline_ns)
            else
                fetchAgentScreenshotAttempt(allocator, arguments, quality, 0, false, region, null, null, false, raw_timeout, deadline_ns);
            switch (raw_first) {
                .data => |shot| return .{ .data = shot },
                .unsupported => |err| return .{ .unsupported = err },
                .cursor_rejected, .unavailable => return .unavailable,
            }
        },
        .unavailable => return .unavailable,
    }
}

fn fetchAgentWindowScreenshotOutcome(allocator: std.mem.Allocator, arguments: ?JsonValue, quality: u8, window_id: []const u8, highlight: bool, deadline: ?u64) AgentScreenshotOutcome {
    const deadline_ns = deadline orelse 0;
    const compose_timeout: u32 = if (deadline != null) (helperTimeoutForDeadline(deadline_ns) orelse return .unavailable) else 0;
    switch (fetchAgentScreenshotAttempt(allocator, arguments, quality, 1, highlight, null, window_id, null, false, compose_timeout, deadline_ns)) {
        .data => |shot| return .{ .data = shot },
        .unsupported => |err| return .{ .unsupported = err },
        .cursor_rejected => {
            const raw_timeout: u32 = if (deadline != null) (helperTimeoutForDeadline(deadline_ns) orelse return .unavailable) else 0;
            switch (fetchAgentScreenshotAttempt(allocator, arguments, quality, 0, false, null, window_id, null, false, raw_timeout, deadline_ns)) {
                .data => |shot| return .{ .data = shot },
                .unsupported => |err| return .{ .unsupported = err },
                .cursor_rejected, .unavailable => return .unavailable,
            }
        },
        .unavailable => return .unavailable,
    }
}

fn fetchAgentScreenshotMonitorOutcome(allocator: std.mem.Allocator, arguments: ?JsonValue, quality: u8, monitor_index: u32, highlight: bool, deadline: ?u64) AgentScreenshotOutcome {
    const deadline_ns = deadline orelse 0;
    const compose_timeout: u32 = if (deadline != null) (helperTimeoutForDeadline(deadline_ns) orelse return .unavailable) else 0;
    switch (fetchAgentScreenshotAttempt(allocator, arguments, quality, 1, highlight, null, null, monitor_index, false, compose_timeout, deadline_ns)) {
        .data => |shot| return .{ .data = shot },
        .unsupported => |err| return .{ .unsupported = err },
        .cursor_rejected => {
            const raw_timeout: u32 = if (deadline != null) (helperTimeoutForDeadline(deadline_ns) orelse return .unavailable) else 0;
            switch (fetchAgentScreenshotAttempt(allocator, arguments, quality, 0, false, null, null, monitor_index, false, raw_timeout, deadline_ns)) {
                .data => |shot| return .{ .data = shot },
                .unsupported => |err| return .{ .unsupported = err },
                .cursor_rejected, .unavailable => return .unavailable,
            }
        },
        .unavailable => return .unavailable,
    }
}

fn fetchAgentScreenshotRegionWithDeadline(allocator: std.mem.Allocator, arguments: ?JsonValue, quality: u8, region: ?[4]i64, highlight: bool, deadline: ?u64) ?AgentScreenshotData {
    return switch (fetchAgentScreenshotRegionOutcome(allocator, arguments, quality, region, highlight, deadline)) {
        .data => |shot| shot,
        else => null,
    };
}

fn fetchAgentScreenshotWithDeadline(allocator: std.mem.Allocator, arguments: ?JsonValue, quality: u8, highlight: bool, deadline: ?u64) ?AgentScreenshotData {
    return fetchAgentScreenshotRegionWithDeadline(allocator, arguments, quality, null, highlight, deadline);
}

const FrameBackend = enum { agent_binary, rfb };

/// Captured packed RGB888 frame from the agent binary channel or RFB fallback.
const CapturedFrame = struct {
    raw: helper.RawFrame,
    backend: FrameBackend,
    all_black: bool = false,
    virtual_desktop: bool = false,
};

const FrameCaptureOutcome = union(enum) {
    frame: CapturedFrame,
    /// Agent explicitly rejected the raw capture; owned message text.
    rejected: []u8,
    /// Agent cannot provide raw frames (capability/feature absent).
    unsupported: anyerror,
    /// Capture failed on the selected backend.
    unavailable: anyerror,
};

const AgentRawPrep = struct {
    password: ?[]u8,
    supports_virtual_desktop: bool = false,

    fn deinit(self: *AgentRawPrep, allocator: std.mem.Allocator) void {
        if (self.password) |pw| allocator.free(pw);
        self.password = null;
    }
};

/// Validate that the endpoint's agent advertises the raw frame backend
/// (protocol 2 feature binary_channel + native raw_frame) and return the
/// resolved helper password for the capture connection.
fn prepareAgentRawFrame(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    deadline_ns: u64,
    require_stream: bool,
) !AgentRawPrep {
    if (callCancelled() or deadlineExpired(deadline_ns)) return error.CallCancelled;
    const timeout_secs: u32 = if (deadline_ns != 0)
        (helperTimeoutForDeadline(deadline_ns) orelse return error.CallCancelled)
    else
        0;
    const password = try readHelperPasswordDeadline(allocator, ep, deadline_ns);
    errdefer if (password) |pw| allocator.free(pw);
    if (callCancelled() or deadlineExpired(deadline_ns)) return error.CallCancelled;
    const decision = helperCapabilitiesForCall(ep, if (password) |pw| pw else null, timeout_secs, deadline_ns) catch |err| {
        if (err == error.CallCancelled) return error.CallCancelled;
        return err;
    };
    defer if (decision.entry) |entry| entry.release();
    const entry = decision.entry orelse return error.AgentFeatureUnsupported;
    const caps = entry.available() orelse return error.AgentFeatureUnsupported;
    if (caps.supportsFeature("binary_channel") != true or
        caps.supportsNative("raw_frame") != true)
        return error.AgentFeatureUnsupported;
    if (require_stream and caps.supportsFeature("stream") != true)
        return error.AgentFeatureUnsupported;
    const supports_virtual_desktop = caps.protocol >= 2 and caps.supportsNative("virtual_desktop") == true;
    return .{ .password = password, .supports_virtual_desktop = supports_virtual_desktop };
}

const AgentStreamStart = union(enum) {
    started: struct {
        conn: *helper.HelperConnection,
        info: helper.StreamInfo,
    },
    rejected: []u8,
    unsupported: anyerror,
    unavailable: anyerror,
};

fn startAgentCaptureStream(
    allocator: std.mem.Allocator,
    arguments: ?JsonValue,
    fps: u16,
    deadline_ns: u64,
) AgentStreamStart {
    const ep = getEndpoint(arguments) catch |err| return .{ .unavailable = err };
    if (!ep.winmcpEnabled()) return .{ .unsupported = error.AgentFeatureUnsupported };
    var prep = prepareAgentRawFrame(allocator, ep, deadline_ns, true) catch |err| {
        if (err == error.CallCancelled or err == error.AgentFeatureUnsupported)
            return .{ .unsupported = err };
        return .{ .unavailable = err };
    };
    defer prep.deinit(allocator);
    // stream_start has no virtual_desktop selector, so streamed frames would
    // only cover the primary output; use per-tick stitched raw captures.
    if (prep.supports_virtual_desktop)
        return .{ .unsupported = error.AgentFeatureUnsupported };
    const h_pool = helper_connections orelse return .{ .unavailable = error.ConnectionFailed };
    const conn = h_pool.getOrCreate(ep, if (prep.password) |pw| pw else null) catch |err| {
        return .{ .unavailable = err };
    };
    trackHelperConn(conn) catch return .{ .unavailable = error.OutOfMemory };
    const owner: ?*anyopaque = if (tls_cancel) |c| @ptrCast(c) else null;
    const reply = conn.streamStart(allocator, .{
        .fps = fps,
        .monitor = null,
        .x = 0,
        .y = 0,
        .w = 0,
        .h = 0,
        .cursor = 1,
        .cursor_highlight = false,
    }, helperAbortCheck, owner, deadline_ns) catch |err| {
        if (err == error.CallCancelled) return .{ .unsupported = error.CallCancelled };
        if (err == error.AgentFeatureUnsupported) return .{ .unsupported = err };
        return .{ .unavailable = err };
    };
    return switch (reply) {
        .started => |info| .{ .started = .{ .conn = conn, .info = info } },
        .rejected => |msg| .{ .rejected = msg },
    };
}

fn fetchAgentRawFrame(
    allocator: std.mem.Allocator,
    arguments: ?JsonValue,
    req: helper.RawCaptureRequest,
    deadline_ns: u64,
) FrameCaptureOutcome {
    const ep = getEndpoint(arguments) catch |err| return .{ .unavailable = err };
    if (!ep.winmcpEnabled()) return .{ .unsupported = error.AgentFeatureUnsupported };
    var prep = prepareAgentRawFrame(allocator, ep, deadline_ns, false) catch |err| {
        if (err == error.CallCancelled or err == error.AgentFeatureUnsupported)
            return .{ .unsupported = err };
        return .{ .unavailable = err };
    };
    defer prep.deinit(allocator);
    var effective_req = req;
    if (effective_req.virtual_desktop and !prep.supports_virtual_desktop)
        effective_req.virtual_desktop = false;
    const h_pool = helper_connections orelse return .{ .unavailable = error.ConnectionFailed };
    const conn = h_pool.getOrCreate(ep, if (prep.password) |pw| pw else null) catch |err| {
        return .{ .unavailable = err };
    };
    trackHelperConn(conn) catch return .{ .unavailable = error.OutOfMemory };
    const owner: ?*anyopaque = if (tls_cancel) |c| @ptrCast(c) else null;
    const reply = conn.captureRawFrame(allocator, effective_req, helperAbortCheck, owner, deadline_ns) catch |err| {
        if (err == error.CallCancelled) return .{ .unsupported = error.CallCancelled };
        if (err == error.AgentFeatureUnsupported) return .{ .unsupported = err };
        return .{ .unavailable = err };
    };
    return switch (reply) {
        .frame => |frame| .{ .frame = .{ .raw = frame, .backend = .agent_binary, .virtual_desktop = effective_req.virtual_desktop } },
        .rejected => |msg| .{ .rejected = msg },
    };
}

fn captureRfbFrame(
    allocator: std.mem.Allocator,
    arguments: ?JsonValue,
    cursor_mode: u8,
    highlight: bool,
) FrameCaptureOutcome {
    const backend = DesktopBackend.init(arguments) catch |err| return .{ .unavailable = err };
    const client = backend.acquireRfb() catch |err| return .{ .unavailable = err };
    var fb_owned: ?rfb_client.Framebuffer = null;
    var fb: *const rfb_client.Framebuffer = undefined;
    if (cursor_mode == 0) {
        fb = client.screenshot() catch |err| return .{ .unavailable = err };
    } else {
        fb_owned = client.screenshotCompositedWithHighlight(allocator, highlight) catch |err| {
            return .{ .unavailable = err };
        };
        fb = &fb_owned.?;
    }
    defer if (fb_owned) |*owned| owned.deinit();
    const width = fb.width;
    const height = fb.height;
    const rgb = fb.toRgb888(allocator) catch |err| return .{ .unavailable = err };
    var all_black = true;
    for (rgb) |b| {
        if (b != 0) {
            all_black = false;
            break;
        }
    }
    return .{ .frame = .{
        .raw = .{
            .allocator = allocator,
            .width = width,
            .height = height,
            .rgb = rgb,
        },
        .backend = .rfb,
        .all_black = all_black,
    } };
}

/// Desktop capture backend abstraction: prefer the protocol 2 binary raw
/// frame channel when the agent advertises it, otherwise fall back to RFB when
/// the endpoint has VNC enabled.
fn captureFrame(
    allocator: std.mem.Allocator,
    arguments: ?JsonValue,
    cursor_mode: u8,
    highlight: bool,
    deadline_ns: u64,
) FrameCaptureOutcome {
    if (callCancelled() or deadlineExpired(deadline_ns)) return .{ .unsupported = error.CallCancelled };
    const agent_outcome = fetchAgentRawFrame(allocator, arguments, .{
        .cursor = cursor_mode,
        .cursor_highlight = cursor_mode == 1 and highlight,
        .virtual_desktop = true,
    }, deadline_ns);
    switch (agent_outcome) {
        .frame => |captured| return .{ .frame = captured },
        .rejected => |msg| return .{ .rejected = msg },
        .unsupported => |err| {
            if (err == error.CallCancelled) return .{ .unsupported = err };
            if (callCancelled() or deadlineExpired(deadline_ns)) return .{ .unsupported = error.CallCancelled };
            const ep = getEndpoint(arguments) catch return .{ .unsupported = err };
            if (!ep.vncEnabled()) return .{ .unsupported = err };
            return captureRfbFrame(allocator, arguments, cursor_mode, highlight);
        },
        .unavailable => |err| {
            if (err == error.CallCancelled) return .{ .unsupported = err };
            if (callCancelled() or deadlineExpired(deadline_ns)) return .{ .unsupported = error.CallCancelled };
            const ep = getEndpoint(arguments) catch return .{ .unavailable = err };
            if (!ep.vncEnabled()) return .{ .unavailable = err };
            return captureRfbFrame(allocator, arguments, cursor_mode, highlight);
        },
    }
}

fn frameDims(frame: *const helper.RawFrame) !struct { w: u16, h: u16 } {
    if (frame.width == 0 or frame.height == 0 or
        frame.width > 65535 or frame.height > 65535)
        return error.InvalidImageData;
    const need = @as(u64, frame.width) * @as(u64, frame.height) * 3;
    if (need > frame.rgb.len) return error.InvalidImageData;
    return .{ .w = @intCast(frame.width), .h = @intCast(frame.height) };
}

fn frameCaptureErrorJson(allocator: std.mem.Allocator, outcome: FrameCaptureOutcome) !JsonValue {
    switch (outcome) {
        .rejected => |msg| {
            defer allocator.free(msg);
            const text = try std.fmt.allocPrint(allocator, "ERROR: WinMCP raw frame capture rejected: {s}", .{msg});
            return errorTextContent(allocator, text);
        },
        .unsupported => |err| {
            const text = if (err == error.CallCancelled)
                try allocator.dupe(u8, "ERROR: frame capture canceled before completion")
            else
                try std.fmt.allocPrint(allocator, "ERROR: frame capture requires WinMCP binary_channel + native raw_frame (or a VNC-enabled endpoint); agent unsupported: {s}", .{@errorName(err)});
            return errorTextContent(allocator, text);
        },
        .unavailable => |err| {
            const text = if (err == error.CallCancelled)
                try allocator.dupe(u8, "ERROR: frame capture canceled or timed out")
            else
                try std.fmt.allocPrint(allocator, "ERROR: frame capture failed: {s}", .{@errorName(err)});
            return errorTextContent(allocator, text);
        },
        .frame => return errorTextContent(allocator, "ERROR: internal frame capture state"),
    }
}

/// Build MCP image content from an agent capture. Prefer cursor composition
/// (cursor=1; older agents ignore unknown fields and return raw); if cursor
/// composition is unsupported or explicitly rejected, retry raw once.
fn agentScreenshotContent(allocator: std.mem.Allocator, arguments: ?JsonValue, shot: AgentScreenshotData) ?JsonValue {
    // Build MCP image content with pre-encoded base64 JPEG
    const meta = formatAgentScreenshotMeta(allocator, arguments, shot, null, true) catch return null;

    var content_arr = std.json.Array.init(allocator);

    var text_item = std.json.ObjectMap.init(allocator);
    text_item.put("type", JsonValue{ .string = "text" }) catch return null;
    text_item.put("text", JsonValue{ .string = meta }) catch return null;
    content_arr.append(JsonValue{ .object = text_item }) catch return null;

    var img_item = std.json.ObjectMap.init(allocator);
    img_item.put("type", JsonValue{ .string = "image" }) catch return null;
    img_item.put("data", JsonValue{ .string = shot.content_b64 }) catch return null;
    img_item.put("mimeType", JsonValue{ .string = "image/jpeg" }) catch return null;
    content_arr.append(JsonValue{ .object = img_item }) catch return null;

    var result = std.json.ObjectMap.init(allocator);
    result.put("content", JsonValue{ .array = content_arr }) catch return null;
    return JsonValue{ .object = result };
}

/// Extract primary monitor dimensions from screen_info agent response.
/// Response format: {"status":"ok","data":{"monitors":[{"x":0,"y":0,"w":1918,"h":968,"primary":true}],"dpi":96}}
fn getScreenDims(allocator: std.mem.Allocator, arguments: ?JsonValue, w: *i64, h: *i64) void {
    getScreenDimsDeadline(allocator, arguments, w, h, 0);
}

fn getScreenDimsDeadline(allocator: std.mem.Allocator, arguments: ?JsonValue, w: *i64, h: *i64, deadline_ns: u64) void {
    const timeout_secs: u32 = if (deadline_ns != 0) (helperTimeoutForDeadline(deadline_ns) orelse return) else 0;
    const si_resp = callHelperWithDeadline(allocator, arguments, "screen_info", null, timeout_secs, deadline_ns) catch return;
    defer allocator.free(si_resp);
    const si_parsed = std.json.parseFromSlice(std.json.Value, allocator, si_resp, .{
        .ignore_unknown_fields = true,
    }) catch return;
    defer si_parsed.deinit();

    const root = if (si_parsed.value == .object) si_parsed.value.object else return;
    const data = if (root.get("data")) |d| (if (d == .object) d.object else null) else null;
    if (data == null) return;
    const monitors = if (data.?.get("monitors")) |m| (if (m == .array) m.array else null) else null;
    if (monitors == null or monitors.?.items.len == 0) return;

    // Use primary monitor (first entry)
    const mon = if (monitors.?.items[0] == .object) monitors.?.items[0].object else return;
    if (mon.get("w")) |mw| if (mw == .integer) {
        w.* = mw.integer;
    };
    if (mon.get("h")) |mh| if (mh == .integer) {
        h.* = mh.integer;
    };
}

fn toolProbe(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;

    const x_in: i64 = getInt(args, "x") orelse return error.InvalidArgument;
    const y_in: i64 = getInt(args, "y") orelse return error.InvalidArgument;

    // Cognitive forcing parameters — parsed but not acted on.
    // Their presence in the schema encourages the agent to validate
    // that coordinates were derived from a known-resolution image.
    _ = getBool(args, "used_full_resolution");
    _ = getString(args, "coordinate_source_resolution");
    _ = getBool(args, "used_grid");

    const resolved = try resolveCoords(allocator, args, arguments, x_in, y_in);
    if (std.mem.startsWith(u8, resolved.note, "ERROR")) return errorTextContent(allocator, resolved.note);
    const x = resolved.x;
    const y = resolved.y;

    const deadline = toolDeadlineNs(multi_step_budget_ns);
    const outcome = captureFrame(allocator, arguments, 1, false, deadline);
    var captured = switch (outcome) {
        .frame => |f| f,
        .rejected, .unsupported => return frameCaptureErrorJson(allocator, outcome),
        .unavailable => |err| return err,
    };
    defer captured.raw.deinit();
    const dims = try frameDims(&captured.raw);

    const jpeg = try image.encodeJpegWithProbeRgb(allocator, captured.raw.rgb, dims.w, dims.h, 75, x, y);
    defer allocator.free(jpeg);

    const ep = try getEndpoint(arguments);
    const status = cal.statusLine(allocator, ep.id, dims.w, dims.h);
    defer allocator.free(status);
    const meta = try std.fmt.allocPrint(allocator, "Center of probe marker at ({d}, {d}) \u{2014} Resolution: {d}x{d} pixels{s}{s}\n{s}", .{
        x,                                                                         y,             dims.w, dims.h,
        if (resolved.note.len > 0) @as([]const u8, "\n") else @as([]const u8, ""), resolved.note, status,
    });
    return imageContentWithMeta(allocator, jpeg, meta);
}

fn toolGrid(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    var cols: u8 = 8;
    var rows: u8 = 6;

    if (arguments) |args| {
        if (args == .object) {
            if (getInt(args.object, "columns")) |c| {
                cols = @intCast(std.math.clamp(c, 2, 16));
            }
            if (getInt(args.object, "rows")) |r| {
                rows = @intCast(std.math.clamp(r, 2, 12));
            }
        }
    }

    const deadline = toolDeadlineNs(multi_step_budget_ns);
    const outcome = captureFrame(allocator, arguments, 1, false, deadline);
    var captured = switch (outcome) {
        .frame => |f| f,
        .rejected, .unsupported => return frameCaptureErrorJson(allocator, outcome),
        .unavailable => |err| return err,
    };
    defer captured.raw.deinit();
    const dims = try frameDims(&captured.raw);

    const jpeg = try image.encodeJpegWithGridRgb(allocator, captured.raw.rgb, dims.w, dims.h, 75, cols, rows);
    defer allocator.free(jpeg);

    // Build cell coordinate map as text metadata
    const col_width = @as(u32, dims.w) / @as(u32, cols);
    const row_height = @as(u32, dims.h) / @as(u32, rows);

    // Format: "Grid 8x6 on 1918x968. Cell size: 239x161. A1=(120,80) A2=(359,80) ..."
    var meta_buf = std.ArrayList(u8){};
    defer meta_buf.deinit(allocator);

    const header = try std.fmt.allocPrint(allocator, "Grid {d}x{d} on {d}x{d}px. Cell size: {d}x{d}px.\n", .{ cols, rows, dims.w, dims.h, col_width, row_height });
    defer allocator.free(header);
    try meta_buf.appendSlice(allocator, header);

    for (0..@as(usize, rows)) |r_idx| {
        for (0..@as(usize, cols)) |c_idx| {
            const cx = @as(u32, @intCast(c_idx)) * col_width + col_width / 2;
            const cy = @as(u32, @intCast(r_idx)) * row_height + row_height / 2;

            var label: [4]u8 = undefined;
            var label_len: usize = 0;
            label[0] = 'A' + @as(u8, @intCast(c_idx));
            label_len = 1;
            const row_num = r_idx + 1;
            if (row_num >= 10) {
                label[1] = '0' + @as(u8, @intCast(row_num / 10));
                label[2] = '0' + @as(u8, @intCast(row_num % 10));
                label_len = 3;
            } else {
                label[1] = '0' + @as(u8, @intCast(row_num));
                label_len = 2;
            }

            const entry = try std.fmt.allocPrint(allocator, "{s}=({d},{d}) ", .{ label[0..label_len], cx, cy });
            defer allocator.free(entry);
            try meta_buf.appendSlice(allocator, entry);
        }
        try meta_buf.append(allocator, '\n');
    }

    const ep = try getEndpoint(arguments);
    const status = cal.statusLine(allocator, ep.id, dims.w, dims.h);
    defer allocator.free(status);
    try meta_buf.appendSlice(allocator, status);

    const meta = try allocator.dupe(u8, meta_buf.items);
    return imageContentWithMeta(allocator, jpeg, meta);
}

fn toolClick(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;

    const x_in: i64 = getInt(args, "x") orelse return error.InvalidArgument;
    const y_in: i64 = getInt(args, "y") orelse return error.InvalidArgument;

    const resolved = try resolveCoords(allocator, args, arguments, x_in, y_in);
    if (std.mem.startsWith(u8, resolved.note, "ERROR")) return errorTextContent(allocator, resolved.note);
    const x: u16 = resolved.x;
    const y: u16 = resolved.y;

    const button_str = getString(args, "button") orelse "left";
    const double_click = getBool(args, "double");
    const deadline = toolDeadlineNs(multi_step_budget_ns);

    // Provenance parameters — parsed but not acted on.
    // Their presence in the schema encourages the agent to validate
    // coordinates via probe before committing to a click.
    _ = getBool(args, "probe_validated");
    _ = getBool(args, "coordinates_confirmed");

    // Try agent-based click (SendInput) first. Only an explicit status="ok"
    // reply counts: a rejected command must not commit the overlay estimate
    // for a position the pointer never reached. A delivered command with an
    // unknown outcome is surfaced, never replayed over RFB.
    var rejection: ?[]u8 = null;
    var unknown_err: ?anyerror = null;
    var agent_click = false;
    var rfb_click_client: ?*rfb_client.Client = null;
    if (getEndpoint(arguments)) |ep| {
        if (ep.helper_port != 0) {
            if (helperTimeoutForDeadline(deadline)) |click_timeout| {
                const pointer: PointerCommand = .{ .mouse_click = .{ .x = x, .y = y, .button = button_str, .double = double_click } };
                switch (tryHelperPointerInputWithDeadline(allocator, arguments, pointer, click_timeout, deadline)) {
                    .confirmed => agent_click = true,
                    .rejected => |r| rejection = r,
                    .pre_send_failure => {},
                    .unknown => |e| unknown_err = e,
                }
            }
        }
    } else |_| {}

    if (unknown_err) |e| return helperErr(allocator, e);

    if (agent_click) {
        // The helper confirmed the click at (x,y) in framebuffer
        // coordinates; refresh the overlay estimate on any connected RFB
        // client.
        noteExternalPointerMove(arguments, x, y);
    } else if (rejection) |r| {
        // Explicit rejection: the pointer never moved, so neither fall back
        // to RFB nor touch the overlay estimate.
        defer allocator.free(r);
        const msg = try std.fmt.allocPrint(allocator, "Helper rejected click: {s}", .{r});
        defer allocator.free(msg);
        return errorTextContent(allocator, msg);
    } else {
        // Helper unreachable before send: fall back to VNC RFB pointer events
        if (deadlineRemainingNs(deadline) == 0) {
            return errorTextContent(allocator, "ERROR: click was not sent because the tool deadline expired before RFB fallback. No action was taken.");
        }
        const button_mask: u8 = if (std.mem.eql(u8, button_str, "right"))
            4
        else if (std.mem.eql(u8, button_str, "middle"))
            2
        else
            1;

        const fallback = acquireRfbFallback(arguments, deadline);
        const client = switch (fallback) {
            .client => |c| c,
            else => return rfbFallbackError(allocator, "click was not sent", "No action was taken.", fallback),
        };
        if (deadlineRemainingNs(deadline) <= rfb_click_pacing_ns or callCancelled()) {
            return errorTextContent(allocator, "ERROR: click was not sent because the tool deadline expired or the call was cancelled after RFB acquisition. No action was taken.");
        }
        client.beginStatefulInput();
        defer client.endStatefulInput();
        client.sendPointerEvent(x, y, button_mask) catch |err| {
            if (err == error.Timeout) {
                return errorTextContent(allocator, "ERROR: click was not sent because the tool deadline expired while writing. No action was taken.");
            }
            if (err == error.OperationAborted or err == error.ConnectionFailed) {
                client.retire();
                return errorTextContent(allocator, "ERROR: click was not sent because the connection was cancelled or failed while writing. No action was taken.");
            }
            client.retire();
            const msg = try std.fmt.allocPrint(allocator, "ERROR: RFB click input failed after acquisition ({s}); the click may or may not have been delivered. Verify the result before retrying.", .{@errorName(err)});
            defer allocator.free(msg);
            return errorTextContent(allocator, msg);
        };
        std.Thread.sleep(rfb_click_pacing_ns);
        client.sendPointerReleaseCleanup(x, y) catch |err| {
            client.retire();
            const msg = try std.fmt.allocPrint(allocator, "ERROR: RFB click press was sent but its release failed ({s}); the button may still be held. Verify the result before retrying.", .{@errorName(err)});
            defer allocator.free(msg);
            return errorTextContent(allocator, msg);
        };
        if (double_click) {
            if (deadlineRemainingNs(deadline) <= rfb_click_pacing_ns or callCancelled()) {
                return errorTextContent(allocator, "ERROR: first RFB click completed; the second click was not sent because the tool deadline expired or the call was cancelled. Verify the result before retrying.");
            }
            std.Thread.sleep(rfb_click_pacing_ns);
            if (deadlineRemainingNs(deadline) <= rfb_click_pacing_ns or callCancelled()) {
                return errorTextContent(allocator, "ERROR: first RFB click completed; the second click was not sent because the tool deadline expired or the call was cancelled. Verify the result before retrying.");
            }
            client.sendPointerEvent(x, y, button_mask) catch |err| {
                if (err == error.Timeout) {
                    return errorTextContent(allocator, "ERROR: first RFB click completed; the second click was not sent because the tool deadline expired. Verify the result before retrying.");
                }
                if (err == error.OperationAborted or err == error.ConnectionFailed) {
                    client.retire();
                    return errorTextContent(allocator, "ERROR: first RFB click completed; the second click was not sent because the call was cancelled or the connection failed. Verify the result before retrying.");
                }
                client.retire();
                const msg = try std.fmt.allocPrint(allocator, "ERROR: first RFB click completed; outcome of the second click is unknown after a press write failure ({s}). Verify the result before retrying.", .{@errorName(err)});
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            };
            std.Thread.sleep(rfb_click_pacing_ns);
            client.sendPointerReleaseCleanup(x, y) catch |err| {
                client.retire();
                const msg = try std.fmt.allocPrint(allocator, "ERROR: first RFB click completed and the second press was sent, but its release failed ({s}); the button may still be held. Verify the result before retrying.", .{@errorName(err)});
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            };
        }
        rfb_click_client = client;
    }

    // Visual confirmation is optional after the confirmed click: it shares
    // the call deadline and is skipped or allowed to expire without turning
    // the completed click into a failure. Only ask the WinMCP agent for a
    // marker when a helper is configured; RFB-only endpoints have no marker
    // command and must not report a failed marker request for a completed
    // click.
    var marker_attempted = false;
    var marker_posted = false;
    if (getEndpoint(arguments)) |ep| {
        if (ep.helper_port != 0) {
            if (helperTimeoutForDeadline(deadline)) |marker_timeout| {
                marker_attempted = true;
                const marker_pointer: PointerCommand = .{ .click_marker = .{ .x = x, .y = y } };
                switch (tryHelperPointerInputWithDeadline(allocator, arguments, marker_pointer, marker_timeout, deadline)) {
                    .confirmed => marker_posted = true,
                    .rejected => |r| allocator.free(r),
                    else => {},
                }
            }
        }
    } else |_| {}
    const marker_note: []const u8 = if (marker_posted)
        "Click marker requested at click location (agent acknowledged; painting not confirmed)"
    else if (marker_attempted)
        "Click completed; marker request was not acknowledged"
    else
        "Click completed";

    // Wait for marker to render + screen to settle after click, but only if
    // enough budget remains for at least a one-second capture attempt.
    const settle_ns = 300 * std.time.ns_per_ms;
    const capture_window = deadlineRemainingNs(deadline) > settle_ns + std.time.ns_per_s;
    if (capture_window) std.Thread.sleep(settle_ns);

    // Prefer the WinMCP protocol 2 binary raw frame when advertised (cursor
    // composed with highlight), then the legacy agent screenshot command
    // (with raw fallback on cursor-specific rejection) for older agents.
    // Agent-confirmed clicks never open RFB for optional confirmation.
    if (capture_window) {
        const raw_outcome = fetchAgentRawFrame(allocator, arguments, .{
            .cursor = 1,
            .cursor_highlight = true,
            .virtual_desktop = true,
        }, deadline);
        switch (raw_outcome) {
            .frame => |captured| {
                var frame = captured.raw;
                defer frame.deinit();
                if (frameDims(&frame)) |dims| {
                    if (image.encodeJpegRgb(allocator, frame.rgb, dims.w, dims.h, 65)) |jpeg| {
                        defer allocator.free(jpeg);
                        if (getEndpoint(arguments)) |ep| {
                            const status = cal.statusLine(allocator, ep.id, dims.w, dims.h);
                            defer allocator.free(status);
                            const click_msg = try std.fmt.allocPrint(allocator, "Clicked at ({d}, {d}) \u{2014} {s}{s}{s}\n{s}", .{
                                x,             y,
                                marker_note,   if (resolved.note.len > 0) @as([]const u8, "\n") else @as([]const u8, ""),
                                resolved.note, status,
                            });
                            defer allocator.free(click_msg);
                            return imageContentWithMeta(allocator, jpeg, click_msg);
                        } else |_| {}
                    } else |_| {}
                } else |_| {}
            },
            .rejected => |msg| allocator.free(msg),
            .unsupported, .unavailable => {},
        }
    }
    const agent_capture = if (capture_window and !callCancelled() and !deadlineExpired(deadline)) fetchAgentScreenshotWithDeadline(allocator, arguments, 65, true, deadline) else null;
    if (agent_capture) |shot| {
        const ep = try getEndpoint(arguments);
        const status = cal.statusLine(allocator, ep.id, @intCast(@max(0, @min(shot.width, 65535))), @intCast(@max(0, @min(shot.height, 65535))));
        defer allocator.free(status);
        const click_msg = try std.fmt.allocPrint(allocator, "Clicked at ({d}, {d}) \u{2014} {s}{s}{s}\n{s}", .{
            x,             y,
            marker_note,   if (resolved.note.len > 0) @as([]const u8, "\n") else @as([]const u8, ""),
            resolved.note, status,
        });
        var content_arr = std.json.Array.init(allocator);
        var text_item = std.json.ObjectMap.init(allocator);
        try text_item.put("type", JsonValue{ .string = "text" });
        try text_item.put("text", JsonValue{ .string = click_msg });
        try content_arr.append(JsonValue{ .object = text_item });
        var img_item = std.json.ObjectMap.init(allocator);
        try img_item.put("type", JsonValue{ .string = "image" });
        try img_item.put("data", JsonValue{ .string = shot.content_b64 });
        try img_item.put("mimeType", JsonValue{ .string = "image/jpeg" });
        try content_arr.append(JsonValue{ .object = img_item });
        var result = std.json.ObjectMap.init(allocator);
        try result.put("content", JsonValue{ .array = content_arr });
        return JsonValue{ .object = result };
    }

    // Capture confirmation screenshot via RFB only when the click itself
    // went through the already-acquired RFB client. An agent-confirmed click
    // never re-enters RFB acquisition for optional confirmation, so a stalled
    // VNC password/connect cannot replace the acknowledged click with a
    // generic timeout. RFB reads share the call deadline.
    var frame: ?rfb_client.Framebuffer = null;
    if (!agent_click and capture_window and rfb_click_client != null and deadlineRemainingNs(deadline) > std.time.ns_per_s) {
        if (rfb_click_client) |c| {
            c.setReadDeadline(deadline);
            frame = c.screenshotCompositedWithHighlight(allocator, true) catch null;
            c.setReadDeadline(0);
        }
    }
    defer if (frame) |*f| f.deinit();
    const jpeg = if (frame) |*sd| (image.encodeJpeg(allocator, sd, 65) catch null) else null;

    if (jpeg) |j| {
        defer allocator.free(j);

        const ep = try getEndpoint(arguments);
        const click_msg = if (frame) |*sd| blk: {
            const status = cal.statusLine(allocator, ep.id, sd.width, sd.height);
            defer allocator.free(status);
            break :blk try std.fmt.allocPrint(allocator, "Clicked at ({d}, {d}) \u{2014} {s}{s}{s}\n{s}", .{
                x,             y,
                marker_note,   if (resolved.note.len > 0) @as([]const u8, "\n") else @as([]const u8, ""),
                resolved.note, status,
            });
        } else try std.fmt.allocPrint(allocator, "Clicked at ({d}, {d}) \u{2014} {s}{s}{s}", .{
            x,             y,
            marker_note,   if (resolved.note.len > 0) @as([]const u8, "\n") else @as([]const u8, ""),
            resolved.note,
        });

        const base64_encoder = std.base64.standard;
        const encoded_len = base64_encoder.Encoder.calcSize(j.len);
        const encoded = try allocator.alloc(u8, encoded_len);
        _ = base64_encoder.Encoder.encode(encoded, j);

        var content_arr = std.json.Array.init(allocator);

        var text_item = std.json.ObjectMap.init(allocator);
        try text_item.put("type", JsonValue{ .string = "text" });
        try text_item.put("text", JsonValue{ .string = click_msg });
        try content_arr.append(JsonValue{ .object = text_item });

        var img_item = std.json.ObjectMap.init(allocator);
        try img_item.put("type", JsonValue{ .string = "image" });
        try img_item.put("data", JsonValue{ .string = encoded });
        try img_item.put("mimeType", JsonValue{ .string = "image/jpeg" });
        try content_arr.append(JsonValue{ .object = img_item });

        var result = std.json.ObjectMap.init(allocator);
        try result.put("content", JsonValue{ .array = content_arr });
        return JsonValue{ .object = result };
    }

    const msg = try std.fmt.allocPrint(allocator, "Clicked at ({d}, {d}) \u{2014} Click completed; no confirmation image was available{s}{s}", .{
        x,                                                                         y,
        if (resolved.note.len > 0) @as([]const u8, "\n") else @as([]const u8, ""), resolved.note,
    });
    return textContent(allocator, msg);
}

fn toolTypeText(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;
    const text = getString(args, "text") orelse return error.InvalidArgument;

    // Try agent-based typing (SendInput KEYEVENTF_UNICODE) first: full
    // Unicode support. A delivered command with an unknown outcome is
    // surfaced, never replayed over RFB.
    var rejection: ?[]u8 = null;
    var unknown_err: ?anyerror = null;
    var agent_typed = false;
    {
        const escaped = helper.jsonEscape(allocator, text) catch return error.OutOfMemory;
        defer allocator.free(escaped);
        const params = std.fmt.allocPrint(allocator, "\"text\":\"{s}\"", .{escaped}) catch return error.OutOfMemory;
        defer allocator.free(params);
        switch (tryHelperInput(allocator, arguments, "type_text", params)) {
            .confirmed => agent_typed = true,
            .rejected => |r| rejection = r,
            .pre_send_failure => {},
            .unknown => |e| unknown_err = e,
        }
    }

    if (unknown_err) |e| return helperErr(allocator, e);
    if (rejection) |r| {
        defer allocator.free(r);
        const msg = try std.fmt.allocPrint(allocator, "Helper rejected type_text: {s}", .{r});
        defer allocator.free(msg);
        return errorTextContent(allocator, msg);
    }

    if (!agent_typed) {
        // Helper unreachable before send: fall back to VNC keysym events
        const deadline = toolDeadlineNs(multi_step_budget_ns);
        const fallback = acquireRfbFallback(arguments, deadline);
        const client = switch (fallback) {
            .client => |c| c,
            else => return rfbFallbackError(allocator, "typing was not sent", "No characters were typed.", fallback),
        };

        var total_chars: usize = 0;
        {
            var ci: usize = 0;
            while (ci < text.len) {
                const seq_len = std.unicode.utf8ByteSequenceLength(text[ci]) catch {
                    ci += 1;
                    continue;
                };
                if (ci + seq_len > text.len) break;
                _ = std.unicode.utf8Decode(text[ci..][0..seq_len]) catch {
                    ci += seq_len;
                    continue;
                };
                total_chars += 1;
                ci += seq_len;
            }
        }

        client.beginStatefulInput();
        defer client.endStatefulInput();
        var tracker = RfbKeyTracker{ .client = client };
        var typed_chars: usize = 0;
        var i: usize = 0;
        while (i < text.len) {
            const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
                i += 1;
                continue;
            };
            if (i + seq_len > text.len) break;

            const codepoint = std.unicode.utf8Decode(text[i..][0..seq_len]) catch {
                i += seq_len;
                continue;
            };

            if (rfbPreInputExpired(deadline)) {
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "ERROR: typed {d} of {d} characters before the tool deadline expired, the call was cancelled, or too little time remained; {d} characters remain unsent. No key is held; not replaying over RFB.",
                    .{ typed_chars, total_chars, total_chars - typed_chars },
                );
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            }

            const ks = keysym.unicodeToKeysym(codepoint);
            tracker.press(ks) catch |err| {
                if (err == error.Timeout or err == error.OperationAborted) {
                    const msg = try std.fmt.allocPrint(
                        allocator,
                        "ERROR: typed {d} of {d} characters; the next key down was not sent because the tool deadline expired or the call was cancelled; {d} characters remain unsent. No key is held; not replaying over RFB.",
                        .{ typed_chars, total_chars, total_chars - typed_chars },
                    );
                    defer allocator.free(msg);
                    return errorTextContent(allocator, msg);
                }
                _ = tracker.cleanup();
                client.retire();
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "ERROR: typed {d} of {d} characters; the outcome of the next key down is unknown after a write failure ({s}) and the RFB stream was retired; {d} further characters were not sent. Verify before retrying.",
                    .{ typed_chars, total_chars, @errorName(err), total_chars - typed_chars - 1 },
                );
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            };
            tracker.release(ks) catch |err| {
                const cleanup_ok = tracker.cleanup();
                if (cleanup_ok) {
                    typed_chars += 1;
                    if (typed_chars == total_chars) return textContent(allocator, "Text typed");
                    const msg = try std.fmt.allocPrint(
                        allocator,
                        "ERROR: typed {d} of {d} characters before the tool deadline expired or the call was cancelled; the last key release completed in cleanup and {d} characters remain unsent. Not replaying over RFB.",
                        .{ typed_chars, total_chars, total_chars - typed_chars },
                    );
                    defer allocator.free(msg);
                    return errorTextContent(allocator, msg);
                }
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "ERROR: typed {d} of {d} completed characters; the next character key release failed ({s}) and cleanup release failed; the RFB stream was retired, a key may remain held, and the current character outcome is unknown. {d} further characters were not sent. Verify before retrying.",
                    .{ typed_chars, total_chars, @errorName(err), total_chars - typed_chars - 1 },
                );
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            };
            typed_chars += 1;
            std.Thread.sleep(10 * std.time.ns_per_ms);

            i += seq_len;
        }
    }

    return textContent(allocator, "Text typed");
}

fn toolKeyPress(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;
    const keys_str = getString(args, "keys") orelse return error.InvalidArgument;

    // Try agent-based key press (SendInput) first. A delivered command with
    // an unknown outcome is surfaced, never replayed over RFB.
    var rejection: ?[]u8 = null;
    var unknown_err: ?anyerror = null;
    var agent_pressed = false;
    {
        const escaped = helper.jsonEscape(allocator, keys_str) catch return error.OutOfMemory;
        defer allocator.free(escaped);
        const params = std.fmt.allocPrint(allocator, "\"keys\":\"{s}\"", .{escaped}) catch return error.OutOfMemory;
        defer allocator.free(params);
        switch (tryHelperInput(allocator, arguments, "key_press", params)) {
            .confirmed => agent_pressed = true,
            .rejected => |r| rejection = r,
            .pre_send_failure => {},
            .unknown => |e| unknown_err = e,
        }
    }

    if (unknown_err) |e| return helperErr(allocator, e);
    if (rejection) |r| {
        defer allocator.free(r);
        const msg = try std.fmt.allocPrint(allocator, "Helper rejected key_press: {s}", .{r});
        defer allocator.free(msg);
        return errorTextContent(allocator, msg);
    }

    if (!agent_pressed) {
        // Helper unreachable before send: fall back to VNC keysym events
        var modifiers: [4]u32 = undefined;
        var mod_count: usize = 0;
        var main_key: ?u32 = null;

        var it = std.mem.splitScalar(u8, keys_str, '+');
        var parts: [8][]const u8 = undefined;
        var part_count: usize = 0;

        while (it.next()) |part| {
            if (part_count < parts.len) {
                parts[part_count] = part;
                part_count += 1;
            }
        }

        if (part_count == 0) return errorTextContent(allocator, "No key specified");

        for (parts[0 .. part_count - 1]) |part| {
            if (keysym.modifierKeysym(part)) |ks| {
                if (mod_count < modifiers.len) {
                    modifiers[mod_count] = ks;
                    mod_count += 1;
                }
            }
        }

        const main_part = parts[part_count - 1];
        main_key = keysym.namedKeysym(main_part);

        if (main_key == null) {
            main_key = keysym.modifierKeysym(main_part);
        }

        const mk = main_key orelse return errorTextContent(allocator, "Unknown key");

        const deadline = toolDeadlineNs(multi_step_budget_ns);
        const fallback = acquireRfbFallback(arguments, deadline);
        const client = switch (fallback) {
            .client => |c| c,
            else => return rfbFallbackError(allocator, "key press was not sent", "No keys were pressed.", fallback),
        };
        if (rfbPreInputExpired(deadline)) {
            return errorTextContent(allocator, "ERROR: key press was not sent because the tool deadline expired, the call was cancelled, or too little time remained before starting RFB input. No keys were pressed.");
        }

        client.beginStatefulInput();
        defer client.endStatefulInput();
        var tracker = RfbKeyTracker{ .client = client };
        var pressed_mods: usize = 0;
        for (modifiers[0..mod_count]) |mod| {
            if (rfbPreInputExpired(deadline)) {
                const cleanup_ok = tracker.cleanup();
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "ERROR: key press incomplete: {d} of {d} modifiers were pressed and the main key was not sent because the tool deadline expired, the call was cancelled, or too little time remained. {s} Not replaying over RFB.",
                    .{ pressed_mods, mod_count, if (cleanup_ok) "Outstanding modifiers were released in cleanup." else "Cleanup release failed; the RFB stream was retired and a modifier may remain held." },
                );
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            }
            tracker.press(mod) catch |err| {
                const had_down = tracker.down_count > 0;
                const cleanup_ok = tracker.cleanup();
                const status: []const u8 = if (err == error.Timeout or err == error.OperationAborted)
                    "the next modifier down was not sent because the tool deadline expired or the call was cancelled"
                else
                    "the outcome of the next modifier down is unknown after a write failure";
                const cleanup_note: []const u8 = if (!had_down)
                    "No modifier was left held."
                else if (cleanup_ok)
                    "Outstanding modifiers were released in cleanup."
                else
                    "Cleanup release failed; the RFB stream was retired and a modifier may remain held.";
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "ERROR: key press incomplete: {d} of {d} modifiers were pressed; {s} ({s}). {s} Main key was not sent. Verify before retrying.",
                    .{ pressed_mods, mod_count, status, @errorName(err), cleanup_note },
                );
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            };
            pressed_mods += 1;
        }

        if (rfbPreInputExpired(deadline)) {
            const cleanup_ok = tracker.cleanup();
            const msg = try std.fmt.allocPrint(
                allocator,
                "ERROR: key press incomplete: {d} of {d} modifiers were pressed and the main key was not sent because the tool deadline expired, the call was cancelled, or too little time remained. {s} Not replaying over RFB.",
                .{ pressed_mods, mod_count, if (cleanup_ok) "Outstanding modifiers were released in cleanup." else "Cleanup release failed; the RFB stream was retired and a modifier may remain held." },
            );
            defer allocator.free(msg);
            return errorTextContent(allocator, msg);
        }

        tracker.press(mk) catch |err| {
            const had_down = tracker.down_count > 0;
            const cleanup_ok = tracker.cleanup();
            const status: []const u8 = if (err == error.Timeout or err == error.OperationAborted)
                "the main key down was not sent because the tool deadline expired or the call was cancelled"
            else
                "the outcome of the main key down is unknown after a write failure";
            const cleanup_note: []const u8 = if (!had_down)
                "No modifier was left held."
            else if (cleanup_ok)
                "Outstanding modifiers were released in cleanup."
            else
                "Cleanup release failed; the RFB stream was retired and a modifier may remain held.";
            const msg = try std.fmt.allocPrint(
                allocator,
                "ERROR: key press incomplete: {d} modifiers were pressed; {s} ({s}). {s} Verify before retrying.",
                .{ pressed_mods, status, @errorName(err), cleanup_note },
            );
            defer allocator.free(msg);
            return errorTextContent(allocator, msg);
        };

        tracker.release(mk) catch |err| {
            const cleanup_ok = tracker.cleanup();
            if (cleanup_ok) return textContent(allocator, "Key press sent");
            const msg = try std.fmt.allocPrint(
                allocator,
                "ERROR: key press main key was sent, but its release failed ({s}) and cleanup release failed; the RFB stream was retired and keys may remain held. Verify before retrying.",
                .{@errorName(err)},
            );
            defer allocator.free(msg);
            return errorTextContent(allocator, msg);
        };

        var ri: usize = mod_count;
        while (ri > 0) {
            ri -= 1;
            tracker.release(modifiers[ri]) catch |err| {
                const cleanup_ok = tracker.cleanup();
                if (cleanup_ok) return textContent(allocator, "Key press sent");
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "ERROR: key press was sent, but a modifier release failed ({s}) and cleanup release failed; the RFB stream was retired and a modifier may remain held. Verify before retrying.",
                    .{@errorName(err)},
                );
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            };
        }
    }

    return textContent(allocator, "Key press sent");
}

fn toolMoveMouse(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;

    const x_in: i64 = getInt(args, "x") orelse return error.InvalidArgument;
    const y_in: i64 = getInt(args, "y") orelse return error.InvalidArgument;

    const resolved = try resolveCoords(allocator, args, arguments, x_in, y_in);
    if (std.mem.startsWith(u8, resolved.note, "ERROR")) return errorTextContent(allocator, resolved.note);
    const x: u16 = resolved.x;
    const y: u16 = resolved.y;

    // Try agent-based mouse move (SetCursorPos) first. Only an explicit
    // status="ok" reply counts as a move: WinMCP sends {"status":"error",
    // ...} on the same connection when it rejects the command, and the
    // overlay estimate must not follow a position the OS cursor never
    // reached. A delivered command with an unknown outcome is surfaced,
    // never replayed over RFB.
    var rejection: ?[]u8 = null;
    var unknown_err: ?anyerror = null;
    var agent_moved = false;
    {
        const pointer: PointerCommand = .{ .mouse_move = .{ .x = x, .y = y } };
        switch (tryHelperPointerInputWithDeadline(allocator, arguments, pointer, 0, 0)) {
            .confirmed => agent_moved = true,
            .rejected => |r| rejection = r,
            .pre_send_failure => {},
            .unknown => |e| unknown_err = e,
        }
    }

    if (unknown_err) |e| return helperErr(allocator, e);

    if (agent_moved) {
        // The helper confirmed the move in framebuffer coordinates; refresh
        // the overlay estimate on any connected RFB client.
        noteExternalPointerMove(arguments, x, y);
    } else if (rejection) |r| {
        // Explicit rejection: the pointer never moved, so neither fall back
        // to RFB (that would commit the same unreachable coordinates) nor
        // touch the overlay estimate.
        defer allocator.free(r);
        const msg = try std.fmt.allocPrint(allocator, "Helper rejected mouse move: {s}", .{r});
        defer allocator.free(msg);
        return errorTextContent(allocator, msg);
    } else {
        // Helper unreachable before send: fall back to a VNC pointer event,
        // whose estimate commits only after the write succeeds.
        const fallback = acquireRfbFallback(arguments, 0);
        const client = switch (fallback) {
            .client => |c| c,
            else => return rfbFallbackError(allocator, "mouse move was not sent", "No action was taken.", fallback),
        };
        try client.sendPointerEvent(x, y, 0);
    }

    const msg = try std.fmt.allocPrint(allocator, "Mouse moved to ({d},{d}){s}{s}", .{
        x,                                                                         y,
        if (resolved.note.len > 0) @as([]const u8, "\n") else @as([]const u8, ""), resolved.note,
    });
    return textContent(allocator, msg);
}

fn toolDrag(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;

    const x1_in: i64 = getInt(args, "x1") orelse return error.InvalidArgument;
    const y1_in: i64 = getInt(args, "y1") orelse return error.InvalidArgument;
    const x2_in: i64 = getInt(args, "x2") orelse return error.InvalidArgument;
    const y2_in: i64 = getInt(args, "y2") orelse return error.InvalidArgument;

    const from = try resolveCoords(allocator, args, arguments, x1_in, y1_in);
    if (std.mem.startsWith(u8, from.note, "ERROR")) return errorTextContent(allocator, from.note);
    const to = try resolveCoords(allocator, args, arguments, x2_in, y2_in);
    if (std.mem.startsWith(u8, to.note, "ERROR")) return errorTextContent(allocator, to.note);
    const x1: u16 = from.x;
    const y1: u16 = from.y;
    const x2: u16 = to.x;
    const y2: u16 = to.y;

    // Try agent-based drag (SendInput) first. Only an explicit status="ok"
    // reply counts: a rejected command must not commit the overlay estimate
    // for a position the pointer never reached. A delivered command with an
    // unknown outcome is surfaced, never replayed over RFB.
    var rejection: ?[]u8 = null;
    var unknown_err: ?anyerror = null;
    var agent_dragged = false;
    {
        const pointer: PointerCommand = .{ .mouse_drag = .{ .x1 = x1, .y1 = y1, .x2 = x2, .y2 = y2 } };
        switch (tryHelperPointerInputWithDeadline(allocator, arguments, pointer, 0, 0)) {
            .confirmed => agent_dragged = true,
            .rejected => |r| rejection = r,
            .pre_send_failure => {},
            .unknown => |e| unknown_err = e,
        }
    }

    if (unknown_err) |e| return helperErr(allocator, e);

    if (agent_dragged) {
        // The helper confirmed the drag ending at (x2,y2) in framebuffer
        // coordinates; refresh the overlay estimate on any connected RFB
        // client.
        noteExternalPointerMove(arguments, x2, y2);
    } else if (rejection) |r| {
        // Explicit rejection: the pointer never moved, so neither fall back
        // to RFB nor touch the overlay estimate.
        defer allocator.free(r);
        const msg = try std.fmt.allocPrint(allocator, "Helper rejected drag: {s}", .{r});
        defer allocator.free(msg);
        return errorTextContent(allocator, msg);
    } else {
        // Helper unreachable before send: fall back to VNC pointer events
        const deadline = toolDeadlineNs(multi_step_budget_ns);
        const fallback = acquireRfbFallback(arguments, deadline);
        const client = switch (fallback) {
            .client => |c| c,
            else => return rfbFallbackError(allocator, "drag was not sent", "No pointer input was sent.", fallback),
        };
        if (rfbPreInputExpired(deadline)) {
            return errorTextContent(allocator, "ERROR: drag was not sent because the tool deadline expired, the call was cancelled, or too little time remained before starting RFB input. No pointer input was sent.");
        }

        client.sendPointerEvent(x1, y1, 0) catch |err| {
            if (err == error.Timeout or err == error.OperationAborted) {
                return errorTextContent(allocator, "ERROR: drag did not start because the tool deadline expired or the call was cancelled while positioning the pointer. No button was pressed.");
            }
            client.retire();
            return errorTextContent(allocator, "ERROR: drag failed while positioning the pointer; the pointer move outcome is unknown and no button was pressed. The RFB stream was retired; verify before retrying.");
        };
        std.Thread.sleep(50 * std.time.ns_per_ms);

        if (rfbPreInputExpired(deadline)) {
            return errorTextContent(allocator, "ERROR: drag did not start because the pointer was positioned at the start point but the tool deadline expired, the call was cancelled, or too little time remained before the button press. No button was pressed.");
        }

        client.beginStatefulInput();
        defer client.endStatefulInput();
        client.sendPointerEvent(x1, y1, 1) catch |err| {
            if (err == error.Timeout or err == error.OperationAborted) {
                return errorTextContent(allocator, "ERROR: drag did not start because the tool deadline expired or the call was cancelled before the button press. No button was pressed.");
            }
            client.retire();
            return errorTextContent(allocator, "ERROR: drag failed while pressing the button; the button press outcome is unknown and the RFB stream was retired. Verify before retrying.");
        };
        var last_x: u16 = x1;
        var last_y: u16 = y1;
        var moved_steps: usize = 0;
        std.Thread.sleep(50 * std.time.ns_per_ms);

        const steps: usize = 10;
        for (1..steps) |step| {
            if (rfbPreInputExpired(deadline)) {
                const released = rfbPointerReleaseCleanup(client, last_x, last_y);
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "ERROR: drag button was pressed at ({d},{d}) and moved {d} steps to ({d},{d}) before the tool deadline expired, the call was cancelled, or too little time remained; remaining path was not sent. {s} Not replaying over RFB. Verify before retrying.",
                    .{ x1, y1, moved_steps, last_x, last_y, if (released) "The button release was sent at the last position in cleanup." else "Cleanup button release failed; the RFB stream was retired and the button may remain held." },
                );
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            }
            const t: f32 = @as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(steps));
            const ix: u16 = @intFromFloat(@as(f32, @floatFromInt(x1)) + (@as(f32, @floatFromInt(x2)) - @as(f32, @floatFromInt(x1))) * t);
            const iy: u16 = @intFromFloat(@as(f32, @floatFromInt(y1)) + (@as(f32, @floatFromInt(y2)) - @as(f32, @floatFromInt(y1))) * t);
            client.sendPointerEvent(ix, iy, 1) catch |err| {
                const released = rfbPointerReleaseCleanup(client, last_x, last_y);
                const status: []const u8 = if (err == error.Timeout or err == error.OperationAborted)
                    "the next move was not sent because the tool deadline expired or the call was cancelled"
                else
                    "the outcome of the next move is unknown after a write failure";
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "ERROR: drag moved {d} steps to ({d},{d}); {s} ({s}). {s} Not replaying over RFB. Verify before retrying.",
                    .{
                        moved_steps,
                        last_x,
                        last_y,
                        status,
                        @errorName(err),
                        if (released) "The button release was sent at the last position in cleanup." else "Cleanup button release failed; the RFB stream was retired and the button may remain held.",
                    },
                );
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            };
            last_x = ix;
            last_y = iy;
            moved_steps += 1;
            std.Thread.sleep(20 * std.time.ns_per_ms);
        }

        if (rfbPreInputExpired(deadline)) {
            const released = rfbPointerReleaseCleanup(client, last_x, last_y);
            const msg = try std.fmt.allocPrint(
                allocator,
                "ERROR: drag button was pressed and moved {d} steps to ({d},{d}) before the tool deadline expired, the call was cancelled, or too little time remained; the final move to ({d},{d}) was not sent. {s} Not replaying over RFB. Verify before retrying.",
                .{
                    moved_steps,
                    last_x,
                    last_y,
                    x2,
                    y2,
                    if (released) "The button release was sent at the last position in cleanup." else "Cleanup button release failed; the RFB stream was retired and the button may remain held.",
                },
            );
            defer allocator.free(msg);
            return errorTextContent(allocator, msg);
        }

        client.sendPointerEvent(x2, y2, 1) catch |err| {
            const released = rfbPointerReleaseCleanup(client, last_x, last_y);
            const status: []const u8 = if (err == error.Timeout or err == error.OperationAborted)
                "the final move was not sent because the tool deadline expired or the call was cancelled"
            else
                "the outcome of the final move is unknown after a write failure";
            const msg = try std.fmt.allocPrint(
                allocator,
                "ERROR: drag moved {d} steps to ({d},{d}); {s} ({s}) before reaching ({d},{d}). {s} Not replaying over RFB. Verify before retrying.",
                .{
                    moved_steps,
                    last_x,
                    last_y,
                    status,
                    @errorName(err),
                    x2,
                    y2,
                    if (released) "The button release was sent at the last position in cleanup." else "Cleanup button release failed; the RFB stream was retired and the button may remain held.",
                },
            );
            defer allocator.free(msg);
            return errorTextContent(allocator, msg);
        };
        last_x = x2;
        last_y = y2;
        std.Thread.sleep(50 * std.time.ns_per_ms);

        client.sendPointerEvent(x2, y2, 0) catch |err| {
            const released = rfbPointerReleaseCleanup(client, x2, y2);
            if (released) return textContent(allocator, "Drag completed");
            const msg = try std.fmt.allocPrint(
                allocator,
                "ERROR: drag reached ({d},{d}) with the button pressed, but the release failed ({s}) and cleanup release failed; the RFB stream was retired and the button may remain held. Verify before retrying.",
                .{ x2, y2, @errorName(err) },
            );
            defer allocator.free(msg);
            return errorTextContent(allocator, msg);
        };
    }

    const drag_note: []const u8 = if (from.note.len > 0 or to.note.len > 0)
        try std.fmt.allocPrint(allocator, "\n{s} -> {s}", .{ from.note, to.note })
    else
        "";
    const msg = try std.fmt.allocPrint(allocator, "Drag completed ({d},{d}) -> ({d},{d}){s}", .{ x1, y1, x2, y2, drag_note });
    return textContent(allocator, msg);
}

fn toolScroll(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;

    const x_in: i64 = getInt(args, "x") orelse return error.InvalidArgument;
    const y_in: i64 = getInt(args, "y") orelse return error.InvalidArgument;
    const amount = getInt(args, "amount") orelse return error.InvalidArgument;

    const resolved = try resolveCoords(allocator, args, arguments, x_in, y_in);
    if (std.mem.startsWith(u8, resolved.note, "ERROR")) return errorTextContent(allocator, resolved.note);
    const x: u16 = resolved.x;
    const y: u16 = resolved.y;

    const max_scroll_notches: i64 = 500;
    if (amount < -max_scroll_notches or amount > max_scroll_notches) {
        return errorTextContent(allocator, "ERROR: amount out of range (-500 to 500)");
    }
    if (amount == 0) return textContent(allocator, "No scroll (amount=0)");

    const notches: usize = @intCast(if (amount > 0) amount else -amount);

    // Try agent-based wheel first; the agent accepts signed chunks of up to
    // 100 notches. Unknown-command rejections are classified pre-send so
    // older agents fall back to RFB without replaying a delivered command.
    // All chunks share one deadline so confirmed progress is returned before
    // the server's hard timeout can discard it.
    const deadline = toolDeadlineNs(multi_step_budget_ns);
    var remaining: i64 = amount;
    var agent_used = false;
    var partial_rejection: ?[]u8 = null;
    while (remaining != 0) {
        const chunk: i64 = if (remaining > 100) 100 else if (remaining < -100) -100 else remaining;
        const timeout_opt = helperTimeoutForDeadline(deadline);
        if (timeout_opt == null) {
            if (agent_used) {
                const remaining_abs: usize = @intCast(if (remaining < 0) -remaining else remaining);
                const sent = notches - remaining_abs;
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "ERROR: WinMCP agent confirmed {d} of {d} notches; the remaining {d} notches were not sent because the tool deadline expired. Not replaying over RFB. Verify the result before retrying.",
                    .{ sent, notches, remaining_abs },
                );
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            }
            // No budget remains for a helper attempt; let the RFB fallback
            // apply its own press reserve / deadline checks.
            break;
        }
        const timeout_secs = timeout_opt.?;
        const pointer: PointerCommand = .{ .mouse_scroll = .{ .x = x, .y = y, .amount = chunk } };
        switch (tryHelperPointerInputWithDeadline(allocator, arguments, pointer, timeout_secs, deadline)) {
            .confirmed => {
                agent_used = true;
                remaining -= chunk;
                noteExternalPointerMove(arguments, x, y);
            },
            .rejected => |r| {
                if (agent_used) {
                    partial_rejection = r;
                    break;
                }
                defer allocator.free(r);
                const msg = try std.fmt.allocPrint(allocator, "Helper rejected mouse_scroll: {s}", .{r});
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            },
            .pre_send_failure => {
                if (agent_used) {
                    const unsent: usize = @intCast(if (remaining < 0) -remaining else remaining);
                    const sent = notches - unsent;
                    const msg = try std.fmt.allocPrint(
                        allocator,
                        "ERROR: WinMCP agent confirmed {d} of {d} notches and did not run the next chunk; {d} notches remain unsent. Not replaying the remainder over RFB. Verify the result before retrying.",
                        .{ sent, notches, unsent },
                    );
                    defer allocator.free(msg);
                    return errorTextContent(allocator, msg);
                }
                break;
            },
            .unknown => |e| {
                const remaining_abs: usize = @intCast(if (remaining < 0) -remaining else remaining);
                const sent = if (agent_used) notches - remaining_abs else 0;
                if (e == error.AgentVirtualDesktopLayoutUnavailable) {
                    const msg = if (agent_used)
                        try std.fmt.allocPrint(
                            allocator,
                            "ERROR: WinMCP agent confirmed {d} of {d} notches; the next chunk was not sent because the agent's screen_info did not return valid virtual_desktop bounds; {d} notches remain unsent. Not replaying over RFB. Verify the result before retrying.",
                            .{ sent, notches, remaining_abs },
                        )
                    else
                        try std.fmt.allocPrint(
                            allocator,
                            "ERROR: scroll was not sent because the WinMCP agent's screen_info did not return valid virtual_desktop bounds; {d} notches unsent. No action was taken.",
                            .{notches},
                        );
                    defer allocator.free(msg);
                    return errorTextContent(allocator, msg);
                }
                if (e == error.CallCancelled) {
                    const msg = if (agent_used)
                        try std.fmt.allocPrint(
                            allocator,
                            "ERROR: WinMCP agent confirmed {d} of {d} notches; the next request was not sent because the call was cancelled; {d} notches remain unsent. Not replaying over RFB. Verify the result before retrying.",
                            .{ sent, notches, remaining_abs },
                        )
                    else
                        try std.fmt.allocPrint(
                            allocator,
                            "ERROR: scroll was not sent because the call was cancelled; {d} notches remain unsent. No action was taken.",
                            .{notches},
                        );
                    defer allocator.free(msg);
                    return errorTextContent(allocator, msg);
                }
                const next_chunk: usize = @intCast(if (chunk < 0) -chunk else chunk);
                const unsent = notches - sent - next_chunk;
                const reason: []const u8 = switch (e) {
                    error.InvalidHelperReply => "the reply was malformed or nonconforming",
                    error.ReadTimeout => "no reply arrived within the timeout",
                    else => "the reply was lost or unusable",
                };
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "ERROR: WinMCP agent confirmed {d} of {d} notches; outcome of the next {d} is unknown because {s}; {d} notches remain unsent. Not replaying over RFB. Verify the result before retrying.",
                    .{ sent, notches, next_chunk, reason, unsent },
                );
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            },
        }
        if (partial_rejection != null) break;
    }
    if (partial_rejection) |r| {
        defer allocator.free(r);
        const unsent: usize = @intCast(if (remaining < 0) -remaining else remaining);
        const sent = notches - unsent;
        const msg = try std.fmt.allocPrint(
            allocator,
            "Helper rejected mouse_scroll after {d} of {d} notches were confirmed; {d} notches remain unsent; next chunk rejected: {s}",
            .{ sent, notches, unsent, r },
        );
        defer allocator.free(msg);
        return errorTextContent(allocator, msg);
    }

    if (!agent_used) {
        if (deadlineRemainingNs(deadline) == 0) {
            const msg = try std.fmt.allocPrint(
                allocator,
                "ERROR: scroll was not sent because the tool deadline expired before RFB fallback ({d} notches unsent). Verify the result before retrying.",
                .{notches},
            );
            defer allocator.free(msg);
            return errorTextContent(allocator, msg);
        }
        const fallback = acquireRfbFallback(arguments, deadline);
        const client = switch (fallback) {
            .client => |c| c,
            else => {
                const consequence = try std.fmt.allocPrint(allocator, "{d} notches unsent. No action was taken.", .{notches});
                defer allocator.free(consequence);
                return rfbFallbackError(allocator, "scroll was not sent", consequence, fallback);
            },
        };
        if (deadlineRemainingNs(deadline) == 0 or callCancelled()) {
            const msg = try std.fmt.allocPrint(
                allocator,
                "ERROR: RFB scroll was not sent because the tool deadline expired or the call was cancelled after acquisition; {d} notches unsent. No action was taken.",
                .{notches},
            );
            defer allocator.free(msg);
            return errorTextContent(allocator, msg);
        }

        // RFB button mask: bit 3 (value 8) = wheel up, bit 4 (value 16) = wheel down
        const button_mask: u8 = if (amount > 0) 8 else 16;

        // Send one press+release per notch, with small delays between.
        // Completed notches are preserved on write failure/cancellation; a
        // failed press/release leaves that notch's outcome unknown rather
        // than calling it unsent.
        client.beginStatefulInput();
        defer client.endStatefulInput();
        var rfb_sent: usize = 0;
        for (0..notches) |i| {
            if (deadlineRemainingNs(deadline) <= rfb_wheel_pacing_ns or callCancelled()) {
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "ERROR: RFB scroll sent {d} of {d} notches before the tool deadline expired or the call was cancelled; {d} notches unsent. Not replaying the remainder. Verify the result before retrying.",
                    .{ rfb_sent, notches, notches - rfb_sent },
                );
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            }
            client.sendPointerEvent(x, y, button_mask) catch |err| {
                if (err == error.Timeout) {
                    const msg = try std.fmt.allocPrint(
                        allocator,
                        "ERROR: RFB scroll confirmed {d} of {d} notches; notch {d} was not sent because the tool deadline expired; {d} notches remain unsent. Not replaying over RFB. Verify the result before retrying.",
                        .{ rfb_sent, notches, i + 1, notches - rfb_sent },
                    );
                    defer allocator.free(msg);
                    return errorTextContent(allocator, msg);
                }
                if (err == error.OperationAborted or err == error.ConnectionFailed) {
                    client.retire();
                    const msg = try std.fmt.allocPrint(
                        allocator,
                        "ERROR: RFB scroll confirmed {d} of {d} notches; notch {d} was not sent because the call was cancelled or the connection failed; {d} notches remain unsent. Not replaying over RFB. Verify the result before retrying.",
                        .{ rfb_sent, notches, i + 1, notches - rfb_sent },
                    );
                    defer allocator.free(msg);
                    return errorTextContent(allocator, msg);
                }
                client.retire();
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "ERROR: RFB scroll confirmed {d} of {d} notches; outcome of notch {d} is unknown after a press write failure ({s}); {d} notches remain unsent. Not replaying over RFB. Verify the result before retrying.",
                    .{ rfb_sent, notches, i + 1, @errorName(err), notches - rfb_sent - 1 },
                );
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            };
            std.Thread.sleep(rfb_wheel_pacing_ns);
            client.sendPointerReleaseCleanup(x, y) catch |err| {
                client.retire();
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "ERROR: RFB scroll confirmed {d} of {d} notches; notch {d} press was sent but its release failed ({s}); outcome of notch {d} is unknown; {d} notches remain unsent. Not replaying over RFB. Verify the result before retrying.",
                    .{ rfb_sent, notches, i + 1, @errorName(err), i + 1, notches - rfb_sent - 1 },
                );
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            };
            rfb_sent += 1;
            if (rfb_sent < notches and (deadlineRemainingNs(deadline) == 0 or callCancelled())) {
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "ERROR: RFB scroll sent {d} of {d} notches before the tool deadline expired or the call was cancelled; {d} notches unsent. Not replaying the remainder. Verify the result before retrying.",
                    .{ rfb_sent, notches, notches - rfb_sent },
                );
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            }
            std.Thread.sleep(rfb_wheel_pacing_ns);
        }
    }

    const msg = try std.fmt.allocPrint(allocator, "Scrolled {s} {d} notch(es) at ({d},{d}){s}{s}", .{
        if (amount > 0) @as([]const u8, "up") else @as([]const u8, "down"),
        notches,
        x,
        y,
        if (resolved.note.len > 0) @as([]const u8, "\n") else @as([]const u8, ""),
        resolved.note,
    });
    return textContent(allocator, msg);
}

fn toolClipboardSet(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;
    const text = getString(args, "text") orelse return error.InvalidArgument;

    // Prefer the agent's Unicode CF_UNICODETEXT clipboard writer; fall back to
    // RFB ClientCutText when no agent is available or an older agent rejects
    // the command as unknown.
    {
        const escaped = helper.jsonEscape(allocator, text) catch return error.OutOfMemory;
        defer allocator.free(escaped);
        const params = std.fmt.allocPrint(allocator, "\"text\":\"{s}\"", .{escaped}) catch return error.OutOfMemory;
        defer allocator.free(params);
        switch (tryHelperInput(allocator, arguments, "clipboard_set", params)) {
            .confirmed => return textContent(allocator, "Clipboard set"),
            .rejected => |r| {
                defer allocator.free(r);
                const msg = try std.fmt.allocPrint(allocator, "Helper rejected clipboard_set: {s}", .{r});
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            },
            .pre_send_failure => {},
            .unknown => |e| return helperErr(allocator, e),
        }
    }

    const deadline = toolDeadlineNs(multi_step_budget_ns);
    const fallback = acquireRfbFallback(arguments, deadline);
    const client = switch (fallback) {
        .client => |c| c,
        else => return rfbFallbackError(allocator, "clipboard update was not sent", "No action was taken.", fallback),
    };
    if (rfbPreInputExpired(deadline)) {
        return errorTextContent(allocator, "ERROR: clipboard update was not sent because the tool deadline expired or too little time remained before starting RFB input. No action was taken.");
    }
    client.sendClipboard(text) catch |err| {
        if (err == error.Timeout or err == error.OperationAborted) {
            return errorTextContent(allocator, "ERROR: clipboard update was not sent because the tool deadline expired or the call was cancelled before any clipboard bytes were sent. No action was taken.");
        }
        client.retire();
        return errorTextContent(allocator, "ERROR: clipboard update failed while writing; the clipboard outcome is unknown and the RFB stream was retired. Verify before retrying.");
    };

    return textContent(allocator, "Clipboard set");
}

fn toolPasteText(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;
    const text = getString(args, "text") orelse return error.InvalidArgument;

    // Preferred path: agent serializes clipboard write + Ctrl+V submission
    // (full Unicode, held-modifier guard). Explicit agent rejection is
    // surfaced; unknown command/unavailable agent falls back to RFB.
    {
        const escaped = helper.jsonEscape(allocator, text) catch return error.OutOfMemory;
        defer allocator.free(escaped);
        const params = std.fmt.allocPrint(allocator, "\"text\":\"{s}\"", .{escaped}) catch return error.OutOfMemory;
        defer allocator.free(params);
        switch (tryHelperInput(allocator, arguments, "paste_text", params)) {
            .confirmed => return textContent(allocator, "Text pasted"),
            .rejected => |r| {
                defer allocator.free(r);
                const msg = try std.fmt.allocPrint(allocator, "Helper rejected paste_text: {s}", .{r});
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            },
            .pre_send_failure => {},
            .unknown => |e| return helperErr(allocator, e),
        }
    }

    const deadline = toolDeadlineNs(multi_step_budget_ns);
    const fallback = acquireRfbFallback(arguments, deadline);
    const client = switch (fallback) {
        .client => |c| c,
        else => return rfbFallbackError(allocator, "paste was not sent", "No action was taken.", fallback),
    };
    if (rfbPreInputExpired(deadline)) {
        return errorTextContent(allocator, "ERROR: paste was not sent because the tool deadline expired or too little time remained before starting RFB input. No action was taken.");
    }

    // Set clipboard via ClientCutText — TightVNC sets Windows clipboard
    // asynchronously through its message loop, needs time to propagate.
    client.sendClipboard(text) catch |err| {
        if (err == error.Timeout or err == error.OperationAborted) {
            return errorTextContent(allocator, "ERROR: paste did not update the clipboard because the tool deadline expired or the call was cancelled before any clipboard bytes were sent. No key input was submitted.");
        }
        client.retire();
        return errorTextContent(allocator, "ERROR: paste failed while writing the RFB clipboard update; the clipboard outcome is unknown and no keys were sent. The RFB stream was retired; verify before retrying.");
    };
    std.Thread.sleep(300 * std.time.ns_per_ms);

    if (rfbPreInputExpired(deadline)) {
        return errorTextContent(allocator, "ERROR: the clipboard was updated, but Ctrl+V was not sent because the tool deadline expired, the call was cancelled, or too little time remained before starting key input. No key input was submitted.");
    }

    client.beginStatefulInput();
    defer client.endStatefulInput();
    var tracker = RfbKeyTracker{ .client = client };
    tracker.press(0xFFE3) catch |err| { // Control_L down
        if (err == error.Timeout or err == error.OperationAborted) {
            return errorTextContent(allocator, "ERROR: the clipboard was updated, but Ctrl+V was not sent because the tool deadline expired or the call was cancelled before Control_L down. No key input was submitted.");
        }
        client.retire();
        return errorTextContent(allocator, "ERROR: the clipboard was updated, but the outcome of Control_L down is unknown after a write failure; no V key was sent and the RFB stream was retired. Verify before retrying.");
    };
    std.Thread.sleep(20 * std.time.ns_per_ms);

    if (rfbPreInputExpired(deadline)) {
        const cleanup_ok = tracker.cleanup();
        const msg = try std.fmt.allocPrint(
            allocator,
            "ERROR: the clipboard was updated; Control_L down was sent, but V down was not sent because the tool deadline expired, the call was cancelled, or too little time remained. {s} Not replaying over RFB. Verify the result before retrying.",
            .{if (cleanup_ok) "The outstanding Control_L release was sent in cleanup." else "Cleanup release failed; the RFB stream was retired and Control_L may remain held."},
        );
        defer allocator.free(msg);
        return errorTextContent(allocator, msg);
    }

    tracker.press(0x0076) catch |err| { // 'v' down
        const cleanup_ok = tracker.cleanup();
        const v_status: []const u8 = if (err == error.Timeout or err == error.OperationAborted)
            "V down was not sent because the tool deadline expired or the call was cancelled"
        else
            "the outcome of V down is unknown after a write failure";
        const msg = try std.fmt.allocPrint(
            allocator,
            "ERROR: the clipboard was updated; Control_L down was sent, but {s} ({s}). {s} Not replaying over RFB. Verify the result before retrying.",
            .{ v_status, @errorName(err), if (cleanup_ok) "Outstanding keys were released in cleanup." else "Cleanup release failed; the RFB stream was retired and keys may remain held." },
        );
        defer allocator.free(msg);
        return errorTextContent(allocator, msg);
    };
    std.Thread.sleep(20 * std.time.ns_per_ms);

    tracker.release(0x0076) catch |err| { // 'v' up
        const cleanup_ok = tracker.cleanup();
        if (cleanup_ok) return textContent(allocator, "Text pasted");
        const msg = try std.fmt.allocPrint(
            allocator,
            "ERROR: the clipboard was updated and Ctrl+V keys were sent, but the V release failed ({s}) and cleanup release failed; the RFB stream was retired and keys may remain held. Verify the result before retrying.",
            .{@errorName(err)},
        );
        defer allocator.free(msg);
        return errorTextContent(allocator, msg);
    };
    std.Thread.sleep(20 * std.time.ns_per_ms);

    tracker.release(0xFFE3) catch |err| { // Control_L up
        const cleanup_ok = tracker.cleanup();
        if (cleanup_ok) return textContent(allocator, "Text pasted");
        const msg = try std.fmt.allocPrint(
            allocator,
            "ERROR: the clipboard was updated and Ctrl+V was submitted, but the Control_L release failed ({s}) and cleanup release failed; the RFB stream was retired and Control_L may remain held. Verify the result before retrying.",
            .{@errorName(err)},
        );
        defer allocator.free(msg);
        return errorTextContent(allocator, msg);
    };
    std.Thread.sleep(50 * std.time.ns_per_ms);

    return textContent(allocator, "Text pasted");
}

/// Helper tool: call the WinMCP agent on the endpoint (persistent connection).
/// timeout_secs: override SO_RCVTIMEO for this call (0 = use default 30s).
fn stripCursorHighlightParam(params: ?[]const u8) ?[]const u8 {
    const p = params orelse return null;
    const suffix = ",\"cursor_highlight\":1";
    if (std.mem.endsWith(u8, p, suffix)) return p[0 .. p.len - suffix.len];
    return p;
}

fn callHelper(allocator: std.mem.Allocator, arguments: ?JsonValue, command: []const u8, extra_params: ?[]const u8) ![]u8 {
    return callHelperWithTimeout(allocator, arguments, command, extra_params, 0);
}

fn callHelperWithTimeout(allocator: std.mem.Allocator, arguments: ?JsonValue, command: []const u8, extra_params: ?[]const u8, timeout_secs: u32) ![]u8 {
    return callHelperWithDeadline(allocator, arguments, command, extra_params, timeout_secs, 0);
}

const PointerCommand = union(enum) {
    mouse_click: struct { x: u16, y: u16, button: []const u8, double: bool },
    mouse_move: struct { x: u16, y: u16 },
    mouse_drag: struct { x1: u16, y1: u16, x2: u16, y2: u16 },
    mouse_scroll: struct { x: u16, y: u16, amount: i64 },
    click_marker: struct { x: u16, y: u16 },
};

fn pointerCommandName(pointer: PointerCommand) []const u8 {
    return switch (pointer) {
        .mouse_click => "mouse_click",
        .mouse_move => "mouse_move",
        .mouse_drag => "mouse_drag",
        .mouse_scroll => "mouse_scroll",
        .click_marker => "click_marker",
    };
}

fn formatPointerCommandParams(allocator: std.mem.Allocator, pointer: PointerCommand, origin: AgentPointerOrigin) ![]u8 {
    return switch (pointer) {
        .mouse_click => |p| std.fmt.allocPrint(
            allocator,
            "\"x\":{d},\"y\":{d},\"button\":\"{s}\",\"double\":{s}",
            .{ @as(i64, p.x) + origin.x, @as(i64, p.y) + origin.y, p.button, if (p.double) @as([]const u8, "1") else @as([]const u8, "0") },
        ),
        .mouse_move => |p| std.fmt.allocPrint(
            allocator,
            "\"x\":{d},\"y\":{d}",
            .{ @as(i64, p.x) + origin.x, @as(i64, p.y) + origin.y },
        ),
        .mouse_drag => |p| std.fmt.allocPrint(
            allocator,
            "\"x1\":{d},\"y1\":{d},\"x2\":{d},\"y2\":{d}",
            .{ @as(i64, p.x1) + origin.x, @as(i64, p.y1) + origin.y, @as(i64, p.x2) + origin.x, @as(i64, p.y2) + origin.y },
        ),
        .mouse_scroll => |p| std.fmt.allocPrint(
            allocator,
            "\"x\":{d},\"y\":{d},\"amount\":{d}",
            .{ @as(i64, p.x) + origin.x, @as(i64, p.y) + origin.y, p.amount },
        ),
        .click_marker => |p| std.fmt.allocPrint(
            allocator,
            "\"x\":{d},\"y\":{d}",
            .{ @as(i64, p.x) + origin.x, @as(i64, p.y) + origin.y },
        ),
    };
}

fn callHelperWithDeadline(allocator: std.mem.Allocator, arguments: ?JsonValue, command: []const u8, extra_params: ?[]const u8, timeout_secs: u32, deadline_ns: u64) ![]u8 {
    return dispatchHelperWithDeadline(allocator, arguments, command, extra_params, null, timeout_secs, deadline_ns);
}

fn callHelperPointerWithDeadline(allocator: std.mem.Allocator, arguments: ?JsonValue, pointer: PointerCommand, timeout_secs: u32, deadline_ns: u64) ![]u8 {
    return dispatchHelperWithDeadline(allocator, arguments, pointerCommandName(pointer), null, pointer, timeout_secs, deadline_ns);
}

fn dispatchHelperWithDeadline(
    allocator: std.mem.Allocator,
    arguments: ?JsonValue,
    command: []const u8,
    extra_params: ?[]const u8,
    pointer: ?PointerCommand,
    timeout_secs: u32,
    deadline_ns: u64,
) ![]u8 {
    const ep = try getEndpoint(arguments);
    if (ep.helper_port == 0) {
        return error.FramebufferNotReady; // will be caught and shown as error
    }
    // A call cancelled or past its budget before it acquired anything must
    // not acquire now.
    if (callCancelled() or deadlineExpired(deadline_ns)) return error.CallCancelled;
    if (helper_connections == null) return error.ConnectionFailed;

    // WinMCP auth password: protocols.winmcp override or top-level fallback.
    // Fail closed when a credential path is configured but unusable: do not
    // acquire or cache an unauthenticated pooled connection. Multi-step
    // calls bound this read by the same absolute deadline as the request.
    const password = try readHelperPasswordDeadline(allocator, ep, deadline_ns);
    defer if (password) |pw| allocator.free(pw);
    if (callCancelled() or deadlineExpired(deadline_ns)) return error.CallCancelled;
    if (deadline_ns != 0 and helperTimeoutForDeadline(deadline_ns) == null) return error.CallCancelled;
    const pw_slice: ?[]const u8 = if (password) |pw| pw else null;

    if (std.mem.eql(u8, command, "capabilities")) {
        if (extra_params) |params| {
            if (std.mem.indexOf(u8, params, "\"protocol\":2") != null) {
                return helperCapabilitiesRawForCall(allocator, ep, pw_slice, timeout_secs, deadline_ns);
            }
        }
    } else {
        const max_dispatch_attempts: usize = 3;
        var attempt: usize = 0;
        var last_soft_timeout = false;
        while (attempt < max_dispatch_attempts) : (attempt += 1) {
            if (callCancelled() or deadlineExpired(deadline_ns)) return error.CallCancelled;
            if (deadline_ns != 0 and helperTimeoutForDeadline(deadline_ns) == null) return error.CallCancelled;
            var effective_params = extra_params;
            const wants_monitor = extra_params != null and std.mem.indexOf(u8, extra_params.?, "\"monitor\":") != null;
            const wants_window = extra_params != null and std.mem.indexOf(u8, extra_params.?, "\"window_id\":") != null;
            const wants_virtual_desktop = extra_params != null and std.mem.indexOf(u8, extra_params.?, "\"virtual_desktop\":1") != null;
            if (wants_virtual_desktop and (wants_monitor or wants_window)) return error.AgentFeatureUnsupported;

            const decision = helperCapabilitiesForCall(ep, pw_slice, timeout_secs, deadline_ns) catch |err| {
                if (err == error.CapabilityProbeSoftTimeout) {
                    last_soft_timeout = true;
                    continue;
                }
                return err;
            };
            defer if (decision.entry) |entry| entry.release();
            last_soft_timeout = false;
            const expected_generation = decision.generation;
            if (decision.entry) |caps_entry| {
                if (caps_entry.available()) |caps| {
                    if (wants_monitor) {
                        if (caps.protocol < 2) return error.AgentFeatureUnsupported;
                        if (caps.supportsNative("multi_monitor") != true)
                            return error.AgentNativeUnsupported;
                    }
                    if (wants_virtual_desktop) {
                        if (caps.protocol < 2) return error.AgentFeatureUnsupported;
                        if (caps.supportsNative("virtual_desktop") != true)
                            return error.AgentNativeUnsupported;
                    }
                    if (caps.supportsCommand(command)) |supported| {
                        if (!supported) return error.AgentCommandUnsupported;
                    }
                    if (std.mem.eql(u8, command, "screenshot")) {
                        if (caps.supportsNative("screenshot")) |supported| {
                            if (!supported) return error.AgentNativeUnsupported;
                        }
                        if (extra_params) |params| {
                            if (std.mem.indexOf(u8, params, "\"cursor\":1") != null) {
                                if (caps.supportsNative("cursor_compose")) |supported| {
                                    if (!supported) return error.CursorComposeUnsupported;
                                }
                            }
                            if (std.mem.indexOf(u8, params, "\"cursor_highlight\":1") != null) {
                                if (caps.supportsNative("cursor_highlight")) |supported| {
                                    if (!supported) effective_params = stripCursorHighlightParam(effective_params);
                                }
                            }
                            if (std.mem.indexOf(u8, params, "\"window_id\":") != null) {
                                if (caps.protocol < 2) return error.AgentFeatureUnsupported;
                                if (caps.supportsFeature("window_capture")) |supported| {
                                    if (!supported) return error.AgentFeatureUnsupported;
                                }
                            }
                        }
                    } else if (std.mem.eql(u8, command, "ocr_region")) {
                        if (caps.supportsNative("ocr")) |supported| {
                            if (!supported) return error.AgentNativeUnsupported;
                        }
                    } else if (std.mem.eql(u8, command, "ui_snapshot")) {
                        if (caps.protocol < 2) return error.AgentFeatureUnsupported;
                        if (caps.supportsFeature("ui_snapshot_v1")) |supported| {
                            if (!supported) return error.AgentFeatureUnsupported;
                        }
                    }
                } else if (wants_monitor or wants_virtual_desktop) {
                    return error.AgentFeatureUnsupported;
                }
            }
            if ((wants_monitor or wants_virtual_desktop) and decision.entry == null) return error.AgentFeatureUnsupported;

            var pointer_params_owned: ?[]u8 = null;
            defer if (pointer_params_owned) |params| allocator.free(params);
            if (pointer) |ptr| {
                var origin = AgentPointerOrigin{};
                if (decision.entry) |caps_entry| {
                    if (caps_entry.available()) |caps| {
                        if (caps.protocol >= 2 and caps.supportsNative("virtual_desktop") == true) {
                            if (caps.supportsCommand("screen_info") == false) return error.AgentCommandUnsupported;
                            const si_reply = helperRequestWithDeadline(
                                allocator,
                                ep,
                                pw_slice,
                                "screen_info",
                                null,
                                timeout_secs,
                                deadline_ns,
                                null,
                                expected_generation,
                            ) catch |err| {
                                if (err == error.StaleHelperGeneration) {
                                    if (tls_capability_memo) |memo| {
                                        if (memo.attempted and std.mem.eql(u8, memo.endpoint_id, ep.id)) {
                                            memo.stale = true;
                                            return error.CapabilitySnapshotStale;
                                        }
                                    }
                                    continue;
                                }
                                if (err == error.CallCancelled or helperPreSendFailure(err)) return err;
                                return error.AgentVirtualDesktopLayoutUnavailable;
                            };
                            defer allocator.free(si_reply);
                            const geom = parseAgentScreenGeometry(allocator, si_reply) orelse return error.AgentVirtualDesktopLayoutUnavailable;
                            const vd = geom.virtual_desktop orelse return error.AgentVirtualDesktopLayoutUnavailable;
                            origin = .{ .x = vd.x, .y = vd.y };
                        }
                    }
                }
                pointer_params_owned = try formatPointerCommandParams(allocator, ptr, origin);
                effective_params = pointer_params_owned.?;
            }

            // The capability probe shares the call's absolute budget; recheck
            // before the command can be written.
            if (callCancelled() or deadlineExpired(deadline_ns)) return error.CallCancelled;
            if (deadline_ns != 0 and helperTimeoutForDeadline(deadline_ns) == null) return error.CallCancelled;

            const reply = helperRequestWithDeadline(
                allocator,
                ep,
                pw_slice,
                command,
                effective_params,
                timeout_secs,
                deadline_ns,
                null,
                expected_generation,
            ) catch |err| {
                if (err == error.StaleHelperGeneration) {
                    if (tls_capability_memo) |memo| {
                        if (memo.attempted and std.mem.eql(u8, memo.endpoint_id, ep.id)) {
                            memo.stale = true;
                            return error.CapabilitySnapshotStale;
                        }
                    }
                    continue;
                }
                return err;
            };
            return reply;
        }
        if (last_soft_timeout) return error.CapabilityProbeTimedOut;
        return error.AgentCapabilitiesStale;
    }

    // The capability probe shares the call's absolute budget; recheck before
    // the command can be written.
    if (callCancelled() or deadlineExpired(deadline_ns)) return error.CallCancelled;
    if (deadline_ns != 0 and helperTimeoutForDeadline(deadline_ns) == null) return error.CallCancelled;
    return helperRequestWithDeadline(allocator, ep, pw_slice, command, extra_params, timeout_secs, deadline_ns, null, null);
}

/// Deadline-bounded capability probe: the agent replies immediately, so cap
/// the probe timeout while still honoring the caller's shared absolute budget.
fn capabilityProbeBudget(timeout_secs: u32, deadline_ns: u64) ?u32 {
    const requested = if (timeout_secs > 0) timeout_secs else helper.DEFAULT_READ_TIMEOUT_SECS;
    var probe: u32 = @min(requested, 5);
    if (deadline_ns != 0) {
        const remaining = helperTimeoutForDeadline(deadline_ns) orelse return null;
        if (remaining < probe) probe = remaining;
    }
    if (probe == 0) return null;
    return probe;
}

fn lockCapabilityProbe(conn: *helper.HelperConnection, deadline_ns: u64) !void {
    while (!conn.capability_probe_mutex.tryLock()) {
        if (callCancelled() or deadlineExpired(deadline_ns)) return error.CallCancelled;
        std.Thread.sleep(2 * std.time.ns_per_ms);
    }
    if (callCancelled() or deadlineExpired(deadline_ns)) {
        conn.capability_probe_mutex.unlock();
        return error.CallCancelled;
    }
}

const CapabilityFetch = struct {
    reply: []u8,
    generation: u32,
};

fn fetchCapabilitiesReply(
    h_pool: *HelperPool,
    ep: *const registry_mod.Endpoint,
    password: ?[]const u8,
    timeout_secs: u32,
    deadline_ns: u64,
) !CapabilityFetch {
    const probe_timeout = capabilityProbeBudget(timeout_secs, deadline_ns) orelse return error.CallCancelled;
    var generation: u32 = 0;
    const reply = try helperRequestWithDeadline(
        h_pool.allocator,
        ep,
        password,
        "capabilities",
        "\"protocol\":2",
        probe_timeout,
        deadline_ns,
        &generation,
        null,
    );
    return .{ .reply = reply, .generation = generation };
}

fn storeCapabilitiesReply(
    h_pool: *HelperPool,
    conn: *helper.HelperConnection,
    endpoint_id: []const u8,
    reply: []const u8,
    generation: u32,
) !?*capabilities_mod.Cache.Entry {
    const outcome = try capabilities_mod.parseResponse(h_pool.allocator, reply);
    switch (outcome) {
        .ok => |parsed_caps| {
            var parsed = parsed_caps.parsed;
            const raw = h_pool.allocator.dupe(u8, reply) catch |err| {
                parsed.deinit();
                return err;
            };
            if (parsed_caps.info.supportsFeature("request_ids") == true and
                parsed_caps.info.supportsFeature("concurrent_requests") == true)
            {
                const supports_cancel = parsed_caps.info.supportsFeature("cancel") == true;
                conn.enableMuxWithCancel(generation, supports_cancel) catch |err| {
                    log.warn("failed to enable WinMCP request multiplexing for {s}: {}", .{ endpoint_id, err });
                };
            }
            return try h_pool.capabilities.put(endpoint_id, raw, parsed, parsed_caps.info, generation);
        },
        .unsupported => {
            const raw = try h_pool.allocator.dupe(u8, reply);
            return try h_pool.capabilities.put(endpoint_id, raw, null, null, generation);
        },
        .invalid => return null,
    }
}

fn mapCapabilityProbeError(err: anyerror) anyerror {
    if (err == error.ConnectionFailed) return error.CapabilityProbeConnectionFailed;
    if (err == error.AuthFailed) return error.CapabilityProbeAuthFailed;
    if (err == error.AmbiguousSend) return error.CapabilityProbeAmbiguousSend;
    if (err == error.AmbiguousReply) return error.CapabilityProbeAmbiguousReply;
    if (err == error.ResponseTooLarge) return error.CapabilityProbeResponseTooLarge;
    if (err == error.OutOfMemory) return error.CapabilityProbeOutOfMemory;
    return err;
}

fn cachedCapabilitiesForLiveGeneration(
    h_pool: *HelperPool,
    conn: *helper.HelperConnection,
    endpoint_id: []const u8,
) ?*capabilities_mod.Cache.Entry {
    const entry = h_pool.capabilities.getRetained(endpoint_id) orelse return null;
    const live_generation = conn.liveStreamGeneration();
    if (live_generation != null and live_generation.? == entry.generation) return entry;
    entry.release();
    return null;
}

fn helperCapabilitiesForCall(
    ep: *const registry_mod.Endpoint,
    password: ?[]const u8,
    timeout_secs: u32,
    deadline_ns: u64,
) !CapabilityDecision {
    if (tls_capability_memo) |memo| {
        if (memo.attempted and std.mem.eql(u8, memo.endpoint_id, ep.id)) {
            if (memo.stale) return error.CapabilitySnapshotStale;
            const h_pool = helper_connections orelse return .{};
            const conn = try h_pool.getOrCreate(ep, password);
            const live_generation = conn.liveStreamGeneration();
            if (live_generation == null or live_generation.? != memo.generation) {
                memo.stale = true;
                return error.CapabilitySnapshotStale;
            }
            if (memo.entry) |entry| {
                return .{ .entry = entry.retain(), .generation = memo.generation };
            }
            return .{ .generation = memo.generation };
        }
    }

    const h_pool = helper_connections orelse return .{};
    const conn = try h_pool.getOrCreate(ep, password);
    if (cachedCapabilitiesForLiveGeneration(h_pool, conn, ep.id)) |entry| {
        return .{ .entry = entry, .generation = entry.generation };
    }

    try lockCapabilityProbe(conn, deadline_ns);
    defer conn.capability_probe_mutex.unlock();

    // Re-check after waiting: an overlapping call may have probed the same
    // live generation and populated the cache.
    if (cachedCapabilitiesForLiveGeneration(h_pool, conn, ep.id)) |entry| {
        return .{ .entry = entry, .generation = entry.generation };
    }
    if (callCancelled() or deadlineExpired(deadline_ns)) return error.CallCancelled;
    if (deadline_ns != 0 and helperTimeoutForDeadline(deadline_ns) == null) return error.CallCancelled;

    const fetched = fetchCapabilitiesReply(h_pool, ep, password, timeout_secs, deadline_ns) catch |err| {
        if (err == error.CallCancelled) return err;
        if (callCancelled() or deadlineExpired(deadline_ns)) return error.CallCancelled;
        if (err == error.ReadTimeout) {
            log.warn("WinMCP capabilities probe timed out for {s}; re-probing", .{ep.id});
            return error.CapabilityProbeSoftTimeout;
        }
        return mapCapabilityProbeError(err);
    };
    defer h_pool.allocator.free(fetched.reply);

    const stored = storeCapabilitiesReply(h_pool, conn, ep.id, fetched.reply, fetched.generation) catch |err| {
        return mapCapabilityProbeError(err);
    };
    if (stored) |entry| {
        return .{ .entry = entry, .generation = fetched.generation };
    }
    log.warn("WinMCP capabilities response for {s} failed validation; continuing without gating on stream generation {d}", .{ ep.id, fetched.generation });
    return .{ .generation = fetched.generation };
}

fn helperCapabilitiesRawForCall(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    password: ?[]const u8,
    timeout_secs: u32,
    deadline_ns: u64,
) ![]u8 {
    const h_pool = helper_connections orelse return error.ConnectionFailed;
    const conn = try h_pool.getOrCreate(ep, password);
    if (tls_capability_memo) |memo| {
        memo.clear();
        memo.endpoint_id = ep.id;
        memo.attempted = true;
    }

    try lockCapabilityProbe(conn, deadline_ns);
    defer conn.capability_probe_mutex.unlock();
    if (callCancelled() or deadlineExpired(deadline_ns)) {
        if (tls_capability_memo) |memo| memo.stale = true;
        return error.CallCancelled;
    }
    if (deadline_ns != 0 and helperTimeoutForDeadline(deadline_ns) == null) {
        if (tls_capability_memo) |memo| memo.stale = true;
        return error.CallCancelled;
    }

    const fetched = fetchCapabilitiesReply(h_pool, ep, password, timeout_secs, deadline_ns) catch |err| {
        if (tls_capability_memo) |memo| memo.stale = true;
        if (err == error.CallCancelled) return err;
        if (callCancelled() or deadlineExpired(deadline_ns)) return error.CallCancelled;
        return err;
    };
    defer h_pool.allocator.free(fetched.reply);
    const stored = storeCapabilitiesReply(h_pool, conn, ep.id, fetched.reply, fetched.generation) catch |err| {
        if (tls_capability_memo) |memo| memo.stale = true;
        return err;
    };
    if (stored) |entry| {
        if (tls_capability_memo) |memo| {
            if (memo.entry) |old_entry| old_entry.release();
            memo.entry = entry;
            memo.generation = fetched.generation;
        } else {
            entry.release();
        }
        return allocator.dupe(u8, entry.raw);
    }
    if (tls_capability_memo) |memo| memo.generation = fetched.generation;
    return allocator.dupe(u8, fetched.reply);
}

fn helperRequestWithDeadline(
    allocator: std.mem.Allocator,
    ep: *const registry_mod.Endpoint,
    password: ?[]const u8,
    command: []const u8,
    extra_params: ?[]const u8,
    timeout_secs: u32,
    deadline_ns: u64,
    generation_out: ?*u32,
    expected_generation: ?u32,
) ![]u8 {
    if (callCancelled() or deadlineExpired(deadline_ns)) return error.CallCancelled;
    if (deadline_ns != 0 and helperTimeoutForDeadline(deadline_ns) == null) return error.CallCancelled;

    const h_pool = helper_connections orelse return error.ConnectionFailed;
    const conn = try h_pool.getOrCreate(ep, password);
    // Fail closed: an untracked pooled connection cannot be cancelled, so
    // a tracking failure must not serve the call on it.
    try trackHelperConn(conn);
    if (callCancelled() or deadlineExpired(deadline_ns)) return error.CallCancelled;
    if (deadline_ns != 0 and helperTimeoutForDeadline(deadline_ns) == null) return error.CallCancelled;

    var request: []u8 = undefined;
    if (extra_params) |params| {
        request = try std.fmt.allocPrint(allocator, "{{\"command\":\"{s}\",{s}}}", .{ command, params });
    } else {
        request = try std.fmt.allocPrint(allocator, "{{\"command\":\"{s}\"}}", .{command});
    }
    defer allocator.free(request);

    // The connection allocates replies from the pool allocator; hand the
    // caller a copy in its own (per-call) allocator. The abort/deadline
    // checks fail a call cancelled or expired mid-acquisition before the
    // request is written, and the call's record is the transaction owner a
    // timeout shutdown is allowed to interrupt (see
    // HelperConnection.shutdownForCall).
    const owner: ?*anyopaque = if (tls_cancel) |c| @ptrCast(c) else null;
    const observer: ?helper.DeliveryObserver = if (owner) |o| .{
        .ctx = o,
        .frame_started = deliveryFrameStarted,
        .frame_finished = deliveryFrameFinished,
    } else null;
    const reply = try conn.callAbortWithDeadlineGenObserved(
        request,
        timeout_secs,
        helperAbortCheck,
        owner,
        deadline_ns,
        generation_out,
        expected_generation,
        observer,
    );
    defer conn.allocator.free(reply);
    return allocator.dupe(u8, reply);
}

/// Read the configured WinMCP auth password for an endpoint.
/// No configured path means intentionally passwordless (null). A configured
/// path must yield a readable, non-empty first line or the call fails closed.
fn readHelperPassword(allocator: std.mem.Allocator, ep: *const registry_mod.Endpoint) !?[]u8 {
    return readHelperPasswordDeadline(allocator, ep, 0);
}

fn readHelperPasswordDeadline(allocator: std.mem.Allocator, ep: *const registry_mod.Endpoint, deadline_ns: u64) !?[]u8 {
    if (ep.winmcp_password_file.len == 0) return null;
    const pw = (if (deadline_ns != 0)
        registry_mod.Registry.readPasswordDeadline(allocator, ep.winmcp_password_file, deadline_ns)
    else
        registry_mod.Registry.readPassword(allocator, ep.winmcp_password_file)) catch |err| {
        if (err == error.ReadTimeout) {
            log.warn("WinMCP password read timed out for {s}", .{ep.id});
            return error.CallCancelled;
        }
        log.warn("failed to read WinMCP password for {s}: {}", .{ ep.id, err });
        return error.AuthFailed;
    };
    if (pw.len == 0) {
        allocator.free(pw);
        log.warn("WinMCP password file for {s} is empty", .{ep.id});
        return error.AuthFailed;
    }
    return pw;
}

fn helperNotConfigured(allocator: std.mem.Allocator) !JsonValue {
    return errorTextContent(allocator, "Helper agent not configured for this endpoint. Set protocols.winmcp.port when a protocols object is present, or helper_port on a legacy endpoint, and run winmcp.exe on the target machine.");
}

fn helperNotAvailable(allocator: std.mem.Allocator) !JsonValue {
    return errorTextContent(allocator, "Helper agent not available. Ensure winmcp.exe is running on the target machine.");
}

/// True when a helper-call failure happened before the request was written
/// (connection or auth failure, or the helper is not configured for the
/// endpoint). Only these failures may fall back to an RFB input path: a
/// request that reached the agent with a lost or late reply must surface
/// instead of replaying the command through a second input path.
fn helperPreSendFailure(err: anyerror) bool {
    return switch (err) {
        error.ConnectionFailed,
        error.AuthFailed,
        error.FramebufferNotReady,
        error.AgentCommandUnsupported,
        error.AgentNativeUnsupported,
        error.AgentFeatureUnsupported,
        error.CursorComposeUnsupported,
        error.CapabilityProbeConnectionFailed,
        error.CapabilityProbeAuthFailed,
        error.CapabilityProbeAmbiguousSend,
        error.CapabilityProbeAmbiguousReply,
        error.CapabilityProbeResponseTooLarge,
        error.CapabilityProbeOutOfMemory,
        error.CapabilityProbeSoftTimeout,
        error.CapabilityProbeTimedOut,
        error.AgentCapabilitiesStale,
        => true,
        else => false,
    };
}

/// Outcome of trying the helper path for an input command.
const HelperInputOutcome = union(enum) {
    /// The agent confirmed the command (status ok).
    confirmed,
    /// The agent explicitly rejected it (status error); the reply text is owned.
    rejected: []u8,
    /// The request never reached the agent: falling back to RFB is safe.
    pre_send_failure,
    /// The request reached the agent but the outcome is unknown; the command
    /// must not be replayed through RFB.
    unknown: anyerror,
};

/// Send one input command to the helper agent. A delivered command with a
/// lost, late, malformed or nonconforming reply is reported as .unknown so
/// the caller surfaces it instead of replaying the input over RFB. Only an
/// explicit status=error with the exact "Unknown command: <command>" reply
/// means the agent did not implement/run the command, which is safe to treat
/// as a pre-send failure for fallback.
fn tryHelperInput(allocator: std.mem.Allocator, arguments: ?JsonValue, command: []const u8, params: []const u8) HelperInputOutcome {
    return tryHelperInputWithTimeout(allocator, arguments, command, params, 0);
}

fn tryHelperInputWithTimeout(allocator: std.mem.Allocator, arguments: ?JsonValue, command: []const u8, params: []const u8, timeout_secs: u32) HelperInputOutcome {
    return tryHelperInputWithDeadline(allocator, arguments, command, params, timeout_secs, 0);
}

fn tryHelperInputWithDeadline(allocator: std.mem.Allocator, arguments: ?JsonValue, command: []const u8, params: []const u8, timeout_secs: u32, deadline_ns: u64) HelperInputOutcome {
    const resp = callHelperWithDeadline(allocator, arguments, command, params, timeout_secs, deadline_ns) catch |err| {
        return if (helperPreSendFailure(err)) .pre_send_failure else .{ .unknown = err };
    };
    return classifyHelperInputReply(allocator, resp, command);
}

fn tryHelperPointerInputWithDeadline(allocator: std.mem.Allocator, arguments: ?JsonValue, pointer: PointerCommand, timeout_secs: u32, deadline_ns: u64) HelperInputOutcome {
    const resp = callHelperPointerWithDeadline(allocator, arguments, pointer, timeout_secs, deadline_ns) catch |err| {
        return if (helperPreSendFailure(err)) .pre_send_failure else .{ .unknown = err };
    };
    return classifyHelperInputReply(allocator, resp, pointerCommandName(pointer));
}

fn classifyHelperInputReply(allocator: std.mem.Allocator, resp: []u8, command: []const u8) HelperInputOutcome {
    switch (helperClassifyReply(allocator, resp, command)) {
        .ok => {
            allocator.free(resp);
            return .confirmed;
        },
        .unknown_command => {
            allocator.free(resp);
            return .pre_send_failure;
        },
        .rejected => return .{ .rejected = resp },
        .invalid => {
            allocator.free(resp);
            return .{ .unknown = error.InvalidHelperReply };
        },
    }
}

fn errorTextContent(allocator: std.mem.Allocator, text: []const u8) !JsonValue {
    var content_arr = std.json.Array.init(allocator);
    var item = std.json.ObjectMap.init(allocator);
    try item.put("type", JsonValue{ .string = "text" });
    try item.put("text", JsonValue{ .string = try allocator.dupe(u8, text) });
    try content_arr.append(JsonValue{ .object = item });
    var result = std.json.ObjectMap.init(allocator);
    try result.put("content", JsonValue{ .array = content_arr });
    try result.put("isError", JsonValue{ .bool = true });
    return JsonValue{ .object = result };
}

/// Wrap a raw helper JSON response as tool content. A structured
/// status:"error" reply sets isError so callers (including vnc_batch) can
/// classify failures without guessing from arbitrary success text.
fn helperResponseContent(allocator: std.mem.Allocator, response: []const u8) !JsonValue {
    if (std.json.parseFromSlice(std.json.Value, allocator, response, .{ .ignore_unknown_fields = true })) |parsed_const| {
        var parsed = parsed_const;
        defer parsed.deinit();
        if (parsed.value == .object) {
            if (parsed.value.object.get("status")) |status| {
                if (status == .string and std.mem.eql(u8, status.string, "error")) {
                    return errorTextContent(allocator, response);
                }
            }
        }
    } else |_| {}
    return textContent(allocator, response);
}

/// Map a helper-call failure to a user-facing result. An ambiguous failure
/// (the request was delivered, the reply was lost) gets its own message:
/// the command may have run, so a blind retry would run it twice.
fn helperErr(allocator: std.mem.Allocator, err: anyerror) !JsonValue {
    return switch (err) {
        error.AmbiguousSend, error.AmbiguousReply => errorTextContent(
            allocator,
            "ERROR: the request reached the agent but the reply was lost. The command may have run on the target; verify its effect before retrying.",
        ),
        error.ReadTimeout => errorTextContent(
            allocator,
            "ERROR: the request reached the agent but no reply arrived within the timeout. It may still be running on the target; verify its effect before retrying.",
        ),
        error.ResponseTooLarge => errorTextContent(
            allocator,
            "ERROR: the agent replied but the response exceeded the size limit and was discarded. The command may have run; verify its effect before retrying.",
        ),
        error.InvalidHelperReply => errorTextContent(
            allocator,
            "ERROR: the request reached the agent but its reply was malformed or nonconforming. The command may have run on the target; verify its effect before retrying. No fallback was attempted.",
        ),
        error.CallCancelled => errorTextContent(
            allocator,
            "ERROR: the call was cancelled (timed out) before the request could be sent. No action was taken on the target.",
        ),
        error.AuthFailed => errorTextContent(
            allocator,
            "ERROR: WinMCP authentication failed or its configured password file is unreadable, not absolute, or empty. Check protocols.winmcp.password_file (or the legacy password_file), the agent password, and retry. No request was sent.",
        ),
        error.AgentCommandUnsupported => errorTextContent(
            allocator,
            "ERROR: the WinMCP agent does not advertise this command in its capabilities response. Upgrade the agent or use an endpoint/protocol that supports it. No request was sent.",
        ),
        error.AgentNativeUnsupported, error.CursorComposeUnsupported => errorTextContent(
            allocator,
            "ERROR: the WinMCP agent does not advertise the required native capability (screenshot, cursor composition, or OCR) in its capabilities response. Upgrade the agent/native DLL or use an RFB-capable endpoint. No request was sent.",
        ),
        error.AgentFeatureUnsupported => errorTextContent(
            allocator,
            "ERROR: the WinMCP agent does not advertise the required protocol 2 feature in its capabilities response. Upgrade the agent or use an endpoint/protocol that supports it. No request was sent.",
        ),
        error.CapabilityProbeConnectionFailed => errorTextContent(
            allocator,
            "ERROR: the WinMCP capability probe could not connect, so the requested command was not sent.",
        ),
        error.CapabilityProbeAuthFailed => errorTextContent(
            allocator,
            "ERROR: WinMCP authentication failed during the capability probe, so the requested command was not sent. Check the configured password and retry.",
        ),
        error.CapabilityProbeAmbiguousSend => errorTextContent(
            allocator,
            "ERROR: the WinMCP capability probe request could not be completely written before the requested command was sent. The requested command was not sent; verify the agent and retry.",
        ),
        error.CapabilityProbeAmbiguousReply => errorTextContent(
            allocator,
            "ERROR: the WinMCP capability probe reply was lost or ambiguous before the requested command was sent. The requested command was not sent; verify the agent and retry.",
        ),
        error.CapabilityProbeResponseTooLarge => errorTextContent(
            allocator,
            "ERROR: the WinMCP capability probe reply exceeded the size limit before the requested command was sent. The requested command was not sent.",
        ),
        error.CapabilityProbeOutOfMemory => errorTextContent(
            allocator,
            "ERROR: the WinMCP capability probe failed while allocating memory before the requested command was sent. The requested command was not sent.",
        ),
        error.CapabilityProbeSoftTimeout, error.CapabilityProbeTimedOut => errorTextContent(
            allocator,
            "ERROR: the WinMCP capability probe did not complete before the requested command was sent. The requested command was not sent; retry after checking the agent.",
        ),
        error.CapabilitySnapshotStale => errorTextContent(
            allocator,
            "ERROR: the WinMCP connection generation changed during the composite read; this field is unavailable rather than mixing generations.",
        ),
        error.AgentCapabilitiesStale => errorTextContent(
            allocator,
            "ERROR: the WinMCP helper connection changed repeatedly during capability negotiation, so the requested command was not sent. Retry.",
        ),
        error.AgentVirtualDesktopLayoutUnavailable => errorTextContent(
            allocator,
            "ERROR: the WinMCP agent advertises virtual_desktop but screen_info did not return valid virtual_desktop bounds before pointer input was sent. No input was sent.",
        ),
        else => helperNotAvailable(allocator),
    };
}

fn toolCursorPosition(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const response = callHelper(allocator, arguments, "cursor_position", null) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

fn toolWindowList(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const response = callHelper(allocator, arguments, "window_list", null) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, injectScreenDims(allocator, arguments, response));
}

fn toolActiveWindow(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const response = callHelper(allocator, arguments, "active_window", null) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, injectScreenDims(allocator, arguments, response));
}

/// Inject screen dimensions into a helper JSON response's "data" object.
/// Transforms {"status":"ok","data":{...}} → {"status":"ok","data":{"screen":{"w":W,"h":H},...}}
fn injectScreenDims(allocator: std.mem.Allocator, arguments: ?JsonValue, response: []const u8) []const u8 {
    var sw: i64 = 0;
    var sh: i64 = 0;
    getScreenDims(allocator, arguments, &sw, &sh);
    if (sw <= 0 or sh <= 0) return response;

    // Find "data":{ and inject screen field after the opening brace
    const needle = "\"data\":{";
    const pos = std.mem.indexOf(u8, response, needle) orelse return response;
    const insert_at = pos + needle.len;

    const injection = std.fmt.allocPrint(allocator, "\"screen\":{{\"w\":{d},\"h\":{d}}},", .{ sw, sh }) catch return response;
    const result = std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ response[0..insert_at], injection, response[insert_at..] }) catch return response;
    return result;
}

fn toolSetActiveWindow(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;

    var parts: [3][]const u8 = undefined;
    var part_count: usize = 0;

    if (getString(args, "title")) |t| {
        const escaped = try helper.jsonEscape(allocator, t);
        defer allocator.free(escaped);
        const part = try std.fmt.allocPrint(allocator, "\"title\":\"{s}\"", .{escaped});
        parts[part_count] = part;
        part_count += 1;
    }
    if (getString(args, "class")) |c| {
        const escaped = try helper.jsonEscape(allocator, c);
        defer allocator.free(escaped);
        const part = try std.fmt.allocPrint(allocator, "\"class\":\"{s}\"", .{escaped});
        parts[part_count] = part;
        part_count += 1;
    }
    if (getInt(args, "pid")) |p| {
        const part = try std.fmt.allocPrint(allocator, "\"pid\":{d}", .{p});
        parts[part_count] = part;
        part_count += 1;
    }

    if (part_count == 0) return errorTextContent(allocator, "Provide at least one of: title, class, pid");

    // Join parts with commas
    var extra = try allocator.alloc(u8, 0);
    for (0..part_count) |i| {
        const old = extra;
        if (i == 0) {
            extra = try allocator.dupe(u8, parts[i]);
        } else {
            extra = try std.fmt.allocPrint(allocator, "{s},{s}", .{ old, parts[i] });
            allocator.free(old);
        }
        allocator.free(parts[i]);
    }
    defer allocator.free(extra);

    const response = callHelper(allocator, arguments, "set_active_window", extra) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        if (err == error.ReadTimeout) return errorTextContent(allocator, "No window found for the given criteria (helper timed out). The process may not have a visible top-level window.");
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

fn toolManageWindow(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;

    const action = getString(args, "action") orelse return error.InvalidArgument;

    var parts = std.ArrayList(u8){};
    defer parts.deinit(allocator);

    {
        const escaped = try helper.jsonEscape(allocator, action);
        defer allocator.free(escaped);
        const chunk = try std.fmt.allocPrint(allocator, "\"action\":\"{s}\"", .{escaped});
        defer allocator.free(chunk);
        try parts.appendSlice(allocator, chunk);
    }

    if (getString(args, "title")) |t| {
        try parts.append(allocator, ',');
        const escaped = try helper.jsonEscape(allocator, t);
        defer allocator.free(escaped);
        const chunk = try std.fmt.allocPrint(allocator, "\"title\":\"{s}\"", .{escaped});
        defer allocator.free(chunk);
        try parts.appendSlice(allocator, chunk);
    }
    if (getString(args, "class")) |c| {
        try parts.append(allocator, ',');
        const escaped = try helper.jsonEscape(allocator, c);
        defer allocator.free(escaped);
        const chunk = try std.fmt.allocPrint(allocator, "\"class\":\"{s}\"", .{escaped});
        defer allocator.free(chunk);
        try parts.appendSlice(allocator, chunk);
    }
    if (getInt(args, "pid")) |p| {
        const chunk = try std.fmt.allocPrint(allocator, ",\"pid\":{d}", .{p});
        defer allocator.free(chunk);
        try parts.appendSlice(allocator, chunk);
    }

    const extra = try allocator.dupe(u8, parts.items);
    defer allocator.free(extra);

    const response = callHelper(allocator, arguments, "manage_window", extra) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

fn validateWindowSelectorArgs(allocator: std.mem.Allocator, args: std.json.ObjectMap) !?JsonValue {
    var has_window_id = false;
    var has_other = false;
    const string_fields = [_][]const u8{ "window_id", "title", "class" };
    for (string_fields) |key| {
        if (args.get(key)) |value| {
            if (value != .string or value.string.len == 0) {
                const msg = try std.fmt.allocPrint(allocator, "Invalid '{s}' (expected non-empty string)", .{key});
                return try errorTextContent(allocator, msg);
            }
            if (std.mem.eql(u8, key, "window_id")) {
                has_window_id = true;
            } else {
                has_other = true;
            }
        }
    }
    if (args.get("pid")) |_| {
        const pid = getInt(args, "pid") orelse return try errorTextContent(allocator, "Invalid 'pid' (expected positive integer)");
        if (pid <= 0) return try errorTextContent(allocator, "Invalid 'pid' (expected positive integer)");
        has_other = true;
    }
    if (has_window_id and has_other) {
        return try errorTextContent(allocator, "Invalid 'window_id' (cannot combine with title/class/pid)");
    }
    if (!has_window_id and !has_other) {
        return try errorTextContent(allocator, "Provide window_id or at least one of: title, class, pid");
    }
    return null;
}

fn appendWindowSelectorFields(
    allocator: std.mem.Allocator,
    parts: *std.ArrayList(u8),
    args: std.json.ObjectMap,
    first: *bool,
) !usize {
    var count: usize = 0;
    const string_fields = [_][]const u8{ "window_id", "title", "class" };
    for (string_fields) |key| {
        if (getString(args, key)) |value| {
            if (!first.*) try parts.append(allocator, ',');
            first.* = false;
            const escaped = try helper.jsonEscape(allocator, value);
            defer allocator.free(escaped);
            const chunk = try std.fmt.allocPrint(allocator, "\"{s}\":\"{s}\"", .{ key, escaped });
            defer allocator.free(chunk);
            try parts.appendSlice(allocator, chunk);
            count += 1;
        }
    }
    if (getInt(args, "pid")) |pid| {
        if (!first.*) try parts.append(allocator, ',');
        first.* = false;
        const chunk = try std.fmt.allocPrint(allocator, "\"pid\":{d}", .{pid});
        defer allocator.free(chunk);
        try parts.appendSlice(allocator, chunk);
        count += 1;
    }
    return count;
}

fn appendIntField(
    allocator: std.mem.Allocator,
    parts: *std.ArrayList(u8),
    first: *bool,
    key: []const u8,
    value: i64,
) !void {
    if (!first.*) try parts.append(allocator, ',');
    first.* = false;
    const chunk = try std.fmt.allocPrint(allocator, "\"{s}\":{d}", .{ key, value });
    defer allocator.free(chunk);
    try parts.appendSlice(allocator, chunk);
}

fn toolMoveWindow(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return errorTextContent(allocator, "vnc_move_window arguments must be an object")) else return errorTextContent(allocator, "vnc_move_window requires an arguments object");
    if (try validateWindowSelectorArgs(allocator, args)) |err| return err;
    const x = getInt(args, "x") orelse return errorTextContent(allocator, "Missing or invalid 'x' (expected integer)");
    const y = getInt(args, "y") orelse return errorTextContent(allocator, "Missing or invalid 'y' (expected integer)");

    var parts = std.ArrayList(u8){};
    defer parts.deinit(allocator);
    var first = true;
    _ = try appendWindowSelectorFields(allocator, &parts, args, &first);
    try appendIntField(allocator, &parts, &first, "x", x);
    try appendIntField(allocator, &parts, &first, "y", y);

    const response = callHelper(allocator, arguments, "move_window", parts.items) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

fn toolResizeWindow(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return errorTextContent(allocator, "vnc_resize_window arguments must be an object")) else return errorTextContent(allocator, "vnc_resize_window requires an arguments object");
    if (try validateWindowSelectorArgs(allocator, args)) |err| return err;
    const w = getInt(args, "w") orelse return errorTextContent(allocator, "Missing or invalid 'w' (expected integer)");
    const h = getInt(args, "h") orelse return errorTextContent(allocator, "Missing or invalid 'h' (expected integer)");

    var parts = std.ArrayList(u8){};
    defer parts.deinit(allocator);
    var first = true;
    _ = try appendWindowSelectorFields(allocator, &parts, args, &first);
    try appendIntField(allocator, &parts, &first, "w", w);
    try appendIntField(allocator, &parts, &first, "h", h);

    const response = callHelper(allocator, arguments, "resize_window", parts.items) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

fn waitHelperDeadlineNs(
    now_ns: u64,
    shared_deadline_ns: u64,
    effective_timeout_ms: i64,
    probe_allowance_ns: u64,
) u64 {
    const wait_budget_ns = probe_allowance_ns +
        @as(u64, @intCast(effective_timeout_ms)) * std.time.ns_per_ms +
        3 * std.time.ns_per_s;
    const derived = now_ns +| wait_budget_ns;
    return @min(shared_deadline_ns, derived);
}

fn toolWaitForWindow(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return errorTextContent(allocator, "vnc_wait_for_window arguments must be an object")) else return errorTextContent(allocator, "vnc_wait_for_window requires an arguments object");
    if (try validateWindowSelectorArgs(allocator, args)) |err| return err;
    var timeout_ms: i64 = 10000;
    if (args.get("timeout_ms") != null) {
        const t = getInt(args, "timeout_ms") orelse return errorTextContent(allocator, "Invalid timeout_ms (expected 1 to 60000)");
        if (t < 1 or t > 60000) return errorTextContent(allocator, "Invalid timeout_ms (expected 1 to 60000)");
        timeout_ms = t;
    }

    const shared_deadline = blk: {
        var d: u64 = 0;
        if (tls_batch_deadline_ns != 0) d = tls_batch_deadline_ns;
        if (tls_cancel) |c| {
            if (c.deadline_ns != 0 and (d == 0 or c.deadline_ns < d)) d = c.deadline_ns;
        }
        if (d == 0) d = nowNs() + (@as(u64, @intCast(timeout_ms)) + 10) * std.time.ns_per_s;
        break :blk d;
    };
    if (callCancelled() or deadlineExpired(shared_deadline)) {
        return errorTextContent(allocator, "ERROR: window wait was not sent because the batch or tool deadline expired. No action was taken.");
    }
    const safety_ns: u64 = std.time.ns_per_s;
    const remaining_ns = deadlineRemainingNs(shared_deadline);
    if (remaining_ns <= safety_ns) {
        return errorTextContent(allocator, "ERROR: window wait was not sent because less than 1 second remains before the batch or tool deadline. No action was taken.");
    }
    const requested_ns = @as(u64, @intCast(timeout_ms)) * std.time.ns_per_ms;
    const available_ns = remaining_ns - safety_ns;
    const effective_timeout_ms: i64 = if (requested_ns <= available_ns)
        timeout_ms
    else
        @intCast(@max(@as(u64, 1), available_ns / std.time.ns_per_ms));

    var parts = std.ArrayList(u8){};
    defer parts.deinit(allocator);
    var first = true;
    _ = try appendWindowSelectorFields(allocator, &parts, args, &first);
    try appendIntField(allocator, &parts, &first, "timeout_ms", effective_timeout_ms);

    var probe_allowance_ns: u64 = 0;
    if (getEndpoint(arguments)) |ep| {
        var cache_hit = false;
        if (helper_connections) |h_pool| {
            if (h_pool.capabilities.getRetained(ep.id)) |entry| {
                entry.release();
                cache_hit = true;
            }
        }
        if (!cache_hit) probe_allowance_ns = 6 * std.time.ns_per_s;
    } else |_| {
        probe_allowance_ns = 6 * std.time.ns_per_s;
    }
    const timeout_secs: u32 = @intCast(@min(@as(i64, 75), @divTrunc(effective_timeout_ms + 999, 1000) + 3));
    const helper_deadline_ns = waitHelperDeadlineNs(nowNs(), shared_deadline, effective_timeout_ms, probe_allowance_ns);
    const response = callHelperWithDeadline(allocator, arguments, "wait_for_window", parts.items, timeout_secs, helper_deadline_ns) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        if (err == error.CallCancelled) return errorTextContent(allocator, "ERROR: window wait was cancelled or reached the batch/tool deadline before completion. No action was taken.");
        if (err == error.ReadTimeout) return errorTextContent(allocator, "ERROR: window wait timed out without an agent reply (the wait is read-only and did not change the desktop).");
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

fn toolHelperClipboardGet(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const response = callHelper(allocator, arguments, "clipboard_get", null) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

fn toolHelperClipboardSet(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;
    const text = getString(args, "text") orelse return error.InvalidArgument;

    const escaped = try helper.jsonEscape(allocator, text);
    defer allocator.free(escaped);

    const extra = try std.fmt.allocPrint(allocator, "\"text\":\"{s}\"", .{escaped});
    defer allocator.free(extra);

    const response = callHelper(allocator, arguments, "clipboard_set", extra) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

fn toolRunCommand(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;
    const cmd_str = getString(args, "cmd") orelse return error.InvalidArgument;

    // JSON-escape the command string
    const escaped_cmd = try helper.jsonEscape(allocator, cmd_str);
    defer allocator.free(escaped_cmd);

    // Extract timeout parameter (milliseconds). Default 30000ms.
    const timeout_ms: u32 = if (getInt(args, "timeout")) |t|
        @intCast(@max(1000, @min(t, 300000)))
    else
        30000;

    // Convert to seconds for SO_RCVTIMEO, add 5s margin for helper overhead
    const socket_timeout_secs: u32 = (timeout_ms / 1000) + 5;

    // Build extra params
    var extra: []u8 = undefined;
    if (getInt(args, "timeout")) |t| {
        extra = try std.fmt.allocPrint(allocator, "\"cmd\":\"{s}\",\"timeout\":{d}", .{ escaped_cmd, t });
    } else {
        extra = try std.fmt.allocPrint(allocator, "\"cmd\":\"{s}\"", .{escaped_cmd});
    }
    defer allocator.free(extra);

    const response = callHelperWithTimeout(allocator, arguments, "run_command", extra, socket_timeout_secs) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        if (err == error.ReadTimeout) {
            const msg = std.fmt.allocPrint(allocator, "Command timed out after {d}ms. The command may still be running on the remote machine.", .{timeout_ms}) catch
                return helperNotAvailable(allocator);
            return errorTextContent(allocator, msg);
        }
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

/// vnc_shell — script execution on the target. shell="powershell" (default)
/// runs in a persistent PowerShell session: state ($variables, Set-Location,
/// imported modules) survives across calls, PowerShell quoting is never
/// mangled by cmd.exe, and repeat calls skip the 1-2s pwsh startup.
/// shell="cmd" routes to the stateless run_command path instead.
///
/// Sessions are named ("session" param, default "default"): each name is an
/// independent PowerShell process, so concurrent agents/IDE windows never
/// block each other as long as they use different names. A busy session no
/// longer hangs the caller — the agent fails fast with a session_busy error
/// (holder + script preview) unless wait_ms grants a bounded queue.
fn toolShell(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;
    const script = getString(args, "script") orelse return error.InvalidArgument;

    const shell = getString(args, "shell") orelse "powershell";
    const is_powershell = std.mem.eql(u8, shell, "powershell");
    if (!is_powershell and !std.mem.eql(u8, shell, "cmd")) {
        return errorTextContent(allocator, "Invalid shell: use \"powershell\" (persistent session) or \"cmd\" (stateless run_command)");
    }

    const timeout_ms: u32 = if (getInt(args, "timeout_ms")) |t|
        @intCast(@max(1000, @min(t, 600000)))
    else
        60000;

    const session = getString(args, "session") orelse "default";
    if (session.len == 0 or session.len > 47) return error.InvalidArgument;

    const wait_ms: u32 = if (getInt(args, "wait_ms")) |w|
        @intCast(@max(0, @min(w, 600000)))
    else
        0;

    // Agent-side work is bounded by timeout_ms + queue wait; add margin for
    // the round trip. Long pwsh timeouts need a wide socket window.
    const socket_timeout_secs: u32 = ((timeout_ms + wait_ms) / 1000) + 15;

    const escaped = try helper.jsonEscape(allocator, script);
    defer allocator.free(escaped);

    const extra = if (is_powershell) blk: {
        const escaped_session = try helper.jsonEscape(allocator, session);
        defer allocator.free(escaped_session);
        break :blk try std.fmt.allocPrint(allocator, "\"script\":\"{s}\",\"timeout_ms\":{d},\"session\":\"{s}\",\"wait_ms\":{d}", .{ escaped, timeout_ms, escaped_session, wait_ms });
    } else try std.fmt.allocPrint(allocator, "\"cmd\":\"{s}\",\"timeout\":{d}", .{ escaped, timeout_ms });
    defer allocator.free(extra);

    const response = callHelperWithTimeout(allocator, arguments, if (is_powershell) "powershell_exec" else "run_command", extra, socket_timeout_secs) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        if (err == error.ReadTimeout) {
            const msg = std.fmt.allocPrint(allocator, "Shell call timed out after {d}ms at the transport level. The agent may be stuck on the script.", .{timeout_ms}) catch
                return helperNotAvailable(allocator);
            return errorTextContent(allocator, msg);
        }
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

/// vnc_shell_state — report every persistent PowerShell session the agent
/// owns: name, pid, uptime, exec_count, and for busy ones the holder
/// (client ip:port), held_ms, and a one-line preview of what it is running.
/// Never blocks behind a running script.
fn toolShellState(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const response = callHelperWithTimeout(allocator, arguments, "powershell_state", "{}", 15) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        if (err == error.ReadTimeout) return errorTextContent(allocator, "powershell_state timed out: agent not responding.");
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

/// vnc_browser_eval — evaluate JavaScript in the target's browser via the
/// agent's Marionette client (Phase 8 path; see doc/browser-control-decision.md).
/// context="content" (default) targets the current tab, context="chrome"
/// gives browser-privileged JS (Services, ChromeUtils). Requires the browser
/// running with its remote agent (Firefox/Bloom -marionette, port 2828).
fn toolBrowserEval(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;
    const script = getString(args, "script") orelse return error.InvalidArgument;

    const context = getString(args, "context") orelse "content";
    if (!std.mem.eql(u8, context, "content") and !std.mem.eql(u8, context, "chrome")) {
        return errorTextContent(allocator, "Invalid context: use \"content\" (current tab) or \"chrome\" (browser-privileged)");
    }

    const timeout_ms: u32 = if (getInt(args, "timeout_ms")) |t|
        @intCast(@max(1000, @min(t, 120000)))
    else
        30000;
    const socket_timeout_secs: u32 = (timeout_ms / 1000) + 15;

    const escaped = try helper.jsonEscape(allocator, script);
    defer allocator.free(escaped);

    const extra = try std.fmt.allocPrint(allocator, "\"script\":\"{s}\",\"context\":\"{s}\",\"timeout_ms\":{d}", .{ escaped, context, timeout_ms });
    defer allocator.free(extra);

    const response = callHelperWithTimeout(allocator, arguments, "browser_eval", extra, socket_timeout_secs) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

/// Clamped browser op timeout (ms), shared by all Marionette browser actions.
fn browserTimeoutMs(args: std.json.ObjectMap) u32 {
    return if (getInt(args, "timeout_ms")) |t|
        @intCast(@max(1000, @min(t, 120000)))
    else
        30000;
}

/// vnc_browser — Marionette action dispatcher. Read-only browser views are
/// resources; this tool carries navigate, click, type and reset actions.
fn toolBrowserAction(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;
    const action = getString(args, "action") orelse
        return errorTextContent(allocator, "ERROR: 'action' is required: navigate | click | type | reset");
    if (std.mem.eql(u8, action, "navigate")) return toolBrowserNavigate(allocator, arguments);
    if (std.mem.eql(u8, action, "click")) return toolBrowserElemOp(allocator, arguments, "browser_click");
    if (std.mem.eql(u8, action, "type")) return toolBrowserType(allocator, arguments);
    if (std.mem.eql(u8, action, "reset")) return toolBrowserSimple(allocator, arguments, "browser_reset");
    return errorTextContent(allocator, "ERROR: unknown action (use navigate | click | type | reset)");
}

/// Navigate the browser's current tab to a URL. Shared long-lived
/// Marionette session — establishes it on first use (response carries
/// session_established). Requires WinMCP >= 0.7.0 on the target.
fn toolBrowserNavigate(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;
    const url = getString(args, "url") orelse return error.InvalidArgument;

    const timeout_ms = browserTimeoutMs(args);
    const socket_timeout_secs: u32 = (timeout_ms / 1000) + 15;

    const escaped = try helper.jsonEscape(allocator, url);
    defer allocator.free(escaped);
    const extra = try std.fmt.allocPrint(allocator, "\"url\":\"{s}\",\"timeout_ms\":{d}", .{ escaped, timeout_ms });
    defer allocator.free(extra);

    const response = callHelperWithTimeout(allocator, arguments, "browser_navigate", extra, socket_timeout_secs) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

/// Find element(s) in the current page. Returns element handles that
/// round-trip into vnc_browser click/type actions and the element text or
/// screenshot resources. Handles die when the page navigates or the shared
/// session is re-established.
fn toolBrowserFind(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;
    const using = getString(args, "using") orelse "css";
    if (!std.mem.eql(u8, using, "css") and !std.mem.eql(u8, using, "xpath") and
        !std.mem.eql(u8, using, "id") and !std.mem.eql(u8, using, "tag"))
    {
        return errorTextContent(allocator, "Invalid using: use \"css\", \"xpath\", \"id\" or \"tag\"");
    }
    const value = getString(args, "value") orelse return error.InvalidArgument;
    const all: u1 = if (getBool(args, "all")) 1 else 0;

    const timeout_ms = browserTimeoutMs(args);
    const socket_timeout_secs: u32 = (timeout_ms / 1000) + 15;

    const escaped = try helper.jsonEscape(allocator, value);
    defer allocator.free(escaped);
    const extra = try std.fmt.allocPrint(allocator, "\"using\":\"{s}\",\"value\":\"{s}\",\"all\":{d},\"timeout_ms\":{d}", .{ using, escaped, all, timeout_ms });
    defer allocator.free(extra);

    const response = callHelperWithTimeout(allocator, arguments, "browser_find", extra, socket_timeout_secs) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

/// Click an element or read its text (agent browser_click / browser_text).
fn toolBrowserElemOp(allocator: std.mem.Allocator, arguments: ?JsonValue, command: []const u8) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;
    const element = getString(args, "element") orelse return error.InvalidArgument;

    const timeout_ms = browserTimeoutMs(args);
    const socket_timeout_secs: u32 = (timeout_ms / 1000) + 15;

    const escaped = try helper.jsonEscape(allocator, element);
    defer allocator.free(escaped);
    const extra = try std.fmt.allocPrint(allocator, "\"element\":\"{s}\",\"timeout_ms\":{d}", .{ escaped, timeout_ms });
    defer allocator.free(extra);

    const response = callHelperWithTimeout(allocator, arguments, command, extra, socket_timeout_secs) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

/// Type text into an element (focuses first). For special keys use
/// vnc_browser_eval (escape hatch) until a keys API lands.
fn toolBrowserType(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;
    const element = getString(args, "element") orelse return error.InvalidArgument;
    const text = getString(args, "text") orelse return error.InvalidArgument;

    const timeout_ms = browserTimeoutMs(args);
    const socket_timeout_secs: u32 = (timeout_ms / 1000) + 15;

    const esc_elem = try helper.jsonEscape(allocator, element);
    defer allocator.free(esc_elem);
    const esc_text = try helper.jsonEscape(allocator, text);
    defer allocator.free(esc_text);
    const extra = try std.fmt.allocPrint(allocator, "\"element\":\"{s}\",\"text\":\"{s}\",\"timeout_ms\":{d}", .{ esc_elem, esc_text, timeout_ms });
    defer allocator.free(extra);

    const response = callHelperWithTimeout(allocator, arguments, "browser_type", extra, socket_timeout_secs) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

/// Screenshot the browser viewport (no element) or one element. Returns
/// an image content item (PNG) plus text metadata.
fn toolBrowserScreenshot(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;

    const timeout_ms = browserTimeoutMs(args);
    const socket_timeout_secs: u32 = (timeout_ms / 1000) + 15;

    var extra: ?[]const u8 = null;
    if (getString(args, "element")) |element| {
        const escaped = try helper.jsonEscape(allocator, element);
        defer allocator.free(escaped);
        extra = try std.fmt.allocPrint(allocator, "\"element\":\"{s}\",\"timeout_ms\":{d}", .{ escaped, timeout_ms });
    } else {
        extra = try std.fmt.allocPrint(allocator, "\"timeout_ms\":{d}", .{timeout_ms});
    }
    defer if (extra) |e| allocator.free(e);

    const response = callHelperWithTimeout(allocator, arguments, "browser_screenshot", extra, socket_timeout_secs) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, response, .{ .ignore_unknown_fields = true }) catch {
        return errorTextContent(allocator, response);
    };
    defer parsed.deinit();

    const root = if (parsed.value == .object) parsed.value.object else return errorTextContent(allocator, response);
    const status = if (root.get("status")) |s| (if (s == .string) s.string else null) else null;
    if (status == null or !std.mem.eql(u8, status.?, "ok")) return errorTextContent(allocator, response);

    const data = if (root.get("data")) |d| (if (d == .object) d.object else null) else null;
    if (data == null) return errorTextContent(allocator, response);
    const b64_ref = if (data.?.get("png_b64")) |c| (if (c == .string) c.string else null) else null;
    if (b64_ref == null) return errorTextContent(allocator, response);

    // Copy out of the parse arena (freed by deferred parsed.deinit)
    const b64 = try allocator.dupe(u8, b64_ref.?);
    const is_elem = getBool(data.?, "element");
    const elapsed: i64 = if (data.?.get("elapsed_ms")) |e| (if (e == .integer) e.integer else -1) else -1;
    const established = getBool(data.?, "session_established");

    const meta = try std.fmt.allocPrint(allocator, "Browser {s} screenshot (PNG){s}shared session re-established by this call: {s}", .{
        if (is_elem) "element" else "viewport",
        if (elapsed >= 0) try std.fmt.allocPrint(allocator, ", {d} ms; ", .{elapsed}) else "; ",
        if (established) "yes — previously found element handles are now stale" else "no",
    });

    var content_arr = std.json.Array.init(allocator);

    var text_item = std.json.ObjectMap.init(allocator);
    try text_item.put("type", JsonValue{ .string = "text" });
    try text_item.put("text", JsonValue{ .string = meta });
    try content_arr.append(JsonValue{ .object = text_item });

    var img_item = std.json.ObjectMap.init(allocator);
    try img_item.put("type", JsonValue{ .string = "image" });
    try img_item.put("data", JsonValue{ .string = b64 });
    try img_item.put("mimeType", JsonValue{ .string = "image/png" });
    try content_arr.append(JsonValue{ .object = img_item });

    var result = std.json.ObjectMap.init(allocator);
    try result.put("content", JsonValue{ .array = content_arr });
    return JsonValue{ .object = result };
}

/// browser_reset / browser_state — no parameters beyond endpoint.
fn toolBrowserSimple(allocator: std.mem.Allocator, arguments: ?JsonValue, command: []const u8) !JsonValue {
    const response = callHelper(allocator, arguments, command, null) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

// --- Devtools protocol tools (agent rdp_* commands, WinMCP >= 0.9.0) ---

/// How one devtools tool call maps onto an agent rdp_* command: which MCP
/// arguments are forwarded unchanged, an optional fixed fragment, the
/// default per-request timeout, and how many sequential devtools requests
/// the command may make (sizes the transport and R6 deadlines).
const RdpPlan = struct {
    command: []const u8,
    keys: []const []const u8,
    fixed: ?[]const u8 = null,
    default_ms: i64 = 15000,
    requests: u32,
    required: ?[]const u8 = null,
};

const rdp_common_keys = [_][]const u8{ "port", "timeout_ms" };
const rdp_console_keys = rdp_common_keys ++ [_][]const u8{ "since", "limit", "level", "source", "text" };
const rdp_network_keys = rdp_common_keys ++ [_][]const u8{ "since", "limit", "url", "method", "failed" };
const rdp_detail_keys = rdp_common_keys ++ [_][]const u8{ "seq", "resource_id", "body", "body_max" };
const rdp_dom_keys = rdp_common_keys ++ [_][]const u8{ "selector", "all", "limit", "selectors", "html", "html_max" };
const rdp_eval_keys = rdp_common_keys ++ [_][]const u8{ "expression", "await" };
const rdp_select_keys = rdp_common_keys ++ [_][]const u8{"browser_id"};
const rdp_navigate_keys = rdp_common_keys ++ [_][]const u8{ "url", "wait" };
const rdp_reload_keys = rdp_common_keys ++ [_][]const u8{"bypass_cache"};
const rdp_profile_keys = rdp_common_keys ++ [_][]const u8{ "profile", "profile_path", "profiles_ini" };

const RdpPlanError = error{ NotDevtools, InvalidAction };

fn rdpPlan(name: []const u8, arguments: ?JsonValue) RdpPlanError!RdpPlan {
    const args: ?std.json.ObjectMap = if (arguments) |a| (if (a == .object) a.object else null) else null;
    if (std.mem.eql(u8, name, "vnc_browser_console"))
        return .{ .command = "rdp_console", .keys = &rdp_console_keys, .requests = 6 };
    if (std.mem.eql(u8, name, "vnc_browser_network")) {
        const detail = if (args) |o| (o.get("seq") != null or o.get("resource_id") != null) else false;
        if (detail) return .{ .command = "rdp_network_detail", .keys = &rdp_detail_keys, .requests = 30 };
        return .{ .command = "rdp_network", .keys = &rdp_network_keys, .requests = 6 };
    }
    if (std.mem.eql(u8, name, "vnc_browser_dom")) {
        // The agent issues one selector request per matched node when
        // selectors are on (getUniqueSelector + getXPath), so the budget
        // must scale with the node count, not a flat 12. A single query
        // matches at most one node; all=true up to the schema limit.
        var requests: u32 = 6;
        if (args) |o| {
            const limit: u32 = @intCast(@max(1, @min(getInt(o, "limit") orelse 20, 200)));
            const all = getBoolFlag(o, "all", false);
            const selectors = getBoolFlag(o, "selectors", true);
            const html = getBoolFlag(o, "html", false);
            if (all) requests += 1; // items fetch
            if (selectors) requests += if (all) 2 * limit else 2;
            if (html) {
                // outerHTML itself plus the longString slices: the agent
                // fetches at most 512 KiB per substring request, so an
                // html_max of 8 MiB can take 16 chunk requests on top of
                // the outerHTML call.
                const hmax: u32 = @intCast(@max(1024, @min(getInt(o, "html_max") orelse 65536, 8388608)));
                requests += 1 + (hmax + (512 * 1024) - 1) / (512 * 1024);
            }
        } else requests += 2; // no args: single query, selectors default on
        return .{ .command = "rdp_dom_query", .keys = &rdp_dom_keys, .requests = requests, .required = "selector" };
    }
    if (std.mem.eql(u8, name, "vnc_browser_devtools_eval"))
        return .{ .command = "rdp_eval", .keys = &rdp_eval_keys, .requests = 8, .required = "expression" };
    if (!std.mem.eql(u8, name, "vnc_browser_devtools")) return error.NotDevtools;

    const action = if (args) |o| (getString(o, "action") orelse "state") else "state";
    const eq = std.mem.eql;
    if (eq(u8, action, "state")) return .{ .command = "rdp_state", .keys = &rdp_common_keys, .requests = 6 };
    if (eq(u8, action, "tabs")) return .{ .command = "rdp_tabs", .keys = &rdp_common_keys, .requests = 3 };
    if (eq(u8, action, "select_tab")) return .{ .command = "rdp_select_tab", .keys = &rdp_select_keys, .requests = 8, .required = "browser_id" };
    if (eq(u8, action, "navigate")) return .{ .command = "rdp_navigate", .keys = &rdp_navigate_keys, .default_ms = 30000, .requests = 6, .required = "url" };
    if (eq(u8, action, "back")) return .{ .command = "rdp_navigate", .keys = &rdp_common_keys, .fixed = "\"history\":\"back\"", .default_ms = 30000, .requests = 6 };
    if (eq(u8, action, "forward")) return .{ .command = "rdp_navigate", .keys = &rdp_common_keys, .fixed = "\"history\":\"forward\"", .default_ms = 30000, .requests = 6 };
    if (eq(u8, action, "reload")) return .{ .command = "rdp_reload", .keys = &rdp_reload_keys, .requests = 6 };
    if (eq(u8, action, "clear")) return .{ .command = "rdp_clear", .keys = &rdp_common_keys, .requests = 1 };
    if (eq(u8, action, "disconnect")) return .{ .command = "rdp_disconnect", .keys = &rdp_common_keys, .requests = 1 };
    if (eq(u8, action, "enable_profile")) return .{ .command = "rdp_enable_profile", .keys = &rdp_profile_keys, .requests = 1 };
    return error.InvalidAction;
}

fn rdpSocketTimeoutSecs(plan: RdpPlan, arguments: ?JsonValue) u32 {
    const args: ?std.json.ObjectMap = if (arguments) |a| (if (a == .object) a.object else null) else null;
    const requested = if (args) |o| getInt(o, "timeout_ms") else null;
    const ms: u32 = @intCast(@max(1000, @min(requested orelse plan.default_ms, 120000)));
    return @min(ms / 1000 * plan.requests + 15, 900);
}

/// Transport timeout (s) for a devtools tool call, or null when `name` is
/// not a devtools tool. The server's R6 deadline is derived from it.
pub fn devtoolsTimeoutSecs(name: []const u8, arguments: ?JsonValue) ?u32 {
    const plan = rdpPlan(name, arguments) catch |err| return switch (err) {
        error.NotDevtools => null,
        error.InvalidAction => 15,
    };
    return rdpSocketTimeoutSecs(plan, arguments);
}

/// Forward a devtools tool call to its agent rdp_* command, copying the
/// planned MCP arguments unchanged.
fn toolDevtools(allocator: std.mem.Allocator, name: []const u8, arguments: ?JsonValue) !JsonValue {
    const plan = rdpPlan(name, arguments) catch
        return errorTextContent(allocator, "Invalid action: use state, tabs, select_tab, navigate, back, forward, reload, clear, disconnect or enable_profile");
    const args: ?std.json.ObjectMap = if (arguments) |a| (if (a == .object) a.object else null) else null;
    if (plan.required) |r| {
        if (args == null or args.?.get(r) == null) {
            const msg = try std.fmt.allocPrint(allocator, "{s}: missing required argument '{s}'", .{ plan.command, r });
            defer allocator.free(msg);
            return errorTextContent(allocator, msg);
        }
    }

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;
    var first = true;
    if (args) |o| {
        for (plan.keys) |k| {
            const v = o.get(k) orelse continue;
            if (!first) try w.writeByte(',');
            first = false;
            try w.print("{f}:{f}", .{ std.json.fmt(k, .{}), std.json.fmt(v, .{}) });
        }
    }
    if (plan.fixed) |f| {
        if (!first) try w.writeByte(',');
        first = false;
        try w.writeAll(f);
    }
    const extra: ?[]const u8 = if (first) null else aw.written();
    const socket_timeout_secs = rdpSocketTimeoutSecs(plan, arguments);

    const response = callHelperWithTimeout(allocator, arguments, plan.command, extra, socket_timeout_secs) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        if (err == error.ReadTimeout) {
            const msg = std.fmt.allocPrint(allocator, "{s}: no answer from the agent within {d}s.", .{ plan.command, socket_timeout_secs }) catch return helperNotAvailable(allocator);
            defer allocator.free(msg);
            return errorTextContent(allocator, msg);
        }
        if (err == error.ResponseTooLarge) {
            return errorTextContent(allocator, "Agent response exceeded 32 MB and was discarded; lower limit, body_max or html_max.");
        }
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

fn rfbScreenInfoJson(allocator: std.mem.Allocator, client: *rfb_client.Client) ![]u8 {
    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"status\":\"ok\",\"data\":{\"source\":\"rfb\",\"extended_desktop_size\":");
    try out.appendSlice(allocator, if (client.supportsExtendedDesktopSize()) "true" else "false");
    const head = try std.fmt.allocPrint(allocator, ",\"width\":{d},\"height\":{d},\"monitors\":[", .{ client.width, client.height });
    defer allocator.free(head);
    try out.appendSlice(allocator, head);
    const layout = client.screenLayout();
    if (layout.len == 0) {
        const item = try std.fmt.allocPrint(
            allocator,
            "{{\"id\":0,\"x\":0,\"y\":0,\"w\":{d},\"h\":{d},\"primary\":true,\"flags\":0}}",
            .{ client.width, client.height },
        );
        defer allocator.free(item);
        try out.appendSlice(allocator, item);
    } else {
        for (layout, 0..) |scr, idx| {
            if (idx > 0) try out.append(allocator, ',');
            const item = try std.fmt.allocPrint(
                allocator,
                "{{\"id\":{d},\"x\":{d},\"y\":{d},\"w\":{d},\"h\":{d},\"primary\":{s},\"flags\":{d}}}",
                .{
                    scr.id,
                    scr.x,
                    scr.y,
                    scr.width,
                    scr.height,
                    if (idx == 0) "true" else "false",
                    scr.flags,
                },
            );
            defer allocator.free(item);
            try out.appendSlice(allocator, item);
        }
    }
    try out.appendSlice(allocator, "]}}");
    return out.toOwnedSlice(allocator);
}

fn rfbScreenInfoTool(allocator: std.mem.Allocator, arguments: ?JsonValue, deadline: u64) !JsonValue {
    const fallback = acquireRfbFallback(arguments, deadline);
    const client = switch (fallback) {
        .client => |c| c,
        else => return rfbFallbackError(allocator, "screen_info was not retrieved", "No monitor layout was returned.", fallback),
    };
    client.syncFullFrame() catch |err| {
        const msg = try std.fmt.allocPrint(allocator, "ERROR: RFB screen_info failed ({s}). No monitor layout was returned.", .{@errorName(err)});
        defer allocator.free(msg);
        return errorTextContent(allocator, msg);
    };
    const body = try rfbScreenInfoJson(allocator, client);
    return textContent(allocator, body);
}

fn toolScreenInfo(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const response = callHelper(allocator, arguments, "screen_info", null) catch |err| {
        if (err == error.FramebufferNotReady) {
            const ep = getEndpoint(arguments) catch return helperNotConfigured(allocator);
            if (!ep.vncEnabled()) return helperNotConfigured(allocator);
            return rfbScreenInfoTool(allocator, arguments, toolDeadlineNs(multi_step_budget_ns));
        }
        const ep = getEndpoint(arguments) catch |get_err| return helperErr(allocator, get_err);
        if (ep.vncEnabled() and helperPreSendFailure(err)) {
            return rfbScreenInfoTool(allocator, arguments, toolDeadlineNs(multi_step_budget_ns));
        }
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

fn toolUploadFile(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;
    const local_path = getString(args, "local_path") orelse return error.InvalidArgument;
    const remote_path = getString(args, "remote_path") orelse return error.InvalidArgument;

    // Read local file
    const file = std.fs.openFileAbsolute(local_path, .{}) catch |err| {
        const msg = try std.fmt.allocPrint(allocator, "Failed to open local file: {s}: {}", .{ local_path, err });
        defer allocator.free(msg);
        return errorTextContent(allocator, msg);
    };
    defer file.close();

    const file_data = file.readToEndAlloc(allocator, 10 * 1024 * 1024) catch |err| {
        const msg = try std.fmt.allocPrint(allocator, "Failed to read local file: {}", .{err});
        defer allocator.free(msg);
        return errorTextContent(allocator, msg);
    };
    defer allocator.free(file_data);

    // Base64 encode
    const b64_encoder = std.base64.standard;
    const b64_len = b64_encoder.Encoder.calcSize(file_data.len);
    const b64_data = try allocator.alloc(u8, b64_len);
    defer allocator.free(b64_data);
    _ = b64_encoder.Encoder.encode(b64_data, file_data);

    // Escape remote_path for JSON
    const escaped_path = try helper.jsonEscape(allocator, remote_path);
    defer allocator.free(escaped_path);

    // Build extra params: "path":"<remote>","content":"<b64>"
    const extra = try std.fmt.allocPrint(allocator, "\"path\":\"{s}\",\"content\":\"{s}\"", .{ escaped_path, b64_data });
    defer allocator.free(extra);

    const response = callHelper(allocator, arguments, "file_upload", extra) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };

    // Don't trust "status":"ok" blindly — historically the agent silently
    // truncated large uploads and reported success (vnc-mcp-server#22).
    // Compare the agent's reported byte count against the actual file size.
    if (std.json.parseFromSlice(std.json.Value, allocator, response, .{ .ignore_unknown_fields = true })) |*parsed| {
        defer parsed.deinit();
        if (parsed.value == .object) {
            const root = parsed.value.object;
            const ok = if (root.get("status")) |s| (s == .string and std.mem.eql(u8, s.string, "ok")) else false;
            if (ok) {
                if (root.get("data")) |d| {
                    if (d == .object) {
                        if (d.object.get("bytes")) |b| {
                            const reported: i64 = switch (b) {
                                .integer => b.integer,
                                .float => @intFromFloat(b.float),
                                else => -1,
                            };
                            if (reported >= 0 and reported != @as(i64, @intCast(file_data.len))) {
                                const msg = try std.fmt.allocPrint(allocator, "ERROR: upload verification FAILED — agent wrote {d} bytes but the local file is {d} bytes. The remote file is corrupt. Response: {s}", .{ reported, file_data.len, response });
                                defer allocator.free(msg);
                                return errorTextContent(allocator, msg);
                            }
                        }
                    }
                }
            }
        }
    } else |_| {
        // Unparseable response from the agent — surface it, don't claim success.
        const msg = try std.fmt.allocPrint(allocator, "ERROR: agent returned an unparseable upload response (possible truncation). Response: {s}", .{response});
        defer allocator.free(msg);
        return errorTextContent(allocator, msg);
    }
    return helperResponseContent(allocator, response);
}

fn toolDownloadFile(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;
    const remote_path = getString(args, "remote_path") orelse return error.InvalidArgument;
    const local_path = getString(args, "local_path") orelse return error.InvalidArgument;

    // Escape remote_path for JSON
    const escaped_path = try helper.jsonEscape(allocator, remote_path);
    defer allocator.free(escaped_path);

    const extra = try std.fmt.allocPrint(allocator, "\"path\":\"{s}\"", .{escaped_path});
    defer allocator.free(extra);

    const response = callHelper(allocator, arguments, "file_download", extra) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };

    // Parse response to extract base64 content and save to local file
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, response, .{
        .ignore_unknown_fields = true,
    }) catch {
        return errorTextContent(allocator, response);
    };
    defer parsed.deinit();

    const root = if (parsed.value == .object) parsed.value.object else return errorTextContent(allocator, response);
    const status = if (root.get("status")) |s| (if (s == .string) s.string else null) else null;
    if (status == null or !std.mem.eql(u8, status.?, "ok")) {
        return errorTextContent(allocator, response);
    }

    const data = if (root.get("data")) |d| (if (d == .object) d.object else null) else null;
    if (data == null) return errorTextContent(allocator, response);

    const content_b64 = if (data.?.get("content")) |c| (if (c == .string) c.string else null) else null;
    if (content_b64 == null) return errorTextContent(allocator, response);

    // Decode base64
    const b64_decoder = std.base64.standard;
    const b64 = content_b64.?;
    const decoded_upper = b64_decoder.Decoder.calcSizeUpperBound(b64.len) catch {
        return errorTextContent(allocator, "Invalid base64 content from helper");
    };
    const decoded_buf = try allocator.alloc(u8, decoded_upper);
    defer allocator.free(decoded_buf);

    b64_decoder.Decoder.decode(decoded_buf, b64) catch {
        return errorTextContent(allocator, "Failed to decode base64 content from helper");
    };

    // Calculate exact decoded size from base64 padding (upper bound may be 1-2 bytes too large)
    var exact_len = (b64.len / 4) * 3;
    if (b64.len > 0 and b64[b64.len - 1] == '=') exact_len -= 1;
    if (b64.len > 1 and b64[b64.len - 2] == '=') exact_len -= 1;

    // Write to local file
    const out_file = std.fs.createFileAbsolute(local_path, .{}) catch |err| {
        const msg = try std.fmt.allocPrint(allocator, "Failed to create local file {s}: {}", .{ local_path, err });
        defer allocator.free(msg);
        return errorTextContent(allocator, msg);
    };
    defer out_file.close();
    out_file.writeAll(decoded_buf[0..exact_len]) catch |err| {
        const msg = try std.fmt.allocPrint(allocator, "Failed to write local file: {}", .{err});
        defer allocator.free(msg);
        return errorTextContent(allocator, msg);
    };

    const msg = try std.fmt.allocPrint(allocator, "Downloaded {d} bytes from {s} to {s}", .{ exact_len, remote_path, local_path });
    return textContent(allocator, msg);
}

fn toolListEndpoints(allocator: std.mem.Allocator) !JsonValue {
    const reg = global_registry orelse return errorTextContent(allocator, "No registry configured");
    const pool = connections orelse return errorTextContent(allocator, "No connection pool");

    // Build result string using allocPrint
    var text: []u8 = try allocator.dupe(u8, "Endpoints:\n");

    for (reg.endpoints) |ep| {
        const def = if (ep.default) " [default]" else "";
        const line = if (ep.vncEnabled()) blk: {
            const connected = pool.isConnected(ep.id);
            const status = if (connected) "connected" else "disconnected";
            break :blk try std.fmt.allocPrint(allocator, "  {s}: {s}:{d} ({s}){s}\n", .{ ep.id, ep.host, ep.port, status, def });
        } else blk: {
            const proto = if (ep.winmcpEnabled()) "winmcp" else "no protocols";
            break :blk try std.fmt.allocPrint(allocator, "  {s}: {s} ({s}, vnc disabled){s}\n", .{ ep.id, ep.host, proto, def });
        };
        const new_text = try std.fmt.allocPrint(allocator, "{s}{s}", .{ text, line });
        allocator.free(text);
        allocator.free(line);
        text = new_text;

        if (ep.description.len > 0) {
            const desc = try std.fmt.allocPrint(allocator, "    {s}\n", .{ep.description});
            const new_text2 = try std.fmt.allocPrint(allocator, "{s}{s}", .{ text, desc });
            allocator.free(text);
            allocator.free(desc);
            text = new_text2;
        }
    }

    return textContent(allocator, text);
}

fn toolClipboardGet(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    // Prefer current Unicode clipboard text from the agent; fall back to the
    // RFB ServerCutText cache when no agent is available/configured or an
    // older agent reports the exact Unknown command for clipboard_get.
    const helper_resp: ?[]u8 = callHelper(allocator, arguments, "clipboard_get", null) catch |err| blk: {
        if (!helperPreSendFailure(err)) return helperErr(allocator, err);
        break :blk null;
    };
    if (helper_resp) |response| {
        defer allocator.free(response);
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, response, .{
            .ignore_unknown_fields = true,
        }) catch return errorTextContent(allocator, "ERROR: agent returned an unparseable clipboard_get response");
        defer parsed.deinit();
        const root = if (parsed.value == .object) parsed.value.object else return errorTextContent(allocator, "ERROR: agent returned a non-object clipboard_get response");
        switch (helperClassifyParsedReply(root, "clipboard_get")) {
            .ok => {
                const data = if (root.get("data")) |d| (if (d == .object) d.object else null) else null;
                const text = if (data) |d| (if (d.get("text")) |t| (if (t == .string) t.string else null) else null) else null;
                if (text == null) return errorTextContent(allocator, "ERROR: agent clipboard_get response missing string data.text");
                // The parsed arena is freed on return; copy into the
                // result's allocator (the per-call arena in production).
                const owned = try allocator.dupe(u8, text.?);
                return textContent(allocator, owned);
            },
            .unknown_command => {},
            .rejected => {
                const msg = try std.fmt.allocPrint(allocator, "Helper rejected clipboard_get: {s}", .{response});
                defer allocator.free(msg);
                return errorTextContent(allocator, msg);
            },
            .invalid => return errorTextContent(allocator, "ERROR: agent returned an unusable clipboard_get response"),
        }
    }

    const fallback = acquireRfbFallback(arguments, toolDeadlineNs(multi_step_budget_ns));
    const client = switch (fallback) {
        .client => |c| c,
        else => {
            const reason = try rfbFallbackReason(allocator, fallback);
            defer allocator.free(reason);
            const msg = try std.fmt.allocPrint(allocator, "ERROR: clipboard_get is unavailable because {s}.", .{reason});
            defer allocator.free(msg);
            return errorTextContent(allocator, msg);
        },
    };

    // Flush pending server messages with multiple update cycles.
    // ServerCutText may arrive after a FramebufferUpdate response,
    // so we do two cycles with a delay to catch late clipboard messages.
    try client.requestUpdate(true);
    _ = try client.receiveUpdate();
    std.Thread.sleep(300 * std.time.ns_per_ms);
    try client.requestUpdate(true);
    _ = try client.receiveUpdate();

    if (client.getClipboard()) |text| {
        return textContent(allocator, try latin1ToUtf8(allocator, text));
    }

    return textContent(allocator, "(clipboard empty — no ServerCutText received yet)");
}

fn toolOcrRegion(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;

    const x = getInt(args, "x") orelse return error.InvalidArgument;
    const y = getInt(args, "y") orelse return error.InvalidArgument;
    const w = getInt(args, "w") orelse return error.InvalidArgument;
    const h = getInt(args, "h") orelse return error.InvalidArgument;

    // Build extra params JSON
    var extra: []u8 = undefined;
    if (getString(args, "lang")) |lang| {
        const escaped_lang = try helper.jsonEscape(allocator, lang);
        defer allocator.free(escaped_lang);
        extra = try std.fmt.allocPrint(allocator, "\"x\":{d},\"y\":{d},\"w\":{d},\"h\":{d},\"lang\":\"{s}\"", .{ x, y, w, h, escaped_lang });
    } else {
        extra = try std.fmt.allocPrint(allocator, "\"x\":{d},\"y\":{d},\"w\":{d},\"h\":{d}", .{ x, y, w, h });
    }
    defer allocator.free(extra);

    const response = callHelper(allocator, arguments, "ocr_region", extra) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

fn toolUiTree(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    var extra: []u8 = undefined;

    if (arguments) |args| {
        if (args == .object) {
            const depth = getInt(args.object, "depth") orelse 3;
            if (getInt(args.object, "pid")) |pid| {
                extra = try std.fmt.allocPrint(allocator, "\"depth\":{d},\"pid\":{d}", .{ depth, pid });
            } else {
                extra = try std.fmt.allocPrint(allocator, "\"depth\":{d}", .{depth});
            }
        } else {
            extra = try std.fmt.allocPrint(allocator, "\"depth\":3", .{});
        }
    } else {
        extra = try std.fmt.allocPrint(allocator, "\"depth\":3", .{});
    }
    defer allocator.free(extra);

    const response = callHelper(allocator, arguments, "ui_tree", extra) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

fn buildUiaExtra(allocator: std.mem.Allocator, args: std.json.ObjectMap) !?[]u8 {
    var parts = std.ArrayList(u8){};
    defer parts.deinit(allocator);

    if (args.get("name")) |v| {
        if (v == .string) {
            const escaped = try helper.jsonEscape(allocator, v.string);
            defer allocator.free(escaped);
            const chunk = try std.fmt.allocPrint(allocator, "\"name\":\"{s}\"", .{escaped});
            defer allocator.free(chunk);
            try parts.appendSlice(allocator, chunk);
        }
    }
    if (args.get("automation_id")) |v| {
        if (v == .string) {
            if (parts.items.len > 0) try parts.append(allocator, ',');
            const escaped = try helper.jsonEscape(allocator, v.string);
            defer allocator.free(escaped);
            const chunk = try std.fmt.allocPrint(allocator, "\"automation_id\":\"{s}\"", .{escaped});
            defer allocator.free(chunk);
            try parts.appendSlice(allocator, chunk);
        }
    }
    if (args.get("control_type")) |v| {
        if (v == .string) {
            if (parts.items.len > 0) try parts.append(allocator, ',');
            const escaped = try helper.jsonEscape(allocator, v.string);
            defer allocator.free(escaped);
            const chunk = try std.fmt.allocPrint(allocator, "\"control_type\":\"{s}\"", .{escaped});
            defer allocator.free(chunk);
            try parts.appendSlice(allocator, chunk);
        }
    }
    if (args.get("match")) |v| {
        if (v == .string) {
            if (parts.items.len > 0) try parts.append(allocator, ',');
            const escaped = try helper.jsonEscape(allocator, v.string);
            defer allocator.free(escaped);
            const chunk = try std.fmt.allocPrint(allocator, "\"match\":\"{s}\"", .{escaped});
            defer allocator.free(chunk);
            try parts.appendSlice(allocator, chunk);
        }
    }
    if (args.get("index")) |v| {
        if (v == .integer) {
            if (parts.items.len > 0) try parts.append(allocator, ',');
            const chunk = try std.fmt.allocPrint(allocator, "\"index\":{d}", .{v.integer});
            defer allocator.free(chunk);
            try parts.appendSlice(allocator, chunk);
        }
    }

    if (parts.items.len == 0) return null;
    return try parts.toOwnedSlice(allocator);
}

fn toolUiElementText(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;

    const name = getString(args, "name");
    const automation_id = getString(args, "automation_id");

    if (name == null and automation_id == null) return error.InvalidArgument;

    const extra = try buildUiaExtra(allocator, args);
    defer if (extra) |e| allocator.free(e);

    const response = callHelper(allocator, arguments, "ui_element_text", extra orelse "") catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

fn toolUiClickElement(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;

    const name = getString(args, "name");
    const automation_id = getString(args, "automation_id");

    if (name == null and automation_id == null) return error.InvalidArgument;

    const extra = try buildUiaExtra(allocator, args);
    defer if (extra) |e| allocator.free(e);

    const response = callHelper(allocator, arguments, "ui_click_element", extra orelse "") catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

fn toolRegistryRead(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;
    const key = getString(args, "key") orelse return error.InvalidArgument;

    const escaped_key = try helper.jsonEscape(allocator, key);
    defer allocator.free(escaped_key);

    var extra: []u8 = undefined;
    if (getString(args, "value")) |value_name| {
        const escaped_val = try helper.jsonEscape(allocator, value_name);
        defer allocator.free(escaped_val);
        extra = try std.fmt.allocPrint(allocator, "\"key\":\"{s}\",\"value\":\"{s}\"", .{ escaped_key, escaped_val });
    } else {
        extra = try std.fmt.allocPrint(allocator, "\"key\":\"{s}\"", .{escaped_key});
    }
    defer allocator.free(extra);

    const response = callHelper(allocator, arguments, "registry_read", extra) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

fn toolRegistryWrite(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;
    const key = getString(args, "key") orelse return error.InvalidArgument;

    const escaped_key = try helper.jsonEscape(allocator, key);
    defer allocator.free(escaped_key);

    var parts = std.ArrayList(u8){};
    defer parts.deinit(allocator);

    {
        const chunk = try std.fmt.allocPrint(allocator, "\"key\":\"{s}\"", .{escaped_key});
        defer allocator.free(chunk);
        try parts.appendSlice(allocator, chunk);
    }

    if (getString(args, "value")) |value_name| {
        const escaped = try helper.jsonEscape(allocator, value_name);
        defer allocator.free(escaped);
        const chunk = try std.fmt.allocPrint(allocator, ",\"value\":\"{s}\"", .{escaped});
        defer allocator.free(chunk);
        try parts.appendSlice(allocator, chunk);
    }
    if (getString(args, "type")) |reg_type| {
        const escaped = try helper.jsonEscape(allocator, reg_type);
        defer allocator.free(escaped);
        const chunk = try std.fmt.allocPrint(allocator, ",\"type\":\"{s}\"", .{escaped});
        defer allocator.free(chunk);
        try parts.appendSlice(allocator, chunk);
    }
    if (getString(args, "data")) |data| {
        const escaped = try helper.jsonEscape(allocator, data);
        defer allocator.free(escaped);
        const chunk = try std.fmt.allocPrint(allocator, ",\"data\":\"{s}\"", .{escaped});
        defer allocator.free(chunk);
        try parts.appendSlice(allocator, chunk);
    } else if (getInt(args, "data")) |data_int| {
        const chunk = try std.fmt.allocPrint(allocator, ",\"data\":{d}", .{data_int});
        defer allocator.free(chunk);
        try parts.appendSlice(allocator, chunk);
    }

    const extra = try allocator.dupe(u8, parts.items);
    defer allocator.free(extra);

    const response = callHelper(allocator, arguments, "registry_write", extra) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

fn toolRegistryList(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;
    const key = getString(args, "key") orelse return error.InvalidArgument;

    const escaped_key = try helper.jsonEscape(allocator, key);
    defer allocator.free(escaped_key);

    const extra = try std.fmt.allocPrint(allocator, "\"key\":\"{s}\"", .{escaped_key});
    defer allocator.free(extra);

    const response = callHelper(allocator, arguments, "registry_list", extra) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

fn toolListProcesses(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const response = callHelper(allocator, arguments, "process_list", null) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

fn toolKillProcess(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;

    var parts = std.ArrayList(u8){};
    defer parts.deinit(allocator);

    if (getInt(args, "pid")) |pid| {
        const chunk = try std.fmt.allocPrint(allocator, "\"pid\":{d}", .{pid});
        defer allocator.free(chunk);
        try parts.appendSlice(allocator, chunk);
    }
    if (getString(args, "name")) |n| {
        if (parts.items.len > 0) try parts.append(allocator, ',');
        const escaped = try helper.jsonEscape(allocator, n);
        defer allocator.free(escaped);
        const chunk = try std.fmt.allocPrint(allocator, "\"name\":\"{s}\"", .{escaped});
        defer allocator.free(chunk);
        try parts.appendSlice(allocator, chunk);
    }

    if (parts.items.len == 0) return errorTextContent(allocator, "Provide 'pid' or 'name' to kill");

    const extra = try allocator.dupe(u8, parts.items);
    defer allocator.free(extra);

    const response = callHelper(allocator, arguments, "process_kill", extra) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

fn toolListServices(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const response = callHelper(allocator, arguments, "service_list", null) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

fn toolServiceControl(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;
    const svc_name = getString(args, "name") orelse return error.InvalidArgument;
    const action = getString(args, "action") orelse return error.InvalidArgument;

    const escaped_name = try helper.jsonEscape(allocator, svc_name);
    defer allocator.free(escaped_name);
    const escaped_action = try helper.jsonEscape(allocator, action);
    defer allocator.free(escaped_action);

    const extra = try std.fmt.allocPrint(allocator, "\"name\":\"{s}\",\"action\":\"{s}\"", .{ escaped_name, escaped_action });
    defer allocator.free(extra);

    const response = callHelper(allocator, arguments, "service_control", extra) catch |err| {
        if (err == error.FramebufferNotReady) return helperNotConfigured(allocator);
        return helperErr(allocator, err);
    };
    return helperResponseContent(allocator, response);
}

// ===================================================================
// Coordinate calibration
// ===================================================================

fn getFloat(obj: std.json.ObjectMap, key: []const u8) ?f64 {
    if (obj.get(key)) |val| {
        return switch (val) {
            .integer => @floatFromInt(val.integer),
            .float => val.float,
            else => null,
        };
    }
    return null;
}

const ScreenDims = struct { w: u16, h: u16 };

const AgentVirtualDesktopBounds = struct {
    x: i64,
    y: i64,
    w: i64,
    h: i64,
};

const AgentScreenGeometry = struct {
    primary_w: i64,
    primary_h: i64,
    virtual_desktop: ?AgentVirtualDesktopBounds,
};

fn parseAgentVirtualDesktopBounds(data: std.json.ObjectMap) ?AgentVirtualDesktopBounds {
    const vd_val = data.get("virtual_desktop") orelse return null;
    if (vd_val != .object) return null;
    const vd = vd_val.object;
    const x = jsonIntField(vd, "x") orelse return null;
    const y = jsonIntField(vd, "y") orelse return null;
    const w = jsonIntField(vd, "w") orelse return null;
    const h = jsonIntField(vd, "h") orelse return null;
    if (w <= 0 or h <= 0 or w > 65535 or h > 65535) return null;
    if (x < -1_000_000 or x > 1_000_000 or y < -1_000_000 or y > 1_000_000) return null;
    return .{ .x = x, .y = y, .w = w, .h = h };
}

fn parseAgentScreenGeometry(allocator: std.mem.Allocator, response: []const u8) ?AgentScreenGeometry {
    const parsed = std.json.parseFromSlice(JsonValue, allocator, response, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const root = parsed.value.object;
    const status_val = root.get("status") orelse return null;
    if (status_val != .string or !std.mem.eql(u8, status_val.string, "ok")) return null;
    const data_val = root.get("data") orelse return null;
    if (data_val != .object) return null;
    const data = data_val.object;
    const monitors_val = data.get("monitors") orelse return null;
    if (monitors_val != .array or monitors_val.array.items.len == 0) return null;
    var chosen = monitors_val.array.items[0];
    for (monitors_val.array.items) |item| {
        if (item != .object) continue;
        if (item.object.get("primary")) |p| {
            if (p == .bool and p.bool) {
                chosen = item;
                break;
            }
        }
    }
    if (chosen != .object) return null;
    const w = jsonIntField(chosen.object, "w") orelse return null;
    const h = jsonIntField(chosen.object, "h") orelse return null;
    if (w <= 0 or h <= 0 or w > 65535 or h > 65535) return null;
    return .{
        .primary_w = w,
        .primary_h = h,
        .virtual_desktop = parseAgentVirtualDesktopBounds(data),
    };
}

const AgentPointerOrigin = struct {
    x: i64 = 0,
    y: i64 = 0,
};

fn agentScreenDims(
    allocator: std.mem.Allocator,
    arguments: ?JsonValue,
    deadline_ns: u64,
    prefer_virtual_desktop: bool,
) !ScreenDims {
    const timeout_secs: u32 = if (deadline_ns != 0)
        (helperTimeoutForDeadline(deadline_ns) orelse return error.CallCancelled)
    else
        0;
    const resp = try callHelperWithDeadline(allocator, arguments, "screen_info", null, timeout_secs, deadline_ns);
    defer allocator.free(resp);
    const geom = parseAgentScreenGeometry(allocator, resp) orelse return error.InvalidHelperReply;
    if (prefer_virtual_desktop) {
        const vd = geom.virtual_desktop orelse return error.InvalidHelperReply;
        return .{ .w = @intCast(vd.w), .h = @intCast(vd.h) };
    }
    return .{ .w = @intCast(geom.primary_w), .h = @intCast(geom.primary_h) };
}

/// Current framebuffer dimensions for the endpoint in these arguments.
/// Follow the same backend selection as captureFrame: when the agent
/// advertises binary_channel + native raw_frame, use screen_info virtual-desktop
/// union bounds when native virtual_desktop is advertised, otherwise its primary
/// monitor; fall back to RFB handshake dimensions when VNC is enabled, then
/// agent screen_info for agent-only endpoints.
fn currentDims(
    allocator: std.mem.Allocator,
    arguments: ?JsonValue,
    deadline_ns: u64,
) !ScreenDims {
    const ep = try getEndpoint(arguments);
    if (ep.winmcpEnabled()) {
        if (prepareAgentRawFrame(allocator, ep, deadline_ns, false)) |prep_value| {
            var prep = prep_value;
            defer prep.deinit(allocator);
            if (agentScreenDims(allocator, arguments, deadline_ns, prep.supports_virtual_desktop)) |dims| {
                return dims;
            } else |err| {
                if (!ep.vncEnabled()) return err;
            }
        } else |err| {
            if (err == error.CallCancelled) return error.CallCancelled;
        }
    }
    if (ep.vncEnabled()) {
        const backend = DesktopBackend.forEndpoint(ep, arguments);
        if (backend.rfbFallbackConfigured()) {
            if (backend.rfbDimensions()) |dims| {
                return dims;
            } else |err| {
                if (!ep.winmcpEnabled()) return err;
            }
        }
    }
    if (!ep.winmcpEnabled()) return error.AgentFeatureUnsupported;
    return agentScreenDims(allocator, arguments, deadline_ns, false);
}

const ResolvedCoords = struct { x: u16, y: u16, note: []const u8 };

/// Map tool-call coordinates into framebuffer pixels.
/// coordinate_space="framebuffer" (default): pass through, unchanged behavior.
/// coordinate_space="calibrated": apply the stored transform for
/// (client_id, endpoint, current resolution). Missing/generic-identity or a
/// resolution-mismatched record is a hard error text — never a wrong click.
fn resolveCoords(allocator: std.mem.Allocator, args: std.json.ObjectMap, arguments: ?JsonValue, x_in: i64, y_in: i64) !ResolvedCoords {
    const space = getString(args, "coordinate_space") orelse "framebuffer";
    if (std.mem.eql(u8, space, "framebuffer")) {
        return .{
            .x = @intCast(std.math.clamp(x_in, 0, 65535)),
            .y = @intCast(std.math.clamp(y_in, 0, 65535)),
            .note = "",
        };
    }
    if (!std.mem.eql(u8, space, "calibrated")) {
        return .{ .x = 0, .y = 0, .note = try allocator.dupe(u8, "ERROR: unknown coordinate_space (use \"framebuffer\" or \"calibrated\") — NO ACTION WAS TAKEN.") };
    }

    const cid_opt = try cal.clientId(allocator);
    const cid = cid_opt orelse {
        return .{ .x = 0, .y = 0, .note = try allocator.dupe(u8, "ERROR: coordinate_space=calibrated but your MCP client did not identify itself (no clientInfo.name in initialize). Calibration is per-agent identity — NO ACTION WAS TAKEN.") };
    };
    defer allocator.free(cid);
    if (!cal.isUsableClient(cid)) {
        const note = try std.fmt.allocPrint(allocator, "ERROR: coordinate_space=calibrated but client identity '{s}' is generic — calibrations must be keyed to a real agent identity. NO ACTION WAS TAKEN.", .{cid});
        return .{ .x = 0, .y = 0, .note = note };
    }

    const ep = try getEndpoint(arguments);
    const dims = try currentDims(allocator, arguments, nowNs() + 10 * std.time.ns_per_s);

    var store = try cal.load(allocator);
    defer store.deinit();

    const rec = store.find(cid, ep.id, dims.w, dims.h) orelse {
        if (store.findAnyForEndpoint(cid, ep.id)) |stale| {
            const note = try std.fmt.allocPrint(allocator, "ERROR: calibration for endpoint {s} is STALE — saved at {d}x{d}, current framebuffer is {d}x{d}. Run vnc_calibrate again. NO ACTION WAS TAKEN.", .{ ep.id, stale.width, stale.height, dims.w, dims.h });
            return .{ .x = 0, .y = 0, .note = note };
        }
        const note = try std.fmt.allocPrint(allocator, "ERROR: no calibration for ({s}, {s}, {d}x{d}). Clicks are inaccurate until calibrated — run vnc_calibrate (action=start) first. NO ACTION WAS TAKEN.", .{ cid, ep.id, dims.w, dims.h });
        return .{ .x = 0, .y = 0, .note = note };
    };

    const record = cal.Record{
        .client_id = rec.client_id,
        .client_name = rec.client_name,
        .client_version = rec.client_version,
        .endpoint_id = rec.endpoint_id,
        .width = rec.width,
        .height = rec.height,
        .x_a = rec.x_a,
        .x_b = rec.x_b,
        .y_a = rec.y_a,
        .y_b = rec.y_b,
        .rmse = rec.rmse,
        .rounds = rec.rounds,
        .created_at = rec.created_at,
        .updated_at = rec.updated_at,
    };
    const fb = record.toFb(@floatFromInt(x_in), @floatFromInt(y_in));
    const note = try std.fmt.allocPrint(allocator, "(input ({d},{d}) mapped to framebuffer ({d},{d}); calibration rmse {d:.1}px)", .{ x_in, y_in, fb.x, fb.y, rec.rmse });
    return .{ .x = fb.x, .y = fb.y, .note = note };
}

/// Combine a tool note (from resolveCoords or "") with the calibration status
/// line for the endpoint/resolution that applies to this response.
fn withCalibrationStatus(allocator: std.mem.Allocator, arguments: ?JsonValue, base_text: []const u8, width: u16, height: u16) []const u8 {
    const ep = getEndpoint(arguments) catch return base_text;
    const status = cal.statusLine(allocator, ep.id, width, height);
    defer if (!std.mem.eql(u8, status.ptr, base_text.ptr) or true) allocator.free(status);
    const merged = std.fmt.allocPrint(allocator, "{s}\n{s}", .{ base_text, status }) catch return base_text;
    return merged;
}

/// Per-client calibration clause appended to spatial tool descriptions.
/// Returns "" when no tailoring applies.
fn calibrationClause(allocator: std.mem.Allocator) ![]u8 {
    const cid_opt = try cal.clientId(allocator);
    const cid = cid_opt orelse
        return allocator.dupe(u8, "CALIBRATION: unavailable (client sent no clientInfo.name); use framebuffer pixels computed from the Resolution metadata.");
    defer allocator.free(cid);

    if (!cal.isUsableClient(cid)) {
        return std.fmt.allocPrint(allocator, "CALIBRATION: disabled — client identity '{s}' is too generic to key a saved calibration.", .{cid});
    }

    var store = cal.load(allocator) catch
        return allocator.dupe(u8, "CALIBRATION: state unknown (calibration.json unreadable); treat coordinates as framebuffer pixels.");
    defer store.deinit();

    if (store.findAnyForClient(cid)) |_| {
        return allocator.dupe(u8, "CALIBRATION: saved record(s) exist. Pass coordinate_space=\"calibrated\" with positions read directly from returned images. Honor the 'Calibration:' status line in each spatial tool response.");
    }
    return allocator.dupe(u8, "CALIBRATION: NOT CALIBRATED. Image-space estimates are inaccurate; run vnc_calibrate (once per client/endpoint/resolution) or compute framebuffer coordinates from the Resolution metadata.");
}

/// Append the calibration state clause to spatial tool descriptions.
/// Called by the server on every tools/list; mutates the parsed schema value.
pub fn tailorDescriptions(allocator: std.mem.Allocator, root: *std.json.Value) !void {
    const clause = calibrationClause(allocator) catch return;
    defer allocator.free(clause);
    if (clause.len == 0) return;

    if (root.* != .array) return;
    for (root.array.items) |*tv| {
        if (tv.* != .object) continue;
        const name_v = tv.object.get("name") orelse continue;
        if (name_v != .string) continue;
        if (!std.mem.startsWith(u8, name_v.string, "vnc_screenshot") and
            !std.mem.eql(u8, name_v.string, "vnc_probe") and
            !std.mem.eql(u8, name_v.string, "vnc_grid") and
            !std.mem.eql(u8, name_v.string, "vnc_click") and
            !std.mem.eql(u8, name_v.string, "vnc_drag") and
            !std.mem.eql(u8, name_v.string, "vnc_move_mouse") and
            !std.mem.eql(u8, name_v.string, "vnc_scroll")) continue;

        const desc_v = tv.object.get("description") orelse continue;
        if (desc_v != .string) continue;
        const merged = std.fmt.allocPrint(allocator, "{s}\n\n{s}", .{ desc_v.string, clause }) catch continue;
        try tv.object.put("description", .{ .string = merged });
    }
}

// ---- vnc_calibrate tool ----

const rmse_accept_px: f64 = 4.0;
const max_rounds: u32 = 5;

const CalMarker = struct {
    id: []u8,
    fb_x: u16,
    fb_y: u16,
    obs_x: ?f64 = null,
    obs_y: ?f64 = null,
};

const PendingCal = struct {
    endpoint_id: []u8,
    width: u16,
    height: u16,
    rounds: u32,
    markers: []CalMarker,
    solution: ?cal.Solution = null,
};

var pending_cal: ?PendingCal = null;

fn calResetPendingP() void {
    if (pending_cal) |*p| {
        global_allocator.free(p.endpoint_id);
        for (p.markers) |m| global_allocator.free(m.id);
        global_allocator.free(p.markers);
        if (p.solution) |*s| global_allocator.free(s.residuals);
        pending_cal = null;
    }
}

/// Serializes calibration actions: pending_cal is process-global state
/// (markers, solution, round count) shared across calls.
var cal_mutex = std.Thread.Mutex{};

/// Store a solved transform in pending_cal. pending_cal solely owns a
/// stored solution (incl. its residuals), so an overwrite must release the
/// previous one.
fn calStoreSolution(p: *PendingCal, sol: cal.Solution) void {
    if (p.solution) |*old| global_allocator.free(old.residuals);
    p.solution = sol;
}

/// Invalidate the stored solution: a refine round is in progress, so it no
/// longer represents the best fit for the accumulated samples and must not
/// stay committable while the new markers are being measured.
fn calInvalidateSolution(p: *PendingCal) void {
    if (p.solution) |*old| {
        global_allocator.free(old.residuals);
        p.solution = null;
    }
}

fn toolCalibrate(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    cal_mutex.lock();
    defer cal_mutex.unlock();
    const args = if (arguments) |a| (if (a == .object) a.object else return error.InvalidArgument) else return error.InvalidArgument;
    const action = getString(args, "action") orelse
        return textContent(allocator, "ERROR: 'action' is required: start | submit | commit | status | clear");

    if (std.mem.eql(u8, action, "start")) return calActionStart(allocator, arguments, args);
    if (std.mem.eql(u8, action, "submit")) return calActionSubmit(allocator, arguments, args);
    if (std.mem.eql(u8, action, "commit")) return calActionCommit(allocator, arguments);
    if (std.mem.eql(u8, action, "status")) return calActionStatus(allocator, arguments);
    if (std.mem.eql(u8, action, "clear")) return calActionClear(allocator, arguments);
    return textContent(allocator, "ERROR: unknown action (use start | submit | commit | status | clear)");
}

fn calActionStart(allocator: std.mem.Allocator, arguments: ?JsonValue, args: std.json.ObjectMap) !JsonValue {
    _ = args;
    const ep = try getEndpoint(arguments);
    const deadline = toolDeadlineNs(multi_step_budget_ns);
    const outcome = captureFrame(allocator, arguments, 0, false, deadline);
    var captured = switch (outcome) {
        .frame => |f| f,
        .rejected, .unsupported => return frameCaptureErrorJson(allocator, outcome),
        .unavailable => |err| return err,
    };
    defer captured.raw.deinit();
    const dims = try frameDims(&captured.raw);
    const width = dims.w;
    const height = dims.h;

    calResetPendingP();

    var markers = try global_allocator.alloc(CalMarker, 9);
    var labeled = try allocator.alloc(image.LabeledMarker, 9);
    defer allocator.free(labeled);
    var meta_lines = std.ArrayList(u8){};
    defer meta_lines.deinit(allocator);

    const fracs = [_]f64{ 0.125, 0.5, 0.875 };
    var n: usize = 0;
    for (fracs) |fy| {
        for (fracs) |fx| {
            const mx: u16 = @intFromFloat(@round(fx * @as(f64, @floatFromInt(width))));
            const my: u16 = @intFromFloat(@round(fy * @as(f64, @floatFromInt(height))));
            const id = try std.fmt.allocPrint(global_allocator, "M{d}", .{n + 1});
            markers[n] = .{ .id = id, .fb_x = mx, .fb_y = my };
            labeled[n] = .{ .label = id, .x = mx, .y = my };
            const line = try std.fmt.allocPrint(allocator, "{s}=({d},{d}) ", .{ id, mx, my });
            defer allocator.free(line);
            try meta_lines.appendSlice(allocator, line);
            n += 1;
        }
    }

    pending_cal = .{
        .endpoint_id = try global_allocator.dupe(u8, ep.id),
        .width = width,
        .height = height,
        .rounds = 1,
        .markers = markers,
    };

    // No cursor composite here: the pointer would pollute marker
    // measurement, which must see only the drawn markers.
    const jpeg = try image.encodeJpegWithLabeledMarkersRgb(allocator, captured.raw.rgb, width, height, 75, labeled);
    defer allocator.free(jpeg);

    const meta = try std.fmt.allocPrint(allocator, "Calibration round 1 — 9 numbered markers placed on endpoint {s} ({d}x{d} framebuffer).\nMarker framebuffer positions: {s}\nResolution: {d}x{d} pixels\n\nFor EACH numbered marker, report the position of its MAGENTA CENTER DOT as it appears to you in this displayed image (the image may be scaled/cropped on your side — use the coordinate system of this image exactly as you see it, fractional pixels are fine).\nThen call vnc_calibrate action=\"submit\" with: {{\"samples\":[{{\"id\":\"M1\",\"x\":12.5,\"y\":34}}, ...]}}.", .{ ep.id, width, height, meta_lines.items, width, height });
    return imageContentWithMeta(allocator, jpeg, meta);
}

fn calActionSubmit(allocator: std.mem.Allocator, arguments: ?JsonValue, args: std.json.ObjectMap) !JsonValue {
    if (pending_cal == null) {
        return textContent(allocator, "ERROR: no calibration round in progress — call action=\"start\" first.");
    }
    const p = &pending_cal.?;

    const ep = try getEndpoint(arguments);

    // Parse and merge samples (same id replaces; new ids must match round markers)
    const samples_v = args.get("samples");
    if (samples_v == null or samples_v.? != .array or samples_v.?.array.items.len == 0) {
        return textContent(allocator, "ERROR: 'samples' array required: [{\"id\":\"M1\",\"x\":12.5,\"y\":34}, ...]");
    }
    var referenced: usize = 0;
    for (samples_v.?.array.items) |sv| {
        if (sv != .object) continue;
        const id_s = getString(sv.object, "id") orelse continue;
        const ox = getFloat(sv.object, "x") orelse continue;
        const oy = getFloat(sv.object, "y") orelse continue;
        for (p.markers) |*m| {
            if (std.mem.eql(u8, m.id, id_s)) {
                m.obs_x = ox;
                m.obs_y = oy;
                referenced += 1;
                break;
            }
        }
    }
    if (referenced == 0) {
        return textContent(allocator, "ERROR: none of the sample ids match pending markers — check ids from the last start/refine image.");
    }
    // New observations are now part of the pending state, so any stored
    // solution is stale for them and must not stay committable. Invalidating
    // here (before the solve) also covers the paths that return before a new
    // solution is stored: a degenerate resubmit, too few samples, or a solve
    // error must leave the previous fit uncommittable rather than letting it
    // be committed against samples the last response rejected.
    calInvalidateSolution(p);

    // Collect observed markers
    var sample_list = std.ArrayList(cal.Sample){};
    defer sample_list.deinit(allocator);
    for (p.markers) |m| {
        if (m.obs_x) |ox| {
            if (m.obs_y) |oy| {
                try sample_list.append(allocator, .{ .id = m.id, .fb_x = @floatFromInt(m.fb_x), .fb_y = @floatFromInt(m.fb_y), .obs_x = ox, .obs_y = oy });
            }
        }
    }
    if (sample_list.items.len < 2) {
        const msg = try std.fmt.allocPrint(allocator, "ERROR: only {d} observed sample(s) — at least 2 needed. Measure more markers and submit again.", .{sample_list.items.len});
        return textContent(allocator, msg);
    }

    // The solution is stored in pending_cal and outlives this call's arena,
    // so its residuals must come from the long-lived allocator.
    const sol = (try cal.solve(global_allocator, sample_list.items)) orelse {
        return textContent(allocator, "ERROR: observations are degenerate (identical positions) — cannot solve a transform. Re-check the marker positions you reported.");
    };
    // This scope owns sol.residuals (from global_allocator) until they are
    // handed to pending_cal or freed here. A plain defer covers normal
    // returns too: errdefer would miss the catch path below that turns an
    // error into a text result.
    var sol_discharged = false;
    defer if (!sol_discharged) global_allocator.free(sol.residuals);

    if (sol.rmse > rmse_accept_px and p.rounds < max_rounds) {
        // The stored solution was already invalidated when these observations
        // were accepted, so it cannot be committed while the refine round is
        // being measured.
        // Place additional markers near the worst residual points (reads
        // sol.residuals — must run before the residuals are freed)
        const worst = worstResidualMarkers(p.markers, sample_list.items, sol, allocator) catch
            return textContent(allocator, "ERROR: internal error building refine round");
        defer allocator.free(worst);

        var new_markers = std.ArrayList(CalMarker){};
        var id_num: usize = p.markers.len;
        for (worst) |wm| {
            const offsets = [3][2]i32{ .{ 64, 48 }, .{ -64, 48 }, .{ 0, -80 } };
            for (offsets) |off| {
                const nx_i = std.math.clamp(@as(i32, wm.fb_x) + off[0], 8, @as(i32, p.width) - 8);
                const ny_i = std.math.clamp(@as(i32, wm.fb_y) + off[1], 8, @as(i32, p.height) - 8);
                // Skip if too close to an existing marker
                var dupe = false;
                for (p.markers) |m| {
                    const dx = @as(i32, m.fb_x) - nx_i;
                    const dy = @as(i32, m.fb_y) - ny_i;
                    if (dx * dx + dy * dy < 40 * 40) {
                        dupe = true;
                        break;
                    }
                }
                for (new_markers.items) |m| {
                    const dx = @as(i32, m.fb_x) - nx_i;
                    const dy = @as(i32, m.fb_y) - ny_i;
                    if (dx * dx + dy * dy < 40 * 40) {
                        dupe = true;
                        break;
                    }
                }
                if (dupe) continue;
                id_num += 1;
                const id = try std.fmt.allocPrint(global_allocator, "M{d}", .{id_num});
                try new_markers.append(global_allocator, .{ .id = id, .fb_x = @intCast(nx_i), .fb_y = @intCast(ny_i) });
            }
        }

        if (new_markers.items.len == 0) {
            // No space for refine markers — accept what we have but warn
            calStoreSolution(p, sol);
            sol_discharged = true;
            const msg = try std.fmt.allocPrint(allocator, "Fit rmse {d:.1}px exceeds the {d:.1}px target, but no room remains to place refine markers. Call action=\"commit\" to accept, or action=\"start\" to retry with fresh screenshots.", .{ sol.rmse, rmse_accept_px });
            return textContent(allocator, msg);
        }

        global_allocator.free(sol.residuals); // refine round re-solves next submit
        sol_discharged = true;

        // Merge markers into pending
        const merged_markers = try global_allocator.alloc(CalMarker, p.markers.len + new_markers.items.len);
        @memcpy(merged_markers[0..p.markers.len], p.markers);
        @memcpy(merged_markers[p.markers.len..], new_markers.items);
        global_allocator.free(p.markers);
        global_allocator.free(new_markers.items);
        p.markers = merged_markers;
        p.rounds += 1;

        var lbl = std.ArrayList(image.LabeledMarker){};
        defer lbl.deinit(allocator);
        var id_list = std.ArrayList(u8){};
        defer id_list.deinit(allocator);
        for (p.markers) |m| {
            if (m.obs_x == null) {
                try lbl.append(allocator, .{ .label = m.id, .x = m.fb_x, .y = m.fb_y });
                const seg = try std.fmt.allocPrint(allocator, "{s}=({d},{d}) ", .{ m.id, m.fb_x, m.fb_y });
                defer allocator.free(seg);
                try id_list.appendSlice(allocator, seg);
            }
        }

        const deadline = toolDeadlineNs(multi_step_budget_ns);
        const outcome = captureFrame(allocator, arguments, 0, false, deadline);
        var captured = switch (outcome) {
            .frame => |f| f,
            .rejected, .unsupported => return frameCaptureErrorJson(allocator, outcome),
            .unavailable => |err| return err,
        };
        defer captured.raw.deinit();
        const dims = try frameDims(&captured.raw);
        if (dims.w != p.width or dims.h != p.height) {
            return textContent(allocator, "ERROR: display resolution changed while calibration is in progress; call action=\"start\" to restart.");
        }
        // No cursor composite: markers only, see round-1 calibration.
        const jpeg = try image.encodeJpegWithLabeledMarkersRgb(allocator, captured.raw.rgb, dims.w, dims.h, 75, lbl.items);
        defer allocator.free(jpeg);

        const meta = try std.fmt.allocPrint(allocator, "Fit so far: rmse {d:.1}px over {d} samples — above the {d:.1}px target; refine round {d} placed {d} additional markers near the worst-fitting points.\nNew markers (framebuffer positions): {s}\nResolution: {d}x{d} pixels\n\nMeasure the NEW markers (ids listed) the same way — position of each magenta dot in this image as displayed to you — then call vnc_calibrate action=\"submit\" with those samples. Previously submitted samples are kept and remain part of the fit.", .{ sol.rmse, sample_list.items.len, rmse_accept_px, p.rounds, lbl.items.len, id_list.items, p.width, p.height });
        return imageContentWithMeta(allocator, jpeg, meta);
    }

    if (sol.rmse > rmse_accept_px) {
        // Max rounds exhausted — offer commit-or-restart
        calStoreSolution(p, sol);
        sol_discharged = true;
        const msg = try std.fmt.allocPrint(allocator, "Fit rmse {d:.1}px still above {d:.1}px after {d} rounds. The display scaling may be non-uniform (letterboxing or per-region scaling). Call action=\"commit\" to accept this fit, or action=\"start\" to retry. Consider capturing a vnc_grid image and verifying the IDE's rendering scale manually.", .{ sol.rmse, rmse_accept_px, p.rounds });
        return textContent(allocator, msg);
    }

    calStoreSolution(p, sol);
    sol_discharged = true;

    // Summarize fit + residuals
    var worst_i: usize = 0;
    for (sol.residuals, 0..) |r, i| {
        if (r > sol.residuals[worst_i]) worst_i = i;
    }
    const summary = try std.fmt.allocPrint(allocator, "Calibration fit OK: rmse {d:.1}px over {d} samples across {d} round(s).\nTransform: fb_x = {d:.4}·obs_x + {d:.1}; fb_y = {d:.4}·obs_y + {d:.1}\nWorst residual: {d:.1}px at marker {s}\n\nCall vnc_calibrate action=\"commit\" to save. After that, coordinate tools accept coordinate_space=\"calibrated\" with positions read directly from returned images.", .{ sol.rmse, sample_list.items.len, p.rounds, sol.x_a, sol.x_b, sol.y_a, sol.y_b, sol.residuals[worst_i], sample_list.items[worst_i].id });
    const msg = try std.fmt.allocPrint(allocator, "{s}\n{s}", .{ summary, cal.statusLine(allocator, ep.id, p.width, p.height) });
    allocator.free(summary);
    return textContent(allocator, msg);
}

fn worstResidualMarkers(markers: []CalMarker, samples: []cal.Sample, sol: cal.Solution, allocator: std.mem.Allocator) ![]CalMarker {
    _ = samples;
    // Index residuals parallel to samples order — residuals align with the
    // observed-subset order, so recompute the observed list to stay paired.
    var obs = try allocator.alloc(CalMarker, markers.len);
    var n: usize = 0;
    for (markers) |m| {
        if (m.obs_x != null) {
            obs[n] = m;
            n += 1;
        }
    }
    // Take up to 2 worst by residual (residuals[i] pairs with obs[i])
    var idx = try allocator.alloc(usize, n);
    defer allocator.free(idx);
    for (0..n) |i| idx[i] = i;
    std.mem.sort(usize, idx, sol.residuals, struct {
        fn lessThan(res: []f64, a: usize, b: usize) bool {
            return res[a] > res[b];
        }
    }.lessThan);

    var out = try allocator.alloc(CalMarker, @min(n, 2));
    const take = @min(n, 2);
    for (0..take) |i| {
        out[i] = obs[idx[i]];
    }
    return out;
}

fn calActionCommit(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    _ = arguments;
    const p = &(pending_cal orelse
        return textContent(allocator, "ERROR: nothing to commit — call action=\"start\", then submit samples."));
    const sol = p.solution orelse
        return textContent(allocator, "ERROR: no solved transform yet — submit samples first (action=\"submit\").");

    const cid_opt = try cal.clientId(allocator);
    const cid = cid_opt orelse
        return textContent(allocator, "ERROR: this client did not identify itself (no clientInfo.name) — calibrations are keyed per agent identity; cannot save.");
    defer allocator.free(cid);
    if (!cal.isUsableClient(cid)) {
        const msg = try std.fmt.allocPrint(allocator, "ERROR: client identity '{s}' is generic — refusing to save an unkeyed calibration that could be picked up by unrelated agents.", .{cid});
        return textContent(allocator, msg);
    }

    const id = try cal.calibrationId(allocator, cid, p.endpoint_id, p.width, p.height);
    defer allocator.free(id);

    const record = cal.Record{
        .client_id = cid,
        .client_name = cal.clientName(),
        .client_version = cal.clientVersion(),
        .endpoint_id = p.endpoint_id,
        .width = p.width,
        .height = p.height,
        .x_a = sol.x_a,
        .x_b = sol.x_b,
        .y_a = sol.y_a,
        .y_b = sol.y_b,
        .rmse = sol.rmse,
        .rounds = p.rounds,
        .created_at = 0,
        .updated_at = 0,
    };
    try cal.upsert(allocator, &record, id);

    const path = try cal.filePath(allocator);
    defer allocator.free(path);
    const msg = try std.fmt.allocPrint(allocator, "Calibration saved. id={s} endpoint={s} resolution={d}x{d} rmse={d:.1}px rounds={d}\nStored in {s}.\nUsage: pass coordinate_space=\"calibrated\" and coordinates taken directly from returned images. Valid until the target resolution changes or you re-run vnc_calibrate.", .{ id, p.endpoint_id, p.width, p.height, sol.rmse, p.rounds, path });
    // pending_cal solely owns the solution (incl. residuals); reset frees it once.
    calResetPendingP();
    return textContent(allocator, msg);
}

fn calActionStatus(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);

    const cid_opt = try cal.clientId(allocator);
    defer if (cid_opt) |c| allocator.free(c);

    if (cid_opt) |cid| {
        const usable = cal.isUsableClient(cid);
        const line = try std.fmt.allocPrint(allocator, "client_id: {s} (from clientInfo name '{s}' v{s}){s}\n", .{ cid, cal.clientName() orelse "?", cal.clientVersion() orelse "?", if (usable) "" else " — GENERIC, cannot save calibrations" });
        defer allocator.free(line);
        try out.appendSlice(allocator, line);
    } else {
        try out.appendSlice(allocator, "client_id: none (client did not send clientInfo.name)\n");
    }

    const ep = getEndpoint(arguments) catch {
        try out.appendSlice(allocator, "endpoint: (unresolvable)\n");
        return textContent(allocator, try out.toOwnedSlice(allocator));
    };
    const dims = currentDims(allocator, arguments, nowNs() + 10 * std.time.ns_per_s) catch {
        try out.appendSlice(allocator, "resolution: (endpoint unreachable)\n");
        return textContent(allocator, try out.toOwnedSlice(allocator));
    };
    const dl = try std.fmt.allocPrint(allocator, "endpoint: {s}  current resolution: {d}x{d}\n", .{ ep.id, dims.w, dims.h });
    defer allocator.free(dl);
    try out.appendSlice(allocator, dl);

    const cid = cid_opt orelse {
        try out.appendSlice(allocator, cal.statusLine(allocator, ep.id, dims.w, dims.h));
        return textContent(allocator, try out.toOwnedSlice(allocator));
    };

    var store = try cal.load(allocator);
    defer store.deinit();

    if (store.find(cid, ep.id, dims.w, dims.h)) |rec| {
        const id = try cal.calibrationId(allocator, cid, ep.id, dims.w, dims.h);
        defer allocator.free(id);
        const line = try std.fmt.allocPrint(allocator, "record: id={s} rmse={d:.2}px rounds={d}\n  transform: fb_x={d:.4}·obs_x+{d:.2}  fb_y={d:.4}·obs_y+{d:.2}\n  created={d} updated={d}\n", .{ id, rec.rmse, rec.rounds, rec.x_a, rec.x_b, rec.y_a, rec.y_b, rec.created_at, rec.updated_at });
        defer allocator.free(line);
        try out.appendSlice(allocator, line);
    } else if (store.findAnyForEndpoint(cid, ep.id)) |rec| {
        const line = try std.fmt.allocPrint(allocator, "record: STALE — saved for {d}x{d}, current is {d}x{d}. Re-run vnc_calibrate action=\"start\".\n", .{ rec.width, rec.height, dims.w, dims.h });
        defer allocator.free(line);
        try out.appendSlice(allocator, line);
    } else {
        try out.appendSlice(allocator, "record: none for this endpoint/resolution — run vnc_calibrate action=\"start\".\n");
    }

    try out.appendSlice(allocator, cal.statusLine(allocator, ep.id, dims.w, dims.h));
    return textContent(allocator, try out.toOwnedSlice(allocator));
}

fn calActionClear(allocator: std.mem.Allocator, arguments: ?JsonValue) !JsonValue {
    const cid_opt = try cal.clientId(allocator);
    const cid = cid_opt orelse
        return textContent(allocator, "ERROR: client did not identify itself — nothing can be attributed to you, nothing to clear.");
    defer allocator.free(cid);

    const ep = try getEndpoint(arguments);
    const dims = try currentDims(allocator, arguments, nowNs() + 10 * std.time.ns_per_s);
    const removed = try cal.remove(allocator, cid, ep.id, dims.w, dims.h);
    const msg = if (removed)
        try std.fmt.allocPrint(allocator, "Calibration cleared for ({s}, {s}, {d}x{d}).", .{ cid, ep.id, dims.w, dims.h })
    else
        try std.fmt.allocPrint(allocator, "No calibration record existed for ({s}, {s}, {d}x{d}).", .{ cid, ep.id, dims.w, dims.h });
    calResetPendingP();
    return textContent(allocator, msg);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn readExactStreamT(stream: std.net.Stream, buf: []u8) !void {
    var n: usize = 0;
    while (n < buf.len) {
        const k = try stream.read(buf[n..]);
        if (k == 0) return error.EndOfStream;
        n += k;
    }
}

/// Complete the RFB 3.8 handshake on an accepted connection (None auth).
/// Returns once ServerInit has been sent.
fn rfbHandshakeDimsT(s: std.net.Stream, width: u16, height: u16) !void {
    try s.writeAll("RFB 003.008\n");
    var ver: [12]u8 = undefined;
    try readExactStreamT(s, &ver);
    try s.writeAll(&[_]u8{ 1, 1 }); // one security type: None
    var chosen: [1]u8 = undefined;
    try readExactStreamT(s, &chosen);
    try s.writeAll(&[_]u8{ 0, 0, 0, 0 }); // security ok
    var client_init: [1]u8 = undefined;
    try readExactStreamT(s, &client_init);
    var init: [24]u8 = [_]u8{0} ** 24;
    std.mem.writeInt(u16, init[0..2], width, .big);
    std.mem.writeInt(u16, init[2..4], height, .big);
    @memcpy(init[4..20], &protocol_mod.PixelFormat.default_rgb888.encode());
    try s.writeAll(&init);
}

fn rfbHandshakeT(s: std.net.Stream) !void {
    return rfbHandshakeDimsT(s, 8, 8);
}

/// Drain client messages until the client disconnects.
fn rfbDrainT(s: std.net.Stream) void {
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = s.read(&buf) catch break;
        if (n == 0) break;
    }
}

fn rfbTestReadExact(s: std.net.Stream, buf: []u8) !void {
    var total: usize = 0;
    while (total < buf.len) {
        const n = try s.read(buf[total..]);
        if (n == 0) return error.EndOfStream;
        total += n;
    }
}

/// Minimal RFB peer for scroll write-failure regression: handshakes, waits
/// for the first complete wheel press+release, then resets the connection.
const RfbNotchDropFixture = struct {
    listener: std.net.Server,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    notches: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn init() !RfbNotchDropFixture {
        var addr = try std.net.Address.parseIp4("127.0.0.1", 0);
        return .{ .listener = try addr.listen(.{}) };
    }

    fn start(self: *RfbNotchDropFixture) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn close(self: *RfbNotchDropFixture) void {
        self.stop.store(true, .release);
        if (self.thread) |t| t.join();
        self.listener.deinit();
    }

    fn run(self: *RfbNotchDropFixture) void {
        var conn: ?std.net.Stream = null;
        while (!self.stop.load(.acquire)) {
            var pfd = [_]std.posix.pollfd{.{
                .fd = self.listener.stream.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const rc = std.posix.poll(&pfd, 20) catch break;
            if (rc == 0) continue;
            const accepted = self.listener.accept() catch break;
            conn = accepted.stream;
            break;
        }
        const s = conn orelse return;
        defer s.close();
        const tv = std.posix.timeval{ .sec = 5, .usec = 0 };
        std.posix.setsockopt(s.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
        rfbHandshakeT(s) catch return;

        var button_down = false;
        while (!self.stop.load(.acquire)) {
            var typ: [1]u8 = undefined;
            rfbTestReadExact(s, &typ) catch break;
            switch (typ[0]) {
                0 => {
                    var rest: [19]u8 = undefined;
                    rfbTestReadExact(s, &rest) catch break;
                },
                2 => {
                    var hdr: [3]u8 = undefined;
                    rfbTestReadExact(s, &hdr) catch break;
                    const count = std.mem.readInt(u16, hdr[1..3], .big);
                    var i: usize = 0;
                    while (i < count) : (i += 1) {
                        var enc: [4]u8 = undefined;
                        rfbTestReadExact(s, &enc) catch break;
                    }
                },
                5 => {
                    var rest: [5]u8 = undefined;
                    rfbTestReadExact(s, &rest) catch break;
                    const mask = rest[0];
                    if (!button_down and mask != 0) {
                        button_down = true;
                    } else if (button_down and mask == 0) {
                        _ = self.notches.fetchAdd(1, .release);
                        // Reset instead of graceful close so the next notch
                        // write fails immediately.
                        const Linger = extern struct { onoff: c_int, linger: c_int };
                        var l = Linger{ .onoff = 1, .linger = 0 };
                        std.posix.setsockopt(s.handle, std.posix.SOL.SOCKET, std.posix.SO.LINGER, std.mem.asBytes(&l)) catch {};
                        return;
                    }
                },
                else => break,
            }
        }
    }
};

/// RFB peer that records pointer button masks and can arm the call's
/// cancellation latch after the first complete click, for deterministic
/// double-click deadline/pacing regressions.
const RfbCallBlockHook = struct {
    var block_at: u32 = 0;
    var block_count: u32 = 0;
    var cancel_at: u32 = 0;
    var cancel_count: u32 = 0;
    var cancel: ?*CallCancel = null;
    var spawn_cancel: bool = false;
    var calls: u32 = 0;
    var entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
    var cancel_hits: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

    fn reset(at: u32, count: u32) void {
        block_at = at;
        block_count = count;
        cancel_at = 0;
        cancel_count = 0;
        cancel = null;
        spawn_cancel = false;
        calls = 0;
        entered.store(false, .release);
        cancel_hits.store(0, .release);
    }

    fn resetCancel(cancel_ptr: *CallCancel, at: u32, count: u32, block: u32, block_n: u32) void {
        block_at = block;
        block_count = block_n;
        cancel_at = at;
        cancel_count = count;
        cancel = cancel_ptr;
        spawn_cancel = false;
        calls = 0;
        entered.store(false, .release);
        cancel_hits.store(0, .release);
    }

    fn resetCancelThread(cancel_ptr: *CallCancel, at: u32, count: u32) void {
        resetCancel(cancel_ptr, at, count, 0, 0);
        spawn_cancel = true;
    }

    fn hook(fd: std.posix.fd_t, events: i16, deadline_ns: u64) io_deadline.WaitError!void {
        calls += 1;
        if (cancel) |c| {
            if (cancel_count > 0 and calls >= cancel_at and calls < cancel_at + cancel_count) {
                _ = cancel_hits.fetchAdd(1, .release);
                if (spawn_cancel) {
                    const t = std.Thread.spawn(.{}, struct {
                        fn run(cancel_ptr: *CallCancel) void {
                            cancel_ptr.shutdownAll();
                        }
                    }.run, .{c}) catch {
                        c.shutdownAll();
                        return;
                    };
                    t.join();
                } else {
                    c.shutdownAll();
                }
            }
        }
        if (block_count > 0 and calls >= block_at and calls < block_at + block_count) {
            entered.store(true, .release);
            while (monotonic.nowNs() < deadline_ns) std.Thread.sleep(1 * std.time.ns_per_ms);
            return;
        }
        const saved = io_deadline.test_wait_hook;
        io_deadline.test_wait_hook = null;
        defer io_deadline.test_wait_hook = saved;
        return io_deadline.waitReady(fd, events, deadline_ns);
    }
};

/// Test hook at the Client write-gate admission/submission boundary for the
/// V key down. The admitted call pauses after checks with the gate held and
/// starts a concurrent cancellation thread, proving the transition waits for
/// an already-admitted send; submission waits for that cancellation to
/// finish after the send releases the gate.
const RfbSendGateHook = struct {
    var cancel: ?*CallCancel = null;
    var thread: ?std.Thread = null;
    var entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
    var started: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
    var done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
    var blocked_while_admitted: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
    var submitted: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

    fn reset() void {
        if (thread) |t| {
            t.join();
            thread = null;
        }
        cancel = null;
        entered.store(false, .release);
        started.store(false, .release);
        done.store(false, .release);
        blocked_while_admitted.store(false, .release);
        submitted.store(false, .release);
    }

    fn arm(c: *CallCancel) void {
        reset();
        cancel = c;
    }

    fn cancelThread(c: *CallCancel, started_flag: *std.atomic.Value(bool), done_flag: *std.atomic.Value(bool)) void {
        started_flag.store(true, .release);
        c.shutdownAll();
        done_flag.store(true, .release);
    }

    fn hook(phase: rfb_client.TestSendPhase, data: []const u8) void {
        if (data.len != 8 or data[0] != 4 or data[1] != 1) return;
        if (std.mem.readInt(u32, data[4..8], .big) != 0x0076) return;
        switch (phase) {
            .admitted => {
                if (entered.swap(true, .acq_rel)) return;
                const c = cancel orelse return;
                thread = std.Thread.spawn(.{}, cancelThread, .{ c, &started, &done }) catch return;
                var waited: usize = 0;
                while (!started.load(.acquire) and waited < 500) : (waited += 1) {
                    std.Thread.sleep(1 * std.time.ns_per_ms);
                }
                std.Thread.sleep(5 * std.time.ns_per_ms);
                blocked_while_admitted.store(started.load(.acquire) and !done.load(.acquire), .release);
            },
            .submitted => {
                var waited: usize = 0;
                while (!done.load(.acquire) and waited < 1000) : (waited += 1) {
                    std.Thread.sleep(1 * std.time.ns_per_ms);
                }
                if (thread) |t| {
                    t.join();
                    thread = null;
                }
                submitted.store(done.load(.acquire), .release);
            },
        }
    }
};

const RfbReadyHook = struct {
    var arm: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
    var allowed: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
    var entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

    fn reset() void {
        arm.store(false, .release);
        allowed.store(0, .release);
        entered.store(false, .release);
    }

    fn hook(fd: std.posix.fd_t, events: i16, deadline_ns: u64) io_deadline.WaitError!void {
        if (arm.load(.acquire) and allowed.swap(0, .acq_rel) == 0) {
            entered.store(true, .release);
            while (monotonic.nowNs() < deadline_ns) std.Thread.sleep(1 * std.time.ns_per_ms);
            return;
        }
        const saved = io_deadline.test_wait_hook;
        io_deadline.test_wait_hook = null;
        defer io_deadline.test_wait_hook = saved;
        return io_deadline.waitReady(fd, events, deadline_ns);
    }
};

const RfbPointerRecordFixture = struct {
    listener: std.net.Server,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    cancel: ?*CallCancel = null,
    cancel_after_first_click: bool = false,
    arm_ready_hook_on_press: bool = false,
    masks: [16]u8 = [_]u8{0} ** 16,
    xs: [16]u16 = [_]u16{0} ** 16,
    ys: [16]u16 = [_]u16{0} ** 16,
    mask_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn init() !RfbPointerRecordFixture {
        var addr = try std.net.Address.parseIp4("127.0.0.1", 0);
        return .{ .listener = try addr.listen(.{}) };
    }

    fn start(self: *RfbPointerRecordFixture) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn close(self: *RfbPointerRecordFixture) void {
        self.stop.store(true, .release);
        if (self.thread) |t| t.join();
        self.listener.deinit();
    }

    fn run(self: *RfbPointerRecordFixture) void {
        var conn: ?std.net.Stream = null;
        while (!self.stop.load(.acquire)) {
            var pfd = [_]std.posix.pollfd{.{
                .fd = self.listener.stream.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const rc = std.posix.poll(&pfd, 20) catch break;
            if (rc == 0) continue;
            const accepted = self.listener.accept() catch break;
            conn = accepted.stream;
            break;
        }
        const s = conn orelse return;
        defer s.close();
        const tv = std.posix.timeval{ .sec = 5, .usec = 0 };
        std.posix.setsockopt(s.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
        rfbHandshakeT(s) catch return;

        var buf: [4096]u8 = undefined;
        var plen: usize = 0;
        var pressed = false;
        while (!self.stop.load(.acquire)) {
            while (plen > 0) {
                const typ = buf[0];
                const need: usize = switch (typ) {
                    0 => 20,
                    2 => blk: {
                        if (plen < 4) break;
                        const count = std.mem.readInt(u16, buf[2..4], .big);
                        break :blk 4 + @as(usize, count) * 4;
                    },
                    5 => 6,
                    else => 1,
                };
                if (plen < need) break;
                if (typ == 5) {
                    const mask = buf[1];
                    const px = std.mem.readInt(u16, buf[2..4], .big);
                    const py = std.mem.readInt(u16, buf[4..6], .big);
                    const idx = self.mask_count.load(.monotonic);
                    if (idx < self.masks.len) {
                        self.masks[idx] = mask;
                        self.xs[idx] = px;
                        self.ys[idx] = py;
                    }
                    _ = self.mask_count.fetchAdd(1, .release);
                    if (mask != 0) {
                        if (!pressed and self.arm_ready_hook_on_press) {
                            RfbReadyHook.allowed.store(1, .release);
                            RfbReadyHook.arm.store(true, .release);
                        }
                        pressed = true;
                    } else if (pressed) {
                        pressed = false;
                        if (self.cancel_after_first_click) {
                            if (self.cancel) |c| c.cancelled.store(true, .release);
                        }
                    }
                }
                const rest = plen - need;
                std.mem.copyForwards(u8, buf[0..rest], buf[need..plen]);
                plen = rest;
            }
            var pfd = [_]std.posix.pollfd{.{
                .fd = s.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const rc = std.posix.poll(&pfd, 20) catch break;
            if (rc == 0) continue;
            if (plen >= buf.len) break;
            const n = s.read(buf[plen..]) catch break;
            if (n == 0) break;
            plen += n;
        }
    }
};

fn rfbServerFullHandshakeDimsT(s: std.net.Stream, width: u16, height: u16) !void {
    try rfbHandshakeDimsT(s, width, height);
    var pf: [20]u8 = undefined;
    try rfbTestReadExact(s, &pf);
    if (pf[0] != 0) return error.UnexpectedMessage;
    var enc_hdr: [4]u8 = undefined;
    try rfbTestReadExact(s, &enc_hdr);
    if (enc_hdr[0] != 2) return error.UnexpectedMessage;
    const count = std.mem.readInt(u16, enc_hdr[2..4], .big);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        var enc: [4]u8 = undefined;
        try rfbTestReadExact(s, &enc);
    }
}

fn rfbServerFullHandshakeT(s: std.net.Stream) !void {
    return rfbServerFullHandshakeDimsT(s, 8, 8);
}

/// RFB peer accepting two sequential streams for pooled-retirement regression:
/// consumes handshake plus initial format/encoding messages, then captures
/// post-handshake bytes per connection until EOF.
const RfbTwoClipboardFixture = struct {
    listener: std.net.Server,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    closed: bool = false,
    accepted: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    progress: [2]std.atomic.Value(u32) = .{ std.atomic.Value(u32).init(0), std.atomic.Value(u32).init(0) },
    complete: [2]std.atomic.Value(bool) = .{ std.atomic.Value(bool).init(false), std.atomic.Value(bool).init(false) },
    eof: [2]std.atomic.Value(bool) = .{ std.atomic.Value(bool).init(false), std.atomic.Value(bool).init(false) },
    final_len: [2]std.atomic.Value(u32) = .{ std.atomic.Value(u32).init(0), std.atomic.Value(u32).init(0) },
    wire: [2][256]u8 = undefined,
    lens: [2]usize = [_]usize{0} ** 2,

    fn init() !RfbTwoClipboardFixture {
        var addr = try std.net.Address.parseIp4("127.0.0.1", 0);
        return .{ .listener = try addr.listen(.{}) };
    }

    fn start(self: *RfbTwoClipboardFixture) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn close(self: *RfbTwoClipboardFixture) void {
        if (self.closed) return;
        self.closed = true;
        self.stop.store(true, .release);
        if (self.thread) |t| t.join();
        self.thread = null;
        self.listener.deinit();
    }

    fn run(self: *RfbTwoClipboardFixture) void {
        var idx: usize = 0;
        while (idx < 2 and !self.stop.load(.acquire)) {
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
            _ = self.accepted.fetchAdd(1, .release);
            const tv = std.posix.timeval{ .sec = 2, .usec = 0 };
            std.posix.setsockopt(s.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
            rfbServerFullHandshakeT(s) catch {
                s.close();
                return;
            };
            var len: usize = 0;
            var saw_eof = false;
            while (!self.stop.load(.acquire) and len < self.wire[idx].len) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = s.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch break;
                if (rc == 0) continue;
                const n = s.read(self.wire[idx][len..]) catch break;
                if (n == 0) {
                    saw_eof = true;
                    break;
                }
                len += n;
                self.progress[idx].store(@intCast(len), .release);
            }
            self.lens[idx] = len;
            self.final_len[idx].store(@intCast(len), .release);
            self.eof[idx].store(saw_eof, .release);
            self.complete[idx].store(true, .release);
            s.close();
            idx += 1;
        }
    }
};

fn encodeCutTextMessage(dst: []u8, text: []const u8) usize {
    dst[0] = 3;
    dst[1] = 0;
    dst[2] = 0;
    dst[3] = 0;
    std.mem.writeInt(u32, dst[4..8], @intCast(text.len), .big);
    @memcpy(dst[8 .. 8 + text.len], text);
    return 8 + text.len;
}

/// RFB peer for resource clipboard fallback: completes handshake/setup,
/// waits for the client's FramebufferUpdateRequest, then either sends an
/// empty FramebufferUpdate followed immediately by ServerCutText in one TCP
/// write, or stays silent until the deadline.
pub const RfbClipboardResourceFixture = struct {
    pub const Mode = enum {
        queued_frame_then_cut,
        silent,
        eof_after_request,
        burst_two_cuts,
        over_limit_after_small,
    };

    listener: std.net.Server,
    mode: Mode,
    payload: []const u8 = "queued-after-frame",
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    closed: bool = false,
    request_seen: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    failure: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    active_mutex: std.Thread.Mutex = .{},
    active_stream: ?std.net.Stream = null,

    pub fn init(mode: Mode) !RfbClipboardResourceFixture {
        var addr = try std.net.Address.parseIp4("127.0.0.1", 0);
        return .{ .listener = try addr.listen(.{}), .mode = mode };
    }

    pub fn start(self: *RfbClipboardResourceFixture) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    pub fn close(self: *RfbClipboardResourceFixture) void {
        if (self.closed) return;
        self.closed = true;
        self.stop.store(true, .release);
        // Interrupt a blocked over-limit writer before joining; the writer
        // owns the close after it observes the shutdown.
        self.active_mutex.lock();
        if (self.active_stream) |s| std.posix.shutdown(s.handle, .both) catch {};
        self.active_mutex.unlock();
        if (self.thread) |t| t.join();
        self.thread = null;
        self.listener.deinit();
    }

    fn recordFailure(self: *RfbClipboardResourceFixture) void {
        if (!self.stop.load(.acquire)) self.failure.store(true, .release);
    }

    fn run(self: *RfbClipboardResourceFixture) void {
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
        self.active_mutex.lock();
        if (self.stop.load(.acquire)) {
            self.active_mutex.unlock();
            s.close();
            return;
        }
        self.active_stream = s;
        self.active_mutex.unlock();
        defer {
            self.active_mutex.lock();
            self.active_stream = null;
            self.active_mutex.unlock();
            s.close();
        }
        const tv = std.posix.timeval{ .sec = 2, .usec = 0 };
        std.posix.setsockopt(s.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
        const snd_tv = std.posix.timeval{ .sec = 1, .usec = 0 };
        std.posix.setsockopt(s.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&snd_tv)) catch {};
        rfbServerFullHandshakeT(s) catch {
            self.recordFailure();
            return;
        };
        var buf: [4096]u8 = undefined;
        var plen: usize = 0;
        var saw_request = false;
        while (!self.stop.load(.acquire) and !saw_request) {
            while (plen > 0) {
                const typ = buf[0];
                const need: usize = switch (typ) {
                    0 => 20,
                    2 => blk: {
                        if (plen < 4) break;
                        const count = std.mem.readInt(u16, buf[2..4], .big);
                        break :blk 4 + @as(usize, count) * 4;
                    },
                    3 => 10,
                    else => break,
                };
                if (plen < need) break;
                if (typ == 3) {
                    saw_request = true;
                    self.request_seen.store(true, .release);
                }
                const rest = plen - need;
                std.mem.copyForwards(u8, buf[0..rest], buf[need..plen]);
                plen = rest;
                if (saw_request) break;
            }
            if (saw_request) break;
            var pfd = [_]std.posix.pollfd{.{
                .fd = s.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const rc = std.posix.poll(&pfd, 20) catch break;
            if (rc == 0) continue;
            if (plen >= buf.len) break;
            const n = s.read(buf[plen..]) catch break;
            if (n == 0) break;
            plen += n;
        }
        if (self.mode == .queued_frame_then_cut and saw_request) {
            const text = self.payload;
            var msg: [256]u8 = undefined;
            const total = 12 + text.len;
            if (total > msg.len) {
                self.recordFailure();
                return;
            }
            @memset(msg[0..4], 0);
            msg[4] = 3;
            msg[5] = 0;
            msg[6] = 0;
            msg[7] = 0;
            std.mem.writeInt(u32, msg[8..12], @intCast(text.len), .big);
            @memcpy(msg[12..total], text);
            s.writeAll(msg[0..total]) catch self.recordFailure();
        }
        if (self.mode == .burst_two_cuts and saw_request) {
            var msg: [4 + 64]u8 = undefined;
            @memset(msg[0..4], 0);
            var off: usize = 4;
            off += encodeCutTextMessage(msg[off..], "old");
            off += encodeCutTextMessage(msg[off..], "new");
            s.writeAll(msg[0..off]) catch self.recordFailure();
        }
        if (self.mode == .over_limit_after_small and saw_request) {
            const small = "before large clipboard";
            const over_len: u32 = 4 * 1024 * 1024 + 1;
            var combined: [128]u8 = undefined;
            var off = encodeCutTextMessage(&combined, small);
            combined[off] = 3;
            combined[off + 1] = 0;
            combined[off + 2] = 0;
            combined[off + 3] = 0;
            var len_buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &len_buf, over_len, .big);
            @memcpy(combined[off + 4 .. off + 8], &len_buf);
            off += 8;
            // Queue the complete small observation and the next header in
            // one write so the following over-limit frame is pending as soon
            // as the small one is read.
            s.writeAll(combined[0..off]) catch {
                self.recordFailure();
                return;
            };
            var zeros: [65536]u8 = [_]u8{0} ** 65536;
            var remaining: usize = over_len;
            while (remaining > 0 and !self.stop.load(.acquire)) {
                const chunk = @min(remaining, zeros.len);
                s.writeAll(zeros[0..chunk]) catch {
                    self.recordFailure();
                    return;
                };
                remaining -= chunk;
            }
        }
        if (self.mode == .eof_after_request and saw_request) return;
        while (!self.stop.load(.acquire)) std.Thread.sleep(5 * std.time.ns_per_ms);
    }
};

fn waitRfbTwoFixtureDone(fixture: *RfbTwoClipboardFixture, idx: usize) !void {
    var waited: usize = 0;
    while (!fixture.complete[idx].load(.acquire) and waited < 500) : (waited += 1) {
        std.Thread.sleep(1 * std.time.ns_per_ms);
    }
    try std.testing.expect(fixture.complete[idx].load(.acquire));
}

/// Minimal RFB server: completes one handshake, then drains client
/// messages until the client disconnects.
fn fakeRfbThread(listener: std.net.Server) void {
    var lst = listener;
    const accepted = lst.accept() catch return;
    defer accepted.stream.close();
    rfbHandshakeT(accepted.stream) catch return;
    rfbDrainT(accepted.stream);
}

/// Fake RFB peer that completes the handshake for up to `count`
/// connections and retains the peer streams while the test uses its pool;
/// close() releases them. Used where a test opens more than one connection
/// to the same endpoint and the clients only perform the small
/// post-handshake writes (SetPixelFormat, SetEncodings) that fit the kernel
/// receive buffer unread. The accept loop polls the listener with a short
/// timeout (accept() does not time out on its own on FreeBSD), so the stop
/// flag is observed even while idle, and close() is bounded: it stops the
/// loop, waits for it to exit, then closes the listener. A test that fails
/// early tears the fixture down without hanging on a join.
const RfbHoldFixture = struct {
    listener: std.net.Server,
    count: usize,
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn init(count: usize) !RfbHoldFixture {
        var addr = try std.net.Address.parseIp4("127.0.0.1", 0);
        var listener = try addr.listen(.{});
        errdefer listener.deinit();
        var self = RfbHoldFixture{ .listener = listener, .count = count };
        errdefer self.stop.store(true, .release);
        // The thread is spawned by start() once the fixture sits at its
        // final home: the loop captures the fixture by pointer.
        return self;
    }

    fn start(self: *RfbHoldFixture) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *RfbHoldFixture) void {
        var peers: [16]std.net.Stream = undefined;
        var held: usize = 0;
        var n: usize = 0;
        while (n < self.count and !self.stop.load(.acquire)) {
            var pfd = [_]std.posix.pollfd{.{
                .fd = self.listener.stream.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const rc = std.posix.poll(&pfd, 20) catch break;
            if (rc == 0) continue; // idle timeout: re-check stop and retry
            const accepted = self.listener.accept() catch break;
            // Bound the handshake so a peer that connects and hangs cannot
            // wedge the loop past close()'s join deadline.
            const tv = std.posix.timeval{ .sec = 5, .usec = 0 };
            std.posix.setsockopt(accepted.stream.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
            rfbHandshakeT(accepted.stream) catch {
                accepted.stream.close();
                continue;
            };
            if (held < peers.len) {
                peers[held] = accepted.stream;
                held += 1;
            } else {
                accepted.stream.close();
            }
            n += 1;
        }
        // Hold the peers open until the test is done with its pool (close()
        // sets stop), then release them so the fixture leaves no
        // descriptors behind.
        while (!self.stop.load(.acquire)) {
            std.Thread.sleep(5 * std.time.ns_per_ms);
        }
        var i: usize = 0;
        while (i < held) : (i += 1) peers[i].close();
    }

    /// Stop the accept loop and join it. Call after the test's pool is torn
    /// down. The thread references the fixture (and the test's stack state),
    /// so it must be gone before close() returns; its stages are bounded
    /// (poll interval, the peer handshake's RCVTIMEO, the stop-responsive
    /// hold loop), so the join always completes. If the loop never started,
    /// just close the listener.
    fn close(self: *RfbHoldFixture) void {
        self.stop.store(true, .release);
        if (self.thread) |t| t.join();
        self.listener.deinit();
    }
};

/// Fake WinMCP helper that answers the capability probe with a valid legacy
/// response, then accepts one command request, writes a partial reply (no
/// newline) and hangs up: the command was delivered but its outcome is
/// unknown.
fn halfReplyHelperThread(listener: std.net.Server) void {
    var lst = listener;
    const accepted = lst.accept() catch return;
    defer accepted.stream.close();
    var buf: [512]u8 = undefined;
    var plen: usize = 0;
    var handled_probe = false;
    while (true) {
        const n = accepted.stream.read(buf[plen..]) catch return;
        if (n == 0) return;
        plen += n;
        if (std.mem.indexOfScalar(u8, buf[0..plen], '\n') == null) {
            if (plen >= buf.len) return;
            continue;
        }
        const req = buf[0..plen];
        if (!handled_probe and std.mem.indexOf(u8, req, "\"command\":\"capabilities\"") != null) {
            accepted.stream.writeAll("{\"status\":\"ok\",\"data\":{\"version\":\"0.9.0\",\"protocol\":1}}\n") catch return;
            handled_probe = true;
            plen = 0;
            continue;
        }
        accepted.stream.writeAll("{\"partial\":") catch return;
        // accepted closes here (defer): the client sees EOF before its newline.
        return;
    }
}

/// Fake WinMCP helper: replies status ok, except requests targeting
/// x=40 or x1=40, which are explicitly rejected on the same connection.
/// Accumulates newline-delimited requests so one request always yields
/// exactly one reply.
fn fakeHelperThread(listener: std.net.Server) void {
    var lst = listener;
    const accepted = lst.accept() catch return;
    defer accepted.stream.close();
    const s = accepted.stream;
    var buf: [8192]u8 = undefined;
    var plen: usize = 0;
    while (true) {
        const n = s.read(buf[plen..]) catch break;
        if (n == 0) break;
        var start: usize = 0;
        var i: usize = plen;
        plen += n;
        while (i < plen) : (i += 1) {
            if (buf[i] != '\n') continue;
            const req = buf[start..i];
            const rejected = std.mem.indexOf(u8, req, "\"x\":40") != null or
                std.mem.indexOf(u8, req, "\"x1\":40") != null;
            const resp = if (rejected)
                "{\"status\":\"error\",\"message\":\"test rejection\"}\n"
            else
                "{\"status\":\"ok\"}\n";
            s.writeAll(resp) catch return;
            start = i + 1;
        }
        if (start > 0) {
            std.mem.copyForwards(u8, buf[0 .. plen - start], buf[start..plen]);
            plen -= start;
        }
    }
}

/// Scripted WinMCP agent for raw frame backend tests: serves the JSON helper
/// protocol (capabilities, screen_info) and the protocol 2 binary channel on
/// one listener with a bounded thread per connection. Binary requests return
/// a deterministic RGB888 gradient frame or an explicit rejection.
const RawBackendAgent = struct {
    const Mode = enum { frame, reject };
    const max_conns = 8;
    const max_recorded = 16;
    const max_recorded_len = 256;
    const handshake_reply = "{\"status\":\"ok\",\"data\":{\"channel\":\"binary\",\"version\":1,\"header_size\":16,\"max_request_bytes\":65536,\"max_frame_bytes\":33554432,\"raw_format\":\"rgb888\"}}\n";

    listener: std.net.Server,
    capabilities: []const u8,
    screen_info_resp: []const u8 = "{\"status\":\"ok\",\"data\":{\"monitors\":[{\"x\":0,\"y\":0,\"w\":64,\"h\":48,\"primary\":true}],\"dpi\":96}}\n",
    mode: Mode = .frame,
    frame_w: u32 = 64,
    frame_h: u32 = 48,
    second_frame_w: ?u32 = null,
    second_frame_h: ?u32 = null,
    stream_reject: bool = false,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    connections: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    binary_handshakes: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    binary_requests: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    stream_start_requests: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    stream_get_requests: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    stream_stop_requests: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    capabilities_requests: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    screen_info_requests: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    screenshot_requests: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    req_mutex: std.Thread.Mutex = .{},
    requests: [max_recorded][max_recorded_len]u8 = undefined,
    request_lens: [max_recorded]usize = [_]usize{0} ** max_recorded,
    json_requests: [max_recorded][max_recorded_len]u8 = undefined,
    json_request_lens: [max_recorded]usize = [_]usize{0} ** max_recorded,
    json_request_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn start(self: *RawBackendAgent) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn close(self: *RawBackendAgent) void {
        self.stop.store(true, .release);
        if (self.thread) |t| t.join();
        self.listener.deinit();
    }

    fn recordBinaryRequest(self: *RawBackendAgent, payload: []const u8) void {
        const idx: usize = @intCast(self.binary_requests.fetchAdd(1, .acq_rel));
        self.req_mutex.lock();
        defer self.req_mutex.unlock();
        if (idx < max_recorded) {
            const n = @min(payload.len, max_recorded_len);
            @memcpy(self.requests[idx][0..n], payload[0..n]);
            self.request_lens[idx] = n;
        }
    }

    fn recordedRequest(self: *RawBackendAgent, idx: usize) []const u8 {
        self.req_mutex.lock();
        defer self.req_mutex.unlock();
        if (idx >= max_recorded or self.request_lens[idx] == 0) return "";
        return self.requests[idx][0..self.request_lens[idx]];
    }

    fn findRequest(self: *RawBackendAgent, needle: []const u8) ?[]const u8 {
        var i: usize = 0;
        while (i < self.binary_requests.load(.acquire) and i < max_recorded) : (i += 1) {
            const req = self.recordedRequest(i);
            if (std.mem.indexOf(u8, req, needle) != null) return req;
        }
        return null;
    }

    fn recordJsonRequest(self: *RawBackendAgent, line: []const u8) void {
        const idx: usize = @intCast(self.json_request_count.fetchAdd(1, .acq_rel));
        self.req_mutex.lock();
        defer self.req_mutex.unlock();
        if (idx < max_recorded) {
            const n = @min(line.len, max_recorded_len);
            @memcpy(self.json_requests[idx][0..n], line[0..n]);
            self.json_request_lens[idx] = n;
        }
    }

    fn findJsonRequest(self: *RawBackendAgent, needle: []const u8) ?[]const u8 {
        self.req_mutex.lock();
        defer self.req_mutex.unlock();
        var i: usize = 0;
        while (i < self.json_request_count.load(.acquire) and i < max_recorded) : (i += 1) {
            const req = self.json_requests[i][0..self.json_request_lens[i]];
            if (std.mem.indexOf(u8, req, needle) != null) return req;
        }
        return null;
    }

    fn run(self: *RawBackendAgent) void {
        var threads: [max_conns]?std.Thread = .{null} ** max_conns;
        var spawned: usize = 0;
        while (!self.stop.load(.acquire)) {
            var pfd = [_]std.posix.pollfd{.{
                .fd = self.listener.stream.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const rc = std.posix.poll(&pfd, 20) catch break;
            if (rc == 0) continue;
            const accepted = self.listener.accept() catch break;
            _ = self.connections.fetchAdd(1, .acq_rel);
            if (spawned < threads.len) {
                const t = std.Thread.spawn(.{}, handleConn, .{ self, accepted.stream }) catch {
                    accepted.stream.close();
                    continue;
                };
                threads[spawned] = t;
                spawned += 1;
            } else {
                accepted.stream.close();
            }
        }
        for (threads[0..spawned]) |t| {
            if (t) |th| th.join();
        }
    }

    fn handleJsonLine(self: *RawBackendAgent, stream: std.net.Stream, line: []const u8) !void {
        self.recordJsonRequest(line);
        const rid = testRequestId(line);
        var resp: []const u8 = "{\"status\":\"ok\"}\n";
        if (std.mem.indexOf(u8, line, "\"command\":\"capabilities\"") != null) {
            _ = self.capabilities_requests.fetchAdd(1, .acq_rel);
            resp = self.capabilities;
        } else if (std.mem.indexOf(u8, line, "\"command\":\"screen_info\"") != null) {
            _ = self.screen_info_requests.fetchAdd(1, .acq_rel);
            resp = self.screen_info_resp;
        } else if (std.mem.indexOf(u8, line, "\"command\":\"screenshot\"") != null) {
            _ = self.screenshot_requests.fetchAdd(1, .acq_rel);
            resp = "{\"status\":\"error\",\"message\":\"screenshot must not be used\"}\n";
        }
        if (rid > 0 and resp.len > 0 and resp[0] == '{') {
            var id_buf: [40]u8 = undefined;
            const prefix = try std.fmt.bufPrint(&id_buf, "{{\"id\":{d},", .{rid});
            try stream.writeAll(prefix);
            try stream.writeAll(resp[1..]);
        } else {
            try stream.writeAll(resp);
        }
    }

    fn sendBinaryJson(self: *RawBackendAgent, stream: std.net.Stream, id: u32, msg: []const u8) !void {
        _ = self;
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

    fn sendBinaryResponse(self: *RawBackendAgent, stream: std.net.Stream, id: u32, payload: []const u8) !void {
        if (std.mem.indexOf(u8, payload, "\"command\":\"stream_start\"") != null) {
            _ = self.stream_start_requests.fetchAdd(1, .acq_rel);
            if (self.stream_reject or self.mode == .reject) {
                try self.sendBinaryJson(stream, id, "{\"status\":\"error\",\"message\":\"stream rejected by test agent\"}");
                return;
            }
            var msg_buf: [256]u8 = undefined;
            const msg = try std.fmt.bufPrint(&msg_buf, "{{\"status\":\"ok\",\"data\":{{\"width\":{d},\"height\":{d},\"fps\":10,\"interval_ms\":100,\"sequence\":1}}}}", .{ self.frame_w, self.frame_h });
            try self.sendBinaryJson(stream, id, msg);
            return;
        }
        if (std.mem.indexOf(u8, payload, "\"command\":\"stream_get\"") != null) {
            const seq = self.stream_get_requests.fetchAdd(1, .acq_rel) + 2;
            const pixel_len = @as(usize, self.frame_w) * @as(usize, self.frame_h) * 3;
            var hdr: [16]u8 = undefined;
            @memcpy(hdr[0..4], "WBM1");
            hdr[4] = 4;
            hdr[5] = 0;
            hdr[6] = 0;
            hdr[7] = 0;
            std.mem.writeInt(u32, hdr[8..12], id, .little);
            std.mem.writeInt(u32, hdr[12..16], @intCast(24 + pixel_len), .little);
            try stream.writeAll(&hdr);
            var sh: [24]u8 = undefined;
            std.mem.writeInt(u32, sh[0..4], self.frame_w, .little);
            std.mem.writeInt(u32, sh[4..8], self.frame_h, .little);
            std.mem.writeInt(u32, sh[8..12], 0, .little);
            std.mem.writeInt(u32, sh[12..16], seq, .little);
            std.mem.writeInt(u64, sh[16..24], 1000 + seq, .little);
            try stream.writeAll(&sh);
            var chunk_buf: [2048]u8 = undefined;
            var sent: usize = 0;
            while (sent < pixel_len) {
                const chunk = @min(pixel_len - sent, chunk_buf.len);
                for (0..chunk) |i| {
                    const p = sent + i;
                    chunk_buf[i] = @intCast((p * 37 + 17) & 0xff);
                }
                try stream.writeAll(chunk_buf[0..chunk]);
                sent += chunk;
            }
            return;
        }
        if (std.mem.indexOf(u8, payload, "\"command\":\"stream_stop\"") != null) {
            _ = self.stream_stop_requests.fetchAdd(1, .acq_rel);
            try self.sendBinaryJson(stream, id, "{\"status\":\"ok\"}");
            return;
        }
        var hdr: [16]u8 = undefined;
        @memcpy(hdr[0..4], "WBM1");
        hdr[5] = 0;
        hdr[6] = 0;
        hdr[7] = 0;
        std.mem.writeInt(u32, hdr[8..12], id, .little);
        if (self.mode == .reject) {
            const msg = "{\"status\":\"error\",\"message\":\"raw capture rejected by test agent\"}";
            hdr[4] = 2;
            std.mem.writeInt(u32, hdr[12..16], @intCast(msg.len), .little);
            try stream.writeAll(&hdr);
            try stream.writeAll(msg);
            return;
        }
        const request_index = self.binary_requests.load(.acquire) -| 1;
        const use_w = if (request_index > 0) (self.second_frame_w orelse self.frame_w) else self.frame_w;
        const use_h = if (request_index > 0) (self.second_frame_h orelse self.frame_h) else self.frame_h;
        const pixel_len = @as(usize, use_w) * @as(usize, use_h) * 3;
        hdr[4] = 3;
        std.mem.writeInt(u32, hdr[12..16], @intCast(12 + pixel_len), .little);
        try stream.writeAll(&hdr);
        var raw_hdr: [12]u8 = undefined;
        std.mem.writeInt(u32, raw_hdr[0..4], use_w, .little);
        std.mem.writeInt(u32, raw_hdr[4..8], use_h, .little);
        std.mem.writeInt(u32, raw_hdr[8..12], 0, .little);
        try stream.writeAll(&raw_hdr);
        var chunk_buf: [2048]u8 = undefined;
        var sent: usize = 0;
        while (sent < pixel_len) {
            const chunk = @min(pixel_len - sent, chunk_buf.len);
            for (0..chunk) |i| {
                const p = sent + i;
                chunk_buf[i] = @intCast((p * 37 + 17) & 0xff);
            }
            try stream.writeAll(chunk_buf[0..chunk]);
            sent += chunk;
        }
    }

    fn handleConn(self: *RawBackendAgent, stream: std.net.Stream) void {
        defer stream.close();
        const tv = std.posix.timeval{ .sec = 2, .usec = 0 };
        std.posix.setsockopt(stream.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv)) catch {};
        var buf: [4096]u8 = undefined;
        var plen: usize = 0;
        var binary = false;
        while (!self.stop.load(.acquire)) {
            var pfd = [_]std.posix.pollfd{.{
                .fd = stream.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const rc = std.posix.poll(&pfd, 20) catch return;
            if (rc == 0) continue;
            if (plen >= buf.len) return;
            const n = stream.read(buf[plen..]) catch return;
            if (n == 0) return;
            plen += n;
            if (binary) {
                while (plen >= 16) {
                    if (!std.mem.eql(u8, buf[0..4], "WBM1") or buf[4] != 1) return;
                    const id = std.mem.readInt(u32, buf[8..12], .little);
                    const len: usize = @intCast(std.mem.readInt(u32, buf[12..16], .little));
                    if (len == 0 or len > 1024) return;
                    if (plen < 16 + len) break;
                    const payload = buf[16 .. 16 + len];
                    self.recordBinaryRequest(payload);
                    self.sendBinaryResponse(stream, id, payload) catch return;
                    const rest = plen - (16 + len);
                    std.mem.copyForwards(u8, buf[0..rest], buf[16 + len .. plen]);
                    plen = rest;
                }
                continue;
            }
            var line_start: usize = 0;
            var i: usize = 0;
            while (i < plen) : (i += 1) {
                if (buf[i] != '\n') continue;
                const line = buf[line_start..i];
                if (std.mem.indexOf(u8, line, "\"command\":\"binary_channel\"") != null) {
                    stream.writeAll(handshake_reply) catch return;
                    _ = self.binary_handshakes.fetchAdd(1, .acq_rel);
                    binary = true;
                    line_start = i + 1;
                    break;
                }
                self.handleJsonLine(stream, line) catch return;
                line_start = i + 1;
            }
            const rest = plen - line_start;
            if (rest > 0) std.mem.copyForwards(u8, buf[0..rest], buf[line_start..plen]);
            plen = rest;
        }
    }
};

/// Minimal RFB peer that answers every FramebufferUpdateRequest with a raw
/// 8x8 non-black FullFramebufferUpdate, enough for RFB fallback capture tests.
const RfbFrameFixture = struct {
    listener: std.net.Server,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    connections: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    full_requests: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    incremental_requests: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn init() !RfbFrameFixture {
        var addr = try std.net.Address.parseIp4("127.0.0.1", 0);
        return .{ .listener = try addr.listen(.{}) };
    }

    fn start(self: *RfbFrameFixture) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn close(self: *RfbFrameFixture) void {
        self.stop.store(true, .release);
        if (self.thread) |t| t.join();
        self.listener.deinit();
    }

    fn sendFrameUpdate(stream: std.net.Stream) !void {
        var msg: [4 + 12 + 8 * 8 * 4]u8 = undefined;
        msg[0] = 0;
        msg[1] = 0;
        std.mem.writeInt(u16, msg[2..4], 1, .big);
        std.mem.writeInt(u16, msg[4..6], 0, .big);
        std.mem.writeInt(u16, msg[6..8], 0, .big);
        std.mem.writeInt(u16, msg[8..10], 8, .big);
        std.mem.writeInt(u16, msg[10..12], 8, .big);
        std.mem.writeInt(i32, msg[12..16], 0, .big); // Raw encoding
        var off: usize = 16;
        while (off < msg.len) : (off += 4) {
            msg[off] = 0x40;
            msg[off + 1] = 0x80;
            msg[off + 2] = 0xc0;
            msg[off + 3] = 0;
        }
        try stream.writeAll(&msg);
    }

    fn run(self: *RfbFrameFixture) void {
        var conn: ?std.net.Stream = null;
        while (!self.stop.load(.acquire) and conn == null) {
            var pfd = [_]std.posix.pollfd{.{
                .fd = self.listener.stream.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const rc = std.posix.poll(&pfd, 20) catch return;
            if (rc == 0) continue;
            const accepted = self.listener.accept() catch return;
            conn = accepted.stream;
        }
        const s = conn orelse return;
        defer s.close();
        _ = self.connections.fetchAdd(1, .acq_rel);
        const tv = std.posix.timeval{ .sec = 2, .usec = 0 };
        std.posix.setsockopt(s.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
        std.posix.setsockopt(s.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv)) catch {};
        rfbServerFullHandshakeT(s) catch return;
        var buf: [4096]u8 = undefined;
        var plen: usize = 0;
        while (!self.stop.load(.acquire)) {
            while (plen > 0) {
                const typ = buf[0];
                var need: usize = 1;
                switch (typ) {
                    0 => need = 20,
                    2 => {
                        if (plen < 4) break;
                        need = 4 + @as(usize, std.mem.readInt(u16, buf[2..4], .big)) * 4;
                    },
                    3 => need = 10,
                    4 => need = 8,
                    5 => need = 6,
                    6 => {
                        if (plen < 8) break;
                        need = 8 + @as(usize, std.mem.readInt(u32, buf[4..8], .big));
                    },
                    else => return,
                }
                if (plen < need) break;
                if (typ == 3) {
                    if (buf[1] == 0) {
                        _ = self.full_requests.fetchAdd(1, .acq_rel);
                    } else {
                        _ = self.incremental_requests.fetchAdd(1, .acq_rel);
                    }
                    sendFrameUpdate(s) catch return;
                }
                const rest = plen - need;
                std.mem.copyForwards(u8, buf[0..rest], buf[need..plen]);
                plen = rest;
            }
            var pfd = [_]std.posix.pollfd{.{
                .fd = s.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const rc = std.posix.poll(&pfd, 20) catch return;
            if (rc == 0) continue;
            if (plen >= buf.len) return;
            const n = s.read(buf[plen..]) catch return;
            if (n == 0) return;
            plen += n;
        }
    }
};

/// RFB server that starts at 4x2, answers each non-incremental request with
/// an ExtendedDesktopSize layout-only update (growing to 8x4 with two 4x4
/// screens), and answers incremental requests with a full raw frame (left
/// red, right blue). Exercises the real layout-only reply flow for monitor
/// resources and screen_info.
const RfbExtendedDesktopFixture = struct {
    listener: std.net.Server,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    full_requests: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    incremental_requests: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn init() !RfbExtendedDesktopFixture {
        var addr = try std.net.Address.parseIp4("127.0.0.1", 0);
        return .{ .listener = try addr.listen(.{}) };
    }

    fn start(self: *RfbExtendedDesktopFixture) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn close(self: *RfbExtendedDesktopFixture) void {
        self.stop.store(true, .release);
        if (self.thread) |t| t.join();
        self.listener.deinit();
    }

    fn sendLayout(stream: std.net.Stream) !void {
        var msg: [52]u8 = undefined;
        msg[0] = 0;
        msg[1] = 0;
        std.mem.writeInt(u16, msg[2..4], 1, .big);
        var off: usize = 4;
        std.mem.writeInt(u16, msg[off..][0..2], 0, .big); // server change
        off += 2;
        std.mem.writeInt(u16, msg[off..][0..2], 0, .big); // status success
        off += 2;
        std.mem.writeInt(u16, msg[off..][0..2], 8, .big);
        off += 2;
        std.mem.writeInt(u16, msg[off..][0..2], 4, .big);
        off += 2;
        std.mem.writeInt(i32, msg[off..][0..4], -308, .big);
        off += 4;
        msg[off] = 2;
        off += 4; // count + padding
        std.mem.writeInt(u32, msg[off..][0..4], 1, .big);
        off += 4;
        std.mem.writeInt(u16, msg[off..][0..2], 0, .big);
        off += 2;
        std.mem.writeInt(u16, msg[off..][0..2], 0, .big);
        off += 2;
        std.mem.writeInt(u16, msg[off..][0..2], 4, .big);
        off += 2;
        std.mem.writeInt(u16, msg[off..][0..2], 4, .big);
        off += 2;
        std.mem.writeInt(u32, msg[off..][0..4], 0, .big);
        off += 4;
        std.mem.writeInt(u32, msg[off..][0..4], 2, .big);
        off += 4;
        std.mem.writeInt(u16, msg[off..][0..2], 4, .big);
        off += 2;
        std.mem.writeInt(u16, msg[off..][0..2], 0, .big);
        off += 2;
        std.mem.writeInt(u16, msg[off..][0..2], 4, .big);
        off += 2;
        std.mem.writeInt(u16, msg[off..][0..2], 4, .big);
        off += 2;
        std.mem.writeInt(u32, msg[off..][0..4], 0, .big);
        off += 4;
        try stream.writeAll(msg[0..off]);
    }

    fn sendFrame(stream: std.net.Stream) !void {
        var msg: [16 + 8 * 4 * 4]u8 = undefined;
        msg[0] = 0;
        msg[1] = 0;
        std.mem.writeInt(u16, msg[2..4], 1, .big);
        std.mem.writeInt(u16, msg[4..6], 0, .big);
        std.mem.writeInt(u16, msg[6..8], 0, .big);
        std.mem.writeInt(u16, msg[8..10], 8, .big);
        std.mem.writeInt(u16, msg[10..12], 4, .big);
        std.mem.writeInt(i32, msg[12..16], 0, .big);
        var off: usize = 16;
        for (0..4) |_| {
            for (0..8) |x| {
                if (x < 4) {
                    msg[off] = 0;
                    msg[off + 1] = 0;
                    msg[off + 2] = 255;
                    msg[off + 3] = 0;
                } else {
                    msg[off] = 255;
                    msg[off + 1] = 0;
                    msg[off + 2] = 0;
                    msg[off + 3] = 0;
                }
                off += 4;
            }
        }
        try stream.writeAll(msg[0..off]);
    }

    fn run(self: *RfbExtendedDesktopFixture) void {
        var conn: ?std.net.Stream = null;
        while (!self.stop.load(.acquire) and conn == null) {
            var pfd = [_]std.posix.pollfd{.{
                .fd = self.listener.stream.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const rc = std.posix.poll(&pfd, 20) catch return;
            if (rc == 0) continue;
            const accepted = self.listener.accept() catch return;
            conn = accepted.stream;
        }
        const s = conn orelse return;
        defer s.close();
        const tv = std.posix.timeval{ .sec = 2, .usec = 0 };
        std.posix.setsockopt(s.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
        std.posix.setsockopt(s.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv)) catch {};
        rfbServerFullHandshakeDimsT(s, 4, 2) catch return;
        var buf: [4096]u8 = undefined;
        var plen: usize = 0;
        while (!self.stop.load(.acquire)) {
            while (plen > 0) {
                const typ = buf[0];
                const need: usize = switch (typ) {
                    0 => 20,
                    2 => blk: {
                        if (plen < 4) break;
                        break :blk 4 + @as(usize, std.mem.readInt(u16, buf[2..4], .big)) * 4;
                    },
                    3 => 10,
                    4 => 8,
                    5 => 6,
                    6 => blk: {
                        if (plen < 8) break;
                        break :blk 8 + @as(usize, std.mem.readInt(u32, buf[4..8], .big));
                    },
                    else => return,
                };
                if (plen < need) break;
                if (typ == 3) {
                    if (buf[1] == 0) {
                        _ = self.full_requests.fetchAdd(1, .acq_rel);
                        sendLayout(s) catch return;
                    } else {
                        _ = self.incremental_requests.fetchAdd(1, .acq_rel);
                        sendFrame(s) catch return;
                    }
                }
                const rest = plen - need;
                std.mem.copyForwards(u8, buf[0..rest], buf[need..plen]);
                plen = rest;
            }
            var pfd = [_]std.posix.pollfd{.{
                .fd = s.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const rc = std.posix.poll(&pfd, 20) catch return;
            if (rc == 0) continue;
            if (plen >= buf.len) return;
            const n = s.read(buf[plen..]) catch return;
            if (n == 0) return;
            plen += n;
        }
    }
};

/// Scripted WinMCP agent for backend-routing tests. Bounded start/close:
/// poll loops observe stop while idle or active so early test failures never
/// strand the helper thread or block in accept/read.
const TestAgent = struct {
    const max_recorded_requests = 32;
    const max_recorded_len = 512;

    listener: std.net.Server,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    old_unknown: bool = false,
    reject_scroll: bool = false,
    close_without_reply: bool = false,
    drop_capabilities_reply: bool = false,
    withhold_capabilities: bool = false,
    withhold_capabilities_connection: u32 = 0,
    capabilities_delay_ms: u64 = 0,
    close_on_scroll_call: u32 = 0,
    close_after_capabilities_connection: u32 = 0,
    drop_reply_connection: u32 = 0,
    drop_reply_command: []const u8 = "",
    cursor_reject: bool = false,
    cursor_reject_resp: []const u8 = "{\"status\":\"error\",\"message\":\"Requested cursor mode requires native DLL cursor support\"}\n",
    marker_reject: bool = false,
    screenshot_resp: ?[]const u8 = null,
    screen_info_resp: ?[]const u8 = null,
    capabilities_resp: ?[]const u8 = null,
    capabilities_responses: [4]?[]const u8 = .{ null, null, null, null },
    active_window_resp: ?[]const u8 = null,
    cursor_resp: ?[]const u8 = null,
    window_list_resp: ?[]const u8 = null,
    window_ops_resp: ?[]const u8 = null,
    ui_tree_resp: ?[]const u8 = null,
    ui_snapshot_resp: ?[]const u8 = null,
    browser_state_resp: ?[]const u8 = null,
    browser_find_resp: ?[]const u8 = null,
    browser_text_resp: ?[]const u8 = null,
    browser_screenshot_resp: ?[]const u8 = null,
    rdp_state_resp: ?[]const u8 = null,
    rdp_tabs_resp: ?[]const u8 = null,
    rdp_console_resp: ?[]const u8 = null,
    rdp_network_resp: ?[]const u8 = null,
    rdp_network_detail_resp: ?[]const u8 = null,
    rdp_dom_query_resp: ?[]const u8 = null,
    scroll_resp: ?[]const u8 = null,
    scroll_responses: [12]?[]const u8 = .{ null, null, null, null, null, null, null, null, null, null, null, null },
    clipboard_responses: [10]?[]const u8 = .{ null, null, null, null, null, null, null, null, null, null },
    capabilities_calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    connection_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    mouse_scroll_calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    paste_text_calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    clipboard_set_calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    clipboard_get_calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    mouse_click_calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    click_marker_calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    screenshot_calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    screen_info_calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    scroll_amounts: [12]i32 = [_]i32{0} ** 12,
    scroll_amount_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    screenshot_cursor_modes: [16]i32 = [_]i32{-1} ** 16,
    screenshot_cursor_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    request_buf: [max_recorded_requests][max_recorded_len]u8 = undefined,
    request_len: [max_recorded_requests]usize = [_]usize{0} ** max_recorded_requests,
    request_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn hasCommand(req: []const u8, command: []const u8) bool {
        var pat_buf: [128]u8 = undefined;
        const pat = std.fmt.bufPrint(&pat_buf, "\"command\":\"{s}\"", .{command}) catch return false;
        return std.mem.indexOf(u8, req, pat) != null;
    }

    fn recordRequest(self: *TestAgent, req: []const u8) void {
        const idx = self.request_count.load(.monotonic);
        if (idx < max_recorded_requests) {
            const n = @min(req.len, max_recorded_len);
            @memcpy(self.request_buf[idx][0..n], req[0..n]);
            self.request_len[idx] = n;
        }
        _ = self.request_count.fetchAdd(1, .release);
    }

    fn requestCount(self: *TestAgent) usize {
        return @intCast(self.request_count.load(.acquire));
    }

    fn recordedRequest(self: *TestAgent, idx: usize) []const u8 {
        if (idx >= self.requestCount() or idx >= max_recorded_requests) return "";
        return self.request_buf[idx][0..self.request_len[idx]];
    }

    fn findRequest(self: *TestAgent, needle: []const u8) ?[]const u8 {
        var i: usize = 0;
        while (i < self.requestCount()) : (i += 1) {
            const req = self.recordedRequest(i);
            if (std.mem.indexOf(u8, req, needle) != null) return req;
        }
        return null;
    }

    fn recordIntField(req: []const u8, key: []const u8, dst: []i32, count: *std.atomic.Value(u32)) void {
        const pos = std.mem.indexOf(u8, req, key) orelse return;
        var end = pos + key.len;
        while (end < req.len and req[end] != ',' and req[end] != '}') : (end += 1) {}
        const value = std.fmt.parseInt(i32, req[pos + key.len .. end], 10) catch return;
        const idx = count.load(.monotonic);
        if (idx < dst.len) dst[idx] = value;
        _ = count.fetchAdd(1, .release);
    }

    fn recordScrollAmount(self: *TestAgent, req: []const u8) void {
        recordIntField(req, "\"amount\":", &self.scroll_amounts, &self.scroll_amount_count);
    }

    fn recordScreenshotCursor(self: *TestAgent, req: []const u8) void {
        recordIntField(req, "\"cursor\":", &self.screenshot_cursor_modes, &self.screenshot_cursor_count);
    }

    fn start(self: *TestAgent) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn close(self: *TestAgent) void {
        self.stop.store(true, .release);
        if (self.thread) |t| t.join();
        self.listener.deinit();
    }

    fn run(self: *TestAgent) void {
        var lst = self.listener;
        var active: ?std.net.Stream = null;
        var active_connection_index: u32 = 0;
        defer if (active) |s| s.close();
        var buf: [8192]u8 = undefined;
        var plen: usize = 0;
        while (!self.stop.load(.acquire)) {
            if (active == null) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = lst.stream.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch break;
                if (rc == 0) continue;
                const accepted = lst.accept() catch break;
                const snd_tv = std.posix.timeval{ .sec = 5, .usec = 0 };
                std.posix.setsockopt(accepted.stream.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&snd_tv)) catch |err| log.warn("test agent SNDTIMEO failed: {}", .{err});
                active_connection_index = self.connection_count.fetchAdd(1, .monotonic);
                active = accepted.stream;
                continue;
            }
            const s = active.?;
            var pfd = [_]std.posix.pollfd{.{
                .fd = s.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const rc = std.posix.poll(&pfd, 20) catch break;
            if (rc == 0) continue;
            if (plen >= buf.len) break;
            const n = s.read(buf[plen..]) catch {
                s.close();
                active = null;
                plen = 0;
                continue;
            };
            if (n == 0) {
                s.close();
                active = null;
                plen = 0;
                continue;
            }
            var line_start: usize = 0;
            var i: usize = plen;
            plen += n;
            while (i < plen) : (i += 1) {
                if (buf[i] != '\n') continue;
                const req = buf[line_start..i];
                self.recordRequest(req);
                var drop_reply = (self.close_without_reply and !hasCommand(req, "capabilities")) or
                    (self.drop_capabilities_reply and hasCommand(req, "capabilities"));
                if (!drop_reply and self.drop_reply_connection != 0 and
                    active_connection_index + 1 == self.drop_reply_connection and
                    (self.drop_reply_command.len == 0 or hasCommand(req, self.drop_reply_command)))
                {
                    drop_reply = true;
                }
                var withhold_reply = false;
                var resp: []const u8 = "{\"status\":\"ok\"}\n";
                if (hasCommand(req, "mouse_scroll")) {
                    const call_no = self.mouse_scroll_calls.fetchAdd(1, .monotonic) + 1;
                    self.recordScrollAmount(req);
                    if (self.close_on_scroll_call != 0 and call_no == self.close_on_scroll_call) drop_reply = true;
                    if (self.old_unknown) {
                        resp = "{\"status\":\"error\",\"message\":\"Unknown command: mouse_scroll\"}\n";
                    } else if (self.reject_scroll) {
                        resp = "{\"status\":\"error\",\"message\":\"custom scroll rejection\"}\n";
                    } else if (call_no - 1 < self.scroll_responses.len and self.scroll_responses[call_no - 1] != null) {
                        resp = self.scroll_responses[call_no - 1].?;
                    } else if (self.scroll_resp) |r| {
                        resp = r;
                    }
                } else if (hasCommand(req, "paste_text")) {
                    _ = self.paste_text_calls.fetchAdd(1, .monotonic);
                    if (self.old_unknown) {
                        resp = "{\"status\":\"error\",\"message\":\"Unknown command: paste_text\"}\n";
                    }
                } else if (hasCommand(req, "clipboard_set")) {
                    _ = self.clipboard_set_calls.fetchAdd(1, .monotonic);
                    if (self.old_unknown) {
                        resp = "{\"status\":\"error\",\"message\":\"Unknown command: clipboard_set\"}\n";
                    }
                } else if (hasCommand(req, "clipboard_get")) {
                    const call_idx = self.clipboard_get_calls.fetchAdd(1, .monotonic);
                    resp = if (call_idx < self.clipboard_responses.len and self.clipboard_responses[call_idx] != null)
                        self.clipboard_responses[call_idx].?
                    else
                        "{\"status\":\"ok\",\"data\":{\"text\":\"agent clipboard\"}}\n";
                } else if (hasCommand(req, "mouse_click")) {
                    _ = self.mouse_click_calls.fetchAdd(1, .monotonic);
                } else if (hasCommand(req, "click_marker")) {
                    _ = self.click_marker_calls.fetchAdd(1, .monotonic);
                    if (self.marker_reject) {
                        resp = "{\"status\":\"error\",\"message\":\"marker request rejected\"}\n";
                    }
                } else if (hasCommand(req, "screenshot")) {
                    _ = self.screenshot_calls.fetchAdd(1, .monotonic);
                    self.recordScreenshotCursor(req);
                    if (self.cursor_reject and std.mem.indexOf(u8, req, "\"cursor\":1") != null) {
                        resp = self.cursor_reject_resp;
                    } else {
                        resp = self.screenshot_resp orelse "{\"status\":\"error\",\"message\":\"no screenshot\"}\n";
                    }
                } else if (hasCommand(req, "screen_info")) {
                    _ = self.screen_info_calls.fetchAdd(1, .monotonic);
                    resp = self.screen_info_resp orelse "{\"status\":\"ok\",\"data\":{\"monitors\":[{\"x\":0,\"y\":0,\"w\":1920,\"h\":1080,\"primary\":true}],\"dpi\":96}}\n";
                } else if (hasCommand(req, "capabilities")) {
                    _ = self.capabilities_calls.fetchAdd(1, .monotonic);
                    var chosen = self.capabilities_resp orelse "{\"status\":\"ok\",\"data\":{\"version\":\"0.9.0\",\"protocol\":1}}\n";
                    if (active_connection_index < self.capabilities_responses.len) {
                        if (self.capabilities_responses[active_connection_index]) |r| chosen = r;
                    }
                    resp = chosen;
                    if (self.withhold_capabilities or
                        (self.withhold_capabilities_connection != 0 and
                            active_connection_index + 1 == self.withhold_capabilities_connection))
                    {
                        withhold_reply = true;
                    }
                } else if (hasCommand(req, "active_window")) {
                    resp = self.active_window_resp orelse "{\"status\":\"ok\",\"data\":{\"title\":\"\",\"class\":\"\",\"x\":0,\"y\":0,\"w\":0,\"h\":0,\"pid\":0}}\n";
                } else if (hasCommand(req, "cursor_position")) {
                    resp = self.cursor_resp orelse "{\"status\":\"ok\",\"data\":{\"x\":0,\"y\":0}}\n";
                } else if (hasCommand(req, "window_list")) {
                    resp = self.window_list_resp orelse "{\"status\":\"ok\",\"data\":{\"windows\":[]}}\n";
                } else if (hasCommand(req, "move_window") or hasCommand(req, "resize_window") or hasCommand(req, "wait_for_window")) {
                    resp = self.window_ops_resp orelse "{\"status\":\"ok\"}\n";
                } else if (hasCommand(req, "ui_tree")) {
                    resp = self.ui_tree_resp orelse "{\"status\":\"ok\",\"data\":{\"name\":\"Root\",\"controlType\":\"Window\",\"automationId\":\"\",\"className\":\"Notepad\",\"isEnabled\":true,\"x\":0,\"y\":0,\"w\":100,\"h\":100,\"children\":[]}}\n";
                } else if (hasCommand(req, "ui_snapshot")) {
                    resp = self.ui_snapshot_resp orelse "{\"status\":\"error\",\"message\":\"Unknown command: ui_snapshot\"}\n";
                } else if (hasCommand(req, "browser_state")) {
                    resp = self.browser_state_resp orelse "{\"status\":\"ok\",\"data\":{\"alive\":false,\"port\":0,\"context\":\"\",\"session_age_ms\":0,\"idle_ms\":0,\"idle_reap_after_ms\":3600000,\"cmd_count\":0,\"url\":\"\",\"title\":\"\"}}\n";
                } else if (hasCommand(req, "browser_find")) {
                    resp = self.browser_find_resp orelse "{\"status\":\"ok\",\"data\":{\"count\":0,\"elements\":[],\"session_established\":false,\"elapsed_ms\":1}}\n";
                } else if (hasCommand(req, "browser_text")) {
                    resp = self.browser_text_resp orelse "{\"status\":\"ok\",\"data\":{\"text\":\"\",\"session_established\":false,\"elapsed_ms\":1}}\n";
                } else if (hasCommand(req, "browser_screenshot")) {
                    resp = self.browser_screenshot_resp orelse "{\"status\":\"ok\",\"data\":{\"png_b64\":\"iVBORw0KGgo=\",\"element\":false,\"session_established\":false,\"elapsed_ms\":4}}\n";
                } else if (hasCommand(req, "rdp_state")) {
                    resp = self.rdp_state_resp orelse "{\"status\":\"ok\",\"data\":{\"connected\":false}}\n";
                } else if (hasCommand(req, "rdp_tabs")) {
                    resp = self.rdp_tabs_resp orelse "{\"status\":\"ok\",\"data\":{\"tabs\":[]}}\n";
                } else if (hasCommand(req, "rdp_console")) {
                    resp = self.rdp_console_resp orelse "{\"status\":\"ok\",\"data\":{\"messages\":[],\"last_seq\":0,\"evicted\":0}}\n";
                } else if (hasCommand(req, "rdp_network_detail")) {
                    resp = self.rdp_network_detail_resp orelse "{\"status\":\"ok\",\"data\":{\"request\":{\"seq\":0}}}\n";
                } else if (hasCommand(req, "rdp_network")) {
                    resp = self.rdp_network_resp orelse "{\"status\":\"ok\",\"data\":{\"requests\":[],\"last_seq\":0,\"evicted\":0}}\n";
                } else if (hasCommand(req, "rdp_dom_query")) {
                    resp = self.rdp_dom_query_resp orelse "{\"status\":\"ok\",\"data\":{\"count\":0,\"nodes\":[]}}\n";
                }
                if (drop_reply) {
                    s.close();
                    active = null;
                    plen = 0;
                    break;
                }
                if (hasCommand(req, "capabilities") and self.capabilities_delay_ms > 0) {
                    var waited: u64 = 0;
                    while (waited < self.capabilities_delay_ms and !self.stop.load(.acquire)) : (waited += 5) {
                        std.Thread.sleep(5 * std.time.ns_per_ms);
                    }
                }
                if (!withhold_reply) {
                    const rid = testRequestId(req);
                    if (rid > 0 and resp.len > 0 and resp[0] == '{') {
                        var id_prefix: [40]u8 = undefined;
                        const prefix = std.fmt.bufPrint(&id_prefix, "{{\"id\":{d},", .{rid}) catch return;
                        s.writeAll(prefix) catch return;
                        s.writeAll(resp[1..]) catch return;
                    } else {
                        s.writeAll(resp) catch return;
                    }
                }
                if (hasCommand(req, "capabilities") and self.close_after_capabilities_connection != 0 and
                    active_connection_index + 1 == self.close_after_capabilities_connection)
                {
                    s.close();
                    active = null;
                    plen = 0;
                    break;
                }
                line_start = i + 1;
            }
            if (active == null) continue;
            if (line_start > 0) {
                std.mem.copyForwards(u8, buf[0 .. plen - line_start], buf[line_start..plen]);
                plen -= line_start;
            }
        }
    }
};

/// Protocol 2 helper with request ids enabled. The out_of_order mode withholds
/// two target replies and answers them in reverse order; cancel_isolate mode
/// withholds cursor_position until a late screen_info turn to verify stale-id
/// reply filtering on the shared stream.
const MuxTestAgent = struct {
    const Mode = enum { out_of_order, cancel_isolate };
    const max_requests = 16;
    const max_request_len = 512;

    listener: std.net.Server,
    capabilities: []const u8,
    mode: Mode,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    connection_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    target_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    request_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    requests: [max_requests][max_request_len]u8 = undefined,
    request_lens: [max_requests]usize = [_]usize{0} ** max_requests,
    cancel_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    cancel_ids: [4]u64 = [_]u64{0} ** 4,
    held_id: u64 = 0,

    fn start(self: *MuxTestAgent) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn close(self: *MuxTestAgent) void {
        self.stop.store(true, .release);
        if (self.thread) |t| t.join();
        self.listener.deinit();
    }

    fn recordRequest(self: *MuxTestAgent, req: []const u8) void {
        const idx = self.request_count.load(.monotonic);
        if (idx < max_requests) {
            const n = @min(req.len, max_request_len);
            @memcpy(self.requests[idx][0..n], req[0..n]);
            self.request_lens[idx] = n;
        }
        _ = self.request_count.fetchAdd(1, .release);
    }

    fn recordedRequest(self: *const MuxTestAgent, idx: usize) []const u8 {
        if (idx >= self.request_count.load(.acquire) or idx >= max_requests) return "";
        return self.requests[idx][0..self.request_lens[idx]];
    }

    fn requestCount(self: *const MuxTestAgent) usize {
        return @intCast(self.request_count.load(.acquire));
    }

    fn writeReplyId(self: *MuxTestAgent, stream: std.net.Stream, id: u64, resp: []const u8) void {
        _ = self;
        if (id > 0 and resp.len > 0 and resp[0] == '{') {
            var out: [512]u8 = undefined;
            const line = std.fmt.bufPrint(&out, "{{\"id\":{d},{s}", .{ id, resp[1..] }) catch return;
            stream.writeAll(line) catch {};
        } else {
            stream.writeAll(resp) catch {};
        }
    }

    fn replyForCommand(self: *MuxTestAgent, stream: std.net.Stream, req: []const u8) void {
        const id = testRequestId(req);
        const payload = if (TestAgent.hasCommand(req, "cursor_position"))
            "{\"status\":\"ok\",\"data\":{\"x\":12,\"y\":34}}\n"
        else if (TestAgent.hasCommand(req, "window_list"))
            "{\"status\":\"ok\",\"data\":{\"windows\":[{\"title\":\"Mux\"}]}}\n"
        else if (TestAgent.hasCommand(req, "screen_info"))
            "{\"status\":\"ok\",\"data\":{\"monitors\":[{\"x\":0,\"y\":0,\"w\":800,\"h\":600,\"primary\":true}],\"dpi\":100}}\n"
        else
            "{\"status\":\"ok\"}\n";
        self.writeReplyId(stream, @intCast(id), payload);
    }

    fn parseCancelId(line: []const u8) ?u64 {
        const prefix = "{\"cancel\":";
        if (!std.mem.startsWith(u8, line, prefix)) return null;
        var i = prefix.len;
        var id: u64 = 0;
        var digits: usize = 0;
        while (i < line.len and line[i] >= '0' and line[i] <= '9') : (i += 1) {
            id = id * 10 + (line[i] - '0');
            digits += 1;
        }
        if (digits == 0 or i >= line.len or line[i] != '}' or i + 1 != line.len) return null;
        return id;
    }

    fn handleLine(self: *MuxTestAgent, stream: std.net.Stream, line: []const u8) void {
        if (parseCancelId(line)) |cancel_id| {
            const idx = self.cancel_count.fetchAdd(1, .acq_rel);
            if (idx < self.cancel_ids.len) self.cancel_ids[idx] = cancel_id;
            return;
        }
        self.recordRequest(line);
        const id_i64 = testRequestId(line);
        if (TestAgent.hasCommand(line, "capabilities")) {
            self.writeReplyId(stream, if (id_i64 > 0) @intCast(id_i64) else 0, self.capabilities);
            return;
        }
        _ = self.target_count.fetchAdd(1, .acq_rel);
        switch (self.mode) {
            .out_of_order => {
                if (self.target_count.load(.acquire) < 2) return;
                var first_req: ?[]const u8 = null;
                var second_req: ?[]const u8 = null;
                var idx: usize = 0;
                while (idx < self.request_count.load(.acquire)) : (idx += 1) {
                    const req = self.recordedRequest(idx);
                    if (testRequestId(req) <= 0) continue;
                    if (first_req == null) {
                        first_req = req;
                    } else if (second_req == null) {
                        second_req = req;
                        break;
                    }
                }
                self.replyForCommand(stream, second_req orelse return);
                self.replyForCommand(stream, first_req orelse return);
            },
            .cancel_isolate => {
                if (TestAgent.hasCommand(line, "cursor_position")) {
                    if (id_i64 > 0) self.held_id = @intCast(id_i64);
                    return;
                }
                if (TestAgent.hasCommand(line, "window_list")) {
                    self.writeReplyId(stream, @intCast(id_i64), "{\"status\":\"ok\",\"data\":{\"windows\":[{\"title\":\"B\"}]}}\n");
                    return;
                }
                if (TestAgent.hasCommand(line, "screen_info")) {
                    if (self.held_id != 0)
                        self.writeReplyId(stream, self.held_id, "{\"status\":\"ok\",\"data\":{\"x\":1,\"y\":1}}\n");
                    self.writeReplyId(stream, @intCast(id_i64), "{\"status\":\"ok\",\"data\":{\"monitors\":[{\"x\":0,\"y\":0,\"w\":800,\"h\":600,\"primary\":true}],\"dpi\":100}}\n");
                    return;
                }
                self.writeReplyId(stream, @intCast(id_i64), "{\"status\":\"ok\"}\n");
            },
        }
    }

    fn run(self: *MuxTestAgent) void {
        var active: ?std.net.Stream = null;
        defer if (active) |s| s.close();
        var buf: [8192]u8 = undefined;
        var plen: usize = 0;
        while (!self.stop.load(.acquire)) {
            if (active == null) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = self.listener.stream.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch break;
                if (rc == 0) continue;
                const accepted = self.listener.accept() catch break;
                active = accepted.stream;
                _ = self.connection_count.fetchAdd(1, .monotonic);
                plen = 0;
                continue;
            }
            const s = active.?;
            var pfd = [_]std.posix.pollfd{.{
                .fd = s.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const rc = std.posix.poll(&pfd, 20) catch break;
            if (rc == 0) continue;
            if (plen >= buf.len) break;
            const n = s.read(buf[plen..]) catch {
                s.close();
                active = null;
                plen = 0;
                continue;
            };
            if (n == 0) {
                s.close();
                active = null;
                plen = 0;
                continue;
            }
            plen += n;
            var line_start: usize = 0;
            var i: usize = 0;
            while (i < plen) : (i += 1) {
                if (buf[i] != '\n') continue;
                self.handleLine(s, buf[line_start..i]);
                line_start = i + 1;
            }
            if (line_start > 0) {
                std.mem.copyForwards(u8, buf[0 .. plen - line_start], buf[line_start..plen]);
                plen -= line_start;
            }
        }
    }
};

fn resultText(v: JsonValue) []const u8 {
    if (v != .object) return "";
    const c = v.object.get("content") orelse return "";
    if (c != .array or c.array.items.len == 0) return "";
    const item = c.array.items[0];
    if (item != .object) return "";
    const t = item.object.get("text") orelse return "";
    if (t != .string) return "";
    return t.string;
}

fn freeTextResult(allocator: std.mem.Allocator, v: JsonValue) void {
    if (v != .object) return;
    var outer = v.object;
    if (outer.get("content")) |c| {
        if (c == .array) {
            var arr = c.array;
            for (arr.items) |item| {
                if (item == .object) {
                    var m = item.object;
                    if (m.get("text")) |t| {
                        if (t == .string) allocator.free(t.string);
                    }
                    m.deinit();
                }
            }
            arr.deinit();
        }
    }
    outer.deinit();
}

const TestJpeg = struct {
    response: []u8,
    b64_len: usize,
    jpeg_len: usize,
};

/// Real 64x64 gradient JPEG (411 bytes) well below the removed 32 KiB
/// compressed-size heuristic, used to prove agent screenshot routing accepts
/// small valid captures.
const test_jpeg_b64 = "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/2wBDAQkJCQwLDBgNDRgyIRwhMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjL/wAARCABAAEADASIAAhEBAxEB/8QAFgABAQEAAAAAAAAAAAAAAAAAAAQF/8QAFhABAQEAAAAAAAAAAAAAAAAAABNh/8QAFgEBAQEAAAAAAAAAAAAAAAAAAAUE/8QAFREBAQAAAAAAAAAAAAAAAAAAABP/2gAMAwEAAhEDEQA/AMiZNXPCeK1kuaSZNXPCeFiaSZNXPCeFiaSZNXPCeFiauZNXMmkWbppJk1cyZYmkmTVzJliaSZNXMmWJq54TxVMmk2bppZ4TxVMmWJpZ4TxVMmWJpZ4TxVMmWJq54TxXMmkWb5pJ4TxXMmWJpJ4TxXMmWJpJ4TxXMmWJv//Z";

fn makeTestJpeg(allocator: std.mem.Allocator, width: i64, height: i64) !TestJpeg {
    try std.testing.expect(std.mem.startsWith(u8, test_jpeg_b64, "/9j/"));
    const jpeg_len = test_jpeg_b64.len * 3 / 4;
    try std.testing.expectEqual(@as(usize, 411), jpeg_len);
    try std.testing.expect(jpeg_len < 32768);
    const response = try std.fmt.allocPrint(
        allocator,
        "{{\"status\":\"ok\",\"data\":{{\"width\":{d},\"height\":{d},\"jpeg_bytes\":{d},\"content\":\"{s}\"}}}}\n",
        .{ width, height, jpeg_len, test_jpeg_b64 },
    );
    return .{ .response = response, .b64_len = test_jpeg_b64.len, .jpeg_len = jpeg_len };
}

fn expectJpegBase64(data: []const u8, expected_len: usize) !void {
    try std.testing.expectEqual(expected_len, data.len);
    try std.testing.expect(std.mem.startsWith(u8, data, "/9j/"));
}

test "helper move commits overlay estimate only on status ok" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;

    var rfb_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var rfb_listener = try rfb_addr.listen(.{});
    defer rfb_listener.deinit();
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var h_listener = try h_addr.listen(.{});
    defer h_listener.deinit();

    const rfb_thread = try std.Thread.spawn(.{}, fakeRfbThread, .{rfb_listener});
    const h_thread = try std.Thread.spawn(.{}, fakeHelperThread, .{h_listener});

    // Unique per-run directory under .zig-cache/tmp with cleanup scoped to
    // it: no shared filename between concurrent runs, no host-specific path
    // dependency. Registry.load needs an absolute path, so resolve the one
    // relative path from the same cwd tmpDir used.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const f = try tmp.dir.createFile("endpoints.json", .{});
        defer f.close();
        const cfg = try std.fmt.allocPrint(
            allocator,
            "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"port\":{d},\"helper_port\":{d},\"default\":true}}]}}",
            .{ rfb_listener.listen_address.getPort(), h_listener.listen_address.getPort() },
        );
        defer allocator.free(cfg);
        try f.writeAll(cfg);
    }
    const cfg_rel = try std.fmt.allocPrint(
        allocator,
        ".zig-cache/tmp/{s}/endpoints.json",
        .{tmp.sub_path},
    );
    defer allocator.free(cfg_rel);
    const cfg_abs = try std.fs.realpathAlloc(allocator, cfg_rel);
    defer allocator.free(cfg_abs);

    var reg = try registry_mod.Registry.load(allocator, cfg_abs);
    defer reg.deinit();

    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    errdefer pool.deinit();
    errdefer h_pool.deinit();
    setup(allocator, &reg, &pool, &h_pool);
    errdefer {
        // A failing assertion must not leave dangling globals for the next
        // test: the pool and registry below die with this frame.
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    const ep = reg.getById("t") orelse return error.TestUnexpectedResult;
    const client = try pool.getOrConnect(ep);
    try client.sendPointerEvent(10, 10, 0);
    try std.testing.expectEqual(@as(?[2]u16, .{ 10, 10 }), client.pointerEstimate());

    // status ok: the estimate follows the confirmed move.
    {
        const parsed = try std.json.parseFromSlice(JsonValue, allocator, "{\"x\":20,\"y\":30,\"endpoint\":\"t\"}", .{});
        defer parsed.deinit();
        const r = try toolMoveMouse(allocator, parsed.value);
        freeTextResult(allocator, r);
    }
    try std.testing.expectEqual(@as(?[2]u16, .{ 20, 30 }), client.pointerEstimate());

    // Explicit rejection: the estimate stays put and the reply is surfaced.
    {
        const parsed = try std.json.parseFromSlice(JsonValue, allocator, "{\"x\":40,\"y\":50,\"endpoint\":\"t\"}", .{});
        defer parsed.deinit();
        const r = try toolMoveMouse(allocator, parsed.value);
        try std.testing.expect(std.mem.indexOf(u8, resultText(r), "rejected") != null);
        freeTextResult(allocator, r);
    }
    try std.testing.expectEqual(@as(?[2]u16, .{ 20, 30 }), client.pointerEstimate());

    pool.deinit();
    h_pool.deinit();
    rfb_thread.join();
    h_thread.join();

    // Leave the module globals clean for the tests that run next.
    connections = null;
    helper_connections = null;
    global_registry = null;
}

/// Agent that answers one request and stays connected until the client
/// closes: a reader under test must not be unblocked by the agent hanging up.
const CancelAgent = struct {
    server: std.net.Server,

    fn run(self: *CancelAgent) void {
        var buf: [512]u8 = undefined;
        const c = self.server.accept() catch return;
        defer c.stream.close();
        // Read the request up to its newline: the client sends the JSON and
        // the newline as separate writes, so one read may not include it.
        var total: usize = 0;
        while (total < buf.len) {
            const n = c.stream.read(buf[total..]) catch return;
            if (n == 0) return;
            total += n;
            if (std.mem.indexOfScalar(u8, buf[0..total], '\n') != null) break;
        }
        c.stream.writeAll("{\"ok\":1}\n") catch return;
        // Stay connected until the client closes or shuts the socket down.
        var b: [1]u8 = undefined;
        while (true) {
            const n = c.stream.read(&b) catch return;
            if (n == 0) return;
        }
    }
};

/// Agent that reads one request and never replies: a client's response
/// read blocks until the socket is shut down or closed. got_request marks
/// the moment the request landed, so a test can wait for the client to be
/// blocked in its read.
const HangAgent = struct {
    server: std.net.Server,
    got_request: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn run(self: *HangAgent) void {
        var buf: [512]u8 = undefined;
        const c = self.server.accept() catch return;
        defer c.stream.close();
        // Read the request up to its newline, then hold the connection open
        // without replying.
        var total: usize = 0;
        while (total < buf.len) {
            const n = c.stream.read(buf[total..]) catch return;
            if (n == 0) return;
            total += n;
            if (std.mem.indexOfScalar(u8, buf[0..total], '\n') != null) break;
        }
        self.got_request.store(true, .release);
        // Stay connected until the client closes or shuts the socket down.
        var b: [1]u8 = undefined;
        while (true) {
            const n = c.stream.read(&b) catch return;
            if (n == 0) return;
        }
    }
};

/// Agent that accepts and drains the request one byte at a time: a large
/// client request blocks mid-write against the slow drain, and the request
/// line never completes within the test window. stop ends the drain early.
const SlowDrainAgent = struct {
    server: std.net.Server,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn run(self: *SlowDrainAgent) void {
        const c = self.server.accept() catch return;
        defer c.stream.close();
        var b: [1]u8 = undefined;
        while (!self.stop.load(.acquire)) {
            const n = c.stream.read(&b) catch return;
            if (n == 0) return;
            std.Thread.sleep(10 * std.time.ns_per_ms);
        }
    }
};

/// Reader outcome codes for the cancellation test.
const ReadOutcome = struct {
    const blocked: u8 = 0;
    const eof: u8 = 1;
    const data: u8 = 2;
    const no_stream: u8 = 3;
    const err: u8 = 4;
};

/// Stands in for a worker stuck in a request read: blocks until the socket
/// yields (shutdown, close, data or error), then records the outcome.
fn blockedReader(conn: *helper.HelperConnection, flag: *std.atomic.Value(u8)) void {
    const s = conn.stream orelse {
        flag.store(ReadOutcome.no_stream, .release);
        return;
    };
    var b: [1]u8 = undefined;
    if (s.read(&b)) |n| {
        flag.store(if (n == 0) ReadOutcome.eof else ReadOutcome.data, .release);
    } else |e| {
        log.warn("blockedReader read error: {}", .{e});
        flag.store(ReadOutcome.err, .release);
    }
}

test "R6 cancellation shuts down only the tracked call's connections" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    global_allocator = allocator;

    var a1 = try std.net.Address.parseIp4("127.0.0.1", 0);
    var l1 = try a1.listen(.{ .reuse_address = true });
    defer l1.deinit();
    var a2 = try std.net.Address.parseIp4("127.0.0.1", 0);
    var l2 = try a2.listen(.{ .reuse_address = true });
    defer l2.deinit();

    // Agent1 takes the request and never replies: a call on conn1 blocks in
    // its response read. Agent2 answers one request and holds.
    var agent1 = HangAgent{ .server = l1 };
    var agent2 = CancelAgent{ .server = l2 };
    const t1 = try std.Thread.spawn(.{}, HangAgent.run, .{&agent1});
    const t2 = try std.Thread.spawn(.{}, CancelAgent.run, .{&agent2});

    // conn1 is the pooled connection both calls share; conn2 belongs to a
    // third call and is in nobody's cancellation list.
    var conn1 = try helper.HelperConnection.init(allocator, "127.0.0.1", l1.listen_address.getPort(), null);
    defer conn1.deinit();
    var conn2 = try helper.HelperConnection.init(allocator, "127.0.0.1", l2.listen_address.getPort(), null);
    defer conn2.deinit();

    var cancel_a = CallCancel{};
    defer cancel_a.deinit();
    var cancel_b = CallCancel{};
    defer cancel_b.deinit();

    // Call A acquired conn1 earlier and then timed out and detached; its
    // record still tracks the pooled connection.
    beginCallTracking(&cancel_a);
    try trackHelperConn(&conn1);
    beginCallTracking(null);

    // Call B now runs a real transaction on the same pooled connection: it
    // tracks the connection too and blocks in the response read because
    // agent1 never replies. B's record is the transaction owner.
    const WorkerOutcome = struct {
        const pending: u8 = 0;
        const ok: u8 = 1;
        const err: u8 = 2;
    };
    var worker_result = std.atomic.Value(u8).init(WorkerOutcome.pending);
    const worker = struct {
        fn run(conn: *helper.HelperConnection, cancel_rec: *CallCancel, result: *std.atomic.Value(u8)) void {
            beginCallTracking(cancel_rec);
            defer beginCallTracking(null);
            trackHelperConn(conn) catch {
                result.store(WorkerOutcome.err, .release);
                return;
            };
            const r = conn.callAbort("{\"command\":\"one\"}", 30, helperAbortCheck, @ptrCast(cancel_rec));
            if (r) |resp| {
                conn.allocator.free(resp);
                result.store(WorkerOutcome.ok, .release);
            } else |_| {
                result.store(WorkerOutcome.err, .release);
            }
        }
    }.run;
    const tw = try std.Thread.spawn(.{}, worker, .{ &conn1, &cancel_b, &worker_result });

    // Wait until agent1 has the request: call B is now blocked in its
    // response read, owning the connection's transaction.
    const got_deadline = @as(i64, @intCast(std.time.milliTimestamp())) + 5_000;
    while (!agent1.got_request.load(.acquire)) {
        if (@as(i64, @intCast(std.time.milliTimestamp())) >= got_deadline) return error.TestUnexpectedResult;
        std.Thread.sleep(5 * std.time.ns_per_ms);
    }

    // A third call's connection: establish it, then block a reader on it
    // (standing in for that call's worker mid-request).
    const r2 = try conn2.call("{\"command\":\"two\"}");
    allocator.free(r2);
    var reader2_outcome = std.atomic.Value(u8).init(ReadOutcome.blocked);
    const tr2 = try std.Thread.spawn(.{}, blockedReader, .{ &conn2, &reader2_outcome });

    // Call A's late timeout fires. Its shutdown is bound to A's transaction:
    // conn1's active transaction belongs to call B, so the shared socket
    // must not be touched, and conn2 (in no list) is untouched either.
    cancel_a.shutdownAll();
    std.Thread.sleep(200 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u8, WorkerOutcome.pending), worker_result.load(.acquire));
    try std.testing.expectEqual(@as(u8, ReadOutcome.blocked), reader2_outcome.load(.acquire));

    // Call B's own timeout now fires: the shutdown matches B's transaction,
    // so B's blocked response read ends with an error instead of the command
    // completing after the timeout result.
    cancel_b.shutdownAll();
    const unwind_deadline = @as(i64, @intCast(std.time.milliTimestamp())) + 5_000;
    while (worker_result.load(.acquire) == WorkerOutcome.pending) {
        if (@as(i64, @intCast(std.time.milliTimestamp())) >= unwind_deadline) break;
        std.Thread.sleep(5 * std.time.ns_per_ms);
    }
    const unwound_by_cancel = worker_result.load(.acquire) != WorkerOutcome.pending;
    // Escape hatch: if the shutdown somehow did not interrupt the read,
    // release it so the test can finish; the assertion below still fails.
    conn1.shutdown();
    tw.join();
    try std.testing.expect(unwound_by_cancel);

    // Release everything: shut the reader's socket down (its read wakes
    // with EOF), join the reader, then close the sockets so the agents see
    // EOF and finish.
    conn2.shutdown();
    tr2.join();
    conn2.disconnect();
    t1.join();
    t2.join();
}

test "cancellation interrupts a helper send blocked on a slow reader" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    global_allocator = allocator;

    var a = try std.net.Address.parseIp4("127.0.0.1", 0);
    var l = try a.listen(.{ .reuse_address = true });
    defer l.deinit();

    // The agent drains the request one byte at a time: a large client
    // request blocks mid-write, and the request line never completes.
    var agent = SlowDrainAgent{ .server = l };
    const t = try std.Thread.spawn(.{}, SlowDrainAgent.run, .{&agent});

    var conn = try helper.HelperConnection.init(allocator, "127.0.0.1", l.listen_address.getPort(), null);
    defer conn.deinit();

    var cancel = CallCancel{};
    defer cancel.deinit();

    // A big request: the kernel buffers fill and the write blocks while the
    // agent barely drains. The worker tracks the connection like a real
    // call does, then blocks in the send.
    const big_request = try allocator.alloc(u8, 1024 * 1024);
    defer allocator.free(big_request);
    @memset(big_request, 'x');

    const WorkerOutcome = struct {
        const pending: u8 = 0;
        const ok: u8 = 1;
        const err: u8 = 2;
    };
    var worker_result = std.atomic.Value(u8).init(WorkerOutcome.pending);
    const worker = struct {
        fn run(c: *helper.HelperConnection, cancel_rec: *CallCancel, req: []const u8, result: *std.atomic.Value(u8)) void {
            beginCallTracking(cancel_rec);
            defer beginCallTracking(null);
            trackHelperConn(c) catch {
                result.store(WorkerOutcome.err, .release);
                return;
            };
            const r = c.callAbort(req, 30, helperAbortCheck, @ptrCast(cancel_rec));
            if (r) |resp| {
                c.allocator.free(resp);
                result.store(WorkerOutcome.ok, .release);
            } else |_| {
                result.store(WorkerOutcome.err, .release);
            }
        }
    }.run;
    const tw = try std.Thread.spawn(.{}, worker, .{ &conn, &cancel, big_request, &worker_result });

    // Let the write block (the agent drains ~100 bytes/s), then cancel.
    std.Thread.sleep(300 * std.time.ns_per_ms);
    cancel.shutdownAll();

    // The shutdown interrupts the pending send (both directions): the
    // blocked write fails and the worker unwinds instead of delivering the
    // command after the timeout result. A receive-side-only shutdown would
    // leave the send open and the worker blocked.
    const unwind_deadline = @as(i64, @intCast(std.time.milliTimestamp())) + 5_000;
    while (worker_result.load(.acquire) == WorkerOutcome.pending) {
        if (@as(i64, @intCast(std.time.milliTimestamp())) >= unwind_deadline) break;
        std.Thread.sleep(5 * std.time.ns_per_ms);
    }
    const unwound_by_cancel = worker_result.load(.acquire) != WorkerOutcome.pending;
    // Escape hatch: if the send somehow survived the shutdown, release it so
    // the test can finish; the assertion below still fails.
    conn.shutdown();
    tw.join();
    try std.testing.expect(unwound_by_cancel);

    // Release the agent: closing the socket ends its slow drain.
    conn.disconnect();
    agent.stop.store(true, .release);
    t.join();
}

test "quiesce waits out a detached worker's destroy phase" {
    // The worker's last shared-state use is destroying its call context
    // (arena, cancellation record, pool leases); completion is published
    // only after that. A worker still inside its destroy phase must keep
    // quiesce waiting, so the teardown side can never free shared state
    // under a live worker.
    var in_destroy = std.atomic.Value(bool).init(false);

    detachedWorkerStarted();
    const t = try std.Thread.spawn(.{}, struct {
        fn worker(flag: *std.atomic.Value(bool)) void {
            flag.store(true, .release);
            std.Thread.sleep(150 * std.time.ns_per_ms); // slow destroy phase
            flag.store(false, .release);
            detachedWorkerFinished(); // completion published last
        }
    }.worker, .{&in_destroy});

    // Wait until the worker is inside its destroy phase, then quiesce with a
    // deadline shorter than the phase: it must time out.
    while (!in_destroy.load(.acquire)) std.Thread.sleep(1 * std.time.ns_per_ms);
    try std.testing.expect(!quiesceDetachedWorkers(50 * std.time.ns_per_ms));

    t.join();
    try std.testing.expect(quiesceDetachedWorkers(std.time.ns_per_s));
}

// ---- Connection-pool lease and cancellation-latch regression tests ----
// A worker detached after the R6 timeout can overlap the next call. The pool
// leases each client to exactly one call and the cancellation record latches,
// so a timed-out call can never connect, register and deliver input after its
// timeout result, and a client is never destroyed under a live pointer.

test "pool lease grants exclusive ownership to one call at a time" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var rfb_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var rfb_listener = try rfb_addr.listen(.{});
    defer rfb_listener.deinit();
    const rfb_thread = try std.Thread.spawn(.{}, fakeRfbThread, .{rfb_listener});

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var reg = try poolTestRegistry(allocator, &tmp, rfb_listener.listen_address.getPort());
    defer reg.deinit();

    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    errdefer pool.deinit();
    errdefer h_pool.deinit();
    setup(allocator, &reg, &pool, &h_pool);
    errdefer {
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    var cancel_a = CallCancel{};
    var cancel_b = CallCancel{};

    // Call A acquires and leases the client (map slot + one lease).
    beginCallTracking(&cancel_a);
    const client_a = try getClient(null);
    try std.testing.expectEqual(@as(u32, 2), client_a.pool_refs);

    // Call B is a different call: the leased client is not handed out again.
    beginCallTracking(&cancel_b);
    try std.testing.expectError(error.Busy, getClient(null));

    // The owning call re-acquires without taking a second lease.
    beginCallTracking(&cancel_a);
    const again = try getClient(null);
    try std.testing.expect(again == client_a);
    try std.testing.expectEqual(@as(u32, 2), client_a.pool_refs);

    // Releasing call A's record drops its lease; a fresh call can then
    // acquire the same client.
    cancel_a.deinit();
    beginCallTracking(&cancel_b);
    const fresh = try getClient(null);
    try std.testing.expect(fresh == client_a);
    try std.testing.expectEqual(@as(u32, 2), client_a.pool_refs);

    beginCallTracking(null);
    cancel_b.deinit();
    pool.deinit();
    h_pool.deinit();
    rfb_thread.join();
    connections = null;
    helper_connections = null;
    global_registry = null;
}

test "concurrent acquisition hands an endpoint to exactly one call" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var fx = try RfbHoldFixture.init(1);
    defer fx.close();
    try fx.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var reg = try poolTestRegistry(allocator, &tmp, fx.listener.listen_address.getPort());
    defer reg.deinit();

    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    errdefer pool.deinit();
    errdefer h_pool.deinit();
    setup(allocator, &reg, &pool, &h_pool);
    errdefer {
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    // Four calls race for the endpoint with real threads. Exactly one wins
    // the lease (or the connecting reservation); the rest must see Busy,
    // never share the client. Two rounds: the second runs after the winner
    // released, so the healthy client changes hands again under concurrency.
    const NumCallers = 4;
    const Outcome = struct {
        const pending: u8 = 0;
        const acquired: u8 = 1;
        const busy: u8 = 2;
        const other: u8 = 3;
    };
    var outcomes: [NumCallers]std.atomic.Value(u8) = undefined;
    for (&outcomes) |*o| o.* = std.atomic.Value(u8).init(Outcome.pending);
    var gate = std.atomic.Value(bool).init(false);

    const Caller = struct {
        fn run(slot: *std.atomic.Value(u8), gate_ptr: *std.atomic.Value(bool)) void {
            var cancel = CallCancel{};
            defer cancel.deinit();
            beginCallTracking(&cancel);
            defer beginCallTracking(null);
            const client = getClient(null) catch |err| {
                slot.store(switch (err) {
                    error.Busy => Outcome.busy,
                    else => Outcome.other,
                }, .release);
                return;
            };
            _ = client;
            slot.store(Outcome.acquired, .release);
            // Hold the lease until every caller finished the round, so the
            // winner cannot release mid-race and let a loser in.
            while (!gate_ptr.load(.acquire)) {
                std.Thread.sleep(2 * std.time.ns_per_ms);
            }
        }
    }.run;

    var round: usize = 0;
    while (round < 2) : (round += 1) {
        // Reset this round's cells: a stale outcome from the previous round
        // would let the wait below pass before the new calls publish.
        for (&outcomes) |*o| o.* = std.atomic.Value(u8).init(Outcome.pending);
        gate.store(false, .release);
        var threads: [NumCallers]std.Thread = undefined;
        var spawned: usize = 0;
        var round_err: ?anyerror = null;
        while (spawned < NumCallers) : (spawned += 1) {
            threads[spawned] = std.Thread.spawn(.{}, Caller, .{ &outcomes[spawned], &gate }) catch |err| {
                round_err = err;
                break;
            };
        }
        if (round_err == null) {
            // Wait for every caller to publish its outcome (the winner
            // holds its lease on the gate).
            const deadline = @as(i64, @intCast(std.time.milliTimestamp())) + 10_000;
            var still_pending = true;
            while (still_pending) {
                still_pending = false;
                for (&outcomes) |*o| {
                    if (o.load(.acquire) == Outcome.pending) still_pending = true;
                }
                if (@as(i64, @intCast(std.time.milliTimestamp())) >= deadline) {
                    round_err = error.TestUnexpectedResult;
                    break;
                }
                std.Thread.sleep(2 * std.time.ns_per_ms);
            }
        }
        // Release the winner's lease and join every spawned caller before
        // anything else: the workers reference this test's stack state
        // (outcomes, gate) and the pool globals, none of which outlive the
        // test frame. This runs on every exit path, including a failed
        // spawn and the deadline above.
        gate.store(true, .release);
        var i: usize = 0;
        while (i < spawned) : (i += 1) threads[i].join();
        if (round_err) |err| return err;

        var acquired: usize = 0;
        var busy: usize = 0;
        for (&outcomes) |*o| {
            switch (o.load(.acquire)) {
                Outcome.acquired => acquired += 1,
                Outcome.busy => busy += 1,
                else => return error.TestUnexpectedResult,
            }
        }
        try std.testing.expectEqual(@as(usize, 1), acquired);
        try std.testing.expectEqual(@as(usize, NumCallers - 1), busy);
    }

    pool.deinit();
    h_pool.deinit();
    connections = null;
    helper_connections = null;
    global_registry = null;
    // fx.close() (deferred, runs last) closes the retained peer.
}

test "failed connects retire reservations without an invalid descriptor" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    // A port nothing listens on: the connect is refused.
    var dead_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var dead_listener = try dead_addr.listen(.{});
    const dead_port = dead_listener.listen_address.getPort();
    dead_listener.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[" ++
            "{{\"id\":\"refused\",\"host\":\"127.0.0.1\",\"port\":{d},\"default\":true}}," ++
            "{{\"id\":\"pwfile\",\"host\":\"127.0.0.1\",\"port\":{d},\"password_file\":\"/nonexistent/vnc-pass\"}}" ++
            "]}}",
        .{ dead_port, dead_port },
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();

    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    errdefer pool.deinit();
    errdefer h_pool.deinit();
    setup(allocator, &reg, &pool, &h_pool);
    errdefer {
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    var cancel = CallCancel{};

    // TCP refusal: the reservation retires with no socket installed. The
    // old placeholder carried fd -1, which pool shutdown then closed - and
    // closing an invalid descriptor is unreachable in Zig 0.15.2, i.e. a
    // crash instead of an error.
    const ep_refused = reg.getById("refused") orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.ConnectionFailed, pool.acquire(ep_refused, &cancel));
    try std.testing.expect(!pool.isConnected(ep_refused.id));

    // Password-file failure: the same clean retirement, before any connect.
    const ep_pwfile = reg.getById("pwfile") orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.AuthFailed, pool.acquire(ep_pwfile, &cancel));
    try std.testing.expect(!pool.isConnected(ep_pwfile.id));

    // The retired reservations hold no descriptor: releasing the leases and
    // tearing the pool down must not close an invalid fd.
    cancel.deinit();
    pool.deinit();
    h_pool.deinit();
    connections = null;
    helper_connections = null;
    global_registry = null;
}

test "cancelled-before-connect acquisition never opens a socket" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    // A counting listener: every connect the pool makes shows up here.
    var addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(.{});
    const Counter = struct {
        server: std.net.Server,
        stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        accepts: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

        fn run(self: *@This()) void {
            while (!self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = self.server.stream.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch break;
                if (rc == 0) continue;
                const conn = self.server.accept() catch break;
                _ = self.accepts.fetchAdd(1, .acq_rel);
                conn.stream.close();
            }
        }
    };
    var counter = Counter{ .server = listener };
    const tc = try std.Thread.spawn(.{}, Counter.run, .{&counter});
    defer {
        counter.stop.store(true, .release);
        tc.join();
        // Close the listener only after its thread is gone: the loop reads
        // the listener fd, and the descriptor must not leak on a pass.
        listener.deinit();
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var reg = try poolTestRegistry(allocator, &tmp, listener.listen_address.getPort());
    defer reg.deinit();

    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    errdefer pool.deinit();
    errdefer h_pool.deinit();
    setup(allocator, &reg, &pool, &h_pool);
    errdefer {
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    // Latch before the call: acquisition must fail closed without ever
    // connecting, and the reservation must retire cleanly.
    var cancel = CallCancel{};
    cancel.shutdownAll();
    const ep = reg.getById("t") orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.CallCancelled, pool.acquire(ep, &cancel));
    try std.testing.expect(!pool.isConnected(ep.id));
    try std.testing.expectEqual(@as(usize, 0), counter.accepts.load(.acquire));

    cancel.deinit();
    pool.deinit();
    h_pool.deinit();
    connections = null;
    helper_connections = null;
    global_registry = null;
}

test "cancellation during a delayed credential read never connects" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    // A counting listener: every connect the pool makes shows up here.
    var addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(.{});
    const Counter = struct {
        server: std.net.Server,
        stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        accepts: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

        fn run(self: *@This()) void {
            while (!self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = self.server.stream.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch break;
                if (rc == 0) continue;
                const conn = self.server.accept() catch break;
                _ = self.accepts.fetchAdd(1, .acq_rel);
                conn.stream.close();
            }
        }
    };
    var counter = Counter{ .server = listener };
    const tc = try std.Thread.spawn(.{}, Counter.run, .{&counter});
    var tc_joined = false;
    defer {
        counter.stop.store(true, .release);
        if (!tc_joined) tc.join();
        listener.deinit();
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A FIFO password file: readPassword blocks in open until a writer
    // shows up, so the test controls exactly when the credential read
    // completes - a slow or blocked credential read must not let a
    // cancelled call start a connect after its timeout.
    const tmp_real = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(tmp_real);
    const fifo_path = try std.fs.path.joinZ(allocator, &.{ tmp_real, "pw.fifo" });
    defer allocator.free(fifo_path);
    const mkfifo = struct {
        extern "c" fn mkfifo(pathname: [*:0]const u8, mode: std.posix.mode_t) i32;
    }.mkfifo;
    try std.testing.expectEqual(@as(i32, 0), mkfifo(fifo_path, 0o600));

    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"port\":{d},\"password_file\":\"{s}\",\"default\":true}}]}}",
        .{ listener.listen_address.getPort(), fifo_path },
    );
    defer allocator.free(cfg);
    try tmp.dir.writeFile(.{ .sub_path = "endpoints.json", .data = cfg });
    const cfg_path = try tmp.dir.realpathAlloc(allocator, "endpoints.json");
    defer allocator.free(cfg_path);
    var reg = try registry_mod.Registry.load(allocator, cfg_path);
    defer reg.deinit();

    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    errdefer pool.deinit();
    errdefer h_pool.deinit();
    setup(allocator, &reg, &pool, &h_pool);
    errdefer {
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    // The writer rendezvouses with the blocked reader, then waits for the
    // go signal before delivering the credential and closing the FIFO. If
    // the rendezvous window passes without a reader, the writer rescues a
    // late one instead of exiting: a worker that reaches the credential
    // open after the timeout must still be released, or the join wedges.
    // The worker sets done on every exit path, so the rescue always ends
    // when the worker does.
    const Writer = struct {
        path: [:0]const u8,
        rendezvous: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        go: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        worker_done: *std.atomic.Value(bool),

        fn run(self: *@This()) void {
            // Retry a non-blocking open: a WRONLY open of a FIFO succeeds
            // while a reader is present (or pending on it), and a failed
            // open returns at once, keeping every loop observable to go
            // and worker_done. The raw std.c.open keeps the ENXIO/ENOENT
            // retries quiet: std.posix.open maps unmapped errnos through
            // unexpected-errno tracing.
            const phase1_deadline = @as(i64, @intCast(std.time.milliTimestamp())) + 10_000;
            var fd: std.posix.fd_t = undefined;
            var opened = false;
            while (!self.go.load(.acquire) and !self.worker_done.load(.acquire)) {
                const rc = std.c.open(self.path, .{ .ACCMODE = .WRONLY, .NONBLOCK = true }, @as(std.c.mode_t, 0));
                if (rc >= 0) {
                    fd = @intCast(rc);
                    opened = true;
                    break;
                }
                if (@as(i64, @intCast(std.time.milliTimestamp())) >= phase1_deadline) break;
                std.Thread.sleep(1 * std.time.ns_per_ms);
            }
            if (opened) {
                self.rendezvous.store(true, .release);
                // Hold the open until go so the reader stays blocked on
                // the credential until the test releases it.
                while (!self.go.load(.acquire) and !self.worker_done.load(.acquire)) {
                    std.Thread.sleep(1 * std.time.ns_per_ms);
                }
                _ = std.posix.write(fd, "secret\n") catch {};
                std.posix.close(fd);
                return;
            }
            // Rescue: the rendezvous window passed without a reader (or go
            // arrived first). Wait for the latched release, then complete
            // any credential read the worker starts later, so a late open
            // can never wedge the join.
            while (!self.go.load(.acquire) and !self.worker_done.load(.acquire)) {
                std.Thread.sleep(1 * std.time.ns_per_ms);
            }
            if (self.worker_done.load(.acquire)) return;
            while (true) {
                const rc = std.c.open(self.path, .{ .ACCMODE = .WRONLY, .NONBLOCK = true }, @as(std.c.mode_t, 0));
                if (rc >= 0) {
                    fd = @intCast(rc);
                    _ = std.posix.write(fd, "secret\n") catch {};
                    std.posix.close(fd);
                    return;
                }
                if (self.worker_done.load(.acquire)) return;
                std.Thread.sleep(1 * std.time.ns_per_ms);
            }
        }
    };
    var worker_done = std.atomic.Value(bool).init(false);
    const ep = reg.getById("t") orelse return error.TestUnexpectedResult;
    var writer = Writer{ .path = fifo_path, .worker_done = &worker_done };
    const twr = try std.Thread.spawn(.{}, Writer.run, .{&writer});
    var writer_joined = false;
    defer {
        writer.go.store(true, .release);
        if (!writer_joined) twr.join();
    }

    // The worker's acquire blocks inside the credential read, past the
    // pre-connect cancellation check.
    var cancel = CallCancel{};
    var cancel_live = true;
    defer if (cancel_live) cancel.deinit();
    const worker = struct {
        fn run(p: *ConnectionPool, e: *const registry_mod.Endpoint, c: *CallCancel, out: *std.atomic.Value(i32), done: *std.atomic.Value(bool)) void {
            defer done.store(true, .release);
            if (p.acquire(e, c)) |_| {
                out.store(999, .release); // acquired: the test fails below
            } else |err| {
                out.store(@intFromError(err), .release);
            }
        }
    }.run;
    var result = std.atomic.Value(i32).init(-1);
    const twk = std.Thread.spawn(.{}, worker, .{ &pool, ep, &cancel, &result, &worker_done }) catch |err| {
        worker_done.store(true, .release); // no worker will reach the read
        return err;
    };

    // Wait for the rendezvous: the worker is now blocked in the credential
    // read, past the pre-connect check.
    var rendez_ok = true;
    const rd_deadline = @as(i64, @intCast(std.time.milliTimestamp())) + 10_000;
    while (!writer.rendezvous.load(.acquire)) {
        if (@as(i64, @intCast(std.time.milliTimestamp())) >= rd_deadline) {
            rendez_ok = false;
            break;
        }
        std.Thread.sleep(2 * std.time.ns_per_ms);
    }

    // Cancel while the read is pending, then release the credential read:
    // the post-read recheck must fail the call before any connect.
    cancel.shutdownAll();
    writer.go.store(true, .release);
    twk.join();
    twr.join();
    writer_joined = true;
    cancel.deinit();
    cancel_live = false;

    // Stop the counting thread, then drain the listener backlog directly:
    // a connect that raced the thread's counter must not slip past the
    // zero assertion.
    counter.stop.store(true, .release);
    tc.join();
    tc_joined = true;
    var stragglers: usize = 0;
    while (true) {
        var pfd = [_]std.posix.pollfd{.{
            .fd = listener.stream.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const rc = std.posix.poll(&pfd, 50) catch break;
        if (rc == 0) break;
        const conn = listener.accept() catch break;
        conn.stream.close();
        stragglers += 1;
    }

    try std.testing.expect(rendez_ok);
    try std.testing.expectEqual(@intFromError(error.CallCancelled), result.load(.acquire));
    // The recheck stopped the connect: the listener saw nothing, whether
    // the counting thread caught it or it was still queued in the backlog.
    try std.testing.expectEqual(@as(usize, 0), counter.accepts.load(.acquire) + stragglers);

    pool.deinit();
    h_pool.deinit();
    connections = null;
    helper_connections = null;
    global_registry = null;
}

test "cancellation during the RFB handshake retires the reservation" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    // A server that sends its version, reads the client's, then stalls:
    // the client blocks waiting for security types that never arrive.
    const StallServer = struct {
        listener: std.net.Server,
        thread: ?std.Thread = null,
        stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        client_version_read: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            // Bounded accept: observe stop between attempts so cleanup can
            // always join, even when no client ever connects.
            var conn: ?std.net.Server.Connection = null;
            while (conn == null and !self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = self.listener.stream.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch break;
                if (rc == 0) continue;
                conn = self.listener.accept() catch null;
            }
            const c = conn orelse return;
            defer c.stream.close();
            // Bound the peer read: the version exchange cannot wedge cleanup.
            const tv = std.posix.timeval{ .sec = 5, .usec = 0 };
            std.posix.setsockopt(c.stream.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
            c.stream.writeAll("RFB 003.008\n") catch return;
            var ver: [12]u8 = undefined;
            readExactStreamT(c.stream, &ver) catch return;
            self.client_version_read.store(true, .release);
            while (!self.stop.load(.acquire)) {
                std.Thread.sleep(5 * std.time.ns_per_ms);
            }
        }
    };
    var addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(.{});
    var stall = StallServer{ .listener = listener };
    stall.thread = try std.Thread.spawn(.{}, StallServer.run, .{&stall});
    errdefer {
        stall.stop.store(true, .release);
        stall.thread.?.join();
        listener.deinit();
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var reg = try poolTestRegistry(allocator, &tmp, listener.listen_address.getPort());
    defer reg.deinit();

    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    errdefer pool.deinit();
    errdefer h_pool.deinit();
    setup(allocator, &reg, &pool, &h_pool);
    errdefer {
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    const ep = reg.getById("t") orelse return error.TestUnexpectedResult;
    var cancel = CallCancel{};

    // The worker acquires: connect, publish, then block mid-handshake.
    const worker = struct {
        fn run(p: *ConnectionPool, e: *const registry_mod.Endpoint, c: *CallCancel, out: *std.atomic.Value(i32)) void {
            if (p.acquire(e, c)) |_| {
                out.store(999, .release); // acquired: the test fails below
            } else |err| {
                out.store(@intFromError(err), .release);
            }
        }
    }.run;
    var result = std.atomic.Value(i32).init(-1);
    const tw = try std.Thread.spawn(.{}, worker, .{ &pool, ep, &cancel, &result });

    // Wait until the client is blocked in the handshake, then cancel: the
    // shutdown unblocks the pending read and the call must fail as
    // cancelled, never as a healthy-looking connection.
    var stalled_ok = true;
    const stall_deadline = @as(i64, @intCast(std.time.milliTimestamp())) + 10_000;
    while (!stall.client_version_read.load(.acquire)) {
        if (@as(i64, @intCast(std.time.milliTimestamp())) >= stall_deadline) {
            stalled_ok = false;
            break;
        }
        std.Thread.sleep(2 * std.time.ns_per_ms);
    }
    cancel.shutdownAll();
    tw.join();
    cancel.deinit();

    try std.testing.expect(stalled_ok);
    try std.testing.expectEqual(@intFromError(error.CallCancelled), result.load(.acquire));
    try std.testing.expect(!pool.isConnected(ep.id));

    stall.stop.store(true, .release);
    stall.thread.?.join();
    listener.deinit();
    pool.deinit();
    h_pool.deinit();
    connections = null;
    helper_connections = null;
    global_registry = null;
}

test "helper publication recheck rejects a cancellation armed during connect" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;

    // Agent: accept one connection and hold the auth challenge (send
    // nothing). A client that reaches authenticate blocks here; a call
    // cancelled in the connect window must never get there.
    var addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var l = try addr.listen(.{ .reuse_address = true });
    defer l.deinit();
    const Agent = struct {
        server: std.net.Server,
        stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        eof: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            // Bounded accept: observe stop between attempts so cleanup can
            // always join, even when no client ever connects.
            var conn: ?std.net.Server.Connection = null;
            while (conn == null and !self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = self.server.stream.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch break;
                if (rc == 0) continue;
                conn = self.server.accept() catch null;
            }
            const c = conn orelse return;
            // The accepted stream closes on every exit path, the expected
            // EOF included: the descriptor must not leak on a pass.
            defer c.stream.close();
            // Bounded reads: a client that never closes cannot wedge the
            // test's join on stop.
            const tv = std.posix.timeval{ .sec = 1, .usec = 0 };
            std.posix.setsockopt(c.stream.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
            var buf: [64]u8 = undefined;
            while (!self.stop.load(.acquire)) {
                const n = c.stream.read(&buf) catch continue;
                if (n == 0) {
                    self.eof.store(true, .release);
                    return;
                }
            }
        }
    };
    var agent = Agent{ .server = l };
    const ta = try std.Thread.spawn(.{}, Agent.run, .{&agent});
    defer {
        agent.stop.store(true, .release);
        ta.join();
    }

    // The gate arms the cancellation exactly inside the connect window:
    // the first two abort checks (call entry, pre-connect) pass; the
    // publication recheck parks until the test sets the latch, so the
    // cancellation provably lands after the last pre-connect check.
    const Gate = struct {
        calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        parked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        release: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn check(ctx: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const n = self.calls.fetchAdd(1, .acq_rel);
            if (n < 2) return false;
            self.parked.store(true, .release);
            while (!self.release.load(.acquire)) {
                std.Thread.sleep(1 * std.time.ns_per_ms);
            }
            return self.cancelled.load(.acquire);
        }
    };
    var gate = Gate{};

    var conn = try helper.HelperConnection.init(allocator, "127.0.0.1", l.listen_address.getPort(), "secret");
    defer conn.deinit();

    const WorkerResult = struct {
        const pending: u8 = 0;
        const cancelled: u8 = 1;
        const other: u8 = 2;
    };
    var result = std.atomic.Value(u8).init(WorkerResult.pending);
    const worker = struct {
        fn run(c: *helper.HelperConnection, g: *Gate, out: *std.atomic.Value(u8)) void {
            const r = c.callAbort("{\"cmd\":\"ping\"}", 0, Gate.check, @ptrCast(g));
            if (r) |_| {
                out.store(WorkerResult.other, .release);
            } else |err| {
                out.store(if (err == error.CallCancelled) WorkerResult.cancelled else WorkerResult.other, .release);
            }
        }
    }.run;
    const tw = try std.Thread.spawn(.{}, worker, .{ &conn, &gate, &result });

    // The worker parks in the publication recheck with the socket live.
    // If the recheck is missing, the worker goes straight into blocking
    // authentication and never parks: shut the connection down to unblock
    // it, join, and fail the test instead of hanging.
    const park_deadline = @as(i64, @intCast(std.time.milliTimestamp())) + 5_000;
    while (!gate.parked.load(.acquire)) {
        if (@as(i64, @intCast(std.time.milliTimestamp())) >= park_deadline) {
            conn.shutdown();
            tw.join();
            return error.TestUnexpectedResult;
        }
        std.Thread.sleep(2 * std.time.ns_per_ms);
    }
    gate.cancelled.store(true, .release);
    gate.release.store(true, .release);
    tw.join();

    // The call fails as cancelled: the recheck caught the latch and the
    // just-published socket was closed instead of entering authentication.
    try std.testing.expectEqual(@as(u8, WorkerResult.cancelled), result.load(.acquire));
    const eof_deadline = @as(i64, @intCast(std.time.milliTimestamp())) + 5_000;
    while (!agent.eof.load(.acquire)) {
        if (@as(i64, @intCast(std.time.milliTimestamp())) >= eof_deadline) {
            return error.TestUnexpectedResult;
        }
        std.Thread.sleep(5 * std.time.ns_per_ms);
    }
}

test "dead leased client is replaced and freed by its last release" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    // Two connections: call A's client and the replacement call B gets.
    // The fixture retains the handshaken peers and closes them after the
    // pool is torn down.
    var fx = try RfbHoldFixture.init(2);
    defer fx.close();
    try fx.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var reg = try poolTestRegistry(allocator, &tmp, fx.listener.listen_address.getPort());
    defer reg.deinit();

    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    errdefer pool.deinit();
    errdefer h_pool.deinit();
    setup(allocator, &reg, &pool, &h_pool);
    errdefer {
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    var cancel_a = CallCancel{};
    var cancel_b = CallCancel{};

    // Call A acquires and leases.
    beginCallTracking(&cancel_a);
    const client_a = try getClient(null);
    try std.testing.expectEqual(@as(u32, 2), client_a.pool_refs);

    // The connection dies; call A still holds the pointer (it is leased).
    client_a.disconnect();
    try std.testing.expect(!client_a.connected.load(.acquire));

    // Call B must not be handed the dead leased client: the pool replaces the
    // map slot with a fresh client and leaves the old one to call A.
    beginCallTracking(&cancel_b);
    const client_b = try getClient(null);
    try std.testing.expect(client_b != client_a);
    try std.testing.expect(client_b.connected.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), client_a.pool_refs); // A's lease only
    try std.testing.expectEqual(@as(u32, 2), client_b.pool_refs); // map + B's lease

    // Call A releases: the old client's last reference drops and it is freed.
    // The testing allocator reports a leak or a double-free if the replace or
    // release accounting is wrong.
    beginCallTracking(null);
    cancel_a.deinit();

    cancel_b.deinit();
    pool.deinit();
    h_pool.deinit();
    connections = null;
    helper_connections = null;
    global_registry = null;
    // fx.close() (deferred, runs last) closes the retained peers after the
    // pool teardown.
}

test "latched cancellation retires the generation and a fresh call exchanges data" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    // Two connections: call A's client and the fresh client call B gets
    // after the cancellation retired the first generation.
    var fx = try RfbHoldFixture.init(2);
    defer fx.close();
    try fx.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var reg = try poolTestRegistry(allocator, &tmp, fx.listener.listen_address.getPort());
    defer reg.deinit();

    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    errdefer pool.deinit();
    errdefer h_pool.deinit();
    setup(allocator, &reg, &pool, &h_pool);
    errdefer {
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    var cancel_a = CallCancel{};
    var cancel_b = CallCancel{};

    // Call A acquires and leases.
    beginCallTracking(&cancel_a);
    const client_a = try getClient(null);

    // The R6 timeout latches cancellation and shuts down the sockets. The
    // shutdown retires the client's generation: it is marked disconnected,
    // so the pool replaces it instead of handing the dead socket out.
    cancel_a.shutdownAll();
    try std.testing.expect(cancel_a.isCancelled());
    try std.testing.expect(!client_a.connected.load(.acquire));

    // A latched call can no longer acquire, even though the endpoint is up.
    try std.testing.expectError(error.CallCancelled, getClient(null));

    // The latch is per call: once call A's record is released, a fresh call
    // can acquire the same endpoint again — and gets a live client, not the
    // retired generation.
    cancel_a.deinit();
    beginCallTracking(&cancel_b);
    const fresh = try getClient(null);
    try std.testing.expect(fresh != client_a);
    try std.testing.expect(fresh.connected.load(.acquire));
    // Real I/O on the fresh client: the handshake received the server's
    // geometry, and a pointer event writes to the live socket.
    try std.testing.expectEqual(@as(u16, 8), fresh.width);
    try std.testing.expectEqual(@as(u16, 8), fresh.height);
    try fresh.sendPointerEvent(3, 4, 0);

    beginCallTracking(null);
    cancel_b.deinit();
    pool.deinit();
    h_pool.deinit();
    connections = null;
    helper_connections = null;
    global_registry = null;
    // fx.close() (deferred, runs last) closes the retained peers after the
    // pool teardown.
}

// ---- Input-replay regression tests ----
// A command that reached the agent with a lost or late reply must surface,
// never be replayed through the RFB input path (which would run it twice).

test "helper input lost reply is unknown and missing helper is pre-send" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    // half-reply helper: delivers the request, then EOF before the newline.
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var h_listener = try h_addr.listen(.{});
    defer h_listener.deinit();
    const h_thread = try std.Thread.spawn(.{}, halfReplyHelperThread, .{h_listener});

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"helper_port\":{d},\"default\":true}},{{\"id\":\"nohelper\",\"host\":\"127.0.0.1\"}}]}}",
        .{h_listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    try tmp.dir.writeFile(.{ .sub_path = "endpoints.json", .data = cfg });
    const cfg_path = try tmp.dir.realpathAlloc(allocator, "endpoints.json");
    defer allocator.free(cfg_path);
    var reg = try registry_mod.Registry.load(allocator, cfg_path);
    defer reg.deinit();

    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    errdefer pool.deinit();
    errdefer h_pool.deinit();
    setup(allocator, &reg, &pool, &h_pool);
    errdefer {
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // A delivered command whose reply is lost is .unknown, never a pre-send
    // failure (which would permit an RFB replay).
    {
        const args = try testArgs(arena.allocator(), "{\"endpoint\":\"t\"}");
        const outcome = tryHelperInput(allocator, args, "mouse_click", "\"x\":1,\"y\":2");
        switch (outcome) {
            .unknown => |e| try std.testing.expect(e == error.AmbiguousReply),
            else => return error.TestUnexpectedResult,
        }
    }

    // No helper configured: the request is never written, so this is a
    // pre-send failure and an RFB fallback stays allowed.
    {
        const args = try testArgs(arena.allocator(), "{\"endpoint\":\"nohelper\"}");
        const outcome = tryHelperInput(allocator, args, "mouse_click", "\"x\":1,\"y\":2");
        switch (outcome) {
            .pre_send_failure => {},
            else => return error.TestUnexpectedResult,
        }
    }

    h_pool.deinit();
    pool.deinit();
    h_thread.join();
    connections = null;
    helper_connections = null;
    global_registry = null;
}

test "delivered input with a lost reply is not replayed over RFB" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    // half-reply helper: delivers the mouse_move request, then EOF before the
    // newline, so the outcome is unknown.
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var h_listener = try h_addr.listen(.{});
    defer h_listener.deinit();
    const h_thread = try std.Thread.spawn(.{}, halfReplyHelperThread, .{h_listener});

    // The RFB port is closed: a replay over RFB would fail to connect and
    // surface a connection error instead of the "reply was lost" result.
    var rfb_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var rfb_listener = try rfb_addr.listen(.{});
    const rfb_port = rfb_listener.listen_address.getPort();
    rfb_listener.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"port\":{d},\"helper_port\":{d},\"default\":true}}]}}",
        .{ rfb_port, h_listener.listen_address.getPort() },
    );
    defer allocator.free(cfg);
    try tmp.dir.writeFile(.{ .sub_path = "endpoints.json", .data = cfg });
    const cfg_path = try tmp.dir.realpathAlloc(allocator, "endpoints.json");
    defer allocator.free(cfg_path);
    var reg = try registry_mod.Registry.load(allocator, cfg_path);
    defer reg.deinit();

    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    errdefer pool.deinit();
    errdefer h_pool.deinit();
    setup(allocator, &reg, &pool, &h_pool);
    errdefer {
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    // Tools run against a per-call arena in production; the error result's
    // text is a static string, so the arena owns the whole result and there
    // is nothing to free individually.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const args = try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"endpoint\":\"t\"}");
    // If the tool replayed the input over RFB it would fail on the closed
    // port and propagate an error here instead of returning a result.
    const r = try toolMoveMouse(arena.allocator(), args);
    try std.testing.expect(std.mem.indexOf(u8, resultText(r), "reply was lost") != null);

    h_pool.deinit();
    pool.deinit();
    h_thread.join();
    connections = null;
    helper_connections = null;
    global_registry = null;
}

// ---- Calibration lifecycle regression tests ----
// pending_cal outlives individual tool calls, but each call runs in its own
// arena (server.zig ToolCtx). Everything pending_cal owns must be allocated
// from global_allocator; a submit-arena-owned solution crashed commit with a
// use-after-free/double-free once the submit arena was torn down.

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

fn calTestRegistry(a: std.mem.Allocator, tmp: *std.testing.TmpDir) !registry_mod.Registry {
    try tmp.dir.writeFile(.{
        .sub_path = "endpoints.json",
        .data =
        \\{"endpoints":[{"id":"test-ep","host":"127.0.0.1","default":true}]}
        ,
    });
    const path = try tmp.dir.realpathAlloc(a, "endpoints.json");
    defer a.free(path);
    return registry_mod.Registry.load(a, path);
}

/// Registry with a single default endpoint "t" pointing at the given RFB
/// port (no helper). Used by the connection-pool and cancellation tests.
fn poolTestRegistry(a: std.mem.Allocator, tmp: *std.testing.TmpDir, rfb_port: u16) !registry_mod.Registry {
    const cfg = try std.fmt.allocPrint(
        a,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"port\":{d},\"default\":true}}]}}",
        .{rfb_port},
    );
    defer a.free(cfg);
    try tmp.dir.writeFile(.{ .sub_path = "endpoints.json", .data = cfg });
    const path = try tmp.dir.realpathAlloc(a, "endpoints.json");
    defer a.free(path);
    return registry_mod.Registry.load(a, path);
}

/// Registry loaded from an explicit endpoints JSON (tests that need more
/// than the default single endpoint).
fn poolTestRegistryJson(a: std.mem.Allocator, tmp: *std.testing.TmpDir, json: []const u8) !registry_mod.Registry {
    try tmp.dir.writeFile(.{ .sub_path = "endpoints.json", .data = json });
    const path = try tmp.dir.realpathAlloc(a, "endpoints.json");
    defer a.free(path);
    return registry_mod.Registry.load(a, path);
}

fn calTestPending(a: std.mem.Allocator, defs: []const struct { id: []const u8, fx: u16, fy: u16 }) !void {
    const markers = try a.alloc(CalMarker, defs.len);
    for (defs, 0..) |d, i| markers[i] = .{ .id = try a.dupe(u8, d.id), .fb_x = d.fx, .fb_y = d.fy };
    pending_cal = .{
        .endpoint_id = try a.dupe(u8, "test-ep"),
        .width = 1920,
        .height = 1080,
        .rounds = 1,
        .markers = markers,
    };
}

fn calTestText(result: JsonValue) []const u8 {
    return result.object.get("content").?.array.items[0].object.get("text").?.string;
}

test "calibrate submit+commit survive per-call arena teardown" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    // No pool may exist: this test expects getClient to fail closed.
    connections = null;
    helper_connections = null;
    const a = std.testing.allocator;
    global_allocator = a;
    cal.setClientIdentity("calregress", "1.0");
    defer cal.resetClientIdentity();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var reg = try calTestRegistry(a, &tmp);
    defer reg.deinit();
    global_registry = &reg;
    defer global_registry = null;

    // Redirect the calibration store into the test tmp dir
    try tmp.dir.makeDir("xdg");
    const tmp_path = try tmp.dir.realpathAlloc(a, ".");
    defer a.free(tmp_path);
    const xdg = try std.fmt.allocPrintSentinel(a, "{s}/xdg", .{tmp_path}, 0);
    defer a.free(xdg);
    // Restore XDG_CONFIG_HOME afterwards, including when it was already set.
    const prev_xdg = std.process.getEnvVarOwned(a, "XDG_CONFIG_HOME") catch null;
    try std.testing.expectEqual(@as(c_int, 0), setenv("XDG_CONFIG_HOME", xdg.ptr, 1));
    defer {
        _ = unsetenv("XDG_CONFIG_HOME");
        if (prev_xdg) |v| {
            // setenv needs a sentinel-terminated copy; a failed alloc here
            // only means the pre-existing value is not restored.
            const vz = std.fmt.allocPrintSentinel(a, "{s}", .{v}, 0) catch null;
            if (vz) |z| {
                _ = setenv("XDG_CONFIG_HOME", z.ptr, 1);
                a.free(z);
            }
            a.free(v);
        }
    }

    try calTestPending(a, &.{
        .{ .id = "M1", .fx = 100, .fy = 100 },
        .{ .id = "M2", .fx = 200, .fy = 100 },
        .{ .id = "M3", .fx = 100, .fy = 200 },
    });
    defer calResetPendingP(); // no-op once commit has reset

    // Submit in request arena #1, then tear it down like the server does
    var arena1 = std.heap.ArenaAllocator.init(a);
    const submit_args = try testArgs(arena1.allocator(),
        \\{"action":"submit","samples":[{"id":"M1","x":10,"y":10},{"id":"M2","x":20,"y":10},{"id":"M3","x":10,"y":20}]}
    );
    const submit_result = try toolCalibrate(arena1.allocator(), submit_args);
    try std.testing.expect(std.mem.startsWith(u8, calTestText(submit_result), "Calibration fit OK"));
    arena1.deinit();

    // The stored solution must still be intact after the submit arena is gone
    const sol = pending_cal.?.solution.?;
    try std.testing.expectEqual(@as(usize, 3), sol.residuals.len);
    for (sol.residuals) |r| try std.testing.expectEqual(@as(f64, 0), r);
    try std.testing.expectApproxEqAbs(@as(f64, 10), sol.x_a, 1e-9);

    // Commit in request arena #2; reset must free the solution exactly once
    var arena2 = std.heap.ArenaAllocator.init(a);
    defer arena2.deinit();
    const commit_args = try testArgs(arena2.allocator(), "{\"action\":\"commit\"}");
    const commit_result = try toolCalibrate(arena2.allocator(), commit_args);
    try std.testing.expect(std.mem.startsWith(u8, calTestText(commit_result), "Calibration saved"));
    try std.testing.expect(pending_cal == null);
}

test "calibrate refine round reads residuals before freeing them" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    // No pool may exist: this test expects getClient to fail closed.
    connections = null;
    helper_connections = null;
    const a = std.testing.allocator;
    global_allocator = a;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var reg = try calTestRegistry(a, &tmp);
    defer reg.deinit();
    global_registry = &reg;
    defer global_registry = null;

    try calTestPending(a, &.{
        .{ .id = "M1", .fx = 100, .fy = 100 },
        .{ .id = "M2", .fx = 200, .fy = 100 },
        .{ .id = "M3", .fx = 100, .fy = 200 },
        .{ .id = "M4", .fx = 200, .fy = 200 },
    });
    defer calResetPendingP();

    // Poor fit (rmse > 4px) enters the refine branch, which ranks markers by
    // residual, frees the solution, then fails at getClient (no pool in unit
    // tests). The error path must not leak or double-free the residuals.
    var arena = std.heap.ArenaAllocator.init(a);
    const args = try testArgs(arena.allocator(),
        \\{"action":"submit","samples":[{"id":"M1","x":10,"y":10},{"id":"M2","x":20,"y":10},{"id":"M3","x":10,"y":20},{"id":"M4","x":25,"y":25}]}
    );
    try std.testing.expectError(error.ConnectionFailed, toolCalibrate(arena.allocator(), args));
    arena.deinit();

    try std.testing.expectEqual(@as(u32, 2), pending_cal.?.rounds);
    try std.testing.expect(pending_cal.?.markers.len > 4);
    try std.testing.expect(pending_cal.?.solution == null);
    calResetPendingP();
}

test "calibrate resubmit replaces the solution and refine invalidates it" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    // No pool may exist: this test expects getClient to fail closed.
    connections = null;
    helper_connections = null;
    const a = std.testing.allocator;
    global_allocator = a;
    cal.setClientIdentity("calresubmit", "1.0");
    defer cal.resetClientIdentity();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var reg = try calTestRegistry(a, &tmp);
    defer reg.deinit();
    global_registry = &reg;
    defer global_registry = null;

    // Redirect the calibration store into the test tmp dir
    try tmp.dir.makeDir("xdg");
    const tmp_path = try tmp.dir.realpathAlloc(a, ".");
    defer a.free(tmp_path);
    const xdg = try std.fmt.allocPrintSentinel(a, "{s}/xdg", .{tmp_path}, 0);
    defer a.free(xdg);
    const prev_xdg = std.process.getEnvVarOwned(a, "XDG_CONFIG_HOME") catch null;
    try std.testing.expectEqual(@as(c_int, 0), setenv("XDG_CONFIG_HOME", xdg.ptr, 1));
    defer {
        _ = unsetenv("XDG_CONFIG_HOME");
        if (prev_xdg) |v| {
            // setenv needs a sentinel-terminated copy; a failed alloc here
            // only means the pre-existing value is not restored.
            const vz = std.fmt.allocPrintSentinel(a, "{s}", .{v}, 0) catch null;
            if (vz) |z| {
                _ = setenv("XDG_CONFIG_HOME", z.ptr, 1);
                a.free(z);
            }
            a.free(v);
        }
    }

    try calTestPending(a, &.{
        .{ .id = "M1", .fx = 100, .fy = 100 },
        .{ .id = "M2", .fx = 200, .fy = 100 },
        .{ .id = "M3", .fx = 100, .fy = 200 },
    });
    defer calResetPendingP();

    // First submit: exact fit, solution stored.
    var arena1 = std.heap.ArenaAllocator.init(a);
    const args1 = try testArgs(arena1.allocator(),
        \\{"action":"submit","samples":[{"id":"M1","x":10,"y":10},{"id":"M2","x":20,"y":10},{"id":"M3","x":10,"y":20}]}
    );
    const r1 = try toolCalibrate(arena1.allocator(), args1);
    try std.testing.expect(std.mem.startsWith(u8, calTestText(r1), "Calibration fit OK"));
    arena1.deinit();

    // Second submit, a different but still exact observation set: the stored
    // solution is replaced and the old residuals released (the testing
    // allocator would report them as leaked otherwise).
    var arena2 = std.heap.ArenaAllocator.init(a);
    const args2 = try testArgs(arena2.allocator(),
        \\{"action":"submit","samples":[{"id":"M1","x":5,"y":5},{"id":"M2","x":25,"y":5},{"id":"M3","x":5,"y":25}]}
    );
    const r2 = try toolCalibrate(arena2.allocator(), args2);
    try std.testing.expect(std.mem.startsWith(u8, calTestText(r2), "Calibration fit OK"));
    arena2.deinit();
    try std.testing.expect(pending_cal.?.solution != null);

    // A poor fit (M3 observed at (5,10) breaks the affine map) enters the
    // refine branch: the stored solution is stale for the accumulated
    // samples and must no longer be committable. getClient fails in unit
    // tests (no pool), but the invalidation already ran.
    var arena3 = std.heap.ArenaAllocator.init(a);
    const args3 = try testArgs(arena3.allocator(),
        \\{"action":"submit","samples":[{"id":"M1","x":0,"y":0},{"id":"M2","x":10,"y":0},{"id":"M3","x":5,"y":10}]}
    );
    try std.testing.expectError(error.ConnectionFailed, toolCalibrate(arena3.allocator(), args3));
    arena3.deinit();
    try std.testing.expect(pending_cal.?.solution == null);
    try std.testing.expectEqual(@as(u32, 2), pending_cal.?.rounds);
}

test "degenerate resubmit invalidates the stale fit" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    // No pool may exist: this test expects getClient to fail closed.
    connections = null;
    helper_connections = null;
    const a = std.testing.allocator;
    global_allocator = a;
    cal.setClientIdentity("caldegenerate", "1.0");
    defer cal.resetClientIdentity();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var reg = try calTestRegistry(a, &tmp);
    defer reg.deinit();
    global_registry = &reg;
    defer global_registry = null;

    // Redirect the calibration store into the test tmp dir
    try tmp.dir.makeDir("xdg");
    const tmp_path = try tmp.dir.realpathAlloc(a, ".");
    defer a.free(tmp_path);
    const xdg = try std.fmt.allocPrintSentinel(a, "{s}/xdg", .{tmp_path}, 0);
    defer a.free(xdg);
    const prev_xdg = std.process.getEnvVarOwned(a, "XDG_CONFIG_HOME") catch null;
    try std.testing.expectEqual(@as(c_int, 0), setenv("XDG_CONFIG_HOME", xdg.ptr, 1));
    defer {
        _ = unsetenv("XDG_CONFIG_HOME");
        if (prev_xdg) |v| {
            // setenv needs a sentinel-terminated copy; a failed alloc here
            // only means the pre-existing value is not restored.
            const vz = std.fmt.allocPrintSentinel(a, "{s}", .{v}, 0) catch null;
            if (vz) |z| {
                _ = setenv("XDG_CONFIG_HOME", z.ptr, 1);
                a.free(z);
            }
            a.free(v);
        }
    }

    try calTestPending(a, &.{
        .{ .id = "M1", .fx = 100, .fy = 100 },
        .{ .id = "M2", .fx = 200, .fy = 100 },
        .{ .id = "M3", .fx = 100, .fy = 200 },
    });
    defer calResetPendingP();

    // First submit: an exact fit, solution stored.
    var arena1 = std.heap.ArenaAllocator.init(a);
    const args1 = try testArgs(arena1.allocator(),
        \\{"action":"submit","samples":[{"id":"M1","x":10,"y":10},{"id":"M2","x":20,"y":10},{"id":"M3","x":10,"y":20}]}
    );
    const r1 = try toolCalibrate(arena1.allocator(), args1);
    try std.testing.expect(std.mem.startsWith(u8, calTestText(r1), "Calibration fit OK"));
    arena1.deinit();
    try std.testing.expect(pending_cal.?.solution != null);

    // Resubmit with identical observations: degenerate, so solve returns null.
    // The stored fit is stale for these observations and must be dropped even
    // though no new solution is stored; otherwise it would stay committable
    // against samples the last response rejected.
    var arena2 = std.heap.ArenaAllocator.init(a);
    const args2 = try testArgs(arena2.allocator(),
        \\{"action":"submit","samples":[{"id":"M1","x":10,"y":10},{"id":"M2","x":10,"y":10},{"id":"M3","x":10,"y":10}]}
    );
    const r2 = try toolCalibrate(arena2.allocator(), args2);
    try std.testing.expect(std.mem.indexOf(u8, calTestText(r2), "degenerate") != null);
    arena2.deinit();
    try std.testing.expect(pending_cal.?.solution == null);

    // Commit must refuse: nothing is committable.
    var arena3 = std.heap.ArenaAllocator.init(a);
    const args3 = try testArgs(arena3.allocator(), "{\"action\":\"commit\"}");
    const r3 = try toolCalibrate(arena3.allocator(), args3);
    try std.testing.expect(std.mem.indexOf(u8, calTestText(r3), "no solved transform") != null);
    arena3.deinit();
}

fn testArgs(arena: std.mem.Allocator, json: []const u8) !?JsonValue {
    return try std.json.parseFromSliceLeaky(JsonValue, arena, json, .{});
}

fn testRequestId(req: []const u8) i64 {
    const marker = "\"id\":";
    const pos = std.mem.indexOf(u8, req, marker) orelse return 0;
    var i = pos + marker.len;
    var value: i64 = 0;
    var digits: usize = 0;
    while (i < req.len) : (i += 1) {
        const ch = req[i];
        if (ch < '0' or ch > '9') break;
        value = value * 10 + (ch - '0');
        digits += 1;
        if (value > 2147483647) return 0;
    }
    if (digits == 0) return 0;
    if (i < req.len and req[i] != ',' and req[i] != '}') return 0;
    return value;
}

const TestV2CapsConfig = struct {
    version: []const u8 = "0.9.0",
    commands: []const u8,
    native: []const u8,
    families: []const u8,
    features: []const u8 = "\"command_families\"",
    monitors: []const u8 = "[{\"x\":0,\"y\":0,\"w\":1920,\"h\":1080,\"primary\":true}]",
    locked: bool = false,
    notifications: []const u8 = "",
};

fn testV2Caps(allocator: std.mem.Allocator, config: TestV2CapsConfig) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{{\"status\":\"ok\",\"data\":{{\"version\":\"{s}\",\"protocol\":2," ++
            "\"port\":9800,\"bind\":\"0.0.0.0\",\"auth_enabled\":false,\"pid\":4242," ++
            "\"image_path\":\"C:\\\\WinMCP\\\\winmcp.exe\"," ++
            "\"native\":[{s}],\"commands\":[{s}],\"protocol_min\":1," ++
            "\"auth_mode\":\"none\",\"auth_modes\":[\"none\",\"vnc-des\"]," ++
            "\"features\":[{s}]," ++
            "\"session\":{{\"id\":1,\"state\":\"active\",\"interactive\":true,\"locked\":\"{s}\"}}," ++
            "\"integrity\":\"medium\",\"monitors\":{s},\"monitors_complete\":true," ++
            "\"dpi\":96,\"dpi_known\":true," ++
            "\"command_families\":{{{s}}}{s}}}}}\n",
        .{
            config.version,
            config.native,
            config.commands,
            config.features,
            if (config.locked) "locked" else "unlocked",
            config.monitors,
            config.families,
            config.notifications,
        },
    );
}

test "vnc_browser dispatches Marionette actions to agent commands" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{ .listener = try h_addr.listen(.{}) };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const nav = try handleTool(arena.allocator(), "vnc_browser", try testArgs(arena.allocator(), "{\"action\":\"navigate\",\"url\":\"https://example.test/\",\"timeout_ms\":5000}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(nav), "\"status\":\"ok\"") != null);
    const nav_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, nav_req, "\"command\":\"browser_navigate\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, nav_req, "\"url\":\"https://example.test/\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, nav_req, "\"timeout_ms\":5000") != null);

    const click = try handleTool(arena.allocator(), "vnc_browser", try testArgs(arena.allocator(), "{\"action\":\"click\",\"element\":\"el-1\",\"timeout_ms\":20000}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(click), "\"status\":\"ok\"") != null);
    const click_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, click_req, "\"command\":\"browser_click\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, click_req, "\"element\":\"el-1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, click_req, "\"timeout_ms\":20000") != null);

    const typed = try handleTool(arena.allocator(), "vnc_browser", try testArgs(arena.allocator(), "{\"action\":\"type\",\"element\":\"el-2\",\"text\":\"hello\"}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(typed), "\"status\":\"ok\"") != null);
    const type_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, type_req, "\"command\":\"browser_type\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, type_req, "\"element\":\"el-2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, type_req, "\"text\":\"hello\"") != null);

    const reset = try handleTool(arena.allocator(), "vnc_browser", try testArgs(arena.allocator(), "{\"action\":\"reset\"}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(reset), "\"status\":\"ok\"") != null);
    try std.testing.expect(agent.findRequest("\"command\":\"browser_reset\"") != null);

    const bad = try handleTool(arena.allocator(), "vnc_browser", try testArgs(arena.allocator(), "{\"action\":\"bogus\"}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(bad), "unknown action") != null);
    const missing = try handleTool(arena.allocator(), "vnc_browser", try testArgs(arena.allocator(), "{}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(missing), "'action' is required") != null);
}

test "devtools tools map to agent rdp_* commands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectEqualStrings("rdp_console", (try rdpPlan("vnc_browser_console", null)).command);
    try std.testing.expectEqualStrings("rdp_network", (try rdpPlan("vnc_browser_network", try testArgs(a, "{\"since\":3}"))).command);
    try std.testing.expectEqualStrings("rdp_network_detail", (try rdpPlan("vnc_browser_network", try testArgs(a, "{\"seq\":3}"))).command);
    try std.testing.expectEqualStrings("rdp_network_detail", (try rdpPlan("vnc_browser_network", try testArgs(a, "{\"resource_id\":1e10}"))).command);
    try std.testing.expectEqualStrings("rdp_state", (try rdpPlan("vnc_browser_devtools", null)).command);

    const back = try rdpPlan("vnc_browser_devtools", try testArgs(a, "{\"action\":\"back\"}"));
    try std.testing.expectEqualStrings("rdp_navigate", back.command);
    try std.testing.expectEqualStrings("\"history\":\"back\"", back.fixed.?);
    try std.testing.expectEqualStrings("url", (try rdpPlan("vnc_browser_devtools", try testArgs(a, "{\"action\":\"navigate\"}"))).required.?);

    try std.testing.expectError(error.InvalidAction, rdpPlan("vnc_browser_devtools", try testArgs(a, "{\"action\":\"nope\"}")));
    try std.testing.expectError(error.NotDevtools, rdpPlan("vnc_browser_eval", null));
}

test "devtools deadlines scale with timeout_ms and request count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expect(devtoolsTimeoutSecs("vnc_screenshot", null) == null);
    // 15 s default x 6 requests + 15 s margin
    try std.testing.expectEqual(@as(?u32, 105), devtoolsTimeoutSecs("vnc_browser_console", null));
    // navigate defaults to 30 s per request
    try std.testing.expectEqual(@as(?u32, 195), devtoolsTimeoutSecs("vnc_browser_devtools", try testArgs(a, "{\"action\":\"navigate\",\"url\":\"x\"}")));
    // detail: 20 s x 30 requests + 15, under the 900 s cap
    try std.testing.expectEqual(@as(?u32, 615), devtoolsTimeoutSecs("vnc_browser_network", try testArgs(a, "{\"seq\":1,\"timeout_ms\":20000}")));
    try std.testing.expectEqual(@as(?u32, 900), devtoolsTimeoutSecs("vnc_browser_network", try testArgs(a, "{\"seq\":1,\"timeout_ms\":120000}")));
    // timeout_ms is clamped like the agent clamps it
    try std.testing.expectEqual(@as(?u32, 21), devtoolsTimeoutSecs("vnc_browser_console", try testArgs(a, "{\"timeout_ms\":5}")));

    // dom: the budget scales with the per-node selector requests the agent
    // runs (selectors default on; a single query matches at most one node)
    try std.testing.expectEqual(@as(?u32, 135), devtoolsTimeoutSecs("vnc_browser_dom", try testArgs(a, "{\"selector\":\"h1\"}")));
    // all=true with the default limit of 20: 6 base + 1 items + 2*20 selectors
    try std.testing.expectEqual(@as(?u32, 720), devtoolsTimeoutSecs("vnc_browser_dom", try testArgs(a, "{\"selector\":\"p\",\"all\":true}")));
    // selectors off: no per-node requests
    try std.testing.expectEqual(@as(?u32, 105), devtoolsTimeoutSecs("vnc_browser_dom", try testArgs(a, "{\"selector\":\"p\",\"selectors\":false}")));
    // schema-max all=true: the derived budget exceeds the 900 s transport cap
    try std.testing.expectEqual(@as(?u32, 900), devtoolsTimeoutSecs("vnc_browser_dom", try testArgs(a, "{\"selector\":\"*\",\"all\":true,\"limit\":200}")));
    // html=true with the default 64 KiB cap: outerHTML plus one longString
    // chunk on top of the selector budget (6 base + 2 selectors + 2).
    try std.testing.expectEqual(@as(?u32, 165), devtoolsTimeoutSecs("vnc_browser_dom", try testArgs(a, "{\"selector\":\"h1\",\"html\":true}")));
    // schema-max html_max with selectors off: outerHTML plus 16 chunk
    // requests (the agent fetches at most 512 KiB per substring request).
    try std.testing.expectEqual(@as(?u32, 360), devtoolsTimeoutSecs("vnc_browser_dom", try testArgs(a, "{\"selector\":\"h1\",\"html\":true,\"selectors\":false,\"html_max\":8388608}")));
}

test "agent-only endpoint refuses RFB acquisition" {
    var pool = ConnectionPool.init(std.testing.allocator);
    defer pool.deinit();
    const ep = registry_mod.Endpoint{
        .id = "agentonly",
        .host = "127.0.0.1",
        .port = 0,
        .has_vnc = false,
        .helper_port = 9800,
    };
    try std.testing.expectError(error.VncNotConfigured, pool.acquire(&ep, null));
}

fn agentOnlyConfig(a: std.mem.Allocator, helper_port: u16) ![]u8 {
    return std.fmt.allocPrint(
        a,
        "{{\"endpoints\":[{{\"id\":\"agent\",\"host\":\"127.0.0.1\",\"default\":true,\"protocols\":{{\"winmcp\":{{\"port\":" ++
            "{d}" ++ "}}}}}}]}}",
        .{helper_port},
    );
}

test "agent-first scroll/paste/clipboard/click work on agent-only endpoint" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const jpeg = try makeTestJpeg(allocator, 0, 0);
    defer allocator.free(jpeg.response);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .screenshot_resp = jpeg.response,
    };
    defer agent.close();
    try agent.start();

    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const scroll1 = try toolScroll(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"amount\":3}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(scroll1), "Scrolled up 3") != null);
    const scroll2 = try toolScroll(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"amount\":120}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(scroll2), "Scrolled up 120") != null);
    const scroll3 = try toolScroll(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"amount\":-201}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(scroll3), "Scrolled down 201") != null);
    try std.testing.expectEqual(@as(u32, 6), agent.scroll_amount_count.load(.acquire));
    const expected_amounts = [_]i32{ 3, 100, 20, -100, -100, -1 };
    var scroll_requests: usize = 0;
    var request_index: usize = 0;
    while (request_index < agent.requestCount()) : (request_index += 1) {
        const req = agent.recordedRequest(request_index);
        if (std.mem.indexOf(u8, req, "\"command\":\"mouse_scroll\"") == null) continue;
        try std.testing.expect(scroll_requests < expected_amounts.len);
        try std.testing.expectEqual(expected_amounts[scroll_requests], agent.scroll_amounts[scroll_requests]);
        try std.testing.expect(std.mem.indexOf(u8, req, "\"x\":10,\"y\":20,") != null);
        scroll_requests += 1;
    }
    try std.testing.expectEqual(expected_amounts.len, scroll_requests);

    const bad_min = try toolScroll(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"amount\":-9223372036854775808}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(bad_min), "out of range") != null);
    try std.testing.expect(bad_min.object.get("isError").?.bool);
    const bad_max = try toolScroll(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"amount\":501}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(bad_max), "out of range") != null);
    try std.testing.expect(bad_max.object.get("isError").?.bool);
    try std.testing.expectEqual(@as(u32, 6), agent.mouse_scroll_calls.load(.acquire));

    const set_text = "agent \"set\"\nline\\caf\u{00e9}";
    const set_escaped = try helper.jsonEscape(allocator, set_text);
    defer allocator.free(set_escaped);
    const set_args_json = try std.fmt.allocPrint(arena.allocator(), "{{\"text\":\"{s}\"}}", .{set_escaped});
    const set_res = try toolClipboardSet(arena.allocator(), try testArgs(arena.allocator(), set_args_json));
    try std.testing.expectEqualStrings("Clipboard set", resultText(set_res));
    try std.testing.expectEqual(@as(u32, 1), agent.clipboard_set_calls.load(.acquire));
    const set_expected = try std.fmt.allocPrint(allocator, "{{\"command\":\"clipboard_set\",\"text\":\"{s}\"}}", .{set_escaped});
    defer allocator.free(set_expected);
    try std.testing.expectEqualStrings(set_expected, agent.findRequest("\"command\":\"clipboard_set\"") orelse return error.TestUnexpectedResult);

    const paste_text = "agent \"paste\"\ttab\n\u{65e5}\u{672c}\u{8a9e}";
    const paste_escaped = try helper.jsonEscape(allocator, paste_text);
    defer allocator.free(paste_escaped);
    const paste_args_json = try std.fmt.allocPrint(arena.allocator(), "{{\"text\":\"{s}\"}}", .{paste_escaped});
    const paste_res = try toolPasteText(arena.allocator(), try testArgs(arena.allocator(), paste_args_json));
    try std.testing.expectEqualStrings("Text pasted", resultText(paste_res));
    try std.testing.expectEqual(@as(u32, 1), agent.paste_text_calls.load(.acquire));
    const paste_expected = try std.fmt.allocPrint(allocator, "{{\"command\":\"paste_text\",\"text\":\"{s}\"}}", .{paste_escaped});
    defer allocator.free(paste_expected);
    try std.testing.expectEqualStrings(paste_expected, agent.findRequest("\"command\":\"paste_text\"") orelse return error.TestUnexpectedResult);

    const get_res = try toolClipboardGet(arena.allocator(), null);
    try std.testing.expectEqualStrings("agent clipboard", resultText(get_res));
    try std.testing.expectEqual(@as(u32, 1), agent.clipboard_get_calls.load(.acquire));

    // Click confirmation uses agent screenshot (zero dims resolved through
    // screen_info) instead of RFB; no VNC is configured for this endpoint.
    const click_start = agent.requestCount();
    const click_res = try toolClick(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(click_res), "Clicked at (10, 20)") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(click_res), "Click marker requested at click location (agent acknowledged; painting not confirmed)") != null);
    const content = click_res.object.get("content").?.array;
    try std.testing.expectEqual(@as(usize, 2), content.items.len);
    try std.testing.expectEqualStrings("image", content.items[1].object.get("type").?.string);
    try expectJpegBase64(content.items[1].object.get("data").?.string, jpeg.b64_len);
    try std.testing.expectEqual(@as(u32, 1), agent.mouse_click_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.click_marker_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.screenshot_calls.load(.acquire));
    try std.testing.expectEqual(click_start + 4, agent.requestCount());
    try std.testing.expect(std.mem.indexOf(u8, agent.recordedRequest(click_start), "\"command\":\"mouse_click\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, agent.recordedRequest(click_start + 1), "\"command\":\"click_marker\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, agent.recordedRequest(click_start + 2), "\"command\":\"screenshot\",\"quality\":65,\"cursor\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, agent.recordedRequest(click_start + 3), "\"command\":\"screen_info\"") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.screenshot_cursor_count.load(.acquire));
    try std.testing.expectEqual(@as(i32, 1), agent.screenshot_cursor_modes[0]);
}

test "agent-only fallback failures report no VNC fallback without RFB acquisition" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    // Reserve an ephemeral port and close it so helper connection attempts
    // fail before any request is sent, exercising every agent-only fallback.
    var dead_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var dead_listener = try dead_addr.listen(.{});
    const dead_port = dead_listener.listen_address.getPort();
    dead_listener.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, dead_port);
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const click = try toolClick(a, try testArgs(a, "{\"x\":10,\"y\":20}"));
    try std.testing.expect(click.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(click), "click was not sent because no VNC fallback is configured") != null);

    const typed = try toolTypeText(a, try testArgs(a, "{\"text\":\"a\"}"));
    try std.testing.expect(typed.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(typed), "typing was not sent because no VNC fallback is configured") != null);

    const key = try toolKeyPress(a, try testArgs(a, "{\"keys\":\"a\"}"));
    try std.testing.expect(key.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(key), "key press was not sent because no VNC fallback is configured") != null);

    const moved = try toolMoveMouse(a, try testArgs(a, "{\"x\":10,\"y\":20}"));
    try std.testing.expect(moved.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(moved), "mouse move was not sent because no VNC fallback is configured") != null);

    const dragged = try toolDrag(a, try testArgs(a, "{\"x1\":10,\"y1\":20,\"x2\":100,\"y2\":60}"));
    try std.testing.expect(dragged.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(dragged), "drag was not sent because no VNC fallback is configured") != null);

    const scrolled = try toolScroll(a, try testArgs(a, "{\"x\":10,\"y\":20,\"amount\":2}"));
    try std.testing.expect(scrolled.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(scrolled), "scroll was not sent because no VNC fallback is configured") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(scrolled), "2 notches unsent") != null);

    const set = try toolClipboardSet(a, try testArgs(a, "{\"text\":\"x\"}"));
    try std.testing.expect(set.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(set), "clipboard update was not sent because no VNC fallback is configured") != null);

    const pasted = try toolPasteText(a, try testArgs(a, "{\"text\":\"x\"}"));
    try std.testing.expect(pasted.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(pasted), "paste was not sent because no VNC fallback is configured") != null);

    const got = try toolClipboardGet(a, null);
    try std.testing.expect(got.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(got), "clipboard_get is unavailable because no VNC fallback is configured") != null);

    const shot = try toolScreenshot(a, null);
    try std.testing.expect(shot.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(shot), "screenshot was not taken because no VNC fallback is configured") != null);

    try std.testing.expectError(error.ResourceUnavailable, readResource(a, "desktop://agent/clipboard"));
    try std.testing.expectError(error.ResourceUnavailable, readResource(a, "desktop://agent/screenshot"));
    try std.testing.expectEqual(@as(usize, 0), pool.entries.count());
}

test "capabilities gate unsupported commands and native features" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const caps_v2 = try testV2Caps(allocator, .{
        .commands = "\"capabilities\",\"cursor_position\",\"mouse_click\",\"ocr_region\"",
        .native = "\"screenshot\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"cursor_position\"],\"input\":[\"mouse_click\"],\"ocr\":[\"ocr_region\"]",
    });
    defer allocator.free(caps_v2);
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = caps_v2,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const cursor1 = try toolCursorPosition(arena.allocator(), null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(cursor1), "\"data\"") != null);
    try std.testing.expect(agent.findRequest("\"command\":\"capabilities\",\"protocol\":2") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.capabilities_calls.load(.acquire));

    const cursor2 = try toolCursorPosition(arena.allocator(), null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(cursor2), "\"data\"") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.capabilities_calls.load(.acquire));

    const windows = try toolWindowList(arena.allocator(), null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(windows), "does not advertise this command") != null);
    try std.testing.expect(windows.object.get("isError").?.bool);
    try std.testing.expect(agent.findRequest("\"command\":\"window_list\"") == null);
    try std.testing.expectEqual(@as(u32, 1), agent.capabilities_calls.load(.acquire));

    const no_args = try testArgs(arena.allocator(), "{}");
    const scroll_outcome = tryHelperInput(arena.allocator(), no_args, "mouse_scroll", "\"x\":1,\"y\":2,\"amount\":1");
    try std.testing.expect(scroll_outcome == .pre_send_failure);
    try std.testing.expectEqual(@as(u32, 0), agent.mouse_scroll_calls.load(.acquire));
    try std.testing.expect(agent.findRequest("\"command\":\"mouse_scroll\"") == null);

    const click_outcome = tryHelperInput(arena.allocator(), no_args, "mouse_click", "\"x\":1,\"y\":2");
    try std.testing.expect(click_outcome == .confirmed);
    try std.testing.expectEqual(@as(u32, 1), agent.mouse_click_calls.load(.acquire));

    const ocr = try toolOcrRegion(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":0,\"y\":0,\"w\":1,\"h\":1}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(ocr), "native capability") != null);
    try std.testing.expect(ocr.object.get("isError").?.bool);
    try std.testing.expect(agent.findRequest("\"command\":\"ocr_region\"") == null);
}

test "native capability gating skips unsupported cursor composition" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const jpeg = try makeTestJpeg(allocator, 0, 0);
    defer allocator.free(jpeg.response);
    const caps_v2 = try testV2Caps(allocator, .{
        .commands = "\"capabilities\",\"screenshot\",\"screen_info\"",
        .native = "\"screenshot\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screenshot\",\"screen_info\"]",
    });
    defer allocator.free(caps_v2);
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .screenshot_resp = jpeg.response,
        .capabilities_resp = caps_v2,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const shot = try toolScreenshot(arena.allocator(), null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(shot), "WinMCP agent DXGI capture") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.screenshot_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.screenshot_cursor_count.load(.acquire));
    try std.testing.expectEqual(@as(i32, 0), agent.screenshot_cursor_modes[0]);
    try std.testing.expect(agent.findRequest("\"cursor\":1") == null);
}

fn testLegacyNoIdCase(allocator: std.mem.Allocator, caps_resp: []const u8) !void {
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = caps_resp,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    beginCallTracking(null);
    defer beginCallTracking(null);

    const reply = try callHelperWithDeadline(
        allocator,
        null,
        "cursor_position",
        null,
        5,
        monotonic.nowNs() + 5 * std.time.ns_per_s,
    );
    defer allocator.free(reply);
    try std.testing.expectEqualStrings("{\"status\":\"ok\",\"data\":{\"x\":0,\"y\":0}}", reply);
    try std.testing.expectEqual(@as(u32, 1), agent.capabilities_calls.load(.acquire));

    var had_id = false;
    var saw_cursor = false;
    var idx: usize = 0;
    while (idx < agent.requestCount()) : (idx += 1) {
        const req = agent.recordedRequest(idx);
        if (std.mem.indexOf(u8, req, "\"id\":") != null) had_id = true;
        if (std.mem.eql(u8, req, "{\"command\":\"cursor_position\"}")) saw_cursor = true;
    }
    try std.testing.expect(!had_id);
    try std.testing.expect(saw_cursor);
}

test "v1 and featureless protocol 2 keep serialized no-id transport" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    try testLegacyNoIdCase(allocator, "{\"status\":\"ok\",\"data\":{\"version\":\"0.9.0\",\"protocol\":1}}\n");
    const caps_v2 = try testV2Caps(allocator, .{
        .commands = "\"capabilities\",\"cursor_position\"",
        .native = "",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"cursor_position\"]",
    });
    defer allocator.free(caps_v2);
    try testLegacyNoIdCase(allocator, caps_v2);
}

fn testMuxCaps(allocator: std.mem.Allocator) ![]u8 {
    return testV2Caps(allocator, .{
        .commands = "\"capabilities\",\"cursor_position\",\"window_list\",\"screen_info\"",
        .native = "",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"cursor_position\",\"screen_info\"],\"window\":[\"window_list\"]",
        .features = "\"command_families\",\"session_state\",\"monitor_layout\",\"request_ids\",\"concurrent_requests\",\"cancel\"",
    });
}

const MuxCallResult = struct {
    response: ?[]u8 = null,
    err: ?anyerror = null,
};

test "protocol 2 multiplexes concurrent helper calls out of order" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const caps_v2 = try testMuxCaps(allocator);
    defer allocator.free(caps_v2);
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = MuxTestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities = caps_v2,
        .mode = .out_of_order,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const CallWorker = struct {
        allocator: std.mem.Allocator,
        command: []const u8,
        result: MuxCallResult = .{},

        fn run(self: *@This()) void {
            beginCallTracking(null);
            defer beginCallTracking(null);
            const deadline = monotonic.nowNs() + 5 * std.time.ns_per_s;
            if (callHelperWithDeadline(self.allocator, null, self.command, null, 5, deadline)) |resp| {
                self.result.response = resp;
            } else |err| {
                self.result.err = err;
            }
        }
    };
    var cursor = CallWorker{ .allocator = allocator, .command = "cursor_position" };
    var windows = CallWorker{ .allocator = allocator, .command = "window_list" };
    const tc = try std.Thread.spawn(.{}, CallWorker.run, .{&cursor});
    var cursor_joined = false;
    defer if (!cursor_joined) tc.join();
    const tw = try std.Thread.spawn(.{}, CallWorker.run, .{&windows});
    var windows_joined = false;
    defer if (!windows_joined) tw.join();

    tc.join();
    cursor_joined = true;
    tw.join();
    windows_joined = true;

    try std.testing.expect(cursor.result.err == null);
    try std.testing.expect(windows.result.err == null);
    const cursor_resp = cursor.result.response orelse return error.TestUnexpectedResult;
    defer allocator.free(cursor_resp);
    const windows_resp = windows.result.response orelse return error.TestUnexpectedResult;
    defer allocator.free(windows_resp);
    try std.testing.expectEqualStrings("{\"status\":\"ok\",\"data\":{\"x\":12,\"y\":34}}", cursor_resp);
    try std.testing.expectEqualStrings("{\"status\":\"ok\",\"data\":{\"windows\":[{\"title\":\"Mux\"}]}}", windows_resp);
    try std.testing.expectEqual(@as(u32, 1), agent.connection_count.load(.acquire));

    try std.testing.expectEqual(@as(usize, 3), agent.requestCount());
    const probe_req = agent.recordedRequest(0);
    try std.testing.expect(std.mem.indexOf(u8, probe_req, "\"command\":\"capabilities\",\"protocol\":2") != null);
    try std.testing.expectEqual(@as(i64, 0), testRequestId(probe_req));
    const id1 = testRequestId(agent.recordedRequest(1));
    const id2 = testRequestId(agent.recordedRequest(2));
    try std.testing.expect(id1 > 0 and id2 > 0 and id1 != id2);
}

test "protocol 2 cancellation retires only the cancelled pending request" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const caps_v2 = try testMuxCaps(allocator);
    defer allocator.free(caps_v2);
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = MuxTestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities = caps_v2,
        .mode = .cancel_isolate,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var cancel_a = CallCancel{};
    defer cancel_a.deinit();
    var cancel_b = CallCancel{};
    defer cancel_b.deinit();
    cancel_a.deadline_ns = monotonic.nowNs() + 5 * std.time.ns_per_s;
    cancel_b.deadline_ns = monotonic.nowNs() + 5 * std.time.ns_per_s;

    const CancelWorker = struct {
        allocator: std.mem.Allocator,
        cancel: *CallCancel,
        command: []const u8,
        result: MuxCallResult = .{},

        fn run(self: *@This()) void {
            beginCallTracking(self.cancel);
            defer beginCallTracking(null);
            const deadline = self.cancel.deadline_ns;
            if (callHelperWithDeadline(self.allocator, null, self.command, null, 5, deadline)) |resp| {
                self.result.response = resp;
            } else |err| {
                self.result.err = err;
            }
        }
    };
    var a = CancelWorker{ .allocator = allocator, .cancel = &cancel_a, .command = "cursor_position" };
    var b = CancelWorker{ .allocator = allocator, .cancel = &cancel_b, .command = "window_list" };
    const ta = try std.Thread.spawn(.{}, CancelWorker.run, .{&a});
    var a_joined = false;
    defer if (!a_joined) ta.join();
    const tb = try std.Thread.spawn(.{}, CancelWorker.run, .{&b});
    var b_joined = false;
    defer if (!b_joined) tb.join();

    const wait_deadline = monotonic.nowNs() + 5 * std.time.ns_per_s;
    while (agent.target_count.load(.acquire) < 2 and monotonic.nowNs() < wait_deadline) {
        std.Thread.sleep(2 * std.time.ns_per_ms);
    }

    tb.join();
    b_joined = true;
    cancel_a.shutdownAll();
    ta.join();
    a_joined = true;

    try std.testing.expect(b.result.err == null);
    const b_resp = b.result.response orelse return error.TestUnexpectedResult;
    defer allocator.free(b_resp);
    try std.testing.expectEqualStrings("{\"status\":\"ok\",\"data\":{\"windows\":[{\"title\":\"B\"}]}}", b_resp);
    try std.testing.expect(a.result.response == null);
    try std.testing.expect(a.result.err != null and a.result.err.? == error.AmbiguousReply);

    beginCallTracking(null);
    const third = try callHelperWithDeadline(
        allocator,
        null,
        "screen_info",
        null,
        5,
        monotonic.nowNs() + 5 * std.time.ns_per_s,
    );
    defer allocator.free(third);
    try std.testing.expectEqualStrings("{\"status\":\"ok\",\"data\":{\"monitors\":[{\"x\":0,\"y\":0,\"w\":800,\"h\":600,\"primary\":true}],\"dpi\":100}}", third);
    try std.testing.expectEqual(@as(u32, 1), agent.connection_count.load(.acquire));

    try std.testing.expectEqual(@as(usize, 4), agent.requestCount());
    const probe_req = agent.recordedRequest(0);
    try std.testing.expectEqual(@as(i64, 0), testRequestId(probe_req));
    const seen_ids = [_]i64{ testRequestId(agent.recordedRequest(1)), testRequestId(agent.recordedRequest(2)), testRequestId(agent.recordedRequest(3)) };
    try std.testing.expect(seen_ids[0] > 0 and seen_ids[1] > 0 and seen_ids[2] > 0);
    try std.testing.expect(seen_ids[0] != seen_ids[1] and seen_ids[0] != seen_ids[2] and seen_ids[1] != seen_ids[2]);
    var cancelled_id: i64 = 0;
    for (1..4) |idx| {
        const req = agent.recordedRequest(idx);
        if (TestAgent.hasCommand(req, "cursor_position")) {
            cancelled_id = testRequestId(req);
            break;
        }
    }
    try std.testing.expect(cancelled_id > 0);
    const cancel_deadline = monotonic.nowNs() + 2 * std.time.ns_per_s;
    while (agent.cancel_count.load(.acquire) == 0 and monotonic.nowNs() < cancel_deadline)
        std.Thread.sleep(2 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u32, 1), agent.cancel_count.load(.acquire));
    try std.testing.expectEqual(@as(u64, @intCast(cancelled_id)), agent.cancel_ids[0]);
}

test "legacy capability probe unsupported is cached and does not gate" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = "{\"status\":\"error\",\"message\":\"Unknown command: capabilities\"}\n",
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const first = try toolCursorPosition(arena.allocator(), null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(first), "\"data\"") != null);
    const second = try toolCursorPosition(arena.allocator(), null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(second), "\"data\"") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.capabilities_calls.load(.acquire));
    var cursor_requests: usize = 0;
    var req_index: usize = 0;
    while (req_index < agent.requestCount()) : (req_index += 1) {
        if (std.mem.indexOf(u8, agent.recordedRequest(req_index), "\"command\":\"cursor_position\"") != null) {
            cursor_requests += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), cursor_requests);
}

test "invalid capability response falls back without gating" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = "{\"status\":\"ok\",\"data\":{\"version\":\"0.9.0\",\"protocol\":2}}\n",
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const result = try toolCursorPosition(arena.allocator(), null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(result), "\"data\"") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.capabilities_calls.load(.acquire));
    try std.testing.expect(agent.findRequest("\"command\":\"cursor_position\"") != null);
}

test "capabilities probe honors cancellation and short deadlines" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_delay_ms = 300,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const ProbeCtx = struct {
        args: ?JsonValue,
        cancel: *CallCancel,
        outcome: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

        fn run(ctx: *@This()) void {
            beginCallTracking(ctx.cancel);
            const result = callHelperWithDeadline(std.testing.allocator, ctx.args, "cursor_position", null, 0, 0);
            if (result) |reply| {
                std.testing.allocator.free(reply);
                ctx.outcome.store(1, .release);
            } else |err| {
                ctx.outcome.store(if (err == error.CallCancelled) 2 else 3, .release);
            }
            beginCallTracking(null);
        }
    };
    var cancel = CallCancel{};
    defer cancel.deinit();
    var ctx = ProbeCtx{
        .args = try testArgs(arena.allocator(), "{\"endpoint\":\"agent\"}"),
        .cancel = &cancel,
    };
    const worker = try std.Thread.spawn(.{}, ProbeCtx.run, .{&ctx});
    var joined = false;
    defer if (!joined) {
        cancel.shutdownAll();
        worker.join();
    };
    var waited: usize = 0;
    while (agent.capabilities_calls.load(.acquire) == 0 and waited < 1000) : (waited += 1) {
        std.Thread.sleep(1 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@as(u32, 1), agent.capabilities_calls.load(.acquire));
    cancel.shutdownAll();
    worker.join();
    joined = true;
    try std.testing.expectEqual(@as(u8, 2), ctx.outcome.load(.acquire));
    try std.testing.expect(agent.findRequest("\"command\":\"cursor_position\"") == null);

    const caps_before = agent.capabilities_calls.load(.acquire);
    const args = try testArgs(arena.allocator(), "{\"endpoint\":\"agent\"}");
    const short_deadline = monotonic.nowNs() + 100 * std.time.ns_per_ms;
    try std.testing.expectError(error.CallCancelled, callHelperWithDeadline(arena.allocator(), args, "cursor_position", null, 0, short_deadline));
    try std.testing.expectEqual(caps_before, agent.capabilities_calls.load(.acquire));
}

test "capability probe failures are pre-send for the target command" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .drop_capabilities_reply = true,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const no_args = try testArgs(arena.allocator(), "{}");
    const outcome = tryHelperInput(arena.allocator(), no_args, "mouse_scroll", "\"x\":1,\"y\":2,\"amount\":1");
    try std.testing.expect(outcome == .pre_send_failure);
    try std.testing.expectEqual(@as(u32, 0), agent.mouse_scroll_calls.load(.acquire));
    try std.testing.expect(agent.findRequest("\"command\":\"mouse_scroll\"") == null);

    const windows = try toolWindowList(arena.allocator(), null);
    try std.testing.expect(windows.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(windows), "capability probe") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(windows), "requested command was not sent") != null);
    try std.testing.expect(agent.findRequest("\"command\":\"window_list\"") == null);

    const scroll = try toolScroll(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"amount\":3}"));
    try std.testing.expect(scroll.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(scroll), "unsent") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(scroll), "outcome of the next") == null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(scroll), "may have run") == null);
    try std.testing.expectEqual(@as(u32, 0), agent.mouse_scroll_calls.load(.acquire));
    try std.testing.expect(agent.findRequest("\"command\":\"mouse_scroll\"") == null);
}

test "capability cache follows helper connection generation and refresh" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const caps1 = try testV2Caps(allocator, .{
        .version = "0.9.0",
        .commands = "\"capabilities\",\"cursor_position\"",
        .native = "",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"cursor_position\"]",
        .locked = true,
    });
    defer allocator.free(caps1);
    const caps2 = try testV2Caps(allocator, .{
        .version = "0.9.1",
        .commands = "\"capabilities\",\"cursor_position\",\"window_list\"",
        .native = "",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"cursor_position\"],\"window\":[\"window_list\"]",
        .locked = false,
    });
    defer allocator.free(caps2);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_responses = .{ caps1, caps2, null, null },
        .drop_reply_connection = 1,
        .drop_reply_command = "cursor_position",
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // Connection 1 advertises only cursor_position and drops its reply.
    const first = try toolCursorPosition(arena.allocator(), null);
    try std.testing.expect(first.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(first), "reply was lost") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.connection_count.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.capabilities_calls.load(.acquire));

    // Reconnect on the same address advertises window_list too; capability
    // state must be re-probed for the new stream generation.
    const second = try toolCursorPosition(arena.allocator(), null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(second), "\"data\"") != null);
    try std.testing.expectEqual(@as(u32, 2), agent.connection_count.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), agent.capabilities_calls.load(.acquire));

    const windows = try toolWindowList(arena.allocator(), null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(windows), "\"data\"") != null);
    try std.testing.expect(agent.findRequest("\"command\":\"window_list\"") != null);
    try std.testing.expectEqual(@as(u32, 2), agent.capabilities_calls.load(.acquire));

    // Composite reads probe once per read within the resource deadline and
    // expose the replacement agent's updated version and lock state.
    const state = try readResource(arena.allocator(), "desktop://agent");
    const text = switch (state) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    const parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), text.body, .{});
    defer parsed.deinit();
    const wm_caps = parsed.value.object.get("winmcp").?.object.get("capabilities").?.object.get("data").?.object;
    try std.testing.expectEqualStrings("0.9.1", wm_caps.get("version").?.string);
    try std.testing.expectEqualStrings("unlocked", wm_caps.get("session").?.object.get("locked").?.string);
    try std.testing.expectEqual(@as(u32, 3), agent.capabilities_calls.load(.acquire));
}

test "dispatch renegotiates when helper stream changes after negotiation" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const caps1 = try testV2Caps(allocator, .{
        .commands = "\"capabilities\",\"mouse_scroll\"",
        .native = "",
        .families = "\"capability\":[\"capabilities\"],\"input\":[\"mouse_scroll\"]",
    });
    defer allocator.free(caps1);
    const caps2 = try testV2Caps(allocator, .{
        .commands = "\"capabilities\"",
        .native = "",
        .families = "\"capability\":[\"capabilities\"]",
    });
    defer allocator.free(caps2);
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_responses = .{ caps1, caps2, null, null },
        .close_after_capabilities_connection = 1,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const scroll = try toolScroll(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"amount\":1}"));
    try std.testing.expect(scroll.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(scroll), "unsent") != null);
    try std.testing.expectEqual(@as(u32, 0), agent.mouse_scroll_calls.load(.acquire));
    try std.testing.expect(agent.findRequest("\"command\":\"mouse_scroll\"") == null);
    try std.testing.expectEqual(@as(u32, 2), agent.connection_count.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), agent.capabilities_calls.load(.acquire));
}

test "invalid capability reply stays bound to its stream and renegotiates after reconnect" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const caps2 = try testV2Caps(allocator, .{
        .commands = "\"capabilities\"",
        .native = "",
        .families = "\"capability\":[\"capabilities\"]",
    });
    defer allocator.free(caps2);
    const invalid_reply = "{\"status\":\"ok\",\"data\":{\"version\":\"0.9.0\",\"protocol\":2}}\n";
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_responses = .{ invalid_reply, caps2, null, null },
        .close_after_capabilities_connection = 1,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const scroll = try toolScroll(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"amount\":1}"));
    try std.testing.expect(scroll.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(scroll), "unsent") != null);
    try std.testing.expectEqual(@as(u32, 0), agent.mouse_scroll_calls.load(.acquire));
    try std.testing.expect(agent.findRequest("\"command\":\"mouse_scroll\"") == null);
    try std.testing.expectEqual(@as(u32, 2), agent.connection_count.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), agent.capabilities_calls.load(.acquire));
}

test "soft capability probe timeout renegotiates next stream before dispatch" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const caps2 = try testV2Caps(allocator, .{
        .commands = "\"capabilities\"",
        .native = "",
        .families = "\"capability\":[\"capabilities\"]",
    });
    defer allocator.free(caps2);
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_responses = .{ null, caps2, null, null },
        .withhold_capabilities_connection = 1,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const scroll = try toolScroll(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"amount\":1}"));
    try std.testing.expect(scroll.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(scroll), "unsent") != null);
    try std.testing.expectEqual(@as(u32, 0), agent.mouse_scroll_calls.load(.acquire));
    try std.testing.expect(agent.findRequest("\"command\":\"mouse_scroll\"") == null);
    try std.testing.expectEqual(@as(u32, 2), agent.connection_count.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), agent.capabilities_calls.load(.acquire));
}

test "capability probe timeout exhaustion is a pre-send failure" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .withhold_capabilities = true,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const args = try testArgs(arena.allocator(), "{\"endpoint\":\"agent\"}");
    const result = callHelperWithDeadline(
        arena.allocator(),
        args,
        "mouse_scroll",
        "\"x\":10,\"y\":20,\"amount\":1",
        1,
        0,
    );
    try std.testing.expectError(error.CapabilityProbeTimedOut, result);
    try std.testing.expectEqual(@as(u32, 0), agent.mouse_scroll_calls.load(.acquire));
    try std.testing.expect(agent.findRequest("\"command\":\"mouse_scroll\"") == null);
    try std.testing.expectEqual(@as(u32, 3), agent.capabilities_calls.load(.acquire));
}

test "composite read marks stale fields unavailable after reconnect" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const caps_v2 = try testV2Caps(allocator, .{
        .commands = "\"capabilities\",\"screen_info\",\"cursor_position\",\"active_window\"",
        .native = "",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"cursor_position\"],\"window\":[\"active_window\"]",
    });
    defer allocator.free(caps_v2);
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = caps_v2,
        .drop_reply_connection = 1,
        .drop_reply_command = "screen_info",
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const state = try readResource(arena.allocator(), "desktop://agent");
    const text = switch (state) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    const parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), text.body, .{});
    defer parsed.deinit();
    const wm = parsed.value.object.get("winmcp").?.object;
    try std.testing.expect(wm.get("capabilities").?.object.get("data") != null);
    try std.testing.expectEqualStrings("unavailable", wm.get("screen_info").?.object.get("error").?.string);
    try std.testing.expectEqualStrings("stale generation", wm.get("cursor_position").?.object.get("error").?.string);
    try std.testing.expectEqualStrings("stale generation", wm.get("active_window").?.object.get("error").?.string);
    try std.testing.expect(wm.get("generation_stale").?.bool);
    try std.testing.expectEqual(@as(u32, 1), agent.connection_count.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.capabilities_calls.load(.acquire));
    try std.testing.expect(agent.findRequest("\"command\":\"cursor_position\"") == null);
    try std.testing.expect(agent.findRequest("\"command\":\"active_window\"") == null);
}

test "composite read reuses a failed capability probe decision" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = "{\"status\":\"ok\",\"data\":{\"version\":\"0.9.0\",\"protocol\":2}}\n",
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const state = try readResource(arena.allocator(), "desktop://agent");
    const text = switch (state) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    const parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), text.body, .{});
    defer parsed.deinit();
    const wm = parsed.value.object.get("winmcp").?.object;
    try std.testing.expectEqualStrings("invalid reply", wm.get("capabilities").?.object.get("error").?.string);
    try std.testing.expect(wm.get("cursor_position").?.object.get("data") != null);
    try std.testing.expect(wm.get("screen_info").?.object.get("data") != null);
    try std.testing.expect(wm.get("active_window").?.object.get("data") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.capabilities_calls.load(.acquire));

    // Invalid replies are not cached across standalone calls.
    const standalone = try toolCursorPosition(arena.allocator(), null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(standalone), "\"data\"") != null);
    try std.testing.expectEqual(@as(u32, 2), agent.capabilities_calls.load(.acquire));
}

test "screenshot capability rejection is preserved without RFB" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const caps_v2 = try testV2Caps(allocator, .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\"",
        .native = "",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"screenshot\"]",
    });
    defer allocator.free(caps_v2);
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = caps_v2,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const shot = try toolScreenshot(arena.allocator(), null);
    try std.testing.expect(shot.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(shot), "native capability") != null);
    try std.testing.expectError(error.ResourceUnsupported, readResource(arena.allocator(), "desktop://agent/screenshot"));
    try std.testing.expectError(error.ResourceUnsupported, readResource(arena.allocator(), "desktop://agent/monitor/0/screenshot"));
    try std.testing.expect(agent.findRequest("\"command\":\"screenshot\"") == null);
}

test "old agent unknown commands fall back to RFB" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var rfb = try RfbHoldFixture.init(1);
    defer rfb.close();
    try rfb.start();

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .old_unknown = true,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"old\",\"host\":\"127.0.0.1\",\"port\":{d},\"helper_port\":{d},\"default\":true}}]}}",
        .{ rfb.listener.listen_address.getPort(), agent.listener.listen_address.getPort() },
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const scroll_res = try toolScroll(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"amount\":2}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(scroll_res), "Scrolled up 2") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.mouse_scroll_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), pool.entries.count());

    const paste_res = try toolPasteText(arena.allocator(), try testArgs(arena.allocator(), "{\"text\":\"fallback\"}"));
    try std.testing.expectEqualStrings("Text pasted", resultText(paste_res));
    try std.testing.expectEqual(@as(u32, 1), agent.paste_text_calls.load(.acquire));

    const set_res = try toolClipboardSet(arena.allocator(), try testArgs(arena.allocator(), "{\"text\":\"via agent\"}"));
    try std.testing.expectEqualStrings("Clipboard set", resultText(set_res));
    try std.testing.expectEqual(@as(u32, 1), agent.clipboard_set_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), pool.entries.count());
}

test "explicit agent rejection is surfaced without RFB fallback" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    // Configure a live RFB peer so any replay attempt would create a pooled
    // connection; a rejection must return before touching it.
    var rfb = try RfbHoldFixture.init(1);
    defer rfb.close();
    try rfb.start();

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .reject_scroll = true,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"port\":{d},\"helper_port\":{d},\"default\":true}}]}}",
        .{ rfb.listener.listen_address.getPort(), agent.listener.listen_address.getPort() },
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const r = try toolScroll(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"amount\":1}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(r), "Helper rejected mouse_scroll") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(r), "custom scroll rejection") != null);
    try std.testing.expect(r.object.get("isError").?.bool);
    try std.testing.expectEqual(@as(u32, 1), agent.mouse_scroll_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), pool.entries.count());
}

test "scroll partial progress and nonconforming replies" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{ .listener = try h_addr.listen(.{}) };
    agent.scroll_responses = .{
        "{\"status\":\"ok\"}\n",
        "{\"status\":\"error\",\"message\":\"second chunk failed\"}\n",
        "not json\n",
        "{\"status\":\"error\",\"message\":\"Unknown command: paste_text\"}\n",
        "{\"status\":\"ok\",\"message\":\"Unknown command: mouse_scroll\"}\n",
        "{\"status\":\"error\"}\n",
        "{\"status\":\"ok\"}\n",
        "not json\n",
        null,
        null,
        null,
        null,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const partial = try toolScroll(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"amount\":150}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(partial), "100 of 150") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(partial), "second chunk failed") != null);
    try std.testing.expect(partial.object.get("isError").?.bool);
    try std.testing.expectEqual(@as(u32, 2), agent.scroll_amount_count.load(.acquire));
    try std.testing.expectEqual(@as(i32, 100), agent.scroll_amounts[0]);
    try std.testing.expectEqual(@as(i32, 50), agent.scroll_amounts[1]);

    const malformed = try toolScroll(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"amount\":1}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(malformed), "malformed or nonconforming") != null);
    try std.testing.expect(malformed.object.get("isError").?.bool);

    const wrong_cmd = try toolScroll(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"amount\":1}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(wrong_cmd), "Helper rejected mouse_scroll") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(wrong_cmd), "Unknown command: paste_text") != null);
    try std.testing.expect(wrong_cmd.object.get("isError").?.bool);

    const status_ok = try toolScroll(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"amount\":1}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(status_ok), "Scrolled up 1") != null);

    const missing_msg = try toolScroll(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"amount\":1}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(missing_msg), "malformed or nonconforming") != null);
    try std.testing.expect(missing_msg.object.get("isError").?.bool);

    // A lost/malformed reply after confirmed chunks reports the known
    // progress and does not replay the scroll over RFB.
    const partial_unknown = try toolScroll(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"amount\":150}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(partial_unknown), "confirmed 100 of 150") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(partial_unknown), "outcome of the next 50 is unknown") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(partial_unknown), "Not replaying over RFB") != null);
    try std.testing.expect(partial_unknown.object.get("isError").?.bool);
    try std.testing.expectEqual(@as(u32, 8), agent.scroll_amount_count.load(.acquire));
    try std.testing.expectEqual(@as(i32, 100), agent.scroll_amounts[6]);
    try std.testing.expectEqual(@as(i32, 50), agent.scroll_amounts[7]);
    try std.testing.expectEqual(@as(u32, 8), agent.mouse_scroll_calls.load(.acquire));
}

test "agent EOF transport failures are errors and never touch RFB" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var rfb = try RfbHoldFixture.init(1);
    defer rfb.close();
    try rfb.start();

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .close_without_reply = true,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"port\":{d},\"helper_port\":{d},\"default\":true}}]}}",
        .{ rfb.listener.listen_address.getPort(), agent.listener.listen_address.getPort() },
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const scroll_r = try toolScroll(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"amount\":1}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(scroll_r), "reply was lost") != null);
    try std.testing.expect(scroll_r.object.get("isError").?.bool);
    try std.testing.expectEqual(@as(u32, 1), agent.mouse_scroll_calls.load(.acquire));

    const get_r = try toolClipboardGet(arena.allocator(), null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(get_r), "reply was lost") != null);
    try std.testing.expect(get_r.object.get("isError").?.bool);
    try std.testing.expectEqual(@as(u32, 1), agent.clipboard_get_calls.load(.acquire));

    const paste_r = try toolPasteText(arena.allocator(), try testArgs(arena.allocator(), "{\"text\":\"once\"}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(paste_r), "reply was lost") != null);
    try std.testing.expect(paste_r.object.get("isError").?.bool);
    try std.testing.expectEqual(@as(u32, 1), agent.paste_text_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), pool.entries.count());
}

test "scroll later-chunk EOF and unknown command do not touch configured RFB" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var rfb = try RfbHoldFixture.init(1);
    defer rfb.close();
    try rfb.start();

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .close_on_scroll_call = 2,
    };
    agent.scroll_responses = .{
        "{\"status\":\"ok\"}\n",
        null,
        "{\"status\":\"ok\"}\n",
        "{\"status\":\"error\",\"message\":\"Unknown command: mouse_scroll\"}\n",
        null,
        null,
        null,
        null,
        null,
        null,
        null,
        null,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"port\":{d},\"helper_port\":{d},\"default\":true}}]}}",
        .{ rfb.listener.listen_address.getPort(), agent.listener.listen_address.getPort() },
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const eof_r = try toolScroll(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"amount\":150}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(eof_r), "confirmed 100 of 150") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(eof_r), "outcome of the next 50 is unknown") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(eof_r), "Not replaying over RFB") != null);
    try std.testing.expect(eof_r.object.get("isError").?.bool);

    const unknown_r = try toolScroll(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"amount\":150}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(unknown_r), "confirmed 100 of 150") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(unknown_r), "did not run the next chunk") != null);
    try std.testing.expect(unknown_r.object.get("isError").?.bool);

    try std.testing.expectEqual(@as(u32, 4), agent.mouse_scroll_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 4), agent.scroll_amount_count.load(.acquire));
    const expected_amounts = [_]i32{ 100, 50, 100, 50 };
    for (expected_amounts, 0..) |v, i| try std.testing.expectEqual(v, agent.scroll_amounts[i]);
    try std.testing.expectEqual(@as(usize, 0), pool.entries.count());
}

test "RFB scroll write failure preserves completed notches" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var fixture = try RfbNotchDropFixture.init();
    defer fixture.close();
    try fixture.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"port\":{d},\"default\":true}}]}}",
        .{fixture.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const r = try toolScroll(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"amount\":2}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(r), "RFB scroll confirmed 1 of 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(r), "unknown") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(r), "notches remain unsent") != null);
    try std.testing.expect(r.object.get("isError") != null and r.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(r), "Tool error") == null);
    try std.testing.expectEqual(@as(u32, 1), fixture.notches.load(.acquire));
}

test "RFB double click rechecks cancellation after pacing before second press" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    var cancel = CallCancel{};
    beginCallTracking(&cancel);

    var fixture = try RfbPointerRecordFixture.init();
    fixture.cancel = &cancel;
    fixture.cancel_after_first_click = true;
    defer fixture.close();
    try fixture.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"port\":{d},\"default\":true}}]}}",
        .{fixture.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        beginCallTracking(null);
        cancel.deinit();
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const r = try toolClick(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"double\":true}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(r), "first RFB click completed") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(r), "second click was not sent") != null);
    try std.testing.expect(r.object.get("isError") != null and r.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(r), "Tool error") == null);
    try std.testing.expectEqual(@as(u32, 2), fixture.mask_count.load(.acquire));
    try std.testing.expectEqual(@as(u8, 1), fixture.masks[0]);
    try std.testing.expectEqual(@as(u8, 0), fixture.masks[1]);
}

test "RFB second press readiness across expiry is not sent" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    RfbReadyHook.reset();
    io_deadline.test_wait_hook = RfbReadyHook.hook;
    defer {
        io_deadline.test_wait_hook = null;
        RfbReadyHook.reset();
    }

    var cancel = CallCancel{};
    cancel.deadline_ns = monotonic.nowNs() + 250 * std.time.ns_per_ms;
    beginCallTracking(&cancel);

    var fixture = try RfbPointerRecordFixture.init();
    fixture.arm_ready_hook_on_press = true;
    defer fixture.close();
    try fixture.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"port\":{d},\"default\":true}}]}}",
        .{fixture.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        beginCallTracking(null);
        cancel.deinit();
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const r = try toolClick(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"double\":true}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(r), "first RFB click completed") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(r), "second click was not sent") != null);
    try std.testing.expect(r.object.get("isError") != null and r.object.get("isError").?.bool);
    try std.testing.expect(RfbReadyHook.entered.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), fixture.mask_count.load(.acquire));
    try std.testing.expectEqual(@as(u8, 1), fixture.masks[0]);
    try std.testing.expectEqual(@as(u8, 0), fixture.masks[1]);
}

test "imageContentWithMeta owns metadata text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const meta = try allocator.dupe(u8, "Resolution: 10x20 pixels\nCursor: visible=false");
    const content = try imageContentWithMeta(allocator, "jpeg-bytes", meta);
    @memset(meta, 0xAA);
    const json = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(content, .{})});
    try std.testing.expect(std.mem.indexOf(u8, json, "\"text\":\"Resolution: 10x20 pixels\\nCursor: visible=false\"") != null);
}

test "RFB-only click does not report a missing agent marker" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    var cancel = CallCancel{};
    cancel.deadline_ns = monotonic.nowNs() + 1200 * std.time.ns_per_ms;
    beginCallTracking(&cancel);

    var fixture = try RfbPointerRecordFixture.init();
    defer fixture.close();
    try fixture.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"port\":{d},\"default\":true}}]}}",
        .{fixture.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        beginCallTracking(null);
        cancel.deinit();
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const result = try toolClick(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20}"));
    const text = resultText(result);
    try std.testing.expect(std.mem.indexOf(u8, text, "Clicked at (10, 20)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Click completed") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "marker") == null);
    var waited: usize = 0;
    while (fixture.mask_count.load(.acquire) < 2 and waited < 200) : (waited += 1) {
        std.Thread.sleep(2 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@as(u32, 2), fixture.mask_count.load(.acquire));
    try std.testing.expectEqual(@as(u8, 1), fixture.masks[0]);
    try std.testing.expectEqual(@as(u8, 0), fixture.masks[1]);
}

test "RFB click near deadline starts no press or completes its release" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    var cancel = CallCancel{};
    cancel.deadline_ns = monotonic.nowNs() + 55 * std.time.ns_per_ms;
    beginCallTracking(&cancel);

    var fixture = try RfbPointerRecordFixture.init();
    defer fixture.close();
    try fixture.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"port\":{d},\"default\":true}}]}}",
        .{fixture.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        beginCallTracking(null);
        cancel.deinit();
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const r = try toolClick(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20}"));
    const text = resultText(r);
    try std.testing.expect(std.mem.indexOf(u8, text, "release failed") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "button may still be held") == null);
    if (std.mem.indexOf(u8, text, "Clicked at (10, 20)") != null) {
        var waited: usize = 0;
        while (fixture.mask_count.load(.acquire) < 2 and waited < 200) : (waited += 1) {
            std.Thread.sleep(2 * std.time.ns_per_ms);
        }
        try std.testing.expectEqual(@as(u32, 2), fixture.mask_count.load(.acquire));
        try std.testing.expectEqual(@as(u8, 1), fixture.masks[0]);
        try std.testing.expectEqual(@as(u8, 0), fixture.masks[1]);
    } else {
        try std.testing.expect(std.mem.indexOf(u8, text, "click was not sent") != null);
        std.Thread.sleep(20 * std.time.ns_per_ms);
        try std.testing.expectEqual(@as(u32, 0), fixture.mask_count.load(.acquire));
    }
}

test "RFB partial clipboard write retires stream so pool reconnects fresh" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;

    var fixture = try RfbTwoClipboardFixture.init();
    defer fixture.close();
    try fixture.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"port\":{d},\"default\":true}}]}}",
        .{fixture.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    var pools_live = true;
    var c1 = CallCancel{};
    var c2 = CallCancel{};
    var c1_live = false;
    var c2_live = false;
    defer {
        beginCallTracking(null);
        if (c2_live) c2.deinit();
        if (c1_live) c1.deinit();
        if (pools_live) {
            h_pool.deinit();
            pool.deinit();
            connections = null;
            helper_connections = null;
            global_registry = null;
        }
    }
    const ep = reg.getById("t") orelse return error.TestUnexpectedResult;
    c1.deadline_ns = monotonic.nowNs() + 150 * std.time.ns_per_ms;
    beginCallTracking(&c1);
    c1_live = true;
    const client1 = try pool.acquire(ep, &c1);
    try std.testing.expect(client1.connected.load(.acquire));

    {
        io_deadline.test_wait_hook = RfbReadyHook.hook;
        defer {
            io_deadline.test_wait_hook = null;
            RfbReadyHook.reset();
        }
        RfbReadyHook.reset();
        RfbReadyHook.allowed.store(1, .release);
        RfbReadyHook.arm.store(true, .release);
        try std.testing.expectError(error.Disconnected, client1.sendClipboard("abc"));
        try std.testing.expect(RfbReadyHook.entered.load(.acquire));
    }
    try std.testing.expect(!client1.connected.load(.acquire));
    try std.testing.expect(client1.shut_down.load(.acquire));
    try std.testing.expect(client1.torn_down);

    beginCallTracking(null);
    c1.deinit();
    c1_live = false;

    c2.deadline_ns = monotonic.nowNs() + std.time.ns_per_s;
    beginCallTracking(&c2);
    c2_live = true;
    const client2 = try pool.acquire(ep, &c2);
    try std.testing.expect(client2 != client1);
    try std.testing.expect(client2.connected.load(.acquire));
    try client2.sendClipboard("xyz");
    var waited: usize = 0;
    while (fixture.progress[1].load(.acquire) < 11 and waited < 500) : (waited += 1) {
        std.Thread.sleep(1 * std.time.ns_per_ms);
    }
    try std.testing.expect(fixture.progress[1].load(.acquire) >= 11);
    beginCallTracking(null);
    c2.deinit();
    c2_live = false;

    h_pool.deinit();
    pool.deinit();
    pools_live = false;
    connections = null;
    helper_connections = null;
    global_registry = null;
    fixture.close();

    try std.testing.expectEqual(@as(u32, 2), fixture.accepted.load(.acquire));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 6, 0, 0, 0, 0, 0, 0, 3 }, fixture.wire[0][0..fixture.lens[0]]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 6, 0, 0, 0, 0, 0, 0, 3, 'x', 'y', 'z' }, fixture.wire[1][0..fixture.lens[1]]);
}

test "RFB paste expiry after Control down releases Control and reports progress" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;

    var fixture = try RfbTwoClipboardFixture.init();
    defer fixture.close();
    try fixture.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"port\":{d},\"default\":true}}]}}",
        .{fixture.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    var cancel = CallCancel{};
    var cancel_live = false;
    const pools_live = true;
    defer {
        beginCallTracking(null);
        if (cancel_live) cancel.deinit();
        if (pools_live) {
            h_pool.deinit();
            pool.deinit();
            connections = null;
            helper_connections = null;
            global_registry = null;
        }
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const ep = reg.getById("t") orelse return error.TestUnexpectedResult;
    const client = try pool.getOrConnect(ep);
    try std.testing.expect(client.connected.load(.acquire));

    cancel.deadline_ns = monotonic.nowNs() + 600 * std.time.ns_per_ms;
    beginCallTracking(&cancel);
    cancel_live = true;
    RfbCallBlockHook.reset(4, 1);
    io_deadline.test_wait_hook = RfbCallBlockHook.hook;
    defer {
        io_deadline.test_wait_hook = null;
        RfbCallBlockHook.reset(0, 0);
    }

    const args = try testArgs(arena.allocator(), "{\"text\":\"xyz\"}");
    const r = try toolPasteText(arena.allocator(), args);
    const text = resultText(r);
    try std.testing.expect(r.object.get("isError") != null and r.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, text, "clipboard was updated") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "V down was not sent") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "released in cleanup") != null);
    try std.testing.expectEqual(@as(u32, 5), RfbCallBlockHook.calls);
    try std.testing.expect(RfbCallBlockHook.entered.load(.acquire));
    try std.testing.expect(client.connected.load(.acquire));

    var waited: usize = 0;
    while (fixture.progress[0].load(.acquire) < 27 and waited < 500) : (waited += 1) {
        std.Thread.sleep(1 * std.time.ns_per_ms);
    }
    try std.testing.expect(fixture.progress[0].load(.acquire) >= 27);
    const expected = "\x06\x00\x00\x00\x00\x00\x00\x03xyz\x04\x01\x00\x00\x00\x00\xff\xe3\x04\x00\x00\x00\x00\x00\xff\xe3";
    try std.testing.expectEqualSlices(u8, expected, fixture.wire[0][0..expected.len]);
}

test "RFB paste failed cleanup retires stream and next call gets fresh connection" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;

    var fixture = try RfbTwoClipboardFixture.init();
    defer fixture.close();
    try fixture.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"port\":{d},\"default\":true}}]}}",
        .{fixture.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    var c1 = CallCancel{};
    var c2 = CallCancel{};
    var c1_live = false;
    var c2_live = false;
    const pools_live = true;
    defer {
        beginCallTracking(null);
        if (c2_live) c2.deinit();
        if (c1_live) c1.deinit();
        if (pools_live) {
            h_pool.deinit();
            pool.deinit();
            connections = null;
            helper_connections = null;
            global_registry = null;
        }
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const ep = reg.getById("t") orelse return error.TestUnexpectedResult;
    const client1 = try pool.getOrConnect(ep);
    try std.testing.expect(client1.connected.load(.acquire));

    c1.deadline_ns = monotonic.nowNs() + 600 * std.time.ns_per_ms;
    beginCallTracking(&c1);
    c1_live = true;
    RfbCallBlockHook.reset(4, 2);
    io_deadline.test_wait_hook = RfbCallBlockHook.hook;
    defer {
        io_deadline.test_wait_hook = null;
        RfbCallBlockHook.reset(0, 0);
    }

    const r1 = try toolPasteText(arena.allocator(), try testArgs(arena.allocator(), "{\"text\":\"xyz\"}"));
    const text1 = resultText(r1);
    try std.testing.expect(r1.object.get("isError") != null and r1.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, text1, "Cleanup release failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, text1, "RFB stream was retired") != null);
    try std.testing.expect(!client1.connected.load(.acquire));
    try std.testing.expect(client1.shut_down.load(.acquire));
    try std.testing.expect(client1.torn_down);
    try std.testing.expectEqual(@as(u32, 5), RfbCallBlockHook.calls);
    try waitRfbTwoFixtureDone(&fixture, 0);
    try std.testing.expect(fixture.eof[0].load(.acquire));
    try std.testing.expectEqual(@as(u32, 19), fixture.final_len[0].load(.acquire));

    io_deadline.test_wait_hook = null;
    RfbCallBlockHook.reset(0, 0);
    beginCallTracking(null);
    c1.deinit();
    c1_live = false;

    c2.deadline_ns = monotonic.nowNs() + std.time.ns_per_s;
    beginCallTracking(&c2);
    c2_live = true;
    const r2 = try toolPasteText(arena.allocator(), try testArgs(arena.allocator(), "{\"text\":\"ok\"}"));
    try std.testing.expectEqualStrings("Text pasted", resultText(r2));
    const client2 = pool.entries.get("t") orelse return error.TestUnexpectedResult;
    try std.testing.expect(client2.connected.load(.acquire));
    try std.testing.expect(!client2.torn_down);
    client2.disconnect();
    beginCallTracking(null);
    c2.deinit();
    c2_live = false;
    try waitRfbTwoFixtureDone(&fixture, 1);
    try std.testing.expect(fixture.eof[1].load(.acquire));

    try std.testing.expectEqual(@as(u32, 2), fixture.accepted.load(.acquire));
    const expected1 = "\x06\x00\x00\x00\x00\x00\x00\x03xyz\x04\x01\x00\x00\x00\x00\xff\xe3";
    try std.testing.expectEqualSlices(u8, expected1, fixture.wire[0][0..expected1.len]);
    try std.testing.expectEqual(@as(u32, expected1.len), fixture.final_len[0].load(.acquire));
    const expected2 = "\x06\x00\x00\x00\x00\x00\x00\x02ok\x04\x01\x00\x00\x00\x00\xff\xe3\x04\x01\x00\x00\x00\x00\x00\x76\x04\x00\x00\x00\x00\x00\x00\x76\x04\x00\x00\x00\x00\x00\xff\xe3";
    try std.testing.expectEqualSlices(u8, expected2, fixture.wire[1][0..expected2.len]);
    try std.testing.expectEqual(@as(u32, expected2.len), fixture.final_len[1].load(.acquire));
}

test "RFB paste hard cancel after Control down releases Control and retires generation" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;

    var fixture = try RfbTwoClipboardFixture.init();
    defer fixture.close();
    try fixture.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"port\":{d},\"default\":true}}]}}",
        .{fixture.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    var c1 = CallCancel{};
    var c2 = CallCancel{};
    var c1_live = false;
    var c2_live = false;
    const pools_live = true;
    defer {
        beginCallTracking(null);
        if (c2_live) c2.deinit();
        if (c1_live) c1.deinit();
        if (pools_live) {
            h_pool.deinit();
            pool.deinit();
            connections = null;
            helper_connections = null;
            global_registry = null;
        }
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const ep = reg.getById("t") orelse return error.TestUnexpectedResult;
    const client1 = try pool.getOrConnect(ep);
    try std.testing.expect(client1.connected.load(.acquire));

    c1.deadline_ns = monotonic.nowNs() + 600 * std.time.ns_per_ms;
    beginCallTracking(&c1);
    c1_live = true;
    RfbCallBlockHook.resetCancel(&c1, 4, 1, 0, 0);
    io_deadline.test_wait_hook = RfbCallBlockHook.hook;
    defer {
        io_deadline.test_wait_hook = null;
        RfbCallBlockHook.reset(0, 0);
    }

    const r1 = try toolPasteText(arena.allocator(), try testArgs(arena.allocator(), "{\"text\":\"xyz\"}"));
    const text1 = resultText(r1);
    try std.testing.expect(r1.object.get("isError") != null and r1.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, text1, "clipboard was updated") != null);
    try std.testing.expect(std.mem.indexOf(u8, text1, "V down was not sent") != null);
    try std.testing.expect(std.mem.indexOf(u8, text1, "released in cleanup") != null);
    try std.testing.expectEqual(@as(u32, 1), RfbCallBlockHook.cancel_hits.load(.acquire));
    try std.testing.expectEqual(@as(u32, 5), RfbCallBlockHook.calls);
    try std.testing.expect(!client1.connected.load(.acquire));
    try std.testing.expect(client1.shut_down.load(.acquire));
    try std.testing.expect(client1.torn_down);
    try waitRfbTwoFixtureDone(&fixture, 0);
    try std.testing.expect(fixture.eof[0].load(.acquire));
    try std.testing.expectEqual(@as(u32, 27), fixture.final_len[0].load(.acquire));

    const expected1 = "\x06\x00\x00\x00\x00\x00\x00\x03xyz\x04\x01\x00\x00\x00\x00\xff\xe3\x04\x00\x00\x00\x00\x00\xff\xe3";
    try std.testing.expectEqualSlices(u8, expected1, fixture.wire[0][0..expected1.len]);

    io_deadline.test_wait_hook = null;
    RfbCallBlockHook.reset(0, 0);
    beginCallTracking(null);
    c1.deinit();
    c1_live = false;

    c2.deadline_ns = monotonic.nowNs() + std.time.ns_per_s;
    beginCallTracking(&c2);
    c2_live = true;
    const r2 = try toolPasteText(arena.allocator(), try testArgs(arena.allocator(), "{\"text\":\"ok\"}"));
    try std.testing.expectEqualStrings("Text pasted", resultText(r2));
    const client2 = pool.entries.get("t") orelse return error.TestUnexpectedResult;
    try std.testing.expect(client2.connected.load(.acquire));
    try std.testing.expect(!client2.torn_down);
    client2.disconnect();
    beginCallTracking(null);
    c2.deinit();
    c2_live = false;
    try waitRfbTwoFixtureDone(&fixture, 1);
    try std.testing.expect(fixture.eof[1].load(.acquire));

    try std.testing.expectEqual(@as(u32, 2), fixture.accepted.load(.acquire));
    const expected2 = "\x06\x00\x00\x00\x00\x00\x00\x02ok\x04\x01\x00\x00\x00\x00\xff\xe3\x04\x01\x00\x00\x00\x00\x00\x76\x04\x00\x00\x00\x00\x00\x00\x76\x04\x00\x00\x00\x00\x00\xff\xe3";
    try std.testing.expectEqualSlices(u8, expected2, fixture.wire[1][0..expected2.len]);
    try std.testing.expectEqual(@as(u32, expected2.len), fixture.final_len[1].load(.acquire));
}

test "RFB paste hard cancel failed cleanup retires stream and next call gets fresh connection" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;

    var fixture = try RfbTwoClipboardFixture.init();
    defer fixture.close();
    try fixture.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"port\":{d},\"default\":true}}]}}",
        .{fixture.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    var c1 = CallCancel{};
    var c2 = CallCancel{};
    var c1_live = false;
    var c2_live = false;
    const pools_live = true;
    defer {
        beginCallTracking(null);
        if (c2_live) c2.deinit();
        if (c1_live) c1.deinit();
        if (pools_live) {
            h_pool.deinit();
            pool.deinit();
            connections = null;
            helper_connections = null;
            global_registry = null;
        }
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const ep = reg.getById("t") orelse return error.TestUnexpectedResult;
    const client1 = try pool.getOrConnect(ep);
    try std.testing.expect(client1.connected.load(.acquire));

    c1.deadline_ns = monotonic.nowNs() + 600 * std.time.ns_per_ms;
    beginCallTracking(&c1);
    c1_live = true;
    RfbCallBlockHook.resetCancel(&c1, 4, 1, 5, 1);
    io_deadline.test_wait_hook = RfbCallBlockHook.hook;
    defer {
        io_deadline.test_wait_hook = null;
        RfbCallBlockHook.reset(0, 0);
    }

    const r1 = try toolPasteText(arena.allocator(), try testArgs(arena.allocator(), "{\"text\":\"xyz\"}"));
    const text1 = resultText(r1);
    try std.testing.expect(r1.object.get("isError") != null and r1.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, text1, "clipboard was updated") != null);
    try std.testing.expect(std.mem.indexOf(u8, text1, "V down was not sent") != null);
    try std.testing.expect(std.mem.indexOf(u8, text1, "Cleanup release failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, text1, "keys may remain held") != null);
    try std.testing.expect(std.mem.indexOf(u8, text1, "RFB stream was retired") != null);
    try std.testing.expectEqual(@as(u32, 1), RfbCallBlockHook.cancel_hits.load(.acquire));
    try std.testing.expect(RfbCallBlockHook.entered.load(.acquire));
    try std.testing.expectEqual(@as(u32, 5), RfbCallBlockHook.calls);
    try std.testing.expect(!client1.connected.load(.acquire));
    try std.testing.expect(client1.shut_down.load(.acquire));
    try std.testing.expect(client1.torn_down);
    try waitRfbTwoFixtureDone(&fixture, 0);
    try std.testing.expect(fixture.eof[0].load(.acquire));
    try std.testing.expectEqual(@as(u32, 19), fixture.final_len[0].load(.acquire));

    const expected1 = "\x06\x00\x00\x00\x00\x00\x00\x03xyz\x04\x01\x00\x00\x00\x00\xff\xe3";
    try std.testing.expectEqualSlices(u8, expected1, fixture.wire[0][0..expected1.len]);

    io_deadline.test_wait_hook = null;
    RfbCallBlockHook.reset(0, 0);
    beginCallTracking(null);
    c1.deinit();
    c1_live = false;

    c2.deadline_ns = monotonic.nowNs() + std.time.ns_per_s;
    beginCallTracking(&c2);
    c2_live = true;
    const r2 = try toolPasteText(arena.allocator(), try testArgs(arena.allocator(), "{\"text\":\"ok\"}"));
    try std.testing.expectEqualStrings("Text pasted", resultText(r2));
    const client2 = pool.entries.get("t") orelse return error.TestUnexpectedResult;
    try std.testing.expect(client2.connected.load(.acquire));
    try std.testing.expect(!client2.torn_down);
    client2.disconnect();
    beginCallTracking(null);
    c2.deinit();
    c2_live = false;
    try waitRfbTwoFixtureDone(&fixture, 1);
    try std.testing.expect(fixture.eof[1].load(.acquire));

    try std.testing.expectEqual(@as(u32, 2), fixture.accepted.load(.acquire));
    const expected2 = "\x06\x00\x00\x00\x00\x00\x00\x02ok\x04\x01\x00\x00\x00\x00\xff\xe3\x04\x01\x00\x00\x00\x00\x00\x76\x04\x00\x00\x00\x00\x00\x00\x76\x04\x00\x00\x00\x00\x00\xff\xe3";
    try std.testing.expectEqualSlices(u8, expected2, fixture.wire[1][0..expected2.len]);
    try std.testing.expectEqual(@as(u32, expected2.len), fixture.final_len[1].load(.acquire));
}

test "RFB write gate serializes cancellation at V-down send boundary" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;

    var fixture = try RfbTwoClipboardFixture.init();
    defer fixture.close();
    try fixture.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"port\":{d},\"default\":true}}]}}",
        .{fixture.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    var c1 = CallCancel{};
    var c2 = CallCancel{};
    var c1_live = false;
    var c2_live = false;
    const pools_live = true;
    defer {
        beginCallTracking(null);
        io_deadline.test_wait_hook = null;
        rfb_client.test_send_hook = null;
        RfbCallBlockHook.reset(0, 0);
        RfbSendGateHook.reset();
        if (c2_live) c2.deinit();
        if (c1_live) c1.deinit();
        if (pools_live) {
            h_pool.deinit();
            pool.deinit();
            connections = null;
            helper_connections = null;
            global_registry = null;
        }
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const ep = reg.getById("t") orelse return error.TestUnexpectedResult;

    // Ordering 1: cancellation completes before V-down admission. The
    // worker is paused in readiness outside the write gate, so the
    // cancellation transition acquires the gate, latches, and returns.
    const client1 = try pool.getOrConnect(ep);
    try std.testing.expect(client1.connected.load(.acquire));
    c1.deadline_ns = monotonic.nowNs() + 600 * std.time.ns_per_ms;
    beginCallTracking(&c1);
    c1_live = true;
    RfbCallBlockHook.resetCancelThread(&c1, 4, 1);
    io_deadline.test_wait_hook = RfbCallBlockHook.hook;

    const r1 = try toolPasteText(arena.allocator(), try testArgs(arena.allocator(), "{\"text\":\"xyz\"}"));
    const text1 = resultText(r1);
    try std.testing.expect(r1.object.get("isError") != null and r1.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, text1, "clipboard was updated") != null);
    try std.testing.expect(std.mem.indexOf(u8, text1, "V down was not sent") != null);
    try std.testing.expect(std.mem.indexOf(u8, text1, "released in cleanup") != null);
    try std.testing.expectEqual(@as(u32, 1), RfbCallBlockHook.cancel_hits.load(.acquire));
    try std.testing.expectEqual(@as(u32, 5), RfbCallBlockHook.calls);
    try std.testing.expect(!client1.connected.load(.acquire));
    try std.testing.expect(client1.shut_down.load(.acquire));
    try std.testing.expect(client1.torn_down);
    try waitRfbTwoFixtureDone(&fixture, 0);
    try std.testing.expect(fixture.eof[0].load(.acquire));
    try std.testing.expectEqual(@as(u32, 27), fixture.final_len[0].load(.acquire));
    const expected1 = "\x06\x00\x00\x00\x00\x00\x00\x03xyz\x04\x01\x00\x00\x00\x00\xff\xe3\x04\x00\x00\x00\x00\x00\xff\xe3";
    try std.testing.expectEqualSlices(u8, expected1, fixture.wire[0][0..expected1.len]);

    io_deadline.test_wait_hook = null;
    RfbCallBlockHook.reset(0, 0);
    beginCallTracking(null);
    c1.deinit();
    c1_live = false;

    // Ordering 2: V-down wins admission before cancellation. The admit
    // hook pauses with the write gate held and starts shutdownAll on
    // another thread; cancellation cannot complete until this send submits
    // and releases the gate. The later normal V release is refused, cleanup
    // releases V and Control, and the cancelled stream is retired.
    c2.deadline_ns = monotonic.nowNs() + std.time.ns_per_s;
    beginCallTracking(&c2);
    c2_live = true;
    RfbSendGateHook.arm(&c2);
    rfb_client.test_send_hook = RfbSendGateHook.hook;

    const r2 = try toolPasteText(arena.allocator(), try testArgs(arena.allocator(), "{\"text\":\"xyz\"}"));
    try std.testing.expect(r2.object.get("isError") == null);
    try std.testing.expectEqualStrings("Text pasted", resultText(r2));
    try std.testing.expect(RfbSendGateHook.entered.load(.acquire));
    try std.testing.expect(RfbSendGateHook.blocked_while_admitted.load(.acquire));
    try std.testing.expect(RfbSendGateHook.submitted.load(.acquire));
    try std.testing.expect(RfbSendGateHook.done.load(.acquire));
    try std.testing.expect(RfbSendGateHook.thread == null);

    const client2 = pool.entries.get("t") orelse return error.TestUnexpectedResult;
    try std.testing.expect(!client2.connected.load(.acquire));
    try std.testing.expect(client2.shut_down.load(.acquire));
    try std.testing.expect(client2.torn_down);
    try waitRfbTwoFixtureDone(&fixture, 1);
    try std.testing.expect(fixture.eof[1].load(.acquire));

    try std.testing.expectEqual(@as(u32, 2), fixture.accepted.load(.acquire));
    const expected2 = "\x06\x00\x00\x00\x00\x00\x00\x03xyz\x04\x01\x00\x00\x00\x00\xff\xe3\x04\x01\x00\x00\x00\x00\x00\x76\x04\x00\x00\x00\x00\x00\x00\x76\x04\x00\x00\x00\x00\x00\xff\xe3";
    try std.testing.expectEqualSlices(u8, expected2, fixture.wire[1][0..expected2.len]);
    try std.testing.expectEqual(@as(u32, expected2.len), fixture.final_len[1].load(.acquire));
}

test "RFB type final release via cleanup reports completed text" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;

    var fixture = try RfbTwoClipboardFixture.init();
    defer fixture.close();
    try fixture.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"port\":{d},\"default\":true}}]}}",
        .{fixture.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    var cancel = CallCancel{};
    var cancel_live = false;
    const pools_live = true;
    defer {
        beginCallTracking(null);
        if (cancel_live) cancel.deinit();
        if (pools_live) {
            h_pool.deinit();
            pool.deinit();
            connections = null;
            helper_connections = null;
            global_registry = null;
        }
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const ep = reg.getById("t") orelse return error.TestUnexpectedResult;
    const client = try pool.getOrConnect(ep);
    try std.testing.expect(client.connected.load(.acquire));

    cancel.deadline_ns = monotonic.nowNs() + 600 * std.time.ns_per_ms;
    beginCallTracking(&cancel);
    cancel_live = true;
    RfbCallBlockHook.reset(2, 1);
    io_deadline.test_wait_hook = RfbCallBlockHook.hook;
    defer {
        io_deadline.test_wait_hook = null;
        RfbCallBlockHook.reset(0, 0);
    }

    const r = try toolTypeText(arena.allocator(), try testArgs(arena.allocator(), "{\"text\":\"a\"}"));
    try std.testing.expect(r.object.get("isError") == null);
    try std.testing.expectEqualStrings("Text typed", resultText(r));
    try std.testing.expectEqual(@as(u32, 3), RfbCallBlockHook.calls);
    try std.testing.expect(RfbCallBlockHook.entered.load(.acquire));
    try std.testing.expect(client.connected.load(.acquire));
    try std.testing.expect(!client.torn_down);

    var waited: usize = 0;
    while (fixture.progress[0].load(.acquire) < 16 and waited < 500) : (waited += 1) {
        std.Thread.sleep(1 * std.time.ns_per_ms);
    }
    try std.testing.expect(fixture.progress[0].load(.acquire) >= 16);
    const expected = "\x04\x01\x00\x00\x00\x00\x00a\x04\x00\x00\x00\x00\x00\x00a";
    try std.testing.expectEqualSlices(u8, expected, fixture.wire[0][0..expected.len]);
}

test "RFB drag hard cancel after button down releases at last position and retires" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;

    var cancel = CallCancel{};
    beginCallTracking(&cancel);
    RfbCallBlockHook.resetCancel(&cancel, 3, 1, 0, 0);
    io_deadline.test_wait_hook = RfbCallBlockHook.hook;

    var fixture = try RfbPointerRecordFixture.init();
    defer fixture.close();
    try fixture.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"port\":{d},\"default\":true}}]}}",
        .{fixture.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        beginCallTracking(null);
        io_deadline.test_wait_hook = null;
        RfbCallBlockHook.reset(0, 0);
        cancel.deinit();
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const ep = reg.getById("t") orelse return error.TestUnexpectedResult;
    const client = try pool.getOrConnect(ep);
    try std.testing.expect(client.connected.load(.acquire));
    cancel.deadline_ns = monotonic.nowNs() + 800 * std.time.ns_per_ms;

    const r = try toolDrag(arena.allocator(), try testArgs(arena.allocator(), "{\"x1\":10,\"y1\":20,\"x2\":100,\"y2\":60}"));
    const text = resultText(r);
    try std.testing.expect(r.object.get("isError") != null and r.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, text, "drag moved 0 steps to (10,20)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "button release was sent at the last position in cleanup") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Not replaying over RFB") != null);
    try std.testing.expectEqual(@as(u32, 1), RfbCallBlockHook.cancel_hits.load(.acquire));
    try std.testing.expectEqual(@as(u32, 4), RfbCallBlockHook.calls);
    try std.testing.expect(!client.connected.load(.acquire));
    try std.testing.expect(client.shut_down.load(.acquire));
    try std.testing.expect(client.torn_down);

    var waited: usize = 0;
    while (fixture.mask_count.load(.acquire) < 3 and waited < 500) : (waited += 1) {
        std.Thread.sleep(1 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@as(u32, 3), fixture.mask_count.load(.acquire));
    try std.testing.expectEqual(@as(u8, 0), fixture.masks[0]);
    try std.testing.expectEqual(@as(u8, 1), fixture.masks[1]);
    try std.testing.expectEqual(@as(u8, 0), fixture.masks[2]);
    for (0..3) |i| {
        try std.testing.expectEqual(@as(u16, 10), fixture.xs[i]);
        try std.testing.expectEqual(@as(u16, 20), fixture.ys[i]);
    }
}

test "RFB drag hard cancel failed cleanup retires stream with button possibly held" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;

    var cancel = CallCancel{};
    beginCallTracking(&cancel);
    RfbCallBlockHook.resetCancel(&cancel, 3, 1, 4, 1);
    io_deadline.test_wait_hook = RfbCallBlockHook.hook;

    var fixture = try RfbPointerRecordFixture.init();
    defer fixture.close();
    try fixture.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"port\":{d},\"default\":true}}]}}",
        .{fixture.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        beginCallTracking(null);
        io_deadline.test_wait_hook = null;
        RfbCallBlockHook.reset(0, 0);
        cancel.deinit();
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const ep = reg.getById("t") orelse return error.TestUnexpectedResult;
    const client = try pool.getOrConnect(ep);
    try std.testing.expect(client.connected.load(.acquire));
    cancel.deadline_ns = monotonic.nowNs() + 800 * std.time.ns_per_ms;

    const r = try toolDrag(arena.allocator(), try testArgs(arena.allocator(), "{\"x1\":10,\"y1\":20,\"x2\":100,\"y2\":60}"));
    const text = resultText(r);
    try std.testing.expect(r.object.get("isError") != null and r.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, text, "drag moved 0 steps to (10,20)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Cleanup button release failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "button may remain held") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "RFB stream was retired") != null);
    try std.testing.expectEqual(@as(u32, 1), RfbCallBlockHook.cancel_hits.load(.acquire));
    try std.testing.expect(RfbCallBlockHook.entered.load(.acquire));
    try std.testing.expectEqual(@as(u32, 4), RfbCallBlockHook.calls);
    try std.testing.expect(!client.connected.load(.acquire));
    try std.testing.expect(client.shut_down.load(.acquire));
    try std.testing.expect(client.torn_down);

    var waited: usize = 0;
    while (fixture.mask_count.load(.acquire) < 2 and waited < 500) : (waited += 1) {
        std.Thread.sleep(1 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@as(u32, 2), fixture.mask_count.load(.acquire));
    try std.testing.expectEqual(@as(u8, 0), fixture.masks[0]);
    try std.testing.expectEqual(@as(u8, 1), fixture.masks[1]);
}

fn resourceHasUri(items: []const JsonValue, uri: []const u8) bool {
    for (items) |item| {
        if (item != .object) continue;
        const u = item.object.get("uri") orelse continue;
        if (u == .string and std.mem.eql(u8, u.string, uri)) return true;
    }
    return false;
}

fn templateHasUri(items: []const JsonValue, uri_template: []const u8) bool {
    for (items) |item| {
        if (item != .object) continue;
        const u = item.object.get("uriTemplate") orelse continue;
        if (u == .string and std.mem.eql(u8, u.string, uri_template)) return true;
    }
    return false;
}

test "resource list and templates follow endpoint protocols" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg =
        \\{"endpoints":[
        \\ {"id":"agent","host":"127.0.0.1","default":true,"protocols":{"winmcp":{"port":9800}}},
        \\ {"id":"vnc","host":"127.0.0.1","protocols":{"vnc":{"port":5900}}}
        \\]}
    ;
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const list_json = try buildResourceList(arena.allocator());
    const parsed_list = try std.json.parseFromSlice(JsonValue, arena.allocator(), list_json, .{});
    defer parsed_list.deinit();
    try std.testing.expect(parsed_list.value == .array);
    const resources = parsed_list.value.array.items;
    try std.testing.expectEqual(@as(usize, 17), resources.len);
    try std.testing.expect(resourceHasUri(resources, "vnc://screenshot"));
    try std.testing.expect(resourceHasUri(resources, "desktop://agent"));
    try std.testing.expect(resourceHasUri(resources, "desktop://agent/features"));
    try std.testing.expect(resourceHasUri(resources, "desktop://agent/screenshot"));
    try std.testing.expect(resourceHasUri(resources, "desktop://agent/windows"));
    try std.testing.expect(resourceHasUri(resources, "desktop://agent/ui-tree"));
    try std.testing.expect(resourceHasUri(resources, "desktop://agent/clipboard"));
    try std.testing.expect(resourceHasUri(resources, "desktop://agent/browser/marionette"));
    try std.testing.expect(resourceHasUri(resources, "desktop://agent/browser/marionette/screenshot"));
    try std.testing.expect(resourceHasUri(resources, "desktop://agent/browser/devtools"));
    try std.testing.expect(resourceHasUri(resources, "desktop://agent/browser/tabs"));
    try std.testing.expect(resourceHasUri(resources, "desktop://agent/browser/console"));
    try std.testing.expect(resourceHasUri(resources, "desktop://agent/browser/network"));
    try std.testing.expect(resourceHasUri(resources, "desktop://vnc"));
    try std.testing.expect(resourceHasUri(resources, "desktop://vnc/features"));
    try std.testing.expect(resourceHasUri(resources, "desktop://vnc/screenshot"));
    try std.testing.expect(resourceHasUri(resources, "desktop://vnc/clipboard"));
    try std.testing.expect(!resourceHasUri(resources, "desktop://vnc/windows"));
    try std.testing.expect(!resourceHasUri(resources, "desktop://vnc/ui-tree"));
    try std.testing.expect(!resourceHasUri(resources, "desktop://vnc/browser/marionette"));
    try std.testing.expect(std.mem.indexOf(u8, list_json, "vnc_browser_state") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_json, "vnc_browser_console") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_json, "vnc_browser_network") != null);

    const templates_json = try buildResourceTemplates(arena.allocator());
    const parsed_templates = try std.json.parseFromSlice(JsonValue, arena.allocator(), templates_json, .{});
    defer parsed_templates.deinit();
    try std.testing.expect(parsed_templates.value == .array);
    const templates = parsed_templates.value.array.items;
    try std.testing.expectEqual(@as(usize, 23), templates.len);
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/features"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/screenshot"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/monitor/{n}/screenshot"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/windows"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/windows/{window_id}"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/windows/{window_id}/screenshot"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/windows/{window_id}/ui-tree"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/windows/{window_id}/ui-tree/{node_id}"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/ui-tree"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/clipboard"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/browser/marionette"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/browser/marionette/screenshot"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/browser/elements"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/browser/elements/{handle}/text"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/browser/elements/{handle}/screenshot"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/browser/devtools"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/browser/tabs"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/browser/console"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/browser/network"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/browser/network/{seq}"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/browser/network/resource/{resource_id}"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/browser/dom"));
    for ([_][]const u8{
        "vnc_browser_find",  "vnc_browser_text",    "vnc_browser_screenshot",
        "vnc_browser_state", "vnc_browser_console", "vnc_browser_network",
        "vnc_browser_dom",
    }) |former| {
        try std.testing.expect(std.mem.indexOf(u8, templates_json, former) != null);
    }
}

test "resource templates gate agent-only views by configured protocols" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg =
        \\{"endpoints":[
        \\ {"id":"vnc","host":"127.0.0.1","default":true,"protocols":{"vnc":{"port":5900}}}
        \\]}
    ;
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const templates_json = try buildResourceTemplates(arena.allocator());
    const parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), templates_json, .{});
    defer parsed.deinit();
    const templates = parsed.value.array.items;
    try std.testing.expectEqual(@as(usize, 5), templates.len);
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/features"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/screenshot"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/monitor/{n}/screenshot"));
    try std.testing.expect(templateHasUri(templates, "desktop://{endpoint}/clipboard"));
    try std.testing.expect(!templateHasUri(templates, "desktop://{endpoint}/windows"));
    try std.testing.expect(!templateHasUri(templates, "desktop://{endpoint}/ui-tree"));
    try std.testing.expect(!templateHasUri(templates, "desktop://{endpoint}/browser/marionette"));
}

test "subscription URI parser validates targets and endpoint protocols" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg =
        \\{"endpoints":[
        \\ {"id":"agent","host":"127.0.0.1","default":true,"protocols":{"winmcp":{"port":9800}}},
        \\ {"id":"vnc","host":"127.0.0.1","protocols":{"vnc":{"port":5900}}}
        \\]}
    ;
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    const cases = [_]struct {
        uri: []const u8,
        kind: subscriptions_mod.Kind,
        window_id: ?[]const u8,
    }{
        .{ .uri = "desktop://agent/features", .kind = .features, .window_id = null },
        .{ .uri = "desktop://agent/windows", .kind = .windows, .window_id = null },
        .{ .uri = "desktop://agent/windows/w-0123456789abcdef", .kind = .window, .window_id = "w-0123456789abcdef" },
        .{ .uri = "desktop://agent/windows/w-0123456789abcdef/screenshot", .kind = .window_screenshot, .window_id = "w-0123456789abcdef" },
        .{ .uri = "desktop://agent/windows/w-0123456789abcdef/ui-tree?depth=2&include=actions", .kind = .window_ui_tree, .window_id = "w-0123456789abcdef" },
        .{ .uri = "desktop://agent/windows/w-0123456789abcdef/ui-tree/n-0123456789abcdef", .kind = .window_ui_tree, .window_id = "w-0123456789abcdef" },
        .{ .uri = "desktop://agent/ui-tree?limit=10", .kind = .ui_tree, .window_id = null },
        .{ .uri = "desktop://agent/clipboard", .kind = .clipboard, .window_id = null },
        .{ .uri = "desktop://agent/screenshot", .kind = .screenshot, .window_id = null },
        .{ .uri = "desktop://agent/monitor/0/screenshot", .kind = .monitor_screenshot, .window_id = null },
        .{ .uri = "vnc://screenshot", .kind = .screenshot, .window_id = null },
        .{ .uri = "vnc://screenshot/agent", .kind = .screenshot, .window_id = null },
    };
    for (cases) |case| {
        const target = try parseSubscriptionUri(allocator, case.uri);
        defer if (target.window_id) |w| allocator.free(w);
        try std.testing.expectEqualStrings("agent", target.endpoint_id);
        try std.testing.expectEqual(case.kind, target.kind);
        if (case.window_id) |want| {
            try std.testing.expect(target.window_id != null);
            try std.testing.expectEqualStrings(want, target.window_id.?);
        } else {
            try std.testing.expect(target.window_id == null);
        }
    }
    try std.testing.expectError(error.ResourceUnsupported, parseSubscriptionUri(allocator, "desktop://vnc/windows"));
    try std.testing.expectError(error.ResourceUnsupported, parseSubscriptionUri(allocator, "desktop://agent/browser/dom?selector=h1"));
    try std.testing.expectError(error.ResourceNotFound, parseSubscriptionUri(allocator, "desktop://missing/windows"));
    try std.testing.expectError(error.ResourceNotFound, parseSubscriptionUri(allocator, "desktop://agent/windows/%77-1"));
    try std.testing.expectError(error.ResourceInvalidArgument, parseSubscriptionUri(allocator, "desktop://agent/windows?depth=2"));
    try std.testing.expectError(error.ResourceInvalidArgument, parseSubscriptionUri(allocator, "desktop://agent/ui-tree?depth=99"));
    try std.testing.expectError(error.ResourceNotFound, parseSubscriptionUri(allocator, "http://example"));
}

test "features resource ignores notification events on protocol 1 agents" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const caps =
        "{\"status\":\"ok\",\"data\":{\"version\":\"0.9.0\",\"protocol\":1," ++
        "\"commands\":[\"capabilities\"]," ++
        "\"notifications\":{\"events\":[\"windows_changed\"]}}}\n";
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = caps,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const res = try readResource(arena.allocator(), "desktop://agent/features");
    const text = switch (res) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    const parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), text.body, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("agent").?.object.get("legacy").?.bool);
    const events = parsed.value.object.get("resources").?.object.get("subscription_events").?.array.items;
    try std.testing.expectEqual(@as(usize, 0), events.len);
}

test "desktop resources serve composite state and agent views" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const jpeg = try makeTestJpeg(arena.allocator(), 1280, 1024);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    const capabilities_v2 = try testV2Caps(allocator, .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\",\"cursor_position\",\"active_window\",\"window_list\",\"ui_tree\",\"clipboard_get\",\"shutdown\"",
        .native = "\"screenshot\",\"cursor_compose\"",
        .families = "\"capability\":[\"capabilities\",\"shutdown\"],\"screen\":[\"screen_info\",\"screenshot\",\"cursor_position\"],\"window\":[\"active_window\",\"window_list\"],\"clipboard\":[\"clipboard_get\"],\"uia\":[\"ui_tree\"]",
        .monitors = "[{\"x\":0,\"y\":0,\"w\":1280,\"h\":1024,\"primary\":true},{\"x\":1920,\"y\":0,\"w\":1280,\"h\":1024,\"primary\":false}]",
    });
    defer allocator.free(capabilities_v2);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .screenshot_resp = jpeg.response,
        .screen_info_resp = "{\"status\":\"ok\",\"data\":{\"monitors\":[{\"x\":0,\"y\":0,\"w\":1280,\"h\":1024,\"primary\":true},{\"x\":1920,\"y\":0,\"w\":1280,\"h\":1024,\"primary\":false}],\"dpi\":144}}\n",
        .capabilities_resp = capabilities_v2,
        .active_window_resp = "{\"status\":\"ok\",\"data\":{\"title\":\"Editor\",\"class\":\"Notepad\",\"x\":1,\"y\":2,\"w\":3,\"h\":4,\"pid\":9}}\n",
        .cursor_resp = "{\"status\":\"ok\",\"data\":{\"x\":5,\"y\":6}}\n",
        .window_list_resp = "{\"status\":\"ok\",\"data\":{\"windows\":[{\"title\":\"Editor\"}]}}\n",
        .ui_tree_resp = "{\"status\":\"ok\",\"data\":{\"name\":\"Root\",\"controlType\":\"Window\",\"automationId\":\"\",\"className\":\"Notepad\",\"isEnabled\":true,\"x\":0,\"y\":0,\"w\":100,\"h\":100,\"children\":[]}}\n",
        .clipboard_responses = .{ "{\"status\":\"ok\",\"data\":{\"text\":\"hello <clip>\"}}\n", null, null, null, null, null, null, null, null, null },
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"agent\",\"host\":\"127.0.0.1\",\"default\":true,\"protocols\":{{\"winmcp\":{{\"port\":{d}}}}}}},{{\"id\":\"vnc\",\"host\":\"127.0.0.1\",\"protocols\":{{\"vnc\":{{\"port\":5900}}}}}}]}}",
        .{agent.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    const state = try readResource(arena.allocator(), "desktop://agent");
    const state_text = switch (state) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("application/json", state_text.mime_type);
    const state_parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), state_text.body, .{});
    defer state_parsed.deinit();
    const root = state_parsed.value.object;
    const ep_state = root.get("endpoint").?.object;
    try std.testing.expectEqualStrings("agent", ep_state.get("id").?.string);
    try std.testing.expect(ep_state.get("winmcp_enabled").?.bool);
    try std.testing.expect(!ep_state.get("vnc_enabled").?.bool);
    try std.testing.expect(!root.get("vnc").?.object.get("connected").?.bool);
    const wm = root.get("winmcp").?.object;
    const wm_caps = wm.get("capabilities").?.object.get("data").?.object;
    try std.testing.expectEqualStrings("0.9.0", wm_caps.get("version").?.string);
    try std.testing.expectEqual(@as(i64, 2), wm_caps.get("protocol").?.integer);
    try std.testing.expectEqual(@as(i64, 1), wm_caps.get("session").?.object.get("id").?.integer);
    try std.testing.expectEqualStrings("active", wm_caps.get("session").?.object.get("state").?.string);
    try std.testing.expectEqualStrings("unlocked", wm_caps.get("session").?.object.get("locked").?.string);
    try std.testing.expectEqualStrings("medium", wm_caps.get("integrity").?.string);
    try std.testing.expectEqual(@as(usize, 2), wm_caps.get("monitors").?.array.items.len);
    try std.testing.expect(wm_caps.get("monitors_complete").?.bool);
    try std.testing.expectEqual(@as(i64, 96), wm_caps.get("dpi").?.integer);
    try std.testing.expect(wm_caps.get("dpi_known").?.bool);
    try std.testing.expectEqual(@as(u32, 1), agent.capabilities_calls.load(.acquire));
    try std.testing.expect(agent.findRequest("\"command\":\"capabilities\",\"protocol\":2") != null);
    const monitors = wm.get("screen_info").?.object.get("data").?.object.get("monitors").?.array;
    try std.testing.expectEqual(@as(usize, 2), monitors.items.len);
    try std.testing.expectEqual(@as(i64, 5), wm.get("cursor_position").?.object.get("data").?.object.get("x").?.integer);
    try std.testing.expectEqualStrings("Editor", wm.get("active_window").?.object.get("data").?.object.get("title").?.string);
    try std.testing.expect(agent.findRequest("\"command\":\"capabilities\"") != null);
    try std.testing.expect(agent.findRequest("\"command\":\"screen_info\"") != null);
    try std.testing.expect(agent.findRequest("\"command\":\"cursor_position\"") != null);
    try std.testing.expect(agent.findRequest("\"command\":\"active_window\"") != null);

    const shot = try readResource(arena.allocator(), "desktop://agent/screenshot");
    const shot_img = switch (shot) {
        .image => |v| v,
        else => return error.TestUnexpectedResult,
    };
    try expectJpegBase64(shot_img.base64, jpeg.b64_len);
    try std.testing.expect(std.mem.indexOf(u8, shot_img.meta_text, "1280x1024") != null);
    const shot_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, shot_req, "\"command\":\"screenshot\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, shot_req, "\"cursor\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, shot_req, "\"x\":") == null);

    const mon_shot = try readResource(arena.allocator(), "desktop://agent/monitor/1/screenshot");
    const mon_img = switch (mon_shot) {
        .image => |v| v,
        else => return error.TestUnexpectedResult,
    };
    try expectJpegBase64(mon_img.base64, jpeg.b64_len);
    try std.testing.expect(std.mem.indexOf(u8, mon_img.meta_text, "monitor 1") != null);
    const mon_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, mon_req, "\"x\":1920,\"y\":0,\"w\":1280,\"h\":1024") != null);
    try std.testing.expect(std.mem.indexOf(u8, mon_req, "\"cursor\":1") != null);

    const windows = try readResource(arena.allocator(), "desktop://agent/windows");
    const windows_text = switch (windows) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("application/json", windows_text.mime_type);
    try std.testing.expect(std.mem.indexOf(u8, windows_text.body, "\"schema\":\"desktop.windows.v0\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, windows_text.body, "\"title\":\"Editor\"") != null);
    try std.testing.expect(agent.findRequest("\"command\":\"window_list\"") != null);
    try std.testing.expectError(error.ResourceUnsupported, readResource(arena.allocator(), "desktop://agent/windows/w-0000000000000000"));
    try std.testing.expectError(error.ResourceUnsupported, readResource(arena.allocator(), "desktop://agent/windows/w-0000000000000000/screenshot"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/windows?x=1"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/screenshot?x=1"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/ui-tree?depth=5&depth=6"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/ui-tree?foo=1"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/ui-tree?depth=abc"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/ui-tree?limit=0"));
    try std.testing.expectError(error.ResourceUnsupported, readResource(arena.allocator(), "desktop://agent/ui-tree?limit=5"));
    try std.testing.expectError(error.ResourceUnsupported, readResource(arena.allocator(), "desktop://agent/ui-tree?depth=11"));
    try std.testing.expectError(error.ResourceUnsupported, readResource(arena.allocator(), "desktop://agent/ui-tree?include=actions"));
    const ui5 = try readResource(arena.allocator(), "desktop://agent/ui-tree?depth=5");
    const ui5_text = switch (ui5) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(std.mem.indexOf(u8, ui5_text.body, "\"name\":\"Root\"") != null);
    try std.testing.expect(agent.findRequest("\"command\":\"ui_tree\",\"depth\":5") != null);

    const ui = try readResource(arena.allocator(), "desktop://agent/ui-tree");
    const ui_text = switch (ui) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("application/json", ui_text.mime_type);
    try std.testing.expect(std.mem.indexOf(u8, ui_text.body, "\"name\":\"Root\"") != null);
    try std.testing.expect(agent.findRequest("\"command\":\"ui_tree\",\"depth\":3") != null);

    const clip = try readResource(arena.allocator(), "desktop://agent/clipboard");
    const clip_text = switch (clip) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("text/plain", clip_text.mime_type);
    try std.testing.expectEqualStrings("hello <clip>", clip_text.body);

    const alias = try readResource(arena.allocator(), "vnc://screenshot/agent");
    const alias_img = switch (alias) {
        .image => |v| v,
        else => return error.TestUnexpectedResult,
    };
    try expectJpegBase64(alias_img.base64, jpeg.b64_len);
    try std.testing.expect(std.mem.indexOf(u8, alias_img.meta_text, "WinMCP agent DXGI capture") != null);

    const vnc_state = try readResource(arena.allocator(), "desktop://vnc");
    const vnc_text = switch (vnc_state) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    const vnc_parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), vnc_text.body, .{});
    defer vnc_parsed.deinit();
    try std.testing.expect(vnc_parsed.value.object.get("endpoint").?.object.get("vnc_enabled").?.bool);
    try std.testing.expect(!vnc_parsed.value.object.get("endpoint").?.object.get("winmcp_enabled").?.bool);
    try std.testing.expect(vnc_parsed.value.object.get("winmcp") == null);

    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://missing"));
    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://agent/monitor/2/screenshot"));
    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://agent/monitor/x/screenshot"));
    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "vnc://screenshots"));
    try std.testing.expectError(error.ResourceUnsupported, readResource(arena.allocator(), "desktop://vnc/windows"));
    try std.testing.expectError(error.ResourceUnsupported, readResource(arena.allocator(), "desktop://vnc/windows/w-0000000000000000"));
    try std.testing.expectError(error.ResourceUnsupported, readResource(arena.allocator(), "desktop://vnc/windows/w-0000000000000000/screenshot"));
    try std.testing.expectError(error.ResourceUnsupported, readResource(arena.allocator(), "desktop://vnc/ui-tree"));
    try std.testing.expectError(error.ResourceUnsupported, readResource(arena.allocator(), "desktop://vnc/browser/marionette"));
    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "http://example"));
    // Agent resource reads never acquire an RFB connection.
    try std.testing.expectEqual(@as(usize, 0), pool.entries.count());
}

test "composite resource reuses capabilities and reports gated fields" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const caps_v2 = try testV2Caps(allocator, .{
        .commands = "\"capabilities\",\"cursor_position\"",
        .native = "",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"cursor_position\"]",
        .monitors = "[]",
        .locked = true,
    });
    defer allocator.free(caps_v2);
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = caps_v2,
        .cursor_resp = "{\"status\":\"ok\",\"data\":{\"x\":5,\"y\":6}}\n",
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const state = try readResource(arena.allocator(), "desktop://agent");
    const text = switch (state) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    const parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), text.body, .{});
    defer parsed.deinit();
    const wm = parsed.value.object.get("winmcp").?.object;
    try std.testing.expectEqual(@as(i64, 2), wm.get("capabilities").?.object.get("data").?.object.get("protocol").?.integer);
    try std.testing.expectEqualStrings("locked", wm.get("capabilities").?.object.get("data").?.object.get("session").?.object.get("locked").?.string);
    try std.testing.expectEqualStrings("unsupported", wm.get("screen_info").?.object.get("error").?.string);
    try std.testing.expectEqualStrings("unsupported", wm.get("active_window").?.object.get("error").?.string);
    try std.testing.expectEqual(@as(i64, 5), wm.get("cursor_position").?.object.get("data").?.object.get("x").?.integer);
    try std.testing.expectEqual(@as(u32, 1), agent.capabilities_calls.load(.acquire));
    try std.testing.expect(agent.findRequest("\"command\":\"screen_info\"") == null);
    try std.testing.expect(agent.findRequest("\"command\":\"active_window\"") == null);
    try std.testing.expectError(error.ResourceUnsupported, readResource(arena.allocator(), "desktop://agent/windows"));
    try std.testing.expect(agent.findRequest("\"command\":\"window_list\"") == null);
}

test "desktop resource URIs percent-encode endpoint ids and round trip" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg =
        \\{"endpoints":[
        \\ {"id":"a/b","host":"127.0.0.1","protocols":{}},
        \\ {"id":"a\"b\\c","host":"127.0.0.1","protocols":{}},
        \\ {"id":"sp ace","host":"127.0.0.1","protocols":{}}
        \\]}
    ;
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const list_json = try buildResourceList(arena.allocator());
    const parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), list_json, .{});
    defer parsed.deinit();
    const resources = parsed.value.array.items;
    try std.testing.expectEqual(@as(usize, 7), resources.len);
    try std.testing.expect(resourceHasUri(resources, "desktop://a%2Fb"));
    try std.testing.expect(resourceHasUri(resources, "desktop://a%2Fb/features"));
    try std.testing.expect(resourceHasUri(resources, "desktop://a%22b%5Cc"));
    try std.testing.expect(resourceHasUri(resources, "desktop://sp%20ace"));

    const pairs = [_]struct { uri: []const u8, id: []const u8 }{
        .{ .uri = "desktop://a%2Fb", .id = "a/b" },
        .{ .uri = "desktop://a%22b%5Cc", .id = "a\"b\\c" },
        .{ .uri = "desktop://sp%20ace", .id = "sp ace" },
    };
    for (pairs) |pair| {
        const res = try readResource(arena.allocator(), pair.uri);
        const txt = switch (res) {
            .text => |t| t,
            else => return error.TestUnexpectedResult,
        };
        const body = try std.json.parseFromSlice(JsonValue, arena.allocator(), txt.body, .{});
        defer body.deinit();
        try std.testing.expectEqualStrings(pair.id, body.value.object.get("endpoint").?.object.get("id").?.string);
    }

    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://a b"));
    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://a%2"));
    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://a%ZZb"));
    // Equivalent noncanonical encodings are rejected.
    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://%61%2Fb"));
    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://a%2fb"));
}

test "desktop resource helper envelopes are validated" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = "{\"status\":\"ok\",\"data\":{\"version\":\"0.9.0\",\"protocol\":1}}\n",
        .screen_info_resp = "{\"status\":\"error\",\"message\":\"No screen info\"}\n",
        .cursor_resp = "{\"status\":\"ok\",\"data\":[]}\n",
        .active_window_resp = "{\"status\":\"ok\",\"data\":[]}\n",
        .window_list_resp = "{\"status\":\"ok\",\"data\":{}}\n",
        .ui_tree_resp = "{\"status\":\"ok\",\"data\":{}}\n",
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"default\":true,\"protocols\":{{\"winmcp\":{{\"port\":{d}}}}}}}]}}",
        .{agent.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    const state = try readResource(arena.allocator(), "desktop://t");
    const text = switch (state) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    const parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), text.body, .{});
    defer parsed.deinit();
    const wm = parsed.value.object.get("winmcp").?.object;
    try std.testing.expectEqualStrings("0.9.0", wm.get("capabilities").?.object.get("data").?.object.get("version").?.string);
    try std.testing.expectEqualStrings("rejected", wm.get("screen_info").?.object.get("error").?.string);
    try std.testing.expectEqualStrings("invalid reply", wm.get("cursor_position").?.object.get("error").?.string);
    try std.testing.expectEqualStrings("invalid reply", wm.get("active_window").?.object.get("error").?.string);
    try std.testing.expectError(error.ResourceUnavailable, readResource(arena.allocator(), "desktop://t/windows"));
    try std.testing.expectError(error.ResourceUnavailable, readResource(arena.allocator(), "desktop://t/ui-tree"));
}

test "desktop clipboard resource consumes queued RFB cut text after update" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var fixture = try RfbClipboardResourceFixture.init(.queued_frame_then_cut);
    defer fixture.close();
    try fixture.start();

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .clipboard_responses = .{ "{\"status\":\"error\",\"message\":\"Unknown command: clipboard_get\"}\n", "{\"status\":\"error\",\"message\":\"Unknown command: clipboard_get\"}\n", null, null, null, null, null, null, null, null },
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"default\":true,\"protocols\":{{\"winmcp\":{{\"port\":{d}}},\"vnc\":{{\"port\":{d}}}}}}}]}}",
        .{ agent.listener.listen_address.getPort(), fixture.listener.listen_address.getPort() },
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const res = try readResource(arena.allocator(), "desktop://t/clipboard");
    const txt = switch (res) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("text/plain", txt.mime_type);
    try std.testing.expectEqualStrings("queued-after-frame", txt.body);

    // A second read returns the last complete observation on the healthy
    // connection without requiring another ServerCutText frame.
    const second_start = monotonic.nowNs();
    const res2 = try readResource(arena.allocator(), "desktop://t/clipboard");
    const txt2 = switch (res2) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("queued-after-frame", txt2.body);
    try std.testing.expect(monotonic.nowNs() - second_start < 500 * std.time.ns_per_ms);

    var waited: usize = 0;
    while (!fixture.request_seen.load(.acquire) and waited < 500) : (waited += 1) {
        std.Thread.sleep(1 * std.time.ns_per_ms);
    }
    try std.testing.expect(fixture.request_seen.load(.acquire));
    try std.testing.expect(!fixture.failure.load(.acquire));
}

test "desktop clipboard resource drains queued burst to newest observation" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var fixture = try RfbClipboardResourceFixture.init(.burst_two_cuts);
    defer fixture.close();
    try fixture.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"default\":true,\"protocols\":{{\"vnc\":{{\"port\":{d}}}}}}}]}}",
        .{fixture.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const res = try readResource(arena.allocator(), "desktop://t/clipboard");
    const txt = switch (res) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("new", txt.body);
    const res2 = try readResource(arena.allocator(), "desktop://t/clipboard");
    const txt2 = switch (res2) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("new", txt2.body);
    try std.testing.expect(!fixture.failure.load(.acquire));
}

test "desktop clipboard resource invalidates cache on over-limit RFB observation" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var fixture = try RfbClipboardResourceFixture.init(.over_limit_after_small);
    defer fixture.close();
    try fixture.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"default\":true,\"protocols\":{{\"vnc\":{{\"port\":{d}}}}}}}]}}",
        .{fixture.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    try std.testing.expectError(error.ResourceUnavailable, readResource(arena.allocator(), "desktop://t/clipboard"));
    // No new frame is required for the invalidated cache to stay unavailable.
    const second_start = monotonic.nowNs();
    try std.testing.expectError(error.ResourceUnavailable, readResource(arena.allocator(), "desktop://t/clipboard"));
    try std.testing.expect(monotonic.nowNs() - second_start < 500 * std.time.ns_per_ms);
    try std.testing.expect(!fixture.failure.load(.acquire));
}

test "desktop clipboard resource bounds RFB observation by resource deadline" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var fixture = try RfbClipboardResourceFixture.init(.silent);
    defer fixture.close();
    try fixture.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"default\":true,\"protocols\":{{\"vnc\":{{\"port\":{d}}}}}}}]}}",
        .{fixture.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    test_resource_budget_ns = 200 * std.time.ns_per_ms;
    defer test_resource_budget_ns = null;
    const start = monotonic.nowNs();
    try std.testing.expectError(error.ResourceUnavailable, readResource(arena.allocator(), "desktop://t/clipboard"));
    const elapsed = monotonic.nowNs() - start;
    try std.testing.expect(elapsed < 800 * std.time.ns_per_ms);
    try std.testing.expect(fixture.request_seen.load(.acquire));
}

test "desktop clipboard resource surfaces RFB receive failure" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var fixture = try RfbClipboardResourceFixture.init(.eof_after_request);
    defer fixture.close();
    try fixture.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"default\":true,\"protocols\":{{\"vnc\":{{\"port\":{d}}}}}}}]}}",
        .{fixture.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    test_resource_budget_ns = 800 * std.time.ns_per_ms;
    defer test_resource_budget_ns = null;
    const start = monotonic.nowNs();
    try std.testing.expectError(error.ResourceUnavailable, readResource(arena.allocator(), "desktop://t/clipboard"));
    const elapsed = monotonic.nowNs() - start;
    try std.testing.expect(elapsed < 700 * std.time.ns_per_ms);
}

test "cursor-specific screenshot rejection retries raw on all capture consumers" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const jpeg = try makeTestJpeg(allocator, 0, 0);
    defer allocator.free(jpeg.response);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .cursor_reject = true,
        .screenshot_resp = jpeg.response,
    };
    defer agent.close();
    try agent.start();

    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const shot_res = try toolScreenshot(arena.allocator(), null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(shot_res), "Resolution: 1920x1080") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(shot_res), "WinMCP agent DXGI capture") != null);
    const shot_content = shot_res.object.get("content").?.array;
    try std.testing.expectEqual(@as(usize, 2), shot_content.items.len);
    try std.testing.expectEqualStrings("image", shot_content.items[1].object.get("type").?.string);
    try expectJpegBase64(shot_content.items[1].object.get("data").?.string, jpeg.b64_len);
    try std.testing.expectEqual(@as(u32, 2), agent.screenshot_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), agent.screenshot_cursor_count.load(.acquire));
    try std.testing.expectEqual(@as(i32, 1), agent.screenshot_cursor_modes[0]);
    try std.testing.expectEqual(@as(i32, 0), agent.screenshot_cursor_modes[1]);

    const resource = try readResource(arena.allocator(), "vnc://screenshot");
    const resource_img = switch (resource) {
        .image => |v| v,
        else => return error.TestUnexpectedResult,
    };
    try expectJpegBase64(resource_img.base64, jpeg.b64_len);
    try std.testing.expect(std.mem.indexOf(u8, resource_img.meta_text, "1920x1080") != null);
    try std.testing.expectEqual(@as(u32, 4), agent.screenshot_calls.load(.acquire));
    try std.testing.expectEqual(@as(i32, 1), agent.screenshot_cursor_modes[2]);
    try std.testing.expectEqual(@as(i32, 0), agent.screenshot_cursor_modes[3]);

    const click_start = agent.requestCount();
    const click_res = try toolClick(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(click_res), "Clicked at (10, 20)") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(click_res), "Click marker requested at click location") != null);
    const click_content = click_res.object.get("content").?.array;
    try std.testing.expectEqual(@as(usize, 2), click_content.items.len);
    try expectJpegBase64(click_content.items[1].object.get("data").?.string, jpeg.b64_len);
    try std.testing.expectEqual(@as(u32, 6), agent.screenshot_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.mouse_click_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.click_marker_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 6), agent.screenshot_cursor_count.load(.acquire));
    const expected_modes = [_]i32{ 1, 0, 1, 0, 1, 0 };
    for (expected_modes, 0..) |mode, i| try std.testing.expectEqual(mode, agent.screenshot_cursor_modes[i]);
    // Clicking happens exactly once, before marker and capture retries.
    try std.testing.expectEqual(click_start + 5, agent.requestCount());
    try std.testing.expect(std.mem.indexOf(u8, agent.recordedRequest(click_start), "\"command\":\"mouse_click\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, agent.recordedRequest(click_start + 1), "\"command\":\"click_marker\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, agent.recordedRequest(click_start + 2), "\"command\":\"screenshot\",\"quality\":65,\"cursor\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, agent.recordedRequest(click_start + 3), "\"command\":\"screenshot\",\"quality\":65,\"cursor\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, agent.recordedRequest(click_start + 4), "\"command\":\"screen_info\"") != null);
}

test "non-cursor screenshot failure does not retry raw" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .screenshot_resp = "{\"status\":\"error\",\"message\":\"Native DLL not loaded — screenshot unavailable\"}\n",
    };
    defer agent.close();
    try agent.start();

    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const shot = try toolScreenshot(arena.allocator(), null);
    try std.testing.expect(shot.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(shot), "no VNC fallback is configured") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.screenshot_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.screenshot_cursor_count.load(.acquire));
    try std.testing.expectEqual(@as(i32, 1), agent.screenshot_cursor_modes[0]);
}

test "cursor capture failure from rotation also retries raw" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const jpeg = try makeTestJpeg(allocator, 64, 64);
    defer allocator.free(jpeg.response);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .cursor_reject = true,
        .cursor_reject_resp = "{\"status\":\"error\",\"message\":\"Cursor capture request failed (DPI scope, rotation, or pointer shape error)\"}\n",
        .screenshot_resp = jpeg.response,
    };
    defer agent.close();
    try agent.start();

    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const shot_res = try toolScreenshot(arena.allocator(), null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(shot_res), "Resolution: 64x64") != null);
    const shot_content = shot_res.object.get("content").?.array;
    try std.testing.expectEqual(@as(usize, 2), shot_content.items.len);
    try expectJpegBase64(shot_content.items[1].object.get("data").?.string, jpeg.b64_len);
    try std.testing.expectEqual(@as(u32, 2), agent.screenshot_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), agent.screenshot_cursor_count.load(.acquire));
    try std.testing.expectEqual(@as(i32, 1), agent.screenshot_cursor_modes[0]);
    try std.testing.expectEqual(@as(i32, 0), agent.screenshot_cursor_modes[1]);
}

test "click without confirmed marker does not claim marker visibility" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const jpeg = try makeTestJpeg(allocator, 64, 64);
    defer allocator.free(jpeg.response);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .marker_reject = true,
        .screenshot_resp = jpeg.response,
    };
    defer agent.close();
    try agent.start();

    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const click_res = try toolClick(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(click_res), "marker request was not acknowledged") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(click_res), "Click marker requested at click location") == null);
    const click_content = click_res.object.get("content").?.array;
    try std.testing.expectEqual(@as(usize, 2), click_content.items.len);
    try expectJpegBase64(click_content.items[1].object.get("data").?.string, jpeg.b64_len);
    try std.testing.expectEqual(@as(u32, 1), agent.mouse_click_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.click_marker_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.screenshot_calls.load(.acquire));
}

test "click without confirmation image reports completed click and no image" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .screenshot_resp = "{\"status\":\"error\",\"message\":\"Screenshot capture failed (error -1)\"}\n",
    };
    defer agent.close();
    try agent.start();

    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const click_res = try toolClick(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(click_res), "Clicked at (10, 20)") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(click_res), "Click completed; no confirmation image was available") != null);
    try std.testing.expect(click_res.object.get("isError") == null);
    try std.testing.expectEqual(@as(usize, 1), click_res.object.get("content").?.array.items.len);
    try std.testing.expectEqual(@as(u32, 1), agent.mouse_click_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.click_marker_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.screenshot_calls.load(.acquire));
}

test "clipboard_get returns owned text and errors on malformed replies" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const unicode_text = "line1\n\"quoted\" caf\u{00e9} 日本語";
    const escaped = try helper.jsonEscape(allocator, unicode_text);
    defer allocator.free(escaped);
    const resp_unicode = try std.fmt.allocPrint(allocator, "{{\"status\":\"ok\",\"data\":{{\"text\":\"{s}\"}}}}\n", .{escaped});
    defer allocator.free(resp_unicode);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{ .listener = try h_addr.listen(.{}) };
    agent.clipboard_responses = .{
        resp_unicode,
        "{\"status\":\"ok\",\"data\":{\"text\":\"\"}}\n",
        "{\"status\":\"ok\",\"data\":{}}\n",
        "not json\n",
        "[]\n",
        "{\"status\":\"error\",\"message\":\"clipboard busy\"}\n",
        "{\"status\":\"error\",\"message\":\"Unknown command: clipboard_get\"}\n",
        "{\"status\":\"error\",\"message\":\"Unknown command: paste_text\"}\n",
        "{\"status\":\"error\"}\n",
        null,
    };
    defer agent.close();
    try agent.start();

    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    // Unicode text: serialize the result after the parse/reply arenas are
    // gone, then reparse the serialized MCP JSON to prove ownership.
    {
        const r = try toolClipboardGet(allocator, null);
        defer freeTextResult(allocator, r);
        try std.testing.expectEqualStrings(unicode_text, resultText(r));
        const serialized = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(r, .{})});
        defer allocator.free(serialized);
        const reparsed = try std.json.parseFromSlice(JsonValue, allocator, serialized, .{});
        defer reparsed.deinit();
        const text = reparsed.value.object.get("content").?.array.items[0].object.get("text").?.string;
        try std.testing.expectEqualStrings(unicode_text, text);
    }
    // Empty clipboard text is valid and survives serialization.
    {
        const r = try toolClipboardGet(allocator, null);
        defer freeTextResult(allocator, r);
        try std.testing.expectEqualStrings("", resultText(r));
        const serialized = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(r, .{})});
        defer allocator.free(serialized);
        const reparsed = try std.json.parseFromSlice(JsonValue, allocator, serialized, .{});
        defer reparsed.deinit();
        const text = reparsed.value.object.get("content").?.array.items[0].object.get("text").?.string;
        try std.testing.expectEqualStrings("", text);
    }
    // Missing text, malformed reply, explicit rejection, wrong-command unknown
    // and message-less error are reported as errors (isError true); only the
    // exact Unknown command: clipboard_get triggers the RFB fallback, which on
    // this agent-only endpoint reports that no VNC fallback is configured.
    {
        const r = try toolClipboardGet(allocator, null);
        defer freeTextResult(allocator, r);
        try std.testing.expect(std.mem.indexOf(u8, resultText(r), "missing string data.text") != null);
        try std.testing.expect(r.object.get("isError").?.bool);
    }
    {
        const r = try toolClipboardGet(allocator, null);
        defer freeTextResult(allocator, r);
        try std.testing.expect(std.mem.indexOf(u8, resultText(r), "unparseable") != null);
        try std.testing.expect(r.object.get("isError").?.bool);
    }
    {
        const r = try toolClipboardGet(allocator, null);
        defer freeTextResult(allocator, r);
        try std.testing.expect(std.mem.indexOf(u8, resultText(r), "non-object") != null);
        try std.testing.expect(r.object.get("isError").?.bool);
    }
    {
        const r = try toolClipboardGet(allocator, null);
        defer freeTextResult(allocator, r);
        try std.testing.expect(std.mem.indexOf(u8, resultText(r), "Helper rejected clipboard_get") != null);
        try std.testing.expect(r.object.get("isError").?.bool);
    }
    {
        const r = try toolClipboardGet(allocator, null);
        defer freeTextResult(allocator, r);
        try std.testing.expect(r.object.get("isError").?.bool);
        try std.testing.expect(std.mem.indexOf(u8, resultText(r), "no VNC fallback is configured") != null);
    }
    {
        const r = try toolClipboardGet(allocator, null);
        defer freeTextResult(allocator, r);
        try std.testing.expect(std.mem.indexOf(u8, resultText(r), "Helper rejected clipboard_get") != null);
        try std.testing.expect(r.object.get("isError").?.bool);
    }
    {
        const r = try toolClipboardGet(allocator, null);
        defer freeTextResult(allocator, r);
        try std.testing.expect(std.mem.indexOf(u8, resultText(r), "unusable clipboard_get") != null);
        try std.testing.expect(r.object.get("isError").?.bool);
    }
    try std.testing.expectEqual(@as(u32, 9), agent.clipboard_get_calls.load(.acquire));
}

test "configured WinMCP password files fail closed unless readable and non-empty" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(.{ .sub_path = "empty.pw", .data = "" });
    try tmp.dir.writeFile(.{ .sub_path = "crlf.pw", .data = "\r\n" });
    try tmp.dir.writeFile(.{ .sub_path = "valid.pw", .data = "secret\nignored\n" });

    const abs = struct {
        fn get(a: std.mem.Allocator, sub: []const u8, name: []const u8) ![]u8 {
            const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/{s}", .{ sub, name });
            defer a.free(rel);
            return try std.fs.realpathAlloc(a, rel);
        }
    }.get;

    const sub: []const u8 = tmp.sub_path[0..];
    const valid_path = try abs(allocator, sub, "valid.pw");
    defer allocator.free(valid_path);
    const empty_path = try abs(allocator, sub, "empty.pw");
    defer allocator.free(empty_path);
    const crlf_path = try abs(allocator, sub, "crlf.pw");
    defer allocator.free(crlf_path);

    // Passwordless by configuration: no path means null, not an error.
    const passwordless = registry_mod.Endpoint{ .id = "pwless", .host = "127.0.0.1", .helper_port = 9800 };
    try std.testing.expect((try readHelperPassword(allocator, &passwordless)) == null);

    // Configured but missing/unreadable -> fail closed.
    const missing = registry_mod.Endpoint{
        .id = "missing",
        .host = "127.0.0.1",
        .helper_port = 9800,
        .winmcp_password_file = "/nonexistent/winmcp-password",
    };
    try std.testing.expectError(error.AuthFailed, readHelperPassword(allocator, &missing));

    // Empty file or CRLF-only first line -> fail closed.
    const empty = registry_mod.Endpoint{
        .id = "empty",
        .host = "127.0.0.1",
        .helper_port = 9800,
        .winmcp_password_file = empty_path,
    };
    try std.testing.expectError(error.AuthFailed, readHelperPassword(allocator, &empty));
    const crlf = registry_mod.Endpoint{
        .id = "crlf",
        .host = "127.0.0.1",
        .helper_port = 9800,
        .winmcp_password_file = crlf_path,
    };
    try std.testing.expectError(error.AuthFailed, readHelperPassword(allocator, &crlf));

    // Relative and NUL-containing paths must fail recoverably, not assert.
    const relative = registry_mod.Endpoint{
        .id = "relative",
        .host = "127.0.0.1",
        .helper_port = 9800,
        .winmcp_password_file = "relative.pw",
    };
    try std.testing.expectError(error.AuthFailed, readHelperPassword(allocator, &relative));
    const nul = registry_mod.Endpoint{
        .id = "nul",
        .host = "127.0.0.1",
        .helper_port = 9800,
        .winmcp_password_file = "/tmp/bad\x00pw",
    };
    try std.testing.expectError(error.AuthFailed, readHelperPassword(allocator, &nul));

    // Readable non-empty first line -> trimmed password.
    const valid = registry_mod.Endpoint{
        .id = "valid",
        .host = "127.0.0.1",
        .helper_port = 9800,
        .winmcp_password_file = valid_path,
    };
    const pw = (try readHelperPassword(allocator, &valid)) orelse return error.TestUnexpectedResult;
    defer allocator.free(pw);
    try std.testing.expectEqualStrings("secret", pw);
}

test "helper authentication failures return an actionable error result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try helperErr(arena.allocator(), error.AuthFailed);
    try std.testing.expect(r == .object);
    try std.testing.expectEqual(@as(bool, true), r.object.get("isError").?.bool);
    const text = r.object.get("content").?.array.items[0].object.get("text").?.string;
    try std.testing.expect(std.mem.indexOf(u8, text, "authentication failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "No request was sent") != null);
}

test "relative WinMCP password path fails closed without acquiring a pool entry" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg =
        \\{"endpoints":[{"id":"rel","host":"127.0.0.1","default":true,
        \\"protocols":{"winmcp":{"port":9800,"password_file":"relative.pw"}}}]}
    ;
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();

    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    defer pool.deinit();
    defer h_pool.deinit();
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    try std.testing.expectError(error.AuthFailed, callHelperWithTimeout(allocator, null, "window_list", null, 0));
    try std.testing.expectEqual(@as(usize, 0), h_pool.entries.count());
}

test "protocol password overrides resolve independently for VNC and WinMCP" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;

    const rel = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/endpoints.json", .{tmp.sub_path});
    defer allocator.free(rel);
    const cfg =
        \\{"endpoints":[{"id":"both","host":"127.0.0.1","password_file":"/top",
        \\"protocols":{"vnc":{"port":5900,"password_file":"/vnc"},
        \\"winmcp":{"port":9800,"password_file":"/winmcp"}}}]}
    ;
    try tmp.dir.writeFile(.{ .sub_path = "endpoints.json", .data = cfg });
    const cfg_abs = try std.fs.realpathAlloc(allocator, rel);
    defer allocator.free(cfg_abs);
    var reg = try registry_mod.Registry.load(allocator, cfg_abs);
    defer reg.deinit();
    const ep = reg.getById("both") orelse return error.TestUnexpectedResult;
    try std.testing.expect(ep.vncEnabled());
    try std.testing.expect(ep.winmcpEnabled());
    try std.testing.expectEqualStrings("/vnc", ep.password_file);
    try std.testing.expectEqualStrings("/winmcp", ep.winmcp_password_file);
}

test "desktop features resource reports agent capabilities and vnc-only endpoints" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("1970-01-01T00:00:00Z", try formatRfc3339Utc(arena.allocator(), 0));
    try std.testing.expectEqualStrings("2024-02-29T12:34:56Z", try formatRfc3339Utc(arena.allocator(), 1709210096));

    const capabilities_v2 = try testV2Caps(allocator, .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\"",
        .native = "\"screenshot\",\"cursor_compose\"",
        .features = "\"command_families\",\"window_identity_v1\",\"ui_snapshot_v1\",\"window_capture\",\"notifications\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"screenshot\"]",
        .notifications = ",\"notifications\":{\"events\":[\"windows_changed\",\"clipboard_changed\",\"display_changed\",\"session_changed\",\"ui_changed\"],\"coalesce_ms\":100,\"queue_max\":64}",
    });
    defer allocator.free(capabilities_v2);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = capabilities_v2,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"agent\",\"host\":\"127.0.0.1\",\"default\":true,\"protocols\":{{\"winmcp\":{{\"port\":{d}}}}}}},{{\"id\":\"vnc\",\"host\":\"127.0.0.1\",\"protocols\":{{\"vnc\":{{\"port\":5900}}}}}}]}}",
        .{agent.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    const agent_res = try readResource(arena.allocator(), "desktop://agent/features");
    const agent_text = switch (agent_res) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("application/json", agent_text.mime_type);
    const parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), agent_text.body, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("desktop.features.v1", root.get("schema").?.string);
    try std.testing.expect(std.mem.endsWith(u8, root.get("captured_at").?.string, "Z"));
    try std.testing.expect(!root.get("stale_generation").?.bool);
    try std.testing.expectEqualStrings("agent", root.get("endpoint").?.object.get("id").?.string);
    try std.testing.expect(root.get("endpoint").?.object.get("protocols").?.object.get("winmcp").?.bool);
    try std.testing.expect(!root.get("endpoint").?.object.get("protocols").?.object.get("vnc").?.bool);
    const transport = root.get("transport").?.object;
    try std.testing.expect(transport.get("winmcp").?.bool);
    try std.testing.expect(!transport.get("vnc").?.bool);
    try std.testing.expectEqual(@as(i64, 2), transport.get("protocol").?.integer);
    try std.testing.expectEqualStrings("none", transport.get("auth_mode").?.string);
    try std.testing.expect(jsonArrayHasString(transport.get("features"), "window_identity_v1"));
    const agent_info = root.get("agent").?.object;
    try std.testing.expectEqualStrings("0.9.0", agent_info.get("version").?.string);
    try std.testing.expect(!agent_info.get("legacy").?.bool);
    try std.testing.expectEqualStrings("active", root.get("session").?.object.get("state").?.string);
    try std.testing.expectEqualStrings("medium", root.get("integrity").?.string);
    try std.testing.expectEqual(@as(usize, 1), root.get("monitors").?.object.get("list").?.array.items.len);
    try std.testing.expect(root.get("monitors").?.object.get("complete").?.bool);
    try std.testing.expectEqual(@as(i64, 96), root.get("monitors").?.object.get("dpi").?.integer);
    try std.testing.expectEqual(@as(usize, 2), root.get("native").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 3), root.get("commands").?.array.items.len);
    try std.testing.expect(root.get("command_families").?.object.get("capability") != null);
    const resources = root.get("resources").?.object;
    try std.testing.expectEqualStrings("ui.v1", resources.get("schemas").?.array.items[0].string);
    try std.testing.expectEqualStrings("desktop.browser.v1", resources.get("schemas").?.array.items[1].string);
    try std.testing.expect(resources.get("stable_window_ids").?.bool);
    try std.testing.expect(resources.get("ui_snapshot").?.bool);
    try std.testing.expect(resources.get("window_capture").?.bool);
    const browser_flags = resources.get("browser").?.object;
    try std.testing.expect(!browser_flags.get("marionette").?.bool);
    try std.testing.expect(!browser_flags.get("devtools").?.bool);
    try std.testing.expect(resources.get("subscriptions").?.bool);
    const sub_events = resources.get("subscription_events").?.array.items;
    try std.testing.expectEqual(@as(usize, 5), sub_events.len);
    try std.testing.expectEqualStrings("windows_changed", sub_events[0].string);
    try std.testing.expectEqualStrings("ui_changed", sub_events[4].string);
    const limits = root.get("limits").?.object;
    try std.testing.expectEqual(@as(i64, 256), limits.get("page_default").?.integer);
    try std.testing.expectEqual(@as(i64, 2048), limits.get("page_max").?.integer);
    try std.testing.expectEqual(@as(i64, 4), limits.get("depth_default").?.integer);
    try std.testing.expectEqual(@as(i64, 16), limits.get("depth_max").?.integer);
    try std.testing.expectEqual(@as(i64, 10000), limits.get("read_deadline_ms").?.integer);
    try std.testing.expect(root.get("errors") == null);
    try std.testing.expect(agent.findRequest("\"command\":\"capabilities\",\"protocol\":2") != null);

    const vnc_res = try readResource(arena.allocator(), "desktop://vnc/features");
    const vnc_text = switch (vnc_res) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    const vnc_parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), vnc_text.body, .{});
    defer vnc_parsed.deinit();
    const vnc_root = vnc_parsed.value.object;
    try std.testing.expectEqualStrings("desktop.features.v1", vnc_root.get("schema").?.string);
    try std.testing.expect(vnc_root.get("endpoint").?.object.get("protocols").?.object.get("vnc").?.bool);
    try std.testing.expect(!vnc_root.get("endpoint").?.object.get("protocols").?.object.get("winmcp").?.bool);
    try std.testing.expect(vnc_root.get("transport").?.object.get("vnc").?.bool);
    try std.testing.expect(!vnc_root.get("transport").?.object.get("winmcp").?.bool);
    try std.testing.expect(vnc_root.get("agent") == null);
    try std.testing.expect(!vnc_root.get("resources").?.object.get("stable_window_ids").?.bool);
    try std.testing.expectEqual(@as(usize, 0), vnc_root.get("resources").?.object.get("subscription_events").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 0), vnc_root.get("commands").?.array.items.len);
}

fn jsonArrayHasString(value: ?JsonValue, needle: []const u8) bool {
    const v = value orelse return false;
    if (v != .array) return false;
    for (v.array.items) |item| {
        if (item == .string and std.mem.eql(u8, item.string, needle)) return true;
    }
    return false;
}

test "RFB screenshot metadata outlives its construction" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;

    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(.{});
    defer listener.deinit();
    const peer = try std.Thread.spawn(.{}, fakeRfbThread, .{listener});
    // Runs after the pool has closed the connection.
    defer peer.join();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"127.0.0.1\",\"default\":true,\"protocols\":{{\"vnc\":{{\"port\":{d}}}}}}}]}}",
        .{listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    try tmp.dir.writeFile(.{ .sub_path = "endpoints.json", .data = cfg });
    const cfg_abs = try tmp.dir.realpathAlloc(allocator, "endpoints.json");
    defer allocator.free(cfg_abs);

    var reg = try registry_mod.Registry.load(allocator, cfg_abs);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    defer pool.deinit();
    var h_pool = HelperPool.init(allocator);
    defer h_pool.deinit();
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    // Tool results live in a per-call arena, as in the server.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const client = try getClient(null);
    const meta = try formatRfbScreenshotMeta(a, "t", client.width, client.height, client, true);
    const result = try imageContentWithMeta(a, "jpeg", meta);
    try std.testing.expect(std.mem.startsWith(u8, resultText(result), "Resolution: 8x8 pixels\n"));
}

test "agent cursor metadata parses and formats" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const response =
        \\{"status":"ok","data":{"width":800,"height":600,
        \\"cursor_mode":"compose","cursor_result":"composed",
        \\"cursor_highlighted":true,"cursor_visible":true,
        \\"cursor_x":100,"cursor_y":150,
        \\"cursor_screen_x":400,"cursor_screen_y":300,
        \\"cursor_hotspot_x":2,"cursor_hotspot_y":3,
        \\"cursor_width":32,"cursor_height":48,"cursor_shape":"masked_color",
        \\"content":"YWJj"}}
    ;
    const shot = parseAgentScreenshotResponse(a, null, response, null) orelse return error.TestUnexpectedResult;
    try std.testing.expect(shot.has_cursor_meta);
    try std.testing.expectEqual(AgentCursorResult.composed, shot.cursor_result.?);
    try std.testing.expect(shot.cursor_highlighted);
    try std.testing.expect(shot.cursor_visible);
    try std.testing.expectEqual(@as(?i64, 100), shot.cursor_x);
    try std.testing.expectEqual(@as(?i64, 150), shot.cursor_y);
    try std.testing.expectEqual(AgentCursorShape.masked_color, shot.cursor_shape);

    const meta = try formatAgentScreenshotMeta(a, null, shot, null, false);
    try std.testing.expectEqualStrings(
        "Resolution: 800x600 pixels (WinMCP agent DXGI capture)\n" ++
            "Cursor: visible=true x=100 y=150 screen=(400,300) hotspot=(2,3) size=32x48 " ++
            "shape=masked_color highlighted=true result=composed",
        meta,
    );

    const old_agent_response =
        \\{"status":"ok","data":{"width":64,"height":64,"content":"YWJj"}}
    ;
    const old_shot = parseAgentScreenshotResponse(a, null, old_agent_response, null) orelse return error.TestUnexpectedResult;
    try std.testing.expect(!old_shot.has_cursor_meta);
    const old_meta = try formatAgentScreenshotMeta(a, null, old_shot, 2, false);
    try std.testing.expectEqualStrings("Resolution: 64x64 pixels (WinMCP agent DXGI capture, monitor 2)", old_meta);

    const hidden_response =
        \\{"status":"ok","data":{"width":64,"height":64,
        \\"cursor_result":"not_separate","cursor_highlighted":false,
        \\"cursor_visible":false,"content":"YWJj"}}
    ;
    const hidden = parseAgentScreenshotResponse(a, null, hidden_response, null) orelse return error.TestUnexpectedResult;
    const hidden_meta = try formatAgentScreenshotMeta(a, null, hidden, null, false);
    try std.testing.expect(std.mem.indexOf(u8, hidden_meta, "Cursor: visible=false highlighted=false result=not_separate") != null);

    try std.testing.expectEqualStrings(
        "\"quality\":75,\"cursor\":1",
        stripCursorHighlightParam("\"quality\":75,\"cursor\":1,\"cursor_highlight\":1").?,
    );
    try std.testing.expectEqualStrings(
        "\"quality\":75,\"cursor\":1",
        stripCursorHighlightParam("\"quality\":75,\"cursor\":1").?,
    );
    try std.testing.expect(stripCursorHighlightParam(null) == null);
}

test "agent screenshot highlight is capability-gated and reported" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var asset_arena = std.heap.ArenaAllocator.init(allocator);
    defer asset_arena.deinit();
    const assets = asset_arena.allocator();
    const capabilities = try testV2Caps(assets, .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\"",
        .native = "\"screenshot\",\"cursor_compose\",\"cursor_highlight\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"screenshot\"]",
    });
    const screenshot_resp = try std.fmt.allocPrint(
        assets,
        "{{\"status\":\"ok\",\"data\":{{\"width\":64,\"height\":64," ++
            "\"cursor_mode\":\"compose\",\"cursor_result\":\"composed\"," ++
            "\"cursor_highlighted\":true,\"cursor_visible\":true," ++
            "\"cursor_x\":10,\"cursor_y\":20,\"cursor_screen_x\":110,\"cursor_screen_y\":120," ++
            "\"cursor_hotspot_x\":0,\"cursor_hotspot_y\":0," ++
            "\"cursor_width\":32,\"cursor_height\":32,\"cursor_shape\":\"color\"," ++
            "\"jpeg_bytes\":411,\"content\":\"{s}\"}}}}\n",
        .{test_jpeg_b64},
    );

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = capabilities,
        .screenshot_resp = screenshot_resp,
    };
    defer agent.close();
    try agent.start();

    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const on_result = try toolScreenshot(arena.allocator(), null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(on_result), "Cursor: visible=true x=10 y=20 screen=(110,120) hotspot=(0,0) size=32x32 shape=color highlighted=true result=composed") != null);
    try std.testing.expect(std.mem.indexOf(u8, agent.recordedRequest(agent.requestCount() - 1), "\"cursor\":1,\"cursor_highlight\":1") != null);

    const off_result = try toolScreenshot(arena.allocator(), try testArgs(arena.allocator(), "{\"cursor_highlight\":false}"));
    _ = off_result;
    const off_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, off_req, "\"cursor\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, off_req, "cursor_highlight") == null);
    try std.testing.expectEqual(@as(u32, 2), agent.screenshot_calls.load(.acquire));
}

test "agent screenshot omits cursor_highlight when capability is absent" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var asset_arena = std.heap.ArenaAllocator.init(allocator);
    defer asset_arena.deinit();
    const assets = asset_arena.allocator();
    const capabilities = try testV2Caps(assets, .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\"",
        .native = "\"screenshot\",\"cursor_compose\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"screenshot\"]",
    });
    const screenshot_resp = try std.fmt.allocPrint(
        assets,
        "{{\"status\":\"ok\",\"data\":{{\"width\":64,\"height\":64," ++
            "\"cursor_mode\":\"compose\",\"cursor_result\":\"composed\"," ++
            "\"jpeg_bytes\":411,\"content\":\"{s}\"}}}}\n",
        .{test_jpeg_b64},
    );

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = capabilities,
        .screenshot_resp = screenshot_resp,
    };
    defer agent.close();
    try agent.start();

    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const result = try toolScreenshot(arena.allocator(), null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(result), "Resolution: 64x64") != null);
    const req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, req, "\"cursor\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "cursor_highlight") == null);
    try std.testing.expectEqual(@as(u32, 1), agent.screenshot_calls.load(.acquire));
}

test "desktop window detail resource requires v1 identity" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const windows_resp =
        "{\"status\":\"ok\",\"data\":{\"schema\":\"desktop.windows.v1\",\"revision\":7," ++
        "\"active_window_id\":\"w-0123456789abcdef\",\"windows\":[" ++
        "{\"title\":\"Editor\",\"class\":\"Notepad\",\"x\":1,\"y\":2,\"w\":3,\"h\":4,\"pid\":9," ++
        "\"foreground\":true,\"window_id\":\"w-0123456789abcdef\",\"revision\":7," ++
        "\"states\":[\"visible\",\"foreground\"]}," ++
        "{\"title\":\"Other\",\"class\":\"Calc\",\"x\":5,\"y\":6,\"w\":7,\"h\":8,\"pid\":10," ++
        "\"foreground\":false,\"window_id\":\"w-fedcba9876543210\",\"revision\":7," ++
        "\"states\":[\"visible\"]}]}}\n";
    const capabilities = try testV2Caps(allocator, .{
        .commands = "\"capabilities\",\"window_list\"",
        .native = "",
        .features = "\"command_families\",\"window_identity_v1\"",
        .families = "\"capability\":[\"capabilities\"],\"window\":[\"window_list\"]",
    });
    defer allocator.free(capabilities);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = capabilities,
        .window_list_resp = windows_resp,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const list_res = try readResource(arena.allocator(), "desktop://agent/windows");
    const list_text = switch (list_res) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    const list_parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), list_text.body, .{});
    defer list_parsed.deinit();
    const list_root = list_parsed.value.object;
    try std.testing.expectEqualStrings("desktop.windows.v1", list_root.get("schema").?.string);
    try std.testing.expectEqual(@as(i64, 7), list_root.get("revision").?.integer);
    try std.testing.expectEqualStrings("w-0123456789abcdef", list_root.get("active_window_id").?.string);
    try std.testing.expectEqual(@as(usize, 2), list_root.get("windows").?.array.items.len);

    const detail_res = try readResource(arena.allocator(), "desktop://agent/windows/w-0123456789abcdef");
    const detail_text = switch (detail_res) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    const detail_parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), detail_text.body, .{});
    defer detail_parsed.deinit();
    const detail = detail_parsed.value.object;
    try std.testing.expectEqualStrings("w-0123456789abcdef", detail.get("window_id").?.string);
    try std.testing.expectEqualStrings("Editor", detail.get("title").?.string);
    try std.testing.expectEqualStrings("Notepad", detail.get("class").?.string);
    try std.testing.expect(detail.get("foreground").?.bool);
    try std.testing.expectEqualStrings("foreground", detail.get("states").?.array.items[1].string);

    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://agent/windows/w-0000000000000000"));
    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://agent/windows/%77-0123456789abcdef"));
    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://agent/windows/"));
    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://agent/windows/w-0123456789abcdef/extra"));
    try std.testing.expect(agent.findRequest("\"command\":\"window_list\"") != null);
}

test "desktop window screenshot resource requires window_capture" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const capabilities = try testV2Caps(allocator, .{
        .commands = "\"capabilities\",\"window_list\",\"screenshot\"",
        .native = "\"screenshot\",\"cursor_compose\",\"cursor_highlight\"",
        .features = "\"command_families\",\"window_identity_v1\",\"window_capture\"",
        .families = "\"capability\":[\"capabilities\"],\"window\":[\"window_list\"],\"screen\":[\"screenshot\"]",
    });
    defer allocator.free(capabilities);
    const screenshot_resp = try std.fmt.allocPrint(
        allocator,
        "{{\"status\":\"ok\",\"data\":{{\"width\":64,\"height\":64," ++
            "\"window_id\":\"w-0123456789abcdef\",\"jpeg_bytes\":411,\"content\":\"{s}\"}}}}\n",
        .{test_jpeg_b64},
    );
    defer allocator.free(screenshot_resp);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = capabilities,
        .screenshot_resp = screenshot_resp,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const res = try readResource(arena.allocator(), "desktop://agent/windows/w-0123456789abcdef/screenshot");
    const img = switch (res) {
        .image => |v| v,
        else => return error.TestUnexpectedResult,
    };
    try expectJpegBase64(img.base64, test_jpeg_b64.len);
    try std.testing.expect(std.mem.indexOf(u8, img.meta_text, "Window: w-0123456789abcdef") != null);
    try std.testing.expect(std.mem.indexOf(u8, img.meta_text, "Resolution: 64x64") != null);
    const req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, req, "\"command\":\"screenshot\",\"window_id\":\"w-0123456789abcdef\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "\"cursor\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "\"cursor_highlight\":1") != null);
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/windows/w-0123456789abcdef/screenshot?x=1"));
}

test "desktop ui-tree resources use ui_snapshot v1 and filter include fields" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const snapshot_resp =
        "{\"status\":\"ok\",\"data\":{\"schema\":\"ui.v1\"," ++
        "\"window_id\":\"w-0123456789abcdef\",\"revision\":12," ++
        "\"captured_at\":\"2026-12-26T12:00:00Z\",\"order\":\"preorder\"," ++
        "\"root_id\":\"n-0123456789abcdef\",\"nodes\":[" ++
        "{\"id\":\"n-0123456789abcdef\",\"parent_id\":null,\"role\":\"window\",\"name\":\"Root\"," ++
        "\"bounds\":{\"x\":0,\"y\":0,\"w\":100,\"h\":100,\"coordinate_space\":\"framebuffer\"}," ++
        "\"states\":[\"enabled\",\"visible\"],\"actions\":[{\"id\":\"close\",\"tool\":\"vnc_ui_click_element\",\"capability\":\"uia\",\"hints\":[]}]," ++
        "\"hints\":[],\"provenance\":{\"control_type\":\"Window\",\"automation_id\":\"\",\"class_name\":\"Notepad\"}}," ++
        "{\"id\":\"n-fedcba9876543210\",\"parent_id\":\"n-0123456789abcdef\",\"role\":\"button\",\"name\":\"OK\"," ++
        "\"bounds\":{\"x\":1,\"y\":2,\"w\":3,\"h\":4,\"coordinate_space\":\"framebuffer\"}," ++
        "\"states\":[\"enabled\",\"visible\"],\"actions\":[{\"id\":\"invoke\",\"tool\":\"vnc_ui_click_element\",\"capability\":\"uia\",\"hints\":[]}]," ++
        "\"hints\":[\"sensitive\"],\"provenance\":{\"control_type\":\"Button\",\"automation_id\":\"ok\",\"class_name\":\"Button\"}}]," ++
        "\"page\":{\"cursor\":null,\"next_cursor\":null,\"limit\":2,\"depth\":2,\"truncated\":false}," ++
        "\"provenance\":{\"source\":\"winmcp.uia\",\"source_version\":\"1\",\"agent_version\":\"0.10.0\"}}}\n";
    const capabilities = try testV2Caps(allocator, .{
        .commands = "\"capabilities\",\"ui_snapshot\"",
        .native = "",
        .features = "\"command_families\",\"ui_snapshot_v1\"",
        .families = "\"capability\":[\"capabilities\"],\"uia\":[\"ui_snapshot\"]",
    });
    defer allocator.free(capabilities);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = capabilities,
        .ui_snapshot_resp = snapshot_resp,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const root_res = try readResource(arena.allocator(), "desktop://agent/ui-tree?limit=2&depth=2&include=states");
    const root_text = switch (root_res) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    const root_parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), root_text.body, .{});
    defer root_parsed.deinit();
    try std.testing.expectEqualStrings("agent", root_parsed.value.object.get("endpoint").?.string);
    try std.testing.expectEqualStrings("ui.v1", root_parsed.value.object.get("schema").?.string);
    const root_nodes = root_parsed.value.object.get("nodes").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), root_nodes.len);
    try std.testing.expect(root_nodes[0].object.get("states") != null);
    try std.testing.expect(root_nodes[0].object.get("actions") == null);
    try std.testing.expect(root_nodes[0].object.get("hints") == null);
    try std.testing.expect(root_nodes[0].object.get("provenance") == null);
    const root_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, root_req, "\"command\":\"ui_snapshot\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, root_req, "\"depth\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, root_req, "\"limit\":2") != null);

    const win_res = try readResource(arena.allocator(), "desktop://agent/windows/w-0123456789abcdef/ui-tree?include=states,actions");
    const win_text = switch (win_res) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    const win_parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), win_text.body, .{});
    defer win_parsed.deinit();
    const win_node0 = win_parsed.value.object.get("nodes").?.array.items[0].object;
    try std.testing.expect(win_node0.get("states") != null);
    try std.testing.expect(win_node0.get("actions") != null);
    try std.testing.expect(win_node0.get("hints") == null);
    try std.testing.expect(win_node0.get("provenance") == null);
    const win_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, win_req, "\"window_id\":\"w-0123456789abcdef\"") != null);

    const node_res = try readResource(arena.allocator(), "desktop://agent/windows/w-0123456789abcdef/ui-tree/n-fedcba9876543210?include=states,actions,hints,provenance");
    const node_text = switch (node_res) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    const node_parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), node_text.body, .{});
    defer node_parsed.deinit();
    const node1 = node_parsed.value.object.get("nodes").?.array.items[1].object;
    try std.testing.expect(node1.get("states") != null);
    try std.testing.expect(node1.get("actions") != null);
    try std.testing.expect(node1.get("hints") != null);
    try std.testing.expect(node1.get("provenance") != null);
    const node_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, node_req, "\"node_id\":\"n-fedcba9876543210\"") != null);

    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://agent/windows/w-0123456789abcdef/ui-tree/"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/windows/w-0123456789abcdef/ui-tree?include=bogus"));
}

test "browser resources serve read-only Marionette and devtools views" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const caps =
        "{\"status\":\"ok\",\"data\":{\"version\":\"0.10.0\",\"protocol\":1," ++
        "\"commands\":[\"capabilities\",\"browser_state\",\"browser_find\",\"browser_text\"," ++
        "\"browser_screenshot\",\"rdp_state\",\"rdp_tabs\",\"rdp_console\",\"rdp_network\"," ++
        "\"rdp_network_detail\",\"rdp_dom_query\"]}}\n";
    const browser_state_reply =
        "{\"status\":\"ok\",\"data\":{\"alive\":true,\"port\":2828,\"context\":\"content\"," ++
        "\"session_age_ms\":123,\"idle_ms\":4,\"idle_reap_after_ms\":3600000,\"cmd_count\":7," ++
        "\"url\":\"https://example.test/\",\"title\":\"Example\"}}\n";
    const browser_find_reply =
        "{\"status\":\"ok\",\"data\":{\"count\":2,\"elements\":[{\"element\":\"el-1\"},{\"element\":\"el-2\"}]," ++
        "\"session_established\":false,\"elapsed_ms\":3}}\n";
    const browser_text_reply =
        "{\"status\":\"ok\",\"data\":{\"text\":\"Hello world\",\"session_established\":false,\"elapsed_ms\":2}}\n";
    const browser_screenshot_reply =
        "{\"status\":\"ok\",\"data\":{\"png_b64\":\"iVBORw0KGgo=\",\"element\":false," ++
        "\"session_established\":false,\"elapsed_ms\":4}}\n";
    const rdp_state_reply =
        "{\"status\":\"ok\",\"data\":{\"connected\":true,\"attached\":true,\"port\":6000," ++
        "\"application_type\":\"browser\",\"browser_id\":9,\"url\":\"https://example.test/\"," ++
        "\"title\":\"Example\",\"session_established\":false}}\n";
    const rdp_tabs_reply =
        "{\"status\":\"ok\",\"data\":{\"tabs\":[{\"browser_id\":9,\"title\":\"Example\"," ++
        "\"url\":\"https://example.test/\",\"selected\":true,\"attached\":true}]}}\n";
    const rdp_console_reply =
        "{\"status\":\"ok\",\"data\":{\"messages\":[{\"seq\":3,\"source\":\"console\"," ++
        "\"level\":\"error\",\"text\":\"boom\"}],\"last_seq\":3,\"evicted\":0}}\n";
    const rdp_network_reply =
        "{\"status\":\"ok\",\"data\":{\"requests\":[{\"seq\":4,\"method\":\"POST\"," ++
        "\"url\":\"https://example.test/api\"}],\"last_seq\":4,\"evicted\":0}}\n";
    const rdp_network_detail_reply =
        "{\"status\":\"ok\",\"data\":{\"request\":{\"seq\":4,\"method\":\"POST\"," ++
        "\"url\":\"https://example.test/api\"},\"response_body\":{\"mime\":\"application/json\"," ++
        "\"text\":\"{}\",\"length\":2}}}\n";
    const rdp_dom_reply =
        "{\"status\":\"ok\",\"data\":{\"count\":1,\"nodes\":[{\"tag\":\"h1\"," ++
        "\"attrs\":{\"id\":\"hdr\"},\"children\":0,\"text\":\"RDP test\",\"displayed\":true," ++
        "\"selector\":\"#hdr\",\"xpath\":\"//*[@id=\\\"hdr\\\"]\"}]," ++
        "\"outer_html\":\"<h1 id=\\\"hdr\\\">RDP test</h1>\"}}\n";

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = caps,
        .browser_state_resp = browser_state_reply,
        .browser_find_resp = browser_find_reply,
        .browser_text_resp = browser_text_reply,
        .browser_screenshot_resp = browser_screenshot_reply,
        .rdp_state_resp = rdp_state_reply,
        .rdp_tabs_resp = rdp_tabs_reply,
        .rdp_console_resp = rdp_console_reply,
        .rdp_network_resp = rdp_network_reply,
        .rdp_network_detail_resp = rdp_network_detail_reply,
        .rdp_dom_query_resp = rdp_dom_reply,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const state = try readResource(arena.allocator(), "desktop://agent/browser/marionette");
    const state_text = switch (state) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("application/json", state_text.mime_type);
    const state_parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), state_text.body, .{});
    defer state_parsed.deinit();
    try std.testing.expectEqualStrings("desktop.browser.v1", state_parsed.value.object.get("schema").?.string);
    try std.testing.expectEqualStrings("marionette", state_parsed.value.object.get("backend").?.string);
    try std.testing.expectEqualStrings("marionette_state", state_parsed.value.object.get("view").?.string);
    try std.testing.expectEqualStrings("agent", state_parsed.value.object.get("endpoint").?.string);
    try std.testing.expect(state_parsed.value.object.get("captured_at").?.string.len > 0);
    try std.testing.expect(state_parsed.value.object.get("data").?.object.get("alive").?.bool);

    const shot = try readResource(arena.allocator(), "desktop://agent/browser/marionette/screenshot");
    const shot_img = switch (shot) {
        .image => |img| img,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("image/png", shot_img.mime_type);
    try std.testing.expectEqualStrings("iVBORw0KGgo=", shot_img.base64);
    try std.testing.expect(std.mem.indexOf(u8, shot_img.meta_text, "Endpoint: agent") != null);
    try std.testing.expect(std.mem.indexOf(u8, shot_img.meta_text, "viewport") != null);

    const elements = try readResource(
        arena.allocator(),
        "desktop://agent/browser/elements?using=css&value=%23login%20%22x%22&all=true&port=2830&timeout_ms=5000",
    );
    const elements_text = switch (elements) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    const elements_parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), elements_text.body, .{});
    defer elements_parsed.deinit();
    try std.testing.expectEqualStrings("element_query", elements_parsed.value.object.get("view").?.string);
    try std.testing.expectEqual(@as(usize, 2), elements_parsed.value.object.get("data").?.object.get("elements").?.array.items.len);
    const elements_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, elements_req, "\"command\":\"browser_find\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, elements_req, "\"using\":\"css\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, elements_req, "\"value\":\"#login \\\"x\\\"\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, elements_req, "\"all\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, elements_req, "\"port\":2830") != null);
    try std.testing.expect(std.mem.indexOf(u8, elements_req, "\"timeout_ms\":5000") != null);

    const text_res = try readResource(arena.allocator(), "desktop://agent/browser/elements/el-1/text?timeout_ms=4000");
    const text_body = switch (text_res) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    const text_parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), text_body.body, .{});
    defer text_parsed.deinit();
    try std.testing.expectEqualStrings("element_text", text_parsed.value.object.get("view").?.string);
    try std.testing.expectEqualStrings("Hello world", text_parsed.value.object.get("data").?.object.get("text").?.string);
    const text_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, text_req, "\"command\":\"browser_text\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text_req, "\"element\":\"el-1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text_req, "\"timeout_ms\":4000") != null);

    const elem_shot = try readResource(arena.allocator(), "desktop://agent/browser/elements/el-1/screenshot?timeout_ms=4000");
    const elem_img = switch (elem_shot) {
        .image => |img| img,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("image/png", elem_img.mime_type);
    try std.testing.expect(std.mem.indexOf(u8, elem_img.meta_text, "Element: el-1") != null);
    const elem_shot_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, elem_shot_req, "\"element\":\"el-1\"") != null);

    const devtools = try readResource(arena.allocator(), "desktop://agent/browser/devtools?connect=false&port=6001");
    const devtools_text = switch (devtools) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    const devtools_parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), devtools_text.body, .{});
    defer devtools_parsed.deinit();
    try std.testing.expectEqualStrings("devtools", devtools_parsed.value.object.get("backend").?.string);
    try std.testing.expectEqualStrings("devtools_state", devtools_parsed.value.object.get("view").?.string);
    try std.testing.expect(devtools_parsed.value.object.get("data").?.object.get("connected").?.bool);
    const devtools_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, devtools_req, "\"command\":\"rdp_state\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, devtools_req, "\"connect\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, devtools_req, "\"port\":6001") != null);

    const tabs = try readResource(arena.allocator(), "desktop://agent/browser/tabs");
    const tabs_text = switch (tabs) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    const tabs_parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), tabs_text.body, .{});
    defer tabs_parsed.deinit();
    try std.testing.expectEqualStrings("tabs", tabs_parsed.value.object.get("view").?.string);
    try std.testing.expectEqual(@as(usize, 1), tabs_parsed.value.object.get("data").?.object.get("tabs").?.array.items.len);

    const console_res = try readResource(
        arena.allocator(),
        "desktop://agent/browser/console?since=2&limit=5&level=error%2Cwarn&source=console%2Cerror&text=bo%20om",
    );
    const console_text = switch (console_res) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    const console_parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), console_text.body, .{});
    defer console_parsed.deinit();
    try std.testing.expectEqualStrings("console", console_parsed.value.object.get("view").?.string);
    try std.testing.expectEqualStrings("boom", console_parsed.value.object.get("data").?.object.get("messages").?.array.items[0].object.get("text").?.string);
    const console_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, console_req, "\"command\":\"rdp_console\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, console_req, "\"since\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, console_req, "\"limit\":5") != null);
    try std.testing.expect(std.mem.indexOf(u8, console_req, "\"level\":\"error,warn\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, console_req, "\"source\":\"console,error\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, console_req, "\"text\":\"bo om\"") != null);

    const network_res = try readResource(
        arena.allocator(),
        "desktop://agent/browser/network?since=1&limit=10&url=example.test&method=POST%2CPUT&failed=true",
    );
    const network_text = switch (network_res) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    const network_parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), network_text.body, .{});
    defer network_parsed.deinit();
    try std.testing.expectEqualStrings("network", network_parsed.value.object.get("view").?.string);
    try std.testing.expectEqual(@as(usize, 1), network_parsed.value.object.get("data").?.object.get("requests").?.array.items.len);
    const network_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, network_req, "\"command\":\"rdp_network\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, network_req, "\"url\":\"example.test\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, network_req, "\"method\":\"POST,PUT\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, network_req, "\"failed\":true") != null);

    const detail = try readResource(arena.allocator(), "desktop://agent/browser/network/4?body=false&body_max=1024");
    const detail_text = switch (detail) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    const detail_parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), detail_text.body, .{});
    defer detail_parsed.deinit();
    try std.testing.expectEqualStrings("network_detail", detail_parsed.value.object.get("view").?.string);
    try std.testing.expectEqual(@as(i64, 4), detail_parsed.value.object.get("data").?.object.get("request").?.object.get("seq").?.integer);
    const detail_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, detail_req, "\"command\":\"rdp_network_detail\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail_req, "\"seq\":4") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail_req, "\"body\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail_req, "\"body_max\":1024") != null);

    const detail_rid = try readResource(arena.allocator(), "desktop://agent/browser/network/resource/10737418457?timeout_ms=20000");
    const rid_body = switch (detail_rid) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(std.mem.indexOf(u8, rid_body.body, "\"view\":\"network_detail\"") != null);
    const rid_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, rid_req, "\"resource_id\":10737418457") != null);
    try std.testing.expect(std.mem.indexOf(u8, rid_req, "\"timeout_ms\":20000") != null);

    const dom = try readResource(
        arena.allocator(),
        "desktop://agent/browser/dom?selector=h1%23hdr&all=true&limit=5&selectors=false&html=true&html_max=4096&port=6002&timeout_ms=15000",
    );
    const dom_text = switch (dom) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    const dom_parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), dom_text.body, .{});
    defer dom_parsed.deinit();
    try std.testing.expectEqualStrings("devtools", dom_parsed.value.object.get("backend").?.string);
    try std.testing.expectEqualStrings("dom", dom_parsed.value.object.get("view").?.string);
    try std.testing.expectEqualStrings("RDP test", dom_parsed.value.object.get("data").?.object.get("nodes").?.array.items[0].object.get("text").?.string);
    const dom_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, dom_req, "\"command\":\"rdp_dom_query\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, dom_req, "\"selector\":\"h1#hdr\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, dom_req, "\"all\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, dom_req, "\"limit\":5") != null);
    try std.testing.expect(std.mem.indexOf(u8, dom_req, "\"selectors\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, dom_req, "\"html\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, dom_req, "\"html_max\":4096") != null);
    try std.testing.expect(std.mem.indexOf(u8, dom_req, "\"port\":6002") != null);
    try std.testing.expect(std.mem.indexOf(u8, dom_req, "\"timeout_ms\":15000") != null);

    const encoded_handle = try readResource(arena.allocator(), "desktop://agent/browser/elements/el%2F1/text");
    const encoded_text = switch (encoded_handle) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(std.mem.indexOf(u8, encoded_text.body, "\"view\":\"element_text\"") != null);
    const encoded_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, encoded_req, "\"element\":\"el/1\"") != null);

    const long_query = try arena.allocator().alloc(u8, 17000);
    @memset(long_query, 'a');
    const long_uri = try std.fmt.allocPrint(arena.allocator(), "desktop://agent/browser/dom?selector={s}", .{long_query});
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), long_uri));

    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/browser/marionette?x=1"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/browser/dom"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/browser/dom?selector=h1&selector=x"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/browser/dom?selector=h1&bogus=1"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/browser/dom?selector=h1&all=yes"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/browser/dom?selector=h1&limit=0"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/browser/dom?selector=h1&limit=201"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/browser/console?limit=2001"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/browser/console?since=9223372036854775808"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/browser/network?limit=1001"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/browser/dom?selector=h1&html_max=1023"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/browser/dom?selector=h1&html_max=8388609"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/browser/elements?using=bogus&value=x"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/browser/elements"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/browser/devtools?timeout_ms=50001"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/browser/dom?selector=%FF"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/browser/dom?selector=%ZZ"));
    try std.testing.expectError(error.ResourceInvalidArgument, readResource(arena.allocator(), "desktop://agent/browser/dom?selector=a b"));
    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://agent/browser/elements/%65l-1/text"));
    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://agent/browser/elements/el%FF/text"));
    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://agent/browser/elements/el%0A/text"));
    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://agent/browser/network/abc"));
    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://agent/browser/network/4/extra"));
    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://agent/browser/unknown"));
    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://agent/browser"));
}

test "browser resources gate on WinMCP commands and map agent errors" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const caps =
        "{\"status\":\"ok\",\"data\":{\"version\":\"0.10.0\",\"protocol\":1," ++
        "\"commands\":[\"capabilities\",\"browser_find\",\"browser_state\"]}}\n";
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = caps,
        .browser_find_resp = "{\"status\":\"error\",\"message\":\"Unable to locate element: #nope\"}\n",
        .browser_state_resp = "{\"status\":\"ok\",\"data\":{}}\n",
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[" ++
            "{{\"id\":\"agent\",\"host\":\"127.0.0.1\",\"default\":true,\"protocols\":{{\"winmcp\":{{\"port\":{d}}}}}}}," ++
            "{{\"id\":\"vnc\",\"host\":\"127.0.0.1\",\"protocols\":{{\"vnc\":{{\"port\":5900}}}}}}" ++
            "]}}",
        .{agent.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    try std.testing.expectError(error.ResourceUnsupported, readResource(arena.allocator(), "desktop://agent/browser/console"));
    try std.testing.expect(agent.findRequest("\"command\":\"rdp_console\"") == null);
    try std.testing.expectError(error.ResourceUnavailable, readResource(arena.allocator(), "desktop://agent/browser/marionette"));
    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://agent/browser/elements?value=%23nope"));
    try std.testing.expectError(error.ResourceUnsupported, readResource(arena.allocator(), "desktop://vnc/browser/dom?selector=h1"));
}

test "browser resources report feature support flags" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const caps =
        "{\"status\":\"ok\",\"data\":{\"version\":\"0.10.0\",\"protocol\":1," ++
        "\"commands\":[\"capabilities\",\"browser_state\",\"rdp_state\"]}}\n";
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = caps,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const res = try readResource(arena.allocator(), "desktop://agent/features");
    const text = switch (res) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    const parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), text.body, .{});
    defer parsed.deinit();
    const browser_flags = parsed.value.object.get("resources").?.object.get("browser").?.object;
    try std.testing.expect(browser_flags.get("marionette").?.bool);
    try std.testing.expect(browser_flags.get("devtools").?.bool);
}

test "browser resources map legacy unknown commands to unsupported" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .browser_state_resp = "{\"status\":\"error\",\"message\":\"Unknown command: browser_state\"}\n",
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    try std.testing.expectError(error.ResourceUnsupported, readResource(arena.allocator(), "desktop://agent/browser/marionette"));
}

test "agent binary raw frames drive probe grid calibrate and burst" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var asset_arena = std.heap.ArenaAllocator.init(allocator);
    defer asset_arena.deinit();
    const assets = asset_arena.allocator();
    const caps = try testV2Caps(assets, .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\"",
        .native = "\"screenshot\",\"raw_frame\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"screenshot\"]",
        .features = "\"command_families\",\"binary_channel\"",
    });
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = RawBackendAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities = caps,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        calResetPendingP();
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const probe = try toolProbe(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":12}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(probe), "Resolution: 64x48 pixels") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.binary_requests.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.binary_handshakes.load(.acquire));

    const grid = try toolGrid(arena.allocator(), try testArgs(arena.allocator(), "{\"columns\":4,\"rows\":3}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(grid), "Grid 4x3 on 64x48px") != null);

    const cal_start = try toolCalibrate(arena.allocator(), try testArgs(arena.allocator(), "{\"action\":\"start\"}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(cal_start), "Calibration round 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(cal_start), "(64x48 framebuffer)") != null);

    const burst = try toolCaptureBurst(arena.allocator(), try testArgs(arena.allocator(), "{\"count\":2,\"interval_ms\":50,\"scale\":0.5,\"region_x\":0,\"region_y\":0,\"region_w\":16,\"region_h\":12}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(burst), "Burst: 2 frames") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(burst), "region 16x12+0+0 @ 0.50x scale") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(burst), "Resolution: 64x48 framebuffer") != null);

    try std.testing.expectEqual(@as(u32, 5), agent.binary_requests.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.binary_handshakes.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.capabilities_requests.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), agent.screenshot_requests.load(.acquire));

    const probe_req = agent.recordedRequest(0);
    try std.testing.expect(std.mem.indexOf(u8, probe_req, "\"command\":\"capture_raw\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, probe_req, "\"x\":0,\"y\":0,\"w\":0,\"h\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, probe_req, "\"cursor\":1,\"cursor_highlight\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, agent.recordedRequest(1), "\"cursor\":1,\"cursor_highlight\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, agent.recordedRequest(2), "\"cursor\":0,\"cursor_highlight\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, agent.recordedRequest(3), "\"cursor\":1,\"cursor_highlight\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, agent.recordedRequest(4), "\"cursor\":1,\"cursor_highlight\":0") != null);
}

test "agent raw frame capture gates on binary_channel and raw_frame" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var asset_arena = std.heap.ArenaAllocator.init(allocator);
    defer asset_arena.deinit();
    const assets = asset_arena.allocator();
    const caps_nofeat = try testV2Caps(assets, .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\"",
        .native = "\"screenshot\",\"raw_frame\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"screenshot\"]",
        .features = "\"command_families\"",
    });
    const caps_nonative = try testV2Caps(assets, .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\"",
        .native = "\"screenshot\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"screenshot\"]",
        .features = "\"command_families\",\"binary_channel\"",
    });
    var a_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var nofeat = RawBackendAgent{ .listener = try a_addr.listen(.{}), .capabilities = caps_nofeat };
    defer nofeat.close();
    try nofeat.start();
    var b_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var nonative = RawBackendAgent{ .listener = try b_addr.listen(.{}), .capabilities = caps_nonative };
    defer nonative.close();
    try nonative.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[" ++
            "{{\"id\":\"nofeat\",\"host\":\"127.0.0.1\",\"protocols\":{{\"winmcp\":{{\"port\":{d}}}}}}}," ++
            "{{\"id\":\"nonative\",\"host\":\"127.0.0.1\",\"protocols\":{{\"winmcp\":{{\"port\":{d}}}}}}}]}}",
        .{ nofeat.listener.listen_address.getPort(), nonative.listener.listen_address.getPort() },
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const r1 = try toolProbe(arena.allocator(), try testArgs(arena.allocator(), "{\"endpoint\":\"nofeat\",\"x\":1,\"y\":1}"));
    try std.testing.expect(r1.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(r1), "requires WinMCP binary_channel + native raw_frame") != null);
    const r2 = try toolProbe(arena.allocator(), try testArgs(arena.allocator(), "{\"endpoint\":\"nonative\",\"x\":1,\"y\":1}"));
    try std.testing.expect(r2.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(r2), "requires WinMCP binary_channel + native raw_frame") != null);
    try std.testing.expectEqual(@as(u32, 0), nofeat.binary_handshakes.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), nofeat.binary_requests.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), nonative.binary_handshakes.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), nonative.binary_requests.load(.acquire));
}

test "agent raw frame rejection surfaces without RFB fallback" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var rfb = try RfbFrameFixture.init();
    defer rfb.close();
    try rfb.start();

    var asset_arena = std.heap.ArenaAllocator.init(allocator);
    defer asset_arena.deinit();
    const caps = try testV2Caps(asset_arena.allocator(), .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\"",
        .native = "\"screenshot\",\"raw_frame\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"screenshot\"]",
        .features = "\"command_families\",\"binary_channel\"",
    });
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = RawBackendAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities = caps,
        .mode = .reject,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"dual\",\"host\":\"127.0.0.1\",\"port\":{d},\"helper_port\":{d},\"default\":true}}]}}",
        .{ rfb.listener.listen_address.getPort(), agent.listener.listen_address.getPort() },
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const res = try toolProbe(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":5,\"y\":6}"));
    try std.testing.expect(res.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(res), "WinMCP raw frame capture rejected: raw capture rejected by test agent") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.binary_requests.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), pool.entries.count());
    try std.testing.expectEqual(@as(u32, 0), rfb.connections.load(.acquire));
}

test "captureFrame falls back to RFB when agent lacks binary_channel" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var rfb = try RfbFrameFixture.init();
    defer rfb.close();
    try rfb.start();

    var asset_arena = std.heap.ArenaAllocator.init(allocator);
    defer asset_arena.deinit();
    const caps = try testV2Caps(asset_arena.allocator(), .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\"",
        .native = "\"screenshot\",\"raw_frame\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"screenshot\"]",
        .features = "\"command_families\"",
    });
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = caps,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"dual\",\"host\":\"127.0.0.1\",\"port\":{d},\"helper_port\":{d},\"default\":true}}]}}",
        .{ rfb.listener.listen_address.getPort(), agent.listener.listen_address.getPort() },
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const res = try toolProbe(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":4,\"y\":5}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(res), "Resolution: 8x8 pixels") != null);
    try std.testing.expectEqual(@as(u32, 0), agent.screenshot_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), pool.entries.count());
    try std.testing.expectEqual(@as(u32, 1), rfb.connections.load(.acquire));
}

test "burst rejects mid-burst resolution change without returning frames" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var asset_arena = std.heap.ArenaAllocator.init(allocator);
    defer asset_arena.deinit();
    const caps = try testV2Caps(asset_arena.allocator(), .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\"",
        .native = "\"screenshot\",\"raw_frame\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"screenshot\"]",
        .features = "\"command_families\",\"binary_channel\"",
    });
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = RawBackendAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities = caps,
        .second_frame_w = 80,
        .second_frame_h = 60,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const res = try toolCaptureBurst(arena.allocator(), try testArgs(arena.allocator(), "{\"count\":2,\"interval_ms\":50}"));
    try std.testing.expect(res.object.get("isError").?.bool);
    const text = resultText(res);
    try std.testing.expect(std.mem.indexOf(u8, text, "display resolution changed during burst capture (started 64x48, got 80x60)") != null);
    try std.testing.expectEqual(@as(usize, 1), res.object.get("content").?.array.items.len);
    try std.testing.expectEqual(@as(u32, 2), agent.binary_requests.load(.acquire));
}

test "burst capture keeps RFB incremental path when agent lacks binary_channel" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var rfb = try RfbFrameFixture.init();
    defer rfb.close();
    try rfb.start();

    var asset_arena = std.heap.ArenaAllocator.init(allocator);
    defer asset_arena.deinit();
    const caps = try testV2Caps(asset_arena.allocator(), .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\"",
        .native = "\"screenshot\",\"raw_frame\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"screenshot\"]",
        .features = "\"command_families\"",
    });
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = caps,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"dual\",\"host\":\"127.0.0.1\",\"port\":{d},\"helper_port\":{d},\"default\":true}}]}}",
        .{ rfb.listener.listen_address.getPort(), agent.listener.listen_address.getPort() },
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const res = try toolCaptureBurst(arena.allocator(), try testArgs(arena.allocator(), "{\"count\":2,\"interval_ms\":50}"));
    const text = resultText(res);
    try std.testing.expect(std.mem.indexOf(u8, text, "Burst: 2 frames, interval 50 ms") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Resolution: 8x8 framebuffer") != null);
    try std.testing.expectEqual(@as(u32, 0), agent.screenshot_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), pool.entries.count());
    try std.testing.expectEqual(@as(u32, 1), rfb.connections.load(.acquire));
    try std.testing.expect(rfb.full_requests.load(.acquire) <= 2);
    try std.testing.expect(rfb.incremental_requests.load(.acquire) >= 6);
}

test "captureFrame prefers agent binary channel over configured RFB" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var rfb = try RfbFrameFixture.init();
    defer rfb.close();
    try rfb.start();

    var asset_arena = std.heap.ArenaAllocator.init(allocator);
    defer asset_arena.deinit();
    const caps = try testV2Caps(asset_arena.allocator(), .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\"",
        .native = "\"screenshot\",\"raw_frame\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"screenshot\"]",
        .features = "\"command_families\",\"binary_channel\"",
    });
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = RawBackendAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities = caps,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"dual\",\"host\":\"127.0.0.1\",\"port\":{d},\"helper_port\":{d},\"default\":true}}]}}",
        .{ rfb.listener.listen_address.getPort(), agent.listener.listen_address.getPort() },
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const res = try toolProbe(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":4,\"y\":5}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(res), "Resolution: 64x48 pixels") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.binary_requests.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), pool.entries.count());
    try std.testing.expectEqual(@as(u32, 0), rfb.connections.load(.acquire));

    const dims = try currentDims(arena.allocator(), null, nowNs() + 10 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(u16, 64), dims.w);
    try std.testing.expectEqual(@as(u16, 48), dims.h);
    try std.testing.expectEqual(@as(usize, 0), pool.entries.count());
    try std.testing.expectEqual(@as(u32, 0), rfb.connections.load(.acquire));
}

test "agent-only currentDims reads primary monitor from screen_info" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var asset_arena = std.heap.ArenaAllocator.init(allocator);
    defer asset_arena.deinit();
    const caps = try testV2Caps(asset_arena.allocator(), .{
        .commands = "\"capabilities\",\"screen_info\"",
        .native = "\"screenshot\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\"]",
    });
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = RawBackendAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities = caps,
        .screen_info_resp = "{\"status\":\"ok\",\"data\":{\"monitors\":[{\"x\":0,\"y\":0,\"w\":800,\"h\":600,\"primary\":false},{\"x\":800,\"y\":0,\"w\":1600,\"h\":900,\"primary\":true}],\"dpi\":120}}\n",
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    const dims = try currentDims(allocator, null, nowNs() + 10 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(u16, 1600), dims.w);
    try std.testing.expectEqual(@as(u16, 900), dims.h);
    try std.testing.expectEqual(@as(u32, 1), agent.screen_info_requests.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), agent.binary_handshakes.load(.acquire));
}

test "dual endpoint calibration follows agent raw frame dimensions" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);
    cal.setClientIdentity("rawdual", "1.0");
    defer cal.resetClientIdentity();

    var rfb = try RfbFrameFixture.init();
    defer rfb.close();
    try rfb.start();

    var asset_arena = std.heap.ArenaAllocator.init(allocator);
    defer asset_arena.deinit();
    const caps = try testV2Caps(asset_arena.allocator(), .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\"",
        .native = "\"screenshot\",\"raw_frame\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"screenshot\"]",
        .features = "\"command_families\",\"binary_channel\"",
        .monitors = "[{\"x\":0,\"y\":0,\"w\":64,\"h\":48,\"primary\":true}]",
    });
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = RawBackendAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities = caps,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"dual\",\"host\":\"127.0.0.1\",\"port\":{d},\"helper_port\":{d},\"default\":true}}]}}",
        .{ rfb.listener.listen_address.getPort(), agent.listener.listen_address.getPort() },
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        calResetPendingP();
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    // Redirect the calibration store into the test tmp dir.
    try tmp.dir.makeDir("xdg");
    const tmp_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(tmp_path);
    const xdg = try std.fmt.allocPrintSentinel(allocator, "{s}/xdg", .{tmp_path}, 0);
    defer allocator.free(xdg);
    const prev_xdg = std.process.getEnvVarOwned(allocator, "XDG_CONFIG_HOME") catch null;
    try std.testing.expectEqual(@as(c_int, 0), setenv("XDG_CONFIG_HOME", xdg.ptr, 1));
    defer {
        _ = unsetenv("XDG_CONFIG_HOME");
        if (prev_xdg) |v| {
            const vz = std.fmt.allocPrintSentinel(allocator, "{s}", .{v}, 0) catch null;
            if (vz) |z| {
                _ = setenv("XDG_CONFIG_HOME", z.ptr, 1);
                allocator.free(z);
            }
            allocator.free(v);
        }
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // RFB is configured at 8x8, the agent raw backend is 64x48; every
    // dimension consumer must follow the agent capture backend.
    const dims = try currentDims(arena.allocator(), null, nowNs() + 10 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(u16, 64), dims.w);
    try std.testing.expectEqual(@as(u16, 48), dims.h);
    try std.testing.expectEqual(@as(usize, 0), pool.entries.count());
    try std.testing.expectEqual(@as(u32, 0), rfb.connections.load(.acquire));

    const start = try toolCalibrate(arena.allocator(), try testArgs(arena.allocator(), "{\"action\":\"start\"}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(start), "Calibration round 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(start), "(64x48 framebuffer)") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.binary_requests.load(.acquire));

    const submit_args = try testArgs(arena.allocator(),
        \\{"action":"submit","samples":[{"id":"M1","x":8,"y":6},{"id":"M2","x":32,"y":6},{"id":"M3","x":56,"y":6},{"id":"M4","x":8,"y":24},{"id":"M5","x":32,"y":24},{"id":"M6","x":56,"y":24},{"id":"M7","x":8,"y":42},{"id":"M8","x":32,"y":42},{"id":"M9","x":56,"y":42}]}
    );
    const submit = try toolCalibrate(arena.allocator(), submit_args);
    try std.testing.expect(std.mem.startsWith(u8, resultText(submit), "Calibration fit OK"));

    const commit = try toolCalibrate(arena.allocator(), try testArgs(arena.allocator(), "{\"action\":\"commit\"}"));
    try std.testing.expect(std.mem.startsWith(u8, resultText(commit), "Calibration saved"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(commit), "resolution=64x48") != null);

    const status = try toolCalibrate(arena.allocator(), try testArgs(arena.allocator(), "{\"action\":\"status\"}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(status), "current resolution: 64x48") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(status), "record: id=") != null);

    const probe = try toolProbe(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":10,\"coordinate_space\":\"calibrated\"}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(probe), "mapped to framebuffer (10,10)") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(probe), "Resolution: 64x48 pixels") != null);
    try std.testing.expectEqual(@as(u32, 2), agent.binary_requests.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), pool.entries.count());

    const clear = try toolCalibrate(arena.allocator(), try testArgs(arena.allocator(), "{\"action\":\"clear\"}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(clear), "Calibration cleared") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(clear), "64x48") != null);

    const status_after = try toolCalibrate(arena.allocator(), try testArgs(arena.allocator(), "{\"action\":\"status\"}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(status_after), "current resolution: 64x48") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(status_after), "record: none") != null);
    try std.testing.expectEqual(@as(u32, 0), rfb.connections.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), pool.entries.count());
}

test "calibrate refine round captures raw frames and rejects resolution change" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var asset_arena = std.heap.ArenaAllocator.init(allocator);
    defer asset_arena.deinit();
    const caps = try testV2Caps(asset_arena.allocator(), .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\"",
        .native = "\"screenshot\",\"raw_frame\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"screenshot\"]",
        .features = "\"command_families\",\"binary_channel\"",
    });
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = RawBackendAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities = caps,
        .frame_w = 256,
        .frame_h = 256,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        calResetPendingP();
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    const makePending = struct {
        fn run(width: u16, height: u16) !void {
            var markers = try global_allocator.alloc(CalMarker, 4);
            const coords = [4][2]u16{ .{ 100, 100 }, .{ 200, 100 }, .{ 100, 200 }, .{ 200, 200 } };
            for (coords, 0..) |c, idx| {
                const id = try std.fmt.allocPrint(global_allocator, "M{d}", .{idx + 1});
                markers[idx] = .{ .id = id, .fb_x = c[0], .fb_y = c[1] };
            }
            pending_cal = .{
                .endpoint_id = try global_allocator.dupe(u8, "agent"),
                .width = width,
                .height = height,
                .rounds = 1,
                .markers = markers,
            };
        }
    };
    try makePending.run(256, 256);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const poor_samples =
        \\{"action":"submit","samples":[{"id":"M1","x":10,"y":10},{"id":"M2","x":20,"y":10},{"id":"M3","x":10,"y":20},{"id":"M4","x":25,"y":25}]}
    ;
    const refine = try toolCalibrate(arena.allocator(), try testArgs(arena.allocator(), poor_samples));
    try std.testing.expect(std.mem.indexOf(u8, resultText(refine), "Fit so far") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(refine), "Resolution: 256x256 pixels") != null);
    try std.testing.expectEqual(@as(u32, 2), pending_cal.?.rounds);
    try std.testing.expectEqual(@as(u32, 1), agent.binary_requests.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), agent.screenshot_requests.load(.acquire));

    calResetPendingP();
    try makePending.run(128, 128);
    const mismatch = try toolCalibrate(arena.allocator(), try testArgs(arena.allocator(), poor_samples));
    try std.testing.expect(std.mem.indexOf(u8, resultText(mismatch), "display resolution changed while calibration is in progress") != null);
    try std.testing.expectEqual(@as(u32, 2), agent.binary_requests.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), pool.entries.count());
}

test "click confirmation prefers agent raw frames" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var asset_arena = std.heap.ArenaAllocator.init(allocator);
    defer asset_arena.deinit();
    const caps = try testV2Caps(asset_arena.allocator(), .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\",\"mouse_click\",\"click_marker\"",
        .native = "\"screenshot\",\"raw_frame\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"screenshot\",\"click_marker\"],\"input\":[\"mouse_click\"]",
        .features = "\"command_families\",\"binary_channel\"",
    });
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = RawBackendAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities = caps,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const res = try toolClick(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20}"));
    const text = resultText(res);
    try std.testing.expect(std.mem.indexOf(u8, text, "Clicked at (10, 20)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Click marker requested at click location (agent acknowledged; painting not confirmed)") != null);
    const content = res.object.get("content").?.array;
    try std.testing.expectEqual(@as(usize, 2), content.items.len);
    try std.testing.expectEqualStrings("image", content.items[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("image/jpeg", content.items[1].object.get("mimeType").?.string);
    try std.testing.expect(std.mem.startsWith(u8, content.items[1].object.get("data").?.string, "/9j/"));
    try std.testing.expectEqual(@as(u32, 1), agent.binary_requests.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.binary_handshakes.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), agent.screenshot_requests.load(.acquire));
    const raw_req = agent.recordedRequest(0);
    try std.testing.expect(std.mem.indexOf(u8, raw_req, "\"command\":\"capture_raw\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw_req, "\"x\":0,\"y\":0,\"w\":0,\"h\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw_req, "\"cursor\":1,\"cursor_highlight\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw_req, "\"virtual_desktop\"") == null);
}

test "screenshot and resource use agent virtual_desktop capture" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const caps = try testV2Caps(allocator, .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\"",
        .native = "\"screenshot\",\"cursor_compose\",\"cursor_highlight\",\"virtual_desktop\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"screenshot\"]",
        .monitors = "[{\"x\":0,\"y\":0,\"w\":1920,\"h\":1080,\"primary\":true},{\"x\":-1920,\"y\":0,\"w\":1920,\"h\":1080,\"primary\":false}]",
    });
    defer allocator.free(caps);
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = caps,
        .screenshot_resp = "{\"status\":\"ok\",\"data\":{\"width\":3840,\"height\":1080,\"virtual_desktop\":true,\"origin_x\":-1920,\"origin_y\":0,\"cursor_mode\":\"raw\",\"cursor_result\":\"raw\",\"jpeg_bytes\":4,\"content\":\"AAAA\"}}\n",
        .screen_info_resp = "{\"status\":\"ok\",\"data\":{\"monitors\":[{\"x\":0,\"y\":0,\"w\":1920,\"h\":1080,\"primary\":true},{\"x\":-1920,\"y\":0,\"w\":1920,\"h\":1080,\"primary\":false}],\"dpi\":96,\"virtual_desktop\":{\"x\":-1920,\"y\":0,\"w\":3840,\"h\":1080}}}\n",
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const shot = try toolScreenshot(arena.allocator(), null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(shot), "Resolution: 3840x1080 pixels (WinMCP agent DXGI virtual desktop capture, origin (-1920,0))") != null);
    const shot_req = agent.findRequest("\"command\":\"screenshot\"") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, shot_req, "\"virtual_desktop\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, shot_req, "\"cursor\":1") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.screenshot_calls.load(.acquire));

    const res = try readResource(arena.allocator(), "desktop://agent/screenshot");
    const img = switch (res) {
        .image => |v| v,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("AAAA", img.base64);
    try std.testing.expect(std.mem.indexOf(u8, img.meta_text, "WinMCP agent DXGI virtual desktop capture, origin (-1920,0)") != null);
    try std.testing.expectEqual(@as(u32, 2), agent.screenshot_calls.load(.acquire));
}

test "screenshot omits virtual_desktop when agent lacks capability" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const caps = try testV2Caps(allocator, .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\"",
        .native = "\"screenshot\",\"cursor_compose\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"screenshot\"]",
    });
    defer allocator.free(caps);
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = caps,
        .screenshot_resp = "{\"status\":\"ok\",\"data\":{\"width\":64,\"height\":48,\"cursor_mode\":\"raw\",\"cursor_result\":\"raw\",\"jpeg_bytes\":4,\"content\":\"AAAA\"}}\n",
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const shot = try toolScreenshot(arena.allocator(), null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(shot), "WinMCP agent DXGI capture") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(shot), "virtual desktop") == null);
    const shot_req = agent.findRequest("\"command\":\"screenshot\"") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, shot_req, "\"virtual_desktop\"") == null);
    try std.testing.expectEqual(@as(u32, 1), agent.screenshot_calls.load(.acquire));
    try std.testing.expectError(error.AgentNativeUnsupported, callHelperWithDeadline(arena.allocator(), null, "screenshot", "\"virtual_desktop\":1", 0, 0));
    try std.testing.expect(agent.findRequest("\"virtual_desktop\":1") == null);
    try std.testing.expectEqual(@as(u32, 1), agent.screenshot_calls.load(.acquire));
}

test "protocol 1 agent screenshot keeps plain request without virtual_desktop" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = "{\"status\":\"ok\",\"data\":{\"version\":\"0.9.0\",\"protocol\":1}}\n",
        .screenshot_resp = "{\"status\":\"ok\",\"data\":{\"width\":64,\"height\":48,\"cursor_mode\":\"raw\",\"cursor_result\":\"raw\",\"jpeg_bytes\":4,\"content\":\"AAAA\"}}\n",
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const shot = try toolScreenshot(arena.allocator(), null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(shot), "WinMCP agent DXGI capture") != null);
    const shot_req = agent.findRequest("\"command\":\"screenshot\"") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, shot_req, "\"virtual_desktop\"") == null);
    try std.testing.expectEqual(@as(u32, 1), agent.screenshot_calls.load(.acquire));
}

test "agent screen geometry validates virtual desktop bounds" {
    const allocator = std.testing.allocator;
    const valid = parseAgentScreenGeometry(allocator, "{\"status\":\"ok\",\"data\":{\"monitors\":[{\"x\":0,\"y\":0,\"w\":64,\"h\":48,\"primary\":true}],\"dpi\":96,\"virtual_desktop\":{\"x\":-10,\"y\":-20,\"w\":96,\"h\":48}}}") orelse return error.TestUnexpectedResult;
    const bounds = valid.virtual_desktop orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i64, -10), bounds.x);
    try std.testing.expectEqual(@as(i64, -20), bounds.y);
    try std.testing.expectEqual(@as(i64, 96), bounds.w);
    try std.testing.expectEqual(@as(i64, 48), bounds.h);

    const zero_geom = parseAgentScreenGeometry(allocator, "{\"status\":\"ok\",\"data\":{\"monitors\":[{\"x\":0,\"y\":0,\"w\":64,\"h\":48,\"primary\":true}],\"dpi\":96,\"virtual_desktop\":{\"x\":0,\"y\":0,\"w\":0,\"h\":48}}}") orelse return error.TestUnexpectedResult;
    try std.testing.expect(zero_geom.virtual_desktop == null);
    const type_geom = parseAgentScreenGeometry(allocator, "{\"status\":\"ok\",\"data\":{\"monitors\":[{\"x\":0,\"y\":0,\"w\":64,\"h\":48,\"primary\":true}],\"dpi\":96,\"virtual_desktop\":\"nope\"}}") orelse return error.TestUnexpectedResult;
    try std.testing.expect(type_geom.virtual_desktop == null);
    const missing_geom = parseAgentScreenGeometry(allocator, "{\"status\":\"ok\",\"data\":{\"monitors\":[{\"x\":0,\"y\":0,\"w\":64,\"h\":48,\"primary\":true}],\"dpi\":96}}") orelse return error.TestUnexpectedResult;
    try std.testing.expect(missing_geom.virtual_desktop == null);
    try std.testing.expect(parseAgentScreenGeometry(allocator, "{\"status\":\"ok\",\"data\":{\"monitors\":[],\"dpi\":96,\"virtual_desktop\":{\"x\":0,\"y\":0,\"w\":96,\"h\":48}}}") == null);
}

test "agent pointer commands translate virtual desktop origin" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const caps = try testV2Caps(allocator, .{
        .commands = "\"capabilities\",\"screen_info\",\"mouse_click\",\"mouse_move\",\"mouse_drag\",\"mouse_scroll\",\"click_marker\"",
        .native = "\"virtual_desktop\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"click_marker\"],\"input\":[\"mouse_click\",\"mouse_move\",\"mouse_drag\",\"mouse_scroll\"]",
        .monitors = "[{\"x\":0,\"y\":0,\"w\":100,\"h\":100,\"primary\":true},{\"x\":-100,\"y\":0,\"w\":100,\"h\":100,\"primary\":false}]",
    });
    defer allocator.free(caps);
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = caps,
        .screen_info_resp = "{\"status\":\"ok\",\"data\":{\"monitors\":[{\"x\":0,\"y\":0,\"w\":100,\"h\":100,\"primary\":true},{\"x\":-100,\"y\":0,\"w\":100,\"h\":100,\"primary\":false}],\"dpi\":96,\"virtual_desktop\":{\"x\":-100,\"y\":0,\"w\":200,\"h\":100}}}\n",
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const click_res = try toolClick(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(click_res), "Clicked at (10, 20)") != null);
    const click_req = agent.findRequest("\"command\":\"mouse_click\"") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, click_req, "\"x\":-90,\"y\":20") != null);
    const marker_req = agent.findRequest("\"command\":\"click_marker\"") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, marker_req, "\"x\":-90,\"y\":20") != null);

    const move_res = try toolMoveMouse(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":5,\"y\":6}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(move_res), "Mouse moved to (5,6)") != null);
    const move_req = agent.findRequest("\"command\":\"mouse_move\"") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, move_req, "\"x\":-95,\"y\":6") != null);

    const drag_res = try toolDrag(arena.allocator(), try testArgs(arena.allocator(), "{\"x1\":1,\"y1\":2,\"x2\":3,\"y2\":4}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(drag_res), "Drag completed (1,2) -> (3,4)") != null);
    const drag_req = agent.findRequest("\"command\":\"mouse_drag\"") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, drag_req, "\"x1\":-99,\"y1\":2,\"x2\":-97,\"y2\":4") != null);

    const scroll_res = try toolScroll(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20,\"amount\":1}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(scroll_res), "Scrolled") != null);
    const scroll_req = agent.findRequest("\"command\":\"mouse_scroll\"") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, scroll_req, "\"x\":-90,\"y\":20,\"amount\":1") != null);
    try std.testing.expectEqual(@as(u32, 5), agent.screen_info_calls.load(.acquire));
}

test "dual enrollment RFB fallback keeps framebuffer image coordinates" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var fixture = try RfbPointerRecordFixture.init();
    defer fixture.close();
    try fixture.start();

    const caps = try testV2Caps(allocator, .{
        .commands = "\"capabilities\",\"screen_info\"",
        .native = "\"virtual_desktop\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\"]",
    });
    defer allocator.free(caps);
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = caps,
        .screen_info_resp = "{\"status\":\"ok\",\"data\":{\"monitors\":[{\"x\":0,\"y\":0,\"w\":100,\"h\":100,\"primary\":true},{\"x\":-100,\"y\":0,\"w\":100,\"h\":100,\"primary\":false}],\"dpi\":96,\"virtual_desktop\":{\"x\":-100,\"y\":0,\"w\":200,\"h\":100}}}\n",
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"dual\",\"host\":\"127.0.0.1\",\"default\":true,\"protocols\":{{\"vnc\":{{\"port\":{d}}},\"winmcp\":{{\"port\":{d}}}}}}}]}}",
        .{ fixture.listener.listen_address.getPort(), agent.listener.listen_address.getPort() },
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const result = try toolClick(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(result), "Clicked at (10, 20)") != null);
    var waited: usize = 0;
    while (fixture.mask_count.load(.acquire) < 2 and waited < 200) : (waited += 1) {
        std.Thread.sleep(2 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@as(u32, 2), fixture.mask_count.load(.acquire));
    try std.testing.expectEqual(@as(u8, 1), fixture.masks[0]);
    try std.testing.expectEqual(@as(u16, 10), fixture.xs[0]);
    try std.testing.expectEqual(@as(u16, 20), fixture.ys[0]);
    try std.testing.expectEqual(@as(u8, 0), fixture.masks[1]);
    try std.testing.expectEqual(@as(u16, 10), fixture.xs[1]);
    try std.testing.expectEqual(@as(u16, 20), fixture.ys[1]);
    try std.testing.expect(agent.findRequest("\"command\":\"mouse_click\"") == null);
    try std.testing.expectEqual(@as(u32, 0), agent.screen_info_calls.load(.acquire));
}

test "pointer input fails closed when advertised virtual_desktop bounds are missing" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const caps = try testV2Caps(allocator, .{
        .commands = "\"capabilities\",\"screen_info\",\"mouse_click\"",
        .native = "\"virtual_desktop\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\"],\"input\":[\"mouse_click\"]",
    });
    defer allocator.free(caps);
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = caps,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const result = try toolClick(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20}"));
    try std.testing.expect(result.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(result), "screen_info did not return valid virtual_desktop bounds") != null);
    try std.testing.expectEqual(@as(u32, 0), agent.mouse_click_calls.load(.acquire));
    try std.testing.expect(agent.findRequest("\"command\":\"mouse_click\"") == null);
    try std.testing.expectEqual(@as(u32, 1), agent.screen_info_calls.load(.acquire));
}

test "agent raw captures use virtual_desktop and skip primary-only stream" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const caps = try testV2Caps(allocator, .{
        .commands = "\"capabilities\",\"screen_info\"",
        .native = "\"screenshot\",\"raw_frame\",\"virtual_desktop\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\"]",
        .features = "\"command_families\",\"binary_channel\",\"stream\"",
    });
    defer allocator.free(caps);
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = RawBackendAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities = caps,
        .frame_w = 80,
        .frame_h = 48,
        .screen_info_resp = "{\"status\":\"ok\",\"data\":{\"monitors\":[{\"x\":0,\"y\":0,\"w\":64,\"h\":48,\"primary\":true}],\"dpi\":96,\"virtual_desktop\":{\"x\":-16,\"y\":0,\"w\":80,\"h\":48}}}\n",
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const probe = try toolProbe(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":5,\"y\":5}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(probe), "Resolution: 80x48 pixels") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.binary_requests.load(.acquire));
    try std.testing.expect(agent.findRequest("\"virtual_desktop\":1") != null);

    const cal_status = try toolCalibrate(arena.allocator(), try testArgs(arena.allocator(), "{\"action\":\"status\"}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(cal_status), "current resolution: 80x48") != null);

    const burst = try toolCaptureBurst(arena.allocator(), try testArgs(arena.allocator(), "{\"count\":2,\"interval_ms\":50,\"quality\":30}"));
    try std.testing.expect(std.mem.indexOf(u8, resultText(burst), "Burst: 2 frames") != null);
    try std.testing.expect(std.mem.indexOf(u8, resultText(burst), "Resolution: 80x48 framebuffer") != null);
    try std.testing.expectEqual(@as(u32, 3), agent.binary_requests.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), agent.stream_start_requests.load(.acquire));
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        try std.testing.expect(std.mem.indexOf(u8, agent.recordedRequest(i), "\"virtual_desktop\":1") != null);
    }
}

test "click confirmation raw capture uses virtual_desktop and translated pointer" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    const caps = try testV2Caps(allocator, .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\",\"mouse_click\",\"click_marker\"",
        .native = "\"screenshot\",\"cursor_compose\",\"raw_frame\",\"virtual_desktop\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"screenshot\",\"click_marker\"],\"input\":[\"mouse_click\"]",
        .features = "\"command_families\",\"binary_channel\"",
    });
    defer allocator.free(caps);
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = RawBackendAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities = caps,
        .screen_info_resp = "{\"status\":\"ok\",\"data\":{\"monitors\":[{\"x\":0,\"y\":0,\"w\":64,\"h\":48,\"primary\":true}],\"dpi\":96,\"virtual_desktop\":{\"x\":-10,\"y\":0,\"w\":64,\"h\":48}}}\n",
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const res = try toolClick(arena.allocator(), try testArgs(arena.allocator(), "{\"x\":10,\"y\":20}"));
    const text = resultText(res);
    try std.testing.expect(std.mem.indexOf(u8, text, "Clicked at (10, 20)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Click marker requested at click location (agent acknowledged; painting not confirmed)") != null);
    const content = res.object.get("content").?.array;
    try std.testing.expectEqual(@as(usize, 2), content.items.len);
    try std.testing.expectEqual(@as(u32, 1), agent.binary_requests.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), agent.screenshot_requests.load(.acquire));
    const raw_req = agent.recordedRequest(0);
    try std.testing.expect(std.mem.indexOf(u8, raw_req, "\"virtual_desktop\":1") != null);
    const click_req = agent.findJsonRequest("\"command\":\"mouse_click\"") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, click_req, "\"x\":0,\"y\":20") != null);
    const marker_req = agent.findJsonRequest("\"command\":\"click_marker\"") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, marker_req, "\"x\":0,\"y\":20") != null);
}

test "monitor screenshot uses indexed multi_monitor agent capture" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const jpeg = try makeTestJpeg(arena.allocator(), 1280, 1024);

    const capabilities_v2 = try testV2Caps(allocator, .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\"",
        .native = "\"screenshot\",\"cursor_compose\",\"multi_monitor\",\"virtual_desktop\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"screenshot\"]",
        .monitors = "[{\"x\":0,\"y\":0,\"w\":1280,\"h\":1024,\"primary\":true},{\"x\":1920,\"y\":0,\"w\":1280,\"h\":1024,\"primary\":false}]",
    });
    defer allocator.free(capabilities_v2);
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .screenshot_resp = jpeg.response,
        .screen_info_resp = "{\"status\":\"ok\",\"data\":{\"monitors\":[{\"x\":0,\"y\":0,\"w\":1280,\"h\":1024,\"primary\":true},{\"x\":1920,\"y\":0,\"w\":1280,\"h\":1024,\"primary\":false}],\"dpi\":96}}\n",
        .capabilities_resp = capabilities_v2,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    const mon_shot = try readResource(arena.allocator(), "desktop://agent/monitor/1/screenshot");
    const mon_img = switch (mon_shot) {
        .image => |v| v,
        else => return error.TestUnexpectedResult,
    };
    try expectJpegBase64(mon_img.base64, jpeg.b64_len);
    try std.testing.expect(std.mem.indexOf(u8, mon_img.meta_text, "monitor 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, mon_img.meta_text, "1280x1024") != null);
    const mon_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, mon_req, "\"command\":\"screenshot\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, mon_req, "\"monitor\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, mon_req, "\"virtual_desktop\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, mon_req, "\"x\":") == null);
    try std.testing.expect(std.mem.indexOf(u8, mon_req, "\"cursor\":1") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.screenshot_calls.load(.acquire));
    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://agent/monitor/2/screenshot"));
    try std.testing.expectEqual(@as(u32, 1), agent.screenshot_calls.load(.acquire));
}

test "legacy agent without capabilities uses region fallback for monitor screenshot" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const jpeg = try makeTestJpeg(arena.allocator(), 1280, 1024);
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = "{\"status\":\"error\",\"message\":\"Unknown command: capabilities\"}\n",
        .screenshot_resp = jpeg.response,
        .screen_info_resp = "{\"status\":\"ok\",\"data\":{\"monitors\":[{\"x\":0,\"y\":0,\"w\":1280,\"h\":1024,\"primary\":true},{\"x\":1920,\"y\":0,\"w\":1280,\"h\":1024,\"primary\":false}],\"dpi\":96}}\n",
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    const mon_shot = try readResource(arena.allocator(), "desktop://agent/monitor/1/screenshot");
    const mon_img = switch (mon_shot) {
        .image => |v| v,
        else => return error.TestUnexpectedResult,
    };
    try expectJpegBase64(mon_img.base64, jpeg.b64_len);
    try std.testing.expect(std.mem.indexOf(u8, mon_img.meta_text, "monitor 1") != null);
    try std.testing.expect(agent.findRequest("\"monitor\":") == null);
    const mon_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, mon_req, "\"x\":1920,\"y\":0,\"w\":1280,\"h\":1024") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.screenshot_calls.load(.acquire));
}

test "protocol 1 agent uses region fallback for monitor screenshot" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const jpeg = try makeTestJpeg(arena.allocator(), 1280, 1024);
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = "{\"status\":\"ok\",\"data\":{\"version\":\"0.9.0\",\"protocol\":1}}\n",
        .screenshot_resp = jpeg.response,
        .screen_info_resp = "{\"status\":\"ok\",\"data\":{\"monitors\":[{\"x\":0,\"y\":0,\"w\":1280,\"h\":1024,\"primary\":true},{\"x\":1920,\"y\":0,\"w\":1280,\"h\":1024,\"primary\":false}],\"dpi\":96}}\n",
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    const mon_shot = try readResource(arena.allocator(), "desktop://agent/monitor/1/screenshot");
    const mon_img = switch (mon_shot) {
        .image => |v| v,
        else => return error.TestUnexpectedResult,
    };
    try expectJpegBase64(mon_img.base64, jpeg.b64_len);
    try std.testing.expect(std.mem.indexOf(u8, mon_img.meta_text, "monitor 1") != null);
    try std.testing.expect(agent.findRequest("\"monitor\":") == null);
    const mon_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, mon_req, "\"x\":1920,\"y\":0,\"w\":1280,\"h\":1024") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.screenshot_calls.load(.acquire));
}

test "RFB monitor screenshot and screen_info follow ExtendedDesktopSize layout" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var rfb = try RfbExtendedDesktopFixture.init();
    defer rfb.close();
    try rfb.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"vnc\",\"host\":\"127.0.0.1\",\"default\":true,\"protocols\":{{\"vnc\":{{\"port\":" ++
            "{d}" ++ "}}}}}}]}}",
        .{rfb.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const mon0 = try readResource(arena.allocator(), "desktop://vnc/monitor/0/screenshot");
    const img0 = switch (mon0) {
        .image => |v| v,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(img0.base64.len > 100);
    try std.testing.expect(std.mem.startsWith(u8, img0.base64, "/9j/"));
    try std.testing.expect(std.mem.indexOf(u8, img0.meta_text, "4x4") != null);
    try std.testing.expect(std.mem.indexOf(u8, img0.meta_text, "monitor 0 at 0,0 of 8x4") != null);

    const mon1 = try readResource(arena.allocator(), "desktop://vnc/monitor/1/screenshot");
    const img1 = switch (mon1) {
        .image => |v| v,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(std.mem.startsWith(u8, img1.base64, "/9j/"));
    try std.testing.expect(std.mem.indexOf(u8, img1.meta_text, "monitor 1 at 4,0 of 8x4") != null);
    try std.testing.expectError(error.ResourceNotFound, readResource(arena.allocator(), "desktop://vnc/monitor/2/screenshot"));

    const info_json = try toolScreenInfo(arena.allocator(), null);
    try std.testing.expect(info_json.object.get("isError") == null);
    const parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), resultText(info_json), .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("ok", root.get("status").?.string);
    const data = root.get("data").?.object;
    try std.testing.expectEqualStrings("rfb", data.get("source").?.string);
    try std.testing.expect(data.get("extended_desktop_size").?.bool);
    try std.testing.expectEqual(@as(i64, 8), data.get("width").?.integer);
    try std.testing.expectEqual(@as(i64, 4), data.get("height").?.integer);
    const monitors = data.get("monitors").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), monitors.len);
    try std.testing.expectEqual(@as(i64, 1), monitors[0].object.get("id").?.integer);
    try std.testing.expectEqual(@as(i64, 0), monitors[0].object.get("x").?.integer);
    try std.testing.expectEqual(@as(i64, 4), monitors[0].object.get("w").?.integer);
    try std.testing.expect(monitors[0].object.get("primary").?.bool);
    try std.testing.expectEqual(@as(i64, 2), monitors[1].object.get("id").?.integer);
    try std.testing.expectEqual(@as(i64, 4), monitors[1].object.get("x").?.integer);
    try std.testing.expect(!monitors[1].object.get("primary").?.bool);
    try std.testing.expect(rfb.full_requests.load(.acquire) >= 3);
    try std.testing.expect(rfb.incremental_requests.load(.acquire) >= 3);
}

test "dual endpoint monitor screenshot falls back to RFB when agent command is unsupported" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var rfb = try RfbExtendedDesktopFixture.init();
    defer rfb.close();
    try rfb.start();

    const caps_v2 = try testV2Caps(allocator, .{
        .commands = "\"capabilities\"",
        .native = "",
        .families = "\"capability\":[\"capabilities\"]",
    });
    defer allocator.free(caps_v2);
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = caps_v2,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"dual\",\"host\":\"127.0.0.1\",\"default\":true,\"protocols\":{{\"winmcp\":{{\"port\":" ++
            "{d}" ++ "}},\"vnc\":{{\"port\":" ++ "{d}" ++ "}}}}}}]}}",
        .{ agent.listener.listen_address.getPort(), rfb.listener.listen_address.getPort() },
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const mon = try readResource(arena.allocator(), "desktop://dual/monitor/1/screenshot");
    const img = switch (mon) {
        .image => |v| v,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(std.mem.startsWith(u8, img.base64, "/9j/"));
    try std.testing.expect(std.mem.indexOf(u8, img.meta_text, "RFB framebuffer crop, monitor 1 at 4,0 of 8x4") != null);
    try std.testing.expect(agent.findRequest("\"command\":\"screen_info\"") == null);
    try std.testing.expect(rfb.full_requests.load(.acquire) >= 1);
}

test "monitor screenshot cursor rejection retries raw without unsupported highlight" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const jpeg = try makeTestJpeg(arena.allocator(), 1280, 1024);
    const capabilities_v2 = try testV2Caps(allocator, .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\"",
        .native = "\"screenshot\",\"cursor_compose\",\"multi_monitor\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"screenshot\"]",
        .monitors = "[{\"x\":0,\"y\":0,\"w\":1280,\"h\":1024,\"primary\":true},{\"x\":1920,\"y\":0,\"w\":1280,\"h\":1024,\"primary\":false}]",
    });
    defer allocator.free(capabilities_v2);
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .cursor_reject = true,
        .screenshot_resp = jpeg.response,
        .capabilities_resp = capabilities_v2,
        .screen_info_resp = "{\"status\":\"ok\",\"data\":{\"monitors\":[{\"x\":0,\"y\":0,\"w\":1280,\"h\":1024,\"primary\":true},{\"x\":1920,\"y\":0,\"w\":1280,\"h\":1024,\"primary\":false}],\"dpi\":96}}\n",
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    const mon_shot = try readResource(arena.allocator(), "desktop://agent/monitor/1/screenshot");
    const mon_img = switch (mon_shot) {
        .image => |v| v,
        else => return error.TestUnexpectedResult,
    };
    try expectJpegBase64(mon_img.base64, jpeg.b64_len);
    try std.testing.expect(std.mem.indexOf(u8, mon_img.meta_text, "monitor 1") != null);
    try std.testing.expectEqual(@as(u32, 2), agent.screenshot_calls.load(.acquire));
    const first_req = agent.recordedRequest(agent.requestCount() - 2);
    const second_req = agent.recordedRequest(agent.requestCount() - 1);
    try std.testing.expect(std.mem.indexOf(u8, first_req, "\"monitor\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, first_req, "\"cursor\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, first_req, "cursor_highlight") == null);
    try std.testing.expect(std.mem.indexOf(u8, second_req, "\"monitor\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, second_req, "\"cursor\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, second_req, "cursor_highlight") == null);
    try std.testing.expect(std.mem.indexOf(u8, second_req, "\"x\":") == null);
}

test "agent burst captures through agent stream path" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var asset_arena = std.heap.ArenaAllocator.init(allocator);
    defer asset_arena.deinit();
    const caps = try testV2Caps(asset_arena.allocator(), .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\"",
        .native = "\"screenshot\",\"raw_frame\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"screenshot\"]",
        .features = "\"command_families\",\"binary_channel\",\"stream\"",
    });
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = RawBackendAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities = caps,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const res = try toolCaptureBurst(arena.allocator(), try testArgs(arena.allocator(), "{\"count\":2,\"interval_ms\":100,\"scale\":1.0}"));
    const text = resultText(res);
    try std.testing.expect(std.mem.indexOf(u8, text, "Burst: 2 frames, interval 100 ms") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "region 64x48+0+0 @ 1.00x scale") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Resolution: 64x48 framebuffer") != null);
    const images = res.object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), images.len);
    try std.testing.expectEqualStrings("image", images[1].object.get("type").?.string);
    try std.testing.expect(std.mem.startsWith(u8, images[1].object.get("data").?.string, "/9j/"));
    try std.testing.expectEqual(@as(u32, 1), agent.stream_start_requests.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), agent.stream_get_requests.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.stream_stop_requests.load(.acquire));
    const start_req = agent.recordedRequest(0);
    try std.testing.expect(std.mem.indexOf(u8, start_req, "\"command\":\"stream_start\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, start_req, "\"fps\":10") != null);
    try std.testing.expect(std.mem.indexOf(u8, start_req, "\"cursor\":1,\"cursor_highlight\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, start_req, "\"x\":0,\"y\":0,\"w\":0,\"h\":0") != null);
    const get1 = agent.recordedRequest(1);
    try std.testing.expect(std.mem.indexOf(u8, get1, "\"command\":\"stream_get\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, get1, "after_seq") == null);
    try std.testing.expect(std.mem.indexOf(u8, get1, "\"timeout_ms\":200") != null);
    const get2 = agent.recordedRequest(2);
    try std.testing.expect(std.mem.indexOf(u8, get2, "\"after_seq\":2") != null);
    const stop_req = agent.recordedRequest(3);
    try std.testing.expect(std.mem.indexOf(u8, stop_req, "\"command\":\"stream_stop\"") != null);
}

test "agent burst falls back when stream start is rejected" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var asset_arena = std.heap.ArenaAllocator.init(allocator);
    defer asset_arena.deinit();
    const caps = try testV2Caps(asset_arena.allocator(), .{
        .commands = "\"capabilities\",\"screen_info\",\"screenshot\"",
        .native = "\"screenshot\",\"raw_frame\"",
        .families = "\"capability\":[\"capabilities\"],\"screen\":[\"screen_info\",\"screenshot\"]",
        .features = "\"command_families\",\"binary_channel\",\"stream\"",
    });
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = RawBackendAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities = caps,
        .stream_reject = true,
    };
    defer agent.close();
    try agent.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const res = try toolCaptureBurst(arena.allocator(), try testArgs(arena.allocator(), "{\"count\":2,\"interval_ms\":50,\"scale\":1.0}"));
    const text = resultText(res);
    try std.testing.expect(std.mem.indexOf(u8, text, "Burst: 2 frames") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Resolution: 64x48 framebuffer") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.stream_start_requests.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), agent.stream_get_requests.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), agent.stream_stop_requests.load(.acquire));
    try std.testing.expect(agent.findRequest("\"command\":\"capture_raw\"") != null);
}

fn expectBatchError(res: JsonValue) !void {
    try std.testing.expect(res == .object);
    const is_error = res.object.get("isError") orelse return error.TestUnexpectedResult;
    try std.testing.expect(is_error == .bool and is_error.bool);
    try std.testing.expect(std.mem.startsWith(u8, resultText(res), "ERROR:"));
}

fn parseBatchSummary(allocator: std.mem.Allocator, res: JsonValue) !JsonValue {
    return std.json.parseFromSliceLeaky(JsonValue, allocator, resultText(res), .{});
}

test "vnc_batch validates step schema, bounds and forbidden tools" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const invalid_cases = [_][]const u8{
        "{}",
        "{\"steps\":[]}",
        "{\"steps\":\"x\"}",
        "{\"steps\":[1]}",
        "{\"steps\":[{\"wait_ms\":500,\"tool\":\"click\"}]}",
        "{\"steps\":[{\"wait_ms\":-1}]}",
        "{\"steps\":[{\"wait_ms\":10001}]}",
        "{\"steps\":[{\"wait_ms\":1.5}]}",
        "{\"steps\":[{\"tool\":\"click\",\"action\":\"type_text\"}]}",
        "{\"steps\":[{\"action\":\"wait\"}]}",
        "{\"steps\":[{\"tool\":\"vnc_batch\"}]}",
        "{\"steps\":[{\"tool\":\"batch\"}]}",
        "{\"steps\":[{\"tool\":\"vnc_calibrate\"}]}",
        "{\"steps\":[{\"action\":\"calibrate\"}]}",
        "{\"steps\":[{\"tool\":\"nope\"}]}",
        "{\"steps\":[{\"tool\":\"click\",\"arguments\":[]}]}",
        "{\"steps\":[{\"tool\":\"click\",\"bogus\":1}]}",
        "{\"stop_on_error\":\"yes\",\"steps\":[{\"wait_ms\":0}]}",
        "{\"endpoint\":1,\"steps\":[{\"wait_ms\":0}]}",
        "{\"extra\":1,\"steps\":[{\"wait_ms\":0}]}",
    };
    for (invalid_cases) |body| {
        const res = try handleTool(a, "vnc_batch", try testArgs(a, body));
        try expectBatchError(res);
    }

    var too_many = std.ArrayList(u8){};
    try too_many.appendSlice(a, "{\"steps\":[");
    for (0..batch_max_steps + 1) |i| {
        if (i > 0) try too_many.append(a, ',');
        try too_many.appendSlice(a, "{\"wait_ms\":0}");
    }
    try too_many.appendSlice(a, "]}");
    try expectBatchError(try handleTool(a, "vnc_batch", try testArgs(a, too_many.items)));

    var max_steps = std.ArrayList(u8){};
    try max_steps.appendSlice(a, "{\"steps\":[");
    for (0..batch_max_steps) |i| {
        if (i > 0) try max_steps.append(a, ',');
        try max_steps.appendSlice(a, "{\"wait_ms\":0}");
    }
    try max_steps.appendSlice(a, "]}");
    const max_res = try handleTool(a, "vnc_batch", try testArgs(a, max_steps.items));
    try std.testing.expect(max_res.object.get("isError") == null);
    const max_summary = try parseBatchSummary(a, max_res);
    try std.testing.expectEqual(@as(i64, batch_max_steps), max_summary.object.get("executed").?.integer);
    try std.testing.expectEqual(@as(i64, batch_max_steps), max_summary.object.get("succeeded").?.integer);

    const wait_only = try handleTool(a, "vnc_batch", try testArgs(a, "{\"steps\":[{\"wait_ms\":0},{\"wait_ms\":1}]}"));
    try std.testing.expect(wait_only.object.get("isError") == null);
    const summary = try parseBatchSummary(a, wait_only);
    try std.testing.expectEqual(@as(i64, 2), summary.object.get("executed").?.integer);
    try std.testing.expectEqual(@as(i64, 2), summary.object.get("succeeded").?.integer);
    try std.testing.expectEqual(@as(i64, 0), summary.object.get("failed").?.integer);
    try std.testing.expect(!summary.object.get("stopped_early").?.bool);
    const steps = summary.object.get("steps").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), steps.len);
    try std.testing.expectEqualStrings("waited 0 ms", steps[0].object.get("summary").?.string);
    try std.testing.expectEqualStrings("waited 1 ms", steps[1].object.get("summary").?.string);

    var trunc_buf: [514]u8 = undefined;
    @memset(trunc_buf[0..510], 'a');
    trunc_buf[510] = 0xC3;
    trunc_buf[511] = 0xA9;
    trunc_buf[512] = 'b';
    var summary_buf = std.ArrayList(u8){};
    const truncated = try batchAppendSummaryText(a, &summary_buf, trunc_buf[0..513], batch_max_summary_bytes);
    try std.testing.expect(truncated);
    try std.testing.expectEqual(@as(usize, batch_max_summary_bytes), summary_buf.items.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(summary_buf.items));

    var cancel = CallCancel{};
    cancel.cancelled.store(true, .release);
    beginCallTracking(&cancel);
    defer beginCallTracking(null);
    const cancelled = try handleTool(a, "vnc_batch", try testArgs(a, "{\"steps\":[{\"wait_ms\":1}]}"));
    try std.testing.expect(cancelled.object.get("isError").?.bool);
    const cancelled_summary = try parseBatchSummary(a, cancelled);
    try std.testing.expectEqual(@as(i64, 0), cancelled_summary.object.get("executed").?.integer);
    try std.testing.expect(cancelled_summary.object.get("stopped_early").?.bool);
    try std.testing.expectEqualStrings("cancelled", cancelled_summary.object.get("stop_reason").?.string);
    try std.testing.expectEqual(@as(usize, 0), cancelled_summary.object.get("steps").?.array.items.len);
}

test "vnc_batch stops before steps when the deadline expired" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cancel = CallCancel{};
    cancel.deadline_ns = nowNs() - 1;
    beginCallTracking(&cancel);
    defer beginCallTracking(null);
    const res = try handleTool(a, "vnc_batch", try testArgs(a, "{\"stop_on_error\":false,\"steps\":[{\"wait_ms\":0},{\"wait_ms\":0}]}"));
    try std.testing.expect(res.object.get("isError").?.bool);
    const summary = try parseBatchSummary(a, res);
    try std.testing.expectEqual(@as(i64, 0), summary.object.get("executed").?.integer);
    try std.testing.expectEqual(@as(i64, 0), summary.object.get("failed").?.integer);
    try std.testing.expect(summary.object.get("stopped_early").?.bool);
    try std.testing.expectEqualStrings("deadline_exceeded", summary.object.get("stop_reason").?.string);
    try std.testing.expectEqual(@as(usize, 0), summary.object.get("steps").?.array.items.len);
}

test "vnc_batch wait is interruptible by cancellation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cancel = CallCancel{};
    beginCallTracking(&cancel);
    defer beginCallTracking(null);
    const Canceller = struct {
        fn run(c: *CallCancel) void {
            std.Thread.sleep(20 * std.time.ns_per_ms);
            c.cancelled.store(true, .release);
        }
    };
    const thread = try std.Thread.spawn(.{}, Canceller.run, .{&cancel});
    defer thread.join();
    const res = try handleTool(a, "vnc_batch", try testArgs(a, "{\"stop_on_error\":false,\"steps\":[{\"wait_ms\":5000},{\"wait_ms\":0}]}"));
    try std.testing.expect(res.object.get("isError").?.bool);
    const summary = try parseBatchSummary(a, res);
    try std.testing.expectEqual(@as(i64, 1), summary.object.get("executed").?.integer);
    try std.testing.expectEqual(@as(i64, 1), summary.object.get("failed").?.integer);
    try std.testing.expect(summary.object.get("stopped_early").?.bool);
    try std.testing.expectEqualStrings("cancelled", summary.object.get("stop_reason").?.string);
    const steps = summary.object.get("steps").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), steps.len);
    try std.testing.expectEqualStrings("error", steps[0].object.get("status").?.string);
}

test "vnc_batch wait is interrupted by the shared deadline" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cancel = CallCancel{};
    cancel.deadline_ns = nowNs() + 100 * std.time.ns_per_ms;
    beginCallTracking(&cancel);
    defer beginCallTracking(null);
    const res = try handleTool(a, "vnc_batch", try testArgs(a, "{\"stop_on_error\":false,\"steps\":[{\"wait_ms\":5000},{\"wait_ms\":0}]}"));
    try std.testing.expect(res.object.get("isError").?.bool);
    const summary = try parseBatchSummary(a, res);
    try std.testing.expectEqual(@as(i64, 1), summary.object.get("executed").?.integer);
    try std.testing.expectEqual(@as(i64, 1), summary.object.get("failed").?.integer);
    try std.testing.expect(summary.object.get("stopped_early").?.bool);
    try std.testing.expectEqualStrings("deadline_exceeded", summary.object.get("stop_reason").?.string);
    const steps = summary.object.get("steps").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), steps.len);
    try std.testing.expect(std.mem.indexOf(u8, steps[0].object.get("summary").?.string, "interrupted") != null);
}

test "vnc_batch runs click/wait/type/key/screenshot workflow and bounds images" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const jpeg = try makeTestJpeg(allocator, 100, 50);
    defer allocator.free(jpeg.response);
    const large_b64 = try allocator.alloc(u8, 2000);
    defer allocator.free(large_b64);
    @memset(large_b64, 'A');
    const browser_resp = try std.fmt.allocPrint(
        allocator,
        "{{\"status\":\"ok\",\"data\":{{\"png_b64\":\"{s}\",\"element\":false,\"session_established\":false,\"elapsed_ms\":1}}}}\n",
        .{large_b64},
    );
    defer allocator.free(browser_resp);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .screenshot_resp = jpeg.response,
        .browser_screenshot_resp = browser_resp,
    };
    defer agent.close();
    try agent.start();

    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"unused\",\"host\":\"127.0.0.1\",\"port\":1,\"default\":true}},{{\"id\":\"agent\",\"host\":\"127.0.0.1\",\"protocols\":{{\"winmcp\":{{\"port\":{d}}}}}}}]}}",
        .{agent.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Validation finishes before the first action: a malformed later step
    // must not perform the earlier click.
    const malformed = try testArgs(
        a,
        "{\"endpoint\":\"agent\",\"steps\":[" ++
            "{\"tool\":\"click\",\"arguments\":{\"x\":10,\"y\":20}}," ++
            "{\"tool\":\"vnc_batch\"}" ++
            "]}",
    );
    try expectBatchError(try handleTool(a, "vnc_batch", malformed));
    try std.testing.expectEqual(@as(u32, 0), agent.mouse_click_calls.load(.acquire));

    const workflow = try testArgs(
        a,
        "{\"endpoint\":\"agent\",\"steps\":[" ++
            "{\"tool\":\"click\",\"arguments\":{\"x\":10,\"y\":20}}," ++
            "{\"wait_ms\":5}," ++
            "{\"action\":\"type_text\",\"arguments\":{\"text\":\"hello\"}}," ++
            "{\"tool\":\"vnc_key_press\",\"arguments\":{\"keys\":\"Return\"}}," ++
            "{\"tool\":\"screenshot\",\"arguments\":{\"quality\":85}}" ++
            "]}",
    );
    const res = try handleTool(a, "vnc_batch", workflow);
    try std.testing.expect(res.object.get("isError") == null);
    const content = res.object.get("content").?.array;
    try std.testing.expectEqual(@as(usize, 3), content.items.len);
    try std.testing.expectEqualStrings("text", content.items[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("image", content.items[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("image", content.items[2].object.get("type").?.string);
    try expectJpegBase64(content.items[1].object.get("data").?.string, jpeg.b64_len);
    try expectJpegBase64(content.items[2].object.get("data").?.string, jpeg.b64_len);

    const summary = try parseBatchSummary(a, res);
    try std.testing.expectEqual(@as(i64, 5), summary.object.get("steps_total").?.integer);
    try std.testing.expectEqual(@as(i64, 5), summary.object.get("executed").?.integer);
    try std.testing.expectEqual(@as(i64, 5), summary.object.get("succeeded").?.integer);
    try std.testing.expectEqual(@as(i64, 0), summary.object.get("failed").?.integer);
    try std.testing.expect(!summary.object.get("stopped_early").?.bool);
    try std.testing.expectEqual(@as(i64, 2), summary.object.get("images_included").?.integer);
    try std.testing.expectEqual(@as(i64, 0), summary.object.get("images_omitted").?.integer);
    const steps = summary.object.get("steps").?.array.items;
    try std.testing.expectEqual(@as(usize, 5), steps.len);
    try std.testing.expectEqualStrings("vnc_click", steps[0].object.get("tool").?.string);
    try std.testing.expectEqualStrings("ok", steps[0].object.get("status").?.string);
    try std.testing.expectEqual(@as(i64, 1), steps[0].object.get("images_included").?.integer);
    try std.testing.expectEqual(@as(i64, 5), steps[1].object.get("wait_ms").?.integer);
    try std.testing.expectEqualStrings("waited 5 ms", steps[1].object.get("summary").?.string);
    try std.testing.expectEqualStrings("vnc_type_text", steps[2].object.get("tool").?.string);
    try std.testing.expectEqualStrings("vnc_key_press", steps[3].object.get("tool").?.string);
    try std.testing.expectEqualStrings("vnc_screenshot", steps[4].object.get("tool").?.string);
    try std.testing.expectEqual(@as(i64, 1), steps[4].object.get("images_included").?.integer);

    try std.testing.expectEqual(@as(u32, 1), agent.mouse_click_calls.load(.acquire));
    try std.testing.expect(agent.findRequest("\"command\":\"type_text\"") != null);
    try std.testing.expect(agent.findRequest("\"command\":\"key_press\"") != null);
    try std.testing.expect(agent.screenshot_calls.load(.acquire) >= 2);

    const image_batch = try testArgs(
        a,
        "{\"endpoint\":\"agent\",\"steps\":[" ++
            "{\"tool\":\"screenshot\"},{\"tool\":\"screenshot\"},{\"tool\":\"screenshot\"}," ++
            "{\"tool\":\"screenshot\"},{\"tool\":\"screenshot\"}]}",
    );
    const capped = try handleTool(a, "vnc_batch", image_batch);
    const capped_content = capped.object.get("content").?.array;
    try std.testing.expectEqual(@as(usize, 5), capped_content.items.len);
    const capped_summary = try parseBatchSummary(a, capped);
    try std.testing.expectEqual(@as(i64, 4), capped_summary.object.get("images_included").?.integer);
    try std.testing.expectEqual(@as(i64, 1), capped_summary.object.get("images_omitted").?.integer);
    const capped_steps = capped_summary.object.get("steps").?.array.items;
    try std.testing.expectEqual(@as(i64, 1), capped_steps[0].object.get("images_included").?.integer);
    try std.testing.expectEqual(@as(i64, 0), capped_steps[4].object.get("images_included").?.integer);
    try std.testing.expectEqual(@as(i64, 1), capped_steps[4].object.get("images_omitted").?.integer);

    // Step-level endpoint overrides the batch default (unused).
    const override_batch = try testArgs(
        a,
        "{\"endpoint\":\"unused\",\"steps\":[{\"tool\":\"click\",\"arguments\":{\"endpoint\":\"agent\",\"x\":10,\"y\":20}}]}",
    );
    const override_res = try handleTool(a, "vnc_batch", override_batch);
    try std.testing.expect(override_res.object.get("isError") == null);
    const override_summary = try parseBatchSummary(a, override_res);
    try std.testing.expectEqual(@as(i64, 1), override_summary.object.get("succeeded").?.integer);
    try std.testing.expectEqual(@as(u32, 2), agent.mouse_click_calls.load(.acquire));

    // Byte cap: an oversized image is omitted and a later small image is
    // still included within the remaining budget.
    test_batch_max_image_b64_bytes = 1024;
    defer test_batch_max_image_b64_bytes = null;
    const byte_cap = try handleTool(
        a,
        "vnc_batch",
        try testArgs(a, "{\"endpoint\":\"agent\",\"steps\":[{\"tool\":\"browser_screenshot\"},{\"tool\":\"screenshot\"}]}"),
    );
    const byte_cap_content = byte_cap.object.get("content").?.array;
    try std.testing.expectEqual(@as(usize, 2), byte_cap_content.items.len);
    try expectJpegBase64(byte_cap_content.items[1].object.get("data").?.string, jpeg.b64_len);
    const byte_cap_summary = try parseBatchSummary(a, byte_cap);
    try std.testing.expectEqual(@as(i64, 1), byte_cap_summary.object.get("images_included").?.integer);
    try std.testing.expectEqual(@as(i64, 1), byte_cap_summary.object.get("images_omitted").?.integer);
    const byte_cap_steps = byte_cap_summary.object.get("steps").?.array.items;
    try std.testing.expectEqual(@as(i64, 1), byte_cap_steps[0].object.get("images_omitted").?.integer);
    try std.testing.expectEqual(@as(i64, 1), byte_cap_steps[1].object.get("images_included").?.integer);
}

test "vnc_batch stops on error by default and continues when requested" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const jpeg = try makeTestJpeg(allocator, 100, 50);
    defer allocator.free(jpeg.response);

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .screenshot_resp = jpeg.response,
    };
    agent.window_list_resp = "{\"status\":\"error\",\"message\":\"window list failed\"}\n";
    agent.clipboard_responses[0] = "{\"status\":\"ok\",\"data\":{\"text\":\"ERROR: clipboard begins with error-like prefix\"}}\n";
    defer agent.close();
    try agent.start();
    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const stop_batch = try testArgs(
        a,
        "{\"steps\":[" ++
            "{\"tool\":\"click\",\"arguments\":{\"x\":1,\"y\":2}}," ++
            "{\"tool\":\"vnc_clipboard_set\",\"arguments\":{}}," ++
            "{\"tool\":\"click\",\"arguments\":{\"x\":3,\"y\":4}}" ++
            "]}",
    );
    const stopped = try handleTool(a, "vnc_batch", stop_batch);
    try std.testing.expect(stopped.object.get("isError").?.bool);
    const stopped_summary = try parseBatchSummary(a, stopped);
    try std.testing.expectEqual(@as(i64, 2), stopped_summary.object.get("executed").?.integer);
    try std.testing.expectEqual(@as(i64, 1), stopped_summary.object.get("succeeded").?.integer);
    try std.testing.expectEqual(@as(i64, 1), stopped_summary.object.get("failed").?.integer);
    try std.testing.expect(stopped_summary.object.get("stopped_early").?.bool);
    try std.testing.expectEqualStrings("error", stopped_summary.object.get("stop_reason").?.string);
    const stopped_steps = stopped_summary.object.get("steps").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), stopped_steps.len);
    try std.testing.expectEqualStrings("error", stopped_steps[1].object.get("status").?.string);
    try std.testing.expect(std.mem.indexOf(u8, stopped_steps[1].object.get("summary").?.string, "ERROR: tool failed: InvalidArgument") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.mouse_click_calls.load(.acquire));

    const continue_batch = try testArgs(
        a,
        "{\"stop_on_error\":false,\"steps\":[" ++
            "{\"tool\":\"click\",\"arguments\":{\"x\":1,\"y\":2}}," ++
            "{\"tool\":\"vnc_clipboard_set\",\"arguments\":{}}," ++
            "{\"tool\":\"click\",\"arguments\":{\"x\":3,\"y\":4}}" ++
            "]}",
    );
    const continued = try handleTool(a, "vnc_batch", continue_batch);
    try std.testing.expect(continued.object.get("isError").?.bool);
    const continued_summary = try parseBatchSummary(a, continued);
    try std.testing.expectEqual(@as(i64, 3), continued_summary.object.get("executed").?.integer);
    try std.testing.expectEqual(@as(i64, 2), continued_summary.object.get("succeeded").?.integer);
    try std.testing.expectEqual(@as(i64, 1), continued_summary.object.get("failed").?.integer);
    try std.testing.expect(!continued_summary.object.get("stopped_early").?.bool);
    try std.testing.expect(continued_summary.object.get("stop_reason") == null);
    const continued_steps = continued_summary.object.get("steps").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), continued_steps.len);
    try std.testing.expectEqualStrings("ok", continued_steps[0].object.get("status").?.string);
    try std.testing.expectEqualStrings("error", continued_steps[1].object.get("status").?.string);
    try std.testing.expectEqualStrings("ok", continued_steps[2].object.get("status").?.string);
    try std.testing.expectEqual(@as(u32, 3), agent.mouse_click_calls.load(.acquire));

    // Structured helper error JSON is an error even with stop_on_error false;
    // successful clipboard text beginning with ERROR: remains a success.
    const structured = try handleTool(
        a,
        "vnc_batch",
        try testArgs(a, "{\"stop_on_error\":false,\"steps\":[{\"tool\":\"window_list\"},{\"tool\":\"clipboard_get\"}]}"),
    );
    try std.testing.expect(structured.object.get("isError").?.bool);
    const structured_summary = try parseBatchSummary(a, structured);
    try std.testing.expectEqual(@as(i64, 2), structured_summary.object.get("executed").?.integer);
    try std.testing.expectEqual(@as(i64, 1), structured_summary.object.get("succeeded").?.integer);
    try std.testing.expectEqual(@as(i64, 1), structured_summary.object.get("failed").?.integer);
    try std.testing.expect(!structured_summary.object.get("stopped_early").?.bool);
    const structured_steps = structured_summary.object.get("steps").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), structured_steps.len);
    try std.testing.expectEqualStrings("error", structured_steps[0].object.get("status").?.string);
    try std.testing.expectEqualStrings("ok", structured_steps[1].object.get("status").?.string);
    try std.testing.expect(std.mem.startsWith(u8, structured_steps[1].object.get("summary").?.string, "ERROR: clipboard begins with error-like prefix"));

    // A missing local upload file is a structured failure and stops the
    // following wait step by default.
    const tmp_abs = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(tmp_abs);
    const missing = try std.fmt.allocPrint(allocator, "{s}/missing-local-file", .{tmp_abs});
    defer allocator.free(missing);
    const upload_json = try std.fmt.allocPrint(
        a,
        "{{\"steps\":[{{\"tool\":\"upload_file\",\"arguments\":{{\"local_path\":\"{s}\",\"remote_path\":\"remote\"}}}},{{\"wait_ms\":0}}]}}",
        .{missing},
    );
    const upload_res = try handleTool(a, "vnc_batch", try testArgs(a, upload_json));
    try std.testing.expect(upload_res.object.get("isError").?.bool);
    const upload_summary = try parseBatchSummary(a, upload_res);
    try std.testing.expectEqual(@as(i64, 1), upload_summary.object.get("executed").?.integer);
    try std.testing.expectEqual(@as(i64, 0), upload_summary.object.get("succeeded").?.integer);
    try std.testing.expectEqual(@as(i64, 1), upload_summary.object.get("failed").?.integer);
    try std.testing.expect(upload_summary.object.get("stopped_early").?.bool);
    try std.testing.expectEqualStrings("error", upload_summary.object.get("stop_reason").?.string);
    const upload_steps = upload_summary.object.get("steps").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), upload_steps.len);
    try std.testing.expectEqualStrings("error", upload_steps[0].object.get("status").?.string);
    try std.testing.expect(std.mem.startsWith(u8, upload_steps[0].object.get("summary").?.string, "Failed to open local file"));
    try std.testing.expectEqual(@as(u32, 3), agent.mouse_click_calls.load(.acquire));
}

test "window move, resize and wait tools build agent requests" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var caps_arena = std.heap.ArenaAllocator.init(allocator);
    defer caps_arena.deinit();
    const caps = try testV2Caps(caps_arena.allocator(), .{
        .commands = "\"capabilities\",\"window_list\",\"move_window\",\"resize_window\",\"wait_for_window\"",
        .native = "",
        .families = "\"capability\":[\"capabilities\"],\"window\":[\"window_list\",\"move_window\",\"resize_window\",\"wait_for_window\"]",
    });

    const h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = caps,
    };
    defer agent.close();
    try agent.start();

    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const moved = try handleTool(a, "vnc_move_window", try testArgs(a, "{\"window_id\":\"w-0123456789abcdef\",\"x\":120,\"y\":80}"));
    try std.testing.expect(moved.object.get("isError") == null);
    const move_req = agent.findRequest("\"command\":\"move_window\"") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, move_req, "\"window_id\":\"w-0123456789abcdef\",\"x\":120,\"y\":80") != null);

    const resized = try handleTool(a, "vnc_resize_window", try testArgs(a, "{\"title\":\"Notepad\",\"w\":900,\"h\":650}"));
    try std.testing.expect(resized.object.get("isError") == null);
    const resize_req = agent.findRequest("\"command\":\"resize_window\"") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, resize_req, "\"title\":\"Notepad\",\"w\":900,\"h\":650") != null);

    const waited = try handleTool(a, "vnc_wait_for_window", try testArgs(a, "{\"class\":\"Notepad\",\"timeout_ms\":250}"));
    try std.testing.expect(waited.object.get("isError") == null);
    const wait_req = agent.findRequest("\"command\":\"wait_for_window\"") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, wait_req, "\"class\":\"Notepad\",\"timeout_ms\":250") != null);

    var before = agent.requestCount();
    const no_selector = try handleTool(a, "vnc_move_window", try testArgs(a, "{\"x\":1,\"y\":2}"));
    try std.testing.expect(no_selector.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(no_selector), "Provide window_id") != null);
    try std.testing.expectEqual(before, agent.requestCount());

    const bad_timeout = try handleTool(a, "vnc_wait_for_window", try testArgs(a, "{\"title\":\"Notepad\",\"timeout_ms\":60001}"));
    try std.testing.expect(bad_timeout.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(bad_timeout), "Invalid timeout_ms") != null);
    try std.testing.expectEqual(before, agent.requestCount());

    const wrong_timeout_type = try handleTool(a, "vnc_wait_for_window", try testArgs(a, "{\"title\":\"Notepad\",\"timeout_ms\":\"500\"}"));
    try std.testing.expect(wrong_timeout_type.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(wrong_timeout_type), "Invalid timeout_ms") != null);
    try std.testing.expectEqual(before, agent.requestCount());

    const combined_selector = try handleTool(a, "vnc_move_window", try testArgs(a, "{\"window_id\":\"w-0123456789abcdef\",\"title\":\"Notepad\",\"x\":1,\"y\":2}"));
    try std.testing.expect(combined_selector.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(combined_selector), "cannot combine") != null);
    try std.testing.expectEqual(before, agent.requestCount());

    const empty_title = try handleTool(a, "vnc_resize_window", try testArgs(a, "{\"title\":\"\",\"w\":300,\"h\":200}"));
    try std.testing.expect(empty_title.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(empty_title), "Invalid 'title'") != null);
    try std.testing.expectEqual(before, agent.requestCount());

    const missing_x = try handleTool(a, "vnc_move_window", try testArgs(a, "{\"title\":\"Notepad\",\"y\":2}"));
    try std.testing.expect(missing_x.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(missing_x), "Missing or invalid 'x'") != null);
    try std.testing.expectEqual(before, agent.requestCount());

    // Default wait timeout is sent explicitly so the agent default cannot
    // drift from the MCP schema.
    const default_wait = try handleTool(a, "vnc_wait_for_window", try testArgs(a, "{\"title\":\"Notepad\"}"));
    try std.testing.expect(default_wait.object.get("isError") == null);
    try std.testing.expectEqual(before + 1, agent.requestCount());
    try std.testing.expect(std.mem.indexOf(u8, agent.recordedRequest(before), "\"title\":\"Notepad\",\"timeout_ms\":10000") != null);
    before = agent.requestCount();

    // Structured agent errors propagate through the new handlers.
    agent.window_ops_resp = "{\"status\":\"error\",\"message\":\"Timed out waiting for matching window after 100 ms\"}\n";
    const timed = try handleTool(a, "vnc_wait_for_window", try testArgs(a, "{\"title\":\"Notepad\",\"timeout_ms\":100}"));
    try std.testing.expect(timed.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(timed), "Timed out waiting") != null);
    agent.window_ops_resp = null;
    before = agent.requestCount();

    // New tools are valid vnc_batch steps.
    const batch_res = try handleTool(a, "vnc_batch", try testArgs(
        a,
        "{\"steps\":[" ++
            "{\"tool\":\"move_window\",\"arguments\":{\"window_id\":\"w-0123456789abcdef\",\"x\":1,\"y\":2}}," ++
            "{\"tool\":\"resize_window\",\"arguments\":{\"title\":\"Notepad\",\"w\":300,\"h\":200}}," ++
            "{\"tool\":\"wait_for_window\",\"arguments\":{\"class\":\"Notepad\",\"timeout_ms\":250}}" ++
            "]}",
    ));
    try std.testing.expect(batch_res.object.get("isError") == null);
    const batch_summary = try parseBatchSummary(a, batch_res);
    try std.testing.expectEqual(@as(i64, 3), batch_summary.object.get("executed").?.integer);
    try std.testing.expectEqual(@as(i64, 3), batch_summary.object.get("succeeded").?.integer);
    try std.testing.expectEqual(@as(i64, 0), batch_summary.object.get("failed").?.integer);
    before = agent.requestCount();

    // A batch wait is clamped to the remaining shared deadline (one second
    // safety margin) and a wait with too little budget is rejected before
    // sending instead of racing the server's hard timeout.
    var cancel = CallCancel{};
    defer cancel.deinit();
    cancel.deadline_ns = nowNs() + 3 * std.time.ns_per_s;
    beginCallTracking(&cancel);
    defer beginCallTracking(null);

    const clamped_res = try handleTool(a, "vnc_batch", try testArgs(
        a,
        "{\"steps\":[{\"tool\":\"wait_for_window\",\"arguments\":{\"title\":\"Notepad\",\"timeout_ms\":60000}}]}",
    ));
    try std.testing.expect(clamped_res.object.get("isError") == null);
    try std.testing.expectEqual(before + 1, agent.requestCount());
    const clamped_req = agent.recordedRequest(before);
    const timeout_marker = "\"timeout_ms\":";
    const tpos = std.mem.indexOf(u8, clamped_req, timeout_marker) orelse return error.TestUnexpectedResult;
    var tend = tpos + timeout_marker.len;
    while (tend < clamped_req.len and clamped_req[tend] >= '0' and clamped_req[tend] <= '9') : (tend += 1) {}
    const sent_timeout = try std.fmt.parseInt(i64, clamped_req[tpos + timeout_marker.len .. tend], 10);
    try std.testing.expect(sent_timeout > 1000 and sent_timeout < 3000);
    before = agent.requestCount();

    cancel.deadline_ns = nowNs() + 500 * std.time.ns_per_ms;
    const too_late = try handleTool(a, "vnc_batch", try testArgs(
        a,
        "{\"steps\":[{\"tool\":\"wait_for_window\",\"arguments\":{\"title\":\"Notepad\",\"timeout_ms\":10000}},{\"wait_ms\":0}]}",
    ));
    try std.testing.expect(too_late.object.get("isError").?.bool);
    const too_late_summary = try parseBatchSummary(a, too_late);
    const too_late_steps = too_late_summary.object.get("steps").?.array.items;
    if (too_late_steps.len == 0) {
        try std.testing.expectEqualStrings("deadline_exceeded", too_late_summary.object.get("stop_reason").?.string);
    } else {
        try std.testing.expectEqual(@as(usize, 1), too_late_steps.len);
        try std.testing.expectEqualStrings("error", too_late_steps[0].object.get("status").?.string);
        const too_late_text = too_late_steps[0].object.get("summary").?.string;
        try std.testing.expect(std.mem.indexOf(u8, too_late_text, "batch or tool deadline") != null);
        try std.testing.expect(std.mem.indexOf(u8, too_late_text, "lost") == null);
        try std.testing.expect(std.mem.indexOf(u8, too_late_text, "verify its effect") == null);
    }
    try std.testing.expectEqual(before, agent.requestCount());
}

test "wait helper deadline uses consistent units and probe allowance" {
    const ms = std.time.ns_per_ms;
    const s = std.time.ns_per_s;
    const shared: u64 = 100 * s;
    // Standalone small wait with cached capabilities: 200ms + 3s margin.
    try std.testing.expectEqual(@as(u64, 3_200 * ms), waitHelperDeadlineNs(0, shared, 200, 0));
    // A missing capability cache adds a bounded pre-send allowance.
    try std.testing.expectEqual(@as(u64, 9_200 * ms), waitHelperDeadlineNs(0, shared, 200, 6 * s));
    // The shared batch/tool deadline always caps the derived deadline.
    try std.testing.expectEqual(@as(u64, 5 * s), waitHelperDeadlineNs(0, 5 * s, 60_000, 6 * s));
    // Large values saturate rather than wrapping.
    try std.testing.expectEqual(shared, waitHelperDeadlineNs(std.math.maxInt(u64) - 1, shared, 60_000, 6 * s));
}

test "window operation tools are capability gated" {
    tool_globals_mutex.lock();
    defer tool_globals_mutex.unlock();
    const allocator = std.testing.allocator;
    beginCallTracking(null);
    defer beginCallTracking(null);

    var caps_arena = std.heap.ArenaAllocator.init(allocator);
    defer caps_arena.deinit();
    const caps = try testV2Caps(caps_arena.allocator(), .{
        .commands = "\"capabilities\",\"window_list\"",
        .native = "",
        .families = "\"capability\":[\"capabilities\"],\"window\":[\"window_list\"]",
    });

    const h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = TestAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_resp = caps,
    };
    defer agent.close();
    try agent.start();

    const cfg = try agentOnlyConfig(allocator, agent.listener.listen_address.getPort());
    defer allocator.free(cfg);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var reg = try poolTestRegistryJson(allocator, &tmp, cfg);
    defer reg.deinit();
    var pool = ConnectionPool.init(allocator);
    var h_pool = HelperPool.init(allocator);
    setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        connections = null;
        helper_connections = null;
        global_registry = null;
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const moved = try handleTool(a, "vnc_move_window", try testArgs(a, "{\"title\":\"Notepad\",\"x\":1,\"y\":2}"));
    try std.testing.expect(moved.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(moved), "does not advertise this command") != null);
    try std.testing.expect(agent.findRequest("\"command\":\"move_window\"") == null);

    const resized = try handleTool(a, "vnc_resize_window", try testArgs(a, "{\"title\":\"Notepad\",\"w\":300,\"h\":200}"));
    try std.testing.expect(resized.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(resized), "does not advertise this command") != null);
    try std.testing.expect(agent.findRequest("\"command\":\"resize_window\"") == null);

    const waited = try handleTool(a, "vnc_wait_for_window", try testArgs(a, "{\"class\":\"Notepad\",\"timeout_ms\":50}"));
    try std.testing.expect(waited.object.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, resultText(waited), "does not advertise this command") != null);
    try std.testing.expect(agent.findRequest("\"command\":\"wait_for_window\"") == null);
}
