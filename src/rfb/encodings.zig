const std = @import("std");
const protocol = @import("protocol.zig");
const client_mod = @import("client.zig");

const log = std.log.scoped(.rfb);

const Client = client_mod.Client;
const Framebuffer = client_mod.Framebuffer;
const ClientError = client_mod.ClientError;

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
