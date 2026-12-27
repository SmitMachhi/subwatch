//! Cycle label formatting, money rounding, currency formatting, and JSON numbers.
//!
//! Honest limits:
//! - `formatCurrency` uses a built-in table of `en-US` narrow symbols and
//!   falls back to `<CODE> ` with an ASCII space, always rounding to 2 decimals.
//! - Currency codes longer than 16 bytes are truncated before uppercasing.
//! - `formatJsonNumber` requires `buf.len >= 64` and renders non-finite values
//!   as `"null"`.

const std = @import("std");
const types = @import("types.zig");

const Cycle = types.Cycle;
const epsilon_f64: f64 = 2.220446049250313e-16;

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

pub fn roundMoney(value: f64) f64 {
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

fn writeCurrencyPrefix(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    known_sym: ?[]const u8,
    upper: []const u8,
) !void {
    if (known_sym) |sym| {
        try out.appendSlice(allocator, sym);
    } else if (upper.len > 0) {
        try out.appendSlice(allocator, upper);
        try out.append(allocator, ' ');
    }
}

const MagnitudeParts = struct {
    int_digits: []const u8,
    is_zero: bool,
};

fn formatCurrencyMagnitude(int_buf: *[512]u8, frac_buf: *[2]u8, amount: f64) MagnitudeParts {
    const abs_rounded = @round((@abs(amount) + epsilon_f64) * 100.0);
    if (abs_rounded < 1e15) {
        const total_cents: u64 = @intFromFloat(abs_rounded);
        const int_part = total_cents / 100;
        const frac_part = total_cents % 100;
        const int_digits = std.fmt.bufPrint(int_buf, "{d}", .{int_part}) catch "0";
        frac_buf[0] = @intCast('0' + (frac_part / 10));
        frac_buf[1] = @intCast('0' + (frac_part % 10));
        return .{ .int_digits = int_digits, .is_zero = total_cents == 0 };
    }

    const raw = std.fmt.bufPrint(int_buf, "{d:.2}", .{@abs(amount)}) catch "0.00";
    if (std.mem.indexOfScalar(u8, raw, '.')) |dot| {
        if (raw.len >= dot + 3) {
            frac_buf[0] = raw[dot + 1];
            frac_buf[1] = raw[dot + 2];
        }
        return .{ .int_digits = raw[0..dot], .is_zero = false };
    }
    return .{ .int_digits = raw, .is_zero = false };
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
        try writeCurrencyPrefix(&out, allocator, known_sym, upper);
        const label = if (std.math.isNan(amount)) "NaN" else if (amount < 0) "-inf" else "inf";
        try out.appendSlice(allocator, label);
        return out.toOwnedSlice(allocator);
    }

    var int_buf: [512]u8 = undefined;
    var frac_buf: [2]u8 = .{ '0', '0' };
    const parts = formatCurrencyMagnitude(&int_buf, &frac_buf, amount);

    if (amount < 0.0 and !parts.is_zero) {
        try out.append(allocator, '-');
    }
    try writeCurrencyPrefix(&out, allocator, known_sym, upper);
    try writeGroupedDigits(&out, allocator, parts.int_digits);
    try out.append(allocator, '.');
    try out.appendSlice(allocator, &frac_buf);
    return out.toOwnedSlice(allocator);
}

/// Formats a float as a clean JSON decimal matching JS `JSON.stringify` for
/// finite numbers. Uses scientific notation only if `{d}` exceeds `buf.len`.
/// Non-finite values render as `"null"`. Caller must provide `buf.len >= 64`.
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
