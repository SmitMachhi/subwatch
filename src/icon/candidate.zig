//! candidate.zig - Icon `<link>` rel classification, scoring, and URL resolution.
//!
//! Pure ranking and URL resolution logic used by `html.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ascii = @import("ascii.zig");

pub const RankedUrl = struct {
    url: []u8,
    score: i32,
};

pub const RelKind = enum {
    apple_touch,
    icon,
};

/// Classifies a `<link rel="...">` value as `apple_touch`, `icon`, or null.
pub fn classifyRel(rel: []const u8) ?RelKind {
    var has_icon = false;
    var it = std.mem.tokenizeAny(u8, rel, " \t\r\n");
    while (it.next()) |tok| {
        if (std.ascii.eqlIgnoreCase(tok, "apple-touch-icon") or
            std.ascii.eqlIgnoreCase(tok, "apple-touch-icon-precomposed"))
        {
            return .apple_touch;
        }
        if (std.ascii.eqlIgnoreCase(tok, "icon")) {
            has_icon = true;
        }
    }
    return if (has_icon) .icon else null;
}

/// Scores a `<link>` icon candidate by `rel`, format (`svg`/`png`/other), and max size.
pub fn scoreIconCandidate(rel_kind: RelKind, url: []const u8, mime: []const u8, sizes: []const u8) i32 {
    const base_score: i32 = if (rel_kind == .apple_touch)
        3000
    else if (ascii.containsIgnoreCase(mime, "svg") or ascii.pathEndsWithIgnoreCase(url, ".svg"))
        2500
    else if (ascii.containsIgnoreCase(mime, "png") or ascii.pathEndsWithIgnoreCase(url, ".png"))
        2000
    else
        1000;

    return base_score + parseMaxIconSize(sizes);
}

/// Resolves an icon `href` against `domain` and `base_url`. Caller owns returned slice.
pub fn resolveUrl(allocator: Allocator, domain: []const u8, base_url: []const u8, href: []const u8) ![]u8 {
    if (ascii.startsWithIgnoreCase(href, "https://") or ascii.startsWithIgnoreCase(href, "http://")) {
        return allocator.dupe(u8, href);
    }
    if (std.mem.startsWith(u8, href, "//")) {
        const scheme = if (ascii.startsWithIgnoreCase(base_url, "http://")) "http" else "https";
        return std.fmt.allocPrint(allocator, "{s}:{s}", .{ scheme, href });
    }
    if (std.mem.startsWith(u8, href, "/")) {
        if (ascii.startsWithIgnoreCase(domain, "http://") or ascii.startsWithIgnoreCase(domain, "https://")) {
            return std.fmt.allocPrint(allocator, "{s}{s}", .{ domain, href });
        }
        return std.fmt.allocPrint(allocator, "https://{s}{s}", .{ domain, href });
    }
    var rel = href;
    while (std.mem.startsWith(u8, rel, "./")) {
        rel = rel[2..];
    }
    const scheme_end = std.mem.findPos(u8, base_url, 0, "://") orelse 0;
    const after_scheme = if (scheme_end > 0) scheme_end + 3 else 0;
    const slash = std.mem.findScalarLast(u8, base_url[after_scheme..], '/');
    const dir = if (slash) |s| base_url[0 .. after_scheme + s + 1] else base_url;
    if (std.mem.endsWith(u8, dir, "/")) {
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ dir, rel });
    }
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, rel });
}

fn parseMaxIconSize(sizes: []const u8) i32 {
    var best: i32 = 0;
    var it = std.mem.tokenizeAny(u8, sizes, " \t\r\n");
    while (it.next()) |tok| {
        if (std.ascii.eqlIgnoreCase(tok, "any")) {
            if (512 > best) best = 512;
            continue;
        }
        if (std.mem.findAny(u8, tok, "xX")) |x_idx| {
            const w = std.fmt.parseInt(i32, tok[0..x_idx], 10) catch 0;
            if (w > best and w <= 4096) best = w;
        }
    }
    return best;
}
