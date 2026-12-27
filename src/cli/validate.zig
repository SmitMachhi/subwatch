//! Field-level CLI flag validators and output path resolution.

const std = @import("std");
const rec = @import("../recurrence.zig");
const data = @import("../data.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Diagnostic = rec.Diagnostic;
const Cycle = rec.Cycle;
const Date = rec.Date;
const YearMonth = rec.YearMonth;

pub fn trimAscii(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

pub fn optionalTrimmed(raw: ?[]const u8) ?[]const u8 {
    const val = raw orelse return null;
    const t = trimAscii(val);
    return if (t.len > 0) t else null;
}

pub fn parseIdFlag(allocator: Allocator, raw: []const u8, diag: *Diagnostic) ![]const u8 {
    const trimmed = trimAscii(raw);
    if (!data.validateId(trimmed)) {
        diag.set(
            allocator,
            "Invalid -id \"{s}\". Use letters, numbers, hyphens, or underscores starting with a letter or number.",
            .{raw},
        );
        return error.CliError;
    }
    return trimmed;
}

pub fn parseNameFlag(allocator: Allocator, raw: []const u8, diag: *Diagnostic) ![]const u8 {
    const trimmed = trimAscii(raw);
    if (trimmed.len == 0) {
        diag.set(allocator, "Flag -name must not be empty.", .{});
        return error.CliError;
    }
    return trimmed;
}

pub fn isDecimalDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

pub fn parsePriceFlag(allocator: Allocator, raw: []const u8, diag: *Diagnostic) !f64 {
    const trimmed = trimAscii(raw);
    const valid_shape = blk: {
        if (std.mem.indexOfScalar(u8, trimmed, '.')) |dot| {
            if (std.mem.indexOfScalarPos(u8, trimmed, dot + 1, '.') != null) break :blk false;
            break :blk isDecimalDigits(trimmed[0..dot]) and isDecimalDigits(trimmed[dot + 1 ..]);
        }
        break :blk isDecimalDigits(trimmed);
    };
    if (!valid_shape) {
        diag.set(allocator, "Invalid -price \"{s}\". Expected a non-negative number.", .{raw});
        return error.CliError;
    }
    const num = std.fmt.parseFloat(f64, trimmed) catch {
        diag.set(allocator, "Invalid -price \"{s}\". Expected a non-negative number.", .{raw});
        return error.CliError;
    };
    if (!std.math.isFinite(num) or num < 0.0) {
        diag.set(allocator, "Invalid -price \"{s}\". Expected a non-negative number.", .{raw});
        return error.CliError;
    }
    return num;
}

pub fn parseEveryFlag(allocator: Allocator, raw: []const u8, diag: *Diagnostic) !u32 {
    const trimmed = trimAscii(raw);
    if (!isDecimalDigits(trimmed) or trimmed[0] == '0') {
        diag.set(allocator, "Invalid -every \"{s}\". Expected a positive integer.", .{raw});
        return error.CliError;
    }
    const num = std.fmt.parseInt(u32, trimmed, 10) catch {
        diag.set(allocator, "Invalid -every \"{s}\". Expected a positive integer.", .{raw});
        return error.CliError;
    };
    if (num < 1) {
        diag.set(allocator, "Invalid -every \"{s}\". Expected a positive integer.", .{raw});
        return error.CliError;
    }
    return num;
}

pub fn parseCycleFlag(allocator: Allocator, raw: []const u8, diag: *Diagnostic) !Cycle {
    const trimmed = trimAscii(raw);
    return Cycle.parse(trimmed) orelse {
        diag.set(allocator, "Invalid -cycle \"{s}\". Expected one of: monthly, yearly, weekly, days.", .{raw});
        return error.CliError;
    };
}

pub fn parseCurrencyFlag(allocator: Allocator, tmp: Allocator, raw: []const u8, diag: *Diagnostic) ![]const u8 {
    const trimmed = trimAscii(raw);
    if (trimmed.len != 3) {
        diag.set(allocator, "Invalid -currency \"{s}\". Expected a 3-letter ISO code (e.g. USD, EUR).", .{raw});
        return error.CliError;
    }
    const upper = try tmp.alloc(u8, 3);
    for (trimmed, 0..) |c, i| {
        upper[i] = std.ascii.toUpper(c);
    }
    if (!data.validateCurrency(upper)) {
        diag.set(allocator, "Invalid -currency \"{s}\". Expected a 3-letter ISO code (e.g. USD, EUR).", .{raw});
        return error.CliError;
    }
    return upper;
}

pub fn parseDateFlag(allocator: Allocator, flag_name: []const u8, raw: []const u8, diag: *Diagnostic) !Date {
    const trimmed = trimAscii(raw);
    return rec.parseIsoDate(trimmed) orelse {
        diag.set(allocator, "Invalid {s} \"{s}\". Expected YYYY-MM-DD.", .{ flag_name, raw });
        return error.CliError;
    };
}

pub fn parseMonthFlag(allocator: Allocator, raw: []const u8, diag: *Diagnostic) !YearMonth {
    const trimmed = trimAscii(raw);
    return rec.parseYearMonth(trimmed) orelse {
        diag.set(allocator, "Invalid -month \"{s}\". Expected YYYY-MM.", .{raw});
        return error.CliError;
    };
}

pub fn parseColorFlag(allocator: Allocator, raw: []const u8, diag: *Diagnostic) ![]const u8 {
    const trimmed = trimAscii(raw);
    if (!data.validateColor(trimmed)) {
        diag.set(allocator, "Invalid -color \"{s}\". Expected a hex color like #4285F4.", .{raw});
        return error.CliError;
    }
    return trimmed;
}

pub fn parseAccountEmailFlag(allocator: Allocator, raw: []const u8, diag: *Diagnostic) ![]const u8 {
    const trimmed = trimAscii(raw);
    if (!data.validateEmail(trimmed)) {
        diag.set(allocator, "Invalid -account \"{s}\". Expected an email address (e.g. user@example.com).", .{raw});
        return error.CliError;
    }
    return trimmed;
}

pub fn parseNonEmptyPathFlag(allocator: Allocator, flag_name: []const u8, raw: []const u8, diag: *Diagnostic) ![]const u8 {
    const trimmed = trimAscii(raw);
    if (trimmed.len == 0) {
        diag.set(allocator, "Flag {s} requires a non-empty file path.", .{flag_name});
        return error.CliError;
    }
    return trimmed;
}

pub fn resolveOutputPath(allocator: Allocator, tmp: Allocator, io: Io, raw_path: []const u8, diag: *Diagnostic) ![]const u8 {
    const trimmed = try parseNonEmptyPathFlag(allocator, "-o", raw_path, diag);
    if (std.fs.path.isAbsolute(trimmed)) {
        return trimmed;
    }
    const cwd = std.process.currentPathAlloc(io, tmp) catch |err| {
        diag.set(allocator, "Failed to determine current working directory: {s}", .{@errorName(err)});
        return error.CliError;
    };
    return std.fs.path.resolveAlloc(tmp, &.{ cwd, trimmed });
}
