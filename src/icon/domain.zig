//! domain.zig - Explicit domain normalization and guessed `<slug>.com` candidates.
//!
//! If an explicit `domain` normalizes cleanly, only that domain is returned.
//! Otherwise, builds deduplicated `<slug>.com` guesses from `name` and `id`
//! (tier-stripped, raw, and first word with length >= 3).

const std = @import("std");
const Allocator = std.mem.Allocator;
const ascii = @import("ascii.zig");
const origin = @import("origin.zig");

const tier_suffixes = [_][]const u8{
    "game pass",  "gamepass",   "membership", "subscription", "individual",
    "enterprise", "unlimited",  "standard",   "personal",     "business",
    "premium",    "student",    "family",     "basic",        "ultra",
    "plus",       "pass",       "plan",       "team",         "pro",
    "max",
};

/// Appends normalized explicit `domain`, or guessed `<slug>.com` candidates from `name`/`id`.
pub fn buildCandidateDomains(
    allocator: Allocator,
    out: *std.ArrayList([]u8),
    id: []const u8,
    name: []const u8,
    domain: ?[]const u8,
) !void {
    if (domain) |raw_dom| {
        if (try normalizeDomain(allocator, raw_dom)) |norm| {
            try appendUniqueOwned(allocator, out, norm);
            return;
        }
    }

    const sources = [_][]const u8{ name, id };
    for (sources) |src| {
        const stripped = try stripTierSuffixes(allocator, src);
        defer allocator.free(stripped);
        try appendSlugDomain(allocator, out, stripped);
    }
    for (sources) |src| {
        try appendSlugDomain(allocator, out, src);
    }
    for (sources) |src| {
        if (firstWordSlug(src)) |word| {
            if (word.len >= 3) {
                try appendSlugDomain(allocator, out, word);
            }
        }
    }
}

fn normalizeDomain(allocator: Allocator, raw: []const u8) !?[]u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return null;

    if (ascii.startsWithIgnoreCase(s, "http://")) {
        s = s[7..];
        switch (try origin.normalizeHttpLoopback(allocator, s)) {
            .preserved => |url| return url,
            .invalid => return null,
            .not_loopback => {},
        }
    } else if (ascii.startsWithIgnoreCase(s, "https://")) {
        s = s[8..];
    }

    if (std.mem.findAny(u8, s, "/?#")) |idx| {
        s = s[0..idx];
    }
    if (s.len > 0 and s[0] != '[') {
        if (std.mem.findScalar(u8, s, ':')) |colon| {
            s = s[0..colon];
        }
    }
    const host = cleanHost(s) orelse return null;
    return try allocLower(allocator, host);
}

fn cleanHost(raw: []const u8) ?[]const u8 {
    const host = std.mem.trimEnd(u8, std.mem.trim(u8, raw, " \t\r\n"), ".");
    if (host.len == 0) return null;
    for (host) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-') return null;
    }
    return host;
}

fn allocLower(allocator: Allocator, s: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, s.len);
    for (s, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

fn stripTierSuffixes(allocator: Allocator, input: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    var prev_space = true;
    for (input) |c| {
        if (c == '+') {
            try buf.appendSlice(allocator, "plus");
            prev_space = false;
        } else if (c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == '-' or c == '_') {
            if (!prev_space) {
                try buf.append(allocator, ' ');
                prev_space = true;
            }
        } else {
            try buf.append(allocator, std.ascii.toLower(c));
            prev_space = false;
        }
    }
    var cur = std.mem.trimEnd(u8, buf.items, " ");
    var changed = true;
    while (changed) {
        changed = false;
        for (tier_suffixes) |suffix| {
            if (cur.len > suffix.len and
                std.mem.endsWith(u8, cur, suffix) and
                cur[cur.len - suffix.len - 1] == ' ')
            {
                cur = std.mem.trimEnd(u8, cur[0 .. cur.len - suffix.len], " ");
                changed = true;
                break;
            }
        }
    }
    const result = try allocator.dupe(u8, cur);
    buf.deinit(allocator);
    return result;
}

fn appendSlugDomain(allocator: Allocator, out: *std.ArrayList([]u8), raw: []const u8) !void {
    var slug: std.ArrayList(u8) = .empty;
    defer slug.deinit(allocator);

    for (raw) |c| {
        if (c == '+') {
            try slug.appendSlice(allocator, "plus");
        } else if (std.ascii.isAlphanumeric(c)) {
            try slug.append(allocator, std.ascii.toLower(c));
        }
    }
    if (slug.items.len == 0) return;

    const candidate = try std.fmt.allocPrint(allocator, "{s}.com", .{slug.items});
    try appendUniqueOwned(allocator, out, candidate);
}

fn firstWordSlug(raw: []const u8) ?[]const u8 {
    var start: ?usize = null;
    for (raw, 0..) |c, i| {
        if (std.ascii.isAlphanumeric(c)) {
            if (start == null) start = i;
        } else if (start != null) {
            return raw[start.?..i];
        }
    }
    if (start) |s| return raw[s..];
    return null;
}

fn appendUniqueOwned(allocator: Allocator, list: *std.ArrayList([]u8), item: []u8) !void {
    if (containsExact(list.items, item)) {
        allocator.free(item);
        return;
    }
    errdefer allocator.free(item);
    try list.append(allocator, item);
}

fn containsExact(items: []const []u8, needle: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}
