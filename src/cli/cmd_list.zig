//! Handler and aligned text report for the `-list` CLI action.

const std = @import("std");
const rec = @import("../recurrence.zig");
const data = @import("../data.zig");
const spec = @import("spec.zig");
const validate = @import("validate.zig");
const format = @import("format.zig");
const query = @import("query.zig");
const list_json = @import("list_json.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Diagnostic = rec.Diagnostic;
const YearMonth = rec.YearMonth;
const ParsedArgs = spec.ParsedArgs;

const ListWidths = struct {
    name: usize = 0,
    price: usize = 0,
    cycle: usize = 0,
    acct: usize = 0,
};

fn measureOccurrences(
    tmp: Allocator,
    items: []const rec.Occurrence,
    widths: *ListWidths,
) ![][]u8 {
    const prices = try tmp.alloc([]u8, items.len);
    var cycle_buf: [64]u8 = undefined;
    for (items, 0..) |occ, i| {
        const p = try rec.formatCurrency(tmp, occ.price, occ.currency);
        prices[i] = p;
        const c = rec.formatCycleLabel(&cycle_buf, occ.cycle, occ.interval_days);
        const a = occ.account orelse "No account";
        widths.name = @max(widths.name, format.displayWidth(occ.name));
        widths.price = @max(widths.price, format.displayWidth(p));
        widths.cycle = @max(widths.cycle, format.displayWidth(c));
        widths.acct = @max(widths.acct, format.displayWidth(a));
    }
    return prices;
}

fn writeListGroup(
    w: *Io.Writer,
    title: []const u8,
    items: []const rec.Occurrence,
    prices: []const []u8,
    widths: ListWidths,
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
        try format.writePadRight(w, occ.name, widths.name);
        try w.writeAll("  ");
        try format.writePadLeft(w, prices[i], widths.price);
        try w.writeAll("  ");
        try format.writePadRight(w, cycle_str, widths.cycle);
        try w.writeAll("  ");
        try format.writePadRight(w, acct_str, widths.acct);
        try w.print("  [{s}]\n", .{occ.id});
    }
}

fn writeListText(tmp: Allocator, w: *Io.Writer, report: *const rec.ListReport) !void {
    const scope = report.account orelse "All accounts";
    try w.print("{s} {d} ({s})\n\n", .{ rec.monthName(report.month.month), report.month.year, scope });

    var widths: ListWidths = .{};
    const up_prices = try measureOccurrences(tmp, report.upcoming, &widths);
    const paid_prices = try measureOccurrences(tmp, report.paid, &widths);

    try writeListGroup(w, "Upcoming", report.upcoming, up_prices, widths);
    try w.writeByte('\n');
    try writeListGroup(w, "Paid", report.paid, paid_prices, widths);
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
    const data_path = try data.resolveDataPath(tmp, io, parsed.get(.data), env_map, diag);
    const explicit_month: ?YearMonth = if (parsed.get(.month)) |m| try validate.parseMonthFlag(tmp, m, diag) else null;

    var cfg = try data.loadConfig(tmp, io, data_path, diag);
    defer cfg.deinit(tmp);
    const subs = try data.loadSubscriptions(tmp, io, data_path, diag);
    const resolved_account = try query.resolveAccountFilter(tmp, tmp, subs, parsed.get(.account), diag);

    const today = try query.resolveTodayFromConfig(tmp, io, &cfg, env_map, now_sec, stderr);
    const ym: YearMonth = explicit_month orelse .{ .year = today.year, .month = today.month };
    const default_currency = cfg.currency orelse query.default_currency_fallback;

    var report = try rec.buildListReport(tmp, subs, ym, today, resolved_account, default_currency);
    defer report.deinit(tmp);

    if (parsed.json) {
        try list_json.writeListJson(stdout, &report);
    } else {
        try writeListText(tmp, stdout, &report);
    }
}
