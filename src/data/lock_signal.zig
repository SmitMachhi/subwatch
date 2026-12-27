//! Async-signal-safe `SIGINT`/`SIGTERM` cleanup guard for one active lock.
//!
//! Honest limits (stb principles #6 & #7 exception):
//! - POSIX `sigaction` handlers cannot receive a user context pointer.
//! - This module holds the sole set of module-level mutable globals in
//!   `src/data/`: `signal_lock_active`, fixed `signal_lock_path`,
//!   `signal_lock_dev`, and `signal_lock_ino`.
//! - Globals are populated only while one `Lock` is held and cleared on release.
//! - Signal cleanup is skipped when `path.len >= std.fs.max_path_bytes`.

const std = @import("std");
const os = @import("os.zig");

var signal_lock_active: std.atomic.Value(bool) = .init(false);
var signal_lock_path: [std.fs.max_path_bytes]u8 = undefined;
var signal_lock_dev: u64 = 0;
var signal_lock_ino: u64 = 0;

pub const Guard = struct {
    installed: bool = false,
    prev_int: std.posix.Sigaction = undefined,
    prev_term: std.posix.Sigaction = undefined,

    pub fn install(self: *Guard, path: []const u8, dev: u64, ino: u64) void {
        if (path.len >= signal_lock_path.len) return;
        @memcpy(signal_lock_path[0..path.len], path);
        signal_lock_path[path.len] = 0;
        signal_lock_dev = dev;
        signal_lock_ino = ino;
        signal_lock_active.store(true, .release);

        const sa: std.posix.Sigaction = .{
            .handler = .{ .handler = handleLockSignal },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.INT, &sa, &self.prev_int);
        std.posix.sigaction(.TERM, &sa, &self.prev_term);
        self.installed = true;
    }

    pub fn restore(self: *Guard) void {
        if (!self.installed) return;
        signal_lock_active.store(false, .release);
        std.posix.sigaction(.INT, &self.prev_int, null);
        std.posix.sigaction(.TERM, &self.prev_term, null);
        self.installed = false;
    }
};

pub fn unlinkIfMatching(dev: u64, ino: u64) void {
    const path_z: [*:0]const u8 = @ptrCast(&signal_lock_path);
    switch (os.statPathMetaZ(path_z)) {
        .ok => |meta| {
            if (meta.dev == dev and meta.ino == ino) {
                os.unlinkPathZ(path_z);
            }
        },
        else => {},
    }
}

pub fn isActive() bool {
    return signal_lock_active.load(.acquire);
}

fn handleLockSignal(sig: std.posix.SIG) callconv(.c) void {
    if (signal_lock_active.swap(false, .acq_rel)) {
        unlinkIfMatching(signal_lock_dev, signal_lock_ino);
    }
    const code: i32 = switch (sig) {
        .INT => 130,
        .TERM => 143,
        else => 1,
    };
    os.exitImmediate(code);
}
