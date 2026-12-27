//! Minimal POSIX/Linux OS primitives and directory fsync helpers.
//!
//! Usage notes:
//! - Uses direct Linux syscalls where available so no libc is required.
//! - Directory `fsync` ignores `EPERM`, `EINVAL`, `EBADF`, `EISDIR`,
//!   and `EOPNOTSUPP` for filesystems that do not support it.

const std = @import("std");
const builtin = @import("builtin");
const rec = @import("../recurrence.zig");

const Io = std.Io;
const Diagnostic = rec.Diagnostic;

pub const file_mode_0644: Io.File.Permissions = .fromMode(0o644);

pub const FileMeta = struct {
    dev: u64,
    ino: u64,
    mtime_ms: i64,
};

pub const StatResult = union(enum) {
    ok: FileMeta,
    missing,
    err: anyerror,
};

pub fn currentPid() std.posix.pid_t {
    if (builtin.os.tag == .linux) {
        return std.os.linux.getpid();
    }
    return std.posix.system.getpid();
}

pub fn isPidAlive(pid: i64) bool {
    if (pid <= 0 or pid > std.math.maxInt(std.posix.pid_t)) return false;
    const target: std.posix.pid_t = @intCast(pid);
    if (std.posix.kill(target, @fromBackingInt(0))) |_| {
        return true;
    } else |err| switch (err) {
        error.ProcessNotFound => return false,
        error.PermissionDenied => return true,
        else => return true,
    }
}

pub fn exitImmediate(code: i32) noreturn {
    if (builtin.os.tag == .linux) {
        std.os.linux.exit_group(code);
    }
    std.posix.system._exit(code);
}

pub fn unlinkPathZ(path_z: [*:0]const u8) void {
    if (builtin.os.tag == .linux) {
        _ = std.os.linux.unlink(path_z);
    } else {
        _ = std.posix.system.unlink(path_z);
    }
}

pub fn statPathMetaZ(path_z: [*:0]const u8) StatResult {
    if (builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = std.mem.zeroes(std.os.linux.Statx);
        const mask: std.os.linux.STATX = .{ .INO = true, .MTIME = true };
        const rc = std.os.linux.statx(std.os.linux.AT.FDCWD, path_z, 0, mask, &stx);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => return .{ .ok = .{
                .dev = (@as(u64, stx.dev_major) << 32) | @as(u64, stx.dev_minor),
                .ino = stx.ino,
                .mtime_ms = stx.mtime.sec * 1000 + @divTrunc(@as(i64, stx.mtime.nsec), 1_000_000),
            } },
            .NOENT => return .missing,
            .ACCES => return .{ .err = error.AccessDenied },
            .NOTDIR => return .{ .err = error.NotDir },
            else => return .{ .err = error.SystemResources },
        }
    } else {
        var st: std.posix.Stat = undefined;
        const rc = std.posix.system.fstatat(std.posix.AT.FDCWD, path_z, &st, 0);
        switch (std.posix.errno(rc)) {
            .SUCCESS => return .{ .ok = .{
                .dev = @intCast(st.dev),
                .ino = @intCast(st.ino),
                .mtime_ms = @as(i64, st.mtime().sec) * 1000 + @divTrunc(@as(i64, st.mtime().nsec), 1_000_000),
            } },
            .NOENT => return .missing,
            .ACCES => return .{ .err = error.AccessDenied },
            .NOTDIR => return .{ .err = error.NotDir },
            else => return .{ .err = error.SystemResources },
        }
    }
}

pub fn syncParentDirPath(
    allocator: std.mem.Allocator,
    io: Io,
    parent: []const u8,
    data_path: []const u8,
    diag: *Diagnostic,
) !void {
    var dir = Io.Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch |err| {
        switch (err) {
            error.AccessDenied, error.FileNotFound, error.NotDir => return,
            else => {
                diag.set(allocator, "Failed to sync directory for {s}: {s}", .{ data_path, @errorName(err) });
                return error.SyncFailed;
            },
        }
    };
    defer dir.close(io);
    try fsyncParentDir(allocator, dir, data_path, diag);
}

pub fn fsyncParentDir(
    allocator: std.mem.Allocator,
    dir: Io.Dir,
    data_path: []const u8,
    diag: *Diagnostic,
) !void {
    if (builtin.os.tag == .linux) {
        const rc = std.os.linux.fsync(dir.handle);
        const e = std.os.linux.errno(rc);
        switch (e) {
            .SUCCESS, .PERM, .INVAL, .BADF, .ISDIR, .OPNOTSUPP => return,
            else => {
                diag.set(allocator, "Failed to sync directory for {s}: {s}", .{ data_path, @tagName(e) });
                return error.SyncFailed;
            },
        }
    } else {
        const rc = std.posix.system.fsync(dir.handle);
        const e = std.posix.errno(rc);
        switch (e) {
            .SUCCESS, .PERM, .INVAL, .BADF, .ISDIR, .OPNOTSUPP => return,
            else => {
                diag.set(allocator, "Failed to sync directory for {s}: {s}", .{ data_path, @tagName(e) });
                return error.SyncFailed;
            },
        }
    }
}
