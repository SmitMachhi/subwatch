//! DevTools WebSocket endpoint discovery from headless browser stderr.
//!
//! Usage notes:
//! - Reads up to `max_browser_output_bytes` looking for `DevTools listening on ws://...`.
//! - Supports IPv4 and bracketed IPv6 loopback authorities with non-zero ports.
//! - Call `WsEndpoint.deinit(allocator)` to release `host_header` and `path`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const cdp = @import("cdp.zig");
const CdpJob = cdp.CdpJob;

const devtools_prefix = "DevTools listening on ";
const max_browser_output_bytes: usize = 256 * 1024;
const max_stderr_capture_bytes: usize = 4096;

/// Parsed DevTools WebSocket TCP address, HTTP Host header, and request path.
pub const WsEndpoint = struct {
    addr: Io.net.IpAddress,
    host_header: []u8,
    path: []u8,

    /// Release allocator-owned header and path slices.
    pub fn deinit(self: *WsEndpoint, allocator: Allocator) void {
        allocator.free(self.host_header);
        allocator.free(self.path);
    }
};

const ParsedAuthority = struct {
    addr: Io.net.IpAddress,
    host_header: []const u8,
};

/// Read the spawned browser's stderr until the DevTools WebSocket URL appears.
pub fn readDevToolsEndpoint(job: *CdpJob) !WsEndpoint {
    const stderr_file = job.child.stderr orelse {
        job.setError(error.ScreenshotFailed, "Browser stderr pipe is unavailable.", .{});
        return error.ScreenshotFailed;
    };

    var read_buf: [4096]u8 = undefined;
    var file_reader = stderr_file.readerStreaming(job.io, &read_buf);
    var err_acc: std.ArrayList(u8) = .empty;
    defer err_acc.deinit(job.allocator);
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(job.allocator);

    var total_read: usize = 0;
    var chunk: [1024]u8 = undefined;
    while (total_read < max_browser_output_bytes) {
        const n = file_reader.interface.readSliceShort(&chunk) catch |err| {
            const real_err = file_reader.err orelse err;
            if (real_err == error.Canceled) return error.Canceled;
            setStderrReadFailure(job, real_err, err_acc.items);
            return error.ScreenshotFailed;
        };
        if (n == 0) break;
        total_read += n;

        const slice = chunk[0..n];
        if (err_acc.items.len < max_stderr_capture_bytes) {
            const take = @min(slice.len, max_stderr_capture_bytes - err_acc.items.len);
            try err_acc.appendSlice(job.allocator, slice[0..take]);
        }
        if (try scanChunkForEndpoint(job.allocator, &line_buf, slice)) |ep| {
            return ep;
        }
    }

    if (line_buf.items.len > 0) {
        if (try parseDevToolsLine(job.allocator, line_buf.items)) |ep| {
            return ep;
        }
    }
    setEarlyExitFailure(job, err_acc.items);
    return error.ScreenshotFailed;
}

fn scanChunkForEndpoint(
    allocator: Allocator,
    line_buf: *std.ArrayList(u8),
    slice: []const u8,
) !?WsEndpoint {
    var pos: usize = 0;
    while (pos < slice.len) {
        const nl = std.mem.indexOfScalarPos(u8, slice, pos, '\n');
        const seg = if (nl) |idx| slice[pos..idx] else slice[pos..];
        try line_buf.appendSlice(allocator, seg);
        if (nl) |idx| {
            if (try parseDevToolsLine(allocator, line_buf.items)) |ep| {
                return ep;
            }
            line_buf.clearRetainingCapacity();
            pos = idx + 1;
        } else {
            break;
        }
    }
    return null;
}

fn setStderrReadFailure(job: *CdpJob, real_err: anyerror, stderr_acc: []const u8) void {
    const snippet = singleLineSnippet(stderr_acc, 200);
    if (snippet.len > 0) {
        job.setError(error.ScreenshotFailed, "Failed reading browser stderr: {s} ({s})", .{ @errorName(real_err), snippet });
    } else {
        job.setError(error.ScreenshotFailed, "Failed reading browser stderr: {s}", .{@errorName(real_err)});
    }
}

fn setEarlyExitFailure(job: *CdpJob, stderr_acc: []const u8) void {
    const snippet = singleLineSnippet(stderr_acc, 200);
    if (snippet.len > 0) {
        job.setError(error.ScreenshotFailed, "Browser exited before DevTools was ready: {s}", .{snippet});
    } else {
        job.setError(error.ScreenshotFailed, "Browser exited before printing DevTools WebSocket URL.", .{});
    }
}

fn parseDevToolsLine(allocator: Allocator, raw_line: []const u8) !?WsEndpoint {
    const marker = std.mem.indexOf(u8, raw_line, devtools_prefix) orelse return null;
    const after = raw_line[marker + devtools_prefix.len ..];
    const url_end = std.mem.indexOfAny(u8, after, " \t\r\n") orelse after.len;
    const url = after[0..url_end];
    if (!std.mem.startsWith(u8, url, "ws://")) return null;

    const rest = url["ws://".len..];
    const slash_idx = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..slash_idx];
    const path = if (slash_idx < rest.len) rest[slash_idx..] else "/";

    const parsed_addr = parseLoopbackAuthority(authority) orelse return null;
    const host_header = try allocator.dupe(u8, parsed_addr.host_header);
    errdefer allocator.free(host_header);
    const path_copy = try allocator.dupe(u8, path);
    return .{
        .addr = parsed_addr.addr,
        .host_header = host_header,
        .path = path_copy,
    };
}

fn parseLoopbackAuthority(authority: []const u8) ?ParsedAuthority {
    if (authority.len == 0) return null;
    if (authority[0] == '[') {
        const close_bracket = std.mem.indexOfScalar(u8, authority, ']') orelse return null;
        if (close_bracket + 2 > authority.len or authority[close_bracket + 1] != ':') return null;
        const host = authority[1..close_bracket];
        const port_str = authority[close_bracket + 2 ..];
        const port = std.fmt.parseInt(u16, port_str, 10) catch return null;
        if (port == 0) return null;
        const addr = Io.net.IpAddress.parseIp6(host, port) catch return null;
        return .{ .addr = addr, .host_header = authority[0 .. close_bracket + 1] };
    }
    const colon = std.mem.lastIndexOfScalar(u8, authority, ':') orelse return null;
    const host = authority[0..colon];
    const port_str = authority[colon + 1 ..];
    const port = std.fmt.parseInt(u16, port_str, 10) catch return null;
    if (port == 0) return null;
    const addr = Io.net.IpAddress.parseIp4(host, port) catch return null;
    return .{ .addr = addr, .host_header = authority };
}

fn singleLineSnippet(raw: []const u8, max_len: usize) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return "";
    const end = std.mem.indexOfAny(u8, trimmed, "\r\n") orelse trimmed.len;
    const line = trimmed[0..end];
    return if (line.len > max_len) line[0..max_len] else line;
}
