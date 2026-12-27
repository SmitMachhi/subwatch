//! RFC 6455 HTTP/1.1 WebSocket Upgrade handshake client.
//!
//! Usage notes:
//! - Generates a random 16-byte nonce, sends an Upgrade request, and validates
//!   both HTTP 101 status and the SHA-1 `Sec-WebSocket-Accept` response header.
//! - Propagates `error.Canceled` when the underlying reader is canceled.

const std = @import("std");
const Io = std.Io;

const ws_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const max_ws_header_bytes: usize = 16 * 1024;
const accept_b64_len = std.base64.standard.Encoder.calcSize(std.crypto.hash.Sha1.digest_length);

/// Execute the client-side WebSocket Upgrade handshake on `reader`/`writer`.
pub fn performHandshake(
    io: Io,
    reader: *Io.net.Stream.Reader,
    writer: *Io.net.Stream.Writer,
    host_header: []const u8,
    path: []const u8,
) !void {
    var key_raw: [16]u8 = undefined;
    io.random(&key_raw);
    var key_buf: [std.base64.standard.Encoder.calcSize(key_raw.len)]u8 = undefined;
    const key_b64 = std.base64.standard.Encoder.encode(&key_buf, &key_raw);

    try sendUpgradeRequest(&writer.interface, host_header, path, key_b64);

    var expected_buf: [accept_b64_len]u8 = undefined;
    const expected_accept = computeExpectedAccept(key_b64, &expected_buf);

    try verifyHandshakeResponse(reader, expected_accept);
}

fn sendUpgradeRequest(
    w: *Io.Writer,
    host_header: []const u8,
    path: []const u8,
    key_b64: []const u8,
) !void {
    try w.print(
        "GET {s} HTTP/1.1\r\n" ++
            "Host: {s}\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: {s}\r\n" ++
            "Sec-WebSocket-Version: 13\r\n\r\n",
        .{ path, host_header, key_b64 },
    );
    try w.flush();
}

fn computeExpectedAccept(key_b64: []const u8, out_buf: *[accept_b64_len]u8) []const u8 {
    var sha1 = std.crypto.hash.Sha1.init(.{});
    sha1.update(key_b64);
    sha1.update(ws_guid);
    var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
    sha1.final(&digest);
    return std.base64.standard.Encoder.encode(out_buf, &digest);
}

fn verifyHandshakeResponse(
    reader: *Io.net.Stream.Reader,
    expected_accept: []const u8,
) !void {
    const r = &reader.interface;
    var header_bytes: usize = 0;
    var line_index: usize = 0;
    var status_ok = false;
    var accept_ok = false;

    while (true) {
        const raw_line = r.takeDelimiterInclusive('\n') catch {
            if (reader.err) |e| {
                if (e == error.Canceled) return error.Canceled;
            }
            return error.WsHandshakeFailed;
        };
        header_bytes += raw_line.len;
        if (header_bytes > max_ws_header_bytes) return error.WsHandshakeFailed;

        const line = std.mem.trimEnd(u8, raw_line, "\r\n");
        if (line.len == 0) break;

        if (line_index == 0) {
            if (!isHttp101StatusLine(line)) return error.WsHandshakeFailed;
            status_ok = true;
        } else if (std.mem.indexOfScalar(u8, line, ':')) |colon| {
            const name = std.mem.trim(u8, line[0..colon], " \t");
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "sec-websocket-accept")) {
                if (!std.mem.eql(u8, value, expected_accept)) {
                    return error.WsHandshakeFailed;
                }
                accept_ok = true;
            }
        }
        line_index += 1;
    }

    if (!status_ok or !accept_ok) return error.WsHandshakeFailed;
}

fn isHttp101StatusLine(line: []const u8) bool {
    var tok = std.mem.tokenizeScalar(u8, line, ' ');
    const version = tok.next() orelse return false;
    const status = tok.next() orelse return false;
    if (!std.mem.startsWith(u8, version, "HTTP/1.")) return false;
    return std.mem.eql(u8, status, "101");
}
