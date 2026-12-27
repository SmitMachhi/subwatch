//! View-query resolution shared by -list, -due, -html, and -shot.

const std = @import("std");
const rec = @import("../recurrence.zig");
const data = @import("../data.zig");
const validate = @import("validate.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Diagnostic = rec.Diagnostic;
const Subscription = rec.Subscription;
const Date = rec.Date;

pub const default_currency_fallback = "USD";

pub fn resolveTodayFromConfig(
    tmp: Allocator,
    io: Io,
    cfg: *const data.Config,
    env_map: *const std.process.Environ.Map,
    now_sec: i64,
    stderr: *Io.Writer,
) !Date {
    const tz_name = try rec.resolveTimezone(tmp, io, cfg.timezone, env_map.get("TZ"));
    const res = rec.todayInTimezone(tmp, io, tz_name, now_sec);
    if (res.fell_back_to_utc) {
        stderr.print("Warning: Timezone \"{s}\" could not be loaded; falling back to UTC.\n", .{tz_name}) catch {};
    }
    return res.date;
}

pub fn resolveAccountFilter(
    allocator: Allocator,
    tmp: Allocator,
    subs: []const Subscription,
    raw_query: ?[]const u8,
    diag: *Diagnostic,
) !?[]const u8 {
    const raw = raw_query orelse return null;
    const trimmed = validate.trimAscii(raw);
    if (trimmed.len == 0) {
        diag.set(allocator, "Flag -account requires a non-empty value.", .{});
        return error.CliError;
    }
    const accounts = try rec.orderedAccounts(tmp, subs);
    return switch (rec.resolveAccountQuery(trimmed, accounts)) {
        .all => null,
        .matched => |acct| acct,
        .ambiguous => {
            diag.set(allocator, "Ambiguous -account \"{s}\". Specify the full email address.", .{trimmed});
            return error.CliError;
        },
        .unknown => {
            if (accounts.len > 0) {
                const joined = try std.mem.join(tmp, ", ", accounts);
                diag.set(allocator, "Unknown -account \"{s}\". Known accounts: {s} (or \"all\").", .{ trimmed, joined });
            } else {
                diag.set(allocator, "Unknown -account \"{s}\". Known accounts: none (or \"all\").", .{trimmed});
            }
            return error.CliError;
        },
    };
}

pub fn validateHighlight(
    allocator: Allocator,
    subs: []const Subscription,
    raw_highlight: ?[]const u8,
    resolved_account: ?[]const u8,
    diag: *Diagnostic,
) !?[]const u8 {
    const raw = raw_highlight orelse return null;
    const trimmed = validate.trimAscii(raw);
    if (trimmed.len == 0) {
        diag.set(allocator, "Flag -highlight requires a non-empty subscription id.", .{});
        return error.CliError;
    }
    for (subs) |sub| {
        if (std.mem.eql(u8, sub.id, trimmed)) {
            if (resolved_account) |acct| {
                if (!std.ascii.eqlIgnoreCase(rec.normalizeAccount(sub.account), acct)) {
                    diag.set(allocator, "Subscription \"{s}\" does not belong to account \"{s}\".", .{ trimmed, acct });
                    return error.CliError;
                }
            }
            return trimmed;
        }
    }
    diag.set(allocator, "Unknown -highlight id \"{s}\".", .{trimmed});
    return error.CliError;
}
