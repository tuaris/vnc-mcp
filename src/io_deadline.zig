const std = @import("std");
const monotonic = @import("monotonic.zig");

pub const WaitError = error{ Timeout, WaitFailed };

/// Test-only wait hook; null in production. Allows deterministic fixtures to
/// return readiness across a deadline boundary.
pub var test_wait_hook: ?*const fn (std.posix.fd_t, i16, u64) WaitError!void = null;

/// Wait for fd readiness before an absolute monotonic deadline. Recomputes
/// the relative ppoll wait after EINTR and timeout wakes so a signal cannot
/// extend the original duration. Returns as soon as readiness is reported;
/// callers must recheck deadline/cancellation immediately before I/O.
pub fn waitReady(fd: std.posix.fd_t, events: i16, deadline_ns: u64) WaitError!void {
    if (test_wait_hook) |hook| return hook(fd, events, deadline_ns);
    if (deadline_ns == 0) {
        var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
        _ = std.posix.poll(&pfd, -1) catch return error.WaitFailed;
        return;
    }
    while (true) {
        const now = monotonic.nowNs();
        if (now >= deadline_ns) return error.Timeout;
        const remaining = deadline_ns - now;
        const ts = std.posix.timespec{
            .sec = @intCast(remaining / std.time.ns_per_s),
            .nsec = @intCast(remaining % std.time.ns_per_s),
        };
        var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
        const rc = std.posix.ppoll(&pfd, &ts, null) catch |err| switch (err) {
            error.SignalInterrupt => continue,
            else => return error.WaitFailed,
        };
        if (rc == 0) continue;
        return;
    }
}
