const std = @import("std");
const monotonic = @import("monotonic.zig");
const io_deadline = @import("io_deadline.zig");

const log = std.log.scoped(.registry);

pub const Endpoint = struct {
    id: []const u8,
    description: []const u8 = "",
    host: []const u8,
    /// Resolved RFB port; 0 when the endpoint has no VNC protocol.
    port: u16 = 5900,
    /// VNC password file (top-level legacy or protocols.vnc override).
    password_file: []const u8 = "",
    /// Resolved WinMCP agent port; 0 when the endpoint has no WinMCP protocol.
    helper_port: u16 = 0,
    /// WinMCP password file (protocols.winmcp override or top-level fallback).
    winmcp_password_file: []const u8 = "",
    has_vnc: bool = true,
    default: bool = false,

    /// Availability predicates shared by acquisition and listing paths.
    pub fn vncEnabled(self: Endpoint) bool {
        return self.has_vnc and self.port != 0;
    }

    pub fn winmcpEnabled(self: Endpoint) bool {
        return self.helper_port != 0;
    }
};

pub const Registry = struct {
    endpoints: []Endpoint,
    allocator: std.mem.Allocator,
    json_str: []const u8,
    parsed: std.json.Parsed(Config),

    const Config = struct {
        endpoints: []const JsonEndpoint,
    };

    const JsonProtocol = struct {
        port: ?u16 = null,
        password_file: []const u8 = "",
    };

    const JsonProtocols = struct {
        winmcp: ?JsonProtocol = null,
        vnc: ?JsonProtocol = null,
    };

    const JsonEndpoint = struct {
        id: []const u8,
        description: []const u8 = "",
        host: []const u8,
        port: u16 = 5900,
        password_file: []const u8 = "",
        helper_port: u16 = 0,
        protocols: ?JsonProtocols = null,
        default: bool = false,
    };

    fn resolveEndpoint(je: JsonEndpoint) Endpoint {
        var ep = Endpoint{
            .id = je.id,
            .description = je.description,
            .host = je.host,
            .default = je.default,
        };
        if (je.protocols) |protocols| {
            // When protocols is present it is authoritative; top-level
            // port/helper_port are ignored. Explicit port 0 disables a protocol.
            if (protocols.vnc) |vnc| {
                const vnc_port = vnc.port orelse 5900;
                if (vnc_port == 0) {
                    ep.has_vnc = false;
                    ep.port = 0;
                    ep.password_file = "";
                } else {
                    ep.has_vnc = true;
                    ep.port = vnc_port;
                    ep.password_file = if (vnc.password_file.len > 0) vnc.password_file else je.password_file;
                }
            } else {
                ep.has_vnc = false;
                ep.port = 0;
                ep.password_file = "";
            }
            if (protocols.winmcp) |winmcp| {
                const winmcp_port = winmcp.port orelse 9800;
                if (winmcp_port == 0) {
                    ep.helper_port = 0;
                    ep.winmcp_password_file = "";
                } else {
                    ep.helper_port = winmcp_port;
                    ep.winmcp_password_file = if (winmcp.password_file.len > 0) winmcp.password_file else je.password_file;
                }
            } else {
                ep.helper_port = 0;
                ep.winmcp_password_file = "";
            }
        } else {
            // Legacy endpoint: explicit port 0 disables VNC, helper_port 0
            // disables WinMCP.
            if (je.port == 0) {
                ep.has_vnc = false;
                ep.port = 0;
            } else {
                ep.has_vnc = true;
                ep.port = je.port;
            }
            ep.password_file = je.password_file;
            ep.helper_port = je.helper_port;
            ep.winmcp_password_file = je.password_file;
        }
        return ep;
    }

    pub fn load(allocator: std.mem.Allocator, path: []const u8) !Registry {
        const file = std.fs.openFileAbsolute(path, .{}) catch |err| {
            log.err("failed to open config: {s}: {}", .{ path, err });
            return err;
        };
        defer file.close();

        const json_str = file.readToEndAlloc(allocator, 1024 * 1024) catch |err| {
            log.err("failed to read config: {}", .{err});
            return err;
        };

        const parsed = std.json.parseFromSlice(Registry.Config, allocator, json_str, .{
            .ignore_unknown_fields = true,
        }) catch |err| {
            log.err("failed to parse config: {}", .{err});
            allocator.free(json_str);
            return err;
        };

        const json_endpoints = parsed.value.endpoints;
        const endpoints = try allocator.alloc(Endpoint, json_endpoints.len);

        for (json_endpoints, 0..) |je, i| {
            if (je.id.len == 0 or std.mem.indexOfScalar(u8, je.id, 0) != null) {
                allocator.free(endpoints);
                parsed.deinit();
                allocator.free(json_str);
                log.warn("invalid empty or NUL endpoint id at index {d}", .{i});
                return error.InvalidEndpointId;
            }
            for (endpoints[0..i]) |prev| {
                if (std.mem.eql(u8, prev.id, je.id)) {
                    allocator.free(endpoints);
                    parsed.deinit();
                    allocator.free(json_str);
                    log.warn("duplicate endpoint id at index {d}", .{i});
                    return error.DuplicateEndpointId;
                }
            }
            endpoints[i] = resolveEndpoint(je);
        }

        log.info("loaded {d} endpoints from {s}", .{ endpoints.len, path });

        return Registry{
            .endpoints = endpoints,
            .allocator = allocator,
            .json_str = json_str,
            .parsed = parsed,
        };
    }

    pub fn deinit(self: *Registry) void {
        self.allocator.free(self.endpoints);
        self.parsed.deinit();
        self.allocator.free(self.json_str);
    }

    pub fn getDefault(self: *const Registry) ?*const Endpoint {
        for (self.endpoints) |*ep| {
            if (ep.default) return ep;
        }
        // If no default set, return first
        if (self.endpoints.len > 0) return &self.endpoints[0];
        return null;
    }

    pub fn getById(self: *const Registry, id: []const u8) ?*const Endpoint {
        for (self.endpoints) |*ep| {
            if (std.mem.eql(u8, ep.id, id)) return ep;
        }
        return null;
    }

    /// Read password from a password file (first line, trimmed).
    /// The path must be absolute and contain no NUL: openFileAbsolute asserts
    /// both preconditions instead of returning an error.
    pub fn readPassword(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
        if (path.len == 0) return error.FileNotFound;
        if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
        if (!std.fs.path.isAbsolute(path)) return error.NotAbsolutePath;

        const file = try std.fs.openFileAbsolute(path, .{});
        defer file.close();

        const content = try file.readToEndAlloc(allocator, 4096);
        defer allocator.free(content);

        // Return first line, trimmed
        var end: usize = content.len;
        for (content, 0..) |ch, i| {
            if (ch == '\n' or ch == '\r') {
                end = i;
                break;
            }
        }

        const pw = try allocator.alloc(u8, end);
        @memcpy(pw, content[0..end]);
        return pw;
    }

    /// Deadline-bounded credential read for multi-step input calls. Regular
    /// files complete immediately; named pipes are polled without blocking
    /// open so the caller cannot submit input after its deadline expired.
    /// Returns error.ReadTimeout when the deadline expires before EOF/first
    /// line.
    pub fn readPasswordDeadline(allocator: std.mem.Allocator, path: []const u8, deadline_ns: u64) ![]u8 {
        if (path.len == 0) return error.FileNotFound;
        if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
        if (!std.fs.path.isAbsolute(path)) return error.NotAbsolutePath;

        const fd = try std.posix.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, 0);
        defer std.posix.close(fd);

        var content: std.ArrayList(u8) = .empty;
        defer content.deinit(allocator);
        var buf: [256]u8 = undefined;
        while (content.items.len < 4096) {
            io_deadline.waitReady(fd, std.posix.POLL.IN, deadline_ns) catch |err| switch (err) {
                error.Timeout => return error.ReadTimeout,
                error.WaitFailed => return error.PollFailed,
            };
            if (monotonic.nowNs() >= deadline_ns) return error.ReadTimeout;
            const n = std.posix.read(fd, &buf) catch |err| switch (err) {
                error.WouldBlock => continue,
                else => return err,
            };
            if (n == 0) break;
            try content.appendSlice(allocator, buf[0..n]);
            if (std.mem.indexOfAny(u8, content.items, "\r\n") != null) break;
        }

        var end: usize = content.items.len;
        for (content.items, 0..) |ch, i| {
            if (ch == '\n' or ch == '\r') {
                end = i;
                break;
            }
        }
        const pw = try allocator.alloc(u8, end);
        @memcpy(pw, content.items[0..end]);
        return pw;
    }
};

test "legacy endpoint config resolves vnc and winmcp ports" {
    const json =
        \\{"endpoints":[{"id":"legacy","host":"10.0.0.1","port":5905,"helper_port":9805,
        \\"password_file":"/tmp/pw","default":true}]}
    ;
    const parsed = try std.json.parseFromSlice(Registry.Config, std.testing.allocator, json, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    const ep = Registry.resolveEndpoint(parsed.value.endpoints[0]);
    try std.testing.expect(ep.has_vnc);
    try std.testing.expectEqual(@as(u16, 5905), ep.port);
    try std.testing.expectEqual(@as(u16, 9805), ep.helper_port);
    try std.testing.expectEqualStrings("/tmp/pw", ep.password_file);
    try std.testing.expectEqualStrings("/tmp/pw", ep.winmcp_password_file);
    try std.testing.expect(ep.default);
}

test "protocols block supports winmcp-only endpoint" {
    const json =
        \\{"endpoints":[{"id":"agentonly","host":"10.0.0.2",
        \\"protocols":{"winmcp":{"port":9801,"password_file":"/tmp/agentpw"}}}]}
    ;
    const parsed = try std.json.parseFromSlice(Registry.Config, std.testing.allocator, json, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    const ep = Registry.resolveEndpoint(parsed.value.endpoints[0]);
    try std.testing.expect(!ep.has_vnc);
    try std.testing.expectEqual(@as(u16, 0), ep.port);
    try std.testing.expectEqualStrings("", ep.password_file);
    try std.testing.expectEqual(@as(u16, 9801), ep.helper_port);
    try std.testing.expectEqualStrings("/tmp/agentpw", ep.winmcp_password_file);
}

test "protocols block resolves per-protocol passwords with top-level fallback" {
    const json =
        \\{"endpoints":[
        \\{"id":"both","host":"10.0.0.3","password_file":"/tmp/shared",
        \\ "protocols":{"vnc":{"port":5901},"winmcp":{"port":9802,"password_file":"/tmp/agent"}}},
        \\{"id":"defaultports","host":"10.0.0.4",
        \\ "protocols":{"vnc":{},"winmcp":{}}}
        \\]}
    ;
    const parsed = try std.json.parseFromSlice(Registry.Config, std.testing.allocator, json, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    const both = Registry.resolveEndpoint(parsed.value.endpoints[0]);
    try std.testing.expect(both.has_vnc);
    try std.testing.expectEqual(@as(u16, 5901), both.port);
    try std.testing.expectEqualStrings("/tmp/shared", both.password_file);
    try std.testing.expectEqual(@as(u16, 9802), both.helper_port);
    try std.testing.expectEqualStrings("/tmp/agent", both.winmcp_password_file);

    const defaults = Registry.resolveEndpoint(parsed.value.endpoints[1]);
    try std.testing.expect(defaults.has_vnc);
    try std.testing.expect(defaults.vncEnabled());
    try std.testing.expectEqual(@as(u16, 5900), defaults.port);
    try std.testing.expectEqual(@as(u16, 9800), defaults.helper_port);
}

test "registry rejects empty, NUL, and duplicate endpoint ids" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cases = [_]struct { json: []const u8, expected: anyerror }{
        .{ .json = "{\"endpoints\":[{\"id\":\"\",\"host\":\"127.0.0.1\"}]}", .expected = error.InvalidEndpointId },
        .{ .json = "{\"endpoints\":[{\"id\":\"a\\u0000b\",\"host\":\"127.0.0.1\"}]}", .expected = error.InvalidEndpointId },
        .{ .json = "{\"endpoints\":[{\"id\":\"dup\",\"host\":\"127.0.0.1\"},{\"id\":\"dup\",\"host\":\"127.0.0.2\"}]}", .expected = error.DuplicateEndpointId },
    };
    for (cases) |case| {
        try tmp.dir.writeFile(.{ .sub_path = "endpoints.json", .data = case.json });
        const path = try tmp.dir.realpathAlloc(allocator, "endpoints.json");
        defer allocator.free(path);
        try std.testing.expectError(case.expected, Registry.load(allocator, path));
    }

    // Reserved characters are accepted and preserved verbatim for resource
    // URI percent-encoding/decoding at the tools boundary.
    try tmp.dir.writeFile(.{ .sub_path = "endpoints.json", .data = "{\"endpoints\":[{\"id\":\"a/b\",\"host\":\"127.0.0.1\"},{\"id\":\"a\\\"b\\\\c\",\"host\":\"127.0.0.2\"}]}" });
    const path = try tmp.dir.realpathAlloc(allocator, "endpoints.json");
    defer allocator.free(path);
    var reg = try Registry.load(allocator, path);
    defer reg.deinit();
    try std.testing.expectEqual(@as(usize, 2), reg.endpoints.len);
    try std.testing.expectEqualStrings("a/b", reg.endpoints[0].id);
    try std.testing.expectEqualStrings("a\"b\\c", reg.endpoints[1].id);
}

test "protocols block edge cases and protocol precedence" {
    const json =
        \\{"endpoints":[
        \\{"id":"vnc-zero","host":"10.0.0.5","protocols":{"vnc":{"port":0},"winmcp":{"port":9800}}},
        \\{"id":"win-zero","host":"10.0.0.6","protocols":{"vnc":{"port":5900},"winmcp":{"port":0}}},
        \\{"id":"empty","host":"10.0.0.7","protocols":{}},
        \\{"id":"unknown","host":"10.0.0.8","protocols":{"webdriver":{"port":4444}}},
        \\{"id":"partial","host":"10.0.0.9","helper_port":9999,"protocols":{"vnc":{"port":5902}}},
        \\{"id":"legacy-zero","host":"10.0.0.10","port":0,"helper_port":9803}
        \\]}
    ;
    const parsed = try std.json.parseFromSlice(Registry.Config, std.testing.allocator, json, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    const vnc_zero = Registry.resolveEndpoint(parsed.value.endpoints[0]);
    try std.testing.expect(!vnc_zero.has_vnc);
    try std.testing.expect(!vnc_zero.vncEnabled());
    try std.testing.expectEqual(@as(u16, 0), vnc_zero.port);
    try std.testing.expect(vnc_zero.winmcpEnabled());
    try std.testing.expectEqual(@as(u16, 9800), vnc_zero.helper_port);

    const win_zero = Registry.resolveEndpoint(parsed.value.endpoints[1]);
    try std.testing.expect(win_zero.vncEnabled());
    try std.testing.expect(!win_zero.winmcpEnabled());
    try std.testing.expectEqual(@as(u16, 0), win_zero.helper_port);

    const empty = Registry.resolveEndpoint(parsed.value.endpoints[2]);
    try std.testing.expect(!empty.vncEnabled());
    try std.testing.expect(!empty.winmcpEnabled());

    const unknown = Registry.resolveEndpoint(parsed.value.endpoints[3]);
    try std.testing.expect(!unknown.vncEnabled());
    try std.testing.expect(!unknown.winmcpEnabled());

    // protocols is authoritative: top-level helper_port does not enable WinMCP.
    const partial = Registry.resolveEndpoint(parsed.value.endpoints[4]);
    try std.testing.expect(partial.vncEnabled());
    try std.testing.expectEqual(@as(u16, 5902), partial.port);
    try std.testing.expect(!partial.winmcpEnabled());
    try std.testing.expectEqual(@as(u16, 0), partial.helper_port);

    const legacy_zero = Registry.resolveEndpoint(parsed.value.endpoints[5]);
    try std.testing.expect(!legacy_zero.vncEnabled());
    try std.testing.expectEqual(@as(u16, 0), legacy_zero.port);
    try std.testing.expect(legacy_zero.winmcpEnabled());
    try std.testing.expectEqual(@as(u16, 9803), legacy_zero.helper_port);
}
