//! color.zig - Hex color parsing, palette hashing, luminance, and SVG fill extraction.
//!
//! Zero allocations, zero hidden state. Supports `#RGB` and `#RRGGBB` hex strings.

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const ascii = @import("ascii.zig");

const fallback_palette = [_][]const u8{
    "#0071E3",
    "#5856D6",
    "#AF52DE",
    "#FF2D55",
    "#FF3B30",
    "#FF9500",
    "#34C759",
    "#00A896",
    "#0A84FF",
    "#32ADE6",
    "#5E5CE6",
    "#BF5AF2",
};

/// Returns a deterministic color from the 12-color fallback palette using `sha256(lowercase(name))[0] % 12`.
pub fn fallbackColorForName(name: []const u8) []const u8 {
    var hasher = Sha256.init(.{});
    var buf: [64]u8 = undefined;
    var i: usize = 0;
    while (i < name.len) {
        const n = @min(buf.len, name.len - i);
        for (0..n) |j| {
            buf[j] = std.ascii.toLower(name[i + j]);
        }
        hasher.update(buf[0..n]);
        i += n;
    }
    var digest: [Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    return fallback_palette[digest[0] % fallback_palette.len];
}

/// Returns true if `hex` (`#RGB` or `#RRGGBB`) has relative luminance strictly above `threshold`.
pub fn isLightHexColor(hex: []const u8, threshold: f64) bool {
    const rgb = parseHexRgb(hex) orelse return false;
    const lum = (0.299 * @as(f64, @floatFromInt(rgb[0])) +
        0.587 * @as(f64, @floatFromInt(rgb[1])) +
        0.114 * @as(f64, @floatFromInt(rgb[2]))) / 255.0;
    return lum > threshold;
}

/// Normalizes `#RGB` or `#RRGGBB` to uppercase `#RRGGBB`, or returns null if invalid.
pub fn normalizeHex7(hex: []const u8) ?[7]u8 {
    const rgb = parseHexRgb(hex) orelse return null;
    var buf: [7]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "#{X:0>2}{X:0>2}{X:0>2}", .{ rgb[0], rgb[1], rgb[2] }) catch return null;
    return buf;
}

/// Scans SVG markup for the first quoted 7-char `fill="#RRGGBB"` attribute excluding white/black/`#fefefe`.
pub fn extractSvgFillColor(svg: []const u8) ?[7]u8 {
    var pos: usize = 0;
    while (pos < svg.len) {
        const idx = ascii.findPosIgnoreCase(svg, pos, "fill=") orelse return null;
        if (idx > 0 and (std.ascii.isAlphanumeric(svg[idx - 1]) or svg[idx - 1] == '-')) {
            pos = idx + 5;
            continue;
        }
        var v_start = idx + 5;
        if (v_start >= svg.len) return null;
        const quote = svg[v_start];
        if (quote != '"' and quote != '\'') {
            pos = v_start;
            continue;
        }
        v_start += 1;
        const v_end = std.mem.findScalarPos(u8, svg, v_start, quote) orelse return null;
        const val = std.mem.trim(u8, svg[v_start..v_end], " \t\r\n");
        if (val.len == 7 and val[0] == '#') {
            if (parseHexRgb(val) != null) {
                const is_excluded = std.ascii.eqlIgnoreCase(val, "#ffffff") or
                    std.ascii.eqlIgnoreCase(val, "#000000") or
                    std.ascii.eqlIgnoreCase(val, "#fefefe");
                if (!is_excluded) {
                    return normalizeHex7(val);
                }
            }
        }
        pos = v_end + 1;
    }
    return null;
}

fn parseHexRgb(hex: []const u8) ?[3]u8 {
    if (hex.len == 4 and hex[0] == '#') {
        const r = hexDigit(hex[1]) orelse return null;
        const g = hexDigit(hex[2]) orelse return null;
        const b = hexDigit(hex[3]) orelse return null;
        return .{ r * 17, g * 17, b * 17 };
    }
    if (hex.len == 7 and hex[0] == '#') {
        const r = std.fmt.parseInt(u8, hex[1..3], 16) catch return null;
        const g = std.fmt.parseInt(u8, hex[3..5], 16) catch return null;
        const b = std.fmt.parseInt(u8, hex[5..7], 16) catch return null;
        return .{ r, g, b };
    }
    return null;
}

fn hexDigit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}
