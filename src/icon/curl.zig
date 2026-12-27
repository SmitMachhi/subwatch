//! curl.zig - Single HTTP/HTTPS GET via the system `curl` binary.
//!
//! Avoids pulling `std.http.Client`, TLS, and decompression decoders into the
//! binary. Resolves `curl` explicitly from `env_map["PATH"]` (Zig 0.17.1
//! `std.process.spawn` falls back to a default PATH when PATH is unset),
//! writes the response body to an exclusive 0600 temp file always deleted on
//! exit, and enforces a hard `max_bytes` read cap.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const user_agent = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";
const accept_header = "Accept: image/avif,image/webp,image/png,image/svg+xml,image/*;q=0.8,text/html;q=0.7,*/*;q=0.5";
const max_content_type_bytes: usize = 256;

pub const Error = error{
    CurlNotFound,
    OutOfMemory,
};

pub const Response = struct {
    body: []u8,
    content_type: ?[]u8,

    pub fn deinit(self: *Response, allocator: Allocator) void {
        allocator.free(self.body);
        if (self.content_type) |ct| allocator.free(ct);
        self.body = &.{};
        self.content_type = null;
    }
};

const ContentTypeBuf = struct {
    buf: [max_content_type_bytes]u8 = undefined,
    len: usize = 0,

    fn slice(self: *const ContentTypeBuf) []const u8 {
        return self.buf[0..self.len];
    }
};

fn formatU64(buf: *[20]u8, val: u64) []const u8 {
    return std.fmt.bufPrint(buf, "{d}", .{val}) catch unreachable;
}

/// Fetches `url` via `curl` with bounded timeout and body size.
/// Returns `error.CurlNotFound` immediately if `curl` is missing from `PATH`.
/// Non-zero `curl` exits (timeouts, HTTP errors, oversized bodies) return `null`.
pub fn get(
    allocator: Allocator,
    io: Io,
    env_map: *const std.process.Environ.Map,
    url: []const u8,
    max_bytes: usize,
    timeout_ms: u64,
) Error!?Response {
    const curl_path = (try findCurlInPath(allocator, io, env_map)) orelse return error.CurlNotFound;
    defer allocator.free(curl_path);

    const tmp_path = (try createTempOutputFile(allocator, io, env_map)) orelse return null;
    defer {
        Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
        allocator.free(tmp_path);
    }

    const max_sec: u64 = if (timeout_ms > std.math.maxInt(u64) - 999)
        std.math.maxInt(u64) / 1000
    else
        @max(@as(u64, 1), (timeout_ms + 999) / 1000);
    var connect_buf: [20]u8 = undefined;
    var max_time_buf: [20]u8 = undefined;
    var max_size_buf: [20]u8 = undefined;
    const argv = [_][]const u8{
        curl_path,           "-q",            "-s",               "--fail",
        "-g",                "-L",            "--max-redirs",     "5",
        "--proto",           "=http,https",   "--proto-redir",    "=http,https",
        "--connect-timeout", formatU64(&connect_buf, @min(max_sec, 5)),
        "--max-time",        formatU64(&max_time_buf, max_sec),
        "--max-filesize",    formatU64(&max_size_buf, max_bytes),
        "-A",                user_agent,      "-H",               accept_header,
        "-w",                "%{content_type}", "-o",             tmp_path,
        "--",                url,
    };

    const raw_ct = (try runCurl(io, &argv)) orelse return null;
    const body = (try readFileCapped(allocator, io, tmp_path, max_bytes)) orelse return null;
    errdefer allocator.free(body);

    const ct_trimmed = std.mem.trim(u8, raw_ct.slice(), " \t\r\n");
    const content_type: ?[]u8 = if (ct_trimmed.len > 0) try allocator.dupe(u8, ct_trimmed) else null;
    return .{ .body = body, .content_type = content_type };
}

fn runCurl(io: Io, argv: []const []const u8) Error!?ContentTypeBuf {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.CurlNotFound,
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var waited = false;
    defer if (!waited) child.kill(io);

    var ct: ContentTypeBuf = .{};
    if (child.stdout) |stdout_file| readCappedAndDrain(io, stdout_file, &ct);

    const term = child.wait(io) catch return null;
    waited = true;
    return switch (term) {
        .exited => |code| if (code == 0) ct else null,
        else => null,
    };
}

fn readCappedAndDrain(io: Io, file: Io.File, ct: *ContentTypeBuf) void {
    var read_buf: [512]u8 = undefined;
    var reader = file.readerStreaming(io, &read_buf);
    var scratch: [256]u8 = undefined;
    while (true) {
        const dest = if (ct.len < ct.buf.len) ct.buf[ct.len..] else scratch[0..];
        const n = reader.interface.readSliceShort(dest) catch return;
        if (n == 0) return;
        if (ct.len < ct.buf.len) ct.len += n;
    }
}

fn readFileCapped(allocator: Allocator, io: Io, path: []const u8, max_bytes: usize) Error!?[]u8 {
    var file = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);

    var read_buf: [4096]u8 = undefined;
    var file_reader = file.readerStreaming(io, &read_buf);
    return file_reader.interface.allocRemaining(allocator, .limited(max_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return null,
        else => return null,
    };
}

fn findCurlInPath(allocator: Allocator, io: Io, env_map: *const std.process.Environ.Map) error{OutOfMemory}!?[]u8 {
    const path_env = env_map.get("PATH") orelse return null;
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir_raw| {
        const dir = std.mem.trim(u8, dir_raw, " \t\r\n");
        if (dir.len == 0) continue;
        const full = try std.fs.path.join(allocator, &.{ dir, "curl" });
        if (isExecutableFile(io, full)) return full;
        allocator.free(full);
    }
    return null;
}

fn isExecutableFile(io: Io, path: []const u8) bool {
    const cwd = Io.Dir.cwd();
    cwd.access(io, path, .{ .execute = true }) catch return false;
    const st = cwd.statFile(io, path, .{}) catch return false;
    return st.kind == .file;
}

fn createTempOutputFile(allocator: Allocator, io: Io, env_map: *const std.process.Environ.Map) error{OutOfMemory}!?[]u8 {
    const tmp_dir = blk: {
        if (env_map.get("TMPDIR")) |raw| {
            const trimmed = std.mem.trimEnd(u8, std.mem.trim(u8, raw, " \t\r\n"), "/");
            if (trimmed.len > 0) break :blk trimmed;
        }
        break :blk "/tmp";
    };

    var attempt: usize = 0;
    while (attempt < 8) : (attempt += 1) {
        var rand_bytes: [8]u8 = undefined;
        io.random(&rand_bytes);
        const path = try std.fmt.allocPrint(allocator, "{s}/subwatch-curl-{s}", .{ tmp_dir, std.fmt.bytesToHex(rand_bytes, .lower) });
        var file = Io.Dir.cwd().createFile(io, path, .{
            .exclusive = true,
            .truncate = true,
            .permissions = .fromMode(0o600),
        }) catch |err| switch (err) {
            error.PathAlreadyExists => {
                allocator.free(path);
                continue;
            },
            else => {
                allocator.free(path);
                return null;
            },
        };
        file.close(io);
        return path;
    }
    return null;
}
