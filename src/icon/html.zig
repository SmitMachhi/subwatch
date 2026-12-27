//! html.zig - Scans HTML `<link>` tags for ranked icon URL candidates.
//!
//! Uses a straightforward case-insensitive tag scanner rather than a full HTML5
//! parser (sufficient for `<link>` icon tags in `<head>`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const ascii = @import("ascii.zig");
const candidate = @import("candidate.zig");

const RankedUrl = candidate.RankedUrl;

const TagStep = union(enum) {
    eof,
    skip: usize,
    match: struct { next_pos: usize, ranked: RankedUrl },
};

/// Extracts, ranks (stable descending), and deduplicates icon URLs from `html` into `out`.
pub fn extractIconCandidates(
    allocator: Allocator,
    out: *std.ArrayList([]u8),
    html: []const u8,
    domain: []const u8,
    base_url: []const u8,
) !void {
    var ranked: std.ArrayList(RankedUrl) = .empty;
    defer {
        for (ranked.items) |item| allocator.free(item.url);
        ranked.deinit(allocator);
    }

    var pos: usize = 0;
    while (pos < html.len) {
        const lt = std.mem.findScalarPos(u8, html, pos, '<') orelse break;
        if (std.mem.startsWith(u8, html[lt..], "<!--")) {
            const end_comment = std.mem.findPos(u8, html, lt + 4, "-->") orelse break;
            pos = end_comment + 3;
            continue;
        }
        if (isLinkOpen(html, lt)) {
            switch (try parseLinkTag(allocator, html, lt + 5, domain, base_url)) {
                .eof => break,
                .skip => |next| pos = next,
                .match => |m| {
                    try ranked.append(allocator, m.ranked);
                    pos = m.next_pos;
                },
            }
            continue;
        }
        pos = lt + 1;
    }

    std.mem.sort(RankedUrl, ranked.items, {}, rankDesc);
    for (ranked.items) |item| {
        if (!containsExact(out.items, item.url)) {
            const dup = try allocator.dupe(u8, item.url);
            errdefer allocator.free(dup);
            try out.append(allocator, dup);
        }
    }
}

fn isLinkOpen(html: []const u8, lt: usize) bool {
    if (lt + 5 > html.len or !std.ascii.eqlIgnoreCase(html[lt .. lt + 5], "<link")) return false;
    const after = if (lt + 5 < html.len) html[lt + 5] else 0;
    return ascii.isWhitespace(after) or after == '/' or after == '>';
}

fn rankDesc(_: void, a: RankedUrl, b: RankedUrl) bool {
    return a.score > b.score;
}

fn parseLinkTag(
    allocator: Allocator,
    html: []const u8,
    attr_start: usize,
    domain: []const u8,
    base_url: []const u8,
) !TagStep {
    const gt = findTagEnd(html, attr_start) orelse return .eof;
    const attrs = html[attr_start..gt];
    const next_pos = gt + 1;

    const rel = getHtmlAttr(attrs, "rel") orelse return .{ .skip = next_pos };
    const raw_href = getHtmlAttr(attrs, "href") orelse return .{ .skip = next_pos };
    const sizes = getHtmlAttr(attrs, "sizes") orelse "";
    const mime = getHtmlAttr(attrs, "type") orelse "";

    const rel_kind = candidate.classifyRel(rel) orelse return .{ .skip = next_pos };
    const href_decoded = try decodeBasicEntities(allocator, std.mem.trim(u8, raw_href, " \t\r\n"));
    defer allocator.free(href_decoded);
    if (href_decoded.len == 0 or
        ascii.startsWithIgnoreCase(href_decoded, "data:") or
        ascii.startsWithIgnoreCase(href_decoded, "javascript:"))
    {
        return .{ .skip = next_pos };
    }

    const resolved = try candidate.resolveUrl(allocator, domain, base_url, href_decoded);
    const score = candidate.scoreIconCandidate(rel_kind, resolved, mime, sizes);
    return .{ .match = .{ .next_pos = next_pos, .ranked = .{ .url = resolved, .score = score } } };
}

fn findTagEnd(html: []const u8, start: usize) ?usize {
    var i = start;
    var quote: u8 = 0;
    while (i < html.len) : (i += 1) {
        const c = html[i];
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '>') {
            return i;
        }
    }
    return null;
}

fn getHtmlAttr(attrs: []const u8, target: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < attrs.len) {
        while (i < attrs.len and (ascii.isWhitespace(attrs[i]) or attrs[i] == '/')) : (i += 1) {}
        if (i >= attrs.len) break;

        const name_start = i;
        while (i < attrs.len and !ascii.isWhitespace(attrs[i]) and attrs[i] != '=' and attrs[i] != '/') : (i += 1) {}
        const name = attrs[name_start..i];

        while (i < attrs.len and ascii.isWhitespace(attrs[i])) : (i += 1) {}
        if (i >= attrs.len or attrs[i] != '=') {
            if (std.ascii.eqlIgnoreCase(name, target)) return "";
            continue;
        }
        i += 1;
        while (i < attrs.len and ascii.isWhitespace(attrs[i])) : (i += 1) {}
        if (i >= attrs.len) break;

        var val: []const u8 = undefined;
        if (attrs[i] == '"' or attrs[i] == '\'') {
            const q = attrs[i];
            i += 1;
            const val_start = i;
            while (i < attrs.len and attrs[i] != q) : (i += 1) {}
            val = attrs[val_start..i];
            if (i < attrs.len) i += 1;
        } else {
            const val_start = i;
            while (i < attrs.len and !ascii.isWhitespace(attrs[i]) and attrs[i] != '>') : (i += 1) {}
            val = attrs[val_start..i];
        }

        if (std.ascii.eqlIgnoreCase(name, target)) return val;
    }
    return null;
}

fn decodeBasicEntities(allocator: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&') {
            if (ascii.startsWithIgnoreCase(s[i..], "&amp;")) {
                try out.append(allocator, '&');
                i += 5;
                continue;
            }
            if (ascii.startsWithIgnoreCase(s[i..], "&quot;")) {
                try out.append(allocator, '"');
                i += 6;
                continue;
            }
            if (ascii.startsWithIgnoreCase(s[i..], "&#39;") or ascii.startsWithIgnoreCase(s[i..], "&apos;")) {
                try out.append(allocator, '\'');
                i += if (s[i + 1] == '#') 5 else 6;
                continue;
            }
        }
        try out.append(allocator, s[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn containsExact(items: []const []u8, needle: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}
