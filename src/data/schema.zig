//! Pure subscription field validators and full-slice invariant checks.
//!
//! Usage notes:
//! - Zero I/O; safe to call on parsed JSON rows or in-memory slices.
//! - Duplicate IDs are rejected case-insensitively while preserving original case in diagnostics.

const std = @import("std");
const rec = @import("../recurrence.zig");

const Diagnostic = rec.Diagnostic;
const Subscription = rec.Subscription;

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

pub fn formatRowLabel(buf: []u8, id: ?[]const u8, index: usize) []const u8 {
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

fn validateIntervalDays(
    allocator: std.mem.Allocator,
    sub: Subscription,
    label: []const u8,
    diag: *Diagnostic,
) !void {
    if (sub.cycle == .days) {
        if (sub.interval_days == null or sub.interval_days.? < 1) {
            diag.set(allocator, "Invalid subscription {s}: intervalDays must be a positive integer when cycle is \"days\".", .{label});
            return error.InvalidData;
        }
    } else if (sub.interval_days != null) {
        diag.set(allocator, "Invalid subscription {s}: intervalDays is only valid when cycle is \"days\".", .{label});
        return error.InvalidData;
    }
}

fn validateRow(
    allocator: std.mem.Allocator,
    tmp: std.mem.Allocator,
    seen: *std.StringHashMapUnmanaged(void),
    sub: Subscription,
    label: []const u8,
    diag: *Diagnostic,
) !void {
    if (!validateId(sub.id)) {
        diag.set(allocator, "Invalid subscription id {s}: must start with a letter or number and contain only letters, numbers, hyphens, or underscores.", .{label});
        return error.InvalidData;
    }
    const key = try lowerAlloc(tmp, sub.id);
    if ((try seen.getOrPut(tmp, key)).found_existing) {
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
    try validateIntervalDays(allocator, sub, label, diag);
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

pub fn validateSubscriptions(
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
        try validateRow(allocator, tmp, &seen, sub, label, diag);
    }
}
