//! Timezone name resolution and TZif-backed local date lookup.
//!
//! Honest limits:
//! - Reads `/usr/share/zoneinfo/<tz>` (TZif v1/v2/v3 via `std.Tz`).
//! - Relative paths with `..`, `.`, empty segments, leading `/`, paths over
//!   512 bytes, files over 256 KiB, and read/parse errors fall back to UTC
//!   with `fell_back_to_utc = true`.

const std = @import("std");
const types = @import("types.zig");
const calendar = @import("calendar.zig");
const tz_offset = @import("tz_offset.zig");

const Date = types.Date;
const seconds_per_day: i64 = 86_400;
const zoneinfo_dir = "/usr/share/zoneinfo/";
const max_tz_file_bytes: usize = 256 * 1024;
const max_path_bytes: usize = 512;

pub const TodayResult = struct {
    date: Date,
    fell_back_to_utc: bool,
};

pub fn resolveTimezone(
    allocator: std.mem.Allocator,
    io: std.Io,
    config_tz: ?[]const u8,
    env_tz: ?[]const u8,
) ![]u8 {
    if (config_tz) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len > 0) return allocator.dupe(u8, trimmed);
    }

    if (env_tz) |raw| {
        var trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len > 0 and trimmed[0] == ':') {
            trimmed = std.mem.trim(u8, trimmed[1..], " \t\r\n");
        }
        if (trimmed.len > 0) return allocator.dupe(u8, trimmed);
    }

    var link_buf: [max_path_bytes]u8 = undefined;
    if (std.Io.Dir.readLinkAbsolute(io, "/etc/localtime", &link_buf)) |n| {
        const target = link_buf[0..n];
        const marker = "zoneinfo/";
        if (std.mem.indexOf(u8, target, marker)) |idx| {
            const after = std.mem.trim(u8, target[idx + marker.len ..], " \t\r\n");
            if (after.len > 0) return allocator.dupe(u8, after);
        }
    } else |_| {}

    var file_buf: [max_path_bytes]u8 = undefined;
    if (std.Io.Dir.cwd().readFile(io, "/etc/timezone", &file_buf)) |bytes| {
        const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
        if (trimmed.len > 0) return allocator.dupe(u8, trimmed);
    } else |_| {}

    return allocator.dupe(u8, "UTC");
}

fn isUtcAlias(name: []const u8) bool {
    return name.len == 0 or
        std.mem.eql(u8, name, "UTC") or
        std.mem.eql(u8, name, "Etc/UTC") or
        std.mem.eql(u8, name, "GMT") or
        std.mem.eql(u8, name, "Etc/GMT") or
        std.mem.eql(u8, name, "Z");
}

fn isSafeZoneName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '/') return false;
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) {
            return false;
        }
    }
    return true;
}

fn epochSecToDate(sec: i64) Date {
    return calendar.epochDaysToDate(@divFloor(sec, seconds_per_day));
}

pub fn todayInTimezone(
    allocator: std.mem.Allocator,
    io: std.Io,
    tz_name: []const u8,
    now_sec: i64,
) TodayResult {
    const trimmed = std.mem.trim(u8, tz_name, " \t\r\n");
    if (isUtcAlias(trimmed)) {
        return .{ .date = epochSecToDate(now_sec), .fell_back_to_utc = false };
    }
    if (!isSafeZoneName(trimmed)) {
        return .{ .date = epochSecToDate(now_sec), .fell_back_to_utc = true };
    }

    var path_buf: [max_path_bytes]u8 = undefined;
    const tz_path = std.fmt.bufPrint(&path_buf, "{s}{s}", .{ zoneinfo_dir, trimmed }) catch {
        return .{ .date = epochSecToDate(now_sec), .fell_back_to_utc = true };
    };

    const bytes = std.Io.Dir.cwd().readFileAlloc(io, tz_path, allocator, .limited(max_tz_file_bytes)) catch {
        return .{ .date = epochSecToDate(now_sec), .fell_back_to_utc = true };
    };
    defer allocator.free(bytes);

    var reader: std.Io.Reader = .fixed(bytes);
    var tz = std.Tz.parse(allocator, &reader) catch {
        return .{ .date = epochSecToDate(now_sec), .fell_back_to_utc = true };
    };
    defer tz.deinit();

    const offset_sec = tz_offset.tzOffsetAt(&tz, now_sec);
    return .{
        .date = epochSecToDate(now_sec + @as(i64, offset_sec)),
        .fell_back_to_utc = false,
    };
}
