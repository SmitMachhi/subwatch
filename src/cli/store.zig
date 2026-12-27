//! Subscription-slice lookup, account novelty check, and icon-reference queries.

const std = @import("std");
const rec = @import("../recurrence.zig");

const Allocator = std.mem.Allocator;
const Subscription = rec.Subscription;

pub fn newAccountWarning(tmp: Allocator, subs: []const Subscription, account: []const u8) !?[]const u8 {
    const known = try rec.orderedAccounts(tmp, subs);
    if (known.len == 0) return null;
    for (known) |acct| {
        if (std.ascii.eqlIgnoreCase(acct, account)) return null;
    }
    const joined = try std.mem.join(tmp, ", ", known);
    return try std.fmt.allocPrint(tmp, "New account \"{s}\" is not in known accounts ({s}).", .{ account, joined });
}

pub fn hasDuplicateIdCI(subs: []const Subscription, id: []const u8) bool {
    for (subs) |sub| {
        if (std.ascii.eqlIgnoreCase(sub.id, id)) return true;
    }
    return false;
}

pub fn findExactIdIndex(subs: []const Subscription, id: []const u8) ?usize {
    for (subs, 0..) |sub, idx| {
        if (std.mem.eql(u8, sub.id, id)) return idx;
    }
    return null;
}

pub fn collectReferencedIcons(tmp: Allocator, subs: []const Subscription) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (subs) |sub| {
        if (sub.icon) |ic| {
            if (ic.len > 0) try list.append(tmp, ic);
        }
    }
    return list.toOwnedSlice(tmp);
}

pub fn isIconPathReferenced(subs: []const Subscription, target: []const u8) bool {
    for (subs) |sub| {
        if (sub.icon) |ic| {
            if (std.mem.eql(u8, ic, target)) return true;
        }
    }
    return false;
}
