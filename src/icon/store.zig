//! store.zig - Safe icon file persistence, sibling cleanup, and best-effort removal.
//!
//! Writes use an exclusive sibling temp file (`O_EXCL`) and atomic rename without
//! `fsync` (icons are regenerable cache). Rejects path traversal components.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const icon_exts = [_][]const u8{ "svg", "png", "jpg", "webp", "ico" };

/// Writes `data` to `<icons_dir>/<id>.<ext>` via a sibling exclusive temp file + rename.
/// Returns an owned relative path `"icons/<id>.<ext>"`.
pub fn saveIconFile(
    allocator: Allocator,
    io: Io,
    icons_dir: []const u8,
    id: []const u8,
    ext: []const u8,
    data: []const u8,
) ![]u8 {
    if (!isSafeIconComponent(id) or !isSafeIconComponent(ext)) {
        return error.InvalidIconFilename;
    }
    const filename = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ id, ext });
    defer allocator.free(filename);
    if (!isSafeIconFilename(filename)) {
        return error.InvalidIconFilename;
    }

    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, icons_dir);

    var dir = try cwd.openDir(io, icons_dir, .{});
    defer dir.close(io);

    const tmp_name = try makeTempName(allocator, io, filename);
    defer allocator.free(tmp_name);

    try writeTempAndRename(io, dir, tmp_name, filename, data);
    return std.fmt.allocPrint(allocator, "icons/{s}", .{filename});
}

/// Removes sibling `<id>.{svg,png,jpg,webp,ico}` files from `icons_dir` unless matching
/// `keep_rel` or present in `referenced`. Errors on missing directory/files are ignored.
pub fn cleanupSiblingIcons(
    allocator: Allocator,
    io: Io,
    icons_dir: []const u8,
    id: []const u8,
    keep_rel: []const u8,
    referenced: []const []const u8,
) void {
    if (!isSafeIconComponent(id)) return;
    const keep_name = stripIconsPrefix(keep_rel);

    var dir = Io.Dir.cwd().openDir(io, icons_dir, .{}) catch return;
    defer dir.close(io);

    for (icon_exts) |ext| {
        const filename = std.fmt.allocPrint(allocator, "{s}.{s}", .{ id, ext }) catch continue;
        defer allocator.free(filename);
        if (std.mem.eql(u8, filename, keep_name)) continue;

        var is_referenced = false;
        for (referenced) |ref| {
            if (std.mem.eql(u8, stripIconsPrefix(ref), filename)) {
                is_referenced = true;
                break;
            }
        }
        if (is_referenced) continue;

        dir.deleteFile(io, filename) catch {};
    }
}

/// Deletes `rel_path` (with optional leading `icons/` or `icons\`) inside `icons_dir`.
/// Rejects path traversal and returns `true` only if the file existed and was deleted.
/// Best-effort: returns `false` on `FileNotFound`, invalid path, or I/O errors.
pub fn removeIconFile(
    io: Io,
    icons_dir: []const u8,
    rel_path: []const u8,
) bool {
    const filename = stripIconsPrefix(rel_path);
    if (!isSafeIconFilename(filename)) return false;

    var dir = Io.Dir.cwd().openDir(io, icons_dir, .{}) catch return false;
    defer dir.close(io);

    dir.deleteFile(io, filename) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return false,
    };
    return true;
}

fn makeTempName(allocator: Allocator, io: Io, filename: []const u8) ![]u8 {
    var rand_bytes: [3]u8 = undefined;
    io.random(&rand_bytes);
    const pid = std.os.linux.getpid();
    return std.fmt.allocPrint(
        allocator,
        ".{s}.{d}.{x:0>2}{x:0>2}{x:0>2}.tmp",
        .{ filename, pid, rand_bytes[0], rand_bytes[1], rand_bytes[2] },
    );
}

fn writeTempAndRename(
    io: Io,
    dir: Io.Dir,
    tmp_name: []const u8,
    filename: []const u8,
    data: []const u8,
) !void {
    {
        var tmp_file = try dir.createFile(io, tmp_name, .{
            .exclusive = true,
            .truncate = true,
        });
        errdefer {
            tmp_file.close(io);
            dir.deleteFile(io, tmp_name) catch {};
        }
        try tmp_file.writeStreamingAll(io, data);
        tmp_file.close(io);
    }

    errdefer dir.deleteFile(io, tmp_name) catch {};
    try dir.rename(tmp_name, dir, filename, io);
}

fn stripIconsPrefix(rel_path: []const u8) []const u8 {
    if (std.mem.startsWith(u8, rel_path, "icons/") or std.mem.startsWith(u8, rel_path, "icons\\")) {
        return rel_path[6..];
    }
    return rel_path;
}

fn isSafeIconComponent(s: []const u8) bool {
    if (s.len == 0) return false;
    if (std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    if (std.mem.findPos(u8, s, 0, "..") != null) return false;
    if (std.mem.findAny(u8, s, "/\\\x00") != null) return false;
    return true;
}

fn isSafeIconFilename(filename: []const u8) bool {
    return isSafeIconComponent(filename);
}
