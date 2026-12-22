const std = @import("std");
const monotonic = @import("monotonic.zig");

/// Test-only resolver override; null in production.
pub var test_resolver: ?*const fn (std.mem.Allocator, []const u8, u16) anyerror!*std.net.AddressList = null;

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
        } else {
            self.mutex.unlock();
        }
    }
};

/// Resolve host/port before an absolute monotonic deadline. With no deadline
/// this is std.net.getAddressList. With a deadline, resolution runs on a
/// helper thread; if it stalls past the deadline the caller returns
/// error.ResolutionTimeout immediately and the detached worker frees its own
/// result when resolution eventually finishes. No socket is opened on
/// timeout.
pub fn getAddressListDeadline(
    allocator: std.mem.Allocator,
    host: []const u8,
    port: u16,
    deadline_ns: u64,
) !*std.net.AddressList {
    if (deadline_ns == 0) return std.net.getAddressList(allocator, host, port);
    if (monotonic.nowNs() >= deadline_ns) return error.ResolutionTimeout;

    const task = try allocator.create(ResolveTask);
    const host_copy = allocator.dupe(u8, host) catch |err| {
        allocator.destroy(task);
        return err;
    };
    task.* = .{ .allocator = allocator, .host = host_copy, .port = port };
    const thread = std.Thread.spawn(.{}, ResolveTask.run, .{task}) catch |err| {
        allocator.free(host_copy);
        allocator.destroy(task);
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

test "stalled resolution returns at the absolute deadline" {
    const Slow = struct {
        var done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
        fn resolve(allocator: std.mem.Allocator, host: []const u8, port: u16) anyerror!*std.net.AddressList {
            _ = allocator;
            _ = host;
            _ = port;
            std.Thread.sleep(150 * std.time.ns_per_ms);
            done.store(true, .release);
            return error.UnknownHostName;
        }
    };
    test_resolver = Slow.resolve;
    defer test_resolver = null;

    const started = monotonic.nowNs();
    const deadline = started + 30 * std.time.ns_per_ms;
    try std.testing.expectError(error.ResolutionTimeout, getAddressListDeadline(std.testing.allocator, "stalled.invalid", 5900, deadline));
    const elapsed_ms = (monotonic.nowNs() - started) / std.time.ns_per_ms;
    try std.testing.expect(elapsed_ms < 150);
    var waited: usize = 0;
    while (!Slow.done.load(.acquire) and waited < 200) : (waited += 1) {
        std.Thread.sleep(2 * std.time.ns_per_ms);
    }
    try std.testing.expect(Slow.done.load(.acquire));
    // Let the detached resolver finish its own cleanup before the testing
    // allocator leak check runs.
    std.Thread.sleep(20 * std.time.ns_per_ms);
}
