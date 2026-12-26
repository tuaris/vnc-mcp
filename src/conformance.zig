const std = @import("std");

const JsonValue = std.json.Value;

fn readFixture(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const path = try std.fmt.allocPrint(allocator, "tests/fixtures/{s}", .{name});
    defer allocator.free(path);
    return std.fs.cwd().readFileAlloc(allocator, path, 1024 * 1024);
}

fn parseFixture(allocator: std.mem.Allocator, text: []const u8) !JsonValue {
    return std.json.parseFromSliceLeaky(JsonValue, allocator, text, .{
        .ignore_unknown_fields = true,
        .duplicate_field_behavior = .@"error",
    });
}

fn objectField(allocator: std.mem.Allocator, parent: JsonValue, key: []const u8) !JsonValue {
    _ = allocator;
    if (parent != .object) return error.TestUnexpectedResult;
    const value = parent.object.get(key) orelse return error.TestUnexpectedResult;
    if (value != .object) return error.TestUnexpectedResult;
    return value;
}

fn arrayField(allocator: std.mem.Allocator, parent: JsonValue, key: []const u8) !JsonValue {
    _ = allocator;
    if (parent != .object) return error.TestUnexpectedResult;
    const value = parent.object.get(key) orelse return error.TestUnexpectedResult;
    if (value != .array) return error.TestUnexpectedResult;
    return value;
}

fn stringField(allocator: std.mem.Allocator, parent: JsonValue, key: []const u8) ![]const u8 {
    _ = allocator;
    if (parent != .object) return error.TestUnexpectedResult;
    const value = parent.object.get(key) orelse return error.TestUnexpectedResult;
    if (value != .string) return error.TestUnexpectedResult;
    return value.string;
}

fn boolField(allocator: std.mem.Allocator, parent: JsonValue, key: []const u8) !bool {
    _ = allocator;
    if (parent != .object) return error.TestUnexpectedResult;
    const value = parent.object.get(key) orelse return error.TestUnexpectedResult;
    if (value != .bool) return error.TestUnexpectedResult;
    return value.bool;
}

fn integerField(allocator: std.mem.Allocator, parent: JsonValue, key: []const u8) !i64 {
    _ = allocator;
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

    try std.testing.expectEqualStrings("ui.v1", try stringField(a, root, "schema"));
    _ = try stringField(a, root, "endpoint");
    _ = try stringField(a, root, "window_id");
    const revision = try integerField(a, root, "revision");
    try std.testing.expect(revision >= 0);
    try std.testing.expectEqualStrings("preorder", try stringField(a, root, "order"));
    const root_id = try stringField(a, root, "root_id");
    try std.testing.expect(root_id.len > 0);
    _ = try stringField(a, root, "captured_at");

    const nodes = (try arrayField(a, root, "nodes")).array.items;
    try std.testing.expect(nodes.len > 0);
    try std.testing.expectEqualStrings(root_id, try stringField(a, nodes[0], "id"));
    for (nodes, 0..) |node, i| {
        const id = try stringField(a, node, "id");
        try std.testing.expect(id.len > 0);
        if (node.object.get("parent_id")) |parent| {
            if (parent == .null) {
                try std.testing.expectEqual(@as(usize, 0), i);
            } else if (parent == .string) {
                try std.testing.expect(parent.string.len > 0);
                var found_parent = false;
                for (nodes[0..i]) |earlier| {
                    const earlier_id = try stringField(a, earlier, "id");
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
        const role = try stringField(a, node, "role");
        try std.testing.expect(isNeutralRole(role));
        _ = try stringField(a, node, "name");
        if (node.object.get("description")) |d| {
            if (d != .string) return error.TestUnexpectedResult;
        }
        if (node.object.get("value")) |v| {
            if (v != .string) {
                if (v != .object) return error.TestUnexpectedResult;
                _ = try stringField(a, v, "type");
            }
        }
        const bounds = try objectField(a, node, "bounds");
        _ = try integerField(a, bounds, "x");
        _ = try integerField(a, bounds, "y");
        const w = try integerField(a, bounds, "w");
        const h = try integerField(a, bounds, "h");
        try std.testing.expect(w >= 0 and h >= 0);
        try std.testing.expectEqualStrings("framebuffer", try stringField(a, bounds, "coordinate_space"));

        try validateStringArrayNoDuplicates(try arrayField(a, node, "states"), null);
        for ((try arrayField(a, node, "states")).array.items) |state| {
            try std.testing.expect(isNeutralState(state.string));
        }
        try validateStringArrayNoDuplicates(try arrayField(a, node, "hints"), null);
        for ((try arrayField(a, node, "hints")).array.items) |hint| {
            try std.testing.expect(isNeutralHint(hint.string));
        }
        for ((try arrayField(a, node, "actions")).array.items) |action| {
            if (action != .object) return error.TestUnexpectedResult;
            try std.testing.expect(isNeutralAction(try stringField(a, action, "id")));
            if (action.object.get("tool")) |tool| {
                if (tool != .null and tool != .string) return error.TestUnexpectedResult;
            } else {
                return error.TestUnexpectedResult;
            }
            _ = try stringField(a, action, "capability");
            try validateStringArrayNoDuplicates(try arrayField(a, action, "hints"), null);
        }
        if (node.object.get("provenance")) |prov| {
            if (prov != .object) return error.TestUnexpectedResult;
        }
    }

    const page = try objectField(a, root, "page");
    if (page.object.get("cursor")) |cursor| {
        if (cursor != .null and cursor != .string) return error.TestUnexpectedResult;
    } else {
        return error.TestUnexpectedResult;
    }
    const next_cursor = page.object.get("next_cursor") orelse return error.TestUnexpectedResult;
    const truncated = try boolField(a, page, "truncated");
    if (truncated) {
        try std.testing.expect(next_cursor == .string);
    } else {
        try std.testing.expect(next_cursor == .null);
    }
    const limit = try integerField(a, page, "limit");
    const depth = try integerField(a, page, "depth");
    try std.testing.expect(limit >= 1 and limit <= 2048);
    try std.testing.expect(depth >= 0 and depth <= 16);
    try std.testing.expect(nodes.len <= @as(usize, @intCast(limit)));

    const provenance = try objectField(a, root, "provenance");
    try std.testing.expect(isProvenanceSource(try stringField(a, provenance, "source")));
    _ = try stringField(a, provenance, "source_version");
    _ = try stringField(a, provenance, "agent_version");
}

fn validateFeaturesFixture(
    allocator: std.mem.Allocator,
    text: []const u8,
    legacy_expected: bool,
) !void {
    const root = try parseFixture(allocator, text);
    try std.testing.expectEqualStrings("desktop.features.v1", try stringField(allocator, root, "schema"));
    const captured_at = try stringField(allocator, root, "captured_at");
    try std.testing.expect(std.mem.indexOfScalar(u8, captured_at, 'T') != null);
    try std.testing.expect(std.mem.endsWith(u8, captured_at, "Z"));
    _ = try boolField(allocator, root, "stale_generation");

    const endpoint = try objectField(allocator, root, "endpoint");
    try std.testing.expect((try stringField(allocator, endpoint, "id")).len > 0);
    const protocols = try objectField(allocator, endpoint, "protocols");
    _ = try boolField(allocator, protocols, "vnc");
    _ = try boolField(allocator, protocols, "winmcp");

    const transport = try objectField(allocator, root, "transport");
    _ = try boolField(allocator, transport, "vnc");
    _ = try boolField(allocator, transport, "winmcp");
    const protocol = try integerField(allocator, transport, "protocol");
    try std.testing.expect(protocol == 1 or protocol == 2);
    if (protocol == 2) {
        try validateStringArrayNoDuplicates(try arrayField(allocator, transport, "features"), null);
    } else {
        try std.testing.expect(transport.object.get("features") == null);
    }
    _ = try boolField(allocator, transport, "auth_enabled");

    const agent = try objectField(allocator, root, "agent");
    _ = try stringField(allocator, agent, "version");
    const legacy = try boolField(allocator, agent, "legacy");
    try std.testing.expectEqual(legacy_expected, legacy);
    if (legacy) {
        try std.testing.expectEqual(@as(i64, 1), protocol);
        try std.testing.expect(root.object.get("session") == null);
        try std.testing.expect(root.object.get("integrity") == null);
        try std.testing.expect(root.object.get("monitors") == null);
    }

    try validateStringArrayNoDuplicates(try arrayField(allocator, root, "native"), null);
    const commands = (try arrayField(allocator, root, "commands")).array.items;
    try validateStringItems(commands, null);

    if (!legacy) {
        const session = try objectField(allocator, root, "session");
        const locked = try stringField(allocator, session, "locked");
        try std.testing.expect(std.mem.eql(u8, locked, "locked") or
            std.mem.eql(u8, locked, "unlocked") or
            std.mem.eql(u8, locked, "unknown"));
        _ = try boolField(allocator, session, "interactive");
        _ = try stringField(allocator, root, "integrity");
        const monitors = try objectField(allocator, root, "monitors");
        const list = (try arrayField(allocator, monitors, "list")).array.items;
        try std.testing.expect(list.len <= 16);
        for (list) |monitor| {
            _ = try integerField(allocator, monitor, "x");
            _ = try integerField(allocator, monitor, "y");
            _ = try integerField(allocator, monitor, "w");
            _ = try integerField(allocator, monitor, "h");
            _ = try boolField(allocator, monitor, "primary");
        }
        _ = try boolField(allocator, monitors, "complete");
        _ = try integerField(allocator, monitors, "dpi");
        _ = try boolField(allocator, monitors, "dpi_known");
    }

    const families = try objectField(allocator, root, "command_families");
    var family_it = families.object.iterator();
    var seen_commands: usize = 0;
    while (family_it.next()) |entry| {
        if (entry.value_ptr.* != .array) return error.TestUnexpectedResult;
        const family_cmds = entry.value_ptr.array.items;
        for (family_cmds) |cmd| {
            if (cmd != .string) return error.TestUnexpectedResult;
            try std.testing.expect(contains(commands, cmd.string));
            seen_commands += 1;
        }
    }
    if (!legacy) try std.testing.expectEqual(commands.len, seen_commands);

    const resources = try objectField(allocator, root, "resources");
    const schemas = (try arrayField(allocator, resources, "schemas")).array.items;
    try std.testing.expect(contains(schemas, "ui.v1"));
    try std.testing.expect(contains(schemas, "desktop.browser.v1"));
    const stable_ids = try boolField(allocator, resources, "stable_window_ids");
    const ui_snapshot = try boolField(allocator, resources, "ui_snapshot");
    const window_capture = try boolField(allocator, resources, "window_capture");
    const browser = try objectField(allocator, resources, "browser");
    _ = try boolField(allocator, browser, "marionette");
    _ = try boolField(allocator, browser, "devtools");
    const subscriptions = try boolField(allocator, resources, "subscriptions");
    const events = (try arrayField(allocator, resources, "subscription_events")).array.items;
    try std.testing.expectEqual(legacy_expected, !stable_ids);
    try std.testing.expectEqual(legacy_expected, !ui_snapshot);
    try std.testing.expectEqual(legacy_expected, !window_capture);
    try std.testing.expectEqual(legacy_expected, !subscriptions);
    if (legacy) {
        try std.testing.expectEqual(@as(usize, 0), events.len);
    } else {
        const expected_events = [_][]const u8{
            "windows_changed", "clipboard_changed", "display_changed",
            "session_changed", "ui_changed",
        };
        try std.testing.expectEqual(expected_events.len, events.len);
        for (expected_events, 0..) |name, i| {
            if (events[i] != .string) return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(name, events[i].string);
        }
    }

    const limits = try objectField(allocator, root, "limits");
    try std.testing.expectEqual(@as(i64, 256), try integerField(allocator, limits, "page_default"));
    try std.testing.expectEqual(@as(i64, 2048), try integerField(allocator, limits, "page_max"));
    try std.testing.expectEqual(@as(i64, 4), try integerField(allocator, limits, "depth_default"));
    try std.testing.expectEqual(@as(i64, 16), try integerField(allocator, limits, "depth_max"));
    try std.testing.expectEqual(@as(i64, 10000), try integerField(allocator, limits, "read_deadline_ms"));
    try std.testing.expectEqual(@as(i64, 100), try integerField(allocator, limits, "notification_coalesce_ms"));
    try std.testing.expectEqual(@as(i64, 64), try integerField(allocator, limits, "coalesce_queue_max"));
}

test "shared desktop.features.v1 fixtures match the schema contract" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try validateFeaturesFixture(a, try readFixture(a, "desktop.features.v1.json"), false);
    try validateFeaturesFixture(a, try readFixture(a, "desktop.features.v1.legacy.json"), true);
}
