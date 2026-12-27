//! Minimal RFC 6455 WebSocket frame transport for loopback CDP connections.
//!
//! Usage notes:
//! - Masks all outbound client frames and handles inbound fragmentation.
//! - Replies to ping frames automatically with pong and discards pong frames.
//! - Rejects reserved bits, oversized payloads (> 64 MiB), and control frames > 125 B.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const ws_handshake = @import("ws_handshake.zig");

const max_ws_message_bytes: usize = 64 * 1024 * 1024;
const max_ws_control_bytes: usize = 125;

const FrameHeader = struct {
    fin: bool,
    opcode: u8,
    masked: bool,
    payload_len: usize,
    mask: [4]u8,
};

/// Buffered loopback WebSocket client tracking monotonically increasing CDP message IDs.
pub const WsClient = struct {
    allocator: Allocator,
    io: Io,
    stream: Io.net.Stream,
    reader: Io.net.Stream.Reader,
    writer: Io.net.Stream.Writer,
    next_id: u64 = 1,

    /// Complete the RFC 6455 HTTP/1.1 Upgrade handshake.
    pub fn handshake(self: *WsClient, host_header: []const u8, path: []const u8) !void {
        return ws_handshake.performHandshake(
            self.io,
            &self.reader,
            &self.writer,
            host_header,
            path,
        );
    }

    /// Encode, mask, and flush a single RFC 6455 frame.
    pub fn sendFrame(self: *WsClient, opcode: u8, payload: []const u8) !void {
        var mask: [4]u8 = undefined;
        self.io.random(&mask);

        const w = &self.writer.interface;
        var hdr: [14]u8 = undefined;
        var hdr_len: usize = 2;
        hdr[0] = 0x80 | (opcode & 0x0F);
        if (payload.len < 126) {
            hdr[1] = 0x80 | @as(u8, @intCast(payload.len));
        } else if (payload.len <= std.math.maxInt(u16)) {
            hdr[1] = 0x80 | 126;
            std.mem.writeInt(u16, hdr[2..4], @intCast(payload.len), .big);
            hdr_len = 4;
        } else {
            hdr[1] = 0x80 | 127;
            std.mem.writeInt(u64, hdr[2..10], payload.len, .big);
            hdr_len = 10;
        }
        @memcpy(hdr[hdr_len .. hdr_len + 4], &mask);
        hdr_len += 4;
        try w.writeAll(hdr[0..hdr_len]);

        var masked_buf: [4096]u8 = undefined;
        var offset: usize = 0;
        while (offset < payload.len) {
            const n = @min(masked_buf.len, payload.len - offset);
            for (0..n) |i| {
                masked_buf[i] = payload[offset + i] ^ mask[(offset + i) & 3];
            }
            try w.writeAll(masked_buf[0..n]);
            offset += n;
        }
        try w.flush();
    }

    /// Receive one complete (possibly fragmented) message as an allocator-owned slice.
    pub fn recvTextMessage(self: *WsClient) ![]u8 {
        const r = &self.reader.interface;
        var msg: std.ArrayList(u8) = .empty;
        errdefer msg.deinit(self.allocator);
        var started = false;

        while (true) {
            const fh = try readFrameHeader(r);
            switch (fh.opcode) {
                0x8 => return error.WsClosed,
                0x9, 0xA => try self.handleControlFrame(r, fh),
                0x0, 0x1, 0x2 => {
                    if (fh.opcode == 0x0) {
                        if (!started) return error.WsProtocolError;
                    } else {
                        if (started) return error.WsProtocolError;
                        started = true;
                    }
                    if (fh.payload_len > max_ws_message_bytes - msg.items.len) {
                        return error.WsMessageTooLarge;
                    }
                    const start = msg.items.len;
                    try msg.resize(self.allocator, start + fh.payload_len);
                    const dest = msg.items[start .. start + fh.payload_len];
                    try r.readSliceAll(dest);
                    if (fh.masked) unmaskInPlace(dest, fh.mask);
                    if (fh.fin) return msg.toOwnedSlice(self.allocator);
                },
                else => return error.WsProtocolError,
            }
        }
    }

    fn handleControlFrame(self: *WsClient, r: *Io.Reader, fh: FrameHeader) !void {
        if (fh.opcode == 0x9) {
            if (fh.payload_len > max_ws_control_bytes) return error.WsProtocolError;
            var ping_buf: [max_ws_control_bytes]u8 = undefined;
            const ping_data = ping_buf[0..fh.payload_len];
            try r.readSliceAll(ping_data);
            if (fh.masked) unmaskInPlace(ping_data, fh.mask);
            try self.sendFrame(0xA, ping_data);
            return;
        }
        var discard: [1024]u8 = undefined;
        var rem = fh.payload_len;
        while (rem > 0) {
            const n = @min(discard.len, rem);
            try r.readSliceAll(discard[0..n]);
            rem -= n;
        }
    }
};

fn readFrameHeader(r: *Io.Reader) !FrameHeader {
    var hdr: [2]u8 = undefined;
    try r.readSliceAll(&hdr);

    if ((hdr[0] & 0x70) != 0) return error.WsProtocolError;
    const len_byte = hdr[1] & 0x7F;
    const payload_len: usize = switch (len_byte) {
        126 => blk: {
            var ext: [2]u8 = undefined;
            try r.readSliceAll(&ext);
            break :blk std.mem.readInt(u16, &ext, .big);
        },
        127 => blk: {
            var ext: [8]u8 = undefined;
            try r.readSliceAll(&ext);
            const full = std.mem.readInt(u64, &ext, .big);
            if (full > max_ws_message_bytes) return error.WsMessageTooLarge;
            break :blk @intCast(full);
        },
        else => len_byte,
    };
    if (payload_len > max_ws_message_bytes) return error.WsMessageTooLarge;

    const masked = (hdr[1] & 0x80) != 0;
    var mask: [4]u8 = undefined;
    if (masked) try r.readSliceAll(&mask);

    return .{
        .fin = (hdr[0] & 0x80) != 0,
        .opcode = hdr[0] & 0x0F,
        .masked = masked,
        .payload_len = payload_len,
        .mask = mask,
    };
}

fn unmaskInPlace(buf: []u8, mask: [4]u8) void {
    for (buf, 0..) |*b, i| {
        b.* ^= mask[i & 3];
    }
}
