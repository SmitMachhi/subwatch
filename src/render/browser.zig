//! Chrome/Chromium executable discovery, path resolution, and headless spawning.
//!
//! Usage notes:
//! - Discovery order: `-browser` override -> `SUBWATCH_BROWSER` env var ->
//!   `PATH` (`google-chrome`, `google-chrome-stable`, `chromium`,
//!   `chromium-browser`, `chrome`).
//! - `spawnHeadlessChrome` passes `--incognito` and `--hide-scrollbars`; omits
//!   `--force-device-scale-factor=2` and `--disable-font-subpixel-positioning`.
//! - `findBrowser` and `resolveCandidatePath` return allocator-owned slices.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const recurrence = @import("../recurrence.zig");
const Diagnostic = recurrence.Diagnostic;

const browser_candidates = [_][]const u8{
    "google-chrome",
    "google-chrome-stable",
    "chromium",
    "chromium-browser",
    "chrome",
};

/// Locate a local Chrome/Chromium executable and report failures via `diag`.
pub fn findBrowser(
    allocator: Allocator,
    io: Io,
    override_path: ?[]const u8,
    env_map: *const std.process.Environ.Map,
    diag: *Diagnostic,
) ![]u8 {
    if (override_path) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) {
            diag.set(allocator, "Flag -browser requires a non-empty executable path.", .{});
            return error.BrowserNotFound;
        }
        return resolveExplicitBrowser(
            allocator,
            io,
            trimmed,
            "Browser executable not found or not executable: {s}",
            diag,
        );
    }

    if (env_map.get("SUBWATCH_BROWSER")) |env_raw| {
        const trimmed = std.mem.trim(u8, env_raw, " \t\r\n");
        if (trimmed.len > 0) {
            return resolveExplicitBrowser(
                allocator,
                io,
                trimmed,
                "SUBWATCH_BROWSER is not an executable file: {s}",
                diag,
            );
        }
    }

    if (env_map.get("PATH")) |path_env| {
        if (try findBrowserInPath(allocator, io, path_env)) |found| {
            return found;
        }
    }

    diag.set(
        allocator,
        "No Chrome/Chromium browser found. Install google-chrome or chromium, pass -browser <path>, or set SUBWATCH_BROWSER.",
        .{},
    );
    return error.BrowserNotFound;
}

/// Convert `path` to an absolute path joined against the current working directory.
pub fn resolveCandidatePath(allocator: Allocator, io: Io, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) {
        return allocator.dupe(u8, path);
    }
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    return std.fs.path.join(allocator, &.{ cwd, path });
}

fn resolveExplicitBrowser(
    allocator: Allocator,
    io: Io,
    trimmed: []const u8,
    comptime err_fmt: []const u8,
    diag: *Diagnostic,
) ![]u8 {
    const resolved = try resolveCandidatePath(allocator, io, trimmed);
    errdefer allocator.free(resolved);
    if (!isExecutableFile(io, resolved)) {
        diag.set(allocator, err_fmt, .{trimmed});
        return error.BrowserNotFound;
    }
    return resolved;
}

fn findBrowserInPath(allocator: Allocator, io: Io, path_env: []const u8) !?[]u8 {
    for (browser_candidates) |name| {
        var it = std.mem.splitScalar(u8, path_env, ':');
        while (it.next()) |dir_raw| {
            const dir = std.mem.trim(u8, dir_raw, " \t\r\n");
            if (dir.len == 0) continue;
            const full = try std.fs.path.join(allocator, &.{ dir, name });
            if (isExecutableFile(io, full)) {
                return full;
            }
            allocator.free(full);
        }
    }
    return null;
}

/// Spawn headless Chrome/Chromium using `profile_dir` and piped stderr.
pub fn spawnHeadlessChrome(
    allocator: Allocator,
    io: Io,
    browser_path: []const u8,
    profile_dir: []const u8,
    diag: *Diagnostic,
) !std.process.Child {
    const user_data_arg = try std.fmt.allocPrint(allocator, "--user-data-dir={s}", .{profile_dir});
    defer allocator.free(user_data_arg);

    const argv = [_][]const u8{
        browser_path,
        "--headless",
        "--remote-debugging-port=0",
        user_data_arg,
        "--incognito",
        "--no-sandbox",
        "--disable-gpu",
        "--hide-scrollbars",
        "--disable-dev-shm-usage",
        "--no-first-run",
        "--disable-extensions",
        "--disable-background-networking",
        "--disable-sync",
        "--mute-audio",
        "--force-prefers-reduced-motion",
        "about:blank",
    };
    return std.process.spawn(io, .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
    }) catch |err| {
        diag.set(allocator, "Failed to start browser {s}: {s}", .{ browser_path, @errorName(err) });
        return err;
    };
}

fn isExecutableFile(io: Io, path: []const u8) bool {
    const cwd = Io.Dir.cwd();
    cwd.access(io, path, .{ .execute = true }) catch return false;
    const st = cwd.statFile(io, path, .{}) catch return false;
    return st.kind != .directory;
}
