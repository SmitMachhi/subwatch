//! UTC offset evaluation from parsed `std.Tz` data and POSIX TZ footers.
//!
//! Usage notes:
//! - Pure calculation with no I/O or allocation.
//! - Consults the POSIX footer only when there are no explicit transitions
//!   or when `now_sec` is at or after the last explicit transition.

const std = @import("std");
const calendar = @import("calendar.zig");
const posix_tz = @import("posix_tz.zig");

const seconds_per_day: i64 = 86_400;

fn ruleDayEpoch(year: i32, rule: posix_tz.PosixRule) i64 {
    return switch (rule) {
        .mwd => |mwd| blk: {
            const first_epoch = calendar.dateToEpochDays(.{ .year = year, .month = mwd.month, .day = 1 });
            const first_dow: i64 = @mod(first_epoch + 4, 7);
            const target_dow: i64 = mwd.dow;
            const delta_to_first: i64 = @mod(target_dow - first_dow, 7);
            var day_num: i64 = 1 + delta_to_first + @as(i64, mwd.week - 1) * 7;
            const max_day: i64 = calendar.daysInMonth(year, mwd.month);
            if (day_num > max_day) {
                day_num -= 7;
            }
            break :blk first_epoch + (day_num - 1);
        },
        .julian_no_leap => |n| blk: {
            const jan1 = calendar.dateToEpochDays(.{ .year = year, .month = 1, .day = 1 });
            const zero_based: i64 = @as(i64, n) - 1;
            const leap_adj: i64 = if (calendar.isLeapYear(year) and n >= 60) 1 else 0;
            break :blk jan1 + zero_based + leap_adj;
        },
        .zero_based => |n| calendar.dateToEpochDays(.{ .year = year, .month = 1, .day = 1 }) + n,
    };
}

fn evalPosixOffset(posix_str: []const u8, now_sec: i64) ?i32 {
    const ptz = posix_tz.parsePosixTz(posix_str) orelse return null;
    if (!ptz.has_dst or ptz.start == null or ptz.end == null) {
        return ptz.std_utc_offset;
    }
    const start_spec = ptz.start.?;
    const end_spec = ptz.end.?;
    const ref_year = calendar.epochDaysToDate(@divFloor(now_sec + ptz.std_utc_offset, seconds_per_day)).year;

    const TransitionPoint = struct { ts: i64, offset: i32 };
    var points: [6]TransitionPoint = undefined;
    var count: usize = 0;

    var y_off: i32 = -1;
    while (y_off <= 1) : (y_off += 1) {
        const y = ref_year + y_off;
        const start_ts = ruleDayEpoch(y, start_spec.rule) * seconds_per_day + start_spec.time_sec - ptz.std_utc_offset;
        const end_ts = ruleDayEpoch(y, end_spec.rule) * seconds_per_day + end_spec.time_sec - ptz.dst_utc_offset;
        points[count] = .{ .ts = start_ts, .offset = ptz.dst_utc_offset };
        count += 1;
        points[count] = .{ .ts = end_ts, .offset = ptz.std_utc_offset };
        count += 1;
    }

    // Insertion sort the 6 transition points by timestamp.
    var i: usize = 1;
    while (i < count) : (i += 1) {
        const cur = points[i];
        var j = i;
        while (j > 0 and points[j - 1].ts > cur.ts) : (j -= 1) {
            points[j] = points[j - 1];
        }
        points[j] = cur;
    }

    var offset: i32 = ptz.std_utc_offset;
    for (points[0..count]) |pt| {
        if (pt.ts <= now_sec) {
            offset = pt.offset;
        } else break;
    }
    return offset;
}

pub fn tzOffsetAt(tz: *const std.Tz, now_sec: i64) i32 {
    if (tz.transitions.len == 0) {
        if (tz.footer) |ft| {
            if (ft.len > 0) {
                if (evalPosixOffset(ft, now_sec)) |off| return off;
            }
        }
        if (tz.timetypes.len > 0) return tz.timetypes[0].offset;
        return 0;
    }

    if (now_sec < tz.transitions[0].ts) {
        if (tz.timetypes.len > 0) return tz.timetypes[0].offset;
        return 0;
    }

    const last = tz.transitions[tz.transitions.len - 1];
    if (now_sec >= last.ts) {
        if (tz.footer) |ft| {
            if (ft.len > 0) {
                if (evalPosixOffset(ft, now_sec)) |off| return off;
            }
        }
        return last.timetype.offset;
    }

    var offset: i32 = if (tz.timetypes.len > 0) tz.timetypes[0].offset else 0;
    for (tz.transitions) |tr| {
        if (tr.ts <= now_sec) {
            offset = tr.timetype.offset;
        } else break;
    }
    return offset;
}
