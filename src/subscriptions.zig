const std = @import("std");

pub const coalesce_interval_ms: u64 = 100;
pub const max_uris_per_subscription: usize = 64;
pub const max_subscriptions: usize = 32;

pub const event_windows_changed: u8 = 1 << 0;
pub const event_clipboard_changed: u8 = 1 << 1;
pub const event_display_changed: u8 = 1 << 2;
pub const event_session_changed: u8 = 1 << 3;
pub const event_ui_changed: u8 = 1 << 4;
pub const all_event_mask: u8 = event_windows_changed |
    event_clipboard_changed | event_display_changed |
    event_session_changed | event_ui_changed;

pub const EventKind = enum {
    windows_changed,
    clipboard_changed,
    display_changed,
    session_changed,
    ui_changed,
};

pub fn eventMask(kind: EventKind) u8 {
    return switch (kind) {
        .windows_changed => event_windows_changed,
        .clipboard_changed => event_clipboard_changed,
        .display_changed => event_display_changed,
        .session_changed => event_session_changed,
        .ui_changed => event_ui_changed,
    };
}

pub fn eventKindFromName(name: []const u8) ?EventKind {
    if (std.mem.eql(u8, name, "windows_changed")) return .windows_changed;
    if (std.mem.eql(u8, name, "clipboard_changed")) return .clipboard_changed;
    if (std.mem.eql(u8, name, "display_changed")) return .display_changed;
    if (std.mem.eql(u8, name, "session_changed")) return .session_changed;
    if (std.mem.eql(u8, name, "ui_changed")) return .ui_changed;
    return null;
}

pub fn eventName(kind: EventKind) []const u8 {
    return switch (kind) {
        .windows_changed => "windows_changed",
        .clipboard_changed => "clipboard_changed",
        .display_changed => "display_changed",
        .session_changed => "session_changed",
        .ui_changed => "ui_changed",
    };
}

pub const Kind = enum {
    features,
    windows,
    window,
    window_screenshot,
    window_ui_tree,
    ui_tree,
    clipboard,
    screenshot,
    monitor_screenshot,
};

pub fn neededEventMask(kind: Kind) u8 {
    return switch (kind) {
        .features => event_display_changed | event_session_changed,
        .windows => event_windows_changed,
        .window => event_windows_changed | event_ui_changed,
        .window_ui_tree => event_windows_changed | event_ui_changed,
        .ui_tree => event_windows_changed | event_ui_changed,
        .clipboard => event_clipboard_changed,
        .window_screenshot => event_display_changed |
            event_windows_changed | event_ui_changed | event_session_changed,
        .screenshot, .monitor_screenshot => event_display_changed |
            event_windows_changed | event_ui_changed | event_session_changed,
    };
}

pub const AcceptedUri = struct {
    uri: []const u8,
    endpoint_id: []const u8,
    kind: Kind,
    window_id: ?[]const u8 = null,
};

const SubUri = struct {
    uri: []u8,
    endpoint_id: []u8,
    kind: Kind,
    window_id: ?[]u8,
    dirty: bool = false,
};

const Subscription = struct {
    id_json: []u8,
    uris: []SubUri,
    due_ms: ?u64 = null,
};

pub const State = struct {
    allocator: std.mem.Allocator,
    subs: std.ArrayList(Subscription) = .empty,

    pub fn init(allocator: std.mem.Allocator) State {
        return .{ .allocator = allocator };
    }

    fn freeSub(self: *State, sub: *Subscription) void {
        for (sub.uris) |u| {
            self.allocator.free(u.uri);
            self.allocator.free(u.endpoint_id);
            if (u.window_id) |w| self.allocator.free(w);
        }
        self.allocator.free(sub.uris);
        self.allocator.free(sub.id_json);
    }

    pub fn deinit(self: *State) void {
        for (self.subs.items) |*sub| self.freeSub(sub);
        self.subs.deinit(self.allocator);
        self.subs = .empty;
    }

    pub fn count(self: *const State) usize {
        return self.subs.items.len;
    }

    pub fn hasId(self: *const State, id_json: []const u8) bool {
        for (self.subs.items) |sub| {
            if (std.mem.eql(u8, sub.id_json, id_json)) return true;
        }
        return false;
    }

    pub fn add(self: *State, id_json: []const u8, accepted: []const AcceptedUri) !void {
        if (self.subs.items.len >= max_subscriptions) return error.TooManySubscriptions;
        if (self.hasId(id_json)) return error.DuplicateSubscriptionId;
        if (accepted.len > max_uris_per_subscription) return error.TooManyUris;

        const uris = try self.allocator.alloc(SubUri, accepted.len);
        var filled: usize = 0;
        errdefer {
            for (uris[0..filled]) |u| {
                self.allocator.free(u.uri);
                self.allocator.free(u.endpoint_id);
                if (u.window_id) |w| self.allocator.free(w);
            }
            self.allocator.free(uris);
        }
        for (accepted) |a| {
            const uri = try self.allocator.dupe(u8, a.uri);
            errdefer self.allocator.free(uri);
            const ep_id = try self.allocator.dupe(u8, a.endpoint_id);
            errdefer self.allocator.free(ep_id);
            const window_id: ?[]u8 = if (a.window_id) |w|
                try self.allocator.dupe(u8, w)
            else
                null;
            uris[filled] = .{
                .uri = uri,
                .endpoint_id = ep_id,
                .kind = a.kind,
                .window_id = window_id,
            };
            filled += 1;
        }
        const id_copy = try self.allocator.dupe(u8, id_json);
        errdefer self.allocator.free(id_copy);
        try self.subs.append(self.allocator, .{
            .id_json = id_copy,
            .uris = uris,
        });
    }

    pub fn remove(self: *State, id_json: []const u8) bool {
        for (self.subs.items, 0..) |sub, i| {
            if (!std.mem.eql(u8, sub.id_json, id_json)) continue;
            var removed = self.subs.swapRemove(i);
            self.freeSub(&removed);
            return true;
        }
        return false;
    }

    fn uriMatches(u: SubUri, endpoint_id: []const u8, event: EventKind, window_id: ?[]const u8) bool {
        if (!std.mem.eql(u8, u.endpoint_id, endpoint_id)) return false;
        return switch (event) {
            .windows_changed => switch (u.kind) {
                .windows, .window, .window_screenshot, .window_ui_tree, .ui_tree, .screenshot, .monitor_screenshot => true,
                .features, .clipboard => false,
            },
            .ui_changed => switch (u.kind) {
                .ui_tree, .screenshot, .monitor_screenshot => true,
                .window, .window_screenshot, .window_ui_tree => if (window_id == null or u.window_id == null)
                    true
                else
                    std.mem.eql(u8, u.window_id.?, window_id.?),
                .features, .windows, .clipboard => false,
            },
            .clipboard_changed => u.kind == .clipboard,
            .display_changed => switch (u.kind) {
                .features, .screenshot, .monitor_screenshot, .window_screenshot => true,
                else => false,
            },
            .session_changed => switch (u.kind) {
                .features, .screenshot, .monitor_screenshot, .window_screenshot => true,
                else => false,
            },
        };
    }

    pub fn markEvent(self: *State, endpoint_id: []const u8, event: EventKind, window_id: ?[]const u8, now_ms: u64) bool {
        var changed = false;
        for (self.subs.items) |*sub| {
            var marked = false;
            for (sub.uris) |*u| {
                if (!uriMatches(u.*, endpoint_id, event, window_id)) continue;
                if (!u.dirty) {
                    u.dirty = true;
                    marked = true;
                    changed = true;
                }
            }
            if (marked and sub.due_ms == null)
                sub.due_ms = now_ms + coalesce_interval_ms;
        }
        return changed;
    }

    pub fn markEndpointStale(self: *State, endpoint_id: []const u8, now_ms: u64) bool {
        var changed = false;
        for (self.subs.items) |*sub| {
            var marked = false;
            for (sub.uris) |*u| {
                if (!std.mem.eql(u8, u.endpoint_id, endpoint_id)) continue;
                if (!u.dirty) {
                    u.dirty = true;
                    marked = true;
                    changed = true;
                }
            }
            if (marked and sub.due_ms == null)
                sub.due_ms = now_ms + coalesce_interval_ms;
        }
        return changed;
    }

    pub fn nextDueMs(self: *const State) ?u64 {
        var due: ?u64 = null;
        for (self.subs.items) |sub| {
            const d = sub.due_ms orelse continue;
            if (due == null or d < due.?) due = d;
        }
        return due;
    }

    pub fn hasDirty(self: *const State) bool {
        for (self.subs.items) |sub| {
            if (sub.due_ms != null) return true;
        }
        return false;
    }

    /// Emit all dirty URIs whose coalescing window has elapsed. Returns false
    /// when the emit callback failed; remaining dirty state stays queued.
    pub fn drainDue(
        self: *State,
        now_ms: u64,
        ctx: ?*anyopaque,
        emit: *const fn (?*anyopaque, []const u8, []const u8) bool,
    ) bool {
        for (self.subs.items) |*sub| {
            const due = sub.due_ms orelse continue;
            if (now_ms < due) continue;
            for (sub.uris) |*u| {
                if (!u.dirty) continue;
                if (!emit(ctx, sub.id_json, u.uri)) {
                    sub.due_ms = now_ms + coalesce_interval_ms;
                    // Back off every pending subscription so a full output
                    // queue cannot spin the event loop on already-due items.
                    for (self.subs.items) |*other| {
                        if (other.due_ms) |d| {
                            if (d <= now_ms)
                                other.due_ms = now_ms + coalesce_interval_ms;
                        }
                    }
                    return false;
                }
                u.dirty = false;
            }
            sub.due_ms = null;
        }
        return true;
    }

    pub fn endpointEventMask(self: *const State, endpoint_id: []const u8) u8 {
        var mask: u8 = 0;
        for (self.subs.items) |sub| {
            for (sub.uris) |u| {
                if (std.mem.eql(u8, u.endpoint_id, endpoint_id))
                    mask |= neededEventMask(u.kind);
            }
        }
        return mask;
    }

    pub fn collectIds(self: *const State, allocator: std.mem.Allocator) ![][]u8 {
        var list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (list.items) |id| allocator.free(id);
            list.deinit(allocator);
        }
        for (self.subs.items) |sub| {
            const copy = try allocator.dupe(u8, sub.id_json);
            errdefer allocator.free(copy);
            try list.append(allocator, copy);
        }
        return list.toOwnedSlice(allocator);
    }

    pub fn collectEndpointIds(self: *const State, allocator: std.mem.Allocator) ![][]u8 {
        var list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (list.items) |id| allocator.free(id);
            list.deinit(allocator);
        }
        for (self.subs.items) |sub| {
            for (sub.uris) |u| {
                var found = false;
                for (list.items) |id| {
                    if (std.mem.eql(u8, id, u.endpoint_id)) {
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    const copy = try allocator.dupe(u8, u.endpoint_id);
                    errdefer allocator.free(copy);
                    try list.append(allocator, copy);
                }
            }
        }
        return list.toOwnedSlice(allocator);
    }
};

test "subscription coalesces dirty URIs and enforces the interval" {
    const allocator = std.testing.allocator;
    var state = State.init(allocator);
    defer state.deinit();

    try state.add("1", &.{
        .{ .uri = "desktop://ep/windows", .endpoint_id = "ep", .kind = .windows },
        .{ .uri = "desktop://ep/windows/w-1/ui-tree", .endpoint_id = "ep", .kind = .window_ui_tree, .window_id = "w-1" },
        .{ .uri = "desktop://ep/clipboard", .endpoint_id = "ep", .kind = .clipboard },
    });
    try std.testing.expectEqual(@as(u8, event_windows_changed | event_ui_changed | event_clipboard_changed), state.endpointEventMask("ep"));

    const Collector = struct {
        var calls: usize = 0;
        var last_id_len: usize = 0;
        fn emit(ctx: ?*anyopaque, id: []const u8, uri: []const u8) bool {
            _ = ctx;
            _ = uri;
            calls += 1;
            last_id_len = id.len;
            return true;
        }
    };
    Collector.calls = 0;

    try std.testing.expect(state.markEvent("ep", .windows_changed, null, 1000));
    try std.testing.expect(!state.markEvent("ep", .windows_changed, null, 1010));
    try std.testing.expect(state.markEvent("ep", .clipboard_changed, null, 1020));
    try std.testing.expectEqual(@as(?u64, 1100), state.nextDueMs());
    try std.testing.expect(state.drainDue(1099, null, Collector.emit));
    try std.testing.expectEqual(@as(usize, 0), Collector.calls);
    try std.testing.expect(state.drainDue(1100, null, Collector.emit));
    try std.testing.expectEqual(@as(usize, 3), Collector.calls);
    try std.testing.expectEqual(@as(?u64, null), state.nextDueMs());
    try std.testing.expect(state.drainDue(1200, null, Collector.emit));
    try std.testing.expectEqual(@as(usize, 3), Collector.calls);

    // UI changes match only the subscribed window id, not unrelated ids.
    try std.testing.expect(!state.markEvent("ep", .ui_changed, "w-2", 1300));
    try std.testing.expect(state.markEvent("ep", .ui_changed, "w-1", 1300));
    try std.testing.expectEqual(@as(?u64, 1400), state.nextDueMs());
}

test "subscription emits all endpoints stale and drops removed ids" {
    const allocator = std.testing.allocator;
    var state = State.init(allocator);
    defer state.deinit();

    try state.add("\"s\"", &.{
        .{ .uri = "desktop://a/features", .endpoint_id = "a", .kind = .features },
        .{ .uri = "desktop://b/features", .endpoint_id = "b", .kind = .features },
    });
    const Counter = struct {
        var calls: usize = 0;
        fn emit(ctx: ?*anyopaque, id: []const u8, uri: []const u8) bool {
            _ = ctx;
            _ = id;
            _ = uri;
            calls += 1;
            return calls < 3;
        }
    };
    Counter.calls = 0;
    try std.testing.expect(state.markEndpointStale("a", 0));
    try std.testing.expect(!state.markEndpointStale("a", 0));
    try std.testing.expect(state.drainDue(100, null, Counter.emit));
    try std.testing.expectEqual(@as(usize, 1), Counter.calls);
    try std.testing.expect(state.remove("\"s\""));
    try std.testing.expect(!state.remove("\"s\""));
    try std.testing.expectEqual(@as(u8, 0), state.endpointEventMask("a"));
    try std.testing.expect(!state.markEndpointStale("a", 200));

    const ids = try state.collectEndpointIds(allocator);
    defer {
        for (ids) |id| allocator.free(id);
        allocator.free(ids);
    }
    try std.testing.expectEqual(@as(usize, 0), ids.len);
}

test "subscription gating and URI matching agree for every resource kind" {
    const allocator = std.testing.allocator;
    const kinds = [_]Kind{
        .features, .windows,   .window,     .window_screenshot,  .window_ui_tree,
        .ui_tree,  .clipboard, .screenshot, .monitor_screenshot,
    };
    const events = [_]EventKind{
        .windows_changed, .clipboard_changed, .display_changed,
        .session_changed, .ui_changed,
    };
    for (kinds) |kind| {
        const mask = neededEventMask(kind);
        for (events) |ev| {
            var state = State.init(allocator);
            defer state.deinit();
            const window_id: ?[]const u8 = switch (kind) {
                .window, .window_screenshot, .window_ui_tree => "w-1",
                else => null,
            };
            try state.add("1", &.{.{
                .uri = "desktop://ep/x",
                .endpoint_id = "ep",
                .kind = kind,
                .window_id = window_id,
            }});
            const changed = state.markEvent("ep", ev, window_id, 1000);
            try std.testing.expectEqual((mask & eventMask(ev)) != 0, changed);
        }
    }
}

test "subscription bounds count, URI count and duplicate ids" {
    const allocator = std.testing.allocator;
    var state = State.init(allocator);
    defer state.deinit();
    try state.add("1", &.{});
    try std.testing.expectError(error.DuplicateSubscriptionId, state.add("1", &.{}));
    try std.testing.expect(state.hasId("1"));
    var many: [max_uris_per_subscription + 1]AcceptedUri = undefined;
    for (&many, 0..) |*a, i| {
        a.* = .{
            .uri = "desktop://ep/clipboard",
            .endpoint_id = "ep",
            .kind = .clipboard,
        };
        _ = i;
    }
    try std.testing.expectError(error.TooManyUris, state.add("2", &many));
    var i: usize = 2;
    while (i <= max_subscriptions) : (i += 1) {
        var buf: [32]u8 = undefined;
        const id = std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable;
        try state.add(id, &.{});
    }
    var buf2: [32]u8 = undefined;
    const extra = std.fmt.bufPrint(&buf2, "{d}", .{max_subscriptions + 1}) catch unreachable;
    try std.testing.expectError(error.TooManySubscriptions, state.add(extra, &.{}));

    const ids = try state.collectEndpointIds(allocator);
    defer {
        for (ids) |id| allocator.free(id);
        allocator.free(ids);
    }
    try std.testing.expectEqual(@as(usize, 0), ids.len);
}
