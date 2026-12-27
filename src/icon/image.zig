//! image.zig - Icon format metadata, MIME lookup, and magic-byte validation.
//!
//! Validates size bounds (16 B .. 5 MiB), HTML rejection, magic bytes, and PNG IHDR
//! dimensions (1..4096). Does not perform full image decoding.

const std = @import("std");
const ascii = @import("ascii.zig");
const color = @import("color.zig");

const min_image_bytes: usize = 16;
pub const max_image_bytes: usize = 5 * 1024 * 1024;
const max_png_dim: u32 = 4096;

pub const ImageFormat = enum {
    svg,
    png,
    jpg,
    webp,
    ico,

    pub fn ext(self: ImageFormat) []const u8 {
        return switch (self) {
            .svg => "svg",
            .png => "png",
            .jpg => "jpg",
            .webp => "webp",
            .ico => "ico",
        };
    }

    pub fn mimeType(self: ImageFormat) []const u8 {
        return switch (self) {
            .svg => "image/svg+xml",
            .png => "image/png",
            .jpg => "image/jpeg",
            .webp => "image/webp",
            .ico => "image/x-icon",
        };
    }
};

pub const ImageInfo = struct {
    format: ImageFormat,
    width: ?u32 = null,
    height: ?u32 = null,
    svg_color: ?[7]u8 = null,
};

/// Returns the MIME type for a known icon file extension (case-insensitive), or null.
pub fn mimeTypeForExt(ext: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(ext, "svg")) return ImageFormat.svg.mimeType();
    if (std.ascii.eqlIgnoreCase(ext, "png")) return ImageFormat.png.mimeType();
    if (std.ascii.eqlIgnoreCase(ext, "jpg")) return ImageFormat.jpg.mimeType();
    if (std.ascii.eqlIgnoreCase(ext, "jpeg")) return ImageFormat.jpg.mimeType();
    if (std.ascii.eqlIgnoreCase(ext, "webp")) return ImageFormat.webp.mimeType();
    if (std.ascii.eqlIgnoreCase(ext, "ico")) return ImageFormat.ico.mimeType();
    return null;
}

/// Validates magic bytes, size bounds (16 B .. 5 MiB), and basic format metadata.
/// Rejects HTML bodies and out-of-range PNG dimensions (outside 1..4096).
pub fn inspectImageBuffer(data: []const u8, content_type: ?[]const u8) ?ImageInfo {
    if (data.len < min_image_bytes or data.len > max_image_bytes) return null;
    if (content_type) |ct| {
        if (ascii.containsIgnoreCase(ct, "text/html")) return null;
    }

    const trimmed = ascii.trimLeadingWhitespace(data);
    if (isHtmlBody(trimmed)) return null;

    if (inspectPng(data)) |info| return info;
    if (data.len >= 3 and data[0] == 0xFF and data[1] == 0xD8 and data[2] == 0xFF) {
        return .{ .format = .jpg };
    }
    if (data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "WEBP")) {
        return .{ .format = .webp };
    }
    if (data.len >= 4 and data[0] == 0x00 and data[1] == 0x00 and data[2] == 0x01 and data[3] == 0x00) {
        return .{ .format = .ico };
    }

    const looks_svg = ascii.startsWithIgnoreCase(trimmed, "<svg") or
        (ascii.startsWithIgnoreCase(trimmed, "<?xml") and ascii.containsIgnoreCase(trimmed, "<svg"));
    if (looks_svg and ascii.containsIgnoreCase(trimmed, "</svg>")) {
        return .{ .format = .svg, .svg_color = color.extractSvgFillColor(trimmed) };
    }
    return null;
}

fn isHtmlBody(trimmed: []const u8) bool {
    return ascii.startsWithIgnoreCase(trimmed, "<!doctype") or
        ascii.startsWithIgnoreCase(trimmed, "<html") or
        ascii.startsWithIgnoreCase(trimmed, "<head");
}

fn inspectPng(data: []const u8) ?ImageInfo {
    if (data.len < 24 or !std.mem.eql(u8, data[0..8], "\x89PNG\r\n\x1a\n")) return null;
    if (!std.mem.eql(u8, data[12..16], "IHDR")) return null;
    const w = std.mem.readInt(u32, data[16..20], .big);
    const h = std.mem.readInt(u32, data[20..24], .big);
    if (w < 1 or w > max_png_dim or h < 1 or h > max_png_dim) return null;
    return .{ .format = .png, .width = w, .height = h };
}
