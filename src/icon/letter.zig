//! letter.zig - Renders 64x64 rounded SVG letter tiles with XML escaping.
//!
//! Caller owns the returned slice and must free it with `allocator`.
//! Multi-byte UTF-8 glyphs are preserved without Unicode case conversion.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const color = @import("color.zig");

/// Renders a 64x64 rounded SVG letter tile for `name` using background `bg_color`.
pub fn renderLetterTileSvg(allocator: Allocator, name: []const u8, bg_color: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    var glyph_buf: [4]u8 = undefined;
    const glyph: []const u8 = firstUpperGlyph(trimmed, &glyph_buf);
    const fg: []const u8 = if (color.isLightHexColor(bg_color, 0.7)) "#1D1D1F" else "#FFFFFF";

    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;

    try w.writeAll("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 64 64\" width=\"64\" height=\"64\">");
    try w.writeAll("<rect width=\"64\" height=\"64\" rx=\"14\" fill=\"");
    try writeXmlEscaped(w, bg_color);
    try w.writeAll("\"/>");
    try w.writeAll("<text x=\"32\" y=\"33\" text-anchor=\"middle\" dominant-baseline=\"central\" ");
    try w.writeAll("font-family=\"-apple-system, BlinkMacSystemFont, 'SF Pro Display', 'Segoe UI', Inter, Roboto, sans-serif\" ");
    try w.writeAll("font-size=\"30\" font-weight=\"600\" fill=\"");
    try w.writeAll(fg);
    try w.writeAll("\">");
    try writeXmlEscaped(w, glyph);
    try w.writeAll("</text></svg>\n");
    return out.toOwnedSlice();
}

fn firstUpperGlyph(trimmed: []const u8, buf: *[4]u8) []const u8 {
    if (trimmed.len == 0) return "?";
    const len = std.unicode.utf8ByteSequenceLength(trimmed[0]) catch return "?";
    if (len > trimmed.len) return "?";
    if (len == 1) {
        buf[0] = std.ascii.toUpper(trimmed[0]);
        return buf[0..1];
    }
    @memcpy(buf[0..len], trimmed[0..len]);
    return buf[0..len];
}

fn writeXmlEscaped(w: *Io.Writer, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '"' => try w.writeAll("&quot;"),
            '\'' => try w.writeAll("&#39;"),
            else => try w.writeByte(c),
        }
    }
}
