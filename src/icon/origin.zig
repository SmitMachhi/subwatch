//! origin.zig - Loopback host detection and `http://` loopback origin normalization.
//!
//! Only loopback hosts (`127.0.0.1`, `localhost`, `[::1]`) preserve explicit `http://`
//! origins and skip Tier 2 Google S2 fallback. Non-loopback `http://` inputs fall back
//! to standard hostname normalization (HTTPS upgrade + Google S2 fallback).

const std = @import("std");
const Allocator = std.mem.Allocator;
const ascii = @import("ascii.zig");

pub const HttpLoopbackResult = union(enum) {
    preserved: []u8,
    not_loopback,
    invalid,
};

/// Normalizes `rest` (after `http://`) if its host is loopback (`127.0.0.1`, `localhost`, `[::1]`).
/// Returns `.invalid` if a loopback host carries an invalid `:port`, or `.not_loopback` otherwise.
pub fn normalizeHttpLoopback(allocator: Allocator, rest: []const u8) error{OutOfMemory}!HttpLoopbackResult {
    const authority = if (std.mem.findAny(u8, rest, "/?#")) |idx| rest[0..idx] else rest;
    const parts = splitHostPort(authority) orelse return .not_loopback;
    const host = cleanLoopbackHost(parts.host) orelse return .not_loopback;

    if (parts.port) |port_str| {
        const port = parseValidPort(port_str) orelse return .invalid;
        return .{ .preserved = try std.fmt.allocPrint(allocator, "http://{s}:{d}", .{ host, port }) };
    }
    return .{ .preserved = try std.fmt.allocPrint(allocator, "http://{s}", .{host}) };
}

/// Returns true if `domain` (with optional `http://`/`https://`, `:port`, or path) targets loopback.
pub fn isLoopbackDomain(domain: []const u8) bool {
    var s = std.mem.trim(u8, domain, " \t\r\n");
    if (ascii.startsWithIgnoreCase(s, "http://")) {
        s = s[7..];
    } else if (ascii.startsWithIgnoreCase(s, "https://")) {
        s = s[8..];
    }
    if (std.mem.findAny(u8, s, "/?#")) |idx| s = s[0..idx];
    const parts = splitHostPort(s) orelse return false;
    return cleanLoopbackHost(parts.host) != null;
}

const HostPort = struct {
    host: []const u8,
    port: ?[]const u8,
};

fn splitHostPort(authority: []const u8) ?HostPort {
    if (authority.len == 0) return null;
    if (authority[0] == '[') {
        const close = std.mem.findScalar(u8, authority, ']') orelse return null;
        const host = authority[0 .. close + 1];
        const tail = authority[close + 1 ..];
        if (tail.len == 0) return .{ .host = host, .port = null };
        if (tail[0] != ':') return null;
        return .{ .host = host, .port = tail[1..] };
    }
    if (std.mem.findScalar(u8, authority, ':')) |colon| {
        return .{ .host = authority[0..colon], .port = authority[colon + 1 ..] };
    }
    return .{ .host = authority, .port = null };
}

fn cleanLoopbackHost(raw: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, raw, "[::1]")) return "[::1]";
    const host = std.mem.trimEnd(u8, raw, ".");
    if (std.mem.eql(u8, host, "127.0.0.1")) return "127.0.0.1";
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return "localhost";
    return null;
}

fn parseValidPort(port_str: []const u8) ?u16 {
    if (port_str.len == 0) return null;
    for (port_str) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    const port = std.fmt.parseInt(u16, port_str, 10) catch return null;
    return if (port >= 1) port else null;
}
