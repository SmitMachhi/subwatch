//! Parser for the `-remind` CLI flag.

const std = @import("std");
const rec = @import("../recurrence.zig");
const validate = @import("validate.zig");

const Allocator = std.mem.Allocator;
const Diagnostic = rec.Diagnostic;

fn parseRemindToken(allocator: Allocator, raw_tok: []const u8, diag: *Diagnostic) !u16 {
    const tok = validate.trimAscii(raw_tok);
    if (tok.len == 0 or !validate.isDecimalDigits(tok)) {
        diag.set(
            allocator,
            "Invalid -remind value: expected comma-separated integers between 0 and {d}.",
            .{rec.max_remind_days},
        );
        return error.CliError;
    }
    const days = std.fmt.parseInt(u16, tok, 10) catch {
        diag.set(
            allocator,
            "Invalid -remind value: expected comma-separated integers between 0 and {d}.",
            .{rec.max_remind_days},
        );
        return error.CliError;
    };
    if (days > rec.max_remind_days) {
        diag.set(allocator, "-remind values must be between 0 and {d}.", .{rec.max_remind_days});
        return error.CliError;
    }
    return days;
}

pub fn parseRemindFlag(allocator: Allocator, raw: []const u8, diag: *Diagnostic) ![]u16 {
    const trimmed = validate.trimAscii(raw);
    if (trimmed.len == 0) {
        return try allocator.alloc(u16, 0);
    }

    var list: std.ArrayList(u16) = .empty;
    defer list.deinit(allocator);

    var it = std.mem.splitScalar(u8, trimmed, ',');
    while (it.next()) |raw_tok| {
        try list.append(allocator, try parseRemindToken(allocator, raw_tok, diag));
    }

    const deduped = rec.sortAndDedupeRemind(list.items);
    return try allocator.dupe(u16, deduped);
}
