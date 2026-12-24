const std = @import("std");

const JsonValue = std.json.Value;

/// Capability protocol requested by the server. Agents clamp to their maximum.
pub const requested_protocol: i64 = 2;

/// Upper bound on a capabilities reply accepted for validation.
pub const max_response_bytes: usize = 256 * 1024;

const max_string_items: usize = 256;
const max_native_items: usize = 64;
const max_feature_items: usize = 64;
const max_auth_modes: usize = 16;
const max_monitors: usize = 64;
const max_families: usize = 64;
const max_monitor_dimension: i64 = 1_000_000;
const max_dpi: i64 = 10_000;

pub const Capabilities = struct {
    protocol: i64,
    protocol_min: i64,
    version: []const u8,
    auth_mode: ?[]const u8 = null,
    auth_modes: []const JsonValue = &.{},
    has_native: bool = false,
    native_caps: []const JsonValue = &.{},
    has_commands: bool = false,
    commands: []const JsonValue = &.{},
    features: []const JsonValue = &.{},
    session_id: ?i64 = null,
    session_state: ?[]const u8 = null,
    session_interactive: ?bool = null,
    session_locked: ?[]const u8 = null,
    integrity: ?[]const u8 = null,
    monitors: []const JsonValue = &.{},
    monitors_complete: bool = false,
    dpi: ?i64 = null,
    dpi_known: bool = false,
    command_families_present: bool = false,

    pub fn supportsCommand(self: *const Capabilities, command: []const u8) ?bool {
        if (!self.has_commands) return null;
        for (self.commands) |item| {
            if (std.mem.eql(u8, item.string, command)) return true;
        }
        return false;
    }

    pub fn supportsNative(self: *const Capabilities, name: []const u8) ?bool {
        if (!self.has_native) return null;
        for (self.native_caps) |item| {
            if (std.mem.eql(u8, item.string, name)) return true;
        }
        return false;
    }

    pub fn supportsFeature(self: *const Capabilities, name: []const u8) ?bool {
        if (self.protocol < 2) return null;
        for (self.features) |item| {
            if (std.mem.eql(u8, item.string, name)) return true;
        }
        return false;
    }
};

pub const ParsedCapabilities = struct {
    parsed: std.json.Parsed(JsonValue),
    info: Capabilities,
};

pub const ParseOutcome = union(enum) {
    ok: ParsedCapabilities,
    /// The agent explicitly reported that it does not implement the
    /// capabilities command (legacy agent): no gating, no re-probe.
    unsupported,
    /// Malformed or rejected reply: callers must not trust or cache it.
    invalid,
};

/// Validate a capabilities response value with the same raw-size bound used
/// by parseResponse. Used by callers that already parsed the reply envelope.
pub fn validateBoundedRoot(value: JsonValue, raw_len: usize) ?Capabilities {
    if (raw_len > max_response_bytes) return null;
    return validateRoot(value);
}

pub fn parseResponse(
    allocator: std.mem.Allocator,
    response: []const u8,
) error{OutOfMemory}!ParseOutcome {
    if (response.len > max_response_bytes) return .invalid;
    var parsed = std.json.parseFromSlice(JsonValue, allocator, response, .{
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .invalid,
    };

    if (parsed.value != .object) {
        parsed.deinit();
        return .invalid;
    }
    const root = parsed.value.object;
    const status = fieldString(root, "status") orelse {
        parsed.deinit();
        return .invalid;
    };
    if (std.mem.eql(u8, status, "error")) {
        const message = fieldString(root, "message");
        const unsupported = message != null and
            std.mem.eql(u8, message.?, "Unknown command: capabilities");
        parsed.deinit();
        return if (unsupported) .unsupported else .invalid;
    }
    if (!std.mem.eql(u8, status, "ok")) {
        parsed.deinit();
        return .invalid;
    }
    const info = validateRoot(parsed.value) orelse {
        parsed.deinit();
        return .invalid;
    };
    return .{ .ok = .{ .parsed = parsed, .info = info } };
}

/// Validate a complete capabilities response value. Returns null unless shape,
/// types, limits, auth consistency and v2 command-family coverage all hold.
pub fn validateRoot(value: JsonValue) ?Capabilities {
    if (value != .object) return null;
    const root = value.object;
    const status = fieldString(root, "status") orelse return null;
    if (!std.mem.eql(u8, status, "ok")) return null;
    const data_val = root.get("data") orelse return null;
    if (data_val != .object) return null;
    const data = data_val.object;

    const version = fieldString(data, "version") orelse return null;
    if (version.len == 0 or version.len > 128) return null;
    const protocol = fieldInt(data, "protocol") orelse return null;
    if (protocol < 1 or protocol > requested_protocol) return null;

    if (protocol == 1) return validateLegacy(data, version);
    return validateV2(data, version);
}

fn validateLegacy(data: std.json.ObjectMap, version: []const u8) ?Capabilities {
    if (!validateBaseFields(data, false)) return null;

    var caps = Capabilities{
        .protocol = 1,
        .protocol_min = 1,
        .version = version,
    };
    if (data.get("native")) |native_val| {
        caps.native_caps = validateStringList(native_val, true, max_native_items) orelse return null;
        caps.has_native = true;
    }
    if (data.get("commands")) |commands_val| {
        caps.commands = validateStringList(commands_val, false, max_string_items) orelse return null;
        caps.has_commands = true;
    }
    return caps;
}

fn validateV2(data: std.json.ObjectMap, version: []const u8) ?Capabilities {
    if (!validateBaseFields(data, true)) return null;
    const auth_enabled = fieldBool(data, "auth_enabled") orelse return null;

    var caps = Capabilities{
        .protocol = 2,
        .protocol_min = 0,
        .version = version,
    };
    const protocol_min = fieldInt(data, "protocol_min") orelse return null;
    if (protocol_min < 1 or protocol_min > caps.protocol) return null;
    caps.protocol_min = protocol_min;

    const auth_mode = fieldString(data, "auth_mode") orelse return null;
    if (!validAuthMode(auth_mode)) return null;
    const auth_modes_val = data.get("auth_modes") orelse return null;
    const auth_modes = validateStringList(auth_modes_val, false, max_auth_modes) orelse return null;
    var active_mode_listed = false;
    for (auth_modes) |mode_val| {
        if (!validAuthMode(mode_val.string)) return null;
        if (std.mem.eql(u8, mode_val.string, auth_mode)) active_mode_listed = true;
    }
    if (!active_mode_listed) return null;
    // auth_enabled and auth_mode describe the same state.
    if ((std.mem.eql(u8, auth_mode, "none")) != !auth_enabled) return null;
    caps.auth_mode = auth_mode;
    caps.auth_modes = auth_modes;

    const features_val = data.get("features") orelse return null;
    caps.features = validateStringList(features_val, true, max_feature_items) orelse return null;

    const native_val = data.get("native") orelse return null;
    caps.native_caps = validateStringList(native_val, true, max_native_items) orelse return null;
    caps.has_native = true;
    const commands_val = data.get("commands") orelse return null;
    caps.commands = validateStringList(commands_val, false, max_string_items) orelse return null;
    caps.has_commands = true;

    const session_val = data.get("session") orelse return null;
    if (session_val != .object) return null;
    const session = session_val.object;
    const session_id = fieldInt(session, "id") orelse return null;
    if (session_id < -1) return null;
    const session_state = fieldString(session, "state") orelse return null;
    if (!validSessionState(session_state)) return null;
    const interactive = fieldBool(session, "interactive") orelse return null;
    const locked = fieldString(session, "locked") orelse return null;
    if (!validLockState(locked)) return null;
    caps.session_id = session_id;
    caps.session_state = session_state;
    caps.session_interactive = interactive;
    caps.session_locked = locked;

    const integrity = fieldString(data, "integrity") orelse return null;
    if (!validIntegrity(integrity)) return null;
    caps.integrity = integrity;

    const monitors_val = data.get("monitors") orelse return null;
    const monitors = validateMonitors(monitors_val) orelse return null;
    caps.monitors = monitors;
    caps.monitors_complete = fieldBool(data, "monitors_complete") orelse return null;
    const dpi = fieldInt(data, "dpi") orelse return null;
    if (dpi <= 0 or dpi > max_dpi) return null;
    caps.dpi = dpi;
    caps.dpi_known = fieldBool(data, "dpi_known") orelse return null;

    const families_val = data.get("command_families") orelse return null;
    if (!validateCommandFamilies(families_val, caps.commands)) return null;
    caps.command_families_present = true;
    return caps;
}

fn validateBaseFields(data: std.json.ObjectMap, required: bool) bool {
    if (data.get("port")) |v| {
        if (v != .integer or v.integer < 0 or v.integer > 65535) return false;
    } else if (required) return false;
    if (data.get("bind")) |v| {
        if (v != .string) return false;
    } else if (required) return false;
    if (data.get("auth_enabled")) |v| {
        if (v != .bool) return false;
    } else if (required) return false;
    if (data.get("pid")) |v| {
        if (v != .integer or v.integer < 0) return false;
    } else if (required) return false;
    if (data.get("image_path")) |v| {
        if (v != .string) return false;
    } else if (required) return false;
    return true;
}

fn validateMonitors(value: JsonValue) ?[]const JsonValue {
    if (value != .array) return null;
    const items = value.array.items;
    if (items.len > max_monitors) return null;
    for (items) |mon_val| {
        if (mon_val != .object) return null;
        const mon = mon_val.object;
        if (fieldInt(mon, "x") == null or fieldInt(mon, "y") == null) return null;
        const w = fieldInt(mon, "w") orelse return null;
        const h = fieldInt(mon, "h") orelse return null;
        if (w <= 0 or h <= 0) return null;
        if (w > max_monitor_dimension or h > max_monitor_dimension) return null;
        if (fieldBool(mon, "primary") == null) return null;
    }
    return items;
}

fn validateCommandFamilies(value: JsonValue, commands: []const JsonValue) bool {
    if (value != .object) return false;
    const families = value.object;
    if (families.count() > max_families) return false;
    var seen = [_]bool{false} ** max_string_items;
    var total: usize = 0;
    var it = families.iterator();
    while (it.next()) |entry| {
        const family_name = entry.key_ptr.*;
        if (family_name.len == 0 or family_name.len > 64) return false;
        const members_val = entry.value_ptr.*;
        const members = validateStringList(members_val, false, max_string_items) orelse return false;
        for (members) |member| {
            const index = indexOfString(commands, member.string) orelse return false;
            if (seen[index]) return false;
            seen[index] = true;
            total += 1;
        }
    }
    return total == commands.len;
}

fn validateStringList(value: JsonValue, allow_empty: bool, max_items: usize) ?[]const JsonValue {
    if (value != .array) return null;
    const items = value.array.items;
    if (items.len > max_items) return null;
    if (!allow_empty and items.len == 0) return null;
    for (items, 0..) |item, i| {
        if (item != .string or item.string.len == 0) return null;
        for (items[0..i]) |previous| {
            if (std.mem.eql(u8, previous.string, item.string)) return null;
        }
    }
    return items;
}

fn indexOfString(items: []const JsonValue, needle: []const u8) ?usize {
    for (items, 0..) |item, i| {
        if (std.mem.eql(u8, item.string, needle)) return i;
    }
    return null;
}

fn validAuthMode(mode: []const u8) bool {
    return std.mem.eql(u8, mode, "none") or std.mem.eql(u8, mode, "vnc-des");
}

fn validIntegrity(level: []const u8) bool {
    const allowed = [_][]const u8{
        "untrusted", "low",    "medium",    "medium_plus",
        "high",      "system", "protected", "unknown",
    };
    for (allowed) |item| {
        if (std.mem.eql(u8, level, item)) return true;
    }
    return false;
}

fn validSessionState(state: []const u8) bool {
    const allowed = [_][]const u8{
        "active",       "connected", "connect_query", "shadow",
        "disconnected", "idle",      "listen",        "reset",
        "down",         "init",      "unknown",
    };
    for (allowed) |item| {
        if (std.mem.eql(u8, state, item)) return true;
    }
    return false;
}

fn validLockState(state: []const u8) bool {
    return std.mem.eql(u8, state, "locked") or
        std.mem.eql(u8, state, "unlocked") or
        std.mem.eql(u8, state, "unknown");
}

fn fieldString(map: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = map.get(key) orelse return null;
    if (value != .string) return null;
    return value.string;
}

fn fieldInt(map: std.json.ObjectMap, key: []const u8) ?i64 {
    const value = map.get(key) orelse return null;
    if (value != .integer) return null;
    return value.integer;
}

fn fieldBool(map: std.json.ObjectMap, key: []const u8) ?bool {
    const value = map.get(key) orelse return null;
    if (value != .bool) return null;
    return value.bool;
}

/// Shared capability cache: one refcounted entry per endpoint id. Entries
/// carry the helper stream generation that produced them; put replaces the
/// map entry while existing readers keep the old snapshot alive until release.
pub const Cache = struct {
    allocator: std.mem.Allocator,
    mutex: std.Thread.Mutex = .{},
    entries: std.StringHashMap(*Entry),

    pub const Entry = struct {
        refs: std.atomic.Value(u32),
        allocator: std.mem.Allocator,
        key: []u8,
        raw: []u8,
        info: ?Capabilities,
        parsed: ?std.json.Parsed(JsonValue) = null,
        generation: u32,

        pub fn available(self: *const Entry) ?*const Capabilities {
            if (self.info) |*info| return info;
            return null;
        }

        pub fn retain(self: *Entry) *Entry {
            _ = self.refs.fetchAdd(1, .acq_rel);
            return self;
        }

        pub fn release(self: *Entry) void {
            if (self.refs.fetchSub(1, .acq_rel) != 1) return;
            if (self.parsed) |*parsed| parsed.deinit();
            self.allocator.free(self.raw);
            self.allocator.free(self.key);
            self.allocator.destroy(self);
        }
    };

    pub fn init(allocator: std.mem.Allocator) Cache {
        return .{
            .allocator = allocator,
            .entries = std.StringHashMap(*Entry).init(allocator),
        };
    }

    pub fn deinit(self: *Cache) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var it = self.entries.valueIterator();
        while (it.next()) |entry_ptr| entry_ptr.*.release();
        self.entries.deinit();
    }

    /// Return a retained entry for endpoint_id; caller must release().
    pub fn getRetained(self: *Cache, endpoint_id: []const u8) ?*Entry {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.entries.get(endpoint_id)) |entry| return entry.retain();
        return null;
    }

    /// Replace the entry for endpoint_id. Takes ownership of raw and parsed
    /// and returns a retained entry; caller must release().
    pub fn put(
        self: *Cache,
        endpoint_id: []const u8,
        raw: []u8,
        parsed: ?std.json.Parsed(JsonValue),
        info: ?Capabilities,
        generation: u32,
    ) !*Entry {
        const raw_owned = raw;
        var parsed_owned = parsed;

        self.mutex.lock();
        defer self.mutex.unlock();

        const key = self.allocator.dupe(u8, endpoint_id) catch |err| {
            if (parsed_owned) |*value| value.deinit();
            self.allocator.free(raw_owned);
            return err;
        };
        const entry = self.allocator.create(Entry) catch |err| {
            self.allocator.free(key);
            if (parsed_owned) |*value| value.deinit();
            self.allocator.free(raw_owned);
            return err;
        };
        entry.* = .{
            .refs = std.atomic.Value(u32).init(1),
            .allocator = self.allocator,
            .key = key,
            .raw = raw_owned,
            .info = info,
            .parsed = parsed_owned,
            .generation = generation,
        };

        const old = if (self.entries.fetchRemove(endpoint_id)) |kv| kv.value else null;
        self.entries.put(key, entry) catch |err| {
            if (old) |old_entry| old_entry.release();
            entry.release();
            return err;
        };
        if (old) |old_entry| old_entry.release();
        return entry.retain();
    }
};

fn testValidV2Json() []const u8 {
    const json =
        \\{"status":"ok","data":{
        \\ "version":"0.9.0","protocol":2,"port":9800,"bind":"0.0.0.0",
        \\ "auth_enabled":false,"pid":4242,"image_path":"C:\\WinMCP\\winmcp.exe",
        \\ "native":["screenshot","ocr","cursor_compose"],
        \\ "commands":["capabilities","screen_info","shutdown"],
        \\ "protocol_min":1,"auth_mode":"none","auth_modes":["none","vnc-des"],
        \\ "features":["command_families","session_state","monitor_layout"],
        \\ "session":{"id":3,"state":"active","interactive":true,"locked":"unlocked"},
        \\ "integrity":"medium",
        \\ "monitors":[{"x":0,"y":0,"w":1920,"h":1080,"primary":true},
        \\              {"x":-1280,"y":0,"w":1280,"h":1024,"primary":false}],
        \\ "monitors_complete":true,
        \\ "dpi":144,"dpi_known":true,
        \\ "command_families":{
        \\   "capability":["capabilities","shutdown"],
        \\   "screen":["screen_info"]
        \\ }}}
    ;
    return json;
}

test "valid protocol 2 response exposes parsed capability state" {
    const allocator = std.testing.allocator;
    const outcome = try parseResponse(allocator, testValidV2Json());
    switch (outcome) {
        .ok => |ok| {
            defer {
                var parsed = ok.parsed;
                parsed.deinit();
            }
            const info = ok.info;
            try std.testing.expectEqual(@as(i64, 2), info.protocol);
            try std.testing.expectEqual(@as(i64, 1), info.protocol_min);
            try std.testing.expectEqualStrings("0.9.0", info.version);
            try std.testing.expectEqualStrings("none", info.auth_mode.?);
            try std.testing.expect(info.supportsCommand("screen_info").?);
            try std.testing.expect(!info.supportsCommand("ocr_region").?);
            try std.testing.expect(info.supportsNative("screenshot").?);
            try std.testing.expect(!info.supportsNative("bogus").?);
            try std.testing.expect(info.supportsFeature("command_families").?);
            try std.testing.expect(!info.supportsFeature("request_ids").?);
            try std.testing.expectEqual(@as(i64, 3), info.session_id.?);
            try std.testing.expectEqualStrings("active", info.session_state.?);
            try std.testing.expect(info.session_interactive.?);
            try std.testing.expectEqualStrings("unlocked", info.session_locked.?);
            try std.testing.expectEqualStrings("medium", info.integrity.?);
            try std.testing.expectEqual(@as(usize, 2), info.monitors.len);
            try std.testing.expect(info.monitors_complete);
            try std.testing.expectEqual(@as(i64, 144), info.dpi.?);
            try std.testing.expect(info.dpi_known);
            try std.testing.expect(info.command_families_present);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "legacy capabilities remain accepted with and without lists" {
    const allocator = std.testing.allocator;
    const minimal = "{\"status\":\"ok\",\"data\":{\"version\":\"0.9.0\",\"protocol\":1}}";
    var outcome = try parseResponse(allocator, minimal);
    switch (outcome) {
        .ok => |ok| {
            const info = ok.info;
            try std.testing.expectEqual(@as(i64, 1), info.protocol);
            try std.testing.expectEqual(info.supportsCommand("mouse_scroll"), null);
            try std.testing.expectEqual(info.supportsNative("screenshot"), null);
            var parsed = ok.parsed;
            parsed.deinit();
        },
        else => return error.TestUnexpectedResult,
    }

    const legacy =
        \\{"status":"ok","data":{"version":"0.9.0","protocol":1,
        \\"port":9800,"bind":"0.0.0.0","auth_enabled":false,"pid":5,
        \\"image_path":"C:\\winmcp.exe","native":["screenshot"],
        \\"commands":["capabilities","screenshot"]}}
    ;
    outcome = try parseResponse(allocator, legacy);
    switch (outcome) {
        .ok => |ok| {
            const info = ok.info;
            try std.testing.expect(info.supportsCommand("screenshot").?);
            try std.testing.expect(!info.supportsCommand("mouse_scroll").?);
            try std.testing.expect(info.supportsNative("screenshot").?);
            try std.testing.expect(!info.supportsNative("ocr").?);
            var parsed = ok.parsed;
            parsed.deinit();
        },
        else => return error.TestUnexpectedResult,
    }
}

test "unsupported capability command is classified without parsing data" {
    const allocator = std.testing.allocator;
    const outcome = try parseResponse(
        allocator,
        "{\"status\":\"error\",\"message\":\"Unknown command: capabilities\"}",
    );
    try std.testing.expect(outcome == .unsupported);
    const rejected = try parseResponse(
        allocator,
        "{\"status\":\"error\",\"message\":\"something else\"}",
    );
    try std.testing.expect(rejected == .invalid);
}

test "invalid protocol 2 responses are rejected" {
    const allocator = std.testing.allocator;
    const direct_bad = [_][]const u8{
        // Missing extended fields.
        "{\"status\":\"ok\",\"data\":{\"version\":\"0.9.0\",\"protocol\":2,\"port\":9800,\"bind\":\"0.0.0.0\",\"auth_enabled\":false,\"pid\":1,\"image_path\":\"x\",\"native\":[],\"commands\":[\"capabilities\"]}}",
        // Protocol outside supported range.
        "{\"status\":\"ok\",\"data\":{\"version\":\"0.9.0\",\"protocol\":3}}",
    };
    for (direct_bad) |input| {
        const outcome = try parseResponse(allocator, input);
        try std.testing.expect(outcome == .invalid);
    }
    const mutations = [_]struct { from: []const u8, to: []const u8 }{
        // Auth mode inconsistent with auth_enabled.
        .{ .from = "\"auth_enabled\":false", .to = "\"auth_enabled\":true" },
        // Family duplicates a command and omits screen_info.
        .{ .from = "\"screen\":[\"screen_info\"]", .to = "\"screen\":[\"capabilities\"]" },
        // Zero monitor size.
        .{ .from = "\"w\":1920", .to = "\"w\":0" },
        // Unknown integrity level.
        .{ .from = "\"integrity\":\"medium\"", .to = "\"integrity\":\"godmode\"" },
        // Session lock must be the explicit string enum.
        .{ .from = "\"locked\":\"unlocked\"", .to = "\"locked\":false" },
        // Unknown session state.
        .{ .from = "\"state\":\"active\"", .to = "\"state\":\"bogus\"" },
        // Missing session state.
        .{ .from = "\"state\":\"active\",", .to = "" },
        // Unknown id sentinel is -1 only; lower values are rejected.
        .{ .from = "\"id\":3", .to = "\"id\":-2" },
        // Display completeness/DPI provenance require booleans.
        .{ .from = "\"monitors_complete\":true", .to = "\"monitors_complete\":1" },
        .{ .from = "\"dpi_known\":true", .to = "\"dpi_known\":\"yes\"" },
    };
    for (mutations) |mutation| {
        const mutated = try std.mem.replaceOwned(u8, allocator, testValidV2Json(), mutation.from, mutation.to);
        defer allocator.free(mutated);
        const outcome = try parseResponse(allocator, mutated);
        try std.testing.expect(outcome == .invalid);
    }
}

test "capability cache owns and frees its entries" {
    const allocator = std.testing.allocator;
    var cache = Cache.init(allocator);
    defer cache.deinit();

    const outcome = try parseResponse(allocator, testValidV2Json());
    const ok = switch (outcome) {
        .ok => |value| value,
        else => return error.TestUnexpectedResult,
    };
    const raw = try allocator.dupe(u8, testValidV2Json());
    const entry = try cache.put("agent", raw, ok.parsed, ok.info, 1);
    defer entry.release();
    try std.testing.expectEqual(@as(u32, 1), entry.generation);
    try std.testing.expect(entry.available() != null);
    try std.testing.expectEqualStrings("0.9.0", entry.available().?.version);
    const hit = cache.getRetained("agent") orelse return error.TestUnexpectedResult;
    defer hit.release();
    try std.testing.expectEqual(entry, hit);
    try std.testing.expect(hit.available().?.supportsCommand("shutdown").?);

    // A replacement publishes a new generation; the old retained snapshot
    // stays valid for readers until released.
    const outcome2 = try parseResponse(allocator, testValidV2Json());
    const ok2 = switch (outcome2) {
        .ok => |value| value,
        else => return error.TestUnexpectedResult,
    };
    const raw2 = try allocator.dupe(u8, testValidV2Json());
    const replaced = try cache.put("agent", raw2, ok2.parsed, ok2.info, 2);
    defer replaced.release();
    try std.testing.expect(replaced != entry);
    try std.testing.expectEqual(@as(u32, 2), replaced.generation);
    try std.testing.expect(entry.available() != null);
    const hit2 = cache.getRetained("agent") orelse return error.TestUnexpectedResult;
    defer hit2.release();
    try std.testing.expectEqual(replaced, hit2);
}
