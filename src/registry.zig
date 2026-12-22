const std = @import("std");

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
            if (protocols.vnc) |vnc| {
                ep.has_vnc = true;
                ep.port = vnc.port orelse 5900;
                ep.password_file = if (vnc.password_file.len > 0) vnc.password_file else je.password_file;
            } else {
                ep.has_vnc = false;
                ep.port = 0;
                ep.password_file = "";
            }
            if (protocols.winmcp) |winmcp| {
                ep.helper_port = winmcp.port orelse 9800;
                ep.winmcp_password_file = if (winmcp.password_file.len > 0) winmcp.password_file else je.password_file;
            } else {
                ep.helper_port = 0;
                ep.winmcp_password_file = "";
            }
        } else {
            ep.has_vnc = true;
            ep.port = je.port;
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

    /// Read password from a password file (first line, trimmed)
    pub fn readPassword(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
        if (path.len == 0) return error.FileNotFound;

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
    try std.testing.expectEqual(@as(u16, 5900), defaults.port);
    try std.testing.expectEqual(@as(u16, 9800), defaults.helper_port);
}
