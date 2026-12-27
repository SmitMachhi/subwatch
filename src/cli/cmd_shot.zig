//! Handler for the `-shot` CLI action.

const std = @import("std");
const rec = @import("../recurrence.zig");
const data = @import("../data.zig");
const render = @import("../render.zig");
const spec = @import("spec.zig");
const validate = @import("validate.zig");
const query = @import("query.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Diagnostic = rec.Diagnostic;
const Date = rec.Date;
const YearMonth = rec.YearMonth;
const ParsedArgs = spec.ParsedArgs;

const ShotArgs = struct {
    out_path: ?[]const u8,
    browser: ?[]const u8,
    month: ?YearMonth,
    today: ?Date,
};

fn parseShotArgs(tmp: Allocator, io: Io, parsed: *const ParsedArgs, diag: *Diagnostic) !ShotArgs {
    return .{
        .out_path = if (parsed.get(.o)) |raw| try validate.resolveOutputPath(tmp, tmp, io, raw, diag) else null,
        .browser = if (parsed.get(.browser)) |raw| try validate.parseNonEmptyPathFlag(tmp, "-browser", raw, diag) else null,
        .month = if (parsed.get(.month)) |m| try validate.parseMonthFlag(tmp, m, diag) else null,
        .today = if (parsed.get(.today)) |t| try validate.parseDateFlag(tmp, "-today", t, diag) else null,
    };
}

pub fn handle(
    tmp: Allocator,
    io: Io,
    parsed: *const ParsedArgs,
    env_map: *const std.process.Environ.Map,
    now_sec: i64,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    diag: *Diagnostic,
) !void {
    const args = try parseShotArgs(tmp, io, parsed, diag);
    const data_path = try data.resolveDataPath(tmp, io, parsed.get(.data), env_map, diag);
    const icons_dir = try data.iconsDir(tmp, data_path);
    const shots_dir = try data.shotsDir(tmp, data_path);
    var cfg = try data.loadConfig(tmp, io, data_path, diag);
    defer cfg.deinit(tmp);
    const subs = try data.loadSubscriptions(tmp, io, data_path, diag);

    const resolved_account = try query.resolveAccountFilter(tmp, tmp, subs, parsed.get(.account), diag);
    const highlight_id = try query.validateHighlight(tmp, subs, parsed.get(.highlight), resolved_account, diag);

    const today = args.today orelse try query.resolveTodayFromConfig(tmp, io, &cfg, env_map, now_sec, stderr);
    const ym: YearMonth = args.month orelse .{ .year = today.year, .month = today.month };
    const default_currency = cfg.currency orelse query.default_currency_fallback;
    const out_path = args.out_path orelse try render.defaultShotPath(tmp, shots_dir, today, resolved_account, highlight_id);

    const saved_path = try render.captureScreenshot(tmp, io, subs, .{
        .month = ym,
        .today = today,
        .account_filter = resolved_account,
        .highlight_id = highlight_id,
        .default_currency = default_currency,
        .icons_dir = icons_dir,
        .static_mode = true,
    }, out_path, args.browser, env_map, diag);
    try stdout.print("{s}\n", .{saved_path});
}
