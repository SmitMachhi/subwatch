//! Single-dash CLI argument parser with dual-purpose `-icon` handling.

const std = @import("std");
const rec = @import("../recurrence.zig");
const spec = @import("spec.zig");

const Allocator = std.mem.Allocator;
const Diagnostic = rec.Diagnostic;
const Action = spec.Action;
const Flag = spec.Flag;
const ParsedArgs = spec.ParsedArgs;

const SeenFlags = struct {
    order: [spec.flag_count]Flag = undefined,
    len: usize = 0,
    set: [spec.flag_count]bool = @splat(false),

    fn record(self: *SeenFlags, allocator: Allocator, flag: Flag, token: []const u8, diag: *Diagnostic) !void {
        const idx = @intFromEnum(flag);
        if (self.set[idx]) {
            diag.set(allocator, "Duplicate flag: {s}.", .{token});
            return error.CliError;
        }
        self.set[idx] = true;
        self.order[self.len] = flag;
        self.len += 1;
    }
};

fn argvContains(args: []const []const u8, needle: []const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, needle)) return true;
    }
    return false;
}

fn readFlagValue(
    allocator: Allocator,
    args: []const []const u8,
    index: usize,
    flag_name: []const u8,
    diag: *Diagnostic,
) ![]const u8 {
    if (index + 1 >= args.len) {
        diag.set(allocator, "Flag {s} requires a value.", .{flag_name});
        return error.CliError;
    }
    const next = args[index + 1];
    if (spec.isKnownToken(next)) {
        diag.set(allocator, "Flag {s} requires a value (got flag \"{s}\").", .{ flag_name, next });
        return error.CliError;
    }
    return next;
}

fn parseIconToken(
    allocator: Allocator,
    args: []const []const u8,
    index: usize,
    has_mutating_action: bool,
    actions: *std.ArrayList(Action),
    seen: *SeenFlags,
    parsed: *ParsedArgs,
    diag: *Diagnostic,
) !usize {
    if (!has_mutating_action) {
        try actions.append(allocator, .icon);
        return index;
    }
    const token = args[index];
    const val = try readFlagValue(allocator, args, index, token, diag);
    try seen.record(allocator, .icon, token, diag);
    parsed.setValue(.icon, val);
    return index + 1;
}

fn parseFlagToken(
    allocator: Allocator,
    args: []const []const u8,
    index: usize,
    flag: Flag,
    seen: *SeenFlags,
    parsed: *ParsedArgs,
    diag: *Diagnostic,
) !usize {
    const token = args[index];
    if (flag.isBool()) {
        try seen.record(allocator, flag, token, diag);
        parsed.json = true;
        return index;
    }
    const val = try readFlagValue(allocator, args, index, token, diag);
    try seen.record(allocator, flag, token, diag);
    parsed.setValue(flag, val);
    return index + 1;
}

fn finalizeAction(
    allocator: Allocator,
    actions: []const Action,
    seen: *const SeenFlags,
    parsed: *ParsedArgs,
    diag: *Diagnostic,
) !void {
    if (actions.len == 0) {
        diag.set(
            allocator,
            "Missing action. Specify one of: -list, -add, -set, -rm, -due, -html, -shot, -icon, -init, -h.",
            .{},
        );
        return error.CliError;
    }
    if (actions.len > 1) {
        var list_buf: std.ArrayList(u8) = .empty;
        defer list_buf.deinit(allocator);
        for (actions, 0..) |a, idx| {
            if (idx > 0) try list_buf.appendSlice(allocator, ", ");
            try list_buf.appendSlice(allocator, a.flagName());
        }
        diag.set(allocator, "Multiple actions specified ({s}). Choose exactly one.", .{list_buf.items});
        return error.CliError;
    }

    parsed.action = actions[0];
    for (seen.order[0..seen.len]) |flag| {
        if (!spec.isAllowedFlag(parsed.action, flag)) {
            diag.set(
                allocator,
                "Flag {s} is not valid with {s}.",
                .{ flag.flagName(), parsed.action.flagName() },
            );
            return error.CliError;
        }
    }
}

pub fn parseArgs(allocator: Allocator, args: []const []const u8, diag: *Diagnostic) !ParsedArgs {
    var actions: std.ArrayList(Action) = .empty;
    defer actions.deinit(allocator);

    var seen: SeenFlags = .{};
    var parsed: ParsedArgs = .{ .action = .help };
    const has_mutating_action = argvContains(args, "-add") or argvContains(args, "-set");

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const token = args[i];
        if (std.mem.eql(u8, token, "-icon")) {
            i = try parseIconToken(allocator, args, i, has_mutating_action, &actions, &seen, &parsed, diag);
            continue;
        }
        if (Action.fromToken(token)) |action| {
            try actions.append(allocator, action);
            continue;
        }
        if (Flag.fromToken(token)) |flag| {
            i = try parseFlagToken(allocator, args, i, flag, &seen, &parsed, diag);
            continue;
        }
        if (std.mem.startsWith(u8, token, "-")) {
            diag.set(allocator, "Unknown flag: {s}", .{token});
            return error.CliError;
        }
        diag.set(allocator, "Unexpected argument: {s}", .{token});
        return error.CliError;
    }

    try finalizeAction(allocator, actions.items, &seen, &parsed, diag);
    return parsed;
}
