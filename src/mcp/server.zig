const std = @import("std");
const monotonic = @import("../monotonic.zig");
const tools_mod = @import("tools.zig");
const helper_mod = @import("../helper.zig");
const subscriptions_mod = @import("../subscriptions.zig");
const cal = @import("../calibration.zig");
const registry_mod = @import("../registry.zig");

const log = std.log.scoped(.mcp);

pub const server_name = "vnc-mcp-server";
pub const server_version = "0.18.0";
pub const stateless_protocol_version = "2026-07-28";
const subscription_setup_budget_ns: u64 = 10 * std.time.ns_per_s;
const max_input_line_bytes: usize = 64 * 1024 * 1024;

const result_type_prefix = "\"resultType\":\"complete\",";
const result_meta_suffix = std.fmt.comptimePrint(",\"_meta\":{{\"io.modelcontextprotocol/serverInfo\":{{\"name\":\"{s}\",\"version\":\"{s}\"}}}}", .{ server_name, server_version });
const cache_result_suffix = ",\"ttlMs\":0,\"cacheScope\":\"private\"";

const OutLine = struct { data: []u8, is_notification: bool };
const out_max_items: usize = 1024;
const out_max_bytes: usize = 64 * 1024 * 1024;
const out_max_notifications: usize = 128;

pub const JsonValue = std.json.Value;

fn nowNs() u64 {
    return monotonic.nowNs();
}

pub const Request = struct {
    jsonrpc: []const u8,
    id: ?JsonValue = null,
    method: []const u8,
    params: ?JsonValue = null,
};

fn jsonEscape(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    // Count needed size. All JSON control characters (U+0000..U+001F) must
    // be escaped; form feed and backspace are valid clipboard/desktop data.
    var size: usize = 0;
    for (input) |ch| {
        size += switch (ch) {
            '"', '\\', '\n', '\r', '\t' => 2,
            else => if (ch < 0x20) 6 else 1,
        };
    }
    const result = try allocator.alloc(u8, size);
    const hex = "0123456789abcdef";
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
                if (ch < 0x20) {
                    result[i] = '\\';
                    result[i + 1] = 'u';
                    result[i + 2] = '0';
                    result[i + 3] = '0';
                    result[i + 4] = hex[ch >> 4];
                    result[i + 5] = hex[ch & 0x0f];
                    i += 6;
                } else {
                    result[i] = ch;
                    i += 1;
                }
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
    /// Test-only override for the per-call deadline in nanoseconds.
    tool_deadline_override_ns: ?u64 = null,

    /// True while handling a stateless 2026-07-28 request; result shapes add
    /// `resultType` and `io.modelcontextprotocol/serverInfo` in that era.
    stateless: bool = false,
    wake_read_fd: ?std.posix.fd_t = null,
    wake_write_fd: ?std.posix.fd_t = null,
    subs_mutex: std.Thread.Mutex = .{},
    subscriptions: subscriptions_mod.State,
    /// Desired agent event mask last synced to each endpoint's helper stream.
    agent_event_masks: std.StringHashMap(u8),

    out_mutex: std.Thread.Mutex = .{},
    out_cond: std.Thread.Condition = .{},
    out_queue: std.ArrayList(OutLine) = .empty,
    out_head: usize = 0,
    out_bytes: usize = 0,
    out_notification_count: usize = 0,
    out_stop: bool = false,
    out_error: bool = false,
    out_thread: ?std.Thread = null,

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
            .subscriptions = subscriptions_mod.State.init(allocator),
            .agent_event_masks = std.StringHashMap(u8).init(allocator),
        };
    }

    pub fn deinit(self: *McpServer) void {
        self.stopOutputWriter();
        self.out_queue.deinit(self.allocator);
        self.out_queue = .empty;
        self.closeWakePipe();
        self.subscriptions.deinit();
        var it = self.agent_event_masks.iterator();
        while (it.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.agent_event_masks.deinit();
        self.agent_event_masks = std.StringHashMap(u8).init(self.allocator);
        self.subscriptions = subscriptions_mod.State.init(self.allocator);
    }

    fn outputFailed(self: *McpServer) bool {
        self.out_mutex.lock();
        const failed = self.out_error;
        self.out_mutex.unlock();
        return failed;
    }

    fn outputWriterMain(self: *McpServer) void {
        while (true) {
            self.out_mutex.lock();
            while (self.out_head >= self.out_queue.items.len and !self.out_stop) {
                self.out_cond.wait(&self.out_mutex);
            }
            if (self.out_head >= self.out_queue.items.len and self.out_stop) {
                self.out_mutex.unlock();
                break;
            }
            const item = self.out_queue.items[self.out_head];
            self.out_head += 1;
            self.out_bytes -= item.data.len;
            if (item.is_notification and self.out_notification_count > 0)
                self.out_notification_count -= 1;
            if (self.out_head >= 256 and
                self.out_head * 2 >= self.out_queue.items.len)
            {
                const remaining = self.out_queue.items.len - self.out_head;
                if (remaining > 0) {
                    std.mem.copyForwards(
                        OutLine,
                        self.out_queue.items[0..remaining],
                        self.out_queue.items[self.out_head..],
                    );
                }
                self.out_queue.items.len = remaining;
                self.out_head = 0;
            }
            self.out_cond.broadcast();
            self.out_mutex.unlock();

            const line = item.data;
            var ok = true;
            self.stdout.writeAll(line) catch {
                ok = false;
            };
            if (ok) {
                self.stdout.writeAll("\n") catch {
                    ok = false;
                };
            }
            self.allocator.free(line);

            self.out_mutex.lock();
            if (!ok) self.out_error = true;
            self.out_cond.broadcast();
            self.out_mutex.unlock();
            if (!ok) {
                self.wake();
                break;
            }
        }
    }

    fn startOutputWriter(self: *McpServer) !void {
        if (self.out_thread != null) return;
        self.out_mutex.lock();
        self.out_head = 0;
        self.out_bytes = 0;
        self.out_notification_count = 0;
        self.out_stop = false;
        self.out_error = false;
        self.out_mutex.unlock();
        self.out_thread = try std.Thread.spawn(.{}, outputWriterMain, .{self});
    }

    fn stopOutputWriter(self: *McpServer) void {
        const thread = self.out_thread orelse return;
        self.out_mutex.lock();
        self.out_stop = true;
        self.out_cond.broadcast();
        self.out_mutex.unlock();
        thread.join();
        self.out_thread = null;
        self.out_mutex.lock();
        var i = self.out_head;
        while (i < self.out_queue.items.len) : (i += 1) {
            self.allocator.free(self.out_queue.items[i].data);
        }
        self.out_queue.deinit(self.allocator);
        self.out_queue = .empty;
        self.out_head = 0;
        self.out_bytes = 0;
        self.out_notification_count = 0;
        self.out_stop = false;
        self.out_mutex.unlock();
    }

    fn enqueueOutput(self: *McpServer, line: []const u8, is_notification: bool, wait_if_full: bool) !void {
        if (self.out_thread == null) {
            self.stdout.writeAll(line) catch return error.BrokenPipe;
            self.stdout.writeAll("\n") catch return error.BrokenPipe;
            return;
        }
        self.out_mutex.lock();
        while (!self.out_error) {
            const count = self.out_queue.items.len - self.out_head;
            const over_items = count >= out_max_items;
            const over_bytes = self.out_bytes + line.len > out_max_bytes;
            const over_notifications = is_notification and
                self.out_notification_count >= out_max_notifications;
            if (!over_items and !over_bytes and !over_notifications) break;
            if (!wait_if_full) {
                self.out_mutex.unlock();
                return error.OutputBusy;
            }
            self.out_cond.wait(&self.out_mutex);
        }
        if (self.out_error) {
            self.out_mutex.unlock();
            return error.BrokenPipe;
        }
        const data = self.allocator.dupe(u8, line) catch |err| {
            self.out_mutex.unlock();
            return err;
        };
        self.out_queue.append(self.allocator, .{
            .data = data,
            .is_notification = is_notification,
        }) catch |err| {
            self.out_mutex.unlock();
            self.allocator.free(data);
            return err;
        };
        self.out_bytes += data.len;
        if (is_notification) self.out_notification_count += 1;
        self.out_cond.signal();
        self.out_mutex.unlock();
    }

    fn resultTypePrefix(self: *McpServer) []const u8 {
        return if (self.stateless) result_type_prefix else "";
    }

    fn resultMetaSuffix(self: *McpServer) []const u8 {
        return if (self.stateless) result_meta_suffix else "";
    }

    fn resultCacheSuffix(self: *McpServer) []const u8 {
        return if (self.stateless) cache_result_suffix else "";
    }

    fn ensureWakePipe(self: *McpServer) !void {
        if (self.wake_read_fd != null) return;
        const fds = try std.posix.pipe();
        errdefer {
            std.posix.close(fds[0]);
            std.posix.close(fds[1]);
        }
        const nb: u32 = @bitCast(std.posix.O{ .NONBLOCK = true });
        for (fds) |fd| {
            const flags = try std.posix.fcntl(fd, std.posix.F.GETFL, 0);
            _ = try std.posix.fcntl(fd, std.posix.F.SETFL, flags | nb);
        }
        self.wake_read_fd = fds[0];
        self.wake_write_fd = fds[1];
    }

    fn closeWakePipe(self: *McpServer) void {
        if (self.wake_read_fd) |fd| std.posix.close(fd);
        if (self.wake_write_fd) |fd| std.posix.close(fd);
        self.wake_read_fd = null;
        self.wake_write_fd = null;
    }

    fn wake(self: *McpServer) void {
        const fd = self.wake_write_fd orelse return;
        const byte = [_]u8{1};
        _ = std.posix.write(fd, &byte) catch {};
    }

    fn drainWake(self: *McpServer) void {
        const fd = self.wake_read_fd orelse return;
        var buf: [128]u8 = undefined;
        while (true) {
            const n = std.posix.read(fd, &buf) catch |err| switch (err) {
                error.WouldBlock => break,
                else => break,
            };
            if (n == 0) break;
        }
    }

    fn waitWake(self: *McpServer, timeout_ns: ?u64) bool {
        const wake_fd = self.wake_read_fd orelse return false;
        const kq = std.posix.kqueue() catch return false;
        defer std.posix.close(kq);
        const change = [_]std.posix.Kevent{.{
            .ident = @intCast(wake_fd),
            .filter = std.c.EVFILT.READ,
            .flags = std.c.EV.ADD,
            .fflags = 0,
            .data = 0,
            .udata = 0,
        }};
        var events: [1]std.posix.Kevent = undefined;
        var ts: std.posix.timespec = undefined;
        var timeout_ptr: ?*const std.posix.timespec = null;
        if (timeout_ns) |ns| {
            const secs = ns / std.time.ns_per_s;
            ts = .{
                .sec = @intCast(secs),
                .nsec = @intCast(ns - secs * std.time.ns_per_s),
            };
            timeout_ptr = &ts;
        }
        const n = std.posix.kevent(kq, &change, &events, timeout_ptr) catch return false;
        return n > 0;
    }

    fn nextNotificationDeadlineNs(self: *McpServer) ?u64 {
        self.subs_mutex.lock();
        const due_ms = self.subscriptions.nextDueMs();
        self.subs_mutex.unlock();
        const ms = due_ms orelse return null;
        return ms * std.time.ns_per_ms;
    }

    fn emitNotification(ctx: ?*anyopaque, id_json: []const u8, uri: []const u8) bool {
        const self: *McpServer = @ptrCast(@alignCast(ctx.?));
        const escaped_uri = jsonEscape(self.allocator, uri) catch return false;
        defer self.allocator.free(escaped_uri);
        const line = std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/resources/updated\",\"params\":{{\"_meta\":{{\"io.modelcontextprotocol/subscriptionId\":{s}}},\"uri\":\"{s}\"}}}}", .{ id_json, escaped_uri }) catch return false;
        defer self.allocator.free(line);
        self.enqueueOutput(line, true, false) catch return false;
        return true;
    }

    fn processDueNotifications(self: *McpServer) !void {
        const now_ms: u64 = @intCast(nowNs() / std.time.ns_per_ms);
        self.subs_mutex.lock();
        const ok = self.subscriptions.drainDue(now_ms, self, emitNotification);
        self.subs_mutex.unlock();
        if (!ok and self.outputFailed()) return error.BrokenPipe;
    }

    const WaitResult = struct { stdin_ready: bool = false, wake_ready: bool = false };
    fn waitReadable(self: *McpServer, timeout_ns: ?u64) WaitResult {
        var result = WaitResult{};
        const wake_fd = self.wake_read_fd orelse return result;
        const stdin_fd = self.stdin.handle;
        const kq = std.posix.kqueue() catch return result;
        defer std.posix.close(kq);
        var changes = [_]std.posix.Kevent{
            .{
                .ident = @intCast(stdin_fd),
                .filter = std.c.EVFILT.READ,
                .flags = std.c.EV.ADD,
                .fflags = 0,
                .data = 0,
                .udata = 0,
            },
            .{
                .ident = @intCast(wake_fd),
                .filter = std.c.EVFILT.READ,
                .flags = std.c.EV.ADD,
                .fflags = 0,
                .data = 0,
                .udata = 1,
            },
        };
        var events: [2]std.posix.Kevent = undefined;
        var ts: std.posix.timespec = undefined;
        var timeout_ptr: ?*const std.posix.timespec = null;
        if (timeout_ns) |ns| {
            const secs = ns / std.time.ns_per_s;
            ts = .{
                .sec = @intCast(secs),
                .nsec = @intCast(ns - secs * std.time.ns_per_s),
            };
            timeout_ptr = &ts;
        }
        const n = std.posix.kevent(kq, &changes, &events, timeout_ptr) catch return result;
        for (events[0..n]) |ev| {
            if (ev.udata == 0) result.stdin_ready = true;
            if (ev.udata == 1) result.wake_ready = true;
        }
        return result;
    }

    fn extractLine(allocator: std.mem.Allocator, leftover: *std.ArrayList(u8)) !?[]u8 {
        const pos = std.mem.indexOfScalar(u8, leftover.items, '\n') orelse return null;
        var line = leftover.items[0..pos];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        const owned = try allocator.dupe(u8, line);
        const rest = leftover.items.len - (pos + 1);
        if (rest > 0) std.mem.copyForwards(u8, leftover.items[0..rest], leftover.items[pos + 1 ..]);
        leftover.items.len = rest;
        return owned;
    }

    fn serverHelperEvent(ctx: ?*anyopaque, endpoint_id: []const u8, line: []const u8) void {
        const self: *McpServer = @ptrCast(@alignCast(ctx.?));
        self.onHelperEvent(endpoint_id, line);
    }

    fn serverHelperDisconnect(ctx: ?*anyopaque, endpoint_id: []const u8) void {
        const self: *McpServer = @ptrCast(@alignCast(ctx.?));
        self.onHelperDisconnect(endpoint_id);
    }

    fn onHelperEvent(self: *McpServer, endpoint_id: []const u8, line: []const u8) void {
        if (line.len > 64 * 1024) return;
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const parsed = std.json.parseFromSliceLeaky(JsonValue, arena.allocator(), line, .{
            .ignore_unknown_fields = true,
        }) catch return;
        if (parsed != .object) return;
        const root = parsed.object;
        const schema_val = root.get("schema") orelse return;
        if (schema_val != .string or !std.mem.eql(u8, schema_val.string, "desktop.event.v1")) return;
        const event_val = root.get("event") orelse return;
        if (event_val != .string) return;
        const event_kind = subscriptions_mod.eventKindFromName(event_val.string) orelse return;
        var window_id: ?[]const u8 = null;
        if (event_kind == .ui_changed) {
            if (root.get("data")) |data| {
                if (data == .object) {
                    if (data.object.get("window_id")) |wid| {
                        if (wid == .string and wid.string.len > 0 and wid.string.len <= 64)
                            window_id = wid.string;
                    }
                }
            }
        }
        const now_ms: u64 = @intCast(nowNs() / std.time.ns_per_ms);
        self.subs_mutex.lock();
        const changed = self.subscriptions.markEvent(endpoint_id, event_kind, window_id, now_ms);
        self.subs_mutex.unlock();
        if (changed) self.wake();
    }

    fn onHelperDisconnect(self: *McpServer, endpoint_id: []const u8) void {
        const now_ms: u64 = @intCast(nowNs() / std.time.ns_per_ms);
        self.subs_mutex.lock();
        const changed = self.subscriptions.markEndpointStale(endpoint_id, now_ms);
        self.subs_mutex.unlock();
        if (changed) {
            log.warn("helper event stream dropped for {s}; marking subscriptions stale", .{endpoint_id});
            self.wake();
        }
    }

    fn registerHelperEvents(self: *McpServer) void {
        helper_mod.setEventCallback(.{
            .ctx = self,
            .on_event = serverHelperEvent,
            .on_disconnect = serverHelperDisconnect,
        });
    }

    pub fn run(self: *McpServer) !void {
        try self.ensureWakePipe();
        try self.startOutputWriter();
        defer self.stopOutputWriter();
        self.registerHelperEvents();
        defer helper_mod.setEventCallback(null);

        var leftover: std.ArrayList(u8) = .empty;
        defer leftover.deinit(self.allocator);
        var read_buf: [8192]u8 = undefined;
        var stdin_open = true;
        // kqueue on pipes/sockets reports EOF reliably; regular files and
        // character devices such as /dev/null are read directly so EOF is
        // observed without waiting on an unsupported knote.
        const stdin_direct_read = blk: {
            const st = std.posix.fstat(self.stdin.handle) catch break :blk false;
            break :blk !(std.posix.S.ISFIFO(st.mode) or
                std.posix.S.ISSOCK(st.mode));
        };

        while (true) {
            if (self.outputFailed()) break;
            try self.processDueNotifications();
            if (try extractLine(self.allocator, &leftover)) |line| {
                defer self.allocator.free(line);
                self.processLine(line) catch |err| {
                    if (err == error.BrokenPipe) break;
                    log.err("request handling error: {}", .{err});
                };
                continue;
            }
            if (leftover.items.len > max_input_line_bytes) {
                log.err("input line exceeds {d} bytes; dropping buffer", .{max_input_line_bytes});
                leftover.clearRetainingCapacity();
            }
            if (!stdin_open) break;
            if (stdin_direct_read) {
                if (self.stdin.read(&read_buf)) |n| {
                    if (n == 0) {
                        stdin_open = false;
                    } else {
                        try leftover.appendSlice(self.allocator, read_buf[0..n]);
                    }
                } else |_| {
                    stdin_open = false;
                }
                continue;
            }
            var timeout_ns: ?u64 = null;
            if (self.nextNotificationDeadlineNs()) |due_ns| {
                const now = nowNs();
                timeout_ns = if (due_ns > now) due_ns - now else 1;
            }
            const ready = self.waitReadable(timeout_ns);
            if (ready.wake_ready) self.drainWake();
            if (ready.stdin_ready) {
                if (self.stdin.read(&read_buf)) |n| {
                    if (n == 0) {
                        stdin_open = false;
                    } else {
                        try leftover.appendSlice(self.allocator, read_buf[0..n]);
                    }
                } else |err| {
                    if (err != error.WouldBlock) stdin_open = false;
                }
            }
        }
        self.gracefulCloseSubscriptions();
    }

    fn processLine(self: *McpServer, line: []const u8) !void {
        if (line.len == 0) return;
        const parsed = std.json.parseFromSlice(JsonValue, self.allocator, line, .{
            .ignore_unknown_fields = true,
        }) catch |err| {
            log.err("JSON parse error: {}", .{err});
            try self.sendError(null, -32700, "Parse error");
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            try self.sendError(null, -32600, "Invalid Request");
            return;
        }
        const obj = parsed.value.object;
        const method_val = obj.get("method") orelse {
            try self.sendError(null, -32600, "Missing method");
            return;
        };
        if (method_val != .string) {
            try self.sendError(null, -32600, "Method must be a string");
            return;
        }
        const method = method_val.string;
        const id = obj.get("id");
        const params = obj.get("params");

        self.stateless = false;
        defer self.stateless = false;

        // Notifications never receive a JSON-RPC response, even when they
        // carry partial modern _meta fields; process their side effect only.
        if (id == null) {
            if (std.mem.eql(u8, method, "notifications/cancelled")) {
                try self.handleCancelNotification(params);
            } else if (std.mem.eql(u8, method, "initialized") or
                std.mem.eql(u8, method, "notifications/initialized"))
            {
                self.initialized = true;
            }
            return;
        }

        var meta_present = false;
        if (params) |p| {
            if (p == .object) {
                if (p.object.get("_meta")) |meta| {
                    if (meta == .object and
                        meta.object.get("io.modelcontextprotocol/protocolVersion") != null)
                        meta_present = true;
                }
            }
        }
        if (meta_present) {
            if (!try self.validateStatelessRequest(id, params.?)) return;
            self.stateless = true;
        }

        if (self.stateless) {
            if (std.mem.eql(u8, method, "initialize") or
                std.mem.eql(u8, method, "ping") or
                std.mem.eql(u8, method, "logging/setLevel") or
                std.mem.eql(u8, method, "resources/subscribe") or
                std.mem.eql(u8, method, "resources/unsubscribe"))
            {
                try self.sendError(id, -32601, "Method not found");
                return;
            }
            if (std.mem.eql(u8, method, "notifications/cancelled")) {
                try self.handleCancelNotification(params);
                return;
            }
            if (std.mem.eql(u8, method, "notifications/initialized")) return;
            if (std.mem.eql(u8, method, "server/discover")) {
                try self.handleDiscover(id);
            } else if (std.mem.eql(u8, method, "tools/list")) {
                try self.handleToolsList(id);
            } else if (std.mem.eql(u8, method, "tools/call")) {
                try self.handleToolsCall(id, params);
            } else if (std.mem.eql(u8, method, "resources/list")) {
                try self.handleResourcesList(id);
            } else if (std.mem.eql(u8, method, "resources/templates/list")) {
                try self.handleResourcesTemplatesList(id);
            } else if (std.mem.eql(u8, method, "resources/read")) {
                try self.handleResourcesRead(id, params);
            } else if (std.mem.eql(u8, method, "subscriptions/listen")) {
                try self.handleSubscriptionsListen(id, params);
            } else if (id != null) {
                try self.sendError(id, -32601, "Method not found");
            }
            return;
        }

        if (std.mem.eql(u8, method, "server/discover") or
            std.mem.eql(u8, method, "subscriptions/listen"))
        {
            if (id != null) try self.sendError(id, -32601, "Method not found");
            return;
        }
        if (std.mem.eql(u8, method, "initialize")) {
            try self.handleInitialize(id, params);
        } else if (std.mem.eql(u8, method, "initialized")) {
            self.initialized = true;
        } else if (std.mem.eql(u8, method, "ping")) {
            try self.sendResult(id, .{ .object = std.json.ObjectMap.init(self.allocator) });
        } else if (std.mem.eql(u8, method, "tools/list")) {
            try self.handleToolsList(id);
        } else if (std.mem.eql(u8, method, "tools/call")) {
            try self.handleToolsCall(id, params);
        } else if (std.mem.eql(u8, method, "resources/list")) {
            try self.handleResourcesList(id);
        } else if (std.mem.eql(u8, method, "resources/templates/list")) {
            try self.handleResourcesTemplatesList(id);
        } else if (std.mem.eql(u8, method, "resources/read")) {
            try self.handleResourcesRead(id, params);
        } else if (std.mem.eql(u8, method, "notifications/cancelled")) {
            try self.handleCancelNotification(params);
        } else if (id != null) {
            try self.sendError(id, -32601, "Method not found");
        }
    }

    fn validateStatelessRequest(self: *McpServer, id: ?JsonValue, params: JsonValue) !bool {
        if (params != .object) {
            try self.sendError(id, -32602, "Invalid params");
            return false;
        }
        const meta_val = params.object.get("_meta") orelse {
            try self.sendError(id, -32602, "Invalid params: missing _meta");
            return false;
        };
        if (meta_val != .object) {
            try self.sendError(id, -32602, "Invalid params: _meta must be an object");
            return false;
        }
        const meta = meta_val.object;
        const pv_val = meta.get("io.modelcontextprotocol/protocolVersion") orelse {
            try self.sendError(id, -32602, "Invalid params: missing _meta.io.modelcontextprotocol/protocolVersion");
            return false;
        };
        if (pv_val != .string or pv_val.string.len == 0) {
            try self.sendError(id, -32602, "Invalid params: _meta.io.modelcontextprotocol/protocolVersion must be a string");
            return false;
        }
        if (!std.mem.eql(u8, pv_val.string, stateless_protocol_version)) {
            const escaped = try jsonEscape(self.allocator, pv_val.string);
            defer self.allocator.free(escaped);
            const data = try std.fmt.allocPrint(self.allocator, "{{\"supported\":[\"{s}\"],\"requested\":\"{s}\"}}", .{ stateless_protocol_version, escaped });
            defer self.allocator.free(data);
            try self.sendErrorData(id, -32022, "Unsupported protocol version", data);
            return false;
        }
        const cc_val = meta.get("io.modelcontextprotocol/clientCapabilities") orelse {
            try self.sendError(id, -32602, "Invalid params: missing _meta.io.modelcontextprotocol/clientCapabilities");
            return false;
        };
        if (cc_val != .object) {
            try self.sendError(id, -32602, "Invalid params: _meta.io.modelcontextprotocol/clientCapabilities must be an object");
            return false;
        }
        if (meta.get("io.modelcontextprotocol/clientInfo")) |ci| {
            if (ci != .object) {
                try self.sendError(id, -32602, "Invalid params: _meta.io.modelcontextprotocol/clientInfo must be an object");
                return false;
            }
            const name_val = ci.object.get("name") orelse {
                try self.sendError(id, -32602, "Invalid params: clientInfo.name is required");
                return false;
            };
            const ver_val = ci.object.get("version") orelse {
                try self.sendError(id, -32602, "Invalid params: clientInfo.version is required");
                return false;
            };
            if (name_val != .string or name_val.string.len == 0 or
                ver_val != .string or ver_val.string.len == 0)
            {
                try self.sendError(id, -32602, "Invalid params: clientInfo.name and version must be non-empty strings");
                return false;
            }
            cal.setClientIdentity(name_val.string, ver_val.string);
        }
        return true;
    }

    fn handleDiscover(self: *McpServer, id: ?JsonValue) !void {
        const id_str = try self.formatId(id);
        defer self.allocator.free(id_str);
        const escaped_instructions = try jsonEscape(self.allocator, self.instructionsText());
        defer self.allocator.free(escaped_instructions);
        const subscribe = tools_mod.anyWinMCPEndpointConfigured();
        const response = try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"resultType\":\"complete\",\"supportedVersions\":[\"{s}\"],\"capabilities\":{{\"tools\":{{}},\"resources\":{{\"subscribe\":{s},\"listChanged\":false}}}},\"instructions\":\"{s}\",\"ttlMs\":0,\"cacheScope\":\"private\",\"_meta\":{{\"io.modelcontextprotocol/serverInfo\":{{\"name\":\"{s}\",\"version\":\"{s}\"}}}}}}}}", .{
            id_str,
            stateless_protocol_version,
            if (subscribe) "true" else "false",
            escaped_instructions,
            server_name,
            server_version,
        });
        defer self.allocator.free(response);
        try self.writeLine(response);
    }

    fn setAgentEventMask(self: *McpServer, endpoint_id: []const u8, mask: u8) void {
        if (mask == 0) {
            if (self.agent_event_masks.fetchRemove(endpoint_id)) |kv| {
                self.allocator.free(kv.key);
            }
            return;
        }
        if (self.agent_event_masks.getPtr(endpoint_id)) |ptr| {
            ptr.* = mask;
            return;
        }
        const key = self.allocator.dupe(u8, endpoint_id) catch return;
        self.agent_event_masks.put(key, mask) catch {
            self.allocator.free(key);
        };
    }

    fn syncOneEndpointMask(self: *McpServer, endpoint_id: []const u8, mask: u8, deadline_ns: u64) bool {
        const old = self.agent_event_masks.get(endpoint_id) orelse 0;
        if (old == mask) return true;
        tools_mod.syncEndpointEventSubscription(self.allocator, endpoint_id, mask, deadline_ns) catch |err| {
            log.warn("failed to sync agent event subscription for {s} (mask {d}): {}", .{ endpoint_id, mask, err });
            return false;
        };
        self.setAgentEventMask(endpoint_id, mask);
        return true;
    }

    fn reconcileAgentSubscriptions(self: *McpServer, budget_ns: u64) void {
        const deadline = nowNs() + budget_ns;
        const Entry = struct { id: []u8, mask: u8 };
        var entries: std.ArrayList(Entry) = .empty;
        defer {
            for (entries.items) |entry| self.allocator.free(entry.id);
            entries.deinit(self.allocator);
        }
        self.subs_mutex.lock();
        const ids = self.subscriptions.collectEndpointIds(self.allocator) catch {
            self.subs_mutex.unlock();
            return;
        };
        defer {
            for (ids) |id| self.allocator.free(id);
            self.allocator.free(ids);
        }
        for (ids) |id| {
            const mask = self.subscriptions.endpointEventMask(id);
            const copy = self.allocator.dupe(u8, id) catch continue;
            entries.append(self.allocator, .{ .id = copy, .mask = mask }) catch {
                self.allocator.free(copy);
            };
        }
        self.subs_mutex.unlock();
        for (entries.items) |entry| {
            _ = self.syncOneEndpointMask(entry.id, entry.mask, deadline);
        }
        var stale: std.ArrayList([]u8) = .empty;
        defer {
            for (stale.items) |id| self.allocator.free(id);
            stale.deinit(self.allocator);
        }
        var it = self.agent_event_masks.iterator();
        while (it.next()) |map_entry| {
            var present = false;
            for (entries.items) |entry| {
                if (std.mem.eql(u8, entry.id, map_entry.key_ptr.*)) {
                    present = true;
                    break;
                }
            }
            if (!present) {
                const copy = self.allocator.dupe(u8, map_entry.key_ptr.*) catch continue;
                stale.append(self.allocator, copy) catch self.allocator.free(copy);
            }
        }
        for (stale.items) |id| {
            _ = self.syncOneEndpointMask(id, 0, deadline);
        }
    }

    fn handleCancelNotification(self: *McpServer, params: ?JsonValue) !void {
        const p = params orelse return;
        if (p != .object) return;
        const req_id = p.object.get("requestId") orelse return;
        const id_json = try self.formatId(req_id);
        defer self.allocator.free(id_json);
        var removed = false;
        self.subs_mutex.lock();
        removed = self.subscriptions.remove(id_json);
        self.subs_mutex.unlock();
        if (removed) self.reconcileAgentSubscriptions(subscription_setup_budget_ns);
    }

    fn handleSubscriptionsListen(self: *McpServer, id: ?JsonValue, params: ?JsonValue) !void {
        if (id == null) return;
        const p = params orelse {
            try self.sendError(id, -32602, "Missing params");
            return;
        };
        if (p != .object) {
            try self.sendError(id, -32602, "Params must be an object");
            return;
        }
        const filter_val = p.object.get("notifications") orelse {
            try self.sendError(id, -32602, "Missing notifications filter");
            return;
        };
        if (filter_val != .object) {
            try self.sendError(id, -32602, "notifications must be an object");
            return;
        }
        const filter = filter_val.object;
        for ([_][]const u8{ "toolsListChanged", "promptsListChanged", "resourcesListChanged" }) |key| {
            if (filter.get(key)) |v| {
                if (v != .bool) {
                    try self.sendError(id, -32602, "Invalid notifications filter field");
                    return;
                }
            }
        }

        var requested_uris: std.ArrayList([]const u8) = .empty;
        defer requested_uris.deinit(self.allocator);
        if (filter.get("resourceSubscriptions")) |rs| {
            if (rs != .array) {
                try self.sendError(id, -32602, "resourceSubscriptions must be an array");
                return;
            }
            if (rs.array.items.len > subscriptions_mod.max_uris_per_subscription) {
                try self.sendError(id, -32602, "Too many resource subscriptions");
                return;
            }
            for (rs.array.items) |item| {
                if (item != .string) {
                    try self.sendError(id, -32602, "resourceSubscriptions entries must be strings");
                    return;
                }
                if (item.string.len == 0 or item.string.len > 4096) continue;
                var duplicate = false;
                for (requested_uris.items) |existing| {
                    if (std.mem.eql(u8, existing, item.string)) {
                        duplicate = true;
                        break;
                    }
                }
                if (!duplicate) try requested_uris.append(self.allocator, item.string);
            }
        }

        const id_json = try self.formatId(id);
        defer self.allocator.free(id_json);
        self.subs_mutex.lock();
        const duplicate_active = self.subscriptions.hasId(id_json);
        const active_count = self.subscriptions.count();
        self.subs_mutex.unlock();
        if (duplicate_active) {
            try self.sendError(id, -32602, "Subscription id is already active");
            return;
        }
        if (active_count >= subscriptions_mod.max_subscriptions) {
            try self.sendError(id, -32602, "Too many active subscriptions");
            return;
        }

        const deadline = nowNs() + subscription_setup_budget_ns;
        const ProbeEntry = struct { endpoint_id: []const u8, support: tools_mod.NotificationSupport };
        var probes: std.ArrayList(ProbeEntry) = .empty;
        defer probes.deinit(self.allocator);
        const Candidate = struct {
            uri: []const u8,
            endpoint_id: []const u8,
            kind: subscriptions_mod.Kind,
            window_id: ?[]u8,
            needed_mask: u8,
            keep: bool = true,
        };
        var candidates: std.ArrayList(Candidate) = .empty;
        defer {
            for (candidates.items) |c| {
                if (c.window_id) |w| self.allocator.free(w);
            }
            candidates.deinit(self.allocator);
        }

        for (requested_uris.items) |uri| {
            const target = tools_mod.parseSubscriptionUri(self.allocator, uri) catch continue;
            var support: tools_mod.NotificationSupport = .{};
            var found_probe = false;
            for (probes.items) |pe| {
                if (std.mem.eql(u8, pe.endpoint_id, target.endpoint_id)) {
                    support = pe.support;
                    found_probe = true;
                    break;
                }
            }
            if (!found_probe) {
                support = tools_mod.probeEndpointNotificationSupport(self.allocator, target.endpoint_id, deadline) catch .{};
                probes.append(self.allocator, .{ .endpoint_id = target.endpoint_id, .support = support }) catch {};
            }
            const needed = subscriptions_mod.neededEventMask(target.kind);
            if (!support.supported or needed == 0 or
                (needed & support.events_mask) != needed)
            {
                if (target.window_id) |w| self.allocator.free(w);
                continue;
            }
            candidates.append(self.allocator, .{
                .uri = uri,
                .endpoint_id = target.endpoint_id,
                .kind = target.kind,
                .window_id = target.window_id,
                .needed_mask = needed,
            }) catch {
                if (target.window_id) |w| self.allocator.free(w);
                continue;
            };
        }

        const EpPending = struct { id: []const u8, mask: u8, desired: u8 = 0, ok: bool = false };
        var ep_pending: std.ArrayList(EpPending) = .empty;
        defer ep_pending.deinit(self.allocator);
        for (candidates.items) |c| {
            var found = false;
            for (ep_pending.items) |*ep| {
                if (std.mem.eql(u8, ep.id, c.endpoint_id)) {
                    ep.mask |= c.needed_mask;
                    found = true;
                    break;
                }
            }
            if (!found) {
                ep_pending.append(self.allocator, .{ .id = c.endpoint_id, .mask = c.needed_mask }) catch {};
            }
        }
        for (ep_pending.items) |*ep| {
            self.subs_mutex.lock();
            const old_mask = self.subscriptions.endpointEventMask(ep.id);
            self.subs_mutex.unlock();
            ep.desired = old_mask | ep.mask;
            if (tools_mod.syncEndpointEventSubscription(self.allocator, ep.id, ep.desired, deadline)) |_| {
                ep.ok = true;
                self.setAgentEventMask(ep.id, ep.desired);
            } else |err| {
                log.warn("failed to subscribe agent events for {s}: {}", .{ ep.id, err });
            }
        }
        for (candidates.items) |*c| {
            var ok = false;
            for (ep_pending.items) |ep| {
                if (ep.ok and std.mem.eql(u8, ep.id, c.endpoint_id)) {
                    ok = true;
                    break;
                }
            }
            c.keep = ok;
        }

        var accepted_buf: [subscriptions_mod.max_uris_per_subscription]subscriptions_mod.AcceptedUri = undefined;
        var accepted_count: usize = 0;
        for (candidates.items) |c| {
            if (!c.keep) continue;
            if (accepted_count >= accepted_buf.len) break;
            accepted_buf[accepted_count] = .{
                .uri = c.uri,
                .endpoint_id = c.endpoint_id,
                .kind = c.kind,
                .window_id = c.window_id,
            };
            accepted_count += 1;
        }
        self.subs_mutex.lock();
        const add_result = self.subscriptions.add(id_json, accepted_buf[0..accepted_count]);
        self.subs_mutex.unlock();
        if (add_result) |_| {} else |err| {
            self.reconcileAgentSubscriptions(subscription_setup_budget_ns);
            if (err == error.TooManySubscriptions)
                try self.sendError(id, -32602, "Too many active subscriptions")
            else
                try self.sendError(id, -32603, "Failed to register subscription");
            return;
        }

        var filter_out: std.ArrayList(u8) = .empty;
        defer filter_out.deinit(self.allocator);
        if (accepted_count == 0) {
            try filter_out.appendSlice(self.allocator, "{}");
        } else {
            try filter_out.appendSlice(self.allocator, "{\"resourceSubscriptions\":[");
            var first = true;
            for (candidates.items) |c| {
                if (!c.keep) continue;
                if (!first) try filter_out.append(self.allocator, ',');
                first = false;
                const escaped = try jsonEscape(self.allocator, c.uri);
                defer self.allocator.free(escaped);
                try filter_out.append(self.allocator, '"');
                try filter_out.appendSlice(self.allocator, escaped);
                try filter_out.append(self.allocator, '"');
            }
            try filter_out.appendSlice(self.allocator, "]}");
        }
        const ack = try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\",\"params\":{{\"_meta\":{{\"io.modelcontextprotocol/subscriptionId\":{s}}},\"notifications\":{s}}}}}", .{ id_json, filter_out.items });
        defer self.allocator.free(ack);
        self.writeLine(ack) catch |err| {
            self.subs_mutex.lock();
            _ = self.subscriptions.remove(id_json);
            self.subs_mutex.unlock();
            self.reconcileAgentSubscriptions(subscription_setup_budget_ns);
            return err;
        };
    }

    fn gracefulCloseSubscriptions(self: *McpServer) void {
        const ids_opt: ?[][]u8 = blk: {
            self.subs_mutex.lock();
            defer self.subs_mutex.unlock();
            break :blk self.subscriptions.collectIds(self.allocator) catch null;
        };
        defer if (ids_opt) |ids| {
            for (ids) |id| self.allocator.free(id);
            self.allocator.free(ids);
        };
        if (ids_opt) |ids| {
            for (ids) |id_json| {
                const completion = std.mem.concat(self.allocator, u8, &.{
                    "{\"jsonrpc\":\"2.0\",\"id\":",
                    id_json,
                    ",\"result\":{\"resultType\":\"complete\",\"_meta\":{\"io.modelcontextprotocol/serverInfo\":{\"name\":\"",
                    server_name,
                    "\",\"version\":\"",
                    server_version,
                    "\"},\"io.modelcontextprotocol/subscriptionId\":",
                    id_json,
                    "}}}",
                }) catch continue;
                defer self.allocator.free(completion);
                self.writeLine(completion) catch {};
                const cancelled = std.mem.concat(self.allocator, u8, &.{
                    "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":",
                    id_json,
                    ",\"reason\":\"server shutdown\"}}",
                }) catch continue;
                defer self.allocator.free(cancelled);
                self.writeLine(cancelled) catch {};
            }
        }
        self.subs_mutex.lock();
        self.subscriptions.deinit();
        self.subscriptions = subscriptions_mod.State.init(self.allocator);
        self.subs_mutex.unlock();
        self.reconcileAgentSubscriptions(2 * std.time.ns_per_s);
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

        const instructions = self.instructionsText();
        const escaped_instructions = try jsonEscape(self.allocator, instructions);
        defer self.allocator.free(escaped_instructions);

        const response = try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{{\"tools\":{{}}," ++
            "\"resources\":{{\"subscribe\":false,\"listChanged\":false}}}},\"serverInfo\":{{\"name\":\"{s}\",\"version\":\"{s}\"}},\"instructions\":\"{s}\"}}}}", .{ id_str, server_name, server_version, escaped_instructions });
        defer self.allocator.free(response);

        try self.writeLine(response);
    }

    fn instructionsText(self: *McpServer) []const u8 {
        const instructions_reliability =
            "\n\nIMPORTANT — Interaction Strategy:\n" ++
            "1. Prefer keyboard navigation (Alt+Tab, Win+R, Tab, Enter, F6, Alt+D, Escape) over clicks — keys are always reliable.\n" ++
            "2. Before clicking, verify which window has focus via vnc_active_window.\n" ++
            "4. Use vnc_ocr_region to verify text content at coordinates before acting on assumptions.\n" ++
            "5. For window switching, use Alt+Tab or vnc_set_active_window — do NOT click taskbar buttons by guessing.\n" ++
            "9. vnc_ui_click_element / vnc_ui_element_text match names EXACTLY by default (pass match=\"substring\" for case-insensitive partial match). " ++
            "If multiple elements match, the tools act on nothing and return the match count plus candidate bounding rects — retry with index (0-based) or click a candidate rect's center via vnc_click.\n" ++
            "10. Helper tools (vnc_run_command, vnc_window_list, vnc_active_window, vnc_screen_info, vnc_ocr_region, vnc_list_processes, vnc_list_services, vnc_registry_read) provide authoritative system state — prefer them over visual guessing.\n" ++
            "11. Read-only browser views are desktop://{endpoint}/browser/... MCP resources (use resources/list and resources/templates/list). Former read-only tool names map as follows: vnc_browser_state -> /browser/marionette; vnc_browser_screenshot -> /browser/marionette/screenshot or /browser/elements/{handle}/screenshot; vnc_browser_find -> /browser/elements?value=...; vnc_browser_text -> /browser/elements/{handle}/text; vnc_browser_console -> /browser/console; vnc_browser_network -> /browser/network, /browser/network/{seq} or /browser/network/resource/{resource_id}; vnc_browser_dom -> /browser/dom?selector=... . Prefix each path with desktop://{endpoint}. Browser action tools remain tools: vnc_browser (action navigate/click/type/reset), vnc_browser_eval, vnc_browser_devtools_eval and vnc_browser_devtools; tools/call still accepts the legacy read-only tool names.\n" ++
            "12. Use vnc_batch for ordered multi-step tool sequences (up to 32 steps, optional wait_ms, stop_on_error default true, max 4 returned images); nested vnc_batch and vnc_calibrate are rejected.";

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

        return if (calibrated) instructions_calibrated else instructions_uncalibrated;
    }

    fn handleToolsList(self: *McpServer, id: ?JsonValue) !void {
        const tools_json = @embedFile("tools_schema.json");

        const id_str = try self.formatId(id);
        defer self.allocator.free(id_str);

        // Descriptions are tailored per client: spatial tools carry a clause
        // reflecting THIS client's calibration state (calibration notes in
        // static text describe generic behavior; the clause carries state).
        const prefix = self.resultTypePrefix();
        const meta = self.resultMetaSuffix();
        const cache = self.resultCacheSuffix();
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, tools_json, .{}) catch {
            const fallback = try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{{s}\"tools\":{s}{s}{s}}}}}", .{ id_str, prefix, tools_json, meta, cache });
            defer self.allocator.free(fallback);
            try self.writeLine(fallback);
            return;
        };
        defer parsed.deinit();
        // Tailored strings join the parse arena so they are freed with the tree.
        tools_mod.tailorDescriptions(parsed.arena.allocator(), &parsed.value) catch {};

        const response = try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{{s}\"tools\":{f}{s}{s}}}}}", .{ id_str, prefix, std.json.fmt(parsed.value, .{}), meta, cache });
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
        const deadline = nowNs() + timeout_ns;
        // Reserve a short interval before the hard timeout for a multi-step
        // tool to stop between steps and return a tool-specific outcome.
        const budget_margin_ns = @min(500 * std.time.ns_per_ms, timeout_ns / 4);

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
        const wake_target: ?*McpServer = if (self.wake_read_fd != null) self else null;
        const tool_ctx = try backing.create(ToolCtx);
        tool_ctx.* = .{ .arena = std.heap.ArenaAllocator.init(backing), .name = undefined };
        tool_ctx.cancel.deadline_ns = deadline - budget_margin_ns;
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
            fn run(ctx: *ToolCtx, h: @TypeOf(handler), b: std.mem.Allocator, wake_srv: ?*McpServer) void {
                tools_mod.beginCallTracking(&ctx.cancel);
                const a = ctx.arena.allocator();
                ctx.value = h(a, ctx.name, ctx.arguments) catch |err| blk: {
                    ctx.err_msg = std.fmt.allocPrint(a, "Tool error: {}", .{err}) catch "Tool error (unknown)";
                    break :blk null;
                };
                const completed = ctx.state.cmpxchgStrong(ToolCtx.running, ToolCtx.done, .acq_rel, .acquire) == null;
                if (wake_srv) |srv| srv.wake();
                if (!completed) {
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
        }.run, .{ tool_ctx, handler, backing, wake_target }) catch {
            tool_ctx.destroy(backing);
            try self.sendToolError(id, "Failed to spawn tool thread");
            return;
        };

        var timed_out = false;
        var frame_in_progress_at_timeout = false;
        while (tool_ctx.state.load(.acquire) == ToolCtx.running) {
            const now = nowNs();
            if (now >= deadline) {
                timed_out = true;
                log.warn("tool call '{s}' timed out after {d}s — interrupting", .{ name, timeout_ns / std.time.ns_per_s });

                // Cancel this request only: shut down the sockets the worker
                // tracked for this call, so its blocked I/O ends without
                // touching other sessions' connections. The worker's error
                // paths close the sockets and unwind.
                tool_ctx.cancel.shutdownAll();
                frame_in_progress_at_timeout = tool_ctx.cancel.frame_write_in_progress.load(.acquire);
                break;
            }
            if (self.wake_read_fd != null) {
                var wait_deadline = deadline;
                if (self.nextNotificationDeadlineNs()) |due_ns| {
                    if (due_ns < wait_deadline) wait_deadline = due_ns;
                }
                const now2 = nowNs();
                if (wait_deadline <= now2) {
                    try self.processDueNotifications();
                    continue;
                }
                _ = self.waitWake(wait_deadline - now2);
                self.drainWake();
                self.processDueNotifications() catch {};
            } else {
                std.Thread.sleep(100 * std.time.ns_per_ms);
            }
        }

        // Always join — after shutdown, worker will unblock and exit promptly.
        // Give it a brief grace period, then join unconditionally.
        if (timed_out) {
            // A mux frame writer keeps its independent frame-completion
            // budget after cancellation; do not wait out the grace period
            // when we already know a started frame may still reach the
            // target. Report that unknown-delivery outcome immediately.
            if (!frame_in_progress_at_timeout) {
                const grace_deadline = nowNs() + 5 * std.time.ns_per_s;
                while (tool_ctx.state.load(.acquire) == ToolCtx.running) {
                    if (nowNs() >= grace_deadline) break;
                    std.Thread.sleep(50 * std.time.ns_per_ms);
                }
            }
            if (tool_ctx.state.load(.acquire) == ToolCtx.done) {
                // The worker finished after cancellation (typically with a
                // tool-specific partial outcome). Prefer that result over the
                // generic timeout text.
                thread.join();
                defer tool_ctx.destroy(backing);
                try self.sendToolOutcome(id, tool_ctx.err_msg, tool_ctx.value);
                return;
            }
            const unknown_delivery = frame_in_progress_at_timeout or
                tool_ctx.cancel.delivery_started.load(.acquire);
            var timeout_buf: [256]u8 = undefined;
            const timeout_msg = if (unknown_delivery)
                std.fmt.bufPrint(&timeout_buf, "Tool call timed out after {d} seconds; a request to the target was started and may still be delivered. Verify its effect before retrying.", .{timeout_ns / std.time.ns_per_s}) catch "Tool call timed out; a request to the target may still be delivered. Verify its effect before retrying."
            else
                std.fmt.bufPrint(&timeout_buf, "Tool call timed out after {d} seconds", .{timeout_ns / std.time.ns_per_s}) catch "Tool call timed out";
            // Register before the handoff can complete: the worker's exit
            // path signals finished only after observing the abandoned
            // state, which this increment makes visible. If the worker
            // already finished, the cmpxchg below fails and we undo it.
            tools_mod.detachedWorkerStarted();
            if (tool_ctx.state.cmpxchgStrong(ToolCtx.running, ToolCtx.abandoned, .acq_rel, .acquire) == null) {
                thread.detach(); // Last resort: the worker frees the context when it finishes
                try self.sendToolError(id, timeout_msg);
            } else {
                tools_mod.detachedWorkerFinished();
                thread.join();
                defer tool_ctx.destroy(backing);
                if (tool_ctx.err_msg != null or tool_ctx.value != null) {
                    try self.sendToolOutcome(id, tool_ctx.err_msg, tool_ctx.value);
                } else {
                    try self.sendToolError(id, timeout_msg);
                }
            }
            return;
        }
        thread.join();
        defer tool_ctx.destroy(backing);
        try self.sendToolOutcome(id, tool_ctx.err_msg, tool_ctx.value);
    }

    fn sendToolOutcome(self: *McpServer, id: ?JsonValue, err_msg: ?[]const u8, value: ?JsonValue) !void {
        if (err_msg) |msg| {
            try self.sendToolError(id, msg);
            return;
        }
        if (value) |result| {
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
        if (self.tool_deadline_override_ns) |override| return override;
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
        if (std.mem.eql(u8, name, "vnc_wait_for_window")) {
            var ms: u64 = 10000;
            if (arguments) |args| {
                if (args == .object) {
                    if (args.object.get("timeout_ms")) |t| {
                        ms = switch (t) {
                            .integer => @intCast(@max(1, @min(t.integer, 60000))),
                            .float => @intFromFloat(@max(1.0, @min(t.float, 60000.0))),
                            else => 10000,
                        };
                    }
                }
            }
            return (ms * std.time.ns_per_ms) + (10 * std.time.ns_per_s);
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

        const owned = tools_mod.buildResourceList(self.allocator) catch null;
        defer if (owned) |r| self.allocator.free(r);
        const resources = owned orelse "[]";

        const response = try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{{s}\"resources\":{s}{s}{s}}}}}", .{ id_str, self.resultTypePrefix(), resources, self.resultMetaSuffix(), self.resultCacheSuffix() });
        defer self.allocator.free(response);

        try self.writeLine(response);
    }

    fn handleResourcesTemplatesList(self: *McpServer, id: ?JsonValue) !void {
        const id_str = try self.formatId(id);
        defer self.allocator.free(id_str);

        const owned = tools_mod.buildResourceTemplates(self.allocator) catch null;
        defer if (owned) |r| self.allocator.free(r);
        const templates = owned orelse "[]";

        const response = try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{{s}\"resourceTemplates\":{s}{s}{s}}}}}", .{ id_str, self.resultTypePrefix(), templates, self.resultMetaSuffix(), self.resultCacheSuffix() });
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

        var resource_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer resource_arena.deinit();
        const resource = tools_mod.readResource(resource_arena.allocator(), uri) catch |err| {
            switch (err) {
                error.ResourceNotFound => try self.sendError(id, -32602, "Resource not found"),
                error.ResourceUnavailable => try self.sendError(id, -32602, "Resource unavailable"),
                error.ResourceUnsupported => try self.sendError(id, -32602, "Resource unavailable: endpoint capabilities do not advertise the required WinMCP command"),
                error.ResourceInvalidArgument => try self.sendError(id, -32602, "Invalid argument"),
                error.ResourceStaleRevision => try self.sendError(id, -32602, "Resource unavailable: stale_revision"),
                else => try self.sendError(id, -32603, "Resource read failed"),
            }
            return;
        };

        const id_str = try self.formatId(id);
        defer self.allocator.free(id_str);

        const escaped_uri = try jsonEscape(self.allocator, uri);
        defer self.allocator.free(escaped_uri);
        const prefix = self.resultTypePrefix();
        const meta = self.resultMetaSuffix();
        const cache = self.resultCacheSuffix();

        const response = switch (resource) {
            .image => |img| blk: {
                const escaped_mime = try jsonEscape(self.allocator, img.mime_type);
                defer self.allocator.free(escaped_mime);
                const escaped_meta = try jsonEscape(self.allocator, img.meta_text);
                defer self.allocator.free(escaped_meta);
                const escaped_blob = try jsonEscape(self.allocator, img.base64);
                defer self.allocator.free(escaped_blob);
                break :blk try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{{s}\"contents\":[" ++
                    "{{\"uri\":\"{s}\",\"mimeType\":\"text/plain\",\"text\":\"{s}\"}}," ++
                    "{{\"uri\":\"{s}\",\"mimeType\":\"{s}\",\"blob\":\"{s}\"}}" ++
                    "]{s}{s}}}}}", .{ id_str, prefix, escaped_uri, escaped_meta, escaped_uri, escaped_mime, escaped_blob, meta, cache });
            },
            .text => |txt| blk: {
                const escaped_mime = try jsonEscape(self.allocator, txt.mime_type);
                defer self.allocator.free(escaped_mime);
                const escaped_text = try jsonEscape(self.allocator, txt.body);
                defer self.allocator.free(escaped_text);
                break :blk try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{{s}\"contents\":[" ++
                    "{{\"uri\":\"{s}\",\"mimeType\":\"{s}\",\"text\":\"{s}\"}}" ++
                    "]{s}{s}}}}}", .{ id_str, prefix, escaped_uri, escaped_mime, escaped_text, meta, cache });
            },
        };
        defer self.allocator.free(response);

        try self.writeLine(response);
    }

    fn sendToolResult(self: *McpServer, id: ?JsonValue, content: JsonValue) !void {
        const id_str = try self.formatId(id);
        defer self.allocator.free(id_str);

        // Serialize the content value to JSON
        const content_json = try std.fmt.allocPrint(self.allocator, "{f}", .{std.json.fmt(content, .{})});
        defer self.allocator.free(content_json);

        const response = if (self.stateless) blk: {
            const inner = if (content_json.len >= 2) content_json[1 .. content_json.len - 1] else "";
            const result = try std.fmt.allocPrint(self.allocator, "{{{s}{s}{s}}}", .{ self.resultTypePrefix(), inner, self.resultMetaSuffix() });
            defer self.allocator.free(result);
            break :blk try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{ id_str, result });
        } else try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{ id_str, content_json });
        defer self.allocator.free(response);

        try self.writeLine(response);
    }

    fn sendToolError(self: *McpServer, id: ?JsonValue, message: []const u8) !void {
        const id_str = try self.formatId(id);
        defer self.allocator.free(id_str);

        // Escape message for JSON string
        const escaped = try jsonEscape(self.allocator, message);
        defer self.allocator.free(escaped);

        const result = if (self.stateless)
            try std.fmt.allocPrint(self.allocator, "{{{s}\"content\":[{{\"type\":\"text\",\"text\":\"{s}\"}}],\"isError\":true{s}}}", .{ self.resultTypePrefix(), escaped, self.resultMetaSuffix() })
        else
            try std.fmt.allocPrint(self.allocator, "{{\"content\":[{{\"type\":\"text\",\"text\":\"{s}\"}}],\"isError\":true}}", .{escaped});
        defer self.allocator.free(result);
        const response = try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{ id_str, result });
        defer self.allocator.free(response);

        try self.writeLine(response);
    }

    fn sendError(self: *McpServer, id: ?JsonValue, code: i32, message: []const u8) !void {
        const id_str = try self.formatId(id);
        defer self.allocator.free(id_str);
        const escaped = try jsonEscape(self.allocator, message);
        defer self.allocator.free(escaped);

        const response = try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":\"{s}\"}}}}", .{ id_str, code, escaped });
        defer self.allocator.free(response);

        try self.writeLine(response);
    }

    fn sendErrorData(self: *McpServer, id: ?JsonValue, code: i32, message: []const u8, data_json: []const u8) !void {
        const id_str = try self.formatId(id);
        defer self.allocator.free(id_str);
        const escaped = try jsonEscape(self.allocator, message);
        defer self.allocator.free(escaped);
        const response = try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":\"{s}\",\"data\":{s}}}}}", .{ id_str, code, escaped, data_json });
        defer self.allocator.free(response);
        try self.writeLine(response);
    }

    pub fn sendResult(self: *McpServer, id: ?JsonValue, result: JsonValue) !void {
        const id_str = try self.formatId(id);
        defer self.allocator.free(id_str);

        const result_json = try std.fmt.allocPrint(self.allocator, "{f}", .{std.json.fmt(result, .{})});
        defer self.allocator.free(result_json);
        const result_out = if (self.stateless) blk: {
            const inner = if (result_json.len >= 2) result_json[1 .. result_json.len - 1] else "";
            break :blk try std.fmt.allocPrint(self.allocator, "{{{s}{s}{s}}}", .{ self.resultTypePrefix(), inner, self.resultMetaSuffix() });
        } else try self.allocator.dupe(u8, result_json);
        defer self.allocator.free(result_out);

        const response = try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{ id_str, result_out });
        defer self.allocator.free(response);

        try self.writeLine(response);
    }

    fn formatId(self: *McpServer, id: ?JsonValue) ![]u8 {
        if (id) |val| {
            switch (val) {
                .integer => |i| return try std.fmt.allocPrint(self.allocator, "{d}", .{i}),
                .string => |s| {
                    const escaped = try jsonEscape(self.allocator, s);
                    defer self.allocator.free(escaped);
                    return try std.fmt.allocPrint(self.allocator, "\"{s}\"", .{escaped});
                },
                .null => return try self.allocator.dupe(u8, "null"),
                else => return try self.allocator.dupe(u8, "null"),
            }
        }
        return try self.allocator.dupe(u8, "null");
    }

    fn writeLine(self: *McpServer, line: []const u8) !void {
        return self.enqueueOutput(line, false, true);
    }
};

const McpToolResponse = struct {
    text: []const u8,
    is_error: bool,
    content_len: usize,
};

fn serverTestLastJson(arena: std.mem.Allocator, out_file: *std.fs.File) !JsonValue {
    try out_file.seekTo(0);
    const raw = try out_file.readToEndAlloc(arena, 8 * 1024 * 1024);
    var end = raw.len;
    while (end > 0 and (raw[end - 1] == '\n' or raw[end - 1] == '\r')) end -= 1;
    var start = end;
    while (start > 0 and raw[start - 1] != '\n') start -= 1;
    return std.json.parseFromSliceLeaky(JsonValue, arena, raw[start..end], .{});
}

fn readMcpToolResponse(arena: std.mem.Allocator, out_file: *std.fs.File) !McpToolResponse {
    try out_file.seekTo(0);
    const raw = try out_file.readToEndAlloc(arena, 4 * 1024 * 1024);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, raw, .{});
    if (parsed != .object) return error.TestUnexpectedResult;
    const result = parsed.object.get("result") orelse return error.TestUnexpectedResult;
    if (result != .object) return error.TestUnexpectedResult;
    const content = result.object.get("content") orelse return error.TestUnexpectedResult;
    if (content != .array or content.array.items.len == 0) return error.TestUnexpectedResult;
    const first = content.array.items[0];
    if (first != .object) return error.TestUnexpectedResult;
    const text_val = first.object.get("text") orelse return error.TestUnexpectedResult;
    if (text_val != .string) return error.TestUnexpectedResult;
    const is_error = if (result.object.get("isError")) |e| (if (e == .bool) e.bool else false) else false;
    return .{ .text = text_val.string, .is_error = is_error, .content_len = content.array.items.len };
}

fn serverTestHasCommand(req: []const u8, command: []const u8) bool {
    var pat_buf: [128]u8 = undefined;
    const pat = std.fmt.bufPrint(&pat_buf, "\"command\":\"{s}\"", .{command}) catch return false;
    return std.mem.indexOf(u8, req, pat) != null;
}

fn serverTestRecordInt(req: []const u8, key: []const u8, dst: []i32, count: *std.atomic.Value(u32)) void {
    const pos = std.mem.indexOf(u8, req, key) orelse return;
    var end = pos + key.len;
    while (end < req.len and req[end] != ',' and req[end] != '}') : (end += 1) {}
    const value = std.fmt.parseInt(i32, req[pos + key.len .. end], 10) catch return;
    const idx = count.load(.monotonic);
    if (idx < dst.len) dst[idx] = value;
    _ = count.fetchAdd(1, .release);
}

/// Scripted WinMCP agent for MCP-level deadline tests: configurable delays
/// and reply withholding while recording wire requests.
fn serverTestWriteAgentReply(s: std.net.Stream, reply: []const u8, req: []const u8) !void {
    if (std.mem.startsWith(u8, req, "{\"id\":") and reply.len > 1 and reply[0] == '{') {
        var end: usize = 6;
        while (end < req.len and req[end] >= '0' and req[end] <= '9') end += 1;
        if (end > 6 and end < req.len and req[end] == ',') {
            try s.writeAll("{\"id\":");
            try s.writeAll(req[6..end]);
            try s.writeAll(",");
            try s.writeAll(reply[1..]);
            return;
        }
    }
    try s.writeAll(reply);
}

const McpScriptedAgent = struct {
    listener: std.net.Server,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    scroll_delay_ms: u64 = 0,
    scroll_withhold_from_call: u32 = 0,
    click_delay_ms: u64 = 0,
    marker_delay_ms: u64 = 0,
    withhold_screenshot: bool = false,
    screenshot_reply: ?[]const u8 = null,
    browser_screenshot_reply: ?[]const u8 = null,
    rdp_dom_query_reply: ?[]const u8 = null,
    window_list_reply: ?[]const u8 = null,
    clipboard_reply: ?[]const u8 = null,
    capabilities_reply: ?[]const u8 = null,
    drop_capabilities_reply: bool = false,
    subscribe_events_reply: ?[]const u8 = null,
    event_after_subscribe: ?[]const u8 = null,
    event_after_subscribe_delay_ms: u64 = 0,
    event_sent: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    subscribe_calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    withhold_screen_info: bool = false,
    fragmented_scroll: bool = false,
    auth_challenge: bool = false,
    capabilities_calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    scroll_calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    click_calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    marker_calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    screenshot_calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    screen_info_calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    scroll_amounts: [8]i32 = [_]i32{0} ** 8,
    scroll_amount_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    screenshot_cursors: [8]i32 = [_]i32{0} ** 8,
    screenshot_cursor_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn start(self: *McpScriptedAgent) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn close(self: *McpScriptedAgent) void {
        self.stop.store(true, .release);
        if (self.thread) |t| t.join();
        self.listener.deinit();
    }

    fn sleepInterruptible(self: *McpScriptedAgent, ms: u64) void {
        var remaining = ms;
        while (remaining > 0 and !self.stop.load(.acquire)) {
            const step: u64 = if (remaining > 10) 10 else remaining;
            std.Thread.sleep(step * std.time.ns_per_ms);
            remaining -= step;
        }
    }

    fn run(self: *McpScriptedAgent) void {
        var lst = self.listener;
        var active: ?std.net.Stream = null;
        defer if (active) |s| s.close();
        var buf: [4096]u8 = undefined;
        var plen: usize = 0;
        while (!self.stop.load(.acquire)) {
            if (active == null) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = lst.stream.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch break;
                if (rc == 0) continue;
                const accepted = lst.accept() catch break;
                const snd_tv = std.posix.timeval{ .sec = 5, .usec = 0 };
                std.posix.setsockopt(accepted.stream.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&snd_tv)) catch |err| log.warn("test agent SNDTIMEO failed: {}", .{err});
                const rcv_tv = std.posix.timeval{ .sec = 5, .usec = 0 };
                std.posix.setsockopt(accepted.stream.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&rcv_tv)) catch |err| log.warn("test agent RCVTIMEO failed: {}", .{err});
                if (self.auth_challenge) {
                    var auth_ok = true;
                    const challenge = [_]u8{0} ** 16;
                    accepted.stream.writeAll(&challenge) catch {
                        auth_ok = false;
                    };
                    var auth_resp: [16]u8 = undefined;
                    var auth_got: usize = 0;
                    while (auth_ok and auth_got < auth_resp.len) {
                        const n = accepted.stream.read(auth_resp[auth_got..]) catch {
                            auth_ok = false;
                            break;
                        };
                        if (n == 0) {
                            auth_ok = false;
                            break;
                        }
                        auth_got += n;
                    }
                    if (auth_ok) {
                        accepted.stream.writeAll(&[_]u8{ 0, 0, 0, 0 }) catch {
                            auth_ok = false;
                        };
                    }
                    if (!auth_ok) {
                        accepted.stream.close();
                        continue;
                    }
                }
                active = accepted.stream;
                continue;
            }
            const s = active.?;
            var pfd = [_]std.posix.pollfd{.{
                .fd = s.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const rc = std.posix.poll(&pfd, 20) catch break;
            if (rc == 0) continue;
            if (plen >= buf.len) {
                s.close();
                active = null;
                plen = 0;
                continue;
            }
            const n = s.read(buf[plen..]) catch {
                s.close();
                active = null;
                plen = 0;
                continue;
            };
            if (n == 0) {
                s.close();
                active = null;
                plen = 0;
                continue;
            }
            var line_start: usize = 0;
            var i: usize = plen;
            plen += n;
            while (i < plen) : (i += 1) {
                if (buf[i] != '\n') continue;
                const req = buf[line_start..i];
                line_start = i + 1;
                var reply: ?[]const u8 = "{\"status\":\"ok\"}\n";
                if (serverTestHasCommand(req, "mouse_scroll")) {
                    const call_no = self.scroll_calls.fetchAdd(1, .monotonic) + 1;
                    serverTestRecordInt(req, "\"amount\":", self.scroll_amounts[0..], &self.scroll_amount_count);
                    if (self.fragmented_scroll) {
                        var frag_ok = true;
                        s.writeAll("{\"status\":\"ok") catch {
                            frag_ok = false;
                        };
                        var frag_idx: usize = 0;
                        while (frag_ok and frag_idx < 12 and !self.stop.load(.acquire)) : (frag_idx += 1) {
                            self.sleepInterruptible(200);
                            s.writeAll(" ") catch {
                                frag_ok = false;
                            };
                        }
                        if (!frag_ok) {
                            s.close();
                            active = null;
                            plen = 0;
                            break;
                        }
                        reply = null;
                    } else {
                        self.sleepInterruptible(self.scroll_delay_ms);
                        if (self.scroll_withhold_from_call != 0 and call_no >= self.scroll_withhold_from_call) reply = null;
                    }
                } else if (serverTestHasCommand(req, "mouse_click")) {
                    _ = self.click_calls.fetchAdd(1, .monotonic);
                    self.sleepInterruptible(self.click_delay_ms);
                } else if (serverTestHasCommand(req, "click_marker")) {
                    _ = self.marker_calls.fetchAdd(1, .monotonic);
                    self.sleepInterruptible(self.marker_delay_ms);
                } else if (serverTestHasCommand(req, "screenshot")) {
                    _ = self.screenshot_calls.fetchAdd(1, .monotonic);
                    serverTestRecordInt(req, "\"cursor\":", self.screenshot_cursors[0..], &self.screenshot_cursor_count);
                    if (self.withhold_screenshot) {
                        reply = null;
                    } else if (self.screenshot_reply) |r| {
                        reply = r;
                    }
                } else if (serverTestHasCommand(req, "screen_info")) {
                    _ = self.screen_info_calls.fetchAdd(1, .monotonic);
                    if (self.withhold_screen_info) {
                        reply = null;
                    } else {
                        reply = "{\"status\":\"ok\",\"data\":{\"monitors\":[{\"x\":0,\"y\":0,\"w\":1920,\"h\":1080,\"primary\":true}],\"dpi\":96}}\n";
                    }
                } else if (serverTestHasCommand(req, "capabilities")) {
                    _ = self.capabilities_calls.fetchAdd(1, .monotonic);
                    if (self.drop_capabilities_reply) {
                        reply = null;
                    } else {
                        reply = self.capabilities_reply orelse "{\"status\":\"ok\",\"data\":{\"version\":\"0.9.0\",\"protocol\":1}}\n";
                    }
                } else if (serverTestHasCommand(req, "window_list")) {
                    if (self.window_list_reply) |r| reply = r;
                } else if (serverTestHasCommand(req, "clipboard_get")) {
                    if (self.clipboard_reply) |r| reply = r;
                } else if (serverTestHasCommand(req, "subscribe_events")) {
                    _ = self.subscribe_calls.fetchAdd(1, .monotonic);
                    if (self.subscribe_events_reply) |r| reply = r;
                } else if (serverTestHasCommand(req, "browser_screenshot")) {
                    if (self.browser_screenshot_reply) |r| reply = r;
                } else if (serverTestHasCommand(req, "rdp_dom_query")) {
                    if (self.rdp_dom_query_reply) |r| reply = r;
                }
                if (self.drop_capabilities_reply and serverTestHasCommand(req, "capabilities")) {
                    s.close();
                    active = null;
                    plen = 0;
                    break;
                }
                if (reply) |r| {
                    serverTestWriteAgentReply(s, r, req) catch {
                        s.close();
                        active = null;
                        plen = 0;
                        break;
                    };
                    if (serverTestHasCommand(req, "subscribe_events")) {
                        if (self.event_after_subscribe) |ev| {
                            if (self.event_sent.cmpxchgStrong(false, true, .acq_rel, .acquire) == null) {
                                if (self.event_after_subscribe_delay_ms > 0)
                                    self.sleepInterruptible(self.event_after_subscribe_delay_ms);
                                s.writeAll(ev) catch {
                                    s.close();
                                    active = null;
                                    plen = 0;
                                    break;
                                };
                            }
                        }
                    }
                }
            }
            if (active == null) continue;
            if (line_start > 0) {
                std.mem.copyForwards(u8, buf[0 .. plen - line_start], buf[line_start..plen]);
                plen -= line_start;
            }
        }
    }
};

fn serverTestSlowHandler(allocator: std.mem.Allocator, name: []const u8, arguments: ?JsonValue) anyerror!JsonValue {
    _ = name;
    _ = arguments;
    std.Thread.sleep(250 * std.time.ns_per_ms);
    var content_arr = std.json.Array.init(allocator);
    var item = std.json.ObjectMap.init(allocator);
    try item.put("type", JsonValue{ .string = "text" });
    try item.put("text", JsonValue{ .string = "slow-tool-specific outcome" });
    try content_arr.append(JsonValue{ .object = item });
    var result = std.json.ObjectMap.init(allocator);
    try result.put("content", JsonValue{ .array = content_arr });
    return JsonValue{ .object = result };
}

fn serverTestLoadAgentRegistry(
    allocator: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    helper_port: u16,
) !registry_mod.Registry {
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"agent\",\"host\":\"127.0.0.1\",\"default\":true,\"protocols\":{{\"winmcp\":{{\"port\":{d}}}}}}}]}}",
        .{helper_port},
    );
    defer allocator.free(cfg);
    try tmp.dir.writeFile(.{ .sub_path = "endpoints.json", .data = cfg });
    const path = try tmp.dir.realpathAlloc(allocator, "endpoints.json");
    defer allocator.free(path);
    return registry_mod.Registry.load(allocator, path);
}

fn serverTestLoadAgentRegistryPassword(
    allocator: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    helper_port: u16,
    password_path: []const u8,
) !registry_mod.Registry {
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"agent\",\"host\":\"127.0.0.1\",\"default\":true,\"protocols\":{{\"winmcp\":{{\"port\":{d},\"password_file\":\"{s}\"}}}}}}]}}",
        .{ helper_port, password_path },
    );
    defer allocator.free(cfg);
    try tmp.dir.writeFile(.{ .sub_path = "endpoints.json", .data = cfg });
    const path = try tmp.dir.realpathAlloc(allocator, "endpoints.json");
    defer allocator.free(path);
    return registry_mod.Registry.load(allocator, path);
}

fn serverTestLoadDualRegistry(
    allocator: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    helper_port: u16,
    vnc_port: u16,
    vnc_password_path: []const u8,
) !registry_mod.Registry {
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"dual\",\"host\":\"127.0.0.1\",\"default\":true,\"protocols\":{{\"vnc\":{{\"port\":{d},\"password_file\":\"{s}\"}},\"winmcp\":{{\"port\":{d}}}}}}}]}}",
        .{ vnc_port, vnc_password_path, helper_port },
    );
    defer allocator.free(cfg);
    try tmp.dir.writeFile(.{ .sub_path = "endpoints.json", .data = cfg });
    const path = try tmp.dir.realpathAlloc(allocator, "endpoints.json");
    defer allocator.free(path);
    return registry_mod.Registry.load(allocator, path);
}

fn serverTestCreateFifo(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir, name: []const u8) ![:0]u8 {
    const real = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(real);
    const path = try std.fs.path.joinZ(allocator, &.{ real, name });
    errdefer allocator.free(path);
    const mkfifo = struct {
        extern "c" fn mkfifo(pathname: [*:0]const u8, mode: std.posix.mode_t) i32;
    }.mkfifo;
    if (mkfifo(path, 0o600) != 0) return error.TestUnexpectedResult;
    return path;
}

fn serverTestRfbReadExact(s: std.net.Stream, buf: []u8) !void {
    var total: usize = 0;
    while (total < buf.len) {
        const n = try s.read(buf[total..]);
        if (n == 0) return error.EndOfStream;
        total += n;
    }
}

fn serverTestRfbHandshake(s: std.net.Stream) !void {
    try s.writeAll("RFB 003.008\n");
    var ver: [12]u8 = undefined;
    try serverTestRfbReadExact(s, &ver);
    try s.writeAll(&[_]u8{ 1, 1 });
    var chosen: [1]u8 = undefined;
    try serverTestRfbReadExact(s, &chosen);
    try s.writeAll(&[_]u8{ 0, 0, 0, 0 });
    var client_init: [1]u8 = undefined;
    try serverTestRfbReadExact(s, &client_init);
    var init: [24]u8 = [_]u8{0} ** 24;
    std.mem.writeInt(u16, init[0..2], 8, .big);
    std.mem.writeInt(u16, init[2..4], 8, .big);
    const pf_encoded = @import("../rfb/protocol.zig").PixelFormat.default_rgb888.encode();
    @memcpy(init[4..20], &pf_encoded);
    try s.writeAll(&init);
}

const McpRfbScrollFixture = struct {
    listener: std.net.Server,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    masks: [8]u8 = [_]u8{0} ** 8,
    mask_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn init() !McpRfbScrollFixture {
        var addr = try std.net.Address.parseIp4("127.0.0.1", 0);
        return .{ .listener = try addr.listen(.{}) };
    }

    fn start(self: *McpRfbScrollFixture) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn close(self: *McpRfbScrollFixture) void {
        self.stop.store(true, .release);
        if (self.thread) |t| t.join();
        self.listener.deinit();
    }

    fn run(self: *McpRfbScrollFixture) void {
        var conn: ?std.net.Stream = null;
        while (!self.stop.load(.acquire)) {
            var pfd = [_]std.posix.pollfd{.{
                .fd = self.listener.stream.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const rc = std.posix.poll(&pfd, 20) catch break;
            if (rc == 0) continue;
            const accepted = self.listener.accept() catch break;
            conn = accepted.stream;
            break;
        }
        const s = conn orelse return;
        defer s.close();
        const tv = std.posix.timeval{ .sec = 5, .usec = 0 };
        std.posix.setsockopt(s.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
        serverTestRfbHandshake(s) catch return;

        var buf: [4096]u8 = undefined;
        var plen: usize = 0;
        while (!self.stop.load(.acquire)) {
            while (plen > 0) {
                const typ = buf[0];
                const need: usize = switch (typ) {
                    0 => 20,
                    2 => blk: {
                        if (plen < 4) break;
                        const count = std.mem.readInt(u16, buf[2..4], .big);
                        break :blk 4 + @as(usize, count) * 4;
                    },
                    5 => 6,
                    else => 1,
                };
                if (plen < need) break;
                if (typ == 5) {
                    const idx = self.mask_count.load(.monotonic);
                    if (idx < self.masks.len) self.masks[idx] = buf[1];
                    _ = self.mask_count.fetchAdd(1, .release);
                }
                const rest = plen - need;
                std.mem.copyForwards(u8, buf[0..rest], buf[need..plen]);
                plen = rest;
            }
            var pfd = [_]std.posix.pollfd{.{
                .fd = s.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const rc = std.posix.poll(&pfd, 20) catch break;
            if (rc == 0) continue;
            if (plen >= buf.len) break;
            const n = s.read(buf[plen..]) catch break;
            if (n == 0) break;
            plen += n;
        }
    }
};

fn serverTestLoadEndpointHostRegistry(
    allocator: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    host: []const u8,
    port: u16,
) !registry_mod.Registry {
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"t\",\"host\":\"{s}\",\"port\":{d},\"default\":true}}]}}",
        .{ host, port },
    );
    defer allocator.free(cfg);
    try tmp.dir.writeFile(.{ .sub_path = "endpoints.json", .data = cfg });
    const path = try tmp.dir.realpathAlloc(allocator, "endpoints.json");
    defer allocator.free(path);
    return registry_mod.Registry.load(allocator, path);
}

/// FIFO password writer: optionally serves the first reader with a valid
/// password, then holds later opens open without writing so a deadline-bound
/// reader must time out without submitting input.
const FifoPasswordWriter = struct {
    path: [:0]const u8,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    opened: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    served: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    serve_first: bool = true,
    thread: ?std.Thread = null,

    fn start(self: *FifoPasswordWriter) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn close(self: *FifoPasswordWriter) void {
        self.stop.store(true, .release);
        if (self.thread) |t| t.join();
    }

    fn run(self: *FifoPasswordWriter) void {
        while (!self.stop.load(.acquire)) {
            var fd: std.posix.fd_t = -1;
            while (!self.stop.load(.acquire)) {
                const rc = std.c.open(self.path, .{ .ACCMODE = .WRONLY, .NONBLOCK = true }, @as(std.c.mode_t, 0));
                if (rc >= 0) {
                    fd = @intCast(rc);
                    break;
                }
                std.Thread.sleep(2 * std.time.ns_per_ms);
            }
            if (fd < 0) break;
            _ = self.opened.fetchAdd(1, .release);
            if (self.serve_first and self.served.load(.monotonic) == 0) {
                const data = "secret\n";
                var off: usize = 0;
                while (off < data.len) {
                    const n = std.posix.write(fd, data[off..]) catch break;
                    if (n == 0) break;
                    off += n;
                }
                std.posix.close(fd);
                _ = self.served.fetchAdd(1, .release);
            } else {
                while (!self.stop.load(.acquire)) std.Thread.sleep(5 * std.time.ns_per_ms);
                std.posix.close(fd);
            }
        }
    }
};

test "MCP server returns worker outcome completed during timeout grace" {
    const allocator = std.testing.allocator;
    tools_mod.lockTestGlobals();
    defer tools_mod.unlockTestGlobals();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "endpoints.json", .data = "{\"endpoints\":[]}" });
    const cfg_path = try tmp.dir.realpathAlloc(allocator, "endpoints.json");
    defer allocator.free(cfg_path);
    var reg = try registry_mod.Registry.load(allocator, cfg_path);
    defer reg.deinit();
    var pool = tools_mod.ConnectionPool.init(allocator);
    var h_pool = tools_mod.HelperPool.init(allocator);
    tools_mod.setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        tools_mod.clearTestGlobals();
    }

    var out_file = try tmp.dir.createFile("out.json", .{ .read = true, .truncate = true });
    defer out_file.close();
    var server = McpServer.init(allocator, std.fs.File.stdin(), out_file, serverTestSlowHandler);
    server.tool_deadline_override_ns = 150 * std.time.ns_per_ms;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const params = try std.json.parseFromSliceLeaky(JsonValue, arena.allocator(), "{\"name\":\"vnc_scroll\",\"arguments\":{}}", .{});
    try server.handleToolsCall(JsonValue{ .integer = 1 }, params);
    const resp = try readMcpToolResponse(arena.allocator(), &out_file);
    try std.testing.expectEqualStrings("slow-tool-specific outcome", resp.text);
    try std.testing.expect(!resp.is_error);
}

test "MCP stalled mux frame timeout reports unknown delivery without grace wait" {
    const allocator = std.testing.allocator;
    tools_mod.lockTestGlobals();
    defer tools_mod.unlockTestGlobals();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const caps = "{\"status\":\"ok\",\"data\":{\"version\":\"0.9.0\",\"protocol\":2,\"port\":9800,\"bind\":\"0.0.0.0\",\"auth_enabled\":false,\"pid\":1,\"image_path\":\"C:\\\\WinMCP\\\\winmcp.exe\",\"native\":[],\"commands\":[\"capabilities\",\"run_command\"],\"protocol_min\":1,\"auth_mode\":\"none\",\"auth_modes\":[\"none\"],\"features\":[\"command_families\",\"request_ids\",\"concurrent_requests\"],\"session\":{\"id\":1,\"state\":\"active\",\"interactive\":true,\"locked\":\"unlocked\"},\"integrity\":\"medium\",\"monitors\":[{\"x\":0,\"y\":0,\"w\":1920,\"h\":1080,\"primary\":true}],\"monitors_complete\":true,\"dpi\":96,\"dpi_known\":true,\"command_families\":{\"capability\":[\"capabilities\"],\"shell\":[\"run_command\"]}}}\n";

    const StalledAgent = struct {
        listener: std.net.Server,
        caps: []const u8,
        stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        release_reads: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        partial_seen: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        request_complete: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        thread: ?std.Thread = null,

        fn start(self: *@This()) !void {
            self.thread = try std.Thread.spawn(.{}, run, .{self});
        }

        fn close(self: *@This()) void {
            self.stop.store(true, .release);
            if (self.thread) |t| t.join();
            self.listener.deinit();
        }

        fn run(self: *@This()) void {
            var active: ?std.net.Stream = null;
            while (!self.stop.load(.acquire) and active == null) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = self.listener.stream.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch return;
                if (rc == 0) continue;
                const conn = self.listener.accept() catch return;
                active = conn.stream;
            }
            const s = active orelse return;
            defer s.close();
            var buf: [8192]u8 = undefined;
            var plen: usize = 0;
            // Read the legacy capability probe line and answer protocol 2.
            while (!self.stop.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = s.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch return;
                if (rc == 0) continue;
                const n = s.read(buf[plen..]) catch return;
                if (n == 0) return;
                plen += n;
                if (std.mem.indexOfScalar(u8, buf[0..plen], '\n') != null) break;
            }
            s.writeAll(self.caps) catch return;
            // Read only the beginning of the large mux target frame, then
            // stop reading until the test releases us.
            var got: usize = 0;
            while (!self.stop.load(.acquire) and got < 1024) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = s.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch return;
                if (rc == 0) continue;
                const n = s.read(buf[0..@min(buf.len, 1024 - got)]) catch return;
                if (n == 0) return;
                got += n;
            }
            if (got > 0) self.partial_seen.store(true, .release);
            while (!self.stop.load(.acquire) and !self.release_reads.load(.acquire)) {
                std.Thread.sleep(5 * std.time.ns_per_ms);
            }
            while (!self.stop.load(.acquire) and !self.request_complete.load(.acquire)) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = s.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfd, 20) catch return;
                if (rc == 0) continue;
                const n = s.read(&buf) catch return;
                if (n == 0) return;
                var i: usize = 0;
                while (i < n) : (i += 1) {
                    if (buf[i] == '\n') {
                        self.request_complete.store(true, .release);
                        break;
                    }
                }
            }
            while (!self.stop.load(.acquire)) std.Thread.sleep(5 * std.time.ns_per_ms);
        }
    };

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = StalledAgent{
        .listener = try h_addr.listen(.{}),
        .caps = caps,
    };
    defer agent.close();
    try agent.start();

    var reg = try serverTestLoadAgentRegistry(allocator, &tmp, agent.listener.listen_address.getPort());
    defer reg.deinit();
    var pool = tools_mod.ConnectionPool.init(allocator);
    var h_pool = tools_mod.HelperPool.init(allocator);
    tools_mod.setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        tools_mod.clearTestGlobals();
    }
    defer {
        agent.release_reads.store(true, .release);
        _ = tools_mod.quiesceDetachedWorkers(5 * std.time.ns_per_s);
    }

    var out_file = try tmp.dir.createFile("out.json", .{ .read = true, .truncate = true });
    defer out_file.close();
    var server = McpServer.init(allocator, std.fs.File.stdin(), out_file, tools_mod.handleTool);
    server.tool_deadline_override_ns = 3 * std.time.ns_per_s;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const big_len = 4 * 1024 * 1024;
    const big = try arena.allocator().alloc(u8, big_len);
    @memset(big, 'x');
    const params_json = try std.fmt.allocPrint(
        arena.allocator(),
        "{{\"name\":\"vnc_run_command\",\"arguments\":{{\"cmd\":\"{s}\"}}}}",
        .{big},
    );
    const params = try std.json.parseFromSliceLeaky(JsonValue, arena.allocator(), params_json, .{});
    const started = monotonic.nowNs();
    try server.handleToolsCall(JsonValue{ .integer = 1 }, params);
    const elapsed_ms = (monotonic.nowNs() - started) / std.time.ns_per_ms;
    const resp = try readMcpToolResponse(arena.allocator(), &out_file);
    try std.testing.expect(resp.is_error);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "may still be delivered") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "Verify its effect before retrying") != null);
    try std.testing.expect(elapsed_ms < 4500);
    try std.testing.expect(agent.partial_seen.load(.acquire));

    agent.release_reads.store(true, .release);
    const done_deadline = monotonic.nowNs() + 5 * std.time.ns_per_s;
    while (!agent.request_complete.load(.acquire) and monotonic.nowNs() < done_deadline) {
        std.Thread.sleep(5 * std.time.ns_per_ms);
    }
    try std.testing.expect(agent.request_complete.load(.acquire));
    try std.testing.expect(tools_mod.quiesceDetachedWorkers(5 * std.time.ns_per_s));
}

test "MCP scroll deadline returns confirmed in-flight and unsent progress" {
    const allocator = std.testing.allocator;
    tools_mod.lockTestGlobals();
    defer tools_mod.unlockTestGlobals();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = McpScriptedAgent{
        .listener = try h_addr.listen(.{}),
        .scroll_delay_ms = 800,
        .scroll_withhold_from_call = 3,
    };
    defer agent.close();
    try agent.start();

    var reg = try serverTestLoadAgentRegistry(allocator, &tmp, agent.listener.listen_address.getPort());
    defer reg.deinit();
    var pool = tools_mod.ConnectionPool.init(allocator);
    var h_pool = tools_mod.HelperPool.init(allocator);
    tools_mod.setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        tools_mod.clearTestGlobals();
    }

    var out_file = try tmp.dir.createFile("out.json", .{ .read = true, .truncate = true });
    defer out_file.close();
    var server = McpServer.init(allocator, std.fs.File.stdin(), out_file, tools_mod.handleTool);
    server.tool_deadline_override_ns = 5 * std.time.ns_per_s;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const params = try std.json.parseFromSliceLeaky(JsonValue, arena.allocator(), "{\"name\":\"vnc_scroll\",\"arguments\":{\"x\":10,\"y\":20,\"amount\":450}}", .{});
    try server.handleToolsCall(JsonValue{ .integer = 1 }, params);
    const resp = try readMcpToolResponse(arena.allocator(), &out_file);
    try std.testing.expect(resp.is_error);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "confirmed 200 of 450") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "outcome of the next 100 is unknown") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "150 notches remain unsent") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "Not replaying over RFB") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "Tool call timed out") == null);
    try std.testing.expectEqual(@as(u32, 3), agent.scroll_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 3), agent.scroll_amount_count.load(.acquire));
    const expected_amounts = [_]i32{ 100, 100, 100 };
    for (expected_amounts, 0..) |v, i| try std.testing.expectEqual(v, agent.scroll_amounts[i]);
}

test "MCP agent click skips stalled RFB confirmation acquisition" {
    const allocator = std.testing.allocator;
    tools_mod.lockTestGlobals();
    defer tools_mod.unlockTestGlobals();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fifo = try serverTestCreateFifo(allocator, &tmp, "vnc.pw");
    defer allocator.free(fifo);
    var writer = FifoPasswordWriter{ .path = fifo, .serve_first = false };
    defer writer.close();
    try writer.start();

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = McpScriptedAgent{
        .listener = try h_addr.listen(.{}),
        .screenshot_reply = "{\"status\":\"error\",\"message\":\"Screenshot capture failed (error -1)\"}\n",
    };
    defer agent.close();
    try agent.start();

    var reg = try serverTestLoadDualRegistry(allocator, &tmp, agent.listener.listen_address.getPort(), 5900, fifo);
    defer reg.deinit();
    var pool = tools_mod.ConnectionPool.init(allocator);
    var h_pool = tools_mod.HelperPool.init(allocator);
    tools_mod.setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        tools_mod.clearTestGlobals();
    }

    var out_file = try tmp.dir.createFile("out.json", .{ .read = true, .truncate = true });
    defer out_file.close();
    var server = McpServer.init(allocator, std.fs.File.stdin(), out_file, tools_mod.handleTool);
    server.tool_deadline_override_ns = 5 * std.time.ns_per_s;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const params = try std.json.parseFromSliceLeaky(JsonValue, arena.allocator(), "{\"name\":\"vnc_click\",\"arguments\":{\"x\":400,\"y\":200}}", .{});
    const started = monotonic.nowNs();
    try server.handleToolsCall(JsonValue{ .integer = 1 }, params);
    const elapsed_ms = (monotonic.nowNs() - started) / std.time.ns_per_ms;
    const resp = try readMcpToolResponse(arena.allocator(), &out_file);
    try std.testing.expect(!resp.is_error);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "Clicked at (400, 200)") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "Click completed; no confirmation image was available") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "Tool call timed out") == null);
    try std.testing.expectEqual(@as(u32, 1), agent.click_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.marker_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.screenshot_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), writer.opened.load(.acquire));
    try std.testing.expect(elapsed_ms < 4800);
}

test "MCP click screen_info lookup keeps zero-dimension image within deadline" {
    const allocator = std.testing.allocator;
    tools_mod.lockTestGlobals();
    defer tools_mod.unlockTestGlobals();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = McpScriptedAgent{
        .listener = try h_addr.listen(.{}),
        .click_delay_ms = 300,
        .marker_delay_ms = 300,
        .withhold_screen_info = true,
        .screenshot_reply = "{\"status\":\"ok\",\"data\":{\"width\":0,\"height\":0,\"jpeg_bytes\":3,\"content\":\"AAAA\"}}\n",
    };
    defer agent.close();
    try agent.start();

    var reg = try serverTestLoadAgentRegistry(allocator, &tmp, agent.listener.listen_address.getPort());
    defer reg.deinit();
    var pool = tools_mod.ConnectionPool.init(allocator);
    var h_pool = tools_mod.HelperPool.init(allocator);
    tools_mod.setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        tools_mod.clearTestGlobals();
    }

    var out_file = try tmp.dir.createFile("out.json", .{ .read = true, .truncate = true });
    defer out_file.close();
    var server = McpServer.init(allocator, std.fs.File.stdin(), out_file, tools_mod.handleTool);
    server.tool_deadline_override_ns = 3 * std.time.ns_per_s;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const params = try std.json.parseFromSliceLeaky(JsonValue, arena.allocator(), "{\"name\":\"vnc_click\",\"arguments\":{\"x\":400,\"y\":200}}", .{});
    const started = monotonic.nowNs();
    try server.handleToolsCall(JsonValue{ .integer = 1 }, params);
    const elapsed_ms = (monotonic.nowNs() - started) / std.time.ns_per_ms;
    try out_file.seekTo(0);
    const raw = try out_file.readToEndAlloc(arena.allocator(), 4 * 1024 * 1024);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena.allocator(), raw, .{});
    const result = parsed.object.get("result") orelse return error.TestUnexpectedResult;
    const content = result.object.get("content") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), content.array.items.len);
    try std.testing.expectEqualStrings("AAAA", content.array.items[1].object.get("data").?.string);
    try std.testing.expect(std.mem.indexOf(u8, content.array.items[0].object.get("text").?.string, "Clicked at (400, 200)") != null);
    try std.testing.expect(result.object.get("isError") == null);
    try std.testing.expectEqual(@as(u32, 1), agent.click_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.marker_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.screenshot_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.screen_info_calls.load(.acquire));
    try std.testing.expect(elapsed_ms < 2700);
}

test "MCP scroll acquisition deadline stops next chunk before wire send" {
    const allocator = std.testing.allocator;
    tools_mod.lockTestGlobals();
    defer tools_mod.unlockTestGlobals();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fifo = try serverTestCreateFifo(allocator, &tmp, "agent.pw");
    defer allocator.free(fifo);
    var writer = FifoPasswordWriter{ .path = fifo, .serve_first = true };
    defer writer.close();
    try writer.start();

    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = McpScriptedAgent{
        .listener = try h_addr.listen(.{}),
        .auth_challenge = true,
    };
    defer agent.close();
    try agent.start();

    var reg = try serverTestLoadAgentRegistryPassword(allocator, &tmp, agent.listener.listen_address.getPort(), fifo);
    defer reg.deinit();
    var pool = tools_mod.ConnectionPool.init(allocator);
    var h_pool = tools_mod.HelperPool.init(allocator);
    tools_mod.setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        tools_mod.clearTestGlobals();
    }

    var out_file = try tmp.dir.createFile("out.json", .{ .read = true, .truncate = true });
    defer out_file.close();
    var server = McpServer.init(allocator, std.fs.File.stdin(), out_file, tools_mod.handleTool);
    server.tool_deadline_override_ns = 2 * std.time.ns_per_s;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const params = try std.json.parseFromSliceLeaky(JsonValue, arena.allocator(), "{\"name\":\"vnc_scroll\",\"arguments\":{\"x\":10,\"y\":20,\"amount\":150}}", .{});
    const started = monotonic.nowNs();
    try server.handleToolsCall(JsonValue{ .integer = 1 }, params);
    const elapsed_ms = (monotonic.nowNs() - started) / std.time.ns_per_ms;
    const resp = try readMcpToolResponse(arena.allocator(), &out_file);
    try std.testing.expect(resp.is_error);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "confirmed 100 of 150") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "next request was not sent") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "50 notches remain unsent") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "Tool call timed out") == null);
    try std.testing.expectEqual(@as(u32, 1), agent.scroll_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.scroll_amount_count.load(.acquire));
    try std.testing.expectEqual(@as(i32, 100), agent.scroll_amounts[0]);
    try std.testing.expect(writer.opened.load(.acquire) >= 2);
    try std.testing.expectEqual(@as(u32, 1), writer.served.load(.acquire));
    try std.testing.expect(elapsed_ms < 1900);
}

test "MCP scroll fragmented reply expires at absolute deadline" {
    const allocator = std.testing.allocator;
    tools_mod.lockTestGlobals();
    defer tools_mod.unlockTestGlobals();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = McpScriptedAgent{
        .listener = try h_addr.listen(.{}),
        .fragmented_scroll = true,
    };
    defer agent.close();
    try agent.start();

    var reg = try serverTestLoadAgentRegistry(allocator, &tmp, agent.listener.listen_address.getPort());
    defer reg.deinit();
    var pool = tools_mod.ConnectionPool.init(allocator);
    var h_pool = tools_mod.HelperPool.init(allocator);
    tools_mod.setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        tools_mod.clearTestGlobals();
    }

    var out_file = try tmp.dir.createFile("out.json", .{ .read = true, .truncate = true });
    defer out_file.close();
    var server = McpServer.init(allocator, std.fs.File.stdin(), out_file, tools_mod.handleTool);
    server.tool_deadline_override_ns = 2 * std.time.ns_per_s;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const params = try std.json.parseFromSliceLeaky(JsonValue, arena.allocator(), "{\"name\":\"vnc_scroll\",\"arguments\":{\"x\":10,\"y\":20,\"amount\":150}}", .{});
    const started = monotonic.nowNs();
    try server.handleToolsCall(JsonValue{ .integer = 1 }, params);
    const elapsed_ms = (monotonic.nowNs() - started) / std.time.ns_per_ms;
    const resp = try readMcpToolResponse(arena.allocator(), &out_file);
    try std.testing.expect(resp.is_error);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "confirmed 0 of 150") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "outcome of the next 100 is unknown") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "50 notches remain unsent") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "Tool call timed out") == null);
    try std.testing.expectEqual(@as(u32, 1), agent.scroll_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.scroll_amount_count.load(.acquire));
    try std.testing.expectEqual(@as(i32, 100), agent.scroll_amounts[0]);
    try std.testing.expect(elapsed_ms < 1800);
}

test "MCP RFB acquisition falls back to the reachable resolved address" {
    const allocator = std.testing.allocator;
    tools_mod.lockTestGlobals();
    defer tools_mod.unlockTestGlobals();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try McpRfbScrollFixture.init();
    defer fixture.close();
    try fixture.start();

    const probe = try std.net.getAddressList(allocator, "localhost", fixture.listener.listen_address.getPort());
    defer probe.deinit();
    try std.testing.expect(probe.addrs.len >= 2);
    var has_v4 = false;
    for (probe.addrs) |a| {
        if (a.any.family == std.posix.AF.INET) has_v4 = true;
    }
    try std.testing.expect(has_v4);
    // The IPv4 fixture is reachable only on the second resolved address.
    try std.testing.expect(probe.addrs[0].any.family != std.posix.AF.INET);

    var reg = try serverTestLoadEndpointHostRegistry(allocator, &tmp, "localhost", fixture.listener.listen_address.getPort());
    defer reg.deinit();
    var pool = tools_mod.ConnectionPool.init(allocator);
    var h_pool = tools_mod.HelperPool.init(allocator);
    tools_mod.setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        tools_mod.clearTestGlobals();
    }

    var out_file = try tmp.dir.createFile("out.json", .{ .read = true, .truncate = true });
    defer out_file.close();
    var server = McpServer.init(allocator, std.fs.File.stdin(), out_file, tools_mod.handleTool);
    server.tool_deadline_override_ns = 2 * std.time.ns_per_s;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const params = try std.json.parseFromSliceLeaky(JsonValue, arena.allocator(), "{\"name\":\"vnc_scroll\",\"arguments\":{\"x\":10,\"y\":20,\"amount\":1}}", .{});
    try server.handleToolsCall(JsonValue{ .integer = 1 }, params);
    const resp = try readMcpToolResponse(arena.allocator(), &out_file);
    try std.testing.expect(!resp.is_error);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "Scrolled up 1") != null);

    var waited: usize = 0;
    while (fixture.mask_count.load(.acquire) < 2 and waited < 200) : (waited += 1) {
        std.Thread.sleep(5 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@as(u32, 2), fixture.mask_count.load(.acquire));
    try std.testing.expectEqual(@as(u8, 8), fixture.masks[0]);
    try std.testing.expectEqual(@as(u8, 0), fixture.masks[1]);
}

test "MCP resource RFB clipboard decodes Latin-1 as UTF-8 JSON" {
    const allocator = std.testing.allocator;
    tools_mod.lockTestGlobals();
    defer tools_mod.unlockTestGlobals();

    var fixture = try tools_mod.RfbClipboardResourceFixture.init(.queued_frame_then_cut);
    fixture.payload = "caf\xe9";
    defer fixture.close();
    try fixture.start();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try std.fmt.allocPrint(
        allocator,
        "{{\"endpoints\":[{{\"id\":\"vnc\",\"host\":\"127.0.0.1\",\"default\":true,\"protocols\":{{\"vnc\":{{\"port\":{d}}}}}}}]}}",
        .{fixture.listener.listen_address.getPort()},
    );
    defer allocator.free(cfg);
    try tmp.dir.writeFile(.{ .sub_path = "endpoints.json", .data = cfg });
    const cfg_path = try tmp.dir.realpathAlloc(allocator, "endpoints.json");
    defer allocator.free(cfg_path);
    var reg = try registry_mod.Registry.load(allocator, cfg_path);
    defer reg.deinit();
    var pool = tools_mod.ConnectionPool.init(allocator);
    var h_pool = tools_mod.HelperPool.init(allocator);
    tools_mod.setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        tools_mod.clearTestGlobals();
    }

    var out_file = try tmp.dir.createFile("out.json", .{ .read = true, .truncate = true });
    defer out_file.close();
    var server = McpServer.init(allocator, std.fs.File.stdin(), out_file, tools_mod.handleTool);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const params = try std.json.parseFromSliceLeaky(JsonValue, arena.allocator(), "{\"uri\":\"desktop://vnc/clipboard\"}", .{});
    try server.handleResourcesRead(JsonValue{ .integer = 1 }, params);
    try out_file.seekTo(0);
    const raw = try out_file.readToEndAlloc(arena.allocator(), 1024 * 1024);
    try std.testing.expect(std.mem.indexOfScalar(u8, raw, 0xe9) == null);
    const parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), raw, .{});
    defer parsed.deinit();
    const contents = parsed.value.object.get("result").?.object.get("contents").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), contents.len);
    try std.testing.expectEqualStrings("text/plain", contents[0].object.get("mimeType").?.string);
    try std.testing.expectEqualStrings("caf\xc3\xa9", contents[0].object.get("text").?.string);
    try std.testing.expect(fixture.request_seen.load(.acquire));
}

test "stateless discover and subscriptions/listen forward coalesced updates" {
    const allocator = std.testing.allocator;
    tools_mod.lockTestGlobals();
    defer tools_mod.unlockTestGlobals();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const caps =
        "{\"status\":\"ok\",\"data\":{\"version\":\"0.11.0\",\"protocol\":2," ++
        "\"port\":9800,\"bind\":\"127.0.0.1\",\"auth_enabled\":false,\"pid\":1," ++
        "\"image_path\":\"C:\\\\WinMCP\\\\winmcp.exe\",\"native\":[]," ++
        "\"commands\":[\"capabilities\",\"subscribe_events\"],\"protocol_min\":1," ++
        "\"auth_mode\":\"none\",\"auth_modes\":[\"none\"]," ++
        "\"features\":[\"command_families\",\"request_ids\",\"concurrent_requests\",\"notifications\"]," ++
        "\"session\":{\"id\":1,\"state\":\"active\",\"interactive\":true,\"locked\":\"unlocked\"}," ++
        "\"integrity\":\"medium\",\"monitors\":[],\"monitors_complete\":true," ++
        "\"dpi\":96,\"dpi_known\":true," ++
        "\"command_families\":{\"capability\":[\"capabilities\"],\"events\":[\"subscribe_events\"]}," ++
        "\"notifications\":{\"events\":[\"windows_changed\",\"clipboard_changed\",\"display_changed\",\"session_changed\",\"ui_changed\"],\"coalesce_ms\":100,\"queue_max\":64}}}\n";
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = McpScriptedAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_reply = caps,
        .event_after_subscribe = "{\"schema\":\"desktop.event.v1\",\"event\":\"windows_changed\",\"seq\":1,\"coalesced\":1,\"dropped\":0,\"captured_at\":\"2026-12-26T00:00:00Z\",\"data\":{\"revision\":1,\"active_window_id\":null}}\n",
        .event_after_subscribe_delay_ms = 150,
    };
    defer agent.close();
    try agent.start();

    var reg = try serverTestLoadAgentRegistry(allocator, &tmp, agent.listener.listen_address.getPort());
    defer reg.deinit();
    var pool = tools_mod.ConnectionPool.init(allocator);
    var h_pool = tools_mod.HelperPool.init(allocator);
    tools_mod.setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        tools_mod.clearTestGlobals();
    }

    var out_file = try tmp.dir.createFile("out.json", .{ .read = true, .truncate = true });
    defer out_file.close();
    var server = McpServer.init(allocator, std.fs.File.stdin(), out_file, tools_mod.handleTool);
    defer server.deinit();
    server.registerHelperEvents();
    defer helper_mod.setEventCallback(null);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const meta = "\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}}";
    const discover = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"server/discover\",\"params\":{{{s}}}}}", .{meta});
    try server.processLine(discover);
    const disc = try serverTestLastJson(a, &out_file);
    const disc_result = disc.object.get("result").?.object;
    try std.testing.expectEqualStrings("complete", disc_result.get("resultType").?.string);
    try std.testing.expectEqualStrings("2026-07-28", disc_result.get("supportedVersions").?.array.items[0].string);
    try std.testing.expect(disc_result.get("capabilities").?.object.get("resources").?.object.get("subscribe").?.bool);
    try std.testing.expectEqual(@as(i64, 0), disc_result.get("ttlMs").?.integer);
    try std.testing.expectEqualStrings("vnc-mcp-server", disc_result.get("_meta").?.object.get("io.modelcontextprotocol/serverInfo").?.object.get("name").?.string);

    // Removed/legacy-only methods are rejected in the stateless era.
    const init_req = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{{{s}}}}}", .{meta});
    try server.processLine(init_req);
    const init_resp = try serverTestLastJson(a, &out_file);
    try std.testing.expectEqual(@as(i64, -32601), init_resp.object.get("error").?.object.get("code").?.integer);

    try server.processLine("{\"jsonrpc\":\"2.0\",\"id\":20,\"method\":\"server/discover\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2099-01-01\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}");
    const bad_ver = try serverTestLastJson(a, &out_file);
    const bad_ver_err = bad_ver.object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, -32022), bad_ver_err.get("code").?.integer);
    try std.testing.expectEqualStrings("2026-07-28", bad_ver_err.get("data").?.object.get("supported").?.array.items[0].string);
    try std.testing.expectEqualStrings("2099-01-01", bad_ver_err.get("data").?.object.get("requested").?.string);
    try server.processLine("{\"jsonrpc\":\"2.0\",\"id\":21,\"method\":\"tools/list\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"}}}");
    const bad_caps = try serverTestLastJson(a, &out_file);
    try std.testing.expectEqual(@as(i64, -32602), bad_caps.object.get("error").?.object.get("code").?.integer);

    const listen = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"subscriptions/listen\",\"params\":{{{s},\"notifications\":{{\"toolsListChanged\":true,\"resourceSubscriptions\":[\"desktop://agent/windows\",\"desktop://agent/browser/dom?selector=h1\"]}}}}}}", .{meta});
    try server.processLine(listen);
    const ack = try serverTestLastJson(a, &out_file);
    try std.testing.expectEqualStrings("notifications/subscriptions/acknowledged", ack.object.get("method").?.string);
    const ack_params = ack.object.get("params").?.object;
    try std.testing.expectEqual(@as(i64, 7), ack_params.get("_meta").?.object.get("io.modelcontextprotocol/subscriptionId").?.integer);
    const ack_filter = ack_params.get("notifications").?.object;
    const ack_uris = ack_filter.get("resourceSubscriptions").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), ack_uris.len);
    try std.testing.expectEqualStrings("desktop://agent/windows", ack_uris[0].string);
    try std.testing.expect(ack_filter.get("toolsListChanged") == null);
    try std.testing.expectEqual(@as(u32, 1), agent.subscribe_calls.load(.acquire));

    var update: ?JsonValue = null;
    const update_deadline = nowNs() + 3 * std.time.ns_per_s;
    while (nowNs() < update_deadline) {
        std.Thread.sleep(25 * std.time.ns_per_ms);
        try server.processDueNotifications();
        const candidate = try serverTestLastJson(a, &out_file);
        if (candidate == .object) {
            if (candidate.object.get("method")) |m| {
                if (m == .string and std.mem.eql(u8, m.string, "notifications/resources/updated")) {
                    update = candidate;
                    break;
                }
            }
        }
    }
    try std.testing.expect(update != null);
    const update_obj = update.?.object;
    try std.testing.expectEqualStrings("notifications/resources/updated", update_obj.get("method").?.string);
    try std.testing.expectEqualStrings("desktop://agent/windows", update_obj.get("params").?.object.get("uri").?.string);
    try std.testing.expectEqual(@as(i64, 7), update_obj.get("params").?.object.get("_meta").?.object.get("io.modelcontextprotocol/subscriptionId").?.integer);

    const partial_cancel = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{{{s},\"requestId\":7}}}}", .{meta});
    const out_before_cancel = (try out_file.stat()).size;
    try server.processLine(partial_cancel);
    try std.testing.expectEqual(out_before_cancel, (try out_file.stat()).size);
    const cancel_deadline = nowNs() + 2 * std.time.ns_per_s;
    while (agent.subscribe_calls.load(.acquire) < 2 and nowNs() < cancel_deadline)
        std.Thread.sleep(5 * std.time.ns_per_ms);
    try std.testing.expect(agent.subscribe_calls.load(.acquire) >= 2);
    try std.testing.expectEqual(@as(usize, 0), server.subscriptions.count());
}

test "output writer stop releases queue backing storage" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var out_file = try tmp.dir.createFile("out.json", .{ .read = true, .truncate = true });
    defer out_file.close();
    var server = McpServer.init(allocator, std.fs.File.stdin(), out_file, tools_mod.handleTool);
    defer server.deinit();
    try server.startOutputWriter();
    try server.enqueueOutput("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/resources/updated\"}", true, true);
    server.stopOutputWriter();
    try std.testing.expectEqual(@as(usize, 0), server.out_queue.capacity);
    try std.testing.expectEqual(@as(usize, 0), server.out_queue.items.len);
}

test "MCP resource list, templates, and text reads use JSON-RPC shapes" {
    const allocator = std.testing.allocator;
    tools_mod.lockTestGlobals();
    defer tools_mod.unlockTestGlobals();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = McpScriptedAgent{
        .listener = try h_addr.listen(.{}),
        .window_list_reply = "{\"status\":\"ok\",\"data\":{\"windows\":[{\"title\":\"Editor\"}]}}\n",
        .clipboard_reply = "{\"status\":\"ok\",\"data\":{\"text\":\"line 1\\nline 2\\u000cpage\\b \\u00e9\"}}\n",
        .browser_screenshot_reply = "{\"status\":\"ok\",\"data\":{\"png_b64\":\"iVBORw0KGgo=\",\"element\":false,\"session_established\":false,\"elapsed_ms\":4}}\n",
        .rdp_dom_query_reply = "{\"status\":\"ok\",\"data\":{\"count\":1,\"nodes\":[{\"tag\":\"h1\",\"text\":\"RDP test\"}]}}\n",
    };
    defer agent.close();
    try agent.start();

    var reg = try serverTestLoadAgentRegistry(allocator, &tmp, agent.listener.listen_address.getPort());
    defer reg.deinit();
    var pool = tools_mod.ConnectionPool.init(allocator);
    var h_pool = tools_mod.HelperPool.init(allocator);
    tools_mod.setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        tools_mod.clearTestGlobals();
    }

    var out_file = try tmp.dir.createFile("out.json", .{ .read = true, .truncate = true });
    defer out_file.close();
    var server = McpServer.init(allocator, std.fs.File.stdin(), out_file, tools_mod.handleTool);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const lastResponse = struct {
        fn read(a: std.mem.Allocator, f: *std.fs.File) !JsonValue {
            try f.seekTo(0);
            const raw = try f.readToEndAlloc(a, 1024 * 1024);
            var end = raw.len;
            while (end > 0 and (raw[end - 1] == '\n' or raw[end - 1] == '\r')) end -= 1;
            var start = end;
            while (start > 0 and raw[start - 1] != '\n') start -= 1;
            return std.json.parseFromSliceLeaky(JsonValue, a, raw[start..end], .{});
        }
    }.read;

    try server.handleResourcesList(JsonValue{ .integer = 1 });
    const list_resp = try lastResponse(arena.allocator(), &out_file);
    const resources = list_resp.object.get("result").?.object.get("resources").?.array.items;
    const hasUri = struct {
        fn check(items: []const JsonValue, needle: []const u8) bool {
            for (items) |item| {
                const v = item.object.get("uri") orelse continue;
                if (v == .string and std.mem.eql(u8, v.string, needle)) return true;
            }
            return false;
        }
    }.check;
    try std.testing.expect(hasUri(resources, "vnc://screenshot"));
    try std.testing.expect(hasUri(resources, "desktop://agent"));
    try std.testing.expect(hasUri(resources, "desktop://agent/features"));
    try std.testing.expect(hasUri(resources, "desktop://agent/screenshot"));
    try std.testing.expect(hasUri(resources, "desktop://agent/windows"));
    try std.testing.expect(hasUri(resources, "desktop://agent/ui-tree"));
    try std.testing.expect(hasUri(resources, "desktop://agent/clipboard"));
    try std.testing.expect(hasUri(resources, "desktop://agent/browser/marionette"));
    try std.testing.expect(hasUri(resources, "desktop://agent/browser/console"));
    try std.testing.expect(hasUri(resources, "desktop://agent/browser/network"));

    try server.handleResourcesTemplatesList(JsonValue{ .integer = 2 });
    const tmpl_resp = try lastResponse(arena.allocator(), &out_file);
    const templates = tmpl_resp.object.get("result").?.object.get("resourceTemplates").?.array.items;
    try std.testing.expectEqual(@as(usize, 23), templates.len);

    const window_params = try std.json.parseFromSliceLeaky(JsonValue, arena.allocator(), "{\"uri\":\"desktop://agent/windows\"}", .{});
    try server.handleResourcesRead(JsonValue{ .integer = 3 }, window_params);
    const window_resp = try lastResponse(arena.allocator(), &out_file);
    const window_contents = window_resp.object.get("result").?.object.get("contents").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), window_contents.len);
    try std.testing.expectEqualStrings("application/json", window_contents[0].object.get("mimeType").?.string);
    try std.testing.expect(std.mem.indexOf(u8, window_contents[0].object.get("text").?.string, "\"title\":\"Editor\"") != null);
    try std.testing.expect(window_contents[0].object.get("blob") == null);

    const clip_params = try std.json.parseFromSliceLeaky(JsonValue, arena.allocator(), "{\"uri\":\"desktop://agent/clipboard\"}", .{});
    try server.handleResourcesRead(JsonValue{ .integer = 4 }, clip_params);
    const clip_resp = try lastResponse(arena.allocator(), &out_file);
    const clip_contents = clip_resp.object.get("result").?.object.get("contents").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), clip_contents.len);
    try std.testing.expectEqualStrings("text/plain", clip_contents[0].object.get("mimeType").?.string);
    try std.testing.expectEqualStrings("line 1\nline 2\x0cpage\x08 \xc3\xa9", clip_contents[0].object.get("text").?.string);

    const dom_params = try std.json.parseFromSliceLeaky(JsonValue, arena.allocator(), "{\"uri\":\"desktop://agent/browser/dom?selector=h1\"}", .{});
    try server.handleResourcesRead(JsonValue{ .integer = 6 }, dom_params);
    const dom_resp = try lastResponse(arena.allocator(), &out_file);
    const dom_contents = dom_resp.object.get("result").?.object.get("contents").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), dom_contents.len);
    try std.testing.expectEqualStrings("application/json", dom_contents[0].object.get("mimeType").?.string);
    try std.testing.expect(std.mem.indexOf(u8, dom_contents[0].object.get("text").?.string, "\"view\":\"dom\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, dom_contents[0].object.get("text").?.string, "\"text\":\"RDP test\"") != null);

    const browser_shot_params = try std.json.parseFromSliceLeaky(JsonValue, arena.allocator(), "{\"uri\":\"desktop://agent/browser/marionette/screenshot\"}", .{});
    try server.handleResourcesRead(JsonValue{ .integer = 7 }, browser_shot_params);
    const browser_shot_resp = try lastResponse(arena.allocator(), &out_file);
    const browser_shot_contents = browser_shot_resp.object.get("result").?.object.get("contents").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), browser_shot_contents.len);
    try std.testing.expectEqualStrings("image/png", browser_shot_contents[1].object.get("mimeType").?.string);
    try std.testing.expectEqualStrings("iVBORw0KGgo=", browser_shot_contents[1].object.get("blob").?.string);

    const missing_params = try std.json.parseFromSliceLeaky(JsonValue, arena.allocator(), "{\"uri\":\"desktop://missing\"}", .{});
    try server.handleResourcesRead(JsonValue{ .integer = 5 }, missing_params);
    const missing_resp = try lastResponse(arena.allocator(), &out_file);
    const err_obj = missing_resp.object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, -32602), err_obj.get("code").?.integer);
    try std.testing.expectEqualStrings("Resource not found", err_obj.get("message").?.string);

    // String request IDs are serialized as JSON strings, not raw text.
    try server.handleResourcesRead(JsonValue{ .string = "q\"\\\x0c" }, missing_params);
    const weird_id_resp = try lastResponse(arena.allocator(), &out_file);
    try std.testing.expectEqualStrings("q\"\\\x0c", weird_id_resp.object.get("id").?.string);
    try std.testing.expectEqualStrings("Resource not found", weird_id_resp.object.get("error").?.object.get("message").?.string);
}

test "MCP input reports probe failure as unsent without sending input" {
    const allocator = std.testing.allocator;
    tools_mod.lockTestGlobals();
    defer tools_mod.unlockTestGlobals();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = McpScriptedAgent{
        .listener = try h_addr.listen(.{}),
        .drop_capabilities_reply = true,
    };
    defer agent.close();
    try agent.start();

    var reg = try serverTestLoadAgentRegistry(allocator, &tmp, agent.listener.listen_address.getPort());
    defer reg.deinit();
    var pool = tools_mod.ConnectionPool.init(allocator);
    var h_pool = tools_mod.HelperPool.init(allocator);
    tools_mod.setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        tools_mod.clearTestGlobals();
    }

    var out_file = try tmp.dir.createFile("out.json", .{ .read = true, .truncate = true });
    defer out_file.close();
    var server = McpServer.init(allocator, std.fs.File.stdin(), out_file, tools_mod.handleTool);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const params = try std.json.parseFromSliceLeaky(JsonValue, arena.allocator(), "{\"name\":\"vnc_scroll\",\"arguments\":{\"x\":10,\"y\":20,\"amount\":3}}", .{});
    try server.handleToolsCall(JsonValue{ .integer = 1 }, params);
    const resp = try readMcpToolResponse(arena.allocator(), &out_file);
    try std.testing.expect(resp.is_error);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "unsent") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "outcome of the next") == null);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "may have run") == null);
    try std.testing.expectEqual(@as(u32, 0), agent.scroll_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.capabilities_calls.load(.acquire));
}

test "MCP resource read reports capability-gated command errors" {
    const allocator = std.testing.allocator;
    tools_mod.lockTestGlobals();
    defer tools_mod.unlockTestGlobals();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = McpScriptedAgent{
        .listener = try h_addr.listen(.{}),
        .capabilities_reply = "{\"status\":\"ok\",\"data\":{\"version\":\"0.9.0\",\"protocol\":1,\"commands\":[\"capabilities\"]}}\n",
    };
    defer agent.close();
    try agent.start();

    var reg = try serverTestLoadAgentRegistry(allocator, &tmp, agent.listener.listen_address.getPort());
    defer reg.deinit();
    var pool = tools_mod.ConnectionPool.init(allocator);
    var h_pool = tools_mod.HelperPool.init(allocator);
    tools_mod.setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        tools_mod.clearTestGlobals();
    }

    var out_file = try tmp.dir.createFile("out.json", .{ .read = true, .truncate = true });
    defer out_file.close();
    var server = McpServer.init(allocator, std.fs.File.stdin(), out_file, tools_mod.handleTool);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const params = try std.json.parseFromSliceLeaky(JsonValue, arena.allocator(), "{\"uri\":\"desktop://agent/windows\"}", .{});
    try server.handleResourcesRead(JsonValue{ .integer = 1 }, params);
    try out_file.seekTo(0);
    const raw = try out_file.readToEndAlloc(arena.allocator(), 1024 * 1024);
    const parsed = try std.json.parseFromSlice(JsonValue, arena.allocator(), raw, .{});
    defer parsed.deinit();
    const err_obj = parsed.value.object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, -32602), err_obj.get("code").?.integer);
    try std.testing.expectEqualStrings(
        "Resource unavailable: endpoint capabilities do not advertise the required WinMCP command",
        err_obj.get("message").?.string,
    );
}

test "MCP resource read frees its scoped allocations" {
    const allocator = std.testing.allocator;
    tools_mod.lockTestGlobals();
    defer tools_mod.unlockTestGlobals();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    const shot_reply = "{\"status\":\"ok\",\"data\":{\"width\":64,\"height\":64,\"jpeg_bytes\":3,\"content\":\"AAAA\"}}\n";
    var agent = McpScriptedAgent{
        .listener = try h_addr.listen(.{}),
        .screenshot_reply = shot_reply,
    };
    defer agent.close();
    try agent.start();

    var reg = try serverTestLoadAgentRegistry(allocator, &tmp, agent.listener.listen_address.getPort());
    defer reg.deinit();
    var pool = tools_mod.ConnectionPool.init(allocator);
    var h_pool = tools_mod.HelperPool.init(allocator);
    tools_mod.setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        tools_mod.clearTestGlobals();
    }

    var out_file = try tmp.dir.createFile("out.json", .{ .read = true, .truncate = true });
    defer out_file.close();
    var server = McpServer.init(allocator, std.fs.File.stdin(), out_file, tools_mod.handleTool);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const params = try std.json.parseFromSliceLeaky(JsonValue, arena.allocator(), "{\"uri\":\"vnc://screenshot\"}", .{});
    try server.handleResourcesRead(JsonValue{ .integer = 1 }, params);
    try out_file.seekTo(0);
    const raw = try out_file.readToEndAlloc(arena.allocator(), 1024 * 1024);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena.allocator(), raw, .{});
    const result = parsed.object.get("result") orelse return error.TestUnexpectedResult;
    const contents = result.object.get("contents") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), contents.array.items.len);
    try std.testing.expectEqualStrings("AAAA", contents.array.items[1].object.get("blob").?.string);
    try std.testing.expect(std.mem.indexOf(u8, contents.array.items[0].object.get("text").?.string, "64x64") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.screenshot_calls.load(.acquire));
}

test "MCP click deadline preserves confirmed click when optional capture expires" {
    const allocator = std.testing.allocator;
    tools_mod.lockTestGlobals();
    defer tools_mod.unlockTestGlobals();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var agent = McpScriptedAgent{
        .listener = try h_addr.listen(.{}),
        .click_delay_ms = 700,
        .marker_delay_ms = 700,
        .withhold_screenshot = true,
    };
    defer agent.close();
    try agent.start();

    var reg = try serverTestLoadAgentRegistry(allocator, &tmp, agent.listener.listen_address.getPort());
    defer reg.deinit();
    var pool = tools_mod.ConnectionPool.init(allocator);
    var h_pool = tools_mod.HelperPool.init(allocator);
    tools_mod.setup(allocator, &reg, &pool, &h_pool);
    defer {
        h_pool.deinit();
        pool.deinit();
        tools_mod.clearTestGlobals();
    }

    var out_file = try tmp.dir.createFile("out.json", .{ .read = true, .truncate = true });
    defer out_file.close();
    var server = McpServer.init(allocator, std.fs.File.stdin(), out_file, tools_mod.handleTool);
    server.tool_deadline_override_ns = 4 * std.time.ns_per_s;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const params = try std.json.parseFromSliceLeaky(JsonValue, arena.allocator(), "{\"name\":\"vnc_click\",\"arguments\":{\"x\":400,\"y\":200}}", .{});
    try server.handleToolsCall(JsonValue{ .integer = 1 }, params);
    const resp = try readMcpToolResponse(arena.allocator(), &out_file);
    try std.testing.expect(!resp.is_error);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "Clicked at (400, 200)") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "Click completed; no confirmation image was available") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.text, "Tool call timed out") == null);
    try std.testing.expectEqual(@as(usize, 1), resp.content_len);
    try std.testing.expectEqual(@as(u32, 1), agent.click_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.marker_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.screenshot_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), agent.screenshot_cursor_count.load(.acquire));
    try std.testing.expectEqual(@as(i32, 1), agent.screenshot_cursors[0]);
}

test "tools schema advertises browser action tools only" {
    const tools_json = @embedFile("tools_schema.json");
    var parsed = try std.json.parseFromSlice(JsonValue, std.testing.allocator, tools_json, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .array);
    const tools = parsed.value.array.items;
    try std.testing.expectEqual(@as(usize, 47), tools.len);
    const removed = [_][]const u8{
        "vnc_browser_find",
        "vnc_browser_text",
        "vnc_browser_screenshot",
        "vnc_browser_state",
        "vnc_browser_console",
        "vnc_browser_network",
        "vnc_browser_dom",
        "vnc_browser_navigate",
        "vnc_browser_click",
        "vnc_browser_type",
        "vnc_browser_reset",
    };
    const expected = [_][]const u8{
        "vnc_browser",
        "vnc_browser_eval",
        "vnc_browser_devtools_eval",
        "vnc_browser_devtools",
    };
    var seen = [_]bool{false} ** expected.len;
    var saw_batch = false;
    for (tools) |tool_val| {
        if (tool_val != .object) return error.TestUnexpectedResult;
        const name_val = tool_val.object.get("name") orelse return error.TestUnexpectedResult;
        if (name_val != .string) return error.TestUnexpectedResult;
        if (std.mem.eql(u8, name_val.string, "vnc_batch")) saw_batch = true;
        for (removed) |needle| {
            try std.testing.expect(!std.mem.eql(u8, name_val.string, needle));
        }
        for (expected, 0..) |want, i| {
            if (std.mem.eql(u8, name_val.string, want)) seen[i] = true;
        }
    }
    for (seen) |present| try std.testing.expect(present);
    try std.testing.expect(saw_batch);
}
