//! Lock-file payload formatting, exclusive creation, inspection, and conditional unlink.
//!
//! Honest limits:
//! - Locking relies on `O_EXCL` atomicity (guaranteed on local filesystems;
//!   not guaranteed on some network filesystems such as older NFS).
//! - Conditional unlink checks `(dev, ino)` and raw bytes before `unlink`;
//!   POSIX has no atomic conditional unlink syscall.

const std = @import("std");
const rec = @import("../recurrence.zig");
const os = @import("os.zig");

const Io = std.Io;
const Diagnostic = rec.Diagnostic;

const max_lock_bytes: usize = 64 * 1024;

pub const CreateLockResult = union(enum) {
    acquired: os.FileMeta,
    contended,
};

pub const LockInfo = struct {
    dev: u64,
    ino: u64,
    mtime_ms: i64,
    raw: ?[]u8, // null when file exceeded max_lock_bytes
};

pub const InspectResult = union(enum) {
    gone,
    present: LockInfo,
};

fn formatIsoTimestampUtc(epoch_ms: i128) [24]u8 {
    const clamped_ms: i64 = if (epoch_ms < 0) 0 else if (epoch_ms > std.math.maxInt(i64)) std.math.maxInt(i64) else @intCast(epoch_ms);
    const secs: u64 = @intCast(@divTrunc(clamped_ms, 1000));
    const ms: u64 = @intCast(@mod(clamped_ms, 1000));
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    var buf: [24]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
        ms,
    }) catch unreachable;
    return buf;
}

pub fn formatPayload(allocator: std.mem.Allocator, epoch_ms: i128) ![]u8 {
    const pid: i64 = @intCast(os.currentPid());
    const ts_buf = formatIsoTimestampUtc(epoch_ms);
    return std.fmt.allocPrint(allocator, "{{\"pid\":{d},\"time\":\"{s}\"}}\n", .{ pid, ts_buf[0..] });
}

fn statCreatedLock(
    allocator: std.mem.Allocator,
    lock_path: []const u8,
    lock_path_z: [*:0]const u8,
    diag: *Diagnostic,
) !os.FileMeta {
    return switch (os.statPathMetaZ(lock_path_z)) {
        .ok => |m| m,
        .missing => {
            diag.set(allocator, "Failed to create lock {s}: lock vanished immediately after creation", .{lock_path});
            return error.LockFailed;
        },
        .err => |err| {
            diag.set(allocator, "Failed to read lock file {s}: {s}", .{ lock_path, @errorName(err) });
            return error.LockFailed;
        },
    };
}

pub fn tryCreateLock(
    allocator: std.mem.Allocator,
    io: Io,
    lock_path: []const u8,
    lock_path_z: [*:0]const u8,
    payload: []const u8,
    diag: *Diagnostic,
) !CreateLockResult {
    var file = Io.Dir.cwd().createFile(io, lock_path, .{
        .exclusive = true,
        .truncate = true,
        .permissions = os.file_mode_0644,
    }) catch |err| switch (err) {
        error.PathAlreadyExists => return .contended,
        else => {
            diag.set(allocator, "Failed to create lock {s}: {s}", .{ lock_path, @errorName(err) });
            return error.LockFailed;
        },
    };

    var file_closed = false;
    errdefer {
        if (!file_closed) file.close(io);
        Io.Dir.cwd().deleteFile(io, lock_path) catch {};
    }

    file.writeStreamingAll(io, payload) catch |err| {
        diag.set(allocator, "Failed to write lock {s}: {s}", .{ lock_path, @errorName(err) });
        return error.LockFailed;
    };
    file.close(io);
    file_closed = true;

    return .{ .acquired = try statCreatedLock(allocator, lock_path, lock_path_z, diag) };
}

pub fn inspectLock(
    allocator: std.mem.Allocator,
    io: Io,
    lock_path: []const u8,
    lock_path_z: [*:0]const u8,
    diag: *Diagnostic,
) !InspectResult {
    const meta = switch (os.statPathMetaZ(lock_path_z)) {
        .ok => |m| m,
        .missing => return .gone,
        .err => |err| {
            diag.set(allocator, "Failed to read lock file {s}: {s}", .{ lock_path, @errorName(err) });
            return error.LockFailed;
        },
    };

    const raw: ?[]u8 = Io.Dir.cwd().readFileAlloc(io, lock_path, allocator, .limited(max_lock_bytes)) catch |err| switch (err) {
        error.FileNotFound => return .gone,
        error.StreamTooLong => null,
        else => {
            diag.set(allocator, "Failed to read lock file {s}: {s}", .{ lock_path, @errorName(err) });
            return error.LockFailed;
        },
    };

    return .{ .present = .{
        .dev = meta.dev,
        .ino = meta.ino,
        .mtime_ms = meta.mtime_ms,
        .raw = raw,
    } };
}

pub fn parseLockPid(allocator: std.mem.Allocator, raw: []const u8) error{OutOfMemory}!?i64 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const pid_val = parsed.value.object.get("pid") orelse return null;
    if (pid_val != .integer) return null;
    if (pid_val.integer <= 0) return null;
    return pid_val.integer;
}

pub fn unlinkIfUnchanged(
    allocator: std.mem.Allocator,
    io: Io,
    lock_path: []const u8,
    lock_path_z: [*:0]const u8,
    expected_dev: u64,
    expected_ino: u64,
    expected_raw: ?[]const u8,
) !bool {
    const meta = switch (os.statPathMetaZ(lock_path_z)) {
        .ok => |m| m,
        .missing => return false,
        .err => |err| return err,
    };
    if (meta.dev != expected_dev or meta.ino != expected_ino) return false;

    if (expected_raw) |expected| {
        const current = Io.Dir.cwd().readFileAlloc(io, lock_path, allocator, .limited(max_lock_bytes)) catch |err| switch (err) {
            error.FileNotFound => return false,
            error.StreamTooLong => return false,
            else => return err,
        };
        defer allocator.free(current);
        if (!std.mem.eql(u8, current, expected)) return false;
    }

    Io.Dir.cwd().deleteFile(io, lock_path) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}
