const std = @import("std");
const protocol = @import("protocol.zig");
const client_mod = @import("client.zig");

const zlib = @cImport({
    @cInclude("zlib.h");
});

const log = std.log.scoped(.rfb);

const Client = client_mod.Client;
const Framebuffer = client_mod.Framebuffer;
const ClientError = client_mod.ClientError;

const max_wire_bytes: usize = 64 * 1024 * 1024;
const max_output_bytes: usize = 160 * 1024 * 1024;
const tight_max_width: usize = 2048;
const tight_min_compress: usize = 12;

const ZlibStream = struct {
    strm: zlib.z_stream = std.mem.zeroes(zlib.z_stream),
    active: bool = false,

    fn deinit(self: *ZlibStream) void {
        if (self.active) {
            _ = zlib.inflateEnd(&self.strm);
            self.active = false;
        }
    }

    fn resetIfActive(self: *ZlibStream) ClientError!void {
        if (!self.active) return;
        if (zlib.inflateReset(&self.strm) != zlib.Z_OK) return error.ProtocolError;
    }

    fn ensure(self: *ZlibStream) ClientError!void {
        if (self.active) return;
        self.strm = std.mem.zeroes(zlib.z_stream);
        const rc = zlib.inflateInit_(&self.strm, zlib.ZLIB_VERSION, @sizeOf(zlib.z_stream));
        if (rc == zlib.Z_MEM_ERROR) return error.OutOfMemory;
        if (rc != zlib.Z_OK) return error.ProtocolError;
        self.active = true;
    }

    /// Inflate one complete flushed chunk (RFC 1950 zlib stream with
    /// Z_SYNC_FLUSH boundaries) into an owned buffer, bounded by max_out.
    /// The z_stream state is retained across calls so servers can continue
    /// the same compression stream across rectangles.
    fn inflateOwned(
        self: *ZlibStream,
        allocator: std.mem.Allocator,
        input: []const u8,
        max_out: usize,
    ) ClientError![]u8 {
        try self.ensure();
        self.strm.next_in = @constCast(input.ptr);
        self.strm.avail_in = @intCast(input.len);
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(allocator);
        var chunk: [16384]u8 = undefined;

        while (true) {
            self.strm.next_out = @ptrCast(&chunk);
            self.strm.avail_out = chunk.len;
            const avail_before = self.strm.avail_in;
            const rc = zlib.inflate(&self.strm, zlib.Z_SYNC_FLUSH);
            if (rc != zlib.Z_OK and rc != zlib.Z_STREAM_END and rc != zlib.Z_BUF_ERROR) {
                return error.ProtocolError;
            }
            const produced = chunk.len - self.strm.avail_out;
            if (produced > 0) {
                if (out.items.len + produced > max_out) return error.ProtocolError;
                out.appendSlice(allocator, chunk[0..produced]) catch return error.OutOfMemory;
            }
            if (rc == zlib.Z_STREAM_END) {
                if (self.strm.avail_in != 0) return error.ProtocolError;
                self.deinit();
                return out.toOwnedSlice(allocator) catch return error.OutOfMemory;
            }
            if (self.strm.avail_in == 0) {
                if (produced == 0) {
                    return out.toOwnedSlice(allocator) catch return error.OutOfMemory;
                }
                // Output can still be buffered after input was consumed.
                continue;
            }
            if (produced == 0 and self.strm.avail_in == avail_before) {
                return error.ProtocolError;
            }
        }
    }
};

pub const Decoder = struct {
    zlib_stream: ZlibStream = .{},
    zrle_stream: ZlibStream = .{},
    tight_streams: [4]ZlibStream = .{ .{}, .{}, .{}, .{} },

    pub fn deinit(self: *Decoder) void {
        self.zlib_stream.deinit();
        self.zrle_stream.deinit();
        for (&self.tight_streams) |*s| s.deinit();
    }
};

fn ensureDecoder(client: *Client) ClientError!*Decoder {
    if (client.compressed) |decoder| return decoder;
    const decoder = client.allocator.create(Decoder) catch return error.OutOfMemory;
    decoder.* = .{};
    client.compressed = decoder;
    return decoder;
}

fn readU32Be(client: *Client) ClientError!u32 {
    var buf: [4]u8 = undefined;
    try client.readExact(&buf);
    return std.mem.readInt(u32, &buf, .big);
}

fn readWire(client: *Client, len: usize) ClientError![]u8 {
    if (len == 0 or len > max_wire_bytes) return error.ProtocolError;
    const data = client.allocator.alloc(u8, len) catch return error.OutOfMemory;
    errdefer client.allocator.free(data);
    try client.readExact(data);
    return data;
}

fn validateRect(fb: *const Framebuffer, rect: protocol.RectHeader) ClientError!void {
    if (rect.width == 0 or rect.height == 0) return error.ProtocolError;
    const x: usize = rect.x;
    const y: usize = rect.y;
    const w: usize = rect.width;
    const h: usize = rect.height;
    if (x + w > fb.width or y + h > fb.height) return error.ProtocolError;
}

fn blitRawPixels(fb: *Framebuffer, rect: protocol.RectHeader, raw: []const u8) void {
    const bpp: usize = fb.pixel_format.bytesPerPixel();
    const row_bytes = @as(usize, rect.width) * bpp;
    for (0..rect.height) |row| {
        const y = @as(usize, rect.y) + row;
        const src = raw[row * row_bytes ..][0..row_bytes];
        const dst_off = (y * @as(usize, fb.width) + @as(usize, rect.x)) * bpp;
        @memcpy(fb.data[dst_off..][0..row_bytes], src);
    }
}

fn decodePixelRgb(data: []const u8, pf: protocol.PixelFormat) [3]u8 {
    const bpp: usize = pf.bytesPerPixel();
    var raw: u32 = 0;
    if (bpp == 4) {
        raw = if (pf.big_endian)
            std.mem.readInt(u32, data[0..4], .big)
        else
            std.mem.readInt(u32, data[0..4], .little);
    } else if (bpp == 2) {
        raw = if (pf.big_endian)
            std.mem.readInt(u16, data[0..2], .big)
        else
            std.mem.readInt(u16, data[0..2], .little);
    } else if (bpp == 1) {
        raw = data[0];
    } else if (bpp == 3) {
        raw = if (pf.big_endian)
            (@as(u32, data[0]) << 16) | (@as(u32, data[1]) << 8) | data[2]
        else
            (@as(u32, data[2]) << 16) | (@as(u32, data[1]) << 8) | data[0];
    }
    const r: u8 = if (pf.red_max > 0)
        @truncate(((raw >> @intCast(pf.red_shift)) & pf.red_max) * 255 / pf.red_max)
    else
        0;
    const g: u8 = if (pf.green_max > 0)
        @truncate(((raw >> @intCast(pf.green_shift)) & pf.green_max) * 255 / pf.green_max)
    else
        0;
    const b: u8 = if (pf.blue_max > 0)
        @truncate(((raw >> @intCast(pf.blue_shift)) & pf.blue_max) * 255 / pf.blue_max)
    else
        0;
    return .{ r, g, b };
}

fn writeRawPixel(fb: *Framebuffer, x: usize, y: usize, raw_bytes: []const u8, bpp: usize) void {
    if (x >= fb.width or y >= fb.height or raw_bytes.len < bpp) return;
    const off = (y * @as(usize, fb.width) + x) * bpp;
    @memcpy(fb.data[off..][0..bpp], raw_bytes[0..bpp]);
}

const CpixelMode = enum { same, low3, high3 };
const CpixelLayout = struct {
    len: usize,
    mode: CpixelMode,
};

fn channelBits(max: u16) u8 {
    if (max == 0) return 0;
    var v = max;
    var bits: u8 = 0;
    while (v != 0) : (v >>= 1) bits += 1;
    return bits;
}

fn channelFits(pf: protocol.PixelFormat, low: bool) bool {
    if (!pf.true_colour or pf.bits_per_pixel != 32 or pf.depth > 24) return false;
    const channels = [_]struct { shift: u8, max: u16 }{
        .{ .shift = pf.red_shift, .max = pf.red_max },
        .{ .shift = pf.green_shift, .max = pf.green_max },
        .{ .shift = pf.blue_shift, .max = pf.blue_max },
    };
    for (channels) |ch| {
        if (ch.shift >= 32) return false;
        const bits: u32 = channelBits(ch.max);
        const lo: u32 = ch.shift;
        const hi: u32 = lo + bits;
        if (low) {
            if (hi > 24) return false;
        } else {
            if (lo < 8 or hi > 32) return false;
        }
    }
    return true;
}

fn cpixelLayout(pf: protocol.PixelFormat) CpixelLayout {
    if (channelFits(pf, true)) return .{ .len = 3, .mode = .low3 };
    if (channelFits(pf, false)) return .{ .len = 3, .mode = .high3 };
    return .{ .len = pf.bytesPerPixel(), .mode = .same };
}

fn writeCpixel(fb: *Framebuffer, x: usize, y: usize, bytes: []const u8, layout: CpixelLayout) void {
    if (layout.mode == .same) {
        writeRawPixel(fb, x, y, bytes, layout.len);
        return;
    }
    if (bytes.len < 3) return;
    var wire: [4]u8 = undefined;
    const big = fb.pixel_format.big_endian;
    if (layout.mode == .low3) {
        if (big) {
            wire = .{ 0, bytes[0], bytes[1], bytes[2] };
        } else {
            wire = .{ bytes[0], bytes[1], bytes[2], 0 };
        }
    } else {
        if (big) {
            wire = .{ bytes[0], bytes[1], bytes[2], 0 };
        } else {
            wire = .{ 0, bytes[0], bytes[1], bytes[2] };
        }
    }
    writeRawPixel(fb, x, y, &wire, 4);
}

const TpixelLayout = struct {
    len: usize,
    pure_rgb: bool,
};

fn tpixelLayout(pf: protocol.PixelFormat) TpixelLayout {
    const pure = pf.true_colour and
        pf.bits_per_pixel == 32 and
        pf.depth == 24 and
        pf.red_max == 255 and
        pf.green_max == 255 and
        pf.blue_max == 255 and
        pf.red_shift < 32 and pf.green_shift < 32 and pf.blue_shift < 32 and
        @as(u32, pf.red_shift) + 8 <= 32 and
        @as(u32, pf.green_shift) + 8 <= 32 and
        @as(u32, pf.blue_shift) + 8 <= 32;
    if (pure) return .{ .len = 3, .pure_rgb = true };
    return .{ .len = pf.bytesPerPixel(), .pure_rgb = false };
}

fn writeTpixel(fb: *Framebuffer, x: usize, y: usize, bytes: []const u8, layout: TpixelLayout) void {
    if (x >= fb.width or y >= fb.height) return;
    if (layout.pure_rgb) {
        if (bytes.len < 3) return;
        fb.setPixelRgb(@intCast(x), @intCast(y), .{ bytes[0], bytes[1], bytes[2] });
    } else {
        writeRawPixel(fb, x, y, bytes, layout.len);
    }
}

/// Decode a Cursor pseudo-encoding (-239) rectangle: cursor pixels
/// first, then a per-pixel validity bitmask (rfbproto: pixels, mask).
/// The rect x,y is the cursor hotspot (xhot/yhot): the offset within the
/// shape that sits on the pointer. Screen position is not part of this
/// encoding; servers report it separately via PointerPos. A zero-sized
/// rect hides the cursor and carries no payload.
pub fn decodeCursor(client: *Client, fb: *Framebuffer, rect: protocol.RectHeader) ClientError!void {
    if (rect.width == 0 or rect.height == 0) {
        if (client.cursor) |*c| c.visible = false;
        return;
    }
    // Cursor dimensions arrive on the wire; bound the payload before
    // allocating. A rect beyond the budget would desync the stream, so
    // drop the connection instead of parsing from inside its payload.
    const max_dim: usize = 512;
    const bpp: usize = fb.pixel_format.bytesPerPixel();
    const payload: usize = (@as(usize, rect.width) * rect.height * bpp) +
        ((@as(usize, rect.width) + 7) / 8) * rect.height;
    if (rect.width > max_dim or rect.height > max_dim or payload > 1 << 20) {
        log.warn("cursor rect {d}x{d} exceeds budget, dropping connection", .{ rect.width, rect.height });
        client.disconnect();
        return error.ProtocolError;
    }
    const alloc = client.allocator;

    const pixels = alloc.alloc(u8, @as(usize, rect.width) * rect.height * bpp) catch |err| {
        log.warn("cursor pixels allocation failed; dropping connection", .{});
        client.retire();
        return err;
    };
    errdefer alloc.free(pixels);
    try client.readExact(pixels);

    const mask_len = ((@as(usize, rect.width) + 7) / 8) * rect.height;
    const mask = alloc.alloc(u8, mask_len) catch |err| {
        log.warn("cursor mask allocation failed; dropping connection", .{});
        client.retire();
        return err;
    };
    errdefer alloc.free(mask);
    try client.readExact(mask);

    if (client.cursor) |*old| old.deinit();
    client.cursor = client_mod.Cursor{
        .hotspot_x = rect.x,
        .hotspot_y = rect.y,
        .width = rect.width,
        .height = rect.height,
        .visible = true,
        .pixels = pixels,
        .mask = mask,
        .allocator = alloc,
    };
}

/// Decode a Raw encoding rectangle into the framebuffer
pub fn decodeRaw(client: *Client, fb: *Framebuffer, rect: protocol.RectHeader) ClientError!void {
    const bpp: usize = fb.pixel_format.bytesPerPixel();
    const row_bytes = @as(usize, rect.width) * bpp;

    // Read row by row directly into framebuffer
    for (0..rect.height) |row| {
        const y = @as(usize, rect.y) + row;
        if (y >= fb.height) break;

        const fb_offset = (y * @as(usize, fb.width) + @as(usize, rect.x)) * bpp;
        const copy_width = @min(@as(usize, rect.width), @as(usize, fb.width) - @as(usize, rect.x));
        const copy_bytes = copy_width * bpp;

        // Read the full row from wire
        if (copy_bytes == row_bytes) {
            // Common case: rect fits entirely in framebuffer
            try client.readExact(fb.data[fb_offset .. fb_offset + copy_bytes]);
        } else {
            // Rect extends beyond framebuffer edge — read full row, copy what fits
            var row_buf: [16384]u8 = undefined;
            if (row_bytes <= row_buf.len) {
                try client.readExact(row_buf[0..row_bytes]);
                @memcpy(fb.data[fb_offset .. fb_offset + copy_bytes], row_buf[0..copy_bytes]);
            } else {
                // Very wide row — read in chunks
                var remaining = row_bytes;
                var written: usize = 0;
                while (remaining > 0) {
                    const chunk = @min(remaining, row_buf.len);
                    try client.readExact(row_buf[0..chunk]);
                    if (written < copy_bytes) {
                        const to_copy = @min(chunk, copy_bytes - written);
                        @memcpy(fb.data[fb_offset + written .. fb_offset + written + to_copy], row_buf[0..to_copy]);
                        written += to_copy;
                    }
                    remaining -= chunk;
                }
            }
        }
    }
}

/// Decode a Zlib encoding rectangle (6): 4-byte big-endian compressed length
/// followed by a chunk from the connection's persistent zlib stream. The
/// decompressed bytes are raw pixels in the negotiated pixel format.
pub fn decodeZlib(client: *Client, fb: *Framebuffer, rect: protocol.RectHeader) ClientError!void {
    try validateRect(fb, rect);
    const len: usize = try readU32Be(client);
    const input = try readWire(client, len);
    defer client.allocator.free(input);
    const bpp: usize = fb.pixel_format.bytesPerPixel();
    const expected = @as(usize, rect.width) * @as(usize, rect.height) * bpp;
    if (expected > max_output_bytes) return error.ProtocolError;
    const decoder = try ensureDecoder(client);
    const raw = try decoder.zlib_stream.inflateOwned(client.allocator, input, expected);
    defer client.allocator.free(raw);
    if (raw.len != expected) return error.ProtocolError;
    blitRawPixels(fb, rect, raw);
}

fn readSlice(buf: []const u8, pos: *usize, len: usize) ClientError![]const u8 {
    if (pos.* + len > buf.len) return error.ProtocolError;
    const out = buf[pos.*..][0..len];
    pos.* += len;
    return out;
}

fn applyZrleRun(
    fb: *Framebuffer,
    rect: protocol.RectHeader,
    tile_x: usize,
    tile_y: usize,
    tile_w: usize,
    tile_h: usize,
    start: usize,
    run_len: usize,
    pixel: []const u8,
    layout: CpixelLayout,
) ClientError!void {
    const total = tile_w * tile_h;
    if (start > total or run_len > total - start) return error.ProtocolError;
    var i: usize = 0;
    while (i < run_len) : (i += 1) {
        const idx = start + i;
        const col = idx % tile_w;
        const row = idx / tile_w;
        writeCpixel(fb, @as(usize, rect.x) + tile_x + col, @as(usize, rect.y) + tile_y + row, pixel, layout);
    }
}

/// Decode a ZRLE encoding rectangle (16).
pub fn decodeZrle(client: *Client, fb: *Framebuffer, rect: protocol.RectHeader) ClientError!void {
    try validateRect(fb, rect);
    const len: usize = try readU32Be(client);
    const input = try readWire(client, len);
    defer client.allocator.free(input);

    const layout = cpixelLayout(fb.pixel_format);
    const w: usize = rect.width;
    const h: usize = rect.height;
    const tiles_x = (w + 63) / 64;
    const tiles_y = (h + 63) / 64;
    const tiles = tiles_x * tiles_y;
    const pixels = std.math.mul(usize, w, h) catch return error.ProtocolError;
    const max_out = std.math.mul(usize, pixels, layout.len + 1) catch return error.ProtocolError;
    const palette_extra = std.math.mul(usize, tiles, 127 * layout.len + 8) catch return error.ProtocolError;
    const bound = std.math.add(usize, max_out, palette_extra) catch return error.ProtocolError;
    if (bound > max_output_bytes) return error.ProtocolError;

    const decoder = try ensureDecoder(client);
    const buf = try decoder.zrle_stream.inflateOwned(client.allocator, input, bound);
    defer client.allocator.free(buf);

    var pos: usize = 0;
    var ty: usize = 0;
    while (ty < h) : (ty += 64) {
        const tile_h = @min(64, h - ty);
        var tx: usize = 0;
        while (tx < w) : (tx += 64) {
            const tile_w = @min(64, w - tx);
            const sub = (try readSlice(buf, &pos, 1))[0];
            const total = tile_w * tile_h;

            if (sub == 0) {
                for (0..tile_h) |row| {
                    for (0..tile_w) |col| {
                        const px = try readSlice(buf, &pos, layout.len);
                        writeCpixel(fb, @as(usize, rect.x) + tx + col, @as(usize, rect.y) + ty + row, px, layout);
                    }
                }
            } else if (sub == 1) {
                const px = try readSlice(buf, &pos, layout.len);
                for (0..tile_h) |row| {
                    for (0..tile_w) |col| {
                        writeCpixel(fb, @as(usize, rect.x) + tx + col, @as(usize, rect.y) + ty + row, px, layout);
                    }
                }
            } else if (sub >= 2 and sub <= 16) {
                const palette_count: usize = sub;
                const palette_bytes = try readSlice(buf, &pos, palette_count * layout.len);
                const bits: usize = if (palette_count == 2) 1 else if (palette_count <= 4) 2 else 4;
                const mask: u8 = @intCast((@as(u16, 1) << @intCast(bits)) - 1);
                const row_bytes = (tile_w * bits + 7) / 8;
                for (0..tile_h) |row| {
                    const row_data = try readSlice(buf, &pos, row_bytes);
                    for (0..tile_w) |col| {
                        const bit_pos = col * bits;
                        const byte = row_data[bit_pos / 8];
                        const shift: u3 = @intCast(8 - bits - (bit_pos % 8));
                        const index: usize = (byte >> shift) & mask;
                        if (index >= palette_count) return error.ProtocolError;
                        const px = palette_bytes[index * layout.len ..][0..layout.len];
                        writeCpixel(fb, @as(usize, rect.x) + tx + col, @as(usize, rect.y) + ty + row, px, layout);
                    }
                }
            } else if (sub == 128) {
                var index: usize = 0;
                while (index < total) {
                    const px = try readSlice(buf, &pos, layout.len);
                    var run_len: usize = 1;
                    while (true) {
                        const b = (try readSlice(buf, &pos, 1))[0];
                        run_len += b;
                        if (b != 255) break;
                    }
                    try applyZrleRun(fb, rect, tx, ty, tile_w, tile_h, index, run_len, px, layout);
                    index += run_len;
                }
            } else if (sub == 129 or (sub >= 17 and sub <= 127)) {
                return error.ProtocolError;
            } else {
                const palette_count: usize = sub - 128;
                const palette_bytes = try readSlice(buf, &pos, palette_count * layout.len);
                var index: usize = 0;
                while (index < total) {
                    const code = (try readSlice(buf, &pos, 1))[0];
                    const pal_idx: usize = code & 0x7F;
                    if (pal_idx >= palette_count) return error.ProtocolError;
                    var run_len: usize = 1;
                    if ((code & 0x80) != 0) {
                        while (true) {
                            const b = (try readSlice(buf, &pos, 1))[0];
                            run_len += b;
                            if (b != 255) break;
                        }
                    }
                    const px = palette_bytes[pal_idx * layout.len ..][0..layout.len];
                    try applyZrleRun(fb, rect, tx, ty, tile_w, tile_h, index, run_len, px, layout);
                    index += run_len;
                }
            }
        }
    }
    if (pos != buf.len) return error.ProtocolError;
}

fn readCompactLen(client: *Client) ClientError!usize {
    var b: [1]u8 = undefined;
    try client.readExact(&b);
    var len: usize = b[0] & 0x7F;
    if ((b[0] & 0x80) != 0) {
        try client.readExact(&b);
        len |= @as(usize, b[0] & 0x7F) << 7;
        if ((b[0] & 0x80) != 0) {
            try client.readExact(&b);
            len |= @as(usize, b[0]) << 14;
        }
    }
    if (len == 0 or len > max_wire_bytes) return error.ProtocolError;
    return len;
}

fn readExactAlloc(client: *Client, len: usize) ClientError![]u8 {
    const data = client.allocator.alloc(u8, len) catch return error.OutOfMemory;
    errdefer client.allocator.free(data);
    try client.readExact(data);
    return data;
}

fn rgbToPixelBytes(pf: protocol.PixelFormat, rgb: [3]u8, out: *[4]u8) ClientError!void {
    const bpp: usize = pf.bytesPerPixel();
    if (bpp < 1 or bpp > 4) return error.ProtocolError;
    if (pf.red_shift >= 32 or pf.green_shift >= 32 or pf.blue_shift >= 32) return error.ProtocolError;
    const r: u32 = if (pf.red_max > 0) (@as(u32, rgb[0]) * @as(u32, pf.red_max)) / 255 else 0;
    const g: u32 = if (pf.green_max > 0) (@as(u32, rgb[1]) * @as(u32, pf.green_max)) / 255 else 0;
    const b: u32 = if (pf.blue_max > 0) (@as(u32, rgb[2]) * @as(u32, pf.blue_max)) / 255 else 0;
    const raw: u32 = (r << @intCast(pf.red_shift)) |
        (g << @intCast(pf.green_shift)) |
        (b << @intCast(pf.blue_shift));
    if (bpp == 4) {
        if (pf.big_endian) {
            std.mem.writeInt(u32, out, raw, .big);
        } else {
            std.mem.writeInt(u32, out, raw, .little);
        }
    } else if (bpp == 2) {
        const v: u16 = @truncate(raw);
        if (pf.big_endian) {
            std.mem.writeInt(u16, out[0..2], v, .big);
        } else {
            std.mem.writeInt(u16, out[0..2], v, .little);
        }
    } else if (bpp == 1) {
        out[0] = @truncate(raw);
    } else {
        if (pf.big_endian) {
            out[0] = @truncate(raw >> 16);
            out[1] = @truncate(raw >> 8);
            out[2] = @truncate(raw);
        } else {
            out[0] = @truncate(raw);
            out[1] = @truncate(raw >> 8);
            out[2] = @truncate(raw >> 16);
        }
    }
}

fn tightReadPalette(
    client: *Client,
    pf: protocol.PixelFormat,
    tpixel: TpixelLayout,
    count: usize,
    out: *[256][4]u8,
) ClientError!void {
    const total = count * tpixel.len;
    const bytes = try readExactAlloc(client, total);
    defer client.allocator.free(bytes);
    const bpp: usize = pf.bytesPerPixel();
    for (0..count) |i| {
        const px = bytes[i * tpixel.len ..][0..tpixel.len];
        if (tpixel.pure_rgb) {
            try rgbToPixelBytes(pf, .{ px[0], px[1], px[2] }, &out[i]);
        } else {
            if (tpixel.len != bpp) return error.ProtocolError;
            @memcpy(out[i][0..bpp], px);
        }
    }
}

fn readRawPixelValue(bytes: []const u8, pf: protocol.PixelFormat) u32 {
    const bpp: usize = pf.bytesPerPixel();
    if (bpp == 4) {
        return if (pf.big_endian)
            std.mem.readInt(u32, bytes[0..4], .big)
        else
            std.mem.readInt(u32, bytes[0..4], .little);
    } else if (bpp == 2) {
        return if (pf.big_endian)
            std.mem.readInt(u16, bytes[0..2], .big)
        else
            std.mem.readInt(u16, bytes[0..2], .little);
    } else if (bpp == 1) {
        return bytes[0];
    }
    return 0;
}

fn writeRawPixelValue(fb: *Framebuffer, x: usize, y: usize, raw: u32) void {
    const pf = fb.pixel_format;
    const bpp: usize = pf.bytesPerPixel();
    var wire: [4]u8 = undefined;
    if (bpp == 4) {
        if (pf.big_endian) {
            std.mem.writeInt(u32, &wire, raw, .big);
        } else {
            std.mem.writeInt(u32, &wire, raw, .little);
        }
    } else if (bpp == 2) {
        const v: u16 = @truncate(raw);
        if (pf.big_endian) {
            std.mem.writeInt(u16, wire[0..2], v, .big);
        } else {
            std.mem.writeInt(u16, wire[0..2], v, .little);
        }
    } else if (bpp == 1) {
        wire[0] = @truncate(raw);
    } else {
        return;
    }
    writeRawPixel(fb, x, y, wire[0..bpp], bpp);
}

fn applyTightCopy(fb: *Framebuffer, rect: protocol.RectHeader, data: []const u8, tpixel: TpixelLayout) ClientError!void {
    const w: usize = rect.width;
    const h: usize = rect.height;
    const need = w * h * tpixel.len;
    if (data.len < need) return error.ProtocolError;
    if (!tpixel.pure_rgb) {
        blitRawPixels(fb, rect, data);
        return;
    }
    for (0..h) |row| {
        for (0..w) |col| {
            const px = data[(row * w + col) * 3 ..][0..3];
            writeTpixel(fb, @as(usize, rect.x) + col, @as(usize, rect.y) + row, px, tpixel);
        }
    }
}

fn applyTightPalette(
    fb: *Framebuffer,
    rect: protocol.RectHeader,
    data: []const u8,
    palette: *const [256][4]u8,
    palette_count: usize,
) ClientError!void {
    const w: usize = rect.width;
    const h: usize = rect.height;
    const bpp: usize = fb.pixel_format.bytesPerPixel();
    const bits: usize = if (palette_count == 2) 1 else 8;
    const row_bytes = (w * bits + 7) / 8;
    if (data.len < row_bytes * h) return error.ProtocolError;
    for (0..h) |row| {
        const row_data = data[row * row_bytes ..][0..row_bytes];
        for (0..w) |col| {
            const index: usize = if (bits == 1)
                (row_data[col / 8] >> @intCast(7 - (col % 8))) & 1
            else
                row_data[col];
            if (index >= palette_count) return error.ProtocolError;
            writeRawPixel(
                fb,
                @as(usize, rect.x) + col,
                @as(usize, rect.y) + row,
                palette[index][0..bpp],
                bpp,
            );
        }
    }
}

fn applyTightGradient(
    fb: *Framebuffer,
    rect: protocol.RectHeader,
    data: []const u8,
    tpixel: TpixelLayout,
    pf: protocol.PixelFormat,
) ClientError!void {
    if (!pf.true_colour or (pf.bits_per_pixel != 16 and pf.bits_per_pixel != 32)) {
        return error.ProtocolError;
    }
    const w: usize = rect.width;
    const h: usize = rect.height;
    const need = w * h * tpixel.len;
    if (data.len < need) return error.ProtocolError;
    const allocator = fb.allocator;

    if (tpixel.pure_rgb) {
        const prev_row = allocator.alloc(u8, w * 3) catch return error.OutOfMemory;
        defer allocator.free(prev_row);
        const this_row = allocator.alloc(u8, w * 3) catch return error.OutOfMemory;
        defer allocator.free(this_row);
        @memset(prev_row, 0);
        for (0..h) |row| {
            const row_data = data[row * w * 3 ..][0 .. w * 3];
            var pix: [3]u8 = undefined;
            for (0..3) |c| {
                pix[c] = prev_row[c] +% row_data[c];
                this_row[c] = pix[c];
            }
            fb.setPixelRgb(@intCast(rect.x), @intCast(@as(usize, rect.y) + row), pix);
            for (1..w) |col| {
                for (0..3) |c| {
                    var est: i32 = @as(i32, prev_row[col * 3 + c]) +
                        @as(i32, pix[c]) -
                        @as(i32, prev_row[(col - 1) * 3 + c]);
                    if (est < 0) est = 0;
                    if (est > 255) est = 255;
                    pix[c] = @truncate(@as(u32, @intCast(est)) + row_data[col * 3 + c]);
                    this_row[col * 3 + c] = pix[c];
                }
                fb.setPixelRgb(@intCast(@as(usize, rect.x) + col), @intCast(@as(usize, rect.y) + row), pix);
            }
            @memcpy(prev_row, this_row);
        }
        return;
    }

    const m = [_]u16{ pf.red_max, pf.green_max, pf.blue_max };
    if (pf.red_shift >= 32 or pf.green_shift >= 32 or pf.blue_shift >= 32) {
        return error.ProtocolError;
    }
    const shifts = [_]u5{ @intCast(pf.red_shift), @intCast(pf.green_shift), @intCast(pf.blue_shift) };
    const prev_row = allocator.alloc(u16, w * 3) catch return error.OutOfMemory;
    defer allocator.free(prev_row);
    const this_row = allocator.alloc(u16, w * 3) catch return error.OutOfMemory;
    defer allocator.free(this_row);
    @memset(prev_row, 0);
    for (0..h) |row| {
        var pix: [3]u16 = undefined;
        for (0..w) |col| {
            const raw = readRawPixelValue(data[(row * w + col) * tpixel.len ..][0..tpixel.len], pf);
            for (0..3) |c| {
                const diff = raw >> shifts[c];
                var est: i32 = undefined;
                if (col == 0) {
                    est = @intCast(prev_row[c]);
                    const v: u32 = diff + @as(u32, @intCast(est));
                    pix[c] = @intCast(v & m[c]);
                } else {
                    est = @as(i32, prev_row[col * 3 + c]) +
                        @as(i32, pix[c]) -
                        @as(i32, prev_row[(col - 1) * 3 + c]);
                    if (est < 0) est = 0;
                    if (est > @as(i32, m[c])) est = @intCast(m[c]);
                    const v: u32 = diff + @as(u32, @intCast(est));
                    pix[c] = @intCast(v & m[c]);
                }
                this_row[col * 3 + c] = pix[c];
            }
            const out_raw: u32 = (@as(u32, pix[0]) << shifts[0]) |
                (@as(u32, pix[1]) << shifts[1]) |
                (@as(u32, pix[2]) << shifts[2]);
            writeRawPixelValue(fb, @as(usize, rect.x) + col, @as(usize, rect.y) + row, out_raw);
        }
        @memcpy(prev_row, this_row);
    }
}

/// Decode a Tight encoding rectangle (7): fill, basic copy/palette/gradient
/// filters with four persistent zlib streams, explicit stream resets, and
/// compact length headers. JPEG and Tight WITHOUT zlib are rejected because
/// neither capability is advertised in SetEncodings.
pub fn decodeTight(client: *Client, fb: *Framebuffer, rect: protocol.RectHeader) ClientError!void {
    try validateRect(fb, rect);
    if (rect.width > tight_max_width) return error.ProtocolError;
    const decoder = try ensureDecoder(client);

    var ctl_buf: [1]u8 = undefined;
    try client.readExact(&ctl_buf);
    const ctl = ctl_buf[0];
    const reset_bits = ctl & 0x0F;
    for (0..4) |i| {
        if ((reset_bits & (@as(u8, 1) << @intCast(i))) != 0) {
            try decoder.tight_streams[i].resetIfActive();
        }
    }
    const control = ctl >> 4;
    const pf = fb.pixel_format;
    const tpixel = tpixelLayout(pf);

    if (control == 0x08) {
        const px = try readExactAlloc(client, tpixel.len);
        defer client.allocator.free(px);
        const w: usize = rect.width;
        const h: usize = rect.height;
        if (tpixel.pure_rgb) {
            const rgb = [3]u8{ px[0], px[1], px[2] };
            for (0..h) |row| {
                for (0..w) |col| {
                    fb.setPixelRgb(
                        @intCast(@as(usize, rect.x) + col),
                        @intCast(@as(usize, rect.y) + row),
                        rgb,
                    );
                }
            }
        } else {
            for (0..h) |row| {
                for (0..w) |col| {
                    writeRawPixel(fb, @as(usize, rect.x) + col, @as(usize, rect.y) + row, px, tpixel.len);
                }
            }
        }
        return;
    }
    if (control == 0x09 or control == 0x0A or control == 0x0E) return error.UnsupportedEncoding;

    var read_filter = false;
    var stream_id: usize = 0;
    switch (control) {
        0...3 => {
            stream_id = control & 0x03;
        },
        4...7 => {
            stream_id = control & 0x03;
            read_filter = true;
        },
        else => return error.ProtocolError,
    }

    var filter_id: u8 = 0;
    if (read_filter) {
        var fid: [1]u8 = undefined;
        try client.readExact(&fid);
        filter_id = fid[0];
    }

    var palette: [256][4]u8 = undefined;
    var palette_count: usize = 0;
    var bits_pixel: usize = tpixel.len * 8;
    switch (filter_id) {
        0 => {},
        1 => {
            var cb: [1]u8 = undefined;
            try client.readExact(&cb);
            palette_count = @as(usize, cb[0]) + 1;
            if (palette_count < 2) return error.ProtocolError;
            try tightReadPalette(client, pf, tpixel, palette_count, &palette);
            bits_pixel = if (palette_count == 2) 1 else 8;
        },
        2 => {
            if (!pf.true_colour or (pf.bits_per_pixel != 16 and pf.bits_per_pixel != 32)) {
                return error.ProtocolError;
            }
            bits_pixel = tpixel.len * 8;
        },
        else => return error.ProtocolError,
    }

    const row_size = (@as(usize, rect.width) * bits_pixel + 7) / 8;
    const raw_len = row_size * @as(usize, rect.height);
    if (raw_len > max_output_bytes) return error.ProtocolError;
    const filtered = if (raw_len < tight_min_compress) blk: {
        break :blk try readExactAlloc(client, raw_len);
    } else blk: {
        const comp_len = try readCompactLen(client);
        const input = try readWire(client, comp_len);
        defer client.allocator.free(input);
        const out = try decoder.tight_streams[stream_id].inflateOwned(client.allocator, input, raw_len);
        if (out.len != raw_len) {
            client.allocator.free(out);
            return error.ProtocolError;
        }
        break :blk out;
    };
    defer client.allocator.free(filtered);

    switch (filter_id) {
        0 => try applyTightCopy(fb, rect, filtered, tpixel),
        1 => try applyTightPalette(fb, rect, filtered, &palette, palette_count),
        2 => try applyTightGradient(fb, rect, filtered, tpixel, pf),
        else => return error.ProtocolError,
    }
}

test "CPIXEL layout selects 3-byte low/high forms and fallback" {
    var low = protocol.PixelFormat.default_rgb888;
    var layout = cpixelLayout(low);
    try std.testing.expectEqual(@as(usize, 3), layout.len);
    try std.testing.expectEqual(CpixelMode.low3, layout.mode);

    // 32bpp container with RGB565 channels still fits the low three bytes.
    low.depth = 16;
    low.red_max = 31;
    low.green_max = 63;
    low.blue_max = 31;
    low.red_shift = 11;
    low.green_shift = 5;
    low.blue_shift = 0;
    layout = cpixelLayout(low);
    try std.testing.expectEqual(@as(usize, 3), layout.len);
    try std.testing.expectEqual(CpixelMode.low3, layout.mode);

    var high = protocol.PixelFormat.default_rgb888;
    high.red_shift = 24;
    high.green_shift = 16;
    high.blue_shift = 8;
    layout = cpixelLayout(high);
    try std.testing.expectEqual(@as(usize, 3), layout.len);
    try std.testing.expectEqual(CpixelMode.high3, layout.mode);

    var wide = protocol.PixelFormat.default_rgb888;
    wide.red_shift = 20;
    wide.green_shift = 10;
    wide.blue_shift = 0;
    layout = cpixelLayout(wide);
    try std.testing.expectEqual(@as(usize, 4), layout.len);
    try std.testing.expectEqual(CpixelMode.same, layout.mode);

    var sixteen = protocol.PixelFormat.default_rgb888;
    sixteen.bits_per_pixel = 16;
    sixteen.depth = 16;
    layout = cpixelLayout(sixteen);
    try std.testing.expectEqual(@as(usize, 2), layout.len);
    try std.testing.expectEqual(CpixelMode.same, layout.mode);
}

test "Tight gradient rejects 8bpp pixel formats" {
    var pf = protocol.PixelFormat.default_rgb888;
    pf.bits_per_pixel = 8;
    pf.depth = 8;
    pf.red_shift = 0;
    pf.green_shift = 0;
    pf.blue_shift = 0;
    pf.red_max = 7;
    pf.green_max = 7;
    pf.blue_max = 3;
    var fb = try Framebuffer.init(std.testing.allocator, 1, 1, pf);
    defer fb.deinit();
    try std.testing.expectError(error.ProtocolError, applyTightGradient(&fb, .{ .x = 0, .y = 0, .width = 1, .height = 1, .encoding = .tight }, &[_]u8{ 0, 0, 0 }, tpixelLayout(pf), pf));
}
