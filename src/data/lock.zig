//! Exclusive sibling `<data_path>.lock` lifecycle and contention retry loop.
//!
//! Usage notes:
//! - Call `defer lock.release(io, allocator);` immediately after `Lock.acquire`.
//! - Recovers dead-PID locks immediately and corrupt/oversized locks after
//!   `corrupt_stale_ms`. Waits with random `[15, 40]` ms jitter until `timeout_ms`.
//!
//! Honest limits:
//! - Stale detection uses `kill(pid, 0)` on the local host; PID reuse can make
//!   a stale lock look live, and zombie processes appear alive until reaped.

const std = @import("std");
const rec = @import("../recurrence.zig");
const os = @import("os.zig");
const lock_file = @import("lock_file.zig");
const lock_signal = @import("lock_signal.zig");

const Io = std.Io;
const Diagnostic = rec.Diagnostic;

pub const default_lock_timeout_ms: u64 = 5_000;
pub const default_corrupt_stale_ms: u64 = 10_000;

const lock_retry_min_ms: u64 = 15;
const lock_retry_max_ms: u64 = 40;

const LastLockState = union(enum) {
    unknown,
    pid: i64,
    corrupt,
};

const ContentionOutcome = enum { retry, stop, wait };

fn nowMs(io: Io) i128 {
    return Io.Clock.real.now(io).toMilliseconds();
}

fn tryRemoveStale(
    allocator: std.mem.Allocator,
    io: Io,
    lock_path: []const u8,
    lock_path_z: [*:0]const u8,
    info: lock_file.LockInfo,
    deadline_ms: i128,
    comptime err_fmt: []const u8,
    diag: *Diagnostic,
) !ContentionOutcome {
    const removed = lock_file.unlinkIfUnchanged(
        allocator,
        io,
        lock_path,
        lock_path_z,
        info.dev,
        info.ino,
        info.raw,
    ) catch |err| {
        diag.set(allocator, err_fmt, .{ lock_path, @errorName(err) });
        return error.LockFailed;
    };
    return if (removed or nowMs(io) < deadline_ms) .retry else .stop;
}

fn handleContention(
    allocator: std.mem.Allocator,
    io: Io,
    lock_path: []const u8,
    lock_path_z: [*:0]const u8,
    deadline_ms: i128,
    corrupt_stale_ms: u64,
    last_state: *LastLockState,
    diag: *Diagnostic,
) !ContentionOutcome {
    const inspected = try lock_file.inspectLock(allocator, io, lock_path, lock_path_z, diag);
    switch (inspected) {
        .gone => return if (nowMs(io) < deadline_ms) .retry else .stop,
        .present => |info| {
            defer if (info.raw) |raw| allocator.free(raw);

            const parsed_pid: ?i64 = if (info.raw) |raw| try lock_file.parseLockPid(allocator, raw) else null;
            if (parsed_pid) |holder_pid| {
                last_state.* = .{ .pid = holder_pid };
                if (!os.isPidAlive(holder_pid)) {
                    return tryRemoveStale(allocator, io, lock_path, lock_path_z, info, deadline_ms, "Failed to remove stale lock {s}: {s}", diag);
                }
            } else {
                last_state.* = .corrupt;
                const age_ms: i128 = nowMs(io) - info.mtime_ms;
                if (age_ms >= @as(i128, @intCast(corrupt_stale_ms))) {
                    return tryRemoveStale(allocator, io, lock_path, lock_path_z, info, deadline_ms, "Failed to remove stale corrupt lock {s}: {s}", diag);
                }
            }
            return .wait;
        },
    }
}

fn sleepRetryJitter(io: Io, deadline_ms: i128) bool {
    const remaining: i128 = deadline_ms - nowMs(io);
    if (remaining <= 0) return false;

    const span: u64 = lock_retry_max_ms - lock_retry_min_ms + 1;
    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const delay_ms: u64 = lock_retry_min_ms + (std.mem.readInt(u64, &rand_bytes, .little) % span);
    const sleep_ms: i64 = @intCast(@min(delay_ms, @as(u64, @intCast(remaining))));
    Io.sleep(io, .fromMilliseconds(sleep_ms), .awake) catch {};
    return true;
}

fn setTimeoutDiag(allocator: std.mem.Allocator, last_state: LastLockState, lock_path: []const u8, diag: *Diagnostic) void {
    switch (last_state) {
        .pid => |holder_pid| diag.set(allocator, "Timed out waiting for lock {s} (held by pid {d}).", .{ lock_path, holder_pid }),
        .corrupt => diag.set(allocator, "Timed out waiting for lock {s} (lock file is unreadable or corrupt).", .{lock_path}),
        .unknown => diag.set(allocator, "Timed out waiting for lock {s}.", .{lock_path}),
    }
}

pub const Lock = struct {
    path: []u8,
    dev: u64,
    ino: u64,
    payload: []u8,
    released: bool,
    signal_guard: lock_signal.Guard = .{},

    pub fn acquire(
        allocator: std.mem.Allocator,
        io: Io,
        data_path: []const u8,
        timeout_ms: u64,
        corrupt_stale_ms: u64,
        diag: *Diagnostic,
    ) !Lock {
        const lock_path = try std.fmt.allocPrint(allocator, "{s}.lock", .{data_path});
        errdefer allocator.free(lock_path);

        const payload = try lock_file.formatPayload(allocator, nowMs(io));
        errdefer allocator.free(payload);

        const lock_path_z = try allocator.dupeSentinel(u8, lock_path, 0);
        defer allocator.free(lock_path_z);

        const deadline_ms: i128 = nowMs(io) + @as(i128, @intCast(timeout_ms));
        var last_state: LastLockState = .unknown;

        while (true) {
            switch (try lock_file.tryCreateLock(allocator, io, lock_path, lock_path_z, payload, diag)) {
                .acquired => |meta| {
                    var lock: Lock = .{ .path = lock_path, .dev = meta.dev, .ino = meta.ino, .payload = payload, .released = false };
                    lock.signal_guard.install(lock.path, lock.dev, lock.ino);
                    return lock;
                },
                .contended => {},
            }
            switch (try handleContention(allocator, io, lock_path, lock_path_z, deadline_ms, corrupt_stale_ms, &last_state, diag)) {
                .retry => continue,
                .stop => break,
                .wait => {},
            }
            if (!sleepRetryJitter(io, deadline_ms)) break;
        }

        setTimeoutDiag(allocator, last_state, lock_path, diag);
        return error.LockTimeout;
    }

    pub fn release(self: *Lock, io: Io, allocator: std.mem.Allocator) void {
        if (self.released) return;
        self.released = true;

        if (self.path.len > 0) {
            if (allocator.dupeSentinel(u8, self.path, 0)) |path_z| {
                defer allocator.free(path_z);
                _ = lock_file.unlinkIfUnchanged(allocator, io, self.path, path_z, self.dev, self.ino, self.payload) catch {};
            } else |_| {
                if (self.signal_guard.installed and lock_signal.isActive()) {
                    lock_signal.unlinkIfMatching(self.dev, self.ino);
                }
            }
        }

        self.signal_guard.restore();

        if (self.path.len > 0) {
            allocator.free(self.path);
            self.path = &.{};
        }
        if (self.payload.len > 0) {
            allocator.free(self.payload);
            self.payload = &.{};
        }
    }
};
