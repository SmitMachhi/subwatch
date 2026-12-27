//! Local icon data-URI cache and fallback letter tile renderer.
//!
//! Usage notes:
//! - Inlines validated local icon files from `icons_dir` as base64 data URIs.
//! - Paths must stay relative within `icons_dir`; missing, invalid, or
//!   oversized (> 5 MiB) files fall back silently to colored letter tiles.
//! - Call `IconCache.deinit()` to release cached keys and encoded URIs.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const icon = @import("../icon.zig");
const markup = @import("markup.zig");

const max_icon_bytes: usize = 5 * 1024 * 1024;
const default_fallback_bg = "#6e6e73";

/// Per-render cache mapping validated relative icon paths to base64 data URIs.
pub const IconCache = struct {
    allocator: Allocator,
    io: Io,
    icons_dir: []const u8,
    map: std.StringHashMapUnmanaged(?[]u8) = .empty,

    /// Release all cached path keys and encoded data URIs.
    pub fn deinit(self: *IconCache) void {
        var it = self.map.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            if (entry.value_ptr.*) |uri| {
                self.allocator.free(uri);
            }
        }
        self.map.deinit(self.allocator);
    }

    /// Return a cached `data:<mime>;base64,...` URI for `raw_path`, or null on fallback.
    pub fn getDataUri(self: *IconCache, raw_path: ?[]const u8) !?[]const u8 {
        const clean_rel = cleanIconRelPath(raw_path) orelse return null;
        if (self.map.get(clean_rel)) |cached| {
            return cached;
        }

        const key_copy = try self.allocator.dupe(u8, clean_rel);
        errdefer self.allocator.free(key_copy);

        const uri = try loadIconDataUri(self.allocator, self.io, self.icons_dir, clean_rel);
        errdefer if (uri) |u| self.allocator.free(u);

        try self.map.put(self.allocator, key_copy, uri);
        return uri;
    }
};

/// Render an icon wrapper containing an embedded `<img>` or a letter tile fallback.
pub fn writeAppIcon(
    w: *Io.Writer,
    wrapper_class: []const u8,
    name: []const u8,
    icon_path: ?[]const u8,
    color: ?[]const u8,
    icon_cache: *IconCache,
) !void {
    try w.print("<div class=\"{s}\">", .{wrapper_class});
    if (try icon_cache.getDataUri(icon_path)) |uri| {
        try w.writeAll("<img class=\"app-icon-img\" alt=\"\" src=\"");
        try w.writeAll(uri);
        try w.writeAll("\" />");
    } else {
        const bg = blk: {
            if (color) |c| {
                const trimmed = std.mem.trim(u8, c, " \t\r\n");
                if (trimmed.len > 0) break :blk trimmed;
            }
            break :blk default_fallback_bg;
        };
        const fg: []const u8 = if (icon.isLightHexColor(bg, 0.65)) "#1d1d1f" else "#ffffff";
        var glyph_buf: [4]u8 = undefined;
        const glyph = firstUpperChar(name, &glyph_buf);

        try w.writeAll("<div class=\"app-icon-letter\" style=\"background-color:");
        try markup.writeHtmlEscaped(w, bg);
        try w.writeAll(";color:");
        try w.writeAll(fg);
        try w.writeAll("\">");
        try markup.writeHtmlEscaped(w, glyph);
        try w.writeAll("</div>");
    }
    try w.writeAll("</div>");
}

fn firstUpperChar(name: []const u8, buf: *[4]u8) []const u8 {
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    if (trimmed.len == 0) return "?";
    const seq_len = std.unicode.utf8ByteSequenceLength(trimmed[0]) catch return "?";
    if (seq_len == 1) {
        buf[0] = std.ascii.toUpper(trimmed[0]);
        return buf[0..1];
    }
    if (seq_len <= trimmed.len and seq_len <= buf.len) {
        @memcpy(buf[0..seq_len], trimmed[0..seq_len]);
        return buf[0..seq_len];
    }
    return "?";
}

fn cleanIconRelPath(raw_opt: ?[]const u8) ?[]const u8 {
    const raw = raw_opt orelse return null;
    var rel = std.mem.trim(u8, raw, " \t\r\n");
    if (rel.len == 0) return null;

    if (std.mem.startsWith(u8, rel, "icons/") or std.mem.startsWith(u8, rel, "icons\\")) {
        rel = rel["icons/".len..];
    }
    if (rel.len == 0) return null;
    if (rel[0] == '/' or rel[0] == '\\') return null;

    var seg_it = std.mem.splitScalar(u8, rel, '/');
    while (seg_it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
            return null;
        }
        if (std.mem.indexOfScalar(u8, seg, '\\') != null) return null;
        if (std.mem.indexOfScalar(u8, seg, 0) != null) return null;
    }

    return rel;
}

fn extWithoutDot(path: []const u8) ?[]const u8 {
    const base = std.fs.path.basename(path);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return null;
    if (dot + 1 >= base.len) return null;
    return base[dot + 1 ..];
}

fn loadIconDataUri(allocator: Allocator, io: Io, icons_dir: []const u8, rel: []const u8) !?[]u8 {
    if (icons_dir.len == 0) return null;
    const ext = extWithoutDot(rel) orelse return null;
    const mime = icon.mimeTypeForExt(ext) orelse return null;

    var dir = Io.Dir.cwd().openDir(io, icons_dir, .{}) catch return null;
    defer dir.close(io);

    const bytes = dir.readFileAlloc(io, rel, allocator, .limited(max_icon_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer allocator.free(bytes);
    if (bytes.len == 0) return null;

    const b64_len = std.base64.standard.Encoder.calcSize(bytes.len);
    var out: Io.Writer.Allocating = try .initCapacity(allocator, 5 + mime.len + 8 + b64_len);
    errdefer out.deinit();
    const w = &out.writer;
    try w.print("data:{s};base64,", .{mime});
    try std.base64.standard.Encoder.encodeWriter(w, bytes);
    return try out.toOwnedSlice();
}
