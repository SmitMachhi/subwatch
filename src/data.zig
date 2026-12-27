//! Subscription data file loading, schema validation, config loading,
//! atomic JSON persistence, and exclusive sibling lock-file management.
//!
//! Usage notes:
//! - Depends only on `std` and `recurrence.zig`.
//! - Pass an explicit `Allocator`, `std.Io`, and `*Diagnostic` into every
//!   fallible operation; errors leave a single human-readable message on `diag`.
//! - `loadSubscriptions` allocates all string fields with `allocator`. Call
//!   `freeSubscriptions` (or pass an arena allocator) to release them cleanly.
//! - `saveSubscriptions` validates the entire slice first, writes a sibling
//!   temp file with `O_EXCL`, calls `fsync`, atomically renames over
//!   `data_path`, and `fsync`s the parent directory where supported.
//! - `Lock.acquire` creates `<data_path>.lock` exclusively with `O_EXCL`,
//!   recovers stale dead-PID locks and aged corrupt locks, and waits with
//!   random `[15, 40]` ms jitter until `timeout_ms`. Always `defer lock.release(io, allocator);`.
//!
//! Honest limits:
//! - **POSIX signal-handler constraint (STB Rule 7 exception):** POSIX
//!   `sigaction` handlers cannot receive a user context pointer. This module
//!   keeps one minimal set of async-signal-safe lock-cleanup globals
//!   (`signal_lock_active`, fixed `signal_lock_path`, `signal_lock_dev`,
//!   `signal_lock_ino`), populated only while a single `Lock` is held in the
//!   process and cleared on `Lock.release`. Zero other module-level mutable
//!   state exists anywhere in this file.
//! - Locking relies on `O_EXCL` atomicity (guaranteed on local filesystems;
//!   not guaranteed on some network filesystems such as older NFS).
//! - Stale lock recovery checks `kill(pid, 0)` on the local host (matching
//!   the reference CLI semantics); PID reuse can make a stale lock look live,
//!   and zombie processes still appear alive until reaped.
//! - Conditional unlink (`unlinkIfUnchanged`) checks `(dev, ino)` and raw
//!   bytes before `unlink`; POSIX has no atomic conditional unlink syscall.
//! - Directory `fsync` ignores `EPERM`, `EINVAL`, `EBADF`, `EISDIR`,
//!   `ENOTSUP`, and `EOPNOTSUPP` for filesystems that do not support it.
//! - Signal cleanup is skipped if `lock_path.len >= std.fs.max_path_bytes`.

const std = @import("std");
const builtin = @import("builtin");
const rec = @import("recurrence.zig");

const Io = std.Io;
const Diagnostic = rec.Diagnostic;
const Cycle = rec.Cycle;
const Subscription = rec.Subscription;

pub const default_lock_timeout_ms: u64 = 5_000;
pub const default_corrupt_stale_ms: u64 = 10_000;

const lock_retry_min_ms: u64 = 15;
const lock_retry_max_ms: u64 = 40;
const max_data_bytes: usize = 16 * 1024 * 1024;
const max_config_bytes: usize = 1 * 1024 * 1024;
const max_lock_bytes: usize = 64 * 1024;
const file_mode_0644: Io.File.Permissions = .fromMode(0o644);

// Minimal async-signal-safe state required by POSIX sigaction (no context arg).
var signal_lock_active: std.atomic.Value(bool) = .init(false);
var signal_lock_path: [std.fs.max_path_bytes]u8 = undefined;
var signal_lock_dev: u64 = 0;
var signal_lock_ino: u64 = 0;

pub const Config = struct {
    timezone: ?[]u8 = null,
    currency: ?[]u8 = null,

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        if (self.timezone) |tz| {
            allocator.free(tz);
            self.timezone = null;
        }
        if (self.currency) |cur| {
            allocator.free(cur);
            self.currency = null;
        }
    }
};

pub const InitResult = enum {
    created,
    already_exists,
};

pub const Lock = struct {
    path: []u8,
    dev: u64,
    ino: u64,
    payload: []u8,
    released: bool,
    signals_installed: bool = false,
    prev_int: std.posix.Sigaction = undefined,
    prev_term: std.posix.Sigaction = undefined,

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

        const pid: i64 = @intCast(currentPid());
        const ts_buf = formatIsoTimestampUtc(nowMs(io));
        const payload = try std.fmt.allocPrint(allocator, "{{\"pid\":{d},\"time\":\"{s}\"}}\n", .{ pid, ts_buf[0..] });
        errdefer allocator.free(payload);

        const lock_path_z = try allocator.dupeSentinel(u8, lock_path, 0);
        defer allocator.free(lock_path_z);

        const deadline_ms: i128 = nowMs(io) + @as(i128, @intCast(timeout_ms));
        var last_state: LastLockState = .unknown;

        while (true) {
            const create_res = tryCreateLock(allocator, io, lock_path, lock_path_z, payload, diag) catch |err| {
                return err;
            };
            switch (create_res) {
                .acquired => |meta| {
                    var lock: Lock = .{
                        .path = lock_path,
                        .dev = meta.dev,
                        .ino = meta.ino,
                        .payload = payload,
                        .released = false,
                    };
                    lock.installSignalHandlers();
                    return lock;
                },
                .contended => {},
            }

            const inspected = try inspectLock(allocator, io, lock_path, lock_path_z, diag);
            switch (inspected) {
                .gone => {
                    if (nowMs(io) < deadline_ms) continue;
                    break;
                },
                .present => |info| {
                    defer if (info.raw) |raw| allocator.free(raw);

                    const parsed_pid: ?i64 = if (info.raw) |raw|
                        try parseLockPid(allocator, raw)
                    else
                        null;

                    if (parsed_pid) |holder_pid| {
                        last_state = .{ .pid = holder_pid };
                        if (!isPidAlive(holder_pid)) {
                            const removed = unlinkIfUnchanged(
                                allocator,
                                io,
                                lock_path,
                                lock_path_z,
                                info.dev,
                                info.ino,
                                info.raw,
                            ) catch |err| {
                                diag.set(allocator, "Failed to remove stale lock {s}: {s}", .{ lock_path, @errorName(err) });
                                return error.LockFailed;
                            };
                            if (removed or nowMs(io) < deadline_ms) continue;
                            break;
                        }
                    } else {
                        last_state = .corrupt;
                        const age_ms: i128 = nowMs(io) - info.mtime_ms;
                        if (age_ms >= @as(i128, @intCast(corrupt_stale_ms))) {
                            const removed = unlinkIfUnchanged(
                                allocator,
                                io,
                                lock_path,
                                lock_path_z,
                                info.dev,
                                info.ino,
                                info.raw,
                            ) catch |err| {
                                diag.set(allocator, "Failed to remove stale corrupt lock {s}: {s}", .{ lock_path, @errorName(err) });
                                return error.LockFailed;
                            };
                            if (removed or nowMs(io) < deadline_ms) continue;
                            break;
                        }
                    }
                },
            }

            const remaining: i128 = deadline_ms - nowMs(io);
            if (remaining <= 0) break;

            const span: u64 = lock_retry_max_ms - lock_retry_min_ms + 1;
            var rand_bytes: [8]u8 = undefined;
            io.random(&rand_bytes);
            const delay_ms: u64 = lock_retry_min_ms + (std.mem.readInt(u64, &rand_bytes, .little) % span);
            const sleep_ms: i64 = @intCast(@min(delay_ms, @as(u64, @intCast(remaining))));
            Io.sleep(io, .fromMilliseconds(sleep_ms), .awake) catch {};
        }

        switch (last_state) {
            .pid => |holder_pid| diag.set(allocator, "Timed out waiting for lock {s} (held by pid {d}).", .{ lock_path, holder_pid }),
            .corrupt => diag.set(allocator, "Timed out waiting for lock {s} (lock file is unreadable or corrupt).", .{lock_path}),
            .unknown => diag.set(allocator, "Timed out waiting for lock {s}.", .{lock_path}),
        }
        return error.LockTimeout;
    }

    pub fn release(self: *Lock, io: Io, allocator: std.mem.Allocator) void {
        if (self.released) return;
        self.released = true;

        if (self.path.len > 0) {
            if (allocator.dupeSentinel(u8, self.path, 0)) |path_z| {
                defer allocator.free(path_z);
                _ = unlinkIfUnchanged(
                    allocator,
                    io,
                    self.path,
                    path_z,
                    self.dev,
                    self.ino,
                    self.payload,
                ) catch {};
            } else |_| {
                // Best-effort fallback if allocator is exhausted during release.
                if (self.signals_installed and signal_lock_active.load(.acquire)) {
                    const path_z: [*:0]const u8 = @ptrCast(&signal_lock_path);
                    switch (statPathMetaZ(path_z)) {
                        .ok => |meta| {
                            if (meta.dev == self.dev and meta.ino == self.ino) {
                                unlinkPathZ(path_z);
                            }
                        },
                        else => {},
                    }
                }
            }
        }

        self.restoreSignalHandlers();

        if (self.path.len > 0) {
            allocator.free(self.path);
            self.path = &.{};
        }
        if (self.payload.len > 0) {
            allocator.free(self.payload);
            self.payload = &.{};
        }
    }

    fn installSignalHandlers(self: *Lock) void {
        if (self.path.len >= signal_lock_path.len) return;
        @memcpy(signal_lock_path[0..self.path.len], self.path);
        signal_lock_path[self.path.len] = 0;
        signal_lock_dev = self.dev;
        signal_lock_ino = self.ino;
        signal_lock_active.store(true, .release);

        const sa: std.posix.Sigaction = .{
            .handler = .{ .handler = handleLockSignal },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.INT, &sa, &self.prev_int);
        std.posix.sigaction(.TERM, &sa, &self.prev_term);
        self.signals_installed = true;
    }

    fn restoreSignalHandlers(self: *Lock) void {
        if (!self.signals_installed) return;
        signal_lock_active.store(false, .release);
        std.posix.sigaction(.INT, &self.prev_int, null);
        std.posix.sigaction(.TERM, &self.prev_term, null);
        self.signals_installed = false;
    }
};

fn handleLockSignal(sig: std.posix.SIG) callconv(.c) void {
    if (signal_lock_active.swap(false, .acq_rel)) {
        const path_z: [*:0]const u8 = @ptrCast(&signal_lock_path);
        switch (statPathMetaZ(path_z)) {
            .ok => |meta| {
                if (meta.dev == signal_lock_dev and meta.ino == signal_lock_ino) {
                    unlinkPathZ(path_z);
                }
            },
            else => {},
        }
    }
    const code: i32 = switch (sig) {
        .INT => 130,
        .TERM => 143,
        else => 1,
    };
    exitImmediate(code);
}

// ---------------------------------------------------------------------------
// Paths & config
// ---------------------------------------------------------------------------

pub fn resolveDataPath(
    allocator: std.mem.Allocator,
    io: Io,
    override_path: ?[]const u8,
    env_map: *const std.process.Environ.Map,
    diag: *Diagnostic,
) ![]u8 {
    if (override_path) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) {
            diag.set(allocator, "Flag -data requires a non-empty file path.", .{});
            return error.InvalidDataPath;
        }
        if (std.fs.path.isAbsolute(trimmed)) {
            return allocator.dupe(u8, trimmed);
        }
        const cwd = std.process.currentPathAlloc(io, allocator) catch |err| {
            diag.set(allocator, "Failed to determine current working directory: {s}", .{@errorName(err)});
            return error.ResolvePathFailed;
        };
        defer allocator.free(cwd);
        return std.fs.path.resolveAlloc(allocator, &.{ cwd, trimmed });
    }

    if (env_map.get("XDG_DATA_HOME")) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len > 0) {
            return std.fs.path.join(allocator, &.{ trimmed, "subwatch", "subscriptions.json" });
        }
    }

    if (env_map.get("HOME")) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len > 0) {
            return std.fs.path.join(allocator, &.{ trimmed, ".local", "share", "subwatch", "subscriptions.json" });
        }
    }

    diag.set(allocator, "Cannot determine data path: set -data, XDG_DATA_HOME, or HOME.", .{});
    return error.NoDataPath;
}

fn dataDir(data_path: []const u8) []const u8 {
    return std.fs.path.dirname(data_path) orelse ".";
}

pub fn iconsDir(allocator: std.mem.Allocator, data_path: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ dataDir(data_path), "icons" });
}

pub fn shotsDir(allocator: std.mem.Allocator, data_path: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ dataDir(data_path), "shots" });
}

fn configPath(allocator: std.mem.Allocator, data_path: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ dataDir(data_path), "config.json" });
}

pub fn loadConfig(
    allocator: std.mem.Allocator,
    io: Io,
    data_path: []const u8,
    diag: *Diagnostic,
) !Config {
    const cfg_path = try configPath(allocator, data_path);
    defer allocator.free(cfg_path);

    const bytes = Io.Dir.cwd().readFileAlloc(io, cfg_path, allocator, .limited(max_config_bytes)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => {
            diag.set(allocator, "Failed to read {s}: {s}", .{ cfg_path, @errorName(err) });
            return error.ReadFailed;
        },
    };
    defer allocator.free(bytes);

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch |err| {
        diag.set(allocator, "Invalid JSON in {s}: {s}", .{ cfg_path, @errorName(err) });
        return error.InvalidJson;
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        diag.set(allocator, "{s} must contain a JSON object.", .{cfg_path});
        return error.InvalidConfig;
    }

    var cfg: Config = .{};
    errdefer cfg.deinit(allocator);

    const obj = parsed.value.object;
    if (obj.get("timezone")) |tz_val| {
        if (tz_val != .null) {
            if (tz_val != .string) {
                diag.set(allocator, "Invalid timezone in {s}: expected a string.", .{cfg_path});
                return error.InvalidConfig;
            }
            const trimmed = std.mem.trim(u8, tz_val.string, " \t\r\n");
            if (trimmed.len > 0) {
                cfg.timezone = try allocator.dupe(u8, trimmed);
            }
        }
    }

    if (obj.get("currency")) |cur_val| {
        if (cur_val != .null) {
            if (cur_val != .string) {
                diag.set(allocator, "Invalid currency in {s}: expected a string.", .{cfg_path});
                return error.InvalidConfig;
            }
            const trimmed = std.mem.trim(u8, cur_val.string, " \t\r\n");
            if (trimmed.len > 0) {
                if (!validateCurrency(trimmed)) {
                    diag.set(allocator, "Invalid currency in {s}: expected a 3-letter uppercase ISO code (e.g. CAD).", .{cfg_path});
                    return error.InvalidConfig;
                }
                cfg.currency = try allocator.dupe(u8, trimmed);
            }
        }
    }

    return cfg;
}

pub fn initDataFile(
    allocator: std.mem.Allocator,
    io: Io,
    data_path: []const u8,
    diag: *Diagnostic,
) !InitResult {
    const parent = dataDir(data_path);
    const icons = try iconsDir(allocator, data_path);
    defer allocator.free(icons);

    if (!std.mem.eql(u8, parent, ".")) {
        Io.Dir.cwd().createDirPath(io, parent) catch |err| {
            diag.set(allocator, "Failed to create directory {s}: {s}", .{ parent, @errorName(err) });
            return error.SaveFailed;
        };
    }
    Io.Dir.cwd().createDirPath(io, icons) catch |err| {
        diag.set(allocator, "Failed to create directory {s}: {s}", .{ icons, @errorName(err) });
        return error.SaveFailed;
    };

    var file = Io.Dir.cwd().createFile(io, data_path, .{
        .exclusive = true,
        .truncate = true,
        .permissions = file_mode_0644,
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

    try syncParentDirPath(allocator, io, parent, data_path, diag);
    return .created;
}

// ---------------------------------------------------------------------------
// Validation
// ---------------------------------------------------------------------------

pub fn validateId(s: []const u8) bool {
    if (s.len == 0) return false;
    if (!std.ascii.isAlphanumeric(s[0])) return false;
    for (s[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    }
    return true;
}

pub fn validateCurrency(s: []const u8) bool {
    return s.len == 3 and
        std.ascii.isUpper(s[0]) and
        std.ascii.isUpper(s[1]) and
        std.ascii.isUpper(s[2]);
}

pub fn validateColor(s: []const u8) bool {
    if (s.len == 0) return true;
    if (s[0] != '#') return false;
    if (s.len != 4 and s.len != 7) return false;
    for (s[1..]) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

pub fn validateEmail(s: []const u8) bool {
    if (s.len < 3) return false;
    var at_index: ?usize = null;
    for (s, 0..) |c, i| {
        if (std.ascii.isWhitespace(c)) return false;
        if (c == '@') {
            if (at_index != null) return false;
            at_index = i;
        }
    }
    const idx = at_index orelse return false;
    return idx > 0 and idx + 1 < s.len;
}

fn formatRowLabel(buf: []u8, id: ?[]const u8, index: usize) []const u8 {
    if (id) |raw| {
        if (raw.len > 0) {
            return std.fmt.bufPrint(buf, "\"{s}\"", .{raw}) catch raw;
        }
    }
    return std.fmt.bufPrint(buf, "at index {d}", .{index}) catch "at index ?";
}

fn lowerAlloc(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, s.len);
    for (s, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

fn validateSubscriptions(
    allocator: std.mem.Allocator,
    subs: []const Subscription,
    diag: *Diagnostic,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const tmp = arena.allocator();

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var label_buf: [256]u8 = undefined;

    for (subs, 0..) |sub, i| {
        const label = formatRowLabel(&label_buf, sub.id, i);

        if (!validateId(sub.id)) {
            diag.set(
                allocator,
                "Invalid subscription id {s}: must start with a letter or number and contain only letters, numbers, hyphens, or underscores.",
                .{label},
            );
            return error.InvalidData;
        }

        const key = try lowerAlloc(tmp, sub.id);
        const gop = try seen.getOrPut(tmp, key);
        if (gop.found_existing) {
            diag.set(allocator, "Duplicate subscription id: {s}", .{sub.id});
            return error.InvalidData;
        }

        if (std.mem.trim(u8, sub.name, " \t\r\n").len == 0) {
            diag.set(allocator, "Invalid subscription {s}: name must be a non-empty string.", .{label});
            return error.InvalidData;
        }

        if (!std.math.isFinite(sub.price) or sub.price < 0.0) {
            diag.set(allocator, "Invalid subscription {s}: price must be a non-negative number.", .{label});
            return error.InvalidData;
        }

        if (!validateCurrency(sub.currency)) {
            diag.set(allocator, "Invalid subscription {s}: currency must be a 3-letter uppercase ISO code (e.g. CAD).", .{label});
            return error.InvalidData;
        }

        if (sub.cycle == .days) {
            if (sub.interval_days == null or sub.interval_days.? < 1) {
                diag.set(allocator, "Invalid subscription {s}: intervalDays must be a positive integer when cycle is \"days\".", .{label});
                return error.InvalidData;
            }
        } else if (sub.interval_days != null) {
            diag.set(allocator, "Invalid subscription {s}: intervalDays is only valid when cycle is \"days\".", .{label});
            return error.InvalidData;
        }

        if (rec.parseIsoDate(sub.next_charge) == null) {
            diag.set(allocator, "Invalid subscription {s}: nextCharge must be a valid YYYY-MM-DD date.", .{label});
            return error.InvalidData;
        }

        if (sub.color) |color| {
            if (!validateColor(color)) {
                diag.set(allocator, "Invalid subscription {s}: color must be a hex color like #4285F4.", .{label});
                return error.InvalidData;
            }
        }

        if (sub.account) |acct| {
            if (acct.len > 0 and !validateEmail(acct)) {
                diag.set(allocator, "Invalid subscription {s}: account must be an email address (e.g. user@example.com).", .{label});
                return error.InvalidData;
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Load, free, serialize, atomic save
// ---------------------------------------------------------------------------

fn parseStrictCycle(s: []const u8) ?Cycle {
    if (std.mem.eql(u8, s, "monthly")) return .monthly;
    if (std.mem.eql(u8, s, "yearly")) return .yearly;
    if (std.mem.eql(u8, s, "weekly")) return .weekly;
    if (std.mem.eql(u8, s, "days")) return .days;
    return null;
}

fn parsePriceValue(val: std.json.Value) ?f64 {
    const num: f64 = switch (val) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return null,
        else => return null,
    };
    if (!std.math.isFinite(num) or num < 0.0) return null;
    return num;
}

fn parseIntervalDaysValue(val: std.json.Value) ?u32 {
    switch (val) {
        .integer => |n| {
            if (n < 1 or n > std.math.maxInt(u32)) return null;
            return @intCast(n);
        },
        .float => |n| {
            if (!std.math.isFinite(n) or n < 1.0 or @floor(n) != n) return null;
            if (n > @as(f64, @floatFromInt(std.math.maxInt(u32)))) return null;
            return @intFromFloat(n);
        },
        else => return null,
    }
}

fn freeSubscriptionFields(allocator: std.mem.Allocator, sub: Subscription) void {
    allocator.free(sub.id);
    allocator.free(sub.name);
    allocator.free(sub.currency);
    allocator.free(sub.next_charge);
    if (sub.icon) |s| allocator.free(s);
    if (sub.color) |s| allocator.free(s);
    if (sub.account) |s| allocator.free(s);
}

fn freeSubscriptions(allocator: std.mem.Allocator, subs: []Subscription) void {
    for (subs) |sub| {
        freeSubscriptionFields(allocator, sub);
    }
    allocator.free(subs);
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

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch |err| {
        diag.set(allocator, "Invalid JSON in {s}: {s}", .{ data_path, @errorName(err) });
        return error.InvalidJson;
    };
    defer parsed.deinit();

    if (parsed.value != .array) {
        diag.set(allocator, "subscriptions.json must contain a JSON array.", .{});
        return error.InvalidData;
    }

    const items = parsed.value.array.items;
    var list: std.ArrayList(Subscription) = .empty;
    errdefer {
        for (list.items) |sub| freeSubscriptionFields(allocator, sub);
        list.deinit(allocator);
    }
    try list.ensureTotalCapacity(allocator, items.len);

    var label_buf: [256]u8 = undefined;
    for (items, 0..) |item, i| {
        if (item != .object) {
            diag.set(allocator, "Invalid subscription at index {d}: expected an object.", .{i});
            return error.InvalidData;
        }
        const obj = item.object;
        const raw_id: ?[]const u8 = if (obj.get("id")) |v| (if (v == .string) v.string else null) else null;
        const label = formatRowLabel(&label_buf, raw_id, i);

        const id_str = raw_id orelse {
            diag.set(
                allocator,
                "Invalid subscription id {s}: must start with a letter or number and contain only letters, numbers, hyphens, or underscores.",
                .{label},
            );
            return error.InvalidData;
        };
        if (!validateId(id_str)) {
            diag.set(
                allocator,
                "Invalid subscription id {s}: must start with a letter or number and contain only letters, numbers, hyphens, or underscores.",
                .{label},
            );
            return error.InvalidData;
        }

        const name_val = obj.get("name") orelse {
            diag.set(allocator, "Invalid subscription {s}: name must be a non-empty string.", .{label});
            return error.InvalidData;
        };
        if (name_val != .string or std.mem.trim(u8, name_val.string, " \t\r\n").len == 0) {
            diag.set(allocator, "Invalid subscription {s}: name must be a non-empty string.", .{label});
            return error.InvalidData;
        }

        const price_val = obj.get("price") orelse {
            diag.set(allocator, "Invalid subscription {s}: price must be a non-negative number.", .{label});
            return error.InvalidData;
        };
        const price = parsePriceValue(price_val) orelse {
            diag.set(allocator, "Invalid subscription {s}: price must be a non-negative number.", .{label});
            return error.InvalidData;
        };

        const cur_val = obj.get("currency") orelse {
            diag.set(allocator, "Invalid subscription {s}: currency must be a 3-letter uppercase ISO code (e.g. CAD).", .{label});
            return error.InvalidData;
        };
        if (cur_val != .string or !validateCurrency(cur_val.string)) {
            diag.set(allocator, "Invalid subscription {s}: currency must be a 3-letter uppercase ISO code (e.g. CAD).", .{label});
            return error.InvalidData;
        }

        const cycle_val = obj.get("cycle") orelse {
            diag.set(allocator, "Invalid subscription {s}: cycle must be one of monthly, yearly, weekly, days.", .{label});
            return error.InvalidData;
        };
        const cycle: Cycle = if (cycle_val == .string)
            parseStrictCycle(cycle_val.string) orelse {
                diag.set(allocator, "Invalid subscription {s}: cycle must be one of monthly, yearly, weekly, days.", .{label});
                return error.InvalidData;
            }
        else {
            diag.set(allocator, "Invalid subscription {s}: cycle must be one of monthly, yearly, weekly, days.", .{label});
            return error.InvalidData;
        };

        var interval_days: ?u32 = null;
        if (cycle == .days) {
            const iv_val = obj.get("intervalDays") orelse {
                diag.set(allocator, "Invalid subscription {s}: intervalDays must be a positive integer when cycle is \"days\".", .{label});
                return error.InvalidData;
            };
            interval_days = parseIntervalDaysValue(iv_val) orelse {
                diag.set(allocator, "Invalid subscription {s}: intervalDays must be a positive integer when cycle is \"days\".", .{label});
                return error.InvalidData;
            };
        } else if (obj.get("intervalDays") != null) {
            diag.set(allocator, "Invalid subscription {s}: intervalDays is only valid when cycle is \"days\".", .{label});
            return error.InvalidData;
        }

        const next_val = obj.get("nextCharge") orelse {
            diag.set(allocator, "Invalid subscription {s}: nextCharge must be a valid YYYY-MM-DD date.", .{label});
            return error.InvalidData;
        };
        if (next_val != .string or rec.parseIsoDate(next_val.string) == null) {
            diag.set(allocator, "Invalid subscription {s}: nextCharge must be a valid YYYY-MM-DD date.", .{label});
            return error.InvalidData;
        }

        var icon_raw: ?[]const u8 = null;
        if (obj.get("icon")) |icon_val| {
            if (icon_val != .string) {
                diag.set(allocator, "Invalid subscription {s}: icon must be a string.", .{label});
                return error.InvalidData;
            }
            icon_raw = icon_val.string;
        }

        var color_raw: ?[]const u8 = null;
        if (obj.get("color")) |color_val| {
            if (color_val != .string or !validateColor(color_val.string)) {
                diag.set(allocator, "Invalid subscription {s}: color must be a hex color like #4285F4.", .{label});
                return error.InvalidData;
            }
            color_raw = color_val.string;
        }

        var account_raw: ?[]const u8 = null;
        if (obj.get("account")) |acct_val| {
            if (acct_val != .string) {
                diag.set(allocator, "Invalid subscription {s}: account must be a string.", .{label});
                return error.InvalidData;
            }
            if (acct_val.string.len > 0 and !validateEmail(acct_val.string)) {
                diag.set(allocator, "Invalid subscription {s}: account must be an email address (e.g. user@example.com).", .{label});
                return error.InvalidData;
            }
            account_raw = acct_val.string;
        }

        const id_copy = try allocator.dupe(u8, id_str);
        errdefer allocator.free(id_copy);
        const name_copy = try allocator.dupe(u8, name_val.string);
        errdefer allocator.free(name_copy);
        const cur_copy = try allocator.dupe(u8, cur_val.string);
        errdefer allocator.free(cur_copy);
        const next_copy = try allocator.dupe(u8, next_val.string);
        errdefer allocator.free(next_copy);
        const icon_copy: ?[]u8 = if (icon_raw) |s| try allocator.dupe(u8, s) else null;
        errdefer if (icon_copy) |s| allocator.free(s);
        const color_copy: ?[]u8 = if (color_raw) |s| try allocator.dupe(u8, s) else null;
        errdefer if (color_copy) |s| allocator.free(s);
        const account_copy: ?[]u8 = if (account_raw) |s| try allocator.dupe(u8, s) else null;
        errdefer if (account_copy) |s| allocator.free(s);

        list.appendAssumeCapacity(.{
            .id = id_copy,
            .name = name_copy,
            .price = price,
            .currency = cur_copy,
            .cycle = cycle,
            .interval_days = interval_days,
            .next_charge = next_copy,
            .icon = icon_copy,
            .color = color_copy,
            .account = account_copy,
        });
    }

    const owned = try list.toOwnedSlice(allocator);
    errdefer freeSubscriptions(allocator, owned);

    // Enforces case-insensitive duplicate ID rejection and full schema invariants.
    try validateSubscriptions(allocator, owned, diag);
    return owned;
}

fn writeJsonStringField(
    w: *Io.Writer,
    key: []const u8,
    val: []const u8,
    trailing_comma: bool,
) !void {
    try w.print("    \"{s}\": ", .{key});
    try std.json.Stringify.encodeJsonString(val, .{}, w);
    try w.writeAll(if (trailing_comma) ",\n" else "\n");
}

fn serializeSubscriptions(allocator: std.mem.Allocator, subs: []const Subscription) ![]u8 {
    if (subs.len == 0) {
        return allocator.dupe(u8, "[]\n");
    }

    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;

    try w.writeAll("[\n");
    var num_buf: [64]u8 = undefined;

    for (subs, 0..) |sub, idx| {
        const has_icon = sub.icon != null;
        const has_color = sub.color != null;
        const has_account = sub.account != null;
        const has_trailing_after_next = has_icon or has_color or has_account;

        try w.writeAll("  {\n");
        try writeJsonStringField(w, "id", sub.id, true);
        try writeJsonStringField(w, "name", sub.name, true);
        const price_str = rec.formatJsonNumber(&num_buf, sub.price);
        try w.print("    \"price\": {s},\n", .{price_str});
        try writeJsonStringField(w, "currency", sub.currency, true);
        try writeJsonStringField(w, "cycle", sub.cycle.toString(), true);
        if (sub.cycle == .days) {
            if (sub.interval_days) |iv| {
                try w.print("    \"intervalDays\": {d},\n", .{iv});
            }
        }
        try writeJsonStringField(w, "nextCharge", sub.next_charge, has_trailing_after_next);
        if (sub.icon) |icon| {
            try writeJsonStringField(w, "icon", icon, has_color or has_account);
        }
        if (sub.color) |color| {
            try writeJsonStringField(w, "color", color, has_account);
        }
        if (sub.account) |acct| {
            try writeJsonStringField(w, "account", acct, false);
        }
        try w.writeAll(if (idx + 1 < subs.len) "  },\n" else "  }\n");
    }
    try w.writeAll("]\n");
    return out.toOwnedSlice();
}

pub fn saveSubscriptions(
    allocator: std.mem.Allocator,
    io: Io,
    data_path: []const u8,
    subs: []const Subscription,
    diag: *Diagnostic,
) !void {
    try validateSubscriptions(allocator, subs, diag);

    const payload = try serializeSubscriptions(allocator, subs);
    defer allocator.free(payload);

    const parent = dataDir(data_path);
    const base = std.fs.path.basename(data_path);

    if (!std.mem.eql(u8, parent, ".")) {
        Io.Dir.cwd().createDirPath(io, parent) catch |err| {
            diag.set(allocator, "Failed to save {s}: {s}", .{ data_path, @errorName(err) });
            return error.SaveFailed;
        };
    }

    var dir = Io.Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch |err| {
        diag.set(allocator, "Failed to save {s}: {s}", .{ data_path, @errorName(err) });
        return error.SaveFailed;
    };
    defer dir.close(io);

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_name = try std.fmt.allocPrint(allocator, ".{s}.{d}.{s}.tmp", .{ base, currentPid(), hex[0..] });
    defer allocator.free(tmp_name);

    var file = dir.createFile(io, tmp_name, .{
        .exclusive = true,
        .truncate = true,
        .permissions = file_mode_0644,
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

    try fsyncParentDir(allocator, dir, data_path, diag);
}

// ---------------------------------------------------------------------------
// Lock helpers
// ---------------------------------------------------------------------------

const FileMeta = struct {
    dev: u64,
    ino: u64,
    mtime_ms: i64,
};

const StatResult = union(enum) {
    ok: FileMeta,
    missing,
    err: anyerror,
};

const CreateLockResult = union(enum) {
    acquired: FileMeta,
    contended,
};

const LockInfo = struct {
    dev: u64,
    ino: u64,
    mtime_ms: i64,
    raw: ?[]u8, // null when file exceeded max_lock_bytes
};

const InspectResult = union(enum) {
    gone,
    present: LockInfo,
};

const LastLockState = union(enum) {
    unknown,
    pid: i64,
    corrupt,
};

fn nowMs(io: Io) i128 {
    return Io.Clock.real.now(io).toMilliseconds();
}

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

fn tryCreateLock(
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
        .permissions = file_mode_0644,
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

    const meta = switch (statPathMetaZ(lock_path_z)) {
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
    return .{ .acquired = meta };
}

fn inspectLock(
    allocator: std.mem.Allocator,
    io: Io,
    lock_path: []const u8,
    lock_path_z: [*:0]const u8,
    diag: *Diagnostic,
) !InspectResult {
    const meta = switch (statPathMetaZ(lock_path_z)) {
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

fn parseLockPid(allocator: std.mem.Allocator, raw: []const u8) error{OutOfMemory}!?i64 {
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

fn isPidAlive(pid: i64) bool {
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

fn unlinkIfUnchanged(
    allocator: std.mem.Allocator,
    io: Io,
    lock_path: []const u8,
    lock_path_z: [*:0]const u8,
    expected_dev: u64,
    expected_ino: u64,
    expected_raw: ?[]const u8,
) !bool {
    const meta = switch (statPathMetaZ(lock_path_z)) {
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

// ---------------------------------------------------------------------------
// Minimal OS primitives (Linux direct syscalls, no libc required)
// ---------------------------------------------------------------------------

fn currentPid() std.posix.pid_t {
    if (builtin.os.tag == .linux) {
        return std.os.linux.getpid();
    }
    return std.posix.system.getpid();
}

fn exitImmediate(code: i32) noreturn {
    if (builtin.os.tag == .linux) {
        std.os.linux.exit_group(code);
    }
    std.posix.system._exit(code);
}

fn unlinkPathZ(path_z: [*:0]const u8) void {
    if (builtin.os.tag == .linux) {
        _ = std.os.linux.unlink(path_z);
    } else {
        _ = std.posix.system.unlink(path_z);
    }
}

fn statPathMetaZ(path_z: [*:0]const u8) StatResult {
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

fn syncParentDirPath(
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

fn fsyncParentDir(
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

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

fn tmpDirPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![:0]u8 {
    return tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
}

test "validators enforce exact field rules" {
    try std.testing.expect(validateId("example-app_1"));
    try std.testing.expect(validateId("A1"));
    try std.testing.expect(!validateId(""));
    try std.testing.expect(!validateId("-bad"));
    try std.testing.expect(!validateId("_bad"));
    try std.testing.expect(!validateId("bad id"));
    try std.testing.expect(!validateId("bad.id"));

    try std.testing.expect(validateCurrency("CAD"));
    try std.testing.expect(validateCurrency("USD"));
    try std.testing.expect(!validateCurrency("cad"));
    try std.testing.expect(!validateCurrency("CA"));
    try std.testing.expect(!validateCurrency("CAD1"));

    try std.testing.expect(validateColor(""));
    try std.testing.expect(validateColor("#abc"));
    try std.testing.expect(validateColor("#4285F4"));
    try std.testing.expect(!validateColor("4285F4"));
    try std.testing.expect(!validateColor("#12345"));
    try std.testing.expect(!validateColor("#ggg"));

    try std.testing.expect(validateEmail("user@example.com"));
    try std.testing.expect(validateEmail("a@b"));
    try std.testing.expect(!validateEmail(""));
    try std.testing.expect(!validateEmail("@example.com"));
    try std.testing.expect(!validateEmail("user@"));
    try std.testing.expect(!validateEmail("user @example.com"));
    try std.testing.expect(!validateEmail("a@b@c"));
}

test "validateSubscriptions checks schema and case-insensitive duplicates" {
    const gpa = std.testing.allocator;
    var diag: Diagnostic = .{};
    defer diag.deinit(gpa);

    const valid = [_]Subscription{
        .{
            .id = "alpha",
            .name = "Alpha Service",
            .price = 12.5,
            .currency = "CAD",
            .cycle = .monthly,
            .next_charge = "2027-01-15",
            .icon = "icons/alpha.svg",
            .color = "#4285F4",
            .account = "alpha@example.com",
        },
        .{
            .id = "beta",
            .name = "Beta Tool",
            .price = 0,
            .currency = "USD",
            .cycle = .days,
            .interval_days = 14,
            .next_charge = "2027-02-01",
            .account = "",
        },
    };
    try validateSubscriptions(gpa, &valid, &diag);

    const dup = [_]Subscription{
        valid[0],
        .{
            .id = "ALPHA",
            .name = "Alpha Duplicate",
            .price = 5,
            .currency = "CAD",
            .cycle = .yearly,
            .next_charge = "2027-03-01",
        },
    };
    try std.testing.expectError(error.InvalidData, validateSubscriptions(gpa, &dup, &diag));
    try std.testing.expectEqualStrings("Duplicate subscription id: ALPHA", diag.message.?);

    const bad_id = [_]Subscription{.{
        .id = "-nope",
        .name = "Bad",
        .price = 1,
        .currency = "CAD",
        .cycle = .monthly,
        .next_charge = "2027-01-01",
    }};
    try std.testing.expectError(error.InvalidData, validateSubscriptions(gpa, &bad_id, &diag));
    try std.testing.expectEqualStrings(
        "Invalid subscription id \"-nope\": must start with a letter or number and contain only letters, numbers, hyphens, or underscores.",
        diag.message.?,
    );

    const bad_name = [_]Subscription{.{
        .id = "ok1",
        .name = "   ",
        .price = 1,
        .currency = "CAD",
        .cycle = .monthly,
        .next_charge = "2027-01-01",
    }};
    try std.testing.expectError(error.InvalidData, validateSubscriptions(gpa, &bad_name, &diag));
    try std.testing.expectEqualStrings("Invalid subscription \"ok1\": name must be a non-empty string.", diag.message.?);

    const bad_price = [_]Subscription{.{
        .id = "ok1",
        .name = "Bad Price",
        .price = -0.01,
        .currency = "CAD",
        .cycle = .monthly,
        .next_charge = "2027-01-01",
    }};
    try std.testing.expectError(error.InvalidData, validateSubscriptions(gpa, &bad_price, &diag));
    try std.testing.expectEqualStrings("Invalid subscription \"ok1\": price must be a non-negative number.", diag.message.?);

    const bad_cur = [_]Subscription{.{
        .id = "ok1",
        .name = "Bad Cur",
        .price = 10,
        .currency = "cad",
        .cycle = .monthly,
        .next_charge = "2027-01-01",
    }};
    try std.testing.expectError(error.InvalidData, validateSubscriptions(gpa, &bad_cur, &diag));
    try std.testing.expectEqualStrings("Invalid subscription \"ok1\": currency must be a 3-letter uppercase ISO code (e.g. CAD).", diag.message.?);

    const missing_iv = [_]Subscription{.{
        .id = "ok1",
        .name = "Missing IV",
        .price = 10,
        .currency = "CAD",
        .cycle = .days,
        .interval_days = null,
        .next_charge = "2027-01-01",
    }};
    try std.testing.expectError(error.InvalidData, validateSubscriptions(gpa, &missing_iv, &diag));
    try std.testing.expectEqualStrings("Invalid subscription \"ok1\": intervalDays must be a positive integer when cycle is \"days\".", diag.message.?);

    const extra_iv = [_]Subscription{.{
        .id = "ok1",
        .name = "Extra IV",
        .price = 10,
        .currency = "CAD",
        .cycle = .weekly,
        .interval_days = 7,
        .next_charge = "2027-01-01",
    }};
    try std.testing.expectError(error.InvalidData, validateSubscriptions(gpa, &extra_iv, &diag));
    try std.testing.expectEqualStrings("Invalid subscription \"ok1\": intervalDays is only valid when cycle is \"days\".", diag.message.?);

    const bad_date = [_]Subscription{.{
        .id = "ok1",
        .name = "Bad Date",
        .price = 10,
        .currency = "CAD",
        .cycle = .monthly,
        .next_charge = "2027-02-29",
    }};
    try std.testing.expectError(error.InvalidData, validateSubscriptions(gpa, &bad_date, &diag));
    try std.testing.expectEqualStrings("Invalid subscription \"ok1\": nextCharge must be a valid YYYY-MM-DD date.", diag.message.?);

    const bad_color = [_]Subscription{.{
        .id = "ok1",
        .name = "Bad Color",
        .price = 10,
        .currency = "CAD",
        .cycle = .monthly,
        .next_charge = "2027-01-01",
        .color = "blue",
    }};
    try std.testing.expectError(error.InvalidData, validateSubscriptions(gpa, &bad_color, &diag));
    try std.testing.expectEqualStrings("Invalid subscription \"ok1\": color must be a hex color like #4285F4.", diag.message.?);

    const bad_acct = [_]Subscription{.{
        .id = "ok1",
        .name = "Bad Acct",
        .price = 10,
        .currency = "CAD",
        .cycle = .monthly,
        .next_charge = "2027-01-01",
        .account = "not-an-email",
    }};
    try std.testing.expectError(error.InvalidData, validateSubscriptions(gpa, &bad_acct, &diag));
    try std.testing.expectEqualStrings("Invalid subscription \"ok1\": account must be an email address (e.g. user@example.com).", diag.message.?);
}

test "resolveDataPath and sibling path helpers" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var diag: Diagnostic = .{};
    defer diag.deinit(gpa);

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    try std.testing.expectError(error.NoDataPath, resolveDataPath(gpa, io, null, &env, &diag));
    try std.testing.expectEqualStrings("Cannot determine data path: set -data, XDG_DATA_HOME, or HOME.", diag.message.?);

    try std.testing.expectError(error.InvalidDataPath, resolveDataPath(gpa, io, "   ", &env, &diag));
    try std.testing.expectEqualStrings("Flag -data requires a non-empty file path.", diag.message.?);

    try env.put("HOME", "/tmp/example-home");
    const home_path = try resolveDataPath(gpa, io, null, &env, &diag);
    defer gpa.free(home_path);
    try std.testing.expectEqualStrings("/tmp/example-home/.local/share/subwatch/subscriptions.json", home_path);

    try env.put("XDG_DATA_HOME", "/tmp/example-xdg");
    const xdg_path = try resolveDataPath(gpa, io, null, &env, &diag);
    defer gpa.free(xdg_path);
    try std.testing.expectEqualStrings("/tmp/example-xdg/subwatch/subscriptions.json", xdg_path);

    const rel_path = try resolveDataPath(gpa, io, "sub/custom.json", &env, &diag);
    defer gpa.free(rel_path);
    try std.testing.expect(std.fs.path.isAbsolute(rel_path));
    try std.testing.expect(std.mem.endsWith(u8, rel_path, "/sub/custom.json"));

    const ic = try iconsDir(gpa, xdg_path);
    defer gpa.free(ic);
    try std.testing.expectEqualStrings("/tmp/example-xdg/subwatch/icons", ic);

    const sh = try shotsDir(gpa, xdg_path);
    defer gpa.free(sh);
    try std.testing.expectEqualStrings("/tmp/example-xdg/subwatch/shots", sh);

    const cp = try configPath(gpa, xdg_path);
    defer gpa.free(cp);
    try std.testing.expectEqualStrings("/tmp/example-xdg/subwatch/config.json", cp);
}

test "initDataFile creates file and icons dir without overwriting existing data" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const base = try tmpDirPath(gpa, &tmp);
    defer gpa.free(base);
    const data_path = try std.fs.path.join(gpa, &.{ base, "nested", "subscriptions.json" });
    defer gpa.free(data_path);

    var diag: Diagnostic = .{};
    defer diag.deinit(gpa);

    try std.testing.expectEqual(InitResult.created, try initDataFile(gpa, io, data_path, &diag));

    const initial = try Io.Dir.cwd().readFileAlloc(io, data_path, gpa, .limited(1024));
    defer gpa.free(initial);
    try std.testing.expectEqualStrings("[]\n", initial);

    const ic = try iconsDir(gpa, data_path);
    defer gpa.free(ic);
    var ic_dir = try Io.Dir.cwd().openDir(io, ic, .{});
    ic_dir.close(io);

    // Overwrite file manually, then verify second initDataFile leaves it intact.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = data_path, .data = "[{\"sentinel\":true}]\n" });
    try std.testing.expectEqual(InitResult.already_exists, try initDataFile(gpa, io, data_path, &diag));

    const kept = try Io.Dir.cwd().readFileAlloc(io, data_path, gpa, .limited(1024));
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("[{\"sentinel\":true}]\n", kept);
}

test "loadConfig handles missing, valid, invalid currency, and malformed JSON" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const base = try tmpDirPath(gpa, &tmp);
    defer gpa.free(base);
    const data_path = try std.fs.path.join(gpa, &.{ base, "subscriptions.json" });
    defer gpa.free(data_path);
    const cfg_path = try configPath(gpa, data_path);
    defer gpa.free(cfg_path);

    var diag: Diagnostic = .{};
    defer diag.deinit(gpa);

    var missing = try loadConfig(gpa, io, data_path, &diag);
    defer missing.deinit(gpa);
    try std.testing.expect(missing.timezone == null);
    try std.testing.expect(missing.currency == null);

    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = cfg_path,
        .data = "{\"timezone\":\"UTC\",\"currency\":\"EUR\"}\n",
    });
    var valid = try loadConfig(gpa, io, data_path, &diag);
    defer valid.deinit(gpa);
    try std.testing.expectEqualStrings("UTC", valid.timezone.?);
    try std.testing.expectEqualStrings("EUR", valid.currency.?);

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = "{\"currency\":\"eur\"}\n" });
    try std.testing.expectError(error.InvalidConfig, loadConfig(gpa, io, data_path, &diag));

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = "[]" });
    try std.testing.expectError(error.InvalidConfig, loadConfig(gpa, io, data_path, &diag));

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = "{bad" });
    try std.testing.expectError(error.InvalidJson, loadConfig(gpa, io, data_path, &diag));
}

test "saveSubscriptions and loadSubscriptions round-trip with exact JSON key order" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const base = try tmpDirPath(gpa, &tmp);
    defer gpa.free(base);
    const data_path = try std.fs.path.join(gpa, &.{ base, "subscriptions.json" });
    defer gpa.free(data_path);

    var diag: Diagnostic = .{};
    defer diag.deinit(gpa);

    // Missing file produces exact message.
    try std.testing.expectError(error.FileNotFound, loadSubscriptions(gpa, io, data_path, &diag));
    const expected_missing = try std.fmt.allocPrint(gpa, "Data file not found: {s}", .{data_path});
    defer gpa.free(expected_missing);
    try std.testing.expectEqualStrings(expected_missing, diag.message.?);

    const subs = [_]Subscription{
        .{
            .id = "cloud-box",
            .name = "Cloud \"Box\"",
            .price = 39,
            .currency = "CAD",
            .cycle = .monthly,
            .next_charge = "2027-01-10",
            .icon = "icons/cloud-box.svg",
            .color = "#4285F4",
            .account = "user@example.com",
        },
        .{
            .id = "gym-pass",
            .name = "Gym Pass",
            .price = 56.5,
            .currency = "CAD",
            .cycle = .days,
            .interval_days = 14,
            .next_charge = "2027-01-12",
        },
        .{
            .id = "music-plan",
            .name = "Music Plan",
            .price = 129.95,
            .currency = "USD",
            .cycle = .yearly,
            .next_charge = "2027-06-01",
            .icon = "",
            .color = "",
            .account = "",
        },
    };

    try saveSubscriptions(gpa, io, data_path, &subs, &diag);

    const raw = try Io.Dir.cwd().readFileAlloc(io, data_path, gpa, .limited(64 * 1024));
    defer gpa.free(raw);
    const expected_pretty =
        "[\n" ++
        "  {\n" ++
        "    \"id\": \"cloud-box\",\n" ++
        "    \"name\": \"Cloud \\\"Box\\\"\",\n" ++
        "    \"price\": 39,\n" ++
        "    \"currency\": \"CAD\",\n" ++
        "    \"cycle\": \"monthly\",\n" ++
        "    \"nextCharge\": \"2027-01-10\",\n" ++
        "    \"icon\": \"icons/cloud-box.svg\",\n" ++
        "    \"color\": \"#4285F4\",\n" ++
        "    \"account\": \"user@example.com\"\n" ++
        "  },\n" ++
        "  {\n" ++
        "    \"id\": \"gym-pass\",\n" ++
        "    \"name\": \"Gym Pass\",\n" ++
        "    \"price\": 56.5,\n" ++
        "    \"currency\": \"CAD\",\n" ++
        "    \"cycle\": \"days\",\n" ++
        "    \"intervalDays\": 14,\n" ++
        "    \"nextCharge\": \"2027-01-12\"\n" ++
        "  },\n" ++
        "  {\n" ++
        "    \"id\": \"music-plan\",\n" ++
        "    \"name\": \"Music Plan\",\n" ++
        "    \"price\": 129.95,\n" ++
        "    \"currency\": \"USD\",\n" ++
        "    \"cycle\": \"yearly\",\n" ++
        "    \"nextCharge\": \"2027-06-01\",\n" ++
        "    \"icon\": \"\",\n" ++
        "    \"color\": \"\",\n" ++
        "    \"account\": \"\"\n" ++
        "  }\n" ++
        "]\n";
    try std.testing.expectEqualStrings(expected_pretty, raw);

    const loaded = try loadSubscriptions(gpa, io, data_path, &diag);
    defer freeSubscriptions(gpa, loaded);
    try std.testing.expectEqual(@as(usize, 3), loaded.len);
    try std.testing.expectEqualStrings("Cloud \"Box\"", loaded[0].name);
    try std.testing.expectEqual(@as(f64, 39), loaded[0].price);
    try std.testing.expectEqual(@as(?u32, 14), loaded[1].interval_days);
    try std.testing.expect(loaded[1].icon == null);
    try std.testing.expectEqualStrings("", loaded[2].account.?);
}

test "loadSubscriptions rejects malformed and invalid JSON schemas" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const base = try tmpDirPath(gpa, &tmp);
    defer gpa.free(base);
    const data_path = try std.fs.path.join(gpa, &.{ base, "subscriptions.json" });
    defer gpa.free(data_path);

    var diag: Diagnostic = .{};
    defer diag.deinit(gpa);

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = data_path, .data = "{}\n" });
    try std.testing.expectError(error.InvalidData, loadSubscriptions(gpa, io, data_path, &diag));
    try std.testing.expectEqualStrings("subscriptions.json must contain a JSON array.", diag.message.?);

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = data_path, .data = "[123]\n" });
    try std.testing.expectError(error.InvalidData, loadSubscriptions(gpa, io, data_path, &diag));
    try std.testing.expectEqualStrings("Invalid subscription at index 0: expected an object.", diag.message.?);

    // Reject intervalDays: null on non-days cycle.
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = data_path,
        .data = "[{\"id\":\"a1\",\"name\":\"A\",\"price\":5,\"currency\":\"CAD\",\"cycle\":\"monthly\",\"intervalDays\":null,\"nextCharge\":\"2027-01-01\"}]\n",
    });
    try std.testing.expectError(error.InvalidData, loadSubscriptions(gpa, io, data_path, &diag));
    try std.testing.expectEqualStrings("Invalid subscription \"a1\": intervalDays is only valid when cycle is \"days\".", diag.message.?);

    // Reject non-string icon.
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = data_path,
        .data = "[{\"id\":\"a1\",\"name\":\"A\",\"price\":5,\"currency\":\"CAD\",\"cycle\":\"monthly\",\"nextCharge\":\"2027-01-01\",\"icon\":42}]\n",
    });
    try std.testing.expectError(error.InvalidData, loadSubscriptions(gpa, io, data_path, &diag));
    try std.testing.expectEqualStrings("Invalid subscription \"a1\": icon must be a string.", diag.message.?);
}

test "Lock acquire, release, stale dead-PID recovery, corrupt recovery, and live timeout" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const base = try tmpDirPath(gpa, &tmp);
    defer gpa.free(base);
    const data_path = try std.fs.path.join(gpa, &.{ base, "subscriptions.json" });
    defer gpa.free(data_path);
    const lock_path = try std.fmt.allocPrint(gpa, "{s}.lock", .{data_path});
    defer gpa.free(lock_path);

    var diag: Diagnostic = .{};
    defer diag.deinit(gpa);

    // 1. Exclusive acquire and clean release removes lock file.
    {
        var lock = try Lock.acquire(gpa, io, data_path, 500, 10_000, &diag);
        defer lock.release(io, gpa);
        const contents = try Io.Dir.cwd().readFileAlloc(io, lock_path, gpa, .limited(1024));
        defer gpa.free(contents);
        try std.testing.expect((try parseLockPid(gpa, contents)) == @as(i64, @intCast(currentPid())));
    }
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, lock_path, .{}));

    // 2. Stale dead-PID lock is recovered immediately.
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = lock_path,
        .data = "{\"pid\":999999,\"time\":\"2020-01-01T00:00:00.000Z\"}\n",
    });
    {
        var lock = try Lock.acquire(gpa, io, data_path, 500, 10_000, &diag);
        defer lock.release(io, gpa);
    }
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, lock_path, .{}));

    // 3. Corrupt lock is recovered once older than corrupt_stale_ms.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = lock_path, .data = "{corrupt" });
    Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    {
        var lock = try Lock.acquire(gpa, io, data_path, 500, 0, &diag);
        defer lock.release(io, gpa);
    }
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, lock_path, .{}));

    // 4. Live PID lock causes timeout with exact message format.
    const self_pid: i64 = @intCast(currentPid());
    const live_payload = try std.fmt.allocPrint(gpa, "{{\"pid\":{d},\"time\":\"2027-01-01T00:00:00.000Z\"}}\n", .{self_pid});
    defer gpa.free(live_payload);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = lock_path, .data = live_payload });
    defer Io.Dir.cwd().deleteFile(io, lock_path) catch {};

    try std.testing.expectError(error.LockTimeout, Lock.acquire(gpa, io, data_path, 120, 10_000, &diag));
    const expected_timeout = try std.fmt.allocPrint(
        gpa,
        "Timed out waiting for lock {s} (held by pid {d}).",
        .{ lock_path, self_pid },
    );
    defer gpa.free(expected_timeout);
    try std.testing.expectEqualStrings(expected_timeout, diag.message.?);
    try Io.Dir.cwd().deleteFile(io, lock_path);

    // 5. Fresh corrupt lock times out with exact corrupt-lock message.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = lock_path, .data = "not-json" });
    try std.testing.expectError(error.LockTimeout, Lock.acquire(gpa, io, data_path, 80, 10_000, &diag));
    const expected_corrupt = try std.fmt.allocPrint(
        gpa,
        "Timed out waiting for lock {s} (lock file is unreadable or corrupt).",
        .{lock_path},
    );
    defer gpa.free(expected_corrupt);
    try std.testing.expectEqualStrings(expected_corrupt, diag.message.?);
    try Io.Dir.cwd().deleteFile(io, lock_path);

    // 6. Lock.release does not delete a foreign lock that replaced ours, and is idempotent.
    var owned_lock = try Lock.acquire(gpa, io, data_path, 500, 10_000, &diag);
    try Io.Dir.cwd().deleteFile(io, lock_path);
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = lock_path,
        .data = "{\"pid\":1,\"time\":\"2027-01-01T00:00:00.000Z\"}\n",
    });
    owned_lock.release(io, gpa);
    owned_lock.release(io, gpa);
    const foreign = try Io.Dir.cwd().readFileAlloc(io, lock_path, gpa, .limited(1024));
    defer gpa.free(foreign);
    try std.testing.expectEqualStrings("{\"pid\":1,\"time\":\"2027-01-01T00:00:00.000Z\"}\n", foreign);
}

test "loadSubscriptions rejects duplicate ids, bad cycle, bad color, bad account, and saveSubscriptions protects existing file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const base = try tmpDirPath(gpa, &tmp);
    defer gpa.free(base);
    const data_path = try std.fs.path.join(gpa, &.{ base, "subscriptions.json" });
    defer gpa.free(data_path);

    var diag: Diagnostic = .{};
    defer diag.deinit(gpa);

    const empty_json = try serializeSubscriptions(gpa, &.{});
    defer gpa.free(empty_json);
    try std.testing.expectEqualStrings("[]\n", empty_json);

    // Case-insensitive duplicate id.
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = data_path,
        .data =
        \\[{"id":"app","name":"A","price":1,"currency":"CAD","cycle":"monthly","nextCharge":"2027-01-01"},
        \\ {"id":"APP","name":"B","price":2,"currency":"CAD","cycle":"monthly","nextCharge":"2027-01-01"}]
        ,
    });
    try std.testing.expectError(error.InvalidData, loadSubscriptions(gpa, io, data_path, &diag));
    try std.testing.expectEqualStrings("Duplicate subscription id: APP", diag.message.?);

    // Uppercase cycle rejected by JSON schema.
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = data_path,
        .data = "[{\"id\":\"a1\",\"name\":\"A\",\"price\":1,\"currency\":\"CAD\",\"cycle\":\"Monthly\",\"nextCharge\":\"2027-01-01\"}]\n",
    });
    try std.testing.expectError(error.InvalidData, loadSubscriptions(gpa, io, data_path, &diag));
    try std.testing.expectEqualStrings("Invalid subscription \"a1\": cycle must be one of monthly, yearly, weekly, days.", diag.message.?);

    // Non-integer intervalDays rejected.
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = data_path,
        .data = "[{\"id\":\"a1\",\"name\":\"A\",\"price\":1,\"currency\":\"CAD\",\"cycle\":\"days\",\"intervalDays\":3.5,\"nextCharge\":\"2027-01-01\"}]\n",
    });
    try std.testing.expectError(error.InvalidData, loadSubscriptions(gpa, io, data_path, &diag));
    try std.testing.expectEqualStrings("Invalid subscription \"a1\": intervalDays must be a positive integer when cycle is \"days\".", diag.message.?);

    // Invalid color rejected.
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = data_path,
        .data = "[{\"id\":\"a1\",\"name\":\"A\",\"price\":1,\"currency\":\"CAD\",\"cycle\":\"monthly\",\"nextCharge\":\"2027-01-01\",\"color\":\"#12\"}]\n",
    });
    try std.testing.expectError(error.InvalidData, loadSubscriptions(gpa, io, data_path, &diag));
    try std.testing.expectEqualStrings("Invalid subscription \"a1\": color must be a hex color like #4285F4.", diag.message.?);

    // Invalid account rejected.
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = data_path,
        .data = "[{\"id\":\"a1\",\"name\":\"A\",\"price\":1,\"currency\":\"CAD\",\"cycle\":\"monthly\",\"nextCharge\":\"2027-01-01\",\"account\":\"bad\"}]\n",
    });
    try std.testing.expectError(error.InvalidData, loadSubscriptions(gpa, io, data_path, &diag));
    try std.testing.expectEqualStrings("Invalid subscription \"a1\": account must be an email address (e.g. user@example.com).", diag.message.?);

    // saveSubscriptions validates before touching an existing file.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = data_path, .data = "[]\n" });
    const bad = [_]Subscription{.{
        .id = "a1",
        .name = "A",
        .price = -5,
        .currency = "CAD",
        .cycle = .monthly,
        .next_charge = "2027-01-01",
    }};
    try std.testing.expectError(error.InvalidData, saveSubscriptions(gpa, io, data_path, &bad, &diag));
    const untouched = try Io.Dir.cwd().readFileAlloc(io, data_path, gpa, .limited(1024));
    defer gpa.free(untouched);
    try std.testing.expectEqualStrings("[]\n", untouched);
}
