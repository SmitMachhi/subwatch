//! Account normalization, ordering, query resolution, and name sorting.
//!
//! Honest limits:
//! - Name sorting compares ASCII bytes case-insensitively first, then breaks
//!   ties with lowercase before uppercase to match `en-US` `localeCompare`.
//! - `orderedAccounts` deduplicates case-insensitively, keeping the first
//!   seen casing. Inner slices borrow from input `subs`.

const std = @import("std");
const types = @import("types.zig");

const Subscription = types.Subscription;

pub const AccountResolution = union(enum) {
    all,
    matched: []const u8,
    ambiguous,
    unknown,
};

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
pub fn compareNames(a: []const u8, b: []const u8) std.math.Order {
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
