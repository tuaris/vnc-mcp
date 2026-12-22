const std = @import("std");
const monotonic = @import("monotonic.zig");

/// Test-only resolver override; null in production.
pub var test_resolver: ?*const fn (std.mem.Allocator, []const u8, u16) anyerror!*std.net.AddressList = null;

const max_resolver_workers: usize = 4;
var resolver_mutex: std.Thread.Mutex = .{};
var active_workers: usize = 0;
var shutting_down: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

fn tryAcquireWorkerSlot() bool {
    resolver_mutex.lock();
    defer resolver_mutex.unlock();
    if (shutting_down.load(.acquire) or active_workers >= max_resolver_workers) return false;
    active_workers += 1;
    return true;
}

fn releaseWorkerSlot() void {
    resolver_mutex.lock();
    defer resolver_mutex.unlock();
    if (active_workers > 0) active_workers -= 1;
}

pub fn activeWorkerCount() usize {
    resolver_mutex.lock();
    defer resolver_mutex.unlock();
    return active_workers;
}

/// Stop accepting new resolver work for process shutdown and wait for all
/// outstanding resolver workers (including detached ones) to finish their
/// own cleanup.
pub fn shutdown() void {
    shutting_down.store(true, .release);
}

pub fn quiesce(timeout_ns: u64) bool {
    const started = monotonic.nowNs();
    while (activeWorkerCount() != 0) {
        if (monotonic.nowNs() - started >= timeout_ns) return false;
        std.Thread.sleep(2 * std.time.ns_per_ms);
    }
    return true;
}

const ResolveTask = struct {
    allocator: std.mem.Allocator,
    host: []u8,
    port: u16,
    mutex: std.Thread.Mutex = .{},
    done: bool = false,
    abandoned: bool = false,
    result: ?*std.net.AddressList = null,
    task_error: ?anyerror = null,

    fn run(self: *ResolveTask) void {
        const resolved = if (test_resolver) |f|
            f(self.allocator, self.host, self.port)
        else
            std.net.getAddressList(self.allocator, self.host, self.port);
        const list = resolved catch |err| {
            self.mutex.lock();
            self.task_error = err;
            self.done = true;
            if (self.abandoned) {
                const a = self.allocator;
                const h = self.host;
                self.mutex.unlock();
                a.free(h);
                a.destroy(self);
                releaseWorkerSlot();
            } else {
                self.mutex.unlock();
            }
            return;
        };
        self.mutex.lock();
        self.result = list;
        self.done = true;
        if (self.abandoned) {
            const a = self.allocator;
            const h = self.host;
            const r = self.result;
            self.result = null;
            self.mutex.unlock();
            if (r) |v| v.deinit();
            a.free(h);
            a.destroy(self);
            releaseWorkerSlot();
        } else {
            self.mutex.unlock();
        }
    }
};

/// Resolve host/port before an absolute monotonic deadline. With no deadline
/// this is std.net.getAddressList using the caller's allocator. With a
/// deadline, resolution runs on a bounded helper worker (max 4 outstanding)
/// using page_allocator so the lifetime does not depend on the caller;
/// abandoned workers free their result/host/task before releasing the worker
/// slot and are quiesced at shutdown. No socket is opened on timeout.
pub fn getAddressListDeadline(
    allocator: std.mem.Allocator,
    host: []const u8,
    port: u16,
    deadline_ns: u64,
) !*std.net.AddressList {
    if (deadline_ns == 0) return std.net.getAddressList(allocator, host, port);
    if (shutting_down.load(.acquire)) return error.ResolutionTimeout;
    if (monotonic.nowNs() >= deadline_ns) return error.ResolutionTimeout;
    while (!tryAcquireWorkerSlot()) {
        if (shutting_down.load(.acquire)) return error.ResolutionTimeout;
        if (monotonic.nowNs() >= deadline_ns) return error.ResolutionTimeout;
        std.Thread.sleep(2 * std.time.ns_per_ms);
    }

    // The worker and its result use process-lifetime page_allocator; callers
    // free the returned AddressList through its embedded arena when done.
    const worker_allocator = std.heap.page_allocator;
    const task = worker_allocator.create(ResolveTask) catch |err| {
        releaseWorkerSlot();
        return err;
    };
    const host_copy = worker_allocator.dupe(u8, host) catch |err| {
        worker_allocator.destroy(task);
        releaseWorkerSlot();
        return err;
    };
    task.* = .{ .allocator = worker_allocator, .host = host_copy, .port = port };
    const thread = std.Thread.spawn(.{}, ResolveTask.run, .{task}) catch |err| {
        worker_allocator.free(host_copy);
        worker_allocator.destroy(task);
        releaseWorkerSlot();
        return err;
    };

    while (true) {
        if (task.mutex.tryLock()) {
            if (task.done) {
                const result = task.result;
                const task_error = task.task_error;
                const a = task.allocator;
                const h = task.host;
                task.mutex.unlock();
                thread.join();
                a.free(h);
                a.destroy(task);
                releaseWorkerSlot();
                if (task_error) |err| return err;
                return result orelse error.UnknownHostName;
            }
            task.mutex.unlock();
        }
        if (monotonic.nowNs() >= deadline_ns) {
            task.mutex.lock();
            if (task.done) {
                const result = task.result;
                const a = task.allocator;
                const h = task.host;
                task.mutex.unlock();
                if (result) |r| r.deinit();
                thread.join();
                a.free(h);
                a.destroy(task);
                releaseWorkerSlot();
                return error.ResolutionTimeout;
            }
            task.abandoned = true;
            thread.detach();
            task.mutex.unlock();
            return error.ResolutionTimeout;
        }
        std.Thread.sleep(2 * std.time.ns_per_ms);
    }
}

fn waitForResolverIdle() !void {
    var waited: usize = 0;
    while (activeWorkerCount() != 0 and waited < 500) : (waited += 1) {
        std.Thread.sleep(2 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@as(usize, 0), activeWorkerCount());
}

test "stalled resolution failure returns at deadline and cleans before slot release" {
    const SlowFail = struct {
        var started: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
        fn resolve(allocator: std.mem.Allocator, host: []const u8, port: u16) anyerror!*std.net.AddressList {
            _ = allocator;
            _ = host;
            _ = port;
            started.store(true, .release);
            std.Thread.sleep(120 * std.time.ns_per_ms);
            return error.UnknownHostName;
        }
    };
    test_resolver = SlowFail.resolve;
    defer test_resolver = null;

    const started = monotonic.nowNs();
    try std.testing.expectError(error.ResolutionTimeout, getAddressListDeadline(std.testing.allocator, "stalled.invalid", 5900, started + 30 * std.time.ns_per_ms));
    const elapsed_ms = (monotonic.nowNs() - started) / std.time.ns_per_ms;
    try std.testing.expect(elapsed_ms < 150);
    try waitForResolverIdle();
    try std.testing.expect(SlowFail.started.load(.acquire));
}

test "resolver bounds outstanding workers" {
    const SlowFail = struct {
        fn resolve(allocator: std.mem.Allocator, host: []const u8, port: u16) anyerror!*std.net.AddressList {
            _ = allocator;
            _ = host;
            _ = port;
            std.Thread.sleep(300 * std.time.ns_per_ms);
            return error.UnknownHostName;
        }
    };
    test_resolver = SlowFail.resolve;
    defer test_resolver = null;

    var i: usize = 0;
    while (i < max_resolver_workers) : (i += 1) {
        const deadline = monotonic.nowNs() + 35 * std.time.ns_per_ms;
        try std.testing.expectError(error.ResolutionTimeout, getAddressListDeadline(std.testing.allocator, "stalled.invalid", 5900, deadline));
    }
    try std.testing.expectEqual(max_resolver_workers, activeWorkerCount());
    const started = monotonic.nowNs();
    try std.testing.expectError(error.ResolutionTimeout, getAddressListDeadline(std.testing.allocator, "stalled.invalid", 5900, started + 35 * std.time.ns_per_ms));
    try std.testing.expectEqual(max_resolver_workers, activeWorkerCount());
    try waitForResolverIdle();
}

test "stalled resolution success returns at deadline and frees result before slot release" {
    const SlowSuccess = struct {
        fn resolve(allocator: std.mem.Allocator, host: []const u8, port: u16) anyerror!*std.net.AddressList {
            std.Thread.sleep(120 * std.time.ns_per_ms);
            return std.net.getAddressList(allocator, host, port);
        }
    };
    test_resolver = SlowSuccess.resolve;
    defer test_resolver = null;

    const started = monotonic.nowNs();
    try std.testing.expectError(error.ResolutionTimeout, getAddressListDeadline(std.testing.allocator, "127.0.0.1", 5900, started + 30 * std.time.ns_per_ms));
    const elapsed_ms = (monotonic.nowNs() - started) / std.time.ns_per_ms;
    try std.testing.expect(elapsed_ms < 150);
    try waitForResolverIdle();
}
