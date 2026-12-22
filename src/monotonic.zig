const std = @import("std");

/// Monotonic clock in nanoseconds for deadlines that must not move with
/// wall-clock adjustments. Uses CLOCK_MONOTONIC on POSIX targets.
pub fn nowNs() u64 {
    const ts = std.posix.clock_gettime(std.posix.CLOCK.MONOTONIC) catch return 0;
    const sec: u64 = @intCast(@max(0, ts.sec));
    const nsec: u64 = @intCast(@max(0, ts.nsec));
    return sec * std.time.ns_per_s + nsec;
}
