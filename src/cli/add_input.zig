//! Flag requirement check and typed input parsing for the `-add` CLI action.

const std = @import("std");
const rec = @import("../recurrence.zig");
const data = @import("../data.zig");
const spec = @import("spec.zig");
const validate = @import("validate.zig");
const query = @import("query.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Diagnostic = rec.Diagnostic;
const Cycle = rec.Cycle;
const Flag = spec.Flag;
const ParsedArgs = spec.ParsedArgs;

const add_required_flags = [_]Flag{
    .id, .name, .price, .cycle, .next, .account,
};

pub const AddInput = struct {
    id: []const u8,
    name: []const u8,
    price: f64,
    currency: []const u8,
    cycle: Cycle,
    interval_days: ?u32,
    next_charge: []const u8,
    account: []const u8,
    explicit_color: ?[]const u8,
    explicit_icon: ?[]const u8,
    domain: ?[]const u8,
    data_path: []const u8,
    icons_dir: []const u8,
};

fn requireAddFlags(tmp: Allocator, parsed: *const ParsedArgs, diag: *Diagnostic) !void {
    var missing: std.ArrayList([]const u8) = .empty;
    for (add_required_flags) |flag| {
        if (parsed.get(flag) == null) {
            try missing.append(tmp, flag.flagName());
        }
    }
    if (missing.items.len > 0) {
        const joined = try std.mem.join(tmp, ", ", missing.items);
        diag.set(tmp, "Missing required flag(s) for -add: {s}.", .{joined});
        return error.CliError;
    }
}

fn parseIntervalDays(tmp: Allocator, cycle: Cycle, raw_every: ?[]const u8, diag: *Diagnostic) !?u32 {
    if (cycle == .days) {
        const raw = raw_every orelse {
            diag.set(tmp, "Flag -every is required when -cycle is \"days\".", .{});
            return error.CliError;
        };
        return try validate.parseEveryFlag(tmp, raw, diag);
    }
    if (raw_every != null) {
        diag.set(tmp, "Flag -every is only valid when -cycle is \"days\".", .{});
        return error.CliError;
    }
    return null;
}

fn resolveCurrency(
    tmp: Allocator,
    io: Io,
    data_path: []const u8,
    raw_currency: ?[]const u8,
    diag: *Diagnostic,
) ![]const u8 {
    var cfg = try data.loadConfig(tmp, io, data_path, diag);
    defer cfg.deinit(tmp);
    if (raw_currency) |c| return try validate.parseCurrencyFlag(tmp, tmp, c, diag);
    return cfg.currency orelse query.default_currency_fallback;
}

pub fn parse(
    tmp: Allocator,
    io: Io,
    parsed: *const ParsedArgs,
    env_map: *const std.process.Environ.Map,
    diag: *Diagnostic,
) !AddInput {
    try requireAddFlags(tmp, parsed, diag);

    const id = try validate.parseIdFlag(tmp, parsed.get(.id).?, diag);
    const name = try validate.parseNameFlag(tmp, parsed.get(.name).?, diag);
    const price = try validate.parsePriceFlag(tmp, parsed.get(.price).?, diag);
    const cycle = try validate.parseCycleFlag(tmp, parsed.get(.cycle).?, diag);
    const next_date = try validate.parseDateFlag(tmp, "-next", parsed.get(.next).?, diag);
    const next_buf = rec.formatIsoDate(next_date);
    const next_charge = try tmp.dupe(u8, next_buf[0..]);
    const account = try validate.parseAccountEmailFlag(tmp, parsed.get(.account).?, diag);
    const interval_days = try parseIntervalDays(tmp, cycle, parsed.get(.every), diag);

    const explicit_color: ?[]const u8 = if (parsed.get(.color)) |c| try validate.parseColorFlag(tmp, c, diag) else null;
    const explicit_icon: ?[]const u8 = if (parsed.get(.icon)) |ic| validate.trimAscii(ic) else null;
    const data_path = try data.resolveDataPath(tmp, io, parsed.get(.data), env_map, diag);
    const icons_dir = try data.iconsDir(tmp, data_path);
    const currency = try resolveCurrency(tmp, io, data_path, parsed.get(.currency), diag);

    return .{
        .id = id,
        .name = name,
        .price = price,
        .currency = currency,
        .cycle = cycle,
        .interval_days = interval_days,
        .next_charge = next_charge,
        .account = account,
        .explicit_color = explicit_color,
        .explicit_icon = explicit_icon,
        .domain = validate.optionalTrimmed(parsed.get(.domain)),
        .data_path = data_path,
        .icons_dir = icons_dir,
    };
}
