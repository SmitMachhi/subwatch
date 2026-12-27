//! CDP JSON-RPC job state, command calls, and PNG response decoding.
//!
//! Usage notes:
//! - Owns `CdpJob` shared across the screenshot timeout task and CDP pipeline.
//! - `call` encodes a JSON-RPC request, ignores unrelated async events, and
//!   optionally extracts a nested string field from `result`.
//! - `decodeAndValidatePng` checks base64 validity and the 8-byte PNG signature.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const ws_mod = @import("ws.zig");
const WsClient = ws_mod.WsClient;

const png_magic = "\x89PNG\r\n\x1a\n";

/// Shared state for a single headless Chromium CDP capture task.
pub const CdpJob = struct {
    allocator: Allocator,
    io: Io,
    child: *std.process.Child,
    html: []const u8,
    png_bytes: ?[]u8 = null,
    err_msg: ?[]u8 = null,
    err_code: ?anyerror = null,

    /// Replace the recorded error code and formatted message on `self`.
    pub fn setError(self: *CdpJob, err: anyerror, comptime fmt: []const u8, args: anytype) void {
        if (self.err_msg) |old| self.allocator.free(old);
        self.err_msg = std.fmt.allocPrint(self.allocator, fmt, args) catch null;
        self.err_code = err;
    }

    /// Clear any recorded error state after a successful capture.
    pub fn clearError(self: *CdpJob) void {
        self.err_code = null;
        if (self.err_msg) |msg| {
            self.allocator.free(msg);
            self.err_msg = null;
        }
    }
};

/// Send one CDP command and wait for its matching response id.
pub fn call(
    ws: *WsClient,
    job: *CdpJob,
    method: []const u8,
    session_id: ?[]const u8,
    params_json: ?[]const u8,
    result_path: []const []const u8,
    check_exception_details: bool,
) !?[]u8 {
    const cid = ws.next_id;
    ws.next_id += 1;

    var out: Io.Writer.Allocating = .init(ws.allocator);
    defer out.deinit();
    try encodeCommand(&out.writer, cid, method, session_id, params_json);
    try ws.sendFrame(0x1, out.written());

    while (true) {
        const raw = try ws.recvTextMessage();
        defer ws.allocator.free(raw);

        var parsed = std.json.parseFromSlice(std.json.Value, ws.allocator, raw, .{}) catch {
            job.setError(error.ScreenshotFailed, "Invalid JSON from CDP during {s}.", .{method});
            return error.ScreenshotFailed;
        };
        defer parsed.deinit();

        if (parsed.value != .object) continue;
        const obj = parsed.value.object;
        const id_val = obj.get("id") orelse continue;
        if (id_val != .integer or id_val.integer != @as(i64, @intCast(cid))) continue;

        return try extractResultField(
            ws.allocator,
            job,
            method,
            obj,
            result_path,
            check_exception_details,
        );
    }
}

/// Decode a base64 PNG payload from CDP and verify the 8-byte PNG signature.
pub fn decodeAndValidatePng(allocator: Allocator, job: *CdpJob, b64_png: []const u8) ![]u8 {
    const png_len = std.base64.standard.Decoder.calcSizeForSlice(b64_png) catch {
        job.setError(error.ScreenshotFailed, "Browser returned invalid base64 PNG data.", .{});
        return error.ScreenshotFailed;
    };
    const png_bytes = try allocator.alloc(u8, png_len);
    errdefer allocator.free(png_bytes);
    std.base64.standard.Decoder.decode(png_bytes, b64_png) catch {
        job.setError(error.ScreenshotFailed, "Browser returned invalid base64 PNG data.", .{});
        return error.ScreenshotFailed;
    };
    if (png_bytes.len < png_magic.len or !std.mem.eql(u8, png_bytes[0..png_magic.len], png_magic)) {
        job.setError(error.ScreenshotFailed, "Browser returned data without valid PNG signature.", .{});
        return error.ScreenshotFailed;
    }
    return png_bytes;
}

fn encodeCommand(
    w: *Io.Writer,
    cid: u64,
    method: []const u8,
    session_id: ?[]const u8,
    params_json: ?[]const u8,
) !void {
    try w.print("{{\"id\":{d},\"method\":", .{cid});
    try std.json.Stringify.encodeJsonString(method, .{}, w);
    if (session_id) |sid| {
        try w.writeAll(",\"sessionId\":");
        try std.json.Stringify.encodeJsonString(sid, .{}, w);
    }
    if (params_json) |params| {
        try w.writeAll(",\"params\":");
        try w.writeAll(params);
    }
    try w.writeByte('}');
}

fn extractResultField(
    allocator: Allocator,
    job: *CdpJob,
    method: []const u8,
    obj: std.json.ObjectMap,
    result_path: []const []const u8,
    check_exception_details: bool,
) !?[]u8 {
    if (obj.get("error")) |err_val| {
        const err_msg = extractErrorMessage(err_val);
        job.setError(error.ScreenshotFailed, "CDP error in {s}: {s}", .{ method, err_msg });
        return error.ScreenshotFailed;
    }

    const result_val = obj.get("result") orelse {
        if (result_path.len == 0) return null;
        job.setError(error.ScreenshotFailed, "CDP response for {s} is missing result.", .{method});
        return error.ScreenshotFailed;
    };

    if (check_exception_details and result_val == .object) {
        if (result_val.object.get("exceptionDetails") != null) {
            job.setError(error.ScreenshotFailed, "Page evaluation failed during {s}.", .{method});
            return error.ScreenshotFailed;
        }
    }

    if (result_path.len == 0) return null;
    var cur = result_val;
    for (result_path) |key| {
        if (cur != .object) {
            job.setError(error.ScreenshotFailed, "CDP response for {s} is missing field {s}.", .{ method, key });
            return error.ScreenshotFailed;
        }
        cur = cur.object.get(key) orelse {
            job.setError(error.ScreenshotFailed, "CDP response for {s} is missing field {s}.", .{ method, key });
            return error.ScreenshotFailed;
        };
    }
    if (cur != .string) {
        job.setError(error.ScreenshotFailed, "CDP response for {s} had non-string result field.", .{method});
        return error.ScreenshotFailed;
    }
    return try allocator.dupe(u8, cur.string);
}

fn extractErrorMessage(err_val: std.json.Value) []const u8 {
    if (err_val != .object) return "unknown error";
    const msg = err_val.object.get("message") orelse return "unknown error";
    return if (msg == .string) msg.string else "unknown error";
}
