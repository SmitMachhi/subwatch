//! Proleptic Gregorian calendar math, subscription recurrence projection,
//! timezone/DST resolution, money formatting, account resolution, and
//! list/due report building.
//!
//! Usage notes:
//! - Pure module with zero global mutable state; only `std` is imported.
//! - Callers pass an explicit `Allocator` and `std.Io` where needed.
//! - `ListReport`, `DueReport`, `datesInMonth`, and `orderedAccounts` return
//!   owned slices whose inner string fields borrow from the input `subs` (or
//!   `default_currency`). Keep inputs alive until reports are freed via `deinit`.
//! - `Diagnostic.set` frees any previous message before formatting the new one;
//!   call `Diagnostic.deinit` when done.
//!
//! Honest limits:
//! - Calendar math assumes the proleptic Gregorian calendar for all years;
//!   `formatIsoDate` / `formatYearMonth` clamp formatted years to `0000..9999`.
//! - `todayInTimezone` reads `/usr/share/zoneinfo/<tz>` (TZif v1/v2/v3 via
//!   `std.Tz`) and evaluates the TZif POSIX footer rule for dates past the last
//!   explicit transition. Non-relative paths or `..` segments fall back to UTC.
//! - POSIX TZ footer handling supports `std`/`dst` names (plain or `<...>`),
//!   offsets `[+|-]hh[:mm[:ss]]`, and `Mm.w.d`, `Jn`, or `n` transition rules.
//! - `formatCurrency` uses a small built-in table of `en-US` narrow symbols
//!   (`$`, `€`, `£`, `¥`, `₹`, `₩`, `CHF `) and falls back to `<CODE> ` with
//!   ASCII space, always rounding to 2 decimals with comma grouping.
//! - Name sorting compares ASCII bytes case-insensitively first, then breaks
//!   ties with lowercase before uppercase to match `en-US` `localeCompare`.
//! - `datesInMonth` returns an empty slice for invalid anchors or intervals.

const std = @import("std");

const epsilon_f64: f64 = 2.220446049250313e-16;
const seconds_per_day: i64 = 86_400;
const zoneinfo_dir = "/usr/share/zoneinfo/";
const max_tz_file_bytes: usize = 256 * 1024;
const max_path_bytes: usize = 512;

pub const Diagnostic = struct {
    message: ?[]u8 = null,

    pub fn set(self: *Diagnostic, allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
        if (self.message) |old| {
            allocator.free(old);
            self.message = null;
        }
        self.message = std.fmt.allocPrint(allocator, fmt, args) catch null;
    }

    pub fn deinit(self: *Diagnostic, allocator: std.mem.Allocator) void {
        if (self.message) |msg| {
            allocator.free(msg);
            self.message = null;
        }
    }
};

pub const Cycle = enum {
    monthly,
    yearly,
    weekly,
    days,

    pub fn toString(self: Cycle) []const u8 {
        return switch (self) {
            .monthly => "monthly",
            .yearly => "yearly",
            .weekly => "weekly",
            .days => "days",
        };
    }

    pub fn parse(s: []const u8) ?Cycle {
        if (std.ascii.eqlIgnoreCase(s, "monthly")) return .monthly;
        if (std.ascii.eqlIgnoreCase(s, "yearly")) return .yearly;
        if (std.ascii.eqlIgnoreCase(s, "weekly")) return .weekly;
        if (std.ascii.eqlIgnoreCase(s, "days")) return .days;
        return null;
    }
};

pub const Date = struct {
    year: i32,
    month: u8, // 1..12
    day: u8, // 1..31

    pub fn order(a: Date, b: Date) std.math.Order {
        const y = std.math.order(a.year, b.year);
        if (y != .eq) return y;
        const m = std.math.order(a.month, b.month);
        if (m != .eq) return m;
        return std.math.order(a.day, b.day);
    }

    pub fn eql(a: Date, b: Date) bool {
        return a.year == b.year and a.month == b.month and a.day == b.day;
    }
};

pub const YearMonth = struct {
    year: i32,
    month: u8, // 1..12
};

pub const Subscription = struct {
    id: []const u8,
    name: []const u8,
    price: f64,
    currency: []const u8,
    cycle: Cycle,
    interval_days: ?u32 = null,
    next_charge: []const u8,
    icon: ?[]const u8 = null,
    color: ?[]const u8 = null,
    account: ?[]const u8 = null,
};

pub const Occurrence = struct {
    sub_index: usize,
    id: []const u8,
    name: []const u8,
    price: f64,
    currency: []const u8,
    cycle: Cycle,
    interval_days: ?u32,
    date: Date,
    account: ?[]const u8,
    icon: ?[]const u8,
    color: ?[]const u8,
    is_paid: bool,
    is_today: bool,
};

pub const AccountSubtotal = struct {
    account: ?[]const u8, // null for "No account"
    remaining_total: f64,
    total: f64,
};

pub const ListReport = struct {
    month: YearMonth,
    today: Date,
    account: ?[]const u8,
    currency: []const u8,
    remaining_total: f64,
    paid_total: f64,
    total: f64,
    subtotals: []AccountSubtotal,
    upcoming: []Occurrence,
    paid: []Occurrence,

    pub fn deinit(self: *ListReport, allocator: std.mem.Allocator) void {
        allocator.free(self.subtotals);
        allocator.free(self.upcoming);
        allocator.free(self.paid);
        self.subtotals = &.{};
        self.upcoming = &.{};
        self.paid = &.{};
    }
};

pub const DueItem = struct {
    id: []const u8,
    name: []const u8,
    price: f64,
    date: Date,
    account: ?[]const u8,
};

pub const DueReport = struct {
    date: Date,
    tomorrow: Date,
    account: ?[]const u8,
    currency: []const u8,
    today: []DueItem,
    tomorrow_items: []DueItem,

    pub fn deinit(self: *DueReport, allocator: std.mem.Allocator) void {
        allocator.free(self.today);
        allocator.free(self.tomorrow_items);
        self.today = &.{};
        self.tomorrow_items = &.{};
    }
};

pub const AccountResolution = union(enum) {
    all,
    matched: []const u8,
    ambiguous,
    unknown,
};

pub const TodayResult = struct {
    date: Date,
    fell_back_to_utc: bool,
};

// ---------------------------------------------------------------------------
// Calendar arithmetic (Howard Hinnant proleptic Gregorian algorithms)
// ---------------------------------------------------------------------------

fn isLeapYear(year: i32) bool {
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

fn dateToEpochDays(d: Date) i64 {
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

fn epochDaysToDate(z: i64) Date {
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

fn addDays(d: Date, delta: i64) Date {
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

// ---------------------------------------------------------------------------
// Formatting & rounding
// ---------------------------------------------------------------------------

pub fn formatRowDate(buf: []u8, d: Date) []const u8 {
    return std.fmt.bufPrint(buf, "{s}, {s} {d}", .{
        weekdayName(dayOfWeek(d)),
        shortMonthName(d.month),
        d.day,
    }) catch buf[0..0];
}

pub fn formatCycleLabel(buf: []u8, cycle: Cycle, interval_days: ?u32) []const u8 {
    return switch (cycle) {
        .monthly => "monthly",
        .yearly => "yearly",
        .weekly => "weekly",
        .days => blk: {
            const n = interval_days orelse break :blk "";
            if (n < 1) break :blk "";
            if (n == 1) break :blk "every day";
            break :blk std.fmt.bufPrint(buf, "every {d} days", .{n}) catch buf[0..0];
        },
    };
}

fn roundMoney(value: f64) f64 {
    const r = @round((value + epsilon_f64) * 100.0) / 100.0;
    if (r == 0.0) return 0.0;
    return r;
}

fn currencySymbol(upper: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, upper, "USD") or
        std.mem.eql(u8, upper, "CAD") or
        std.mem.eql(u8, upper, "AUD") or
        std.mem.eql(u8, upper, "NZD") or
        std.mem.eql(u8, upper, "MXN") or
        std.mem.eql(u8, upper, "HKD") or
        std.mem.eql(u8, upper, "SGD") or
        std.mem.eql(u8, upper, "TWD")) return "$";
    if (std.mem.eql(u8, upper, "EUR")) return "€";
    if (std.mem.eql(u8, upper, "GBP")) return "£";
    if (std.mem.eql(u8, upper, "JPY") or std.mem.eql(u8, upper, "CNY")) return "¥";
    if (std.mem.eql(u8, upper, "INR")) return "₹";
    if (std.mem.eql(u8, upper, "KRW")) return "₩";
    if (std.mem.eql(u8, upper, "CHF")) return "CHF ";
    return null;
}

fn writeGroupedDigits(out: *std.ArrayList(u8), allocator: std.mem.Allocator, digits: []const u8) !void {
    for (digits, 0..) |ch, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) {
            try out.append(allocator, ',');
        }
        try out.append(allocator, ch);
    }
}

pub fn formatCurrency(allocator: std.mem.Allocator, amount: f64, currency: []const u8) ![]u8 {
    var upper_buf: [16]u8 = undefined;
    const code_len = @min(currency.len, upper_buf.len);
    for (currency[0..code_len], 0..) |c, i| {
        upper_buf[i] = std.ascii.toUpper(c);
    }
    const upper = upper_buf[0..code_len];
    const known_sym = currencySymbol(upper);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (!std.math.isFinite(amount)) {
        if (known_sym) |sym| {
            try out.appendSlice(allocator, sym);
        } else if (upper.len > 0) {
            try out.appendSlice(allocator, upper);
            try out.append(allocator, ' ');
        }
        const label = if (std.math.isNan(amount)) "NaN" else if (amount < 0) "-inf" else "inf";
        try out.appendSlice(allocator, label);
        return out.toOwnedSlice(allocator);
    }

    const negative = amount < 0.0;
    const abs_rounded = @round((@abs(amount) + epsilon_f64) * 100.0);

    var int_buf: [512]u8 = undefined;
    var frac_buf: [2]u8 = .{ '0', '0' };
    var is_zero = false;
    var int_digits: []const u8 = "0";

    if (abs_rounded < 1e15) {
        const total_cents: u64 = @intFromFloat(abs_rounded);
        is_zero = (total_cents == 0);
        const int_part = total_cents / 100;
        const frac_part = total_cents % 100;
        int_digits = std.fmt.bufPrint(&int_buf, "{d}", .{int_part}) catch "0";
        frac_buf[0] = @intCast('0' + (frac_part / 10));
        frac_buf[1] = @intCast('0' + (frac_part % 10));
    } else {
        const abs_val = @abs(amount);
        const raw = std.fmt.bufPrint(&int_buf, "{d:.2}", .{abs_val}) catch "0.00";
        if (std.mem.indexOfScalar(u8, raw, '.')) |dot| {
            int_digits = raw[0..dot];
            if (raw.len >= dot + 3) {
                frac_buf[0] = raw[dot + 1];
                frac_buf[1] = raw[dot + 2];
            }
        } else {
            int_digits = raw;
        }
    }

    if (negative and !is_zero) {
        try out.append(allocator, '-');
    }
    if (known_sym) |sym| {
        try out.appendSlice(allocator, sym);
    } else if (upper.len > 0) {
        try out.appendSlice(allocator, upper);
        try out.append(allocator, ' ');
    }
    try writeGroupedDigits(&out, allocator, int_digits);
    try out.append(allocator, '.');
    try out.appendSlice(allocator, &frac_buf);
    return out.toOwnedSlice(allocator);
}

/// Formats a float as a clean JSON decimal matching JS `JSON.stringify` for
/// finite numbers (no trailing `.0` or fractional zeros, no `-0`). Uses
/// scientific notation only if `{d}` exceeds `buf.len`. Non-finite values
/// render as `"null"`. Caller must provide `buf.len >= 64`.
pub fn formatJsonNumber(buf: []u8, value: f64) []const u8 {
    std.debug.assert(buf.len >= 64);
    if (!std.math.isFinite(value)) {
        const lit = "null";
        @memcpy(buf[0..lit.len], lit);
        return buf[0..lit.len];
    }
    if (value == 0.0) {
        buf[0] = '0';
        return buf[0..1];
    }
    const raw = std.fmt.bufPrint(buf, "{d}", .{value}) catch
        std.fmt.bufPrint(buf, "{e}", .{value}) catch unreachable;
    if (std.mem.indexOfScalar(u8, raw, '.')) |_| {
        var end = raw.len;
        while (end > 0 and raw[end - 1] == '0') end -= 1;
        if (end > 0 and raw[end - 1] == '.') end -= 1;
        return raw[0..end];
    }
    return raw;
}

// ---------------------------------------------------------------------------
// Timezone resolution & TZif + POSIX footer DST evaluation
// ---------------------------------------------------------------------------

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

const PosixRule = union(enum) {
    mwd: struct { month: u8, week: u8, dow: u8 },
    julian_no_leap: u16, // 1..365
    zero_based: u16, // 0..365
};

const PosixTransitionSpec = struct {
    rule: PosixRule,
    time_sec: i64, // local time seconds from midnight (may be negative or >= 86400)
};

const PosixTz = struct {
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
        rule = .{ .mwd = .{
            .month = @intCast(m),
            .week = @intCast(w),
            .dow = @intCast(d),
        } };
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

fn parsePosixTz(s: []const u8) ?PosixTz {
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

    if (!skipPosixTzName(s, &pos)) return null;
    var dst_utc: i32 = std_utc + 3600;
    if (pos < s.len and s[pos] != ',') {
        const dst_posix = parsePosixOffset(s, &pos, 24) orelse return null;
        dst_utc = @intCast(-dst_posix);
    }

    if (pos == s.len) {
        return .{
            .std_utc_offset = std_utc,
            .has_dst = true,
            .dst_utc_offset = dst_utc,
            .start = null,
            .end = null,
        };
    }

    if (s[pos] != ',') return null;
    pos += 1;
    const start_spec = parsePosixTransitionSpec(s, &pos) orelse return null;
    if (pos >= s.len or s[pos] != ',') return null;
    pos += 1;
    const end_spec = parsePosixTransitionSpec(s, &pos) orelse return null;
    if (pos != s.len) return null;

    return .{
        .std_utc_offset = std_utc,
        .has_dst = true,
        .dst_utc_offset = dst_utc,
        .start = start_spec,
        .end = end_spec,
    };
}

fn ruleDayEpoch(year: i32, rule: PosixRule) i64 {
    return switch (rule) {
        .mwd => |mwd| blk: {
            const first_epoch = dateToEpochDays(.{ .year = year, .month = mwd.month, .day = 1 });
            const first_dow: i64 = @mod(first_epoch + 4, 7);
            const target_dow: i64 = mwd.dow;
            const delta_to_first: i64 = @mod(target_dow - first_dow, 7);
            var day_num: i64 = 1 + delta_to_first + @as(i64, mwd.week - 1) * 7;
            const max_day: i64 = daysInMonth(year, mwd.month);
            if (day_num > max_day) {
                day_num -= 7;
            }
            break :blk first_epoch + (day_num - 1);
        },
        .julian_no_leap => |n| blk: {
            const jan1 = dateToEpochDays(.{ .year = year, .month = 1, .day = 1 });
            const zero_based: i64 = @as(i64, n) - 1;
            const leap_adj: i64 = if (isLeapYear(year) and n >= 60) 1 else 0;
            break :blk jan1 + zero_based + leap_adj;
        },
        .zero_based => |n| dateToEpochDays(.{ .year = year, .month = 1, .day = 1 }) + n,
    };
}

fn evalPosixOffset(posix_str: []const u8, now_sec: i64) ?i32 {
    const ptz = parsePosixTz(posix_str) orelse return null;
    if (!ptz.has_dst or ptz.start == null or ptz.end == null) {
        return ptz.std_utc_offset;
    }
    const start_spec = ptz.start.?;
    const end_spec = ptz.end.?;
    const ref_year = epochDaysToDate(@divFloor(now_sec + ptz.std_utc_offset, seconds_per_day)).year;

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

fn tzOffsetAt(tz: *const std.Tz, now_sec: i64) i32 {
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

fn epochSecToDate(sec: i64) Date {
    return epochDaysToDate(@divFloor(sec, seconds_per_day));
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

    const offset_sec = tzOffsetAt(&tz, now_sec);
    return .{
        .date = epochSecToDate(now_sec + @as(i64, offset_sec)),
        .fell_back_to_utc = false,
    };
}

// ---------------------------------------------------------------------------
// Accounts & sorting
// ---------------------------------------------------------------------------

pub fn normalizeAccount(acct: ?[]const u8) []const u8 {
    const raw = acct orelse return "";
    return std.mem.trim(u8, raw, " \t\r\n");
}

pub fn accountLocalPart(acct: ?[]const u8) []const u8 {
    const norm = normalizeAccount(acct);
    if (norm.len == 0) return "No account";
    if (std.mem.indexOfScalar(u8, norm, '@')) |at_idx| {
        if (at_idx > 0) return norm[0..at_idx];
    }
    return norm;
}

/// ASCII case-insensitive order with lowercase-before-uppercase tie-breaking
/// (matches JS `en-US` `localeCompare` on ASCII names).
fn compareNames(a: []const u8, b: []const u8) std.math.Order {
    const n = @min(a.len, b.len);
    for (a[0..n], b[0..n]) |ca, cb| {
        const la = std.ascii.toLower(ca);
        const lb = std.ascii.toLower(cb);
        if (la != lb) return std.math.order(la, lb);
    }
    if (a.len != b.len) return std.math.order(a.len, b.len);
    for (a, b) |ca, cb| {
        if (ca != cb) {
            if (std.ascii.isLower(ca) and std.ascii.isUpper(cb)) return .lt;
            if (std.ascii.isUpper(ca) and std.ascii.isLower(cb)) return .gt;
            return std.math.order(ca, cb);
        }
    }
    return .eq;
}

fn nameLessThan(_: void, a: []const u8, b: []const u8) bool {
    return compareNames(a, b) == .lt;
}

pub fn orderedAccounts(allocator: std.mem.Allocator, subs: []const Subscription) ![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(allocator);

    for (subs) |sub| {
        const norm = normalizeAccount(sub.account);
        if (norm.len == 0) continue;
        var seen = false;
        for (list.items) |existing| {
            if (std.ascii.eqlIgnoreCase(existing, norm)) {
                seen = true;
                break;
            }
        }
        if (!seen) {
            try list.append(allocator, norm);
        }
    }

    std.mem.sort([]const u8, list.items, {}, nameLessThan);
    return list.toOwnedSlice(allocator);
}

pub fn resolveAccountQuery(query: []const u8, accounts: []const []const u8) AccountResolution {
    const q = std.mem.trim(u8, query, " \t\r\n");
    if (q.len == 0 or std.ascii.eqlIgnoreCase(q, "all")) {
        return .all;
    }

    for (accounts) |acct| {
        if (std.ascii.eqlIgnoreCase(acct, q)) {
            return .{ .matched = acct };
        }
    }

    if (std.mem.indexOfScalar(u8, q, '@') == null) {
        var match: ?[]const u8 = null;
        var count: usize = 0;
        for (accounts) |acct| {
            if (std.ascii.eqlIgnoreCase(accountLocalPart(acct), q)) {
                match = acct;
                count += 1;
            }
        }
        if (count == 1) return .{ .matched = match.? };
        if (count > 1) return .ambiguous;
    }

    return .unknown;
}

pub fn accountColorIndex(acct: ?[]const u8, accounts: []const []const u8) ?usize {
    const norm = normalizeAccount(acct);
    if (norm.len == 0) return null;
    for (accounts, 0..) |candidate, idx| {
        if (std.ascii.eqlIgnoreCase(candidate, norm)) return idx;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Recurrence projection & report builders
// ---------------------------------------------------------------------------

fn fixedIntervalDatesInMonth(
    allocator: std.mem.Allocator,
    anchor: Date,
    year: i32,
    month: u8,
    max_day: u8,
    interval_days: u32,
) ![]Date {
    const anchor_day = dateToEpochDays(anchor);
    const start_day = dateToEpochDays(.{ .year = year, .month = month, .day = 1 });
    const end_day = dateToEpochDays(.{ .year = year, .month = month, .day = max_day });
    const step: i64 = interval_days;
    const rem = @mod(start_day - anchor_day, step);
    const offset: i64 = if (rem == 0) 0 else step - rem;

    var list: std.ArrayList(Date) = .empty;
    errdefer list.deinit(allocator);

    var day_num = start_day + offset;
    while (day_num <= end_day) : (day_num += step) {
        try list.append(allocator, epochDaysToDate(day_num));
    }
    return list.toOwnedSlice(allocator);
}

fn datesInMonth(
    allocator: std.mem.Allocator,
    sub: Subscription,
    year: i32,
    month: u8,
) ![]Date {
    if (month < 1 or month > 12) return &.{};
    const anchor = parseIsoDate(sub.next_charge) orelse return &.{};
    const max_day = daysInMonth(year, month);

    return switch (sub.cycle) {
        .monthly => blk: {
            const out = try allocator.alloc(Date, 1);
            out[0] = .{
                .year = year,
                .month = month,
                .day = @min(anchor.day, max_day),
            };
            break :blk out;
        },
        .yearly => blk: {
            if (anchor.month != month) return &.{};
            const out = try allocator.alloc(Date, 1);
            out[0] = .{
                .year = year,
                .month = month,
                .day = @min(anchor.day, max_day),
            };
            break :blk out;
        },
        .weekly => fixedIntervalDatesInMonth(allocator, anchor, year, month, max_day, 7),
        .days => blk: {
            const interval = sub.interval_days orelse return &.{};
            if (interval < 1) return &.{};
            break :blk fixedIntervalDatesInMonth(allocator, anchor, year, month, max_day, interval);
        },
    };
}

fn occurrenceLessThan(_: void, a: Occurrence, b: Occurrence) bool {
    const d_ord = a.date.order(b.date);
    if (d_ord != .eq) return d_ord == .lt;
    return compareNames(a.name, b.name) == .lt;
}

fn dueItemLessThan(_: void, a: DueItem, b: DueItem) bool {
    return compareNames(a.name, b.name) == .lt;
}

fn primaryCurrency(subs: []const Subscription, filter: ?[]const u8, default_currency: []const u8) []const u8 {
    if (filter) |f| {
        for (subs) |sub| {
            if (std.ascii.eqlIgnoreCase(normalizeAccount(sub.account), f) and sub.currency.len > 0) {
                return sub.currency;
            }
        }
    }
    if (subs.len > 0 and subs[0].currency.len > 0) return subs[0].currency;
    return default_currency;
}

pub fn buildListReport(
    allocator: std.mem.Allocator,
    subs: []const Subscription,
    ym: YearMonth,
    today: Date,
    account_filter: ?[]const u8,
    default_currency: []const u8,
) !ListReport {
    const accounts = try orderedAccounts(allocator, subs);
    defer allocator.free(accounts);

    const filter_norm = normalizeAccount(account_filter);
    var resolved_account: ?[]const u8 = null;
    if (filter_norm.len > 0) {
        resolved_account = filter_norm;
        for (accounts) |acct| {
            if (std.ascii.eqlIgnoreCase(acct, filter_norm)) {
                resolved_account = acct;
                break;
            }
        }
    }

    const currency = primaryCurrency(subs, resolved_account, default_currency);

    var upcoming_list: std.ArrayList(Occurrence) = .empty;
    errdefer upcoming_list.deinit(allocator);
    var paid_list: std.ArrayList(Occurrence) = .empty;
    errdefer paid_list.deinit(allocator);

    var has_unassigned = false;
    var paid_raw: f64 = 0.0;
    var remaining_raw: f64 = 0.0;

    for (subs, 0..) |sub, idx| {
        const acct_norm = normalizeAccount(sub.account);
        if (acct_norm.len == 0) has_unassigned = true;
        if (resolved_account) |rf| {
            if (!std.ascii.eqlIgnoreCase(acct_norm, rf)) continue;
        }
        const occ_acct: ?[]const u8 = if (acct_norm.len == 0) null else acct_norm;
        const dates = try datesInMonth(allocator, sub, ym.year, ym.month);
        defer allocator.free(dates);

        for (dates) |d| {
            const is_paid = d.order(today) == .lt;
            const occ: Occurrence = .{
                .sub_index = idx,
                .id = sub.id,
                .name = sub.name,
                .price = sub.price,
                .currency = sub.currency,
                .cycle = sub.cycle,
                .interval_days = sub.interval_days,
                .date = d,
                .account = occ_acct,
                .icon = sub.icon,
                .color = sub.color,
                .is_paid = is_paid,
                .is_today = d.eql(today),
            };
            if (is_paid) {
                paid_raw += sub.price;
                try paid_list.append(allocator, occ);
            } else {
                remaining_raw += sub.price;
                try upcoming_list.append(allocator, occ);
            }
        }
    }

    std.mem.sort(Occurrence, upcoming_list.items, {}, occurrenceLessThan);
    std.mem.sort(Occurrence, paid_list.items, {}, occurrenceLessThan);

    var subtotals_list: std.ArrayList(AccountSubtotal) = .empty;
    errdefer subtotals_list.deinit(allocator);

    if (resolved_account == null) {
        for (accounts) |acct| {
            var p_raw: f64 = 0.0;
            var r_raw: f64 = 0.0;
            for (paid_list.items) |occ| {
                if (occ.account) |oa| {
                    if (std.ascii.eqlIgnoreCase(oa, acct)) p_raw += occ.price;
                }
            }
            for (upcoming_list.items) |occ| {
                if (occ.account) |oa| {
                    if (std.ascii.eqlIgnoreCase(oa, acct)) r_raw += occ.price;
                }
            }
            const p = roundMoney(p_raw);
            const r = roundMoney(r_raw);
            try subtotals_list.append(allocator, .{
                .account = acct,
                .remaining_total = r,
                .total = roundMoney(p + r),
            });
        }
        if (has_unassigned) {
            var p_raw: f64 = 0.0;
            var r_raw: f64 = 0.0;
            for (paid_list.items) |occ| {
                if (occ.account == null) p_raw += occ.price;
            }
            for (upcoming_list.items) |occ| {
                if (occ.account == null) r_raw += occ.price;
            }
            const p = roundMoney(p_raw);
            const r = roundMoney(r_raw);
            try subtotals_list.append(allocator, .{
                .account = null,
                .remaining_total = r,
                .total = roundMoney(p + r),
            });
        }
    }

    const paid_total = roundMoney(paid_raw);
    const remaining_total = roundMoney(remaining_raw);

    const subtotals = try subtotals_list.toOwnedSlice(allocator);
    errdefer allocator.free(subtotals);
    const upcoming = try upcoming_list.toOwnedSlice(allocator);
    errdefer allocator.free(upcoming);
    const paid = try paid_list.toOwnedSlice(allocator);

    return .{
        .month = ym,
        .today = today,
        .account = resolved_account,
        .currency = currency,
        .remaining_total = remaining_total,
        .paid_total = paid_total,
        .total = roundMoney(paid_total + remaining_total),
        .subtotals = subtotals,
        .upcoming = upcoming,
        .paid = paid,
    };
}

pub fn buildDueReport(
    allocator: std.mem.Allocator,
    subs: []const Subscription,
    target_date: Date,
    account_filter: ?[]const u8,
    default_currency: []const u8,
) !DueReport {
    const accounts = try orderedAccounts(allocator, subs);
    defer allocator.free(accounts);

    const filter_norm = normalizeAccount(account_filter);
    var resolved_account: ?[]const u8 = null;
    if (filter_norm.len > 0) {
        resolved_account = filter_norm;
        for (accounts) |acct| {
            if (std.ascii.eqlIgnoreCase(acct, filter_norm)) {
                resolved_account = acct;
                break;
            }
        }
    }

    const tomorrow = addDays(target_date, 1);
    const same_month = (tomorrow.year == target_date.year and tomorrow.month == target_date.month);
    const currency = primaryCurrency(subs, resolved_account, default_currency);

    var today_list: std.ArrayList(DueItem) = .empty;
    errdefer today_list.deinit(allocator);
    var tomorrow_list: std.ArrayList(DueItem) = .empty;
    errdefer tomorrow_list.deinit(allocator);

    for (subs) |sub| {
        const acct_norm = normalizeAccount(sub.account);
        if (resolved_account) |rf| {
            if (!std.ascii.eqlIgnoreCase(acct_norm, rf)) continue;
        }
        const item_acct: ?[]const u8 = if (acct_norm.len == 0) null else acct_norm;

        const target_dates = try datesInMonth(allocator, sub, target_date.year, target_date.month);
        defer allocator.free(target_dates);

        for (target_dates) |d| {
            if (d.eql(target_date)) {
                try today_list.append(allocator, .{
                    .id = sub.id,
                    .name = sub.name,
                    .price = sub.price,
                    .date = d,
                    .account = item_acct,
                });
            } else if (same_month and d.eql(tomorrow)) {
                try tomorrow_list.append(allocator, .{
                    .id = sub.id,
                    .name = sub.name,
                    .price = sub.price,
                    .date = d,
                    .account = item_acct,
                });
            }
        }

        if (!same_month) {
            const next_dates = try datesInMonth(allocator, sub, tomorrow.year, tomorrow.month);
            defer allocator.free(next_dates);
            for (next_dates) |d| {
                if (d.eql(tomorrow)) {
                    try tomorrow_list.append(allocator, .{
                        .id = sub.id,
                        .name = sub.name,
                        .price = sub.price,
                        .date = d,
                        .account = item_acct,
                    });
                }
            }
        }
    }

    std.mem.sort(DueItem, today_list.items, {}, dueItemLessThan);
    std.mem.sort(DueItem, tomorrow_list.items, {}, dueItemLessThan);

    const today_items = try today_list.toOwnedSlice(allocator);
    errdefer allocator.free(today_items);
    const tomorrow_items = try tomorrow_list.toOwnedSlice(allocator);

    return .{
        .date = target_date,
        .tomorrow = tomorrow,
        .account = resolved_account,
        .currency = currency,
        .today = today_items,
        .tomorrow_items = tomorrow_items,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "Diagnostic set replace and deinit" {
    const a = std.testing.allocator;
    var diag: Diagnostic = .{};
    defer diag.deinit(a);
    try std.testing.expect(diag.message == null);
    diag.set(a, "first {d}", .{1});
    try std.testing.expectEqualStrings("first 1", diag.message.?);
    diag.set(a, "second {s}", .{"err"});
    try std.testing.expectEqualStrings("second err", diag.message.?);
}

test "Cycle parse and toString" {
    try std.testing.expectEqual(Cycle.monthly, Cycle.parse("monthly").?);
    try std.testing.expectEqual(Cycle.yearly, Cycle.parse("YEARLY").?);
    try std.testing.expectEqual(Cycle.weekly, Cycle.parse("WeEkLy").?);
    try std.testing.expectEqual(Cycle.days, Cycle.parse("DAYS").?);
    try std.testing.expect(Cycle.parse("quarterly") == null);
    try std.testing.expect(Cycle.parse(" monthly ") == null);
    try std.testing.expectEqualStrings("monthly", Cycle.monthly.toString());
    try std.testing.expectEqualStrings("days", Cycle.days.toString());
}

test "leap years and daysInMonth" {
    try std.testing.expect(isLeapYear(2000));
    try std.testing.expect(isLeapYear(2024));
    try std.testing.expect(isLeapYear(2028));
    try std.testing.expect(!isLeapYear(1900));
    try std.testing.expect(!isLeapYear(2025));
    try std.testing.expect(!isLeapYear(2100));

    try std.testing.expectEqual(@as(u8, 29), daysInMonth(2024, 2));
    try std.testing.expectEqual(@as(u8, 28), daysInMonth(2025, 2));
    try std.testing.expectEqual(@as(u8, 30), daysInMonth(2025, 4));
    try std.testing.expectEqual(@as(u8, 31), daysInMonth(2025, 1));
    try std.testing.expectEqual(@as(u8, 0), daysInMonth(2025, 0));
    try std.testing.expectEqual(@as(u8, 0), daysInMonth(2025, 13));
}

test "epochDays round-trip and weekday" {
    try std.testing.expectEqual(@as(i64, 0), dateToEpochDays(.{ .year = 1970, .month = 1, .day = 1 }));
    try std.testing.expectEqual(@as(u8, 4), dayOfWeek(.{ .year = 1970, .month = 1, .day = 1 })); // Thursday
    try std.testing.expectEqual(@as(i64, -1), dateToEpochDays(.{ .year = 1969, .month = 12, .day = 31 }));
    try std.testing.expectEqual(@as(u8, 3), dayOfWeek(.{ .year = 1969, .month = 12, .day = 31 })); // Wednesday
    try std.testing.expectEqual(@as(u8, 1), dayOfWeek(.{ .year = 2024, .month = 2, .day = 19 })); // Monday
    try std.testing.expectEqual(@as(u8, 0), dayOfWeek(.{ .year = 2026, .month = 12, .day = 27 })); // Sunday

    // Round-trip every day from 1900-01-01 through 2100-12-31.
    const start = dateToEpochDays(.{ .year = 1900, .month = 1, .day = 1 });
    const end = dateToEpochDays(.{ .year = 2100, .month = 12, .day = 31 });
    var z = start;
    while (z <= end) : (z += 1) {
        const d = epochDaysToDate(z);
        try std.testing.expectEqual(z, dateToEpochDays(d));
    }
}

test "parse/format ISO date, YearMonth, addDays, addMonths" {
    const d = parseIsoDate("2024-02-29").?;
    try std.testing.expect(d.eql(.{ .year = 2024, .month = 2, .day = 29 }));
    try std.testing.expect(parseIsoDate(" 2025-03-15 ").?.eql(.{ .year = 2025, .month = 3, .day = 15 }));
    try std.testing.expect(parseIsoDate("2025-02-29") == null);
    try std.testing.expect(parseIsoDate("2025-13-01") == null);
    try std.testing.expect(parseIsoDate("2025-04-31") == null);
    try std.testing.expect(parseIsoDate("2025-1-01") == null);

    try std.testing.expectEqualStrings("2024-02-29", &formatIsoDate(d));
    try std.testing.expectEqualStrings("0005-03-09", &formatIsoDate(.{ .year = 5, .month = 3, .day = 9 }));

    const ym = parseYearMonth("2026-12").?;
    try std.testing.expectEqual(@as(i32, 2026), ym.year);
    try std.testing.expectEqual(@as(u8, 12), ym.month);
    try std.testing.expect(parseYearMonth("2026-00") == null);
    try std.testing.expect(parseYearMonth("2026-13") == null);
    try std.testing.expectEqualStrings("2026-12", &formatYearMonth(ym));

    try std.testing.expect(addDays(.{ .year = 2024, .month = 2, .day = 28 }, 1).eql(.{ .year = 2024, .month = 2, .day = 29 }));
    try std.testing.expect(addDays(.{ .year = 2025, .month = 1, .day = 1 }, -1).eql(.{ .year = 2024, .month = 12, .day = 31 }));

    const next_ym = addMonths(.{ .year = 2026, .month = 12 }, 1);
    try std.testing.expectEqual(@as(i32, 2027), next_ym.year);
    try std.testing.expectEqual(@as(u8, 1), next_ym.month);
    const prev_ym = addMonths(.{ .year = 2026, .month = 1 }, -13);
    try std.testing.expectEqual(@as(i32, 2024), prev_ym.year);
    try std.testing.expectEqual(@as(u8, 12), prev_ym.month);
}

test "formatRowDate and formatCycleLabel" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Monday, Feb 15", formatRowDate(&buf, .{ .year = 2027, .month = 2, .day = 15 }));
    try std.testing.expectEqualStrings("Sunday, Dec 27", formatRowDate(&buf, .{ .year = 2026, .month = 12, .day = 27 }));

    try std.testing.expectEqualStrings("monthly", formatCycleLabel(&buf, .monthly, null));
    try std.testing.expectEqualStrings("yearly", formatCycleLabel(&buf, .yearly, null));
    try std.testing.expectEqualStrings("weekly", formatCycleLabel(&buf, .weekly, null));
    try std.testing.expectEqualStrings("every day", formatCycleLabel(&buf, .days, 1));
    try std.testing.expectEqualStrings("every 90 days", formatCycleLabel(&buf, .days, 90));
    try std.testing.expectEqualStrings("", formatCycleLabel(&buf, .days, null));
    try std.testing.expectEqualStrings("", formatCycleLabel(&buf, .days, 0));
}

test "monthly end-of-month clamping (29, 30, 31)" {
    const a = std.testing.allocator;
    const sub31: Subscription = .{
        .id = "s31",
        .name = "Plan 31",
        .price = 10.0,
        .currency = "USD",
        .cycle = .monthly,
        .next_charge = "2027-01-31",
    };

    const feb27 = try datesInMonth(a, sub31, 2027, 2);
    defer a.free(feb27);
    try std.testing.expectEqual(@as(usize, 1), feb27.len);
    try std.testing.expect(feb27[0].eql(.{ .year = 2027, .month = 2, .day = 28 }));

    const feb28 = try datesInMonth(a, sub31, 2028, 2);
    defer a.free(feb28);
    try std.testing.expect(feb28[0].eql(.{ .year = 2028, .month = 2, .day = 29 }));

    const apr27 = try datesInMonth(a, sub31, 2027, 4);
    defer a.free(apr27);
    try std.testing.expect(apr27[0].eql(.{ .year = 2027, .month = 4, .day = 30 }));

    // Must not drift back in March.
    const mar27 = try datesInMonth(a, sub31, 2027, 3);
    defer a.free(mar27);
    try std.testing.expect(mar27[0].eql(.{ .year = 2027, .month = 3, .day = 31 }));

    const sub30: Subscription = .{
        .id = "s30",
        .name = "Plan 30",
        .price = 10.0,
        .currency = "USD",
        .cycle = .monthly,
        .next_charge = "2027-04-30",
    };
    const sub30_feb = try datesInMonth(a, sub30, 2027, 2);
    defer a.free(sub30_feb);
    try std.testing.expect(sub30_feb[0].eql(.{ .year = 2027, .month = 2, .day = 28 }));
    const sub30_feb_leap = try datesInMonth(a, sub30, 2028, 2);
    defer a.free(sub30_feb_leap);
    try std.testing.expect(sub30_feb_leap[0].eql(.{ .year = 2028, .month = 2, .day = 29 }));

    const sub29: Subscription = .{
        .id = "s29",
        .name = "Plan 29",
        .price = 10.0,
        .currency = "USD",
        .cycle = .monthly,
        .next_charge = "2024-02-29",
    };
    const sub29_feb25 = try datesInMonth(a, sub29, 2025, 2);
    defer a.free(sub29_feb25);
    try std.testing.expect(sub29_feb25[0].eql(.{ .year = 2025, .month = 2, .day = 28 }));
    const sub29_mar25 = try datesInMonth(a, sub29, 2025, 3);
    defer a.free(sub29_mar25);
    try std.testing.expect(sub29_mar25[0].eql(.{ .year = 2025, .month = 3, .day = 29 }));
}

test "yearly Feb 29 clamping and other months empty" {
    const a = std.testing.allocator;
    const sub: Subscription = .{
        .id = "yr",
        .name = "Annual",
        .price = 100.0,
        .currency = "USD",
        .cycle = .yearly,
        .next_charge = "2024-02-29",
    };

    const jan = try datesInMonth(a, sub, 2025, 1);
    defer a.free(jan);
    try std.testing.expectEqual(@as(usize, 0), jan.len);

    const feb25 = try datesInMonth(a, sub, 2025, 2);
    defer a.free(feb25);
    try std.testing.expectEqual(@as(usize, 1), feb25.len);
    try std.testing.expect(feb25[0].eql(.{ .year = 2025, .month = 2, .day = 28 }));

    const feb28 = try datesInMonth(a, sub, 2028, 2);
    defer a.free(feb28);
    try std.testing.expectEqual(@as(usize, 1), feb28.len);
    try std.testing.expect(feb28[0].eql(.{ .year = 2028, .month = 2, .day = 29 }));

    // Backward before anchor.
    const feb20 = try datesInMonth(a, sub, 2020, 2);
    defer a.free(feb20);
    try std.testing.expect(feb20[0].eql(.{ .year = 2020, .month = 2, .day = 29 }));
    const feb21 = try datesInMonth(a, sub, 2021, 2);
    defer a.free(feb21);
    try std.testing.expect(feb21[0].eql(.{ .year = 2021, .month = 2, .day = 28 }));
}

test "weekly forward and backward" {
    const a = std.testing.allocator;
    const sub: Subscription = .{
        .id = "wk",
        .name = "Weekly",
        .price = 5.0,
        .currency = "USD",
        .cycle = .weekly,
        .next_charge = "2027-03-10",
    };

    const mar = try datesInMonth(a, sub, 2027, 3);
    defer a.free(mar);
    try std.testing.expectEqual(@as(usize, 5), mar.len);
    try std.testing.expectEqual(@as(u8, 3), mar[0].day);
    try std.testing.expectEqual(@as(u8, 10), mar[1].day);
    try std.testing.expectEqual(@as(u8, 17), mar[2].day);
    try std.testing.expectEqual(@as(u8, 24), mar[3].day);
    try std.testing.expectEqual(@as(u8, 31), mar[4].day);

    // Backward into February 2027 (28 days): 3 - 7 = Feb 24, 17, 10, 3.
    const feb = try datesInMonth(a, sub, 2027, 2);
    defer a.free(feb);
    try std.testing.expectEqual(@as(usize, 4), feb.len);
    try std.testing.expectEqual(@as(u8, 3), feb[0].day);
    try std.testing.expectEqual(@as(u8, 10), feb[1].day);
    try std.testing.expectEqual(@as(u8, 17), feb[2].day);
    try std.testing.expectEqual(@as(u8, 24), feb[3].day);

    // Forward into April 2027: Mar 31 + 7 = Apr 7, 14, 21, 28.
    const apr = try datesInMonth(a, sub, 2027, 4);
    defer a.free(apr);
    try std.testing.expectEqual(@as(usize, 4), apr.len);
    try std.testing.expectEqual(@as(u8, 7), apr[0].day);
    try std.testing.expectEqual(@as(u8, 28), apr[3].day);
}

test "days intervals (1, 7, 90, 365) forward and backward and invalid inputs" {
    const a = std.testing.allocator;

    const daily: Subscription = .{ .id = "d1", .name = "Daily", .price = 1.0, .currency = "USD", .cycle = .days, .interval_days = 1, .next_charge = "2027-02-15" };
    const daily_feb = try datesInMonth(a, daily, 2027, 2);
    defer a.free(daily_feb);
    try std.testing.expectEqual(@as(usize, 28), daily_feb.len);
    try std.testing.expectEqual(@as(u8, 1), daily_feb[0].day);
    try std.testing.expectEqual(@as(u8, 28), daily_feb[27].day);

    const d7: Subscription = .{ .id = "d7", .name = "Every 7", .price = 1.0, .currency = "USD", .cycle = .days, .interval_days = 7, .next_charge = "2027-03-10" };
    const d7_feb = try datesInMonth(a, d7, 2027, 2);
    defer a.free(d7_feb);
    try std.testing.expectEqual(@as(usize, 4), d7_feb.len);
    try std.testing.expectEqual(@as(u8, 3), d7_feb[0].day);
    try std.testing.expectEqual(@as(u8, 24), d7_feb[3].day);

    const d90: Subscription = .{ .id = "d90", .name = "Every 90", .price = 30.0, .currency = "USD", .cycle = .days, .interval_days = 90, .next_charge = "2027-04-01" };
    // Backward 90 days from 2027-04-01 is 2027-01-01 (31+28+31 = 90).
    const d90_jan = try datesInMonth(a, d90, 2027, 1);
    defer a.free(d90_jan);
    try std.testing.expectEqual(@as(usize, 1), d90_jan.len);
    try std.testing.expect(d90_jan[0].eql(.{ .year = 2027, .month = 1, .day = 1 }));
    // Forward 90 days from 2027-04-01 is 2027-06-30 (30+31+29 = 90).
    const d90_jun = try datesInMonth(a, d90, 2027, 6);
    defer a.free(d90_jun);
    try std.testing.expectEqual(@as(usize, 1), d90_jun.len);
    try std.testing.expect(d90_jun[0].eql(.{ .year = 2027, .month = 6, .day = 30 }));

    const d365: Subscription = .{ .id = "d365", .name = "Every 365", .price = 99.0, .currency = "USD", .cycle = .days, .interval_days = 365, .next_charge = "2025-03-01" };
    // Backward 365 days across leap day 2024-02-29 lands on 2024-03-01 (365 days, since Feb 29 already passed).
    const d365_2024 = try datesInMonth(a, d365, 2024, 3);
    defer a.free(d365_2024);
    try std.testing.expect(d365_2024[0].eql(.{ .year = 2024, .month = 3, .day = 1 }));
    // Backward another 365 days from 2024-03-01 crosses leap day 2024-02-29 -> 2023-03-02.
    const d365_2023 = try datesInMonth(a, d365, 2023, 3);
    defer a.free(d365_2023);
    try std.testing.expect(d365_2023[0].eql(.{ .year = 2023, .month = 3, .day = 2 }));

    // Invalid anchors / missing or zero interval / invalid month return empty without panicking.
    const bad_anchor: Subscription = .{ .id = "b1", .name = "Bad", .price = 1.0, .currency = "USD", .cycle = .monthly, .next_charge = "not-a-date" };
    try std.testing.expectEqual(@as(usize, 0), (try datesInMonth(a, bad_anchor, 2027, 1)).len);
    const bad_interval: Subscription = .{ .id = "b2", .name = "Bad", .price = 1.0, .currency = "USD", .cycle = .days, .interval_days = 0, .next_charge = "2027-01-01" };
    try std.testing.expectEqual(@as(usize, 0), (try datesInMonth(a, bad_interval, 2027, 1)).len);
    const null_interval: Subscription = .{ .id = "b3", .name = "Bad", .price = 1.0, .currency = "USD", .cycle = .days, .interval_days = null, .next_charge = "2027-01-01" };
    try std.testing.expectEqual(@as(usize, 0), (try datesInMonth(a, null_interval, 2027, 1)).len);
    try std.testing.expectEqual(@as(usize, 0), (try datesInMonth(a, daily, 2027, 13)).len);
}

test "currency rounding and formatting" {
    const a = std.testing.allocator;
    try std.testing.expectEqual(@as(f64, 0.0), roundMoney(-0.0));
    try std.testing.expect(!std.math.signbit(roundMoney(-0.0)));
    try std.testing.expectEqual(@as(f64, 1.01), roundMoney(1.005));
    try std.testing.expectEqual(@as(f64, 12.35), roundMoney(12.345));
    try std.testing.expectEqual(@as(f64, 0.3), roundMoney(0.1 + 0.2));

    const cases = [_]struct { val: f64, code: []const u8, want: []const u8 }{
        .{ .val = 1234.56, .code = "USD", .want = "$1,234.56" },
        .{ .val = 129.95, .code = "CAD", .want = "$129.95" },
        .{ .val = 10.0, .code = "AUD", .want = "$10.00" },
        .{ .val = 12.5, .code = "EUR", .want = "€12.50" },
        .{ .val = 999.99, .code = "GBP", .want = "£999.99" },
        .{ .val = 5000.0, .code = "JPY", .want = "¥5,000.00" },
        .{ .val = 100.0, .code = "CNY", .want = "¥100.00" },
        .{ .val = 2500.25, .code = "INR", .want = "₹2,500.25" },
        .{ .val = 12000.0, .code = "KRW", .want = "₩12,000.00" },
        .{ .val = 42.1, .code = "CHF", .want = "CHF 42.10" },
        .{ .val = 1234567.89, .code = "XYZ", .want = "XYZ 1,234,567.89" },
        .{ .val = -1234.56, .code = "USD", .want = "-$1,234.56" },
        .{ .val = -0.0, .code = "USD", .want = "$0.00" },
    };
    for (cases) |tc| {
        const got = try formatCurrency(a, tc.val, tc.code);
        defer a.free(got);
        try std.testing.expectEqualStrings(tc.want, got);
    }
}

test "formatJsonNumber" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("0", formatJsonNumber(&buf, 0.0));
    try std.testing.expectEqualStrings("0", formatJsonNumber(&buf, -0.0));
    try std.testing.expectEqualStrings("39", formatJsonNumber(&buf, 39.0));
    try std.testing.expectEqualStrings("42.5", formatJsonNumber(&buf, 42.50));
    try std.testing.expectEqualStrings("129.95", formatJsonNumber(&buf, 129.95));
    try std.testing.expectEqualStrings("-12.5", formatJsonNumber(&buf, -12.50));
    try std.testing.expectEqualStrings("0.0000001", formatJsonNumber(&buf, 1e-7));
    try std.testing.expectEqualStrings("null", formatJsonNumber(&buf, std.math.nan(f64)));
    try std.testing.expectEqualStrings("null", formatJsonNumber(&buf, std.math.inf(f64)));
}

test "timezone resolution precedence and POSIX DST evaluation" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    const from_cfg = try resolveTimezone(a, io, "  Europe/Berlin  ", "Asia/Tokyo");
    defer a.free(from_cfg);
    try std.testing.expectEqualStrings("Europe/Berlin", from_cfg);

    const from_env = try resolveTimezone(a, io, null, ":America/New_York");
    defer a.free(from_env);
    try std.testing.expectEqualStrings("America/New_York", from_env);

    const from_empty_env = try resolveTimezone(a, io, "  ", ":");
    defer a.free(from_empty_env);
    try std.testing.expect(from_empty_env.len > 0);

    // UTC alias does not mark fell_back_to_utc.
    const utc_res = todayInTimezone(a, io, "UTC", 1736942400); // 2025-01-15 12:00 UTC
    try std.testing.expect(!utc_res.fell_back_to_utc);
    try std.testing.expect(utc_res.date.eql(.{ .year = 2025, .month = 1, .day = 15 }));

    // Unknown zone falls back to UTC with flag set.
    const bad_res = todayInTimezone(a, io, "NoSuch/Zone", 1736942400);
    try std.testing.expect(bad_res.fell_back_to_utc);
    try std.testing.expect(bad_res.date.eql(.{ .year = 2025, .month = 1, .day = 15 }));

    // Path traversal rejected safely.
    const trav_res = todayInTimezone(a, io, "../etc/passwd", 1736942400);
    try std.testing.expect(trav_res.fell_back_to_utc);

    // Real zoneinfo check for America/New_York (winter EST UTC-5 vs summer EDT UTC-4).
    // 2025-01-15 04:00:00 UTC => 2025-01-14 23:00 EST (date rolls back!).
    const ny_winter = todayInTimezone(a, io, "America/New_York", 1736913600);
    try std.testing.expect(!ny_winter.fell_back_to_utc);
    try std.testing.expect(ny_winter.date.eql(.{ .year = 2025, .month = 1, .day = 14 }));

    // 2025-07-15 04:00:00 UTC => 2025-07-15 00:00 EDT (same date!).
    const ny_summer = todayInTimezone(a, io, "America/New_York", 1752552000);
    try std.testing.expect(!ny_summer.fell_back_to_utc);
    try std.testing.expect(ny_summer.date.eql(.{ .year = 2025, .month = 7, .day = 15 }));

    // Direct POSIX footer rule checks (including far-future years beyond explicit TZif transitions).
    // 2040-01-15 04:00:00 UTC in EST5EDT => 2040-01-14 23:00 EST (-18000).
    const ny_2040_winter = dateToEpochDays(.{ .year = 2040, .month = 1, .day = 15 }) * seconds_per_day + 4 * 3600;
    try std.testing.expectEqual(@as(?i32, -18000), evalPosixOffset("EST5EDT,M3.2.0,M11.1.0", ny_2040_winter));
    // 2040-07-15 04:00:00 UTC in EST5EDT => 2040-07-15 00:00 EDT (-14400).
    const ny_2040_summer = dateToEpochDays(.{ .year = 2040, .month = 7, .day = 15 }) * seconds_per_day + 4 * 3600;
    try std.testing.expectEqual(@as(?i32, -14400), evalPosixOffset("EST5EDT,M3.2.0,M11.1.0", ny_2040_summer));
    // Exact spring-forward boundary 2040-03-11 06:59:59 UTC (EST) vs 07:00:00 UTC (EDT).
    const spring_utc = dateToEpochDays(.{ .year = 2040, .month = 3, .day = 11 }) * seconds_per_day + 7 * 3600;
    try std.testing.expectEqual(@as(?i32, -18000), evalPosixOffset("EST5EDT,M3.2.0,M11.1.0", spring_utc - 1));
    try std.testing.expectEqual(@as(?i32, -14400), evalPosixOffset("EST5EDT,M3.2.0,M11.1.0", spring_utc));

    // Europe CET/CEST rule with /3 end time.
    const cet_winter = dateToEpochDays(.{ .year = 2040, .month = 1, .day = 15 }) * seconds_per_day;
    const cet_summer = dateToEpochDays(.{ .year = 2040, .month = 7, .day = 15 }) * seconds_per_day;
    try std.testing.expectEqual(@as(?i32, 3600), evalPosixOffset("CET-1CEST,M3.5.0,M10.5.0/3", cet_winter));
    try std.testing.expectEqual(@as(?i32, 7200), evalPosixOffset("CET-1CEST,M3.5.0,M10.5.0/3", cet_summer));
    // Fixed offset and angle-bracketed zone name.
    try std.testing.expectEqual(@as(?i32, 0), evalPosixOffset("UTC0", cet_winter));
    try std.testing.expectEqual(@as(?i32, 10800), evalPosixOffset("<+03>-3", cet_winter));
    // Southern hemisphere (Sydney: AEST-10AEDT,M10.1.0,M4.1.0/3).
    try std.testing.expectEqual(@as(?i32, 39600), evalPosixOffset("AEST-10AEDT,M10.1.0,M4.1.0/3", cet_winter));
    try std.testing.expectEqual(@as(?i32, 36000), evalPosixOffset("AEST-10AEDT,M10.1.0,M4.1.0/3", cet_summer));
    // Far-future year through real zoneinfo file (uses footer!).
    const ny_2040_res = todayInTimezone(a, io, "America/New_York", ny_2040_winter);
    try std.testing.expect(!ny_2040_res.fell_back_to_utc);
    try std.testing.expect(ny_2040_res.date.eql(.{ .year = 2040, .month = 1, .day = 14 }));
    const ny_2040_sum_res = todayInTimezone(a, io, "America/New_York", ny_2040_summer);
    try std.testing.expect(!ny_2040_sum_res.fell_back_to_utc);
    try std.testing.expect(ny_2040_sum_res.date.eql(.{ .year = 2040, .month = 7, .day = 15 }));
}

test "account ordering, resolution, and color index" {
    const a = std.testing.allocator;
    const subs = [_]Subscription{
        .{ .id = "1", .name = "A", .price = 10, .currency = "USD", .cycle = .monthly, .next_charge = "2026-12-01", .account = "Bob@example.com" },
        .{ .id = "2", .name = "B", .price = 10, .currency = "USD", .cycle = .monthly, .next_charge = "2026-12-01", .account = "bob@EXAMPLE.com" },
        .{ .id = "3", .name = "C", .price = 10, .currency = "USD", .cycle = .monthly, .next_charge = "2026-12-01", .account = "alice@one.test" },
        .{ .id = "4", .name = "D", .price = 10, .currency = "USD", .cycle = .monthly, .next_charge = "2026-12-01", .account = "alice@two.test" },
        .{ .id = "5", .name = "E", .price = 10, .currency = "USD", .cycle = .monthly, .next_charge = "2026-12-01", .account = "   " },
    };

    const accts = try orderedAccounts(a, &subs);
    defer a.free(accts);
    try std.testing.expectEqual(@as(usize, 3), accts.len);
    try std.testing.expectEqualStrings("alice@one.test", accts[0]);
    try std.testing.expectEqualStrings("alice@two.test", accts[1]);
    try std.testing.expectEqualStrings("Bob@example.com", accts[2]); // preserves first-seen casing

    try std.testing.expect(resolveAccountQuery("ALL", accts) == .all);
    try std.testing.expect(resolveAccountQuery("", accts) == .all);
    try std.testing.expectEqualStrings("Bob@example.com", resolveAccountQuery("bob@example.com", accts).matched);
    try std.testing.expectEqualStrings("Bob@example.com", resolveAccountQuery("BOB", accts).matched);
    try std.testing.expect(resolveAccountQuery("alice", accts) == .ambiguous);
    try std.testing.expectEqualStrings("alice@two.test", resolveAccountQuery("alice@two.test", accts).matched);
    try std.testing.expect(resolveAccountQuery("carol", accts) == .unknown);
    try std.testing.expect(resolveAccountQuery("bob@other.test", accts) == .unknown);

    try std.testing.expectEqual(@as(?usize, 2), accountColorIndex("bob@example.com", accts));
    try std.testing.expect(accountColorIndex(null, accts) == null);
    try std.testing.expect(accountColorIndex("   ", accts) == null);
    try std.testing.expect(accountColorIndex("missing@example.com", accts) == null);
    try std.testing.expectEqualStrings("No account", accountLocalPart(null));
    try std.testing.expectEqualStrings("alice", accountLocalPart("alice@one.test"));
}

test "buildListReport paid vs upcoming boundary, sorting, rounding, and subtotals" {
    const a = std.testing.allocator;
    const subs = [_]Subscription{
        .{ .id = "past", .name = "zeta", .price = 10.10, .currency = "USD", .cycle = .monthly, .next_charge = "2026-12-05", .account = "user@one.test" },
        .{ .id = "today_b", .name = "Beta", .price = 20.20, .currency = "USD", .cycle = .monthly, .next_charge = "2026-12-15", .account = "user@one.test" },
        .{ .id = "today_a", .name = "beta", .price = 0.01, .currency = "USD", .cycle = .monthly, .next_charge = "2026-12-15", .account = "user@two.test" },
        .{ .id = "later", .name = "Alpha", .price = 30.00, .currency = "USD", .cycle = .monthly, .next_charge = "2026-12-20", .account = null },
        .{ .id = "yr_off", .name = "Yearly Other", .price = 99.00, .currency = "USD", .cycle = .yearly, .next_charge = "2026-01-15", .account = "idle@one.test" },
    };

    const today: Date = .{ .year = 2026, .month = 12, .day = 15 };
    var report = try buildListReport(a, &subs, .{ .year = 2026, .month = 12 }, today, null, "CAD");
    defer report.deinit(a);

    try std.testing.expectEqualStrings("USD", report.currency);
    try std.testing.expectEqual(@as(usize, 1), report.paid.len);
    try std.testing.expectEqualStrings("past", report.paid[0].id);
    try std.testing.expect(report.paid[0].is_paid);
    try std.testing.expect(!report.paid[0].is_today);

    // Date == today MUST be in upcoming with is_today = true.
    // Tie-break on same date: "beta" before "Beta" (matching en-US localeCompare).
    try std.testing.expectEqual(@as(usize, 3), report.upcoming.len);
    try std.testing.expectEqualStrings("today_a", report.upcoming[0].id);
    try std.testing.expect(report.upcoming[0].is_today);
    try std.testing.expect(!report.upcoming[0].is_paid);
    try std.testing.expectEqualStrings("today_b", report.upcoming[1].id);
    try std.testing.expectEqualStrings("later", report.upcoming[2].id);

    try std.testing.expectEqual(@as(f64, 10.1), report.paid_total);
    try std.testing.expectEqual(@as(f64, 50.21), report.remaining_total);
    try std.testing.expectEqual(@as(f64, 60.31), report.total);

    // Unfiltered subtotals: idle@one.test (0), user@one.test, user@two.test, plus No account.
    try std.testing.expectEqual(@as(usize, 4), report.subtotals.len);
    try std.testing.expectEqualStrings("idle@one.test", report.subtotals[0].account.?);
    try std.testing.expectEqual(@as(f64, 0.0), report.subtotals[0].remaining_total);
    try std.testing.expectEqual(@as(f64, 0.0), report.subtotals[0].total);
    try std.testing.expectEqualStrings("user@one.test", report.subtotals[1].account.?);
    try std.testing.expectEqual(@as(f64, 20.2), report.subtotals[1].remaining_total);
    try std.testing.expectEqual(@as(f64, 30.3), report.subtotals[1].total);
    try std.testing.expectEqualStrings("user@two.test", report.subtotals[2].account.?);
    try std.testing.expectEqual(@as(f64, 0.01), report.subtotals[2].remaining_total);
    try std.testing.expect(report.subtotals[3].account == null);
    try std.testing.expectEqual(@as(f64, 30.0), report.subtotals[3].remaining_total);

    // Filtered report has empty subtotals.
    var filtered = try buildListReport(a, &subs, .{ .year = 2026, .month = 12 }, today, "USER@ONE.TEST", "CAD");
    defer filtered.deinit(a);
    try std.testing.expectEqualStrings("user@one.test", filtered.account.?);
    try std.testing.expectEqual(@as(usize, 0), filtered.subtotals.len);
    try std.testing.expectEqual(@as(usize, 1), filtered.paid.len);
    try std.testing.expectEqual(@as(usize, 1), filtered.upcoming.len);
}

test "buildDueReport crosses month/year boundary and sorts by name" {
    const a = std.testing.allocator;
    const subs = [_]Subscription{
        .{ .id = "s1", .name = "Zulu", .price = 15.0, .currency = "EUR", .cycle = .monthly, .next_charge = "2026-12-31", .account = "a@example.com" },
        .{ .id = "s2", .name = "Alpha", .price = 5.0, .currency = "EUR", .cycle = .monthly, .next_charge = "2026-12-31", .account = null },
        .{ .id = "s3", .name = "NewYear", .price = 25.0, .currency = "EUR", .cycle = .yearly, .next_charge = "2026-01-01", .account = "a@example.com" },
    };

    var due = try buildDueReport(a, &subs, .{ .year = 2026, .month = 12, .day = 31 }, null, "USD");
    defer due.deinit(a);

    try std.testing.expect(due.tomorrow.eql(.{ .year = 2027, .month = 1, .day = 1 }));
    try std.testing.expectEqualStrings("EUR", due.currency);
    try std.testing.expectEqual(@as(usize, 2), due.today.len);
    try std.testing.expectEqualStrings("s2", due.today[0].id);
    try std.testing.expect(due.today[0].account == null);
    try std.testing.expectEqualStrings("s1", due.today[1].id);
    try std.testing.expectEqual(@as(usize, 1), due.tomorrow_items.len);
    try std.testing.expectEqualStrings("s3", due.tomorrow_items[0].id);
    try std.testing.expect(due.tomorrow_items[0].date.eql(.{ .year = 2027, .month = 1, .day = 1 }));
}
