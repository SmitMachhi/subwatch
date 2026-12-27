//! Parser for POSIX TZ footer strings found in TZif v2/v3 files.
//!
//! Honest limits:
//! - Supports `std`/`dst` names (plain or `<...>`), offsets `[+|-]hh[:mm[:ss]]`,
//!   and `Mm.w.d`, `Jn`, or `n` transition rules.
//! - POSIX offsets are inverted relative to UTC (for example `EST5` => UTC-5).

const std = @import("std");

pub const PosixRule = union(enum) {
    mwd: struct { month: u8, week: u8, dow: u8 },
    julian_no_leap: u16, // 1..365
    zero_based: u16, // 0..365
};

pub const PosixTransitionSpec = struct {
    rule: PosixRule,
    time_sec: i64, // local seconds from midnight (may be negative or >= 86400)
};

pub const PosixTz = struct {
    std_utc_offset: i32,
    has_dst: bool,
    dst_utc_offset: i32,
    start: ?PosixTransitionSpec,
    end: ?PosixTransitionSpec,
};

fn skipPosixTzName(s: []const u8, pos: *usize) bool {
    if (pos.* >= s.len) return false;
    if (s[pos.*] == '<') {
        pos.* += 1;
        const start = pos.*;
        while (pos.* < s.len and s[pos.*] != '>') pos.* += 1;
        if (pos.* >= s.len or pos.* == start) return false;
        pos.* += 1;
        return true;
    }
    const start = pos.*;
    while (pos.* < s.len and std.ascii.isAlphabetic(s[pos.*])) pos.* += 1;
    return pos.* - start >= 3;
}

fn parseUnsigned(s: []const u8, pos: *usize) ?u32 {
    const start = pos.*;
    var val: u32 = 0;
    while (pos.* < s.len and std.ascii.isDigit(s[pos.*])) : (pos.* += 1) {
        if (val > 1_000_000) return null;
        val = val * 10 + (s[pos.*] - '0');
    }
    if (pos.* == start) return null;
    return val;
}

fn parsePosixOffset(s: []const u8, pos: *usize, max_hours: u32) ?i64 {
    if (pos.* >= s.len) return null;
    var sign: i64 = 1;
    if (s[pos.*] == '-') {
        sign = -1;
        pos.* += 1;
    } else if (s[pos.*] == '+') {
        pos.* += 1;
    }
    const hours = parseUnsigned(s, pos) orelse return null;
    if (hours > max_hours) return null;
    var mins: u32 = 0;
    var secs: u32 = 0;
    if (pos.* < s.len and s[pos.*] == ':') {
        pos.* += 1;
        mins = parseUnsigned(s, pos) orelse return null;
        if (mins > 59) return null;
        if (pos.* < s.len and s[pos.*] == ':') {
            pos.* += 1;
            secs = parseUnsigned(s, pos) orelse return null;
            if (secs > 59) return null;
        }
    }
    const total: i64 = @as(i64, hours) * 3600 + @as(i64, mins) * 60 + @as(i64, secs);
    return sign * total;
}

fn parsePosixTransitionSpec(s: []const u8, pos: *usize) ?PosixTransitionSpec {
    if (pos.* >= s.len) return null;
    var rule: PosixRule = undefined;
    if (s[pos.*] == 'M') {
        pos.* += 1;
        const m = parseUnsigned(s, pos) orelse return null;
        if (pos.* >= s.len or s[pos.*] != '.') return null;
        pos.* += 1;
        const w = parseUnsigned(s, pos) orelse return null;
        if (pos.* >= s.len or s[pos.*] != '.') return null;
        pos.* += 1;
        const d = parseUnsigned(s, pos) orelse return null;
        if (m < 1 or m > 12 or w < 1 or w > 5 or d > 6) return null;
        rule = .{ .mwd = .{ .month = @intCast(m), .week = @intCast(w), .dow = @intCast(d) } };
    } else if (s[pos.*] == 'J') {
        pos.* += 1;
        const n = parseUnsigned(s, pos) orelse return null;
        if (n < 1 or n > 365) return null;
        rule = .{ .julian_no_leap = @intCast(n) };
    } else {
        const n = parseUnsigned(s, pos) orelse return null;
        if (n > 365) return null;
        rule = .{ .zero_based = @intCast(n) };
    }

    var time_sec: i64 = 2 * 3600;
    if (pos.* < s.len and s[pos.*] == '/') {
        pos.* += 1;
        time_sec = parsePosixOffset(s, pos, 167) orelse return null;
    }
    return .{ .rule = rule, .time_sec = time_sec };
}

fn parsePosixDst(s: []const u8, pos: *usize, std_utc: i32) ?PosixTz {
    if (!skipPosixTzName(s, pos)) return null;
    var dst_utc: i32 = std_utc + 3600;
    if (pos.* < s.len and s[pos.*] != ',') {
        const dst_posix = parsePosixOffset(s, pos, 24) orelse return null;
        dst_utc = @intCast(-dst_posix);
    }

    if (pos.* == s.len) {
        return .{
            .std_utc_offset = std_utc,
            .has_dst = true,
            .dst_utc_offset = dst_utc,
            .start = null,
            .end = null,
        };
    }

    if (s[pos.*] != ',') return null;
    pos.* += 1;
    const start_spec = parsePosixTransitionSpec(s, pos) orelse return null;
    if (pos.* >= s.len or s[pos.*] != ',') return null;
    pos.* += 1;
    const end_spec = parsePosixTransitionSpec(s, pos) orelse return null;
    if (pos.* != s.len) return null;

    return .{
        .std_utc_offset = std_utc,
        .has_dst = true,
        .dst_utc_offset = dst_utc,
        .start = start_spec,
        .end = end_spec,
    };
}

pub fn parsePosixTz(s: []const u8) ?PosixTz {
    var pos: usize = 0;
    if (!skipPosixTzName(s, &pos)) return null;
    // POSIX offset sign is inverted relative to UTC (e.g. EST5 => UTC-5).
    const std_posix = parsePosixOffset(s, &pos, 24) orelse return null;
    const std_utc: i32 = @intCast(-std_posix);
    if (pos == s.len) {
        return .{
            .std_utc_offset = std_utc,
            .has_dst = false,
            .dst_utc_offset = std_utc,
            .start = null,
            .end = null,
        };
    }
    return parsePosixDst(s, &pos, std_utc);
}
