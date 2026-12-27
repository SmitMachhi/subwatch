//! http.zig - Single HTTP GET with decompression and `Io.Select` timeout racing.
//!
//! Zig 0.17.1 `std.http.Client` lacks a native timeout option. Each request races
//! the HTTP GET against `std.Io.sleep(timeout_ms)` and drains any canceled task
//! before returning so shared `client` and `allocator` are never raced. Falls back
//! to a synchronous request if concurrency is unavailable. With glibc, `getaddrinfo()`
//! cannot be canceled mid-call.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const user_agent = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";

pub const Response = struct {
    status: std.http.Status,
    body: []u8,
    content_type: ?[]u8,

    pub fn deinit(self: *Response, allocator: Allocator) void {
        allocator.free(self.body);
        if (self.content_type) |ct| allocator.free(ct);
        self.body = &.{};
        self.content_type = null;
    }
};

const Outcome = union(enum) {
    fetch: ?Response,
    timer: void,
};

/// Fetches `url` with a bounded timeout and max body size. Returns null on timeout or error.
pub fn getWithTimeout(
    allocator: Allocator,
    io: Io,
    client: *std.http.Client,
    url: []const u8,
    max_bytes: usize,
    timeout_ms: u64,
) ?Response {
    var select_buf: [2]Outcome = undefined;
    var select = Io.Select(Outcome).init(io, &select_buf);

    select.concurrent(.fetch, fetchTask, .{ client, allocator, url, max_bytes }) catch {
        return httpGetOnce(client, allocator, url, max_bytes) catch null;
    };
    select.concurrent(.timer, sleepTask, .{ io, timeout_ms }) catch {
        var unused: ?Response = null;
        drainSelect(&select, allocator, &unused, false);
        return httpGetOnce(client, allocator, url, max_bytes) catch null;
    };

    const first = select.await() catch {
        var unused: ?Response = null;
        drainSelect(&select, allocator, &unused, false);
        return null;
    };

    var winner: ?Response = switch (first) {
        .fetch => |resp| resp,
        .timer => null,
    };
    drainSelect(&select, allocator, &winner, true);
    return winner;
}

fn fetchTask(
    client: *std.http.Client,
    allocator: Allocator,
    url: []const u8,
    max_bytes: usize,
) ?Response {
    return httpGetOnce(client, allocator, url, max_bytes) catch null;
}

fn sleepTask(io: Io, timeout_ms: u64) void {
    const ms: i64 = if (timeout_ms > std.math.maxInt(i64)) std.math.maxInt(i64) else @intCast(timeout_ms);
    Io.sleep(io, .fromMilliseconds(ms), .awake) catch {};
}

fn drainSelect(
    select: *Io.Select(Outcome),
    allocator: Allocator,
    winner: *?Response,
    keep_winner: bool,
) void {
    while (select.cancel()) |leftover| {
        switch (leftover) {
            .fetch => |maybe_resp| if (maybe_resp) |r| {
                var copy = r;
                if (keep_winner and winner.* == null) {
                    winner.* = copy;
                } else {
                    copy.deinit(allocator);
                }
            },
            .timer => {},
        }
    }
}

fn httpGetOnce(
    client: *std.http.Client,
    allocator: Allocator,
    url: []const u8,
    max_bytes: usize,
) !Response {
    const uri = try std.Uri.parse(url);
    var req = try client.request(.GET, uri, .{
        .redirect_behavior = @fromBackingInt(@intCast(5)),
        .headers = .{
            .user_agent = .{ .override = user_agent },
        },
        .extra_headers = &.{
            .{ .name = "Accept", .value = "image/avif,image/webp,image/png,image/svg+xml,image/*;q=0.8,text/html;q=0.7,*/*;q=0.5" },
        },
    });
    defer req.deinit();

    try req.sendBodiless();

    var redirect_buf: [8 * 1024]u8 = undefined;
    var response = try req.receiveHead(&redirect_buf);
    if (response.head.status.class() != .success) return error.HttpStatusNotOk;

    const content_type: ?[]u8 = if (response.head.content_type) |ct|
        try allocator.dupe(u8, ct)
    else
        null;
    errdefer if (content_type) |ct| allocator.free(ct);

    const body = try readDecompressedBody(allocator, &response, max_bytes);
    return .{
        .status = response.head.status,
        .body = body,
        .content_type = content_type,
    };
}

fn readDecompressedBody(
    allocator: Allocator,
    response: *std.http.Client.Response,
    max_bytes: usize,
) ![]u8 {
    const decompress_buf: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try allocator.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try allocator.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    defer if (decompress_buf.len > 0) allocator.free(decompress_buf);

    var transfer_buf: [4096]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);
    return reader.allocRemaining(allocator, .limited(max_bytes));
}
