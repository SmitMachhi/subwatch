//! Flag-based CLI parser and command dispatcher for SubWatch v2.
//!
//! Usage notes:
//! - Depends only on `std` and the internal modules (`recurrence.zig`,
//!   `data.zig`, `icon.zig`, `render.zig`).
//! - Zero global mutable state. Call `run` with an explicit allocator,
//!   `std.Io`, argument slice (excluding `argv[0]`), environment map, and
//!   stdout/stderr writers. The caller flushes stdout/stderr if desired;
//!   `run` flushes writers before returning so errors and output appear promptly.
//! - Returns `0` on success (including warnings written to stderr) and `1` on
//!   any CLI, validation, data, lock, icon, HTML, or screenshot error.
//!
//! Honest limits:
//! - Accepts single-dash flags only (`-list`, `-month 2027-02`); `--flag` and
//!   `--flag=value` are rejected as unknown flags.
//! - `-icon` is dual-purpose: treated as a value flag whenever `-add` or `-set`
//!   appears anywhere in `args`, and as an action otherwise.
//! - Non-interactive; does not prompt on stdin.
//! - Totals sum raw numeric prices without FX conversion when currencies mix.
//! - Write locking (`data.zig`) relies on `O_EXCL` on local filesystems,
//!   single-host PID liveness checks, and a 10s stale threshold for corrupt
//!   lock files.
//! - Icon lookup runs `site -> google -> letter` outside the data lock.
//! - Unknown or missing timezone data falls back to UTC with a warning on
//!   stderr when the current date must be derived from the clock.

const std = @import("std");
const rec = @import("recurrence.zig");
const data = @import("data.zig");
const icon = @import("icon.zig");
const render = @import("render.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Diagnostic = rec.Diagnostic;
const Subscription = rec.Subscription;
const Cycle = rec.Cycle;
const Date = rec.Date;
const YearMonth = rec.YearMonth;

const default_icon_timeout_ms: u64 = 7_000;
const default_currency_fallback = "USD";

const help_text =
    \\subwatch - flag-based CLI for SubWatch v2
    \\
    \\Usage (choose exactly one action):
    \\  subwatch -list [-account <email|local|all>] [-month YYYY-MM] [-json] [-data <path>]
    \\  subwatch -add -id <slug> -name <name> -price <num> -cycle <monthly|yearly|weekly|days> [-every <int>] -next <YYYY-MM-DD> -account <email> [-currency <code>] [-domain <host>] [-icon <path>] [-color <#hex>] [-json] [-data <path>]
    \\  subwatch -set -id <slug> [-name ...] [-price ...] [-currency ...] [-cycle ...] [-every ...] [-next ...] [-account ...] [-icon ...] [-color ...] [-json] [-data <path>]
    \\  subwatch -rm -id <slug> [-json] [-data <path>]
    \\  subwatch -due [-date YYYY-MM-DD] [-account <email|local|all>] [-json] [-data <path>]
    \\  subwatch -html [-highlight <id>] [-month YYYY-MM] [-account <email|local|all>] [-today YYYY-MM-DD] [-o <out.html>] [-data <path>]
    \\  subwatch -shot [-highlight <id>] [-month YYYY-MM] [-account <email|local|all>] [-today YYYY-MM-DD] [-o <out.png>] [-browser <path>] [-data <path>]
    \\  subwatch -icon -id <slug> [-domain <host>] [-name <name>] [-json] [-data <path>]
    \\  subwatch -init [-data <path>] [-json]
    \\  subwatch -h
    \\
    \\Behavior & limits:
    \\  - Default data path: $XDG_DATA_HOME/subwatch/subscriptions.json (fallback ~/.local/share/subwatch/subscriptions.json).
    \\  - Optional config.json next to the data file sets "timezone" and "currency".
    \\  - Timezone resolution: config.json -> $TZ -> system timezone -> UTC (warns on stderr if falling back to UTC).
    \\  - Default currency when config.json omits "currency": USD.
    \\  - -list/-due/-html/-shot fail on unknown -account or -highlight values; -account accepts full email, unambiguous local part (case-insensitive), or "all".
    \\  - -add/-set require an email-shaped -account and warn on stderr if the email is new.
    \\  - -add fetches a local icon outside the lock (site -> google -> letter); fetch failures warn and save without an icon.
    \\  - -icon refreshes an existing subscription's icon (fails if -id is unknown or lookup/save fails).
    \\  - -rm deletes the row's icon file only if no remaining subscription references it.
    \\  - -html generates a self-contained static HTML document with no JavaScript (stdout if -o is omitted).
    \\  - -shot renders static HTML in local headless Chromium/Chrome (use -browser <path> or SUBWATCH_BROWSER to override PATH discovery).
    \\  - Writes validate the entire JSON file, perform icon network lookup outside the lock, then hold an exclusive
    \\    sibling lock (<data>.lock, ~5s wait) across re-read -> re-validate -> mutate -> atomic write.
    \\  - Lock limits: O_EXCL atomicity requires a local filesystem (not guaranteed on some network filesystems like NFS),
    \\    stale recovery uses single-host PID checks (PID reuse can look live), and corrupt locks wait 10s before recovery.
    \\  - Default output is human-readable; pass -json for machine-readable JSON where supported.
    \\
;

const Action = enum {
    list,
    add,
    set,
    rm,
    due,
    html,
    shot,
    icon,
    init,
    help,

    fn flagName(self: Action) []const u8 {
        return switch (self) {
            .list => "-list",
            .add => "-add",
            .set => "-set",
            .rm => "-rm",
            .due => "-due",
            .html => "-html",
            .shot => "-shot",
            .icon => "-icon",
            .init => "-init",
            .help => "-h",
        };
    }

    fn fromToken(tok: []const u8) ?Action {
        inline for (@typeInfo(Action).@"enum".field_values) |v| {
            const a: Action = @fromBackingInt(v);
            if (std.mem.eql(u8, tok, a.flagName())) return a;
        }
        return null;
    }
};

const Flag = enum {
    json,
    id,
    name,
    price,
    currency,
    cycle,
    every,
    next,
    account,
    domain,
    icon,
    color,
    month,
    date,
    today,
    highlight,
    o,
    browser,
    data,

    fn flagName(self: Flag) []const u8 {
        return switch (self) {
            .json => "-json",
            .id => "-id",
            .name => "-name",
            .price => "-price",
            .currency => "-currency",
            .cycle => "-cycle",
            .every => "-every",
            .next => "-next",
            .account => "-account",
            .domain => "-domain",
            .icon => "-icon",
            .color => "-color",
            .month => "-month",
            .date => "-date",
            .today => "-today",
            .highlight => "-highlight",
            .o => "-o",
            .browser => "-browser",
            .data => "-data",
        };
    }

    fn isBool(self: Flag) bool {
        return self == .json;
    }

    fn fromToken(tok: []const u8) ?Flag {
        inline for (@typeInfo(Flag).@"enum".field_values) |v| {
            const fl: Flag = @fromBackingInt(v);
            if (std.mem.eql(u8, tok, fl.flagName())) return fl;
        }
        return null;
    }
};

const flag_count = @typeInfo(Flag).@"enum".field_names.len;

const ParsedArgs = struct {
    action: Action,
    json: bool = false,
    values: [flag_count]?[]const u8 = @splat(null),

    fn get(self: *const ParsedArgs, flag: Flag) ?[]const u8 {
        return self.values[@intFromEnum(flag)];
    }

    fn setValue(self: *ParsedArgs, flag: Flag, val: []const u8) void {
        self.values[@intFromEnum(flag)] = val;
    }
};

const set_field_flags = [_]Flag{
    .name, .price, .currency, .cycle, .every, .next, .account, .icon, .color,
};

const set_field_names = "-name, -price, -currency, -cycle, -every, -next, -account, -icon, -color";

const add_required_flags = [_]Flag{
    .id, .name, .price, .cycle, .next, .account,
};

fn isAllowedFlag(action: Action, flag: Flag) bool {
    return switch (action) {
        .help => false,
        .init => switch (flag) {
            .data, .json => true,
            else => false,
        },
        .list => switch (flag) {
            .account, .month, .json, .data => true,
            else => false,
        },
        .due => switch (flag) {
            .date, .account, .json, .data => true,
            else => false,
        },
        .add => switch (flag) {
            .id, .name, .price, .currency, .cycle, .every, .next, .account, .domain, .icon, .color, .json, .data => true,
            else => false,
        },
        .set => switch (flag) {
            .id, .name, .price, .currency, .cycle, .every, .next, .account, .icon, .color, .json, .data => true,
            else => false,
        },
        .rm => switch (flag) {
            .id, .json, .data => true,
            else => false,
        },
        .icon => switch (flag) {
            .id, .name, .domain, .json, .data => true,
            else => false,
        },
        .html => switch (flag) {
            .highlight, .month, .account, .today, .o, .data => true,
            else => false,
        },
        .shot => switch (flag) {
            .highlight, .month, .account, .today, .o, .browser, .data => true,
            else => false,
        },
    };
}

fn isKnownToken(tok: []const u8) bool {
    return Action.fromToken(tok) != null or Flag.fromToken(tok) != null;
}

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
    if (isKnownToken(next)) {
        diag.set(allocator, "Flag {s} requires a value (got flag \"{s}\").", .{ flag_name, next });
        return error.CliError;
    }
    return next;
}

fn parseArgs(allocator: Allocator, args: []const []const u8, diag: *Diagnostic) !ParsedArgs {
    var actions: std.ArrayList(Action) = .empty;
    defer actions.deinit(allocator);

    var seen_order: [flag_count]Flag = undefined;
    var seen_len: usize = 0;
    var seen_set: [flag_count]bool = @splat(false);

    var parsed: ParsedArgs = .{ .action = .help };
    const has_mutating_action = argvContains(args, "-add") or argvContains(args, "-set");

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const token = args[i];

        if (std.mem.eql(u8, token, "-icon")) {
            if (has_mutating_action) {
                const val = try readFlagValue(allocator, args, i, token, diag);
                const idx = @intFromEnum(Flag.icon);
                if (seen_set[idx]) {
                    diag.set(allocator, "Duplicate flag: {s}.", .{token});
                    return error.CliError;
                }
                seen_set[idx] = true;
                seen_order[seen_len] = .icon;
                seen_len += 1;
                parsed.setValue(.icon, val);
                i += 1;
                continue;
            }
            try actions.append(allocator, .icon);
            continue;
        }

        if (Action.fromToken(token)) |action| {
            try actions.append(allocator, action);
            continue;
        }

        if (Flag.fromToken(token)) |flag| {
            const idx = @intFromEnum(flag);
            if (flag.isBool()) {
                if (seen_set[idx]) {
                    diag.set(allocator, "Duplicate flag: {s}.", .{token});
                    return error.CliError;
                }
                seen_set[idx] = true;
                seen_order[seen_len] = flag;
                seen_len += 1;
                parsed.json = true;
                continue;
            }
            const val = try readFlagValue(allocator, args, i, token, diag);
            if (seen_set[idx]) {
                diag.set(allocator, "Duplicate flag: {s}.", .{token});
                return error.CliError;
            }
            seen_set[idx] = true;
            seen_order[seen_len] = flag;
            seen_len += 1;
            parsed.setValue(flag, val);
            i += 1;
            continue;
        }

        if (std.mem.startsWith(u8, token, "-")) {
            diag.set(allocator, "Unknown flag: {s}", .{token});
            return error.CliError;
        }
        diag.set(allocator, "Unexpected argument: {s}", .{token});
        return error.CliError;
    }

    if (actions.items.len == 0) {
        diag.set(
            allocator,
            "Missing action. Specify one of: -list, -add, -set, -rm, -due, -html, -shot, -icon, -init, -h.",
            .{},
        );
        return error.CliError;
    }
    if (actions.items.len > 1) {
        var list_buf: std.ArrayList(u8) = .empty;
        defer list_buf.deinit(allocator);
        for (actions.items, 0..) |a, idx| {
            if (idx > 0) try list_buf.appendSlice(allocator, ", ");
            try list_buf.appendSlice(allocator, a.flagName());
        }
        diag.set(allocator, "Multiple actions specified ({s}). Choose exactly one.", .{list_buf.items});
        return error.CliError;
    }

    parsed.action = actions.items[0];
    for (seen_order[0..seen_len]) |flag| {
        if (!isAllowedFlag(parsed.action, flag)) {
            diag.set(
                allocator,
                "Flag {s} is not valid with {s}.",
                .{ flag.flagName(), parsed.action.flagName() },
            );
            return error.CliError;
        }
    }

    return parsed;
}

// ---------------------------------------------------------------------------
// Public entry point
// ---------------------------------------------------------------------------

pub fn run(
    allocator: Allocator,
    io: Io,
    args: []const []const u8,
    env_map: *const std.process.Environ.Map,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) u8 {
    const now_sec: i64 = Io.Clock.real.now(io).toSeconds();
    return runWithNow(allocator, io, args, env_map, now_sec, stdout, stderr);
}

fn runWithNow(
    allocator: Allocator,
    io: Io,
    args: []const []const u8,
    env_map: *const std.process.Environ.Map,
    now_sec: i64,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const tmp = arena.allocator();

    var diag: Diagnostic = .{};
    defer diag.deinit(tmp);

    dispatch(allocator, tmp, io, args, env_map, now_sec, stdout, stderr, &diag) catch |err| {
        const msg = diag.message orelse @errorName(err);
        stderr.print("Error: {s}\n", .{msg}) catch {};
        stderr.flush() catch {};
        return 1;
    };

    stdout.flush() catch |err| {
        stderr.print("Error: Failed to write output: {s}\n", .{@errorName(err)}) catch {};
        stderr.flush() catch {};
        return 1;
    };
    stderr.flush() catch {};
    return 0;
}

fn dispatch(
    fetch_gpa: Allocator,
    tmp: Allocator,
    io: Io,
    args: []const []const u8,
    env_map: *const std.process.Environ.Map,
    now_sec: i64,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    diag: *Diagnostic,
) !void {
    const parsed = try parseArgs(tmp, args, diag);

    switch (parsed.action) {
        .help => try stdout.writeAll(help_text),
        .init => try handleInit(tmp, io, &parsed, env_map, stdout, diag),
        .list => try handleList(tmp, io, &parsed, env_map, now_sec, stdout, stderr, diag),
        .due => try handleDue(tmp, io, &parsed, env_map, now_sec, stdout, stderr, diag),
        .add => try handleAdd(fetch_gpa, tmp, io, &parsed, env_map, stdout, stderr, diag),
        .set => try handleSet(tmp, io, &parsed, env_map, stdout, stderr, diag),
        .rm => try handleRm(tmp, io, &parsed, env_map, stdout, diag),
        .icon => try handleIcon(fetch_gpa, tmp, io, &parsed, env_map, stdout, diag),
        .html => try handleHtml(tmp, io, &parsed, env_map, now_sec, stdout, stderr, diag),
        .shot => try handleShot(tmp, io, &parsed, env_map, now_sec, stdout, stderr, diag),
    }
}

// ---------------------------------------------------------------------------
// Validators & shared helpers
// ---------------------------------------------------------------------------

fn trimAscii(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn parseIdFlag(allocator: Allocator, raw: []const u8, diag: *Diagnostic) ![]const u8 {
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

fn parseNameFlag(allocator: Allocator, raw: []const u8, diag: *Diagnostic) ![]const u8 {
    const trimmed = trimAscii(raw);
    if (trimmed.len == 0) {
        diag.set(allocator, "Flag -name must not be empty.", .{});
        return error.CliError;
    }
    return trimmed;
}

fn isDecimalDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn parsePriceFlag(allocator: Allocator, raw: []const u8, diag: *Diagnostic) !f64 {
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

fn parseEveryFlag(allocator: Allocator, raw: []const u8, diag: *Diagnostic) !u32 {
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

fn parseCycleFlag(allocator: Allocator, raw: []const u8, diag: *Diagnostic) !Cycle {
    const trimmed = trimAscii(raw);
    return Cycle.parse(trimmed) orelse {
        diag.set(allocator, "Invalid -cycle \"{s}\". Expected one of: monthly, yearly, weekly, days.", .{raw});
        return error.CliError;
    };
}

fn parseCurrencyFlag(allocator: Allocator, tmp: Allocator, raw: []const u8, diag: *Diagnostic) ![]const u8 {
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

fn parseDateFlag(allocator: Allocator, flag_name: []const u8, raw: []const u8, diag: *Diagnostic) !Date {
    const trimmed = trimAscii(raw);
    return rec.parseIsoDate(trimmed) orelse {
        diag.set(allocator, "Invalid {s} \"{s}\". Expected YYYY-MM-DD.", .{ flag_name, raw });
        return error.CliError;
    };
}

fn parseMonthFlag(allocator: Allocator, raw: []const u8, diag: *Diagnostic) !YearMonth {
    const trimmed = trimAscii(raw);
    return rec.parseYearMonth(trimmed) orelse {
        diag.set(allocator, "Invalid -month \"{s}\". Expected YYYY-MM.", .{raw});
        return error.CliError;
    };
}

fn parseColorFlag(allocator: Allocator, raw: []const u8, diag: *Diagnostic) ![]const u8 {
    const trimmed = trimAscii(raw);
    if (!data.validateColor(trimmed)) {
        diag.set(allocator, "Invalid -color \"{s}\". Expected a hex color like #4285F4.", .{raw});
        return error.CliError;
    }
    return trimmed;
}

fn parseAccountEmailFlag(allocator: Allocator, raw: []const u8, diag: *Diagnostic) ![]const u8 {
    const trimmed = trimAscii(raw);
    if (!data.validateEmail(trimmed)) {
        diag.set(allocator, "Invalid -account \"{s}\". Expected an email address (e.g. user@example.com).", .{raw});
        return error.CliError;
    }
    return trimmed;
}

fn parseNonEmptyPathFlag(allocator: Allocator, flag_name: []const u8, raw: []const u8, diag: *Diagnostic) ![]const u8 {
    const trimmed = trimAscii(raw);
    if (trimmed.len == 0) {
        diag.set(allocator, "Flag {s} requires a non-empty file path.", .{flag_name});
        return error.CliError;
    }
    return trimmed;
}

fn resolveOutputPath(allocator: Allocator, tmp: Allocator, io: Io, raw_path: []const u8, diag: *Diagnostic) ![]const u8 {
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

fn resolveTodayFromConfig(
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

fn resolveAccountFilter(
    allocator: Allocator,
    tmp: Allocator,
    subs: []const Subscription,
    raw_query: ?[]const u8,
    diag: *Diagnostic,
) !?[]const u8 {
    const raw = raw_query orelse return null;
    const trimmed = trimAscii(raw);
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

fn validateHighlight(
    allocator: Allocator,
    subs: []const Subscription,
    raw_highlight: ?[]const u8,
    resolved_account: ?[]const u8,
    diag: *Diagnostic,
) !?[]const u8 {
    const raw = raw_highlight orelse return null;
    const trimmed = trimAscii(raw);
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

fn newAccountWarning(tmp: Allocator, subs: []const Subscription, account: []const u8) !?[]const u8 {
    const known = try rec.orderedAccounts(tmp, subs);
    if (known.len == 0) return null;
    for (known) |acct| {
        if (std.ascii.eqlIgnoreCase(acct, account)) return null;
    }
    const joined = try std.mem.join(tmp, ", ", known);
    return try std.fmt.allocPrint(tmp, "New account \"{s}\" is not in known accounts ({s}).", .{ account, joined });
}

fn hasDuplicateIdCI(subs: []const Subscription, id: []const u8) bool {
    for (subs) |sub| {
        if (std.ascii.eqlIgnoreCase(sub.id, id)) return true;
    }
    return false;
}

fn findExactIdIndex(subs: []const Subscription, id: []const u8) ?usize {
    for (subs, 0..) |sub, idx| {
        if (std.mem.eql(u8, sub.id, id)) return idx;
    }
    return null;
}

fn displayWidth(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

fn writeSpaces(w: *Io.Writer, count: usize) !void {
    var i: usize = 0;
    while (i < count) : (i += 1) {
        try w.writeByte(' ');
    }
}

fn writePadRight(w: *Io.Writer, s: []const u8, width: usize) !void {
    try w.writeAll(s);
    const dw = displayWidth(s);
    if (width > dw) try writeSpaces(w, width - dw);
}

fn writePadLeft(w: *Io.Writer, s: []const u8, width: usize) !void {
    const dw = displayWidth(s);
    if (width > dw) try writeSpaces(w, width - dw);
    try w.writeAll(s);
}

fn writeJsonStr(w: *Io.Writer, s: []const u8) !void {
    try std.json.Stringify.encodeJsonString(s, .{}, w);
}

fn writeJsonSubscription(w: *Io.Writer, sub: Subscription, indent: []const u8) !void {
    var num_buf: [64]u8 = undefined;
    const price_str = rec.formatJsonNumber(&num_buf, sub.price);
    const has_tail = (sub.icon != null) or (sub.color != null) or (sub.account != null);

    try w.writeAll("{\n");
    try w.print("{s}  \"id\": ", .{indent});
    try writeJsonStr(w, sub.id);
    try w.writeAll(",\n");

    try w.print("{s}  \"name\": ", .{indent});
    try writeJsonStr(w, sub.name);
    try w.writeAll(",\n");

    try w.print("{s}  \"price\": {s},\n", .{ indent, price_str });

    try w.print("{s}  \"currency\": ", .{indent});
    try writeJsonStr(w, sub.currency);
    try w.writeAll(",\n");

    try w.print("{s}  \"cycle\": ", .{indent});
    try writeJsonStr(w, sub.cycle.toString());
    try w.writeAll(",\n");

    if (sub.cycle == .days) {
        if (sub.interval_days) |iv| {
            try w.print("{s}  \"intervalDays\": {d},\n", .{ indent, iv });
        }
    }

    try w.print("{s}  \"nextCharge\": ", .{indent});
    try writeJsonStr(w, sub.next_charge);
    try w.writeAll(if (has_tail) ",\n" else "\n");

    if (sub.icon) |ic| {
        try w.print("{s}  \"icon\": ", .{indent});
        try writeJsonStr(w, ic);
        try w.writeAll(if (sub.color != null or sub.account != null) ",\n" else "\n");
    }
    if (sub.color) |col| {
        try w.print("{s}  \"color\": ", .{indent});
        try writeJsonStr(w, col);
        try w.writeAll(if (sub.account != null) ",\n" else "\n");
    }
    if (sub.account) |acct| {
        try w.print("{s}  \"account\": ", .{indent});
        try writeJsonStr(w, acct);
        try w.writeAll("\n");
    }
    try w.print("{s}}}", .{indent});
}

fn collectReferencedIcons(tmp: Allocator, subs: []const Subscription) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (subs) |sub| {
        if (sub.icon) |ic| {
            if (ic.len > 0) try list.append(tmp, ic);
        }
    }
    return list.toOwnedSlice(tmp);
}

fn isIconPathReferenced(subs: []const Subscription, target: []const u8) bool {
    for (subs) |sub| {
        if (sub.icon) |ic| {
            if (std.mem.eql(u8, ic, target)) return true;
        }
    }
    return false;
}

fn writeOutputFileAtomic(
    allocator: Allocator,
    io: Io,
    abs_path: []const u8,
    bytes: []const u8,
    diag: *Diagnostic,
) !void {
    const parent = std.fs.path.dirname(abs_path) orelse ".";
    const base = std.fs.path.basename(abs_path);

    if (!std.mem.eql(u8, parent, ".")) {
        Io.Dir.cwd().createDirPath(io, parent) catch |err| {
            diag.set(allocator, "Failed to create directory {s}: {s}", .{ parent, @errorName(err) });
            return error.CliError;
        };
    }

    var dir = Io.Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch |err| {
        diag.set(allocator, "Failed to open directory {s}: {s}", .{ parent, @errorName(err) });
        return error.CliError;
    };
    defer dir.close(io);

    var atomic = dir.createFileAtomic(io, base, .{ .replace = true }) catch |err| {
        diag.set(allocator, "Failed to save {s}: {s}", .{ abs_path, @errorName(err) });
        return error.CliError;
    };
    defer atomic.deinit(io);

    atomic.file.writeStreamingAll(io, bytes) catch |err| {
        diag.set(allocator, "Failed to save {s}: {s}", .{ abs_path, @errorName(err) });
        return error.CliError;
    };
    atomic.file.sync(io) catch |err| {
        diag.set(allocator, "Failed to save {s}: {s}", .{ abs_path, @errorName(err) });
        return error.CliError;
    };
    atomic.replace(io) catch |err| {
        diag.set(allocator, "Failed to save {s}: {s}", .{ abs_path, @errorName(err) });
        return error.CliError;
    };
}

// ---------------------------------------------------------------------------
// Action handlers
// ---------------------------------------------------------------------------

fn handleInit(
    tmp: Allocator,
    io: Io,
    parsed: *const ParsedArgs,
    env_map: *const std.process.Environ.Map,
    stdout: *Io.Writer,
    diag: *Diagnostic,
) !void {
    const data_path = try data.resolveDataPath(tmp, io, parsed.get(.data), env_map, diag);
    const result = try data.initDataFile(tmp, io, data_path, diag);
    const created = (result == .created);

    if (parsed.json) {
        try stdout.writeAll("{\n  \"action\": \"init\",\n  \"path\": ");
        try writeJsonStr(stdout, data_path);
        try stdout.print(",\n  \"created\": {s}\n}}\n", .{if (created) "true" else "false"});
    } else if (created) {
        try stdout.print("Created {s}\n", .{data_path});
    } else {
        try stdout.print("Already exists: {s}\n", .{data_path});
    }
}

fn handleList(
    tmp: Allocator,
    io: Io,
    parsed: *const ParsedArgs,
    env_map: *const std.process.Environ.Map,
    now_sec: i64,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    diag: *Diagnostic,
) !void {
    const data_path = try data.resolveDataPath(tmp, io, parsed.get(.data), env_map, diag);
    const explicit_month: ?YearMonth = if (parsed.get(.month)) |m| try parseMonthFlag(tmp, m, diag) else null;

    var cfg = try data.loadConfig(tmp, io, data_path, diag);
    defer cfg.deinit(tmp);
    const subs = try data.loadSubscriptions(tmp, io, data_path, diag);
    const resolved_account = try resolveAccountFilter(tmp, tmp, subs, parsed.get(.account), diag);

    const today = try resolveTodayFromConfig(tmp, io, &cfg, env_map, now_sec, stderr);
    const ym: YearMonth = explicit_month orelse .{ .year = today.year, .month = today.month };
    const default_currency = cfg.currency orelse default_currency_fallback;

    var report = try rec.buildListReport(tmp, subs, ym, today, resolved_account, default_currency);
    defer report.deinit(tmp);

    if (parsed.json) {
        try writeListJson(stdout, &report);
    } else {
        try writeListText(tmp, stdout, &report);
    }
}

fn writeListJson(w: *Io.Writer, report: *const rec.ListReport) !void {
    const month_buf = rec.formatYearMonth(report.month);
    const today_buf = rec.formatIsoDate(report.today);
    var num_buf: [64]u8 = undefined;

    try w.writeAll("{\n");
    try w.print("  \"month\": \"{s}\",\n", .{month_buf[0..]});
    try w.print("  \"today\": \"{s}\",\n", .{today_buf[0..]});
    try w.writeAll("  \"account\": ");
    if (report.account) |acct| {
        try writeJsonStr(w, acct);
    } else {
        try w.writeAll("null");
    }
    try w.writeAll(",\n");
    try w.writeAll("  \"currency\": ");
    try writeJsonStr(w, report.currency);
    try w.writeAll(",\n");

    try w.print("  \"remainingTotal\": {s},\n", .{rec.formatJsonNumber(&num_buf, report.remaining_total)});
    try w.print("  \"paidTotal\": {s},\n", .{rec.formatJsonNumber(&num_buf, report.paid_total)});
    try w.print("  \"total\": {s},\n", .{rec.formatJsonNumber(&num_buf, report.total)});

    if (report.subtotals.len == 0) {
        try w.writeAll("  \"subtotals\": [],\n");
    } else {
        try w.writeAll("  \"subtotals\": [\n");
        for (report.subtotals, 0..) |sub, idx| {
            try w.writeAll("    {\n");
            try w.writeAll("      \"account\": ");
            if (sub.account) |acct| {
                try writeJsonStr(w, acct);
            } else {
                try w.writeAll("null");
            }
            try w.writeAll(",\n");
            try w.print("      \"remainingTotal\": {s},\n", .{rec.formatJsonNumber(&num_buf, sub.remaining_total)});
            try w.print("      \"total\": {s}\n", .{rec.formatJsonNumber(&num_buf, sub.total)});
            try w.writeAll(if (idx + 1 < report.subtotals.len) "    },\n" else "    }\n");
        }
        try w.writeAll("  ],\n");
    }

    try writeOccurrenceArrayJson(w, "upcoming", report.upcoming, true);
    try writeOccurrenceArrayJson(w, "paid", report.paid, false);
    try w.writeAll("}\n");
}

fn writeOccurrenceArrayJson(
    w: *Io.Writer,
    key: []const u8,
    items: []const rec.Occurrence,
    trailing_comma: bool,
) !void {
    if (items.len == 0) {
        try w.print("  \"{s}\": []{s}\n", .{ key, if (trailing_comma) "," else "" });
        return;
    }
    var num_buf: [64]u8 = undefined;
    try w.print("  \"{s}\": [\n", .{key});
    for (items, 0..) |occ, idx| {
        const date_buf = rec.formatIsoDate(occ.date);
        try w.writeAll("    {\n");
        try w.writeAll("      \"id\": ");
        try writeJsonStr(w, occ.id);
        try w.writeAll(",\n");
        try w.writeAll("      \"name\": ");
        try writeJsonStr(w, occ.name);
        try w.writeAll(",\n");
        try w.print("      \"price\": {s},\n", .{rec.formatJsonNumber(&num_buf, occ.price)});
        try w.writeAll("      \"currency\": ");
        try writeJsonStr(w, occ.currency);
        try w.writeAll(",\n");
        try w.writeAll("      \"cycle\": ");
        try writeJsonStr(w, occ.cycle.toString());
        try w.writeAll(",\n");
        try w.print("      \"date\": \"{s}\",\n", .{date_buf[0..]});
        try w.writeAll("      \"account\": ");
        if (occ.account) |acct| {
            try writeJsonStr(w, acct);
        } else {
            try w.writeAll("null");
        }
        if (occ.cycle == .days) {
            if (occ.interval_days) |iv| {
                try w.print(",\n      \"intervalDays\": {d}\n", .{iv});
            } else {
                try w.writeAll("\n");
            }
        } else {
            try w.writeAll("\n");
        }
        try w.writeAll(if (idx + 1 < items.len) "    },\n" else "    }\n");
    }
    try w.print("  ]{s}\n", .{if (trailing_comma) "," else ""});
}

fn writeListText(tmp: Allocator, w: *Io.Writer, report: *const rec.ListReport) !void {
    const scope = report.account orelse "All accounts";
    try w.print("{s} {d} ({s})\n\n", .{ rec.monthName(report.month.month), report.month.year, scope });

    var name_w: usize = 0;
    var price_w: usize = 0;
    var cycle_w: usize = 0;
    var acct_w: usize = 0;

    const up_prices = try tmp.alloc([]u8, report.upcoming.len);
    const paid_prices = try tmp.alloc([]u8, report.paid.len);
    var cycle_buf: [64]u8 = undefined;

    for (report.upcoming, 0..) |occ, i| {
        const p = try rec.formatCurrency(tmp, occ.price, occ.currency);
        up_prices[i] = p;
        const c = rec.formatCycleLabel(&cycle_buf, occ.cycle, occ.interval_days);
        const a = occ.account orelse "No account";
        name_w = @max(name_w, displayWidth(occ.name));
        price_w = @max(price_w, displayWidth(p));
        cycle_w = @max(cycle_w, displayWidth(c));
        acct_w = @max(acct_w, displayWidth(a));
    }
    for (report.paid, 0..) |occ, i| {
        const p = try rec.formatCurrency(tmp, occ.price, occ.currency);
        paid_prices[i] = p;
        const c = rec.formatCycleLabel(&cycle_buf, occ.cycle, occ.interval_days);
        const a = occ.account orelse "No account";
        name_w = @max(name_w, displayWidth(occ.name));
        price_w = @max(price_w, displayWidth(p));
        cycle_w = @max(cycle_w, displayWidth(c));
        acct_w = @max(acct_w, displayWidth(a));
    }

    try writeListGroup(w, "Upcoming", report.upcoming, up_prices, name_w, price_w, cycle_w, acct_w);
    try w.writeByte('\n');
    try writeListGroup(w, "Paid", report.paid, paid_prices, name_w, price_w, cycle_w, acct_w);
    try w.writeByte('\n');

    const rem_str = try rec.formatCurrency(tmp, report.remaining_total, report.currency);
    try w.print("Remaining this month: {s}\n", .{rem_str});
    for (report.subtotals) |sub| {
        const label = sub.account orelse "No account";
        const amt_str = try rec.formatCurrency(tmp, sub.remaining_total, report.currency);
        try w.print("  {s}: {s}\n", .{ label, amt_str });
    }
    const tot_str = try rec.formatCurrency(tmp, report.total, report.currency);
    try w.print("Month total: {s}\n", .{tot_str});
}

fn writeListGroup(
    w: *Io.Writer,
    title: []const u8,
    items: []const rec.Occurrence,
    prices: []const []u8,
    name_w: usize,
    price_w: usize,
    cycle_w: usize,
    acct_w: usize,
) !void {
    if (items.len == 0) {
        try w.print("{s} (0): none\n", .{title});
        return;
    }
    try w.print("{s} ({d}):\n", .{ title, items.len });
    var cycle_buf: [64]u8 = undefined;
    for (items, 0..) |occ, i| {
        const date_buf = rec.formatIsoDate(occ.date);
        const cycle_str = rec.formatCycleLabel(&cycle_buf, occ.cycle, occ.interval_days);
        const acct_str = occ.account orelse "No account";
        try w.print("  {s}  ", .{date_buf[0..]});
        try writePadRight(w, occ.name, name_w);
        try w.writeAll("  ");
        try writePadLeft(w, prices[i], price_w);
        try w.writeAll("  ");
        try writePadRight(w, cycle_str, cycle_w);
        try w.writeAll("  ");
        try writePadRight(w, acct_str, acct_w);
        try w.print("  [{s}]\n", .{occ.id});
    }
}

fn handleDue(
    tmp: Allocator,
    io: Io,
    parsed: *const ParsedArgs,
    env_map: *const std.process.Environ.Map,
    now_sec: i64,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    diag: *Diagnostic,
) !void {
    const data_path = try data.resolveDataPath(tmp, io, parsed.get(.data), env_map, diag);
    const explicit_date: ?Date = if (parsed.get(.date)) |d| try parseDateFlag(tmp, "-date", d, diag) else null;

    var cfg = try data.loadConfig(tmp, io, data_path, diag);
    defer cfg.deinit(tmp);
    const subs = try data.loadSubscriptions(tmp, io, data_path, diag);
    const resolved_account = try resolveAccountFilter(tmp, tmp, subs, parsed.get(.account), diag);

    const target_date = explicit_date orelse try resolveTodayFromConfig(tmp, io, &cfg, env_map, now_sec, stderr);
    const default_currency = cfg.currency orelse default_currency_fallback;

    var report = try rec.buildDueReport(tmp, subs, target_date, resolved_account, default_currency);
    defer report.deinit(tmp);

    if (parsed.json) {
        try writeDueJson(stdout, &report);
    } else {
        try writeDueText(tmp, stdout, &report);
    }
}

fn writeDueJson(w: *Io.Writer, report: *const rec.DueReport) !void {
    try w.writeAll("{\n");
    try writeDueArrayJson(w, "today", report.today, true);
    try writeDueArrayJson(w, "tomorrow", report.tomorrow_items, false);
    try w.writeAll("}\n");
}

fn writeDueArrayJson(w: *Io.Writer, key: []const u8, items: []const rec.DueItem, trailing_comma: bool) !void {
    if (items.len == 0) {
        try w.print("  \"{s}\": []{s}\n", .{ key, if (trailing_comma) "," else "" });
        return;
    }
    var num_buf: [64]u8 = undefined;
    try w.print("  \"{s}\": [\n", .{key});
    for (items, 0..) |item, idx| {
        const date_buf = rec.formatIsoDate(item.date);
        try w.writeAll("    {\n");
        try w.writeAll("      \"id\": ");
        try writeJsonStr(w, item.id);
        try w.writeAll(",\n");
        try w.writeAll("      \"name\": ");
        try writeJsonStr(w, item.name);
        try w.writeAll(",\n");
        try w.print("      \"price\": {s},\n", .{rec.formatJsonNumber(&num_buf, item.price)});
        try w.print("      \"date\": \"{s}\",\n", .{date_buf[0..]});
        try w.writeAll("      \"account\": ");
        if (item.account) |acct| {
            try writeJsonStr(w, acct);
        } else {
            try w.writeAll("null");
        }
        try w.writeAll("\n");
        try w.writeAll(if (idx + 1 < items.len) "    },\n" else "    }\n");
    }
    try w.print("  ]{s}\n", .{if (trailing_comma) "," else ""});
}

fn writeDueText(tmp: Allocator, w: *Io.Writer, report: *const rec.DueReport) !void {
    const scope = report.account orelse "All accounts";
    const date_buf = rec.formatIsoDate(report.date);
    const tmr_buf = rec.formatIsoDate(report.tomorrow);
    try w.print("Due check for {s} ({s})\n\n", .{ date_buf[0..], scope });
    try writeDueSection(tmp, w, "Today", date_buf[0..], report.today, report.currency);
    try writeDueSection(tmp, w, "Tomorrow", tmr_buf[0..], report.tomorrow_items, report.currency);
}

fn writeDueSection(
    tmp: Allocator,
    w: *Io.Writer,
    label: []const u8,
    date_str: []const u8,
    items: []const rec.DueItem,
    currency: []const u8,
) !void {
    if (items.len == 0) {
        try w.print("{s} ({s}): none\n", .{ label, date_str });
        return;
    }
    try w.print("{s} ({s}) ({d}):\n", .{ label, date_str, items.len });

    const prices = try tmp.alloc([]u8, items.len);
    var name_w: usize = 0;
    var price_w: usize = 0;
    var acct_w: usize = 0;

    for (items, 0..) |item, i| {
        const p = try rec.formatCurrency(tmp, item.price, currency);
        prices[i] = p;
        const a = item.account orelse "No account";
        name_w = @max(name_w, displayWidth(item.name));
        price_w = @max(price_w, displayWidth(p));
        acct_w = @max(acct_w, displayWidth(a));
    }

    for (items, 0..) |item, i| {
        const acct_str = item.account orelse "No account";
        try w.writeAll("  ");
        try writePadRight(w, item.name, name_w);
        try w.writeAll("  ");
        try writePadLeft(w, prices[i], price_w);
        try w.writeAll("  ");
        try writePadRight(w, acct_str, acct_w);
        try w.print("  [{s}]\n", .{item.id});
    }
}

fn handleAdd(
    fetch_gpa: Allocator,
    tmp: Allocator,
    io: Io,
    parsed: *const ParsedArgs,
    env_map: *const std.process.Environ.Map,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    diag: *Diagnostic,
) !void {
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

    const id = try parseIdFlag(tmp, parsed.get(.id).?, diag);
    const name = try parseNameFlag(tmp, parsed.get(.name).?, diag);
    const price = try parsePriceFlag(tmp, parsed.get(.price).?, diag);
    const cycle = try parseCycleFlag(tmp, parsed.get(.cycle).?, diag);
    const next_date = try parseDateFlag(tmp, "-next", parsed.get(.next).?, diag);
    const next_buf = rec.formatIsoDate(next_date);
    const next_charge = try tmp.dupe(u8, next_buf[0..]);
    const account = try parseAccountEmailFlag(tmp, parsed.get(.account).?, diag);

    var interval_days: ?u32 = null;
    if (cycle == .days) {
        const raw_every = parsed.get(.every) orelse {
            diag.set(tmp, "Flag -every is required when -cycle is \"days\".", .{});
            return error.CliError;
        };
        interval_days = try parseEveryFlag(tmp, raw_every, diag);
    } else if (parsed.get(.every) != null) {
        diag.set(tmp, "Flag -every is only valid when -cycle is \"days\".", .{});
        return error.CliError;
    }

    const explicit_color: ?[]const u8 = if (parsed.get(.color)) |c| try parseColorFlag(tmp, c, diag) else null;
    const explicit_icon: ?[]const u8 = if (parsed.get(.icon)) |ic| trimAscii(ic) else null;

    const data_path = try data.resolveDataPath(tmp, io, parsed.get(.data), env_map, diag);
    const icons_dir = try data.iconsDir(tmp, data_path);
    var cfg = try data.loadConfig(tmp, io, data_path, diag);
    defer cfg.deinit(tmp);

    const currency = if (parsed.get(.currency)) |c|
        try parseCurrencyFlag(tmp, tmp, c, diag)
    else
        (cfg.currency orelse default_currency_fallback);

    // Fast unlocked pre-check and icon fetch outside the lock.
    var fetched_icon: ?icon.FetchResult = null;
    var fetch_warning: ?[]const u8 = null;
    defer if (fetched_icon) |*f| f.deinit(fetch_gpa);

    if (explicit_icon == null) {
        const pre_rows = try data.loadSubscriptions(tmp, io, data_path, diag);
        if (hasDuplicateIdCI(pre_rows, id)) {
            diag.set(tmp, "Subscription id already exists: {s}", .{id});
            return error.CliError;
        }
        const domain_opt: ?[]const u8 = if (parsed.get(.domain)) |d| blk: {
            const t = trimAscii(d);
            break :blk if (t.len > 0) t else null;
        } else null;

        if (icon.fetchIcon(fetch_gpa, io, id, name, domain_opt, explicit_color, default_icon_timeout_ms)) |res| {
            fetched_icon = res;
        } else |err| {
            fetch_warning = try std.fmt.allocPrint(
                tmp,
                "Icon fetch failed ({s}); added subscription without an icon.",
                .{@errorName(err)},
            );
        }
    }

    var lock = try data.Lock.acquire(
        tmp,
        io,
        data_path,
        data.default_lock_timeout_ms,
        data.default_corrupt_stale_ms,
        diag,
    );
    defer lock.release(io, tmp);

    const rows = try data.loadSubscriptions(tmp, io, data_path, diag);
    if (hasDuplicateIdCI(rows, id)) {
        diag.set(tmp, "Subscription id already exists: {s}", .{id});
        return error.CliError;
    }

    var warnings: std.ArrayList([]const u8) = .empty;
    if (try newAccountWarning(tmp, rows, account)) |w| {
        try warnings.append(tmp, w);
    }
    if (fetch_warning) |w| {
        try warnings.append(tmp, w);
    }

    var icon_path: []const u8 = explicit_icon orelse "";
    var icon_source: []const u8 = if (explicit_icon != null) "explicit" else "none";
    var color_value: []const u8 = explicit_color orelse icon.fallbackColorForName(name);
    var created_icon_file: ?[]const u8 = null;

    if (explicit_icon == null) {
        if (fetched_icon) |*fetched| {
            const expected_rel = try std.fmt.allocPrint(tmp, "icons/{s}.{s}", .{ id, fetched.ext });
            const existed_before = isIconPathReferenced(rows, expected_rel);
            if (icon.saveIconFile(tmp, io, icons_dir, id, fetched.ext, fetched.data)) |saved_rel| {
                icon_path = saved_rel;
                icon_source = fetched.source.toString();
                if (!existed_before) created_icon_file = saved_rel;
                if (explicit_color == null) {
                    if (fetched.color) |fc| {
                        color_value = try tmp.dupe(u8, fc[0..]);
                    }
                }
            } else |err| {
                icon_path = "";
                icon_source = "none";
                const save_warn = try std.fmt.allocPrint(
                    tmp,
                    "Icon fetch failed ({s}); added subscription without an icon.",
                    .{@errorName(err)},
                );
                try warnings.append(tmp, save_warn);
            }
        }
    }

    const added: Subscription = .{
        .id = id,
        .name = name,
        .price = price,
        .currency = currency,
        .cycle = cycle,
        .interval_days = interval_days,
        .next_charge = next_charge,
        .icon = icon_path,
        .color = color_value,
        .account = account,
    };

    const next_rows = try tmp.alloc(Subscription, rows.len + 1);
    @memcpy(next_rows[0..rows.len], rows);
    next_rows[rows.len] = added;

    data.saveSubscriptions(tmp, io, data_path, next_rows, diag) catch |err| {
        if (created_icon_file) |rel| {
            _ = icon.removeIconFile(io, icons_dir, rel);
        }
        return err;
    };

    if (explicit_icon == null and !std.mem.eql(u8, icon_source, "none") and icon_path.len > 0) {
        const referenced = try collectReferencedIcons(tmp, next_rows);
        icon.cleanupSiblingIcons(tmp, io, icons_dir, id, icon_path, referenced);
    }

    for (warnings.items) |w| {
        stderr.print("Warning: {s}\n", .{w}) catch {};
    }

    if (parsed.json) {
        try stdout.writeAll("{\n  \"action\": \"add\",\n  \"subscription\": ");
        try writeJsonSubscription(stdout, added, "  ");
        try stdout.writeAll(",\n  \"iconSource\": ");
        try writeJsonStr(stdout, icon_source);
        if (warnings.items.len == 1) {
            try stdout.writeAll(",\n  \"warning\": ");
            try writeJsonStr(stdout, warnings.items[0]);
        } else if (warnings.items.len > 1) {
            try stdout.writeAll(",\n  \"warnings\": [\n");
            for (warnings.items, 0..) |w, idx| {
                try stdout.writeAll("    ");
                try writeJsonStr(stdout, w);
                try stdout.writeAll(if (idx + 1 < warnings.items.len) ",\n" else "\n");
            }
            try stdout.writeAll("  ]");
        }
        try stdout.writeAll("\n}\n");
    } else {
        var cycle_buf: [64]u8 = undefined;
        const cycle_text = rec.formatCycleLabel(&cycle_buf, added.cycle, added.interval_days);
        const price_str = try rec.formatCurrency(tmp, added.price, added.currency);
        if (icon_path.len > 0) {
            try stdout.print(
                "Added {s} ({s}) \u{2014} {s} {s}, next {s} [{s}] (icon: {s} ({s}))\n",
                .{ added.id, added.name, price_str, cycle_text, added.next_charge, account, icon_path, icon_source },
            );
        } else {
            try stdout.print(
                "Added {s} ({s}) \u{2014} {s} {s}, next {s} [{s}] (icon: none)\n",
                .{ added.id, added.name, price_str, cycle_text, added.next_charge, account },
            );
        }
    }
}

fn handleSet(
    tmp: Allocator,
    io: Io,
    parsed: *const ParsedArgs,
    env_map: *const std.process.Environ.Map,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    diag: *Diagnostic,
) !void {
    const raw_id = parsed.get(.id) orelse {
        diag.set(tmp, "Missing required flag for -set: -id.", .{});
        return error.CliError;
    };
    const id = try parseIdFlag(tmp, raw_id, diag);

    var any_field = false;
    for (set_field_flags) |f| {
        if (parsed.get(f) != null) {
            any_field = true;
            break;
        }
    }
    if (!any_field) {
        diag.set(tmp, "-set requires at least one field to update ({s}).", .{set_field_names});
        return error.CliError;
    }

    const patch_name: ?[]const u8 = if (parsed.get(.name)) |v| try parseNameFlag(tmp, v, diag) else null;
    const patch_price: ?f64 = if (parsed.get(.price)) |v| try parsePriceFlag(tmp, v, diag) else null;
    const patch_currency: ?[]const u8 = if (parsed.get(.currency)) |v| try parseCurrencyFlag(tmp, tmp, v, diag) else null;
    const patch_cycle: ?Cycle = if (parsed.get(.cycle)) |v| try parseCycleFlag(tmp, v, diag) else null;
    const patch_every: ?u32 = if (parsed.get(.every)) |v| try parseEveryFlag(tmp, v, diag) else null;
    const patch_next: ?[]const u8 = if (parsed.get(.next)) |v| blk: {
        const d = try parseDateFlag(tmp, "-next", v, diag);
        const buf = rec.formatIsoDate(d);
        break :blk try tmp.dupe(u8, buf[0..]);
    } else null;
    const patch_account: ?[]const u8 = if (parsed.get(.account)) |v| try parseAccountEmailFlag(tmp, v, diag) else null;
    const patch_icon: ?[]const u8 = if (parsed.get(.icon)) |v| trimAscii(v) else null;
    const patch_color: ?[]const u8 = if (parsed.get(.color)) |v| try parseColorFlag(tmp, v, diag) else null;

    const data_path = try data.resolveDataPath(tmp, io, parsed.get(.data), env_map, diag);

    var lock = try data.Lock.acquire(
        tmp,
        io,
        data_path,
        data.default_lock_timeout_ms,
        data.default_corrupt_stale_ms,
        diag,
    );
    defer lock.release(io, tmp);

    const rows = try data.loadSubscriptions(tmp, io, data_path, diag);
    const idx = findExactIdIndex(rows, id) orelse {
        diag.set(tmp, "Subscription not found: {s}", .{id});
        return error.CliError;
    };

    const acct_warn: ?[]const u8 = if (patch_account) |pa| try newAccountWarning(tmp, rows, pa) else null;

    var updated = rows[idx];
    const target_cycle = patch_cycle orelse updated.cycle;
    if (patch_every != null and target_cycle != .days) {
        diag.set(tmp, "Flag -every is only valid when -cycle is \"days\".", .{});
        return error.CliError;
    }

    if (patch_name) |v| updated.name = v;
    if (patch_price) |v| updated.price = v;
    if (patch_currency) |v| updated.currency = v;
    updated.cycle = target_cycle;
    if (target_cycle == .days) {
        updated.interval_days = patch_every orelse updated.interval_days;
    } else {
        updated.interval_days = null;
    }
    if (patch_next) |v| updated.next_charge = v;
    if (patch_account) |v| updated.account = v;
    if (patch_icon) |v| updated.icon = v;
    if (patch_color) |v| updated.color = v;

    rows[idx] = updated;
    try data.saveSubscriptions(tmp, io, data_path, rows, diag);

    if (acct_warn) |w| {
        stderr.print("Warning: {s}\n", .{w}) catch {};
    }

    if (parsed.json) {
        try stdout.writeAll("{\n  \"action\": \"set\",\n  \"subscription\": ");
        try writeJsonSubscription(stdout, updated, "  ");
        if (acct_warn) |w| {
            try stdout.writeAll(",\n  \"warning\": ");
            try writeJsonStr(stdout, w);
        }
        try stdout.writeAll("\n}\n");
    } else {
        var cycle_buf: [64]u8 = undefined;
        const cycle_text = rec.formatCycleLabel(&cycle_buf, updated.cycle, updated.interval_days);
        const price_str = try rec.formatCurrency(tmp, updated.price, updated.currency);
        try stdout.print(
            "Updated {s} ({s}) \u{2014} {s} {s}, next {s}\n",
            .{ updated.id, updated.name, price_str, cycle_text, updated.next_charge },
        );
    }
}

fn handleRm(
    tmp: Allocator,
    io: Io,
    parsed: *const ParsedArgs,
    env_map: *const std.process.Environ.Map,
    stdout: *Io.Writer,
    diag: *Diagnostic,
) !void {
    const raw_id = parsed.get(.id) orelse {
        diag.set(tmp, "Missing required flag for -rm: -id.", .{});
        return error.CliError;
    };
    const id = try parseIdFlag(tmp, raw_id, diag);
    const data_path = try data.resolveDataPath(tmp, io, parsed.get(.data), env_map, diag);
    const icons_dir = try data.iconsDir(tmp, data_path);

    var lock = try data.Lock.acquire(
        tmp,
        io,
        data_path,
        data.default_lock_timeout_ms,
        data.default_corrupt_stale_ms,
        diag,
    );
    defer lock.release(io, tmp);

    const rows = try data.loadSubscriptions(tmp, io, data_path, diag);
    const idx = findExactIdIndex(rows, id) orelse {
        diag.set(tmp, "Subscription not found: {s}", .{id});
        return error.CliError;
    };
    const removed = rows[idx];

    const next_rows = try tmp.alloc(Subscription, rows.len - 1);
    @memcpy(next_rows[0..idx], rows[0..idx]);
    @memcpy(next_rows[idx..], rows[idx + 1 ..]);

    const removed_icon: ?[]const u8 = if (removed.icon) |ic| (if (ic.len > 0) ic else null) else null;
    const icon_kept_shared = if (removed_icon) |ic| isIconPathReferenced(next_rows, ic) else false;

    try data.saveSubscriptions(tmp, io, data_path, next_rows, diag);

    var icon_deleted = false;
    if (removed_icon) |ic| {
        if (!icon_kept_shared) {
            icon_deleted = icon.removeIconFile(io, icons_dir, ic);
        }
    }

    if (parsed.json) {
        try stdout.writeAll("{\n  \"action\": \"rm\",\n  \"removed\": ");
        try writeJsonSubscription(stdout, removed, "  ");
        try stdout.print(
            ",\n  \"iconDeleted\": {s},\n  \"iconKeptShared\": {s}\n}}\n",
            .{ if (icon_deleted) "true" else "false", if (icon_kept_shared) "true" else "false" },
        );
    } else if (icon_deleted) {
        try stdout.print("Removed {s} ({s}) (deleted {s})\n", .{ removed.id, removed.name, removed_icon.? });
    } else if (icon_kept_shared) {
        try stdout.print("Removed {s} ({s}) (kept shared {s})\n", .{ removed.id, removed.name, removed_icon.? });
    } else {
        try stdout.print("Removed {s} ({s})\n", .{ removed.id, removed.name });
    }
}

fn handleIcon(
    fetch_gpa: Allocator,
    tmp: Allocator,
    io: Io,
    parsed: *const ParsedArgs,
    env_map: *const std.process.Environ.Map,
    stdout: *Io.Writer,
    diag: *Diagnostic,
) !void {
    const raw_id = parsed.get(.id) orelse {
        diag.set(tmp, "Missing required flag for -icon: -id.", .{});
        return error.CliError;
    };
    const id = try parseIdFlag(tmp, raw_id, diag);
    const explicit_name: ?[]const u8 = if (parsed.get(.name)) |v| try parseNameFlag(tmp, v, diag) else null;
    const domain_opt: ?[]const u8 = if (parsed.get(.domain)) |d| blk: {
        const t = trimAscii(d);
        break :blk if (t.len > 0) t else null;
    } else null;

    const data_path = try data.resolveDataPath(tmp, io, parsed.get(.data), env_map, diag);
    const icons_dir = try data.iconsDir(tmp, data_path);

    // Unlocked pre-check to fail fast before network lookup.
    const pre_rows = try data.loadSubscriptions(tmp, io, data_path, diag);
    const pre_idx = findExactIdIndex(pre_rows, id) orelse {
        diag.set(tmp, "Subscription not found: {s}", .{id});
        return error.CliError;
    };
    const lookup_name = explicit_name orelse pre_rows[pre_idx].name;

    // Network icon lookup runs outside the lock; any failure is a hard error.
    var fetched = icon.fetchIcon(fetch_gpa, io, id, lookup_name, domain_opt, null, default_icon_timeout_ms) catch |err| {
        diag.set(tmp, "Failed to fetch icon for \"{s}\": {s}", .{ id, @errorName(err) });
        return error.CliError;
    };
    defer fetched.deinit(fetch_gpa);

    var lock = try data.Lock.acquire(
        tmp,
        io,
        data_path,
        data.default_lock_timeout_ms,
        data.default_corrupt_stale_ms,
        diag,
    );
    defer lock.release(io, tmp);

    const rows = try data.loadSubscriptions(tmp, io, data_path, diag);
    const idx = findExactIdIndex(rows, id) orelse {
        diag.set(tmp, "Subscription not found: {s}", .{id});
        return error.CliError;
    };

    const expected_rel = try std.fmt.allocPrint(tmp, "icons/{s}.{s}", .{ id, fetched.ext });
    const existed_before = isIconPathReferenced(rows, expected_rel);

    const saved_rel = icon.saveIconFile(tmp, io, icons_dir, id, fetched.ext, fetched.data) catch |err| {
        diag.set(tmp, "Failed to save icon for \"{s}\": {s}", .{ id, @errorName(err) });
        return error.CliError;
    };

    var updated = rows[idx];
    updated.icon = saved_rel;
    const fetched_color: ?[]const u8 = if (fetched.color) |fc| try tmp.dupe(u8, fc[0..]) else null;
    if (fetched_color) |fc| {
        updated.color = fc;
    }
    rows[idx] = updated;

    data.saveSubscriptions(tmp, io, data_path, rows, diag) catch |err| {
        if (!existed_before) {
            _ = icon.removeIconFile(io, icons_dir, saved_rel);
        }
        return err;
    };

    const referenced = try collectReferencedIcons(tmp, rows);
    icon.cleanupSiblingIcons(tmp, io, icons_dir, id, saved_rel, referenced);

    const out_color: ?[]const u8 = blk: {
        if (updated.color) |c| {
            if (c.len > 0) break :blk c;
        }
        break :blk fetched_color;
    };

    if (parsed.json) {
        try stdout.writeAll("{\n  \"id\": ");
        try writeJsonStr(stdout, id);
        try stdout.writeAll(",\n  \"name\": ");
        try writeJsonStr(stdout, lookup_name);
        try stdout.writeAll(",\n  \"source\": ");
        try writeJsonStr(stdout, fetched.source.toString());
        try stdout.writeAll(",\n  \"icon\": ");
        try writeJsonStr(stdout, saved_rel);
        try stdout.writeAll(",\n  \"color\": ");
        if (out_color) |c| {
            try writeJsonStr(stdout, c);
        } else {
            try stdout.writeAll("null");
        }
        try stdout.writeAll(",\n  \"updatedData\": true\n}\n");
    } else {
        try stdout.print("Icon for {s}: {s} (source: {s})\n", .{ id, saved_rel, fetched.source.toString() });
    }
}

fn handleHtml(
    tmp: Allocator,
    io: Io,
    parsed: *const ParsedArgs,
    env_map: *const std.process.Environ.Map,
    now_sec: i64,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    diag: *Diagnostic,
) !void {
    const out_path: ?[]const u8 = if (parsed.get(.o)) |raw| try resolveOutputPath(tmp, tmp, io, raw, diag) else null;
    const explicit_month: ?YearMonth = if (parsed.get(.month)) |m| try parseMonthFlag(tmp, m, diag) else null;
    const explicit_today: ?Date = if (parsed.get(.today)) |t| try parseDateFlag(tmp, "-today", t, diag) else null;

    const data_path = try data.resolveDataPath(tmp, io, parsed.get(.data), env_map, diag);
    const icons_dir = try data.iconsDir(tmp, data_path);
    var cfg = try data.loadConfig(tmp, io, data_path, diag);
    defer cfg.deinit(tmp);
    const subs = try data.loadSubscriptions(tmp, io, data_path, diag);

    const resolved_account = try resolveAccountFilter(tmp, tmp, subs, parsed.get(.account), diag);
    const highlight_id = try validateHighlight(tmp, subs, parsed.get(.highlight), resolved_account, diag);

    const today = explicit_today orelse try resolveTodayFromConfig(tmp, io, &cfg, env_map, now_sec, stderr);
    const ym: YearMonth = explicit_month orelse .{ .year = today.year, .month = today.month };
    const default_currency = cfg.currency orelse default_currency_fallback;

    const html_bytes = render.renderHtml(tmp, io, subs, .{
        .month = ym,
        .today = today,
        .account_filter = resolved_account,
        .highlight_id = highlight_id,
        .default_currency = default_currency,
        .icons_dir = icons_dir,
        .static_mode = false,
    }) catch |err| {
        diag.set(tmp, "Failed to render HTML: {s}", .{@errorName(err)});
        return error.CliError;
    };

    if (out_path) |abs_path| {
        try writeOutputFileAtomic(tmp, io, abs_path, html_bytes, diag);
        try stdout.print("{s}\n", .{abs_path});
    } else {
        try stdout.writeAll(html_bytes);
    }
}

fn handleShot(
    tmp: Allocator,
    io: Io,
    parsed: *const ParsedArgs,
    env_map: *const std.process.Environ.Map,
    now_sec: i64,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    diag: *Diagnostic,
) !void {
    const explicit_out: ?[]const u8 = if (parsed.get(.o)) |raw| try resolveOutputPath(tmp, tmp, io, raw, diag) else null;
    const browser_opt: ?[]const u8 = if (parsed.get(.browser)) |raw| try parseNonEmptyPathFlag(tmp, "-browser", raw, diag) else null;
    const explicit_month: ?YearMonth = if (parsed.get(.month)) |m| try parseMonthFlag(tmp, m, diag) else null;
    const explicit_today: ?Date = if (parsed.get(.today)) |t| try parseDateFlag(tmp, "-today", t, diag) else null;

    const data_path = try data.resolveDataPath(tmp, io, parsed.get(.data), env_map, diag);
    const icons_dir = try data.iconsDir(tmp, data_path);
    const shots_dir = try data.shotsDir(tmp, data_path);
    var cfg = try data.loadConfig(tmp, io, data_path, diag);
    defer cfg.deinit(tmp);
    const subs = try data.loadSubscriptions(tmp, io, data_path, diag);

    const resolved_account = try resolveAccountFilter(tmp, tmp, subs, parsed.get(.account), diag);
    const highlight_id = try validateHighlight(tmp, subs, parsed.get(.highlight), resolved_account, diag);

    const today = explicit_today orelse try resolveTodayFromConfig(tmp, io, &cfg, env_map, now_sec, stderr);
    const ym: YearMonth = explicit_month orelse .{ .year = today.year, .month = today.month };
    const default_currency = cfg.currency orelse default_currency_fallback;

    const out_path = explicit_out orelse try render.defaultShotPath(tmp, shots_dir, today, resolved_account, highlight_id);

    const saved_path = try render.captureScreenshot(
        tmp,
        io,
        subs,
        .{
            .month = ym,
            .today = today,
            .account_filter = resolved_account,
            .highlight_id = highlight_id,
            .default_currency = default_currency,
            .icons_dir = icons_dir,
            .static_mode = true,
        },
        out_path,
        browser_opt,
        env_map,
        diag,
    );
    try stdout.print("{s}\n", .{saved_path});
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

test "parseArgs: valid actions and allowed flags" {
    const gpa = std.testing.allocator;
    var diag: Diagnostic = .{};
    defer diag.deinit(gpa);

    {
        const p = try parseArgs(gpa, &.{"-h"}, &diag);
        try std.testing.expectEqual(Action.help, p.action);
        try std.testing.expect(!p.json);
    }
    {
        const p = try parseArgs(gpa, &.{ "-init", "-data", "sub.json", "-json" }, &diag);
        try std.testing.expectEqual(Action.init, p.action);
        try std.testing.expect(p.json);
        try std.testing.expectEqualStrings("sub.json", p.get(.data).?);
    }
    {
        const p = try parseArgs(gpa, &.{ "-list", "-account", "all", "-month", "2027-02", "-json" }, &diag);
        try std.testing.expectEqual(Action.list, p.action);
        try std.testing.expectEqualStrings("all", p.get(.account).?);
        try std.testing.expectEqualStrings("2027-02", p.get(.month).?);
    }
    {
        const p = try parseArgs(gpa, &.{ "-html", "-highlight", "alpha", "-o", "out.html", "-today", "2027-02-01" }, &diag);
        try std.testing.expectEqual(Action.html, p.action);
        try std.testing.expectEqualStrings("out.html", p.get(.o).?);
    }
    {
        const p = try parseArgs(gpa, &.{ "-shot", "-browser", "/usr/bin/chromium", "-o", "shot.png" }, &diag);
        try std.testing.expectEqual(Action.shot, p.action);
        try std.testing.expectEqualStrings("/usr/bin/chromium", p.get(.browser).?);
    }
}

test "parseArgs: dual -icon disambiguation" {
    const gpa = std.testing.allocator;
    var diag: Diagnostic = .{};
    defer diag.deinit(gpa);

    // Standalone -icon is an action.
    {
        const p = try parseArgs(gpa, &.{ "-icon", "-id", "svc-a", "-domain", "example.com" }, &diag);
        try std.testing.expectEqual(Action.icon, p.action);
        try std.testing.expectEqualStrings("svc-a", p.get(.id).?);
        try std.testing.expectEqualStrings("example.com", p.get(.domain).?);
        try std.testing.expect(p.get(.icon) == null);
    }

    // -icon before -add is still a value flag because -add appears anywhere in argv.
    {
        const p = try parseArgs(gpa, &.{ "-icon", "icons/a.svg", "-add", "-id", "svc-a" }, &diag);
        try std.testing.expectEqual(Action.add, p.action);
        try std.testing.expectEqualStrings("icons/a.svg", p.get(.icon).?);
    }

    // -icon after -set (including empty string to clear icon).
    {
        const p = try parseArgs(gpa, &.{ "-set", "-id", "svc-a", "-icon", "" }, &diag);
        try std.testing.expectEqual(Action.set, p.action);
        try std.testing.expectEqualStrings("", p.get(.icon).?);
    }
}

test "parseArgs: exact error messages" {
    const gpa = std.testing.allocator;

    const Case = struct {
        args: []const []const u8,
        expected: []const u8,
    };
    const cases = [_]Case{
        .{
            .args = &.{},
            .expected = "Missing action. Specify one of: -list, -add, -set, -rm, -due, -html, -shot, -icon, -init, -h.",
        },
        .{
            .args = &.{ "-list", "-due" },
            .expected = "Multiple actions specified (-list, -due). Choose exactly one.",
        },
        .{
            .args = &.{ "-list", "-list" },
            .expected = "Multiple actions specified (-list, -list). Choose exactly one.",
        },
        .{
            .args = &.{ "-h", "-data", "foo.json" },
            .expected = "Flag -data is not valid with -h.",
        },
        .{
            .args = &.{ "-shot", "-json" },
            .expected = "Flag -json is not valid with -shot.",
        },
        .{
            .args = &.{ "-html", "-json" },
            .expected = "Flag -json is not valid with -html.",
        },
        .{
            .args = &.{ "-list", "-today", "2027-01-01" },
            .expected = "Flag -today is not valid with -list.",
        },
        .{
            .args = &.{"--list"},
            .expected = "Unknown flag: --list",
        },
        .{
            .args = &.{"--month=2027-01"},
            .expected = "Unknown flag: --month=2027-01",
        },
        .{
            .args = &.{"bareword"},
            .expected = "Unexpected argument: bareword",
        },
        .{
            .args = &.{ "-list", "-month" },
            .expected = "Flag -month requires a value.",
        },
        .{
            .args = &.{ "-list", "-month", "-json" },
            .expected = "Flag -month requires a value (got flag \"-json\").",
        },
        .{
            .args = &.{ "-list", "-json", "-json" },
            .expected = "Duplicate flag: -json.",
        },
        .{
            .args = &.{ "-list", "-month", "2027-01", "-month", "2027-02" },
            .expected = "Duplicate flag: -month.",
        },
        .{
            .args = &.{ "-add", "-id", "a", "-icon", "-name", "Foo" },
            .expected = "Flag -icon requires a value (got flag \"-name\").",
        },
    };

    for (cases) |c| {
        var diag: Diagnostic = .{};
        defer diag.deinit(gpa);
        const res = parseArgs(gpa, c.args, &diag);
        try std.testing.expectError(error.CliError, res);
        try std.testing.expectEqualStrings(c.expected, diag.message.?);
    }
}

test "parseArgs: unknown flag-like token and negative number consumed as value" {
    const gpa = std.testing.allocator;
    var diag: Diagnostic = .{};
    defer diag.deinit(gpa);

    const p1 = try parseArgs(gpa, &.{ "-add", "-name", "-weird" }, &diag);
    try std.testing.expectEqualStrings("-weird", p1.get(.name).?);

    const p2 = try parseArgs(gpa, &.{ "-add", "-price", "-5" }, &diag);
    try std.testing.expectEqualStrings("-5", p2.get(.price).?);
    try std.testing.expectError(error.CliError, parsePriceFlag(gpa, p2.get(.price).?, &diag));
    try std.testing.expectEqualStrings("Invalid -price \"-5\". Expected a non-negative number.", diag.message.?);
}

test "flag validators: id, name, price, every, cycle, currency, date, month, color, account" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const tmp = arena.allocator();
    var diag: Diagnostic = .{};
    defer diag.deinit(gpa);

    try std.testing.expectEqualStrings("svc_1-a", try parseIdFlag(gpa, " svc_1-a ", &diag));
    try std.testing.expectError(error.CliError, parseIdFlag(gpa, "-bad", &diag));

    try std.testing.expectEqualStrings("Alpha", try parseNameFlag(gpa, "  Alpha  ", &diag));
    try std.testing.expectError(error.CliError, parseNameFlag(gpa, "   ", &diag));

    try std.testing.expectApproxEqAbs(@as(f64, 0.0), try parsePriceFlag(gpa, "0", &diag), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 19.99), try parsePriceFlag(gpa, " 19.99 ", &diag), 1e-9);
    try std.testing.expectError(error.CliError, parsePriceFlag(gpa, "12.", &diag));
    try std.testing.expectError(error.CliError, parsePriceFlag(gpa, ".5", &diag));
    try std.testing.expectError(error.CliError, parsePriceFlag(gpa, "1e3", &diag));

    try std.testing.expectEqual(@as(u32, 30), try parseEveryFlag(gpa, "30", &diag));
    try std.testing.expectError(error.CliError, parseEveryFlag(gpa, "0", &diag));
    try std.testing.expectError(error.CliError, parseEveryFlag(gpa, "07", &diag));

    try std.testing.expectEqual(Cycle.days, try parseCycleFlag(gpa, "DAYS", &diag));
    try std.testing.expectError(error.CliError, parseCycleFlag(gpa, "quarterly", &diag));

    try std.testing.expectEqualStrings("EUR", try parseCurrencyFlag(gpa, tmp, " eur ", &diag));
    try std.testing.expectError(error.CliError, parseCurrencyFlag(gpa, tmp, "EU", &diag));

    const d = try parseDateFlag(gpa, "-next", "2028-02-29", &diag);
    try std.testing.expectEqual(@as(i32, 2028), d.year);
    try std.testing.expectError(error.CliError, parseDateFlag(gpa, "-next", "2027-02-29", &diag));

    const ym = try parseMonthFlag(gpa, "2027-12", &diag);
    try std.testing.expectEqual(@as(u8, 12), ym.month);
    try std.testing.expectError(error.CliError, parseMonthFlag(gpa, "2027-13", &diag));

    try std.testing.expectEqualStrings("", try parseColorFlag(gpa, " ", &diag));
    try std.testing.expectEqualStrings("#09F", try parseColorFlag(gpa, "#09F", &diag));
    try std.testing.expectError(error.CliError, parseColorFlag(gpa, "blue", &diag));

    try std.testing.expectEqualStrings("a@example.com", try parseAccountEmailFlag(gpa, " a@example.com ", &diag));
    try std.testing.expectError(error.CliError, parseAccountEmailFlag(gpa, "not-an-email", &diag));
}

test "list and due formatters: empty markers, alignment, and JSON shapes" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const tmp = arena.allocator();

    const subs = [_]Subscription{
        .{
            .id = "alpha",
            .name = "Alpha",
            .price = 27.0,
            .currency = "EUR",
            .cycle = .monthly,
            .next_charge = "2027-03-10",
            .account = "one@example.com",
        },
        .{
            .id = "beta",
            .name = "Beta Long",
            .price = 42.5,
            .currency = "USD",
            .cycle = .days,
            .interval_days = 14,
            .next_charge = "2027-03-15",
            .account = "two@example.com",
        },
    };

    var list_report = try rec.buildListReport(
        tmp,
        &subs,
        .{ .year = 2027, .month = 3 },
        .{ .year = 2027, .month = 3, .day = 12 },
        null,
        "USD",
    );
    defer list_report.deinit(tmp);

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try writeListText(tmp, &out.writer, &list_report);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "March 2027 (All accounts)\n\n") != null);
    // Beta (every 14 days anchored 2027-03-15) lands on Mar 1 (paid), Mar 15 (upcoming), Mar 29 (upcoming).
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Upcoming (2):\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Paid (2):\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "€27.00") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "$42.50") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "every 14 days") != null);

    var list_json: Io.Writer.Allocating = .init(gpa);
    defer list_json.deinit();
    try writeListJson(&list_json.writer, &list_report);
    try std.testing.expect(std.mem.indexOf(u8, list_json.written(), "\"price\": 27,\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_json.written(), "\"price\": 42.5,\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_json.written(), "\"intervalDays\": 14\n") != null);

    var empty_list = try rec.buildListReport(
        tmp,
        &.{},
        .{ .year = 2027, .month = 3 },
        .{ .year = 2027, .month = 3, .day = 12 },
        null,
        "USD",
    );
    defer empty_list.deinit(tmp);
    var empty_list_txt: Io.Writer.Allocating = .init(gpa);
    defer empty_list_txt.deinit();
    try writeListText(tmp, &empty_list_txt.writer, &empty_list);
    try std.testing.expect(std.mem.indexOf(u8, empty_list_txt.written(), "Upcoming (0): none\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, empty_list_txt.written(), "Paid (0): none\n") != null);

    var due_report = try rec.buildDueReport(
        tmp,
        &subs,
        .{ .year = 2027, .month = 3, .day = 10 },
        null,
        "USD",
    );
    defer due_report.deinit(tmp);
    var due_txt: Io.Writer.Allocating = .init(gpa);
    defer due_txt.deinit();
    try writeDueText(tmp, &due_txt.writer, &due_report);
    try std.testing.expect(std.mem.indexOf(u8, due_txt.written(), "Today (2027-03-10) (1):\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, due_txt.written(), "Tomorrow (2027-03-11): none\n") != null);

    var due_json: Io.Writer.Allocating = .init(gpa);
    defer due_json.deinit();
    try writeDueJson(&due_json.writer, &due_report);
    try std.testing.expect(std.mem.indexOf(u8, due_json.written(), "\"currency\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, due_json.written(), "\"cycle\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, due_json.written(), "\"tomorrow\": []\n") != null);
}

test "help text has no personal data or hardcoded legacy defaults" {
    try std.testing.expect(std.mem.indexOf(u8, help_text, "America/") == null);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "CAD") == null);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "simple-icons") == null);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "-html") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "-init") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "-browser") != null);
}

test "end-to-end CLI flow: -init, -add, -set, -list, -due, -html, -rm" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dir_path = try tmp_dir.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const data_path = try std.fs.path.join(gpa, &.{ dir_path, "subscriptions.json" });
    defer gpa.free(data_path);
    const html_path = try std.fs.path.join(gpa, &.{ dir_path, "page.html" });
    defer gpa.free(html_path);

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();

    // 2027-03-10 12:00:00 UTC
    const now_sec: i64 = 1804680000;

    const Runner = struct {
        fn exec(
            alloc: Allocator,
            exec_io: Io,
            env: *const std.process.Environ.Map,
            ts: i64,
            args: []const []const u8,
            out_buf: *Io.Writer.Allocating,
            err_buf: *Io.Writer.Allocating,
        ) u8 {
            return runWithNow(alloc, exec_io, args, env, ts, &out_buf.writer, &err_buf.writer);
        }
    };

    // -init (created -> already_exists)
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();
        try std.testing.expectEqual(@as(u8, 0), Runner.exec(gpa, io, &env_map, now_sec, &.{ "-init", "-data", data_path, "-json" }, &out, &err));
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"created\": true") != null);
    }
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();
        try std.testing.expectEqual(@as(u8, 0), Runner.exec(gpa, io, &env_map, now_sec, &.{ "-init", "-data", data_path }, &out, &err));
        try std.testing.expect(std.mem.startsWith(u8, out.written(), "Already exists: "));
    }

    // Create a shared icon file manually so -add/-rm never hit the network.
    const icons_dir = try std.fs.path.join(gpa, &.{ dir_path, "icons" });
    defer gpa.free(icons_dir);
    const shared_icon_path = try std.fs.path.join(gpa, &.{ icons_dir, "shared.svg" });
    defer gpa.free(shared_icon_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = shared_icon_path, .data = "<svg></svg>\n" });

    // -add first row (explicit icon, no account warning on empty file).
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();
        const code = Runner.exec(gpa, io, &env_map, now_sec, &.{
            "-add",     "-id",   "svc-a",     "-name",  "Service A", "-price",   "10",
            "-cycle",   "days",  "-every",    "14",     "-next",     "2027-03-10",
            "-account", "one@example.com",    "-icon",  "icons/shared.svg",
            "-data",    data_path,            "-json",
        }, &out, &err);
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expectEqual(@as(usize, 0), err.written().len);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"iconSource\": \"explicit\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"currency\": \"USD\"") != null);
    }

    // -add second row sharing the same icon with a new account (expects warning).
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();
        const code = Runner.exec(gpa, io, &env_map, now_sec, &.{
            "-add",     "-id",   "svc-b",     "-name",  "Service B", "-price",   "20.5",
            "-cycle",   "monthly",            "-next",  "2027-03-11",
            "-account", "two@example.com",    "-icon",  "icons/shared.svg",
            "-data",    data_path,            "-json",
        }, &out, &err);
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expect(std.mem.indexOf(u8, err.written(), "Warning: New account \"two@example.com\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"warning\": ") != null);
    }

    // -set changing cycle away from days clears intervalDays; passing -every fails.
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();
        const bad_code = Runner.exec(gpa, io, &env_map, now_sec, &.{
            "-set", "-id", "svc-a", "-cycle", "monthly", "-every", "7", "-data", data_path,
        }, &out, &err);
        try std.testing.expectEqual(@as(u8, 1), bad_code);
        try std.testing.expect(std.mem.indexOf(u8, err.written(), "Flag -every is only valid when -cycle is \"days\".") != null);
    }
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();
        const ok_code = Runner.exec(gpa, io, &env_map, now_sec, &.{
            "-set", "-id", "svc-a", "-cycle", "monthly", "-data", data_path, "-json",
        }, &out, &err);
        try std.testing.expectEqual(@as(u8, 0), ok_code);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "intervalDays") == null);
    }

    // -html -o writes file and prints absolute path.
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();
        const code = Runner.exec(gpa, io, &env_map, now_sec, &.{
            "-html", "-today", "2027-03-10", "-highlight", "svc-a", "-o", html_path, "-data", data_path,
        }, &out, &err);
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expectEqualStrings(html_path, std.mem.trimEnd(u8, out.written(), "\n"));
    }

    // -rm first row keeps shared icon.
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();
        const code = Runner.exec(gpa, io, &env_map, now_sec, &.{
            "-rm", "-id", "svc-a", "-data", data_path, "-json",
        }, &out, &err);
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"iconDeleted\": false") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"iconKeptShared\": true") != null);
    }

    // -rm second row deletes now-unreferenced icon.
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();
        const code = Runner.exec(gpa, io, &env_map, now_sec, &.{
            "-rm", "-id", "svc-b", "-data", data_path, "-json",
        }, &out, &err);
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"iconDeleted\": true") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"iconKeptShared\": false") != null);
    }
}
