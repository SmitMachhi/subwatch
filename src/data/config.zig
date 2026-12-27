//! Sibling `config.json` loading and validation.
//!
//! Usage notes:
//! - Missing `config.json` returns an empty `Config{}` without error.
//! - Call `Config.deinit(allocator)` to release owned fields.

const std = @import("std");
const rec = @import("../recurrence.zig");
const paths = @import("paths.zig");
const schema = @import("schema.zig");

const Io = std.Io;
const Diagnostic = rec.Diagnostic;

const max_config_bytes: usize = 1 * 1024 * 1024;

pub const Config = struct {
    timezone: ?[]u8 = null,
    currency: ?[]u8 = null,
    remind: ?[]u16 = null,

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        if (self.timezone) |tz| {
            allocator.free(tz);
            self.timezone = null;
        }
        if (self.currency) |cur| {
            allocator.free(cur);
            self.currency = null;
        }
        if (self.remind) |r| {
            allocator.free(r);
            self.remind = null;
        }
    }
};

fn parseOptionalTrimmedString(
    allocator: std.mem.Allocator,
    obj: std.json.ObjectMap,
    key: []const u8,
    cfg_path: []const u8,
    diag: *Diagnostic,
) !?[]const u8 {
    const val = obj.get(key) orelse return null;
    if (val == .null) return null;
    if (val != .string) {
        diag.set(allocator, "Invalid {s} in {s}: expected a string.", .{ key, cfg_path });
        return error.InvalidConfig;
    }
    const trimmed = std.mem.trim(u8, val.string, " \t\r\n");
    if (trimmed.len == 0) return null;
    return trimmed;
}

fn parseOptionalRemind(
    allocator: std.mem.Allocator,
    obj: std.json.ObjectMap,
    cfg_path: []const u8,
    diag: *Diagnostic,
) !?[]u16 {
    const val = obj.get("remind") orelse return null;
    if (val == .null) return null;
    if (val != .array) {
        diag.set(allocator, "Invalid config ({s}): \"remind\" must be an array of integers between 0 and {d}.", .{ cfg_path, rec.max_remind_days });
        return error.InvalidConfig;
    }
    if (val.array.items.len == 0) {
        return try allocator.alloc(u16, 0);
    }

    const tmp = try allocator.alloc(u16, val.array.items.len);
    defer allocator.free(tmp);

    for (val.array.items, 0..) |item, i| {
        if (item != .integer or item.integer < 0 or item.integer > rec.max_remind_days) {
            diag.set(allocator, "Invalid config ({s}): \"remind\" entries must be integers between 0 and {d}.", .{ cfg_path, rec.max_remind_days });
            return error.InvalidConfig;
        }
        tmp[i] = @intCast(item.integer);
    }

    const deduped = rec.sortAndDedupeRemind(tmp);
    return try allocator.dupe(u16, deduped);
}

fn parseConfigFields(
    allocator: std.mem.Allocator,
    obj: std.json.ObjectMap,
    cfg_path: []const u8,
    diag: *Diagnostic,
) !Config {
    var cfg: Config = .{};
    errdefer cfg.deinit(allocator);

    if (try parseOptionalTrimmedString(allocator, obj, "timezone", cfg_path, diag)) |tz| {
        cfg.timezone = try allocator.dupe(u8, tz);
    }

    if (try parseOptionalTrimmedString(allocator, obj, "currency", cfg_path, diag)) |cur| {
        if (!schema.validateCurrency(cur)) {
            diag.set(allocator, "Invalid currency in {s}: expected a 3-letter uppercase ISO code (e.g. CAD).", .{cfg_path});
            return error.InvalidConfig;
        }
        cfg.currency = try allocator.dupe(u8, cur);
    }

    cfg.remind = try parseOptionalRemind(allocator, obj, cfg_path, diag);

    return cfg;
}

pub fn loadConfig(
    allocator: std.mem.Allocator,
    io: Io,
    data_path: []const u8,
    diag: *Diagnostic,
) !Config {
    const cfg_path = try paths.configPath(allocator, data_path);
    defer allocator.free(cfg_path);

    const bytes = Io.Dir.cwd().readFileAlloc(io, cfg_path, allocator, .limited(max_config_bytes)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => {
            diag.set(allocator, "Failed to read {s}: {s}", .{ cfg_path, @errorName(err) });
            return error.ReadFailed;
        },
    };
    defer allocator.free(bytes);

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch |err| {
        diag.set(allocator, "Invalid JSON in {s}: {s}", .{ cfg_path, @errorName(err) });
        return error.InvalidJson;
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        diag.set(allocator, "{s} must contain a JSON object.", .{cfg_path});
        return error.InvalidConfig;
    }

    return parseConfigFields(allocator, parsed.value.object, cfg_path, diag);
}
