//! Strict JSON object parsing for subscription records.
//!
//! Usage notes:
//! - Returns `RawSubscription` with slices borrowed from the parsed JSON tree.
//! - Validates fields per row in exact schema order before string duplication.

const std = @import("std");
const rec = @import("../recurrence.zig");
const schema = @import("schema.zig");

const Diagnostic = rec.Diagnostic;
const Cycle = rec.Cycle;

pub const RawSubscription = struct {
    id: []const u8,
    name: []const u8,
    price: f64,
    currency: []const u8,
    cycle: Cycle,
    interval_days: ?u32,
    next_charge: []const u8,
    icon: ?[]const u8,
    color: ?[]const u8,
    account: ?[]const u8,
};

fn failRow(
    allocator: std.mem.Allocator,
    diag: *Diagnostic,
    comptime fmt: []const u8,
    label: []const u8,
) error{InvalidData} {
    diag.set(allocator, fmt, .{label});
    return error.InvalidData;
}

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

fn parseCore(
    allocator: std.mem.Allocator,
    obj: std.json.ObjectMap,
    raw_id: ?[]const u8,
    label: []const u8,
    raw: *RawSubscription,
    diag: *Diagnostic,
) !void {
    const id_str = raw_id orelse return failRow(
        allocator,
        diag,
        "Invalid subscription id {s}: must start with a letter or number and contain only letters, numbers, hyphens, or underscores.",
        label,
    );
    if (!schema.validateId(id_str)) return failRow(
        allocator,
        diag,
        "Invalid subscription id {s}: must start with a letter or number and contain only letters, numbers, hyphens, or underscores.",
        label,
    );
    const name_val = obj.get("name") orelse return failRow(allocator, diag, "Invalid subscription {s}: name must be a non-empty string.", label);
    if (name_val != .string or std.mem.trim(u8, name_val.string, " \t\r\n").len == 0) {
        return failRow(allocator, diag, "Invalid subscription {s}: name must be a non-empty string.", label);
    }
    const price_val = obj.get("price") orelse return failRow(allocator, diag, "Invalid subscription {s}: price must be a non-negative number.", label);
    const price = parsePriceValue(price_val) orelse return failRow(allocator, diag, "Invalid subscription {s}: price must be a non-negative number.", label);
    const cur_val = obj.get("currency") orelse return failRow(allocator, diag, "Invalid subscription {s}: currency must be a 3-letter uppercase ISO code (e.g. CAD).", label);
    if (cur_val != .string or !schema.validateCurrency(cur_val.string)) {
        return failRow(allocator, diag, "Invalid subscription {s}: currency must be a 3-letter uppercase ISO code (e.g. CAD).", label);
    }
    raw.id = id_str;
    raw.name = name_val.string;
    raw.price = price;
    raw.currency = cur_val.string;
}

fn parseSchedule(
    allocator: std.mem.Allocator,
    obj: std.json.ObjectMap,
    label: []const u8,
    raw: *RawSubscription,
    diag: *Diagnostic,
) !void {
    const cycle_val = obj.get("cycle") orelse return failRow(allocator, diag, "Invalid subscription {s}: cycle must be one of monthly, yearly, weekly, days.", label);
    const cycle: Cycle = if (cycle_val == .string)
        parseStrictCycle(cycle_val.string) orelse return failRow(allocator, diag, "Invalid subscription {s}: cycle must be one of monthly, yearly, weekly, days.", label)
    else
        return failRow(allocator, diag, "Invalid subscription {s}: cycle must be one of monthly, yearly, weekly, days.", label);

    var interval_days: ?u32 = null;
    if (cycle == .days) {
        const iv_val = obj.get("intervalDays") orelse return failRow(allocator, diag, "Invalid subscription {s}: intervalDays must be a positive integer when cycle is \"days\".", label);
        interval_days = parseIntervalDaysValue(iv_val) orelse return failRow(allocator, diag, "Invalid subscription {s}: intervalDays must be a positive integer when cycle is \"days\".", label);
    } else if (obj.get("intervalDays") != null) {
        return failRow(allocator, diag, "Invalid subscription {s}: intervalDays is only valid when cycle is \"days\".", label);
    }

    const next_val = obj.get("nextCharge") orelse return failRow(allocator, diag, "Invalid subscription {s}: nextCharge must be a valid YYYY-MM-DD date.", label);
    if (next_val != .string or rec.parseIsoDate(next_val.string) == null) {
        return failRow(allocator, diag, "Invalid subscription {s}: nextCharge must be a valid YYYY-MM-DD date.", label);
    }
    raw.cycle = cycle;
    raw.interval_days = interval_days;
    raw.next_charge = next_val.string;
}

fn parseOptional(
    allocator: std.mem.Allocator,
    obj: std.json.ObjectMap,
    label: []const u8,
    raw: *RawSubscription,
    diag: *Diagnostic,
) !void {
    raw.icon = null;
    if (obj.get("icon")) |icon_val| {
        if (icon_val != .string) return failRow(allocator, diag, "Invalid subscription {s}: icon must be a string.", label);
        raw.icon = icon_val.string;
    }

    raw.color = null;
    if (obj.get("color")) |color_val| {
        if (color_val != .string or !schema.validateColor(color_val.string)) {
            return failRow(allocator, diag, "Invalid subscription {s}: color must be a hex color like #4285F4.", label);
        }
        raw.color = color_val.string;
    }

    raw.account = null;
    if (obj.get("account")) |acct_val| {
        if (acct_val != .string) return failRow(allocator, diag, "Invalid subscription {s}: account must be a string.", label);
        if (acct_val.string.len > 0 and !schema.validateEmail(acct_val.string)) {
            return failRow(allocator, diag, "Invalid subscription {s}: account must be an email address (e.g. user@example.com).", label);
        }
        raw.account = acct_val.string;
    }
}

pub fn parseRawSubscription(
    allocator: std.mem.Allocator,
    item: std.json.Value,
    index: usize,
    label_buf: []u8,
    diag: *Diagnostic,
) !RawSubscription {
    if (item != .object) {
        diag.set(allocator, "Invalid subscription at index {d}: expected an object.", .{index});
        return error.InvalidData;
    }
    const obj = item.object;
    const raw_id: ?[]const u8 = if (obj.get("id")) |v| (if (v == .string) v.string else null) else null;
    const label = schema.formatRowLabel(label_buf, raw_id, index);

    var raw: RawSubscription = undefined;
    try parseCore(allocator, obj, raw_id, label, &raw, diag);
    try parseSchedule(allocator, obj, label, &raw, diag);
    try parseOptional(allocator, obj, label, &raw, diag);
    return raw;
}
