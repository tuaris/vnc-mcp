const std = @import("std");
const mcp_server = @import("mcp/server.zig");
const tools = @import("mcp/tools.zig");
const registry_mod = @import("registry.zig");
const resolve = @import("resolve.zig");

// Re-export modules so tests can access them
pub const rfb = struct {
    pub const protocol = @import("rfb/protocol.zig");
    pub const client = @import("rfb/client.zig");
    pub const encodings = @import("rfb/encodings.zig");
    pub const keysym = @import("rfb/keysym.zig");
};
pub const image = @import("image.zig");
pub const helper = @import("helper.zig");
pub const registry = registry_mod;
pub const conformance = @import("conformance.zig");
pub const mcp = struct {
    pub const server = mcp_server;
    pub const tools_module = tools;
};

test {
    // Lazy analysis: without explicit references, zig test discovers 0
    // tests in imported files despite the re-exports above.
    std.testing.refAllDeclsRecursive(@This());
}

const log = std.log.scoped(.main);

pub const std_options: std.Options = .{
    .log_level = .info,
    .logFn = stderrLog,
};

fn stderrLog(
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    var buf: [4096]u8 = undefined;
    const prefix = "[" ++ @tagName(scope) ++ "] " ++ @tagName(level) ++ ": ";
    const msg = std.fmt.bufPrint(&buf, prefix ++ format ++ "\n", args) catch return;
    std.fs.File.stderr().writeAll(msg) catch {};
}

fn getConfigPath(allocator: std.mem.Allocator) ![]u8 {
    // Check VNC_MCP_CONFIG env var first
    if (std.process.getEnvVarOwned(allocator, "VNC_MCP_CONFIG")) |path| {
        return path;
    } else |_| {}

    // Check command line args
    var args = try std.process.argsWithAllocator(allocator);
    defer args.deinit();

    _ = args.next(); // skip program name
    while (args.next()) |arg| {
        if (std.mem.startsWith(u8, arg, "--config=")) {
            return try allocator.dupe(u8, arg["--config=".len..]);
        }
    }

    // Default: ~/.config/vnc-mcp/endpoints.json
    if (std.process.getEnvVarOwned(allocator, "HOME")) |home| {
        defer allocator.free(home);
        return try std.fmt.allocPrint(allocator, "{s}/.config/vnc-mcp/endpoints.json", .{home});
    } else |_| {}

    return error.FileNotFound;
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    // No defer for gpa.deinit(): the non-quiesced shutdown path below exits
    // without unwinding, because a live detached worker is still using the
    // allocator and the pools. Unwinding there would free shared state under
    // the worker (use-after-free), so that path calls process::exit instead.
    const allocator = gpa.allocator();

    // Load config
    const config_path = getConfigPath(allocator) catch |err| {
        log.err("failed to determine config path: {}", .{err});
        std.process.exit(1);
    };
    // No defer: teardown is explicit and gated on quiescence below, so the
    // non-quiesced exit path never frees anything under a live worker.

    var reg = registry_mod.Registry.load(allocator, config_path) catch |err| {
        log.err("failed to load config from {s}: {}", .{ config_path, err });
        std.process.exit(1);
    };

    // Connection pools. Teardown happens after the server loop returns and
    // is gated on detached-worker quiescence below, so no defer here.
    var pool = tools.ConnectionPool.init(allocator);
    var helper_pool = tools.HelperPool.init(allocator);

    // Wire up tools
    tools.setup(allocator, &reg, &pool, &helper_pool);

    // MCP server on stdio
    const stdin_file = std.fs.File.stdin();
    const stdout_file = std.fs.File.stdout();

    var server = mcp_server.McpServer.init(allocator, stdin_file, stdout_file, tools.handleTool);

    log.info("vnc-mcp-server starting (config: {s})", .{config_path});

    server.run() catch |err| {
        log.err("server error: {}", .{err});
        std.process.exit(1);
    };

    log.info("vnc-mcp-server shutting down", .{});

    // A worker detached after the R6 timeout may still be running and using
    // the registry and the pools. Wait briefly for those workers; if one
    // refuses to stop, leak the shared state instead of freeing it under the
    // worker (a leaked process beats a use-after-free). Exit without running
    // the teardown below, which would free shared state under the worker.
    if (!tools.quiesceDetachedWorkers(10 * std.time.ns_per_s)) {
        log.warn("detached worker still running at shutdown; leaking connection state to avoid use-after-free", .{});
        std.process.exit(0);
    }
    // Resolver workers own page_allocator state and clean themselves; stop
    // accepting new lookups and wait for their cleanup before teardown.
    resolve.shutdown();
    if (!resolve.quiesce(10 * std.time.ns_per_s)) {
        log.warn("resolver worker still running at shutdown; exiting without teardown", .{});
        std.process.exit(0);
    }
    server.deinit();
    reg.deinit();
    pool.deinit();
    helper_pool.deinit();
    allocator.free(config_path);
    _ = gpa.deinit();
}
