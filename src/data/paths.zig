//! Data file path resolution and sibling directory/config path helpers.
//!
//! Usage notes:
//! - Precedence: explicit `-data` flag, `XDG_DATA_HOME`, then `HOME`.
//! - Relative `-data` overrides are resolved against the current working directory.

const std = @import("std");
const rec = @import("../recurrence.zig");

const Io = std.Io;
const Diagnostic = rec.Diagnostic;

pub fn resolveDataPath(
    allocator: std.mem.Allocator,
    io: Io,
    override_path: ?[]const u8,
    env_map: *const std.process.Environ.Map,
    diag: *Diagnostic,
) ![]u8 {
    if (override_path) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) {
            diag.set(allocator, "Flag -data requires a non-empty file path.", .{});
            return error.InvalidDataPath;
        }
        if (std.fs.path.isAbsolute(trimmed)) {
            return allocator.dupe(u8, trimmed);
        }
        const cwd = std.process.currentPathAlloc(io, allocator) catch |err| {
            diag.set(allocator, "Failed to determine current working directory: {s}", .{@errorName(err)});
            return error.ResolvePathFailed;
        };
        defer allocator.free(cwd);
        return std.fs.path.resolveAlloc(allocator, &.{ cwd, trimmed });
    }

    if (env_map.get("XDG_DATA_HOME")) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len > 0) {
            return std.fs.path.join(allocator, &.{ trimmed, "subwatch", "subscriptions.json" });
        }
    }

    if (env_map.get("HOME")) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len > 0) {
            return std.fs.path.join(allocator, &.{ trimmed, ".local", "share", "subwatch", "subscriptions.json" });
        }
    }

    diag.set(allocator, "Cannot determine data path: set -data, XDG_DATA_HOME, or HOME.", .{});
    return error.NoDataPath;
}

pub fn dataDir(data_path: []const u8) []const u8 {
    return std.fs.path.dirname(data_path) orelse ".";
}

pub fn iconsDir(allocator: std.mem.Allocator, data_path: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ dataDir(data_path), "icons" });
}

pub fn shotsDir(allocator: std.mem.Allocator, data_path: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ dataDir(data_path), "shots" });
}

pub fn configPath(allocator: std.mem.Allocator, data_path: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ dataDir(data_path), "config.json" });
}
