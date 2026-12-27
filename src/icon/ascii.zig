//! ascii.zig - Case-insensitive ASCII matching and whitespace trimming.
//!
//! Zero allocations, zero external dependencies (`std` only).
//! Handles ASCII case folding and whitespace only (no Unicode normalization).

const std = @import("std");

/// Returns true for ASCII whitespace including form feed (`0x0C`).
pub fn isWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == 0x0C;
}

/// Skips leading ASCII whitespace bytes from `data`.
pub fn trimLeadingWhitespace(data: []const u8) []const u8 {
    var i: usize = 0;
    while (i < data.len and isWhitespace(data[i])) : (i += 1) {}
    return data[i..];
}

/// Returns true if `haystack` starts with `prefix` ignoring ASCII case.
pub fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

/// Finds `needle` in `haystack` at or after `start`, ignoring ASCII case.
pub fn findPosIgnoreCase(haystack: []const u8, start: usize, needle: []const u8) ?usize {
    if (needle.len == 0) return start;
    if (haystack.len < needle.len or start > haystack.len - needle.len) return null;
    var i = start;
    const limit = haystack.len - needle.len;
    while (i <= limit) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) {
            return i;
        }
    }
    return null;
}

/// Returns true if `haystack` contains `needle` ignoring ASCII case.
pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return findPosIgnoreCase(haystack, 0, needle) != null;
}

/// Returns true if the URL path (before `?` or `#`) ends with `suffix`, ignoring ASCII case.
pub fn pathEndsWithIgnoreCase(url: []const u8, suffix: []const u8) bool {
    const end = std.mem.findAny(u8, url, "?#") orelse url.len;
    const path = url[0..end];
    if (path.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(path[path.len - suffix.len ..], suffix);
}
