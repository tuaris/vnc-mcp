const std = @import("std");

const JsonValue = std.json.Value;

fn readFixture(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const rel = try std.fmt.allocPrint(allocator, "tests/fixtures/{s}", .{name});
    defer allocator.free(rel);
    return std.fs.cwd().readFileAlloc(allocator, rel, 1024 * 1024) catch |err| {
        const src_dir = std.fs.path.dirname(@src().file) orelse ".";
        const candidate = try std.fs.path.join(allocator, &.{ src_dir, "..", "tests", "fixtures", name });
        defer allocator.free(candidate);
        return std.fs.cwd().readFileAlloc(allocator, candidate, 1024 * 1024) catch return err;
    };
}

fn parseFixture(allocator: std.mem.Allocator, text: []const u8) !JsonValue {
    return std.json.parseFromSliceLeaky(JsonValue, allocator, text, .{
        .ignore_unknown_fields = true,
        .duplicate_field_behavior = .@"error",
    });
}

fn objectField(parent: JsonValue, key: []const u8) !JsonValue {
    if (parent != .object) return error.TestUnexpectedResult;
    const value = parent.object.get(key) orelse return error.TestUnexpectedResult;
    if (value != .object) return error.TestUnexpectedResult;
    return value;
}

fn arrayField(parent: JsonValue, key: []const u8) !JsonValue {
    if (parent != .object) return error.TestUnexpectedResult;
    const value = parent.object.get(key) orelse return error.TestUnexpectedResult;
    if (value != .array) return error.TestUnexpectedResult;
    return value;
}

fn stringField(parent: JsonValue, key: []const u8) ![]const u8 {
    if (parent != .object) return error.TestUnexpectedResult;
    const value = parent.object.get(key) orelse return error.TestUnexpectedResult;
    if (value != .string) return error.TestUnexpectedResult;
    return value.string;
}

fn boolField(parent: JsonValue, key: []const u8) !bool {
    if (parent != .object) return error.TestUnexpectedResult;
    const value = parent.object.get(key) orelse return error.TestUnexpectedResult;
    if (value != .bool) return error.TestUnexpectedResult;
    return value.bool;
}

fn integerField(parent: JsonValue, key: []const u8) !i64 {
    if (parent != .object) return error.TestUnexpectedResult;
    const value = parent.object.get(key) orelse return error.TestUnexpectedResult;
    if (value != .integer) return error.TestUnexpectedResult;
    return value.integer;
}

fn contains(items: []const JsonValue, needle: []const u8) bool {
    for (items) |item| {
        if (item == .string and std.mem.eql(u8, item.string, needle)) return true;
    }
    return false;
}

fn containsPrefix(items: []const JsonValue, prefix: []const u8) bool {
    for (items) |item| {
        if (item == .string and std.mem.startsWith(u8, item.string, prefix)) return true;
    }
    return false;
}

fn isRfc3339Utc(value: []const u8) bool {
    if (value.len != 20) return false;
    const digits = [_]usize{ 0, 1, 2, 3, 5, 6, 8, 9, 11, 12, 14, 15, 17, 18 };
    for (digits) |idx| {
        if (value[idx] < '0' or value[idx] > '9') return false;
    }
    if (value[4] != '-' or value[7] != '-' or value[10] != 'T' or
        value[13] != ':' or value[16] != ':' or value[19] != 'Z') return false;
    const year: u32 = @as(u32, value[0] - '0') * 1000 + @as(u32, value[1] - '0') * 100 +
        @as(u32, value[2] - '0') * 10 + @as(u32, value[3] - '0');
    const month = (value[5] - '0') * 10 + (value[6] - '0');
    const day = (value[8] - '0') * 10 + (value[9] - '0');
    const hour = (value[11] - '0') * 10 + (value[12] - '0');
    const minute = (value[14] - '0') * 10 + (value[15] - '0');
    const second = (value[17] - '0') * 10 + (value[18] - '0');
    if (month < 1 or month > 12 or day < 1 or hour > 23 or minute > 59 or second > 60) return false;
    const leap = (year % 4 == 0 and year % 100 != 0) or year % 400 == 0;
    const max_day: u8 = switch (month) {
        2 => if (leap) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
    return day <= max_day;
}

fn isSessionState(state: []const u8) bool {
    const states = [_][]const u8{
        "active",  "connected", "connect_query", "shadow", "disconnected",
        "idle",    "listen",    "reset",         "down",   "init",
        "unknown",
    };
    for (states) |s| {
        if (std.mem.eql(u8, state, s)) return true;
    }
    return false;
}

fn isIntegrityLevel(level: []const u8) bool {
    const levels = [_][]const u8{
        "untrusted", "low",     "medium", "medium_plus", "high", "system",
        "protected", "unknown",
    };
    for (levels) |s| {
        if (std.mem.eql(u8, level, s)) return true;
    }
    return false;
}

fn isNeutralRole(role: []const u8) bool {
    const roles = [_][]const u8{
        "button",  "checkbox",   "combo_box", "dialog",    "document",
        "group",   "image",      "link",      "list",      "list_item",
        "menu",    "menu_item",  "pane",      "radio",     "scroll_bar",
        "slider",  "spinner",    "tab",       "tab_list",  "table",
        "text",    "text_field", "tree",      "tree_item", "window",
        "unknown",
    };
    for (roles) |r| {
        if (std.mem.eql(u8, role, r)) return true;
    }
    return false;
}

fn isNeutralState(state: []const u8) bool {
    const states = [_][]const u8{
        "enabled",  "focused",   "selected", "checked",   "expanded", "modal",
        "editable", "read_only", "visible",  "offscreen", "busy",
    };
    for (states) |s| {
        if (std.mem.eql(u8, state, s)) return true;
    }
    return false;
}

fn isNeutralAction(action: []const u8) bool {
    const actions = [_][]const u8{
        "invoke", "toggle",           "select", "expand", "collapse", "set_value",
        "focus",  "scroll_into_view", "open",   "close",
    };
    for (actions) |a| {
        if (std.mem.eql(u8, action, a)) return true;
    }
    return false;
}

fn isNeutralHint(hint: []const u8) bool {
    const hints = [_][]const u8{
        "sensitive", "untrusted", "destructive", "requires_confirmation",
    };
    for (hints) |h| {
        if (std.mem.eql(u8, hint, h)) return true;
    }
    return false;
}

fn isProvenanceSource(source: []const u8) bool {
    const sources = [_][]const u8{ "winmcp.uia", "macmcp.ax", "atspi", "kumikokit" };
    for (sources) |s| {
        if (std.mem.eql(u8, source, s)) return true;
    }
    return false;
}

fn validateStringItems(items: []const JsonValue, allowed: ?[]const []const u8) !void {
    for (items) |item| {
        if (item != .string) return error.TestUnexpectedResult;
        if (item.string.len == 0) return error.TestUnexpectedResult;
        if (allowed) |list| {
            var ok = false;
            for (list) |candidate| {
                if (std.mem.eql(u8, item.string, candidate)) {
                    ok = true;
                    break;
                }
            }
            if (!ok) return error.TestUnexpectedResult;
        }
    }
    for (items, 0..) |item, i| {
        for (items[i + 1 ..]) |other| {
            if (std.mem.eql(u8, item.string, other.string)) return error.TestUnexpectedResult;
        }
    }
}

fn validateStringArrayNoDuplicates(value: JsonValue, allowed: ?[]const []const u8) !void {
    if (value != .array) return error.TestUnexpectedResult;
    return validateStringItems(value.array.items, allowed);
}

test "shared ui.v1 fixture matches the neutral schema contract" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try parseFixture(a, try readFixture(a, "ui.v1.json"));

    try std.testing.expectEqualStrings("ui.v1", try stringField(root, "schema"));
    try std.testing.expect((try stringField(root, "endpoint")).len > 0);
    try std.testing.expect((try stringField(root, "window_id")).len > 0);
    const revision = try integerField(root, "revision");
    try std.testing.expect(revision >= 0);
    try std.testing.expectEqualStrings("preorder", try stringField(root, "order"));
    const root_id = try stringField(root, "root_id");
    try std.testing.expect(root_id.len > 0);
    try std.testing.expect(isRfc3339Utc(try stringField(root, "captured_at")));
    if (root.object.get("settled_at")) |settled_at| {
        if (settled_at != .string or !isRfc3339Utc(settled_at.string)) return error.TestUnexpectedResult;
    }
    if (root.object.get("settle_ms")) |settle_ms| {
        if (settle_ms != .integer or settle_ms.integer < 0) return error.TestUnexpectedResult;
    }
    if (root.object.get("hints")) |page_hints| {
        if (page_hints != .array) return error.TestUnexpectedResult;
        try validateStringArrayNoDuplicates(page_hints, null);
        for (page_hints.array.items) |hint| {
            try std.testing.expect(isNeutralHint(hint.string));
        }
    }

    const nodes = (try arrayField(root, "nodes")).array.items;
    try std.testing.expect(nodes.len > 0);
    try std.testing.expectEqualStrings(root_id, try stringField(nodes[0], "id"));
    for (nodes, 0..) |node, i| {
        const id = try stringField(node, "id");
        try std.testing.expect(id.len > 0);
        for (nodes[0..i]) |earlier| {
            const earlier_id = try stringField(earlier, "id");
            try std.testing.expect(!std.mem.eql(u8, earlier_id, id));
        }
        if (node.object.get("parent_id")) |parent| {
            if (parent == .null) {
                try std.testing.expectEqual(@as(usize, 0), i);
            } else if (parent == .string) {
                try std.testing.expect(parent.string.len > 0);
                var found_parent = false;
                for (nodes[0..i]) |earlier| {
                    const earlier_id = try stringField(earlier, "id");
                    if (std.mem.eql(u8, earlier_id, parent.string)) {
                        found_parent = true;
                        break;
                    }
                }
                try std.testing.expect(found_parent);
            } else {
                return error.TestUnexpectedResult;
            }
        } else {
            return error.TestUnexpectedResult;
        }
        const role = try stringField(node, "role");
        try std.testing.expect(isNeutralRole(role));
        _ = try stringField(node, "name");
        if (node.object.get("description")) |d| {
            if (d != .string) return error.TestUnexpectedResult;
        }
        if (node.object.get("value")) |v| {
            if (v != .string) {
                if (v != .object) return error.TestUnexpectedResult;
                _ = try stringField(v, "type");
            }
        }
        if (node.object.get("text_selection")) |ts| {
            if (ts != .object and ts != .string and ts != .null) return error.TestUnexpectedResult;
            if (ts == .object) {
                if (ts.object.get("start")) |start| {
                    if (start != .integer or start.integer < 0) return error.TestUnexpectedResult;
                }
                if (ts.object.get("end")) |end| {
                    if (end != .integer or end.integer < 0) return error.TestUnexpectedResult;
                }
                if (ts.object.get("text")) |text| {
                    if (text != .string) return error.TestUnexpectedResult;
                }
            }
        }
        const bounds = try objectField(node, "bounds");
        _ = try integerField(bounds, "x");
        _ = try integerField(bounds, "y");
        const w = try integerField(bounds, "w");
        const h = try integerField(bounds, "h");
        try std.testing.expect(w >= 0 and h >= 0);
        try std.testing.expectEqualStrings("framebuffer", try stringField(bounds, "coordinate_space"));

        try validateStringArrayNoDuplicates(try arrayField(node, "states"), null);
        for ((try arrayField(node, "states")).array.items) |state| {
            try std.testing.expect(isNeutralState(state.string));
        }
        try validateStringArrayNoDuplicates(try arrayField(node, "hints"), null);
        for ((try arrayField(node, "hints")).array.items) |hint| {
            try std.testing.expect(isNeutralHint(hint.string));
        }
        for ((try arrayField(node, "actions")).array.items) |action| {
            if (action != .object) return error.TestUnexpectedResult;
            try std.testing.expect(isNeutralAction(try stringField(action, "id")));
            if (action.object.get("tool")) |tool| {
                if (tool != .null and tool != .string) return error.TestUnexpectedResult;
            } else {
                return error.TestUnexpectedResult;
            }
            try std.testing.expect((try stringField(action, "capability")).len > 0);
            try validateStringArrayNoDuplicates(try arrayField(action, "hints"), null);
            for ((try arrayField(action, "hints")).array.items) |hint| {
                try std.testing.expect(isNeutralHint(hint.string));
            }
        }
        if (node.object.get("provenance")) |prov| {
            if (prov != .object) return error.TestUnexpectedResult;
        }
    }

    const page = try objectField(root, "page");
    if (page.object.get("cursor")) |cursor| {
        if (cursor != .null and cursor != .string) return error.TestUnexpectedResult;
    } else {
        return error.TestUnexpectedResult;
    }
    const next_cursor = page.object.get("next_cursor") orelse return error.TestUnexpectedResult;
    const truncated = try boolField(page, "truncated");
    if (truncated) {
        try std.testing.expect(next_cursor == .string and next_cursor.string.len > 0);
    } else {
        try std.testing.expect(next_cursor == .null);
    }
    const limit = try integerField(page, "limit");
    const depth = try integerField(page, "depth");
    try std.testing.expect(limit >= 1 and limit <= 2048);
    try std.testing.expect(depth >= 0 and depth <= 16);
    try std.testing.expect(nodes.len <= @as(usize, @intCast(limit)));

    const provenance = try objectField(root, "provenance");
    try std.testing.expect(isProvenanceSource(try stringField(provenance, "source")));
    try std.testing.expect((try stringField(provenance, "source_version")).len > 0);
    try std.testing.expect((try stringField(provenance, "agent_version")).len > 0);
}

const canonical_event_names = [_][]const u8{
    "windows_changed", "clipboard_changed", "display_changed",
    "session_changed", "ui_changed",
};

fn validateFeaturesFixture(
    allocator: std.mem.Allocator,
    text: []const u8,
    legacy_expected: bool,
) !void {
    const root = try parseFixture(allocator, text);
    try std.testing.expectEqualStrings("desktop.features.v1", try stringField(root, "schema"));
    try std.testing.expect(isRfc3339Utc(try stringField(root, "captured_at")));
    _ = try boolField(root, "stale_generation");

    const endpoint = try objectField(root, "endpoint");
    try std.testing.expect((try stringField(endpoint, "id")).len > 0);
    const protocols = try objectField(endpoint, "protocols");
    _ = try boolField(protocols, "vnc");
    _ = try boolField(protocols, "winmcp");

    const transport = try objectField(root, "transport");
    _ = try boolField(transport, "vnc");
    _ = try boolField(transport, "winmcp");
    const protocol = try integerField(transport, "protocol");
    try std.testing.expect(protocol == 1 or protocol == 2);
    const features_val = transport.object.get("features") orelse return error.TestUnexpectedResult;
    try validateStringArrayNoDuplicates(features_val, null);
    const features = features_val.array.items;
    if (legacy_expected) {
        try std.testing.expectEqual(@as(usize, 0), features.len);
    }
    _ = try boolField(transport, "auth_enabled");
    if (transport.object.get("bind")) |bind| {
        if (bind != .string or bind.string.len == 0) return error.TestUnexpectedResult;
    }
    if (transport.object.get("port")) |port| {
        if (port != .integer or port.integer < 1 or port.integer > 65535) return error.TestUnexpectedResult;
    }
    if (transport.object.get("auth_mode")) |mode| {
        if (mode != .string or mode.string.len == 0) return error.TestUnexpectedResult;
    }
    if (transport.object.get("auth_modes")) |modes| {
        try validateStringArrayNoDuplicates(modes, null);
    }

    const agent = try objectField(root, "agent");
    try std.testing.expect((try stringField(agent, "version")).len > 0);
    const legacy = try boolField(agent, "legacy");
    try std.testing.expectEqual(legacy_expected, legacy);
    if (agent.object.get("pid")) |pid| {
        if (pid != .integer or pid.integer <= 0) return error.TestUnexpectedResult;
    }
    if (agent.object.get("image_path")) |path| {
        if (path != .string or path.string.len == 0) return error.TestUnexpectedResult;
    }
    if (legacy) {
        try std.testing.expectEqual(@as(i64, 1), protocol);
        try std.testing.expect(root.object.get("session") == null);
        try std.testing.expect(root.object.get("integrity") == null);
        try std.testing.expect(root.object.get("monitors") == null);
    } else {
        try std.testing.expectEqual(@as(i64, 2), protocol);
        const session = try objectField(root, "session");
        const session_id = try integerField(session, "id");
        try std.testing.expect(session_id >= -1);
        try std.testing.expect(isSessionState(try stringField(session, "state")));
        const locked = try stringField(session, "locked");
        try std.testing.expect(std.mem.eql(u8, locked, "locked") or
            std.mem.eql(u8, locked, "unlocked") or
            std.mem.eql(u8, locked, "unknown"));
        _ = try boolField(session, "interactive");
        try std.testing.expect(isIntegrityLevel(try stringField(root, "integrity")));
        const monitors = try objectField(root, "monitors");
        const list = (try arrayField(monitors, "list")).array.items;
        try std.testing.expect(list.len <= 16);
        var primary_count: usize = 0;
        for (list) |monitor| {
            _ = try integerField(monitor, "x");
            _ = try integerField(monitor, "y");
            const mw = try integerField(monitor, "w");
            const mh = try integerField(monitor, "h");
            if (mw <= 0 or mh <= 0) return error.TestUnexpectedResult;
            if (try boolField(monitor, "primary")) primary_count += 1;
        }
        try std.testing.expect(primary_count <= 1);
        _ = try boolField(monitors, "complete");
        const dpi = try integerField(monitors, "dpi");
        try std.testing.expect(dpi > 0 and dpi <= 10000);
        _ = try boolField(monitors, "dpi_known");
    }

    try validateStringArrayNoDuplicates(try arrayField(root, "native"), null);
    const commands = (try arrayField(root, "commands")).array.items;
    try validateStringItems(commands, null);

    const families = try objectField(root, "command_families");
    const seen = try allocator.alloc(bool, commands.len);
    defer allocator.free(seen);
    @memset(seen, false);
    var family_it = families.object.iterator();
    while (family_it.next()) |entry| {
        if (entry.value_ptr.* != .array) return error.TestUnexpectedResult;
        const family_cmds = entry.value_ptr.array.items;
        for (family_cmds) |cmd| {
            if (cmd != .string) return error.TestUnexpectedResult;
            var found = false;
            for (commands, 0..) |listed, idx| {
                if (listed == .string and std.mem.eql(u8, listed.string, cmd.string)) {
                    try std.testing.expect(!seen[idx]);
                    seen[idx] = true;
                    found = true;
                    break;
                }
            }
            try std.testing.expect(found);
        }
    }
    if (!legacy) {
        for (seen) |assigned| try std.testing.expect(assigned);
    }

    const resources = try objectField(root, "resources");
    const schemas = (try arrayField(resources, "schemas")).array.items;
    try validateStringItems(schemas, null);
    try std.testing.expect(contains(schemas, "ui.v1"));
    try std.testing.expect(contains(schemas, "desktop.browser.v1"));
    const stable_ids = try boolField(resources, "stable_window_ids");
    const ui_snapshot = try boolField(resources, "ui_snapshot");
    const window_capture = try boolField(resources, "window_capture");
    const browser = try objectField(resources, "browser");
    const marionette = try boolField(browser, "marionette");
    const devtools = try boolField(browser, "devtools");
    const subscriptions = try boolField(resources, "subscriptions");
    const events = (try arrayField(resources, "subscription_events")).array.items;

    try std.testing.expectEqual(contains(features, "window_identity_v1"), stable_ids);
    try std.testing.expectEqual(contains(features, "ui_snapshot_v1"), ui_snapshot);
    try std.testing.expectEqual(contains(features, "window_capture"), window_capture);
    try std.testing.expectEqual(containsPrefix(commands, "browser_"), marionette);
    try std.testing.expectEqual(containsPrefix(commands, "rdp_"), devtools);
    try std.testing.expectEqual(contains(features, "notifications"), subscriptions);
    if (legacy_expected) {
        try std.testing.expect(!stable_ids and !ui_snapshot and !window_capture);
        try std.testing.expect(!marionette and !devtools and !subscriptions);
    }
    if (subscriptions) {
        try std.testing.expectEqual(canonical_event_names.len, events.len);
        try validateStringItems(events, canonical_event_names[0..]);
        for (canonical_event_names, 0..) |name, i| {
            try std.testing.expectEqualStrings(name, events[i].string);
        }
    } else {
        try std.testing.expectEqual(@as(usize, 0), events.len);
    }

    const limits = try objectField(root, "limits");
    try std.testing.expectEqual(@as(i64, 256), try integerField(limits, "page_default"));
    try std.testing.expectEqual(@as(i64, 2048), try integerField(limits, "page_max"));
    try std.testing.expectEqual(@as(i64, 4), try integerField(limits, "depth_default"));
    try std.testing.expectEqual(@as(i64, 16), try integerField(limits, "depth_max"));
    try std.testing.expectEqual(@as(i64, 10000), try integerField(limits, "read_deadline_ms"));
    try std.testing.expectEqual(@as(i64, 100), try integerField(limits, "notification_coalesce_ms"));
    try std.testing.expectEqual(@as(i64, 64), try integerField(limits, "coalesce_queue_max"));
}

test "shared desktop.features.v1 fixtures match the schema contract" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try validateFeaturesFixture(a, try readFixture(a, "desktop.features.v1.json"), false);
    try validateFeaturesFixture(a, try readFixture(a, "desktop.features.v1.legacy.json"), true);
}
