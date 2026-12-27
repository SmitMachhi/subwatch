//! Proleptic Gregorian calendar math, ISO parsing, and date display helpers.
//!
//! Usage notes:
//! - Uses Howard Hinnant proleptic Gregorian algorithms for epoch conversion.
//! - `formatIsoDate` and `formatYearMonth` clamp formatted years to 0000..9999.
//! - `isLeapYear`, `dateToEpochDays`, `epochDaysToDate`, and `addDays` are
//!   shared within `recurrence/` and not re-exported by the public facade.

const std = @import("std");
const types = @import("types.zig");

const Date = types.Date;
const YearMonth = types.YearMonth;

pub fn isLeapYear(year: i32) bool {
    return (@mod(year, 4) == 0 and @mod(year, 100) != 0) or @mod(year, 400) == 0;
}

pub fn daysInMonth(year: i32, month: u8) u8 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeapYear(year)) 29 else 28,
        else => 0,
    };
}

pub fn dateToEpochDays(d: Date) i64 {
    var y: i64 = d.year;
    const m: i64 = d.month;
    const day: i64 = d.day;
    if (m <= 2) y -= 1;
    const era: i64 = @divFloor(y, 400);
    const yoe: i64 = y - era * 400; // [0, 399]
    const mp: i64 = m + (if (m > 2) @as(i64, -3) else @as(i64, 9)); // [0, 11]
    const doy: i64 = @divTrunc(153 * mp + 2, 5) + day - 1; // [0, 365]
    const doe: i64 = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy; // [0, 146096]
    return era * 146097 + doe - 719468;
}

pub fn epochDaysToDate(z: i64) Date {
    const z_adj: i64 = z + 719468;
    const era: i64 = @divFloor(z_adj, 146097);
    const doe: i64 = z_adj - era * 146097; // [0, 146096]
    const yoe: i64 = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36524) - @divTrunc(doe, 146096), 365);
    var y: i64 = yoe + era * 400;
    const doy: i64 = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const mp: i64 = @divTrunc(5 * doy + 2, 153);
    const day: i64 = doy - @divTrunc(153 * mp + 2, 5) + 1;
    const m: i64 = mp + (if (mp < 10) @as(i64, 3) else @as(i64, -9));
    if (m <= 2) y += 1;
    return .{
        .year = @intCast(y),
        .month = @intCast(m),
        .day = @intCast(day),
    };
}

fn parseDigits(slice: []const u8) ?i32 {
    if (slice.len == 0) return null;
    var val: i32 = 0;
    for (slice) |c| {
        if (!std.ascii.isDigit(c)) return null;
        val = val * 10 + (c - '0');
    }
    return val;
}

pub fn parseIsoDate(s: []const u8) ?Date {
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    if (trimmed.len != 10 or trimmed[4] != '-' or trimmed[7] != '-') return null;
    const year = parseDigits(trimmed[0..4]) orelse return null;
    const month_i = parseDigits(trimmed[5..7]) orelse return null;
    const day_i = parseDigits(trimmed[8..10]) orelse return null;
    if (month_i < 1 or month_i > 12) return null;
    const month: u8 = @intCast(month_i);
    if (day_i < 1 or day_i > daysInMonth(year, month)) return null;
    return .{
        .year = year,
        .month = month,
        .day = @intCast(day_i),
    };
}

pub fn parseYearMonth(s: []const u8) ?YearMonth {
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    if (trimmed.len != 7 or trimmed[4] != '-') return null;
    const year = parseDigits(trimmed[0..4]) orelse return null;
    const month_i = parseDigits(trimmed[5..7]) orelse return null;
    if (month_i < 1 or month_i > 12) return null;
    return .{
        .year = year,
        .month = @intCast(month_i),
    };
}

pub fn formatIsoDate(d: Date) [10]u8 {
    var buf: [10]u8 = undefined;
    const y: u16 = @intCast(std.math.clamp(d.year, 0, 9999));
    _ = std.fmt.bufPrint(&buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ y, d.month, d.day }) catch unreachable;
    return buf;
}

pub fn formatYearMonth(ym: YearMonth) [7]u8 {
    var buf: [7]u8 = undefined;
    const y: u16 = @intCast(std.math.clamp(ym.year, 0, 9999));
    _ = std.fmt.bufPrint(&buf, "{d:0>4}-{d:0>2}", .{ y, ym.month }) catch unreachable;
    return buf;
}

pub fn addDays(d: Date, delta: i64) Date {
    return epochDaysToDate(dateToEpochDays(d) + delta);
}

pub fn addMonths(ym: YearMonth, delta: i32) YearMonth {
    const total: i64 = @as(i64, ym.year) * 12 + @as(i64, ym.month - 1) + @as(i64, delta);
    const next_year: i32 = @intCast(@divFloor(total, 12));
    const next_month: u8 = @intCast(@mod(total, 12) + 1);
    return .{ .year = next_year, .month = next_month };
}

/// Returns 0 = Sunday, 1 = Monday, ..., 6 = Saturday.
pub fn dayOfWeek(d: Date) u8 {
    // 1970-01-01 (epoch day 0) was Thursday (4).
    return @intCast(@mod(dateToEpochDays(d) + 4, 7));
}

pub fn monthName(month: u8) []const u8 {
    const names = [_][]const u8{
        "January", "February", "March",     "April",   "May",      "June",
        "July",    "August",   "September", "October", "November", "December",
    };
    if (month < 1 or month > 12) return "";
    return names[month - 1];
}

fn shortMonthName(month: u8) []const u8 {
    const names = [_][]const u8{
        "Jan", "Feb", "Mar", "Apr", "May", "Jun",
        "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    };
    if (month < 1 or month > 12) return "";
    return names[month - 1];
}

fn weekdayName(dow: u8) []const u8 {
    const names = [_][]const u8{
        "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
    };
    if (dow > 6) return "";
    return names[dow];
}

fn shortWeekdayName(dow: u8) []const u8 {
    const names = [_][]const u8{
        "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat",
    };
    if (dow > 6) return "";
    return names[dow];
}

pub fn formatRowDate(buf: []u8, d: Date) []const u8 {
    return std.fmt.bufPrint(buf, "{s}, {s} {d}", .{
        weekdayName(dayOfWeek(d)),
        shortMonthName(d.month),
        d.day,
    }) catch buf[0..0];
}

pub fn formatShortDate(buf: []u8, d: Date) []const u8 {
    return std.fmt.bufPrint(buf, "{s} {s} {d}", .{
        shortWeekdayName(dayOfWeek(d)),
        shortMonthName(d.month),
        d.day,
    }) catch buf[0..0];
}
