//! Subscription data file initialization, loading, and atomic persistence.
//!
//! Usage notes:
//! - `saveSubscriptions` validates the entire slice first, writes a sibling
//!   temp file with `O_EXCL`, calls `fsync`, renames over `data_path`, and
//!   `fsync`s the parent directory where supported.
//! - `initDataFile` returns `.already_exists` without touching an existing file.

const std = @import("std");
const rec = @import("../recurrence.zig");
const os = @import("os.zig");
const paths = @import("paths.zig");
const schema = @import("schema.zig");
const codec = @import("codec.zig");

const Io = std.Io;
const Diagnostic = rec.Diagnostic;
const Subscription = rec.Subscription;

const max_data_bytes: usize = 16 * 1024 * 1024;

pub const InitResult = enum {
    created,
    already_exists,
};

fn ensureDir(
    allocator: std.mem.Allocator,
    io: Io,
    dir_path: []const u8,
    comptime err_fmt: []const u8,
    err_target: []const u8,
    diag: *Diagnostic,
) !void {
    Io.Dir.cwd().createDirPath(io, dir_path) catch |err| {
        diag.set(allocator, err_fmt, .{ err_target, @errorName(err) });
        return error.SaveFailed;
    };
}

pub fn initDataFile(
    allocator: std.mem.Allocator,
    io: Io,
    data_path: []const u8,
    diag: *Diagnostic,
) !InitResult {
    const parent = paths.dataDir(data_path);
    const icons = try paths.iconsDir(allocator, data_path);
    defer allocator.free(icons);

    if (!std.mem.eql(u8, parent, ".")) {
        try ensureDir(allocator, io, parent, "Failed to create directory {s}: {s}", parent, diag);
    }
    try ensureDir(allocator, io, icons, "Failed to create directory {s}: {s}", icons, diag);

    var file = Io.Dir.cwd().createFile(io, data_path, .{
        .exclusive = true,
        .truncate = true,
        .permissions = os.file_mode_0644,
    }) catch |err| switch (err) {
        error.PathAlreadyExists => return .already_exists,
        else => {
            diag.set(allocator, "Failed to save {s}: {s}", .{ data_path, @errorName(err) });
            return error.SaveFailed;
        },
    };

    var closed = false;
    errdefer {
        if (!closed) file.close(io);
        Io.Dir.cwd().deleteFile(io, data_path) catch {};
    }

    file.writeStreamingAll(io, "[]\n") catch |err| {
        diag.set(allocator, "Failed to save {s}: {s}", .{ data_path, @errorName(err) });
        return error.SaveFailed;
    };
    file.sync(io) catch |err| {
        diag.set(allocator, "Failed to save {s}: {s}", .{ data_path, @errorName(err) });
        return error.SaveFailed;
    };
    file.close(io);
    closed = true;

    try os.syncParentDirPath(allocator, io, parent, data_path, diag);
    return .created;
}

pub fn loadSubscriptions(
    allocator: std.mem.Allocator,
    io: Io,
    data_path: []const u8,
    diag: *Diagnostic,
) ![]Subscription {
    const bytes = Io.Dir.cwd().readFileAlloc(io, data_path, allocator, .limited(max_data_bytes)) catch |err| switch (err) {
        error.FileNotFound => {
            diag.set(allocator, "Data file not found: {s}", .{data_path});
            return error.FileNotFound;
        },
        else => {
            diag.set(allocator, "Failed to read {s}: {s}", .{ data_path, @errorName(err) });
            return error.ReadFailed;
        },
    };
    defer allocator.free(bytes);

    return codec.decodeSubscriptions(allocator, bytes, data_path, diag);
}

fn writeTempAndRename(
    allocator: std.mem.Allocator,
    io: Io,
    dir: Io.Dir,
    base: []const u8,
    data_path: []const u8,
    payload: []const u8,
    diag: *Diagnostic,
) !void {
    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_name = try std.fmt.allocPrint(allocator, ".{s}.{d}.{s}.tmp", .{ base, os.currentPid(), hex[0..] });
    defer allocator.free(tmp_name);

    var file = dir.createFile(io, tmp_name, .{
        .exclusive = true,
        .truncate = true,
        .permissions = os.file_mode_0644,
    }) catch |err| {
        diag.set(allocator, "Failed to save {s}: {s}", .{ data_path, @errorName(err) });
        return error.SaveFailed;
    };

    var file_closed = false;
    errdefer {
        if (!file_closed) file.close(io);
        dir.deleteFile(io, tmp_name) catch {};
    }

    file.writeStreamingAll(io, payload) catch |err| {
        diag.set(allocator, "Failed to save {s}: {s}", .{ data_path, @errorName(err) });
        return error.SaveFailed;
    };
    file.sync(io) catch |err| {
        diag.set(allocator, "Failed to save {s}: {s}", .{ data_path, @errorName(err) });
        return error.SaveFailed;
    };
    file.close(io);
    file_closed = true;

    dir.rename(tmp_name, dir, base, io) catch |err| {
        diag.set(allocator, "Failed to save {s}: {s}", .{ data_path, @errorName(err) });
        return error.SaveFailed;
    };
}

pub fn saveSubscriptions(
    allocator: std.mem.Allocator,
    io: Io,
    data_path: []const u8,
    subs: []const Subscription,
    diag: *Diagnostic,
) !void {
    try schema.validateSubscriptions(allocator, subs, diag);

    const payload = try codec.serializeSubscriptions(allocator, subs);
    defer allocator.free(payload);

    const parent = paths.dataDir(data_path);
    const base = std.fs.path.basename(data_path);

    if (!std.mem.eql(u8, parent, ".")) {
        try ensureDir(allocator, io, parent, "Failed to save {s}: {s}", data_path, diag);
    }

    var dir = Io.Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch |err| {
        diag.set(allocator, "Failed to save {s}: {s}", .{ data_path, @errorName(err) });
        return error.SaveFailed;
    };
    defer dir.close(io);

    try writeTempAndRename(allocator, io, dir, base, data_path, payload, diag);
    try os.fsyncParentDir(allocator, dir, data_path, diag);
}
