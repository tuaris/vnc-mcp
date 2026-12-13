const std = @import("std");
const tools_mod = @import("tools.zig");
const cal = @import("../calibration.zig");

const log = std.log.scoped(.mcp);

pub const JsonValue = std.json.Value;

pub const Request = struct {
    jsonrpc: []const u8,
    id: ?JsonValue = null,
    method: []const u8,
    params: ?JsonValue = null,
};

fn jsonEscape(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    // Count needed size
    var size: usize = 0;
    for (input) |ch| {
        size += switch (ch) {
            '"', '\\' => 2,
            '\n', '\r', '\t' => 2,
            else => 1,
        };
    }
    const result = try allocator.alloc(u8, size);
    var i: usize = 0;
    for (input) |ch| {
        switch (ch) {
            '"' => {
                result[i] = '\\';
                result[i + 1] = '"';
                i += 2;
            },
            '\\' => {
                result[i] = '\\';
                result[i + 1] = '\\';
                i += 2;
            },
            '\n' => {
                result[i] = '\\';
                result[i + 1] = 'n';
                i += 2;
            },
            '\r' => {
                result[i] = '\\';
                result[i + 1] = 'r';
                i += 2;
            },
            '\t' => {
                result[i] = '\\';
                result[i + 1] = 't';
                i += 2;
            },
            else => {
                result[i] = ch;
                i += 1;
            },
        }
    }
    return result;
}

pub const McpServer = struct {
    allocator: std.mem.Allocator,
    stdin: std.fs.File,
    stdout: std.fs.File,
    initialized: bool = false,
    tool_handler: *const fn (std.mem.Allocator, []const u8, ?JsonValue) anyerror!JsonValue,

    pub fn init(
        allocator: std.mem.Allocator,
        stdin: std.fs.File,
        stdout: std.fs.File,
        tool_handler: *const fn (std.mem.Allocator, []const u8, ?JsonValue) anyerror!JsonValue,
    ) McpServer {
        return McpServer{
            .allocator = allocator,
            .stdin = stdin,
            .stdout = stdout,
            .tool_handler = tool_handler,
        };
    }

    pub fn run(self: *McpServer) !void {
        var line_buf = std.ArrayList(u8){};
        defer line_buf.deinit(self.allocator);

        // Leftover data from previous reads that came after a newline
        var leftover = std.ArrayList(u8){};
        defer leftover.deinit(self.allocator);

        var read_buf: [8192]u8 = undefined;

        while (true) {
            line_buf.clearRetainingCapacity();

            // First, try to extract a complete line from leftover
            var got_line = false;
            if (leftover.items.len > 0) {
                for (leftover.items, 0..) |ch, i| {
                    if (ch == '\n') {
                        line_buf.appendSlice(self.allocator, leftover.items[0..i]) catch return;
                        // Shift remaining leftover
                        const rest_start = i + 1;
                        const rest_len = leftover.items.len - rest_start;
                        if (rest_len > 0) {
                            std.mem.copyForwards(u8, leftover.items[0..rest_len], leftover.items[rest_start..]);
                        }
                        leftover.items = leftover.items[0..rest_len];
                        got_line = true;
                        break;
                    }
                }
                if (!got_line) {
                    // No newline in leftover — move it all to line_buf as partial
                    line_buf.appendSlice(self.allocator, leftover.items) catch return;
                    leftover.items = leftover.items[0..0];
                }
            }

            // If we didn't get a complete line from leftover, read from stdin
            if (!got_line) {
                while (true) {
                    const n = self.stdin.read(&read_buf) catch return;
                    if (n == 0) return; // EOF

                    var found_newline = false;
                    for (read_buf[0..n], 0..) |ch, i| {
                        if (ch == '\n') {
                            line_buf.appendSlice(self.allocator, read_buf[0..i]) catch return;
                            // Save remaining data as leftover
                            if (i + 1 < n) {
                                leftover.appendSlice(self.allocator, read_buf[i + 1 .. n]) catch return;
                            }
                            found_newline = true;
                            break;
                        }
                    }
                    if (found_newline) break;
                    line_buf.appendSlice(self.allocator, read_buf[0..n]) catch return;
                }
            }

            const line = line_buf.items;
            if (line.len == 0) continue;

            // Parse JSON-RPC request
            const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, line, .{
                .ignore_unknown_fields = true,
            }) catch |err| {
                log.err("JSON parse error: {}", .{err});
                try self.sendError(null, -32700, "Parse error");
                continue;
            };
            defer parsed.deinit();

            const obj = parsed.value.object;

            const method = if (obj.get("method")) |m| m.string else {
                try self.sendError(null, -32600, "Missing method");
                continue;
            };

            const id = obj.get("id");
            const params = obj.get("params");

            // Route method
            if (std.mem.eql(u8, method, "initialize")) {
                try self.handleInitialize(id, params);
            } else if (std.mem.eql(u8, method, "initialized")) {
                self.initialized = true;
                // Notification — no response needed
            } else if (std.mem.eql(u8, method, "ping")) {
                try self.sendResult(id, .{ .object = blk: {
                    const m = std.json.ObjectMap.init(self.allocator);
                    break :blk m;
                } });
            } else if (std.mem.eql(u8, method, "tools/list")) {
                try self.handleToolsList(id);
            } else if (std.mem.eql(u8, method, "tools/call")) {
                try self.handleToolsCall(id, params);
            } else if (std.mem.eql(u8, method, "resources/list")) {
                try self.handleResourcesList(id);
            } else if (std.mem.eql(u8, method, "resources/read")) {
                try self.handleResourcesRead(id, params);
            } else if (std.mem.eql(u8, method, "notifications/cancelled")) {
                // Ignore cancellation notifications
            } else {
                // Unknown method — check if it's a notification (no id)
                if (id != null) {
                    try self.sendError(id, -32601, "Method not found");
                }
            }
        }
    }

    fn handleInitialize(self: *McpServer, id: ?JsonValue, params: ?JsonValue) !void {
        const id_str = try self.formatId(id);
        defer self.allocator.free(id_str);

        // Capture client identity for calibration keying + discovery logging.
        // clientInfo.version is stored for diagnostics but never part of the
        // calibration hash, so client updates cannot invalidate calibration.
        var protocol_version: ?[]const u8 = null;
        if (params) |p| {
            if (p == .object) {
                if (p.object.get("protocolVersion")) |v| {
                    if (v == .string) protocol_version = v.string;
                }
                if (p.object.get("clientInfo")) |ci| {
                    if (ci == .object) {
                        const name = if (ci.object.get("name")) |n| (if (n == .string) n.string else null) else null;
                        const ver = if (ci.object.get("version")) |v| (if (v == .string) v.string else null) else null;
                        cal.setClientIdentity(name, ver);
                        log.info("client identified: {s} {s}", .{ name orelse "?", ver orelse "?" });
                    }
                }
            }
        }
        cal.logInitialize(self.allocator, protocol_version);

        const instructions_reliability =
            "\n\nIMPORTANT — Interaction Strategy:\n" ++
            "1. Prefer keyboard navigation (Alt+Tab, Win+R, Tab, Enter, F6, Alt+D, Escape) over clicks — keys are always reliable.\n" ++
            "2. Before clicking, verify which window has focus via vnc_active_window.\n" ++
            "4. Use vnc_ocr_region to verify text content at coordinates before acting on assumptions.\n" ++
            "5. For window switching, use Alt+Tab or vnc_set_active_window — do NOT click taskbar buttons by guessing.\n" ++
            "9. vnc_ui_click_element / vnc_ui_element_text match names EXACTLY by default (pass match=\"substring\" for case-insensitive partial match). " ++
            "If multiple elements match, the tools act on nothing and return the match count plus candidate bounding rects — retry with index (0-based) or click a candidate rect's center via vnc_click.\n" ++
            "10. Helper tools (vnc_run_command, vnc_window_list, vnc_active_window, vnc_screen_info, vnc_ocr_region, vnc_list_processes, vnc_list_services, vnc_registry_read) provide authoritative system state — prefer them over visual guessing.";

        const instructions_uncalibrated =
            "VNC remote desktop control server. Use vnc_list_endpoints to see available machines. " ++
            "All tools accept an optional 'endpoint' parameter to target a specific machine.\n\n" ++
            "CRITICAL — Screenshot Coordinates:\n" ++
            "Screenshots include 'Resolution: WxH pixels' metadata (e.g., 1918x968). Your IDE displays them SCALED DOWN (~500px wide). " ++
            "You MUST compute coordinates using the ACTUAL resolution, NOT the scaled visual. " ++
            "If resolution is 1918x968 and a target appears at visual center, its real coordinate is (959, 484), NOT (250, 125).\n" ++
            "Clicks are INACCURATE until you run vnc_calibrate for this endpoint — calibration is saved per (client, endpoint, resolution) and needs to be done once.\n\n" ++
            "3. NEVER estimate pixel coordinates from the scaled screenshot image. Use these methods instead:\n" ++
            "   (a) vnc_grid — overlays a labeled coordinate grid. Best for toolbars, ribbons, and dense UI. Use columns=12, rows=8 for fine targets.\n" ++
            "   (b) vnc_active_window/vnc_window_list — get window position, add known UI offsets (title bar ~32px, menu ~22px).\n" ++
            "   (c) vnc_probe — place a marker to verify coordinates visually before committing to a click.\n" ++
            "6. When adjusting after a miss, change ONLY ONE axis at a time.\n" ++
            "7. Use vnc_probe BEFORE clicking uncertain targets. If the marker is NOT on the intended target, adjust and re-probe. Never ignore probe results.\n" ++
            "8. Use vnc_grid for toolbars and ribbons — these dense areas have many small targets that are impossible to hit by coordinate estimation. " ++
            "One grid call replaces multiple probe attempts.\n" ++
            instructions_reliability;

        const instructions_calibrated =
            "VNC remote desktop control server. Use vnc_list_endpoints to see available machines. " ++
            "All tools accept an optional 'endpoint' parameter to target a specific machine.\n\n" ++
            "CALIBRATION: You have saved coordinate calibration record(s). On coordinate tools pass coordinate_space=\"calibrated\" " ++
            "and supply coordinates exactly where targets appear in the returned screenshots — the server maps them to framebuffer pixels. " ++
            "No manual compensation is required. Records are saved per (client, endpoint, resolution); every spatial tool response carries a " ++
            "Calibration: status line — always honor it. Re-run vnc_calibrate when it reports STALE (resolution change) or when clicks start to miss.\n\n" ++
            instructions_reliability;

        const calibrated = blk: {
            const cid_opt = cal.clientId(self.allocator) catch break :blk false;
            const cid = cid_opt orelse break :blk false;
            defer self.allocator.free(cid);
            if (!cal.isUsableClient(cid)) {
                log.warn("client identity '{s}' is generic — calibration persistence disabled for this session", .{cid});
                break :blk false;
            }
            var store = cal.load(self.allocator) catch break :blk false;
            defer store.deinit();
            break :blk store.findAnyForClient(cid) != null;
        };

        const instructions = if (calibrated) instructions_calibrated else instructions_uncalibrated;

        const escaped_instructions = try jsonEscape(self.allocator, instructions);
        defer self.allocator.free(escaped_instructions);

        const response = try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{{\"tools\":{{}}," ++
            "\"resources\":{{}}}},\"serverInfo\":{{\"name\":\"vnc-mcp-server\",\"version\":\"0.15.0\"}},\"instructions\":\"{s}\"}}}}", .{ id_str, escaped_instructions });
        defer self.allocator.free(response);

        try self.writeLine(response);
    }

    fn handleToolsList(self: *McpServer, id: ?JsonValue) !void {
        const tools_json = @embedFile("tools_schema.json");

        const id_str = try self.formatId(id);
        defer self.allocator.free(id_str);

        // Descriptions are tailored per client: spatial tools carry a clause
        // reflecting THIS client's calibration state (calibration notes in
        // static text describe generic behavior; the clause carries state).
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, tools_json, .{}) catch {
            const fallback = try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"tools\":{s}}}}}", .{ id_str, tools_json });
            defer self.allocator.free(fallback);
            try self.writeLine(fallback);
            return;
        };
        defer parsed.deinit();
        // Tailored strings join the parse arena so they are freed with the tree.
        tools_mod.tailorDescriptions(parsed.arena.allocator(), &parsed.value) catch {};

        const response = try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"tools\":{f}}}}}", .{ id_str, std.json.fmt(parsed.value, .{}) });
        defer self.allocator.free(response);

        try self.writeLine(response);
    }

    fn handleToolsCall(self: *McpServer, id: ?JsonValue, params: ?JsonValue) !void {
        const p = params orelse {
            try self.sendError(id, -32602, "Missing params");
            return;
        };

        const obj = if (p == .object) p.object else {
            try self.sendError(id, -32602, "Params must be an object");
            return;
        };

        const name = if (obj.get("name")) |n| (if (n == .string) n.string else {
            try self.sendError(id, -32602, "Tool name must be a string");
            return;
        }) else {
            try self.sendError(id, -32602, "Missing tool name");
            return;
        };

        const arguments = obj.get("arguments");

        // Execute tool with timeout to prevent indefinite IDE hangs (R6).
        // Spawn tool on a worker thread; main thread polls completion with
        // a deadline. For vnc_run_command, respect its timeout parameter;
        // for all other tools, use a 60-second default.
        const timeout_ns: u64 = self.computeToolDeadline(name, arguments);

        // Everything a tool allocates for one call lives in this arena and is
        // freed after the result is sent. The context is heap-allocated and
        // owned by whichever side finishes last: normally the caller, or the
        // worker when the caller abandoned it after a timeout.
        const ToolCtx = struct {
            arena: std.heap.ArenaAllocator,
            name: []u8,
            arguments: ?JsonValue = null,
            value: ?JsonValue = null,
            err_msg: ?[]const u8 = null,
            /// Connections acquired during this call, for request-scoped
            /// cancellation when the R6 deadline fires.
            cancel: tools_mod.CallCancel = .{},
            state: std.atomic.Value(u8) = std.atomic.Value(u8).init(running),

            const running: u8 = 0;
            const done: u8 = 1;
            const abandoned: u8 = 2;

            fn destroy(ctx: *@This(), backing: std.mem.Allocator) void {
                ctx.arena.deinit();
                ctx.cancel.deinit();
                backing.destroy(ctx);
            }
        };

        const handler = self.tool_handler;
        const backing = self.allocator;
        const tool_ctx = try backing.create(ToolCtx);
        tool_ctx.* = .{ .arena = std.heap.ArenaAllocator.init(backing), .name = undefined };
        const arena = tool_ctx.arena.allocator();
        // The request tree is freed by the caller after this returns, so the
        // worker gets its own copies.
        tool_ctx.name = arena.dupe(u8, name) catch {
            tool_ctx.destroy(backing);
            try self.sendToolError(id, "Out of memory");
            return;
        };
        if (arguments) |a| {
            const json = std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(a, .{})}) catch null;
            if (json) |j| tool_ctx.arguments = std.json.parseFromSliceLeaky(JsonValue, arena, j, .{}) catch null;
        }

        const thread = std.Thread.spawn(.{}, struct {
            fn run(ctx: *ToolCtx, h: @TypeOf(handler), b: std.mem.Allocator) void {
                tools_mod.beginCallTracking(&ctx.cancel);
                const a = ctx.arena.allocator();
                ctx.value = h(a, ctx.name, ctx.arguments) catch |err| blk: {
                    ctx.err_msg = std.fmt.allocPrint(a, "Tool error: {}", .{err}) catch "Tool error (unknown)";
                    break :blk null;
                };
                if (ctx.state.cmpxchgStrong(ToolCtx.running, ToolCtx.done, .acq_rel, .acquire) != null) {
                    // The caller abandoned this call after the R6 timeout:
                    // we were detached, we own the context until it is freed
                    // here, and shutdown is waiting for us to stop using the
                    // shared state. Destroy first (the context tears down the
                    // arena, the cancellation record and every pool lease),
                    // then publish completion, so quiesce can never return
                    // while shared state is still in use.
                    ctx.destroy(b);
                    tools_mod.detachedWorkerFinished();
                }
            }
        }.run, .{ tool_ctx, handler, backing }) catch {
            tool_ctx.destroy(backing);
            try self.sendToolError(id, "Failed to spawn tool thread");
            return;
        };

        // Poll for completion with 100ms intervals
        const deadline = @as(u64, @intCast(std.time.nanoTimestamp())) + timeout_ns;
        var timed_out = false;
        while (tool_ctx.state.load(.acquire) == ToolCtx.running) {
            if (@as(u64, @intCast(std.time.nanoTimestamp())) >= deadline) {
                timed_out = true;
                log.err("tool call '{s}' timed out after {d}s — interrupting", .{ name, timeout_ns / std.time.ns_per_s });

                // Cancel this request only: shut down the sockets the worker
                // tracked for this call, so its blocked I/O ends without
                // touching other sessions' connections. The worker's error
                // paths close the sockets and unwind.
                tool_ctx.cancel.shutdownAll();
                break;
            }
            std.Thread.sleep(100 * std.time.ns_per_ms);
        }

        // Always join — after shutdown, worker will unblock and exit promptly.
        // Give it a brief grace period, then join unconditionally.
        if (timed_out) {
            // Wait up to 5s for worker to notice the shutdown and exit
            const grace_deadline = @as(u64, @intCast(std.time.nanoTimestamp())) + 5 * std.time.ns_per_s;
            while (tool_ctx.state.load(.acquire) == ToolCtx.running) {
                if (@as(u64, @intCast(std.time.nanoTimestamp())) >= grace_deadline) break;
                std.Thread.sleep(50 * std.time.ns_per_ms);
            }
            var timeout_buf: [96]u8 = undefined;
            const timeout_msg = std.fmt.bufPrint(&timeout_buf, "Tool call timed out after {d} seconds", .{timeout_ns / std.time.ns_per_s}) catch "Tool call timed out";
            // Register before the handoff can complete: the worker's exit
            // path signals finished only after observing the abandoned
            // state, which this increment makes visible. If the worker
            // already finished, the cmpxchg below fails and we undo it.
            tools_mod.detachedWorkerStarted();
            if (tool_ctx.state.cmpxchgStrong(ToolCtx.running, ToolCtx.abandoned, .acq_rel, .acquire) == null) {
                thread.detach(); // Last resort: the worker frees the context when it finishes
            } else {
                tools_mod.detachedWorkerFinished();
                thread.join();
                tool_ctx.destroy(backing);
            }
            try self.sendToolError(id, timeout_msg);
            return;
        }
        thread.join();
        defer tool_ctx.destroy(backing);

        if (tool_ctx.err_msg) |err_msg| {
            try self.sendToolError(id, err_msg);
            return;
        }

        if (tool_ctx.value) |result| {
            try self.sendToolResult(id, result);
        } else {
            try self.sendToolError(id, "Tool returned no result");
        }
    }

    /// Compute the R6 timeout deadline for a tool call.
    /// vnc_run_command: respects its "timeout" argument (ms) + 10s margin.
    /// vnc_shell: respects its "timeout_ms" argument (ms) + 20s margin.
    /// All other tools: 60s default (enough for SO_RCVTIMEO + error handling).
    fn computeToolDeadline(self: *McpServer, name: []const u8, arguments: ?JsonValue) u64 {
        _ = self;
        if (std.mem.eql(u8, name, "vnc_shell")) {
            if (arguments) |args| {
                if (args == .object) {
                    if (args.object.get("timeout_ms")) |t| {
                        const ms: u64 = switch (t) {
                            .integer => @intCast(@max(1000, @min(t.integer, 600000))),
                            .float => @intFromFloat(@max(1000.0, @min(t.float, 600000.0))),
                            else => 60000,
                        };
                        return (ms * std.time.ns_per_ms) + (20 * std.time.ns_per_s);
                    }
                }
            }
            return 80 * std.time.ns_per_s;
        }
        if (std.mem.eql(u8, name, "vnc_run_command")) {
            // arguments is the tool's argument object: {"cmd": "...", "timeout": 90000}
            if (arguments) |args| {
                if (args == .object) {
                    if (args.object.get("timeout")) |t| {
                        const ms: u64 = switch (t) {
                            .integer => @intCast(@max(1000, @min(t.integer, 300000))),
                            .float => @intFromFloat(@max(1000.0, @min(t.float, 300000.0))),
                            else => 30000,
                        };
                        // Tool timeout + 10s margin for connection/processing overhead
                        return (ms * std.time.ns_per_ms) + (10 * std.time.ns_per_s);
                    }
                }
            }
            // Default for run_command without explicit timeout: 30s + 10s margin
            return 40 * std.time.ns_per_s;
        }
        if (tools_mod.devtoolsTimeoutSecs(name, arguments)) |secs| {
            return (@as(u64, secs) + 10) * std.time.ns_per_s;
        }
        // All other tools: 60s (allows 30s SO_RCVTIMEO + error handling)
        return 60 * std.time.ns_per_s;
    }

    fn handleResourcesList(self: *McpServer, id: ?JsonValue) !void {
        const id_str = try self.formatId(id);
        defer self.allocator.free(id_str);

        const response = try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"resources\":[" ++
            "{{\"uri\":\"vnc://screenshot\",\"name\":\"Desktop Screenshot\",\"description\":\"Full-resolution screenshot of the remote desktop. Use this to view the current screen state.\",\"mimeType\":\"image/jpeg\"}}" ++
            "]}}}}", .{id_str});
        defer self.allocator.free(response);

        try self.writeLine(response);
    }

    fn handleResourcesRead(self: *McpServer, id: ?JsonValue, params: ?JsonValue) !void {
        const p = params orelse {
            try self.sendError(id, -32602, "Missing params");
            return;
        };
        const obj = if (p == .object) p.object else {
            try self.sendError(id, -32602, "Params must be an object");
            return;
        };
        const uri = if (obj.get("uri")) |u| (if (u == .string) u.string else {
            try self.sendError(id, -32602, "URI must be a string");
            return;
        }) else {
            try self.sendError(id, -32602, "Missing URI");
            return;
        };

        const resource = tools_mod.readResource(self.allocator, uri) catch {
            try self.sendError(id, -32602, "Resource not found");
            return;
        };

        const id_str = try self.formatId(id);
        defer self.allocator.free(id_str);

        const escaped_uri = try jsonEscape(self.allocator, uri);
        defer self.allocator.free(escaped_uri);

        // Build response: contents array with one blob entry + text metadata
        const response = try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"contents\":[" ++
            "{{\"uri\":\"{s}\",\"mimeType\":\"{s}\",\"text\":\"{s}\"}}," ++
            "{{\"uri\":\"{s}\",\"mimeType\":\"{s}\",\"blob\":\"{s}\"}}" ++
            "]}}}}", .{ id_str, escaped_uri, "text/plain", resource.meta_text, escaped_uri, resource.mime_type, resource.blob });
        defer self.allocator.free(response);

        try self.writeLine(response);
    }

    fn sendToolResult(self: *McpServer, id: ?JsonValue, content: JsonValue) !void {
        const id_str = try self.formatId(id);
        defer self.allocator.free(id_str);

        // Serialize the content value to JSON
        const content_json = try std.fmt.allocPrint(self.allocator, "{f}", .{std.json.fmt(content, .{})});
        defer self.allocator.free(content_json);

        const response = try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{ id_str, content_json });
        defer self.allocator.free(response);

        try self.writeLine(response);
    }

    fn sendToolError(self: *McpServer, id: ?JsonValue, message: []const u8) !void {
        const id_str = try self.formatId(id);
        defer self.allocator.free(id_str);

        // Escape message for JSON string
        const escaped = try jsonEscape(self.allocator, message);
        defer self.allocator.free(escaped);

        const response = try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":\"{s}\"}}],\"isError\":true}}}}", .{ id_str, escaped });
        defer self.allocator.free(response);

        try self.writeLine(response);
    }

    fn sendError(self: *McpServer, id: ?JsonValue, code: i32, message: []const u8) !void {
        const id_str = try self.formatId(id);
        defer self.allocator.free(id_str);

        const response = try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":\"{s}\"}}}}", .{ id_str, code, message });
        defer self.allocator.free(response);

        try self.writeLine(response);
    }

    pub fn sendResult(self: *McpServer, id: ?JsonValue, result: JsonValue) !void {
        const id_str = try self.formatId(id);
        defer self.allocator.free(id_str);

        const result_json = try std.fmt.allocPrint(self.allocator, "{f}", .{std.json.fmt(result, .{})});
        defer self.allocator.free(result_json);

        const response = try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{ id_str, result_json });
        defer self.allocator.free(response);

        try self.writeLine(response);
    }

    fn formatId(self: *McpServer, id: ?JsonValue) ![]u8 {
        if (id) |val| {
            switch (val) {
                .integer => |i| return try std.fmt.allocPrint(self.allocator, "{d}", .{i}),
                .string => |s| return try std.fmt.allocPrint(self.allocator, "\"{s}\"", .{s}),
                .null => return try self.allocator.dupe(u8, "null"),
                else => return try self.allocator.dupe(u8, "null"),
            }
        }
        return try self.allocator.dupe(u8, "null");
    }

    fn writeLine(self: *McpServer, line: []const u8) !void {
        self.stdout.writeAll(line) catch return error.BrokenPipe;
        self.stdout.writeAll("\n") catch return error.BrokenPipe;
    }
};
