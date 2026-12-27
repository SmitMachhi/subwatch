//! Headless Chromium screenshot runner, timeout race, and atomic PNG writer.
//!
//! Usage notes:
//! - Enforces a 30s timeout by racing the CDP task against `Io.sleep` with
//!   `Io.Select`; falls back to running without a timeout if concurrency fails.
//! - Passes `--incognito` and `--hide-scrollbars`; omits
//!   `--force-device-scale-factor=2` and `--disable-font-subpixel-positioning`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const recurrence = @import("../recurrence.zig");
const browser = @import("browser.zig");
const html_mod = @import("html.zig");
const cdp = @import("cdp.zig");
const cdp_capture = @import("cdp_capture.zig");

const Diagnostic = recurrence.Diagnostic;
const Subscription = recurrence.Subscription;
const RenderOptions = html_mod.RenderOptions;
const CdpJob = cdp.CdpJob;

const browser_timeout_sec: i64 = 30;
const browser_timeout_ms: u64 = @intCast(browser_timeout_sec * 1000);

const CaptureOutcome = union(enum) {
    cdp: void,
    timer: void,
};

/// Render `subs` as static HTML, capture a 2x PNG via CDP, and write `out_path` atomically.
pub fn captureScreenshot(
    allocator: Allocator,
    io: Io,
    subs: []const Subscription,
    opts: RenderOptions,
    styles_css: []const u8,
    out_path: []const u8,
    browser_override: ?[]const u8,
    env_map: *const std.process.Environ.Map,
    diag: *Diagnostic,
) ![]u8 {
    const trimmed_out = std.mem.trim(u8, out_path, " \t\r\n");
    if (trimmed_out.len == 0) {
        diag.set(allocator, "Flag -o requires a non-empty file path.", .{});
        return error.InvalidOutputPath;
    }

    const browser_path = try browser.findBrowser(allocator, io, browser_override, env_map, diag);
    defer allocator.free(browser_path);

    const abs_out = try browser.resolveCandidatePath(allocator, io, trimmed_out);
    errdefer allocator.free(abs_out);

    if (std.fs.path.dirname(abs_out)) |parent| {
        Io.Dir.cwd().createDirPath(io, parent) catch |err| {
            diag.set(allocator, "Failed to create output directory {s}: {s}", .{ parent, @errorName(err) });
            return err;
        };
    }

    var static_opts = opts;
    static_opts.static_mode = true;
    const html = try html_mod.renderHtml(allocator, io, subs, static_opts, styles_css);
    defer allocator.free(html);

    const png_bytes = try captureHtmlToPng(allocator, io, browser_path, html, diag);
    defer allocator.free(png_bytes);

    try writeFileAtomic(allocator, io, abs_out, png_bytes, diag);
    return abs_out;
}

fn captureHtmlToPng(
    allocator: Allocator,
    io: Io,
    browser_path: []const u8,
    html: []const u8,
    diag: *Diagnostic,
) ![]u8 {
    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const profile_dir = try std.fmt.allocPrint(allocator, "/tmp/subwatch-shot-{s}", .{rand_hex});
    defer allocator.free(profile_dir);

    Io.Dir.cwd().createDirPath(io, profile_dir) catch |err| {
        diag.set(allocator, "Failed to create temp directory {s}: {s}", .{ profile_dir, @errorName(err) });
        return err;
    };
    defer Io.Dir.cwd().deleteTree(io, profile_dir) catch {};

    var child = try browser.spawnHeadlessChrome(allocator, io, browser_path, profile_dir, diag);
    defer child.kill(io);

    var job: CdpJob = .{ .allocator = allocator, .io = io, .child = &child, .html = html };
    errdefer if (job.png_bytes) |png| allocator.free(png);
    defer if (job.err_msg) |msg| allocator.free(msg);

    const timed_out = runCdpWithTimeout(io, &job, browser_timeout_ms);
    if (timed_out and job.png_bytes == null) {
        diag.set(allocator, "Timed out capturing screenshot after {d}s.", .{browser_timeout_sec});
        return error.ScreenshotTimeout;
    }
    if (job.err_code) |err| {
        if (job.err_msg) |msg| {
            diag.set(allocator, "{s}", .{msg});
        } else {
            diag.set(allocator, "Screenshot capture failed: {s}", .{@errorName(err)});
        }
        return err;
    }
    return job.png_bytes orelse {
        diag.set(allocator, "Screenshot capture produced no PNG data.", .{});
        return error.ScreenshotFailed;
    };
}

fn cdpTask(job: *CdpJob) void {
    cdp_capture.captureViaCdp(job) catch |err| {
        if (job.err_code == null) {
            job.setError(err, "Screenshot capture failed: {s}", .{@errorName(err)});
        }
    };
}

fn sleepTask(io: Io, timeout_ms: u64) void {
    const ms: i64 = if (timeout_ms > std.math.maxInt(i64)) std.math.maxInt(i64) else @intCast(timeout_ms);
    Io.sleep(io, .fromMilliseconds(ms), .awake) catch {};
}

fn runCdpWithTimeout(io: Io, job: *CdpJob, timeout_ms: u64) bool {
    var select_buf: [2]CaptureOutcome = undefined;
    var select = Io.Select(CaptureOutcome).init(io, &select_buf);

    select.concurrent(.cdp, cdpTask, .{job}) catch {
        cdpTask(job);
        return false;
    };
    select.concurrent(.timer, sleepTask, .{ io, timeout_ms }) catch {
        while (select.cancel()) |_| {}
        cdpTask(job);
        return false;
    };

    const first = select.await() catch {
        while (select.cancel()) |_| {}
        return true;
    };
    while (select.cancel()) |_| {}
    return first == .timer;
}

fn writeFileAtomic(allocator: Allocator, io: Io, abs_out: []const u8, bytes: []const u8, diag: *Diagnostic) !void {
    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp.{s}", .{ abs_out, std.fmt.bytesToHex(rand_bytes, .lower) });
    defer allocator.free(tmp_path);

    var file = Io.Dir.cwd().createFile(io, tmp_path, .{ .exclusive = true, .truncate = true, .permissions = .fromMode(0o644) }) catch |err| {
        diag.set(allocator, "Failed to create temporary screenshot file {s}: {s}", .{ tmp_path, @errorName(err) });
        return err;
    };
    var closed = false;
    errdefer {
        if (!closed) file.close(io);
        Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
    }
    file.writeStreamingAll(io, bytes) catch |err| {
        diag.set(allocator, "Failed to write screenshot {s}: {s}", .{ abs_out, @errorName(err) });
        return err;
    };
    file.close(io);
    closed = true;
    Io.Dir.renameAbsolute(tmp_path, abs_out, io) catch |err| {
        diag.set(allocator, "Failed to move screenshot into place at {s}: {s}", .{ abs_out, @errorName(err) });
        return err;
    };
}
